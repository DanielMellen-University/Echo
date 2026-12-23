//! Temporary single-file program workspace containing the bytes Echo identifies.

const std = @import("std");
const builtin = @import("builtin");
const Io = std.Io;

pub const filename = "program.relic";

pub const Scratch = struct {
    parent: Io.Dir,
    path: []u8,

    pub fn create(gpa: std.mem.Allocator, io: Io, parent: Io.Dir, source: []const u8) !Scratch {
        var nonce: [16]u8 = undefined;
        try io.randomSecure(&nonce);
        const hex = std.fmt.bytesToHex(nonce, .lower);
        const path = try std.fmt.allocPrint(gpa, ".echo-relic-{s}", .{&hex});
        errdefer gpa.free(path);
        const permissions: Io.Dir.Permissions = if (builtin.os.tag == .windows)
            .default_dir
        else
            .fromMode(0o700);
        try parent.createDir(io, path, permissions);
        errdefer parent.deleteTree(io, path) catch {};
        var child_dir = try parent.openDir(io, path, .{});
        defer child_dir.close(io);
        try child_dir.writeFile(io, .{ .sub_path = filename, .data = source, .flags = .{ .exclusive = true } });
        return .{ .parent = parent, .path = path };
    }

    pub fn deinit(self: *Scratch, gpa: std.mem.Allocator, io: Io) void {
        self.parent.deleteTree(io, self.path) catch {};
        gpa.free(self.path);
        self.* = undefined;
    }
};

test "scratch workspace contains exact source and is removed afterward" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var scratch = try Scratch.create(gpa, io, tmp.dir, "print(42)\r\n");
    const saved = try gpa.dupe(u8, scratch.path);
    defer gpa.free(saved);
    {
        var child_dir = try tmp.dir.openDir(io, saved, .{});
        defer child_dir.close(io);
        const got = try child_dir.readFileAlloc(io, filename, gpa, .limited(32));
        defer gpa.free(got);
        try std.testing.expectEqualStrings("print(42)\r\n", got);
    }
    scratch.deinit(gpa, io);
    try std.testing.expectError(error.FileNotFound, tmp.dir.openDir(io, saved, .{}));
}
