// Why: reading a row column by column (ColumnType, then Int, Str, ...) takes the connection lock once per call,
// and with it a task lookup, so a 20-row, 5-column result spends more time in lock and unlock than in SQLite.
//
// What: ColumnValue, Stmt.RowBytes and Stmt.ReadRow, which read the whole current row under one lock, and
// RowStep and Stmt.StepRow, which step to the next row and read it under one hold of the lock.
//
// How: both hold the connection lock (as the per-column readers do) for one pass over the row's columns.
// ReadRow copies text and blobs into the caller's arena, so its values outlive the next Step; RowBytes lets a
// caller that bounds what it keeps count a row before copying it. Text that is not UTF-8 reads as "", as Str
// gives it.

import c.sqlite3
import std.raw
import std.runtime

/// One column of a row, as ReadRow copies it.
export enum ColumnValue {
    Null
    Int(v: i64)
    Float(v: f64)
    Text(v: str)
    Blob(v: []u8)
}

/// The bytes of text and blob in the current row (what ReadRow would copy). O(columns) under one lock.
export Stmt.RowBytes(&self): int {
    g := self.HoldDb()
    total := RowBytesLocked(self.s)
    g.Unlock()
    return total
}

// RowBytesLocked is RowBytes' pass over the columns of s; the caller holds the connection lock.
RowBytesLocked(s: *sqlite3.Sqlite3Stmt): int {
    var total := 0
    unsafe "s is a live statement of a Db whose lock the caller holds" {
        n := sqlite3.sqlite3_column_count(s)
        for c in 0..n {
            kind := sqlite3.sqlite3_column_type(s, c)
            if kind == ColText || kind == ColBlob {
                total += int(sqlite3.sqlite3_column_bytes(s, c))
            }
        }
    }
    return total
}

/// What Stmt.StepRow found: the statement is done; a row, read (its columns, and the bytes of its text and
/// blobs, as RowBytes counts them); or a row whose text and blobs passed the caller's bound, not read.
export enum RowStep {
    Done
    Row(cols: []ColumnValue, bytes: int)
    TooLarge(bytes: int)
}

/// Step, RowBytes and ReadRow under one hold of the connection lock: steps the statement to its next row and,
/// when the row's text and blobs take at most max_bytes, copies it into a as ReadRow does. A caller that reads
/// every row so (a query's result, bounded) takes the lock once a row instead of once a call. Fails as Step
/// does, and with OutOfMemory when a runs out; after TooLarge the row is still current. O(columns + bytes)
/// plus the step.
export Stmt.StepRow(mut self, io: Io, a: &Arena, max_bytes: int): Error!RowStep from a {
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
    if res.rc == sqlite3.SqliteDone {
        g.Unlock()
        return RowStep.Done
    }
    if res.rc != sqlite3.SqliteRow {
        g.Unlock()
        fail Fail(res.rc)
    }
    n := RowBytesLocked(self.s)
    if n > max_bytes {
        g.Unlock()
        return RowStep.TooLarge(bytes: n)
    }
    cols := ReadRowLocked(a, self.s) else {
        g.Unlock()
        fail OutOfMemory
    }
    g.Unlock()
    return RowStep.Row(cols: cols, bytes: n)
}

/// Every column of the current row, text and blobs copied into a. A row is the same as ColumnType followed by
/// Int, Float, Str or Blob for each column would read it, under one lock. Fails with OutOfMemory when a runs
/// out. O(columns + bytes).
export Stmt.ReadRow(&self, a: &Arena): OutOfMemory![]ColumnValue from a {
    g := self.HoldDb()
    out := ReadRowLocked(a, self.s) else {
        g.Unlock()
        fail OutOfMemory
    }
    g.Unlock()
    return out
}

// ReadRowLocked is ReadRow's pass over the columns of s; the caller holds the connection lock.
ReadRowLocked(a: &Arena, s: *sqlite3.Sqlite3Stmt): OutOfMemory![]ColumnValue from a {
    // Reserve once before copying any text or blob. Interleaving those
    // allocations with list growth would strand the old buffers in a.
    unsafe "s is a live statement of a Db whose lock the caller holds; each column's bytes stay valid until the next Step" {
        n := sqlite3.sqlite3_column_count(s)
        var out := try List[ColumnValue].WithCapacity(a, int(n))
        for c in 0..n {
            kind := sqlite3.sqlite3_column_type(s, c)
            if kind == ColInt {
                try out.Push(ColumnValue.Int(v: sqlite3.sqlite3_column_int64(s, c)))
            } else if kind == ColFloat {
                try out.Push(ColumnValue.Float(v: sqlite3.sqlite3_column_double(s, c)))
            } else if kind == ColText {
                p := sqlite3.sqlite3_column_text(s, c)
                t := try CopyColumnText(a, p, sqlite3.sqlite3_column_bytes(s, c))
                try out.Push(ColumnValue.Text(v: t))
            } else if kind == ColBlob {
                p := sqlite3_column_blob(s, c)
                b := try CopyColumnBlob(a, p, sqlite3.sqlite3_column_bytes(s, c))
                try out.Push(ColumnValue.Blob(v: b))
            } else {
                try out.Push(ColumnValue.Null)
            }
        }
        return out.Done()[..]
    }
}

// CopyColumnText copies n bytes at p into a as text: "" for none, or for bytes that are not UTF-8.
CopyColumnText(a: &Arena, p: *u8, n: i32): OutOfMemory!str from a {
    if raw.IsNull(p) || n <= 0 {
        return ""
    }
    unsafe "p holds n bytes of the current row, valid until the next Step" {
        s := str.From(raw.Slice(p, int(n))) else {
            return ""
        }
        return try a.Dup(s)
    }
}

// CopyColumnBlob copies n bytes at p into a.
CopyColumnBlob(a: &Arena, p: *u8, n: i32): OutOfMemory![]u8 from a {
    var out := List[u8].New(a)
    if raw.IsNull(p) || n <= 0 {
        return out.Done()[..]
    }
    unsafe "p holds n bytes of the current row, valid until the next Step" {
        try out.Extend(raw.Slice(p, int(n)))
    }
    return out.Done()[..]
}
