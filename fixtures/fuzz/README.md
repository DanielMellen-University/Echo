# Bounded trace reader fuzz corpus

Run from the repository root with Zig 0.17.1:

    zig build fuzz-traces --summary all

The same standalone step runs in the native Linux and Windows CI jobs, with a three-minute step timeout. This is a bounded, reproducible regression run, not an unbounded fuzzing campaign or a claim that every invalid byte string is covered.

The v1 seeds are the committed synthetic fixtures listed in [trace_fuzz.zig](../../tests/trace_fuzz.zig). They include the smallest closed trace, the seeded job queue, a valid optional record, a missing terminal, a truncated payload, a damaged middle checksum, backwards time and a repeated ordinal. The normal container writer wraps the three complete seeds to provide matching v2 coverage. It never reads source from elsewhere or executes a producer.

The run checks every strict prefix of each complete trace, one bit change per framed byte, ordinary suffixes, empty or short inputs, and five deterministic edit families: sparse changes, span deletion, insertion, repetition and replacement. Each family has 32 variants for each of the 8 v1 and 3 v2 seeds (1,760 seeded variants total). The fixed base seed is 0x4543484f0000ec08; the format major and corpus index select each stream. Cases are capped at 16 KiB and the public reader has a reusable 2 MiB allocation budget per case. The harness verifies status and offsets, event order, tally and chunk boundaries; checks also compare v1/v2 output and the rebuilt index.

A failed matrix assertion prints the fixture, format, edit, deterministic seed and round; prefix or single-byte assertions print the failing offset/length. Re-run the same command to reproduce. For a correctness regression found by this run, reduce it to a new synthetic fixture or explicit deterministic case and assert the corrected behavior before changing the mutation budget or fixtures. Do not save private traces or upload failure bytes from external inputs. No crash fixture was needed for the initial run.
