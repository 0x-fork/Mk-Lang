// Why: large request bodies (multi-megabyte uploads) should stream directly
// from the socket or HTTP/2 / HTTP/3 stream to the server handler without
// buffering the whole body in memory first.
//
// What: H1BodyState, H2BodyState, H3BodyState, NewH1BodyIn, Link.ReadBody,
// Link.BodyReader, and the protocol-specific streaming readers and completion
// checks.
//
// How: when ServerOptions.stream_bodies is true, each protocol attaches its
// per-request streaming state to Link. Link.ReadBody reads incremental pieces
// under request_header pacing while enforcing body_bytes (failing with
// TooLarge without buffering past the limit). Link.BodyReader wraps ReadBody
// in a std.core ReaderPort.

import std.core
import std.http.h3
import std.net
import std.task
import std.time

// H1BodyState tracks incremental HTTP/1.1 request body decoding (Content-Length
// or chunked) for one streaming request.
struct H1BodyState {
    rb: [8192]u8
    s: int
    e: int
    chunked: bool
    left: int
    read: i64
    limit: i64
    server_limit: i64
    used: int
    header_limit: int
    ck: Chunk
    done: bool
    too_large: bool
    bad: bool
    failed: bool
}

// H2BodyState tracks incremental HTTP/2 server request body reading.
struct H2BodyState {
    read: i64
    declared: i64
    limit: i64
    server_limit: i64
    done: bool
    too_large: bool
    bad: bool
    failed: bool
}

// H3BodyState tracks incremental HTTP/3 server request body reading.
struct H3BodyState {
    read: i64
    declared: i64
    limit: i64
    server_limit: i64
    done: bool
    too_large: bool
    failed: bool
}

const H1ChunkWireFactor: i64 = 6
const H1ChunkWirePad: i64 = 64

// H1ChunkWireBudget bounds total chunked framing + payload wire bytes passed
// to ChunkStep (preventing unbounded leading-zero / framing DoS while allowing
// up to limit decoded body bytes even in 1-byte chunks plus header_limit
// trailers/extensions).
H1ChunkWireBudget(limit: i64, header_limit: int): int {
    max_b := i64(MaxBody)
    if limit > (max_b - i64(header_limit) - H1ChunkWirePad) / H1ChunkWireFactor {
        return MaxBody
    }
    return int(limit * H1ChunkWireFactor + i64(header_limit) + H1ChunkWirePad)
}

// ClampBodyLimit clamps a handler-supplied body cap into [0, server_limit].
ClampBodyLimit(max_bytes: i64, server_limit: i64): i64 {
    if max_bytes < 0 {
        return 0
    }
    if max_bytes > server_limit {
        return server_limit
    }
    return max_bytes
}

// NewH1BodyIn places one H1BodyState in the request arena, seeded with the
// unread bytes pre that arrived in the same read as the request head.
NewH1BodyIn(
    a: &Arena,
    pre: []u8,
    chunked: bool,
    length: int,
    body_limit: int,
    used: int,
    header_limit: int,
): OutOfMemory!&Mutex[H1BodyState] from a {
    var st := H1BodyState(
        rb: [0; 8192],
        s: 0,
        e: pre.Len(),
        chunked: chunked,
        left: length,
        read: 0,
        limit: i64(body_limit),
        server_limit: i64(body_limit),
        used: used,
        header_limit: header_limit,
        ck: Chunk(state: CkSize, size: 0, digits: 0, off: 0, meta: 0),
        done: !chunked && length == 0,
        too_large: false,
        bad: false,
        failed: false,
    )
    if pre.Len() > 0 {
        (mut st.rb[0..pre.Len()]).CopyFrom(pre)
    }
    return &*try a.Put(Mutex[H1BodyState].New(st))
}

// H1DrainBody discards up to max_bytes of unread streaming request body so an
// HTTP/1.1 connection can stay alive after a handler returns early. The whole
// drain ends when pace has passed, not only each read, so a client that
// trickles a byte before each read limit cannot hold the connection for
// max_bytes reads; a body left unfinished closes the connection, with a
// lingering close (ServeConnLoop).
H1DrainBody(cell: &Mutex[?net.Conn], b: &Mutex[H1BodyState], io: Io, pace: time.Duration, max_bytes: int) {
    var discard: [16384]u8 = [0; 16384]
    var drained := 0
    var more := true
    scope ds := io.Scope() {
        ds.CancelAfter(pace)
        for more && drained < max_bytes {
            n := H1StreamReadStep(cell, b, io, pace, false, mut discard) else { 0 }
            if n == 0 {
                more = false
            }
            drained += n
        }
    }
}

// H1TakeoverRest copies any unread pipelined bytes left in b back into dst
// after the handler finishes, returning their count and body outcome flags.
H1FinishBody(b: &Mutex[H1BodyState], io: Io, dst: mut [8192]u8): (rest: int, done: bool, too_large: bool, bad: bool, failed: bool) {
    g := b.Lock(io.NoCancel()) else {
        Panic("http: a streaming body's NoCancel lock was cancelled")
    }
    st := g.Ref()
    rem := st.e - st.s
    if rem > 0 {
        (mut dst[0..rem]).CopyFrom(st.rb[st.s..st.e])
    }
    out := (rest: rem, done: st.done, too_large: st.too_large, bad: st.bad, failed: st.failed)
    g.Unlock()
    return out
}

// ReadCellStep reads into dst from cell; when paced is true it bounds the
// read by pace, distinguishing a timeout, a scope cancellation, and a peer EOF
// / transport failure. Callers already inside an enclosing paced scope (such
// as H1DrainBody) pass paced false to avoid recreating a timer scope per
// chunk.
ReadCellStep(cell: &Mutex[?net.Conn], io: Io, pace: time.Duration, paced: bool, dst: mut []u8): Error!int {
    var n := 0
    var expired := false
    if paced {
        scope rs := io.Scope() {
            rs.CancelAfter(pace)
            n = CellRead(cell, io, dst)
            if n == 0 {
                expired = rs.Expired()
            }
        }
    } else {
        n = CellRead(cell, io, dst)
    }
    if n > 0 {
        return n
    }
    if expired {
        fail time.TimedOut
    }
    try CancelCheck(io)
    fail ReadError
}

// ReadCellPaced reads into dst from cell bounded by pace, distinguishing a
// timeout, a scope cancellation, and a peer EOF / transport failure.
ReadCellPaced(cell: &Mutex[?net.Conn], io: Io, pace: time.Duration, dst: mut []u8): Error!int {
    return try ReadCellStep(cell, io, pace, true, dst)
}

H1StreamRead(cell: &Mutex[?net.Conn], b: &Mutex[H1BodyState], io: Io, pace: time.Duration, dst: mut []u8): Error!int {
    return try H1StreamReadStep(cell, b, io, pace, true, dst)
}

H1StreamReadStep(cell: &Mutex[?net.Conn], b: &Mutex[H1BodyState], io: Io, pace: time.Duration, paced: bool, dst: mut []u8): Error!int {
    var g := try b.Lock(io)
    defer g.Unlock()
    st := g.Mut()
    if st.too_large || st.read > st.limit {
        st.too_large = true
        fail TooLarge
    }
    if st.done {
        return 0
    }
    if st.bad {
        fail BadRequest(offset: 0)
    }
    if st.failed {
        fail ReadError
    }
    if !st.chunked {
        if st.read > st.limit || st.read + i64(st.left) > st.limit {
            st.too_large = true
            fail TooLarge
        }
        if st.left <= 0 {
            st.done = true
            return 0
        }
        if st.s < st.e {
            avail := st.e - st.s
            var k := if avail < st.left { avail } else { st.left }
            if dst.Len() < k {
                k = dst.Len()
            }
            (mut dst[0..k]).CopyFrom(st.rb[st.s..st.s + k])
            st.s += k
            st.left -= k
            st.read += i64(k)
            if st.left == 0 {
                st.done = true
            }
            return k
        }
        top := if st.left < dst.Len() { st.left } else { dst.Len() }
        n := ReadCellStep(cell, io, pace, paced, mut dst[0..top]) else e {
            st.failed = true
            fail e
        }
        st.left -= n
        st.read += i64(n)
        if st.left == 0 {
            st.done = true
        }
        return n
    }
    ck_budget := H1ChunkWireBudget(st.limit, st.header_limit)
    for st.ck.state != CkDone {
        if st.ck.state == CkData && i64(st.ck.size) > st.limit - st.read {
            st.too_large = true
            fail TooLarge
        }
        if st.s == st.e {
            st.s = 0
            st.e = 0
            n := ReadCellStep(cell, io, pace, paced, mut st.rb[0..HeadBuf]) else e {
                st.failed = true
                fail e
            }
            st.e = n
        }
        if st.ck.state == CkData {
            avail := st.e - st.s
            var k := if avail < st.ck.size { avail } else { st.ck.size }
            if dst.Len() < k {
                k = dst.Len()
            }
            (mut dst[0..k]).CopyFrom(st.rb[st.s..st.s + k])
            st.s += k
            st.ck.size -= k
            st.ck.off += k
            st.read += i64(k)
            if st.ck.size == 0 {
                st.ck.state = CkDataCR
            }
            return k
        }
        consumed := ChunkStep(mut st.ck, st.rb[st.s..st.e], ck_budget, st.used, st.header_limit) else e {
            match e {
                TooLarge {
                    st.too_large = true
                    fail TooLarge
                }
                _ {
                    st.bad = true
                    fail e
                }
            }
        }
        st.s += consumed
    }
    st.done = true
    return 0
}

H2StreamBodyRead(t: H2FlushTarget, b: &Mutex[H2BodyState], io: Io, pace: time.Duration, dst: mut []u8): Error!int {
    var g := try b.Lock(io)
    defer g.Unlock()
    st := g.Mut()
    if st.too_large || st.read > st.limit {
        st.too_large = true
        fail TooLarge
    }
    if st.done {
        return 0
    }
    if st.bad {
        fail BadRequest(offset: 0)
    }
    if st.failed {
        fail ReadError
    }
    if st.declared >= 0 && st.declared > st.limit {
        st.too_large = true
        fail TooLarge
    }
    rem := st.limit - st.read
    var want := dst.Len()
    if i64(want) - 1 > rem {
        want = int(rem) + 1
    }
    if want < 1 {
        want = 1
    }
    var n := 0
    var err: ?Error = none
    scope rs := io.Scope() {
        rs.CancelAfter(pace)
        n = t.conn.ReadRequest(io, t.stream, mut dst[0..want]) else e {
            canceled := match e {
                Canceled { true }
                _ { false }
            }
            if task.LimitHit(&rs, canceled) {
                err = some(time.TimedOut)
            } else {
                err = some(MapH2Error(e))
            }
            0
        }
    }
    if e := err {
        match e {
            TooLarge { st.too_large = true }
            BadRequest(offset: _) { st.bad = true }
            _ { st.failed = true }
        }
        fail e
    }
    if n == 0 {
        st.done = true
        return 0
    }
    if i64(n) > st.limit - st.read {
        st.too_large = true
        fail TooLarge
    }
    st.read += i64(n)
    return n
}

H3StreamBodyRead(ex: &h3.Exchange, b: &Mutex[H3BodyState], io: Io, pace: time.Duration, dst: mut []u8): Error!int {
    var g := try b.Lock(io)
    defer g.Unlock()
    st := g.Mut()
    if st.too_large || st.read > st.limit {
        st.too_large = true
        if !st.done {
            ex.StopReading(h3.H3NoError)
        }
        fail TooLarge
    }
    if st.done {
        return 0
    }
    if st.failed {
        fail ReadError
    }
    if st.declared >= 0 && st.declared > st.limit {
        st.too_large = true
        ex.StopReading(h3.H3NoError)
        fail TooLarge
    }
    rem := st.limit - st.read
    var want := dst.Len()
    if rem >= 0 && i64(want) - 1 > rem {
        want = int(rem) + 1
    }
    if want < 1 {
        want = 1
    }
    var n := 0
    var err: ?Error = none
    scope rs := io.Scope() {
        rs.CancelAfter(pace)
        n = ex.Read(io, mut dst[0..want]) else e {
            canceled := match e {
                Canceled { true }
                _ { false }
            }
            if task.LimitHit(&rs, canceled) {
                err = some(time.TimedOut)
            } else {
                err = some(MapH3Error(e))
            }
            0
        }
    }
    if e := err {
        match e {
            TooLarge {
                st.too_large = true
                ex.StopReading(h3.H3NoError)
            }
            _ { st.failed = true }
        }
        fail e
    }
    if n == 0 {
        st.done = true
        return 0
    }
    if i64(n) > st.limit - st.read {
        st.too_large = true
        ex.StopReading(h3.H3NoError)
        fail TooLarge
    }
    st.read += i64(n)
    return n
}

/// Reads the next chunk of a streaming request body into buf, returning 0 at
/// end of body. Requires ServerOptions.stream_bodies; when stream_bodies is
/// false (the body was already buffered into Request.body), returns 0. Works
/// uniformly across HTTP/1.1 (Content-Length and chunked), HTTP/2, and HTTP/3.
/// Errors: TooLarge when body_bytes is exceeded, BadRequest on malformed
/// framing, time.TimedOut when no byte arrives within request_header, Canceled,
/// ReadError, or net.Error. O(bytes read); allocates nothing.
export Link.ReadBody(&self, io: Io, buf: mut []u8): Error!int {
    if buf.Len() == 0 {
        try CancelCheck(io)
        return 0
    }
    if b := self.h1_body {
        if cell := self.cell {
            return try H1StreamRead(cell, b, io, self.pace, buf)
        }
        fail ReadError
    }
    if b := self.h2_body {
        if t := self.h2 {
            return try H2StreamBodyRead(t, b, io, self.pace, buf)
        }
        fail ReadError
    }
    if b := self.h3_body {
        if ex := self.h3 {
            return try H3StreamBodyRead(ex, b, io, self.pace, buf)
        }
        fail ReadError
    }
    return 0
}

LinkBodyFill(l: &Link, io: Io, dst: mut []u8): ReadError!int {
    return l.ReadBody(io, dst) else {
        fail ReadError
    }
}

const LinkBodyReads = core.ReadPort[Link].New(LinkBodyFill)

/// Adjusts the maximum streaming request body size for the current request,
/// clamped to [0, ServerOptions.body_bytes]. Requires
/// ServerOptions.stream_bodies; otherwise a no-op. Subsequent ReadBody and
/// BodyReader calls enforce the new cap immediately at the HTTP/1.1, HTTP/2,
/// or HTTP/3 stream layer, failing with TooLarge without reading past
/// max_bytes. O(1); allocates nothing.
export Link.SetBodyLimit(&self, max_bytes: i64) {
    nc := self.io.NoCancel()
    if b := self.h1_body {
        var g := b.Lock(nc) else {
            Panic("http: a streaming body's NoCancel lock was cancelled")
        }
        defer g.Unlock()
        st := g.Mut()
        st.limit = ClampBodyLimit(max_bytes, st.server_limit)
        if st.read > st.limit {
            st.too_large = true
        }
        return
    }
    if b := self.h2_body {
        var g := b.Lock(nc) else {
            Panic("http: a streaming body's NoCancel lock was cancelled")
        }
        defer g.Unlock()
        st := g.Mut()
        st.limit = ClampBodyLimit(max_bytes, st.server_limit)
        if st.read > st.limit {
            st.too_large = true
        }
        return
    }
    if b := self.h3_body {
        var g := b.Lock(nc) else {
            Panic("http: a streaming body's NoCancel lock was cancelled")
        }
        st := g.Mut()
        st.limit = ClampBodyLimit(max_bytes, st.server_limit)
        if st.read > st.limit {
            st.too_large = true
        }
        g.Unlock()
    }
}

/// A buffered Reader over this request's streaming body, using buf as its
/// buffer (pass an empty slice for unbuffered reads). Requires
/// ServerOptions.stream_bodies; otherwise reads 0 (EOF) immediately. Any error
/// from ReadBody becomes ReadError. O(1); allocates nothing.
export Link.BodyReader(&self, io: Io, buf: mut []u8): Reader from self, buf {
    return (&LinkBodyReads).Reader(io, self, buf)
}
