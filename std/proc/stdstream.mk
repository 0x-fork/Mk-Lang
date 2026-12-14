// Why: a task that holds only an Io still writes to the process's standard
// output and standard error: System, whose Stdout and Print do, is neither
// Send nor Share and stays with Main, and std.log's sinks put a level
// first. Lines from many tasks must come out whole, in order with what
// System's writers buffered, with nothing added.
//
// What: StdStream (Stdout, Stderr), with Write and Line.
//
// How: each call is one write of the stream through io's stdio entry
// (core.IoStdio, as a std.log sink writes a record): under the stream's
// lock, after the bytes System's writers buffered, and drained before it
// returns. Line copies its text and the newline into one buffer first, on
// the stack up to LineStack bytes, else in an arena on the process heap,
// so a line is one write too.

import std.core
import std.rt

/// One of this process's standard output streams. A plain value, Send and
/// Share, so any task may hold it and write with an Io alone.
///
/// Every write goes out whole: under the stream's lock, after the bytes
/// System.Stdout's (or Stderr's) writers and Print have buffered, and out
/// of the process before the call returns. So writes from many tasks,
/// std.log's records and System's writes never split one another, and
/// each comes out after what was buffered before it. Bytes written to
/// System's writers after it stay buffered, as ever, until their flush, a
/// read of stdin, the next write here or std.log's next record, or the
/// program's end.
export enum StdStream {
    /// Standard output, where System.Stdout and Print write.
    Stdout
    /// Standard error, where System.Stderr and PrintErr write.
    Stderr
}

// LineStack is the most bytes, newline included, Line builds on the stack;
// a longer line is built in an arena on the process heap.
const LineStack: int = 4096

// Newline is the byte Line appends.
const Newline: u8 = 0x0A

// Index is the process stream number core.IoStdio takes.
StdStream.Index(self): u32 {
    return match self {
        .Stdout { 0 }
        .Stderr { 1 }
    }
}

/// Writes data to the stream as it is, whole, with one write: nothing is
/// added, so a line is data ending with its newline. Not a cancellation
/// point: a cancelled task's write still goes out.
///
/// Fails with WriteError when the write fails, and on an Io that reaches no
/// process stream. Under a std.sim Io (or a Recorder or Replayer) it writes
/// to this process's stream all the same, as std.log does. O(data and the
/// bytes buffered before it); allocates nothing.
export StdStream.Write(self, io: Io, data: []u8): WriteError!void {
    r := core.IoStdio(io, self.Index(), data)
    if r.err != core.SysErr.None {
        fail WriteError
    }
}

/// Writes text and a newline to the stream as one write, so the line comes
/// out whole, with no prefix and no cut, as Write writes. Not a
/// cancellation point.
///
/// Fails with WriteError as Write does, and with OutOfMemory, writing
/// nothing, when a line of 4,096 bytes or more (its newline included)
/// cannot be copied. O(text): a line of up to 4,095 bytes of text is
/// copied on the stack; a longer one into an arena on the process heap,
/// freed before Line returns.
export StdStream.Line(self, io: Io, text: str): WriteError|OutOfMemory!void {
    n := text.Len()
    if n < LineStack {
        var buf: [LineStack]u8 = [0; LineStack]
        (mut buf[0..n]).CopyFrom(text.AsBytes())
        buf[n] = Newline
        try self.Write(io, buf[0..n + 1])
        return
    }
    var a := try Arena.New(rt.ProcessHeap())
    defer a.Free()
    var b := try a.Slice[u8](n + 1)
    (mut b[0..n]).CopyFrom(text.AsBytes())
    b[n] = Newline
    try self.Write(io, b[..])
}
