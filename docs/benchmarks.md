# Replay speed benchmarks (EC-009)

Echo ships a small benchmark that measures how fast it can record, replay,
and compare traces on a fixed workload. CI runs the benchmark tests on
every build, on Linux and Windows, and prints the results in the job log
(the fixed workload shape at reduced iterations, from the test step).

The benchmark is **report-only**. There is no pass or fail speed threshold,
in CI or anywhere else: shared CI runners vary too much run to run for a
hard threshold to mean anything, and a flaky red build would teach everyone
to ignore it. The numbers exist so a large slowdown is visible when someone
looks, and so changes that touch the hot paths can be compared before and
after on the same machine.

The only assertion is a deliberately generous floor in the test suite
(`tests/bench_test.zig`): every phase must clear 100 records per second on
the fixed workload shape. A healthy run is orders of magnitude faster than
that, so crossing the floor means a hang or a pathological regression, not
normal variance. It is a smoke alarm, not a speed limit.

## Running it

With Zig 0.17.1:

```sh
zig build bench -Doptimize=ReleaseFast
```

Always use `ReleaseFast` (or `ReleaseSafe`)
when comparing numbers: a plain `zig build bench` runs a debug build, which
is far slower and only useful for checking the command works.

You can also run the installed binary directly, and override the workload:

```sh
zig build -Doptimize=ReleaseFast
./zig-out/bin/echo bench
./zig-out/bin/echo bench --iterations 5
./zig-out/bin/echo bench --seed 9 --ticks 5000 --jobs 1000 --iterations 10
zig build bench -Doptimize=ReleaseFast -- --iterations 5
```

Options: `--seed`, `--ticks`, `--jobs`, and `--iterations`, defaulting to
the fixed workload below. `echo help bench` prints the same list. Invalid
values (zero, or absurdly large) exit with code 2 like other usage errors.

## The fixed workload

| Setting | Value |
| --- | --- |
| Seed | 6 |
| Ticks per iteration | 2000 |
| Jobs per iteration | 500 |
| Iterations per phase | 20 |
| Records per iteration | 3488 |
| Trace bytes per iteration | 163776 |

The workload is the seeded job queue demo at a larger scale: every tick
emits a checkpoint, and the 500 jobs arrive, start, and finish across the
2000 ticks. It is fixed on purpose. Changing the defaults changes what CI
prints, so treat them as part of the benchmark definition: if they ever
change, say so in the commit and expect the printed numbers to jump for
that reason alone.

Setup is not timed. The trace is materialized once, then each phase repeats
its work 20 times. Every iteration verifies it reproduced the fixed
workload (same record count, same trace size, replay matches, compare
finds no mismatch), so a fast number cannot come from silently doing less
work. Timing uses a monotonic clock, so wall clock adjustments do not
distort a phase.

## What each phase measures

- **record**: run the seeded job queue from scratch and encode the
  complete trace, every iteration. This is the work `echo record` does
  before writing the file: simulation, checkpoint digests, chunk framing,
  and CRC-32C.
- **replay**: decode the prepared trace and replay it on the virtual
  clock, verifying every record against the recording, every iteration.
  This is the work `echo replay` does after reading the file.
- **compare**: find the first mismatch between the recorded and replayed
  runs, every iteration. This is the in-memory core of `echo compare`
  after both traces are read, so it is expected to be far faster than the
  other two phases. Its byte throughput is reported on the same basis
  (trace bytes per iteration) so the three lines stay comparable.

File I/O is not included in any phase. The benchmark measures the codec,
the simulation, and the comparison, not the disk.

## Reading the output

```text
bench workload: seed=6 ticks=2000 jobs=500 iterations=20
bench trace: records=3488 bytes=163776
bench record: iterations=20 elapsed_ms=58.977 records_per_sec=1182833 mib_per_sec=52.97
bench replay: iterations=20 elapsed_ms=70.026 records_per_sec=996197 mib_per_sec=44.61
bench compare: iterations=20 elapsed_ms=0.646 records_per_sec=107933649 mib_per_sec=4833.16
bench note: report only, no pass or fail threshold; see docs/benchmarks.md
```

- `bench workload` and `bench trace` pin down exactly what ran. If these
  differ between two runs, the phase lines are not comparable.
- `elapsed_ms` is the total time for all iterations of the phase.
- `records_per_sec` is the headline throughput: records processed across
  all iterations, divided by the phase time. Higher is faster.
- `mib_per_sec` is the same idea in trace bytes. For record and replay it
  tracks how fast trace data is produced or consumed; for compare it is a
  normalized figure, not bytes actually read.

The sample above is one run on one machine, included so the format is
concrete. Your numbers will differ. What matters is the same machine, same
build mode, same workload, before and after a change. Expect run-to-run
variance of a few percent locally and more on CI; treat anything inside
that band as noise, and look for changes that move a phase by a large
factor or keep moving it the same direction across runs.

If a phase ever looks wrong, first check the workload line, then that you
built with `-Doptimize=ReleaseFast`, then rerun with more iterations
(`--iterations 100`) to shrink the noise before concluding anything.

## CI status

The benchmark lines in CI logs currently come from the test step:
`tests/bench_test.zig` runs the fixed workload shape (fewer iterations, debug
build) and prints the report, so the numbers are a smoke signal rather than
comparable throughput. A dedicated CI step running
`zig build bench -Doptimize=ReleaseFast` is the intended end state, but
adding it needs a token with workflow scope, which the current automation
token does not have (the workflow edit is rejected by the GitHub API). Until
that lands, use the local `ReleaseFast` command above for numbers you intend
to compare.
