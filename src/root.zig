//! Echo: record, inspect, and replay execution traces on a virtual clock.
//!
//! The trace format codec is in format, the seeded job queue adapter in
//! jobqueue, deterministic replay in replay, and the command-line interface in
//! cli. The wire format is specified in DESIGN.md and pinned by the files in
//! fixtures/.

const std = @import("std");

pub const splitmix64 = @import("splitmix64.zig");
pub const float = @import("float.zig");
pub const crc32c = @import("crc32c.zig");
pub const format = @import("format.zig");
pub const jobqueue = @import("jobqueue.zig");
pub const orbit = @import("orbit.zig");
pub const replay = @import("replay.zig");
pub const relic_schema = @import("relic/schema.zig");
pub const relic_input = @import("relic/input.zig");
pub const relic_observation = @import("relic/observation.zig");
pub const relic_record = @import("relic/record.zig");
pub const relic_verify = @import("relic/verify.zig");
pub const relic_pin = @import("relic/pin.zig");
pub const relic_process = @import("relic/process.zig");
pub const relic_host = @import("relic/host.zig");
pub const relic_snapshot = @import("relic/snapshot.zig");
pub const viewer = @import("viewer.zig");
pub const browser_model = @import("browser_model.zig");
pub const bench = @import("bench.zig");
pub const cli = @import("cli.zig");
pub const SplitMix64 = splitmix64.SplitMix64;

pub const version = "2.0.0";
pub const format_major = format.layout.format_major;
pub const format_minor = format.layout.format_minor;

test {
    std.testing.refAllDecls(@This());
    _ = splitmix64;
    _ = float;
    _ = crc32c;
    _ = format;
    _ = jobqueue;
    _ = orbit;
    _ = replay;
    _ = viewer;
    _ = browser_model;
    _ = bench;
    _ = cli;
}

test "version is 2.0.0 and the default trace format stays 1.0" {
    try std.testing.expectEqualStrings("2.0.0", version);
    try std.testing.expectEqual(@as(u16, 1), format_major);
    try std.testing.expectEqual(@as(u16, 0), format_minor);
}
