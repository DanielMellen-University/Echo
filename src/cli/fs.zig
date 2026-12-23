//! File read and write helpers used by CLI subcommands.

const std = @import("std");
const Io = std.Io;

/// Maximum file size read into memory by CLI commands (256 MiB).
pub const max_file_bytes: usize = 256 * 1024 * 1024;

pub fn readAll(gpa: std.mem.Allocator, io: Io, path: []const u8) ![]u8 {
    return Io.Dir.cwd().readFileAlloc(io, path, gpa, .limited(max_file_bytes));
}

/// Opens a trace as a stable, seekable source rather than a heap slice.
pub fn openTrace(io: Io, path: []const u8) !@import("../format/source.zig").File {
    const handle = try Io.Dir.cwd().openFile(io, path, .{});
    errdefer handle.close(io);
    return @import("../format/source.zig").File.init(handle, io);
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

/// Returns the canonical absolute path of the given path. When the path does
/// not exist yet, the parent directory is resolved and the file name is
/// appended, so a path that will be created still compares correctly.
fn canonicalPath(gpa: std.mem.Allocator, io: Io, path: []const u8) ![]u8 {
    const cwd = Io.Dir.cwd();
    var buf: [Io.Dir.max_path_bytes]u8 = undefined;
    if (cwd.realPathFile(io, path, &buf)) |n| {
        return gpa.dupe(u8, buf[0..n]);
    } else |_| {}

    const parent = std.fs.path.dirname(path) orelse ".";
    const base = std.fs.path.basename(path);
    if (cwd.realPathFile(io, parent, &buf)) |n| {
        return std.fs.path.join(gpa, &.{ buf[0..n], base });
    } else |_| {}

    const n = try cwd.realPath(io, &buf);
    return std.fs.path.resolve(gpa, &.{ buf[0..n], path });
}

fn pathsEqual(a: []const u8, b: []const u8) bool {
    if (@import("builtin").os.tag == .windows) return std.ascii.eqlIgnoreCase(a, b);
    return std.mem.eql(u8, a, b);
}

/// True when two paths name the same file. Existing files are compared by
/// file identity, which also catches hard links and symbolic links. Paths
/// that do not exist yet are compared by their canonical absolute form.
pub fn samePath(gpa: std.mem.Allocator, io: Io, a: []const u8, b: []const u8) !bool {
    const cwd = Io.Dir.cwd();
    const sa = cwd.statFile(io, a, .{}) catch null;
    const sb = cwd.statFile(io, b, .{}) catch null;
    if (sa != null and sb != null and sa.?.kind == .file and sb.?.kind == .file) {
        return sa.?.inode == sb.?.inode;
    }
    const ca = try canonicalPath(gpa, io, a);
    defer gpa.free(ca);
    const cb = try canonicalPath(gpa, io, b);
    defer gpa.free(cb);
    return pathsEqual(ca, cb);
}

test "samePath matches the same file spelled differently" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const dir = try std.fmt.allocPrint(gpa, ".zig-cache/tmp/{s}", .{tmp.sub_path});
    defer gpa.free(dir);
    const a = try std.fs.path.join(gpa, &.{ dir, "a.echo" });
    defer gpa.free(a);
    const a_dot = try std.fs.path.join(gpa, &.{ dir, ".", "a.echo" });
    defer gpa.free(a_dot);
    const b = try std.fs.path.join(gpa, &.{ dir, "b.echo" });
    defer gpa.free(b);
    const fresh = try std.fs.path.join(gpa, &.{ dir, "new.echo" });
    defer gpa.free(fresh);
    const fresh_dot = try std.fmt.allocPrint(gpa, "{s}/./new.echo", .{dir});
    defer gpa.free(fresh_dot);

    try tmp.dir.writeFile(io, .{ .sub_path = "a.echo", .data = "x" });
    try tmp.dir.writeFile(io, .{ .sub_path = "b.echo", .data = "y" });

    try std.testing.expect(try samePath(gpa, io, a, a));
    try std.testing.expect(try samePath(gpa, io, a, a_dot));
    try std.testing.expect(!try samePath(gpa, io, a, b));
    try std.testing.expect(try samePath(gpa, io, fresh, fresh_dot));
    try std.testing.expect(!try samePath(gpa, io, fresh, a));
}
