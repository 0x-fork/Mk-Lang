// Why: Zstandard's predefined sequence distributions cost about three bytes
// per sequence on JSON and HTML; tables fitted to each block's own codes
// cost about a third less.
//
// What: the sequence section writer of the one-shot and streaming zstd
// encoders (ZWriteSequences), the FSE table pieces it uses (normalization,
// table descriptions, encoding tables) and ZBitF, a word-at-a-time
// backward-stream bit writer shared with the Huffman literal coder.
//
// How: per code stream (literal lengths, offsets, match lengths) the writer
// picks RLE for a single symbol, else the cheaper of the predefined table
// and a fitted FSE_Compressed table by estimated size (RFC 8878 section
// 3.1.1.3.2.2). Fitted counts are normalized as the reference's
// FSE_normalizeCount does, written as RFC 8878 section 4.1.1 describes, and
// spread exactly as ZBuild spreads them for decoding. Code lookups and the
// predefined tables are built at compile time.

import std.raw
import std.simd.kernel

const ZModeComp: int = 2 // FSE_Compressed_Mode: a table description follows
const ZFseMinLog: int = 5
const ZLlMaxLog: int = 9
const ZMlMaxLog: int = 9
const ZOfMaxLog: int = 8
const ZLlPreLog: int = 6
const ZMlPreLog: int = 6
const ZOfPreLog: int = 5
const ZFseSyms: int = 64       // room for every literal length, match length and offset code
const ZFseStates: int = 512    // 1 << the largest table log
const ZLogLen: int = 513       // ZLog256 covers 0 to ZFseStates
const ZCumLen: int = 65        // ZFseSyms + 1 running totals
const ZNcLogBits: u64 = 4      // a table description's accuracy-log field
const ZFseSymMask: int = 63    // ZFseSyms - 1
const ZFseStateMask: int = 511 // ZFseStates - 1
const ZByteMask: u64 = 0x38    // a bit count rounded down to whole bytes
const ZBitsInByte: u64 = 7     // a bit count's bits past whole bytes
const ZFseLogMinus: int = 2    // table log at most log2(sequences) - 2
const ZLowProbSeqs: int = 2048 // from this many sequences rare codes get "less than 1"
const ZNormScale: u64 = 62     // ZNormalize's fixed-point scale of one share
const ZNormRestShift: u64 = 20 // ZRestToBeat's fractions are of 1 << 20
// Rounding thresholds (as fractions of 1 << 20) for probabilities below 8,
// the reference encoder's rtbTable: a small share rounds up only past these.
const ZRestToBeat: [8]u64 = [0, 473195, 504333, 520860, 550000, 700000, 750000, 830000]
const ZFseNbShift: int = 16    // an encoding table's bit counts sit above 16 state bits
const ZFseNbRound: int = 32768 // half of 1 << ZFseNbShift
const ZCostFrac: int = 8       // cost estimates are in 1/256 bits
const ZFixBits: int = 16       // ZBuildLog's fixed-point mantissa bits
const ZLlDirect: int = 64      // literal lengths below this map through ZLlCodes
const ZMlDirect: int = 128     // match length bases below this map through ZMlCodes
const ZLlDeltaCode: int = 19   // longer literal lengths: code = log2(ll) + 19
const ZMlDeltaCode: int = 36   // longer match lengths: code = log2(ml - 3) + 36
const ZMlBias: int = 3         // the shortest match length
const ZLlDirectCodes: int = 16 // literal length codes 0 to 15 are the length itself
const ZMlDirectCodes: int = 32 // match length codes 0 to 31 are the length - 3
const ZLlModeShift: int = 6    // Symbol_Compression_Modes byte fields
const ZOfModeShift: int = 4
const ZMlModeShift: int = 2
const ZNcFlushBits: u64 = 16   // ZWriteNCount stores two bytes at a time
const ZSeqCount1: int = 128    // sequence counts below this take one header byte
const ZSeqCount2: int = 0x7F00 // and below this two
const ZSeqHeadMax: int = 8     // count, modes byte and three RLE symbols fit in this
const ZSeqMaxBytes: int = 12   // upper bound on bytes emitted by one sequence (<= 89 bits)

// ZHb is the index of x's highest set bit (x >= 1).
ZHb(x: int): int {
    return 63 - raw.Clz64(Trunc[u64](x))
}

// ZBuildLog tabulates log2(x) in 1/256 bits for x in 1..512 by repeated
// squaring of a 16-bit fixed-point mantissa.
ZBuildLog(): [ZLogLen]u16 {
    var t: [ZLogLen]u16 = [0; ZLogLen]
    for x in 1..ZFseStates + 1 {
        hb := ZHb(x)
        var m := x << (ZFixBits - hb)
        var frac := 0
        for _ in 0..ZCostFrac {
            m = (m * m) >> ZFixBits
            frac = frac << 1
            if m >= (2 << ZFixBits) {
                m = m >> 1
                frac = frac | 1
            }
        }
        t[x] = Trunc[u16]((hb << ZCostFrac) | frac)
    }
    return t
}

const ZLog256: [ZLogLen]u16 = ZBuildLog()

// ZBuildLlCodes and ZBuildMlCodes tabulate the codes of short literal and
// match lengths from ZLlCode and ZMlCode.
ZBuildLlCodes(): [ZLlDirect]u8 {
    var t: [ZLlDirect]u8 = [0; ZLlDirect]
    for i in 0..ZLlDirect {
        t[i] = Trunc[u8](ZLlCode(i).sym)
    }
    return t
}

ZBuildMlCodes(): [ZMlDirect]u8 {
    var t: [ZMlDirect]u8 = [0; ZMlDirect]
    for i in 0..ZMlDirect {
        t[i] = Trunc[u8](ZMlCode(i + ZMlBias).sym)
    }
    return t
}

// ZCodeTab holds each code's baseline and extra bit count.
struct ZCodeTab {
    base: [ZFseSyms]u32
    bits: [ZFseSyms]u8
}

ZBuildCodeTab(kind: int): ZCodeTab {
    var t := ZCodeTab(base: [0; ZFseSyms], bits: [0; ZFseSyms])
    direct := if kind == ZKLl { ZLlDirectCodes } else { ZMlDirectCodes }
    rows := if kind == ZKLl { ZLlBase.Len() } else { ZMlBase.Len() }
    for c in 0..direct {
        t.base[c] = Trunc[u32](if kind == ZKLl { c } else { c + ZMlBias })
    }
    for i in 0..rows {
        t.base[direct + i] = Trunc[u32](if kind == ZKLl { ZLlBase[i] } else { ZMlBase[i] })
        t.bits[direct + i] = Trunc[u8](if kind == ZKLl { ZLlBits[i] } else { ZMlBits[i] })
    }
    return t
}

const ZLlCodes: [ZLlDirect]u8 = ZBuildLlCodes()
const ZMlCodes: [ZMlDirect]u8 = ZBuildMlCodes()
const ZLlTab: ZCodeTab = ZBuildCodeTab(ZKLl)
const ZMlTab: ZCodeTab = ZBuildCodeTab(ZKMl)

// ZCTab is an FSE encoding table, the reference's FSE_CTable: states in
// [size, 2 * size), the next-state table st, and per symbol the bit-count
// delta dnb and the st offset dfs.
struct ZCTab {
    st: [ZFseStates]u16
    dnb: [ZFseSyms]int
    dfs: [ZFseSyms]int
    lg: int
}

// ZBuildCTab builds the encoding table of the normalized counts norm[0..n]
// (-1 for "less than 1") with log lg, spreading symbols as ZBuild does.
ZBuildCTab(norm: []int, n: int, lg: int, t: mut ZCTab) {
    size := 1 << lg
    var spread: [ZFseStates]u8 = [0; ZFseStates]
    var cum: [ZCumLen]int = [0; ZCumLen]
    var high := size - 1
    for s in 0..n {
        c := norm[s]
        if c == -1 {
            spread[high] = Trunc[u8](s)
            high -= 1
            cum[s + 1] = cum[s] + 1
        } else {
            cum[s + 1] = cum[s] + c
        }
    }
    step := (size >> 1) + (size >> 3) + 3
    mask := size - 1
    var pos := 0
    for s in 0..n {
        var c := norm[s]
        for c > 0 {
            c -= 1
            spread[pos] = Trunc[u8](s)
            pos = (pos + step) & mask
            for pos > high {
                pos = (pos + step) & mask
            }
        }
    }
    for u in 0..size {
        s := int(spread[u])
        t.st[cum[s]] = Trunc[u16](size + u)
        cum[s] += 1
    }
    var total := 0
    for s in 0..n {
        c := norm[s]
        if c == 0 {
            t.dnb[s] = ((lg + 1) << ZFseNbShift) - size
        } else if c == -1 || c == 1 {
            t.dnb[s] = (lg << ZFseNbShift) - size
            t.dfs[s] = total - 1
            total += 1
        } else {
            out_bits := lg - ZHb(c - 1)
            t.dnb[s] = (out_bits << ZFseNbShift) - (c << out_bits)
            t.dfs[s] = total - c
            total += c
        }
    }
    t.lg = lg
}

ZPreCTab(norm: []int, lg: int): ZCTab {
    var t := ZCTab(st: [0; ZFseStates], dnb: [0; ZFseSyms], dfs: [0; ZFseSyms], lg: 0)
    ZBuildCTab(norm, norm.Len(), lg, mut t)
    return t
}

const ZLlPre: ZCTab = ZPreCTab(ZLlNorm[..], ZLlPreLog)
const ZMlPre: ZCTab = ZPreCTab(ZMlNorm[..], ZMlPreLog)
const ZOfPre: ZCTab = ZPreCTab(ZOfNorm[..], ZOfPreLog)

// ZFseInit is the first state for symbol s, the reference's FSE_initCState2.
ZFseInit(t: &ZCTab, s: int): int {
    nb := (t.dnb[s] + ZFseNbRound) >> ZFseNbShift
    v := (nb << ZFseNbShift) - t.dnb[s]
    return int(t.st[(v >> nb) + t.dfs[s]])
}

// ZFseLog picks the table log for total coded symbols up to max_sym, as the
// reference's FSE_optimalTableLog.
ZFseLog(max_log: int, total: int, max_sym: int): int {
    var lg := max_log
    src_bits := ZHb(total - 1) - ZFseLogMinus
    if src_bits < lg {
        lg = src_bits
    }
    a := ZHb(total) + 1
    b := ZHb(max_sym) + 2
    min_bits := if a < b { a } else { b }
    if min_bits > lg {
        lg = min_bits
    }
    if lg < ZFseMinLog {
        lg = ZFseMinLog
    }
    if lg > max_log {
        lg = max_log
    }
    return lg
}

// ZNormalize scales count[0..n] (total coded symbols, two or more distinct)
// to sum to 1 << lg, as the reference's FSE_normalizeCount; rare symbols
// get low (-1 or 1). False when the rounding overshoots too far.
ZNormalize(count: &[ZFseSyms]int, n: int, total: int, lg: int, low: int, norm: mut [ZFseSyms]int): bool {
    scale := ZNormScale - Trunc[u64](lg)
    step := (u64(1) << ZNormScale) / Trunc[u64](total)
    vstep := u64(1) << (scale - ZNormRestShift)
    var still := 1 << lg
    var largest := 0
    var largest_p := 0
    low_threshold := total >> lg
    for s in 0..n {
        c := count[s]
        if c == 0 {
            norm[s] = 0
        } else if c <= low_threshold {
            norm[s] = low
            still -= 1
        } else {
            scaled := Trunc[u64](c) * step
            var p := Trunc[int](scaled >> scale)
            if p < ZRestToBeat.Len() {
                if scaled - (Trunc[u64](p) << scale) > vstep * ZRestToBeat[p] {
                    p += 1
                }
            }
            if p > largest_p {
                largest_p = p
                largest = s
            }
            norm[s] = p
            still -= p
        }
    }
    if -still >= norm[largest] >> 1 {
        return false
    }
    norm[largest] += still
    return true
}

// ZNormalizeSafe is ZNormalize's fallback: shares rounded down (at least 1),
// then the largest shares give or take the difference. Always succeeds when
// the distinct symbols fit in 1 << lg, which ZFseLog ensures.
ZNormalizeSafe(count: &[ZFseSyms]int, n: int, total: int, lg: int, norm: mut [ZFseSyms]int) {
    size := 1 << lg
    var sum := 0
    for s in 0..n {
        c := count[s]
        var p := 0
        if c > 0 {
            p = (c << lg) / total
            if p < 1 {
                p = 1
            }
        }
        norm[s] = p
        sum += p
    }
    for sum != size {
        var big := 0
        for s in 1..n {
            if norm[s] > norm[big] {
                big = s
            }
        }
        if sum > size {
            norm[big] -= 1
            sum -= 1
        } else {
            norm[big] += size - sum
            sum = size
        }
    }
}

// ZWriteNCount writes the table description (RFC 8878 section 4.1.1) of
// norm[0..n] with log lg into out; returns its length, or -1 when out is
// too small. As the reference's FSE_writeNCount; ZNorm reads it back.
ZWriteNCount(norm: &[ZFseSyms]int, n: int, lg: int, out: mut []u8): int {
    var acc := Trunc[u64](lg - ZFseMinLog)
    var cnt := ZNcLogBits
    var pos := 0
    var remaining := (1 << lg) + 1
    var threshold := 1 << lg
    var nbits := Trunc[u64](lg + 1)
    var sym := 0
    var prev0 := false
    for sym < n && remaining > 1 {
        if prev0 {
            var start := sym
            for sym < n && norm[sym] == 0 {
                sym += 1
            }
            if sym == n {
                return -1
            }
            for sym >= start + 3 {
                start += 3
                acc = acc | (u64(3) << cnt)
                cnt += 2
                if cnt > ZNcFlushBits {
                    if pos + 2 > out.Len() {
                        return -1
                    }
                    PutLe16(out, pos, acc)
                    pos += 2
                    acc = acc >> ZNcFlushBits
                    cnt -= ZNcFlushBits
                }
            }
            acc = acc | (Trunc[u64](sym - start) << cnt)
            cnt += 2
        }
        var count := norm[sym]
        sym += 1
        max := 2 * threshold - 1 - remaining
        remaining -= if count < 0 { -count } else { count }
        count += 1
        if count >= threshold {
            count += max
        }
        acc = acc | (Trunc[u64](count) << cnt)
        cnt += nbits
        if count < max {
            cnt -= 1
        }
        prev0 = count == 1
        if remaining < 1 {
            return -1
        }
        for remaining < threshold {
            nbits -= 1
            threshold = threshold >> 1
        }
        if cnt > ZNcFlushBits {
            if pos + 2 > out.Len() {
                return -1
            }
            PutLe16(out, pos, acc)
            pos += 2
            acc = acc >> ZNcFlushBits
            cnt -= ZNcFlushBits
        }
    }
    if remaining != 1 {
        return -1
    }
    tail := Trunc[int]((cnt + 7) >> 3)
    if pos + tail > out.Len() {
        return -1
    }
    for i in 0..tail {
        out[pos + i] = Trunc[u8](acc >> Trunc[u64](8 * i))
    }
    return pos + tail
}

// PutLe16 stores the low 16 bits of x little-endian at out[i..i + 2].
PutLe16(out: mut []u8, i: int, x: u64) {
    out[i] = Trunc[u8](x)
    out[i + 1] = Trunc[u8](x >> 8)
}

// ZCost estimates, in bits, coding count[0..n] with the normalized counts
// norm (log lg); -1 when a present symbol has no probability in norm.
ZCost(count: &[ZFseSyms]int, norm: []int, n: int, lg: int): int {
    var cost := 0
    for s in 0..n {
        c := count[s]
        if c > 0 {
            var p := if s < norm.Len() { norm[s] } else { 0 }
            if p == -1 {
                p = 1
            }
            if p <= 0 {
                return -1
            }
            cost += c * ((lg << ZCostFrac) - int(ZLog256[p]))
        }
    }
    return cost >> ZCostFrac
}

// ZChoose picks one code stream's table: RLE for a single symbol, else the
// cheaper of the predefined table pre and a fitted one. Writes the table
// description into out and, when ZModeComp is chosen, writes the normalized
// counts into norm; len is -1 when out has no room.
ZChoose(count: mut [ZFseSyms]int, max_sym: int, nseq: int, last: int, max_log: int, pre: &ZCTab, pre_norm: []int, out: mut []u8, norm: mut [ZFseSyms]int): (mode: int, len: int, lg: int) {
    if count[last] == nseq {
        if out.Len() < 1 {
            return (mode: ZModeRle, len: -1, lg: 0)
        }
        out[0] = Trunc[u8](last)
        return (mode: ZModeRle, len: 1, lg: 0)
    }
    n := max_sym + 1
    var total := nseq
    // The last sequence's code rides in the initial state, not the stream.
    if count[last] > 1 {
        count[last] -= 1
        total -= 1
    }
    pre_cost := ZCost(&*count, pre_norm, n, pre.lg)
    lg := ZFseLog(max_log, total, max_sym)
    low := if nseq >= ZLowProbSeqs { -1 } else { 1 }
    if !ZNormalize(&*count, n, total, lg, low, norm) {
        ZNormalizeSafe(&*count, n, total, lg, norm)
    }
    dlen := ZWriteNCount(&*norm, n, lg, out)
    if dlen > 0 {
        cost := ZCost(&*count, norm[..], n, lg) + dlen * 8
        if pre_cost < 0 || cost < pre_cost {
            return (mode: ZModeComp, len: dlen, lg: lg)
        }
    }
    if pre_cost < 0 {
        return (mode: ZModeComp, len: -1, lg: 0)
    }
    return (mode: ZModePredef, len: 0, lg: 0)
}

// ZBitF writes an LSB-first backward bitstream a word at a time: Add bits
// (at most 56 pending after a Flush), Flush stores whole bytes.
struct ZBitF {
    acc: u64
    cnt: u64
    pos: int
    ok: bool
}

ZBitFNew(): ZBitF {
    return ZBitF(acc: 0, cnt: 0, pos: 0, ok: true)
}

// ZBfAdd appends the low nb bits of v; v must have no higher bits set.
ZBfAdd(b: mut ZBitF, v: u64, nb: u64) {
    b.acc = b.acc | (v << b.cnt)
    b.cnt += nb
}

// ZBfFlush moves the whole pending bytes into out. It stores a full word,
// so it stops (ok false, pending bits dropped) within 8 bytes of out's end.
ZBfFlush(b: mut ZBitF, out: mut []u8) {
    if b.pos + ZDfWordBytes > out.Len() {
        b.ok = false
        b.cnt = 0
        return
    }
    PutLe64(out, b.pos, b.acc)
    nbytes := b.cnt >> 3
    b.pos += Trunc[int](nbytes)
    b.acc = b.acc >> (nbytes << 3)
    b.cnt = b.cnt & 7
}

// ZBfClose adds the end-of-stream 1 bit, writes the last partial byte and
// returns the stream's length, or -1 when out was too small.
ZBfClose(b: mut ZBitF, out: mut []u8): int {
    ZBfAdd(b, 1, 1)
    ZBfFlush(b, out)
    if !b.ok {
        return -1
    }
    if b.cnt > 0 {
        out[b.pos] = Trunc[u8](b.acc)
        b.pos += 1
    }
    return b.pos
}

// ZWriteSeqCount writes the sequence count header; returns its length.
ZWriteSeqCount(out: mut []u8, nseq: int): int {
    if nseq < ZSeqCount1 {
        out[0] = Trunc[u8](nseq)
        return 1
    }
    if nseq < ZSeqCount2 {
        out[0] = Trunc[u8]((nseq >> 8) + ZSeqCount1)
        out[1] = Trunc[u8](nseq)
        return 2
    }
    v := nseq - ZSeqCount2
    out[0] = 0xFF
    out[1] = Trunc[u8](v)
    out[2] = Trunc[u8](v >> 8)
    return 3
}

// ZSeqStepO picks the offset FSE table, only allocating a ZCTab frame when
// ZModeComp is chosen.
ZSeqStepO(seqs: []ZSeq, out: mut []u8, scratch: mut []u8, p: int, mp: int, ocount: mut [ZFseSyms]int, omax: int, mcount: mut [ZFseSyms]int, mmax: int, cl_mode: int, tl_ref: &ZCTab): int {
    nseq := seqs.Len()
    last_base := (nseq - 1) * 3
    var onorm: [ZFseSyms]int = [0; ZFseSyms]
    co := ZChoose(ocount, omax, nseq, int(scratch[last_base + 1]), ZOfMaxLog, &ZOfPre, ZOfNorm[..], mut out[p..out.Len()], mut onorm)
    if co.len < 0 {
        return -1
    }
    np := p + co.len
    if co.mode == ZModeComp {
        return ZSeqStepOComp(seqs, out, scratch, np, mp, &onorm, omax, co.lg, mcount, mmax, cl_mode, tl_ref)
    }
    return ZSeqStepM(seqs, out, scratch, np, mp, mcount, mmax, cl_mode, co.mode, tl_ref, &ZOfPre)
}

ZSeqStepOComp(seqs: []ZSeq, out: mut []u8, scratch: mut []u8, p: int, mp: int, onorm: &[ZFseSyms]int, omax: int, olg: int, mcount: mut [ZFseSyms]int, mmax: int, cl_mode: int, tl_ref: &ZCTab): int {
    var to := ZCTab(st: [0; ZFseStates], dnb: [0; ZFseSyms], dfs: [0; ZFseSyms], lg: 0)
    ZBuildCTab((*onorm)[..], omax + 1, olg, mut to)
    return ZSeqStepM(seqs, out, scratch, p, mp, mcount, mmax, cl_mode, ZModeComp, tl_ref, &to)
}

// ZSeqStepM picks the match-length FSE table, only allocating a ZCTab frame
// when ZModeComp is chosen.
ZSeqStepM(seqs: []ZSeq, out: mut []u8, scratch: mut []u8, p: int, mp: int, mcount: mut [ZFseSyms]int, mmax: int, cl_mode: int, co_mode: int, tl_ref: &ZCTab, to_ref: &ZCTab): int {
    nseq := seqs.Len()
    last_base := (nseq - 1) * 3
    var mnorm: [ZFseSyms]int = [0; ZFseSyms]
    cm := ZChoose(mcount, mmax, nseq, int(scratch[last_base + 2]), ZMlMaxLog, &ZMlPre, ZMlNorm[..], mut out[p..out.Len()], mut mnorm)
    if cm.len < 0 {
        return -1
    }
    np := p + cm.len
    if cm.mode == ZModeComp {
        return ZSeqStepMComp(seqs, out, scratch, np, mp, &mnorm, mmax, cm.lg, cl_mode, co_mode, tl_ref, to_ref)
    }
    return ZEmitSeqBits(seqs, out, scratch, np, mp, cl_mode, co_mode, cm.mode, tl_ref, to_ref, &ZMlPre)
}

ZSeqStepMComp(seqs: []ZSeq, out: mut []u8, scratch: mut []u8, p: int, mp: int, mnorm: &[ZFseSyms]int, mmax: int, mlg: int, cl_mode: int, co_mode: int, tl_ref: &ZCTab, to_ref: &ZCTab): int {
    var tm := ZCTab(st: [0; ZFseStates], dnb: [0; ZFseSyms], dfs: [0; ZFseSyms], lg: 0)
    ZBuildCTab((*mnorm)[..], mmax + 1, mlg, mut tm)
    return ZEmitSeqBits(seqs, out, scratch, p, mp, cl_mode, co_mode, ZModeComp, tl_ref, to_ref, &tm)
}

ZSeqStepLComp(seqs: []ZSeq, out: mut []u8, scratch: mut []u8, p: int, mp: int, lnorm: &[ZFseSyms]int, lmax: int, llg: int, ocount: mut [ZFseSyms]int, omax: int, mcount: mut [ZFseSyms]int, mmax: int): int {
    var tl := ZCTab(st: [0; ZFseStates], dnb: [0; ZFseSyms], dfs: [0; ZFseSyms], lg: 0)
    ZBuildCTab((*lnorm)[..], lmax + 1, llg, mut tl)
    return ZSeqStepO(seqs, out, scratch, p, mp, ocount, omax, mcount, mmax, ZModeComp, &tl)
}

// ZWriteSequences writes the sequence section of seqs into out, using
// scratch (at least 3 bytes per sequence, packed sequentially as (lc, oc, mc))
// for the codes; returns its length or -1 when out is too small.
ZWriteSequences(seqs: []ZSeq, out: mut []u8, scratch: mut []u8): int {
    nseq := seqs.Len()
    if nseq == 0 {
        if out.Len() < 1 {
            return -1
        }
        out[0] = 0
        return 1
    }
    if out.Len() < ZSeqHeadMax {
        return -1
    }
    var p := ZWriteSeqCount(out, nseq)
    var lcount: [ZFseSyms]int = [0; ZFseSyms]
    var ocount: [ZFseSyms]int = [0; ZFseSyms]
    var mcount: [ZFseSyms]int = [0; ZFseSyms]
    (lmax, omax, mmax) := kernel.ZstdHistSeqs(seqs, scratch, mut lcount[..], mut ocount[..], mut mcount[..], &ZLlCodes, &ZMlCodes)
    last_base := (nseq - 1) * 3
    mp := p
    p += 1
    var lnorm: [ZFseSyms]int = [0; ZFseSyms]
    cl := ZChoose(mut lcount, lmax, nseq, int(scratch[last_base]), ZLlMaxLog, &ZLlPre, ZLlNorm[..], mut out[p..out.Len()], mut lnorm)
    if cl.len < 0 {
        return -1
    }
    p += cl.len
    if cl.mode == ZModeComp {
        return ZSeqStepLComp(seqs, out, scratch, p, mp, &lnorm, lmax, cl.lg, mut ocount, omax, mut mcount, mmax)
    }
    return ZSeqStepO(seqs, out, scratch, p, mp, mut ocount, omax, mut mcount, mmax, cl.mode, &ZLlPre)
}

// ZEmitSeqBits writes the mode byte and backward FSE bitstream for seqs.
ZEmitSeqBits(seqs: []ZSeq, out: mut []u8, scratch: mut []u8, p: int, mp: int, cl_mode: int, co_mode: int, cm_mode: int, tl_ref: &ZCTab, to_ref: &ZCTab, tm_ref: &ZCTab): int {
    return kernel.ZstdEmitSeqBits(seqs, out, scratch[..], p, mp, cl_mode, co_mode, cm_mode,
        &ZLlTab.base, &ZLlTab.bits, &ZMlTab.base, &ZMlTab.bits,
        &tl_ref.st, &tl_ref.dnb, &tl_ref.dfs, tl_ref.lg,
        &to_ref.st, &to_ref.dnb, &to_ref.dfs, to_ref.lg,
        &tm_ref.st, &tm_ref.dnb, &tm_ref.dfs, tm_ref.lg)
}
