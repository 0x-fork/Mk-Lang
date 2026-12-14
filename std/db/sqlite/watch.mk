// Why: a statement can run for as long as its SQL asks (a recursive CTE
// with no end, a join over millions of rows), and once a step has started
// on a pool thread nothing on the Mk side could stop it: a cancelled scope
// waited for it, and so did every other caller of the connection.
//
// What: Db.Interrupt, Db.SetTimeLimit, Db.SetStepLimit and
// Db.ClearLimits, and the connection's Watch: its progress handler (WatchProgress), WatchArm and
// WatchDisarm around each step, WatchNew, WatchInstall, WatchDrop and
// WatchFree.
//
// How: Open allocates a Watch on the process heap and installs
// WatchProgress as the connection's progress handler, called by SQLite
// every ProgressPeriod virtual machine instructions of a running
// statement; a nonzero answer stops the statement with SQLITE_INTERRUPT,
// which is Interrupted. The Watch's state is Idle, Running from WatchArm to
// WatchDisarm, or Stopped once Interrupt has moved Running to Stopped, one
// atomic compare and swap that takes no lock, so it works while a step
// holds the connection lock on another thread. An interrupt that finds the
// connection Idle does nothing. sqlite3_interrupt is never called: its flag
// outlives the statement it was meant for when the statement ends first,
// and stops the next step of any other statement still open on the
// connection, while the Watch's state goes back to Idle with the step.
// WatchArm also fixes the step's deadline on its Io's clock and its
// instruction budget; the handler reads both on the step's own thread.

import c.sqlite3
import std.core
import std.raw
import std.rt
import std.time

// Watch.state values.
const WatchIdle: u32 = 0
const WatchRunning: u32 = 1
const WatchStopped: u32 = 2

// ProgressPeriod is the virtual machine instructions between two calls of
// WatchProgress (sqlite3_progress_handler's N): about a microsecond of
// work, so a stop lands that soon, at a call per thousand instructions.
const ProgressPeriod: i32 = 1000

// ProgressStop is WatchProgress's answer that stops the statement.
const ProgressStop: i32 = 1

/// A connection's interrupt state, deadline and budget, the user data of
/// its progress handler. Allocated by Open, freed by Db.Close after the
/// connection is closed.
struct Watch {
    // WatchIdle, WatchRunning or WatchStopped; any task may move Running to
    // Stopped (Db.Interrupt).
    state: raw.Atomic[u32]
    // SetTimeLimit's limit in nanoseconds and SetStepLimit's instruction
    // count, 0 for none; read by WatchArm.
    limit_ns: raw.Atomic[i64]
    steps: raw.Atomic[i64]
    // Written by WatchArm under the connection lock before the step starts,
    // read by WatchProgress on the step's thread: the step's Io, its
    // deadline on that Io's clock (0 for none) and the instructions it may
    // still run (negative for no limit).
    io: Io
    deadline: i64
    left: i64
}

// WatchNew allocates a Watch for a connection opened on io, Idle with no
// limits; null when memory runs out.
WatchNew(io: Io): *Watch {
    p := rt.HeapAlloc(SizeOf[Watch](), AlignOf[Watch]())
    if raw.IsNull(p) {
        return raw.Null[Watch]()
    }
    unsafe "p is a fresh block sized and aligned for one Watch" {
        w := raw.PtrCast[u8, Watch](p)
        raw.Write(w, Watch(state: raw.Atomic[u32].New(WatchIdle), limit_ns: raw.Atomic[i64].New(0), steps: raw.Atomic[i64].New(0), io: io, deadline: 0, left: -1))
        return w
    }
}

// WatchInstall makes w the user data of h's progress handler,
// WatchProgress. The caller has just opened h, so nothing else runs on it.
WatchInstall(h: *sqlite3.Sqlite3, w: *Watch) {
    unsafe "h is open and not yet shared; w lives until Db.Close has closed h" {
        sqlite3.sqlite3_progress_handler(h, ProgressPeriod, some(WatchProgress), raw.PtrCast[Watch, void](w))
    }
}

// WatchDrop frees w, which no connection reads.
WatchDrop(w: *Watch) {
    unsafe "w was never installed, or its connection is closed" {
        rt.HeapFree(raw.PtrCast[Watch, u8](w), SizeOf[Watch](), AlignOf[Watch]())
    }
}

// WatchFree frees db's Watch; the caller has closed db's connection and
// holds its lock, so no handler runs and no task holds a &Db.
WatchFree(db: *Db) {
    unsafe "db's connection is closed and db is being ended, so nothing reads its Watch" {
        w := (*db).watch
        if raw.IsNull(w) {
            return
        }
        WatchDrop(w)
        (*db).watch = raw.Null[Watch]()
    }
}

// WatchArm starts a step of db on io: its deadline and budget from the
// limits, then Running, so an Interrupt from now on stops it. The caller
// holds db's connection lock.
WatchArm(db: *Db, io: Io) {
    unsafe "db is live and its connection lock is held; only the lock holder writes io, deadline and left" {
        w := (*db).watch
        limit := (*w).limit_ns.Load()
        steps := (*w).steps.Load()
        (*w).io = io
        (*w).deadline = if limit > 0 { WatchNow(io) + limit } else { 0 }
        (*w).left = if steps > 0 { steps } else { -1 }
        (*w).state.Store(WatchRunning)
    }
}

// WatchDisarm ends db's step: Idle again, so a later Interrupt does
// nothing, and an Interrupt that came too late for the step is forgotten;
// and no deadline or budget, so a statement SQLite runs for a call that
// arms nothing (a schema read by Prepare) is never stopped. The step's
// thread is done with the Watch: the caller's Blocking returned.
WatchDisarm(db: *Db) {
    unsafe "db is live and its connection lock is held; the step that read the Watch has returned" {
        w := (*db).watch
        (*w).state.Store(WatchIdle)
        (*w).deadline = 0
        (*w).left = -1
    }
}

// WatchNow is now on io's clock in nanoseconds, 0 when it has none.
WatchNow(io: Io): i64 {
    r := core.IoNow(io)
    return if r.err == core.SysErr.None { r.value } else { 0 }
}

// WatchProgress is the connection's progress handler: ProgressStop once
// the step was interrupted, has run past its deadline, or has used its
// instruction budget; 0 to go on. It runs on the step's thread, between two
// instructions of the running statement.
WatchProgress(user: *void): i32 {
    unsafe "user is the connection's Watch, freed only after the connection is closed; io, deadline and left belong to the running step" {
        w := raw.PtrCast[void, Watch](user)
        if (*w).state.Load() == WatchStopped {
            return ProgressStop
        }
        if (*w).left >= 0 {
            (*w).left -= i64(ProgressPeriod)
            if (*w).left < 0 {
                return ProgressStop
            }
        }
        if (*w).deadline > 0 && WatchNow((*w).io) >= (*w).deadline {
            return ProgressStop
        }
        return 0
    }
}

/// Stops the statement running on this connection, from any task that
/// holds the &Db: its Step (or StepRow, or the statement of Exec) fails
/// with Interrupted soon after, within about a thousand of SQLite's
/// virtual machine instructions, while it runs on a pool thread under the
/// connection lock the caller does not take. When nothing runs it does
/// nothing: a later statement, and the next Step of a statement already
/// stepped, run as usual; an Interrupt that comes as a statement finishes
/// may find it done. The connection stays usable.
///
/// What SQLite does on SQLITE_INTERRUPT holds: an INSERT, UPDATE or DELETE
/// stopped inside an explicit transaction rolls the whole transaction back.
/// A wait for another connection's lock (SetBusyTimeout) runs no
/// instruction, so it is not cut; neither is one long instruction, such as
/// sorting a large batch in memory. Under std.sim a step runs inline on the
/// simulation's turn, so no other simulated task can interrupt it: use
/// SetStepLimit there. O(1); one atomic compare and swap, no lock, no
/// allocation.
export Db.Interrupt(&self) {
    unsafe "the Watch lives as long as the Db; state is only changed atomically" {
        _ = (*self.watch).state.Cas(WatchRunning, WatchStopped)
    }
}

/// Bounds each statement step that starts after this call to limit, on the
/// clock of the Io it is given: a Step (or StepRow, or a statement of Exec)
/// still running limit after it started fails with Interrupted, as
/// Interrupt makes it, and the connection stays usable. A limit of zero or
/// less removes the bound. Under std.sim simulated time does not pass
/// while a step computes, so there SetStepLimit is the bound that stops
/// one. A step that has already started keeps the bound it started
/// with. O(1); allocates nothing.
export Db.SetTimeLimit(&self, limit: time.Duration) {
    unsafe "the Watch lives as long as the Db; its limits are only changed atomically" {
        (*self.watch).limit_ns.Store(if limit.Nanos() > 0 { limit.Nanos() } else { 0 })
    }
}

/// Bounds each statement step that starts after this call to about steps
/// of SQLite's virtual machine instructions, counted a thousand at a time
/// (so a bound under a thousand stops a step at its first thousand): a
/// step that runs past it fails with Interrupted, as Interrupt makes it.
/// The same SQL on the same data takes the same instructions, so the bound
/// stops a statement at the same point on every run, under std.sim too.
/// Zero or less removes the bound. A step that has already started keeps
/// the bound it started with. O(1); allocates nothing.
export Db.SetStepLimit(&self, steps: i64) {
    unsafe "the Watch lives as long as the Db; its limits are only changed atomically" {
        (*self.watch).steps.Store(if steps > 0 { steps } else { 0 })
    }
}

// Db.ClearLimits removes the time and instruction limits, as SetTimeLimit
// and SetStepLimit with zero do; WalConn.Release runs it, so a connection's
// next holder starts with none.
Db.ClearLimits(&self) {
    unsafe "the Watch lives as long as the Db; its limits are only changed atomically" {
        (*self.watch).limit_ns.Store(0)
        (*self.watch).steps.Store(0)
    }
}
