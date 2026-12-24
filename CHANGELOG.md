# Changelog

All notable changes to Echo are listed here.

## 2.0.0

This version adds a compressed trace format, more replay producers and two viewers. Existing format 1.0 traces stay readable, and format 1.0 is still the default for new recordings.

### Added

- Opt-in trace format 2.0: `record --format 2` writes a raw-DEFLATE chunk stream and a whole-file SHA-256 integrity digest. You can compare complete traces across containers when their producer schemas match.

- Replay speed benchmarks (EC-009): `echo bench` and `zig build bench` measure record, replay, and compare throughput on a fixed seeded job queue workload (seed 6, 2000 ticks, 500 jobs, 20 iterations) and print one line per phase. The CI test step runs the benchmark tests and prints the lines on Linux and Windows, report-only with no pass or fail threshold; the test suite asserts only a generous 100 records per second floor. See docs/benchmarks.md.

- Bounded-memory `inspect` and opt-in `replay --stream` for format 1.0 and 2.0 job queue, Orbit and Relic traces, with unchanged classification, offsets, checkpoint digests, first mismatch reports and canonical transcripts.

- Standalone offline browser viewer: `zig build browser` packages the bounded trace decoder, tick pages, checkpoint display and earliest-mismatch comparison into a locally opened HTML file.

- Terminal viewer: `echo view <trace.echo>` lists a trace by tick with checkpoints in place and navigation keys (j/k and arrows, paging, g/G, tick steps, event detail, help, q to quit). `--compare <other.echo>` marks and opens on the first mismatching tick. Without a terminal, or with `--static`, the whole listing prints at once. Format 1.0 and 2.0 traces open, incomplete and corrupt traces list their verified prefix, and exit codes match the other commands.
- Canonical f32 and f64 encoding for float simulations: little endian IEEE 754 bits, NaN normalized to the canonical quiet NaN, -0.0 normalized to +0.0, subnormals and infinities exact, and non-canonical bytes rejected on decode.
- The orbit demo, a floating-point simulation of bodies on springs recorded as producer 2, schema 2. `echo record --demo orbit` records it and `echo replay` verifies it with identical checkpoints on Linux and Windows.

- Relic producer for recording and replaying trusted single-file programs against pinned Relic 1.0.53, with byte-matching source and explicit arguments and stdin on replay.

- Bounded deterministic reader tests cover both trace formats, and v2 footer recovery reuses hash state instead of repeating work.

## 1.0.0

First stable release. Echo records seeded job queue runs as binary traces, inspects and classifies trace files, replays traces on a virtual clock, and reports the first tick where two runs diverge.

### Added

- Trace format 1.0 codec: 36 byte file header, chunk framing with a CRC-32C and end marker per chunk, typed events, and a terminal record that marks a clean close.
- Reader that classifies every trace as complete, incomplete, or corrupt, reports the reason and the first bad offset, and never resynchronizes past damage.
- Chunk index rebuild over the verified prefix of a trace.
- Seeded job queue adapter with SplitMix64 randomness, integer time, and canonical state bytes hashed with SHA-256 for checkpoints.
- Replay on a virtual clock that verifies a recorded trace against a fresh run, and comparison of two traces or transcripts that reports the earliest mismatching tick with both checkpoint digests.
- Command line interface with `record`, `inspect`, `replay`, `compare`, `version`, and `help`, and exit codes 0 to 5.
- Shared fixtures written by an independent Python encoder, checked by `zig build test`.
- CI on Linux and Windows with Zig 0.17.1.

### Fixed

- `echo record` and `echo replay` now refuse a `--transcript` path that names the trace file, instead of overwriting the trace with transcript text and exiting 0.
- `echo version` and `echo help` now reject extra arguments with exit code 2.
- Running out of memory, for example `echo record --ticks 2 --jobs 4294967295` or a very large `--ticks`, now prints `echo: out of memory` and exits with code 5, instead of printing a stack trace and exiting with code 1. The same applies to `inspect`, `replay`, and `compare`.
- `echo compare --transcript` now reports out of memory with exit code 5, instead of calling the transcript invalid with exit code 4.

### Compatibility

- Traces use format 1.0. The bytes of the v1 fixtures are pinned by SHA-256 in `fixtures/v1.sha256`. Later versions that add compression and a whole file digest will keep reading format 1.0 traces. See the Compatibility section of [DESIGN.md](DESIGN.md).
