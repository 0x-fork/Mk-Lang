// Why: proc.StdStream is the write a task with only an Io has to the
// process's standard streams, so its lines must come out whole whatever
// other tasks, std.log's sinks and System's writers write at the same
// time, in order with what System buffered, with nothing added or cut.
// What: TestProc_StdStreamInterleave, TestProc_StdStreamOrder and
// TestProc_StdStreamSim.
// How: programs built over the tree's std (stdLogBuild) and run on the
// host, and on x86_64-linux when MK_LINUX=1; their standard output and
// standard error are parsed line by line.

package std

import (
	"fmt"
	"regexp"
	"strconv"
	"strings"
	"testing"
)

// stdStreamInterleave: 16 tasks each write 72 lines of 0 to 20,000
// payload bytes (past Line's 4 KiB stack buffer and the streams' 8 KiB
// buffers), alternating standard output and standard error, Line and
// Write (a line built with its newline in the task's arena), and every
// fourth a std.log record beside them.
const stdStreamInterleave = `import std.log
import std.proc

const Count = 72

// Size is the payload length of line i of task k.
Size(k: int, i: int): int {
    return match (k + i) % 9 {
        0 { 0 }
        1 { 7 }
        2 { 100 }
        3 { 4000 }
        4 { 4094 }
        5 { 4095 }
        6 { 4096 }
        7 { 9000 }
        _ { 20000 }
    }
}

Task(io: Io, heap: &Heap, k: int, body: str) {
    var a := Arena.New(heap) else {
        return
    }
    defer a.Free()
    out := log.Stdout(log.Level.Info)
    for i in 0..Count {
        n := Size(k, i)
        s := if i % 2 == 0 { proc.StdStream.Stdout } else { proc.StdStream.Stderr }
        if i % 4 == 1 {
            out.Info(io, "t={k} i={i} log", (k, i)) else {
                return
            }
        }
        if i % 3 == 0 {
            line := a.Fmt("t={k} i={i} n={n} {b}\n", (k, i, n, b: body[..n])) else {
                return
            }
            s.Write(io, line.AsBytes()) else {
                return
            }
        } else {
            text := a.Fmt("t={k} i={i} n={n} {b}", (k, i, n, b: body[..n])) else {
                return
            }
            s.Line(io, text) else {
                return
            }
        }
    }
}

export Main(sys: &System): OutOfMemory!void {
    var t := Text.New(sys.arena)
    for _ in 0..20000 {
        try t.Push("x")
    }
    body := t.Done()
    scope s := sys.io.Scope() {
        for k in 0..16 {
            s.go Task(sys.io, sys.heap, k, body)
        }
    }
}
`

// stdStreamLineRe is one line of stdStreamInterleave: task, number, payload
// length and payload; stdStreamLogRe one of its std.log records.
var (
	stdStreamLineRe = regexp.MustCompile(`^t=([0-9]+) i=([0-9]+) n=([0-9]+) (x*)$`)
	stdStreamLogRe  = regexp.MustCompile(`^INFO t=([0-9]+) i=([0-9]+) log$`)
)

// stdStreamSize is Size of stdStreamInterleave.
func stdStreamSize(k, i int) int {
	return []int{0, 7, 100, 4000, 4094, 4095, 4096, 9000, 20000}[(k+i)%9]
}

// stdStreamCheck fails t unless lines are exactly the lines of stream s (0
// standard output, 1 standard error) of stdStreamInterleave, each whole and
// each task's in order, standard output also holding every std.log record
// in order.
func stdStreamCheck(t *testing.T, what string, s int, lines []string) {
	t.Helper()
	next := make([]int, 16)
	logs := make([]int, 16)
	for k := range next {
		next[k] = s
		logs[k] = 1
	}
	for _, l := range lines {
		if m := stdStreamLogRe.FindStringSubmatch(l); m != nil && s == 0 {
			k, _ := strconv.Atoi(m[1])
			i, _ := strconv.Atoi(m[2])
			if k < 0 || k >= 16 || i != logs[k] {
				t.Fatalf("%s: record t=%d i=%d out of order (want i=%d)", what, k, i, logs[k])
			}
			logs[k] += 4
			continue
		}
		m := stdStreamLineRe.FindStringSubmatch(l)
		if m == nil {
			t.Fatalf("%s: a line that is no whole line (interleaved or cut): %.200q", what, l)
		}
		k, _ := strconv.Atoi(m[1])
		i, _ := strconv.Atoi(m[2])
		n, _ := strconv.Atoi(m[3])
		if k < 0 || k >= 16 || i != next[k] {
			t.Fatalf("%s: line t=%d i=%d out of order or on the wrong stream (want i=%d)", what, k, i, next[k])
		}
		if want := stdStreamSize(k, i); n != want || len(m[4]) != want {
			t.Fatalf("%s: line t=%d i=%d has %d payload bytes, want %d", what, k, i, len(m[4]), want)
		}
		next[k] += 2
	}
	for k := range next {
		if next[k] < 72 {
			t.Errorf("%s: task %d's lines stop before %d", what, k, next[k])
		}
		if s == 0 && logs[k] < 72 {
			t.Errorf("%s: task %d's records stop before %d", what, k, logs[k])
		}
	}
}

// TestProc_StdStreamInterleave: 16 tasks at 16 carriers, dev and release,
// every line whole on its stream, beside std.log's records, and each
// task's in order.
func TestProc_StdStreamInterleave(t *testing.T) {
	t.Parallel()
	for _, h := range stdLogHosts() {
		for _, mode := range cliModes {
			t.Run(h.name()+"/"+mode.name, func(t *testing.T) {
				t.Parallel()
				exe := stdLogBuild(t, h, stdStreamInterleave, mode.flags...)
				r := h.runMany(t, exe, []ioCall{{env: []string{"MK_CARRIERS=16"}, watch: 120}})[0]
				if r.code != 0 {
					t.Fatalf("exit %d\nstderr:\n%.2000s", r.code, r.stderr)
				}
				stdStreamCheck(t, "stdout", 0, stdLogLines(r.stdout))
				stdStreamCheck(t, "stderr", 1, stdLogLines(r.stderr))
			})
		}
	}
}

// stdStreamOrder writes lines between System.Stdout's buffered bytes,
// Print, PrintErr and a std.log record, and from a task that holds only an
// Io (the shape of a worker that has no System).
const stdStreamOrder = `import std.log
import std.proc

Hello(io: Io) {
    proc.StdStream.Stdout.Line(io, "hello") else {}
}

export Main(sys: &System): WriteError|OutOfMemory!void {
    var o := sys.Stdout()
    try o.Str("a1 ")
    try proc.StdStream.Stdout.Line(sys.io, "l1")
    try sys.Print("a2\n")
    try sys.PrintErr("e1 ")
    try proc.StdStream.Stderr.Write(sys.io, "w1\n".AsBytes())
    try o.Str("a3 ")
    scope s := sys.io.Scope() {
        s.go Hello(sys.io)
    }
    try log.Stdout(log.Level.Info).Info(sys.io, "r1")
    try proc.StdStream.Stderr.Line(sys.io, "")
    try proc.StdStream.Stdout.Write(sys.io, "".AsBytes())
    try o.Str("a4")
}
`

// TestProc_StdStreamOrder: a line is written after the bytes buffered
// before it, by a Writer from System.Stdout or by System.Print and
// PrintErr, before the ones written after it, with no prefix; a task with
// only an Io writes one the same way.
func TestProc_StdStreamOrder(t *testing.T) {
	t.Parallel()
	for _, h := range stdLogHosts() {
		t.Run(h.name(), func(t *testing.T) {
			t.Parallel()
			r := h.run(t, stdLogBuild(t, h, stdStreamOrder), "")
			wantOut := "a1 l1\na2\na3 hello\nINFO r1\na4"
			wantErr := "e1 w1\n\n"
			got := strings.ReplaceAll(r.stdout, "\r\n", "\n")
			gotErr := strings.ReplaceAll(r.stderr, "\r\n", "\n")
			if r.code != 0 || got != wantOut || gotErr != wantErr {
				t.Errorf("exit %d\nstdout %q\n  want %q\nstderr %q\n  want %q", r.code, got, wantOut, gotErr, wantErr)
			}
		})
	}
}

// stdStreamSimSrc: under a std.sim Io, seeds 1 to 4, four tasks each
// write three lines of 5,000 bytes to standard output, yielding between
// them; then a line through a Recorder over the process's Io to standard
// error. Each seed's lines follow a marker line.
const stdStreamSimSrc = `import std.proc
import std.sim

Task(io: Io, heap: &Heap, k: int, body: str) {
    var a := Arena.New(heap) else {
        return
    }
    defer a.Free()
    io.Yield() else {}
    for i in 0..3 {
        text := a.Fmt("k={k} i={i} {b}", (k, i, b: body)) else {
            return
        }
        proc.StdStream.Stdout.Line(io, text) else {
            return
        }
        io.Yield() else {}
    }
}

export Main(sys: &System): WriteError|OutOfMemory!void {
    var t := Text.New(sys.arena)
    for _ in 0..5000 {
        try t.Push("x")
    }
    body := t.Done()
    for seed in 1..5 {
        try proc.StdStream.Stdout.Line(sys.io, sys.arena.Fmt("seed {seed}", (seed)) else { "seed" })
        var w := try sim.Sim.New(sys.arena, Cast[u64](seed))
        io := w.Io()
        scope s := io.Scope() {
            for k in 0..4 {
                s.go Task(io, sys.heap, k, body)
            }
        }
        w.Free()
    }
    var rec := sim.Recorder.New(sys.io) else {
        fail WriteError
    }
    proc.StdStream.Stderr.Line(rec.Io(), "recorded") else {
        rec.Free()
        fail WriteError
    }
    rec.Free()
}
`

// TestProc_StdStreamSim: lines written under a std.sim Io reach the
// process's standard output whole, every task's in order, and a Recorder
// writes through to the process's standard error.
func TestProc_StdStreamSim(t *testing.T) {
	t.Parallel()
	lineRe := regexp.MustCompile(`^k=([0-3]) i=([0-2]) (x*)$`)
	for _, h := range stdLogHosts() {
		t.Run(h.name(), func(t *testing.T) {
			t.Parallel()
			r := h.run(t, stdLogBuild(t, h, stdStreamSimSrc), "")
			if r.code != 0 {
				t.Fatalf("exit %d\nstderr:\n%.2000s", r.code, r.stderr)
			}
			if got := strings.ReplaceAll(r.stderr, "\r\n", "\n"); got != "recorded\n" {
				t.Errorf("stderr %q, want %q", got, "recorded\n")
			}
			seed := 0
			var next []int
			check := func() {
				for k, i := range next {
					if i != 3 {
						t.Errorf("seed %d: task %d wrote %d lines, want 3", seed, k, i)
					}
				}
			}
			for _, l := range stdLogLines(r.stdout) {
				if strings.HasPrefix(l, "seed ") {
					if seed > 0 {
						check()
					}
					seed++
					if l != fmt.Sprintf("seed %d", seed) {
						t.Fatalf("marker %q, want seed %d", l, seed)
					}
					next = make([]int, 4)
					continue
				}
				m := lineRe.FindStringSubmatch(l)
				if m == nil || seed == 0 || len(m[3]) != 5000 {
					t.Fatalf("seed %d: a line that is no whole line: %.200q", seed, l)
				}
				k, _ := strconv.Atoi(m[1])
				i, _ := strconv.Atoi(m[2])
				if i != next[k] {
					t.Fatalf("seed %d: task %d's line %d out of order (want %d)", seed, k, i, next[k])
				}
				next[k]++
			}
			check()
			if seed != 4 {
				t.Errorf("%d seeds in standard output, want 4", seed)
			}
		})
	}
}
