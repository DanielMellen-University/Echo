//! A scanner over the logical chunk stream. It holds one bounded payload,
//! exposes only verified records, and tracks offsets in the same logical
//! coordinate space as the in-memory reader.
const std = @import("std");
const reader = @import("reader.zig");
const layout = @import("layout.zig");
const event = @import("event.zig");
const bytes = @import("bytes.zig");

pub const VerifiedChunk = struct {
    info: reader.ChunkInfo,
    /// Borrowed until the next chunk is requested or the scanner is closed.
    payload: []const u8,
};

pub const Scanner = struct {
    allocator: std.mem.Allocator,
    input: *std.Io.Reader,
    logical_end: usize,
    complete_end: usize,
    trace: reader.Trace,
    offset: usize,
    chunk_count: usize = 0,
    finished: bool = false,
    allocated: []u8 = &.{},

    /// The input starts at the first chunk, not the already-read file header.
    pub fn init(gpa: std.mem.Allocator, input: *std.Io.Reader, prefix: reader.Trace, logical_end: usize, complete_end: usize) Scanner {
        var trace = prefix;
        if (trace.header != null and trace.status == .complete) trace.verified_end_offset = trace.header_len;
        return .{
            .allocator = gpa,
            .input = input,
            .logical_end = logical_end,
            .complete_end = complete_end,
            .offset = trace.header_len,
            .trace = trace,
            .finished = trace.header == null or trace.status != .complete,
        };
    }

    pub fn deinit(self: *Scanner) void {
        self.allocator.free(self.allocated);
        self.* = undefined;
    }

    pub const Error = error{ OutOfMemory, ReadFailed };

    pub fn nextChunk(self: *Scanner) Error!?VerifiedChunk {
        return self.scanChunk() catch |e| switch (e) {
            error.Stop => {
                self.finished = true;
                return null;
            },
            error.OutOfMemory, error.ReadFailed => |err| return err,
        };
    }

    fn scanChunk(self: *Scanner) (Error || error{Stop})!?VerifiedChunk {
        if (self.finished) return null;
        const off = self.offset;
        const remaining = self.logical_end - off;
        if (remaining == 0) return self.trace.stop(.incomplete, .missing_terminal, off);
        if (remaining < layout.chunk_header_len) return self.trace.stop(.incomplete, .unverified_tail, off);
        var h_raw: [layout.chunk_header_len]u8 = undefined;
        try readExact(self.input, &h_raw);
        const h = try reader.checkChunkHeader(&self.trace, off, &h_raw);
        if (remaining < layout.chunk_overhead + @as(usize, h.payload_len)) return self.trace.stop(.incomplete, .unverified_tail, off);
        if (self.allocated.len < h.payload_len) self.allocated = try self.allocator.realloc(self.allocated, h.payload_len);
        const payload = self.allocated[0..h.payload_len];
        try readExact(self.input, payload);
        var trailer: [layout.chunk_trailer_len]u8 = undefined;
        try readExact(self.input, &trailer);
        const crc = try reader.checkChunkTrailer(&self.trace, off, h, &h_raw, payload, &trailer, self.chunk_count);

        switch (h.chunk_type) {
            .events => try reader.readEvents(null, &self.trace, h, off, payload),
            .terminal => self.trace.terminal = try reader.checkTerminal(&self.trace, h, off, payload),
            _ => return self.trace.stop(.corrupt, .unknown_chunk_type, off),
        }
        const next = off + layout.chunk_overhead + h.payload_len;
        self.offset = next;
        self.chunk_count += 1;
        self.trace.verified_end_offset = next;
        if (h.chunk_type == .terminal) {
            self.finished = true;
            if (next != self.logical_end) {
                self.trace.setResult(.corrupt, .trailing_bytes, next);
            } else {
                self.trace.verified_end_offset = self.complete_end;
            }
        }
        return .{ .payload = payload, .info = .{
            .sequence = h.sequence,
            .offset = off,
            .chunk_type = h.chunk_type,
            .payload_len = h.payload_len,
            .first_tick = h.first_tick,
            .event_count = h.event_count,
            .crc = crc,
        } };
    }
};

fn readExact(input: *std.Io.Reader, into: []u8) error{ReadFailed}!void {
    input.readSliceAll(into) catch return error.ReadFailed;
}

/// Classifies a v1 prefix without storing extension bytes.
pub fn headerV1(prefix: []const u8, len: usize) reader.Trace {
    var t = reader.Trace{};
    if (reader.decodeHeader(&t, prefix, len)) |h| {
        t.header = h.header;
        t.header_len = h.len;
        t.info.major = h.header.major;
        t.info.minor = h.header.minor;
    } else |_| {
        if (prefix.len >= 8 and std.mem.eql(u8, prefix[0..4], layout.file_magic)) {
            t.info.major = bytes.readU16(prefix, 4);
            t.info.minor = bytes.readU16(prefix, 6);
        }
    }
    return t;
}

test "streaming chunks have exactly the same outcomes and offsets at each v1 cut" {
    const gpa = std.testing.allocator;
    var w = try @import("writer.zig").Writer.init(gpa, .{});
    defer w.deinit();
    try w.append(.{ .class = .input, .tick = 0, .ordinal = 0, .payload = "abc" });
    try w.endChunk();
    try w.append(.{ .class = .checkpoint, .tick = 1, .ordinal = 0, .payload = "xyz" });
    const full = try w.finish();
    defer gpa.free(full);
    for (0..full.len + 1) |n| {
        const data = full[0..n];
        var legacy = try reader.read(gpa, data);
        defer legacy.deinit(gpa);
        const prefix = headerV1(data[0..@min(data.len, layout.file_header_len)], data.len);
        var input: std.Io.Reader = .fixed(data[prefix.header_len..]);
        var scanner = Scanner.init(gpa, &input, prefix, data.len, data.len);
        defer scanner.deinit();
        var count: usize = 0;
        while (try scanner.nextChunk()) |verified| {
            try std.testing.expectEqualDeep(legacy.chunks.items[count], verified.info);
            count += 1;
        }
        try std.testing.expectEqual(legacy.status, scanner.trace.status);
        try std.testing.expectEqual(legacy.reason, scanner.trace.reason);
        try std.testing.expectEqual(legacy.first_bad_offset, scanner.trace.first_bad_offset);
        try std.testing.expectEqual(legacy.verified_end_offset, scanner.trace.verified_end_offset);
        try std.testing.expectEqualDeep(legacy.info, scanner.trace.info);
        try std.testing.expectEqualDeep(legacy.tally, scanner.trace.tally);
        try std.testing.expectEqual(legacy.chunks.items.len, scanner.chunk_count);
    }
}

/// Pulls verified events across chunk boundaries. Returned payloads borrow
/// a single chunk buffer, so the next call can invalidate the prior result.
pub const EventCursor = struct {
    scanner: *Scanner,
    current: ?reader.ChunkInfo = null,
    events: event.Iterator = .init(""),

    pub fn next(self: *EventCursor) Scanner.Error!?reader.TraceEvent {
        while (true) {
            if (self.current) |c| {
                const pos = self.events.pos;
                if (self.events.next() catch unreachable) |item| {
                    return .{ .event = item.event, .chunk = c.sequence, .offset = c.offset + layout.chunk_header_len + pos };
                }
            }
            const verified = try self.scanner.nextChunk() orelse return null;
            if (verified.info.chunk_type == .terminal) return null;
            self.current = verified.info;
            self.events = .init(verified.payload);
        }
    }
};

test "event cursor preserves a tick spanning multiple chunks" {
    const gpa = std.testing.allocator;
    var w = try @import("writer.zig").Writer.init(gpa, .{});
    defer w.deinit();
    try w.append(.{ .class = .input, .tick = 0, .ordinal = 0, .payload = "first" });
    try w.endChunk();
    try w.append(.{ .class = .checkpoint, .tick = 0, .ordinal = 1, .payload = "second" });
    const data = try w.finish();
    defer gpa.free(data);
    var legacy = try reader.read(gpa, data);
    defer legacy.deinit(gpa);
    const prefix = headerV1(data[0..layout.file_header_len], data.len);
    var input: std.Io.Reader = .fixed(data[prefix.header_len..]);
    var scanner = Scanner.init(gpa, &input, prefix, data.len, data.len);
    defer scanner.deinit();
    var cursor = EventCursor{ .scanner = &scanner };
    for (legacy.events.items) |want| {
        const got = (try cursor.next()).?;
        try std.testing.expectEqual(want.offset, got.offset);
        try std.testing.expectEqual(want.chunk, got.chunk);
        try std.testing.expectEqualDeep(want.event, got.event);
    }
    try std.testing.expect((try cursor.next()) == null);
    try std.testing.expectEqual(reader.Status.complete, scanner.trace.status);
}
