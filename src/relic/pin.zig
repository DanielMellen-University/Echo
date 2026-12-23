//! The supported Relic release, shared with the cross-platform test setup.

const std = @import("std");

const pin_file = @embedFile("PIN");
const end_of_version = std.mem.indexOfScalar(u8, pin_file, '\n').?;
pub const version = pin_file[0..end_of_version];
pub const commit = std.mem.trimEnd(u8, pin_file[end_of_version + 1 ..], "\r\n");
pub const version_line = "relic " ++ version;

pub fn matchesVersion(stdout: []const u8) bool {
    return std.mem.eql(u8, std.mem.trimEnd(u8, stdout, "\r\n"), version_line);
}

test "pin has an exact release version and immutable commit" {
    try std.testing.expectEqual(@as(usize, 40), commit.len);
    for (commit) |b| try std.testing.expect(std.ascii.isHex(b));
    try std.testing.expect(matchesVersion("relic 1.0.53\n"));
    try std.testing.expect(matchesVersion("relic 1.0.53\r\n"));
    try std.testing.expect(!matchesVersion("relic 1.0.53-dev\n"));
    try std.testing.expect(!matchesVersion("relic 1.0.52\n"));
    try std.testing.expect(!matchesVersion("relic 1.0.53\nother output\n"));
}
