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
    /// The event payload cannot be described by a u32 length.
    EventTooLarge,
    /// The tick is lower than the previous event's tick.
    BackwardsTick,
    /// Same tick as the previous event, ordinal not higher.
    DuplicateOrdinal,
    /// An extension class without the optional flag. Readers would reject it.
    UnknownRequiredClass,
    /// finish() was already called.
    Finished,
    /// More chunks than the u32 sequence can number.
    TooManyChunks,
};

pub const Writer = struct {
    gpa: Allocator,
    out: std.ArrayList(u8) = .empty,
    /// Payload of the event chunk being built.
    pending: std.ArrayList(u8) = .empty,
    pending_count: u32 = 0,
    pending_first_tick: u64 = 0,
    sequence: u32 = 0,
    totals: Terminal = .{},
    final_tick: u64 = 0,
    last: ?struct { tick: u64, ordinal: u32 } = null,
    finished: bool = false,

    /// Starts a trace and writes its file header.
    pub fn init(gpa: Allocator, header: FileHeader) Allocator.Error!Writer {
        var w = Writer{ .gpa = gpa };
        try w.out.appendSlice(gpa, &header.encode());
        return w;
    }

    pub fn deinit(self: *Writer) void {
        self.out.deinit(self.gpa);
        self.pending.deinit(self.gpa);
        self.* = undefined;
    }

    /// Adds an event to the current chunk.
    pub fn append(self: *Writer, ev: event.Event) Error!void {
        if (self.finished) return error.Finished;
        if (!ev.class.isKnown() and !ev.isOptional()) return error.UnknownRequiredClass;
        if (self.last) |last| {
            if (ev.tick < last.tick) return error.BackwardsTick;
            if (ev.tick == last.tick and ev.ordinal <= last.ordinal) return error.DuplicateOrdinal;
        }
        if (self.pending_count == 0) self.pending_first_tick = ev.tick;
        try event.append(self.gpa, &self.pending, ev);
        self.pending_count += 1;
        self.final_tick = ev.tick;
        self.last = .{ .tick = ev.tick, .ordinal = ev.ordinal };
        self.totals.event_count += 1;
        switch (ev.class) {
            .input => self.totals.input_count += 1,
            .observation => self.totals.observation_count += 1,
            .checkpoint => self.totals.checkpoint_count += 1,
            _ => {},
        }
    }

    /// Closes the current event chunk. Does nothing if it holds no events, so
    /// a writer never emits an empty event chunk.
    pub fn endChunk(self: *Writer) Error!void {
        if (self.finished) return error.Finished;
        if (self.pending_count == 0) return;
        try chunk.append(self.gpa, &self.out, .{
            .chunk_type = .events,
            .sequence = try self.nextSequence(),
            .payload_len = @intCast(self.pending.items.len),
            .first_tick = self.pending_first_tick,
            .event_count = self.pending_count,
        }, self.pending.items);
        self.pending.clearRetainingCapacity();
        self.pending_count = 0;
        self.totals.event_chunk_count += 1;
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
        try self.endChunk();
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

test "events go into numbered chunks and the terminal counts them" {
    const gpa = std.testing.allocator;
    var w = try Writer.init(gpa, .{ .seed = 6 });
    defer w.deinit();
    try w.append(.{ .class = .input, .tick = 0, .ordinal = 0, .payload = "in" });
    try w.append(.{ .class = .checkpoint, .tick = 0, .ordinal = 1, .payload = "cp" });
    try w.endChunk();
    try w.endChunk();
    try w.append(.{ .class = .observation, .tick = 3, .ordinal = 0 });
    try w.append(.{ .class = @fromBackingInt(@intCast(0x42)), .flags = event.flag_optional, .tick = 4, .ordinal = 0 });
    const trace = try w.finish();
    defer gpa.free(trace);

    var off: usize = layout.file_header_len;
    const want_types = [_]chunk.ChunkType{ .events, .events, .terminal };
    const want_ticks = [_]u64{ 0, 3, 4 };
    for (want_types, want_ticks, 0..) |ty, tick, i| {
        const h = try chunk.ChunkHeader.decode(trace[off..][0..layout.chunk_header_len]);
        try std.testing.expectEqual(ty, h.chunk_type);
        try std.testing.expectEqual(@as(u32, @intCast(i)), h.sequence);
        try std.testing.expectEqual(tick, h.first_tick);
        off += layout.chunk_overhead + h.payload_len;
    }
    try std.testing.expectEqual(trace.len, off);
    const t = try Terminal.decode(trace[trace.len - 8 - 44 ..][0..44]);
    try std.testing.expectEqual(Terminal{ .event_chunk_count = 2, .event_count = 4, .input_count = 1, .observation_count = 1, .checkpoint_count = 1 }, t);
}

test "append enforces (tick, ordinal) order across chunks" {
    const gpa = std.testing.allocator;
    var w = try Writer.init(gpa, .{});
    defer w.deinit();
    try w.append(.{ .class = .input, .tick = 2, .ordinal = 1 });
    try w.endChunk();
    try std.testing.expectError(error.DuplicateOrdinal, w.append(.{ .class = .input, .tick = 2, .ordinal = 1 }));
    try std.testing.expectError(error.DuplicateOrdinal, w.append(.{ .class = .input, .tick = 2, .ordinal = 0 }));
    try std.testing.expectError(error.BackwardsTick, w.append(.{ .class = .input, .tick = 1, .ordinal = 9 }));
    // Ordinals need not be dense, and a new tick may start at any ordinal.
    try w.append(.{ .class = .input, .tick = 2, .ordinal = 5 });
    try w.append(.{ .class = .input, .tick = 3, .ordinal = 0 });
}

test "append rejects unknown classes unless they are optional" {
    const gpa = std.testing.allocator;
    var w = try Writer.init(gpa, .{});
    defer w.deinit();
    try std.testing.expectError(error.UnknownRequiredClass, w.append(.{ .class = @fromBackingInt(@intCast(0x41)), .tick = 0, .ordinal = 0 }));
    try w.append(.{ .class = @fromBackingInt(@intCast(0x41)), .flags = event.flag_optional, .tick = 0, .ordinal = 0 });
    // A rejected event leaves no trace in the totals.
    try std.testing.expectEqual(@as(u64, 1), w.totals.event_count);
}
