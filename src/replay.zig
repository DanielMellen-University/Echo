//! Deterministic replay of the job queue: recordings, the virtual clock,
//! transcripts, and the first mismatch between two runs.

const std = @import("std");

pub const recording = @import("replay/recording.zig");
pub const clock = @import("replay/clock.zig");
pub const transcript = @import("replay/transcript.zig");
pub const compare = @import("replay/compare.zig");
pub const run = @import("replay/run.zig");
pub const stream = @import("replay/stream.zig");

pub const Record = recording.Record;
pub const Recording = recording.Recording;
pub const VirtualClock = clock.VirtualClock;
pub const Mismatch = compare.Mismatch;
pub const firstMismatch = compare.firstMismatch;
pub const record = run.record;
pub const replay = run.replay;
pub const verify = run.verify;
pub const encode = run.encode;
pub const encodeVersion = run.encodeVersion;
pub const Verdict = run.Verdict;

test {
    std.testing.refAllDecls(@This());
}
