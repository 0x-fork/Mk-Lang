# std.mem

`std.mem` adds allocators and generational pools to the prelude's `Arena` and `Heap`.

- `Fixed` serves memory from a buffer you give it, and frees its last block only.
- `FixedHeap` serves memory from a buffer you give it, and frees and reuses any block.
- `Fallback` serves memory from a buffer first, and from another allocator once a request does not fit.
- `Counting` counts what passes through another allocator.
- `Limit` refuses what would take another allocator past a number of bytes.
- `Failing` fails the requests a test picks, to reach code that handles `OutOfMemory`.
- `Null` refuses everything.
- `Custom` is an allocator over your own functions.
- `Pool` and `HeapPool` store values under phantom-typed generational handles.
- `FrozenArena` keeps a value built in an arena of its own, frozen after the build (its type must be `Share`), alive while any task holds a handle on it.
- `OffsetOf`, `Prefetch` and `Zeroed` help with layout.

Reach for it to put a hard budget on memory, to keep small containers off the heap, or to check in a test that code frees what it allocates, allocates nothing, or survives an allocation that fails. Its pools let values name each other without references. A frozen arena shares one version of a value among tasks and frees it, arena and all, with the last handle.

Read the [library guide](README.md) first.

```mk
// verdict: parse
import std.mem
```

## Contents

- [The main pieces](#the-main-pieces)
- [Allocators](#allocators)
- [Choosing an allocator](#choosing-an-allocator)
- [A budget for an arena](#a-budget-for-an-arena)
- [Pools and handles](#pools-and-handles)
- [Frozen arenas](#frozen-arenas)
- [Layout](#layout)
- [Examples](#examples): [a list in a fixed buffer](#a-list-in-a-fixed-buffer), [a heap in a buffer](#a-heap-in-a-buffer), [small on the stack, large on the heap](#small-on-the-stack-large-on-the-heap), [an arena on a budget](#an-arena-on-a-budget), [a limit on the heap](#a-limit-on-the-heap), [count allocations](#count-allocations), [fail every allocation once](#fail-every-allocation-once), [prove a path allocates nothing](#prove-a-path-allocates-nothing), [nodes that name each other](#nodes-that-name-each-other), [a heap pool of linear values](#a-heap-pool-of-linear-values)
- [API](#api)

## The main pieces

| Task | Use |
|---|---|
| Allocate from a buffer you own, a stack array included | `Fixed.New(buf)`, then `Fixed.Alloc()`; `Fixed.Reset` |
| Allocate and free in any order inside a buffer you own | `FixedHeap.New(buf)`, then `FixedHeap.Alloc()`; `FixedHeap.Reset` |
| Use a buffer while requests fit it, then another allocator | `Fallback.New(inner, buf)`, then `Fallback.Alloc()`; `Fallback.Reset` |
| Count bytes and allocations, find leaks | `Counting.New(inner)`, then `Counting.Alloc()`; `Bytes`, `Live`, `Peak` |
| Refuse what would pass a number of live bytes | `Limit.New(inner, max)`, then `Limit.Alloc()`; `Bytes`, `Left` |
| Fail one allocation, or every one from some point on | `Failing.New(inner, at)` or `Failing.NewFrom(inner, at)`, then `Failing.Alloc()`; `Requests`, `Failed` |
| Check that code allocates nothing | `Null()` |
| An allocator over your own functions | `Custom(ctx, table)` with an `AllocTable` (unsafe) |
| Store values under typed handles in an arena, reuse freed slots | `Pool[T]`: `Add`, `Get`, `GetMut`, `GetPair`, `GetManyMut3`, `GetManyMut`, `Free`, `Iter`, `IterMut`, `Sweep` |
| Store plain or linear values under typed handles in an allocator | `HeapPool[T]`: `Add`, `Get`, `GetMut`, `GetPair`, `GetManyMut3`, `GetManyMut`, `Take`, `Replace`, `FreeWith`, `Remove`, `Iter`, `IterMut`, `Sweep`, `SweepWith`, `Free`, `FreeEmpty`, `FreeEach` |
| Share a value built in its own arena among tasks, freed with the last handle | `FrozenArena[Root: Share]`: `New`, `Next`, `Clone`, `With`, `WithView`, `Free`, `HeldBy`, `HeldForSlice` |
| A field's byte offset | `OffsetOf[T]("field")` |
| A prefetch hint | `Prefetch(p, write)` |
| A value of zero bytes, such as a C struct of many fields | `Zeroed[T]()` |

Each allocator gives an `&Alloc` (`Custom` an `Alloc`, which you pass as `&`), which a heap container (`HeapList`, `HeapMap`, `Box`, `HeapPool`, `coll.HeapDeque`, ...) or `Arena.NewIn` takes. `Counting`, `Limit`, `Failing` and `Fallback` take an `&Alloc` themselves, so they stack in any order.

## Allocators

- **`Fixed`** is a bump allocator over a caller's buffer, and never touches the system. An allocation is O(1). Only the last block can be freed, and freeing it gives back the alignment padding before it too. So frees in any last-in, first-out order return the buffer to where it was. The last block also grows in place, so a lone growing list costs no copies. Each block starts on at least an 8-byte boundary, so a block under 8 bytes takes 8, and up to 7 bytes at the start of the buffer go unused. `Reset` frees everything at once; it ends the `Fixed`, so nothing allocated from it can be used after it.
- **`FixedHeap`** is a general-purpose allocator over a caller's buffer, and never touches the system either. Any block can be freed, in any order, and its bytes are used again. An allocation, a resize and a free are each O(1), whatever the buffer holds: a request takes a block from the first list of free blocks that is sure to fit it, found with two bit scans (two-level segregated fit). A freed block merges with the free blocks beside it at once, and a block grows in place into a free block after it.
  - Each block costs 8 bytes besides its own, and its size rounds up to 8 bytes, so a block of 1 to 8 bytes takes 16. A block also keeps 8 bytes that follow it when they are too few to be a block of their own. Each block starts on an 8-byte boundary; alignments up to 2^30 are served.
  - The bookkeeping lives at the start of the buffer: 4 + 68 bytes for the blocks under 128 bytes, and as much again for each doubling of the largest block's size above that, rounded up to 8. That is 416 bytes of a 4 KiB buffer and 960 bytes of a 1 MiB one. Up to 72 bytes at the end of the buffer go unused where more bookkeeping would cost more than they are worth. A longer buffer never has a smaller largest block.
  - A buffer of under 96 bytes from its first 8-byte boundary refuses every request, and a buffer over 16 GiB is used up to 16 GiB.
  - At an alignment of 8 or less, a request of up to 248 bytes is served whenever a free block of its size exists. A larger one is sure to be served when a free block at least one sixteenth larger exists.
  - A request aligned over 8 bytes needs a free block larger than it by the alignment and 8 bytes.
  - A free or a resize of a null pointer, of a pointer outside the buffer or of one off an 8-byte boundary changes nothing, and so does a second free of a block right after the first.
  - `Reset` frees everything at once, as `Fixed.Reset` does.
- **`Fallback`** serves a request from a caller's buffer when it fits there, and from another allocator when it does not. A container that stays small never reaches that allocator, and one that outgrows the buffer still works. The buffer is a `Fixed`: only its last block is freed or grown in place. A block that cannot grow in place is allocated again by its container, as over any allocator: in the buffer if the new size fits there, in the other allocator if not. The old block's bytes come back when it was the buffer's last block, and at `Reset` otherwise. Each block goes back to where it came from, told apart by its address. A zero-byte request goes to the other allocator, as a request for one byte. `Reset` makes the buffer free again.
- **`Counting`** passes every request to another allocator and counts the bytes and allocations live through it, and the most bytes it has seen live. It fails exactly when the inner allocator does. `Live()` of zero at the end of a test means nothing leaked.
- **`Limit`** passes requests to another allocator while the bytes live through it stay within a limit, and refuses the request that would pass it, without asking the inner allocator. It counts the sizes callers asked for, as `Counting` does. Freed bytes are available again at once, whatever the order of the frees, and a resize is charged the difference. It needs no memory of its own.
- **`Failing`** passes requests to another allocator and fails the ones a test picks. It numbers, from zero, the requests that can fail: each allocation and each resize to more bytes. `Failing.New(inner, at)` fails request `at` and no other; `Failing.NewFrom(inner, at)` fails it and every later one, as an exhausted allocator does. A negative `at` fails none. A failed request does not reach the inner allocator. `Requests()` is how many were numbered, and `Failed()` how many failed.
- **`Null()`** fails every request with `OutOfMemory`. Code that runs to the end with it allocated nothing on that run.
- **`Custom(ctx, table)`** makes an `Alloc` over a program's own functions, for an embedder that hands Mk its own heap. Each request is one call of the table's `alloc`, `resize` or `free` entry with `ctx`. `Custom`, and the `Alloc.Bytes` and `FreeBytes` calls that reach the table, are callable only inside `unsafe` (E1101), since the entries are trusted to keep the table's rules. `AllocTable` and `Custom` are Provisional.

The `Alloc()` method of each returns an `&Alloc` that borrows the value, so a container made from it keeps that value in place while it lives. `Counting.New`, `Limit.New`, `Failing.New`, `Failing.NewFrom` and `Fallback.New` borrow `inner`, and `Fixed.New`, `FixedHeap.New` and `Fallback.New` borrow `buf` for writing. So the compiler refuses a read of the buffer while a block is live in it (E0504), and a `Reset` while a container made from the allocator lives (E0501).

No `&Alloc` crosses to another task (E1002), and none of these types is `Share`, so each value serves one task at a time. `Null()` holds no state: any task may call it.

`Counting`, `Limit` and `Failing` also run at compile time, over the allocator of `EvalArena()`. `Fixed`, `FixedHeap` and `Fallback` read their buffer's address, so a compile-time evaluation refuses them (E0901).

## Choosing an allocator

| You have | Use |
|---|---|
| Data that dies together, at the end of a scope or a request | An `Arena` |
| Long-lived data freed piece by piece, on a hosted target | The `Heap` |
| A buffer, and frees in last-in, first-out order or none at all | `Fixed` |
| A buffer, and frees in any order: a kernel's heap, a subsystem on a fixed share of memory, a target with no operating system | `FixedHeap` |
| Containers that are small nearly always, and large now and then | `Fallback` over a stack array, then the `Heap` |
| A budget in bytes, and no wish to set the bytes aside | `Limit` over the `Heap` |
| A test of what a function does when memory runs out | `Failing`, one run per request number |
| A test that a function frees everything | `Counting`, and `Live()` at the end |

A `Fixed` and a `Limit` both bound memory, but not the same amount. A `Fixed` bounds what was ever handed out since the last `Reset`, since it frees only its last block. A `Limit` and a `FixedHeap` bound what is live at one time.

## A budget for an arena

`Arena.NewIn(a)` makes an arena whose chunks, the first included, and its `Sub`s' chunks come from the allocator `a`, and go back to it at `Reset` and `Free`. So a `Limit`, a `Fixed` or a `FixedHeap` under it bounds everything an API that takes `&Arena` puts in the arena, and a `Counting` under it measures it. The example [an arena on a budget](#an-arena-on-a-budget) shows one.

- The arena borrows `a`, and each `Sub` borrows the arena. So the allocator behind `a` is not reset, freed or moved while either lives.
- An `Arena` is not `Send`, so it never calls `a` from another task.
- A `Fixed` gets back only what is freed in last-in, first-out order. An arena that served a value aligned over 8 bytes, or a `Sub` freed before its parent's later chunks, may leave part of the buffer used until `Fixed.Reset`. A `FixedHeap` and a `Limit` get every chunk back, in any order.
- A std API that also uses the process heap says so in its documentation, as [`proc.Run`](proc.md) and a [`sim.Sim`](sim.md) do.

## Pools and handles

`Pool[T]` keeps values in slots in its arena, and `HeapPool[T]` keeps values in slots backed by an explicit `&Alloc`; both track each slot's generation and reuse freed slots. `Add` returns a `Handle[T]`: 8 bytes, plain, `Eq` and `Hash`, with no public fields, naming the slot, its 32-bit generation, and phantom element type `T`. Because `T` is part of the handle type, a `Handle[Foo]` cannot be passed to a `Pool[Bar]` or `HeapPool[Bar]`. Values can store handles to each other where references would tie them to one borrow. Wrap a `Handle[T]` in a one-field struct to keep two handle roles for the same `T` apart.

- A handle whose value was freed or taken gets `none` from `Get`, `GetMut`, `GetPair` and `Take`, and `false` from `Free`, `Remove` and `FreeWith`: never a panic, never another value. A slot whose generation is spent, after 2^32 - 1 reuses, is retired and never reused, so a stale handle never matches again.
- A handle from another pool of the same `T` is refused the same way unless its slot and generation match a live value there. A handle has no room for its pool's identity, so each pool starts its generations at its own base. Between two pools a false match takes about 2^31 reuses of one slot; among the N pools a process has made, the nearest bases are about 2^32 / N apart. A false match is never memory-unsafe, since every value of a pool is a `T`.
- `Pool[T]` lives in its arena, which frees its values unconsumed, so `Pool.Add` refuses a linear `T`, and `Pool.Free` and `Pool.Sweep` drop removed values: each needs a `T` that is not linear (E0701 at the call). Inside a generic function, the bounds must say `T` is not linear, as `T: Plain` does.
- `HeapPool[T]` is linear and follows the library's heap-container rules (code 12 on growth or teardown with another allocator). It frees outgrown slot buffers immediately with `a` on growth, and keeps vacant slots on an intrusive free list inside the slot array so `Remove`, `Take`, `Replace`, `FreeWith`, `Sweep` and `SweepWith` never allocate.
- `HeapPool[T]` stores plain or linear values: `Remove`, `Sweep` and `Free` require a `T` that is not linear (or `T: Free` for `Free`), while `Add`, `Take`, `Replace`, `FreeWith`, `SweepWith`, `FreeEach` and `FreeEmpty` work for any `linear T`.
- `Iter` and `IterMut` visit the live entries in slot order (`IterMut` yields `value: mut T` while holding an exclusive borrow on the pool). `Sweep` and `SweepWith` remove every entry whose `keep` returns false and return how many were removed: the sweep of a mark-and-sweep collector.
- `GetPair` gives two values for writing, and returns `none` when the two handles are equal or stale, never a panic.
- `GetManyMut3` gives three values for writing as `(a, b, c)` in argument order. It returns `none` if any two handles name the same slot or any names no live value in the pool. The result keeps the pool borrowed until its last use. O(1), no allocation.
- `GetManyMut(handles)` takes `[N]Handle[T]` and gives `[N]mut T` in handle order, with the same slot validation and loan as `GetManyMut3`. An empty request returns `some` of an empty array. The duplicate scan is O(N²), with O(N) stack space and no heap or arena allocation.

`Add`, `Get`, `GetMut`, `GetPair`, `Free`, `Take`, `Replace`, `Remove`, `FreeWith` and `Len` are O(1); a whole `Iter` or `IterMut` pass is O(n), and `Sweep` or `SweepWith` is n calls of `keep`, n the slots ever used. `Add` allocates only when the pool grows, doubling its buffer (`Pool` leaves the old buffer in the arena; `HeapPool` frees it immediately with `a`). A failed `Add` changes nothing and leaves the value with the caller. `Pool.Free` and `Pool.Sweep` may allocate in the arena to record a freed slot (retiring it if that fails); `HeapPool` uses its intrusive free list and never allocates on removal.

```mk
// verdict: reject E0701
// Sweep drops what it does not keep, so its values are not linear
import std.fs
import std.mem

Purge(p: mut mem.Pool[fs.File]): int {
    return p.Sweep(fn(h: mem.Handle[fs.File], f: &fs.File): bool { return false }) // <- E0701
}

PurgeAll[T](p: mut mem.Pool[T]): int {
    return p.Sweep(fn(h: mem.Handle[T], x: &T): bool { return false }) // <- E0701
}
```

## Frozen arenas

`FrozenArena[Root: Share]` is a reference-counted box whose value lives in an arena of its own, so the value may hold lists, strings and references between its parts. Three kinds of program need one: a catalog whose every transaction reads one generation while the next is published, a plan cache whose sessions run a cached plan while another task evicts it, and a JIT whose compiled kernel's code range goes back to the code allocator once the last execution that holds it is done.

`New` makes the box, the arena and the first handle, and a build function makes the value in that arena. `Next` makes a new box whose value a build function makes from this one, so each change is a new version. `Clone` makes another handle, and `Free` ends one. The last `Free` frees the arena with the value and returns `true`; every other `Free` returns `false`. The usual shape keeps the current version behind a lock: a reader clones it under the lock and reads it without the lock, a writer swaps in the result of `Next`, and an old version is freed when its last reader is done. So memory stays bounded however many versions are made, and a reader that holds a version sees it whole.

- **Frozen.** After the build, nothing allocates in the arena, and every handle reads the value by `&`. The compiler enforces this: `Root` must be `Share` (E0701 at the type's use otherwise), and the build sees the arena only as an `&Arena`, which is not `Share`, so the value cannot keep it to allocate through after the build, even on one task. A `Share` field still changes through `&`: an atomic such as a kernel's state or a hit counter.
- **Builds.** A build function's type says that its result borrows only its arena (`from a`). One part may point at another (`a: &Arena into a`). The function copies what it keeps out of its inputs into the arena. Through `ctx` it may hand back plain results such as a count, never a borrowed value. A build that fails with its own error makes nothing, and the handle stays as it was.
- **Reads.** There is no `Ref`: a handle holds no loan, so a reference read out of the box could outlive the last `Free`. You read the value only inside `With(side, ctx, f)`, whose callback cannot store what it reads into `ctx`, `side`, a global or a captured local. `WithView(arg, make, side, ctx, f)` passes `f` a plain view that `make` builds from the value and `arg`. A wrapper type uses it to give its callers its own view and still take their literal callbacks: through `With` it could not, since a literal may not call the wrapper's `const` callback (E0705).
- **The last handle.** `Free` returns whether it dropped the last handle, so the caller may then give back what the value named by plain data, such as a code range it copied out through `With`. Exactly one `Free` of a box returns `true`, and by then every other handle's `With` has ended. A `Free` whose answer you do not need is written `_ = h.Free()` (E0209).
- **Rules.** A handle is linear. Every handle is `Send` and `Share`, since `Root` is `Share` and a handle only reads it. `New` and `Next` panic with code 8 on a linear `Root`, since freeing the arena would drop the value unended.
- **Cost.** `New` and `Next` allocate one box and the arena's first chunk on the heap, then run the build. `Clone` and `Free` cost one atomic operation each; the last `Free` also frees the arena. `With` and `WithView` cost nothing beyond their callback.
- **Held memory.** `HeldBy(block)` is what the box and the arena's chunks hold, with `block(size, align)` giving what each allocation of `size` bytes at `align` takes: `size` itself counts the bytes asked, and a module that knows the heap's block sizes passes them, as `websocket.ServerFrame.HeldBytes` does. Every handle gives the same figure, and it never changes, since nothing allocates after the build. `HeldForSlice(n, block)` is the same figure computed before the build, for a value whose build makes one `Slice[u8]` of `n` bytes and nothing else.

```mk
// verdict: ok
import std.mem

struct Names {
    list: []str
}

struct Add {
    name: str
}

const NoNames: []str = []

// First makes the first version, with no names.
First(a: &Arena into a, c: mut Add): OutOfMemory!Names from a {
    _ = c
    return Names(list: NoNames)
}

// Grow copies v's names and c.name into a: the next version borrows only a.
Grow(a: &Arena into a, v: &Names, c: mut Add): OutOfMemory!Names from a {
    var xs := try List[str].WithCapacity(a, v.list.Len() + 1)
    for n in v.list {
        try xs.Push(try a.Dup(n))
    }
    try xs.Push(try a.Dup(c.name))
    return Names(list: xs.Done()[..])
}

// Count reads a version inside With; nothing borrowed leaves the callback.
Count(v: &Names, side: int, n: mut int) *n into n {
    _ = side
    *n = v.list.Len()
}

Versions(sys: &System): OutOfMemory!int {
    var c := Add(name: "orders")
    var cur := try mem.FrozenArena[Names].New[Add, OutOfMemory](sys.heap, mut c, First)
    held := cur.Clone() // a reader keeps the first version
    next := cur.Next[Add, OutOfMemory](mut c, Grow) else {
        _ = held.Free()
        _ = cur.Free()
        fail OutOfMemory
    }
    old := Replace(mut cur, next)
    _ = old.Free() // false: held still has the first version
    var before := 0
    var after := 0
    held.With(0, mut before, Count)
    cur.With(0, mut after, Count)
    last := held.Free() // true: the first version's arena is gone
    _ = cur.Free()
    if !last {
        return 0
    }
    return after - before // 1
}
```

## Layout

`OffsetOf[T]("field")` is the byte offset of a field in `T`'s layout, as a compile-time value. A field `T` lacks is E0901. `Prefetch(p, write)` tells the CPU that `p`'s memory will soon be read, or written; it changes nothing a program can observe. Both are safe, O(1) and allocate nothing.

```mk
// verdict: ok
import std.mem

struct Header {
    tag: u8
    size: u32
    next: u64
}

const NextAt: int = mem.OffsetOf[Header]("next") // a compile-time value

export Main(sys: &System): WriteError!void {
    try sys.Print("size at {s}, next at {n}, {total} bytes\n", (s: mem.OffsetOf[Header]("size"), n: NextAt, total: SizeOf[Header]()))
}
```

```text
$ mk run layout.mk
size at 4, next at 8, 16 bytes
```

`Zeroed[T]()` is a `T` whose bytes are all zero: every integer and float 0, every `bool` false, every raw pointer null, every optional `none`, every `E!T` field or element `ok` of its zero. It fills a record of many fields without naming each one, as C's `= {0}` does, and is the way to start a C import's struct ([C imports](../reference.md#c-imports)). `T` must be [zero-valid](../reference.md#zero-valid-types), or the call is E0701, so it is safe: a `str`, slice, reference, `fn` value or struct with an `invariant` cannot be zero. `T` itself is not an error union (E0701): the zero of an `E!T` is always `ok` of the value type's zero, so zero the value type instead. O(size of `T`); allocates nothing; also at compile time.

```mk
// verdict: ok
import std.mem

struct Window {
    x: i32
    y: i32
    width: i32
    height: i32
    title: [64]u8
    parent: ?u32
    scale: f32
    visible: bool
}

export Main(sys: &System): WriteError!void {
    var w := mem.Zeroed[Window]()
    w.width = 640
    try sys.Print("{w} {h} {v}\n", (w: w.width, h: w.height, v: w.visible))
}
```

```text
$ mk run zeroed.mk
640 0 false
```

An atomic word or a `Cell` of a zero-valid `T` is zero-valid too, and so is a struct or array unique only through them: zero bytes make fresh words, never copies. That is how a global table of atomics starts, which `[e; n]` cannot build, since it copies `e` and an atomic is not Plain (E0408).

```mk
// verdict: ok
import std.atomic
import std.mem

var Claims: [4096]atomic.Atomic[u64] = mem.Zeroed[[4096]atomic.Atomic[u64]]()

export Main(sys: &System): WriteError!void {
    Claims[7].Store(42, atomic.Release)
    a := Claims[7].Load(atomic.Acquire)
    b := Claims[8].Load(atomic.Acquire)
    try sys.Print("{a} {b}\n", (a, b))
}
```

```text
$ mk run claims.mk
42 0
```

## Examples

Each program below runs as written with `mk run`.

### A list in a fixed buffer

```mk
// verdict: ok
import std.mem

export Main(sys: &System): OutOfMemory|WriteError!void {
    var buf: [300]u8 = [0; 300]
    f := mem.Fixed.New(mut buf[..]) // every byte comes from buf
    var xs := HeapList[int].New(f.Alloc())
    onerr xs.Free(f.Alloc())
    for i in 0..100 {
        xs.Push(f.Alloc(), i) else {
            try sys.Print("full after {n} values\n", (n: xs.Len()))
            break
        }
    }
    xs.Free(f.Alloc())
}
```

```text
$ mk run fixed.mk
full after 32 values
```

- The list doubles its capacity as it grows, in place since it is the last block. 32 values take 256 bytes; 64 would take 512, more than the buffer holds.
- A failed `Push` leaves the list as it was, so it is still freed at the end.

### A heap in a buffer

```mk
// verdict: ok
import std.mem

export Main(sys: &System): OutOfMemory|WriteError!void {
    var buf: [4096]u8 = [0; 4096]
    h := mem.FixedHeap.New(mut buf[..]) // every byte comes from buf
    a := h.Alloc()
    var total := 0
    for round in 0..1_000 {
        var m := HeapMap[int, int].New(a)
        onerr m.Free(a)
        for i in 0..50 {
            try m.Set(a, i, i * round)
        }
        total += m.Len()
        m.Free(a) // the next round uses these bytes again
    }
    try sys.Print("{total} entries through 4 KiB\n", (total))
}
```

```text
$ mk run heap.mk
50000 entries through 4 KiB
```

- A map that grows frees its old table, which is not the last block. A `Fixed` keeps those bytes until `Reset` and runs out after a few rounds; a `FixedHeap` uses them again.
- Past the buffer a `Set` fails with `OutOfMemory`, as it does over a `Fixed`.

### Small on the stack, large on the heap

```mk
// verdict: ok
import std.mem

// Squares sums the squares below n, through a list on a.
Squares(a: &Alloc, n: int): OutOfMemory!int {
    var xs := HeapList[int].New(a)
    onerr xs.Free(a)
    for i in 0..n {
        try xs.Push(a, i * i)
    }
    var sum := 0
    for x in xs.Items() {
        sum += x
    }
    xs.Free(a)
    return sum
}

export Main(sys: &System): OutOfMemory|WriteError!void {
    c := mem.Counting.New(sys.heap.Alloc()) // counts what reaches the heap
    var buf: [2048]u8 = [0; 2048]
    b := mem.Fallback.New(c.Alloc(), mut buf[..])
    small := try Squares(b.Alloc(), 100)
    try sys.Print("{small}, with {n} bytes from the heap\n", (small, n: c.Peak()))
    large := try Squares(b.Alloc(), 10_000)
    try sys.Print("{large}, reached the heap: {spilled}\n", (large, spilled: c.Peak() > 0))
}
```

```text
$ mk run fallback.mk
328350, with 0 bytes from the heap
333283335000, reached the heap: true
```

- `Squares` takes an ordinary `&Alloc` and knows nothing of the buffer. A hundred values grow in place inside it; ten thousand start there and move to the heap when they no longer fit.
- The list is the buffer's last block, so its bytes there are freed when it moves out, and the buffer is whole again for the next call.

### An arena on a budget

```mk
// verdict: ok
import std.mem

// Distinct counts the different words of text; its map lives in a.
Distinct(a: &Arena, text: str into a): OutOfMemory!int {
    var seen := Map[str, bool].New(a)
    for w in text.Words() {
        try seen.Set(w, true)
    }
    return seen.Len()
}

export Main(sys: &System): OutOfMemory|WriteError!void {
    var buf: [4096]u8 = [0; 4096]
    f := mem.Fixed.New(mut buf[..])
    var scratch := try Arena.NewIn(f.Alloc()) // every chunk of the arena comes from buf
    onerr scratch.Free()
    n := try Distinct(&scratch, "the cat saw the dog and the bird")
    try sys.Print("{n} distinct words\n", (n))
    scratch.Free()
}
```

```text
$ mk run budget.mk
6 distinct words
```

- `Distinct` takes an ordinary `&Arena` and knows nothing of the budget. Past 4,096 bytes it fails with `OutOfMemory` instead of reaching the heap.

### A limit on the heap

```mk
// verdict: ok
import std.mem

// Collect pushes n values into a list on a and returns how many it held.
Collect(a: &Alloc, n: int): OutOfMemory!int {
    var xs := HeapList[int].New(a)
    onerr xs.Free(a)
    for i in 0..n {
        try xs.Push(a, i)
    }
    held := xs.Len()
    xs.Free(a)
    return held
}

export Main(sys: &System): OutOfMemory|WriteError!void {
    l := mem.Limit.New(sys.heap.Alloc(), 64 * 1024) // at most 64 KiB live at once
    n := try Collect(l.Alloc(), 1_000)
    try sys.Print("{n} values fit, {left} bytes left\n", (n, left: l.Left()))
    _ = Collect(l.Alloc(), 100_000) else {
        try sys.Print("100,000 values pass the limit\n")
    }
    try sys.Print("{b} bytes live at the end\n", (b: l.Bytes()))
}
```

```text
$ mk run limit.mk
1000 values fit, 65536 bytes left
100,000 values pass the limit
0 bytes live at the end
```

- Nothing is set aside: the 64 KiB are a ceiling on what the heap is asked for, not a buffer.
- What the first call freed is available to the second. A growing list holds its old buffer and its new one for a moment, and both count.

### Count allocations

```mk
// verdict: ok
import std.mem

export Main(sys: &System): OutOfMemory|WriteError!void {
    c := mem.Counting.New(sys.heap.Alloc()) // counts what passes through it
    a := c.Alloc()
    x := try Box[i64].New(a, 1)
    onerr x.Free(a)
    y := try Box[i64].New(a, 2)
    onerr y.Free(a)
    try sys.Print("live {l}, bytes {b}\n", (l: c.Live(), b: c.Bytes()))
    x.Free(a)
    y.Free(a)
    try sys.Print("live {l}, bytes {b}, peak {p}\n", (l: c.Live(), b: c.Bytes(), p: c.Peak()))
}
```

```text
$ mk run count.mk
live 2, bytes 16
live 0, bytes 0, peak 16
```

- `Bytes` counts the sizes callers asked for, not what the inner allocator rounded them up to.
- A negative `Live` means something freed through the `Counting` a block it did not allocate.

### Fail every allocation once

```mk
// verdict: ok
import std.mem

// Build fills a map and a list on a. A failure half-way must free both.
Build(a: &Alloc): OutOfMemory!int {
    var names := TextMap[int].New(a)
    onerr names.Free(a)
    var ids := HeapList[int].New(a)
    onerr ids.Free(a)
    words := ["ant", "bee", "cat", "dog", "eel", "fox"]
    for i in 0..6 {
        _ = try names.Ensure(a, words[i], i)
        try ids.Push(a, i)
    }
    n := names.Len() + ids.Len()
    names.Free(a)
    ids.Free(a)
    return n
}

export Main(sys: &System): WriteError!void {
    c := mem.Counting.New(sys.heap.Alloc())
    var at := 0
    var failed := 0
    var leaked := 0
    for at < 1_000 {
        f := mem.Failing.New(c.Alloc(), at) // fails request number at, and no other
        _ = Build(f.Alloc()) else {
            failed += 1
        }
        leaked += c.Live()
        if f.Failed() == 0 {
            break // the run made only at requests: each has now failed once
        }
        at += 1
    }
    try sys.Print("{at} requests, {failed} runs failed, {leaked} blocks leaked\n", (at, failed, leaked))
}
```

```text
$ mk run failing.mk
11 requests, 10 runs failed, 0 blocks leaked
```

- Each run fails one request more than the last, so every `try` of `Build` that allocates takes its error path once. The `Counting` beneath shows that each path freed what it had.
- One run did not fail though its request did: a list that cannot grow in place allocates a new buffer instead, so a refused resize is not an error.
- `Failing.NewFrom` fails every request from `at` on. Use it to check the paths that run after memory is gone, which must not allocate.

### Prove a path allocates nothing

```mk
// verdict: ok
import std.mem

// Sum adds xs up and allocates nothing.
Sum(a: &Alloc, xs: []int): OutOfMemory!int {
    var total := 0
    for x in xs {
        total += x
    }
    return total
}

// Evens collects the even values of xs in a list, so it allocates.
Evens(a: &Alloc, xs: []int): OutOfMemory!int {
    var even := HeapList[int].New(a)
    onerr even.Free(a)
    for x in xs {
        if x % 2 == 0 {
            try even.Push(a, x)
        }
    }
    n := even.Len()
    even.Free(a)
    return n
}

export Main(sys: &System): OutOfMemory|WriteError!void {
    xs := [3, 1, 2]
    n := try Sum(mem.Null(), xs[..]) // it succeeded, so Sum allocated nothing
    try sys.Print("sum {n}\n", (n))
    _ = Evens(mem.Null(), xs[..]) else {
        try sys.Print("Evens allocates\n")
    }
}
```

```text
$ mk run null.mk
sum 6
Evens allocates
```

- `Null` proves something about one run: a path that allocates only on some inputs passes on the others.

### Nodes that name each other

```mk
// verdict: ok
import std.mem

struct Node {
    name: str
    next: ?mem.Handle[Node] // a typed handle, not a reference, so nodes can name each other
}

export Main(sys: &System): OutOfMemory|WriteError!void {
    var p := mem.Pool[Node].New(sys.arena)
    b := try p.Add(Node(name: "b", next: none))
    a := try p.Add(Node(name: "a", next: some(b)))
    if n := p.Get(a) {
        if nb := n.next {
            try sys.Print("a -> {name}\n", (name: p.Get(nb).Must().name))
        }
    }
    _ = p.Free(b)
    try sys.Print("b after Free: {gone}, Free again: {again}\n", (gone: p.Get(b).IsNone(), again: p.Free(b)))
    c := try p.Add(Node(name: "c", next: none)) // reuses b's slot
    try sys.Print("old b names c: {same}, live: {n}\n", (same: p.Get(b).IsSome(), n: p.Len()))
    dropped := p.Sweep(fn(h: mem.Handle[Node], n: &Node): bool { return n.name != "c" })
    try sys.Print("swept {d}, live: {n}\n", (d: dropped, n: p.Len()))
    _ = c
}
```

```text
$ mk run pool.mk
a -> b
b after Free: true, Free again: false
old b names c: false, live: 2
swept 1, live: 1
```

- `Add` puts a value in the slot freed last, so `c` takes `b`'s slot with a new generation, and the old handle `b` still gets `none`.
- `Sweep` keeps the values for which `keep` returns true and frees the rest.

### A heap pool of linear values

```mk
// verdict: ok
import std.mem

export Main(sys: &System): OutOfMemory|WriteError!void {
    a := sys.heap.Alloc()
    var pool := mem.HeapPool[HeapText].New(a)
    defer pool.Free(a) // frees any remaining HeapText, then the slot buffer

    var doc := HeapText.New(a)
    onerr doc.Free(a)
    try doc.Push(a, "hello")
    h := try pool.Add(a, doc)

    for (handle: id, value: t) in pool.IterMut() {
        _ = id
        try t.Push(a, " world")
    }

    var replacement := HeapText.New(a)
    onerr replacement.Free(a)
    try replacement.Push(a, "updated")
    (ok: replaced, value: prev) := pool.Replace(h, replacement)
    onerr prev.Free(a)
    try sys.Print("replaced={r}, was={s}\n", (r: replaced, s: prev.Str()))
    prev.Free(a)

    if text := pool.Take(h) {
        onerr text.Free(a)
        try sys.Print("taken={s}, live={n}\n", (s: text.Str(), n: pool.Len()))
        text.Free(a)
    }
}
```

```text
$ mk run heappool.mk
replaced=true, was=hello world
taken=updated, live=0
```

- `Replace` swaps in the new value when `h` is live and always returns an owned linear value (the displaced entry on `ok: true`, or your input back on `ok: false`) so it is consumed on both paths.
- `Take` extracts the value and pushes the slot onto the intrusive free list without allocating.

## API

<!-- api:begin -->
Stability: Stable.

### `AllocTable`

```
export struct AllocTable
```

A table of a program's own allocator functions, which Custom calls:
alloc(ctx, n, align) returns a block or null, resize(ctx, p, old, new,
align) resizes in place or returns false, and free(ctx, p, n, align)
frees. Build one with `mem.AllocTable(alloc: ..., resize: ..., free:
...)`. Provisional, as Custom is.

Fields:

- `alloc: fn(*u8, int, int): *u8`: alloc(ctx, size, align) returns a block, or null on failure.
- `resize: fn(*u8, *u8, int, int, int): bool`: resize(ctx, p, old, new, align) grows or shrinks the block in place, or
  returns false.
- `free: fn(*u8, *u8, int, int)`: free(ctx, p, size, align) gives the block back.

### `AsBytes`

```
export AsBytes[T](p: &T): []u8 from p
```

- Flows: The result borrows from p.

A read-only byte view of p. T must be bool, char, a number, void, an
array of such types, or an unpadded plain struct (or record) with no
references, raw pointers or interior mutability (E0701 otherwise).
O(1); allocates nothing.

### `Completion`

```
export enum Completion[T, E]
```

The three mutually exclusive ways a delayed operation can finish.
Each payload has its own type and can itself be linear.

Variants:

- `Success(value: T)`
- `Failure(reason: E)`
- `Canceled`

### `Counting`

```
export mut view struct Counting
```

An allocator that passes every request to another and counts the bytes
and allocations live through it, and the peak.

### `Counting.Alloc`

```
export Counting.Alloc(&self): &Alloc from self
```

- Flows: The result borrows from self.

The allocator that counts and passes each request on to inner; it
fails exactly when inner does. O(1) per request on top of inner's.

### `Counting.Bytes`

```
export Counting.Bytes(&self): int
```

The bytes allocated through self and not freed: the sizes callers
asked for, not what inner rounded them up to. O(1).

### `Counting.Live`

```
export Counting.Live(&self): int
```

The allocations made through self and not freed. Zero at the end of a
test means nothing leaked; a negative count means something freed
through self a block that self did not allocate. O(1).

### `Counting.New`

```
export Counting.New(inner: &Alloc): Counting
```

- Flows: The result borrows from inner.

A Counting over inner, with every count zero. The result borrows inner.
O(1); allocates nothing.

### `Counting.Peak`

```
export Counting.Peak(&self): int
```

The most Bytes() has been since New. O(1).

### `Custom`

```
export Custom(ctx: *u8, table: &AllocTable): Alloc from table
```

- Flows: The result borrows from table.

An Alloc whose every request is one call of an entry of table, with
ctx. table must outlive the Alloc and every block it hands out.
Callable only inside unsafe (E1101), since the entries are trusted to
keep the table's rules. O(1); allocates nothing.

### `DomainHandle`

```
export struct DomainHandle[D, T]
```

A slot and generation in domain D. D consumes no space.

### `DomainPool`

```
export view struct DomainPool[D, T: Plain]
```

A Pool whose handles also name a domain. Use distinct empty structs for
D to keep two tables of the same element type apart at compile time.
Pools sharing D have Pool's usual runtime generation checks.

### `DomainPool.Add`

```
export DomainPool[D, T].Add(mut self, value: T into self): OutOfMemory!DomainHandle[D, T]
```

- Errors: OutOfMemory

Inserts a value. Amortized O(1), allocating when the slots grow.

### `DomainPool.Free`

```
export DomainPool[D, T].Free(mut self, h: DomainHandle[D, T]): bool
```

Releases a live slot. Amortized O(1), allocating when the free list grows.

### `DomainPool.Get`

```
export DomainPool[D, T].Get(&self, h: DomainHandle[D, T]): ?&T
```

- Flows: The result borrows from self.

Borrows a live value, or none for a stale handle. O(1).

### `DomainPool.GetMut`

```
export DomainPool[D, T].GetMut(mut self, h: DomainHandle[D, T]): ?mut T
```

- Flows: The result borrows from self.

Mutably borrows a live value, or none for a stale handle. O(1).

### `DomainPool.Len`

```
export nosuspend noalloc DomainPool.Len(&self): int
```

Number of live slots. O(1).

### `DomainPool.New`

```
export DomainPool[D, T].New(a: &Arena): DomainPool[D, T]
```

- Flows: The result borrows from a.

Creates an empty pool. O(1), no allocation.

### `Failing`

```
export mut view struct Failing
```

An allocator that passes requests to another and fails the ones a test
picks by number, to drive code down its OutOfMemory paths.

### `Failing.Alloc`

```
export Failing.Alloc(&self): &Alloc from self
```

- Flows: The result borrows from self.

The allocator that fails the picked requests with OutOfMemory, without
asking inner, and passes every other one on. A free, and a resize to
the same or fewer bytes, is never failed and never counted. O(1) per
request on top of inner's.

### `Failing.Failed`

```
export Failing.Failed(&self): int
```

The requests self failed. Zero after a run means the run made no
request with the number picked, so a loop over request numbers stops
there. O(1).

### `Failing.New`

```
export Failing.New(inner: &Alloc, at: int): Failing
```

- Flows: The result borrows from inner.

A Failing over inner that fails exactly one request: the one numbered
at, counting from zero the allocations and the resizes to more bytes
made through it. A negative at fails none. The result borrows inner.
O(1); allocates nothing.

### `Failing.NewFrom`

```
export Failing.NewFrom(inner: &Alloc, at: int): Failing
```

- Flows: The result borrows from inner.

A Failing over inner that fails the request numbered at and every one
after it, as an exhausted allocator does. A negative at fails none. The
result borrows inner. O(1); allocates nothing.

### `Failing.Requests`

```
export Failing.Requests(&self): int
```

The requests made through self that could have failed: the allocations
and the resizes to more bytes, the failed ones included. O(1).

### `Fallback`

```
export mut view struct Fallback
```

An allocator that serves a request from a caller's buffer when it fits
there, and from another allocator when it does not. A container that
stays small then never reaches that allocator, and one that outgrows
the buffer still works.

The buffer is a Fixed: only its last block is freed or grown in place.
A block that cannot grow in place is allocated again by its container,
in the buffer if it fits there and in the other allocator if not.

### `Fallback.Alloc`

```
export Fallback.Alloc(&self): &Alloc from self
```

- Flows: The result borrows from self.

The allocator that tries the buffer first and inner second; it fails
with OutOfMemory only when inner does. A block goes back to where it
came from, whichever that was. A zero-byte request goes to inner, as
a request for one byte. O(1) per request on top of inner's.

### `Fallback.New`

```
export Fallback.New(inner: &Alloc, buf: mut []u8): Fallback from inner, buf
```

- Flows: The result borrows from inner and buf.

A Fallback that serves from buf first, then from inner. inner stays
borrowed, and buf borrowed (mut), for as long as the Fallback and
anything allocated from it lives. As for Fixed.New, up to 7 bytes in
front of buf's first 8-byte boundary are never handed out. O(1);
allocates nothing.

### `Fallback.Reset`

```
export Fallback.Reset(mut self) ends self
```

- Flows: Ends every borrow of self.

Makes the whole buffer free again. It ends self, so nothing allocated
from self can be used after it; what came from the other allocator was
freed there by then. O(1).

### `Fixed`

```
export mut view struct Fixed
```

A bump allocator over a caller's buffer, which never touches the
system: an allocation is O(1), the last block grows and frees in place,
and Reset frees everything at once.

Only the last block can be freed, and freeing it gives back the
alignment padding before it too, so frees in any last-in, first-out
order return the buffer to where it was. Each block starts on at least
an 8-byte boundary, so a block under 8 bytes takes 8. Alignments up to
2^30 are served; a larger one fails.

### `Fixed.Alloc`

```
export Fixed.Alloc(&self): &Alloc from self
```

- Flows: The result borrows from self.

The allocator that hands out self's buffer; a request it cannot fit
fails with OutOfMemory. A container made from it borrows self. O(1).

### `Fixed.New`

```
export Fixed.New(buf: mut []u8): Fixed
```

- Flows: The result borrows from buf.

A Fixed over buf, which stays borrowed (mut) for as long as the Fixed
and anything allocated from it lives. Up to 7 bytes in front of buf's
first 8-byte boundary are never handed out; a buf with no such boundary
(fewer than 8 bytes, or an empty one at an odd address) refuses every
request. O(1); allocates nothing.

### `Fixed.Reset`

```
export Fixed.Reset(mut self) ends self
```

- Flows: Ends every borrow of self.

Makes the whole buffer free again. It ends self, so nothing allocated
from self can be used after it. O(1).

### `FixedHeap`

```
export mut view struct FixedHeap
```

A general-purpose allocator over a caller's buffer, which never touches
the system: any block can be freed, in any order, and its bytes are
used again. An allocation, a resize and a free are each O(1), whatever
the buffer holds.

A freed block merges with the free blocks beside it at once, and a
block grows in place into a free block after it. Each block costs 8
bytes besides its own, rounded up to 8, and starts on an 8-byte
boundary; alignments up to 2^30 are served. The bookkeeping lives at
the start of the buffer: 416 bytes of a 4 KiB buffer, 960 of a 1 MiB
one. A buffer over 16 GiB is used up to 16 GiB.

### `FixedHeap.Alloc`

```
export FixedHeap.Alloc(&self): &Alloc from self
```

- Flows: The result borrows from self.

The allocator that hands out self's buffer; a request it cannot fit
fails with OutOfMemory. A container made from it borrows self. O(1).

### `FixedHeap.New`

```
export FixedHeap.New(buf: mut []u8): FixedHeap
```

- Flows: The result borrows from buf.

A FixedHeap over buf, which stays borrowed (mut) for as long as the
FixedHeap and anything allocated from it lives. Up to 7 bytes in front
of buf's first 8-byte boundary are never handed out, and the
bookkeeping takes the start of what follows; a buf too small for it
and one block (under 96 bytes from that boundary) refuses every
request. O(1) besides clearing the bookkeeping; allocates nothing.

### `FixedHeap.Reset`

```
export FixedHeap.Reset(mut self) ends self
```

- Flows: Ends every borrow of self.

Makes the whole buffer free again. It ends self, so nothing allocated
from self can be used after it. O(1) besides clearing the bookkeeping.

### `FrozenArena`

```
export linear struct FrozenArena[Root: Share]
```

A handle on a value of type Root built in an arena of its own, in a
reference-counted box on the heap: a snapshot many tasks read, such as
a catalog generation, a cached plan or a compiled kernel, whose strings
and slices live in that arena. Frozen: the arena takes no allocation
after the build, and every handle reads the same value only inside
With, by `&`. The compiler enforces it: Root must be Share (E0701 at the
type's use otherwise), and the build sees the arena only as an &Arena,
which is not Share, so the value cannot keep it to allocate in the
arena after the build. What is Share may still change
through `&`: an atomic field such as a kernel's state or a hit counter.
The box, the arena and the value live until the last handle is freed;
the next version of the value is a new box (Next), so a reader keeps
the version it holds.

Linear: end each handle with Free, which reports whether it was the
last. Every handle is Send and Share, since Root is Share. A handle holds
no loan: the box is on the process heap, which is static, and the value
borrows only the box's arena, so a handle is not a view. Root may not
be linear: New and Next panic with code 8, since the last Free drops
the value with its arena. A cycle of handles leaks, with no safety
consequence.

### `FrozenArena.Clone`

```
export FrozenArena[Root].Clone(&self): FrozenArena[Root]
```

One more handle on the same box. The count's overflow panics with code
1. The count's change orders nothing: the new handle comes from a live
one, which already keeps the box alive. Not a cancellation point. O(1);
allocates nothing.

### `FrozenArena.Free`

```
export FrozenArena[Root].Free(self): bool
```

Ends this handle and returns whether it was the last. The last handle
drops the value, returns the arena's chunks to the heap, frees the box
and returns true; any other handle only lowers the count and returns
false. Exactly one Free of a box returns true. Each Free is a release of
its handle's uses of the value, and the last one an acquire of them
all, so when Free returns true every other handle's With has ended: the
caller may then give back what the value named by plain data (a code
range it copied out through With). O(the arena's chunks) for the last
handle, O(1) for any other; allocates nothing.

### `FrozenArena.HeldBy`

```
export FrozenArena[Root].HeldBy(&self, block: fn(int, int): int): int
```

What the box and its arena hold, as block gives it for each of their
allocations from the bytes asked of the heap and the alignment: the box
(its count, the Heap's address, the arena and the value), then every
chunk of the arena (4 KiB or more each). With block(size, align) =
size it is the bytes asked; a module that knows the heap's block sizes
passes them (std.websocket's ServerFrame.HeldBytes), so a queue bounded
by memory charges what a handle keeps alive. Every handle on the box
gives the same figure, and it never changes: nothing allocates in the
arena after the build, and no block is resized. O(the arena's chunks);
allocates nothing.

### `FrozenArena.HeldForSlice`

```
export FrozenArena[Root].HeldForSlice(n: int, block: fn(int, int): int): int
```

What HeldBy(block) gives, computed before anything is allocated, for a
box whose build makes one Slice[u8] of n bytes in its arena and nothing
else (an encoded message, a frame), on a hosted target: the box, the
arena's first chunk, and when the slice does not fit there the chunk it
takes. For a bound checked before the value is built. O(1); allocates
nothing.

### `FrozenArena.New`

```
export FrozenArena[Root].New[C, E](h: &Heap, ctx: mut C, const build: fn(a: &Arena into a, ctx: mut C): E!Root from a): E|OutOfMemory!FrozenArena[Root]
```

- Errors: E, OutOfMemory

A first handle on a new box whose value build makes, from ctx, in a new
arena on h. build's result may borrow only that arena (and static
data): it copies what it keeps out of ctx into the arena, where one
part may point at another (`a: &Arena into a`: a list of strs). build
may also write results into ctx, but only values that hold no loan (a
count, a verdict): its type declares no `into` ctx. Fails with build's
error, or OutOfMemory when h refuses the box or the arena's first
chunk; then everything New took is given back. Write C and E in
brackets: `New[Seed, OutOfMemory](h, mut seed, Build)`. A linear Root
panics with code 8. O(1) plus build; allocates one box in h, the
arena's chunks, and what build puts in the arena.

### `FrozenArena.Next`

```
export FrozenArena[Root].Next[C, E](&self, ctx: mut C, const build: fn(a: &Arena into a, v: &Root, ctx: mut C): E!Root from a): E|OutOfMemory!FrozenArena[Root]
```

- Errors: E, OutOfMemory

A first handle on a new box, on the same heap as this one, whose value
build makes from this handle's value and ctx: a copy-on-write successor
(the next catalog generation). build reads the value as a parameter and
its result may borrow only the new arena, so it copies what it keeps;
what it writes into ctx holds no loan, as for New. It may fail with its
own error E (a change the value refuses), and then nothing is made.
This handle is unchanged. Failures and costs are New's; write C and E
in brackets.

### `FrozenArena.With`

```
export FrozenArena[Root].With[S, C](&self, side: S, ctx: mut C, const f: fn(v: &Root, side: S, ctx: mut C) *ctx into ctx) *ctx into ctx
```

- Flows: What ctx points at may be written back into ctx.

Calls f(value, side, ctx): the one way to read the frozen value. f gets
the value as a parameter, so nothing it reads there (at any depth: a str
or slice inside it lives in this box's arena) can leave f: f has no
result and may store into ctx only what ctx already reaches
(`*ctx into ctx`), so it copies what it found into ctx, into an arena
ctx holds when it is text. side is passed through for f to read and not
keep: a wrapper's own fields (a callback it forwards to, another
handle's value), which wrapping ctx would make look stored into ctx.
The handle stays borrowed while f runs. O(1) besides f; allocates
nothing.

### `FrozenArena.WithView`

```
export FrozenArena[Root].WithView[A, U: Plain, S, C](&self, arg: A, const make: fn(v: &Root, arg: A): U from v, arg, side: S, ctx: mut C, const f: fn(u: &U, side: S, ctx: mut C) *ctx into ctx) *ctx into ctx
```

- Flows: What ctx points at may be written back into ctx.

Calls f(make(value, arg), side, ctx): With for a wrapper that hands its
callers a view of the value rather than the value itself (a snapshot of
one branch of a catalog generation, built from the generation and the
branch). make builds the view from the value and arg, and its result
may borrow both; f gets it by reference, as With's f gets the value, so
nothing read through it leaves f. make and f are const, so the wrapper
can take its own f as const and pass it on: a caller of the wrapper may
then give a literal that reads its locals. With cannot do this: its
callback would have to call the wrapper's const f, and a literal may
neither read a const fn parameter nor be given one as a value (E0705).
O(1) besides make and f; allocates nothing.

### `Handle`

```
export struct Handle[T]
```

The name of a value in a Pool or HeapPool of T: 8 bytes, plain, Eq and
Hash, with no public fields. It holds a slot index, that slot's 32-bit
generation, and the element type T as a phantom type parameter.

### `HeapPool`

```
export linear view struct HeapPool[T]
```

A generational slot pool backed by an explicit heap Alloc.

Shares Handle[T] and generation-base conventions with Pool[T], frees
outgrown slot buffers immediately on growth, and keeps vacant slots on an
intrusive free list so Take, FreeWith, Remove and Sweep never allocate.
Linear: end it with Free, FreeEmpty or FreeEach.

### `HeapPool.Add`

```
export HeapPool[T].Add(mut self, a: &Alloc, x: T into self): OutOfMemory!Handle[T]
```

- Errors: OutOfMemory

Stores x and returns its Handle[T], reusing the most recently freed slot
or allocating at the end. Outgrown slot buffers are freed immediately with
a. An a other than the pool's allocator panics (code 12). Fails with
OutOfMemory without consuming x when allocation fails or 2^32 - 1 slots
are reached. Amortized O(1).

### `HeapPool.FreeEach`

```
export HeapPool[T].FreeEach(self, a: &Alloc, const release: fn(T))
```

Removes every live value in slot order, passes each to release, and frees
the slot buffer with a. Panics (code 12) when a is not the pool's
allocator. O(n).

### `HeapPool.FreeEmpty`

```
export HeapPool[T].FreeEmpty(self, a: &Alloc)
```

Frees the slot buffer of an empty pool with a. Panics (code 12) when a is
not the pool's allocator, or (code 11) when live values remain. O(1).

### `HeapPool.FreeWith`

```
export HeapPool[T].FreeWith(mut self, h: Handle[T], const release: fn(T)): bool
```

Removes h's value and passes it to release, making its handles stale and
returning true; false when h names no live value. Works for linear T. O(1).

### `HeapPool.Get`

```
export HeapPool[T].Get(&self, h: Handle[T]): ?&T
```

- Flows: The result borrows from self.

The value h names; none for a stale, foreign or out-of-range handle,
never a panic. O(1).

### `HeapPool.GetManyMut`

```
export HeapPool[T].GetManyMut[const N: int](mut self, handles: [N]Handle[T]): ?[N]mut T from self
```

- Flows: The result borrows from self.

Lends the values in handle order. Returns none on repeated slots or
handles that name no live value, and some of an empty array for N = 0.
O(N^2) duplicate scan, O(N) stack space, no heap or arena allocation.

### `HeapPool.GetManyMut3`

```
export HeapPool[T].GetManyMut3(mut self, h: Handle[T], k: Handle[T], m: Handle[T]): ?(a: mut T, b: mut T, c: mut T) from self
```

- Flows: The result borrows from self.

The values of h, k and m, writable in argument order. Returns none if
two handles name the same slot or any names no live value of this pool.
O(1); allocates nothing.

### `HeapPool.GetMut`

```
export HeapPool[T].GetMut(mut self, h: Handle[T]): ?mut T
```

- Flows: The result borrows from self.

The value h names, to update in place; none as Get. O(1).

### `HeapPool.GetPair`

```
export HeapPool[T].GetPair(mut self, h: Handle[T], k: Handle[T]): ?(a: mut T, b: mut T) from self
```

- Flows: The result borrows from self.

The values of h and k, both writable; none when h and k name the same
slot or either names no live value of this pool, never a panic. O(1).

### `HeapPool.Iter`

```
export HeapPool[T].Iter(&self): HeapPoolIter[T] from self
```

- Flows: The result borrows from self.

Iterates the live values in slot order. O(1); a whole pass is O(n), n
the slots ever used. Allocates nothing.

### `HeapPool.IterMut`

```
export HeapPool[T].IterMut(mut self): HeapPoolIterMut[T] from self
```

- Flows: The result borrows from self.

Iterates the live values in slot order with mutable references. O(1); a
whole pass is O(n), n the slots ever used. Allocates nothing.

### `HeapPool.Len`

```
export HeapPool[T].Len(&self): int
```

The number of live values. O(1).

### `HeapPool.New`

```
export HeapPool[T].New(a: &Alloc): HeapPool[T]
```

- Flows: The result borrows from a.

An empty heap pool whose allocations use a. A later Add or Free with a
different allocator panics (code 12). O(1); allocates nothing until Add.

### `HeapPool.Remove`

```
export HeapPool[T].Remove(mut self, h: Handle[T]): bool
```

Drops h's value, makes its handles stale and returns true; false when h
names no live value. T may not be linear (E0701 at the call; use Take or
FreeWith for linear values). O(1).

### `HeapPool.Replace`

```
export HeapPool[T].Replace(mut self, h: Handle[T], x: T into self): (ok: bool, value: T)
```

- Flows: The result borrows from h and x. The result borrows what self refers to; self is free after the call.

Exchanges h's live value with x, returning `(ok: true, value: old)` on a
live handle or `(ok: false, value: x)` unchanged when stale so linear
values are never dropped. O(1).

### `HeapPool.Sweep`

```
export HeapPool[T].Sweep(mut self, const keep: fn(Handle[T], &T): bool): int
```

Drops every live value whose keep returns false and returns the count
dropped. T may not be linear (E0701 at the call; use SweepWith for
linear values). n calls of keep, n the slots ever used.

### `HeapPool.SweepWith`

```
export HeapPool[T].SweepWith(mut self, const keep: fn(Handle[T], &T): bool, const release: fn(T)): int
```

Removes every live value whose keep returns false, hands each removed value
to release, and returns the count removed. Works for linear T. n calls of
keep, n the slots ever used.

### `HeapPool.Take`

```
export HeapPool[T].Take(mut self, h: Handle[T]): ?T
```

- Flows: The result borrows from h. The result borrows what self refers to; self is free after the call.

Removes h's value from the pool, makes its handles stale and returns it;
none when h names no live value. Works for linear T without dropping. O(1).

### `HeapPoolIter`

```
export view struct HeapPoolIter[T]
```

A shared iterator over the live values of a HeapPool with their handles,
in slot order; made by HeapPool.Iter.

### `HeapPoolIter.Next`

```
export HeapPoolIter[T].Next(mut self): ?(handle: Handle[T], value: &T) from self.pool
```

- Flows: The result borrows what self.pool refers to; self is free after the call.

The next live value and its handle, or none after the last. O(1)
amortized; scanning gaps is O(n).

### `HeapPoolIterMut`

```
export view struct HeapPoolIterMut[T]
```

A mutable iterator over the live values of a HeapPool with their handles,
in slot order; made by HeapPool.IterMut. Hands out each live value once as
`mut T`.

### `HeapPoolIterMut.Next`

```
export HeapPoolIterMut[T].Next(mut self): ?(handle: Handle[T], value: mut T) from self.pool
```

- Flows: The result borrows what self.pool refers to; self is free after the call.

The next live value as `mut T` and its handle, or none after the last.

### `Limit`

```
export mut view struct Limit
```

An allocator that passes requests to another while the bytes live
through it stay within a limit, and refuses the request that would
pass it.

### `Limit.Alloc`

```
export Limit.Alloc(&self): &Alloc from self
```

- Flows: The result borrows from self.

The allocator that passes each request on to inner unless it would
take Bytes() past the limit: then it fails with OutOfMemory and inner
is not asked. It also fails whenever inner does. O(1) per request on
top of inner's.

### `Limit.Bytes`

```
export Limit.Bytes(&self): int
```

The bytes allocated through self and not freed: the sizes callers
asked for, not what inner rounded them up to. O(1).

### `Limit.Left`

```
export Limit.Left(&self): int
```

The bytes a request may still take: the limit less Bytes(). O(1).

### `Limit.New`

```
export Limit.New(inner: &Alloc, max: int): Limit
```

- Flows: The result borrows from inner.

A Limit of max bytes over inner, with nothing counted yet; a max below
zero is zero, which refuses every request of one byte or more. The
result borrows inner. O(1); allocates nothing.

### `Null`

```
export Null(): &Alloc
```

An allocator on which every request fails with OutOfMemory. Code that
runs to the end with it allocated nothing on that run. O(1).

### `OffsetOf`

```
export OffsetOf[T](field: str): int
```

The byte offset of the field named field in T's layout, as a
compile-time value; a field T lacks is E0901. It allocates nothing.

### `Outcome`

```
export linear struct Outcome[T, E]
```

A completion that must be collected once, even if its payload is plain.

### `Outcome.New`

```
export nosuspend noalloc Outcome.New(result: Completion[T, E]): Outcome[T, E] from result
```

- Flows: The result borrows from result.

Transfers the completion into an owner. O(1), no allocation.

### `Outcome.Take`

```
export nosuspend noalloc Outcome.Take(self): Completion[T, E] from self
```

- Flows: The result borrows from self.

Consumes the owner and transfers its payload to the caller. O(1).

### `Pool`

```
export view struct Pool[T]
```

Values of T in slots of an arena, each named by a Handle that goes
stale when its value is freed. A freed slot is reused with a new
generation, so a stale handle gets none, never another value.

A handle carries no pool identity, so each pool starts its generations
at its own base. Another pool's handle is refused unless its slot and
generation match a live value here: between two pools that takes about
2^31 reuses of one slot, and among the N pools a process made the
nearest bases are about 2^32 / N apart. A false match is never
memory-unsafe, since every value of a pool is a T.

### `Pool.Add`

```
export Pool[T].Add(mut self, x: T into self): OutOfMemory!Handle[T]
```

- Errors: OutOfMemory

Stores x and returns its handle: in the slot freed last when there is
one, else in a new slot at the end. Fails with OutOfMemory when the
arena cannot grow the pool or the pool holds 2^32 - 1 slots; then
nothing changed and the caller keeps x. Amortized O(1); a growth
doubles the buffer in the arena, which keeps the old one. T may not be
linear (E0701 at the call; in a generic function the bounds must say so,
as T: Plain does): the arena frees the pool's values unconsumed.

### `Pool.Free`

```
export Pool[T].Free(mut self, h: Handle[T]): bool
```

Drops h's value, makes every handle to it stale and returns true;
false, with nothing changed, for a handle that names no live value of
this pool. T may not be linear (E0701 at the call; in a generic
function, bound T by Plain). The slot is reused by a later Add, unless
its generation is spent after 2^32 - 1 reuses: then it is retired, so
a stale handle never matches again. When the arena cannot record the
free slot, the slot is retired too, so Free never fails. O(1).

### `Pool.Get`

```
export Pool[T].Get(&self, h: Handle[T]): ?&T
```

- Flows: The result borrows from self.

The value h names; none for a stale, foreign or out-of-range handle,
never a panic. O(1).

### `Pool.GetManyMut`

```
export Pool[T].GetManyMut[const N: int](mut self, handles: [N]Handle[T]): ?[N]mut T from self
```

- Flows: The result borrows from self.

Lends the values in handle order. Returns none on repeated slots or
handles that name no live value, and some of an empty array for N = 0.
O(N^2) duplicate scan, O(N) stack space, no heap or arena allocation.

### `Pool.GetManyMut3`

```
export Pool[T].GetManyMut3(mut self, h: Handle[T], k: Handle[T], m: Handle[T]): ?(a: mut T, b: mut T, c: mut T) from self
```

- Flows: The result borrows from self.

The values of h, k and m, writable in argument order. Returns none if
two handles name the same slot or any names no live value of this pool.
O(1); allocates nothing.

### `Pool.GetMut`

```
export Pool[T].GetMut(mut self, h: Handle[T]): ?mut T
```

- Flows: The result borrows from self.

The value h names, to update in place; none as Get. O(1).

### `Pool.GetPair`

```
export Pool[T].GetPair(mut self, h: Handle[T], k: Handle[T]): ?(a: mut T, b: mut T) from self
```

- Flows: The result borrows from self.

The values of h and k, both writable; none when h and k name the same
slot or either names no live value of this pool, never a panic. O(1).

### `Pool.Iter`

```
export Pool[T].Iter(&self): PoolIter[T] from self
```

- Flows: The result borrows from self.

Iterates the live values in slot order. O(1); a whole pass is O(n), n
the slots ever used. It allocates nothing.

### `Pool.IterMut`

```
export Pool[T].IterMut(mut self): PoolIterMut[T] from self
```

- Flows: The result borrows from self.

Iterates the live values in slot order with mutable references. O(1); a
whole pass is O(n), n the slots ever used. Allocates nothing.

### `Pool.Len`

```
export nosuspend noalloc noblock nopanic nocallback nocollect Pool.Len(&self): int
```

The number of live values. O(1).

### `Pool.New`

```
export Pool[T].New(a: &Arena): Pool[T]
```

- Flows: The result borrows from a.

An empty pool in a. O(1); allocates nothing until the first Add.

### `Pool.Sweep`

```
export Pool[T].Sweep(mut self, const keep: fn(Handle[T], &T): bool): int
```

Drops every live value whose keep returns false, as Free does, so its
handles go stale, and returns how many it dropped: the sweep of a
mark-and-sweep collector. keep may capture locals. T may not be linear
(E0701 at the call). n calls of keep, n the slots ever used.

### `PoolIter`

```
export view struct PoolIter[T]
```

The live values of a pool with their handles, in slot order; made by
Pool.Iter.

### `PoolIter.Next`

```
export PoolIter[T].Next(mut self): ?(handle: Handle[T], value: &T) from self.pool
```

- Flows: The result borrows what self.pool refers to; self is free after the call.

The next live value and its handle, or none after the last.

### `PoolIterMut`

```
export view struct PoolIterMut[T]
```

A mutable iterator over the live values of a pool with their handles, in
slot order; made by Pool.IterMut. Hands out each live value once as `mut T`.

### `PoolIterMut.Next`

```
export PoolIterMut[T].Next(mut self): ?(handle: Handle[T], value: mut T) from self.pool
```

- Flows: The result borrows what self.pool refers to; self is free after the call.

The next live value as `mut T` and its handle, or none after the last.

### `Prefetch`

```
export Prefetch[T](p: &T, write: bool)
```

A hint that p's memory will soon be read, or written when write is
true; it changes nothing a program can observe. O(1); allocates
nothing.

### `SliceAsBytes`

```
export SliceAsBytes[T](xs: []T): []u8 from xs
```

- Flows: The result borrows from xs.

A read-only byte view of xs's elements in order. T must satisfy the same
layout and plainness rules as AsBytes (E0701 otherwise). O(1); allocates
nothing.

### `Zeroed`

```
export Zeroed[T](): T
```

A T whose bytes are all zero: every integer and float 0, every bool
false, every raw pointer null, every optional none. T must be zero-valid
and not an error union (E0701 otherwise): a C import's struct of any
size, an atomic word or Cell of a zero-valid T, or an array or struct
of such parts, so it starts a global table of atomics. O(size of T);
allocates nothing.

<!-- api:end -->
