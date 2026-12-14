// Why: SendMany and SendFramed promise the bytes of one Send per message
// in fewer writes, with Send's rules for a bad message, a cancel and a
// failed write, and a ServerFrame is shared by many connections on many
// tasks and freed by the last.
// What: blocks comparing the wire of SendMany and SendFramed with one Send
// per message (server and client, with and without permessage-deflate),
// counting their writes, refusing bad text, a client connection and a
// deflated frame on a plain one, cancelled while waiting for the write
// lock, interrupted at each write, a peer gone mid-batch, delivery between
// two connections, one frame shared by sixteen connections on sixteen
// tasks, and what a frame holds against what the heap was asked.
// How: under std.sim's loopback network, with the Cut transport of
// tests_sweep.mk to count and interrupt writes; a frame's held bytes
// against the test build's live-allocation counters; run by mk test
// --std=std.websocket and std/std-ws_blocks_test.go.

import std.net
import std.rt
import std.sim

// LowerA and Alphabet make Letters' text.
const LowerA: u8 = 0x61
const Alphabet: int = 26

// WireRoom is the most bytes Wire reads.
const WireRoom: int = 1 << 20

// Never is a Cut call number no test reaches: a Cut that never cuts.
const Never: int = 1 << 30

// Letters is n bytes of lowercase ASCII from letter from on, in a: valid
// UTF-8 that compresses.
Letters(a: &Arena, n: int, from: int): OutOfMemory![]u8 from a {
    b := try a.Slice[u8](n)
    for i in 0..n {
        b[i] = LowerA + Trunc[u8]((i + from) % Alphabet)
    }
    return b[..]
}

// Msgs is messages of Letters, one of each size in sizes, then small of 50
// bytes, in a.
Msgs(a: &Arena, sizes: []int, small: int): OutOfMemory![][]u8 from a {
    var xs := try List[[]u8].WithCapacity(a, sizes.Len() + small)
    for i in 0..sizes.Len() {
        try xs.Push(try Letters(a, sizes[i], i))
    }
    for i in 0..small {
        try xs.Push(try Letters(a, 50, i))
    }
    return xs.Done()[..]
}

// Way is how Sent sends its messages: one Send each, one SendMany, or one
// SendFramed of frames FrameServer (FrameServerDeflated on a connection
// that negotiated permessage-deflate) made of them.
enum Way {
    Each
    Many
    Framed
}

// FreeFrame ends one handle.
FreeFrame(f: ServerFrame) {
    f.Free()
}

// PushFrame makes a ServerFrame of m, as text, deflated or not, onto fl.
PushFrame(fl: mut HeapList[ServerFrame], h: &Heap, io: Io, deflate: bool, m: []u8): Error!void {
    f := if deflate { try FrameServerDeflated(h, io, Kind.Text, m) } else { try FrameServer(h, Kind.Text, m) }
    fl.Push(h.Alloc(), f) else e {
        f.Free()
        fail e
    }
}

// MakeFrames makes a ServerFrame of each of msgs, as text, onto fl,
// deflated or not.
MakeFrames(fl: mut HeapList[ServerFrame], h: &Heap, io: Io, deflate: bool, msgs: [][]u8): Error!void {
    for m in msgs {
        try PushFrame(fl, h, io, deflate, m)
    }
}

// Sent sends msgs on c as text the way w says: CodeOf its error, -1 when
// none.
Sent(c: &Conn, h: &Heap, io: Io, w: Way, msgs: [][]u8): int {
    match w {
        .Each {
            for m in msgs {
                c.Send(io, Kind.Text, m) else e {
                    return CodeOf(e)
                }
            }
        }
        .Many {
            c.SendMany(io, Kind.Text, msgs) else e {
                return CodeOf(e)
            }
        }
        .Framed {
            var fl := HeapList[ServerFrame].New(h.Alloc())
            var code := -1
            MakeFrames(mut fl, h, io, c.PermessageDeflate(), msgs) else e {
                code = CodeOf(e)
            }
            if code == -1 {
                c.SendFramed(io, fl.Items()) else e {
                    code = CodeOf(e)
                }
            }
            fl.FreeEach(h.Alloc(), FreeFrame)
            return code
        }
    }
    return -1
}

// SendWay sends msgs on c (Sent), then shuts c's write direction so its
// peer reads to the end, and notes Sent's result in code.
SendWay(c: &Conn, h: &Heap, io: Io, w: Way, msgs: [][]u8, code: &Mutex[int]) {
    r := Sent(c, h, io, w, msgs)
    c.conn.Shutdown(io, net.Shutdown.Write) else {}
    Note(code, io, r)
}

// ReadToEnd reads c into buf until its end: the bytes read.
ReadToEnd(c: &net.Conn, io: Io, buf: mut []u8): net.Error!int {
    var got := 0
    for {
        k := try c.Read(io, mut buf[got..])
        if k == 0 {
            return got
        }
        got += k
    }
}

// Wire is what the raw peer of a connection, client side or not, with
// permessage-deflate or not, reads into buf while w sends msgs on it,
// under a Sim of seed: the bytes read (-1 when the read failed) and
// Sent's result.
Wire(sys: &System, seed: u64, client: bool, deflate: bool, w: Way, msgs: [][]u8, buf: mut []u8): Error!(n: int, code: int) {
    var sm := try sim.Sim.New(sys.arena, seed)
    defer sm.Free()
    io := sm.Io()
    o := DefaultOptions
    (ws: ws0, raw) := try RawPair(sys.heap, io, client, &o)
    var ws := ws0
    ws.box.Mut().deflate = deflate
    code := Mutex[int].New(-9)
    var n := -1
    scope s := io.Scope() {
        s.go SendWay(&ws, sys.heap, io, w, msgs, &code)
        n = ReadToEnd(&raw, io, buf) else { -1 }
    }
    ws.Abandon()
    raw.Abandon()
    return (n: n, code: Noted(&code, io))
}

test "SendMany and SendFramed put on the wire the bytes of one Send per message: server and client, with and without permessage-deflate, empty, short, 16- and 64-bit lengths and over the write chunk" (sys: &System) {
    sizes: [11]int = [0, 1, 5, 125, 126, 300, 20000, 65535, 65536, 70000, 3]
    // At most 64 messages a client run: one fetch of the key pool, so the
    // two Sims hand out the same keys.
    msgs := try Msgs(sys.arena, &sizes, 40)
    each := try sys.arena.Slice[u8](WireRoom)
    other := try sys.arena.Slice[u8](WireRoom)
    for client in [false, true] {
        for deflate in [false, true] {
            (n: ne, code: ce) := try Wire(sys, 70, client, deflate, Way.Each, msgs, mut each[..])
            Assert(ce == -1 && ne > 0 && ne < WireRoom)
            (n: nm, code: cm) := try Wire(sys, 70, client, deflate, Way.Many, msgs, mut other[..])
            Assert(cm == -1 && nm == ne && SameBytes(other[0..nm], each[0..ne]))
            (n: nf, code: cf) := try Wire(sys, 70, client, deflate, Way.Framed, msgs, mut other[..])
            if client {
                // A client's frames must be masked: refused, nothing sent.
                Assert(cf == int(CloseProtocol) && nf == 0)
            } else {
                Assert(cf == -1 && nf == ne && SameBytes(other[0..nf], each[0..ne]))
            }
        }
    }
}

// Is reports whether r is calls writes and code.
Is(r: (calls: int, code: int), calls: int, code: int): bool {
    return r.calls == calls && r.code == code
}

// Writes is the transport writes Sent makes on a connection over a Cut
// that never cuts, client side or not, and Sent's result.
Writes(sys: &System, io: Io, client: bool, w: Way, msgs: [][]u8): Error!(calls: int, code: int) {
    count := Mutex[int].New(0)
    o := DefaultOptions
    c := try SinkConn(sys.heap, &count, Never)
    ws := Wrap(sys.heap, c, client, &o, "".AsBytes()) else e {
        c.Abandon()
        fail e
    }
    code := Sent(&ws, sys.heap, io, w, msgs)
    calls := Seen(&count, io)
    ws.Abandon()
    return (calls: calls, code: code)
}

test "a batch of small frames goes out in one write, and a long batch in as few as the 16 KiB buffer allows, where one Send each makes a write per frame" (sys: &System) {
    var sm := try sim.Sim.New(sys.arena, 71)
    defer sm.Free()
    io := sm.Io()
    none_sized: [0]int = []
    small := try Msgs(sys.arena, &none_sized, 100)
    long := try Msgs(sys.arena, &none_sized, 3000)
    for client in [false, true] {
        Assert(Is(try Writes(sys, io, client, Way.Each, small), 100, -1))
        Assert(Is(try Writes(sys, io, client, Way.Many, small), 1, -1))
        // 3000 frames of 52 or 56 bytes: 156,000 or 168,000 bytes, 10 or
        // 11 full buffers and the rest.
        (calls, code) := try Writes(sys, io, client, Way.Many, long)
        Assert(code == -1 && calls == (if client { 11 } else { 10 }))
    }
    Assert(Is(try Writes(sys, io, false, Way.Framed, small), 1, -1))
    Assert(Is(try Writes(sys, io, false, Way.Framed, long), 10, -1))
    // A long payload goes out with the staged bytes in one vectored write,
    // which a Cut sees as one write per part.
    sizes: [3]int = [100, 100000, 100]
    mixed := try Msgs(sys.arena, &sizes, 0)
    Assert(Is(try Writes(sys, io, false, Way.Many, mixed), 3, -1))
    Assert(Is(try Writes(sys, io, true, Way.Many, mixed), 7, -1))
}

test "SendMany refuses a batch with a text message that is not UTF-8, FrameServer refuses such text, and SendFramed refuses a client connection and a deflated frame on a plain one, each sending nothing and leaving the connection usable" (sys: &System) {
    var sm := try sim.Sim.New(sys.arena, 72)
    defer sm.Free()
    io := sm.Io()
    o := DefaultOptions
    bad: [2]u8 = [0xC3, 0x28]
    msgs: [4][]u8 = ["one".AsBytes(), "two".AsBytes(), &bad, "four".AsBytes()]
    for client in [false, true] {
        count := Mutex[int].New(0)
        c := try SinkConn(sys.heap, &count, Never)
        ws := Wrap(sys.heap, c, client, &o, "".AsBytes()) else e {
            c.Abandon()
            fail e
        }
        onerr ws.Abandon()
        var code := -1
        ws.SendMany(io, Kind.Text, &msgs) else e {
            code = CodeOf(e)
        }
        Assert(code == int(CloseBadData) && Seen(&count, io) == 0)
        // As bytes the same batch is fine, in one write.
        try ws.SendMany(io, Kind.Binary, &msgs)
        Assert(Seen(&count, io) == 1)
        var fl := HeapList[ServerFrame].New(sys.heap.Alloc())
        var ok := true
        PushFrame(mut fl, sys.heap, io, false, "hi".AsBytes()) else {
            ok = false
        }
        PushFrame(mut fl, sys.heap, io, true, "hi".AsBytes()) else {
            ok = false
        }
        ok = ok && !fl.Items()[0].Deflated() && fl.Items()[0].Len() == 4 && fl.Items()[1].Deflated()
        // A client must mask; a plain server cannot take RSV1.
        code = -1
        ws.SendFramed(io, fl.Items()) else e {
            code = CodeOf(e)
        }
        ok = ok && code == int(CloseProtocol) && Seen(&count, io) == 1
        if !client {
            ws.SendFramed(io, fl.Items()[0..1]) else {
                ok = false
            }
            ok = ok && Seen(&count, io) == 2
        }
        fl.FreeEach(sys.heap.Alloc(), FreeFrame)
        Assert(ok)
        try ws.Send(io, Kind.Text, "ok".AsBytes())
        Assert(Seen(&count, io) == (if client { 2 } else { 3 }))
        ws.Abandon()
    }
    f := FrameServer(sys.heap, Kind.Text, &bad) else e {
        Assert(CodeOf(e) == int(CloseBadData))
        return
    }
    f.Free()
    Assert(false)
}

test "an empty SendMany or SendFramed sends nothing and succeeds; on a failed connection it reports the failure" (sys: &System) {
    var sm := try sim.Sim.New(sys.arena, 73)
    defer sm.Free()
    io := sm.Io()
    none_msgs: [0][]u8 = []
    Assert(Is(try Writes(sys, io, true, Way.Many, &none_msgs), 0, -1))
    Assert(Is(try Writes(sys, io, false, Way.Many, &none_msgs), 0, -1))
    Assert(Is(try Writes(sys, io, false, Way.Framed, &none_msgs), 0, -1))
    // A connection failed by a cut write reports it, empty batch or not.
    count := Mutex[int].New(0)
    o := DefaultOptions
    c := try SinkConn(sys.heap, &count, 1)
    ws := Wrap(sys.heap, c, false, &o, "".AsBytes()) else e {
        c.Abandon()
        fail e
    }
    onerr ws.Abandon()
    scope s := io.Scope() {
        s.go CutAt(&s, io, &count, 1)
        ws.Send(io, Kind.Text, "x".AsBytes()) else {}
        s.Cancel()
    }
    Assert(Sent(&ws, sys.heap, io, Way.Many, &none_msgs) == 3)
    Assert(Sent(&ws, sys.heap, io, Way.Framed, &none_msgs) == 3)
    Assert(Seen(&count, io) == 1)
    ws.Abandon()
}

test "a SendMany or SendFramed cancelled while it waits for the write lock sends nothing and leaves the connection usable" (sys: &System) {
    var sm := try sim.Sim.New(sys.arena, 74)
    defer sm.Free()
    io := sm.Io()
    o := DefaultOptions
    msgs: [3][]u8 = ["x".AsBytes(), "y".AsBytes(), "z".AsBytes()]
    for client in [true, false] {
        for w in [Way.Many, Way.Framed] {
            if client && w == Way.Framed {
                continue
            }
            count := Mutex[int].New(0)
            c := try SinkConn(sys.heap, &count, Never)
            ws := Wrap(sys.heap, c, client, &o, "".AsBytes()) else e {
                c.Abandon()
                fail e
            }
            onerr ws.Abandon()
            hv := ws.box.Ref()
            try hv.wl.Acquire(io, 1)
            var code := -1
            scope s := io.Scope() {
                s.go CancelAt(&s, io, 1_000_000)
                code = Sent(&ws, sys.heap, io, w, &msgs)
            }
            Assert(code == 3 && Seen(&count, io) == 0)
            hv.wl.Release(1)
            Assert(Sent(&ws, sys.heap, io, w, &msgs) == -1)
            try ws.Ping(io, "p".AsBytes())
            Assert(Seen(&count, io) == 2)
            ws.Abandon()
        }
    }
}

// SentAt sends msgs the way w says on a Conn over a Cut sink cut at call
// at, client side or not: Sent's result, the next Recv's CodeOf after a
// failure (-1 otherwise), and the calls the transport saw.
SentAt(sys: &System, io: Io, client: bool, w: Way, msgs: [][]u8, at: int): Error!(code: int, later: int, calls: int) {
    count := Mutex[int].New(0)
    o := DefaultOptions
    c := try SinkConn(sys.heap, &count, at)
    ws := Wrap(sys.heap, c, client, &o, "".AsBytes()) else e {
        c.Abandon()
        fail e
    }
    var code := -1
    scope s := io.Scope() {
        s.go CutAt(&s, io, &count, at)
        code = Sent(&ws, sys.heap, io, w, msgs)
        s.Cancel()
    }
    calls := Seen(&count, io)
    later := if code == -1 { -1 } else { RecvCode(&ws, sys.arena, io) }
    ws.Abandon()
    return (code: code, later: later, calls: calls)
}

test "SendMany and SendFramed interrupted at each write they make fail with Canceled and leave the connection failed, as Send does" (sys: &System) {
    var sm := try sim.Sim.New(sys.arena, 75)
    defer sm.Free()
    io := sm.Io()
    sizes: [4]int = [16000, 16000, 40000, 16000]
    msgs := try Msgs(sys.arena, &sizes, 3)
    for client in [true, false] {
        for w in [Way.Many, Way.Framed] {
            if client && w == Way.Framed {
                continue
            }
            (code, later: _, calls: want) := try SentAt(sys, io, client, w, msgs, Never)
            Assert(code == -1 && want >= 4)
            var cuts := 0
            for at in 1..want + 2 {
                (code: code2, later, calls) := try SentAt(sys, io, client, w, msgs, at)
                if code2 == -1 {
                    Assert(calls == want)
                    break
                }
                Assert(code2 == 3 && later == 3 && calls == at)
                cuts += 1
            }
            Assert(cuts == want)
        }
    }
}

test "a peer gone before a batch fails SendMany and SendFramed with the transport's error, stored as Send stores it, and every later call reports it" (sys: &System) {
    var sm := try sim.Sim.New(sys.arena, 76)
    defer sm.Free()
    io := sm.Io()
    o := DefaultOptions
    none_sized: [0]int = []
    msgs := try Msgs(sys.arena, &none_sized, 20000)
    for w in [Way.Each, Way.Many, Way.Framed] {
        (ws, raw) := try RawPair(sys.heap, io, false, &o)
        onerr ws.Abandon()
        raw.Abandon()
        first := Sent(&ws, sys.heap, io, w, msgs)
        Assert(first != -1)
        Assert(Sent(&ws, sys.heap, io, Way.Many, msgs) == first)
        Assert(Sent(&ws, sys.heap, io, Way.Each, msgs) == first)
        Assert(RecvCode(&ws, sys.arena, io) == first)
        ws.Abandon()
    }
}

// Pump sends n messages of Letters on c with SendMany, k a batch, as kind.
Pump(c: &Conn, h: &Heap, io: Io, kind: Kind, n: int, k: int) {
    var a := Arena.New(h) else {
        return
    }
    var i := 0
    for i < n {
        var xs := List[[]u8].WithCapacity(&a, k) else {
            a.Free()
            return
        }
        for j in 0..k {
            m := Letters(&a, (i + j) * 37 % 3000, i + j) else {
                a.Free()
                return
            }
            xs.Push(m) else {
                a.Free()
                return
            }
        }
        c.SendMany(io, kind, xs.Done()[..]) else {
            a.Free()
            return
        }
        a.Reset()
        i += k
    }
    a.Free()
}

test "SendMany between two connections delivers every message whole and in order, both ways, text and binary, with and without permessage-deflate" (sys: &System) {
    var sm := try sim.Sim.New(sys.arena, 77)
    defer sm.Free()
    io := sm.Io()
    o := DefaultOptions
    for deflate in [false, true] {
        (cl: cl0, sv: sv0) := try WsPair(sys.heap, io, &o)
        var cl := cl0
        var sv := sv0
        onerr cl.Abandon()
        onerr sv.Abandon()
        cl.box.Mut().deflate = deflate
        sv.box.Mut().deflate = deflate
        for kind in [Kind.Text, Kind.Binary] {
            scope s := io.Scope() {
                s.go Pump(&sv, sys.heap, io, kind, 60, 12)
                s.go Pump(&cl, sys.heap, io, kind, 60, 12)
                var a := try Arena.New(sys.heap)
                defer a.Free()
                for i in 0..60 {
                    m := try cl.Recv(&a, io)
                    want := try Letters(&a, i * 37 % 3000, i)
                    Assert(m.kind == kind && SameBytes(m.data, want))
                    m2 := try sv.Recv(&a, io)
                    Assert(m2.kind == kind && SameBytes(m2.data, want))
                    a.Reset()
                }
            }
        }
        sv.Abandon()
        cl.Abandon()
    }
}

// FanOut sends f on ws with SendFramed and checks that raw reads want:
// adds 1 to bad when it does not; frees f and both connections.
FanOut(ws: Conn, raw: net.Conn, f: ServerFrame, h: &Heap, io: Io, want: []u8, bad: &Mutex[int]) {
    var fl := HeapList[ServerFrame].New(h.Alloc())
    var ok := true
    fl.Push(h.Alloc(), f) else {
        f.Free()
        ok = false
    }
    if ok {
        ws.SendFramed(io, fl.Items()) else {
            ok = false
        }
    }
    fl.FreeEach(h.Alloc(), FreeFrame)
    var got: [64]u8 = [0; 64]
    if ok {
        ReadN(&raw, io, mut got, want.Len()) else {
            ok = false
        }
    }
    if !ok || !SameBytes(got[0..want.Len()], want) {
        var g := bad.Lock(io.NoCancel()) else {
            ws.Abandon()
            raw.Abandon()
            return
        }
        *g.Mut() += 1
        g.Unlock()
    }
    ws.Abandon()
    raw.Abandon()
}

test "one ServerFrame cloned to sixteen connections on sixteen tasks reaches every peer byte for byte, and the last Free gives it back" (sys: &System) {
    var sm := try sim.Sim.New(sys.arena, 78)
    defer sm.Free()
    io := sm.Io()
    o := DefaultOptions
    text := "a frame encoded once".AsBytes()
    f := try FrameServer(sys.heap, Kind.Text, text)
    onerr f.Free()
    var want: [64]u8 = [0; 64]
    hn := PutHead(mut want, OpText, text.Len(), false, [0; 4])
    (mut want[hn..hn + text.Len()]).CopyFrom(text)
    Assert(f.Len() == hn + text.Len())
    Assert(f.PayloadLen() == text.Len())
    f_clone := f.Clone()
    Assert(f_clone.PayloadLen() == text.Len())
    f_clone.Free()
    bad := Mutex[int].New(0)
    scope s := io.Scope() {
        for _ in 0..16 {
            (ws, raw) := try RawPair(sys.heap, io, false, &o)
            s.go FanOut(ws, raw, f.Clone(), sys.heap, io, want[0..f.Len()], &bad)
        }
    }
    Assert(Noted(&bad, io) == 0)
    f.Free()
}

// HeldEdges are payload lengths at the edges of what a frame's arena takes,
// in the buffer's length (MaxHead more): 4,016 bytes fill the first chunk
// past its record and header; 4,096 and more start on a line, in a chunk
// of the next size (8 KiB) or of their own; an own chunk of 64 more
// bytes passes 8 KiB (a 64 KiB page) at 8,129 and a second page at 65,473;
// and one past 1 MiB the heap gives a reservation of its own.
const HeldEdges: [24]int = [0, 1, 2, 125, 126, 4001, 4002, 4003, 4081, 4082, 4083, 4084, 8113, 8114, 8115,
    8192, 16384, 65458, 65459, 65536, 1_048_497, 1_048_498, 1_048_499, 2_097_152]

// Asked is a block size rule that counts the bytes asked, no more.
Asked(size: int, align: int): int {
    _ = align
    return size
}

test "ServerFrame.HeldBytes is what HeldFor predicts at every edge of the arena's chunks, the same on every handle, and never below what the heap was asked for the frame" (sys: &System) {
    for n in HeldEdges {
        data := try sys.arena.Slice[u8](n)
        before := rt.LiveAllocations()
        f := try FrameServer(sys.heap, Kind.Binary, data[..])
        after := rt.LiveAllocations()
        held := f.HeldBytes()
        Assert(held == ServerFrame.HeldFor(n))
        // The box and one chunk, or two when the frame does not fit the
        // first: the same requests HeldBytes sizes, each at its block.
        fits := MaxHead + n <= 4016
        Assert(after.count - before.count == (if fits { 2 } else { 3 }))
        asked := f.box.HeldBy(Asked)
        Assert(asked == after.bytes - before.bytes && held >= asked)
        g := f.Clone()
        Assert(g.HeldBytes() == held)
        Assert(f.PayloadLen() == n && g.PayloadLen() == n)
        g.Free()
        f.Free()
    }
    // Empty and deflated ServerFrame.PayloadLen checks.
    empty := try FrameServer(sys.heap, Kind.Binary, "".AsBytes())
    Assert(empty.PayloadLen() == 0 && empty.Len() == 2)
    empty.Free()
    def := try FrameServerDeflated(sys.heap, sys.io, Kind.Text, "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa".AsBytes())
    Assert(def.PayloadLen() > 0 && def.PayloadLen() < def.Len())
    def.Free()
    // Figures of this heap: a 48-byte class for the box and a 4 KiB
    // chunk; past the first chunk an 8 KiB one, or for a buffer of its
    // own past 8 KiB a 64 KiB page; past 1 MiB the 64 KiB lead too.
    Assert(ServerFrame.HeldFor(2) == 48 + 4096)
    Assert(ServerFrame.HeldFor(4003) == 48 + 4096 + 8192)
    Assert(ServerFrame.HeldFor(8192) == 48 + 4096 + 65536)
    Assert(ServerFrame.HeldFor(1_048_499) == 48 + 4096 + 65536 + (1 << 20) + 65536)
}
