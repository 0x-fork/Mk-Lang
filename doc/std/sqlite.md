# std.db.sqlite

`std.db.sqlite` is an embedded SQL database: SQLite's own C source, compiled into your program, behind a safe API of linear handles, concurrent WAL pooling, full SQLite value types, and one error set. Reach for it when a program needs tables, queries and ACID transactions in a single file, without a database server. For a plain key-value file, `std.fs` may be enough.

Read the [library guide](README.md) first.

```mk
// verdict: parse
import std.db.sqlite
```

## Contents

- [The main pieces](#the-main-pieces)
- [The package manifest](#the-package-manifest)
- [Connections and statements](#connections-and-statements)
- [Errors](#errors)
- [Stopping a long statement](#stopping-a-long-statement)
- [Files, locks and simulation](#files-locks-and-simulation)
- [Concurrency, WAL and pooling](#concurrency-wal-and-pooling)
- [Memory and cost](#memory-and-cost)
- [Examples](#examples): [create a table and query it](#create-a-table-and-query-it), [handle a constraint failure](#handle-a-constraint-failure), [keep rows past the statement](#keep-rows-past-the-statement), [two connections to one file](#two-connections-to-one-file)
- [API](#api)

## The main pieces

| Task | Use |
|---|---|
| Open or create a database | `Open(a, io, path)`; `":memory:"` or `""` for one in memory |
| Open a concurrent WAL pool | `WalPool.Open(h, a, io, path, &opts)`, `WalPool.Writer(io)`, `WalPool.Reader(io)` |
| Run SQL that returns no rows | `Db.Exec(io, sql)`, one or more statements |
| Transactions and WAL setup | `Db.Begin`, `Db.BeginImmediate`, `Db.Commit`, `Db.Rollback`, `Db.SetBusyTimeout`, `Db.EnableWal` |
| Prepare a statement | `Db.Prepare(a, io, sql)`, for the first statement of `sql`; it returns a `Stmt` |
| Bind parameters `?1`, `?2`, ... | `Stmt.BindNull`, `Stmt.BindInt`, `Stmt.BindFloat`, `Stmt.BindText`, `Stmt.BindBlob`, `Stmt.ClearBindings` |
| Step through rows | `Stmt.Step(io)`: `true` with a row, `false` when done |
| Read columns and metadata | `Stmt.Int`, `Stmt.Float`, `Stmt.Str`, `Stmt.Blob`, `Stmt.IsNull`, `Stmt.ColumnCount`, `Stmt.ColumnName`, `Stmt.ColumnType` |
| Read a whole row under one lock | `Stmt.RowBytes`, `Stmt.ReadRow(a)`; `Stmt.StepRow(io, a, max_bytes)` steps and reads it in one hold of the connection lock (`RowStep`: `Done`, `Row`, `TooLarge`) |
| Mutation results | `Db.Changes()`, `Db.LastInsertRowId()` |
| Run a statement again | `Stmt.Reset()` |
| End handles | `Stmt.Close()`, `Db.Close()`, `WalConn.Release()`, `WalPool.Close()` |

## The package manifest

`std.db.sqlite` compiles SQLite's amalgamation, `sqlite3.c`, as part of your package, and links it against `std.libc`, a C library written in Mk. So the package that imports the module declares the C source and the `sqlite3` C import in its `pkg.mk`; without them the import is E0202 (`reason: needs-cimport`). The module needs these flags:

```mk
// verdict: parse
const Package = pkg.Package(
    name: "shop",
    mk: "0.1",
    bins: [pkg.Bin(name: "shop", root: "src", subsystem: "console")],
    c_sources: [
        pkg.CSource(path: "lib/sqlite3.c", flags: ["-DSQLITE_OS_OTHER=1", "-DSQLITE_THREADSAFE=2", "-DSQLITE_OMIT_LOCALTIME", "-DSQLITE_DEFAULT_MEMSTATUS=0", "-DSQLITE_TEMP_STORE=3", "-DSQLITE_WITHOUT_MSIZE", "-DSQLITE_DISABLE_INTRINSIC", "-DSQLITE_OMIT_SEH"]),
    ],
    c_imports: [
        pkg.CImport(name: "sqlite3", headers: ["lib/sqlite3.h"], defines: [], macros: [], vendor: false),
    ],
)
```

- Put `sqlite3.c` and `sqlite3.h` from SQLite's amalgamation download in `lib/`. Mk does not ship them.
- `SQLITE_OS_OTHER=1` leaves the OS layer to `std.db.sqlite`, which registers a version-2 `Io`-routed VFS (`"mk"`) with WAL shared-memory support.
- `SQLITE_THREADSAFE=2` builds SQLite in multi-thread mode so distinct connections run concurrently across blocking threads with Mk's mutex callbacks guarding SQLite's global state. Packages still compiled with `-DSQLITE_THREADSAFE=0` continue to work safely by automatically falling back to a process-wide lock.
- The last three flags matter on Windows and do no harm elsewhere. Add `-DSQLITE_MALLOCSIZE=malloc_usable_size` to save sqlite's 8-byte size prefix on every allocation.
- [Packages](../packages.md#2-the-manifest) describes the manifest, and the reference the [C sources](../reference.md#c-sources-and-assembly-files) and [C imports](../reference.md#c-imports).

## Connections and statements

A `Db` is an open connection, and a `Stmt` one prepared statement of it. Both are **linear**: the compiler rejects a path through your code that drops one without `Close`, so a `try` cannot leak a handle. Neither `Close` can fail, so `defer x.Close()` right after the open is the usual pattern.

- A `Stmt` borrows its `Db` and the arena given to `Prepare`, so the compiler keeps the `Db` open while a statement lives. Close statements before their connection; deferred closes run in that order.
- `Stmt.Step` runs the statement to its next row. For a statement with no result rows, such as an `insert`, the first `Step` runs it and returns `false`.
- `Stmt.Reset` rewinds a statement to run again, with its bindings kept. Call `Stmt.ClearBindings` to reset all bound parameters back to SQL `NULL`.
- Parameters count from 1 and columns from 0. `BindText` and `BindBlob` copy their bytes into SQLite, so the inputs need not outlive the statement. Empty strings and empty byte slices bind as empty `TEXT` (`""`) and empty `BLOB` (`X''`), distinct from `NULL`.
- `Stmt.Str`, `Stmt.Blob`, and `Stmt.ColumnName` return sqlite's own bytes, which stay valid until the next `Step`, `Reset` or `Close`. The compiler enforces this: the result borrows the `Stmt`; `Step` and `Reset` take it `mut` and `Close` ends it. Copy into an arena (`a.Dup(st.Str(i))`) to keep them longer.
- Check `Stmt.ColumnType(col)` (`ValueKind`) or `Stmt.IsNull(col)` before converting when a column may hold `NULL` or mixed types. A `NULL`, a column past the end, or a call with no current row reads as `0` from `Int`, `0.0` from `Float`, `""` from `Str`, and an empty slice from `Blob`. Non-UTF-8 text reads as `""` from `Str` and its raw bytes from `Blob`.
- `Db.Exec` runs every statement of its text in order and discards their rows. It stops at the first failure; the statements before it stay run.

## Errors

Every call that can fail fails with a member of `sqlite.Error`:

| Member | Meaning |
|---|---|
| `Sqlite(code)` | Any sqlite failure without a member of its own, with sqlite's extended result code |
| `Busy` | Another connection holds a lock the call needs (`SQLITE_BUSY`) past the connection's busy timeout |
| `Misuse` | The call broke sqlite's rules for its interface (`SQLITE_MISUSE`), `Prepare` got no statement, or `WalPool.Open` was given `":memory:"` / `""` |
| `OutOfMemory` | sqlite or Mk could not allocate (`SQLITE_NOMEM`) |
| `Canceled` | The call's scope was cancelled before the call started or while it waited for the connection or the blocking pool |
| `Interrupted` | `Db.Interrupt`, or the connection's time or instruction limit, stopped the running step (`SQLITE_INTERRUPT`) |

`Sqlite(code)` holds the extended code. A second insert of a key in a `unique` column is `Sqlite(code: 2067)`, `SQLITE_CONSTRAINT_UNIQUE`, and a duplicate primary key is `Sqlite(code: 1555)`. The low byte, `code & 0xFF`, is the primary code: 19, `SQLITE_CONSTRAINT`, for both. A syntax error is `Sqlite(code: 1)`. `SQLITE_LOCKED` (6) is a `Sqlite` too, not `Busy`. It is a conflict inside one connection, such as a table dropped while one of its statements runs, and waiting does not clear it.

`Open` fails with `Sqlite(code: 14)`, `SQLITE_CANTOPEN`, for a file it cannot open or a path that holds a NUL byte. Text or blobs over 2^31 - 2 bytes are `Sqlite(code: 18)`, `SQLITE_TOOBIG`, and a parameter index out of range `Sqlite(code: 25)`, `SQLITE_RANGE`. `sqlite.Error` is open, so a `match` on it outside std keeps a `_` arm.

## Stopping a long statement

A step runs on a blocking pool thread under the connection's lock, and a cancelled scope does not stop it once it has started. Three calls do, each failing the step with `Interrupted`; the statement is reset and the connection serves the next call as usual:

- `Db.Interrupt()` stops the step running now, from any task that holds the `&Db`. It takes no lock, so it does not wait for the step. With nothing running it does nothing: the next statement, and the next `Step` of a statement already stepped, run as usual.
- `Db.SetTimeLimit(limit)` bounds every later step to `limit` on the clock of the step's `Io`. `time.Millis(0)` removes the bound.
- `Db.SetStepLimit(n)` bounds every later step to about `n` of SQLite's virtual machine instructions. The same SQL on the same data stops at the same point on every run, so it is the bound to use under `std.sim`, where simulated time does not pass while a step computes. `0` removes the bound.

The limits belong to the connection. `WalConn.Release` removes them, so a `WalPool` connection's next holder starts with none.

Each statement of `Db.Exec` is one step. The checks run between SQLite's instructions, about every thousand of them, so a stop lands within about a microsecond of work. What does not run instructions is not cut: a wait for another connection's lock under the busy timeout, and one long instruction, such as sorting a large batch in memory. As in SQLite, an `insert`, `update` or `delete` stopped inside an explicit transaction rolls the whole transaction back.

## Files, locks and simulation

Every OS interaction in the `"mk"` VFS — file open, close, read, write, truncate, sync/data-sync, directory sync, size, delete, access, randomness, wall clock, sleep, file locks, and WAL shared memory — routes strictly through the active `Io`:

- `Open` opens an existing file for reading and writing, and creates a missing one.
- Under `std.sim`, database files, rollback journals, WAL files, fsync barriers, randomness, clocks (`datetime('now')`, `unixepoch('now')`), and busy-timeout sleeps all run deterministically inside the simulated world without touching the host filesystem. Identical `Sim` seeds produce bit-identical database files, and `Sim.Restart()` cuts power to unsynced disk pages and resets WAL shared memory so SQLite exercises its real crash-recovery path on reopen.
- Connections in the same world on one file exclude each other with SQLite's usual file locks and WAL shared-memory locks. Paths that differ only in `.` elements or repeated separators name one file; on native Windows, paths differing only in separator style or ASCII letter case also match.
- Locking and WAL shared memory are in-process per world. Another OS process is not coordinated with this VFS, so open a database file from one process at a time.
- `FTruncate` shrinks files on disk, `FSync` flushes file data (and parent directories on POSIX), `VCurrentTimeInt64` reads the `Io` wall clock in UTC, and `VSleep` honours `PRAGMA busy_timeout` / `Db.SetBusyTimeout`.

## Concurrency, WAL and pooling

When SQLite is compiled with `-DSQLITE_THREADSAFE=2`:

- Each `Db` owns its own per-connection lock, so distinct connections execute concurrently without a process-wide serialization bottleneck. A `&Db` remains `Send` and `Share`, with calls on the same `Db` serialized cleanly.
- Blocking SQLite operations (`Open`, `Prepare`, `Exec`, `Step`, `Close`) run off Mk's M:N carrier threads via `runtime.Blocking`, keeping HTTP and network carriers responsive during disk I/O and checkpoints. Under `std.sim`, `runtime.Blocking` runs cooperatively inside the deterministic simulator.
- `WalPool` manages one read-write WAL writer connection and `N` concurrent `query_only=ON` WAL reader connections over a single file database. Callers lease a linear `WalConn` with `WalPool.Writer(io)` or `WalPool.Reader(io)`, run statements on `conn.Db()`, and return the slot with `defer conn.Release()`.
- `Open`, `Prepare`, `Exec`, `Step`, `WalPool.Open`, `WalPool.Writer`, and `WalPool.Reader` honour `Scope` cancellation before starting or while waiting on a lock or pool semaphore, failing with `Canceled`. A SQLite step that has already entered C is not cancelled; `Db.Interrupt` and the step limits stop it ([Stopping a long statement](#stopping-a-long-statement)).
- Parameter binds, column reads, metadata calls, `Reset`, `ClearBindings`, and `Close` are never cancelled and run synchronously.

## Memory and cost

`Open` copies the path, with a NUL, into its arena `a`. `Prepare`'s arena is kept for the statement and borrowed while it lives. SQLite allocates connections, statements, bound text/blobs and its page cache through `std.libc`, outside your arenas, and frees them on `Close`. Every bind and column read is O(1) except `BindText`, `BindBlob`, `Str`, and `Blob`, which are O(length). Temporary tables, large sorts and `VACUUM` work in memory (`SQLITE_TEMP_STORE=3`). `WalPool` allocates its pool state and reader connection list in the `Heap` passed to `WalPool.Open` and frees them on `WalPool.Close`.

## Examples

Each program runs as written with `mk run` in a package whose `pkg.mk` is the one [above](#the-package-manifest), with `src/main.mk` holding the program.

### Create a table and query it

```mk
// verdict: parse
import std.db.sqlite

export Main(sys: &System): sqlite.Error|WriteError!void {
    db := try sqlite.Open(sys.arena, sys.io, ":memory:") // a database in memory
    defer db.Close()
    try db.Exec(sys.io, "create table fruit(name text, price integer)")

    var ins := try db.Prepare(sys.arena, sys.io, "insert into fruit values (?1, ?2)")
    defer ins.Close()
    names := ["apple", "pear", "plum"]
    prices: [3]i64 = [30, 45, 20]
    for i in 0..3 {
        try ins.BindText(1, names[i]) // sqlite keeps a copy
        try ins.BindInt(2, prices[i])
        _ = try ins.Step(sys.io) // false: an insert returns no row
        ins.Reset()              // run it again; the bindings stay
    }

    var q := try db.Prepare(sys.arena, sys.io, "select name, price from fruit where price < ?1 order by price")
    defer q.Close()
    try q.BindInt(1, 40)
    for try q.Step(sys.io) { // true while there is a row
        try sys.Print("{name}: {price}\n", (name: q.Str(0), price: q.Int(1)))
    }
}
```

```text
$ mk run
plum: 20
apple: 30
```

- The deferred closes run in reverse: `q`, then `ins`, then `db`.
- Prepare a statement once and `Reset` it for each row, rather than building SQL text from values.

### Handle a constraint failure

```mk
// verdict: parse
import std.db.sqlite

// AddUser inserts a user and reports a taken name as false.
AddUser(db: &sqlite.Db, a: &Arena, io: Io, name: str): sqlite.Error!bool {
    var st := try db.Prepare(a, io, "insert into users(name) values (?1)")
    defer st.Close()
    try st.BindText(1, name)
    _ = st.Step(io) else e {
        match e {
            sqlite.Sqlite(code) {
                if code == 2067 { // SQLITE_CONSTRAINT_UNIQUE
                    return false
                }
            }
            _ {}
        }
        fail e
    }
    return true
}

export Main(sys: &System): sqlite.Error|WriteError!void {
    db := try sqlite.Open(sys.arena, sys.io, ":memory:")
    defer db.Close()
    try db.Exec(sys.io, "create table users(id integer primary key, name text unique)")
    for name in ["ada", "grace", "ada"] {
        added := try AddUser(&db, sys.arena, sys.io, name)
        try sys.Print("{name}: {r}\n", (name, r: if added { "added" } else { "taken" }))
    }
    db.Exec(sys.io, "selct 1") else e {
        match e {
            sqlite.Sqlite(code) { try sys.Print("syntax error: Sqlite({code})\n", (code)) }
            _ { fail e }
        }
    }
}
```

```text
$ mk run
ada: added
grace: added
ada: taken
syntax error: Sqlite(1)
```

- Match the extended code for one constraint, or `code & 0xFF == 19` for any.
- `fail e` passes every other failure on unchanged.

### Keep rows past the statement

```mk
// verdict: parse
import std.db.sqlite

struct Note {
    id: i64
    title: str
}

// Titles copies every note into a, so the result outlives the statement.
Titles(db: &sqlite.Db, a: &Arena, io: Io): sqlite.Error!List[Note] from a {
    var out := List[Note].New(a)
    var st := try db.Prepare(a, io, "select id, title from notes order by id")
    defer st.Close()
    for try st.Step(io) {
        title := try a.Dup(st.Str(1)) // st.Str(1) lasts only until the next Step
        try out.Push(Note(id: st.Int(0), title: title))
    }
    return out
}

export Main(sys: &System): sqlite.Error|WriteError!void {
    db := try sqlite.Open(sys.arena, sys.io, ":memory:")
    defer db.Close()
    try db.Exec(sys.io, "create table notes(id integer primary key, title text); insert into notes(title) values ('milk'), ('bread'), (null)")
    notes := try Titles(&db, sys.arena, sys.io)
    for n in notes {
        try sys.Print("{id} [{title}]\n", (id: n.id, title: n.title))
    }
}
```

```text
$ mk run
1 [milk]
2 [bread]
3 []
```

- `from a` says the list borrows only the arena, so it outlives `st`.
- A NULL title reads as `""`; check `st.IsNull(1)` or `st.ColumnType(1)` to distinguish `NULL` from `""`.
- `Exec` runs both statements of its text.

### Two connections to one file

```mk
// verdict: parse
import std.db.sqlite
import std.fs

Count(db: &sqlite.Db, a: &Arena, io: Io): sqlite.Error!i64 {
    var st := try db.Prepare(a, io, "select count(*) from log")
    defer st.Close()
    _ = try st.Step(io)
    return st.Int(0)
}

Create(sys: &System): sqlite.Error!void {
    db := try sqlite.Open(sys.arena, sys.io, "app.db") // the file is created
    defer db.Close()
    try db.Exec(sys.io, "create table log(line text); insert into log values ('started')")
}

TwoConnections(sys: &System): sqlite.Error|WriteError!void {
    w := try sqlite.Open(sys.arena, sys.io, "app.db") // the file exists: opened read-write
    defer w.Close()
    r := try sqlite.Open(sys.arena, sys.io, "app.db")
    defer r.Close()
    try w.Exec(sys.io, "begin exclusive; insert into log values ('working')")
    n := Count(&r, sys.arena, sys.io) else e {
        match e {
            sqlite.Busy { try sys.Print("r is busy while w holds its lock\n", ()) }
            _ { fail e }
        }
        return
    }
    try sys.Print("{n} rows\n", (n))
}

// Rows counts the rows a new connection sees.
Rows(sys: &System): sqlite.Error!i64 {
    db := try sqlite.Open(sys.arena, sys.io, "app.db")
    defer db.Close()
    return try Count(&db, sys.arena, sys.io)
}

export Main(sys: &System): sqlite.Error|fs.Error|WriteError!void {
    try Create(sys)
    try TwoConnections(sys)
    try sys.Print("{n} row after the rollback\n", (n: try Rows(sys)))
    try fs.Remove(sys.io, "app.db")
}
```

```text
$ mk run
r is busy while w holds its lock
1 row after the rollback
```

- `w` is closed with its transaction still open, so the insert is rolled back.
- In WAL mode (`Db.EnableWal` or `WalPool`), concurrent readers continue reading committed snapshots while a writer holds a transaction.

## API

Stability: Stable.

### `Busy`

```
export error Busy
```

SQLITE_BUSY: another connection holds a lock the call needs past the
connection's busy timeout. The call may be retried once that connection
ends its transaction.

### `Db`

```
export linear struct Db
```

An open connection to one database. It is linear: end it with Close.
A `&Db` may be shared between tasks; calls on one connection serialize
through its per-connection lock, while distinct connections execute
concurrently on `runtime.Blocking` pool threads when SQLite is built
with `SQLITE_THREADSAFE=2`.

### `Db.Begin`

```
export Db.Begin(&self, io: Io): Error!void
```

- Errors: Error (Canceled, OutOfMemory, Busy, Misuse, Interrupted, Sqlite(code: i32))

Starts a deferred transaction (`BEGIN`).

### `Db.BeginImmediate`

```
export Db.BeginImmediate(&self, io: Io): Error!void
```

- Errors: Error (Canceled, OutOfMemory, Busy, Misuse, Interrupted, Sqlite(code: i32))

Starts a write transaction (`BEGIN IMMEDIATE`), acquiring the write lock
up front so WAL writers wait on the busy timeout instead of failing
mid-transaction.

### `Db.Changes`

```
export Db.Changes(&self): i64
```

Returns the number of rows modified by the most recent `INSERT`, `UPDATE`,
or `DELETE` statement on this connection (`sqlite3_changes64`). O(1).

### `Db.Close`

```
export Db.Close(self)
```

Closes the connection on a blocking thread, rolling back any open
transaction and checkpointing WAL if it is the last connection. It
cannot fail: no `Stmt` of the `Db` can still be open, since each borrows
it. Not cancelled.

### `Db.Commit`

```
export Db.Commit(&self, io: Io): Error!void
```

- Errors: Error (Canceled, OutOfMemory, Busy, Misuse, Interrupted, Sqlite(code: i32))

Commits the active transaction (`COMMIT`).

### `Db.EnableWal`

```
export Db.EnableWal(&self, io: Io, sync: SyncMode): Error!void
```

- Errors: Error (Canceled, OutOfMemory, Busy, Misuse, Interrupted, Sqlite(code: i32))

Configures the connection for Write-Ahead Logging: sets
`PRAGMA journal_mode=WAL`, `PRAGMA synchronous=NORMAL|FULL`, and
`PRAGMA foreign_keys=ON`.

### `Db.Exec`

```
export Db.Exec(&self, io: Io, sql: str): Error!void
```

- Errors: Error (Canceled, OutOfMemory, Busy, Misuse, Interrupted, Sqlite(code: i32))

Runs every statement of `sql`, discarding rows. Fails as `Prepare` and
`Step` do, at the first statement that fails; the statements before it
have run. Runs off-carrier via `runtime.Blocking` and acquires the
connection lock once per statement. Each statement is one step for
`Db.Interrupt` and the connection's limits. It allocates nothing in Mk.

### `Db.Interrupt`

```
export Db.Interrupt(&self)
```

Stops the statement step running on this connection, from any task that
holds the `&Db`: its `Step` (or `StepRow`, or the statement of `Exec`)
fails with `Interrupted` within about a thousand of SQLite's virtual
machine instructions. It takes no lock, so it does not wait for the step.
With nothing running it does nothing: a later statement, and the next
`Step` of a statement already stepped, run as usual. The connection stays
usable. A wait for another connection's lock and one long instruction
(such as an in-memory sort) are not cut, and an `insert`, `update` or
`delete` stopped inside an explicit transaction rolls the transaction
back. Under `std.sim` a step runs inline, so no other simulated task can
interrupt it: use `SetStepLimit` there. O(1); no allocation.

### `Db.LastInsertRowId`

```
export Db.LastInsertRowId(&self): i64
```

Returns the rowid of the most recent successful `INSERT` into a rowid
table on this connection, or `0` if none (`sqlite3_last_insert_rowid`).
O(1).

### `Db.Prepare`

```
export Db.Prepare(&self, a: &Arena, io: Io, sql: str): Error!Stmt from self, a
```

- Flows: The result borrows from self and a.
- Errors: Error (Canceled, OutOfMemory, Busy, Misuse, Interrupted, Sqlite(code: i32))

Compiles the first statement of `sql` off-carrier via `runtime.Blocking`.
Fails with `Misuse` when `sql` holds no statement, `Sqlite(18)`
(`SQLITE_TOOBIG`) past 2^31 - 2 bytes, `Canceled` in a cancelled scope,
and with sqlite's code for a syntax or schema error. O(len(sql)) to parse.
`a` is reserved for the statement's own copies; sqlite allocates the
statement through `std.libc`.

### `Db.Rollback`

```
export Db.Rollback(&self, io: Io): Error!void
```

- Errors: Error (Canceled, OutOfMemory, Busy, Misuse, Interrupted, Sqlite(code: i32))

Rolls back the active transaction (`ROLLBACK`).

### `Db.SetBusyTimeout`

```
export Db.SetBusyTimeout(&self, io: Io, millis: i32): Error!void
```

- Errors: Error (Canceled, OutOfMemory, Busy, Misuse, Interrupted, Sqlite(code: i32))

Sets SQLite's built-in busy handler timeout in milliseconds
(`sqlite3_busy_timeout`). Passing `0` or a negative value disables
waiting so lock conflicts return `Busy` immediately.

### `Db.SetStepLimit`

```
export Db.SetStepLimit(&self, steps: i64)
```

Bounds every step that starts after the call to about `steps` of
SQLite's virtual machine instructions, counted a thousand at a time: a
step that runs past it fails with `Interrupted`, as `Interrupt` makes it.
The same SQL on the same data stops at the same point on every run,
under `std.sim` too. `0` or less removes the bound. O(1); no allocation.

### `Db.SetTimeLimit`

```
export Db.SetTimeLimit(&self, limit: time.Duration)
```

Bounds every step that starts after the call to `limit` on the clock of
the step's `Io`: a step still running `limit` after it started fails with
`Interrupted`. `0` or less removes the bound. Under `std.sim` simulated
time does not pass while a step computes, so there `SetStepLimit` is the
bound that stops one. O(1); no allocation.

### `DefaultWalOptions`

```
export const DefaultWalOptions: WalOptions
```

Default `WalPool` configuration: `readers: 4`, `sync: SyncMode.Normal`,
`busy_timeout_ms: 5000`, `foreign_keys: true`, `hardened: false`, `cache_size_kib: 0`.

### `Error`

```
export open type Error = Sqlite | Busy | Misuse | OutOfMemory | Canceled | Interrupted
```

Every failure of this module. `SQLITE_NOMEM` is `OutOfMemory` and
`SQLITE_INTERRUPT` is `Interrupted`. The set is open, so a `match` on it
outside std keeps a `_` arm.

### `Interrupted`

```
export error Interrupted
```

SQLITE_INTERRUPT: the statement step was stopped by `Db.Interrupt`, or
by the connection's time or instruction limit (`SetTimeLimit`,
`SetStepLimit`). The statement is reset and the connection stays usable.

### `Misuse`

```
export error Misuse
```

SQLITE_MISUSE: the call broke sqlite's rules for its interface,
`Prepare` was given no statement, or `WalPool.Open` was given an
in-memory database path.

### `Initialize`

```
export Initialize(): Error!void
```

Installs Mk's mutex callbacks in thread-safe SQLite builds and initializes
SQLite once per process. `Open` does this automatically. If you register a C
extension before the first open, call `try sqlite.Initialize()` before
`sqlite3_auto_extension`. Otherwise the extension can start SQLite before
Mk has configured it. Later calls return the same result, including an
initialization failure. O(1) after the first call.

### `Open`

```
export Open(a: &Arena, io: Io, path: str): Error!Db
```

- Errors: Error (Canceled, OutOfMemory, Busy, Misuse, Interrupted, Sqlite(code: i32))

Opens the database file at `path` for reading and writing, and creates it
when it is missing; `""` or `":memory:"` opens a database in memory. Runs
off-carrier via `runtime.Blocking`, and routes all file I/O, locking,
WAL shared memory, randomness, clocks, and sleeps through `io`. Fails
with `Sqlite(14)` (`SQLITE_CANTOPEN`) for a path that holds a NUL byte or
a file that cannot be opened, `Canceled` in a cancelled scope, and with
sqlite's code otherwise.

### `Sqlite`

```
export error Sqlite(code: i32)
```

A sqlite failure, with sqlite's extended result code (`sqlite3.h`): a
second insert of a key in a `unique` column is `Sqlite(code: 2067)`,
`SQLITE_CONSTRAINT_UNIQUE`. The low byte, `code & 0xFF`, is the primary
code (`19`, `SQLITE_CONSTRAINT`). Every code without a member of its own
is `Sqlite`, `SQLITE_LOCKED` (6) included.

### `Stmt`

```
export linear view struct Stmt
```

One prepared statement of a `Db`. It is linear: end it with `Close`. It
borrows the `Db` and `Prepare`'s arena, so the `Db` cannot be closed
while the statement lives.

### `Stmt.BindBlob`

```
export Stmt.BindBlob(mut self, i: int, data: []u8): Error!void
```

- Errors: Error (Canceled, OutOfMemory, Busy, Misuse, Interrupted, Sqlite(code: i32))

Binds parameter `i` (from 1) to a copy of `data`, so `data` need not
outlive the statement. An empty slice binds an empty `BLOB` (`X''`), not
`NULL`. Fails with `Sqlite(25)` (`SQLITE_RANGE`) for an `i` out of range
and `Sqlite(18)` (`SQLITE_TOOBIG`) past 2^31 - 2 bytes. O(len(data)).

### `Stmt.BindFloat`

```
export Stmt.BindFloat(mut self, i: int, v: f64): Error!void
```

- Errors: Error (Canceled, OutOfMemory, Busy, Misuse, Interrupted, Sqlite(code: i32))

Binds parameter `i` (from 1) to IEEE-754 double `v`. Fails with
`Sqlite(25)` (`SQLITE_RANGE`) for an `i` out of range. O(1).

### `Stmt.BindInt`

```
export Stmt.BindInt(mut self, i: int, v: i64): Error!void
```

- Errors: Error (Canceled, OutOfMemory, Busy, Misuse, Interrupted, Sqlite(code: i32))

Binds parameter `i` (from 1, as `?1` in the SQL) to `v`. Fails with
`Sqlite(25)` (`SQLITE_RANGE`) for an `i` out of range. O(1).

### `Stmt.BindNull`

```
export Stmt.BindNull(mut self, i: int): Error!void
```

- Errors: Error (Canceled, OutOfMemory, Busy, Misuse, Interrupted, Sqlite(code: i32))

Binds parameter `i` (from 1) to SQL `NULL`. Fails with `Sqlite(25)`
(`SQLITE_RANGE`) for an `i` out of range. O(1).

### `Stmt.BindText`

```
export Stmt.BindText(mut self, i: int, s: str): Error!void
```

- Errors: Error (Canceled, OutOfMemory, Busy, Misuse, Interrupted, Sqlite(code: i32))

Binds parameter `i` (from 1) to a copy of `s`, so `s` need not outlive
the statement. An empty string binds `""`, not `NULL`. Fails with
`Sqlite(25)` for an `i` out of range and `Sqlite(18)` past 2^31 - 2
bytes. O(len(s)).

### `Stmt.Blob`

```
export Stmt.Blob(&self, col: int): []u8 from self
```

- Flows: The result borrows from self.

Column `col` (from 0) of the current row as raw bytes. The slice borrows
SQLite's internal buffer and stays valid until the next `Step`, `Reset`,
or `Close`. A `NULL`, out-of-range column, or call with no current row
returns an empty slice. O(1).

### `Stmt.ClearBindings`

```
export Stmt.ClearBindings(mut self)
```

Resets all bound parameters of the statement back to SQL `NULL`. O(n).

### `Stmt.Close`

```
export Stmt.Close(self)
```

Finalizes the statement and ends its loan on the `Db`. It cannot fail.

### `Stmt.ColumnCount`

```
export Stmt.ColumnCount(&self): int
```

Returns the number of columns in the statement's result set, or `0` for
statements that return no rows. O(1).

### `Stmt.ColumnName`

```
export Stmt.ColumnName(&self, col: int): str from self
```

- Flows: The result borrows from self.

Returns the UTF-8 name of result column `col` (from 0), or `""` when
`col` is out of range. The slice borrows the `Stmt` until `Close`. O(len).

### `Stmt.ColumnType`

```
export Stmt.ColumnType(&self, col: int): ValueKind
```

Returns the dynamic SQLite storage class (`ValueKind`) of column `col`
(from 0) on the current row, or `ValueKind.Null` when `col` is out of
range or there is no current row. O(1).

### `Stmt.Float`

```
export Stmt.Float(&self, col: int): f64
```

Column `col` (from 0) of the current row as an `f64`, as sqlite converts
it; a `NULL`, out-of-range column, or no current row gives `0.0`. O(1).

### `Stmt.Int`

```
export Stmt.Int(&self, col: int): i64
```

Column `col` (from 0) of the current row as an integer, as sqlite
converts it; a `NULL`, a column past the end or no row gives `0`. O(1).

### `Stmt.IsNull`

```
export Stmt.IsNull(&self, col: int): bool
```

Reports whether column `col` (from 0) of the current row is SQL `NULL`
(or out of range / no current row). O(1).

### `Stmt.Reset`

```
export Stmt.Reset(mut self)
```

Rewinds the statement to run again; the bindings stay. O(1). It cannot
fail.

### `Stmt.Step`

```
export Stmt.Step(mut self, io: Io): Error!bool
```

- Errors: Error (Canceled, OutOfMemory, Busy, Misuse, Interrupted, Sqlite(code: i32))

Runs the statement to its next row off-carrier via `runtime.Blocking`:
`true` with a row, `false` when done. Fails with `Busy` when another
connection holds a lock past the busy timeout, `Canceled` in a cancelled
scope or while waiting for the connection lock, `Interrupted` when
`Db.Interrupt` or the connection's time or instruction limit stops the
running step, and with sqlite's code otherwise.

### `Stmt.Str`

```
export Stmt.Str(&self, col: int): str from self
```

- Flows: The result borrows from self.

Column `col` (from 0) of the current row as text. The bytes are sqlite's
and stay valid until the next `Step`, `Reset` or `Close`; the compiler
enforces this, since the result borrows the `Stmt`. Copy the text into an
arena to keep it longer. A `NULL`, a column past the end, no row, or text
that is not UTF-8 gives `""` (use `Stmt.Blob` for arbitrary bytes). O(len).

### `SyncMode`

```
export enum SyncMode {
    Off
    Normal
    Full
}
```

Durability level for `Db.EnableWal` and `WalOptions.sync`: `Off` sets
`PRAGMA synchronous=OFF` (no fsyncs; fastest for ephemeral scratch DBs);
`Normal` sets `PRAGMA synchronous=NORMAL` (fsync on WAL checkpoints);
`Full` sets `PRAGMA synchronous=FULL` (fsync on every WAL transaction
commit for strict power-loss durability).

### `ValueKind`

```
export enum ValueKind {
    Int
    Float
    Text
    Blob
    Null
}
```

SQLite's five dynamic storage classes returned by `Stmt.ColumnType`.

### `WalConn`

```
export linear view struct WalConn
```

A leased connection from a `WalPool` (either the writer or one of the
concurrent readers). Linear: end the lease with `WalConn.Release()`.

### `WalConn.Db`

```
export WalConn.Db(&self): &Db from self
```

- Flows: The result borrows from self.

Returns a shared reference to the leased `Db` for preparing and
executing statements.

### `WalConn.Release`

```
export WalConn.Release(self)
```

Returns the leased connection to its `WalPool` and wakes a waiting task
if any. It first removes the time and instruction limits the holder set
(`Db.SetTimeLimit`, `Db.SetStepLimit`) and rolls back a transaction the
holder left open, so the next holder starts with no limit and in
autocommit mode. Cannot fail.

### `WalOptions`

```
export struct WalOptions {
    export readers: int
    export sync: SyncMode
    export busy_timeout_ms: i32
    export foreign_keys: bool
    export hardened: bool
    export cache_size_kib: i32
}
```

Configuration for `WalPool.Open`:

- `readers`: number of concurrent read-only connections (clamped to `[1, 64]`).
- `sync`: `SyncMode.Normal` or `SyncMode.Full`.
- `busy_timeout_ms`: SQLite busy timeout on every pooled connection.
- `foreign_keys`: whether to execute `PRAGMA foreign_keys=ON` on every connection.
- `hardened`: apply `Db.Harden` to each connection after configuring it.
- `cache_size_kib`: choose a suggested page cache size for **each** connection. For example, 2048 requests 2 MiB per reader and another 2 MiB for the writer. Either sign selects KiB. Zero keeps the SQLite default.

### `WalPool`

```
export linear mut view struct WalPool
```

A concurrent WAL connection pool over one file-backed SQLite database,
owning one read-write writer connection and `N` concurrent
`query_only=ON` reader connections. Linear: close with `WalPool.Close()`.
A `&WalPool` is `Send` and `Share`.

### `WalPool.Close`

```
export WalPool.Close(self)
```

Closes every reader connection, closes the writer connection, and frees
the pool's heap state. Cannot fail; all `WalConn` leases must be
released first.

### `WalPool.Open`

```
export WalPool.Open(h: &Heap, a: &Arena, io: Io, path: str, o: &WalOptions): Error!WalPool from h
```

- Flows: The result borrows from h.
- Errors: Error (Canceled, OutOfMemory, Busy, Misuse, Interrupted, Sqlite(code: i32))

Opens one read-write WAL writer and `o.readers` concurrent read-only
connections (`PRAGMA query_only=ON`) to `path`. Fails with `Misuse` for
in-memory paths (`""` or `":memory:"`).

### `WalPool.Reader`

```
export WalPool.Reader(&self, io: Io): Error!WalConn from self
```

- Flows: The result borrows from self.
- Errors: Error (Canceled, OutOfMemory, Busy, Misuse, Interrupted, Sqlite(code: i32))

Leases one free read-only WAL connection, parking on `io` if all reader
slots are busy and failing with `Canceled` if `io`'s scope is cancelled.

### `WalPool.Writer`

```
export WalPool.Writer(&self, io: Io): Error!WalConn from self
```

- Flows: The result borrows from self.
- Errors: Error (Canceled, OutOfMemory, Busy, Misuse, Interrupted, Sqlite(code: i32))

Leases the single read-write WAL writer connection, parking on `io`
while another task holds the writer and failing with `Canceled` if
`io`'s scope is cancelled.
