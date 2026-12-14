// Why: some values have no single owner and keep their parts in an arena:
// a catalog generation every transaction reads, a cached query plan many
// sessions run, a compiled kernel whose code range goes back to the JIT
// when its last executor is done. They must be freed, arena and all, when
// the last task drops them. Shared cannot hold an Arena (its last Free of
// a linear value panics, and an Arena is not Send), and a struct that owns
// an arena and points into it cannot move (E0503).
//
// What: mem.FrozenArena[Root: Share], a reference-counted value built in
// an arena of its own and frozen after the build: New, Next, Clone, With,
// WithView and Free, and HeldBy and HeldForSlice, what the box and its
// arena hold.
//
// How: one box on the heap holds an atomic count, the Heap's address (the
// process heap is static), a core.HeapArena on that Heap, and the value.
// New and Next make the arena inside the box and call build with a
// reference to it; build's type says its result comes from that arena
// alone (`from a`; parts of it may point at other parts, `a into a`), and
// build may write into its ctx only what holds no loan (its type declares
// no `into` ctx), so the value reaches nothing the box does not own and a
// handle holds no loan. After the build nothing allocates in the arena and
// nothing but the last Free reaches it, which the compiler enforces: build
// sees the arena only as an &Arena, which is not Share, and Root must be
// Share, so the value cannot keep that reference to allocate through after
// the build. The last Free drops
// the value, frees the arena's chunks and then the box, on whichever task
// frees last (a HeapArena is std's Send arena, since its source is a Heap,
// which is Share), and returns true.
//
// The value is read only inside With's callback (or WithView's, through a
// view of it), as a parameter: a function boundary turns what lies behind
// the value into an unknown loan of that parameter, which the callback may
// store nowhere (it has no result, and only `*ctx into ctx`), so no str or
// slice read from the arena, at any depth, outlives the handle that keeps
// it alive. There is no Ref: a value read through a reference holds what
// the referent holds (memory.md R8), and a handle holds nothing, so a
// slice read through a Ref would outlive the last Free.

import std.raw
import std.core

/// A handle on a value of type Root built in an arena of its own, in a
/// reference-counted box on the heap: a snapshot many tasks read, such as
/// a catalog generation, a cached plan or a compiled kernel, whose strings
/// and slices live in that arena. Frozen: the arena takes no allocation
/// after the build, and every handle reads the same value only inside
/// With, by `&`. The compiler enforces it: Root must be Share (E0701 at the
/// type's use otherwise), and the build sees the arena only as an &Arena,
/// which is not Share, so the value cannot keep it to allocate in the
/// arena after the build. What is Share may still change
/// through `&`: an atomic field such as a kernel's state or a hit counter.
/// The box, the arena and the value live until the last handle is freed;
/// the next version of the value is a new box (Next), so a reader keeps
/// the version it holds.
///
/// Linear: end each handle with Free, which reports whether it was the
/// last. Every handle is Send and Share, since Root is Share. A handle holds
/// no loan: the box is on the process heap, which is static, and the value
/// borrows only the box's arena, so a handle is not a view. Root may not
/// be linear: New and Next panic with code 8, since the last Free drops
/// the value with its arena. A cycle of handles leaks, with no safety
/// consequence.
export linear struct FrozenArena[Root: Share] {
    ptr: *ArenaBox[Root]
}

struct ArenaBox[Root] {
    count: raw.Atomic[i64]
    heap: *Heap
    arena: core.HeapArena
    value: Root
}

// A handle may cross to another task, and two tasks may share one by &,
// because Root is Share: the value is only read, by & (With gives &Root;
// what changes through & is Root's own Share business, an atomic), never
// moved out or ended by a handle (the last Free forgets it, and Root is not
// linear), so Root need not be Send; the count changes only atomically;
// and the arena is touched only by the build (before any handle exists, on
// the task that calls New or Next) and by the last Free, on whichever task
// that is. Moving the arena's last use to another task is what HeapArena
// is Send for: an Arena is not Send because its chunk source may be
// confined to one task, and a HeapArena's source is always a Heap, which
// is Share. A method that moved Root out of a handle, or ended it, would
// need Root: Send as well.
unsafe impl[Root: Share] Send for FrozenArena[Root] {}
unsafe impl[Root: Share] Share for FrozenArena[Root] {}

/// A first handle on a new box whose value build makes, from ctx, in a new
/// arena on h. build's result may borrow only that arena (and static
/// data): it copies what it keeps out of ctx into the arena, where one
/// part may point at another (`a: &Arena into a`: a list of strs). build
/// may also write results into ctx, but only values that hold no loan (a
/// count, a verdict): its type declares no `into` ctx. Fails with build's
/// error, or OutOfMemory when h refuses the box or the arena's first
/// chunk; then everything New took is given back. Write C and E in
/// brackets: `New[Seed, OutOfMemory](h, mut seed, Build)`. A linear Root
/// panics with code 8. O(1) plus build; allocates one box in h, the
/// arena's chunks, and what build puts in the arena.
export FrozenArena[Root].New[C, E](h: &Heap, ctx: mut C, const build: fn(a: &Arena into a, ctx: mut C): E!Root from a): E|OutOfMemory!FrozenArena[Root] {
    p := try NewArenaBox[Root](h)
    x := build(ArenaAt(p), ctx) else e {
        DropArenaBox(p)
        fail e
    }
    unsafe "p is the fresh box NewArenaBox made, whose value slot is unwritten; x borrows only the box's arena (build's from a), which the box keeps until the last Free" {
        raw.Write(raw.Of(&(*p).value), x)
    }
    return FrozenArena[Root](ptr: p)
}

/// A first handle on a new box, on the same heap as this one, whose value
/// build makes from this handle's value and ctx: a copy-on-write successor
/// (the next catalog generation). build reads the value as a parameter and
/// its result may borrow only the new arena, so it copies what it keeps;
/// what it writes into ctx holds no loan, as for New. It may fail with its
/// own error E (a change the value refuses), and then nothing is made.
/// This handle is unchanged. Failures and costs are New's; write C and E
/// in brackets.
export FrozenArena[Root].Next[C, E](&self, ctx: mut C, const build: fn(a: &Arena into a, v: &Root, ctx: mut C): E!Root from a): E|OutOfMemory!FrozenArena[Root] {
    p := try NewArenaBox[Root](ArenaHeapAt(self.ptr))
    x := build(ArenaAt(p), ArenaValueAt(self.ptr), ctx) else e {
        DropArenaBox(p)
        fail e
    }
    unsafe "p is the fresh box NewArenaBox made, whose value slot is unwritten; x borrows only that box's arena (build's from a), which the box keeps until the last Free" {
        raw.Write(raw.Of(&(*p).value), x)
    }
    return FrozenArena[Root](ptr: p)
}

/// One more handle on the same box. The count's overflow panics with code
/// 1. The count's change orders nothing: the new handle comes from a live
/// one, which already keeps the box alive. Not a cancellation point. O(1);
/// allocates nothing.
export FrozenArena[Root].Clone(&self): FrozenArena[Root] {
    c := ArenaCountAt(self.ptr)
    // The increment orders nothing (see above); the decrement on overflow
    // undoes it before the panic.
    if c.Add(1) == MaxArenaCount {
        _ = c.Add(-1)
        raw.Fail(1, "FrozenArena.Clone: reference count overflow")
    }
    return FrozenArena[Root](ptr: self.ptr)
}

/// Calls f(value, side, ctx): the one way to read the frozen value. f gets
/// the value as a parameter, so nothing it reads there (at any depth: a str
/// or slice inside it lives in this box's arena) can leave f: f has no
/// result and may store into ctx only what ctx already reaches
/// (`*ctx into ctx`), so it copies what it found into ctx, into an arena
/// ctx holds when it is text. side is passed through for f to read and not
/// keep: a wrapper's own fields (a callback it forwards to, another
/// handle's value), which wrapping ctx would make look stored into ctx.
/// The handle stays borrowed while f runs. O(1) besides f; allocates
/// nothing.
export FrozenArena[Root].With[S, C](&self, side: S, ctx: mut C, const f: fn(v: &Root, side: S, ctx: mut C) *ctx into ctx) *ctx into ctx {
    f(ArenaValueAt(self.ptr), side, ctx)
}

/// Calls f(make(value, arg), side, ctx): With for a wrapper that hands its
/// callers a view of the value rather than the value itself (a snapshot of
/// one branch of a catalog generation, built from the generation and the
/// branch). make builds the view from the value and arg, and its result
/// may borrow both; f gets it by reference, as With's f gets the value, so
/// nothing read through it leaves f. make and f are const, so the wrapper
/// can take its own f as const and pass it on: a caller of the wrapper may
/// then give a literal that reads its locals. With cannot do this: its
/// callback would have to call the wrapper's const f, and a literal may
/// neither read a const fn parameter nor be given one as a value (E0705).
/// O(1) besides make and f; allocates nothing.
export FrozenArena[Root].WithView[A, U: Plain, S, C](&self, arg: A, const make: fn(v: &Root, arg: A): U from v, arg, side: S, ctx: mut C, const f: fn(u: &U, side: S, ctx: mut C) *ctx into ctx) *ctx into ctx {
    u := make(ArenaValueAt(self.ptr), arg)
    f(&u, side, ctx)
}

/// Ends this handle and returns whether it was the last. The last handle
/// drops the value, returns the arena's chunks to the heap, frees the box
/// and returns true; any other handle only lowers the count and returns
/// false. Exactly one Free of a box returns true. Each Free is a release of
/// its handle's uses of the value, and the last one an acquire of them
/// all, so when Free returns true every other handle's With has ended: the
/// caller may then give back what the value named by plain data (a code
/// range it copied out through With). O(the arena's chunks) for the last
/// handle, O(1) for any other; allocates nothing.
export FrozenArena[Root].Free(self): bool {
    FrozenArena(ptr) := self
    // The decrement is a release of this handle's reads, and the one that
    // finds 1 (the last) an acquire of every other handle's: the ordering
    // edge that lets the last Free drop what other tasks read.
    if ArenaCountAt(ptr).Add(-1) != 1 {
        return false
    }
    unsafe "the last handle: the value is initialized and not linear (NewArenaBox checked), and no other handle reaches it" {
        raw.Forget(raw.Read(raw.Of(&(*ptr).value)))
    }
    DropArenaBox(ptr)
    return true
}

/// What the box and its arena hold, as block gives it for each of their
/// allocations from the bytes asked of the heap and the alignment: the box
/// (its count, the Heap's address, the arena and the value), then every
/// chunk of the arena (4 KiB or more each). With block(size, align) =
/// size it is the bytes asked; a module that knows the heap's block sizes
/// passes them (std.websocket's ServerFrame.HeldBytes), so a queue bounded
/// by memory charges what a handle keeps alive. Every handle on the box
/// gives the same figure, and it never changes: nothing allocates in the
/// arena after the build, and no block is resized. O(the arena's chunks);
/// allocates nothing.
export FrozenArena[Root].HeldBy(&self, block: fn(int, int): int): int {
    p := self.ptr
    return block(core.SizeOfT[ArenaBox[Root]](), core.AlignOfT[ArenaBox[Root]]()) + core.ArenaHeldBy(ArenaFrozenAt(p), block)
}

/// What HeldBy(block) gives, computed before anything is allocated, for a
/// box whose build makes one Slice[u8] of n bytes in its arena and nothing
/// else (an encoded message, a frame), on a hosted target: the box, the
/// arena's first chunk, and when the slice does not fit there the chunk it
/// takes. For a bound checked before the value is built. O(1); allocates
/// nothing.
export FrozenArena[Root].HeldForSlice(n: int, block: fn(int, int): int): int {
    return block(core.SizeOfT[ArenaBox[Root]](), core.AlignOfT[ArenaBox[Root]]()) + core.ArenaHeldForSlice(n, block)
}

// MaxArenaCount is the largest count; Clone of a box at it would wrap.
const MaxArenaCount: i64 = 9223372036854775807

// NewArenaBox allocates a box on h with a count of 1, h, and a new arena
// on h; its value is left unwritten for the caller. A linear Root panics
// with code 8 before anything is allocated.
NewArenaBox[Root](h: &Heap): OutOfMemory!*ArenaBox[Root] {
    if raw.IsLinear[Root]() {
        raw.Fail(8, "FrozenArena of a linear value: the last Free would drop it unended")
    }
    q := core.AllocBytes(h.Alloc(), core.SizeOfT[ArenaBox[Root]](), core.AlignOfT[ArenaBox[Root]]())
    if raw.IsNull(q) {
        fail OutOfMemory
    }
    p := ArenaBoxAt[Root](q)
    arena := core.HeapArena.New(h) else {
        core.FreeBytes(h.Alloc(), q, core.SizeOfT[ArenaBox[Root]](), core.AlignOfT[ArenaBox[Root]]())
        fail OutOfMemory
    }
    // The count starts at 1 for the handle New or Next returns; nothing
    // else sees the box yet, so the store orders nothing.
    unsafe "p is a fresh allocation sized and aligned for one ArenaBox; count, heap and arena are written before anything reads them, and value stays unread until the caller writes it; the Heap is static memory never released, so its address outlives the box" {
        raw.Write(raw.Of(&(*p).count), raw.Atomic[i64].New(1))
        raw.Write(raw.Of(&(*p).heap), raw.Of(h))
        raw.Write(raw.Of(&(*p).arena), arena)
    }
    return p
}

// DropArenaBox frees box p's arena, then the box, into the box's heap:
// New's or Next's failed build, or the last Free after the value is
// dropped. Nothing reaches the arena or the box any more.
DropArenaBox[Root](p: *ArenaBox[Root]) {
    h := ArenaHeapAt(p)
    unsafe "the arena is initialized and nothing reaches it: build failed, or the last handle dropped the value; it is moved out of the box once and freed" {
        a := raw.Read(raw.Of(&(*p).arena))
        a.Free()
    }
    core.FreeBytes(h.Alloc(), ArenaBoxBytes(p), core.SizeOfT[ArenaBox[Root]](), core.AlignOfT[ArenaBox[Root]]())
}

// ArenaBoxAt and ArenaBoxBytes are pointer casts; nothing is dereferenced.
ArenaBoxAt[Root](q: *u8): *ArenaBox[Root] {
    unsafe "a pointer cast of a fresh allocation sized and aligned for ArenaBox[Root]" {
        return raw.PtrCast[u8, ArenaBox[Root]](q)
    }
}

ArenaBoxBytes[Root](p: *ArenaBox[Root]): *u8 {
    unsafe "a pointer cast; nothing is dereferenced" {
        return raw.PtrCast[ArenaBox[Root], u8](p)
    }
}

// ArenaCountAt, ArenaHeapAt, ArenaAt and ArenaValueAt are the fields of
// the live box at p: a handle (or New and Next, before the first handle
// exists) keeps the box alive. The count changes only atomically; the heap
// is static; the arena is read only by a build and by the last Free; the
// value is only read through &.
ArenaCountAt[Root](p: *ArenaBox[Root]): &raw.Atomic[i64] {
    unsafe "p is the live box a handle keeps alive" {
        return &(*p).count
    }
}

ArenaHeapAt[Root](p: *ArenaBox[Root]): &Heap {
    unsafe "p is the live box a handle keeps alive; its heap is the static process heap" {
        return &*(*p).heap
    }
}

ArenaAt[Root](p: *ArenaBox[Root]): &Arena {
    unsafe "p is the live box New or Next is filling; only build allocates in its arena, before the first handle exists" {
        return (*p).arena.Arena()
    }
}

// ArenaFrozenAt is the arena of the live box at p after its build, for
// HeldBy, which reads only its chunk list: nothing changes the list from
// the end of the build to the last Free, so any handle may read it on any
// task.
ArenaFrozenAt[Root](p: *ArenaBox[Root]): &Arena {
    unsafe "p is the live box a handle keeps alive; after the build its arena's chunk list is only read, until the last Free" {
        return (*p).arena.Arena()
    }
}

ArenaValueAt[Root](p: *ArenaBox[Root]): &Root {
    unsafe "p is the live box a handle keeps alive; the value is initialized and only read through &" {
        return &(*p).value
    }
}
