// Why: a program that runs the same SQL text over and over (a request handler's query) pays SQLite's parse and
// code generation on every call when each call prepares and finalizes its statement, often more than the query
// itself costs.
//
// What: Db.PrepareCached and Db.PrepareStrictCached, which hand out a statement compiled once per connection and
// kept for the next call with the same text, the per-connection cache they keep (StmtCache): CacheTake,
// CachePut, CacheRelease and CacheFree, and Stmt.Recompiles, which counts SQLite's recompiles of a statement.
//
// How: each Db owns at most StmtCacheSlots compiled statements, allocated on first use and only touched under
// the connection lock. An entry holds a heap copy of its SQL text, whether it was compiled under PrepareStrict's
// authorizer (a statement compiled without it is never handed to a strict caller), and whether a Stmt has it
// out. A hit marks the entry busy and returns it; Stmt.Close resets it (ending its read transaction and
// releasing its WAL snapshot) and clears its bindings, so every exit path of its holder leaves it as freshly
// prepared, and marks it free. A miss compiles as Prepare or PrepareStrict does and keeps the statement in a
// free entry, or in place of the least recently used entry nobody has out (finalized first); when every entry
// is out the statement is not kept and Close finalizes it. sqlite3_prepare_v2 recompiles a kept statement by
// itself when the schema changes. Db.Close finalizes every kept statement before it closes the connection.

import c.sqlite3
import std.raw
import std.rt
import std.runtime

/// Statements one connection keeps compiled.
const StmtCacheSlots: int = 32
// FNV-1a 64-bit offset basis and prime, for the cache's text hash.
const CacheHashBasis: u64 = 0xCBF2_9CE4_8422_2325
const CacheHashPrime: u64 = 0x0000_0100_0000_01B3
// Mixed into the hash of a strict entry, so the two kinds of one text differ.
const CacheStrictSalt: u64 = 0x9E37_79B9_7F4A_7C15

/// One kept statement: free when sql is null.
struct StmtCacheEntry {
    stmt: *sqlite3.Sqlite3Stmt
    sql: *u8
    sql_len: int
    hash: u64
    strict: bool
    busy: bool
    tick: u64
}

/// A connection's kept statements, allocated on first use.
struct StmtCache {
    tick: u64
    entries: [StmtCacheSlots]StmtCacheEntry
}

// FreeCacheEntry is an entry that keeps nothing.
FreeCacheEntry(): StmtCacheEntry {
    return StmtCacheEntry(
        stmt: raw.Null[sqlite3.Sqlite3Stmt](),
        sql: raw.Null[u8](),
        sql_len: 0,
        hash: 0,
        strict: false,
        busy: false,
        tick: 0,
    )
}

// CacheHash hashes sql's bytes, salted for a strict entry.
CacheHash(sql: str, strict: bool): u64 {
    var h := CacheHashBasis
    for b in sql.AsBytes() {
        h = (h ^ u64(b)) *% CacheHashPrime
    }
    return if strict { h ^ CacheStrictSalt } else { h }
}

// CacheTake finds a free kept statement for (sql, strict), marks it busy and returns its index, or -1. The
// caller holds db's connection lock.
CacheTake(db: *Db, sql: str, hash: u64, strict: bool): int {
    unsafe "db is live and its connection lock is held, so its cache is this caller's alone" {
        c := (*db).cache
        if raw.IsNull(c) {
            return -1
        }
        sb := sql.AsBytes()
        for i in 0..StmtCacheSlots {
            e := raw.Of(&(*c).entries[i])
            if raw.IsNull((*e).sql) || (*e).busy || (*e).hash != hash || (*e).strict != strict || (*e).sql_len != sb.Len() {
                continue
            }
            kept := raw.Slice((*e).sql, (*e).sql_len)
            var same := true
            for j in 0..sb.Len() {
                if kept[j] != sb[j] {
                    same = false
                    break
                }
            }
            if !same {
                continue
            }
            (*c).tick += 1
            (*e).tick = (*c).tick
            (*e).busy = true
            return i
        }
    }
    return -1
}

// CachePut keeps stmt, compiled from (sql, strict), marked busy, and returns its index; -1 when every entry is
// out or memory runs out (stmt is then not kept). An evicted statement is finalized through io. The caller holds
// db's connection lock.
CachePut(db: *Db, io: Io, sql: str, hash: u64, strict: bool, stmt: *sqlite3.Sqlite3Stmt): int {
    c := CacheEnsure(db)
    if raw.IsNull(c) {
        return -1
    }
    unsafe "db is live and its connection lock is held, so its cache is this caller's alone" {
        var pick := -1
        for i in 0..StmtCacheSlots {
            e := raw.Of(&(*c).entries[i])
            if raw.IsNull((*e).sql) {
                pick = i
                break
            }
            if !(*e).busy && (pick < 0 || (*e).tick < (*c).entries[pick].tick) {
                pick = i
            }
        }
        if pick < 0 {
            return -1
        }
        n := sql.Len()
        // One extra byte so an empty text still owns a block (sql null marks a free entry).
        copy := rt.HeapAlloc(n + 1, 1)
        if raw.IsNull(copy) {
            return -1
        }
        sb := sql.AsBytes()
        dst := raw.SliceMut(copy, n)
        for j in 0..n {
            dst[j] = sb[j]
        }
        e := raw.Of(&(*c).entries[pick])
        if !raw.IsNull((*e).sql) {
            DropCacheEntry(e, io)
        }
        (*c).tick += 1
        raw.Write(e, StmtCacheEntry(stmt: stmt, sql: copy, sql_len: n, hash: hash, strict: strict, busy: true, tick: (*c).tick))
        return pick
    }
}

// CacheEnsure is db's cache block, allocated (empty) on first use; null when memory runs out. The
// caller holds db's connection lock.
CacheEnsure(db: *Db): *StmtCache {
    unsafe "db is live and its connection lock is held, so its cache is this caller's alone" {
        if !raw.IsNull((*db).cache) {
            return (*db).cache
        }
        p := rt.HeapAlloc(SizeOf[StmtCache](), AlignOf[StmtCache]())
        if raw.IsNull(p) {
            return raw.Null[StmtCache]()
        }
        c := raw.PtrCast[u8, StmtCache](p)
        raw.Write(c, StmtCache(tick: 0, entries: [FreeCacheEntry(); StmtCacheSlots]))
        (*db).cache = c
        return c
    }
}

// DropCacheEntry finalizes the kept statement of entry e (not busy) through io and frees its text copy.
DropCacheEntry(e: *StmtCacheEntry, io: Io) {
    unsafe "e is a kept, not busy entry of a cache whose connection lock is held" {
        slot := PushCallIo(io.NoCancel())
        _ = sqlite3.sqlite3_finalize((*e).stmt)
        PopCallIo(slot)
        rt.HeapFree((*e).sql, (*e).sql_len + 1, 1)
        raw.Write(e, FreeCacheEntry())
    }
}

// CacheRelease marks entry i free again (its holder reset it). The caller holds db's connection lock.
CacheRelease(db: *Db, i: int) {
    unsafe "db is live and its connection lock is held" {
        c := (*db).cache
        if raw.IsNull(c) || i < 0 || i >= StmtCacheSlots {
            return
        }
        (*c).entries[i].busy = false
    }
}

// CacheFree finalizes every kept statement of db through io and frees the cache. Called by Db.Close under the
// connection lock, when no Stmt of db is left.
CacheFree(db: *Db, io: Io) {
    unsafe "db is live, its connection lock is held and none of its statements is out" {
        c := (*db).cache
        if raw.IsNull(c) {
            return
        }
        for i in 0..StmtCacheSlots {
            e := raw.Of(&(*c).entries[i])
            if !raw.IsNull((*e).sql) {
                DropCacheEntry(e, io)
            }
        }
        rt.HeapFree(raw.PtrCast[StmtCache, u8](c), SizeOf[StmtCache](), AlignOf[StmtCache]())
        (*db).cache = raw.Null[StmtCache]()
    }
}

/// Prepare through the connection's statement cache: a statement already compiled from the same text and not
/// out is handed back reset with no bindings; otherwise sql is compiled as Prepare compiles it and kept for the
/// next call. Close gives the statement back (reset, bindings cleared) instead of finalizing it. A kept
/// statement recompiles itself at its first Step when the schema changed since it was compiled, so read its
/// ColumnCount and ColumnName after that Step (a name stays valid until the next Step or Close). Fails as
/// Prepare does. O(len(sql)) to look up, plus the compile on a miss.
export Db.PrepareCached(&self, a: &Arena, io: Io, sql: str): Error!Stmt from self, a {
    return try self.PrepareCachedAs(a, io, sql, false)
}

/// How many times SQLite has recompiled this statement since it was compiled (SQLITE_STMTSTATUS_REPREPARE):
/// a kept statement recompiles at its next Step after a schema change, or after anything that expires the
/// connection's statements. O(1).
export Stmt.Recompiles(&self): int {
    var n: i32 = 0
    g := self.HoldDb()
    unsafe "self.db is live by the loan and its lock is held" {
        n = sqlite3.sqlite3_stmt_status(self.s, sqlite3.SqliteStmtstatusReprepare, 0)
    }
    g.Unlock()
    return int(n)
}

/// PrepareStrict through the connection's statement cache, as PrepareCached: the check of the text (exactly one
/// statement, no ATTACH, DETACH, transaction control or settings PRAGMA) runs when it is compiled, and a
/// statement kept from a strict compile is handed only to a strict caller. Fails as PrepareStrict does.
export Db.PrepareStrictCached(&self, a: &Arena, io: Io, sql: str): Error!Stmt from self, a {
    return try self.PrepareCachedAs(a, io, sql, true)
}

Db.PrepareCachedAs(&self, a: &Arena, io: Io, sql: str, strict: bool): Error!Stmt from self, a {
    _ = a
    if sql.Len() > MaxSqlBytes {
        fail Sqlite(code: CodeTooBig)
    }
    hash := CacheHash(sql, strict)
    g := try self.Lock(io)
    hit := CacheTake(raw.Of(self), sql, hash, strict)
    if hit >= 0 {
        var kept := raw.Null[sqlite3.Sqlite3Stmt]()
        unsafe "the cache is only read under the connection lock, still held here" {
            kept = (*(*raw.Of(self)).cache).entries[hit].stmt
        }
        g.Unlock()
        unsafe "the entry is busy for this Stmt until its Close, and lives while the Db does" {
            return Stmt(s: kept, db: raw.Of(self), io: io, cached: hit + 1)
        }
    }
    var sql_addr: uint = 0
    unsafe "sql bytes stay live in this frame until Blocking returns" {
        sql_addr = raw.Addr(raw.StrData(sql))
    }
    var args := PrepareJobArgs(io: io, h_addr: raw.Addr(self.h), sql_addr: sql_addr, sql_len: Trunc[i32](sql.Len()), gate_addr: 0, stmt_addr: 0, rc: 0)
    var res := args
    if strict {
        args.gate_addr = StrictGateEnsure(raw.Of(self))
        if args.gate_addr == 0 {
            g.Unlock()
            fail Fail(CodeNoMem)
        }
        res = runtime.Blocking(io, args, StrictPrepareJob) else e {
            g.Unlock()
            fail e
        }
    } else {
        res = runtime.Blocking(io, args, PrepareJob) else e {
            g.Unlock()
            fail e
        }
    }
    if res.rc != sqlite3.SqliteOk {
        g.Unlock()
        fail Fail(res.rc)
    }
    if res.stmt_addr == 0 {
        g.Unlock()
        fail Misuse
    }
    var kept := -1
    unsafe "res.stmt_addr is a live sqlite3_stmt the job prepared" {
        kept = CachePut(raw.Of(self), io, sql, hash, strict, raw.FromAddr[sqlite3.Sqlite3Stmt](res.stmt_addr))
    }
    g.Unlock()
    unsafe "res.stmt_addr is a live sqlite3_stmt the job prepared" {
        return Stmt(s: raw.FromAddr[sqlite3.Sqlite3Stmt](res.stmt_addr), db: raw.Of(self), io: io, cached: kept + 1)
    }
}

// ReleaseCachedStmt resets or finalizes stmt after ExecCached under self's lock.
ReleaseCachedStmt(db: *Db, io: Io, stmt: *sqlite3.Sqlite3Stmt, hit: int) {
    slot := PushCallIo(io.NoCancel())
    unsafe "db is live and its connection lock is held" {
        if hit >= 0 {
            _ = sqlite3.sqlite3_reset(stmt)
            CacheRelease(db, hit)
        } else {
            _ = sqlite3.sqlite3_finalize(stmt)
        }
    }
    PopCallIo(slot)
}

// Db.ExecCached executes a single parameterless SQL statement (such as BEGIN
// IMMEDIATE, COMMIT, or ROLLBACK) using the connection's statement cache.
Db.ExecCached(&self, io: Io, sql: str): Error!void {
    if sql.Len() > MaxSqlBytes {
        fail Sqlite(code: CodeTooBig)
    }
    hash := CacheHash(sql, false)
    g := try self.Lock(io)
    var hit := CacheTake(raw.Of(self), sql, hash, false)
    var stmt := raw.Null[sqlite3.Sqlite3Stmt]()
    if hit >= 0 {
        unsafe "the cache is only read under the connection lock, still held here" {
            stmt = (*(*raw.Of(self)).cache).entries[hit].stmt
        }
    } else {
        var sql_addr: uint = 0
        unsafe "sql bytes stay live in this frame until Blocking returns" {
            sql_addr = raw.Addr(raw.StrData(sql))
        }
        pargs := PrepareJobArgs(io: io, h_addr: raw.Addr(self.h), sql_addr: sql_addr, sql_len: Trunc[i32](sql.Len()), gate_addr: 0, stmt_addr: 0, rc: 0)
        pres := runtime.Blocking(io, pargs, PrepareJob) else e {
            g.Unlock()
            fail e
        }
        if pres.rc != sqlite3.SqliteOk {
            g.Unlock()
            fail Fail(pres.rc)
        }
        if pres.stmt_addr == 0 {
            g.Unlock()
            fail Misuse
        }
        unsafe "pres.stmt_addr is a live sqlite3_stmt the job prepared" {
            stmt = raw.FromAddr[sqlite3.Sqlite3Stmt](pres.stmt_addr)
            hit = CachePut(raw.Of(self), io, sql, hash, false, stmt)
        }
    }
    sargs := StepJobArgs(io: io, h_addr: raw.Addr(self.h), s_addr: raw.Addr(stmt), rc: 0)
    WatchArm(raw.Of(self), io)
    sres := runtime.Blocking(io, sargs, StepJob) else e {
        WatchDisarm(raw.Of(self))
        ReleaseCachedStmt(raw.Of(self), io, stmt, hit)
        g.Unlock()
        fail e
    }
    WatchDisarm(raw.Of(self))
    ReleaseCachedStmt(raw.Of(self), io, stmt, hit)
    g.Unlock()
    if sres.rc != sqlite3.SqliteDone && sres.rc != sqlite3.SqliteRow {
        fail Fail(sres.rc)
    }
}
