# Echo

Echo is a standalone trace recorder, inspector, and deterministic replay tool written in Zig. It records what a simulation did as a trace file, replays that trace on a virtual clock, and reports the first tick where a second run diverges from the recorded one.

The first demo is a seeded job queue. It records one run, replays it to the same state checkpoints, then changes one scheduling decision and shows the first tick where the two runs differ.

The trace format codec is in place: a writer, a reader that sorts every trace into complete, incomplete, or corrupt, and a chunk index rebuilt from the verified chunks. Every byte fixture decodes or fails exactly as its JSON file says, and re-encoding the valid ones gives the same bytes. Replay runs a trace back through the job queue adapter on a virtual clock, checkpoints every tick with a SHA-256 digest of the canonical state, writes the transcript, and reports the first tick where two runs differ. The clean fixture replays byte for byte, and the controlled divergence is reported at tick 6 with both checkpoint digests. The CLI commands are listed in [BACKLOG.md](BACKLOG.md).

- [DESIGN.md](DESIGN.md) specifies the trace file format, replay rules, and the job queue demo.
- [fixtures/README.md](fixtures/README.md) describes the shared fixtures and their expected results.
- [BACKLOG.md](BACKLOG.md) is the ranked list of v1 work.

## What v1 includes

- A Zig library and a CLI with `record`, `inspect`, `replay`, and `compare` commands.
- A binary trace format that does not depend on Zig: fixed-width little-endian fields, explicit lengths, a CRC-32C after every chunk, and a terminal record that marks a clean close.
- Replay on a virtual clock through a small adapter. V1 ships one adapter, the seeded job queue, which uses SplitMix64 for randomness and integer time only.
- Comparison of two traces that reports the earliest tick where event order, observation bytes, or checkpoint digests differ.

## Out of v1

- Compression and a whole-file digest.
- Floating-point simulation or a canonical float encoding.
- A Relic runner, bytecode format, or sandbox.
- Replaying arbitrary programs, OS calls, or thread schedules.
- Live telemetry, network transport, hosted storage, and a viewer.

## Build and test

You need Zig 0.17.1. CI uses the same version on Linux and Windows.

```sh
git clone https://github.com/DanielMellen-University/Echo.git
cd Echo
zig build
zig build test
./zig-out/bin/echo version
```

The fixtures in `fixtures/` were written by `tools/gen_fixtures.py`, an independent Python reference encoder. To regenerate them and check that nothing changed:

```sh
python3 tools/gen_fixtures.py
git diff --exit-code fixtures
```

## Release check

V1 is done when Linux and Windows, on the same pinned Zig version, produce the same event order, observation bytes, per-tick checkpoint digests, and terminal result for the checked-in fixtures, and both report the same first mismatch at tick 6 on the controlled divergence fixture.

## License

MIT. See [LICENSE](LICENSE).
