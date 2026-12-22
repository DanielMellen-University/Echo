//! Echo: record, inspect, and replay execution traces on a virtual clock.
//!
//! The trace format codec is in format, the seeded job queue adapter in
//! jobqueue, deterministic replay in replay, and the command-line interface in
//! cli. The wire format is specified in DESIGN.md and pinned by the files in
//! fixtures/.

const std = @import("std");

pub const splitmix64 = @import("splitmix64.zig");
pub const crc32c = @import("crc32c.zig");
pub const format = @import("format.zig");
pub const jobqueue = @import("jobqueue.zig");
pub const replay = @import("replay.zig");
pub const cli = @import("cli.zig");
pub const SplitMix64 = splitmix64.SplitMix64;

pub const version = "1.0.0";
pub const format_major = format.layout.format_major;
pub const format_minor = format.layout.format_minor;

test {
    std.testing.refAllDecls(@This());
    _ = splitmix64;
    _ = crc32c;
    _ = format;
    _ = jobqueue;
    _ = replay;
    _ = cli;
}
