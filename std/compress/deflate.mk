// Why: compressing a whole buffer in memory needs no window that slides,
// which makes a faster and simpler encoder than the streaming one.
//
// What: compress.Deflate and compress.Gzip, with the matcher (Scan), the
// block writer (FlushBlock, WriteStored, WriteSyms, WriteHeader) and
// DeflateBound.
//
// How: one level, the matcher of Go 1.27's compress/flate level 6
// (klauspost's fastEncL6, the encoder Go's DefaultCompression runs): no hash
// chains, but a table of 4-byte hashes holding the last position and a table
// of 7-byte hashes holding the last two, a repeat-distance check, a look one
// position ahead, a look for a longer match ending where this one ends,
// backward extension, and literal runs scanned with a growing stride. The
// tables hold absolute positions as u32 offsets from a base (Rebase). Every
// block of BlockSyms symbols is sent as the smallest of stored, fixed and
// dynamic, counted in exact bits, so the output is never larger than the
// stored form (DeflateBound).

import std.hash
import std.simd.kernel

const WSize = 32768
const TSize = 32768
const Margin = 11
const SkipLog = 7
const MaxLong = 1048576
const BlockSyms = 16384

// The tables hold positions as u32, pos - base + WSize, so an empty entry
// (0) decodes to a position a window or more before any real one and is
// refused by the distance check without a test of its own. When nextS -
// base reaches RebaseAt, every entry drops by RebaseStep (entries older
// than that become empty: they are far past the window), and base rises
// by it, so any input length works with 4-byte entries. A step of the
// scanner moves at most MaxLong + 258 past the last check, so entries
// stay below 2^32.
const RebaseAt = 2147483648
const RebaseStep = 1073741824

// Enc is the bit writer (acc holds cnt bits not yet stored, q the next
// output byte) and the current block: its symbol frequencies, its symbol
// count and its first input byte.
struct Enc {
    acc: u64
    cnt: u64
    q: int
    litf: [286]int
    distf: [30]int
    nsym: int
    bstart: int
}

// DeflateBound is the most Deflate writes for n bytes: every block is at
// most its stored form, 42 bits of header per 65,535 bytes or part, and
// a block holds at least 16,383 input bytes unless it is the last, so the
// headers fit in n / 2048 + 32 bytes; 32 more cover the bit writer's
// 4-byte stores past the end.
DeflateBound(n: int): int {
    return n + (n >> 11) + 64
}

// Bits appends the low k bits of v (k at most 32).
Bits(e: mut Enc, out: mut []u8, v: u64, k: u64) {
    e.acc = e.acc | (v << e.cnt)
    e.cnt += k
    if e.cnt >= 32 {
        PutLe32(out, e.q, Trunc[u32](e.acc))
        e.q += 4
        e.acc = e.acc >> 32
        e.cnt -= 32
    }
}

// ByteAlign pads the bit writer to a byte boundary and stores every held
// byte, so e.q is where the next byte goes.
ByteAlign(e: mut Enc, out: mut []u8) {
    e.cnt = (e.cnt + 7) & 0xF8
    for e.cnt > 0 {
        out[e.q] = Trunc[u8](e.acc)
        e.q += 1
        e.acc = e.acc >> 8
        e.cnt -= 8
    }
    e.acc = 0
}

// PutLe32 stores x little-endian at out[i..i + 4].
PutLe32(out: mut []u8, i: int, x: u32) {
    w := mut out[i..i + 4]
    w[0] = Trunc[u8](x)
    w[1] = Trunc[u8](x >> 8)
    w[2] = Trunc[u8](x >> 16)
    w[3] = Trunc[u8](x >> 24)
}

// Lits adds the literals data[from..to], sending the block when it fills.
Lits(e: mut Enc, out: mut []u8, data: []u8, syms: mut []u32, from: int, to: int) {
    var p := from
    for p < to {
        room := BlockSyms - e.nsym
        rem := to - p
        chunk := if rem < room { rem } else { room }
        end := p + chunk
        var nsym := e.nsym
        for p < end {
            c := data[p]
            e.litf[int(c)] += 1
            syms[nsym] = u32(c)
            nsym += 1
            p += 1
        }
        e.nsym = nsym
        if nsym == BlockSyms {
            FlushBlock(e, out, data, syms[..], p, false)
        }
    }
}

// Scan is the matcher (Go's fastEncL6.encode, over data[start..], which is
// at least 13 bytes, with data[0..start] as history): it delegates the hot
// matching loop to kernel.DeflateScanBlock over st and interleaved lt (cur |
// prev << 32), flushing each filled symbol block through FlushBlock.
Scan(e: mut Enc, out: mut []u8, data: []u8, start: int, tbase: mut int, st: mut []u32, lt: mut []u64, syms: mut []u32): int {
    var s := start
    var emit := start
    var repeat := 1
    var base := *tbase
    for {
        res := kernel.DeflateScanBlock(data, s, emit, repeat, base, st, lt, syms, e.nsym, mut e.litf, mut e.distf)
        s = res.s
        emit = res.emit
        repeat = res.repeat
        base = res.base
        e.nsym = res.nsym
        if res.done {
            break
        }
        FlushBlock(e, out, data, syms[..], emit, false)
    }
    *tbase = base
    return emit
}

// Compress writes data as a complete deflate stream into out from q0 and
// returns the offset after it. st and lt are TSize zeros; syms holds
// BlockSyms symbols.
Compress(data: []u8, out: mut []u8, q0: int, st: mut []u32, lt: mut []u64, syms: mut []u32): int {
    n := data.Len()
    var e := Enc(acc: 0, cnt: 0, q: q0, litf: [0; 286], distf: [0; 30], nsym: 0, bstart: 0)
    var base := 0
    r := if n >= 13 { Scan(mut e, out, data, 0, mut base, st, lt, syms) } else { 0 }
    Lits(mut e, out, data, syms, r, n)
    FlushBlock(mut e, out, data, syms[..], n, true)
    ByteAlign(mut e, out)
    return e.q
}

// FlushBlock sends the block of e's symbols, which covers data[e.bstart
// ..end], as the smallest of its three forms, and starts the next block.
FlushBlock(e: mut Enc, out: mut []u8, data: []u8, syms: []u32, end: int, final: bool) {
    e.litf[256] = 1
    var llen: [286]u8 = [0; 286]
    var dlen: [30]u8 = [0; 30]
    Lengths(&e.litf, mut llen, 15)
    Lengths(&e.distf, mut dlen, 15)
    flens := &FixedLens
    lextra := &LenExtra
    dextra := &DistExtra
    var xbits := 0
    var dyn := 0
    var fixed := 0
    for s in 0..286 {
        f := e.litf[s]
        dyn += f * int(llen[s])
        fixed += f * int(flens[s])
    }
    for i in 0..29 {
        xbits += e.litf[257 + i] * int(lextra[i])
    }
    for i in 0..30 {
        f := e.distf[i]
        xbits += f * int(dextra[i])
        dyn += f * int(dlen[i])
        fixed += f * 5
    }
    var h := HeaderPlan(llen: llen, dlen: dlen, nlit: 0, ndist: 0, rsym: [0; 316], rext: [0; 316], nr: 0,
        plen: [0; 19], pcode: [0; 19], ncl: 0, bits: 0)
    Plan(mut h)
    dyn += 3 + h.bits + xbits
    fixed += 3 + xbits
    raw := end - e.bstart
    stored := 42 * (raw / 65535 + 1) + 8 * raw
    fin: u64 = if final { 1 } else { 0 }
    if stored <= dyn && stored <= fixed {
        WriteStored(e, out, data[e.bstart..end], final)
    } else if fixed <= dyn {
        Bits(e, out, fin | (1 << 1), 3)
        fc := &FixedCodes
        fdc := &FixedDistCodes
        fdl := &FixedDistLens
        WriteSyms(e, out, syms[0..e.nsym], fc, flens, fdc, fdl)
    } else {
        Bits(e, out, fin | (2 << 1), 3)
        WriteHeader(e, out, &h)
        var lc: [286]u16 = [0; 286]
        var dc: [30]u16 = [0; 30]
        Codes(&llen, mut lc)
        Codes(&dlen, mut dc)
        WriteSyms(e, out, syms[0..e.nsym], &lc, &llen, &dc, &dlen)
    }
    (mut e.litf[..]).Fill(0)
    (mut e.distf[..]).Fill(0)
    e.nsym = 0
    e.bstart = end
}

// WriteStored sends b as stored blocks of at most 65,535 bytes (one, empty,
// when b is), the last one final when final is set.
WriteStored(e: mut Enc, out: mut []u8, b: []u8, final: bool) {
    n := b.Len()
    var p := 0
    for {
        k := if n - p > 65535 { 65535 } else { n - p }
        head: u64 = if final && p + k == n { 1 } else { 0 }
        Bits(e, out, head, 3)
        ByteAlign(e, out)
        q := e.q
        out[q] = Trunc[u8](k)
        out[q + 1] = Trunc[u8](k >> 8)
        out[q + 2] = Trunc[u8](k) ^ 0xFF
        out[q + 3] = Trunc[u8](k >> 8) ^ 0xFF
        (mut out[q + 4..q + 4 + k]).CopyFrom(b[p..p + k])
        e.q = q + 4 + k
        p += k
        if p == n {
            return
        }
    }
}

// WriteSyms sends the symbols with the given codes, then end of block.
WriteSyms(e: mut Enc, out: mut []u8, syms: []u32, lc: []u16, ll: []u8, dc: []u16, dl: []u8) {
    r := kernel.DeflateWriteSyms(out, e.acc, e.cnt, e.q, syms, lc, ll, dc, dl)
    e.acc = r.acc
    e.cnt = r.cnt
    e.q = r.q
}

// HeaderPlan is a dynamic block's header (section 3.2.7): the counts, the
// code lengths run-length coded into code-length symbols rsym with extra
// values rext, the code-length code, and the header's size in bits.
struct HeaderPlan {
    llen: [286]u8
    dlen: [30]u8
    nlit: int
    ndist: int
    rsym: [316]u8
    rext: [316]u8
    nr: int
    plen: [19]u8
    pcode: [19]u16
    ncl: int
    bits: int
}

// Plan fills h from h.llen and h.dlen: zlib's scan_tree and send_tree
// run-length coding (16 repeats the previous length 3 to 6 times, 17 and
// 18 give 3 to 10 and 11 to 138 zeros), over the litlen and distance
// lengths as one sequence, which section 3.2.7 allows.
Plan(h: mut HeaderPlan) {
    var nlit := 286
    for nlit > 257 && h.llen[nlit - 1] == 0 {
        nlit -= 1
    }
    var ndist := 30
    for ndist > 1 && h.dlen[ndist - 1] == 0 {
        ndist -= 1
    }
    h.nlit = nlit
    h.ndist = ndist
    total := nlit + ndist
    var seq: [316]u8 = [0; 316]
    (mut seq[0..nlit]).CopyFrom(h.llen[0..nlit])
    (mut seq[nlit..total]).CopyFrom(h.dlen[0..ndist])
    var nr := 0
    var i := 0
    for i < total {
        v := seq[i]
        var r := 1
        for i + r < total && seq[i + r] == v {
            r += 1
        }
        i += r
        if v == 0 {
            for r >= 11 {
                k := if r > 138 { 138 } else { r }
                h.rsym[nr] = 18
                h.rext[nr] = Trunc[u8](k - 11)
                nr += 1
                r -= k
            }
            if r >= 3 {
                h.rsym[nr] = 17
                h.rext[nr] = Trunc[u8](r - 3)
                nr += 1
                r = 0
            }
        } else {
            h.rsym[nr] = v
            h.rext[nr] = 0
            nr += 1
            r -= 1
            for r >= 3 {
                k := if r > 6 { 6 } else { r }
                h.rsym[nr] = 16
                h.rext[nr] = Trunc[u8](k - 3)
                nr += 1
                r -= k
            }
        }
        for r > 0 {
            h.rsym[nr] = v
            h.rext[nr] = 0
            nr += 1
            r -= 1
        }
    }
    h.nr = nr
    var pf: [19]int = [0; 19]
    for j in 0..nr {
        pf[int(h.rsym[j])] += 1
    }
    Lengths(&pf, mut h.plen, 7)
    Codes(&h.plen, mut h.pcode)
    po := &PreOrder
    var ncl := 19
    for ncl > 4 && h.plen[po[ncl - 1]] == 0 {
        ncl -= 1
    }
    h.ncl = ncl
    var bits := 14 + 3 * ncl
    for j in 0..nr {
        sym := int(h.rsym[j])
        bits += int(h.plen[sym]) + int(RepeatExtra(sym))
    }
    h.bits = bits
}

// RepeatExtra is the number of extra bits after code-length symbol sym
// (RFC 1951 3.2.7): 2 after 16, 3 after 17, 7 after 18, none after a length.
RepeatExtra(sym: int): u8 {
    return match sym {
        16 { 2 }
        17 { 3 }
        18 { 7 }
        _ { 0 }
    }
}

// WriteHeader sends the header h describes (after the 3 block-type bits).
WriteHeader(e: mut Enc, out: mut []u8, h: &HeaderPlan) {
    po := &PreOrder
    Bits(e, out, Cast[u64](h.nlit - 257), 5)
    Bits(e, out, Cast[u64](h.ndist - 1), 5)
    Bits(e, out, Cast[u64](h.ncl - 4), 4)
    for i in 0..h.ncl {
        Bits(e, out, u64(h.plen[po[i]]), 3)
    }
    for j in 0..h.nr {
        sym := int(h.rsym[j])
        Bits(e, out, u64(h.pcode[sym]), u64(h.plen[sym]))
        if sym >= 16 {
            Bits(e, out, u64(h.rext[j]), u64(RepeatExtra(sym)))
        }
    }
}

// DeflateInto compresses data into out from q, with its scratch (the
// tables and symbols: 448 KiB) from a sub-arena of a that it frees
// before it returns, so a keeps only the output.
DeflateInto(a: &Arena, data: []u8, out: mut []u8, q: int): OutOfMemory!int {
    var s := try a.Sub()
    defer s.Free()
    st := try s.Slice[u32](TSize)
    lt := try s.Slice[u64](TSize)
    syms := try s.Slice[u32](BlockSyms)
    return Compress(data, out, q, st, lt, syms)
}

/// Compresses data as one raw DEFLATE stream (RFC 1951). There is one
/// compression level. No block is larger than its stored form, so the
/// output is at most n + n / 2048 + 64 bytes for n bytes of input.
///
/// Fails only with OutOfMemory. O(n); allocates that bound in a for the
/// output, and 448 KiB of scratch in a sub-arena of a, freed before it
/// returns.
export Deflate(a: &Arena, data: []u8): OutOfMemory![]u8 from a {
    out := try a.Slice[u8](DeflateBound(data.Len()))
    q := try DeflateInto(a, data, out, 0)
    return out[0..q]
}

/// Compresses data as one gzip member (RFC 1952): a 10-byte header with
/// mtime 0, XFL 0 and OS 255 (unknown), Deflate's stream, then the CRC-32
/// and the length mod 2^32.
///
/// Fails only with OutOfMemory. O(n); allocates as Deflate does, plus 18
/// bytes.
export Gzip(a: &Arena, data: []u8): OutOfMemory![]u8 from a {
    out := try a.Slice[u8](DeflateBound(data.Len()) + 18)
    out[0] = 0x1F
    out[1] = 0x8B
    out[2] = 8
    out[9] = 0xFF
    q := try DeflateInto(a, data, out, 10)
    PutLe32(out, q, hash.Crc32(data))
    PutLe32(out, q + 4, Trunc[u32](data.Len()))
    return out[0..q + 8]
}
