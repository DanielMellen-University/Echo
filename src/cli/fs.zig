//! File read and write helpers used by CLI subcommands.

const std = @import("std");
const Io = std.Io;

/// Maximum file size read into memory by CLI commands (256 MiB).
pub const max_file_bytes: usize = 256 * 1024 * 1024;

pub fn readAll(gpa: std.mem.Allocator, io: Io, path: []const u8) ![]u8 {
    return Io.Dir.cwd().readFileAlloc(io, path, gpa, .limited(max_file_bytes));
}

pub fn writeAll(io: Io, path: []const u8, data: []const u8) !void {
    return Io.Dir.cwd().writeFile(io, .{ .sub_path = path, .data = data });
}

test "writeAll and readAll round trip binary bytes" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const sample = [_]u8{ 0x45, 0x43, 0x48, 0x4f, 0x00, 0x0d, 0x0a, 0xff };
    try tmp.dir.writeFile(io, .{ .sub_path = "sample.bin", .data = &sample });
    const got = try tmp.dir.readFileAlloc(io, "sample.bin", gpa, .limited(max_file_bytes));
    defer gpa.free(got);
    try std.testing.expectEqualSlices(u8, &sample, got);
}
