// Why: concurrent WAL pooling, full SQLite value types and metadata, and
// deterministic std.sim ACID crash recovery must all be verified end-to-end on
// both Windows and Linux.
// What: TestStdSqlite_WalConcurrency, TestStdSqlite_TypesAndMetadata,
// TestStdSqlite_SimAcid, TestStdSqlite_WalBuildLinux, and
// TestStdSqlite_WalLinux.
// How: builds and runs Mk programs against the SQLite amalgamation compiled
// with SQLITE_THREADSAFE=2 at dev and release, asserting concurrent WAL
// consistency, type/metadata round-trips, bit-identical seeded simulation DBs,
// and crash-recovery integrity without touching real files under std.sim.

package std

import (
	"os"
	"path/filepath"
	"runtime"
	"strings"
	"testing"
)

const walConcurrencyProgram = `import std.atomic
import std.db.sqlite
import std.fs

const TotalWrites: i64 = 400
const ReaderWorkers: int = 8
const ReadsPerWorker: int = 400

WriterTask(pool: &sqlite.WalPool, heap: &Heap, io: Io, done: &atomic.AtomicInt, errs: &atomic.AtomicInt) {
    var arena := Arena.New(heap) else {
        _ = errs.Add(1)
        done.Store(1)
        return
    }
    defer arena.Free()
    var i: i64 = 1
    for i <= TotalWrites {
        arena.Reset()
        conn := pool.Writer(io) else {
            _ = errs.Add(1)
            break
        }
        db := conn.Db()
        db.BeginImmediate(io) else {
            conn.Release()
            _ = errs.Add(1)
            break
        }
        var ins := db.Prepare(&arena, io, "INSERT INTO items(id, val, tag) VALUES (?1, ?2, ?3)") else {
            db.Rollback(io) else {}
            conn.Release()
            _ = errs.Add(1)
            break
        }
        ins.BindInt(1, i) else {
            ins.Close()
            db.Rollback(io) else {}
            conn.Release()
            _ = errs.Add(1)
            break
        }
        ins.BindInt(2, i) else {
            ins.Close()
            db.Rollback(io) else {}
            conn.Release()
            _ = errs.Add(1)
            break
        }
        ins.BindText(3, "committed") else {
            ins.Close()
            db.Rollback(io) else {}
            conn.Release()
            _ = errs.Add(1)
            break
        }
        _ = ins.Step(io) else {
            ins.Close()
            db.Rollback(io) else {}
            conn.Release()
            _ = errs.Add(1)
            break
        }
        ins.Close()
        db.Commit(io) else {
            db.Rollback(io) else {}
            conn.Release()
            _ = errs.Add(1)
            break
        }
        // Every 20th write, run and roll back a phantom row that readers must never see.
        if i % 20 == 0 {
            db.BeginImmediate(io) else {
                conn.Release()
                _ = errs.Add(1)
                break
            }
            db.Exec(io, "INSERT INTO items(id, val, tag) VALUES (999999, 999999, 'phantom')") else {
                db.Rollback(io) else {}
                conn.Release()
                _ = errs.Add(1)
                break
            }
            db.Rollback(io) else {
                conn.Release()
                _ = errs.Add(1)
                break
            }
        }
        conn.Release()
        i += 1
    }
    done.Store(1)
}

ReaderTask(pool: &sqlite.WalPool, heap: &Heap, io: Io, total_reads: &atomic.AtomicInt, errs: &atomic.AtomicInt) {
    var arena := Arena.New(heap) else {
        _ = errs.Add(1)
        return
    }
    defer arena.Free()
    var prev_count: i64 = 0
    for _ in 0..ReadsPerWorker {
        arena.Reset()
        conn := pool.Reader(io) else {
            _ = errs.Add(1)
            return
        }
        db := conn.Db()
        var st := db.Prepare(&arena, io, "SELECT count(*), coalesce(sum(val), 0), count(CASE WHEN tag = 'phantom' THEN 1 END) FROM items") else {
            conn.Release()
            _ = errs.Add(1)
            return
        }
        has_row := st.Step(io) else {
            st.Close()
            conn.Release()
            _ = errs.Add(1)
            return
        }
        if !has_row {
            st.Close()
            conn.Release()
            _ = errs.Add(1)
            return
        }
        cnt := st.Int(0)
        sum := st.Int(1)
        phantoms := st.Int(2)
        st.Close()
        conn.Release()
        // Snapshot isolation: count is monotonic, sum == cnt*(cnt+1)/2, zero phantoms.
        if cnt < prev_count || sum != cnt * (cnt + 1) / 2 || phantoms != 0 {
            _ = errs.Add(1)
            return
        }
        prev_count = cnt
        _ = total_reads.Add(1)
        if cnt < TotalWrites {
            io.Yield() else {}
        }
    }
}

CheckMemRejected(h: &Heap, a: &Arena, io: Io): bool {
    var o0 := sqlite.DefaultWalOptions
    p := sqlite.WalPool.Open(h, a, io, ":memory:", &o0) else e {
        return match e {
            sqlite.Misuse { true }
            _ { false }
        }
    }
    p.Close()
    return false
}

SetupWalSchema(pool: &sqlite.WalPool, a: &Arena, io: Io): sqlite.Error!str from a {
    w := try pool.Writer(io)
    defer w.Release()
    db := w.Db()
    var jm := try db.Prepare(a, io, "PRAGMA journal_mode")
    defer jm.Close()
    _ = try jm.Step(io)
    mode := try a.Dup(jm.Str(0))
    try db.Exec(io, "CREATE TABLE items(id INTEGER PRIMARY KEY, val INTEGER NOT NULL, tag TEXT NOT NULL)")
    return mode
}

CheckReaderQueryOnly(pool: &sqlite.WalPool, io: Io): sqlite.Error!bool {
    rc := try pool.Reader(io)
    defer rc.Release()
    rc.Db().Exec(io, "INSERT INTO items VALUES (1, 1, 'bad')") else e {
        return match e {
            sqlite.Sqlite(code) { (code & 0xFF) == 8 }
            _ { false }
        }
    }
    return false
}

QueryPoolTotals(pool: &sqlite.WalPool, a: &Arena, io: Io): sqlite.Error!(cnt: i64, sum: i64) {
    rc := try pool.Reader(io)
    defer rc.Release()
    var st := try rc.Db().Prepare(a, io, "SELECT count(*), sum(val) FROM items")
    defer st.Close()
    _ = try st.Step(io)
    return (cnt: st.Int(0), sum: st.Int(1))
}

RunWalPoolPhase(sys: &System, mem_rejected: bool): sqlite.Error|WriteError!(ro: bool, errs: i64, reads: i64, cnt: i64, sum: i64) {
    var opts := sqlite.DefaultWalOptions
    opts.readers = ReaderWorkers
    opts.sync = sqlite.SyncMode.Normal
    opts.busy_timeout_ms = 5000
    opts.foreign_keys = true
    pool := try sqlite.WalPool.Open(sys.heap, sys.arena, sys.io, "wal_conc.db", &opts)
    defer pool.Close()
    mode := try SetupWalSchema(&pool, sys.arena, sys.io)
    try sys.Print("mode {m} mem_rejected {r}\n", (m: mode, r: mem_rejected))
    ro_enforced := try CheckReaderQueryOnly(&pool, sys.io)
    done := atomic.AtomicInt.New(0)
    errs := atomic.AtomicInt.New(0)
    total_reads := atomic.AtomicInt.New(0)
    scope s := sys.io.Scope() {
        s.go WriterTask(&pool, sys.heap, sys.io, &done, &errs)
        for _ in 0..ReaderWorkers {
            s.go ReaderTask(&pool, sys.heap, sys.io, &total_reads, &errs)
        }
    }
    totals := try QueryPoolTotals(&pool, sys.arena, sys.io)
    return (ro: ro_enforced, errs: errs.Load(), reads: total_reads.Load(), cnt: totals.cnt, sum: totals.sum)
}

export Main(sys: &System): sqlite.Error|WriteError!void {
    fs.Remove(sys.io, "wal_conc.db") else {}
    fs.Remove(sys.io, "wal_conc.db-wal") else {}
    mem_rejected := CheckMemRejected(sys.heap, sys.arena, sys.io)
    res := try RunWalPoolPhase(sys, mem_rejected)
    // Reopen fresh connection and verify integrity_check + durability.
    re := try sqlite.Open(sys.arena, sys.io, "wal_conc.db")
    defer re.Close()
    var ic := try re.Prepare(sys.arena, sys.io, "PRAGMA integrity_check")
    defer ic.Close()
    _ = try ic.Step(sys.io)
    var st2 := try re.Prepare(sys.arena, sys.io, "SELECT count(*), sum(val) FROM items")
    defer st2.Close()
    _ = try st2.Step(sys.io)
    try sys.Print("ro {ro} errs {e} reads {rd} final {fc}/{fs} reopen {rc}/{rs} integrity {ic}\n", (
        ro: res.ro,
        e: res.errs,
        rd: res.reads,
        fc: res.cnt,
        fs: res.sum,
        rc: st2.Int(0),
        rs: st2.Int(1),
        ic: ic.Str(0),
    ))
}
`

const walConcurrencyWant = "mode wal mem_rejected true\nro true errs 0 reads 3200 final 400/80200 reopen 400/80200 integrity ok\n"

const typesMetadataProgram = `import std.db.sqlite

KindName(k: sqlite.ValueKind): str {
    return match k {
        .Int { "int" }
        .Float { "float" }
        .Text { "text" }
        .Blob { "blob" }
        .Null { "null" }
    }
}

export Main(sys: &System): sqlite.Error|WriteError!void {
    db := try sqlite.Open(sys.arena, sys.io, ":memory:")
    defer db.Close()
    try db.Exec(sys.io, "CREATE TABLE vals(id INTEGER PRIMARY KEY, c_null ANY, c_int INTEGER, c_float REAL, c_text TEXT, c_blob BLOB)")

    // Row 1: full round-trip of Null, i64.Max, pi, UTF-8 text with emoji, binary blob with NUL bytes.
    var ins := try db.Prepare(sys.arena, sys.io, "INSERT INTO vals(c_null, c_int, c_float, c_text, c_blob) VALUES (?1, ?2, ?3, ?4, ?5)")
    defer ins.Close()
    Assert(ins.ColumnCount() == 0)
    try ins.BindNull(1)
    try ins.BindInt(2, 9223372036854775807)
    try ins.BindFloat(3, 3.141592653589793)
    try ins.BindText(4, "café 🚀")
    bin: [7]u8 = [0x00, 0x01, 0x00, 0xFF, 0x7F, 0x00, 0x42]
    try ins.BindBlob(5, bin[..])
    _ = try ins.Step(sys.io)
    id1 := db.LastInsertRowId()
    ch1 := db.Changes()

    // Row 2: i64.Min, negative float, empty text (not NULL!), empty blob (not NULL!).
    ins.Reset()
    ins.ClearBindings()
    try ins.BindInt(2, -9223372036854775807 - 1)
    try ins.BindFloat(3, -0.5)
    try ins.BindText(4, "")
    empty_blob: [0]u8 = []
    try ins.BindBlob(5, empty_blob[..])
    _ = try ins.Step(sys.io)
    id2 := db.LastInsertRowId()

    // Verify Begin + Commit and BeginImmediate + Rollback + Changes.
    try db.Begin(sys.io)
    try db.Exec(sys.io, "INSERT INTO vals(id, c_int) VALUES (100, 77), (101, 88)")
    ch_multi := db.Changes()
    id_last := db.LastInsertRowId()
    try db.Commit(sys.io)

    try db.BeginImmediate(sys.io)
    try db.Exec(sys.io, "DELETE FROM vals WHERE id >= 100")
    ch_del := db.Changes()
    try db.Rollback(sys.io)

    // Verify metadata and row 1 values.
    var q := try db.Prepare(sys.arena, sys.io, "SELECT c_null AS k_null, c_int AS k_int, c_float AS k_float, c_text AS k_text, c_blob AS k_blob FROM vals ORDER BY id")
    defer q.Close()
    cols := q.ColumnCount()
    try sys.Print("cols {n} names {n0},{n1},{n2},{n3},{n4} oob [{oob}]\n", (
        n: cols,
        n0: q.ColumnName(0),
        n1: q.ColumnName(1),
        n2: q.ColumnName(2),
        n3: q.ColumnName(3),
        n4: q.ColumnName(4),
        oob: q.ColumnName(9),
    ))
    Assert(try q.Step(sys.io))
    b1 := q.Blob(4)
    var b1_ok := b1.Len() == 7
    if b1_ok {
        for i in 0..7 {
            if b1[i] != bin[i] {
                b1_ok = false
            }
        }
    }
    f1 := q.Float(2)
    f1_ok := f1 > 3.14159265358979 && f1 < 3.14159265358980
    try sys.Print("r1 types {t0},{t1},{t2},{t3},{t4} null {nu} int {iv} float_ok {fo} text [{tx}] blob_ok {bo}\n", (
        t0: KindName(q.ColumnType(0)),
        t1: KindName(q.ColumnType(1)),
        t2: KindName(q.ColumnType(2)),
        t3: KindName(q.ColumnType(3)),
        t4: KindName(q.ColumnType(4)),
        nu: q.IsNull(0),
        iv: q.Int(1),
        fo: f1_ok,
        tx: q.Str(3),
        bo: b1_ok,
    ))

    // Verify row 2: ClearBindings -> col 0 NULL; i64.Min; -0.5; empty text is Text; empty blob is Blob!
    Assert(try q.Step(sys.io))
    try sys.Print("r2 types {t0},{t1},{t2},{t3},{t4} null0 {n0} null3 {n3} null4 {n4} int {iv} f_ok {fo} blen {bl}\n", (
        t0: KindName(q.ColumnType(0)),
        t1: KindName(q.ColumnType(1)),
        t2: KindName(q.ColumnType(2)),
        t3: KindName(q.ColumnType(3)),
        t4: KindName(q.ColumnType(4)),
        n0: q.IsNull(0),
        n3: q.IsNull(3),
        n4: q.IsNull(4),
        iv: q.Int(1),
        fo: q.Float(2) == -0.5,
        bl: q.Blob(4).Len(),
    ))

    // Verify rollback kept rows 100 and 101, and Changes/LastInsertRowId.
    var q2 := try db.Prepare(sys.arena, sys.io, "SELECT count(*) FROM vals")
    defer q2.Close()
    _ = try q2.Step(sys.io)

    // Verify VFS wall clock works: datetime('now') and unixepoch('now').
    var qt := try db.Prepare(sys.arena, sys.io, "SELECT datetime('now'), unixepoch('now')")
    defer qt.Close()
    _ = try qt.Step(sys.io)
    dt := qt.Str(0)
    ep := qt.Int(1)
    try sys.Print("ids {i1},{i2},{il} ch {c1},{cm},{cd} total {tot} clock_ok {ck}\n", (
        i1: id1,
        i2: id2,
        il: id_last,
        c1: ch1,
        cm: ch_multi,
        cd: ch_del,
        tot: q2.Int(0),
        ck: dt.Len() == 19 && ep > 1700000000,
    ))
}
`

const typesMetadataWant = "cols 5 names k_null,k_int,k_float,k_text,k_blob oob []\n" +
	"r1 types null,int,float,text,blob null true int 9223372036854775807 float_ok true text [café 🚀] blob_ok true\n" +
	"r2 types null,int,float,text,blob null0 true null3 false null4 false int -9223372036854775808 f_ok true blen 0\n" +
	"ids 1,2,101 ch 1,2,2 total 4 clock_ok true\n"

const simAcidProgram = `import std.db.sqlite
import std.fs
import std.sim

PopulateDeterministic(a: &Arena, io: Io): sqlite.Error!(rnd: str, now: str) from a {
    db := try sqlite.Open(a, io, "det.db")
    defer db.Close()
    try db.EnableWal(io, sqlite.SyncMode.Full)
    try db.Exec(io, "CREATE TABLE log(id INTEGER PRIMARY KEY, rnd TEXT NOT NULL, ts TEXT NOT NULL)")
    var ins := try db.Prepare(a, io, "INSERT INTO log(id, rnd, ts) VALUES (?1, hex(randomblob(16)), datetime('now'))")
    defer ins.Close()
    for i in 1..21 {
        ins.Reset()
        try ins.BindInt(1, i64(i))
        _ = try ins.Step(io)
    }
    var q := try db.Prepare(a, io, "SELECT rnd, ts FROM log WHERE id = 17")
    defer q.Close()
    _ = try q.Step(io)
    rnd := try a.Dup(q.Str(0))
    now := try a.Dup(q.Str(1))
    return (rnd: rnd, now: now)
}

RunDeterministic(a: &Arena, seed: u64): sqlite.Error|fs.Error|OutOfMemory!(db: []u8, rnd: str, now: str) from a {
    var sm := try sim.Sim.New(a, seed)
    defer sm.Free()
    io := sm.Io()
    res := try PopulateDeterministic(a, io)
    raw_db := try fs.ReadBytes(a, io, "det.db")
    return (db: raw_db, rnd: res.rnd, now: res.now)
}

BytesEqual(a: []u8, b: []u8): bool {
    if a.Len() != b.Len() {
        return false
    }
    for i in 0..a.Len() {
        if a[i] != b[i] {
            return false
        }
    }
    return true
}

InsertLedgerRow(db: &sqlite.Db, a: &Arena, io: Io, id: i64, amt: i64): sqlite.Error!void {
    try db.BeginImmediate(io)
    var st := try db.Prepare(a, io, "INSERT INTO ledger(id, amt, pad) VALUES (?1, ?2, hex(zeroblob(128)))")
    defer st.Close()
    try st.BindInt(1, id)
    try st.BindInt(2, amt)
    _ = try st.Step(io)
    try db.Commit(io)
}

WriteAndCutPower(a: &Arena, sm: mut sim.Sim, path: str, wal: bool): sqlite.Error!Io {
    io := sm.Io()
    db := try sqlite.Open(a, io, path)
    defer db.Close()
    if wal {
        try db.EnableWal(io, sqlite.SyncMode.Full)
    } else {
        try db.Exec(io, "PRAGMA synchronous=FULL; PRAGMA journal_mode=DELETE;")
    }
    try db.Exec(io, "CREATE TABLE ledger(id INTEGER PRIMARY KEY, amt INTEGER NOT NULL, pad TEXT NOT NULL)")
    for i in 1..26 {
        try InsertLedgerRow(&db, a, io, i64(i), i64(i * 10))
    }
    // Uncommitted transaction writing many pages before simulated power cut.
    try db.BeginImmediate(io)
    try db.Exec(io, "WITH RECURSIVE c(x) AS (SELECT 100 UNION ALL SELECT x + 1 FROM c WHERE x < 250) INSERT INTO ledger(id, amt, pad) SELECT x, 9999, hex(zeroblob(512)) FROM c")
    // Simulated power loss BEFORE defer db.Close() runs!
    return sm.Restart()
}

CheckPowerLoss(a: &Arena, wal: bool): sqlite.Error|OutOfMemory!bool {
    var sm := try sim.Sim.New(a, if wal { 42 } else { 41 })
    defer sm.Free()
    path := if wal { "crash_wal.db" } else { "crash_del.db" }
    io2 := try WriteAndCutPower(a, mut sm, path, wal)
    // Reopen after reboot on io2 and verify ACID recovery.
    re := try sqlite.Open(a, io2, path)
    defer re.Close()
    var ic := try re.Prepare(a, io2, "PRAGMA integrity_check")
    defer ic.Close()
    _ = try ic.Step(io2)
    if ic.Str(0) != "ok" {
        return false
    }
    var q := try re.Prepare(a, io2, "SELECT count(*), sum(amt) FROM ledger")
    defer q.Close()
    _ = try q.Step(io2)
    if q.Int(0) != 25 || q.Int(1) != 3250 {
        return false
    }
    // Commit one more row after recovery to ensure DB remains writable and healthy.
    try re.BeginImmediate(io2)
    try re.Exec(io2, "INSERT INTO ledger(id, amt, pad) VALUES (26, 260, 'recovered')")
    try re.Commit(io2)
    var q2 := try re.Prepare(a, io2, "SELECT count(*), sum(amt) FROM ledger")
    defer q2.Close()
    _ = try q2.Step(io2)
    return q2.Int(0) == 26 && q2.Int(1) == 3510
}

InsertKvRow(db: &sqlite.Db, a: &Arena, io: Io, k: i64): sqlite.Error!void {
    try db.BeginImmediate(io)
    var st := try db.Prepare(a, io, "INSERT INTO kv(k, v) VALUES (?1, ?2)")
    defer st.Close()
    try st.BindInt(1, k)
    try st.BindInt(2, k * 7)
    _ = try st.Step(io)
    try db.Commit(io)
}

WriteUntilRandomCrash(a: &Arena, sm: mut sim.Sim): sqlite.Error!(io2: Io, last_committed: i64) {
    io := sm.Io()
    db := try sqlite.Open(a, io, "rand_wal.db")
    defer db.Close()
    try db.EnableWal(io, sqlite.SyncMode.Full)
    try db.Exec(io, "CREATE TABLE kv(k INTEGER PRIMARY KEY, v INTEGER NOT NULL)")
    for k in 0..10 {
        try InsertKvRow(&db, a, io, i64(k))
    }
    var last_committed: i64 = 9
    sm.CrashAfterRandomOps()
    var k: i64 = 10
    for k < 80 {
        InsertKvRow(&db, a, io, k) else {
            break
        }
        last_committed = k
        k += 1
    }
    io2 := sm.Restart()
    return (io2: io2, last_committed: last_committed)
}

CheckRandomCrashSeed(a: &Arena, seed: u64): sqlite.Error|OutOfMemory!bool {
    var sub := try a.Sub()
    defer sub.Free()
    var sm := try sim.Sim.New(&sub, seed)
    defer sm.Free()
    res := try WriteUntilRandomCrash(&sub, mut sm)
    io2 := res.io2
    last_committed := res.last_committed
    re := try sqlite.Open(&sub, io2, "rand_wal.db")
    defer re.Close()
    var ic := try re.Prepare(&sub, io2, "PRAGMA integrity_check")
    defer ic.Close()
    _ = try ic.Step(io2)
    if ic.Str(0) != "ok" {
        return false
    }
    var q := try re.Prepare(&sub, io2, "SELECT count(*), coalesce(sum(v), 0) FROM kv")
    defer q.Close()
    _ = try q.Step(io2)
    cnt := q.Int(0)
    sum := q.Int(1)
    // Every acknowledged commit (0..last_committed) MUST survive; at most one
    // in-flight commit whose fsync finished right before crash may also survive.
    if cnt < last_committed + 1 || cnt > last_committed + 2 {
        return false
    }
    want_sum := 7 * (cnt - 1) * cnt / 2
    return sum == want_sum
}

export Main(sys: &System): sqlite.Error|fs.Error|OutOfMemory|WriteError!void {
    r1 := try RunDeterministic(sys.arena, 1337)
    r2 := try RunDeterministic(sys.arena, 1337)
    r3 := try RunDeterministic(sys.arena, 9999)
    det_same := BytesEqual(r1.db, r2.db) && r1.rnd == r2.rnd && r1.now == r2.now && r1.db.Len() >= 4096
    det_diff := r1.rnd != r3.rnd
    del_ok := try CheckPowerLoss(sys.arena, false)
    wal_ok := try CheckPowerLoss(sys.arena, true)
    var rand_ok := 0
    for seed in 1..26 {
        ok := try CheckRandomCrashSeed(sys.arena, Cast[u64](seed))
        if ok {
            rand_ok += 1
        }
    }
    try sys.Print("det_same {ds} det_diff {dd} now {nw} del_crash {dc} wal_crash {wc} rand_seeds {rs}/25\n", (
        ds: det_same,
        dd: det_diff,
        nw: r1.now,
        dc: del_ok,
        wc: wal_ok,
        rs: rand_ok,
    ))
}
`

const simAcidWant = "det_same true det_diff true now 2026-01-01 00:00:00 del_crash true wal_crash true rand_seeds 25/25\n"

const walCacheSizeProgram = `
import std.db.sqlite
import std.fs

ReadCacheSize(db: &sqlite.Db, a: &Arena, io: Io): sqlite.Error!i64 {
    var st := try db.Prepare(a, io, "PRAGMA cache_size;")
    defer st.Close()
    _ = try st.Step(io)
    return st.Int(0)
}

ReadWriterCache(pool: &sqlite.WalPool, a: &Arena, io: Io): sqlite.Error!i64 {
    w := try pool.Writer(io)
    defer w.Release()
    return try ReadCacheSize(w.Db(), a, io)
}

ReadReaderCache(pool: &sqlite.WalPool, a: &Arena, io: Io): sqlite.Error!i64 {
    r := try pool.Reader(io)
    defer r.Release()
    return try ReadCacheSize(r.Db(), a, io)
}

export Main(sys: &System): sqlite.Error|WriteError!void {
    fs.Remove(sys.io, "wal_cache.db") else {}
    fs.Remove(sys.io, "wal_cache.db-wal") else {}
    var opts := sqlite.DefaultWalOptions
    opts.readers = 2
    opts.cache_size_kib = 2048
    opts.hardened = true
    pool := try sqlite.WalPool.Open(sys.heap, sys.arena, sys.io, "wal_cache.db", &opts)
    defer pool.Close()
    wc := try ReadWriterCache(&pool, sys.arena, sys.io)
    rc := try ReadReaderCache(&pool, sys.arena, sys.io)
    try sys.Print("writer {w} reader {r}\n", (w: wc, r: rc))
}
`

const walCacheSizeWant = "writer -2048 reader -2048\n"

// TestStdSqlite_WalCacheSize verifies WalOptions.cache_size_kib configures
// PRAGMA cache_size on both writer and reader connections even when hardened.
func TestStdSqlite_WalCacheSize(t *testing.T) {
	if runtime.GOOS != "windows" {
		t.Skip("the program is built for x86_64-windows")
	}
	r := newSqliteRoot(t, walCacheSizeProgram, true, "[]")
	if got := r.run(t); got != walCacheSizeWant {
		t.Errorf("wal cache_size:\ngot:\n%s\nwant:\n%s", got, walCacheSizeWant)
	}
}

// TestStdSqlite_WalConcurrency verifies 1 WAL writer + 8 concurrent WAL readers
// running over WalPool with zero Busy failures and snapshot consistency.
func TestStdSqlite_WalConcurrency(t *testing.T) {
	if runtime.GOOS != "windows" {
		t.Skip("the program is built for x86_64-windows")
	}
	for _, flags := range [][]string{nil, {"--release"}} {
		r := newSqliteRoot(t, walConcurrencyProgram, true, "[]")
		if got := r.run(t, flags...); got != walConcurrencyWant {
			t.Errorf("wal concurrency %v:\ngot:\n%s\nwant:\n%s", flags, got, walConcurrencyWant)
		}
	}
}

// TestStdSqlite_TypesAndMetadata verifies all SQLite value types, column
// metadata, Changes, LastInsertRowId, transaction helpers, and VFS wall clock.
func TestStdSqlite_TypesAndMetadata(t *testing.T) {
	if runtime.GOOS != "windows" {
		t.Skip("the program is built for x86_64-windows")
	}
	for _, flags := range [][]string{nil, {"--release"}} {
		r := newSqliteRoot(t, typesMetadataProgram, true, "[]")
		if got := r.run(t, flags...); got != typesMetadataWant {
			t.Errorf("types/metadata %v:\ngot:\n%s\nwant:\n%s", flags, got, typesMetadataWant)
		}
	}
}

// TestStdSqlite_SimAcid runs real SQLite transactions strictly over std.sim Io
// and verifies bit-identical seeded DBs, ACID power-loss recovery in both
// rollback-journal and WAL modes, randomized crash seeds, and zero host files.
func TestStdSqlite_SimAcid(t *testing.T) {
	if runtime.GOOS != "windows" {
		t.Skip("the program is built for x86_64-windows")
	}
	for _, flags := range [][]string{nil, {"--release"}} {
		r := newSqliteRoot(t, simAcidProgram, true, "[]")
		if got := r.run(t, flags...); got != simAcidWant {
			t.Errorf("sim acid %v:\ngot:\n%s\nwant:\n%s", flags, got, simAcidWant)
		}
		entries, err := os.ReadDir(r.pkg)
		if err != nil {
			t.Fatal(err)
		}
		for _, e := range entries {
			if strings.Contains(e.Name(), ".db") {
				t.Errorf("std.sim SQLite test leaked a host file %s in %s", e.Name(), filepath.ToSlash(r.pkg))
			}
		}
	}
}

// TestStdSqlite_WalBuildLinux cross-builds the WAL concurrency, types/metadata,
// and std.sim ACID programs for x86_64-linux without starting WSL.
func TestStdSqlite_WalBuildLinux(t *testing.T) {
	for _, flags := range [][]string{nil, {"--release"}} {
		buildSqliteLinux(t, walConcurrencyProgram, flags...)
		buildSqliteLinux(t, typesMetadataProgram, flags...)
		buildSqliteLinux(t, simAcidProgram, flags...)
	}
}

// TestStdSqlite_WalLinux runs the WAL concurrency, types/metadata, and std.sim
// ACID programs on Linux x86_64 inside WSL.
func TestStdSqlite_WalLinux(t *testing.T) {
	needWSL(t)
	cases := []struct {
		name, src, want string
	}{
		{"wal_concurrency", walConcurrencyProgram, walConcurrencyWant},
		{"types_metadata", typesMetadataProgram, typesMetadataWant},
		{"sim_acid", simAcidProgram, simAcidWant},
	}
	for _, flags := range [][]string{nil, {"--release"}} {
		for _, c := range cases {
			exe := buildSqliteLinux(t, c.src, flags...)
			out, stderr, code := runWSL(t, exe, nil)
			if code != 0 || out != c.want {
				t.Errorf("linux %s %v: exit %d\nstdout:\n%s\nstderr:\n%s\nwant:\n%s", c.name, flags, code, out, stderr, c.want)
			}
		}
	}
}
