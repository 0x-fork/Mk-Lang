// Why: a fan-out writer often holds many messages for one connection, and a
// socket write per frame costs a system call per message; a broadcaster
// sends one message to many connections and should frame it once, not once
// per connection.
//
// What: Conn.SendMany, ServerFrame (FrameServer, FrameServerDeflated,
// Clone, Free, Len, Deflated, HeldBytes, HeldFor), Conn.SendFramed and
// Conn.PermessageDeflate.
//
// How: a batch is written under one hold of the write lock (wl, then wr, as
// Send's frame is) through Batch: each frame's header and payload are
// staged in the connection's write buffer (masked there on the client side)
// and the buffer goes out in one write each time it fills and when the
// batch ends; a server payload longer than a write chunk goes out uncopied
// with the staged bytes in one vectored write. So the bytes on the wire are those of
// one Send per message, in fewer writes. A ServerFrame is a final unmasked
// frame, header and payload, encoded once by FrameServer into an arena of
// its own that a reference-counted mem.FrozenArena keeps until its last
// handle is freed. SendFramed copies each frame's bytes into the batch
// inside the handle's With, so no slice of a frame outlives its handle, and
// nothing but FrameServer makes a ServerFrame, so SendFramed writes only
// frames std encoded. HeldBytes sizes the box and the arena's chunks by the
// process heap's own rule (std.rt's HeapBlockFor).

import std.mem
import std.net
import std.rt
import std.simd

// StageCap is the bytes a batch stages before it writes: the connection's
// whole write buffer, a frame's header and a write chunk.
const StageCap: int = MaxHead + WriteChunk

// KeyBytes is a masking key's length (RFC 6455 5.3).
const KeyBytes: int = 4

// WriteHalf.NextKey takes the next masking key from the pool, refilling
// the pool from the OS's random source when it is used up (RFC 6455 5.3:
// unpredictable); the refill is masked, so a cancel cannot leave the pool
// half filled.
WriteHalf.NextKey(mut self, io: Io): net.Error![4]u8 {
    if self.used == KeyPool {
        io.NoCancel().Random(mut self.keys) else {
            fail Canceled
        }
        self.used = 0
    }
    u := self.used
    self.used += KeyBytes
    return [self.keys[u], self.keys[u + 1], self.keys[u + 2], self.keys[u + 3]]
}

// OpOf is the opcode of a message of kind.
OpOf(kind: Kind): u8 {
    return if kind == Kind.Text { OpText } else { OpBinary }
}

// Batch is a batch of frames being written under wr: the bytes staged in
// w.buf[0..fill], the side (a client masks), the transport and the Io, and
// the first error of a frame staged by CopyFrame, whose With has no result.
view struct Batch {
    w: mut WriteHalf
    fill: int
    client: bool
    conn: &net.Conn
    io: Io
    err: ?net.Error
}

// Batch.Flush writes the staged bytes, if any, in one write.
Batch.Flush(mut self): net.Error!void {
    if self.fill > 0 {
        try self.conn.WriteAll(self.io, self.w.buf[0..self.fill])
        self.fill = 0
    }
}

// Batch.Put stages b as it is, writing the buffer each time it fills, so
// a batch of frames no longer than a write chunk each takes one write per
// buffer's worth.
Batch.Put(mut self, b: []u8): net.Error!void {
    n := b.Len()
    var at := 0
    for at < n {
        if self.fill == StageCap {
            try self.Flush()
        }
        room := StageCap - self.fill
        k := if n - at < room { n - at } else { room }
        (mut self.w.buf[self.fill..self.fill + k]).CopyFrom(b[at..at + k])
        self.fill += k
        at += k
    }
}

// Batch.Bytes stages b as it is (Put), but one longer than a write chunk,
// which goes out uncopied right after the staged bytes, in one vectored
// write.
Batch.Bytes(mut self, b: []u8): net.Error!void {
    if b.Len() <= WriteChunk {
        try self.Put(b)
        return
    }
    if self.fill == 0 {
        try self.conn.WriteAll(self.io, b)
        return
    }
    parts: [2][]u8 = [self.w.buf[0..self.fill], b]
    _ = try self.conn.WriteVectored(self.io, &parts)
    self.fill = 0
}

// Batch.Frame stages one final frame of op over data, as WriteBytes writes
// it: its header, then the payload, unmasked on the server side (Bytes),
// masked on the client side with the pool's next key through the buffer,
// which is written each time it fills.
Batch.Frame(mut self, op: u8, data: []u8): net.Error!void {
    n := data.Len()
    var key: [4]u8 = [0; 4]
    if self.client {
        key = try self.w.NextKey(self.io)
    }
    var head: [MaxHead]u8 = [0; MaxHead]
    hn := PutHead(mut head, op, n, self.client, key)
    try self.Put(head[0..hn])
    if !self.client {
        try self.Bytes(data)
        return
    }
    var at := 0
    var phase := 0
    for at < n {
        if self.fill == StageCap {
            try self.Flush()
        }
        room := StageCap - self.fill
        k := if n - at < room { n - at } else { room }
        (mut self.w.buf[self.fill..self.fill + k]).CopyFrom(data[at..at + k])
        phase = Mask(mut self.w.buf[self.fill..self.fill + k], key, phase)
        self.fill += k
        at += k
    }
}

// FrameBytes is a ServerFrame's value: the frame's header and payload, in
// the arena of the frame's box.
struct FrameBytes {
    wire: []u8
}

// CopyFrame stages one ServerFrame's bytes in b (With's callback), keeping
// the first error in b.err; after an error it stages nothing.
CopyFrame(v: &FrameBytes, side: int, b: mut Batch) *b into b {
    _ = side
    if b.err.IsSome() {
        return
    }
    b.Bytes(v.wire) else e {
        b.err = some(e)
    }
}

// NoMsgs is SendFramed's empty half of a Source.
const NoMsgs: [][]u8 = []

// Source is what a batch writes: msgs framed with op, then frames as they
// are; SendMany gives no frames and SendFramed no msgs.
view struct Source {
    op: u8
    msgs: [][]u8
    frames: ?[]ServerFrame
}

// Batch.Source stages src's frames in order, then writes what is left.
Batch.Source(mut self, src: &Source): net.Error!void {
    for m in src.msgs {
        try self.Frame(src.op, m)
    }
    if fs := src.frames {
        for i in 0..fs.Len() {
            fs[i].box.With(0, self, CopyFrame)
            if e := self.err {
                fail e
            }
        }
    }
    try self.Flush()
}

// SourceLocked is State.WriteSource under wr: a torn half writes nothing
// and fails with Closed; a failed write tears it (rule Failed), as
// WriteLocked does.
SourceLocked(w: mut WriteHalf, client: bool, conn: &net.Conn, io: Io, src: &Source): net.Error!void {
    if w.torn {
        fail Closed
    }
    var b := Batch(w: w, fill: 0, client: client, conn: conn, io: io, err: none)
    b.Source(src) else e {
        b.w.torn = true
        fail e
    }
}

// State.WriteSource writes src's frames, the caller holding wl, under one
// hold of wr, as State.WriteFrame writes one frame.
State.WriteSource(&self, conn: &net.Conn, io: Io, src: &Source): net.Error!void {
    var g := self.wr.Lock(io.NoCancel()) else e {
        fail e
    }
    SourceLocked(g.Mut(), self.client, conn, io, src) else e {
        g.Unlock()
        fail e
    }
    g.Unlock()
}

// State.WriteMany is State.Write for a batch: src's frames go out under one
// hold of wl, so no other writer's frame comes between them. Waiting for wl
// (Canceled writes nothing), the stored failure, the owed pong sent first,
// a failed write failing the connection before wl is released, and the
// pongs owed meanwhile are as for State.Write.
State.WriteMany(&self, conn: &net.Conn, io: Io, src: &Source): Error!void {
    try self.wl.Acquire(io, 1)
    self.Check(io) else e {
        self.wl.Release(1)
        fail e
    }
    self.SendOwed(conn, io) else e {
        f := self.Fail(io, conn, e)
        self.wl.Release(1)
        fail f
    }
    self.WriteSource(conn, io, src) else e {
        f := self.Fail(io, conn, e)
        self.wl.Release(1)
        fail f
    }
    self.wl.Release(1)
    // As for State.Write: the batch went out whole, so this call succeeded.
    self.Answer(conn, io) else {}
}

/// Sends each of msgs as one message of kind, in order, each in one frame
/// as Send frames it (masked on the client side, compressed when
/// permessage-deflate was negotiated), under one hold of the write lock,
/// so no other sender's frame comes between them, and in as few writes as
/// the connection's 16 KiB write buffer allows: the frames are staged
/// there and the buffer is written each time it fills and when the batch
/// ends, so a batch of short messages is one write; on the server side a
/// payload over 16 KiB is written uncopied together with the staged bytes,
/// in one vectored write. The bytes on the wire are those of one Send per
/// message.
///
/// Errors, for the whole batch, as Send's: Protocol(1007) when any text
/// message is not UTF-8, every message checked before anything is sent,
/// which sends nothing and leaves the connection usable; Canceled while
/// waiting for the write lock, likewise; OutOfMemory for the compressed
/// copies, likewise; the connection's net.Error; PeerClosed after the
/// peer's Close. A write interrupted part way fails the connection, as a
/// Send's does, with an unknown prefix of the batch sent. An empty msgs
/// sends nothing. O(total bytes); allocates nothing, but the compressed
/// messages on a scratch arena of the connection's heap when
/// permessage-deflate was negotiated.
export Conn.SendMany(&self, io: Io, kind: Kind, msgs: [][]u8): Error!void {
    hv := self.box.Ref()
    try hv.Check(io)
    if kind == Kind.Text {
        for m in msgs {
            if !simd.ValidUtf8(m) {
                fail Protocol(code: CloseBadData)
            }
        }
    }
    if msgs.Len() == 0 {
        return
    }
    op := OpOf(kind)
    if !hv.deflate {
        try hv.WriteMany(&self.conn, io, &Source(op: op, msgs: msgs, frames: none))
        return
    }
    var scratch := try Arena.New(self.heap)
    defer scratch.Free()
    var zs := try List[[]u8].WithCapacity(&scratch, msgs.Len())
    for m in msgs {
        try zs.Push(try DeflateMessage(&scratch, io, m))
    }
    try hv.WriteMany(&self.conn, io, &Source(op: op | BitRsv1, msgs: zs.Done()[..], frames: none))
}

/// A server-side data frame (final, unmasked), its header and payload
/// encoded once by FrameServer or FrameServerDeflated, which
/// Conn.SendFramed writes as it is on any number of server connections: a
/// broadcaster frames a message once instead of once per connection.
/// Immutable, and made only by those two functions, so SendFramed writes
/// only frames std encoded and a caller can put no other bytes on the
/// wire.
///
/// Ownership: a handle on a reference-counted box (a mem.FrozenArena)
/// that holds the frame's bytes in an arena of its own on the heap it was
/// made with. Clone makes another handle on the same bytes (one atomic
/// increment, no copy), for another connection's queue; Free ends a
/// handle, and the last Free gives the box and its arena back, on
/// whichever task frees last. A handle holds no loan: a queue on any heap
/// may keep it, it moves to another task (Send) and is shared by &
/// (Share). No slice of the frame's bytes leaves std.websocket, so none
/// outlives the last handle. Linear: end every handle with Free.
export linear struct ServerFrame {
    box: mem.FrozenArena[FrameBytes]
    len: int
    head_len: int
    deflated: bool
}

// FrameSeed is what BuildFrame encodes: the first header byte's opcode
// and RSV1 bit, and the payload; BuildFrame sets size to the frame's
// length and head_len to the header's length.
view struct FrameSeed {
    op: u8
    data: []u8
    size: int
    head_len: int
}

// BuildFrame encodes a final unmasked frame of s.op over s.data in a.
BuildFrame(a: &Arena, s: mut FrameSeed): OutOfMemory!FrameBytes from a {
    n := s.data.Len()
    buf := try a.Slice[u8](MaxHead + n)
    hn := PutHead(mut buf[..], s.op, n, false, [0; 4])
    (mut buf[hn..hn + n]).CopyFrom(s.data)
    s.size = hn + n
    s.head_len = hn
    return FrameBytes(wire: buf[0..hn + n])
}

// EncodeFrame is a first handle on a new box holding a final unmasked
// frame of op over data, on h.
EncodeFrame(h: &Heap, op: u8, data: []u8): OutOfMemory!ServerFrame {
    var seed := FrameSeed(op: op, data: data, size: 0, head_len: 0)
    box := try mem.FrozenArena[FrameBytes].New[FrameSeed, OutOfMemory](h, mut seed, BuildFrame)
    return ServerFrame(box: box, len: seed.size, head_len: seed.head_len, deflated: (op & BitRsv1) != 0)
}

/// A ServerFrame holding data as one message of kind, uncompressed, valid
/// on every server connection (RFC 7692 lets a connection that negotiated
/// permessage-deflate take an uncompressed message too). Errors:
/// Protocol(1007) for text that is not UTF-8; OutOfMemory when h cannot
/// hold the frame. O(data); allocates one box on h and an arena of at
/// least 4 KiB that holds the frame.
export FrameServer(h: &Heap, kind: Kind, data: []u8): Protocol|OutOfMemory!ServerFrame {
    if kind == Kind.Text && !simd.ValidUtf8(data) {
        fail Protocol(code: CloseBadData)
    }
    return try EncodeFrame(h, OpOf(kind), data)
}

/// FrameServer for connections that negotiated permessage-deflate (RFC
/// 7692): data compressed once, exactly as Send compresses it on such a
/// connection, in a frame with RSV1 set, which SendFramed writes only on
/// such a connection. io only drives the compressor, which does no I/O.
/// Errors as FrameServer's. O(data); allocates as FrameServer, and the
/// compressor's scratch on h, freed before it returns.
export FrameServerDeflated(h: &Heap, io: Io, kind: Kind, data: []u8): Protocol|OutOfMemory!ServerFrame {
    if kind == Kind.Text && !simd.ValidUtf8(data) {
        fail Protocol(code: CloseBadData)
    }
    var scratch := try Arena.New(h)
    defer scratch.Free()
    z := try DeflateMessage(&scratch, io, data)
    return try EncodeFrame(h, OpOf(kind) | BitRsv1, z)
}

/// Another handle on the same frame, for another connection's queue or
/// task. The count's overflow panics with code 1. O(1); allocates
/// nothing.
export ServerFrame.Clone(&self): ServerFrame {
    return ServerFrame(box: self.box.Clone(), len: self.len, head_len: self.head_len, deflated: self.deflated)
}

/// Ends this handle; the last one frees the frame's box and arena. O(1),
/// O(the arena's chunks) for the last; allocates nothing.
export ServerFrame.Free(self) {
    ServerFrame(box, ..) := self
    _ = box.Free()
}

/// The frame's length on the wire, header and payload. O(1).
export ServerFrame.Len(&self): int {
    return self.len
}

/// The frame's payload length on the wire (excluding its WebSocket header). O(1).
export ServerFrame.PayloadLen(&self): int {
    return self.len - self.head_len
}

/// Whether the frame's payload is compressed (FrameServerDeflated, RSV1
/// set). O(1).
export ServerFrame.Deflated(&self): bool {
    return self.deflated
}

/// The heap memory the frame keeps alive until its last handle is freed:
/// its box and its arena's chunks, each at the size of the block the
/// process heap gives it (a small block's size class, a large one's whole
/// 64 KiB pages, a huge one's committed pages with the 64 KiB before them),
/// so a queue bounded by memory charges what it holds. For a 2-byte text
/// payload that is 4,144 bytes: a 48-byte box and the arena's first chunk
/// of 4 KiB. Every handle gives the same figure: Clone adds nothing, and
/// the frame is the same box. A figure of this implementation, which
/// changes when the heap's or the arena's sizes do: read it, never copy
/// it. O(the arena's chunks, one or two); allocates nothing.
export ServerFrame.HeldBytes(&self): int {
    return self.box.HeldBy(rt.HeapBlockFor)
}

/// What HeldBytes gives for the frame FrameServer makes of a payload of n
/// bytes, computed from n alone before anything is allocated, so a
/// broadcaster can refuse a message its queues cannot take before framing
/// it. For FrameServerDeflated's frame, n is the compressed payload's
/// length, which only the compression gives: read that frame's HeldBytes.
/// O(1); allocates nothing.
export ServerFrame.HeldFor(n: int): int {
    return mem.FrozenArena[FrameBytes].HeldForSlice(MaxHead + n, rt.HeapBlockFor)
}

/// Whether permessage-deflate (RFC 7692) was negotiated on this
/// connection: Send and SendMany compress every message, and SendFramed
/// takes FrameServerDeflated's frames. O(1); allocates nothing.
export Conn.PermessageDeflate(&self): bool {
    return self.box.Ref().deflate
}

/// Writes frames, each made by FrameServer or FrameServerDeflated, as they
/// are, in order, under one hold of the write lock and in as few writes as
/// SendMany: a broadcaster's per-connection writer drains its queue of
/// shared frames into one call. frames are borrowed for the call only:
/// the caller keeps every handle, and frees it (or keeps it for another
/// connection) after.
///
/// Errors: Protocol(1002) on a client-side connection, whose frames must
/// be masked (RFC 6455 5.1), and when a deflated frame is given to a
/// connection that did not negotiate permessage-deflate (RFC 7692 6), each
/// checked for every frame before anything is sent, which sends nothing
/// and leaves the connection usable; otherwise as Send's: Canceled while
/// waiting for the write lock sends nothing, and a write interrupted part
/// way fails the connection. An empty frames sends nothing. O(total
/// bytes): each frame is copied into the write buffer, but one over 16
/// KiB, which is written from the frame; allocates nothing.
export Conn.SendFramed(&self, io: Io, frames: []ServerFrame): Error!void {
    hv := self.box.Ref()
    try hv.Check(io)
    if hv.client {
        fail Protocol(code: CloseProtocol)
    }
    for i in 0..frames.Len() {
        if frames[i].deflated && !hv.deflate {
            fail Protocol(code: CloseProtocol)
        }
    }
    if frames.Len() == 0 {
        return
    }
    try hv.WriteMany(&self.conn, io, &Source(op: 0, msgs: NoMsgs, frames: some(frames)))
}
