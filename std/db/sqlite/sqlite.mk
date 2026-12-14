// Why: programs need a safe, concurrent, non-blocking embedded SQL database
// whose handles cannot leak, whose disk work never stalls M:N carrier threads,
// and whose OS effects route through Mk's explicit Io for std.sim parity.
//
// What: std.db.sqlite: Open, Db (Prepare, Exec, Begin, BeginImmediate, Commit,
// Rollback, SetBusyTimeout, EnableWal, Changes, LastInsertRowId, Close), Stmt
// (BindNull, BindInt, BindFloat, BindText, BindBlob, ClearBindings, Step,
// ColumnCount, ColumnName, ColumnType, IsNull, Int, Float, Str, Blob, Reset,
// Close), ValueKind, SyncMode, and the Error set (Sqlite, Busy, Misuse,
// Interrupted), over import c.sqlite3. Concurrent WAL pooling (WalPool,
// WalConn, WalOptions, DefaultWalOptions) lives in pool.mk; SQLite mutexes
// and VFS live in mutex.mk and vfs.mk; Interrupt and the step limits in
// watch.mk.
//
// How: Db and Stmt are linear, so a try cannot leak either. With SQLite built
// SQLITE_THREADSAFE=2 (multi-thread mode) and Mk's mutex callbacks registered
// by EnsureInit, each Db guards only its own sqlite3* handle with a per-Db
// Mutex, allowing distinct connections (such as 1 WAL writer and N concurrent
// WAL readers) to execute in parallel with zero global serialization lock.
// Blocking operations (Open, Prepare, Exec, Step, Close) run on
// runtime.Blocking pool threads off the M:N carriers on native Ios, and inline
// on simulated Ios where every VFS call routes through the explicit Io.
//
// Builds still compiled with SQLITE_THREADSAFE=0 automatically fall back to a
// process-wide lock (Big) so they stay race-free.
//
// Cancellation: Open, Prepare, Exec, Begin, BeginImmediate, Commit, Rollback,
// SetBusyTimeout, EnableWal and Step take an Io. In a cancelled scope they
// fail with Canceled before starting or while waiting for the connection lock
// or blocking pool. Once a statement step has started on a pool thread a
// cancel does not stop it: Db.Interrupt, from any task, and the step limits
// (Db.SetTimeLimit, Db.SetStepLimit) do, with Interrupted. Methods without an
// Io wait through the Db's or Stmt's open Io with cancellation masked.

import c.sqlite3
import std.core
import std.raw
import std.runtime
import std.sys

// SQLite primary result codes, column types and limits (sqlite3.h).
const PrimaryMask: i32 = 0xFF
const CodeError: i32 = 1
const CodeBusy: i32 = 5
const CodeNoMem: i32 = 7
const CodeInterrupt: i32 = 9
const CodeCantOpen: i32 = 14
const CodeTooBig: i32 = 18
const CodeMisuse: i32 = 21
const CodeRange: i32 = 25
const ColInt: i32 = 1
const ColFloat: i32 = 2
const ColText: i32 = 3
const ColBlob: i32 = 4
const ColNull: i32 = 5
const MinBindIndex: int = 1
const MaxBindIndex: int = 32766
const MaxSqlBytes: int = 0x7FFF_FFFE
const TransientAddr: uint = 0xFFFF_FFFF_FFFF_FFFF

/// A sqlite failure, with sqlite's extended result code (sqlite3.h): a
/// second insert of a key in a unique column is Sqlite(code: 2067),
/// SQLITE_CONSTRAINT_UNIQUE. The low byte, code & 0xFF, is the primary
/// code (19, SQLITE_CONSTRAINT). Every code without a member of its own is
/// Sqlite, SQLITE_LOCKED (6) included: that is a conflict inside one
/// connection, such as a table dropped while one of its statements runs,
/// which waiting does not clear.
export error Sqlite(code: i32)
/// SQLITE_BUSY: another connection of this process holds a lock the call
/// needs. The call may be retried once that connection ends its
/// transaction, or waited on via SetBusyTimeout.
export error Busy
/// SQLITE_MISUSE: the call broke sqlite's rules for its interface, or
/// Prepare was given no statement.
export error Misuse
/// SQLITE_INTERRUPT: the statement step was stopped by Db.Interrupt, or by
/// the connection's time or instruction limit (SetTimeLimit, SetStepLimit).
/// The statement is reset and the connection stays usable.
export error Interrupted

/// Every failure of this module. SQLITE_NOMEM is OutOfMemory and
/// SQLITE_INTERRUPT is Interrupted. The set is open, so a match on it
/// outside std keeps a `_` arm.
export open type Error = Sqlite | Busy | Misuse | OutOfMemory | Canceled | Interrupted

/// The storage class of a result column in the current row (Stmt.ColumnType).
export enum ValueKind {
    /// Signed 64-bit integer (SQLITE_INTEGER).
    Int
    /// IEEE 754 64-bit floating point (SQLITE_FLOAT).
    Float
    /// UTF-8 text (SQLITE_TEXT).
    Text
    /// Raw byte sequence (SQLITE_BLOB).
    Blob
    /// SQL NULL (SQLITE_NULL), or no current row / column out of range.
    Null
}

/// Durability setting for PRAGMA synchronous in EnableWal and WalOptions.
export enum SyncMode {
    /// PRAGMA synchronous = OFF: no fsyncs (fastest, not crash-safe).
    Off
    /// PRAGMA synchronous = NORMAL: fsync at WAL checkpoints (standard for WAL).
    Normal
    /// PRAGMA synchronous = FULL: fsync every committed transaction.
    Full
}

/// An open connection to one database. It is linear: end it with Close.
/// A &Db may be shared between tasks: calls on the same Db serialize on its
/// per-connection lock, while distinct Db connections run concurrently across
/// runtime.Blocking pool threads (when SQLite is built SQLITE_THREADSAFE=2).
export linear struct Db {
    h: *sqlite3.Sqlite3
    mu: Mutex[u8]
    io: Io
    // Statements kept compiled by PrepareCached and PrepareStrictCached (stmtcache.mk), null until the first;
    // only touched under mu.
    cache: *StmtCache
    // The arm word of PrepareStrict's authorizer (strict.mk), null until the first strict compile installs it;
    // only touched under mu.
    strict: *StrictGate
    // The progress handler's state (watch.mk), allocated by Open; its state and limits change atomically, from
    // any task, the rest under mu.
    watch: *Watch
}

// Fallback process-wide lock used only when sqlite3.c was built with
// SQLITE_THREADSAFE=0; untouched under SQLITE_THREADSAFE=2.
var Big: Mutex[u8] = Mutex[u8].New(0)

/// One prepared statement of a Db. It is linear: end it with Close. It
/// borrows the Db and Prepare's arena, so the Db cannot be closed while
/// the statement lives.
export linear view struct Stmt {
    s: *sqlite3.Sqlite3Stmt
    db: *Db
    io: Io
    // 1 + the index of the Db's cache entry this statement is (Close gives it back), or 0 (Close finalizes).
    cached: int
}

// Every C call on h runs under self.mu (or Big in single-thread mode), and h
// never moves while borrowed.
unsafe impl Send for Db {}
unsafe impl Share for Db {}

// C functions declared with *u8 destructor/buffer pointers so SQLITE_TRANSIENT
// (-1) and raw byte slices pass cleanly without C function-pointer casts.
extern sqlite3_bind_text(p0: *sqlite3.Sqlite3Stmt, p1: i32, p2: *u8, p3: i32, p4: *u8): i32
extern sqlite3_bind_blob(p0: *sqlite3.Sqlite3Stmt, p1: i32, p2: *u8, p3: i32, p4: *u8): i32
extern sqlite3_column_blob(p0: *sqlite3.Sqlite3Stmt, p1: i32): *u8

// LockMutex takes m with cancellation through io.
LockMutex(m: &Mutex[u8], io: Io): Canceled!Guard[u8] from m {
    return try m.Lock(io)
}

// HoldMutex takes m without cancellation through io, yielding if a dead Sim
// run refuses the wait so Close and column readers always return.
HoldMutex(m: &Mutex[u8], io: Io): Guard[u8] from m {
    nc := io.NoCancel()
    for {
        g := m.Lock(nc) else {
            sys.ThreadYield()
            continue
        }
        return g
    }
}

// Db.Lock acquires the per-connection lock (or Big if SQLITE_THREADSAFE=0).
Db.Lock(&self, io: Io): Canceled!Guard[u8] from self {
    if SingleThreadMode() {
        return try LockMutex(&Big, io)
    }
    return try LockMutex(&self.mu, io)
}

// Db.Hold acquires the per-connection lock without cancellation.
Db.Hold(&self, io: Io): Guard[u8] from self {
    if SingleThreadMode() {
        return HoldMutex(&Big, io)
    }
    return HoldMutex(&self.mu, io)
}

// Fail maps a SQLite extended result code by its primary code (code & 0xFF).
Fail(code: i32): Error {
    return match code & PrimaryMask {
        CodeBusy { Busy }
        CodeMisuse { Misuse }
        CodeNoMem { OutOfMemory }
        CodeInterrupt { Interrupted }
        _ { Sqlite(code: code) }
    }
}

// HasNul reports whether s holds a NUL byte, which C would read as its end.
HasNul(s: str): bool {
    for b in s.AsBytes() {
        if b == 0 {
            return true
        }
    }
    return false
}

// Blocking job payloads (all Plain + Send).
struct OpenJobArgs {
    io: Io
    path_addr: uint
    flags: i32
    h_addr: uint
    rc: i32
}

/// Installs Mk's mutex callbacks on a thread-safe build and initializes
/// SQLite. Open already does this. Call Initialize before foreign code
/// that can initialize SQLite itself, such as sqlite3_auto_extension.
/// The process shares the first result, including an initialization
/// error. O(1) after the first call.
export Initialize(): Error!void {
    rc := EnsureInit()
    if rc != sqlite3.SqliteOk {
        fail Fail(rc)
    }
}

OpenJob(var args: OpenJobArgs): OpenJobArgs {
    var rc := EnsureInit()
    if rc != sqlite3.SqliteOk {
        args.rc = rc
        return args
    }
    SimPrngSync(args.io)
    slot := PushCallIo(args.io)
    var h := raw.Null[sqlite3.Sqlite3]()
    unsafe "path_addr points to a NUL-terminated path buffer live in Open's frame" {
        rc = sqlite3.sqlite3_open_v2(raw.FromAddr[u8](args.path_addr), raw.OfMut(mut h), args.flags, raw.Null[u8]())
        if rc != sqlite3.SqliteOk {
            if !raw.IsNull(h) {
                rc = sqlite3.sqlite3_extended_errcode(h)
                _ = sqlite3.sqlite3_close_v2(h)
                h = raw.Null[sqlite3.Sqlite3]()
            }
        }
    }
    PopCallIo(slot)
    args.h_addr = raw.Addr(h)
    args.rc = rc
    return args
}

struct PrepareJobArgs {
    io: Io
    h_addr: uint
    sql_addr: uint
    sql_len: i32
    // The connection's StrictGate for StrictPrepareJob; 0 for PrepareJob.
    gate_addr: uint
    stmt_addr: uint
    rc: i32
}

PrepareJob(var args: PrepareJobArgs): PrepareJobArgs {
    slot := PushCallIo(args.io)
    var s := raw.Null[sqlite3.Sqlite3Stmt]()
    var rc: i32 = 0
    unsafe "h_addr is an open sqlite3 handle under its connection lock; sql_addr holds sql_len bytes" {
        h := raw.FromAddr[sqlite3.Sqlite3](args.h_addr)
        rc = sqlite3.sqlite3_prepare_v2(h, raw.FromAddr[u8](args.sql_addr), args.sql_len, raw.OfMut(mut s), raw.Null[*u8]())
        if rc != sqlite3.SqliteOk {
            rc = sqlite3.sqlite3_extended_errcode(h)
        }
    }
    PopCallIo(slot)
    args.stmt_addr = raw.Addr(s)
    args.rc = rc
    return args
}

struct ExecJobArgs {
    io: Io
    h_addr: uint
    sql_addr: uint
    sql_len: int
    off: int
    next_off: int
    rc: i32
}

ExecJob(var args: ExecJobArgs): ExecJobArgs {
    slot := PushCallIo(args.io)
    var rc: i32 = 0
    var next_off := args.sql_len
    unsafe "h_addr is an open sqlite3 handle under its connection lock; sql_addr holds sql_len bytes" {
        h := raw.FromAddr[sqlite3.Sqlite3](args.h_addr)
        base := raw.FromAddr[u8](args.sql_addr)
        var s := raw.Null[sqlite3.Sqlite3Stmt]()
        var tail := raw.Null[u8]()
        p := raw.Offset(base, args.off)
        rc = sqlite3.sqlite3_prepare_v2(h, p, Trunc[i32](args.sql_len - args.off), raw.OfMut(mut s), raw.OfMut(mut tail))
        if rc == sqlite3.SqliteOk {
            if raw.IsNull(s) {
                next_off = args.sql_len
            } else {
                rc = sqlite3.sqlite3_step(s)
                for rc == sqlite3.SqliteRow {
                    rc = sqlite3.sqlite3_step(s)
                }
                _ = sqlite3.sqlite3_finalize(s)
                if rc == sqlite3.SqliteDone {
                    rc = sqlite3.SqliteOk
                }
                next_off = Trunc[int](raw.Addr(tail) - raw.Addr(base))
            }
        }
        if rc != sqlite3.SqliteOk {
            rc = sqlite3.sqlite3_extended_errcode(h)
            if rc == sqlite3.SqliteOk {
                rc = CodeError
            }
        }
    }
    PopCallIo(slot)
    args.next_off = next_off
    args.rc = rc
    return args
}

struct StepJobArgs {
    io: Io
    h_addr: uint
    s_addr: uint
    rc: i32
}

StepJob(var args: StepJobArgs): StepJobArgs {
    slot := PushCallIo(args.io)
    var rc: i32 = 0
    unsafe "h_addr and s_addr are live under the connection lock" {
        h := raw.FromAddr[sqlite3.Sqlite3](args.h_addr)
        s := raw.FromAddr[sqlite3.Sqlite3Stmt](args.s_addr)
        rc = sqlite3.sqlite3_step(s)
        if rc != sqlite3.SqliteRow && rc != sqlite3.SqliteDone {
            c := sqlite3.sqlite3_extended_errcode(h)
            if c != sqlite3.SqliteOk {
                rc = c
            }
        }
    }
    PopCallIo(slot)
    args.rc = rc
    return args
}

struct CloseJobArgs {
    io: Io
    h_addr: uint
}

CloseJob(args: CloseJobArgs): CloseJobArgs {
    slot := PushCallIo(args.io)
    unsafe "h_addr is an open sqlite3 handle with no live Stmt" {
        _ = sqlite3.sqlite3_close_v2(raw.FromAddr[sqlite3.Sqlite3](args.h_addr))
    }
    PopCallIo(slot)
    return args
}

/// Opens the database file at path for reading and writing, and creates it
/// when it is missing; "" or ":memory:" opens a database in memory. Fails
/// with Sqlite(14) (SQLITE_CANTOPEN) for a path that holds a NUL byte or
/// a file that cannot be opened, Canceled in a cancelled scope, and with
/// sqlite's code otherwise.
///
/// Every file, sync, lock, clock, sleep and randomness operation goes through
/// io: on a native Io, blocking disk work executes on runtime.Blocking pool
/// threads off the M:N carriers; under std.sim, the database lives on the
/// simulated disk with deterministic crash-recovery semantics. The path is
/// copied with a NUL into a; sqlite allocates the connection through std.libc.
export Open(a: &Arena, io: Io, path: str): Error!Db {
    return try OpenWith(a, io, path, sqlite3.SqliteOpenReadwrite | sqlite3.SqliteOpenCreate)
}

/// Opens the existing database file at path for reading only
/// (SQLITE_OPEN_READONLY): no statement on the connection can write the
/// file, whatever PRAGMA it runs. Fails as Open does, and with Sqlite(14)
/// (SQLITE_CANTOPEN) when the file does not exist.
export OpenReadOnly(a: &Arena, io: Io, path: str): Error!Db {
    return try OpenWith(a, io, path, sqlite3.SqliteOpenReadonly)
}

// OpenWith opens path with sqlite3_open_v2 flags.
OpenWith(a: &Arena, io: Io, path: str, flags: i32): Error!Db {
    if HasNul(path) {
        fail Sqlite(code: CodeCantOpen)
    }
    buf := try a.Slice[u8](path.Len() + 1)
    var path_addr: uint = 0
    unsafe "buf holds path and a trailing NUL byte" {
        raw.Copy(raw.DataMut(buf), raw.StrData(path), path.Len())
        raw.Write(raw.Offset(raw.DataMut(buf), path.Len()), 0)
        path_addr = raw.Addr(raw.DataMut(buf))
    }
    try Initialize()
    w := WatchNew(io)
    if raw.IsNull(w) {
        fail OutOfMemory
    }
    args := OpenJobArgs(io: io, path_addr: path_addr, flags: flags, h_addr: 0, rc: 0)
    var res := args
    if SingleThreadMode() {
        g := LockMutex(&Big, io) else e {
            WatchDrop(w)
            fail e
        }
        res = runtime.Blocking(io, args, OpenJob) else e {
            g.Unlock()
            WatchDrop(w)
            fail e
        }
        g.Unlock()
    } else {
        res = runtime.Blocking(io, args, OpenJob) else e {
            WatchDrop(w)
            fail e
        }
    }
    if res.rc != sqlite3.SqliteOk {
        WatchDrop(w)
        fail Fail(res.rc)
    }
    unsafe "res.h_addr is a live sqlite3 handle opened by OpenJob, not yet shared" {
        h := raw.FromAddr[sqlite3.Sqlite3](res.h_addr)
        WatchInstall(h, w)
        return Db(h: h, mu: Mutex[u8].New(0), io: io, cache: raw.Null[StmtCache](), strict: raw.Null[StrictGate](), watch: w)
    }
}

/// Compiles the first statement of sql. Fails with Misuse when sql holds
/// no statement, Sqlite(18) (SQLITE_TOOBIG) past 2^31 - 2 bytes, Canceled
/// in a cancelled scope, and with sqlite's code for a syntax or schema
/// error. O(len(sql)) to parse. a is reserved for the statement's own
/// copies; sqlite allocates the statement through std.libc.
export Db.Prepare(&self, a: &Arena, io: Io, sql: str): Error!Stmt from self, a {
    if sql.Len() > MaxSqlBytes {
        fail Sqlite(code: CodeTooBig)
    }
    g := try self.Lock(io)
    var sql_addr: uint = 0
    unsafe "sql bytes stay live in Prepare's frame until Blocking returns" {
        sql_addr = raw.Addr(raw.StrData(sql))
    }
    args := PrepareJobArgs(io: io, h_addr: raw.Addr(self.h), sql_addr: sql_addr, sql_len: Trunc[i32](sql.Len()), gate_addr: 0, stmt_addr: 0, rc: 0)
    res := runtime.Blocking(io, args, PrepareJob) else e {
        g.Unlock()
        fail e
    }
    g.Unlock()
    if res.rc != sqlite3.SqliteOk {
        fail Fail(res.rc)
    }
    if res.stmt_addr == 0 {
        fail Misuse
    }
    unsafe "res.stmt_addr is a live sqlite3_stmt prepared by PrepareJob" {
        return Stmt(s: raw.FromAddr[sqlite3.Sqlite3Stmt](res.stmt_addr), db: raw.Of(self), io: io, cached: 0)
    }
}

/// Runs every statement of sql, discarding rows. Fails as Prepare and Step
/// do, at the first statement that fails; the statements before it have
/// run. Each statement is one step for Db.Interrupt and the connection's
/// limits. The connection lock is taken once per statement, so another task
/// may run between two. Runs on runtime.Blocking on native Ios and allocates
/// nothing in Mk.
export Db.Exec(&self, io: Io, sql: str): Error!void {
    if sql.Len() > MaxSqlBytes {
        fail Sqlite(code: CodeTooBig)
    }
    var sql_addr: uint = 0
    unsafe "sql bytes stay live in Exec's frame until Blocking returns" {
        sql_addr = raw.Addr(raw.StrData(sql))
    }
    var off := 0
    for off < sql.Len() {
        g := try self.Lock(io)
        args := ExecJobArgs(io: io, h_addr: raw.Addr(self.h), sql_addr: sql_addr, sql_len: sql.Len(), off: off, next_off: sql.Len(), rc: 0)
        WatchArm(raw.Of(self), io)
        res := runtime.Blocking(io, args, ExecJob) else e {
            WatchDisarm(raw.Of(self))
            g.Unlock()
            fail e
        }
        WatchDisarm(raw.Of(self))
        g.Unlock()
        if res.rc != sqlite3.SqliteOk {
            fail Fail(res.rc)
        }
        off = res.next_off
    }
}

/// Begins a deferred transaction (BEGIN). Fails as Exec does.
export Db.Begin(&self, io: Io): Error!void {
    try self.ExecCached(io, "BEGIN")
}

/// Begins an immediate write transaction (BEGIN IMMEDIATE), acquiring the
/// write lock up front so concurrent writers serialize cleanly under WAL.
/// Fails as Exec does.
export Db.BeginImmediate(&self, io: Io): Error!void {
    try self.ExecCached(io, "BEGIN IMMEDIATE")
}

/// Commits the active transaction (COMMIT). Fails as Exec does.
export Db.Commit(&self, io: Io): Error!void {
    try self.ExecCached(io, "COMMIT")
}

/// Rolls back the active transaction (ROLLBACK). Fails as Exec does.
export Db.Rollback(&self, io: Io): Error!void {
    try self.ExecCached(io, "ROLLBACK")
}

/// Sets SQLite's busy timeout in milliseconds (0 or less disables waiting).
/// While another connection holds a conflicting lock, SQLite sleeps through
/// the VFS (on the blocking pool thread natively, or virtual time under
/// std.sim) up to millis before returning Busy. Fails with Canceled in a
/// cancelled scope, or sqlite's error code.
export Db.SetBusyTimeout(&self, io: Io, millis: i32): Error!void {
    g := try self.Lock(io)
    ms := if millis < 0 { i32(0) } else { millis }
    var rc: i32 = 0
    unsafe "self.h is open and under the connection lock" {
        rc = sqlite3.sqlite3_busy_timeout(self.h, ms)
        if rc != sqlite3.SqliteOk {
            rc = sqlite3.sqlite3_extended_errcode(self.h)
        }
    }
    g.Unlock()
    if rc != sqlite3.SqliteOk {
        fail Fail(rc)
    }
}

/// Configures this connection for WAL mode with PRAGMA journal_mode=WAL,
/// PRAGMA synchronous=sync and PRAGMA foreign_keys=ON. Fails as Exec does.
export Db.EnableWal(&self, io: Io, sync: SyncMode): Error!void {
    sql := match sync {
        .Off { "PRAGMA journal_mode=WAL; PRAGMA synchronous=OFF; PRAGMA foreign_keys=ON;" }
        .Normal { "PRAGMA journal_mode=WAL; PRAGMA synchronous=NORMAL; PRAGMA foreign_keys=ON;" }
        .Full { "PRAGMA journal_mode=WAL; PRAGMA synchronous=FULL; PRAGMA foreign_keys=ON;" }
    }
    try self.Exec(io, sql)
}

/// Number of rows inserted, updated or deleted by the most recent DML
/// statement on this connection (sqlite3_changes64). O(1).
export Db.Changes(&self): i64 {
    g := self.Hold(self.io)
    var n: i64 = 0
    unsafe "self.h is open and under the connection lock" {
        n = sqlite3.sqlite3_changes64(self.h)
    }
    g.Unlock()
    return n
}

/// Rowid of the most recent successful INSERT into a rowid table on this
/// connection (sqlite3_last_insert_rowid). O(1).
export Db.LastInsertRowId(&self): i64 {
    g := self.Hold(self.io)
    var id: i64 = 0
    unsafe "self.h is open and under the connection lock" {
        id = sqlite3.sqlite3_last_insert_rowid(self.h)
    }
    g.Unlock()
    return id
}

/// Closes the connection, and rolls back a transaction it left open. It
/// cannot fail: no Stmt of the Db can still be open, since each borrows
/// it. On native Ios the close (including any WAL checkpoint) runs on
/// runtime.Blocking with cancellation masked so no carrier is stalled.
export Db.Close(self) {
    io := self.io
    h_addr := raw.Addr(self.h)
    g := self.Hold(io)
    // Kept statements first: sqlite3_close_v2 would only defer the close while they live.
    CacheFree(raw.Of(&self), io)
    args := CloseJobArgs(io: io.NoCancel(), h_addr: h_addr)
    if core.IsNative(io) {
        _ = runtime.Blocking(io.NoCancel(), args, CloseJob) else {
            CloseJob(args)
        }
    } else {
        _ = CloseJob(args)
    }
    // The authorizer's gate and the progress handler's Watch outlive the connection that read them.
    StrictGateFree(raw.Of(&self))
    WatchFree(raw.Of(&self))
    g.Unlock()
    unsafe "self.h has been closed and all borrows ended" {
        raw.Forget(self)
    }
}

// Code turns a call's result into the connection's extended code; the
// caller holds the connection lock.
Code(db: *Db, rc: i32): i32 {
    if rc == sqlite3.SqliteOk {
        return rc
    }
    unsafe "db is live by the Stmt's loan and its connection lock is held" {
        c := sqlite3.sqlite3_extended_errcode((*db).h)
        if c == sqlite3.SqliteOk {
            return rc
        }
        return c
    }
}

// Stmt.LockDb acquires the owning Db's lock with cancellation.
Stmt.LockDb(&self, io: Io): Canceled!Guard[u8] from self {
    unsafe "self.db is live by the Stmt's loan" {
        return try (*self.db).Lock(io)
    }
}

// Stmt.HoldDb acquires the owning Db's lock without cancellation.
Stmt.HoldDb(&self): Guard[u8] from self {
    unsafe "self.db is live by the Stmt's loan" {
        return (*self.db).Hold(self.io)
    }
}

/// Binds parameter i (from 1, as ?1 in the SQL) to SQL NULL. Fails with
/// Sqlite(25) (SQLITE_RANGE) for an i out of range. O(1).
export Stmt.BindNull(mut self, i: int): Error!void {
    if i < MinBindIndex || i > MaxBindIndex {
        fail Sqlite(code: CodeRange)
    }
    var rc: i32 = 0
    g := self.HoldDb()
    unsafe "self.db is live by the loan" {
        rc = Code(self.db, sqlite3.sqlite3_bind_null(self.s, Trunc[i32](i)))
    }
    g.Unlock()
    if rc != sqlite3.SqliteOk {
        fail Fail(rc)
    }
}

/// Binds parameter i (from 1, as ?1 in the SQL) to v. Fails with
/// Sqlite(25) (SQLITE_RANGE) for an i out of range. O(1).
export Stmt.BindInt(mut self, i: int, v: i64): Error!void {
    if i < MinBindIndex || i > MaxBindIndex {
        fail Sqlite(code: CodeRange)
    }
    var rc: i32 = 0
    g := self.HoldDb()
    unsafe "self.db is live by the loan" {
        rc = Code(self.db, sqlite3.sqlite3_bind_int64(self.s, Trunc[i32](i), v))
    }
    g.Unlock()
    if rc != sqlite3.SqliteOk {
        fail Fail(rc)
    }
}

/// Binds parameter i (from 1, as ?1 in the SQL) to the 64-bit float v.
/// Fails with Sqlite(25) (SQLITE_RANGE) for an i out of range. O(1).
export Stmt.BindFloat(mut self, i: int, v: f64): Error!void {
    if i < MinBindIndex || i > MaxBindIndex {
        fail Sqlite(code: CodeRange)
    }
    var rc: i32 = 0
    g := self.HoldDb()
    unsafe "self.db is live by the loan" {
        rc = Code(self.db, sqlite3.sqlite3_bind_double(self.s, Trunc[i32](i), v))
    }
    g.Unlock()
    if rc != sqlite3.SqliteOk {
        fail Fail(rc)
    }
}

/// Binds parameter i (from 1) to a copy of s, so s need not outlive the
/// statement. Fails with Sqlite(25) for an i out of range and Sqlite(18)
/// past 2^31 - 2 bytes. O(len(s)); sqlite copies s through std.libc.
export Stmt.BindText(mut self, i: int, s: str): Error!void {
    if i < MinBindIndex || i > MaxBindIndex {
        fail Sqlite(code: CodeRange)
    }
    if s.Len() > MaxSqlBytes {
        fail Sqlite(code: CodeTooBig)
    }
    var empty: u8 = 0
    var rc: i32 = 0
    g := self.HoldDb()
    unsafe "self.db is live by the loan; sqlite copies s before it returns" {
        ptr := if s.Len() == 0 { raw.Of(&empty) } else { raw.StrData(s) }
        rc = Code(self.db, sqlite3_bind_text(self.s, Trunc[i32](i), ptr, Trunc[i32](s.Len()), raw.FromAddr[u8](TransientAddr)))
    }
    g.Unlock()
    if rc != sqlite3.SqliteOk {
        fail Fail(rc)
    }
}

/// Binds parameter i (from 1) to a copy of data (including embedded NUL bytes
/// and empty zero-length blobs, distinct from NULL), so data need not outlive
/// the statement. Fails with Sqlite(25) for an i out of range and Sqlite(18)
/// past 2^31 - 2 bytes. O(len(data)); sqlite copies data through std.libc.
export Stmt.BindBlob(mut self, i: int, data: []u8): Error!void {
    if i < MinBindIndex || i > MaxBindIndex {
        fail Sqlite(code: CodeRange)
    }
    if data.Len() > MaxSqlBytes {
        fail Sqlite(code: CodeTooBig)
    }
    var empty: u8 = 0
    var rc: i32 = 0
    g := self.HoldDb()
    unsafe "self.db is live by the loan; sqlite copies data before it returns" {
        ptr := if data.Len() == 0 { raw.Of(&empty) } else { raw.Data(data) }
        rc = Code(self.db, sqlite3_bind_blob(self.s, Trunc[i32](i), ptr, Trunc[i32](data.Len()), raw.FromAddr[u8](TransientAddr)))
    }
    g.Unlock()
    if rc != sqlite3.SqliteOk {
        fail Fail(rc)
    }
}

/// Resets every bound parameter of the statement back to SQL NULL. O(params).
export Stmt.ClearBindings(mut self) {
    g := self.HoldDb()
    unsafe "self.db is live by the loan" {
        _ = sqlite3.sqlite3_clear_bindings(self.s)
    }
    g.Unlock()
}

/// Runs the statement to its next row: true with a row, false when done.
/// Fails with Busy when another connection holds a lock it needs,
/// Canceled in a cancelled scope or while waiting for the connection lock or
/// blocking pool, Interrupted when Db.Interrupt or the connection's time or
/// instruction limit stops the running step, and with sqlite's code
/// otherwise. On native Ios the step executes on runtime.Blocking off the
/// M:N carriers.
export Stmt.Step(mut self, io: Io): Error!bool {
    g := try self.LockDb(io)
    var h_addr: uint = 0
    unsafe "self.db is live by the loan" {
        h_addr = raw.Addr((*self.db).h)
    }
    args := StepJobArgs(io: io, h_addr: h_addr, s_addr: raw.Addr(self.s), rc: 0)
    WatchArm(self.db, io)
    res := runtime.Blocking(io, args, StepJob) else e {
        WatchDisarm(self.db)
        g.Unlock()
        fail e
    }
    WatchDisarm(self.db)
    g.Unlock()
    if res.rc == sqlite3.SqliteRow {
        return true
    }
    if res.rc == sqlite3.SqliteDone {
        return false
    }
    fail Fail(res.rc)
}

/// Number of result columns returned by the prepared statement (0 for
/// statements that return no rows); before the first Step of a statement
/// kept by PrepareCached, the count of its previous compile (see ColumnName).
/// O(1).
export Stmt.ColumnCount(&self): int {
    var n: i32 = 0
    g := self.HoldDb()
    unsafe "self.db is live by the loan" {
        n = sqlite3.sqlite3_column_count(self.s)
    }
    g.Unlock()
    return int(n)
}

/// Name of result column col (from 0), or "" if col is out of range or has no
/// name. The slice borrows the statement and stays valid until the next Step
/// or Close. Before the first Step a statement kept by PrepareCached still
/// names its previous compile's columns: one whose schema changed recompiles
/// at that Step, so read names after it. O(len).
export Stmt.ColumnName(&self, col: int): str from self {
    if col < 0 || col > MaxBindIndex {
        return ""
    }
    var p := raw.Null[u8]()
    g := self.HoldDb()
    unsafe "self.db is live by the loan" {
        p = sqlite3.sqlite3_column_name(self.s, Trunc[i32](col))
    }
    g.Unlock()
    if raw.IsNull(p) {
        return ""
    }
    return CStr(p) else { "" }
}

/// Storage class of column col (from 0) in the current row: Int, Float, Text,
/// Blob or Null. Out-of-range columns or calls with no current row give Null.
/// O(1).
export Stmt.ColumnType(&self, col: int): ValueKind {
    if col < 0 || col > MaxBindIndex {
        return ValueKind.Null
    }
    var kind: i32 = ColNull
    g := self.HoldDb()
    unsafe "self.db is live by the loan" {
        kind = sqlite3.sqlite3_column_type(self.s, Trunc[i32](col))
    }
    g.Unlock()
    return match kind {
        ColInt { ValueKind.Int }
        ColFloat { ValueKind.Float }
        ColText { ValueKind.Text }
        ColBlob { ValueKind.Blob }
        _ { ValueKind.Null }
    }
}

/// Reports whether column col (from 0) of the current row is SQL NULL (or col
/// is out of range / no row is active). O(1).
export Stmt.IsNull(&self, col: int): bool {
    return self.ColumnType(col) == ValueKind.Null
}

/// Column col (from 0) of the current row as an integer, as sqlite
/// converts it; a NULL, a column past the end or no row gives 0. O(1).
export Stmt.Int(&self, col: int): i64 {
    if col < 0 || col > MaxBindIndex {
        return 0
    }
    var v: i64 = 0
    g := self.HoldDb()
    unsafe "self.db is live by the loan" {
        v = sqlite3.sqlite3_column_int64(self.s, Trunc[i32](col))
    }
    g.Unlock()
    return v
}

/// Column col (from 0) of the current row as a 64-bit float, as sqlite
/// converts it; a NULL, a column past the end or no row gives 0.0. O(1).
export Stmt.Float(&self, col: int): f64 {
    if col < 0 || col > MaxBindIndex {
        return 0.0
    }
    var v: f64 = 0.0
    g := self.HoldDb()
    unsafe "self.db is live by the loan" {
        v = sqlite3.sqlite3_column_double(self.s, Trunc[i32](col))
    }
    g.Unlock()
    return v
}

// ColumnRawBytes materializes column col into SQLite's Mem buffer using one
// canonical representation per SQLite storage class so simultaneous Str and
// Blob borrows on the same column never trigger NUL-termination or transcoding
// reallocations:
// - ColNull returns (null, 0).
// - ColBlob uses sqlite3_column_blob + sqlite3_column_bytes (expands zeroblob
//   once and never reallocates on subsequent Blob or Str calls).
// - ColText, ColInt, ColFloat use sqlite3_column_text + sqlite3_column_bytes
//   (materializes NUL-terminated UTF-8 once; repeat calls hit SQLite's fast
//   path without reallocating even on UTF-16 databases).
Stmt.ColumnRawBytes(&self, col: int): (p: *u8, n: i32) {
    if col < 0 || col > MaxBindIndex {
        return (p: raw.Null[u8](), n: 0)
    }
    var p := raw.Null[u8]()
    var n: i32 = 0
    g := self.HoldDb()
    unsafe "self.db is live by the loan" {
        c := Trunc[i32](col)
        kind := sqlite3.sqlite3_column_type(self.s, c)
        if kind == ColBlob {
            p = sqlite3_column_blob(self.s, c)
            n = sqlite3.sqlite3_column_bytes(self.s, c)
        } else if kind != ColNull {
            p = sqlite3.sqlite3_column_text(self.s, c)
            n = sqlite3.sqlite3_column_bytes(self.s, c)
        }
    }
    g.Unlock()
    return (p: p, n: n)
}

/// Column col (from 0) of the current row as text. The bytes are sqlite's
/// and stay valid until the next Step, Reset or Close; the compiler
/// enforces this, since the result borrows the Stmt; Step and Reset take
/// it mut and Close ends it. Copy the text into an arena to keep it
/// longer. A NULL, a column past the end, no row, or text that is not
/// UTF-8 gives "". O(len).
export Stmt.Str(&self, col: int): str from self {
    (p: p, n: n) := self.ColumnRawBytes(col)
    if raw.IsNull(p) || n <= 0 {
        return ""
    }
    unsafe "p holds n bytes until the next Step, Reset or Close, all of which take self mut" {
        return str.From(raw.Slice(p, int(n))) else {
            return ""
        }
    }
}

/// Column col (from 0) of the current row as raw bytes. The slice borrows the
/// Stmt and stays valid until the next Step, Reset or Close; copy it into an
/// arena to keep it longer. A NULL, empty blob, column past the end or no row
/// gives an empty slice (use IsNull or ColumnType to distinguish NULL from an
/// empty blob). O(1) after SQLite materializes the column.
export Stmt.Blob(&self, col: int): []u8 from self {
    (p: p, n: n) := self.ColumnRawBytes(col)
    if raw.IsNull(p) || n <= 0 {
        return "".AsBytes()
    }
    unsafe "p holds n bytes until the next Step, Reset or Close, all of which take self mut" {
        return raw.Slice(p, int(n))
    }
}

/// Rewinds the statement to run again; the bindings stay. O(1). It cannot
/// fail.
export Stmt.Reset(mut self) {
    g := self.HoldDb()
    call := PushCallIo(self.io.NoCancel())
    unsafe "self.db is live by the loan" {
        _ = sqlite3.sqlite3_reset(self.s)
    }
    PopCallIo(call)
    g.Unlock()
}

/// Finalizes the statement and ends its loan on the Db. A statement from
/// PrepareCached or PrepareStrictCached is instead reset (its read
/// transaction ends) with its bindings cleared and given back to the Db's
/// cache. It cannot fail.
export Stmt.Close(self) {
    g := self.HoldDb()
    slot := PushCallIo(self.io.NoCancel())
    unsafe "self.db is live by the loan" {
        if self.cached != 0 {
            _ = sqlite3.sqlite3_reset(self.s)
            _ = sqlite3.sqlite3_clear_bindings(self.s)
            CacheRelease(self.db, self.cached - 1)
        } else {
            _ = sqlite3.sqlite3_finalize(self.s)
        }
    }
    PopCallIo(slot)
    g.Unlock()
    unsafe "self.s has been finalized" {
        raw.Forget(self)
    }
}
