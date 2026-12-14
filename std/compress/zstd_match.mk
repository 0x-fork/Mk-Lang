// Why: the default Zstandard level must keep pace with Gzip on JSON and HTML
// bodies; a hash-chain search at every byte spends most of the encoder's
// time on positions that never start a match.
//
// What: ZDfScan, the double-hash LZ77 match finder behind levels 1 to 3 of
// ZstdCompressLevel and ZstdEncoder, and ZDfLog, its table sizing.
//
// How: the reference encoder's "double fast" strategy. Each probed position
// looks up an 8-byte hash (long) and a 5-byte hash (short) table, first
// checks repeat offset 1 one byte ahead, extends matches backwards over
// pending literals, and skips ahead faster the longer no match turns up.
// After each match it indexes a few covered positions and takes immediate
// repeat-offset 2 matches. Tables hold position + 1 (0 is empty) and every
// candidate must lie before the probed position, within the window and at
// or above the history floor, so a stale entry costs only a comparison.
// All offsets go through ZEncodeOff.

import std.simd.kernel

// Hash multipliers for 8-byte and 5-byte keys (the reference encoder's
// prime8bytes and prime5bytes).
const ZDfPrimeLong: u64 = 0xCF1BBCDCB7A56463
const ZDfPrimeShort: u64 = 889523592379
const ZDfShortKeyBits: u64 = 40 // 5-byte keys
const ZDfWordBytes: int = 8     // bytes read per hash probe
const ZDfFastCopyMax: int = 32  // short literal runs copied word-by-word
const ZDfWordBits: u64 = 64
const ZDfByteBits: u64 = 8
const ZDfMinMatch: int = 4     // every match found covers at least 4 bytes
const ZDfMinTableLog: int = 10 // 1 Ki slots per table at least
const ZDfMaxTableLog: int = 15 // 32 Ki slots at most (256 KiB total for both tables)
const ZDfMaxLevel: int = 3     // levels 1 to 3 use this finder
const ZDfStrength: int = 5     // level + 5: the log2 literals per extra skipped byte
const ZDfRebaseLimit: int = 0x7FFF_0000

// ZDfLog is the log2 table size the double-hash finder uses for n input
// bytes: about one slot per byte, at least 1 Ki and at most 32 Ki slots.
ZDfLog(n: int): int {
    var lg := ZDfMinTableLog
    for lg < ZDfMaxTableLog && (1 << lg) < n {
        lg += 1
    }
    return lg
}

// ZDfScanBase runs ZDfScan with an explicit base offset added to table slots.
ZDfScanBase(src: []u8, start: int, end: int, hist_floor: int, strength: int, base: int, rep: mut ZRep, long: mut []u32, short: mut []u32, lit_buf: mut []u8, seqs: mut []ZSeq): (nlit: int, nseq: int) {
    return kernel.ZstdDfScan(src, start, end, hist_floor, strength, base, rep, long, short, lit_buf, seqs)
}

// ZDfScan finds LZ77 sequences in src[start..end] with matches reaching back
// at most ZEncWin bytes and never below hist_floor, writing literals into
// lit_buf and sequences into seqs. long and short are power-of-two tables
// that persist across blocks of one frame. A position's skip distance
// grows by one for every 1 << strength literals since the last match.
ZDfScan(src: []u8, start: int, end: int, hist_floor: int, strength: int, rep: mut ZRep, long: mut []u32, short: mut []u32, lit_buf: mut []u8, seqs: mut []ZSeq): (nlit: int, nseq: int) {
    return kernel.ZstdDfScan(src, start, end, hist_floor, strength, 1, rep, long, short, lit_buf, seqs)
}
