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

const source = @import("source.zig");
const v2 = @import("v2read.zig");
const flate = std.compress.flate;

/// Stores fixed metadata only; a verified whole-file digest is checked before
/// a compressed body is opened.
pub const Plan = struct {
    trace: reader.Trace,
    logical_end: usize,
    file_end: usize,
    packed_body: ?v2.Body = null,

    pub fn prepare(src: source.Source) error{ReadFailed}!Plan {
        return prepareBounded(src, v2.max_uncompressed) catch |e| switch (e) {
            error.ReadFailed => return error.ReadFailed,
            error.BodyTooLarge => unreachable,
        };
    }

    /// Applies a tighter client-side bound after verified container
    /// framing is checked but before decoding any compressed body bytes.
    pub fn prepareBounded(src: source.Source, max_plain_bytes: usize) error{ ReadFailed, BodyTooLarge }!Plan {
        const candidates = try @import("stream_footer.zig").detect(src);
        var prefix_buffer: [layout.file_header_len]u8 = undefined;
        const prefix = prefix_buffer[0..@min(src.len, prefix_buffer.len)];
        try src.readAll(0, prefix);
        var t = reader.Trace{};
        switch (v2.classify(prefix, src.len, candidates.verified, candidates.eof, &t)) {
            .not_v2 => t = headerV1(prefix, src.len),
            .done => {},
            .body => |body| {
                if (body.plain_len > max_plain_bytes) return error.BodyTooLarge;
                const length_ok = try validateDeflate(src, body);
                if (!length_ok) {
                    t.setResult(.corrupt, .bad_compression, body.first);
                    return .{ .trace = t, .logical_end = src.len, .file_end = src.len };
                }
                return .{ .trace = t, .logical_end = body.first + body.plain_len, .file_end = src.len, .packed_body = body };
            },
        }
        return .{ .trace = t, .logical_end = src.len, .file_end = src.len };
    }

    pub fn scanner(self: Plan, gpa: std.mem.Allocator, input: *std.Io.Reader) Scanner {
        return Scanner.init(gpa, input, self.trace, self.logical_end, self.file_end);
    }
};

const input_window_bytes = 16 * 1024;

/// Reopen either body with borrowed, fixed-size storage. This value is
/// pinned from init until the returned reader is no longer used.
pub const BodyReader = struct {
    range: source.Range,
    inflater: flate.Decompress,
    raw_buffer: [input_window_bytes]u8,
    deflate_window: [flate.max_window_len]u8,

    pub fn init(self: *BodyReader, src: source.Source, plan: Plan) *std.Io.Reader {
        const first = @min(plan.trace.header_len, src.len);
        const end = if (plan.packed_body) |body| body.end else src.len;
        self.range = .init(src, first, end, &self.raw_buffer);
        if (plan.packed_body == null) return &self.range.reader;
        self.inflater = .init(&self.range.reader, .raw, &self.deflate_window);
        return &self.inflater.reader;
    }
};

fn validateDeflate(src: source.Source, body: v2.Body) error{ReadFailed}!bool {
    var packed_buffer: [input_window_bytes]u8 = undefined;
    var deflate_window: [flate.max_window_len]u8 = undefined;
    var range = source.Range.init(src, body.first, body.end, &packed_buffer);
    var decoder = flate.Decompress.init(&range.reader, .raw, &deflate_window);
    var scratch: [4096]u8 = undefined;
    var remaining = body.plain_len;
    while (remaining > 0) {
        const n = decoder.reader.readSliceShort(scratch[0..@min(remaining, scratch.len)]) catch {
            if (range.failed) return error.ReadFailed;
            return false;
        };
        if (n == 0) return false;
        remaining -= n;
    }
    // Check both that the decoded size is exact and the packed stream
    // consumes every byte in its declared span.
    _ = decoder.reader.takeByte() catch |e| switch (e) {
        error.EndOfStream => return range.consumedPosition() == body.end,
        error.ReadFailed => {
            if (range.failed) return error.ReadFailed;
            return false;
        },
    };
    return false;
}

test "v2 plans retain stored metadata and report file versus logical offsets" {
    const gpa = std.testing.allocator;
    var w = try @import("writer.zig").Writer.init(gpa, .{});
    defer w.deinit();
    try w.append(.{ .class = .checkpoint, .tick = 5, .ordinal = 0, .payload = "digest" });
    const raw = try w.finish();
    defer gpa.free(raw);
    const packed_bytes = try @import("container.zig").encodeV2(gpa, raw);
    defer gpa.free(packed_bytes);
    const mem = source.Memory{ .data = packed_bytes, .max_read = 2 };
    const plan = try Plan.prepare(mem.source());
    try std.testing.expectEqual(reader.DigestStatus.verified, plan.trace.info.digest);
    var input: BodyReader = undefined;
    var scanner = plan.scanner(gpa, input.init(mem.source(), plan));
    defer scanner.deinit();
    const first = (try scanner.nextChunk()).?;
    try std.testing.expectEqual(@as(usize, layout.file_header_len), first.info.offset);
    _ = (try scanner.nextChunk()).?;
    try std.testing.expect((try scanner.nextChunk()) == null);
    try std.testing.expectEqual(reader.Status.complete, scanner.trace.status);
    try std.testing.expectEqual(packed_bytes.len, scanner.trace.verified_end_offset);
    try std.testing.expectEqual(@as(u16, 2), scanner.trace.header.?.major);
}

pub const Summary = struct {
    trace: reader.Trace,
    chunk_count: usize,
};

/// Scans the verified prefix without allocating event or index tables.
pub fn summarize(gpa: std.mem.Allocator, src: source.Source, plan: Plan) Scanner.Error!Summary {
    var input: BodyReader = undefined;
    var scanner = plan.scanner(gpa, input.init(src, plan));
    defer scanner.deinit();
    while (try scanner.nextChunk() != null) {}
    return .{ .trace = scanner.trace, .chunk_count = scanner.chunk_count };
}

fn expectEquivalent(data: []const u8) !void {
    const gpa = std.testing.allocator;
    var legacy = try reader.read(gpa, data);
    defer legacy.deinit(gpa);
    const mem = source.Memory{ .data = data, .max_read = 13 };
    const plan = try Plan.prepare(mem.source());
    const summary = try summarize(gpa, mem.source(), plan);
    try std.testing.expectEqual(legacy.status, summary.trace.status);
    try std.testing.expectEqual(legacy.reason, summary.trace.reason);
    try std.testing.expectEqual(legacy.first_bad_offset, summary.trace.first_bad_offset);
    try std.testing.expectEqual(legacy.verified_end_offset, summary.trace.verified_end_offset);
    try std.testing.expectEqual(legacy.header_len, summary.trace.header_len);
    try std.testing.expectEqualDeep(legacy.header, summary.trace.header);
    try std.testing.expectEqualDeep(legacy.tally, summary.trace.tally);
    try std.testing.expectEqualDeep(legacy.info, summary.trace.info);
    try std.testing.expectEqualDeep(legacy.terminal, summary.trace.terminal);
    try std.testing.expectEqual(legacy.chunks.items.len, summary.chunk_count);
}

test "streaming and memory summaries classify the existing synthetic fixtures identically" {
    const names = [_][]const u8{
        "backwards-tick",   "bad-checksum-middle", "bad-checksum",       "duplicate-ordinal",    "event-count-mismatch",
        "event-spill",      "minimal-closed",      "missing-terminal",   "other-producer",       "oversized-chunk",
        "seeded-jobqueue",  "trailing-bytes",      "truncated-checksum", "truncated-end_marker", "truncated-file-header",
        "truncated-header", "truncated-payload",   "unknown-optional",   "unknown-required",     "unsupported-major",
    };
    inline for (names) |name| {
        const data = try std.Io.Dir.cwd().readFileAlloc(std.testing.io, "fixtures/" ++ name ++ ".echo", std.testing.allocator, .limited(1 << 20));
        defer std.testing.allocator.free(data);
        try expectEquivalent(data);
    }
}

test "v2 streaming matches every prefix, damaged digest, trailing and malformed compression" {
    const gpa = std.testing.allocator;
    var w = try @import("writer.zig").Writer.init(gpa, .{});
    defer w.deinit();
    try w.append(.{ .class = .checkpoint, .tick = 5, .ordinal = 0, .payload = "digest" });
    const raw = try w.finish();
    defer gpa.free(raw);
    const packed_bytes = try @import("container.zig").encodeV2(gpa, raw);
    defer gpa.free(packed_bytes);
    for (0..packed_bytes.len + 1) |n| try expectEquivalent(packed_bytes[0..n]);
    const extra = try std.mem.concat(gpa, u8, &.{ packed_bytes, "tail" });
    defer gpa.free(extra);
    try expectEquivalent(extra);
    const footer_mod = @import("footer.zig");
    const digest_at = packed_bytes.len - layout.footer_len + layout.footer_digest_offset;
    packed_bytes[digest_at] ^= 1;
    try expectEquivalent(packed_bytes);
    // A synthetically generated bad packed body with a self-consistent
    // fixture footer must classify as bad compression, not a chunk error.
    packed_bytes[layout.file_header_len] = 0xff;
    @memcpy(packed_bytes[digest_at..][0..layout.digest_len], &footer_mod.fileDigest(packed_bytes, digest_at));
    try expectEquivalent(packed_bytes);
}

test "a caller can bound a verified compressed body before inflating" {
    const gpa = std.testing.allocator;
    var w = try @import("writer.zig").Writer.init(gpa, .{});
    defer w.deinit();
    const raw = try w.finish();
    defer gpa.free(raw);
    const packed_bytes = try @import("container.zig").encodeV2(gpa, raw);
    defer gpa.free(packed_bytes);
    const mem = source.Memory{ .data = packed_bytes };
    const plain_len = raw.len - layout.file_header_len;
    try std.testing.expectError(error.BodyTooLarge, Plan.prepareBounded(mem.source(), plain_len - 1));
    const plan = try Plan.prepareBounded(mem.source(), plain_len);
    try std.testing.expectEqual(plain_len, plan.packed_body.?.plain_len);
}
