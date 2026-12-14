// Why: concurrent servers using SQLite in WAL mode need one serialized writer
// connection paired with N independent read-only reader connections so readers
// execute in parallel across blocking pool threads while writes commit without
// SQLITE_BUSY contention.
//
// What: WalOptions, DefaultWalOptions, WalPool (Open, Writer, Reader, Close)
// and WalConn (Db, Release).
//
// How: WalPool owns a boxed WalPoolState containing 1 writer Db gated by a
// 1-permit Semaphore and N reader Dbs (opened SQLITE_OPEN_READONLY, with
// PRAGMA query_only=ON) gated by an N-permit Semaphore plus a lock-free
// atomic u64 availability bitmask. WalConn is linear and borrows the pool,
// guaranteeing every checked-out connection returns before WalPool.Close;
// Release removes the step limits its holder set and rolls back a
// transaction its holder left open. Zero unsafe blocks.

import std.atomic
import std.raw
import std.sync

const MinWalReaders: int = 1
const MaxWalReaders: int = 64
const DefaultWalReaders: int = 4
const DefaultBusyTimeoutMs: i32 = 5000
const WriterSlot: int = -1
const AllBitsMask: u64 = 0xFFFF_FFFF_FFFF_FFFF

/// Configuration for WalPool.Open. Start from DefaultWalOptions and override
/// the fields you need; a struct literal does not compile outside std.
export struct WalOptions {
    /// Number of concurrent reader connections (clamped to 1..64; default 4).
    export readers: int
    /// Durability setting for PRAGMA synchronous (default SyncMode.Normal).
    export sync: SyncMode
    /// Busy timeout in milliseconds applied to every connection (default 5000).
    export busy_timeout_ms: i32
    /// Whether to enable PRAGMA foreign_keys = ON on every connection (default true).
    export foreign_keys: bool
    /// Whether every connection is hardened for SQL from callers outside the
    /// program's trust (Db.Harden: no ATTACH, VACUUM or VACUUM INTO, defensive
    /// mode; default false).
    export hardened: bool
    /// Suggested page cache per connection in KiB. Either sign selects
    /// a negative SQLite cache_size pragma. Zero keeps SQLite's default.
    export cache_size_kib: i32
    sealed: u8
}

/// Four concurrent readers, SyncMode.Normal, 5000 ms busy timeout, foreign
/// keys enabled, default SQLite cache size, and connections not hardened.
export const DefaultWalOptions: WalOptions = WalOptions(
    readers: DefaultWalReaders,
    sync: SyncMode.Normal,
    busy_timeout_ms: DefaultBusyTimeoutMs,
    foreign_keys: true,
    hardened: false,
    cache_size_kib: 0,
    sealed: 0,
)

// WalPoolState lives in a Box on the caller's Heap so &WalPool is Share across
// tasks and zero unsafe code is required.
struct WalPoolState {
    writer_gate: sync.Semaphore
    writer: Db
    reader_sem: sync.Semaphore
    avail: atomic.Atomic[u64]
    readers: HeapList[Db]
}

// CloseDb consumes one Db for HeapList.FreeEach.
CloseDb(db: Db) {
    db.Close()
}

// WalPoolState.Drop closes every pooled connection and frees the reader list.
WalPoolState.Drop(self, h: &Heap) {
    WalPoolState(writer_gate, writer, reader_sem, avail, readers) := self
    _ = writer_gate
    _ = reader_sem
    _ = avail
    readers.FreeEach(h.Alloc(), CloseDb)
    writer.Close()
}

/// A concurrent SQLite WAL connection pool with 1 serialized writer and N
/// parallel reader connections. Linear, Send and Share: tasks share &WalPool
/// concurrently and check out connections with Writer and Reader. End it with
/// Close once all checked-out WalConn handles have been released.
export linear mut view struct WalPool {
    heap: &Heap
    box: Box[WalPoolState]
}

/// A checked-out writer or reader connection from a WalPool. Linear: return it
/// to the pool with Release (typically via `defer conn.Release()`). Borrows
/// the WalPool so the pool cannot be closed while a connection is checked out.
export linear view struct WalConn {
    pool: &WalPool
    slot: int
}

// ClampReaders bounds requested reader count into [MinWalReaders, MaxWalReaders].
ClampReaders(n: int): int {
    if n < MinWalReaders {
        return MinWalReaders
    }
    if n > MaxWalReaders {
        return MaxWalReaders
    }
    return n
}

// AvailMask returns a u64 bitmask with the lowest n bits set (1 <= n <= 64).
AvailMask(n: int): u64 {
    if n >= MaxWalReaders {
        return AllBitsMask
    }
    return (u64(1) << Trunc[u64](n)) - 1
}

// ApplyCacheSize applies WalOptions.cache_size_kib before Db.Harden.
ApplyCacheSize(a: &Arena, db: &Db, io: Io, kib: i32): Error!void {
    if kib == 0 {
        return
    }
    val := if kib > 0 { -i64(kib) } else { i64(kib) }
    sql := try a.Fmt("PRAGMA cache_size = {v};", (v: val))
    try db.Exec(io, sql)
}

// ConfigureWriter enables WAL mode, synchronous level, busy timeout,
// optional foreign keys, cache size and hardening on the dedicated writer
// connection.
ConfigureWriter(a: &Arena, db: &Db, io: Io, o: &WalOptions): Error!void {
    try db.SetBusyTimeout(io, o.busy_timeout_ms)
    try db.EnableWal(io, o.sync)
    if !o.foreign_keys {
        try db.Exec(io, "PRAGMA foreign_keys=OFF;")
    }
    try ApplyCacheSize(a, db, io, o.cache_size_kib)
    if o.hardened {
        try db.Harden(io)
    }
}

// ConfigureReader sets busy timeout, query_only=ON, foreign keys, cache size
// and hardening on a pooled reader connection.
ConfigureReader(a: &Arena, db: &Db, io: Io, o: &WalOptions): Error!void {
    try db.SetBusyTimeout(io, o.busy_timeout_ms)
    if o.foreign_keys {
        try db.Exec(io, "PRAGMA query_only=ON; PRAGMA foreign_keys=ON;")
    } else {
        try db.Exec(io, "PRAGMA query_only=ON; PRAGMA foreign_keys=OFF;")
    }
    try ApplyCacheSize(a, db, io, o.cache_size_kib)
    if o.hardened {
        try db.Harden(io)
    }
}

/// Opens a file-backed SQLite database in WAL mode with 1 dedicated writer
/// connection and o.readers (clamped to 1..64) concurrent reader connections
/// opened read-only (OpenReadOnly), so no PRAGMA can make one write. Fails with Misuse for "" or ":memory:" (which cannot share a
/// WAL across connections), OutOfMemory, Canceled, or SQLite's error code.
/// Allocates pool state on h; copies path into a during open.
export WalPool.Open(h: &Heap, a: &Arena, io: Io, path: str, o: &WalOptions): Error!WalPool from h {
    if path.Len() == 0 || path == ":memory:" {
        fail Misuse
    }
    count := ClampReaders(o.readers)
    writer := try Open(a, io, path)
    onerr writer.Close()
    try ConfigureWriter(a, &writer, io, o)
    var readers := HeapList[Db].New(h.Alloc())
    onerr readers.FreeEach(h.Alloc(), CloseDb)
    for _ in 0..count {
        r := try OpenReadOnly(a, io, path)
        onerr r.Close()
        try ConfigureReader(a, &r, io, o)
        try readers.Push(h.Alloc(), r)
    }
    st := WalPoolState(
        writer_gate: sync.Semaphore.New(1),
        writer: writer,
        reader_sem: sync.Semaphore.New(count),
        avail: atomic.Atomic[u64].New(AvailMask(count)),
        readers: readers,
    )
    box := Box[WalPoolState].New(h.Alloc(), st) else e {
        st.Drop(h)
        fail e
    }
    return WalPool(heap: h, box: box)
}

/// Acquires the dedicated writer connection, parking the calling task if
/// another task currently holds it. Fails with Canceled if io's scope is
/// cancelled while waiting. Return the connection with Release.
export WalPool.Writer(&self, io: Io): Error!WalConn from self {
    try self.box.Ref().writer_gate.Acquire(io, 1)
    return WalConn(pool: self, slot: WriterSlot)
}

/// Acquires one of the concurrent reader connections, parking the calling task
/// only when all reader slots are in use. Fails with Canceled if io's scope is
/// cancelled while waiting. Return the connection with Release.
export WalPool.Reader(&self, io: Io): Error!WalConn from self {
    st := self.box.Ref()
    try st.reader_sem.Acquire(io, 1)
    var slot := 0
    for {
        mask := st.avail.Load(atomic.Acquire)
        slot = raw.Ctz64(mask)
        bit := u64(1) << Trunc[u64](slot)
        res := st.avail.CompareExchange(mask, mask & ~bit, atomic.AcqRel, atomic.Acquire)
        if res.ok {
            break
        }
    }
    return WalConn(pool: self, slot: slot)
}

/// Closes all reader and writer connections and releases the pool's heap
/// state. Cannot be called while any WalConn is still checked out.
export WalPool.Close(self) {
    WalPool(heap, box) := self
    box.Take(heap.Alloc()).Drop(heap)
}

/// Returns the borrowed Db connection held by this checked-out WalConn. O(1).
export WalConn.Db(&self): &Db from self {
    st := self.pool.box.Ref()
    if self.slot == WriterSlot {
        return &st.writer
    }
    return &st.readers.Items()[self.slot]
}

/// Returns this connection to its WalPool, first removing the time and
/// instruction limits its holder set (Db.SetTimeLimit, Db.SetStepLimit) and
/// rolling back a transaction its holder left open (BEGIN without COMMIT or
/// ROLLBACK), with cancellation masked, so the next holder starts with no
/// limit and in autocommit mode, and no other caller's writes join that
/// transaction. Cannot fail and allocates nothing; with no transaction open
/// it only checks the connection under its lock.
export WalConn.Release(self) {
    WalConn(pool, slot) := self
    st := pool.box.Ref()
    if slot == WriterSlot {
        st.writer.ClearLimits()
        st.writer.RollbackOpen()
        st.writer_gate.Release(1)
        return
    }
    st.readers.Items()[slot].ClearLimits()
    st.readers.Items()[slot].RollbackOpen()
    bit := u64(1) << Trunc[u64](slot)
    _ = st.avail.FetchOr(bit, atomic.Release)
    st.reader_sem.Release(1)
}
