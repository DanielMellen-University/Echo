# Echo

[![CI](https://github.com/DanielMellen-University/Echo/actions/workflows/ci.yml/badge.svg)](https://github.com/DanielMellen-University/Echo/actions/workflows/ci.yml)
[![License: MIT](https://img.shields.io/badge/license-MIT-blue.svg)](LICENSE)
[![Release](https://img.shields.io/github/v/release/DanielMellen-University/Echo)](https://github.com/DanielMellen-University/Echo/releases)

Echo records a simulation run to a binary trace file, replays the trace on a virtual clock, and reports the first tick where a second run stops matching the recorded one. It is a Zig library plus a command line tool, with no dependencies beyond Zig itself.

The problem it solves: two runs can end in the same final state and still have taken different paths to get there. Comparing only the end result misses that. Echo stores a state checkpoint for every tick, so a comparison can point at the earliest tick that differed, and show the records on both sides of it.

![Echo comparing two traces and reporting the first mismatch at tick 6](docs/demo.png)

The screenshot is a real run of the built-in demo: one recording of a seeded job queue, a second recording with one scheduler decision flipped at tick 6, and the comparison. Both runs end at the same final checkpoint, so an end-state check would call them identical. Regenerate it with `python3 docs/make-demo.py` after `zig build`.

## Features

- Record, inspect, replay, compare, and view traces from one CLI, or use the same code as a Zig library.
- A checkpoint for every tick, so comparisons report the first differing tick with the records from both runs, not just a pass or fail.
- Two trace containers with the same event layout: format 1.0 (the default) and format 2.0, which adds DEFLATE compression and a SHA-256 integrity digest. A 1.0 trace and a 2.0 trace can be compared against each other.
- Three things to record: a seeded integer job queue, a floating-point orbit simulation, and trusted local Relic programs.
- Inspection and replay that stream large traces in bounded memory instead of loading the whole file.
- Two viewers: an interactive terminal viewer, and a single offline HTML page that opens traces in a browser with no server.
- Reader errors are classified, not just reported: incomplete and corrupt traces exit with distinct codes and name the offset where verification stopped.

## Quick start

You need Zig 0.17.1, the version CI uses on Linux and Windows. There are no other dependencies to fetch.

```sh
git clone https://github.com/DanielMellen-University/Echo.git
cd Echo
zig build
zig build test
./zig-out/bin/echo version
```

The last command prints `echo 2.0.0 (trace format 1.0)`. The format number is the default recording format, not the program version; see [Trace formats](#trace-formats). On Windows the binary is `.\zig-out\bin\echo.exe`.

## First-run demo

The built-in demo is a job queue driven by a fixed seed (seed 6, 12 ticks, 8 jobs), so every machine records the same trace. Record it, inspect the file and its rebuilt chunk index, and replay it against the checked-in transcript:

```sh
./zig-out/bin/echo record --out clean.echo --transcript clean.transcript
./zig-out/bin/echo inspect clean.echo --index
./zig-out/bin/echo replay clean.echo --transcript replayed.transcript
cmp fixtures/replay/clean.transcript replayed.transcript
```

Reproduce the controlled tick-6 divergence where the scheduler picks the second of two equal-priority jobs at tick 6:

```sh
./zig-out/bin/echo record --out diverged.echo --reverse-tie-at 6
./zig-out/bin/echo compare clean.echo diverged.echo
```

Note the `final_checkpoint` in both recordings: it is the same. The runs part ways at tick 6 and converge again, which is exactly the case a final-state comparison cannot see. Both `replay clean.echo --reverse-tie-at 6` and `compare clean.echo diverged.echo` exit with code `1` and report:

```text
result: mismatch
first_mismatch_tick: 6
expected_checkpoint: c468d673eed978bb8b9e570371fd5f06cca864eed3dffc33360b444cba03438a
actual_checkpoint: bcde4a024d1577e722e9c0b89b456a5ca6276fc5a30bc13ca5ae74db7d37c323
```

You can also inspect the checked-in incomplete and corrupt fixtures to see the reader's classification and exit codes (`3` for incomplete, `4` for corrupt):

```sh
./zig-out/bin/echo inspect fixtures/truncated-payload.echo
./zig-out/bin/echo inspect fixtures/bad-checksum.echo
```

## Commands

| Command | What it does |
| --- | --- |
| `record` | Run a producer and write a trace file |
| `inspect` | Classify a trace (complete, incomplete, corrupt) and print its summary or chunk index |
| `replay` | Re-run a producer against a trace and verify every checkpoint |
| `compare` | Compare two traces, or two transcripts, and report the first mismatch |
| `view` | List a trace by tick in the terminal, marking the first mismatch |
| `bench` | Measure record, replay, and compare throughput (report only, no pass mark) |
| `version` | Print the Echo version and the default trace format |
| `help` | Print help for the tool or one command |

Run `echo help <command>` for the options of a single command.

## What is in a trace

A trace is a header plus a stream of records grouped into chunks. Each record is one of three kinds:

- **Inputs**: what the simulation was given at a tick, such as a job arriving.
- **Observations**: what the simulation did, such as a job starting or finishing.
- **Checkpoints**: a SHA-256 digest of the simulation state at the end of a tick.

Replay re-runs the producer on a virtual clock, feeding it the recorded inputs, and checks each checkpoint as it goes. The first checkpoint that does not match is the first tick where the rerun diverged. Compare does the same check between two trace files, without running anything. [DESIGN.md](DESIGN.md) specifies the byte layout, the replay rules, and the exit codes.

## Architecture

```mermaid
flowchart LR
    subgraph producers [Producers]
        JQ[jobqueue.zig<br/>seeded job queue]
        OR[orbit.zig<br/>floating-point demo]
        RE[relic/<br/>trusted local programs]
    end
    subgraph core [Core]
        RP[replay/<br/>virtual clock, compare]
        FM[format/<br/>codec, reader, writer]
    end
    CLI[cli/<br/>record, inspect, replay,<br/>compare, view, bench]
    TR[(.echo trace file<br/>format 1.0 or 2.0)]
    TV[viewer/<br/>terminal viewer]
    BW[browser_wasm.zig + browser/<br/>offline HTML viewer]

    JQ --> RP
    OR --> RP
    RE --> RP
    RP --> FM
    FM --> TR
    CLI --> RP
    CLI --> FM
    TR --> TV
    TR --> BW
```

`src/root.zig` is the library entry point and re-exports each part. The CLI in `src/cli/` is a thin layer over the library: argument parsing, file handling, output formatting, and exit codes. The browser viewer compiles the same format reader to WebAssembly, so the page and the CLI classify a file the same way.

### Module map

| Path | Responsibility |
| --- | --- |
| `src/format/` | Trace layout, chunk codec, writer, in-memory and streaming readers, chunk index, format 2.0 compression and digest |
| `src/replay/` | Virtual clock, recording, replay, streaming replay, comparison, transcripts |
| `src/jobqueue.zig`, `src/orbit.zig` | The two built-in producers |
| `src/relic/` | Recording and verifying trusted local Relic programs |
| `src/viewer/` | Terminal viewer model, key handling, and rendering |
| `src/cli/` | One file per command, plus argument parsing and exit codes |
| `src/browser_wasm.zig`, `browser/` | The offline browser viewer and its WASM reader |
| `src/bench.zig` | Throughput measurement behind `echo bench` |
| `tests/` | Codec, replay, CLI, format 2.0, benchmark, and reader-corpus tests |
| `fixtures/` | Checked-in traces from an independent Python encoder, with expected results |

## Terminal viewer

`echo view` lists a trace by tick, with checkpoints shown in place. It is the quickest way to look at what happened around a mismatch:

```sh
./zig-out/bin/echo view clean.echo
./zig-out/bin/echo view clean.echo --compare diverged.echo
```

In a terminal the viewer is interactive. A comparison opens on the first mismatching tick, and that tick stays marked in the list and in the summary. The keys are:

| Keys | Action |
| --- | --- |
| `j`/`k`, Down/Up | Next or previous event |
| Space/`b`, PgDn/PgUp | Page down or up |
| Ctrl-D/Ctrl-U | Half page down or up |
| `g`/`G`, Home/End | First or last event |
| `n`/`N`, Right/Left | Next or previous tick |
| `m` | Jump to the first mismatching tick |
| Enter or `d` | Event detail, with the full payload hex |
| `?` | Help |
| Esc | Back to the list, or quit from the list |
| `q`, Ctrl-C | Quit |

Without a terminal on stdin and stdout, or with `--static`, the whole listing prints at once instead, so pipes and scripts never wait for keys:

```sh
./zig-out/bin/echo view clean.echo --compare diverged.echo --static
```

Format 1.0 and format 2.0 traces both open, including one of each in a comparison. An incomplete or corrupt trace lists its verified prefix and exits with code `3` or `4`. With `--compare`, both traces must be complete with matching schema, like `compare`, and a divergence exits with code `1` after you quit the viewer.

## Browser viewer (offline)

Build the standalone page with Zig 0.17.1, then open
`zig-out/share/echo-viewer.html` directly in a current browser:

```sh
zig build browser
```

No server, network connection, or installed browser extension is needed.
Choose a baseline `.echo` file; optionally choose a second file and select
**Find first mismatch**. The viewer lists events by tick and ordinal,
marks checkpoints, and opens both event panes to the earliest difference.
Comparison requires two complete, same-schema traces and compares full
payloads even when previews are clipped. An incomplete or corrupt file
shows only its verified events and a warning with the first bad offset.

The page accepts both trace formats. Each selected file is limited to 8 MiB
on disk and 16 MiB of decoded format-2 data; each event page shows up to 100
rows with a 96-byte hexadecimal payload preview. Use `echo inspect` for
larger traces. Decoding and comparing run in a local worker. The page does
not send, store, export, or execute trace data.

CI checks the generated WASM reader with `node --test tests/browser_test.mjs`, no browser or npm dependency needed. A separate Chromium smoke test of the page itself (`node tests/browser_ui.mjs`) runs locally only, because it needs an existing Playwright installation; set `ECHO_PLAYWRIGHT_MODULE` or `ECHO_CHROMIUM_EXECUTABLE` for nondefault paths.

## Benchmarks

`echo bench` measures record, replay, and compare throughput on a fixed
seeded job queue workload (seed 6, 2000 ticks, 500 jobs, 20 iterations per
phase) and prints one line per phase. The CI test step runs the benchmark
tests on Linux and Windows and prints the same lines in the log. It is report-only: there is no pass or fail speed threshold, because shared CI runners are too noisy for one. Treat the numbers as a rough sense of scale, not a promise.

```sh
zig build bench -Doptimize=ReleaseFast
./zig-out/bin/echo bench --iterations 5
```

See [docs/benchmarks.md](docs/benchmarks.md) for how to run it, how to read
the output, and what each phase includes.

## Exit codes

The codes are part of the interface, so scripts can tell a mismatch from a damaged file without parsing output.

| Code | Meaning |
| --- | --- |
| 0 | Success or runs match |
| 1 | Divergence or mismatch detected |
| 2 | Usage or argument error |
| 3 | Incomplete trace |
| 4 | Corrupt trace, schema mismatch, or invalid transcript |
| 5 | I/O error or out of memory |

## Testing and fixtures

`zig build test` runs the unit and integration tests. The trace fixtures in `fixtures/` were written by `tools/gen_fixtures.py`, a separate Python encoder that shares no code with the Zig reader, so a format bug has to be made twice, the same way, to go unnoticed. To regenerate them and verify nothing changed:

```sh
python3 tools/gen_fixtures.py
git diff --exit-code fixtures
```

The bounded reader corpus also runs in Linux and Windows CI. Use
`zig build fuzz-traces --summary all` locally; see the [corpus guide](fixtures/fuzz/README.md)
for the seed, limits, and failure diagnostics.

## Trace formats

Echo reads both trace formats, and compare works across them. Use `record --format 2` to compress the chunk stream with deflate and add a whole-file SHA-256 integrity digest, which is worth it for traces you keep or send to someone.
Without that option, recordings are format 1.0, which keeps the original
layout. `echo version` prints `echo 2.0.0 (trace format 1.0)` because
1.0 is still the default for recording; `inspect` reports the version of
the actual file, its compression and its digest status. When a trace is
cut or corrupt, use `inspect` and the reported offset rather than trying
to replay it. See [Format 2.0](DESIGN.md#format-20).

```sh
./zig-out/bin/echo record --out compact.echo --format 2
./zig-out/bin/echo inspect compact.echo
./zig-out/bin/echo compare clean.echo compact.echo
```

## Large traces

`echo inspect` reads verified chunks from a seekable file rather than loading the whole trace into memory, so checking a big file does not need RAM to match. `--index` scans again to print the
rows after the count. Format 1.0 and 2.0 preserve the same status, offsets
and digest reporting, including on a truncated or corrupt trace.

```sh
./zig-out/bin/echo inspect compact.echo --index
./zig-out/bin/echo replay compact.echo --stream
./zig-out/bin/echo replay compact.echo --stream --reverse-tie-at 6
```

`replay --stream` supports the seeded job queue, Orbit, and Relic, in
both formats. It keeps the same result, first mismatching tick, checkpoint
digests, record details and canonical `--transcript` output as ordinary
replay. For Relic, pass the same explicit `--relic`, `--program`, stdin
and arguments as usual. `view` and `compare` still use the in-memory reader.

Streaming holds at most a chunk per cursor, fixed read and decompression
buffers, and bounded adapter state. Limits are 262,144 waiting job-queue
jobs, bodies or same-tick Orbit impulses, and the existing Relic input and
output caps. Exceeding a simulation limit reports exit 4. Keep the input
file unchanged during these passes. The format's existing 16 MiB chunk and
2 GiB uncompressed format-2 limits still apply.

| If you need to… | Use |
| --- | --- |
| Check a large file or rebuild its chunk index | `inspect` or `inspect --index` |
| Verify a large recording with an available producer | `replay --stream` |
| Read events interactively or compare two complete traces | `view` or `compare`; allow memory for the traces |
| Inspect a small trace without a native binary | Build the offline browser viewer and select the local file |

## Producers

A producer is the thing being recorded. Echo ships three: the seeded job queue used in the demo above, the Orbit simulation below, and a runner for trusted local Relic programs. Replay needs the same producer that made the trace; compare does not run anything and only needs two traces with matching schemas.

### Orbit: floating point, recorded exactly

Simulations may use floating point when every float in a payload or checkpoint uses the canonical encoding: little endian IEEE 754 bits, every NaN normalized to the canonical quiet NaN, and -0.0 normalized to +0.0. The orbit demo is a floating-point simulation built that way, with bodies on springs integrated using only addition and multiplication by exact binary constants, so its checkpoints match on Linux and Windows.

```sh
./zig-out/bin/echo record --out orbit.echo --demo orbit
./zig-out/bin/echo replay orbit.echo
./zig-out/bin/echo record --out orbit-diverged.echo --demo orbit --format 2 --reverse-tie-at 5
./zig-out/bin/echo compare orbit.echo orbit-diverged.echo
```

The comparison exits with code 1 at tick 5. For Orbit, the switch reverses the impulse at that tick rather than changing job queue tie breaking. Both recordings must use Orbit's schema.

See the floating point section of [DESIGN.md](DESIGN.md) for the encoding rules and the orbit schema.

### Relic programs

Use a trusted Relic 1.0.53 executable; the build's source revision is pinned in [src/relic/PIN](src/relic/PIN). The runner works with single-file programs and their standard library imports. Make an example file named `example.relic`:

```text
use std/os
let words = os.args()
print(words[0], os.read_line())
```

Create a file named `input.txt` containing one line, then run:

```sh
./zig-out/bin/echo record --demo relic --relic /absolute/path/to/relic --program example.relic --stdin input.txt --out run.echo -- hello
./zig-out/bin/echo replay run.echo --relic /absolute/path/to/relic --program example.relic --stdin input.txt -- hello
./zig-out/bin/echo compare run.echo run.echo
```

On Windows, run `.\zig-out\bin\echo.exe` and pass the absolute path to `relic.exe`. Use the same source bytes, stdin bytes, and arguments for replay. Nothing will execute from a trace alone. The trace contains a source fingerprint, not the source file or interpreter path. It does contain the literal arguments, stdin, stdout, stderr, and exit code; do not share it or its transcript without checking those fields. Echo runs your chosen program with your permissions, not in a security sandbox. Comparing two existing Relic traces does not run either program.

## Limits

Echo records the three producers above, and that is the scope. In particular:

- It does not record arbitrary programs, OS calls, or thread schedules. A new kind of simulation needs a producer written for it.
- Relic recording runs your chosen program with your permissions. It is not a sandbox, and a Relic trace contains the literal arguments, stdin, stdout, and stderr, so check a trace before sharing it.
- `view` and `compare` load traces into memory. Use `inspect` and `replay --stream` for files too large for that.
- The browser viewer caps each file at 8 MiB on disk (16 MiB decoded). Larger traces belong in the CLI.
- Streaming replay needs the input file to stay unchanged while it runs, and simulation state is capped (for example 262,144 waiting job-queue jobs); past a cap it exits with code 4 instead of guessing.
- Benchmarks are report-only, with no speed threshold.
- There is no live telemetry, network transport, or hosted storage. A trace is a file you keep.

## Further reading

- [DESIGN.md](DESIGN.md): the trace format, replay rules, CLI commands, and exit codes, specified in full.
- [docs/releases/v2.0.0.md](docs/releases/v2.0.0.md): what changed in 2.0.0 and how to upgrade; see also the [changelog](CHANGELOG.md) and the [1.0.0 notes](docs/releases/v1.0.0.md).
- [fixtures/README.md](fixtures/README.md): the shared fixtures and their expected results.
- [docs/benchmarks.md](docs/benchmarks.md): how to run and read `echo bench`.
- [BACKLOG.md](BACKLOG.md): milestones and what is planned next.

## License

MIT, see [LICENSE](LICENSE). Use it, fork it, or lift the trace format for your own tool.
