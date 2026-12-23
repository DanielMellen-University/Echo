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

/// An I/O reader over an immutable half-open range. Consumption by a
/// decoder cannot pass the range end, even when the source has more bytes.
pub const Range = struct {
    source_: Source,
    next: usize,
    end: usize,
    failed: bool = false,
    reader: std.Io.Reader,

    pub fn init(src: Source, first: usize, end: usize, buffer: []u8) Range {
        std.debug.assert(first <= end and end <= src.len);
        return .{
            .source_ = src,
            .next = first,
            .end = end,
            .reader = .{ .vtable = &.{ .stream = stream }, .buffer = buffer, .seek = 0, .end = 0 },
        };
    }

    pub fn consumedPosition(self: *const Range) usize {
        return self.next - self.reader.bufferedLen();
    }

    fn stream(r: *std.Io.Reader, w: *std.Io.Writer, limit: std.Io.Limit) std.Io.Reader.StreamError!usize {
        const self: *Range = @fieldParentPtr("reader", r);
        if (self.next == self.end) return error.EndOfStream;
        var scratch: [4096]u8 = undefined;
        const available = @min(limit.toInt() orelse self.end - self.next, self.end - self.next);
        const room = w.buffer.len - w.end;
        if (room > 0) {
            const n = @min(room, available);
            try self.fill(w.buffer[w.end..][0..n]);
            w.end += n;
            self.next += n;
            return n;
        }
        const n = @min(scratch.len, available);
        try self.fill(scratch[0..n]);
        const written = try w.write(scratch[0..n]);
        self.next += written;
        return written;
    }
    fn fill(self: *Range, output: []u8) error{ReadFailed}!void {
        self.source_.readAll(self.next, output) catch {
            self.failed = true;
            return error.ReadFailed;
        };
    }
};

test "range buffers a prefix without consuming past its end" {
    const mem = Memory{ .data = "before:ABCDE:after", .max_read = 2 };
    var buffer: [4]u8 = undefined;
    var range = Range.init(mem.source(), 7, 12, &buffer);
    try std.testing.expectEqualStrings("AB", try range.reader.peek(2));
    try std.testing.expectEqual(@as(usize, 7), range.consumedPosition());
    var all: [5]u8 = undefined;
    try range.reader.readSliceAll(&all);
    try std.testing.expectEqualStrings("ABCDE", &all);
    try std.testing.expectEqual(@as(usize, 12), range.consumedPosition());
    try std.testing.expectError(error.EndOfStream, range.reader.takeByte());
}
