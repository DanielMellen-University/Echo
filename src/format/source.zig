//! Length-bounded positional input shared by disk and synthetic readers.
const std = @import("std");

pub const Source = struct {
    len: usize,
    context: *const anyopaque,
    read_fn: *const fn (*const anyopaque, usize, []u8) error{ReadFailed}!usize,

    /// Short reads before the source boundary are I/O failures if no
    /// more bytes arrive, not a different trace outcome.
    pub fn readAll(self: Source, at: usize, destination: []u8) error{ReadFailed}!void {
        if (at > self.len or destination.len > self.len - at) return error.ReadFailed;
        var count: usize = 0;
        while (count < destination.len) {
            const got = try self.read_fn(self.context, at + count, destination[count..]);
            if (got == 0 or got > destination.len - count) return error.ReadFailed;
            count += got;
        }
    }
};

pub const Memory = struct {
    data: []const u8,
    max_read: usize = std.math.maxInt(usize),

    pub fn source(self: *const Memory) Source {
        return .{ .len = self.data.len, .context = self, .read_fn = read };
    }

    fn read(context: *const anyopaque, at: usize, out: []u8) error{ReadFailed}!usize {
        const self: *const Memory = @ptrCast(@alignCast(context));
        const n = @min(out.len, self.data.len - at, self.max_read);
        @memcpy(out[0..n], self.data[at..][0..n]);
        return n;
    }
};

pub const File = struct {
    handle: std.Io.File,
    io: std.Io,
    len: usize,

    pub fn init(handle: std.Io.File, io: std.Io) !File {
        const st = try handle.stat(io);
        if (st.kind != .file) return error.NotRegularFile;
        const len = std.math.cast(usize, st.size) orelse return error.FileTooBig;
        return .{ .handle = handle, .io = io, .len = len };
    }

    pub fn source(self: *const File) Source {
        return .{ .len = self.len, .context = self, .read_fn = read };
    }

    fn read(context: *const anyopaque, at: usize, out: []u8) error{ReadFailed}!usize {
        const self: *const File = @ptrCast(@alignCast(context));
        return self.handle.readPositionalAll(self.io, out, at) catch error.ReadFailed;
    }
};

test "positional source assembles short reads without crossing its length" {
    const memory = Memory{ .data = "012345abcdef", .max_read = 2 };
    var result: [6]u8 = undefined;
    try memory.source().readAll(6, &result);
    try std.testing.expectEqualStrings("abcdef", &result);
    try std.testing.expectError(error.ReadFailed, memory.source().readAll(7, &result));
    try std.testing.expectError(error.ReadFailed, memory.source().readAll(std.math.maxInt(usize), &result));
    const stalled = Memory{ .data = "x", .max_read = 0 };
    try std.testing.expectError(error.ReadFailed, stalled.source().readAll(0, result[0..1]));
}

test "file source is independent of previous positional reads" {
    const io = std.testing.io;
    var temp = std.testing.tmpDir(.{});
    defer temp.cleanup();
    try temp.dir.writeFile(io, .{ .sub_path = "source", .data = "headerpayload" });
    const h = try temp.dir.openFile(io, "source", .{});
    defer h.close(io);
    const file = try File.init(h, io);
    var got: [6]u8 = undefined;
    try file.source().readAll(6, &got);
    try std.testing.expectEqualStrings("payloa", &got);
    try file.source().readAll(0, &got);
    try std.testing.expectEqualStrings("header", &got);
}
