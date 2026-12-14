// Why: Mk has no C runtime, so the process needs its own general-purpose
// allocator, fast for the small blocks most programs churn through and
// safe to call from any thread.
//
// What: the process heap behind ProcessHeap: HeapAlloc, HeapResize,
// HeapUsable and HeapFree, the size classes, and per-carrier magazines;
// HeapHeld and HeapBlockFor, the bytes a block takes and will take.
//
// How: magazines cache small blocks by carrier and size class. Each
// page tracks an owner hint and a lock-free xthread_free list. Remote
// frees and magazine spills push onto that list without the heap lock;
// refills and sweeps drain it and return empty pages to their segments.
// Out of memory returns null.

import std.raw
import std.sys

const SegBytes: int = 4 << 20
const PageBytes: int = 65536
const SmallMax: int = 8192
const LargeMax: int = 1 << 20
const SegMagic: u64 = 0x314B_4D47_4553_4B4D
const KindSmall: u32 = 1
const KindHuge: u32 = 2
const SpanHead: u16 = 0xFFFF
const SpanTail: u16 = 0xFFFE
// HeaderCommit is the committed part of a segment's header page.
const HeaderCommit: int = 8192
// MaxAlign is the largest alignment HeapAlloc serves (1 GiB, std.mem's
// largest too); a larger one, and one that is not a power of two, is a null
// block.
const MaxAlign: int = 1 << 30
// The span queues: queue b in 1 to SpanMaxRun holds the small segments
// whose longest run of free pages is b (SpanMaxRun and over: SpanMaxRun, the
// pages of the largest span), 0 the full ones, and SpanAllFree the ones with
// every page free, searched last so they can go idle and be trimmed.
const SpanMaxRun: int = 16
const SpanAllFree: int = 17
const SpanQueues: int = 18

// 2-bit delayed-free state stored in the low bits of PageMeta.xthread_free.
const DelayUse: uint = 0
const DelayFreeing: uint = 1
const DelayNone: uint = 2
const DelayNever: uint = 3
const DelayMask: uint = 3

/// The 32 small size classes: 16 to 128 by 16,
/// then four per doubling.
export const Classes: [32]int = [16, 32, 48, 64, 80, 96, 112, 128, 160, 192, 224, 256, 320, 384, 448, 512, 640,
    768, 896, 1024, 1280, 1536, 1792, 2048, 2560, 3072, 3584, 4096, 5120, 6144, 7168, 8192]

// One 64 KiB page's metadata. class is 1 + the class index, SpanHead or
// SpanTail for a large span, 0 free. freed is the cache's purge epoch when
// the page last became free (FreePages; heap_purge.mk). Exactly 64 bytes
// so NewSegment and segment indexing stay compact.
struct PageMeta {
    class: u16
    span: u16
    block: u16
    capacity: u16
    used: u16
    bump: u16
    committed: u8
    in_list: u8
    index: u16
    free: *u8
    next: *PageMeta
    prev: *PageMeta
    owner: raw.Atomic[u32]
    freed: u32
    xthread_free: raw.Atomic[uint]
    xnext: *PageMeta
}

// At the base of every segment (small and large pages), and of every huge
// reservation, whose block starts at base + max(64 KiB, align).
struct SegHeader {
    magic: u64
    base: uint
    kind: u32
    // idle is 1 while the segment is counted in HeapState.empty: every
    // page free and some page committed (TrimHeap's candidates).
    idle: u32
    // A small segment's free pages; for a huge reservation, the bytes it
    // reserves past its first commit (HeapState.spare's share).
    free_pages: u64
    bytes: int
    cap: int
    // The segment list (HeapState.segs), the heap's first segment at its
    // head for good: prev makes TrimHeap's unlink of a released segment
    // O(1).
    next: *SegHeader
    prev: *SegHeader
    // The list of idle segments (HeapState.idle_head), while idle == 1:
    // O(1) to add, remove and trim.
    idle_prev: *SegHeader
    idle_next: *SegHeader
    // The span queue this segment is on (SpanQueueOf its free_pages) and
    // its links there.
    queue: u32
    queue_prev: *SegHeader
    queue_next: *SegHeader
    // Used in the heap's first segment only: the heads of the span queues,
    // and bit b of queue_mask set while queue b is not empty.
    queue_mask: u64
    queues: [18]*SegHeader
    pages: [64]PageMeta
}

/// The heap's shared cache, in the RtState page; mags is the per-carrier
/// magazine array (MagInit), null until then.
export struct HeapState {
    lock: raw.Atomic[u32]
    segs: *SegHeader
    lists: [32]*PageMeta
    mags: *Mag
    delayed: raw.Atomic[uint]
    // empty counts the small segments with every page free and some page
    // still committed (idle == 1); over mirrors empty > TrimKeepSegs for
    // TrimHeap's test without the lock, written under it on each crossing.
    empty: int
    over: raw.Atomic[u32]
    // The idle segments, newest at the head; TrimHeap trims from the tail,
    // the one empty longest. Under lock.
    idle_head: *SegHeader
    idle_tail: *SegHeader
    // spare is the address space huge blocks may still reserve past what
    // they commit (HugeAlloc takes, HeapFree gives back): HugeSpareBudget
    // from HeapInit, or 0 when the address space is limited
    // (sys.AddressLimited) and before HeapInit.
    spare: raw.Atomic[int]
    // The purge (heap_purge.mk): epoch counts its periods, under lock;
    // epoch_at is the sys.Now() at which the current one began, written
    // under lock and read without it to skip a pass before its time;
    // pending is 1 while some free page may still be committed (FreePages
    // sets it, a pass that leaves none clears it), read without the lock.
    epoch: u32
    epoch_at: raw.Atomic[i64]
    pending: raw.Atomic[u32]
}

// A carrier's magazine of one small class: a stack of free blocks that only
// code running on that carrier touches, so most small allocations and frees
// take no lock (magazines, Bonwick and Adams, USENIX 2001; the per-CPU
// caches of tcmalloc). A task cannot change carrier inside HeapAlloc or
// HeapFree (neither suspends), and the carrier index comes from the running
// task's slot header, which the scheduler sets before the switch in and
// clears after the switch out; scheduler code and foreign threads have no
// slot and use the shared cache / lock-free remote frees.
struct Mag {
    n: u32
    cap: u32
    items: [64]*u8
}

const MagCarriers: int = 256
const MagClasses: int = 32

const MagCaps: [32]u8 = [64, 64, 64, 64, 64, 64, 64, 64, 48, 48, 48, 48, 32, 32, 32, 32, 24, 24, 24, 24, 16, 14, 12, 10,
    8, 6, 4, 4, 3, 2, 2, 2]

/// MagInit maps the per-carrier magazines of every possible carrier (256
/// entries by 32 classes, committed zero; pages are touched only by the
/// carriers that run). False when the OS refuses: the heap then uses
/// the shared cache and lock-free remote frees alone.
/// O(1): one reservation; allocates nothing from the Heap.
export MagInit(): bool {
    bytes := MagCarriers * MagClasses * SizeOf[Mag]()
    p := sys.Reserve(bytes, 65536)
    if raw.IsNull(p) {
        return false
    }
    if !sys.Commit(p, bytes) {
        sys.Release(p, bytes)
        return false
    }
    unsafe "the RtState page, before any task exists" {
        (*HS()).mags = raw.PtrCast[u8, Mag](p)
    }
    return true
}

// CurrentCarrierOn returns the calling thread's carrier index in 0..255, or -1
// for a foreign thread, scheduler code, or before MagInit, reusing st.
CurrentCarrierOn(st: *RtState, hs: *HeapState): int {
    unsafe "the RtState page and the running task's slot header" {
        if raw.IsNull((*hs).mags) {
            return -1
        }
        if UsesTasks() {
            h := CurrentSlot()
            if raw.IsNull(h) || (*h).carrier == NoCarrier {
                return -1
            }
            return int((*h).carrier)
        }
        sp := StackPointer()
        // Edge: StartOn's SetSysStack stored carrier 0's entry on Main's
        // thread, in program order, before Main ran on that stack, so
        // Main reads it; any other thread's stack pointer lies outside
        // it whether it reads the entry, 0 or half of it (hi is stored
        // first, and a hi of 0 matches no stack pointer).
        lo := Trunc[uint]((*st).sys_lo[0].LoadOrd(0))
        if lo == 0 || sp < lo || sp >= Trunc[uint]((*st).sys_hi[0].LoadOrd(0)) {
            return -1
        }
        return 0
    }
}

// CurrentCarrier returns the calling thread's carrier index in 0..255, or -1
// for a foreign thread, scheduler code, or before MagInit.
CurrentCarrier(hs: *HeapState): int {
    return CurrentCarrierOn(R(), hs)
}

// SegOf returns the 4 MiB-aligned SegHeader containing page metadata m.
SegOf(m: *PageMeta): *SegHeader {
    unsafe "m lies in the SegHeader pages array at the 4 MiB-aligned base" {
        return raw.FromAddr[SegHeader](raw.Addr(m) & ~(Trunc[uint](SegBytes) - 1))
    }
}

// WaitNotFreeing spins briefly while a remote thread holds DelayFreeing to
// finish linking a page onto a delayed-free stack.
WaitNotFreeing(m: *PageMeta) {
    var spins := 0
    unsafe "m is a live segment PageMeta" {
        // Edge: acquire Load synchronizes with FreeRemote's release clear of DelayFreeing
        // after PushDelayedHead wrote m.xnext.
        for ((*m).xthread_free.LoadOrd(1) & DelayMask) == DelayFreeing {
            spins += 1
            if spins >= 64 {
                sys.ThreadYield()
            }
        }
    }
}

// PushDelayedHead prepends m onto the lock-free delayed page stack at head.
PushDelayedHead(head: *raw.Atomic[uint], m: *PageMeta) {
    unsafe "head is a live HeapState or CarrierHeap delayed stack and m holds DelayFreeing" {
        // Edge: relaxed Load feeds CAS; success guarantees exact head before m.xnext publish.
        var cur := (*head).LoadOrd(0)
        for {
            (*m).xnext = raw.FromAddr[PageMeta](cur)
            // Edge: release CAS publishes m.xnext before any Swap/Load sees m on head.
            (ok, value: seen) := (*head).CasOrd(cur, raw.Addr(m), 2, 0, true)
            if ok {
                return
            }
            cur = seen
        }
    }
}

// FreeRemoteChain pushes a pre-linked LIFO chain (head -> ... -> tail) of
// small blocks belonging to page m onto m.xthread_free with one CAS, and
// schedules the page once per drain cycle onto hs.delayed.
FreeRemoteChain(hs: *HeapState, m: *PageMeta, head: *u8, tail: *u8) {
    unsafe "head..tail is a non-empty chain of live small blocks of page m" {
        // Edge: relaxed Load reads head+tag for CAS; retry observes returned value.
        var old := (*m).xthread_free.LoadOrd(0)
        for {
            tag := old & DelayMask
            raw.Write(raw.PtrCast[u8, *u8](tail), raw.FromAddr[u8](old & ~DelayMask))
            new_tag := if tag == DelayUse { DelayFreeing } else { tag }
            // Edge: acq_rel CAS publishes all chain links written above to the drainer.
            (ok, value: seen) := (*m).xthread_free.CasOrd(old, raw.Addr(head) | new_tag, 3, 0, true)
            if ok {
                if tag == DelayUse {
                    PushDelayedHead(raw.Of(&(*hs).delayed), m)
                    // Edge: initial relaxed Load before CAS loop ending DelayFreeing.
                    var cur := (*m).xthread_free.LoadOrd(0)
                    for {
                        // Edge: release CAS orders PushDelayedHead before WaitNotFreeing exits.
                        (ok: ok2, value: seen2) := (*m).xthread_free.CasOrd(cur, (cur & ~DelayMask) | DelayNone, 2, 0, true)
                        if ok2 {
                            break
                        }
                        cur = seen2
                    }
                }
                return
            }
            old = seen
        }
    }
}

// FreeRemote pushes a small block p onto its page's lock-free xthread_free
// CAS freelist without acquiring HeapState.lock, and schedules the page once
// per drain cycle onto hs.delayed.
FreeRemote(hs: *HeapState, m: *PageMeta, p: *u8) {
    FreeRemoteChain(hs, m, p, p)
}

// DrainPageXThread atomically steals all blocks on m.xthread_free into m.free.
// Caller must own m or hold hs.lock. reset_tag resets DelayNone to DelayUse
// when m was popped from a delayed list.
DrainPageXThread(m: *PageMeta, reset_tag: bool) {
    if reset_tag {
        WaitNotFreeing(m)
    }
    unsafe "caller owns m or holds hs.lock; reset_tag implies tag cannot re-enter DelayFreeing" {
        // Edge: relaxed Load reads xthread_free head+tag before CAS steal.
        var old := (*m).xthread_free.LoadOrd(0)
        var head := raw.Null[u8]()
        for {
            tag := old & DelayMask
            ptr := old & ~DelayMask
            new_tag := if reset_tag { DelayUse } else { tag }
            if ptr == 0 && (!reset_tag || tag == DelayUse) {
                return
            }
            // Edge: acq_rel CAS acquires all *p links written by FreeRemote threads.
            (ok, value: seen) := (*m).xthread_free.CasOrd(old, new_tag, 3, 0, true)
            if ok {
                head = raw.FromAddr[u8](ptr)
                break
            }
            old = seen
        }
        if raw.IsNull(head) {
            return
        }
        var tail := head
        var k: u16 = 1
        var next := raw.Read(raw.PtrCast[u8, *u8](tail))
        for !raw.IsNull(next) {
            tail = next
            k += 1
            next = raw.Read(raw.PtrCast[u8, *u8](tail))
        }
        raw.Write(raw.PtrCast[u8, *u8](tail), (*m).free)
        (*m).free = head
        (*m).used -= k
    }
}

// PageCanFree reports whether page m has zero live blocks and is not queued
// on any delayed list.
PageCanFree(m: *PageMeta): bool {
    unsafe "m is a live segment PageMeta" {
        // Edge: acquire Load ensures DelayUse is observed after delayed pop/drain.
        return (*m).used == 0 && ((*m).xthread_free.LoadOrd(1) & DelayMask) == DelayUse
    }
}

// PageHasFree reports whether page m has a local free block or unbumped capacity.
PageHasFree(m: *PageMeta): bool {
    unsafe "caller owns m or holds hs.lock" {
        return !raw.IsNull((*m).free) || (*m).bump < (*m).capacity
    }
}

// PagePop pops one block from m, draining xthread_free first when queued so
// LIFO free order and remotely freed blocks become immediately available.
PagePop(m: *PageMeta): *u8 {
    unsafe "hs.lock is held" {
        // Edge: relaxed load skips CAS drain when no remote blocks are pending.
        if ((*m).xthread_free.LoadOrd(0) & ~DelayMask) != 0 {
            DrainPageXThread(m, false)
        }
        if !raw.IsNull((*m).free) {
            p := (*m).free
            (*m).free = raw.Read(raw.PtrCast[u8, *u8](p))
            (*m).used += 1
            return p
        }
        if (*m).bump < (*m).capacity {
            p := raw.Offset(PageAddr(SegOf(m), int((*m).index)), int((*m).bump) * int((*m).block))
            (*m).bump += 1
            (*m).used += 1
            return p
        }
        return raw.Null[u8]()
    }
}

// PagePopMany pops up to max_n blocks from m into dst[0..got-1] in allocation
// order, draining xthread_free once up front. Caller holds hs.lock.
PagePopMany(m: *PageMeta, dst: **u8, max_n: int): int {
    unsafe "hs.lock is held; dst has room for max_n pointers" {
        // Edge: relaxed load skips CAS drain when no remote blocks are pending.
        if ((*m).xthread_free.LoadOrd(0) & ~DelayMask) != 0 {
            DrainPageXThread(m, false)
        }
        var got := 0
        var fl := (*m).free
        for got < max_n && !raw.IsNull(fl) {
            raw.Write(raw.Offset(dst, got), fl)
            fl = raw.Read(raw.PtrCast[u8, *u8](fl))
            got = got +% 1
        }
        (*m).free = fl
        avail := int((*m).capacity) -% int((*m).bump)
        if got < max_n && avail > 0 {
            need := max_n -% got
            take := if need < avail { need } else { avail }
            blk := int((*m).block)
            var ptr := raw.Offset(PageAddr(SegOf(m), int((*m).index)), int((*m).bump) *% blk)
            for _ in 0..take {
                raw.Write(raw.Offset(dst, got), ptr)
                ptr = raw.Offset(ptr, blk)
                got = got +% 1
            }
            (*m).bump = (*m).bump +% Trunc[u16](take)
        }
        if got > 0 {
            (*m).used = (*m).used +% Trunc[u16](got)
        }
        return got
    }
}

// PageListPush and PageListRemove link/unlink m in a doubly-linked page list.
PageListPush(head: **PageMeta, m: *PageMeta) {
    unsafe "caller owns the list" {
        h := *head
        (*m).prev = raw.Null[PageMeta]()
        (*m).next = h
        if !raw.IsNull(h) {
            (*h).prev = m
        }
        *head = m
        (*m).in_list = 1
    }
}

PageListRemove(head: **PageMeta, m: *PageMeta) {
    unsafe "caller owns the list" {
        if raw.IsNull((*m).prev) {
            *head = (*m).next
        } else {
            (*(*m).prev).next = (*m).next
        }
        if !raw.IsNull((*m).next) {
            (*(*m).next).prev = (*m).prev
        }
        (*m).next = raw.Null[PageMeta]()
        (*m).prev = raw.Null[PageMeta]()
        (*m).in_list = 0
    }
}

// DrainGlobalDelayed pops hs.delayed under hs.lock, drains xthread_free on
// each page, relinks partial pages, and reclaims empty pages.
DrainGlobalDelayed(hs: *HeapState) {
    unsafe "hs.lock is held" {
        for {
            // Edge: relaxed quick check avoids Swap when empty under lock.
            if (*hs).delayed.LoadOrd(0) == 0 {
                return
            }
            // Edge: acq_rel Swap takes all pages pushed to hs.delayed.
            var m := raw.FromAddr[PageMeta]((*hs).delayed.SwapOrd(0, 3))
            for !raw.IsNull(m) {
                nxt := (*m).xnext
                (*m).xnext = raw.Null[PageMeta]()
                DrainPageXThread(m, true)
                ci := int((*m).class) - 1
                if (*m).in_list == 0 && PageHasFree(m) {
                    PageListPush(raw.Of(&(*hs).lists[ci]), m)
                }
                if PageCanFree(m) && !(raw.Same((*hs).lists[ci], m) && raw.IsNull((*m).next)) {
                    if (*m).in_list != 0 {
                        PageListRemove(raw.Of(&(*hs).lists[ci]), m)
                    }
                    FreePages(hs, SegOf(m), int((*m).index), 1)
                }
                m = nxt
            }
        }
    }
}

/// FlushCarrier flushes carrier cid's magazines and drains delayed frees so
/// idle trims can reclaim empty segments. Called by std.task Idle.
export FlushCarrier(cid: int) {
    if raw.IsNull(R()) {
        return
    }
    AbandonCarrier(cid)
    hs := HS()
    unsafe "the shared cache, under its lock" {
        // Edge: quick check sweeps remotely freed pages before TrimHeap.
        if (*hs).delayed.LoadOrd(0) != 0 {
            Lock(&(*hs).lock)
            DrainGlobalDelayed(hs)
            Unlock(&(*hs).lock)
        }
    }
}

/// AbandonCarrier flushes carrier cid's magazine blocks back to their pages
/// via lock-free xthread_free on carrier exit. Allocates nothing.
export AbandonCarrier(cid: int) {
    if raw.IsNull(R()) || cid < 0 || cid >= MagCarriers {
        return
    }
    hs := HS()
    unsafe "hs.mags has 256 * 32 entries and caller owns carrier cid's exit" {
        if raw.IsNull((*hs).mags) {
            return
        }
        base := cid * MagClasses
        for ci in 0..MagClasses {
            mg := raw.Offset((*hs).mags, base + ci)
            n := int((*mg).n)
            (*mg).n = 0
            if n == 0 {
                continue
            }
            items := raw.Of(&(*mg).items[0])
            var cur_m := raw.Null[PageMeta]()
            var run_head := raw.Null[u8]()
            var run_tail := raw.Null[u8]()
            for j in 0..n {
                q := raw.Read(raw.Offset(items, j))
                qh := HeaderOf(q, 16)
                qm := raw.Of(&(*qh).pages[Trunc[int]((raw.Addr(q) & Trunc[uint](SegBytes - 1)) >> 16)])
                if raw.Same(qm, cur_m) {
                    raw.Write(raw.PtrCast[u8, *u8](q), run_head)
                    run_head = q
                } else {
                    if !raw.IsNull(cur_m) {
                        FreeRemoteChain(hs, cur_m, run_head, run_tail)
                    }
                    cur_m = qm
                    run_head = q
                    run_tail = q
                }
            }
            if !raw.IsNull(cur_m) {
                FreeRemoteChain(hs, cur_m, run_head, run_tail)
            }
        }
    }
}

// MagAlloc pops m, or refills it with up to cap / 2 blocks from the shared
// cache under one lock. Keeps SmallAlloc's address order on fresh pages.
MagAlloc(hs: *HeapState, m: *Mag, ci: int): *u8 {
    unsafe "m is this carrier's magazine" {
        if (*m).cap == 0 {
            caps := &MagCaps
            (*m).cap = u32(caps[ci])
        }
        n0 := (*m).n
        if n0 > 0 {
            n1 := n0 -% 1
            (*m).n = n1
            return raw.Read(raw.Offset(raw.Of(&(*m).items[0]), int(n1)))
        }
        cid := CurrentCarrier(hs)
        claim := if cid >= 0 { Trunc[u32](cid +% 1) } else { 0 }
        half := int((*m).cap / 2)
        dst := raw.Of(&(*m).items[0])
        classes := &Classes
        cls := classes[ci]
        var p := raw.Null[u8]()
        var filled := 0
        Lock(&(*hs).lock)
        // Edge: quick relaxed check sweeps remotely freed pages before scanning hs.lists.
        if (*hs).delayed.LoadOrd(0) != 0 {
            DrainGlobalDelayed(hs)
        }
        var pg := (*hs).lists[ci]
        for !raw.IsNull(pg) {
            if raw.IsNull(p) {
                p = PagePop(pg)
                if raw.IsNull(p) {
                    nxt := (*pg).next
                    ListRemove(hs, ci, pg)
                    pg = nxt
                    continue
                }
                // Edge: relaxed Load assigns owner hint on first carrier claim.
                if claim != 0 && (*pg).owner.LoadOrd(0) == 0 {
                    // Edge: release Store publishes carrier owner hint for future HeapFree.
                    (*pg).owner.StoreOrd(claim, 2)
                }
            }
            if filled < half {
                got := PagePopMany(pg, raw.Offset(dst, filled), half -% filled)
                if got > 0 {
                    if claim != 0 && (*pg).owner.LoadOrd(0) == 0 {
                        (*pg).owner.StoreOrd(claim, 2)
                    }
                    filled = filled +% got
                }
            }
            if filled >= half {
                break
            }
            nxt := (*pg).next
            ListRemove(hs, ci, pg)
            pg = nxt
        }
        for raw.IsNull(p) || filled < half {
            (s, i: idx) := FindRun(hs, 1)
            if raw.IsNull(s) || !TakePages(hs, s, idx, 1) {
                break
            }
            npg := raw.Of(&(*s).pages[idx])
            (*npg).class = Trunc[u16](ci +% 1)
            (*npg).block = Trunc[u16](cls)
            (*npg).capacity = Trunc[u16](PageBytes / cls)
            (*npg).bump = 0
            (*npg).used = 0
            (*npg).free = raw.Null[u8]()
            (*npg).xnext = raw.Null[PageMeta]()
            // Edge: initializes owner hint and DelayUse before first block escapes.
            (*npg).owner.StoreOrd(claim, 2)
            (*npg).xthread_free.StoreOrd(DelayUse, 2)
            ListPush(hs, ci, npg)
            if raw.IsNull(p) {
                p = PagePop(npg)
            }
            if filled < half {
                filled = filled +% PagePopMany(npg, raw.Offset(dst, filled), half -% filled)
            }
        }
        Unlock(&(*hs).lock)
        (*m).n = Trunc[u32](filled)
        var i := 0
        var j := filled -% 1
        for i < j {
            t := raw.Read(raw.Offset(dst, i))
            raw.Write(raw.Offset(dst, i), raw.Read(raw.Offset(dst, j)))
            raw.Write(raw.Offset(dst, j), t)
            i = i +% 1
            j = j -% 1
        }
        return p
    }
}

// MagFree pushes p on m, or spills the newer half of a full m plus p onto each
// page's lock-free xthread_free CAS freelist without acquiring HeapState.lock,
// coalescing consecutive same-page blocks into one CAS chain.
MagFree(hs: *HeapState, m: *Mag, p: *u8) {
    unsafe "m is this carrier's magazine; p is a small block" {
        if (*m).cap == 0 {
            ph := HeaderOf(p, 16)
            pm := raw.Of(&(*ph).pages[Trunc[int]((raw.Addr(p) & Trunc[uint](SegBytes - 1)) >> 16)])
            caps := &MagCaps
            (*m).cap = u32(caps[int((*pm).class) -% 1])
        }
        n0 := (*m).n
        if n0 < (*m).cap {
            raw.Write(raw.Offset(raw.Of(&(*m).items[0]), int(n0)), p)
            (*m).n = n0 +% 1
            return
        }
        h := (*m).cap / 2
        e := n0
        (*m).n = h
        count := int(e) -% int(h) +% 1
        items := raw.Of(&(*m).items[0])
        var cur_m := raw.Null[PageMeta]()
        var run_head := raw.Null[u8]()
        var run_tail := raw.Null[u8]()
        for step in 0..count {
            q := if step == count -% 1 { p } else { raw.Read(raw.Offset(items, int(h) +% step)) }
            qh := HeaderOf(q, 16)
            qm := raw.Of(&(*qh).pages[Trunc[int]((raw.Addr(q) & Trunc[uint](SegBytes - 1)) >> 16)])
            if raw.Same(qm, cur_m) {
                raw.Write(raw.PtrCast[u8, *u8](q), run_head)
                run_head = q
            } else {
                if !raw.IsNull(cur_m) {
                    FreeRemoteChain(hs, cur_m, run_head, run_tail)
                }
                cur_m = qm
                run_head = q
                run_tail = q
            }
        }
        if !raw.IsNull(cur_m) {
            FreeRemoteChain(hs, cur_m, run_head, run_tail)
        }
    }
}

HS(): *HeapState {
    unsafe "Init ran, so R() is the page it mapped, which lives until exit" {
        return raw.Of(&(*R()).hs)
    }
}

// Real reports whether p is a block, not the dangling pointer of a
// zero-size request (below 4 MiB).
Real(p: *u8): bool {
    return raw.Addr(p) >= Trunc[uint](SegBytes)
}

// SmallClassOf is the smallest class holding n (1 <= n <= SmallMax), with
// no loop. O(1): the classes are 16 to 128 by 16, then four per doubling,
// so the index is computed from n's top bits (the bin computation of
// mimalloc's mi_bin, or jemalloc's size-class table, without a table):
// (n + 15) / 16 - 1 up to 128; above, with v = n - 1 and b its top bit (7
// to 12), 8 + 4 (b - 7) + the two bits of v below b. RT-Heap-SmallClassOf
// checks it against ClassIndex and the scan for every n.
SmallClassOf(n: int): int {
    if n <= 128 {
        if n <= 16 {
            return 0
        }
        return (n -% 1) >> 4
    }
    v := Trunc[u64](n -% 1)
    b := 63 -% raw.Clz64(v)
    return 8 +% ((b -% 7) << 2) +% Trunc[int]((v >> Trunc[u64](b -% 2)) & 3)
}

// ClassIndex is the smallest class holding n whose size is a multiple of
// align (1 <= n <= SmallMax, align a power of two <= 4096): SmallClassOf's
// class, kept in 0 to 31 for any n, then a step. Every class is a
// multiple of 16, so align <= 16 needs no step; a larger align steps up to
// the first class that is its multiple (a few steps; n >= align, so the
// step ends by the next power of two). RT-Heap-ClassIndex checks the
// result against the linear scan for every n and align.
ClassIndex(n: int, align: int): int {
    var i := SmallClassOf(n)
    if i < 0 {
        i = 0
    }
    if i > 31 {
        return 31
    }
    // A power of two of 16 or less divides every class, so the step below
    // would not move: skip it, and its division by a value only known at
    // run time. Any other align still takes the step (HeapAlloc passes
    // powers of two only, so never 0, which the division traps on).
    if align >= 1 && align <= 16 && align & (align - 1) == 0 {
        return i
    }
    classes := &Classes
    for i < 31 && classes[i] % align != 0 {
        i += 1
    }
    return i
}

// ListPush and ListRemove keep a class's list of pages with free blocks.
ListPush(hs: *HeapState, ci: int, m: *PageMeta) {
    unsafe "a page of the cache, under its lock" {
        PageListPush(raw.Of(&(*hs).lists[ci]), m)
    }
}

ListRemove(hs: *HeapState, ci: int, m: *PageMeta) {
    unsafe "a page of the cache, under its lock" {
        PageListRemove(raw.Of(&(*hs).lists[ci]), m)
    }
}

// SmallAlloc pops a block of class ci from the shared cache under hs.lock.
SmallAlloc(hs: *HeapState, ci: int): *u8 {
    return SmallAllocClaim(hs, ci, 0)
}

// SmallAllocClaim pops a block of class ci under hs.lock, tagging an unowned
// page with claim (cid + 1) when claimed for a carrier magazine refill.
SmallAllocClaim(hs: *HeapState, ci: int, claim: u32): *u8 {
    unsafe "hs.lock is held" {
        // Edge: quick relaxed check sweeps remotely freed pages before scanning hs.lists.
        if (*hs).delayed.LoadOrd(0) != 0 {
            DrainGlobalDelayed(hs)
        }
        var pg := (*hs).lists[ci]
        for !raw.IsNull(pg) {
            p := PagePop(pg)
            if !raw.IsNull(p) {
                // Edge: relaxed Load assigns owner hint on first carrier claim.
                if claim != 0 && (*pg).owner.LoadOrd(0) == 0 {
                    // Edge: release Store publishes carrier owner hint for future HeapFree.
                    (*pg).owner.StoreOrd(claim, 2)
                }
                return p
            }
            nxt := (*pg).next
            ListRemove(hs, ci, pg)
            pg = nxt
        }
        (s, i) := FindRun(hs, 1)
        if raw.IsNull(s) || !TakePages(hs, s, i, 1) {
            return raw.Null[u8]()
        }
        pg = raw.Of(&(*s).pages[i])
        classes := &Classes
        cls := classes[ci]
        (*pg).class = Trunc[u16](ci + 1)
        (*pg).block = Trunc[u16](cls)
        (*pg).capacity = Trunc[u16](PageBytes / cls)
        (*pg).bump = 0
        (*pg).used = 0
        (*pg).free = raw.Null[u8]()
        (*pg).xnext = raw.Null[PageMeta]()
        // Edge: initializes owner hint and DelayUse before first block escapes.
        (*pg).owner.StoreOrd(claim, 2)
        (*pg).xthread_free.StoreOrd(DelayUse, 2)
        ListPush(hs, ci, pg)
        return PagePop(pg)
    }
}

// AlignOk reports whether align is a power of two from 1 to MaxAlign: one
// unsigned compare refuses 0, a negative align and one past MaxAlign, and
// the mask the rest that are not powers of two.
AlignOk(align: int): bool {
    return Trunc[uint](align -% 1) < Trunc[uint](MaxAlign) && (align & (align -% 1)) == 0
}

/// HeapAlloc returns a block of at least size bytes aligned to align (a power
/// of two from 1 to MaxAlign, 1 GiB), or null when memory is exhausted or
/// align is not such a power of two; size <= 0 gives the dangling pointer
/// align when align < 4 MiB.
/// O(1) for a small block (8 KiB or less) from the carrier's magazine or the
/// shared cache; a large block (to 1 MiB) takes a run of free pages from the
/// span queues, O(pages of the run); a huge block (over 1 MiB, or aligned
/// past 4 KiB) is its own reservation, a few system calls. A new segment is
/// one 4 MiB reservation.
export HeapAlloc(var size: int, align: int): *u8 {
    if !AlignOk(align) {
        return raw.Null[u8]()
    }
    if size <= 0 {
        if align < SegBytes {
            unsafe "a dangling, aligned, never dereferenced pointer" {
                return raw.FromAddr[u8](Trunc[uint](align))
            }
        }
        size = 1
    }
    st := EnsureState()
    if align > 4096 || size > LargeMax {
        return HugeAlloc(size, align)
    }
    var n := size
    if align > n {
        n = align
    }
    unsafe "the cache, under its lock; m is this carrier's magazine" {
        hs := raw.Of(&(*st).hs)
        if n > SmallMax {
            Lock(&(*hs).lock)
            p := LargeAlloc(hs, n)
            Unlock(&(*hs).lock)
            return p
        }
        // The fast path: ClassIndex is SmallClassOf's computation with no loop at
        // a power-of-two align of 16 or less, then the magazine's pop inline.
        ci := ClassIndex(n, align)
        cid := CurrentCarrierOn(st, hs)
        if cid >= 0 {
            m := raw.Offset((*hs).mags, (cid << 5) +% ci)
            n0 := (*m).n
            if n0 > 0 {
                n1 := n0 -% 1
                (*m).n = n1
                return raw.Read(raw.Offset(raw.Of(&(*m).items[0]), int(n1)))
            }
            return MagAlloc(hs, m, ci)
        }
        Lock(&(*hs).lock)
        p := SmallAlloc(hs, ci)
        Unlock(&(*hs).lock)
        return p
    }
}

/// HeapResize says whether the block p can hold new bytes in place (the
/// AllocTable contract): true when new fits its class, its span's pages or
/// its reservation's capacity, false otherwise. A huge block whose
/// capacity new passes grows in place when its reservation has room: the
/// pages it needs are committed, and true; false, with nothing changed,
/// when the reservation is too small or the OS refuses the commit. A
/// dangling p cannot grow. A negative new is false for every p.
/// O(1) for every kind: it compares with the block's metadata, and only a
/// huge block's growth makes a system call, one commit; it moves and
/// allocates nothing.
export HeapResize(p: *u8, old: int, new: int, align: int): bool {
    if new < 0 {
        return false
    }
    if !Real(p) {
        return new <= 0
    }
    h := HeaderOf(p, align)
    unsafe "h is the header of p's segment or reservation" {
        if (*h).kind == KindHuge {
            return new <= (*h).cap || HugeGrow(h, p, new)
        }
        i := Trunc[int]((raw.Addr(p) & Trunc[uint](SegBytes - 1)) >> 16)
        m := raw.Of(&(*h).pages[i])
        return if (*m).class == SpanHead { new <= int((*m).span) * PageBytes } else { new <= int((*m).block) }
    }
}

/// HeapUsable is the size of the block HeapAlloc returned at p for this
/// align (db.sqlite asks it): its class size for a small block, the
/// span's whole pages for a large one, the committed capacity for a huge
/// one; 0 for the dangling pointer of a zero-size request. It is the bound
/// HeapResize grows to in place without a commit, read from the same
/// metadata, so every size from the request up to it is a valid old size
/// for HeapResize and HeapFree; a huge block's growth past it raises it.
/// HeapFree reads only p and align, never size: a caller that frees with
/// any size, or with HeapUsable's, frees the same block (this is
/// what lets std.libc serve malloc_usable_size and free(p) with no header).
/// Like HeapFree, it needs p live and the align of its allocation.
/// O(1); allocates nothing.
export HeapUsable(p: *u8, align: int): int {
    if !Real(p) {
        return 0
    }
    h := HeaderOf(p, align)
    unsafe "h is the header of p's segment or reservation, p live" {
        if (*h).kind == KindHuge {
            return (*h).cap
        }
        i := Trunc[int]((raw.Addr(p) & Trunc[uint](SegBytes - 1)) >> 16)
        m := raw.Of(&(*h).pages[i])
        return if (*m).class == SpanHead { int((*m).span) * PageBytes } else { int((*m).block) }
    }
}

/// HeapHeld is the heap memory the live block p (HeapAlloc's, at align)
/// takes, for std's figures of what a value holds (std.mem's
/// FrozenArena.HeldBytes): HeapUsable's figure for a small or large block,
/// and for a huge one its committed pages with the lead before the block
/// (64 KiB, or align when larger), which holds its header; a huge block
/// grown in place counts its growth. The address space a huge block keeps
/// reserved past its pages to grow into is not counted: nothing is
/// committed there. 0 for the dangling pointer of a zero-size request.
/// Like HeapUsable, it needs p live and the align of its allocation.
/// O(1); allocates nothing.
export HeapHeld(p: *u8, align: int): int {
    if !Real(p) {
        return 0
    }
    n := HeapUsable(p, align)
    h := HeaderOf(p, align)
    unsafe "h is the header of p's segment or reservation, p live" {
        if (*h).kind == KindHuge {
            return n + Trunc[int](raw.Addr(p) - (*h).base)
        }
    }
    return n
}

/// HeapBlockFor is HeapHeld's figure for the block HeapAlloc(size, align)
/// returns, before it grows, computed from the request alone by
/// HeapAlloc's own rules: the class ClassIndex picks for a small block
/// (max(size, align) of 8 KiB or less), whole 64 KiB pages for a large
/// one (to 1 MiB), and for a huge one (over 1 MiB, or align past 4 KiB)
/// its lead and size rounded up to 64 KiB pages. 0 for what HeapAlloc
/// answers with no block: an align that is not a power of two from 1 to
/// MaxAlign, a size past 2^46, and a size of 0 or less at an align under
/// 4 MiB (the dangling pointer). RT-Heap-HeldFor checks it against
/// HeapHeld for every path and alignment. O(1); allocates nothing.
export HeapBlockFor(size: int, align: int): int {
    if !AlignOk(align) {
        return 0
    }
    var n := size
    if n <= 0 {
        if align < SegBytes {
            return 0
        }
        n = 1
    }
    if align > 4096 || n > LargeMax {
        if n > (1 << 46) {
            return 0
        }
        lead := if align > PageBytes { align } else { PageBytes }
        return (lead + n + PageBytes - 1) / PageBytes * PageBytes
    }
    if align > n {
        n = align
    }
    if n > SmallMax {
        return (n + PageBytes - 1) / PageBytes * PageBytes
    }
    return Classes[ClassIndex(n, align)]
}

/// HeapFree returns the block p to the heap. A dangling p returns at once,
/// reading nothing; the path is found from the block's own metadata, never
/// from size, so a block resized in place to 0 is still freed.
/// O(1) for a small block, O(pages) for a large span; a huge block's
/// reservation is released, one system call.
export HeapFree(p: *u8, size: int, align: int) {
    if !Real(p) {
        return
    }
    h := HeaderOf(p, align)
    unsafe "h is the header of p's segment or reservation" {
        if (*h).kind == KindHuge {
            extra := Trunc[int]((*h).free_pages)
            sys.Release(raw.FromAddr[u8]((*h).base), (*h).bytes)
            // Edge: other allocators can claim this spare after the release.
            _ = (*HS()).spare.Add(extra)
            return
        }
        st := R()
        hs := raw.Of(&(*st).hs)
        i := Trunc[int]((raw.Addr(p) & Trunc[uint](SegBytes - 1)) >> 16)
        m := raw.Of(&(*h).pages[i])
        // p is live and owned by the caller, so its page keeps its class
        // (a page is reassigned only once none of its blocks is in use),
        // and the class was written under the lock before p was handed
        // out: reading it here needs no lock.
        if (*m).class == SpanHead {
            Lock(&(*hs).lock)
            FreePages(hs, h, i, int((*m).span))
            Unlock(&(*hs).lock)
            return
        }
        cid := CurrentCarrierOn(st, hs)
        if cid >= 0 {
            // Edge: relaxed load checks owner hint; zero or matching carrier enters Mag.
            ow := (*m).owner.LoadOrd(0)
            if ow == Trunc[u32](cid +% 1) || ow == 0 {
                mg := raw.Offset((*hs).mags, (cid << 5) +% (int((*m).class) -% 1))
                // The push inline; MagFree initializes cap on first use or spills half back.
                n0 := (*mg).n
                if n0 < (*mg).cap {
                    raw.Write(raw.Offset(raw.Of(&(*mg).items[0]), int(n0)), p)
                    (*mg).n = n0 +% 1
                    return
                }
                MagFree(hs, mg, p)
                return
            }
        }
        FreeRemote(hs, m, p)
    }
}

/// ProcessHeap is the one Heap, whose table is HeapTable (or CountingTable
/// in a test build after TrackLeaks).
/// O(1); allocates nothing.
export ProcessHeap(): &Heap {
    st := EnsureState()
    unsafe "the RtState page lives for the whole process" {
        return &(*st).heap
    }
}

/// HeapSegments counts the segments of the shared cache, for the tests that
/// check that the heap does not grow across rounds (RT-HeapRemoteFree).
/// O(s) for the s segments, under the cache lock; allocates nothing.
export HeapSegments(): int {
    if raw.IsNull(R()) {
        return 0
    }
    hs := HS()
    var n := 0
    unsafe "the shared cache, under its lock" {
        Lock(&(*hs).lock)
        var s := (*hs).segs
        for !raw.IsNull(s) {
            n += 1
            s = (*s).next
        }
        Unlock(&(*hs).lock)
    }
    return n
}
