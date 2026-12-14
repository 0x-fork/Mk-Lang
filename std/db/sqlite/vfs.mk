// Why: sqlite is built SQLITE_OS_OTHER, with no OS layer of its own, so
// that all file I/O, locking, WAL shared memory, clocks, sleeps and
// randomness route through Mk's explicit Io rather than a C runtime; this
// file is that VFS layer.
//
// What: the "mk" VFS: the sqlite3_vfs callbacks (VOpen, VDelete, VAccess,
// VFullPathname, VRandomness, VSleep, VCurrentTime, VCurrentTimeInt64,
// VGetLastError), the version-2 sqlite3_io_methods file callbacks (FClose,
// FRead, FWrite, FTruncate, FSync, FFileSize, FLock, FUnlock,
// FCheckReservedLock, FFileControl, FSectorSize, FDeviceCharacteristics),
// the world-scoped Inode table (FindInode, DropInode, CleanName) and
// sqlite3_os_init / sqlite3_os_end. WAL shared-memory callbacks live in shm.mk.
//
// How: every VFS operation resolves the active Io via ActiveIo (or f.io) and
// routes every effect through std.core's IoTable and std.rt's call entries.
// On native Ios, sqlite calls run on runtime.Blocking pool threads so file
// syscalls execute synchronously off the M:N carriers without stalling tasks.
// Under std.sim, every read, write, sync, truncate, stat, remove, random
// draw, wall clock read and sleep executes deterministically on the simulated
// world, giving genuine crash-recovery parity across simulated power cuts.
//
// Locks and WAL shared memory live on per-file Inode records keyed by
// (WorldKey(io), CleanName(path)) and protected by fine-grained rt.Lock
// spinlocks, so distinct connections execute concurrently under
// SQLITE_THREADSAFE=2 and each Sim run (and Sim.Restart) starts with a clean
// lock and WAL-index namespace.

import c.sqlite3
import std.core
import std.raw
import std.rt
import std.sys

// Result codes this VFS returns (sqlite3.h).
const Ok: i32 = 0
const ErrorCode: i32 = 1
const BusyCode: i32 = 5
const NoMem: i32 = 7
const NotFound: i32 = 12
const Full: i32 = 13
const CantOpen: i32 = 14
const MisuseCode: i32 = 21
const IoErrRead: i32 = 266
const IoErrShortRead: i32 = 522
const IoErrWrite: i32 = 778
const IoErrFsync: i32 = 1034
const IoErrDirFsync: i32 = 1290
const IoErrTruncate: i32 = 1546
const IoErrFstat: i32 = 1802
const IoErrDelete: i32 = 2570
const IoErrAccess: i32 = 3338
const IoErrShmOpen: i32 = 4618
const IoErrShmLock: i32 = 5130
const IoErrShmMap: i32 = 5386

// Open flags (sqlite3.h SQLITE_OPEN_*).
const OpenReadOnlyFlag: i32 = 0x0000_0001
const OpenReadWrite: i32 = 0x0000_0002
const OpenCreate: i32 = 0x0000_0004
const OpenDeleteOnClose: i32 = 0x0000_0008
const OpenExclusive: i32 = 0x0000_0010
const OpenMainJournal: i32 = 0x0000_0800
const OpenSuperJournal: i32 = 0x0000_4000
const OpenWal: i32 = 0x0008_0000

// Sync flags (sqlite3.h SQLITE_SYNC_*) and SyncParent outcomes.
const SyncDataOnly: i32 = 0x0010
const SyncParentOk: int = 0
const SyncParentSkip: int = 1
const SyncParentFail: int = 2

// Lock levels (sqlite3.h SQLITE_LOCK_*).
const NoLock: i32 = 0
const SharedLock: i32 = 1
const ReservedLock: i32 = 2
const PendingLock: i32 = 3
const ExclusiveLock: i32 = 4

// File control opcodes handled by FFileControl (sqlite3.h SQLITE_FCNTL_*).
const FcntlLockState: i32 = 1
const FcntlHasMoved: i32 = 20

// Device capability bits reported by FDeviceCharacteristics (sqlite3.h SQLITE_IOCAP_*).
const IocapUndeletableWhenOpen: i32 = 0x0800
const IocapPowersafeOverwrite: i32 = 0x1000
const IocapSubpageRead: i32 = 0x8000

// VFS sizing, permission, ASCII path and time conversion constants.
const VfsVersion: i32 = 2
const IoMethodsVersion: i32 = 2
const MaxPath: i32 = 1024
const SectorBytes: i32 = 4096
const VfsNameBytes: int = 8
const DefaultFilePerm: u32 = 0o644
const PtrAlign: int = 8
const Slash: u8 = 47
const Backslash: u8 = 92
const Dot: u8 = 46
const Colon: u8 = 58
const Question: u8 = 63
const AsciiLowerBit: u8 = 0x20
const AsciiLowerA: u8 = 97
const AsciiLowerZ: u8 = 122
const AsciiM: u8 = 109
const AsciiK: u8 = 107
const NanosPerMicro: i64 = 1_000
const NanosPerMilli: i64 = 1_000_000
const MillisPerDay: f64 = 86_400_000.0
const JulianUnixEpochMs: i64 = 210_866_760_000_000

// File is the sqlite3_file subclass: C's pMethods first, null when not open.
// io is the connection's Io captured at xOpen as fallback if ActiveIo is absent.
struct File {
    methods: *IoMethods
    handle: uint
    inode: *Inode
    name: *u8
    io: Io
    lock: i32
    shm_shared: u16
    shm_excl: u16
    readonly: bool
    journal: bool
    dirsync: bool
    delete_on_close: bool
    shm_open: bool
}

// Inode is one record of the world-scoped lock and WAL shared-memory table.
// The cleaned path's len bytes follow the record in the same heap block.
struct Inode {
    next: *Inode
    lock_word: u32
    refs: i32
    shared: i32
    level: i32
    world_table: uint
    world_flags: uint
    shm_refs: i32
    shm_count: i32
    shm_size: int
    shm_regions: **u8
    shm_locks: [ShmNLock]i32
    // The file's size as this process last set or read it (vfssize.mk), under lock_word.
    size: i64
    size_gen: u64
    size_known: bool
    len: int
}

// IoMethods is sqlite3_io_methods, version 2 (supports WAL shared memory).
struct IoMethods {
    version: i32
    close: fn(*File): i32
    read: fn(*File, *u8, i32, i64): i32
    write: fn(*File, *u8, i32, i64): i32
    truncate: fn(*File, i64): i32
    sync: fn(*File, i32): i32
    file_size: fn(*File, *i64): i32
    lock: fn(*File, i32): i32
    unlock: fn(*File, i32): i32
    check_reserved_lock: fn(*File, *i32): i32
    file_control: fn(*File, i32, *void): i32
    sector_size: fn(*File): i32
    device_characteristics: fn(*File): i32
    shm_map: ?fn(*File, i32, i32, i32, **u8): i32
    shm_lock: ?fn(*File, i32, i32, i32): i32
    shm_barrier: ?fn(*File)
    shm_unmap: ?fn(*File, i32): i32
    fetch: ?fn(*File): i32
    unfetch: ?fn(*File): i32
}

// Vfs is sqlite3_vfs, version 2. app_data points at the IoMethods.
struct Vfs {
    version: i32
    sz_os_file: i32
    mx_pathname: i32
    next: *Vfs
    name: *u8
    app_data: *IoMethods
    open: fn(*Vfs, *u8, *File, i32, *i32): i32
    delete: fn(*Vfs, *u8, i32): i32
    access: fn(*Vfs, *u8, i32, *i32): i32
    full_pathname: fn(*Vfs, *u8, i32, *u8): i32
    dl_open: ?fn(*Vfs): *void
    dl_error: ?fn(*Vfs)
    dl_sym: ?fn(*Vfs): *void
    dl_close: ?fn(*Vfs)
    randomness: fn(*Vfs, i32, *u8): i32
    sleep: fn(*Vfs, i32): i32
    current_time: fn(*Vfs, *f64): i32
    get_last_error: fn(*Vfs, i32, *u8): i32
    current_time_int64: fn(*Vfs, *i64): i32
    set_system_call: ?fn(*Vfs): i32
    get_system_call: ?fn(*Vfs): *void
    next_system_call: ?fn(*Vfs): *u8
}

// InodeLockWord returns the atomic lock word of inode n.
InodeLockWord(n: *Inode): &raw.Atomic[u32] {
    unsafe "n is a live Inode; lock_word has raw.Atomic[u32] layout" {
        return &*raw.PtrCast[u32, raw.Atomic[u32]](raw.Of(&(*n).lock_word))
    }
}

// VfsIo resolves the Io for a sqlite3_vfs callback: the active call's Io, or
// the native Io if SQLite invoked the callback outside a call scope.
VfsIo(): Io {
    if io := ActiveIo() {
        return io
    }
    return rt.NativeIo()
}

// FileIo resolves the Io for a sqlite3_io_methods callback: the active call's
// Io if present (preserving cancellation/Sim token), else the File's open Io.
FileIo(f: *File): Io {
    if io := ActiveIo() {
        return io
    }
    unsafe "f is an open File" {
        return (*f).io
    }
}

// CStr views a NUL-terminated name as str; none when it is not UTF-8.
CStr(p: *u8): ?str {
    var n := 0
    unsafe "sqlite passes NUL-terminated names" {
        for raw.Read(raw.Offset(p, n)) != 0 {
            n += 1
        }
        s := str.From(raw.Slice(p, n)) else {
            return none
        }
        return some(s)
    }
}

// OpenMode maps SQLite xOpen flags to core.IoOpenOptions flags.
OpenMode(flags: i32, journal: bool): u32 {
    if (flags & OpenReadWrite) != 0 {
        var opt := core.IoOpenOptions | core.IoOpenRead | core.IoOpenWrite | (DefaultFilePerm << core.IoOpenPermShift)
        if (flags & OpenCreate) != 0 {
            opt = opt | core.IoOpenCreate
            if (flags & OpenExclusive) != 0 {
                opt = opt | core.IoOpenExclusive
            } else if journal {
                opt = opt | core.IoOpenTruncate
            }
        }
        return opt
    }
    return core.IoOpenOptions | core.IoOpenRead
}

// VOpen is xOpen: opens the file strictly through the active Io and binds its
// world-scoped Inode for file and WAL shared-memory locking.
VOpen(vfs: *Vfs, name: *u8, f: *File, flags: i32, out: *i32): i32 {
    io := VfsIo()
    unsafe "sqlite passes its own vfs, a zeroed file of sz_os_file bytes and out or null" {
        (*f).methods = raw.Null[IoMethods]()
        if raw.IsNull(name) {
            return CantOpen
        }
        p := CStr(name) else {
            return CantOpen
        }
        journal := (flags & (OpenMainJournal | OpenSuperJournal)) != 0
        wal := (flags & OpenWal) != 0
        create := (flags & OpenCreate) != 0
        opt := OpenMode(flags, journal)
        node := FindInode(io, name, p.Len())
        if raw.IsNull(node) {
            return NoMem
        }
        var got := flags
        var r := core.IoOpen(io, p, opt)
        if (flags & OpenReadWrite) != 0 && (flags & OpenExclusive) == 0 && r.err == core.SysErr.Denied {
            r = core.IoOpen(io, p, core.IoOpenOptions | core.IoOpenRead)
            got = (flags & ~(OpenReadWrite | OpenCreate)) | OpenReadOnlyFlag
        }
        if r.err != core.SysErr.None {
            DropInode(node)
            return CantOpen
        }
        if (opt & core.IoOpenTruncate) != 0 {
            ForgetSize(node)
        }
        (*f).handle = Trunc[uint](r.value)
        (*f).inode = node
        (*f).name = name
        (*f).io = io
        (*f).lock = NoLock
        (*f).shm_shared = 0
        (*f).shm_excl = 0
        (*f).readonly = (got & OpenReadOnlyFlag) != 0
        (*f).journal = journal
        // Sync the parent directory on first xSync after creating a journal or
        // WAL file on Unix or under std.sim (Windows needs no directory sync).
        (*f).dirsync = (Target.os == core.Os.Linux || Target.os == core.Os.Macos || !core.IsNative(io)) && (journal || wal) && create
        (*f).delete_on_close = (flags & OpenDeleteOnClose) != 0
        (*f).shm_open = false
        (*f).methods = (*vfs).app_data
        if !raw.IsNull(out) {
            raw.Write(out, got)
        }
        return Ok
    }
}

// VDelete is xDelete: removes the file via Io and syncs the parent directory
// when sync_dir is requested on Unix or under std.sim.
VDelete(vfs: *Vfs, name: *u8, sync_dir: i32): i32 {
    io := VfsIo()
    p := CStr(name) else {
        return IoErrDelete
    }
    r := core.IoRemove(io, p)
    ForgetPathSize(io, name, p.Len())
    if r.err != core.SysErr.None && r.err != core.SysErr.NotFound {
        return IoErrDelete
    }
    if (sync_dir & 1) != 0 && (Target.os == core.Os.Linux || Target.os == core.Os.Macos || !core.IsNative(io)) {
        if SyncParent(io, p) == SyncParentFail {
            return IoErrDirFsync
        }
    }
    return Ok
}

// DirectOsHandle returns the underlying OS handle when io is native, the
// caller is already running off-task (such as on a blocking pool thread), and
// the handle is synchronous. Under std.sim or on a task stack, returns false.
DirectOsHandle(f: *File, io: Io): (ok: bool, os: uint) {
    if !core.IsNative(io) || !raw.IsNull(rt.CurrentSlot()) {
        return (ok: false, os: 0)
    }
    unsafe "f is an open File whose handle is a live HandleRec" {
        r := rt.Rec((*f).handle)
        if !(*r).async {
            return (ok: true, os: (*r).os)
        }
    }
    return (ok: false, os: 0)
}

// SyncParent syncs the directory holding p through rt.DirSync(io, ...) or
// sys.SyncDir directly when already executing off-task on native Io:
// SyncParentOk synced, SyncParentSkip directory skipped/not found,
// SyncParentFail fsync or Io failure.
SyncParent(io: Io, p: str): int {
    win := Target.os == core.Os.Windows && core.IsNative(io)
    var i := p.Len() - 1
    for i >= 0 && !IsSep(p.Byte(i), win) {
        i -= 1
    }
    var dir := "."
    if i == 0 {
        dir = "/"
    } else if i > 0 {
        dir = p[0..i]
    }
    if core.IsNative(io) && raw.IsNull(rt.CurrentSlot()) {
        rs := sys.SyncDir(dir.AsBytes())
        if rs.err == core.SysErr.None {
            return SyncParentOk
        }
        if rs.err == core.SysErr.NotFound || rs.err == core.SysErr.Denied || rs.err == core.SysErr.Unsupported {
            return SyncParentSkip
        }
        return SyncParentFail
    }
    r := rt.DirSync(io, dir.AsBytes())
    if r.err == core.SysErr.None {
        return SyncParentOk
    }
    if r.err == core.SysErr.NotFound || r.err == core.SysErr.Denied || r.err == core.SysErr.Unsupported {
        return SyncParentSkip
    }
    return SyncParentFail
}

// VAccess is xAccess: checks file existence through core.IoStat(io, ...).
VAccess(vfs: *Vfs, name: *u8, flags: i32, out: *i32): i32 {
    io := VfsIo()
    unsafe "out is sqlite's" {
        p := CStr(name) else {
            raw.Write(out, 0)
            return Ok
        }
        var st := core.IoStat(kind: 0, size: 0, modified: 0)
        r := core.IoStatPath(io, p, mut st)
        if r.err == core.SysErr.None {
            raw.Write(out, 1)
            return Ok
        }
        if r.err == core.SysErr.NotFound || r.err == core.SysErr.NotDirectory || r.err == core.SysErr.InvalidPath {
            raw.Write(out, 0)
            return Ok
        }
        raw.Write(out, 0)
        return IoErrAccess
    }
}

// VFullPathname is xFullPathname: cleans the path via CleanName.
VFullPathname(vfs: *Vfs, name: *u8, n: i32, out: *u8): i32 {
    io := VfsIo()
    win := Target.os == core.Os.Windows && core.IsNative(io)
    unsafe "name is NUL-terminated and out holds n bytes" {
        var len := 0
        for raw.Read(raw.Offset(name, len)) != 0 {
            len += 1
        }
        if len + 1 > int(n) {
            return CantOpen
        }
        o := CleanName(raw.Slice(name, len), raw.SliceMut(out, len), win)
        raw.Write(raw.Offset(out, o), 0)
    }
    return Ok
}

// IsSep reports whether x separates path components: '/', and '\' on Windows.
IsSep(x: u8, win: bool): bool {
    return x == Slash || (win && x == Backslash)
}

// IsLetter reports whether x is an ASCII letter.
IsLetter(x: u8): bool {
    return (x | AsciiLowerBit) >= AsciiLowerA && (x | AsciiLowerBit) <= AsciiLowerZ
}

// CleanName drops "." components and repeated separators, normalizing Windows
// separators to '\' on native Windows while preserving roots and "..".
CleanName(s: []u8, d: mut []u8, win: bool): int {
    n := s.Len()
    if n == 0 {
        return 0
    }
    sep := if win { Backslash } else { Slash }
    if win && n >= 4 && IsSep(s[0], win) && IsSep(s[1], win) && (s[2] == Question || s[2] == Dot) && IsSep(s[3], win) {
        for k in 0..n {
            d[k] = s[k]
        }
        return n
    }
    var i := 0
    var o := 0
    if win && n >= 2 && s[1] == Colon && IsLetter(s[0]) {
        d[0] = s[0]
        d[1] = Colon
        i = 2
        o = 2
    }
    if i < n && IsSep(s[i], win) {
        d[o] = sep
        o += 1
        i += 1
        if win && o == 1 && i < n && IsSep(s[i], win) {
            d[o] = sep
            o += 1
            i += 1
        }
    }
    start := o
    for i < n {
        if IsSep(s[i], win) {
            i += 1
            continue
        }
        var j := i
        for j < n && !IsSep(s[j], win) {
            j += 1
        }
        if j - i != 1 || s[i] != Dot {
            if o > start {
                d[o] = sep
                o += 1
            }
            for i < j {
                d[o] = s[i]
                o += 1
                i += 1
            }
        }
        i = j
    }
    if o > start && IsSep(s[n - 1], win) {
        d[o] = sep
        o += 1
    }
    if o == 0 {
        d[0] = Dot
        o = 1
    }
    return o
}

// SameName compares two cleaned names (ASCII case-insensitive on native Windows).
SameName(a: []u8, b: []u8, win: bool): bool {
    if a.Len() != b.Len() {
        return false
    }
    for i in 0..a.Len() {
        x := a[i]
        y := b[i]
        if x != y && !(win && IsLetter(x) && (x | AsciiLowerBit) == (y | AsciiLowerBit)) {
            return false
        }
    }
    return true
}

// VRandomness is xRandomness: fills n bytes through core.IoRandom(io, ...).
VRandomness(vfs: *Vfs, n: i32, out: *u8): i32 {
    if n <= 0 {
        return 0
    }
    io := VfsIo()
    unsafe "out holds n bytes" {
        b := raw.SliceMut(out, int(n))
        io.Random(b) else {
            raw.Fill(out, 0, int(n))
            return 0
        }
    }
    return n
}

// VSleep is xSleep: sleeps micros microseconds on the pool thread (native Io)
// or advances simulated time through core.IoSleep (non-native / std.sim Io).
VSleep(vfs: *Vfs, micros: i32): i32 {
    if micros <= 0 {
        return 0
    }
    io := VfsIo()
    nanos := i64(micros) * NanosPerMicro
    if core.IsNative(io) {
        sys.SleepNanos(nanos)
    } else {
        _ = core.IoSleep(io, nanos)
    }
    return micros
}

// VCurrentTimeInt64 is xCurrentTimeInt64: Julian day milliseconds from rt.WallClock(io).
VCurrentTimeInt64(vfs: *Vfs, out: *i64): i32 {
    io := VfsIo()
    var ns: i64 = 0
    if core.IsNative(io) {
        ns = sys.WallNow()
    } else {
        r := rt.WallClock(io)
        if r.err != core.SysErr.None {
            return ErrorCode
        }
        ns = r.value
    }
    ms := ns / NanosPerMilli
    unsafe "out is sqlite's" {
        raw.Write(out, JulianUnixEpochMs + ms)
    }
    return Ok
}

// VCurrentTime is xCurrentTime: Julian day as f64 derived from VCurrentTimeInt64.
VCurrentTime(vfs: *Vfs, out: *f64): i32 {
    var ms: i64 = 0
    rc := VCurrentTimeInt64(vfs, raw.OfMut(mut ms))
    if rc != Ok {
        return rc
    }
    unsafe "out is sqlite's" {
        raw.Write(out, Cast[f64](ms) / MillisPerDay)
    }
    return Ok
}

VGetLastError(vfs: *Vfs, n: i32, out: *u8): i32 {
    return 0
}

// FClose is xClose: releases WAL shared memory and locks, closes the handle via
// Io (falling back to rt.Abandon on dead Sim handles), removes DELETEONCLOSE
// files, and drops the Inode reference.
FClose(f: *File): i32 {
    io := FileIo(f)
    unsafe "f is open" {
        if (*f).shm_open {
            _ = FShmUnmap(f, 0)
        }
        _ = FUnlock(f, NoLock)
        r := core.IoClose(io, (*f).handle)
        if r.err != core.SysErr.None {
            rt.Abandon((*f).handle)
        }
        if (*f).delete_on_close && !raw.IsNull((*f).name) {
            if p := CStr((*f).name) {
                _ = core.IoRemove(io, p)
            }
        }
        DropInode((*f).inode)
        (*f).methods = raw.Null[IoMethods]()
    }
    return Ok
}

// FRead is xRead: reads n bytes at off via direct OS read when off-task on a
// synchronous native handle, else via core.IoRead; short reads are zero-filled
// and reported as SQLITE_IOERR_SHORT_READ.
FRead(f: *File, buf: *u8, n: i32, off: i64): i32 {
    if n < 0 || off < 0 {
        return IoErrRead
    }
    io := FileIo(f)
    direct := DirectOsHandle(f, io)
    var got := 0
    want := int(n)
    unsafe "f is open and buf holds n bytes" {
        for got < want {
            dst := raw.SliceMut(raw.Offset(buf, got), want - got)
            if direct.ok {
                rs := sys.ReadAtDirect(direct.os, dst, off + i64(got))
                if rs.err != core.SysErr.None {
                    raw.Fill(raw.Offset(buf, got), 0, want - got)
                    return IoErrRead
                }
                if rs.value == 0 {
                    raw.Fill(raw.Offset(buf, got), 0, want - got)
                    return IoErrShortRead
                }
                got += Trunc[int](rs.value)
            } else {
                r := core.IoRead(io, (*f).handle, dst, off + i64(got))
                if r.err != core.SysErr.None {
                    raw.Fill(raw.Offset(buf, got), 0, want - got)
                    return IoErrRead
                }
                if r.value == 0 {
                    raw.Fill(raw.Offset(buf, got), 0, want - got)
                    return IoErrShortRead
                }
                got += Trunc[int](r.value)
            }
        }
    }
    return Ok
}

// FWrite is xWrite: writes all n bytes at off via direct OS write when
// off-task on a synchronous native handle, else via core.IoWrite.
FWrite(f: *File, buf: *u8, n: i32, off: i64): i32 {
    if n < 0 || off < 0 {
        return IoErrWrite
    }
    io := FileIo(f)
    direct := DirectOsHandle(f, io)
    total := int(n)
    unsafe "f is open and buf holds n bytes" {
        if (*f).readonly {
            return IoErrWrite
        }
        var done := 0
        for done < total {
            src := raw.Slice(raw.Offset(buf, done), total - done)
            if direct.ok {
                rs := sys.WriteAtDirect(direct.os, src, off + i64(done))
                if rs.err != core.SysErr.None || rs.value <= 0 {
                    ForgetSize((*f).inode)
                    return if rs.err == core.SysErr.NoSpace { Full } else { IoErrWrite }
                }
                done += Trunc[int](rs.value)
            } else {
                r := core.IoWrite(io, (*f).handle, src, off + i64(done))
                if r.err != core.SysErr.None || r.value <= 0 {
                    // Part of the write may have landed: the size is no longer known.
                    ForgetSize((*f).inode)
                    return if r.err == core.SysErr.NoSpace { Full } else { IoErrWrite }
                }
                done += Trunc[int](r.value)
            }
        }
        GrowSize((*f).inode, off + i64(total))
    }
    return Ok
}

// FTruncate is xTruncate: truncates the file directly off-task on native Io,
// else via rt.FileTruncate(io, ...).
FTruncate(f: *File, size: i64): i32 {
    io := FileIo(f)
    if size < 0 {
        return IoErrTruncate
    }
    direct := DirectOsHandle(f, io)
    unsafe "f is open" {
        if (*f).readonly {
            return IoErrTruncate
        }
        err := if direct.ok {
            sys.Truncate(direct.os, size).err
        } else {
            rt.FileTruncate(io, (*f).handle, size).err
        }
        if err != core.SysErr.None {
            ForgetSize((*f).inode)
            return IoErrTruncate
        }
        SetSize((*f).inode, size)
    }
    return Ok
}

// FSync is xSync: routes data-only syncs through sys.DataSync / rt.FileDataSync
// and full syncs through sys.SyncFile / core.IoSync, then syncs the parent
// directory once if dirsync.
FSync(f: *File, flags: i32): i32 {
    io := FileIo(f)
    direct := DirectOsHandle(f, io)
    unsafe "f is open; its name lives until xClose" {
        if (*f).readonly {
            return Ok
        }
        err := if direct.ok {
            if (flags & SyncDataOnly) != 0 {
                sys.DataSync(direct.os).err
            } else {
                sys.SyncFile(direct.os).err
            }
        } else if (flags & SyncDataOnly) != 0 {
            rt.FileDataSync(io, (*f).handle).err
        } else {
            core.IoSync(io, (*f).handle).err
        }
        if err != core.SysErr.None {
            return IoErrFsync
        }
        if (*f).dirsync {
            p := CStr((*f).name) else {
                (*f).dirsync = false
                return Ok
            }
            if SyncParent(io, p) == SyncParentFail {
                return IoErrDirFsync
            }
            (*f).dirsync = false
        }
    }
    return Ok
}

// FFileSize is xFileSize: the Inode's cached size (vfssize.mk), else sys.FileSize / core.IoSize, then cached.
FFileSize(f: *File, out: *i64): i32 {
    io := FileIo(f)
    direct := DirectOsHandle(f, io)
    unsafe "f is open and out is sqlite's" {
        c := CachedSize((*f).inode)
        if c.known {
            raw.Write(out, c.size)
            return Ok
        }
        var sz: i64 = 0
        var err := core.SysErr.None
        if direct.ok {
            rs := sys.FileSize(direct.os)
            err = rs.err
            sz = rs.value
        } else {
            r := core.IoSize(io, (*f).handle)
            err = r.err
            sz = r.value
        }
        if err != core.SysErr.None {
            return IoErrFstat
        }
        StoreSize((*f).inode, c.at, sz)
        raw.Write(out, sz)
    }
    return Ok
}

// InodeName is the cleaned path bytes stored immediately after the Inode header.
InodeName(n: *Inode): *u8 {
    unsafe "the name follows the record in its heap block" {
        return raw.Offset(raw.PtrCast[Inode, u8](n), SizeOf[Inode]())
    }
}

// FindInode returns the Inode for (WorldKey(io), p[0..len]) with incremented
// refcount, allocating a new record when absent; null on OOM.
FindInode(io: Io, p: *u8, len: int): *Inode {
    (table: wt, flags: wf) := WorldKey(io)
    win := Target.os == core.Os.Windows && core.IsNative(io)
    rt.Lock(&State.inodes_lock)
    unsafe "State.inodes_lock is held; p holds len bytes" {
        var a := State.inodes.Load()
        for a != 0 {
            n := raw.FromAddr[Inode](a)
            if (*n).world_table == wt && (*n).world_flags == wf && SameName(raw.Slice(InodeName(n), (*n).len), raw.Slice(p, len), win) {
                (*n).refs = (*n).refs + 1
                rt.Unlock(&State.inodes_lock)
                return n
            }
            a = raw.Addr((*n).next)
        }
        b := rt.HeapAlloc(SizeOf[Inode]() + len, PtrAlign)
        if raw.IsNull(b) {
            rt.Unlock(&State.inodes_lock)
            return raw.Null[Inode]()
        }
        n := raw.PtrCast[u8, Inode](b)
        raw.Write(n, Inode(
            next: raw.FromAddr[Inode](State.inodes.Load()),
            lock_word: 0,
            refs: 1,
            shared: 0,
            level: NoLock,
            world_table: wt,
            world_flags: wf,
            shm_refs: 0,
            shm_count: 0,
            shm_size: 0,
            shm_regions: raw.Null[*u8](),
            shm_locks: [0; ShmNLock],
            size: 0,
            size_gen: 0,
            size_known: false,
            len: len,
        ))
        raw.Copy(InodeName(n), p, len)
        State.inodes.Store(raw.Addr(n))
        rt.Unlock(&State.inodes_lock)
        return n
    }
}

// DropInode decrements n's reference count and frees n (and any remaining SHM
// memory) when the last reference closes.
DropInode(n: *Inode) {
    rt.Lock(&State.inodes_lock)
    unsafe "State.inodes_lock is held; n is in the table" {
        (*n).refs = (*n).refs - 1
        if (*n).refs > 0 {
            rt.Unlock(&State.inodes_lock)
            return
        }
        var a := State.inodes.Load()
        var prev := raw.Null[Inode]()
        for a != 0 {
            q := raw.FromAddr[Inode](a)
            if a == raw.Addr(n) {
                if raw.IsNull(prev) {
                    State.inodes.Store(raw.Addr((*q).next))
                } else {
                    (*prev).next = (*q).next
                }
                FreeShmRegions(q)
                rt.HeapFree(raw.PtrCast[Inode, u8](q), SizeOf[Inode]() + (*q).len, PtrAlign)
                rt.Unlock(&State.inodes_lock)
                return
            }
            prev = q
            a = raw.Addr((*q).next)
        }
    }
    rt.Unlock(&State.inodes_lock)
}

// FLock is xLock, synchronized per Inode so concurrent connections on distinct
// databases never contend and connections on the same database obey SQLite's
// SHARED/RESERVED/PENDING/EXCLUSIVE protocol.
FLock(f: *File, level: i32): i32 {
    unsafe "f is open" {
        cur := (*f).lock
        if cur >= level {
            return Ok
        }
        n := (*f).inode
        rt.Lock(InodeLockWord(n))
        top := (*n).level
        if cur != top && (top >= PendingLock || level > SharedLock) {
            rt.Unlock(InodeLockWord(n))
            return BusyCode
        }
        if level == SharedLock {
            (*n).shared = (*n).shared + 1
            (*f).lock = SharedLock
            if top == NoLock {
                (*n).level = SharedLock
            }
            rt.Unlock(InodeLockWord(n))
            return Ok
        }
        if level == ExclusiveLock && (*n).shared > 1 {
            (*f).lock = PendingLock
            (*n).level = PendingLock
            rt.Unlock(InodeLockWord(n))
            return BusyCode
        }
        (*f).lock = level
        (*n).level = level
        rt.Unlock(InodeLockWord(n))
    }
    return Ok
}

// FUnlock is xUnlock, synchronized per Inode.
FUnlock(f: *File, level: i32): i32 {
    unsafe "f is open" {
        cur := (*f).lock
        if cur <= level {
            return Ok
        }
        n := (*f).inode
        rt.Lock(InodeLockWord(n))
        if cur > SharedLock {
            (*n).level = SharedLock
        }
        if level == NoLock {
            (*n).shared = (*n).shared - 1
            if (*n).shared == 0 {
                (*n).level = NoLock
            }
        }
        (*f).lock = level
        rt.Unlock(InodeLockWord(n))
    }
    return Ok
}

// FCheckReservedLock is xCheckReservedLock, synchronized per Inode.
FCheckReservedLock(f: *File, out: *i32): i32 {
    unsafe "f is open and out is sqlite's" {
        n := (*f).inode
        rt.Lock(InodeLockWord(n))
        var v: i32 = 0
        if (*n).level > SharedLock {
            v = 1
        }
        rt.Unlock(InodeLockWord(n))
        raw.Write(out, v)
    }
    return Ok
}

// FFileControl handles lock state and move-check queries; unknown opcodes are
// SQLITE_NOTFOUND as SQLite requires.
FFileControl(f: *File, op: i32, arg: *void): i32 {
    if op == FcntlLockState && !raw.IsNull(arg) {
        unsafe "arg points to an i32 for SQLITE_FCNTL_LOCKSTATE" {
            raw.Write(raw.PtrCast[void, i32](arg), (*f).lock)
        }
        return Ok
    }
    if op == FcntlHasMoved && !raw.IsNull(arg) {
        unsafe "arg points to an i32 for SQLITE_FCNTL_HAS_MOVED" {
            raw.Write(raw.PtrCast[void, i32](arg), 0)
        }
        return Ok
    }
    return NotFound
}

FSectorSize(f: *File): i32 {
    return SectorBytes
}

FDeviceCharacteristics(f: *File): i32 {
    io := FileIo(f)
    if !core.IsNative(io) {
        return 0
    }
    if Target.os == core.Os.Windows {
        return IocapUndeletableWhenOpen | IocapPowersafeOverwrite | IocapSubpageRead
    }
    return IocapPowersafeOverwrite | IocapSubpageRead
}

// The VFS block: Vfs, IoMethods, and the name "mk".
struct VfsState {
    block: raw.Atomic[uint]
    inodes_lock: raw.Atomic[u32]
    inodes: raw.Atomic[uint]
}

var State: VfsState = VfsState(
    block: raw.Atomic[uint].New(0),
    inodes_lock: raw.Atomic[u32].New(0),
    inodes: raw.Atomic[uint].New(0),
)

// VfsBytes is the block's size: the two tables and an 8-byte name slot.
VfsBytes(): int {
    return SizeOf[Vfs]() + SizeOf[IoMethods]() + VfsNameBytes
}

/// sqlite's OS start-up hook, called by C name from sqlite3_initialize in
/// a build with SQLITE_OS_OTHER: it registers std's Io-routed version-2
/// "mk" VFS (with WAL shared memory support) as sqlite's default. Returns
/// SQLITE_NOMEM on allocation failure and SQLITE_MISUSE if the Mk table
/// layouts do not match SQLite's C headers. O(1). Programs do not call it.
export extern sqlite3_os_init(): i32 {
    if State.block.Load() != 0 {
        return Ok
    }
    if SizeOf[Vfs]() != SizeOf[sqlite3.Sqlite3Vfs]() || SizeOf[IoMethods]() != SizeOf[sqlite3.Sqlite3IoMethods]() {
        return MisuseCode
    }
    p := rt.HeapAlloc(VfsBytes(), PtrAlign)
    unsafe "p is a fresh block of VfsBytes() bytes, 8-aligned" {
        if raw.IsNull(p) {
            return NoMem
        }
        m := raw.PtrCast[u8, IoMethods](raw.Offset(p, SizeOf[Vfs]()))
        name := raw.Offset(p, SizeOf[Vfs]() + SizeOf[IoMethods]())
        raw.Write(name, AsciiM)
        raw.Write(raw.Offset(name, 1), AsciiK)
        raw.Write(raw.Offset(name, 2), 0)
        raw.Write(m, IoMethods(
            version: IoMethodsVersion,
            close: FClose,
            read: FRead,
            write: FWrite,
            truncate: FTruncate,
            sync: FSync,
            file_size: FFileSize,
            lock: FLock,
            unlock: FUnlock,
            check_reserved_lock: FCheckReservedLock,
            file_control: FFileControl,
            sector_size: FSectorSize,
            device_characteristics: FDeviceCharacteristics,
            shm_map: some(FShmMap),
            shm_lock: some(FShmLock),
            shm_barrier: some(FShmBarrier),
            shm_unmap: some(FShmUnmap),
            fetch: none,
            unfetch: none,
        ))
        v := raw.PtrCast[u8, Vfs](p)
        raw.Write(v, Vfs(
            version: VfsVersion,
            sz_os_file: Trunc[i32](SizeOf[File]()),
            mx_pathname: MaxPath,
            next: raw.Null[Vfs](),
            name: name,
            app_data: m,
            open: VOpen,
            delete: VDelete,
            access: VAccess,
            full_pathname: VFullPathname,
            dl_open: none,
            dl_error: none,
            dl_sym: none,
            dl_close: none,
            randomness: VRandomness,
            sleep: VSleep,
            current_time: VCurrentTime,
            get_last_error: VGetLastError,
            current_time_int64: VCurrentTimeInt64,
            set_system_call: none,
            get_system_call: none,
            next_system_call: none,
        ))
        State.block.Store(raw.Addr(p))
        return sqlite3.sqlite3_vfs_register(raw.PtrCast[Vfs, sqlite3.Sqlite3Vfs](v), 1)
    }
}

/// sqlite's OS shut-down hook, the pair of sqlite3_os_init. The VFS stays
/// registered for the life of the process. O(1). Programs do not call it.
export extern sqlite3_os_end(): i32 {
    return Ok
}
