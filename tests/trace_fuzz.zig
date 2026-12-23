//! Defensive reader exercise over committed synthetic fixture data.

const std = @import("std");
const echo = @import("echo");
const format = echo.format;

const max_fixture_bytes = 16 * 1024;

fn loadFixture(path: []const u8) ![]u8 {
    return std.Io.Dir.cwd().readFileAlloc(std.testing.io, path, std.testing.allocator, .limited(max_fixture_bytes + 1));
}

test "bounded trace target reads the minimal v1 seed" {
    const bytes = try loadFixture("fixtures/minimal-closed.echo");
    defer std.testing.allocator.free(bytes);
    var trace = try format.read(std.testing.allocator, bytes);
    defer trace.deinit(std.testing.allocator);
    try std.testing.expectEqual(format.Status.complete, trace.status);
    try std.testing.expectEqual(@as(u16, 1), trace.info.major);
    try std.testing.expectEqual(bytes.len, trace.verified_end_offset);
}
