// Why: HTTP responses and archives need pure-Mk RFC 8878 Zstandard compression
// beside ZstdDecoder, with zero unsafe code and bounded arena memory.
//
// What: ZstdCompress and ZstdCompressLevel (RFC 8878 one-shot compression),
// plus the shared block, LZ77, Huffman, and FSE encoder primitives used by
// ZstdEncoder (zstd_stream.mk).
//
// How: writes RFC 8878 frames with an XXH64 content checksum. Each block of up
// to 128 KiB picks RLE_Block for single-byte runs, Compressed_Block, or
// Raw_Block when incompressible, so output never expands past Raw_Block
// framing. A Compressed_Block's sequences come from the double-hash finder
// (zstd_match.mk) at levels 1 to 3, or from hash chains with lazy matching
// here at higher levels; its literals are direct-weight Huffman, RLE or raw,
// and its sequence codes use RLE, predefined or fitted FSE tables
// (zstd_fse.mk).

import std.simd.kernel

const ZEncMagic: u32 = 0xFD2FB528
const ZEncWin: int = 131072
const ZEncWinDesc: u8 = 0x38 // 1 << (10 + 7) = 128 KiB
const ZEncHistCap: int = 262144
const ZEncOutCap: int = 131136
const ZEncHashBits: int = 15
const ZEncHashSize: int = 32768
const ZEncHashMask: int = 32767
const ZEncChainMask: int = 131071
const ZEncMaxSeqs: int = 43700
const ZEncHashMul: u32 = 2654435761
const ZEncMinMatch: int = 4
const ZEncMaxHuffBits: int = 11
const ZEncMaxDirectWeightSym: int = 128
const ZEncHuffMinLits: int = 48
const ZEncFourStreamMinLits: int = 1024
const ZEncSeqBufCap: int = 131072
const ZHuffGroup: int = 4 // literals coded per bit-writer flush
const ZHuffGroupMask: int = 3
const ZEncScratchPad: int = 1024 // Huffman table description room past the literals

// Frame Header Descriptor flags (RFC 8878 section 3.1.1.1.1).
const ZFhdSingleSeg: u8 = 0x20
const ZFhdChecksum: u8 = 0x04
const ZFhdFcs2: u8 = 0x40
const ZFhdFcs4: u8 = 0x80
const ZFhdFcs8: u8 = 0xC0

// Block types (RFC 8878 section 3.1.1.2).
const ZBlkRaw: int = 0
const ZBlkRle: int = 1
const ZBlkComp: int = 2

// Sequence table compression modes (RFC 8878 section 3.1.1.3.2.1).
const ZModePredef: int = 0
const ZModeRle: int = 1

// ZSeq is one LZ77 sequence before FSE coding.
type ZSeq = kernel.ZstdSeq

// ZRep holds Zstandard's three frame-persistent repeat offsets.
type ZRep = kernel.ZstdRep

ZRepInit(): ZRep {
    return ZRep(r1: 1, r2: 4, r3: 8)
}

ZstdBound(n: int): int {
    return n + (n >> 15) + 64
}

// ZHash4 hashes four bytes at src[p..p + 4] into [0, ZEncHashSize).
ZHash4(src: []u8, p: int): int {
    return Trunc[int]((Le32(src, p) *% ZEncHashMul) >> Trunc[u32](32 - ZEncHashBits))
}

// ZMatchLen counts matching bytes starting at a and b up to limit.
ZMatchLen(src: []u8, a: int, b: int, limit: int): int {
    return kernel.ZstdMatchLen(src, a, b, limit)
}

// ZAllSame reports whether every byte in b equals b[0].
ZAllSame(b: []u8): bool {
    return kernel.ZstdAllSame(b)
}

// ZEncodeOff computes RFC 8878 Offset_Value for match distance off and updates rep.
ZEncodeOff(rep: mut ZRep, ll: int, off: int): u32 {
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

// ZBestMatch searches repeat offsets and the 4-byte hash chain at pos.
ZBestMatch(src: []u8, pos: int, min_pos: int, end: int, rep: &ZRep, lit_len: int, head: []u32, chain: []u32, max_probes: int): (ml: int, off: int) {
    var best_ml := 0
    var best_off := 0
    // Check repeat offsets first; length 3 is profitable for repeat codes.
    var reps: [3]int = [rep.r1, rep.r2, rep.r3]
    if lit_len == 0 {
        reps[0] = rep.r2
        reps[1] = rep.r3
        reps[2] = if rep.r1 > 1 { rep.r1 - 1 } else { 0 }
    }
    for ri in 0..3 {
        ro := reps[ri]
        if ro > 0 && pos - ro >= min_pos && pos + 3 <= end {
            cand := pos - ro
            if src[cand] == src[pos] && src[cand + 1] == src[pos + 1] && src[cand + 2] == src[pos + 2] {
                ml := ZMatchLen(src, cand, pos, end)
                if ml > best_ml {
                    best_ml = ml
                    best_off = ro
                    if pos + ml == end {
                        return (ml: best_ml, off: best_off)
                    }
                }
            }
        }
    }
    if pos + ZEncMinMatch > end {
        return (ml: best_ml, off: best_off)
    }
    h := ZHash4(src, pos)
    var cand_plus := int(head[h])
    var probes := 0
    for cand_plus > 0 && probes < max_probes {
        cand := cand_plus - 1
        if cand < min_pos || cand >= pos {
            break
        }
        if src[cand] == src[pos] && src[cand + 1] == src[pos + 1] && src[cand + 2] == src[pos + 2] && src[cand + 3] == src[pos + 3] {
            ml := ZMatchLen(src, cand, pos, end)
            if ml > best_ml && (ml >= ZEncMinMatch || best_ml == 0) {
                best_ml = ml
                best_off = pos - cand
                if ml >= 128 || pos + ml == end {
                    break
                }
            }
        }
        next_plus := int(chain[cand & ZEncChainMask])
        if next_plus >= cand_plus {
            break
        }
        cand_plus = next_plus
        probes += 1
    }
    return (ml: best_ml, off: best_off)
}

// ZInsertHash inserts position p into the 4-byte hash chain.
ZInsertHash(src: []u8, p: int, head: mut []u32, chain: mut []u32) {
    h := ZHash4(src, p)
    chain[p & ZEncChainMask] = head[h]
    head[h] = Trunc[u32](p + 1)
}

// ZScanBlock finds LZ77 sequences in src[start..end] using history down to
// hist_floor, writing literals into lit_buf and sequences into seqs.
ZScanBlock(src: []u8, start: int, end: int, hist_floor: int, level: int, rep: mut ZRep, head: mut []u32, chain: mut []u32, lit_buf: mut []u8, seqs: mut []ZSeq): (nlit: int, nseq: int) {
    max_probes := if level <= 1 { 1 } else if level == 2 { 4 } else { 12 }
    lazy := level >= 3
    var p := start
    var anchor := start
    var nlit := 0
    var nseq := 0
    limit := end - ZEncMinMatch
    for p <= limit {
        min_pos := if p - ZEncWin > hist_floor { p - ZEncWin } else { hist_floor }
        ll_now := p - anchor
        m := ZBestMatch(src, p, min_pos, end, &*rep, ll_now, head[..], chain[..], max_probes)
        ZInsertHash(src, p, head, chain)
        if m.ml < 3 || (m.ml == 3 && m.off != rep.r1 && m.off != rep.r2 && m.off != rep.r3 && m.off != rep.r1 - 1) {
            p += 1
            continue
        }
        var best_ml := m.ml
        var best_off := m.off
        if lazy && p + 1 <= limit && best_ml < 64 {
            min_next := if p + 1 - ZEncWin > hist_floor { p + 1 - ZEncWin } else { hist_floor }
            m2 := ZBestMatch(src, p + 1, min_next, end, &*rep, ll_now + 1, head[..], chain[..], max_probes)
            if m2.ml >= best_ml + 2 {
                p += 1
                ZInsertHash(src, p, head, chain)
                best_ml = m2.ml
                best_off = m2.off
            }
        }
        ll := p - anchor
        if ll > 0 {
            (mut lit_buf[nlit..nlit + ll]).CopyFrom(src[anchor..p])
            nlit += ll
        }
        ofv := ZEncodeOff(rep, ll, best_off)
        seqs[nseq] = ZSeq(ll: Trunc[u32](ll), ofv: ofv, ml: Trunc[u32](best_ml))
        nseq += 1
        // Index intermediate positions for stronger chains on levels >= 2.
        step_end := p + best_ml
        if level >= 2 {
            idx_end := if step_end - 1 < limit { step_end - 1 } else { limit }
            var q := p + 1
            for q <= idx_end {
                ZInsertHash(src, q, head, chain)
                q += 1
            }
        }
        p = step_end
        anchor = p
    }
    if anchor < end {
        rem := end - anchor
        (mut lit_buf[nlit..nlit + rem]).CopyFrom(src[anchor..end])
        nlit += rem
    }
    return (nlit: nlit, nseq: nseq)
}

// ZWriteRawRleLitHeader writes a Raw (kind=0) or RLE (kind=1) literals header.
ZWriteRawRleLitHeader(out: mut []u8, pos: int, kind: int, size: int): int {
    if size < 32 {
        out[pos] = Trunc[u8](kind | (size << 3))
        return pos + 1
    }
    if size < 4096 {
        out[pos] = Trunc[u8](kind | (1 << 2) | ((size & 15) << 4))
        out[pos + 1] = Trunc[u8](size >> 4)
        return pos + 2
    }
    out[pos] = Trunc[u8](kind | (3 << 2) | ((size & 15) << 4))
    out[pos + 1] = Trunc[u8]((size >> 4) & 0xFF)
    out[pos + 2] = Trunc[u8](size >> 12)
    return pos + 3
}

// ZEncodeHuffStream encodes lits[0..n] backward into out using canonical codes.
ZEncodeHuffStream(lits: []u8, codes: &[256]u16, clens: &[256]u8, out: mut []u8): int {
    return kernel.ZstdEncodeHuffStream(lits, codes, clens, out)
}

// ZWriteLiterals encodes lit_buf[0..nlit] into out, choosing the smallest of
// RLE, direct-weight Huffman (1-stream or 4-stream), and Raw literals;
// returns -1 if even the smallest representation does not fit in out.
ZWriteLiterals(lit_buf: []u8, out: mut []u8, scratch: mut []u8): int {
    _ = scratch
    nlit := lit_buf.Len()
    if nlit == 0 {
        if out.Len() < 1 {
            return -1
        }
        out[0] = 0
        return 1
    }
    if ZAllSame(lit_buf) {
        rle_hdr := if nlit < 32 { 1 } else if nlit < 4096 { 2 } else { 3 }
        if rle_hdr + 1 > out.Len() {
            return -1
        }
        p := ZWriteRawRleLitHeader(out, 0, 1, nlit)
        out[p] = lit_buf[0]
        return p + 1
    }
    raw_hdr := if nlit < 32 { 1 } else if nlit < 4096 { 2 } else { 3 }
    raw_total := raw_hdr + nlit
    if nlit >= ZEncHuffMinLits {
        var freq: [256]int = [0; 256]
        (distinct, max_sym) := kernel.ZstdCountBytes(lit_buf, mut freq[..])
        if distinct >= 2 && max_sym <= ZEncMaxDirectWeightSym {
            var lens: [256]u8 = [0; 256]
            Lengths(&freq, mut lens, ZEncMaxHuffBits)
            var max_bits := 0
            for s in 0..max_sym + 1 {
                if int(lens[s]) > max_bits {
                    max_bits = int(lens[s])
                }
            }
            var w: [256]u8 = [0; 256]
            var rank: [13]int = [0; 13]
            for s in 0..max_sym + 1 {
                ls := int(lens[s])
                if ls > 0 {
                    ws := max_bits + 1 - ls
                    w[s] = Trunc[u8](ws)
                    rank[ws] += 1
                }
            }
            // Build canonical codes matching ZHuff's table layout.
            var next := 0
            for k in 0..max_bits {
                cur := next
                next += rank[k + 1] << k
                rank[k + 1] = cur
            }
            var codes: [256]u16 = [0; 256]
            var clens: [256]u8 = [0; 256]
            for s in 0..max_sym + 1 {
                ws := int(w[s])
                if ws > 0 {
                    codes[s] = Trunc[u16](rank[ws] >> (ws - 1))
                    clens[s] = Trunc[u8](max_bits + 1 - ws)
                    rank[ws] += 1 << (ws - 1)
                }
            }
            // Write direct 4-bit weights and Huffman stream(s) directly into
            // out[hdr_len..] to avoid copying up to 128 KiB from scratch.
            count := max_sym
            nbytes := (count + 1) / 2
            tree_len := 1 + nbytes
            four_stream := nlit >= ZEncFourStreamMinLits
            hdr_len := if !four_stream { 3 } else if nlit < 16384 { 4 } else { 5 }
            max_out := if raw_total - 1 < out.Len() { raw_total - 1 } else { out.Len() }
            if hdr_len + tree_len < max_out {
                out[hdr_len] = Trunc[u8](127 + count)
                for j in 0..nbytes {
                    hi := w[2 * j]
                    lo: u8 = if 2 * j + 1 < count { w[2 * j + 1] } else { 0 }
                    out[hdr_len + 1 + j] = (hi << 4) | lo
                }
                var comp_size := -1
                if !four_stream {
                    s0 := ZEncodeHuffStream(lit_buf, &codes, &clens, mut out[hdr_len + tree_len..max_out])
                    if s0 > 0 {
                        comp_size = tree_len + s0
                    }
                } else {
                    seg := (nlit + 3) / 4
                    jbase := hdr_len + tree_len
                    base := jbase + 6
                    if base < max_out {
                        l1 := ZEncodeHuffStream(lit_buf[0..seg], &codes, &clens, mut out[base..max_out])
                        if l1 > 0 && l1 <= 65535 {
                            l2 := ZEncodeHuffStream(lit_buf[seg..2 * seg], &codes, &clens, mut out[base + l1..max_out])
                            if l2 > 0 && l2 <= 65535 {
                                l3 := ZEncodeHuffStream(lit_buf[2 * seg..3 * seg], &codes, &clens, mut out[base + l1 + l2..max_out])
                                if l3 > 0 && l3 <= 65535 {
                                    l4 := ZEncodeHuffStream(lit_buf[3 * seg..nlit], &codes, &clens, mut out[base + l1 + l2 + l3..max_out])
                                    if l4 > 0 {
                                        out[jbase] = Trunc[u8](l1)
                                        out[jbase + 1] = Trunc[u8](l1 >> 8)
                                        out[jbase + 2] = Trunc[u8](l2)
                                        out[jbase + 3] = Trunc[u8](l2 >> 8)
                                        out[jbase + 4] = Trunc[u8](l3)
                                        out[jbase + 5] = Trunc[u8](l3 >> 8)
                                        comp_size = tree_len + 6 + l1 + l2 + l3 + l4
                                    }
                                }
                            }
                        }
                    }
                }
                if comp_size > 0 && hdr_len + comp_size < raw_total && hdr_len + comp_size <= out.Len() {
                    if !four_stream {
                        out[0] = Trunc[u8](2 | ((nlit & 15) << 4))
                        out[1] = Trunc[u8](((nlit >> 4) & 63) | ((comp_size & 3) << 6))
                        out[2] = Trunc[u8]((comp_size >> 2) & 0xFF)
                    } else if hdr_len == 4 {
                        out[0] = Trunc[u8](2 | (2 << 2) | ((nlit & 15) << 4))
                        out[1] = Trunc[u8]((nlit >> 4) & 0xFF)
                        out[2] = Trunc[u8](((nlit >> 12) & 3) | ((comp_size & 63) << 2))
                        out[3] = Trunc[u8]((comp_size >> 6) & 0xFF)
                    } else {
                        out[0] = Trunc[u8](2 | (3 << 2) | ((nlit & 15) << 4))
                        out[1] = Trunc[u8]((nlit >> 4) & 0xFF)
                        out[2] = Trunc[u8](((nlit >> 12) & 63) | ((comp_size & 3) << 6))
                        out[3] = Trunc[u8]((comp_size >> 2) & 0xFF)
                        out[4] = Trunc[u8]((comp_size >> 10) & 0xFF)
                    }
                    return hdr_len + comp_size
                }
            }
        }
    }
    if raw_total > out.Len() {
        return -1
    }
    p := ZWriteRawRleLitHeader(out, 0, 0, nlit)
    (mut out[p..p + nlit]).CopyFrom(lit_buf)
    return p + nlit
}

// ZLlCode maps literal length ll to its RFC 8878 symbol, extra value and bit count.
ZLlCode(ll: int): (sym: int, extra: u64, nbits: u64) {
    if ll < 16 {
        return (sym: ll, extra: 0, nbits: 0)
    }
    u := Trunc[u64](ll)
    var i := 19
    for i > 0 && u < ZLlBase[i] {
        i -= 1
    }
    return (sym: 16 + i, extra: u - ZLlBase[i], nbits: ZLlBits[i])
}

// ZMlCode maps match length ml (>= 3) to its RFC 8878 symbol, extra value and bit count.
ZMlCode(ml: int): (sym: int, extra: u64, nbits: u64) {
    if ml < 35 {
        return (sym: ml - 3, extra: 0, nbits: 0)
    }
    u := Trunc[u64](ml)
    var i := 20
    for i > 0 && u < ZMlBase[i] {
        i -= 1
    }
    return (sym: 32 + i, extra: u - ZMlBase[i], nbits: ZMlBits[i])
}

// ZWriteBlockHeader writes a 3-byte RFC 8878 block header at out[at..at + 3].
ZWriteBlockHeader(out: mut []u8, at: int, last: bool, btype: int, bsize: int) {
    h := (if last { 1 } else { 0 }) | (btype << 1) | (bsize << 3)
    out[at] = Trunc[u8](h & 0xFF)
    out[at + 1] = Trunc[u8]((h >> 8) & 0xFF)
    out[at + 2] = Trunc[u8]((h >> 16) & 0xFF)
}

// ZEmitBlockBase compresses src[start..end] into out[at..] with table base
// tbase and returns the new offset. Falls back to RLE_Block or Raw_Block so
// compressed output never exceeds raw size.
ZEmitBlockBase(src: []u8, start: int, end: int, hist_floor: int, level: int, last: bool, tbase: int, rep: mut ZRep, head: mut []u32, chain: mut []u32, lit_buf: mut []u8, scratch: mut []u8, seqs: mut []ZSeq, out: mut []u8, at: int): int {
    blen := end - start
    if blen == 0 {
        ZWriteBlockHeader(out, at, last, ZBlkRaw, 0)
        return at + 3
    }
    if ZAllSame(src[start..end]) {
        ZWriteBlockHeader(out, at, last, ZBlkRle, blen)
        out[at + 3] = src[start]
        return at + 4
    }
    if level <= 0 || blen < 16 {
        ZWriteBlockHeader(out, at, last, ZBlkRaw, blen)
        (mut out[at + 3..at + 3 + blen]).CopyFrom(src[start..end])
        return at + 3 + blen
    }
    saved_rep := *rep
    sc := if level <= ZDfMaxLevel {
        ZDfScanBase(src, start, end, hist_floor, ZDfStrength + level, tbase, rep, head, chain, lit_buf, seqs)
    } else {
        ZScanBlock(src, start, end, hist_floor, level, rep, head, chain, lit_buf, seqs)
    }
    // Emit literals and sequences into out[at + 3..at + 3 + blen].
    body := mut out[at + 3..at + 3 + blen]
    lit_bytes := ZWriteLiterals(lit_buf[0..sc.nlit], body, scratch)
    if lit_bytes > 0 && lit_bytes < blen {
        seq_bytes := ZWriteSequences(seqs[0..sc.nseq], mut body[lit_bytes..blen], scratch)
        if seq_bytes > 0 && lit_bytes + seq_bytes < blen {
            ZWriteBlockHeader(out, at, last, ZBlkComp, lit_bytes + seq_bytes)
            return at + 3 + lit_bytes + seq_bytes
        }
    }
    // Compressed block was not smaller: restore repeat offsets and emit Raw_Block.
    *rep = saved_rep
    ZWriteBlockHeader(out, at, last, ZBlkRaw, blen)
    (mut out[at + 3..at + 3 + blen]).CopyFrom(src[start..end])
    return at + 3 + blen
}

ZEmitBlock(src: []u8, start: int, end: int, hist_floor: int, level: int, last: bool, rep: mut ZRep, head: mut []u32, chain: mut []u32, lit_buf: mut []u8, scratch: mut []u8, seqs: mut []ZSeq, out: mut []u8, at: int): int {
    return ZEmitBlockBase(src, start, end, hist_floor, level, last, 1, rep, head, chain, lit_buf, scratch, seqs, out, at)
}

// ZWriteOneShotHeader writes the Zstandard magic and frame header for a known
// input length n, returning the next byte offset.
ZWriteOneShotHeader(out: mut []u8, n: int): int {
    PutLe32(out, 0, ZEncMagic)
    if n <= ZBlockMax {
        if n < 256 {
            out[4] = ZFhdSingleSeg | ZFhdChecksum
            out[5] = Trunc[u8](n)
            return 6
        }
        if n <= 65791 {
            v := n - 256
            out[4] = ZFhdSingleSeg | ZFhdChecksum | ZFhdFcs2
            out[5] = Trunc[u8](v & 0xFF)
            out[6] = Trunc[u8]((v >> 8) & 0xFF)
            return 7
        }
        out[4] = ZFhdSingleSeg | ZFhdChecksum | ZFhdFcs4
        PutLe32(out, 5, Trunc[u32](n))
        return 9
    }
    un := Trunc[u64](n)
    if un <= 0xFFFFFFFF {
        out[4] = ZFhdChecksum | ZFhdFcs4
        out[5] = ZEncWinDesc
        PutLe32(out, 6, Trunc[u32](un))
        return 10
    }
    out[4] = ZFhdChecksum | ZFhdFcs8
    out[5] = ZEncWinDesc
    PutLe64(out, 6, un)
    return 14
}

/// Compresses data into one RFC 8878 Zstandard frame with an XXH64 content
/// checksum at the specified level: <= 0 emits raw/RLE blocks only; 1 to 3
/// find matches with two hash tables (lower levels skip sooner through
/// input without matches); 4 and above search hash chains with lazy
/// matching, smaller and several times slower. No block expands past its
/// raw form.
///
/// Fails only with OutOfMemory. O(n); allocates the output bound in a, and
/// match tables and buffers that grow with data (to about 1.1 MiB, or 1.4
/// MiB from level 4) in a sub-arena freed before returning.
export ZstdCompressLevel(a: &Arena, data: []u8, level: int): OutOfMemory![]u8 from a {
    n := data.Len()
    out := try a.BytesUninit(ZstdBound(n))
    var at := ZWriteOneShotHeader(out, n)
    var s := try a.Sub()
    defer s.Free()
    // Tables and buffers scale with the input, up to one block.
    span := if level <= 0 { 1 } else if n < ZBlockMax { n + 1 } else { ZBlockMax }
    dfast := level > 0 && level <= ZDfMaxLevel
    tabs := if dfast { 1 << ZDfLog(span) } else { 1 }
    head := try s.Slice[u32](if dfast { tabs } else if level <= 0 { 1 } else { ZEncHashSize })
    chain := try s.Slice[u32](if dfast { tabs } else if level <= 0 { 1 } else { ZEncWin })
    lit_buf := try s.BytesUninit(span)
    scratch := try s.BytesUninit(span + ZEncScratchPad)
    // A sequence covers at least its match: 4 bytes from the double-hash
    // finder, 3 from the hash chains.
    seqs := try s.Slice[ZSeq](span / (if dfast { ZDfMinMatch } else { ZMlBias }) + 1)
    var rep := ZRepInit()
    if n == 0 {
        at = ZEmitBlock(data, 0, 0, 0, level, true, mut rep, head, chain, lit_buf, scratch, seqs, out, at)
    } else {
        var pos := 0
        for pos < n {
            end := if n - pos > ZBlockMax { pos + ZBlockMax } else { n }
            last := end == n
            at = ZEmitBlock(data, pos, end, 0, level, last, mut rep, head, chain, lit_buf, scratch, seqs, out, at)
            pos = end
        }
    }
    var xx := ZxNew()
    ZxUpdate(mut xx, data)
    PutLe32(out, at, Trunc[u32](ZxDigest(&xx)))
    return out[0..at + 4]
}

struct ZScratchState {
    level: int
    base: int
}

/// Reusable scratch buffers for repeated RFC 8878 Zstandard compression at
/// a fixed level. Keeps match tables and temporary buffers in its arena and
/// advances a base offset between frames so double-hash levels (1 to 3) avoid
/// zero-filling hash tables on every call.
export mut view struct ZstdScratch {
    st: mut []ZScratchState
    head: mut []u32
    chain: mut []u32
    lit_buf: mut []u8
    scratch: mut []u8
    seqs: mut []ZSeq
}

/// Allocates reusable Zstandard compression buffers in a for level.
/// Fails only with OutOfMemory.
export ZstdScratch.New(a: &Arena, level: int): OutOfMemory!ZstdScratch from a {
    st := try a.Slice[ZScratchState](1)
    st[0] = ZScratchState(level: level, base: 1)
    span := if level <= 0 { 1 } else { ZBlockMax }
    dfast := level > 0 && level <= ZDfMaxLevel
    tabs := if dfast { 1 << ZDfLog(span) } else { 1 }
    head := try a.Slice[u32](if dfast { tabs } else if level <= 0 { 1 } else { ZEncHashSize })
    chain := try a.Slice[u32](if dfast { tabs } else if level <= 0 { 1 } else { ZEncWin })
    lit_buf := try a.BytesUninit(span)
    scratch := try a.BytesUninit(span + ZEncScratchPad)
    seqs := try a.Slice[ZSeq](span / (if dfast { ZDfMinMatch } else { ZMlBias }) + 1)
    return ZstdScratch(st: st, head: head, chain: chain, lit_buf: lit_buf, scratch: scratch, seqs: seqs)
}

/// Compresses data into out_arena using self's persistent match tables and
/// scratch buffers. Fails only with OutOfMemory.
export ZstdScratch.Compress(mut self, out_arena: &Arena, data: []u8): OutOfMemory![]u8 from out_arena {
    level := self.st[0].level
    n := data.Len()
    if level > 0 && level <= ZDfMaxLevel && n > ZDfRebaseLimit - 1 {
        return try ZstdCompressLevel(out_arena, data, level)
    }
    out := try out_arena.BytesUninit(ZstdBound(n))
    var at := ZWriteOneShotHeader(out, n)
    var base := 1
    if level > 0 {
        if level <= ZDfMaxLevel {
            base = self.st[0].base
            if base + n > ZDfRebaseLimit {
                (mut self.head[..]).Fill(0)
                (mut self.chain[..]).Fill(0)
                base = 1
                self.st[0].base = 1
            }
        } else {
            (mut self.head[..]).Fill(0)
            (mut self.chain[..]).Fill(0)
        }
    }
    var rep := ZRepInit()
    if n == 0 {
        at = ZEmitBlockBase(data, 0, 0, 0, level, true, base, mut rep, mut self.head[..], mut self.chain[..],
            mut self.lit_buf[..], mut self.scratch[..], mut self.seqs[..], out, at)
    } else {
        var pos := 0
        for pos < n {
            end := if n - pos > ZBlockMax { pos + ZBlockMax } else { n }
            last := end == n
            at = ZEmitBlockBase(data, pos, end, 0, level, last, base, mut rep, mut self.head[..], mut self.chain[..],
                mut self.lit_buf[..], mut self.scratch[..], mut self.seqs[..], out, at)
            pos = end
        }
        if level > 0 && level <= ZDfMaxLevel {
            self.st[0].base = base + n + 1
        }
    }
    var xx := ZxNew()
    ZxUpdate(mut xx, data)
    PutLe32(out, at, Trunc[u32](ZxDigest(&xx)))
    return out[0..at + 4]
}

/// Compresses data into one RFC 8878 Zstandard frame with an XXH64 content
/// checksum at default level 3. No block expands past its raw form.
///
/// Fails only with OutOfMemory. O(n); allocates as ZstdCompressLevel does.
export ZstdCompress(a: &Arena, data: []u8): OutOfMemory![]u8 from a {
    return try ZstdCompressLevel(a, data, 3)
}
