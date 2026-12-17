//! Exit codes returned by the Echo CLI.

const std = @import("std");
const format = @import("../format.zig");

pub const ok: u8 = 0;
pub const mismatch: u8 = 1;
pub const usage: u8 = 2;
pub const incomplete: u8 = 3;
pub const corrupt: u8 = 4;
pub const io_error: u8 = 5;

pub fn fromStatus(status: format.Status) u8 {
    return switch (status) {
        .complete => ok,
        .incomplete => incomplete,
        .corrupt => corrupt,
    };
}

test "fromStatus maps trace statuses to distinct exit codes" {
    try std.testing.expectEqual(ok, fromStatus(.complete));
    try std.testing.expectEqual(incomplete, fromStatus(.incomplete));
    try std.testing.expectEqual(corrupt, fromStatus(.corrupt));
}
