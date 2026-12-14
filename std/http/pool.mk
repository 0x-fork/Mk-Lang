// Why: a client that reconnects for every request pays a handshake each
// time; kept-alive connections (RFC 9112 9.3) must be shared between tasks
// without one task's long read blocking the others.
//
// What: Slot and SlotState, the table of slots inside the Client (NewSlots,
// SlotAt, FreeSlots), Client.Claim, which takes a slot for an origin, and
// Release.
//
// How: pool_lock serializes claims. A task owns the slot from the
// busy store in Claim or ClaimIdle until Release clears it. The slot
// stays in place while the Exchange's Line points to it (mem_slot.mk).
// A request that finds every slot busy opens its own connection and
// closes it when the Exchange ends.

import std.net
import std.raw
import std.time

// MaxSlots is the number of inline connection slots inside Client.
const MaxSlots = 16

// MaxPoolSlots caps the total number of pooled HTTP/1.1 connections a Client
// may configure (via idle_connections or max_idle_total).
const MaxPoolSlots = 4096

// SlotState is a slot's connection, its origin, and when it went idle.
struct SlotState {
    conn: ?net.Conn
    key: Origin
    since: ?time.Instant
}

// Slot is one pooled connection. busy is 1 while a task owns the slot.
// The owner's Store(0) publishes its changes to the next claimant's
// Load under pool_lock. Release takes the pool lock only when it has
// to count other idle connections for a per-origin limit.
// has_conn and key_hash mirror st.conn.IsSome() and OriginHash(&st.key) so
// Claim and ReleaseTo skip empty and mismatched slots without locking st.
struct Slot {
    busy: raw.Atomic[u32]
    has_conn: raw.Atomic[u32]
    key_hash: raw.Atomic[u64]
    st: Mutex[SlotState]
}

// Pair is two of a kind: the slot table is Pair nested four deep.
struct Pair[T] {
    a: T
    b: T
}

NewSlot(): Slot {
    return Slot(busy: raw.Atomic[u32].New(0), has_conn: raw.Atomic[u32].New(0), key_hash: raw.Atomic[u64].New(0), st: Mutex[SlotState].New(SlotState(conn: none, key: Origin(b: [0; 280], n: -1), since: none)))
}

NewSlots2(): Pair[Slot] {
    return Pair[Slot](a: NewSlot(), b: NewSlot())
}

NewSlots4(): Pair[Pair[Slot]] {
    return Pair[Pair[Slot]](a: NewSlots2(), b: NewSlots2())
}

NewSlots8(): Pair[Pair[Pair[Slot]]] {
    return Pair[Pair[Pair[Slot]]](a: NewSlots4(), b: NewSlots4())
}

// NewSlots is an empty table of MaxSlots slots.
NewSlots(): Pair[Pair[Pair[Pair[Slot]]]] {
    return Pair[Pair[Pair[Pair[Slot]]]](a: NewSlots8(), b: NewSlots8())
}

// SlotAt is slot i of the table, i in 0..MaxSlots.
SlotAt(p: &Pair[Pair[Pair[Pair[Slot]]]], i: int): &Slot from p {
    q := if i & 8 == 0 { &p.a } else { &p.b }
    r := if i & 4 == 0 { &q.a } else { &q.b }
    s := if i & 2 == 0 { &r.a } else { &r.b }
    return if i & 1 == 0 { &s.a } else { &s.b }
}

// FreeSlot releases a slot's connection without speaking to the peer.
FreeSlot(s: Slot) {
    Slot(busy: _, has_conn: _, key_hash: _, st) := s
    SlotState(conn, key: _, since: _) := st.Into()
    DropConn(conn)
}

FreeSlots2(p: Pair[Slot]) {
    Pair(a, b) := p
    FreeSlot(a)
    FreeSlot(b)
}

FreeSlots4(p: Pair[Pair[Slot]]) {
    Pair(a, b) := p
    FreeSlots2(a)
    FreeSlots2(b)
}

FreeSlots8(p: Pair[Pair[Pair[Slot]]]) {
    Pair(a, b) := p
    FreeSlots4(a)
    FreeSlots4(b)
}

// FreeSlots releases every slot of the table.
FreeSlots(p: Pair[Pair[Pair[Pair[Slot]]]]) {
    Pair(a, b) := p
    FreeSlots8(a)
    FreeSlots8(b)
}

// Claim is a slot a request took: its index (-1 when every slot is busy)
// and whether it holds an idle connection of the request's origin.
struct Claim {
    slot: int
    reused: bool
}

// PoolTotal is the configured total pool capacity, clamped to 0..MaxPoolSlots.
Client.PoolTotal(&self): int {
    raw_total := if self.limits.max_idle_total > 0 { self.limits.max_idle_total } else { self.limits.idle_connections }
    if raw_total <= 0 {
        return 0
    }
    return if raw_total > MaxPoolSlots { MaxPoolSlots } else { raw_total }
}

// PoolPerOrigin is the configured per-origin idle cap, clamped to 0..total.
Client.PoolPerOrigin(&self, total: int): int {
    po := self.limits.max_idle_per_origin
    if po <= 0 || po > total {
        return total
    }
    return po
}

// LoadedSlotCount is the number of slots currently addressable without
// allocating extra storage.
Client.LoadedSlotCount(&self): int {
    total := self.PoolTotal()
    if total <= MaxSlots {
        return total
    }
    es := self.extra_slots.Load()
    if raw.IsNull(es) {
        return MaxSlots
    }
    avail := MaxSlots + ExtraSlotLen(es)
    return if total < avail { total } else { avail }
}

// ActiveSlotCount ensures the extra slab is allocated when the configured pool
// exceeds MaxSlots, falling back to MaxSlots on OutOfMemory.
Client.ActiveSlotCount(&self): int {
    total := self.PoolTotal()
    if total <= MaxSlots {
        return total
    }
    var es := self.extra_slots.Load()
    if raw.IsNull(es) {
        want := total - MaxSlots
        slab := AllocExtraSlots(self.heap.Alloc(), want) else {
            return MaxSlots
        }
        if self.extra_slots.Cas(raw.Null[SlotSlab](), slab) {
            es = slab
        } else {
            FreeExtraSlots(self.heap.Alloc(), slab)
            es = self.extra_slots.Load()
        }
    }
    if raw.IsNull(es) {
        return MaxSlots
    }
    avail := MaxSlots + ExtraSlotLen(es)
    return if total < avail { total } else { avail }
}

// PoolSlotAt returns slot i (0..ActiveSlotCount) of the client's pool.
Client.PoolSlotAt(&self, i: int): &Slot from self {
    if i < MaxSlots {
        return SlotAt(&self.slots, i)
    }
    return ExtraSlotAt(self, self.extra_slots.Load(), i - MaxSlots)
}

// OriginHash computes a fast 64-bit FNV-1a hash of an Origin key for O(1)
// mismatch filtering in Claim and ReleaseTo.
const OriginFnvOffset: u64 = 14695981039346656037
const OriginFnvPrime: u64 = 1099511628211

OriginHash(k: &Origin): u64 {
    if k.n <= 0 {
        return 0
    }
    var h := OriginFnvOffset
    for i in 0..k.n {
        h = (h ^ u64(k.b[i])) *% OriginFnvPrime
    }
    return h
}

// Claim takes a slot for key: an idle connection of key's origin when one
// is there, not idle past the limit, and reuse is asked, else an empty
// slot, else the first idle slot of another origin (or of key's own when
// reuse is not asked), emptied; -1 when every slot is busy. Idle connections
// past the limit are closed when inspected.
Client.Claim(&self, io: Io, key: Origin, reuse: bool): Claim {
    n := self.ActiveSlotCount()
    if key.n < 0 || n <= 0 {
        return Claim(slot: -1, reused: false)
    }
    kh := OriginHash(&key)
    now := time.Now(io)
    pg := self.pool_lock.Lock(io.NoCancel()) else {
        Panic("http.Client: a NoCancel lock was cancelled")
    }
    hw := int(self.high_water.Load())
    scan := if hw < n { hw } else { n }
    var empty := -1
    var other := -1
    for i in 0..scan {
        s := self.PoolSlotAt(i)
        if s.busy.Load() != 0 {
            continue
        }
        if s.has_conn.Load() == 0 {
            if empty < 0 {
                empty = i
            }
            continue
        }
        if reuse && s.key_hash.Load() == kh {
            var g := s.st.Lock(io.NoCancel()) else {
                Panic("http.Client: a NoCancel lock was cancelled")
            }
            st := g.Mut()
            if st.conn.IsSome() {
                var stale := true
                if t := st.since {
                    stale = now.Since(t).Nanos() >= self.limits.idle.Nanos()
                }
                if stale {
                    DropConn(Replace(mut st.conn, none))
                    s.has_conn.Store(0)
                }
            }
            has := st.conn.IsSome()
            mine := has && OriginEq(&st.key, &key)
            g.Unlock()
            if mine {
                s.busy.Store(1)
                pg.Unlock()
                return Claim(slot: i, reused: true)
            }
            if !has && empty < 0 {
                empty = i
            } else if has && other < 0 {
                other = i
            }
        } else if other < 0 {
            other = i
        }
    }
    if empty < 0 && scan < n {
        empty = scan
    }
    if empty >= 0 {
        if empty + 1 > hw {
            self.high_water.Store(Trunc[u32](empty + 1))
        }
        self.PoolSlotAt(empty).busy.Store(1)
        pg.Unlock()
        return Claim(slot: empty, reused: false)
    }
    if other >= 0 {
        s := self.PoolSlotAt(other)
        {
            var g := s.st.Lock(io.NoCancel()) else {
                Panic("http.Client: a NoCancel lock was cancelled")
            }
            defer g.Unlock()
            DropConn(Replace(mut g.Mut().conn, none))
            s.has_conn.Store(0)
        }
        s.busy.Store(1)
        pg.Unlock()
        return Claim(slot: other, reused: false)
    }
    pg.Unlock()
    return Claim(slot: -1, reused: false)
}

// ClaimIdle takes the slot of an idle connection of key's origin, not idle
// past the limit, and returns its index, or -1 with no slot taken. With
// HTTP/2 on, such a connection is one whose server chose http/1.1 by ALPN,
// so it is used before a new connection is dialled.
Client.ClaimIdle(&self, io: Io, key: Origin): int {
    n := self.LoadedSlotCount()
    if key.n < 0 || n <= 0 {
        return -1
    }
    kh := OriginHash(&key)
    now := time.Now(io)
    pg := self.pool_lock.Lock(io.NoCancel()) else {
        Panic("http.Client: a NoCancel lock was cancelled")
    }
    hw := int(self.high_water.Load())
    scan := if hw < n { hw } else { n }
    for i in 0..scan {
        s := self.PoolSlotAt(i)
        if s.busy.Load() != 0 || s.has_conn.Load() == 0 || s.key_hash.Load() != kh {
            continue
        }
        mine: bool
        {
            g := s.st.Lock(io.NoCancel()) else {
                Panic("http.Client: a NoCancel lock was cancelled")
            }
            defer g.Unlock()
            st := g.Ref()
            var fresh := false
            if t := st.since {
                fresh = now.Since(t).Nanos() < self.limits.idle.Nanos()
            }
            mine = fresh && st.conn.IsSome() && OriginEq(&st.key, &key)
        }
        if mine {
            s.busy.Store(1)
            pg.Unlock()
            return i
        }
    }
    pg.Unlock()
    return -1
}

// Release ends a request's hold on slot s without checking per-origin caps
// (used on discard/abandon paths or when keep is false).
Release(s: &Slot, io: Io, keep: bool): ?net.Conn {
    out: ?net.Conn
    {
        var g := s.st.Lock(io.NoCancel()) else {
            Panic("http.Client: a NoCancel lock was cancelled")
        }
        defer g.Unlock()
        st := g.Mut()
        kept := keep && st.conn.IsSome()
        if kept {
            st.since = some(time.Now(io))
            s.has_conn.Store(1)
        } else {
            s.has_conn.Store(0)
        }
        out = if kept { none } else { Replace(mut st.conn, none) }
    }
    s.busy.Store(0)
    return out
}

// ReleaseTo ends a request's hold on slot s in client c, enforcing
// max_idle_per_origin when keeping the connection for reuse.
ReleaseTo(c: &Client, s: &Slot, io: Io, keep: bool): ?net.Conn {
    if !keep {
        return Release(s, io, false)
    }
    total := c.PoolTotal()
    per_origin := c.PoolPerOrigin(total)
    if per_origin > 0 && per_origin >= total {
        // No per-origin sub-cap: release directly without acquiring pool_lock.
        return Release(s, io, true)
    }
    now := time.Now(io)
    pg := c.pool_lock.Lock(io.NoCancel()) else {
        Panic("http.Client: a NoCancel lock was cancelled")
    }
    g0 := s.st.Lock(io.NoCancel()) else {
        Panic("http.Client: a NoCancel lock was cancelled")
    }
    has := g0.Ref().conn.IsSome()
    key := g0.Ref().key
    g0.Unlock()
    var allow_keep := has
    if allow_keep {
        if per_origin <= 0 {
            allow_keep = false
        } else if per_origin < total {
            kh := OriginHash(&key)
            n := c.LoadedSlotCount()
            hw := int(c.high_water.Load())
            scan := if hw < n { hw } else { n }
            var same_idle := 0
            for i in 0..scan {
                sj := c.PoolSlotAt(i)
                if raw.Same(raw.Of(sj), raw.Of(s)) || sj.busy.Load() != 0 || sj.has_conn.Load() == 0 || sj.key_hash.Load() != kh {
                    continue
                }
                var gj := sj.st.Lock(io.NoCancel()) else {
                    Panic("http.Client: a NoCancel lock was cancelled")
                }
                stj := gj.Mut()
                if stj.conn.IsSome() {
                    var stale := true
                    if t := stj.since {
                        stale = now.Since(t).Nanos() >= c.limits.idle.Nanos()
                    }
                    if stale {
                        DropConn(Replace(mut stj.conn, none))
                        sj.has_conn.Store(0)
                    } else if OriginEq(&stj.key, &key) {
                        same_idle += 1
                    }
                }
                gj.Unlock()
            }
            if same_idle >= per_origin {
                allow_keep = false
            }
        }
    }
    out: ?net.Conn
    {
        var g1 := s.st.Lock(io.NoCancel()) else {
            Panic("http.Client: a NoCancel lock was cancelled")
        }
        defer g1.Unlock()
        st1 := g1.Mut()
        kept := allow_keep && st1.conn.IsSome()
        if kept {
            st1.since = some(now)
            s.has_conn.Store(1)
        } else {
            s.has_conn.Store(0)
        }
        out = if kept { none } else { Replace(mut st1.conn, none) }
    }
    s.busy.Store(0)
    pg.Unlock()
    return out
}
