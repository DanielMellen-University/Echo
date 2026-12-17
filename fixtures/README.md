# Shared fixtures

These files pin the Echo v1 format and replay results before the codec, replay, and CLI are written. They were produced by `tools/gen_fixtures.py`, an independent encoder in Python that does not share code with the Zig implementation.

Every `.echo` file has a hex dump beside it (`.echo.hex`) and a JSON file (`.json`) with the expected status, reason, and decoded values. Chunk CRCs in the JSON files were computed by the Python encoder.

`zig build test` runs `tests/fixtures_test.zig`, which reads these files from the repository root and checks every expected status.

## Files

| File | What it is | Expected result |
| --- | --- | --- |
| `splitmix64.txt` | First three raw SplitMix64 words for seeds 0 and 1 | Matches the vectors in DESIGN.md |
| `minimal-closed.echo` | Header plus terminal record, no events | complete |
| `seeded-jobqueue.echo` | Seed 6 job queue run, 12 ticks, 8 jobs, 5 event chunks, tied events at the same tick, and an optional opaque record at tick 2 whose payload contains NUL bytes | complete, 32 events |
| `canonical/states.json` | Canonical state bytes and SHA-256 after each tick, plus the tick 0 state with its first two queued jobs swapped | swapped queue changes the digest |
| `canonical/state-tick6.bin` | Canonical state bytes after tick 6 | SHA-256 equals the tick 6 checkpoint |
| `truncated-header.echo` | Cut inside the header of event chunk 1 | incomplete, unverified tail, verified prefix is chunk 0 |
| `truncated-payload.echo` | Cut inside the payload of event chunk 1 | incomplete, unverified tail |
| `truncated-checksum.echo` | Cut inside the CRC of event chunk 1 | incomplete, unverified tail |
| `truncated-end_marker.echo` | Cut inside the end marker of event chunk 1 | incomplete, unverified tail |
| `truncated-file-header.echo` | First 20 bytes of the file | corrupt, short file header |
| `missing-terminal.echo` | Terminal chunk removed at a clean chunk boundary | incomplete, missing terminal |
| `trailing-bytes.echo` | Three bytes after the terminal record | corrupt, trailing bytes |
| `bad-checksum.echo` | One payload byte of event chunk 1 flipped, chunk complete | corrupt, bad checksum |
| `bad-checksum-middle.echo` | One payload byte of event chunk 2 flipped, later chunks intact | corrupt, bad checksum, no resync |
| `unsupported-major.echo` | Major version 2 | corrupt, unsupported major |
| `unknown-required.echo` | Unknown class 0x41 without the optional flag | corrupt, unknown required record |
| `unknown-optional.echo` | Extra unknown class 0x42 with the optional flag at tick 2 | complete, optional records skipped |
| `other-producer.echo` | Producer id 7 and schema id 9 | complete for inspection |
| `oversized-chunk.echo` | Chunk payload length set to 4294967280 | corrupt, chunk too large, rejected before allocating |
| `event-spill.echo` | Event length runs past the end of its chunk, CRC recomputed | corrupt, event spill |
| `event-count-mismatch.echo` | Chunk event count one too high, CRC recomputed | corrupt, event count mismatch |
| `backwards-tick.echo` | Last record of tick 3 and first record of tick 4 swapped | corrupt, backwards tick |
| `duplicate-ordinal.echo` | Second record of tick 0 repeats ordinal 0 | corrupt, duplicate ordinal |
| `index/seeded-jobqueue.index.json` | Chunk index rebuilt from the seeded trace | same index on every scan |
| `index/truncated-payload.index.json` | Chunk index rebuilt from a truncated trace | only chunk 0 indexed |
| `replay/clean.transcript` | Canonical transcript of the clean seed 6 run | replay matches it twice |
| `replay/diverged.transcript` | Transcript with the tick 6 tie broken the other way | differs first at tick 6 |
| `replay/divergence.json` | Expected and actual records and checkpoint digests at tick 6 | first mismatch tick 6, final checkpoints equal |
| `MANIFEST.md` | Generated list of the files above | |

## Transcript format

One line per record: tick, ordinal, class name, payload hex, separated by spaces. Optional records are left out.
