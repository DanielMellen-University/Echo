//! Builds a trace in memory: file header, event chunks, terminal chunk.

const std = @import("std");
const Allocator = std.mem.Allocator;
const layout = @import("layout.zig");
const chunk = @import("chunk.zig");
const event = @import("event.zig");
const FileHeader = @import("header.zig").FileHeader;
const Terminal = @import("terminal.zig").Terminal;

pub const Error = error{
    OutOfMemory,
    /// finish() was already called.
    Finished,
    /// More chunks than the u32 sequence can number.
    TooManyChunks,
};

pub const Writer = struct {
    gpa: Allocator,
    out: std.ArrayList(u8) = .empty,
    sequence: u32 = 0,
    totals: Terminal = .{},
    final_tick: u64 = 0,
    finished: bool = false,

    /// Starts a trace and writes its file header.
    pub fn init(gpa: Allocator, header: FileHeader) Allocator.Error!Writer {
        var w = Writer{ .gpa = gpa };
        try w.out.appendSlice(gpa, &header.encode());
        return w;
    }

    pub fn deinit(self: *Writer) void {
        self.out.deinit(self.gpa);
        self.* = undefined;
    }

    fn nextSequence(self: *Writer) Error!u32 {
        const seq = self.sequence;
        self.sequence = std.math.add(u32, seq, 1) catch return error.TooManyChunks;
        return seq;
    }

    /// Writes the terminal chunk and returns the finished trace. The caller
    /// owns the bytes. The writer is empty afterwards but still needs deinit.
    pub fn finish(self: *Writer) Error![]u8 {
        if (self.finished) return error.Finished;
        const record = self.totals.encode();
        try chunk.append(self.gpa, &self.out, .{
            .chunk_type = .terminal,
            .sequence = try self.nextSequence(),
            .payload_len = record.len,
            .first_tick = self.final_tick,
            .event_count = 0,
        }, &record);
        self.finished = true;
        return self.out.toOwnedSlice(self.gpa);
    }
};

test "an empty trace is a header and a terminal chunk" {
    const gpa = std.testing.allocator;
    var w = try Writer.init(gpa, .{});
    defer w.deinit();
    const trace = try w.finish();
    defer gpa.free(trace);
    try std.testing.expectEqual(@as(usize, 120), trace.len);
    // Same CRC as fixtures/minimal-closed.echo.
    try std.testing.expectEqualSlices(u8, &.{ 0x9d, 0xeb, 0x4a, 0x04 }, trace[112..116]);
    try std.testing.expectError(error.Finished, w.finish());
}
