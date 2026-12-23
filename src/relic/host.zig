//! Probe the explicit interpreter path before accepting its output.

const std = @import("std");
const Io = std.Io;
const pin = @import("pin.zig");
const process = @import("process.zig");

pub fn checkVersion(gpa: std.mem.Allocator, io: Io, executable: []const u8) !void {
    const result = process.capture(gpa, io, &.{ executable, "--version" }, .inherit, 1024) catch |e| switch (e) {
        error.FileNotFound, error.AccessDenied => return error.RelicUnavailable,
        else => return e,
    };
    defer process.free(gpa, result);
    if (result.term != .exited or result.term.exited != 0 or result.stderr.len != 0 or
        !pin.matchesVersion(result.stdout))
        return error.RelicVersionMismatch;
}

test "a relative executable name does not trigger a PATH search" {
    try std.testing.expectError(error.AbsoluteExecutableRequired, checkVersion(std.testing.allocator, std.testing.io, "relic"));
}
