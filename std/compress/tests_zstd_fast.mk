// Why: the double-hash finder and the fitted FSE sequence tables each have
// edge cases a JSON round trip never reaches: table fallbacks, the RLE and
// predefined modes, the window edge, matches and literal runs past 64 KiB,
// and repeat offsets with and without literals.
//
// What: tests of ZDfScan, ZWriteSequences and the FSE table pieces through
// ZstdCompressLevel, ZstdEncoder and both ZstdDecoder modes.
//
// How: deterministic corpora built in arenas; table pieces are checked
// against the decoder's own readers (ZNorm, ZBuild, ZBits), and frames are
// decoded by ZstdDecoder.New and ZstdDecoder.NewLazy.

import std.text

// ZtfRound compresses data at level, checks both decoders give it back and
// returns the frame's size.
ZtfRound(a: &Arena, data: []u8, level: int): Error|ReadError|OutOfMemory!int {
    c := try ZstdCompressLevel(a, data, level)
    Assert(c.Len() <= ZstdBound(data.Len()))
    d1 := try ZteDecode(a, c, false)
    Assert(ZteEq(d1, data))
    d2 := try ZteDecode(a, c, true)
    Assert(ZteEq(d2, data))
    return c.Len()
}

// ZtfReps builds n bytes of short random runs, each followed by a copy from
// one of three distances in turn; every fifth copy follows the previous
// copy directly, so repeat offsets occur with and without literals.
ZtfReps(a: &Arena, n: int): OutOfMemory![]u8 from a {
    buf := try a.Slice[u8](n)
    dists: [3]int = [100, 200, 300]
    var st: u64 = 0x2545F4914F6CDD1D
    var p := 0
    var i := 0
    for p < n {
        if i % 5 != 0 || p < 300 {
            for _ in 0..6 {
                if p < n {
                    st = st *% 6364136223846793005 +% 1442695040888963407
                    buf[p] = Trunc[u8](st >> 56)
                    p += 1
                }
            }
        }
        d := dists[i % 3]
        for _ in 0..12 {
            if p < n && p >= d {
                buf[p] = buf[p - d]
                p += 1
            }
        }
        i += 1
    }
    return buf[..]
}

test "ZstdCompressLevel round-trips edge sizes and block boundaries at levels 0 to 4" (sys: &System) {
    a := sys.arena
    base := try ZteMakeJson(a, 270000)
    for lvl in [0, 1, 2, 3, 4] {
        for sz in [0, 1, 2, 3, 7, 8, 9, 15, 16, 17, 63, 64, 65, 300, 4095, 131071, 131072, 131073, 262144, 262150] {
            _ = try ZtfRound(a, base[0..sz], lvl)
        }
    }
}

test "ZstdCompressLevel: raw, RLE and two-byte inputs, and a short text" (sys: &System) {
    a := sys.arena
    rnd := try ZteMakeRandom(a, 300000)
    n_rnd := try ZtfRound(a, rnd, 3)
    // Three raw blocks of 3 header bytes each, a 10-byte frame header and
    // the 4-byte checksum.
    Assert(n_rnd <= rnd.Len() + 3 * 3 + 10 + 4)
    same := try a.Slice[u8](200000)
    same.Fill(b'z')
    Assert(try ZtfRound(a, same[..], 3) < 32)
    two := try a.Slice[u8](150000)
    for i in 0..two.Len() {
        two[i] = if i % 2 == 0 { b'a' } else { b'b' }
    }
    Assert(try ZtfRound(a, two[..], 3) < 64)
    _ = try ZtfRound(a, b"The quick brown fox jumps over the lazy dog; the lazy dog sleeps, the quick fox runs. The quick brown fox.", 3)
}

test "ZstdCompressLevel: a 100 KiB match at exactly the window, long literal runs, and past the window" (sys: &System) {
    a := sys.arena
    // Random 128 KiB, then its first 100,000 bytes again: one match of
    // offset 131,072 (the window) and length over 64 KiB.
    r := try ZteMakeRandom(a, ZEncWin)
    tail := 100000
    data := try a.Slice[u8](ZEncWin + tail)
    (mut data[0..ZEncWin]).CopyFrom(r)
    (mut data[ZEncWin..ZEncWin + tail]).CopyFrom(r[0..tail])
    for lvl in [1, 3, 4] {
        n := try ZtfRound(a, data[..], lvl)
        Assert(n < ZEncWin + 1000)
    }
    // The same copy one byte further away is out of the window: no match.
    far := try a.Slice[u8](ZEncWin + 1 + tail)
    (mut far[0..ZEncWin]).CopyFrom(r)
    far[ZEncWin] = 7
    (mut far[ZEncWin + 1..ZEncWin + 1 + tail]).CopyFrom(r[0..tail])
    for lvl in [1, 3, 4] {
        n := try ZtfRound(a, far[..], lvl)
        Assert(n > far.Len() - 1000)
    }
    // A literal run over 64 KiB before a match inside one block.
    lit := try a.Slice[u8](120000)
    (mut lit[0..70000]).CopyFrom(r[0..70000])
    (mut lit[70000..120000]).CopyFrom(r[1000..51000])
    Assert(try ZtfRound(a, lit[..], 3) < 71000)
}

test "ZDfScan ignores table entries at or past the probed position" (sys: &System) {
    a := sys.arena
    src := try ZteMakeJson(a, 20000)
    n := src.Len()
    long := try a.Slice[u32](1 << 12)
    short := try a.Slice[u32](1 << 12)
    lit_buf := try a.Slice[u8](n)
    seqs := try a.Slice[ZSeq](n / ZDfMinMatch + 1)
    for stale in [n - 9, n / 2] {
        // Every slot names one position: ahead of the scan until it passes it.
        long.Fill(Trunc[u32](stale + 1))
        short.Fill(Trunc[u32](stale + 1))
        var rep := ZRepInit()
        sc := ZDfScan(src, 0, n, 0, ZDfStrength + 3, mut rep, long, short, lit_buf, seqs)
        var covered := sc.nlit
        for i in 0..sc.nseq {
            sq := seqs[i]
            Assert(sq.ofv >= 1 && int(sq.ofv) <= ZEncWin + 3)
            covered += int(sq.ml)
        }
        Assert(covered == n)
    }
}

test "ZstdCompressLevel: repeat offsets with and without literals" (sys: &System) {
    a := sys.arena
    for n in [5000, 70000, 140000] {
        data := try ZtfReps(a, n)
        for lvl in [1, 3, 4] {
            c := try ZtfRound(a, data, lvl)
            Assert(c * 100 < n * 75)
        }
    }
}

test "ZWriteSequences picks RLE, predefined and fitted tables" (sys: &System) {
    a := sys.arena
    out := try a.Slice[u8](65536)
    scratch := try a.Slice[u8](65536)
    // One sequence: every code stream is a single symbol.
    one: [1]ZSeq = [ZSeq(ll: 5, ofv: 4, ml: 9)]
    n1 := ZWriteSequences(&one, out, scratch)
    Assert(n1 > 0 && out[0] == 1)
    Assert(int(out[1]) == (ZModeRle << 6) | (ZModeRle << 4) | (ZModeRle << 2))
    // Three different sequences: a table description costs more than it saves.
    three: [3]ZSeq = [ZSeq(ll: 1, ofv: 4, ml: 5), ZSeq(ll: 20, ofv: 1, ml: 40), ZSeq(ll: 0, ofv: 2, ml: 4)]
    n3 := ZWriteSequences(&three, out, scratch)
    Assert(n3 > 0 && out[0] == 3 && out[1] == 0)
    // Many skewed sequences: fitted tables for all three streams.
    many := try a.Slice[ZSeq](4000)
    var st: u64 = 12345
    for i in 0..many.Len() {
        st = st *% 6364136223846793005 +% 1442695040888963407
        r := Trunc[int](st >> 33)
        many[i] = ZSeq(ll: Trunc[u32](r % 3), ofv: Trunc[u32](if r % 7 == 0 { 300 + r % 50 } else { 1 }), ml: Trunc[u32](4 + r % 5))
    }
    nm := ZWriteSequences(many[..], out, scratch)
    Assert(nm > 0)
    Assert(int(out[2]) == (ZModeComp << 6) | (ZModeComp << 4) | (ZModeComp << 2))
    // A section that cannot fit reports -1.
    Assert(ZWriteSequences(many[..], mut out[0..100], scratch) == -1)
}

test "FSE pieces: fallback normalization, descriptions and coding agree with the decoder" (sys: &System) {
    // 30 symbols of count 3 and one of 10 at log 5: rounding overshoots.
    var count: [ZFseSyms]int = [0; ZFseSyms]
    for s in 0..30 {
        count[s] = 3
    }
    count[30] = 10
    var norm: [ZFseSyms]int = [0; ZFseSyms]
    Assert(!ZNormalize(&count, 31, 100, 5, 1, mut norm))
    ZNormalizeSafe(&count, 31, 100, 5, mut norm)
    var sum := 0
    for s in 0..31 {
        Assert(norm[s] >= 1)
        sum += norm[s]
    }
    Assert(sum == 32)
    // A skewed distribution with "less than 1" shares at log 9.
    var c2: [ZFseSyms]int = [0; ZFseSyms]
    c2[0] = 5000
    c2[1] = 2000
    c2[2] = 700
    for s in 3..40 {
        c2[s] = 1 + s % 3
    }
    var t2 := 0
    for s in 0..40 {
        t2 += c2[s]
    }
    var n2: [ZFseSyms]int = [0; ZFseSyms]
    Assert(ZNormalize(&c2, 40, t2, 9, -1, mut n2))
    var low := 0
    for s in 0..40 {
        if n2[s] == -1 {
            low += 1
        }
    }
    Assert(low > 0)
    for which in 0..2 {
        nrm := if which == 0 { norm } else { n2 }
        lg := if which == 0 { 5 } else { 9 }
        nsym := if which == 0 { 31 } else { 40 }
        // The description reads back through the decoder's ZNorm.
        var desc: [128]u8 = [0; 128]
        k := ZWriteNCount(&nrm, nsym, lg, mut desc)
        Assert(k > 0)
        var back: [256]int = [0; 256]
        var blg := 0
        Assert(ZNorm(&desc, 0, k, nsym - 1, 9, mut back, mut blg) == k)
        Assert(blg == lg)
        for s in 0..nsym {
            Assert(back[s] == nrm[s])
        }
        // Symbols coded with ZBuildCTab decode through ZBuild's table.
        var ct := ZCTab(st: [0; ZFseStates], dnb: [0; ZFseSyms], dfs: [0; ZFseSyms], lg: 0)
        ZBuildCTab(nrm[..], nsym, lg, mut ct)
        var dt: [ZFseStates]u32 = [0; ZFseStates]
        Assert(ZBuild(&back, nsym, lg, mut dt))
        var syms: [600]int = [0; 600]
        var st: u64 = 99
        var j := 0
        for j < syms.Len() {
            st = st *% 6364136223846793005 +% 1442695040888963407
            s := Trunc[int](st >> 40) % nsym
            if nrm[s] != 0 {
                syms[j] = s
                j += 1
            }
        }
        var buf: [2048]u8 = [0; 2048]
        var bw := ZBitFNew()
        var state := ZFseInit(&ct, syms[syms.Len() - 1])
        var i := syms.Len() - 2
        for i >= 0 {
            s := syms[i]
            nb := (state + ct.dnb[s]) >> ZFseNbShift
            ZBfAdd(mut bw, Trunc[u64](state & ((1 << nb) - 1)), Trunc[u64](nb))
            state = int(ct.st[(state >> nb) + ct.dfs[s]])
            ZBfFlush(mut bw, mut buf)
            i -= 1
        }
        ZBfAdd(mut bw, Trunc[u64](state - (1 << lg)), Trunc[u64](lg))
        n := ZBfClose(mut bw, mut buf)
        Assert(n > 0)
        var b := ZBits(c: 0, used: 0, p: 0, s: 0)
        Assert(ZBitsInit(mut b, &buf, 0, n))
        var ds := Trunc[int](ZRead(mut b, Trunc[u64](lg)))
        for q in 0..syms.Len() {
            e := dt[ds]
            Assert(Trunc[int](e & 0xFF) == syms[q])
            if q + 1 < syms.Len() {
                Assert(ZReload(mut b, &buf))
                ds = Trunc[int](e >> 16) + Trunc[int](ZRead(mut b, u64((e >> 8) & 0xFF)))
            }
        }
        Assert(ZReload(mut b, &buf) && ZDone(&b))
    }
}

test "ZstdEncoder at levels 1 to 4 across window slides and flushes" (sys: &System) {
    a := sys.arena
    r := try ZteMakeRandom(a, 90000)
    j := try ZteMakeJson(a, 200000)
    reps := try ZtfReps(a, 60000)
    total := r.Len() * 2 + j.Len() + reps.Len()
    src := try a.Slice[u8](total)
    var off := 0
    (mut src[off..off + r.Len()]).CopyFrom(r)
    off += r.Len()
    (mut src[off..off + j.Len()]).CopyFrom(j)
    off += j.Len()
    (mut src[off..off + r.Len()]).CopyFrom(r)
    off += r.Len()
    (mut src[off..off + reps.Len()]).CopyFrom(reps)
    out_buf := try a.Slice[u8](total + 4096)
    for lvl in [1, 2, 3, 4] {
        var sink := text.Capped.New(out_buf)
        var w := sink.Writer()
        var enc := try ZstdEncoder.New(a, lvl)
        onerr enc.Abandon()
        var p := 0
        var step := 50001
        for p < src.Len() {
            k := if src.Len() - p < step { src.Len() - p } else { step }
            try enc.Write(mut w, src[p..p + k])
            if p == step * 2 {
                try enc.Flush(mut w)
            }
            p += k
        }
        try enc.Finish(mut w)
        packed := sink.Bytes()
        Assert(packed.Len() < total)
        dec := try ZteDecode(a, packed, true)
        Assert(ZteEq(dec, src[..]))
        dec2 := try ZteDecode(a, packed, false)
        Assert(ZteEq(dec2, src[..]))
    }
}

const ZtfDefaultLevel: int = 3
const ZtfJsonLimitBytes: int = 21504

test "ZstdScratch and ZstdEncoder FinishReuse preserve output across calls" (sys: &System) {
    a := sys.arena
    j := try ZteMakeJson(a, 153600)
    var scratch := try ZstdScratch.New(a, ZtfDefaultLevel)
    first := try scratch.Compress(a, j)
    Assert(first.Len() > 0 && first.Len() <= ZtfJsonLimitBytes)
    for _ in 0..8 {
        packed := try scratch.Compress(a, j)
        Assert(packed.Len() == first.Len())
        dec := try ZteDecode(a, packed, true)
        Assert(ZteEq(dec, j))
    }
    out := try a.Slice[u8](j.Len() + 4096)
    for lvl in [1, 2, 3, 4] {
        var enc := try ZstdEncoder.New(a, lvl)
        onerr enc.Abandon()
        var ref_n := 0
        for round in 0..4 {
            var sink := text.Capped.New(out)
            var w := sink.Writer()
            try enc.Write(mut w, j)
            try enc.FinishReuse(mut w)
            packed := sink.Bytes()
            if round == 0 {
                ref_n = packed.Len()
            } else {
                Assert(packed.Len() == ref_n)
            }
            dec := try ZteDecode(a, packed, true)
            Assert(ZteEq(dec, j))
        }
        enc.Abandon()
    }
}
