// Why: a statement step runs on a pool thread under the connection lock,
// so Db.Interrupt must stop it from another task without that lock, and
// the time and instruction limits must stop it by themselves; each with
// Interrupted, leaving the connection usable, and an interrupt with
// nothing running must change nothing.
// What: interruptProgram and TestStdSqlite_Interrupt (Windows, dev and
// release, 1 and 16 carriers), TestStdSqlite_InterruptLinux (WSL).
// How: a recursive CTE with no end is a step that never returns by itself;
// another task calls Interrupt and sleeps until the stepper reports, so an
// interrupt that comes before the step is armed is repeated, and the
// harness's timeout bounds the wait. The program writes how long each stop
// took to stderr; the test logs it, and asserts a bound on it only with
// MK_TIMING=1.

package std

import (
	"bytes"
	"context"
	"fmt"
	"os"
	"os/exec"
	"path/filepath"
	"runtime"
	"strings"
	"testing"
	"time"
)

const interruptProgram = `import std.atomic
import std.db.sqlite
import std.sim
import std.time

// Forever never yields a row: count(*) over a recursion with no end.
const Forever = "WITH RECURSIVE c(x) AS (SELECT 1 UNION ALL SELECT x + 1 FROM c) SELECT count(*) FROM c"

// Count ends, after a few hundred thousand instructions.
const Count = "WITH RECURSIVE c(x) AS (SELECT 1 UNION ALL SELECT x + 1 FROM c WHERE x < 100000) SELECT count(*) FROM c"

// Name is e's member name.
Name(e: sqlite.Error): str {
    return match e {
        sqlite.Interrupted { "Interrupted" }
        sqlite.Busy { "Busy" }
        sqlite.Misuse { "Misuse" }
        OutOfMemory { "OutOfMemory" }
        Canceled { "Canceled" }
        _ { "other" }
    }
}

// StepName steps sql's first row on db: "row", "done" or the error's name.
StepName(db: &sqlite.Db, a: &Arena, io: Io, sql: str): str {
    var st := db.Prepare(a, io, sql) else e {
        return Name(e)
    }
    got := st.Step(io) else e {
        st.Close()
        return Name(e)
    }
    st.Close()
    return if got { "row" } else { "done" }
}

// One is SELECT 1's value on db, or -1.
One(db: &sqlite.Db, a: &Arena, io: Io): i64 {
    var st := db.Prepare(a, io, "SELECT 1") else {
        return -1
    }
    got := st.Step(io) else {
        st.Close()
        return -1
    }
    v := if got { st.Int(0) } else { -1 }
    st.Close()
    return v
}

// Stepper steps Forever on db and stores what it got: 1 Interrupted, 2
// anything else.
Stepper(db: &sqlite.Db, heap: &Heap, io: Io, out: &atomic.AtomicInt) {
    var a := Arena.New(heap) else {
        _ = out.Add(2)
        return
    }
    defer a.Free()
    _ = out.Add(if StepName(db, &a, io, Forever) == "Interrupted" { 1 } else { 2 })
}

// Interrupter interrupts db until the stepper has reported.
Interrupter(db: &sqlite.Db, io: Io, out: &atomic.AtomicInt) {
    for out.Load() == 0 {
        db.Interrupt()
        io.Sleep(time.Millis(1)) else {}
    }
}

// Took writes how long the stop named what took since start, in
// microseconds, to stderr.
Took(sys: &System, what: str, start: time.Instant) {
    us := time.Now(sys.io).Since(start).Nanos() / 1000
    sys.PrintErr("took {what} {us}\n", (what, us)) else {}
}

// Native runs the interrupts on a database in memory on the host Io.
Native(sys: &System): sqlite.Error!void {
    db := try sqlite.Open(sys.arena, sys.io, ":memory:")
    defer db.Close()
    try db.Exec(sys.io, "CREATE TABLE t(x INTEGER); INSERT INTO t VALUES (1), (2), (3)")

    // An interrupt with nothing running changes nothing: not the next
    // statement, nor the next step of a statement already stepped.
    db.Interrupt()
    sys.Print("idle {v}\n", (v: One(&db, sys.arena, sys.io))) else {}
    var rows := try db.Prepare(sys.arena, sys.io, "SELECT x FROM t ORDER BY x")
    defer rows.Close()
    _ = try rows.Step(sys.io)
    a := rows.Int(0)
    db.Interrupt()
    _ = try rows.Step(sys.io)
    b := rows.Int(0)
    sys.Print("half {a} {b}\n", (a, b)) else {}

    // Another task stops a step that would never end, twice, and the
    // connection serves the next statement each time.
    for round in 0..2 {
        out := atomic.AtomicInt.New(0)
        start := time.Now(sys.io)
        scope s := sys.io.Scope() {
            s.go Stepper(&db, sys.heap, sys.io, &out)
            s.go Interrupter(&db, sys.io, &out)
        }
        Took(sys, "task", start)
        sys.Print("task {round} {r} then {v}\n", (round, r: out.Load(), v: One(&db, sys.arena, sys.io))) else {}
    }

    // The time limit stops it, and Exec's statement too; removed, the
    // next statements run.
    db.SetTimeLimit(time.Millis(30))
    var start := time.Now(sys.io)
    r := StepName(&db, sys.arena, sys.io, Forever)
    Took(sys, "time", start)
    sys.Print("time {r}\n", (r)) else {}
    var exec_err := "none"
    db.Exec(sys.io, Forever) else e {
        exec_err = Name(e)
    }
    sys.Print("time exec {r} then {v}\n", (r: exec_err, v: One(&db, sys.arena, sys.io))) else {}
    db.SetTimeLimit(time.Millis(0))

    // The instruction limit stops it; a short statement fits under it.
    db.SetStepLimit(200_000)
    start = time.Now(sys.io)
    rs := StepName(&db, sys.arena, sys.io, Forever)
    Took(sys, "steps", start)
    sys.Print("steps {r} then {v}\n", (r: rs, v: One(&db, sys.arena, sys.io))) else {}
    db.SetStepLimit(0)
    sys.Print("after {v}\n", (v: One(&db, sys.arena, sys.io))) else {}
}

// Simulated has the instruction limit stop the same step under std.sim,
// on a database on the simulated disk.
Simulated(sys: &System, seed: u64): sqlite.Error!void {
    var sm := try sim.Sim.New(sys.arena, seed)
    defer sm.Free()
    io := sm.Io()
    db := try sqlite.Open(sys.arena, io, "sim.db")
    defer db.Close()
    db.SetStepLimit(100_000)
    r := StepName(&db, sys.arena, io, Forever)
    db.SetStepLimit(0)
    sys.Print("sim {seed} {r} then {v}\n", (seed, r, v: One(&db, sys.arena, io))) else {}
}

// Pooled has a WalPool writer's holder set an instruction limit that stops
// Count, then release the connection: its next holder runs Count whole.
Pooled(sys: &System, seed: u64): sqlite.Error!void {
    var sm := try sim.Sim.New(sys.arena, seed)
    defer sm.Free()
    io := sm.Io()
    var opts := sqlite.DefaultWalOptions
    opts.readers = 1
    pool := try sqlite.WalPool.Open(sys.heap, sys.arena, io, "pool.db", &opts)
    defer pool.Close()
    first := try pool.Writer(io)
    first.Db().SetStepLimit(100_000)
    a := StepName(first.Db(), sys.arena, io, Count)
    first.Release()
    next := try pool.Writer(io)
    b := StepName(next.Db(), sys.arena, io, Count)
    next.Release()
    sys.Print("pool {seed} {a} then {b}\n", (seed, a, b)) else {}
}

export Main(sys: &System): sqlite.Error!void {
    try Native(sys)
    for seed in 1..3 {
        try Simulated(sys, Cast[u64](seed))
        try Pooled(sys, Cast[u64](seed))
    }
}
`

const interruptWant = "idle 1\nhalf 1 2\ntask 0 1 then 1\ntask 1 1 then 1\ntime Interrupted\ntime exec Interrupted then 1\nsteps Interrupted then 1\nafter 1\nsim 1 Interrupted then 1\npool 1 Interrupted then row\nsim 2 Interrupted then 1\npool 2 Interrupted then row\n"

// interruptStopMax bounds each stop's time with MK_TIMING=1: a step stopped
// by Interrupt or the instruction limit takes microseconds to a few
// milliseconds, and one stopped by the 30 ms time limit about 30 ms.
const interruptStopMax = 2 * time.Second

// runInterrupt runs the built program with env added and returns its
// stdout and stderr.
func runInterrupt(t *testing.T, exe string, env ...string) (string, string) {
	t.Helper()
	ctx, cancel := context.WithTimeout(context.Background(), mkTimeout)
	defer cancel()
	cmd := exec.CommandContext(ctx, exe)
	cmd.Dir = filepath.Dir(exe)
	cmd.Env = append(os.Environ(), env...)
	var o, e bytes.Buffer
	cmd.Stdout, cmd.Stderr = &o, &e
	err := cmd.Run()
	if ctx.Err() != nil {
		t.Fatalf("%s %v: killed after %s (an interrupt did not stop the step)\nstdout:\n%s\nstderr:\n%s", filepath.Base(exe), env, mkTimeout, o.String(), e.String())
	}
	if err != nil {
		t.Fatalf("%s %v: %v\nstdout:\n%s\nstderr:\n%s", filepath.Base(exe), env, err, o.String(), e.String())
	}
	return strings.ReplaceAll(o.String(), "\r\n", "\n"), strings.ReplaceAll(e.String(), "\r\n", "\n")
}

// checkStopTimes logs the "took what us" lines of stderr and, with
// MK_TIMING=1, fails on a stop slower than interruptStopMax.
func checkStopTimes(t *testing.T, label, stderr string) {
	t.Helper()
	n := 0
	for _, line := range strings.Split(strings.TrimSpace(stderr), "\n") {
		var what string
		var us int64
		if _, err := fmt.Sscanf(line, "took %s %d", &what, &us); err != nil {
			t.Errorf("%s: stderr line %q is not a stop time", label, line)
			continue
		}
		n++
		d := time.Duration(us) * time.Microsecond
		t.Logf("%s: %s stopped after %s", label, what, d)
		if os.Getenv("MK_TIMING") == "1" && d > interruptStopMax {
			t.Errorf("%s: %s stopped after %s, past %s", label, what, d, interruptStopMax)
		}
	}
	if n != 4 {
		t.Errorf("%s: %d stop times on stderr, want 4:\n%s", label, n, stderr)
	}
}

// TestStdSqlite_Interrupt: Interrupt from another task, the time limit
// and the instruction limit each stop a step that never ends with
// Interrupted, the connection serves the next statement, an interrupt with
// nothing running changes nothing, under std.sim the instruction limit
// stops it too, and WalConn.Release removes a holder's limit; dev and
// release, at 1 and 16 carriers.
func TestStdSqlite_Interrupt(t *testing.T) {
	if runtime.GOOS != "windows" {
		t.Skip("the program is built for x86_64-windows")
	}
	for _, flags := range [][]string{nil, {"--release"}} {
		r := newSqliteRoot(t, interruptProgram, true, "[]")
		args := append([]string{"build", "--target=x86_64-windows"}, flags...)
		if out, st := r.mk(t, append(args, ".")...); st != 0 {
			t.Fatalf("mk build %v: exit %d\n%s", flags, st, out)
		}
		for _, carriers := range []string{"1", "16"} {
			label := fmt.Sprintf("interrupt %v, %s carriers", flags, carriers)
			got, stderr := runInterrupt(t, filepath.Join(r.pkg, "p.exe"), "MK_CARRIERS="+carriers)
			if got != interruptWant {
				t.Errorf("%s:\ngot:\n%s\nwant:\n%s", label, got, interruptWant)
			}
			checkStopTimes(t, label, stderr)
		}
	}
}

// TestStdSqlite_InterruptLinux runs interruptProgram on x86_64-linux in
// WSL, dev and release, at 1 and 16 carriers.
func TestStdSqlite_InterruptLinux(t *testing.T) {
	needWSL(t)
	for _, flags := range [][]string{nil, {"--release"}} {
		exe := buildSqliteLinux(t, interruptProgram, flags...)
		for _, carriers := range []string{"1", "16"} {
			label := fmt.Sprintf("linux interrupt %v, %s carriers", flags, carriers)
			out, stderr, code := runWSL(t, exe, []string{"MK_CARRIERS=" + carriers})
			if code != 0 || out != interruptWant {
				t.Errorf("%s: exit %d\nstdout:\n%s\nstderr:\n%s\nwant:\n%s", label, code, out, stderr, interruptWant)
			}
			checkStopTimes(t, label, stderr)
		}
	}
}
