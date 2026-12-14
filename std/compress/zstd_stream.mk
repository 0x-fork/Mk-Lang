// Why: streaming HTTP bodies and file writes need incremental RFC 8878
// Zstandard compression without buffering the entire payload in memory.
//
// What: compress.ZstdEncoder (New, Write, Flush, Finish, Abandon).
//
// How: buffers incoming bytes in a 256 KiB sliding history buffer (128 KiB
// retained window plus one 128 KiB block), emits blocks via ZEmitBlock as each
// block fills or on Flush/Finish, and writes a streaming frame header and
// trailing 32-bit XXH64 content checksum.

// ZEncState holds a streaming ZstdEncoder's scalar state inside its arena.
struct ZEncState {
    level: int
    hn: int
    done: int
    tbase: int
    started: bool
    failed: bool
    rep: ZRep
    xx: ZxState
}

/// A streaming RFC 8878 Zstandard compressor that writes one frame with an
/// XXH64 content checksum to a Writer. Linear: every path must end with Finish
/// or Abandon.
export linear view struct ZstdEncoder {
    s: mut []ZEncState
    hist: mut []u8
    out: mut []u8
    head: mut []u32
    chain: mut []u32
    lit_buf: mut []u8
    scratch: mut []u8
    seqs: mut []ZSeq
}

/// Creates a streaming ZstdEncoder backed by a at level (<= 0 writes raw/RLE
/// blocks only; 1 and above compress as ZstdCompressLevel does). Writes
/// nothing until the first Write, Flush or Finish.
///
/// Fails only with OutOfMemory.
export ZstdEncoder.New(a: &Arena, level: int): OutOfMemory!ZstdEncoder from a {
    s := try a.Slice[ZEncState](1)
    s[0] = ZEncState(level: level, hn: 0, done: 0, tbase: 1, started: false, failed: false, rep: ZRepInit(), xx: ZxNew())
    hist := try a.BytesUninit(ZEncHistCap)
    out := try a.BytesUninit(ZEncOutCap)
    dfast := level > 0 && level <= ZDfMaxLevel
    df_tabs := if dfast { 1 << ZDfLog(ZBlockMax) } else { 1 }
    head := try a.Slice[u32](if dfast { df_tabs } else if level <= 0 { 1 } else { ZEncHashSize })
    chain := try a.Slice[u32](if dfast { df_tabs } else if level <= 0 { 1 } else { ZEncWin })
    lit_buf := try a.BytesUninit(if level <= 0 { 1 } else { ZBlockMax })
    scratch := try a.BytesUninit(if level <= 0 { 1 } else { ZBlockMax + 1024 })
    seqs := try a.Slice[ZSeq](if level <= 0 { 1 } else if dfast { ZBlockMax / ZDfMinMatch + 1 } else { ZEncMaxSeqs })
    return ZstdEncoder(s: s, hist: hist, out: out, head: head, chain: chain, lit_buf: lit_buf, scratch: scratch, seqs: seqs)
}

ZEncWriteHeader(s: mut ZEncState, w: mut Writer): WriteError!void {
    if s.started {
        return
    }
    var hdr: [6]u8 = [0; 6]
    PutLe32(mut hdr, 0, ZEncMagic)
    hdr[4] = ZFhdChecksum
    hdr[5] = ZEncWinDesc
    w.Bytes(&hdr) else {
        s.failed = true
        fail WriteError
    }
    s.started = true
}

ZEncSlide(s: mut ZEncState, hist: mut []u8, head: mut []u32, chain: mut []u32) {
    if s.hn <= ZEncWin {
        return
    }
    shift := s.hn - ZEncWin
    MoveDown(hist, shift, ZEncWin)
    s.hn = ZEncWin
    s.done = ZEncWin
    if s.level > 0 {
        if s.level <= ZDfMaxLevel {
            // Advance the position base by shift so existing table entries keep
            // naming their retained window positions without touching the tables.
            s.tbase += shift
            if s.tbase + ZEncHistCap > ZDfRebaseLimit {
                (mut head[..]).Fill(0)
                (mut chain[..]).Fill(0)
                s.tbase = 1
            }
        } else {
            sh := Trunc[u32](shift)
            for i in 0..head.Len() {
                v := head[i]
                head[i] = if v > sh { v - sh } else { 0 }
            }
            (mut chain[..]).Fill(0)
        }
    }
}

/// Compresses data into the Zstandard frame, emitting a block whenever 128 KiB
/// of uncompressed input accumulates. Fails with WriteError when w fails and
/// on every subsequent Write, Flush or Finish.
export ZstdEncoder.Write(mut self, w: mut Writer, data: []u8): WriteError!void {
    s := mut self.s[0]
    if s.failed {
        fail WriteError
    }
    ZxUpdate(mut s.xx, data)
    var p := 0
    for p < data.Len() {
        hn := s.hn
        room := IntMin(ZBlockMax - (hn - s.done), ZEncHistCap - hn)
        k := IntMin(data.Len() - p, room)
        (mut self.hist[hn..hn + k]).CopyFrom(data[p..p + k])
        s.hn = hn + k
        p += k
        if k == room {
            try ZEncWriteHeader(s, w)
            n := ZEmitBlockBase(self.hist[..], s.done, s.hn, 0, s.level, false, s.tbase, mut s.rep, mut self.head[..], mut self.chain[..],
                mut self.lit_buf[..], mut self.scratch[..], mut self.seqs[..], mut self.out[..], 0)
            s.done = s.hn
            w.Bytes(self.out[0..n]) else {
                s.failed = true
                fail WriteError
            }
            ZEncSlide(s, mut self.hist[..], mut self.head[..], mut self.chain[..])
        }
    }
}

/// Emits any buffered bytes as a complete non-final block and flushes w so a
/// reader can decode everything written so far.
export ZstdEncoder.Flush(mut self, w: mut Writer): WriteError!void {
    s := mut self.s[0]
    if s.failed {
        fail WriteError
    }
    try ZEncWriteHeader(s, w)
    if s.done < s.hn {
        n := ZEmitBlockBase(self.hist[..], s.done, s.hn, 0, s.level, false, s.tbase, mut s.rep, mut self.head[..], mut self.chain[..],
            mut self.lit_buf[..], mut self.scratch[..], mut self.seqs[..], mut self.out[..], 0)
        s.done = s.hn
        w.Bytes(self.out[0..n]) else {
            s.failed = true
            fail WriteError
        }
        ZEncSlide(s, mut self.hist[..], mut self.head[..], mut self.chain[..])
    }
    w.Flush() else {
        s.failed = true
        fail WriteError
    }
}

/// Emits the final block and 4-byte XXH64 content checksum and consumes the
/// ZstdEncoder. Does not flush w. On WriteError the encoder stays the caller's
/// to Abandon.
export ZstdEncoder.Finish(self, w: mut Writer): WriteError!void {
    s := mut self.s[0]
    if s.failed {
        fail WriteError
    }
    try ZEncWriteHeader(s, w)
    n := ZEmitBlockBase(self.hist[..], s.done, s.hn, 0, s.level, true, s.tbase, mut s.rep, mut self.head[..], mut self.chain[..],
        mut self.lit_buf[..], mut self.scratch[..], mut self.seqs[..], mut self.out[..], 0)
    s.done = s.hn
    PutLe32(mut self.out[..], n, Trunc[u32](ZxDigest(&s.xx)))
    w.Bytes(self.out[0..n + 4]) else {
        s.failed = true
        fail WriteError
    }
    ZstdEncoder(s: _, hist: _, out: _, head: _, chain: _, lit_buf: _, scratch: _, seqs: _) := self
}

/// Emits the final block and 4-byte XXH64 content checksum, then resets the
/// ZstdEncoder for a new frame while preserving its allocated buffers and
/// advancing the table base to avoid zero-filling match tables.
export ZstdEncoder.FinishReuse(mut self, w: mut Writer): WriteError!void {
    s := mut self.s[0]
    if s.failed {
        fail WriteError
    }
    try ZEncWriteHeader(s, w)
    n := ZEmitBlockBase(self.hist[..], s.done, s.hn, 0, s.level, true, s.tbase, mut s.rep, mut self.head[..], mut self.chain[..],
        mut self.lit_buf[..], mut self.scratch[..], mut self.seqs[..], mut self.out[..], 0)
    s.done = s.hn
    PutLe32(mut self.out[..], n, Trunc[u32](ZxDigest(&s.xx)))
    w.Bytes(self.out[0..n + 4]) else {
        s.failed = true
        fail WriteError
    }
    if s.level > 0 {
        if s.level <= ZDfMaxLevel {
            s.tbase += s.hn + 1
            if s.tbase + ZEncHistCap > ZDfRebaseLimit {
                (mut self.head[..]).Fill(0)
                (mut self.chain[..]).Fill(0)
                s.tbase = 1
            }
        } else {
            (mut self.head[..]).Fill(0)
            (mut self.chain[..]).Fill(0)
        }
    }
    s.hn = 0
    s.done = 0
    s.started = false
    s.failed = false
    s.rep = ZRepInit()
    s.xx = ZxNew()
}

/// Ends the ZstdEncoder without finishing the frame and writes nothing.
export ZstdEncoder.Abandon(self) {
    ZstdEncoder(s: _, hist: _, out: _, head: _, chain: _, lit_buf: _, scratch: _, seqs: _) := self
}
