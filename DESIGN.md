# Echo design

This document fixes the Echo v1 trace format and the rules for deterministic replay. The shared fixtures in `fixtures/` pin these bytes. If code and this document disagree, settle it against the fixtures and update one of them on purpose.

## Goals

Echo records the inputs and key outputs of a run, replays the run on a virtual clock, and finds the first tick where another run diverges. The format is producer neutral. A later producer, such as a Relic runner, can write the same envelope with its own schema.

## Encoding rules

- Every integer is fixed width and little endian.
- Every variable length field has an explicit length.
- No Zig structs, enum layouts, `usize` values, pointers, or native endian memory are written to disk.
- Lengths and length arithmetic are checked before allocating or slicing.
- Chunks are not compressed in format 1.0. Format 2.0 compresses the whole chunk stream, see Format 2.0.

## File layout

```text
file header
event chunk 0
event chunk 1
...
terminal chunk
```

### File header (36 bytes)

| Offset | Size | Field | Value in v1 |
| --- | --- | --- | --- |
| 0 | 4 | magic | `ECHO` (45 43 48 4f) |
| 4 | 2 | major version | 1 |
| 6 | 2 | minor version | 0 |
| 8 | 2 | header length | 36 or more |
| 10 | 2 | flags | 0 |
| 12 | 4 | producer id | 1 for the job queue demo, 0 for none |
| 16 | 4 | producer version | 1 |
| 20 | 2 | schema id | 1 for the job queue state, 0 for none |
| 22 | 2 | schema version | 1 |
| 24 | 2 | tick unit | 1 means one simulation step |
| 26 | 2 | reserved | 0 |
| 28 | 8 | seed | u64 seed of the run |

A reader rejects a major version other than 1. A higher minor version is accepted, and header bytes past offset 36 up to the header length are skipped. A file shorter than the header length is corrupt (`short_file_header`), not an empty trace.

### Chunk

Each chunk, including the terminal chunk, has a 32 byte header, a payload, a CRC-32C, and a 4 byte end marker.

| Offset | Size | Field | Notes |
| --- | --- | --- | --- |
| 0 | 4 | chunk magic | `ECHC` (45 43 48 43) |
| 4 | 2 | chunk type | 1 event chunk, 2 terminal chunk |
| 6 | 2 | flags | 0 |
| 8 | 4 | sequence | starts at 0 and increases by 1 for every chunk |
| 12 | 4 | payload length | bytes of payload, at most 16 MiB |
| 16 | 8 | first tick | tick of the first event in the chunk; final tick for the terminal chunk |
| 24 | 4 | event count | number of events in the payload; 0 for the terminal chunk |
| 28 | 4 | reserved | 0 |
| 32 | n | payload | events, or the terminal record |
| 32 + n | 4 | CRC-32C | over the 32 byte chunk header and the payload |
| 36 + n | 4 | end marker | `EHCE` (45 48 43 45) |

The end marker lets a reader tell a chunk that was cut off from a complete chunk whose checksum is wrong.

### Event

| Offset | Size | Field | Notes |
| --- | --- | --- | --- |
| 0 | 4 | body length | bytes that follow this field, 20 plus the payload length |
| 4 | 1 | class | 1 input, 2 observation, 3 state checkpoint, other values are extensions |
| 5 | 1 | flags | bit 0 set means optional |
| 6 | 2 | reserved | 0 |
| 8 | 8 | tick | virtual tick |
| 16 | 4 | ordinal | position within the tick, starts at 0 |
| 20 | 4 | payload length | |
| 24 | n | payload | opaque to the common reader |

Events are ordered by (tick, ordinal). Ticks never go backwards. Within one tick, ordinals strictly increase. A chunk never splits an event.

An unknown class with the optional flag is skipped, but it still takes part in the (tick, ordinal) order. An unknown class without the optional flag is an error.

### Terminal record

The terminal chunk has chunk type 2 and a 44 byte payload.

| Offset | Size | Field |
| --- | --- | --- |
| 0 | 8 | event chunk count |
| 8 | 8 | total event count, including skipped optional events |
| 16 | 8 | input count |
| 24 | 8 | observation count |
| 32 | 8 | checkpoint count |
| 40 | 1 | status, 0 means completed |
| 41 | 1 | reserved, 0 |
| 42 | 2 | reserved, 0 |

The terminal record proves the writer finished. There is no whole file checksum in v1.

## CRC-32C

CRC-32C (Castagnoli): reflected polynomial `0x82F63B78`, initial value `0xFFFFFFFF`, final xor `0xFFFFFFFF`. The check value for the ASCII string `123456789` is `0xE3069283`. The CRC covers the chunk header and payload only, not the CRC field or the end marker.

## Reader results

A reader reports one of three outcomes:

- **Complete.** Every chunk verifies and is in sequence, the terminal record matches the counts and final tick that were read, and nothing follows it.
- **Incomplete.** The file ends inside the last chunk, or after a valid chunk without a valid terminal record. The reader returns the verified prefix and marks the trace incomplete. Bytes of the unfinished tail are never trusted, and a damaged final length is treated the same way, as an unverified tail.
- **Corrupt.** A complete chunk fails its CRC, or verified data breaks a rule: bad magic, unsupported major version, sequence gap, event spilling past its chunk, event count mismatch, unknown required record, backwards tick, repeated ordinal, terminal counts that disagree, or bytes after the terminal record. The reader reports the offset of the failing chunk or event and does not skip ahead to resynchronize.

The codec in `src/format/` settles the cases the list above leaves open:

- A chunk is framed when its 32 byte header, payload, CRC, and end marker are all present. The reader checks, in order: chunk magic, the 16 MiB payload limit, that the whole chunk is present, the end marker, the CRC, then the sequence. A wrong chunk magic, a missing end marker, or a chunk cut short is an unverified tail, because the length that located it cannot be trusted. A payload length over the limit is corrupt (`chunk_too_large`) and is rejected before anything is sliced.
- The first event of an event chunk must carry the chunk's first tick (`first_tick_mismatch`). An event chunk with no events is accepted. A chunk type other than 1 or 2 is corrupt (`unknown_chunk_type`).
- Flags and reserved fields are written as 0 and ignored on read, so a later minor version can use them. The terminal status byte is reported, not checked.
- Errors inside an event chunk (event spill, ordering, unknown required class) report the offset of the event. Errors about a whole chunk report the chunk offset. A trailing bytes error reports the first byte after the terminal chunk, a bad header length reports offset 8, and an unsupported major reports offset 4.
- Events of a chunk that fails are dropped, so the returned events always come from verified chunks.

A chunk index can be rebuilt by scanning the verified chunks. It never includes unverified tail bytes, and repeated scans give the same index.

## Canonical state and digests

Each producer schema defines its own canonical state encoding. The job queue schema uses a fixed field order, fixed widths, stable job ids, and queue order as is. A future schema with maps writes keys in sorted byte order. Canonical state never contains pointers, addresses, `usize`, or wall clock fields.

A checkpoint event carries the 32 byte SHA-256 digest of the canonical state. The generic reader compares digests and does not interpret state. Digests are only comparable under the same schema id and schema version. A schema mismatch is an error, not a divergence.

## Deterministic replay

A replay starts from the same adapter, the same initial state, and the recorded inputs. Two runs count as the same run only when all of these match:

1. The same events in the same (tick, ordinal) order.
2. The same canonical observation bytes in that order.
3. The same checkpoint digest at the same ticks.
4. The same terminal state, stop reason, and final tick.

A matching final digest alone is not a pass, because a run can diverge and later converge. The controlled divergence fixture does exactly that: its final checkpoint equals the clean run, but it first differs at tick 6. Echo reports the earliest mismatch. The demo writes a checkpoint every tick, so a state only divergence is pinned to its tick.

Platform differences are ruled out as follows:

- Integer width: fixed width fields on disk and explicit integer types in the adapter. Overflow is checked, except where SplitMix64 requires wrapping.
- Order: scheduler ties are broken by priority, then lowest job id. Never by hash order or thread completion order.
- Floating point: none in v1. Time, durations, and priorities are integers.
- Clock and randomness: virtual time comes from the recorded events, and randomness comes from SplitMix64 seeded from the header.

### Transcript

Replay results are compared as a canonical transcript, one line per record:

```text
<tick> <ordinal> <input|observation|checkpoint> <payload hex>
```

Chunk boundaries and optional records are not part of the transcript.

## Seeded job queue demo

- One worker. The run lasts a fixed number of ticks, 12 in the fixtures.
- The seed is the u64 in the file header.
- Setup draws the jobs from SplitMix64 in job id order. For each job it draws an arrival tick in [0, ticks), a service time in [1, 5], and a priority in [0, 2].
- Each tick runs in this order:
  1. Jobs whose arrival tick is this tick join the back of the queue, in job id order. Each arrival is an input event.
  2. If the worker is idle and the queue is not empty, it starts the waiting job with the highest priority, lowest job id on a tie. This is an observation event.
  3. If a job is running, its remaining service time drops by 1. If it reaches 0, the job finishes at the end of this tick. This is an observation event.
  4. A checkpoint event records the state digest at the end of the tick.
- Input payload (16 bytes): kind u8 = 1 (arrival), priority u8, service u8, reserved u8, job id u32, arrival tick u64.
- Observation payload (8 bytes): kind u8 (1 start, 2 finish), priority u8, reserved u16, job id u32.
- Checkpoint payload: 32 byte SHA-256 digest.

Canonical state for schema 1:

| Size | Field |
| --- | --- |
| 23 | domain tag `echo.jobqueue.state.v1` followed by a zero byte |
| 8 | seed |
| 8 | SplitMix64 state after setup |
| 8 | virtual clock, the number of finished ticks |
| 1 | running flag, 1 if a job is running |
| 1 | running job priority, 0 if idle |
| 1 | running job remaining service, 0 if idle |
| 1 | reserved, 0 |
| 4 | running job id, 0 if idle |
| 4 | queue length |
| 4 | completed count |
| 4 | started count |
| 8 each | queued jobs in queue order: id u32, priority u8, service u8, reserved u16 |

The digest is SHA-256 over these bytes, domain tag included.

### SplitMix64

State starts at the seed, zero included. Each call advances, then mixes, with wrapping arithmetic and no warmup:

```text
state = state + 0x9E3779B97F4A7C15
z = state
z = (z xor (z >> 30)) * 0xBF58476D1CE4E5B9
z = (z xor (z >> 27)) * 0x94D049BB133111EB
return z xor (z >> 31)
```

A bounded draw in [0, n) takes the lowest k bits of each word, where k is the number of bits needed for n - 1, and rejects values of n or more. Both platforms then consume the same words.

Test vectors, first three raw words:

| Seed | Word 1 | Word 2 | Word 3 |
| --- | --- | --- | --- |
| 0 | e220a8397b1dcdaf | 6e789e6aa1b965f4 | 06c45d188009454f |
| 1 | 910a2dec89025cc1 | beeb8da1658eec67 | f893a2eefb32555e |

Reference: https://prng.di.unimi.it/splitmix.c

The fixture seed is 6. At tick 6 the scheduler has two waiting jobs with equal priority. The diverged run picks the second one there.

### Replay

The replay in `src/replay/` settles the cases the rules above leave open:

- Replay needs a complete trace whose header carries schema id 1 and schema version 1. An incomplete or corrupt trace, or another schema, is an error before any tick runs.
- Setup draws the jobs from the header seed, so the generator state in the canonical state matches the recording. The run length is the final tick plus one and the job count is the number of input events, because every job arrives once. Arrivals come from the recorded input events, not from the draws.
- The virtual clock runs every tick from 0 to the final tick, including ticks with no recorded events.
- Verification compares the recorded events, optional ones left out, against the replay, with the recording as the expected side. The first mismatch is the lowest tick whose records differ in count, ordinal, class, or payload, or that only one run has. It reports both runs' records at that tick and the last checkpoint digest of each, if there is one.
- Transcript lines end in a line feed. The parser also accepts a carriage return before it, so a CRLF checkout still compares equal.

## CLI

The CLI in `src/cli/` exposes five trace commands plus `bench`, `version`, and `help`:

- `echo record --out <path> [--seed <u64>] [--ticks <u32>] [--jobs <u32>] [--reverse-tie-at <tick>] [--transcript <path>]` writes a complete trace. The default producer is the seeded job queue (seed 6, 12 ticks, 8 jobs); `--demo orbit` selects Orbit and `--demo relic` selects an explicitly provided local Relic program. `--format 2` selects the compressed container; without it the command writes format 1.0.
- `echo inspect <trace.echo> [--index]` classifies the trace as `complete`, `incomplete`, or `corrupt`, prints its header, chunk, and event counts, and with `--index` prints the rebuilt chunk index over verified chunks.
- `echo replay <trace.echo> [--stream] [--reverse-tie-at <tick>] [--transcript <path|->]` dispatches a complete trace by producer schema: job queue 1.1, Orbit 2.1, or Relic 3.1. The simulations run on the virtual clock; Relic requires the explicit local invocation described below. Replay verifies against the recorded trace and reports a match or the first differing tick with checkpoint and record details. Passing `--transcript -` writes the canonical transcript directly to stdout.
- `echo compare [--transcript] <expected> <actual>` compares two complete traces with matching schema id and version (or two canonical transcripts when `--transcript` is passed) and reports the earliest mismatching tick.
- `echo view <trace.echo> [--compare <other.echo>] [--static]` lists a trace by tick in the terminal, with checkpoints in place and navigation keys. With `--compare` it marks the first tick where the two traces diverge. Without a terminal on stdin and stdout, or with `--static`, it prints the whole listing at once.

- `echo bench [--seed <u64>] [--ticks <u32>] [--jobs <u32>] [--iterations <u32>]` measures record, replay, and compare throughput on a fixed seeded job queue workload (default seed 6, 2000 ticks, 500 jobs, 20 iterations per phase) and prints one line per phase. It is report-only, with no pass or fail threshold; the CI test step runs the benchmark tests and prints the lines on Linux and Windows, and a dedicated `zig build bench -Doptimize=ReleaseFast` CI step is pending a workflow-scope token (see docs/benchmarks.md). The core is `src/bench.zig`, the command is `src/cli/bench.zig`, and docs/benchmarks.md explains how to run and read it.

`record` and `replay` reject a `--transcript` path that names the trace file being written or read, with exit code 2, so a transcript never overwrites a trace. `echo version` prints `echo 2.0.0 (trace format 1.0)`. The suffix describes the default recording format, not every readable format. `version` and `help` reject extra arguments with exit code 2. When a command runs out of memory, for example `record` with a very large `--jobs` or `--ticks`, or `replay` of a very large trace, it prints `echo: out of memory` and exits with code 5. `compare --transcript` reports the same instead of calling the transcript invalid.
Exit codes:

| Code | Meaning |
| --- | --- |
| 0 | Success or runs match |
| 1 | Divergence or mismatch detected |
| 2 | Usage or argument error |
| 3 | Incomplete trace |
| 4 | Corrupt trace, schema mismatch, or invalid transcript |
| 5 | I/O error or out of memory |

### Terminal viewer

The viewer core in `src/viewer/` is pure: a model over the trace, navigation state, key decoding, and rendering to a text buffer, all tested without a terminal. The command in `src/cli/view.zig` owns terminal input and output, and `src/cli/terminal.zig` owns raw mode: termios on Linux, console mode with virtual terminal input and processing on Windows, with the saved mode restored on every exit. Arrow, page, home, and end keys arrive as the same escape sequences on both.

The listing header carries the reader status, format, and event counts. Events list under tick headers in (tick, ordinal) order, optional extension events included and marked. Payload hex truncates on a listing line; the detail frame shows the full payload. Keys: `j`/`k` and Down/Up move by event, Space/`b` and PgDn/PgUp page, Ctrl-D/Ctrl-U move half a page, `g`/`G` and Home/End jump to the ends, `n`/`N` and Right/Left step by tick, `m` jumps to the first mismatching tick, Enter or `d` shows event detail, `?` shows help, Esc goes back or quits from the list, and `q` or Ctrl-C quits. End of input also quits.

Exit codes match the other commands. Viewing one trace exits 0, 3, or 4 by its reader status, listing the verified prefix of an incomplete or corrupt trace. With `--compare`, both traces must be complete with matching schema, as in `compare`, and the exit code is 1 when they diverge and 0 when they match, reported after the viewer closes. Format 1.0 and format 2.0 traces both open, including one of each in a comparison. A comparison opens on the first mismatching tick.

## Release check

Use a clean checkout and the pinned Zig version. `zig build test
--summary all` checks the existing bytes in `fixtures/v1.sha256` and
runs the installed CLI against the checked-in trace and a new recording
of fixture seed 6. Canonical transcripts must match, and the controlled
tick-6 run must report the first mismatch with the expected and actual checkpoint digests. A newly recorded format 2.0 trace must also compare equal to the
matching format 1.0 trace. Do not regenerate fixtures as part of this
gate: changes under `fixtures/` are not expected for this release.

Run `zig build browser` and `node --test tests/browser_test.mjs` for the
standalone reader. This checks the compiled WASM interface, not browser
input controls; the optional Chromium smoke is documented in the README.
Verify Linux and Windows CI on the exact proposed release commit before
handing it off for publication.

## Scope of 2.0.0

Compression, canonical floating point, trusted local Relic replay, and
local viewers were outside 1.0.0 and are now implemented. Echo still does
not define a public bytecode format, isolate untrusted programs, capture
arbitrary OS calls or thread schedules, or provide live network telemetry,
remote transport, or hosted storage. Digests detect integrity problems;
they do not authenticate who wrote a file.


## Compatibility

Echo 2.0.0 reads and writes both containers. Format 1.0's layout and
fixture bytes are unchanged. A container version describes the framing;
a producer schema describes event payloads. Reading a container does not
imply that its producer can be replayed.

| Executable | Default write | Optional write | Read |
| --- | --- | --- | --- |
| Echo 1.0.0 | 1.0 | None | 1.0 |
| Echo 2.0.0 | 1.0 | 2.0 (`record --format 2`) | 1.0 and 2.0 |

The current replayers handle known schemas only. A comparison can span
containers, but both complete traces must have matching schema IDs and
versions. For a trace intended to replay with Echo 1.0.0, use both
format 1.0 and the job queue producer.

- Every trace written by Echo 1.0.0 has major version 1 and minor version 0 in the file header, and Echo 1.0.0 reads any trace with major version 1.
- Traces written by earlier Echo builds use the same format 1.0 bytes. The shared fixtures in `fixtures/` are the reference for those bytes, and `fixtures/v1.sha256` pins their SHA-256 digests. `zig build test` fails if any pinned fixture changes.
- Format 2.0 adds compression and a whole file digest without changing the format 1.0 layout. Readers that support format 2.0 keep reading format 1.0 traces, so a trace recorded by 1.0.0 stays readable. Echo 1.0.0 does not read format 2.0 traces and reports them as corrupt (`unsupported_major`).
- A change that format 1.0 readers cannot read would raise the major version, and a 1.0 reader rejects any other major version as corrupt (`unsupported_major`).

## Offline browser trace viewer

`zig build browser` emits one HTML file with repository-owned CSS, JavaScript,
and the trace scanner compiled as a freestanding WebAssembly module.
The module imports no host functions. The browser uses a worker built from
the embedded script, a restrictive content policy with network connections
disabled, and two explicitly selected files. It does not read other paths,
persist state, send telemetry or provide a host execution adapter.

The decoder uses the native streaming codec for framing, footer/digest
verification, bounded raw-DEFLATE, exact verified offsets, and trace
classification. Browser input and inflated-body limits are checked before
allocating decoded records. The wasm ABI maintains two byte slots and a
fixed JSON response buffer; the module has a 96 MiB memory ceiling. A page
reopens a verified cursor and retains at most one chunk, not a per-file
event table. Selection and page generations drop stale responses. All
user-derived DOM values are text nodes; payload previews are hexadecimal.

Tick values cross the API as decimal strings, so JavaScript cannot round a
64-bit tick. Comparison walks both complete same-schema streams in order,
skips optional records, and compares tick, ordinal, class and the entire
payload before reporting a mismatch. Relic comparison validates the
required records without running a host. Per-side page indices point to
the first event of the mismatch tick when present.

## Bounded reader and job-queue replay

The memory and streaming readers share header, chunk, event, terminal,
and container classification logic. The scanner verifies framing and
CRC before tallying or exposing a chunk. A cursor borrows event payloads
only until the next read can replace that chunk. No event or chunk table
is retained by `inspect`; `--index` makes a second scan so rows can be
written without accumulating an index.

The seekable format-2 path searches for a matching footer with a fixed
window over file bytes. It validates the exact compressed and decoded
lengths with the standard raw-DEFLATE decoder before scanning chunks.
The chunk scan reopens the same bounded compressed range and retains
only the decoder window rather than an inflated image. File- and
logical-offset reporting follows the same rules as the memory path.

The streaming job-queue and Orbit verifiers preflight the trace, then
use independent cursors to feed inputs and compare each expected record
to the existing simulation's generated output. The job queue derives
the setup RNG state without a job table and feeds arrivals individually.
Orbit retains only its live bodies and a capped, reusable impulse list
for the current tick. Both retain only counts and checkpoint payloads at
the first mismatching tick while continuing to validate the simulation.
The CLI makes additional bounded passes to print exact mismatch records
and canonical transcripts. Named transcript files are staged beside the
destination and replaced after successful generation.

The Relic path skips optional records and retains only three required
payloads under the existing invocation and captured-output caps. It
validates those records before reusing the ordinary explicit local
program, pinned executable, argument and stdin checks. A trace does not
name anything to execute. It does not rerun the program to print output.

The waiting job queue, Orbit bodies, and same-tick Orbit impulses are
each capped at 262,144. The file contents must be stable across passes.
The default replay path, viewer and comparison remain available
unchanged; streaming replay is selected by `--stream`.


## Format 2.0

Format 2.0 stores the same chunk stream as format 1.0, compressed, and ends with a footer that holds a SHA-256 digest of the whole file. The chunk, event, and terminal layouts are unchanged.

### File layout

```text
file header (36 bytes or more)
deflate stream of the format 1.0 chunk stream
footer (56 bytes)
```

The chunk stream is everything a format 1.0 trace holds after its file header: the event chunks and the terminal chunk, byte for byte.

### File header

The header has the format 1.0 layout, with these fields changed:

| Offset | Size | Field | Value in format 2.0 |
| --- | --- | --- | --- |
| 4 | 2 | major version | 2 |
| 6 | 2 | minor version | 0 |
| 10 | 2 | flags | bit 0 set, the format 2.0 container flag |
| 26 | 2 | compression | 1, raw deflate |

A file is read as format 2.0 when its header has major version 2 and flag bit 0 set, or when a footer with a matching digest is found. The second rule matters because a flipped bit can turn the version or flag fields into something else, and the digest still identifies the file. The reader checks the end first and then checks earlier positions in one forward pass with incremental hashing, keeping the latest verified footer. The scan's work grows linearly with the file length. A file with major version 2 and flag bit 0 clear is not a format 2.0 trace, so fixtures/unsupported-major.echo stays corrupt (unsupported_major).

### Compression

The chunk stream is compressed with raw DEFLATE (RFC 1951), without a zlib or gzip wrapper, at the default level of the Zig standard library. The encoder is deterministic, so the same recording gives the same bytes on Linux and Windows. A reader requires the stream to decode to exactly the uncompressed length in the footer and to use every stored byte.

### Footer (56 bytes)

| Offset | Size | Field |
| --- | --- | --- |
| 0 | 4 | start magic ECH2 (45 43 48 32) |
| 4 | 8 | stored length, bytes of deflate stream |
| 12 | 8 | uncompressed length of the chunk stream |
| 20 | 32 | SHA-256 of every byte of the file except these 32 bytes |
| 52 | 4 | end magic 2HCE (32 48 43 45) |

Offsets are from the start of the footer. The digest covers the header, the deflate stream, and both footer magics and lengths.

### Reading format 2.0

1. Find a footer whose digest matches. The footer is looked for at the end of the file and, for trailing bytes, at earlier positions. A candidate footer is recognized when at least one of its two magics is present, so one flipped bit in a magic does not hide it.
2. If a matching footer ends before the end of the file, the trace is corrupt (trailing_bytes).
3. If a matching footer ends the file, check the header fields and the footer lengths, decompress, and read the chunk stream with the format 1.0 rules. A stream that does not decode is corrupt (bad_compression). An unknown compression id or a stored length that disagrees with the file is corrupt (bad_footer).
4. If no matching footer exists and the file ends with a footer candidate, the digest fails and the trace is corrupt (digest_mismatch).
5. Otherwise the footer is missing because the file was cut short, and the trace is incomplete (unverified_tail).

A file shorter than 12 bytes cannot show its version and flags, so it is reported like a short format 1.0 header: corrupt (short_file_header).

Because the digest covers every other byte, any single bit flip anywhere in a format 2.0 file makes it corrupt. Offsets reported for a format 2.0 trace are offsets in the file for header, digest, and footer problems. Chunk and event offsets, including the rebuilt index, are offsets in the decompressed format 1.0 image, which starts with the same header length.

### Writing

echo record writes format 1.0 by default. echo record --format 2 writes format 2.0. Readers accept both.

## Floating point and the orbit demo (schema 2)

Floating point is allowed in a simulation when every float that reaches a trace or a checkpoint uses the canonical encoding of `src/float.zig`:

- The encoding is the IEEE 754 bit pattern of an f32 or f64 in little endian.
- Every NaN, whatever its sign or payload, is written as the canonical quiet NaN (`0x7ff8000000000000` for f64, `0x7fc00000` for f32).
- Negative zero is written as positive zero.
- Subnormals and infinities keep their exact bits.
- Decoding rejects any other NaN pattern and negative zero, so non-canonical bytes are an error, not a silently different value.
- A total-order key maps canonical values to integers that sort in numeric order, with the canonical NaN above positive infinity, for schemas that order by a float.

The same value therefore gives the same bytes and the same SHA-256 checkpoint digest on Linux and Windows. A simulation that wants identical checkpoints across platforms must also keep its arithmetic reproducible: the orbit demo uses only addition and multiplication, with a spring constant of 1/256 and a tick length of 1/16, both exact binary fractions. It uses no division, no transcendental functions, and no fused multiply-add, and a body that stops being finite is an error rather than a checkpoint. Other producers that use floating point are responsible for the same discipline; the canonical encoding alone does not make arbitrary float arithmetic reproducible.

The orbit demo is producer 2, schema 2. Bodies are drawn from SplitMix64 in index order: positions are multiples of 1/256 and velocities multiples of 1/1024, all exact in f64. Each tick applies the tick's impulses, integrates every body toward the origin under its spring, reports the fastest body, and checkpoints.

- Setup input payload (16 bytes, first event of the trace): kind u8 = 0, reserved 3 bytes, body count u32, tick count u64.
- Impulse input payload (24 bytes): kind u8 = 1, reserved 3 bytes, body index u32, dvx canonical f64, dvy canonical f64. Impulses must be finite.
- Observation payload (16 bytes): kind u8 = 1 (fastest body), reserved 3 bytes, body index u32, squared speed canonical f64. Ties go to the lowest body index.
- Checkpoint payload: 32 byte SHA-256 digest of the canonical state: domain tag `echo.orbit.state.v1` followed by a zero byte, seed u64, SplitMix64 state after setup u64, virtual clock u64, body count u32, reserved u32, then per body in index order x, y, vx, vy as canonical f64.

`echo record --demo orbit` records the orbit demo (`--jobs` is the body count, and `--reverse-tie-at` reverses the impulse at that tick for a controlled divergence). `echo replay` and `echo compare` handle orbit traces like job queue traces.

## Relic producer (schema 3.1)

Echo runs the C++ Relic VM with a caller-selected absolute executable and a local source file. The supported Relic version and immutable CI checkout are listed in [src/relic/PIN](src/relic/PIN). The executable must report that exact release version. A version check is not executable authentication, so select a trusted build.

Relic uses producer ID 3, producer version 1, schema ID 3, schema version 1, a zero seed, and the default tick unit. Format 1.0 and 2.0 wrap the same event payloads. The required events are:

| Tick | Ordinal | Class | Payload |
| --- | --- | --- | --- |
| 0 | 0 | Input | 32-byte SHA-256 fingerprint of the exact program source; argument count u16; each argument as byte length u16 and UTF-8 bytes; stdin length u32 and exact stdin bytes |
| 1 | 0 | Observation | exit code u8, stdout length u32, stderr length u32, followed by the separate stdout and stderr byte streams |
| 1 | 1 | Checkpoint | SHA-256 over the ASCII domain echo:relic:1, a NUL separator, the full input payload, then the observation payload |

Integers are little-endian. Arguments cannot contain NUL; an empty argument is preserved. The trace contains no executable path or source code. It does contain args, stdin, and stdout/stderr, so don't feed it secrets if you intend to share the trace or transcript. Output normalizes CRLF to LF and preserves lone CR and other bytes. A nonzero Relic exit is recorded as an observation, not an Echo failure.

Limits are 1 MiB of source, up to 64 arguments totaling 8 KiB, 64 KiB of stdin, 1 MiB per observed output stream, and a five-second timeout per subprocess. Echo snapshots the source and any stdin file in a fresh scratch directory, passes a finite stdin stream (EOF when unspecified), and does not use a shell, search PATH, or pass Echo's environment. This is not a sandbox: Relic programs still execute with the user's privileges and external dependencies or effects are not captured. Record and replay only programs you trust.

Replay validates the full trace before probing the interpreter. It requires explicit local executable, source, arguments and stdin that match the recorded input; it never takes a command or program from a trace. Replay reruns the selected local program and compares the observation and checkpoint at tick 1. Compare verifies and compares two traces without running either program.
