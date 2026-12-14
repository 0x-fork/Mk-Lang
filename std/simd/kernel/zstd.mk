// Why: RFC 8878 Zstandard compression spends most of its CPU inside the
// double-hash LZ77 match finder, word comparisons, and backward bit-stream
// stores; moving those hot loops into unchecked kernels with unaligned
// 64-bit loads/stores and Ctz64 eliminates per-byte bounds checks and
// Le64/PutLe64 call overhead.
//
// What: ZstdSeq, ZstdRep, ZstdMatchLen, ZstdDfScan, ZstdEncodeHuffStream, and
// ZstdEmitSeqBits.
//
// How: each kernel validates slice capacities and index bounds once at entry,
// then operates on raw pointers via std.raw intrinsics. ZstdDfScan adds a
// caller-supplied base offset to stored 32-bit positions so persistent tables
// can be reused across frames or blocks without zero-filling between encodes.

import std.raw

const ZstPrimeLong: u64 = 0xCF1BBCDCB7A56463
const ZstPrimeShort: u64 = 889523592379
const ZstShortKeyBits: u64 = 40
const ZstWordBytes: int = 8
const ZstFastCopyMax: int = 32
const ZstWordBits: u64 = 64
const ZstByteBits: u64 = 8
const ZstMinMatch: int = 4
const ZstMatchBias: int = 3
const ZstEncWin: int = 131072
const ZstMaxBaseSum: int = 0x7FFF_FFFF
const ZstByteShiftMask: u64 = 0x38
const ZstBitRemMask: u64 = 7
const ZstFlushThreshold: u64 = 32
const ZstFlushMaxBits: u64 = 63
const ZstFseSyms: int = 64
const ZstFseSymMask: int = 63
const ZstFseStateMask: int = 511
const ZstFseNbShift: int = 16
const ZstLlModeShift: int = 6
const ZstOfModeShift: int = 4
const ZstMlModeShift: int = 2
const ZstSeqMaxBytes: int = 12
const ZstModeRle: int = 1
const ZstLlDirect: int = 64
const ZstMlDirect: int = 128
const ZstLlDeltaCode: int = 19
const ZstMlDeltaCode: int = 36
const ZstMlBias: int = 3
const ZstByteHistLen: int = 256
const ZstAllSameMul: u64 = 0x0101_0101_0101_0101
const ZstXxPrime1: u64 = 0x9E3779B185EBCA87
const ZstXxPrime2: u64 = 0xC2B2AE3D27D4EB4F
const ZstXxStripe: int = 32
const ZstXxRot: int = 31

/// One LZ77 sequence (literal length, encoded offset value, match length).
export struct ZstdSeq {
    export ll: u32
    export ofv: u32
    export ml: u32
}

/// Zstandard's three frame-persistent repeat offsets.
export struct ZstdRep {
    export r1: int
    export r2: int
    export r3: int
}

ReadU64(p: *u8, off: int): u64 {
    unsafe "caller guarantees off..off + 8 within p" {
        return raw.ReadUnaligned(raw.PtrCast[u8, u64](raw.Offset(p, off)))
    }
}

ReadU32(p: *u8, off: int): u32 {
    unsafe "caller guarantees off..off + 4 within p" {
        return raw.ReadUnaligned(raw.PtrCast[u8, u32](raw.Offset(p, off)))
    }
}

WriteU64(p: *u8, off: int, x: u64) {
    unsafe "caller guarantees off..off + 8 within p" {
        raw.WriteUnaligned(raw.PtrCast[u8, u64](raw.Offset(p, off)), x)
    }
}

HashL(w: u64, shift: u64): int {
    return Trunc[int]((w *% ZstPrimeLong) >> shift)
}

HashS(w: u64, shift: u64): int {
    return Trunc[int](((w << (ZstWordBits - ZstShortKeyBits)) *% ZstPrimeShort) >> shift)
}

MatchLenRaw(sp: *u8, a: int, b: int, limit: int): int {
    unsafe "caller guarantees 0 <= a <= b <= limit and a + (limit - b) <= src.Len()" {
        n := limit -% b
        var l := 0
        for l +% ZstWordBytes <= n {
            diff := ReadU64(sp, a +% l) ^ ReadU64(sp, b +% l)
            if diff != 0 {
                return l +% (raw.Ctz64(diff) >> 3)
            }
            l = l +% ZstWordBytes
        }
        for l < n && raw.Read(raw.Offset(sp, a +% l)) == raw.Read(raw.Offset(sp, b +% l)) {
            l = l +% 1
        }
        return l
    }
}

/// Counts matching bytes in src starting at a and b up to limit at b.
/// O(match length); allocates nothing.
export ZstdMatchLen(src: []u8, a: int, b: int, limit: int): int {
    if a < 0 || b < 0 || b >= limit || limit > src.Len() || a + (limit - b) > src.Len() {
        return 0
    }
    return MatchLenRaw(raw.Data(src), a, b, limit)
}

EncodeOff(rep: mut ZstdRep, ll: int, off: int): u32 {
    if ll > 0 {
        if off == rep.r1 {
            return 1
        }
        if off == rep.r2 {
            rep.r2 = rep.r1
            rep.r1 = off
            return 2
        }
        if off == rep.r3 {
            rep.r3 = rep.r2
            rep.r2 = rep.r1
            rep.r1 = off
            return 3
        }
    } else {
        if off == rep.r2 {
            rep.r2 = rep.r1
            rep.r1 = off
            return 1
        }
        if off == rep.r3 {
            rep.r3 = rep.r2
            rep.r2 = rep.r1
            rep.r1 = off
            return 2
        }
        if rep.r1 > 1 && off == rep.r1 - 1 {
            rep.r3 = rep.r2
            rep.r2 = rep.r1
            rep.r1 = off
            return 3
        }
    }
    rep.r3 = rep.r2
    rep.r2 = rep.r1
    rep.r1 = off
    return Trunc[u32](off + 3)
}

/// Runs the double-hash LZ77 match finder over src[start..end] with matches
/// reaching back at most ZstEncWin bytes and never below hist_floor, storing
/// position + base in the power-of-two tables long and short so callers can
/// reuse tables across blocks or frames by advancing base.
/// O(end - start); allocates nothing.
export ZstdDfScan(src: []u8, start: int, end: int, hist_floor: int, strength: int, base: int, rep: mut ZstdRep, long: mut []u32, short: mut []u32, lit_buf: mut []u8, seqs: mut []ZstdSeq): (nlit: int, nseq: int) {
    if start < 0 || end < start || end > src.Len() || hist_floor < 0 || hist_floor > start {
        return (nlit: 0, nseq: 0)
    }
    if base < 1 || end > ZstMaxBaseSum - base || strength < 0 || strength > 30 {
        return (nlit: 0, nseq: 0)
    }
    lsize := long.Len()
    ssize := short.Len()
    if lsize <= 0 || (lsize & (lsize - 1)) != 0 || ssize <= 0 || (ssize & (ssize - 1)) != 0 {
        return (nlit: 0, nseq: 0)
    }
    span := end - start
    lit_cap := lit_buf.Len()
    if lit_cap < span || seqs.Len() < span / ZstMinMatch + 1 {
        return (nlit: 0, nseq: 0)
    }
    lbits := 63 - raw.Clz64(Trunc[u64](lsize))
    sbits := 63 - raw.Clz64(Trunc[u64](ssize))
    lsh := ZstWordBits - Trunc[u64](lbits)
    ssh := ZstWordBits - Trunc[u64](sbits)
    lmask := lsize - 1
    smask := ssize - 1
    ilimit := end - ZstWordBytes
    var p := start
    var anchor := start
    var nlit := 0
    var nseq := 0
    unsafe "entry checks validate src[0..end], power-of-two tables, lit_buf, and seqs bounds" {
        sp := raw.Data(src)
        ltp := raw.DataMut(long)
        stp := raw.DataMut(short)
        lbp := raw.DataMut(lit_buf)
        seqp := raw.DataMut(seqs)
        for p < ilimit {
            w := ReadU64(sp, p)
            hl := HashL(w, lsh) & lmask
            hs := HashS(w, ssh) & smask
            cl := int(raw.Read(raw.Offset(ltp, hl))) -% base
            cs := int(raw.Read(raw.Offset(stp, hs))) -% base
            cur := Trunc[u32](p +% base)
            raw.Write(raw.Offset(ltp, hl), cur)
            raw.Write(raw.Offset(stp, hs), cur)
            low := if p -% ZstEncWin > hist_floor { p -% ZstEncWin } else { hist_floor }
            var ms := p
            var cand := 0
            var ml := 0
            r1 := rep.r1
            if p +% 1 -% r1 >= hist_floor && ReadU32(sp, p +% 1 -% r1) == Trunc[u32](w >> ZstByteBits) {
                ms = p +% 1
                cand = ms -% r1
                ml = MatchLenRaw(sp, cand +% ZstMinMatch, ms +% ZstMinMatch, end) +% ZstMinMatch
            } else {
                if cl >= low && cl < p && ReadU64(sp, cl) == w {
                    cand = cl
                    ml = MatchLenRaw(sp, cl +% ZstWordBytes, p +% ZstWordBytes, end) +% ZstWordBytes
                } else if cs >= low && cs < p && ReadU32(sp, cs) == Trunc[u32](w) {
                    w1 := ReadU64(sp, p +% 1)
                    h1 := HashL(w1, lsh) & lmask
                    c1 := int(raw.Read(raw.Offset(ltp, h1))) -% base
                    raw.Write(raw.Offset(ltp, h1), cur +% 1)
                    low1 := if p +% 1 -% ZstEncWin > hist_floor { p +% 1 -% ZstEncWin } else { hist_floor }
                    if c1 >= low1 && c1 <= p && ReadU64(sp, c1) == w1 {
                        ms = p +% 1
                        cand = c1
                        ml = MatchLenRaw(sp, c1 +% ZstWordBytes, ms +% ZstWordBytes, end) +% ZstWordBytes
                    } else {
                        cand = cs
                        ml = MatchLenRaw(sp, cs +% ZstMinMatch, p +% ZstMinMatch, end) +% ZstMinMatch
                    }
                } else {
                    p = p +% ((p -% anchor) >> strength) +% 1
                    continue
                }
                for ms > anchor && cand > hist_floor && raw.Read(raw.Offset(sp, ms -% 1)) == raw.Read(raw.Offset(sp, cand -% 1)) {
                    ms = ms -% 1
                    cand = cand -% 1
                    ml = ml +% 1
                }
            }
            ll := ms -% anchor
            if ll > 0 {
                if ll <= ZstWordBytes && nlit +% ZstWordBytes <= lit_cap && anchor +% ZstWordBytes <= end {
                    WriteU64(lbp, nlit, ReadU64(sp, anchor))
                } else if ll <= ZstFastCopyMax && nlit +% ZstFastCopyMax <= lit_cap && anchor +% ZstFastCopyMax <= end {
                    var k := 0
                    for k < ll {
                        WriteU64(lbp, nlit +% k, ReadU64(sp, anchor +% k))
                        k = k +% ZstWordBytes
                    }
                } else {
                    raw.Copy(raw.Offset(lbp, nlit), raw.Offset(sp, anchor), ll)
                }
                nlit = nlit +% ll
            }
            raw.Write(raw.Offset(seqp, nseq), ZstdSeq(ll: Trunc[u32](ll), ofv: EncodeOff(rep, ll, ms -% cand), ml: Trunc[u32](ml)))
            nseq = nseq +% 1
            var next := ms +% ml
            anchor = next
            if next <= ilimit {
                wa := ReadU64(sp, p +% 2)
                raw.Write(raw.Offset(ltp, HashL(wa, lsh) & lmask), cur +% 2)
                raw.Write(raw.Offset(stp, HashS(wa, ssh) & smask), cur +% 2)
                wb := ReadU64(sp, next -% 2)
                raw.Write(raw.Offset(ltp, HashL(wb, lsh) & lmask), Trunc[u32](next +% base -% 2))
                raw.Write(raw.Offset(stp, HashS(wb >> ZstByteBits, ssh) & smask), Trunc[u32](next +% base -% 1))
                for next <= ilimit {
                    r2 := rep.r2
                    wq := ReadU64(sp, next)
                    if next -% r2 < hist_floor || ReadU32(sp, next -% r2) != Trunc[u32](wq) {
                        break
                    }
                    rl := MatchLenRaw(sp, next -% r2 +% ZstMinMatch, next +% ZstMinMatch, end) +% ZstMinMatch
                    vq := Trunc[u32](next +% base)
                    raw.Write(raw.Offset(ltp, HashL(wq, lsh) & lmask), vq)
                    raw.Write(raw.Offset(stp, HashS(wq, ssh) & smask), vq)
                    raw.Write(raw.Offset(seqp, nseq), ZstdSeq(ll: 0, ofv: EncodeOff(rep, 0, r2), ml: Trunc[u32](rl)))
                    nseq = nseq +% 1
                    next = next +% rl
                }
                anchor = next
            }
            p = next
        }
        if anchor < end {
            rem := end -% anchor
            raw.Copy(raw.Offset(lbp, nlit), raw.Offset(sp, anchor), rem)
            nlit = nlit +% rem
        }
    }
    return (nlit: nlit, nseq: nseq)
}

/// Encodes lits[0..n] backward into out using canonical 256-entry Huffman
/// codes/lengths, returning bytes written or -1 when out is too small.
/// O(lits.Len()); allocates nothing.
export ZstdEncodeHuffStream(lits: []u8, codes: &[256]u16, clens: &[256]u8, out: mut []u8): int {
    if out.Len() < ZstWordBytes {
        return -1
    }
    room := out.Len() - ZstWordBytes
    var acc: u64 = 0
    var cnt: u64 = 0
    var pos := 0
    var i := lits.Len()
    unsafe "pos <= room guarantees pos..pos + 8 within out; 0 <= i <= lits.Len(); s in 0..255" {
        lp := raw.Data(lits)
        op := raw.DataMut(out)
        cp := raw.Data((*codes)[0..256])
        clp := raw.Data((*clens)[0..256])
        for (i & 7) != 0 {
            if cnt >= ZstFlushThreshold {
                if pos > room {
                    return -1
                }
                WriteU64(op, pos, acc)
                pos = pos +% Trunc[int](cnt >> 3)
                acc = acc >> (cnt & ZstByteShiftMask)
                cnt = cnt & ZstBitRemMask
            }
            i = i -% 1
            s := int(raw.Read(raw.Offset(lp, i)))
            acc = acc | (u64(raw.Read(raw.Offset(cp, s))) << cnt)
            cnt = cnt +% u64(raw.Read(raw.Offset(clp, s)))
        }
        for i > 0 {
            i = i -% 8
            if cnt >= ZstFlushThreshold {
                if pos > room {
                    return -1
                }
                WriteU64(op, pos, acc)
                pos = pos +% Trunc[int](cnt >> 3)
                acc = acc >> (cnt & ZstByteShiftMask)
                cnt = cnt & ZstBitRemMask
            }
            s7 := int(raw.Read(raw.Offset(lp, i +% 7)))
            acc = acc | (u64(raw.Read(raw.Offset(cp, s7))) << cnt)
            cnt = cnt +% u64(raw.Read(raw.Offset(clp, s7)))
            s6 := int(raw.Read(raw.Offset(lp, i +% 6)))
            acc = acc | (u64(raw.Read(raw.Offset(cp, s6))) << cnt)
            cnt = cnt +% u64(raw.Read(raw.Offset(clp, s6)))
            if cnt >= ZstFlushThreshold {
                if pos > room {
                    return -1
                }
                WriteU64(op, pos, acc)
                pos = pos +% Trunc[int](cnt >> 3)
                acc = acc >> (cnt & ZstByteShiftMask)
                cnt = cnt & ZstBitRemMask
            }
            s5 := int(raw.Read(raw.Offset(lp, i +% 5)))
            acc = acc | (u64(raw.Read(raw.Offset(cp, s5))) << cnt)
            cnt = cnt +% u64(raw.Read(raw.Offset(clp, s5)))
            s4 := int(raw.Read(raw.Offset(lp, i +% 4)))
            acc = acc | (u64(raw.Read(raw.Offset(cp, s4))) << cnt)
            cnt = cnt +% u64(raw.Read(raw.Offset(clp, s4)))
            if cnt >= ZstFlushThreshold {
                if pos > room {
                    return -1
                }
                WriteU64(op, pos, acc)
                pos = pos +% Trunc[int](cnt >> 3)
                acc = acc >> (cnt & ZstByteShiftMask)
                cnt = cnt & ZstBitRemMask
            }
            s3 := int(raw.Read(raw.Offset(lp, i +% 3)))
            acc = acc | (u64(raw.Read(raw.Offset(cp, s3))) << cnt)
            cnt = cnt +% u64(raw.Read(raw.Offset(clp, s3)))
            s2 := int(raw.Read(raw.Offset(lp, i +% 2)))
            acc = acc | (u64(raw.Read(raw.Offset(cp, s2))) << cnt)
            cnt = cnt +% u64(raw.Read(raw.Offset(clp, s2)))
            if cnt >= ZstFlushThreshold {
                if pos > room {
                    return -1
                }
                WriteU64(op, pos, acc)
                pos = pos +% Trunc[int](cnt >> 3)
                acc = acc >> (cnt & ZstByteShiftMask)
                cnt = cnt & ZstBitRemMask
            }
            s1 := int(raw.Read(raw.Offset(lp, i +% 1)))
            acc = acc | (u64(raw.Read(raw.Offset(cp, s1))) << cnt)
            cnt = cnt +% u64(raw.Read(raw.Offset(clp, s1)))
            s0 := int(raw.Read(raw.Offset(lp, i)))
            acc = acc | (u64(raw.Read(raw.Offset(cp, s0))) << cnt)
            cnt = cnt +% u64(raw.Read(raw.Offset(clp, s0)))
        }
        if cnt >= ZstFlushThreshold {
            if pos > room {
                return -1
            }
            WriteU64(op, pos, acc)
            pos = pos +% Trunc[int](cnt >> 3)
            acc = acc >> (cnt & ZstByteShiftMask)
            cnt = cnt & ZstBitRemMask
        }
        acc = acc | (u64(1) << cnt)
        cnt = cnt +% 1
        if pos > room {
            return -1
        }
        WriteU64(op, pos, acc)
        pos = pos +% Trunc[int](cnt >> 3)
        acc = acc >> (cnt & ZstByteShiftMask)
        cnt = cnt & ZstBitRemMask
        if cnt > 0 {
            if pos >= out.Len() {
                return -1
            }
            raw.Write(raw.Offset(op, pos), Trunc[u8](acc))
            pos = pos +% 1
        }
    }
    return pos
}

/// Writes the sequence mode byte and backward FSE bitstream for seqs into
/// out[p..], returning the new output offset or -1 when out is too small.
/// O(seqs.Len()); allocates nothing.
export ZstdEmitSeqBits(seqs: []ZstdSeq, out: mut []u8, scratch: []u8, p: int, mp: int, cl_mode: int, co_mode: int, cm_mode: int, ll_base: &[ZstFseSyms]u32, ll_bits: &[ZstFseSyms]u8, ml_base: &[ZstFseSyms]u32, ml_bits: &[ZstFseSyms]u8, tl_st: &[512]u16, tl_dnb: &[ZstFseSyms]int, tl_dfs: &[ZstFseSyms]int, tl_lg: int, to_st: &[512]u16, to_dnb: &[ZstFseSyms]int, to_dfs: &[ZstFseSyms]int, to_lg: int, tm_st: &[512]u16, tm_dnb: &[ZstFseSyms]int, tm_dfs: &[ZstFseSyms]int, tm_lg: int): int {
    nseq := seqs.Len()
    if nseq <= 0 || mp < 0 || p <= mp || p + ZstWordBytes > out.Len() || scratch.Len() < nseq * 3 {
        return -1
    }
    if tl_lg < 0 || tl_lg > 9 || to_lg < 0 || to_lg > 9 || tm_lg < 0 || tm_lg > 9 {
        return -1
    }
    out[mp] = Trunc[u8]((cl_mode << ZstLlModeShift) | (co_mode << ZstOfModeShift) | (cm_mode << ZstMlModeShift))
    lrle := cl_mode == ZstModeRle
    orle := co_mode == ZstModeRle
    mrle := cm_mode == ZstModeRle
    last := nseq - 1
    last_base := last * 3
    room := out.Len() - p - ZstWordBytes
    var acc: u64 = 0
    var cnt: u64 = 0
    var pos := 0
    unsafe "entry checks validate seqs, scratch, out[p..], and fixed-size FSE/code tables" {
        sp := raw.Data(seqs)
        scp := raw.Data(scratch)
        op := raw.Offset(raw.DataMut(out), p)
        p_llb := raw.Data((*ll_base)[0..ZstFseSyms])
        p_llbits := raw.Data((*ll_bits)[0..ZstFseSyms])
        p_mlb := raw.Data((*ml_base)[0..ZstFseSyms])
        p_mlbits := raw.Data((*ml_bits)[0..ZstFseSyms])
        p_tlst := raw.Data((*tl_st)[0..512])
        p_tldnb := raw.Data((*tl_dnb)[0..ZstFseSyms])
        p_tldfs := raw.Data((*tl_dfs)[0..ZstFseSyms])
        p_tost := raw.Data((*to_st)[0..512])
        p_todnb := raw.Data((*to_dnb)[0..ZstFseSyms])
        p_todfs := raw.Data((*to_dfs)[0..ZstFseSyms])
        p_tmst := raw.Data((*tm_st)[0..512])
        p_tmdnb := raw.Data((*tm_dnb)[0..ZstFseSyms])
        p_tmdfs := raw.Data((*tm_dfs)[0..ZstFseSyms])

        lc0 := int(raw.Read(raw.Offset(scp, last_base))) & ZstFseSymMask
        oc0 := int(raw.Read(raw.Offset(scp, last_base +% 1))) & ZstFseSymMask
        mc0 := int(raw.Read(raw.Offset(scp, last_base +% 2))) & ZstFseSymMask
        var sl := if lrle { 0 } else {
            d0 := raw.Read(raw.Offset(p_tldnb, lc0))
            nb0 := (d0 + 32768) >> ZstFseNbShift
            v0 := (nb0 << ZstFseNbShift) - d0
            int(raw.Read(raw.Offset(p_tlst, ((v0 >> nb0) + raw.Read(raw.Offset(p_tldfs, lc0))) & ZstFseStateMask)))
        }
        var so := if orle { 0 } else {
            d0 := raw.Read(raw.Offset(p_todnb, oc0))
            nb0 := (d0 + 32768) >> ZstFseNbShift
            v0 := (nb0 << ZstFseNbShift) - d0
            int(raw.Read(raw.Offset(p_tost, ((v0 >> nb0) + raw.Read(raw.Offset(p_todfs, oc0))) & ZstFseStateMask)))
        }
        var sm := if mrle { 0 } else {
            d0 := raw.Read(raw.Offset(p_tmdnb, mc0))
            nb0 := (d0 + 32768) >> ZstFseNbShift
            v0 := (nb0 << ZstFseNbShift) - d0
            int(raw.Read(raw.Offset(p_tmst, ((v0 >> nb0) + raw.Read(raw.Offset(p_tmdfs, mc0))) & ZstFseStateMask)))
        }
        sq0 := raw.Read(raw.Offset(sp, last))
        acc = u64(sq0.ll - raw.Read(raw.Offset(p_llb, lc0)))
        cnt = u64(raw.Read(raw.Offset(p_llbits, lc0)))
        if cnt > ZstFlushThreshold {
            WriteU64(op, pos, acc)
            pos = pos +% Trunc[int](cnt >> 3)
            acc = acc >> (cnt & ZstByteShiftMask)
            cnt = cnt & ZstBitRemMask
        }
        acc = acc | (u64(sq0.ml - raw.Read(raw.Offset(p_mlb, mc0))) << cnt)
        cnt = cnt +% u64(raw.Read(raw.Offset(p_mlbits, mc0)))
        ob0 := Trunc[u64](oc0)
        acc = acc | ((u64(sq0.ofv) - (u64(1) << ob0)) << cnt)
        cnt = cnt +% ob0
        var k := nseq - 2
        var k_base := k * 3
        if !lrle && !orle && !mrle && pos + (nseq - 1) * ZstSeqMaxBytes <= room {
            for k >= 0 {
                if cnt > ZstFlushThreshold {
                    WriteU64(op, pos, acc)
                    pos = pos +% Trunc[int](cnt >> 3)
                    acc = acc >> (cnt & ZstByteShiftMask)
                    cnt = cnt & ZstBitRemMask
                }
                lc := int(raw.Read(raw.Offset(scp, k_base))) & ZstFseSymMask
                oc := int(raw.Read(raw.Offset(scp, k_base +% 1))) & ZstFseSymMask
                mc := int(raw.Read(raw.Offset(scp, k_base +% 2))) & ZstFseSymMask
                sq := raw.Read(raw.Offset(sp, k))
                onb := (so +% raw.Read(raw.Offset(p_todnb, oc))) >> ZstFseNbShift
                acc = acc | (Trunc[u64](so & ((1 << onb) - 1)) << cnt)
                cnt = cnt +% Trunc[u64](onb)
                so = int(raw.Read(raw.Offset(p_tost, ((so >> onb) +% raw.Read(raw.Offset(p_todfs, oc))) & ZstFseStateMask)))
                mnb := (sm +% raw.Read(raw.Offset(p_tmdnb, mc))) >> ZstFseNbShift
                acc = acc | (Trunc[u64](sm & ((1 << mnb) - 1)) << cnt)
                cnt = cnt +% Trunc[u64](mnb)
                sm = int(raw.Read(raw.Offset(p_tmst, ((sm >> mnb) +% raw.Read(raw.Offset(p_tmdfs, mc))) & ZstFseStateMask)))
                lnb := (sl +% raw.Read(raw.Offset(p_tldnb, lc))) >> ZstFseNbShift
                acc = acc | (Trunc[u64](sl & ((1 << lnb) - 1)) << cnt)
                cnt = cnt +% Trunc[u64](lnb)
                sl = int(raw.Read(raw.Offset(p_tlst, ((sl >> lnb) +% raw.Read(raw.Offset(p_tldfs, lc))) & ZstFseStateMask)))
                ll_b1 := u64(raw.Read(raw.Offset(p_llbits, lc)))
                if cnt + ll_b1 > ZstFlushMaxBits {
                    WriteU64(op, pos, acc)
                    pos = pos +% Trunc[int](cnt >> 3)
                    acc = acc >> (cnt & ZstByteShiftMask)
                    cnt = cnt & ZstBitRemMask
                }
                acc = acc | (u64(sq.ll - raw.Read(raw.Offset(p_llb, lc))) << cnt)
                cnt = cnt +% ll_b1
                ml_b1 := u64(raw.Read(raw.Offset(p_mlbits, mc)))
                ob := Trunc[u64](oc)
                if cnt + ml_b1 + ob > ZstFlushMaxBits {
                    WriteU64(op, pos, acc)
                    pos = pos +% Trunc[int](cnt >> 3)
                    acc = acc >> (cnt & ZstByteShiftMask)
                    cnt = cnt & ZstBitRemMask
                }
                acc = acc | (u64(sq.ml - raw.Read(raw.Offset(p_mlb, mc))) << cnt)
                cnt = cnt +% ml_b1
                acc = acc | ((u64(sq.ofv) - (u64(1) << ob)) << cnt)
                cnt = cnt +% ob
                k = k -% 1
                k_base = k_base -% 3
            }
        } else {
            for k >= 0 {
                if pos > room {
                    return -1
                }
                if cnt > ZstFlushThreshold {
                    WriteU64(op, pos, acc)
                    pos = pos +% Trunc[int](cnt >> 3)
                    acc = acc >> (cnt & ZstByteShiftMask)
                    cnt = cnt & ZstBitRemMask
                }
                lc := int(raw.Read(raw.Offset(scp, k_base))) & ZstFseSymMask
                oc := int(raw.Read(raw.Offset(scp, k_base +% 1))) & ZstFseSymMask
                mc := int(raw.Read(raw.Offset(scp, k_base +% 2))) & ZstFseSymMask
                sq := raw.Read(raw.Offset(sp, k))
                if !orle {
                    nb := (so +% raw.Read(raw.Offset(p_todnb, oc))) >> ZstFseNbShift
                    acc = acc | (Trunc[u64](so & ((1 << nb) - 1)) << cnt)
                    cnt = cnt +% Trunc[u64](nb)
                    so = int(raw.Read(raw.Offset(p_tost, ((so >> nb) +% raw.Read(raw.Offset(p_todfs, oc))) & ZstFseStateMask)))
                }
                if !mrle {
                    nb := (sm +% raw.Read(raw.Offset(p_tmdnb, mc))) >> ZstFseNbShift
                    acc = acc | (Trunc[u64](sm & ((1 << nb) - 1)) << cnt)
                    cnt = cnt +% Trunc[u64](nb)
                    sm = int(raw.Read(raw.Offset(p_tmst, ((sm >> nb) +% raw.Read(raw.Offset(p_tmdfs, mc))) & ZstFseStateMask)))
                }
                if !lrle {
                    nb := (sl +% raw.Read(raw.Offset(p_tldnb, lc))) >> ZstFseNbShift
                    acc = acc | (Trunc[u64](sl & ((1 << nb) - 1)) << cnt)
                    cnt = cnt +% Trunc[u64](nb)
                    sl = int(raw.Read(raw.Offset(p_tlst, ((sl >> nb) +% raw.Read(raw.Offset(p_tldfs, lc))) & ZstFseStateMask)))
                }
                ll_b2 := u64(raw.Read(raw.Offset(p_llbits, lc)))
                if cnt + ll_b2 > ZstFlushMaxBits {
                    if pos > room {
                        return -1
                    }
                    WriteU64(op, pos, acc)
                    pos = pos +% Trunc[int](cnt >> 3)
                    acc = acc >> (cnt & ZstByteShiftMask)
                    cnt = cnt & ZstBitRemMask
                }
                acc = acc | (u64(sq.ll - raw.Read(raw.Offset(p_llb, lc))) << cnt)
                cnt = cnt +% ll_b2
                ml_b2 := u64(raw.Read(raw.Offset(p_mlbits, mc)))
                ob := Trunc[u64](oc)
                if cnt + ml_b2 + ob > ZstFlushMaxBits {
                    if pos > room {
                        return -1
                    }
                    WriteU64(op, pos, acc)
                    pos = pos +% Trunc[int](cnt >> 3)
                    acc = acc >> (cnt & ZstByteShiftMask)
                    cnt = cnt & ZstBitRemMask
                }
                acc = acc | (u64(sq.ml - raw.Read(raw.Offset(p_mlb, mc))) << cnt)
                cnt = cnt +% ml_b2
                acc = acc | ((u64(sq.ofv) - (u64(1) << ob)) << cnt)
                cnt = cnt +% ob
                k = k -% 1
                k_base = k_base -% 3
            }
        }
        if pos > room {
            return -1
        }
        WriteU64(op, pos, acc)
        pos = pos +% Trunc[int](cnt >> 3)
        acc = acc >> (cnt & ZstByteShiftMask)
        cnt = cnt & ZstBitRemMask
        if !mrle {
            acc = acc | (Trunc[u64](sm - (1 << tm_lg)) << cnt)
            cnt = cnt +% Trunc[u64](tm_lg)
        }
        if !orle {
            acc = acc | (Trunc[u64](so - (1 << to_lg)) << cnt)
            cnt = cnt +% Trunc[u64](to_lg)
        }
        if !lrle {
            acc = acc | (Trunc[u64](sl - (1 << tl_lg)) << cnt)
            cnt = cnt +% Trunc[u64](tl_lg)
        }
        acc = acc | (u64(1) << cnt)
        cnt = cnt +% 1
        if pos > room {
            return -1
        }
        WriteU64(op, pos, acc)
        pos = pos +% Trunc[int](cnt >> 3)
        acc = acc >> (cnt & ZstByteShiftMask)
        cnt = cnt & ZstBitRemMask
        if cnt > 0 {
            if pos >= out.Len() - p {
                return -1
            }
            raw.Write(raw.Offset(op, pos), Trunc[u8](acc))
            pos = pos +% 1
        }
    }
    return p + pos
}

/// Reports whether every byte in src equals src[0]; false for empty src.
/// O(src.Len()); allocates nothing.
export ZstdAllSame(src: []u8): bool {
    n := src.Len()
    if n == 0 {
        return false
    }
    first := src[0]
    if n == 1 {
        return true
    }
    unsafe "0 <= i <= n validated by loop bounds" {
        sp := raw.Data(src)
        rep64 := u64(first) *% ZstAllSameMul
        var i := 0
        for i +% ZstWordBytes <= n {
            if ReadU64(sp, i) != rep64 {
                return false
            }
            i = i +% ZstWordBytes
        }
        for i < n {
            if raw.Read(raw.Offset(sp, i)) != first {
                return false
            }
            i = i +% 1
        }
    }
    return true
}

/// Counts byte frequencies in src into freq[0..256] using four independent
/// histogram lanes, returning the number of distinct symbols and largest symbol.
/// O(src.Len()); allocates nothing.
export ZstdCountBytes(src: []u8, freq: mut []int): (distinct: int, max_sym: int) {
    if freq.Len() < ZstByteHistLen {
        return (distinct: 0, max_sym: 0)
    }
    n := src.Len()
    var f0: [ZstByteHistLen]u32 = [0; ZstByteHistLen]
    var f1: [ZstByteHistLen]u32 = [0; ZstByteHistLen]
    var f2: [ZstByteHistLen]u32 = [0; ZstByteHistLen]
    var f3: [ZstByteHistLen]u32 = [0; ZstByteHistLen]
    unsafe "0 <= i <= n validated by loop bounds; byte indices are 0..255; freq.Len() >= 256" {
        sp := raw.Data(src)
        p0 := raw.DataMut(mut f0)
        p1 := raw.DataMut(mut f1)
        p2 := raw.DataMut(mut f2)
        p3 := raw.DataMut(mut f3)
        var i := 0
        for i +% ZstWordBytes <= n {
            w := ReadU64(sp, i)
            q0 := raw.Offset(p0, Trunc[int](w & 0xFF))
            raw.Write(q0, raw.Read(q0) +% 1)
            q1 := raw.Offset(p1, Trunc[int]((w >> ZstByteBits) & 0xFF))
            raw.Write(q1, raw.Read(q1) +% 1)
            q2 := raw.Offset(p2, Trunc[int]((w >> (ZstByteBits * 2)) & 0xFF))
            raw.Write(q2, raw.Read(q2) +% 1)
            q3 := raw.Offset(p3, Trunc[int]((w >> (ZstByteBits * 3)) & 0xFF))
            raw.Write(q3, raw.Read(q3) +% 1)
            q4 := raw.Offset(p0, Trunc[int]((w >> (ZstByteBits * 4)) & 0xFF))
            raw.Write(q4, raw.Read(q4) +% 1)
            q5 := raw.Offset(p1, Trunc[int]((w >> (ZstByteBits * 5)) & 0xFF))
            raw.Write(q5, raw.Read(q5) +% 1)
            q6 := raw.Offset(p2, Trunc[int]((w >> (ZstByteBits * 6)) & 0xFF))
            raw.Write(q6, raw.Read(q6) +% 1)
            q7 := raw.Offset(p3, Trunc[int]((w >> (ZstByteBits * 7)) & 0xFF))
            raw.Write(q7, raw.Read(q7) +% 1)
            i = i +% ZstWordBytes
        }
        for i < n {
            s := int(raw.Read(raw.Offset(sp, i)))
            q := raw.Offset(p0, s)
            raw.Write(q, raw.Read(q) +% 1)
            i = i +% 1
        }
        fp := raw.DataMut(freq)
        var distinct := 0
        var max_sym := 0
        for s in 0..ZstByteHistLen {
            c := int(raw.Read(raw.Offset(p0, s)) +% raw.Read(raw.Offset(p1, s)) +% raw.Read(raw.Offset(p2, s)) +% raw.Read(raw.Offset(p3, s)))
            raw.Write(raw.Offset(fp, s), c)
            if c > 0 {
                distinct = distinct +% 1
                max_sym = s
            }
        }
        return (distinct: distinct, max_sym: max_sym)
    }
}

/// Maps seqs[0..n] to (ll, of, ml) FSE codes packed in scratch[0..3*n] and
/// accumulates their counts into lcount, ocount, mcount, returning max codes.
/// O(seqs.Len()); allocates nothing.
export ZstdHistSeqs(seqs: []ZstdSeq, scratch: mut []u8, lcount: mut []int, ocount: mut []int, mcount: mut []int, ll_codes: &[ZstLlDirect]u8, ml_codes: &[ZstMlDirect]u8): (lmax: int, omax: int, mmax: int) {
    nseq := seqs.Len()
    if nseq <= 0 || scratch.Len() < nseq * 3 || lcount.Len() < ZstFseSyms || ocount.Len() < ZstFseSyms || mcount.Len() < ZstFseSyms {
        return (lmax: 0, omax: 0, mmax: 0)
    }
    var lmax := 0
    var omax := 0
    var mmax := 0
    unsafe "entry checks guarantee seqs[0..nseq], scratch[0..3*nseq], and fixed code/count bounds" {
        sp := raw.Data(seqs)
        scp := raw.DataMut(scratch)
        lcp := raw.DataMut(lcount)
        ocp := raw.DataMut(ocount)
        mcp := raw.DataMut(mcount)
        pllc := raw.Data((*ll_codes)[0..ZstLlDirect])
        pmlc := raw.Data((*ml_codes)[0..ZstMlDirect])
        var base := 0
        for i in 0..nseq {
            sq := raw.Read(raw.Offset(sp, i))
            ll := int(sq.ll)
            lc := if ll < ZstLlDirect { int(raw.Read(raw.Offset(pllc, ll))) } else { (63 - raw.Clz64(Trunc[u64](ll))) + ZstLlDeltaCode }
            mb_raw := int(sq.ml) -% ZstMlBias
            mb := if mb_raw < 0 { 0 } else { mb_raw }
            mc := if mb < ZstMlDirect { int(raw.Read(raw.Offset(pmlc, mb))) } else { (63 - raw.Clz64(Trunc[u64](mb))) + ZstMlDeltaCode }
            oc := if sq.ofv == 0 { 0 } else { 63 - raw.Clz64(u64(sq.ofv)) }
            raw.Write(raw.Offset(scp, base), Trunc[u8](lc))
            raw.Write(raw.Offset(scp, base +% 1), Trunc[u8](oc))
            raw.Write(raw.Offset(scp, base +% 2), Trunc[u8](mc))
            base = base +% 3
            pl := raw.Offset(lcp, lc & ZstFseSymMask)
            raw.Write(pl, raw.Read(pl) +% 1)
            po := raw.Offset(ocp, oc & ZstFseSymMask)
            raw.Write(po, raw.Read(po) +% 1)
            pm := raw.Offset(mcp, mc & ZstFseSymMask)
            raw.Write(pm, raw.Read(pm) +% 1)
            if lc > lmax {
                lmax = lc
            }
            if oc > omax {
                omax = oc
            }
            if mc > mmax {
                mmax = mc
            }
        }
    }
    return (lmax: lmax, omax: omax, mmax: mmax)
}

/// Absorbs all whole 32-byte XXH64 stripes from data into lanes v1..v4 and
/// returns the number of bytes consumed. O(data.Len()); allocates nothing.
export ZstdXxh64Stripes(data: []u8, v1: mut u64, v2: mut u64, v3: mut u64, v4: mut u64): int {
    n := data.Len()
    limit := n - (n & (ZstXxStripe - 1))
    if limit == 0 {
        return 0
    }
    var a1 := *v1
    var a2 := *v2
    var a3 := *v3
    var a4 := *v4
    unsafe "0 <= i + 32 <= limit <= data.Len() guaranteed by loop guard" {
        dp := raw.Data(data)
        var i := 0
        for i < limit {
            a1 = raw.RotL64(a1 +% ReadU64(dp, i) *% ZstXxPrime2, ZstXxRot) *% ZstXxPrime1
            a2 = raw.RotL64(a2 +% ReadU64(dp, i +% ZstWordBytes) *% ZstXxPrime2, ZstXxRot) *% ZstXxPrime1
            a3 = raw.RotL64(a3 +% ReadU64(dp, i +% (ZstWordBytes * 2)) *% ZstXxPrime2, ZstXxRot) *% ZstXxPrime1
            a4 = raw.RotL64(a4 +% ReadU64(dp, i +% (ZstWordBytes * 3)) *% ZstXxPrime2, ZstXxRot) *% ZstXxPrime1
            i = i +% ZstXxStripe
        }
    }
    *v1 = a1
    *v2 = a2
    *v3 = a3
    *v4 = a4
    return limit
}
