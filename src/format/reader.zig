//! Reads a trace from memory and classifies it as complete, incomplete, or
//! corrupt, following the reader rules in DESIGN.md. The reader never skips
//! ahead to resynchronize: it stops at the first problem and keeps the
//! verified prefix.

const std = @import("std");
const Allocator = std.mem.Allocator;
const bytes = @import("bytes.zig");
const layout = @import("layout.zig");
const chunk = @import("chunk.zig");
const event = @import("event.zig");
const FileHeader = @import("header.zig").FileHeader;
const Terminal = @import("terminal.zig").Terminal;

pub const Status = enum { complete, incomplete, corrupt };

pub const Reason = enum {
    none,
    short_file_header,
    bad_magic,
    unsupported_major,
    /// The file ends inside a chunk, or the last chunk's framing does not hold.
    unverified_tail,
    /// The file ends on a chunk boundary without a terminal record.
    missing_terminal,
    bad_checksum,
    trailing_bytes,
    chunk_too_large,
    sequence_mismatch,
    /// An event length runs past its chunk, or its length fields disagree.
    event_spill,
    /// The chunk header's event count differs from the events in its payload.
    event_count_mismatch,
    /// The chunk header's first tick differs from its first event's tick.
    first_tick_mismatch,
    /// An extension class without the optional flag.
    unknown_required_record,
    backwards_tick,
    /// Same tick as the previous event with an ordinal that is not higher.
    duplicate_ordinal,
    /// The terminal chunk is malformed or its counts or final tick disagree
    /// with the events that were read.
    bad_terminal,
    /// A verified chunk whose type is neither events nor terminal.
    unknown_chunk_type,
    /// Format 2.0: the whole file SHA-256 does not match the footer.
    digest_mismatch,
    /// Format 2.0: the footer lengths disagree with the file or the header
    /// names a compression or digest this reader does not know.
    bad_footer,
    /// Format 2.0: the compressed chunk stream does not decode to the
    /// length in the footer.
    bad_compression,
};

pub const Compression = enum { none, deflate };

pub const DigestStatus = enum {
    /// Format 1.0 has no whole file digest.
    none,
    verified,
    mismatch,
    /// Format 2.0 whose footer is missing or damaged, so no digest was checked.
    missing,
};

/// Format level facts about a trace, for inspection.
pub const Info = struct {
    major: u16 = 0,
    minor: u16 = 0,
    compression: Compression = .none,
    digest: DigestStatus = .none,
    /// Stored SHA-256 of a format 2.0 trace whose footer was read.
    digest_value: ?[layout.digest_len]u8 = null,
    stored_len: u64 = 0,
    uncompressed_len: u64 = 0,
};

/// Running totals over the events of the verified chunks.
pub const Tally = struct {
    event_chunks: u64 = 0,
    /// All events, skipped optional ones included.
    events: u64 = 0,
    inputs: u64 = 0,
    observations: u64 = 0,
    checkpoints: u64 = 0,
    /// Events of an unknown class with the optional flag.
    skipped_optional: u64 = 0,
    last: ?struct { tick: u64, ordinal: u32 } = null,

    /// Tick of the last event, 0 when there are none.
    pub fn finalTick(self: Tally) u64 {
        return if (self.last) |l| l.tick else 0;
    }
};

/// One verified chunk.
pub const ChunkInfo = struct {
    sequence: u32,
    offset: usize,
    chunk_type: chunk.ChunkType,
    payload_len: u32,
    first_tick: u64,
    event_count: u32,
    crc: u32,
};

/// An event from a verified chunk.
pub const TraceEvent = struct {
    event: event.Event,
    /// Sequence of the chunk that holds the event.
    chunk: u32,
    /// Offset of the event in the file.
    offset: usize,
};

pub const Trace = struct {
    status: Status = .complete,
    reason: Reason = .none,
    /// Offset of the failing chunk or event, or of the first byte that is
    /// not part of the trace.
    first_bad_offset: ?usize = null,
    header: ?FileHeader = null,
    header_len: usize = 0,
    /// Verified chunks in file order, the terminal chunk included.
    chunks: std.ArrayList(ChunkInfo) = .empty,
    /// Events of the verified chunks in file order, optional ones included.
    events: std.ArrayList(TraceEvent) = .empty,
    tally: Tally = .{},
    terminal: ?Terminal = null,
    /// End of the last verified chunk.
    verified_end_offset: usize = 0,
    info: Info = .{},
    /// Decompressed bytes that event payloads of a format 2.0 trace borrow.
    owned: ?[]u8 = null,

    pub fn deinit(self: *Trace, gpa: Allocator) void {
        if (self.owned) |o| gpa.free(o);
        self.chunks.deinit(gpa);
        self.events.deinit(gpa);
        self.* = undefined;
    }

    pub fn setResult(self: *Trace, status: Status, reason: Reason, offset: usize) void {
        self.status = status;
        self.reason = reason;
        self.first_bad_offset = offset;
    }

    pub fn stop(self: *Trace, status: Status, reason: Reason, offset: usize) error{Stop} {
        self.setResult(status, reason, offset);
        return error.Stop;
    }
};

/// Reads data as an Echo trace. Event payloads in the result borrow from
/// data. Only running out of memory is an error; every problem with the
/// bytes is reported in the returned trace.
pub fn read(gpa: Allocator, data: []const u8) Allocator.Error!Trace {
    var t = Trace{};
    errdefer t.deinit(gpa);
    if (try container_v2.detect(gpa, data, &t)) |v2| {
        switch (v2) {
            .done => {},
            .body => |logical| {
                const v2_header = t.header;
                const file_len = data.len;
                t.owned = logical;
                scan(gpa, logical, &t) catch |e| switch (e) {
                    error.OutOfMemory => return error.OutOfMemory,
                    error.Stop => {},
                };
                // Report the header as stored, and the end of the verified
                // file when the whole chunk stream checked out.
                if (v2_header) |h| t.header = h;
                if (t.status == .complete) t.verified_end_offset = file_len;
            },
        }
        return t;
    }
    scan(gpa, data, &t) catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        error.Stop => {},
    };
    if (t.header) |h| {
        t.info.major = h.major;
        t.info.minor = h.minor;
    } else if (data.len >= 8 and std.mem.eql(u8, data[0..4], layout.file_magic)) {
        t.info.major = bytes.readU16(data, 4);
        t.info.minor = bytes.readU16(data, 6);
    }
    return t;
}

fn scan(gpa: Allocator, data: []const u8, t: *Trace) error{ OutOfMemory, Stop }!void {
    const decoded = try decodeHeader(t, data, data.len);
    t.header = decoded.header;
    t.header_len = decoded.len;

    var off: usize = decoded.len;
    t.verified_end_offset = off;
    while (true) {
        if (off == data.len) return t.stop(.incomplete, .missing_terminal, off);
        if (data.len - off < layout.chunk_header_len) return t.stop(.incomplete, .unverified_tail, off);
        const header_bytes = data[off..][0..layout.chunk_header_len];
        const h = try checkChunkHeader(t, off, header_bytes);
        if (data.len - off < layout.chunk_overhead + @as(usize, h.payload_len)) return t.stop(.incomplete, .unverified_tail, off);
        const payload_start = off + layout.chunk_header_len;
        const payload_end = payload_start + h.payload_len;
        const payload = data[payload_start..payload_end];
        const crc = try checkChunkTrailer(t, off, h, header_bytes, payload, data[payload_end..][0..layout.chunk_trailer_len], t.chunks.items.len);

        var term: ?Terminal = null;
        switch (h.chunk_type) {
            .events => try readEvents(gpa, t, h, off, payload),
            .terminal => term = try checkTerminal(t, h, off, payload),
            _ => return t.stop(.corrupt, .unknown_chunk_type, off),
        }

        try t.chunks.append(gpa, .{
            .sequence = h.sequence,
            .offset = off,
            .chunk_type = h.chunk_type,
            .payload_len = h.payload_len,
            .first_tick = h.first_tick,
            .event_count = h.event_count,
            .crc = crc,
        });
        const next = payload_end + layout.chunk_trailer_len;
        t.verified_end_offset = next;
        if (h.chunk_type == .terminal) {
            t.terminal = term;
            if (next != data.len) return t.stop(.corrupt, .trailing_bytes, next);
            t.status = .complete;
            return;
        }
        off = next;
    }
}

/// Preserve the in-memory reader's header error order for ranged input.
pub fn decodeHeader(t: *Trace, prefix: []const u8, len: usize) error{Stop}!FileHeader.Decoded {
    return FileHeader.decodePrefix(prefix, len) catch |e| return switch (e) {
        error.ShortFileHeader => t.stop(.corrupt, .short_file_header, 0),
        error.BadMagic => t.stop(.corrupt, .bad_magic, 0),
        error.UnsupportedMajor => t.stop(.corrupt, .unsupported_major, 4),
        error.BadHeaderLength => t.stop(.corrupt, .short_file_header, 8),
    };
}

/// Checks chunk magic and length before any payload allocation.
pub fn checkChunkHeader(t: *Trace, offset: usize, raw: *const [layout.chunk_header_len]u8) error{Stop}!chunk.ChunkHeader {
    const h = chunk.ChunkHeader.decode(raw) catch return t.stop(.incomplete, .unverified_tail, offset);
    if (h.payload_len > layout.max_chunk_payload) return t.stop(.corrupt, .chunk_too_large, offset);
    return h;
}

/// Checks the end marker before CRC and sequence. An untrustworthy tail
/// is incomplete even when its checksum bytes also disagree.
pub fn checkChunkTrailer(t: *Trace, offset: usize, h: chunk.ChunkHeader, header_raw: *const [layout.chunk_header_len]u8, payload: []const u8, trailer: []const u8, sequence: usize) error{Stop}!u32 {
    if (!std.mem.eql(u8, trailer[4..8], layout.end_marker)) return t.stop(.incomplete, .unverified_tail, offset);
    const crc = bytes.readU32(trailer, 0);
    if (crc != chunk.checksum(header_raw, payload)) return t.stop(.corrupt, .bad_checksum, offset);
    if (h.sequence != sequence) return t.stop(.corrupt, .sequence_mismatch, offset);
    return crc;
}

/// Validates events and updates the tally. A memory reader can collect
/// event metadata; a bounded reader passes null and never retains an event.
pub fn readEvents(gpa: ?Allocator, t: *Trace, h: chunk.ChunkHeader, chunk_offset: usize, payload: []const u8) error{ OutOfMemory, Stop }!void {
    const mark = t.events.items.len;
    const saved = t.tally;
    errdefer {
        t.events.shrinkRetainingCapacity(mark);
        t.tally = saved;
    }
    const payload_offset = chunk_offset + layout.chunk_header_len;
    var it = event.Iterator.init(payload);
    var seen: u64 = 0;
    while (true) {
        const event_offset = payload_offset + it.pos;
        const next = it.next() catch return t.stop(.corrupt, .event_spill, event_offset);
        const item = next orelse break;
        const ev = item.event;
        if (seen == 0 and ev.tick != h.first_tick) return t.stop(.corrupt, .first_tick_mismatch, chunk_offset);
        if (t.tally.last) |last| {
            if (ev.tick < last.tick) return t.stop(.corrupt, .backwards_tick, event_offset);
            if (ev.tick == last.tick and ev.ordinal <= last.ordinal) return t.stop(.corrupt, .duplicate_ordinal, event_offset);
        }
        // Skipped optional events still take part in the (tick, ordinal) order.
        t.tally.last = .{ .tick = ev.tick, .ordinal = ev.ordinal };
        t.tally.events += 1;
        switch (ev.class) {
            .input => t.tally.inputs += 1,
            .observation => t.tally.observations += 1,
            .checkpoint => t.tally.checkpoints += 1,
            _ => {
                if (!ev.isOptional()) return t.stop(.corrupt, .unknown_required_record, event_offset);
                t.tally.skipped_optional += 1;
            },
        }
        if (gpa) |allocator| try t.events.append(allocator, .{ .event = ev, .chunk = h.sequence, .offset = event_offset });
        seen += 1;
    }
    if (seen != h.event_count) return t.stop(.corrupt, .event_count_mismatch, chunk_offset);
    t.tally.event_chunks += 1;
}

/// The terminal record must match what was read: event chunks, all events,
/// each known class, and the tick of the last event.
pub fn checkTerminal(t: *Trace, h: chunk.ChunkHeader, chunk_offset: usize, payload: []const u8) error{Stop}!Terminal {
    const term = Terminal.decode(payload) catch return t.stop(.corrupt, .bad_terminal, chunk_offset);
    const y = t.tally;
    const ok = h.event_count == 0 and
        h.first_tick == y.finalTick() and
        term.event_chunk_count == y.event_chunks and
        term.event_count == y.events and
        term.input_count == y.inputs and
        term.observation_count == y.observations and
        term.checkpoint_count == y.checkpoints;
    if (!ok) return t.stop(.corrupt, .bad_terminal, chunk_offset);
    return term;
}

const writer = @import("writer.zig");
const container_v2 = @import("v2read.zig");

/// A small trace: two event chunks and the terminal chunk.
fn sample(gpa: Allocator) ![]u8 {
    var w = try writer.Writer.init(gpa, .{ .header = .{ .producer_id = 1, .schema_id = 1, .seed = 6 } });
    defer w.deinit();
    try w.append(.{ .class = .input, .tick = 0, .ordinal = 0, .payload = "arrive" });
    try w.append(.{ .class = .checkpoint, .tick = 0, .ordinal = 1, .payload = "digest0" });
    try w.endChunk();
    try w.append(.{ .class = .observation, .tick = 1, .ordinal = 0, .payload = "start" });
    try w.append(.{ .class = .checkpoint, .tick = 1, .ordinal = 1, .payload = "digest1" });
    return w.finish();
}

test "a written trace reads back complete" {
    const gpa = std.testing.allocator;
    const data = try sample(gpa);
    defer gpa.free(data);
    var t = try read(gpa, data);
    defer t.deinit(gpa);
    try std.testing.expectEqual(Status.complete, t.status);
    try std.testing.expectEqual(@as(usize, 3), t.chunks.items.len);
    try std.testing.expectEqual(data.len, t.verified_end_offset);
    try std.testing.expectEqual(@as(u64, 6), t.header.?.seed);
}

test "header problems are corrupt with their offsets" {
    const gpa = std.testing.allocator;
    const data = try sample(gpa);
    defer gpa.free(data);
    const Case = struct { mutate: *const fn ([]u8) void, reason: Reason, offset: usize };
    const cases = [_]Case{
        .{ .mutate = struct {
            fn f(b: []u8) void {
                b[0] = 'X';
            }
        }.f, .reason = .bad_magic, .offset = 0 },
        .{ .mutate = struct {
            fn f(b: []u8) void {
                bytes.writeU16(b, 4, 2);
            }
        }.f, .reason = .unsupported_major, .offset = 4 },
        .{ .mutate = struct {
            fn f(b: []u8) void {
                bytes.writeU16(b, 8, 12);
            }
        }.f, .reason = .short_file_header, .offset = 8 },
    };
    for (cases) |c| {
        const b = try gpa.dupe(u8, data);
        defer gpa.free(b);
        c.mutate(b);
        var t = try read(gpa, b);
        defer t.deinit(gpa);
        try std.testing.expectEqual(Status.corrupt, t.status);
        try std.testing.expectEqual(c.reason, t.reason);
        try std.testing.expectEqual(@as(?usize, c.offset), t.first_bad_offset);
    }
    var t = try read(gpa, data[0..35]);
    defer t.deinit(gpa);
    try std.testing.expectEqual(Reason.short_file_header, t.reason);
    try std.testing.expectEqual(@as(?usize, 0), t.first_bad_offset);
}

test "a cut tail is incomplete and keeps the verified prefix" {
    const gpa = std.testing.allocator;
    const data = try sample(gpa);
    defer gpa.free(data);
    var full = try read(gpa, data);
    defer full.deinit(gpa);
    const second = full.chunks.items[1].offset;
    // Cut inside the header, payload, CRC, and end marker of the second chunk.
    const third = full.chunks.items[2].offset;
    for ([_]usize{ second + 10, second + 40, third - 6, third - 2 }) |cut| {
        var t = try read(gpa, data[0..cut]);
        defer t.deinit(gpa);
        try std.testing.expectEqual(Status.incomplete, t.status);
        try std.testing.expectEqual(Reason.unverified_tail, t.reason);
        try std.testing.expectEqual(@as(?usize, second), t.first_bad_offset);
        try std.testing.expectEqual(@as(usize, 1), t.chunks.items.len);
        try std.testing.expectEqual(second, t.verified_end_offset);
    }
    var t = try read(gpa, data[0..third]);
    defer t.deinit(gpa);
    try std.testing.expectEqual(Reason.missing_terminal, t.reason);
    try std.testing.expectEqual(@as(?usize, third), t.first_bad_offset);
}

test "a flipped payload byte in a complete chunk is a bad checksum" {
    const gpa = std.testing.allocator;
    const data = try sample(gpa);
    defer gpa.free(data);
    const b = try gpa.dupe(u8, data);
    defer gpa.free(b);
    b[layout.file_header_len + layout.chunk_header_len + 30] ^= 0x01;
    var t = try read(gpa, b);
    defer t.deinit(gpa);
    try std.testing.expectEqual(Status.corrupt, t.status);
    try std.testing.expectEqual(Reason.bad_checksum, t.reason);
    try std.testing.expectEqual(@as(?usize, layout.file_header_len), t.first_bad_offset);
    try std.testing.expectEqual(@as(usize, 0), t.chunks.items.len);
}

test "a damaged final length is an unverified tail, not a bad checksum" {
    const gpa = std.testing.allocator;
    const data = try sample(gpa);
    defer gpa.free(data);
    const b = try gpa.dupe(u8, data);
    defer gpa.free(b);
    const last = data.len - layout.chunk_overhead - layout.terminal_payload_len;
    bytes.writeU32(b, last + 12, layout.terminal_payload_len - 4);
    var t = try read(gpa, b);
    defer t.deinit(gpa);
    try std.testing.expectEqual(Status.incomplete, t.status);
    try std.testing.expectEqual(Reason.unverified_tail, t.reason);
    try std.testing.expectEqual(@as(?usize, last), t.first_bad_offset);
}

test "oversized chunks are rejected before reading the payload" {
    const gpa = std.testing.allocator;
    const data = try sample(gpa);
    defer gpa.free(data);
    const b = try gpa.dupe(u8, data);
    defer gpa.free(b);
    bytes.writeU32(b, layout.file_header_len + 12, layout.max_chunk_payload + 1);
    var t = try read(gpa, b);
    defer t.deinit(gpa);
    try std.testing.expectEqual(Reason.chunk_too_large, t.reason);
}

test "trailing bytes after the terminal record are corrupt" {
    const gpa = std.testing.allocator;
    const data = try sample(gpa);
    defer gpa.free(data);
    const b = try std.mem.concat(gpa, u8, &.{ data, "xyz" });
    defer gpa.free(b);
    var t = try read(gpa, b);
    defer t.deinit(gpa);
    try std.testing.expectEqual(Status.corrupt, t.status);
    try std.testing.expectEqual(Reason.trailing_bytes, t.reason);
    try std.testing.expectEqual(@as(?usize, data.len), t.first_bad_offset);
}

test "events of verified chunks are decoded in order" {
    const gpa = std.testing.allocator;
    const data = try sample(gpa);
    defer gpa.free(data);
    var t = try read(gpa, data);
    defer t.deinit(gpa);
    try std.testing.expectEqual(@as(usize, 4), t.events.items.len);
    const e2 = t.events.items[2];
    try std.testing.expectEqual(event.Class.observation, e2.event.class);
    try std.testing.expectEqual(@as(u32, 1), e2.chunk);
    try std.testing.expectEqualStrings("start", e2.event.payload);
    try std.testing.expectEqual(t.chunks.items[1].offset + layout.chunk_header_len, e2.offset);
}

/// Copies data, applies a change to the chunk at chunk_offset, and fixes its
/// CRC so the change is not caught as a bad checksum.
fn patched(gpa: Allocator, data: []const u8, chunk_offset: usize, rel: usize, value: u32) ![]u8 {
    const b = try gpa.dupe(u8, data);
    bytes.writeU32(b, chunk_offset + rel, value);
    const len = bytes.readU32(b, chunk_offset + 12);
    const end = chunk_offset + layout.chunk_header_len + len;
    bytes.writeU32(b, end, chunk.checksum(b[chunk_offset..][0..layout.chunk_header_len], b[chunk_offset + layout.chunk_header_len .. end]));
    return b;
}

test "event framing errors inside a verified chunk are corrupt" {
    const gpa = std.testing.allocator;
    const data = try sample(gpa);
    defer gpa.free(data);
    var full = try read(gpa, data);
    defer full.deinit(gpa);
    const c1 = full.chunks.items[1].offset;
    const Case = struct { rel: usize, value: u32, reason: Reason, offset: usize };
    const cases = [_]Case{
        // Event count one too high.
        .{ .rel = 24, .value = 3, .reason = .event_count_mismatch, .offset = c1 },
        // First tick does not match the first event.
        .{ .rel = 16, .value = 0, .reason = .first_tick_mismatch, .offset = c1 },
        // First event length runs past the chunk.
        .{ .rel = 32, .value = 4096, .reason = .event_spill, .offset = c1 + 32 },
    };
    for (cases) |c| {
        const b = try patched(gpa, data, c1, c.rel, c.value);
        defer gpa.free(b);
        var t = try read(gpa, b);
        defer t.deinit(gpa);
        try std.testing.expectEqual(Status.corrupt, t.status);
        try std.testing.expectEqual(c.reason, t.reason);
        try std.testing.expectEqual(@as(?usize, c.offset), t.first_bad_offset);
        // Only chunk 0 and its two events survive.
        try std.testing.expectEqual(@as(usize, 1), t.chunks.items.len);
        try std.testing.expectEqual(@as(usize, 2), t.events.items.len);
    }
}

/// Builds a one chunk trace from raw events, bypassing the writer's checks.
fn rawTrace(gpa: Allocator, events: []const event.Event) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    try out.appendSlice(gpa, &(FileHeader{}).encode());
    var payload: std.ArrayList(u8) = .empty;
    defer payload.deinit(gpa);
    for (events) |ev| try event.append(gpa, &payload, ev);
    try chunk.append(gpa, &out, .{ .chunk_type = .events, .sequence = 0, .payload_len = @intCast(payload.items.len), .first_tick = events[0].tick, .event_count = @intCast(events.len) }, payload.items);
    return out.toOwnedSlice(gpa);
}

test "ordering and unknown required records are corrupt at the event offset" {
    const gpa = std.testing.allocator;
    const second = layout.file_header_len + layout.chunk_header_len + layout.event_header_len;
    const Case = struct { events: []const event.Event, reason: Reason };
    const cases = [_]Case{
        .{ .events = &.{ .{ .class = .input, .tick = 4, .ordinal = 0 }, .{ .class = .input, .tick = 3, .ordinal = 1 } }, .reason = .backwards_tick },
        .{ .events = &.{ .{ .class = .input, .tick = 0, .ordinal = 0 }, .{ .class = .input, .tick = 0, .ordinal = 0 } }, .reason = .duplicate_ordinal },
        .{ .events = &.{ .{ .class = .input, .tick = 0, .ordinal = 1 }, .{ .class = .input, .tick = 0, .ordinal = 0 } }, .reason = .duplicate_ordinal },
        .{ .events = &.{ .{ .class = .input, .tick = 0, .ordinal = 0 }, .{ .class = @fromBackingInt(@intCast(0x41)), .tick = 0, .ordinal = 1 } }, .reason = .unknown_required_record },
    };
    for (cases) |c| {
        const data = try rawTrace(gpa, c.events);
        defer gpa.free(data);
        var t = try read(gpa, data);
        defer t.deinit(gpa);
        try std.testing.expectEqual(Status.corrupt, t.status);
        try std.testing.expectEqual(c.reason, t.reason);
        try std.testing.expectEqual(@as(?usize, second), t.first_bad_offset);
        try std.testing.expectEqual(@as(usize, 0), t.events.items.len);
        try std.testing.expectEqual(Tally{}, t.tally);
    }
}

test "unknown optional records are kept, counted, and ordered" {
    const gpa = std.testing.allocator;
    const opt: event.Class = @fromBackingInt(@intCast(0x42));
    const data = try rawTrace(gpa, &.{
        .{ .class = .input, .tick = 0, .ordinal = 0 },
        .{ .class = opt, .flags = event.flag_optional, .tick = 0, .ordinal = 1, .payload = "\x00x" },
        .{ .class = .observation, .tick = 0, .ordinal = 2 },
    });
    defer gpa.free(data);
    var t = try read(gpa, data);
    defer t.deinit(gpa);
    // No terminal record, but the chunk itself verified.
    try std.testing.expectEqual(Reason.missing_terminal, t.reason);
    try std.testing.expectEqual(@as(u64, 1), t.tally.skipped_optional);
    try std.testing.expectEqual(@as(u64, 3), t.tally.events);
    try std.testing.expectEqual(@as(usize, 3), t.events.items.len);
}

test "the terminal record must agree with the events read" {
    const gpa = std.testing.allocator;
    const data = try sample(gpa);
    defer gpa.free(data);
    var full = try read(gpa, data);
    defer full.deinit(gpa);
    try std.testing.expectEqual(Terminal{ .event_chunk_count = 2, .event_count = 4, .input_count = 1, .observation_count = 1, .checkpoint_count = 2 }, full.terminal.?);
    const term = full.chunks.items[2].offset;
    const p = layout.chunk_header_len;
    const Case = struct { rel: usize, value: u32 };
    const cases = [_]Case{
        .{ .rel = 16, .value = 0 }, // final tick
        .{ .rel = 24, .value = 1 }, // event count of the terminal chunk
        .{ .rel = p + 0, .value = 3 }, // event chunk count
        .{ .rel = p + 8, .value = 5 }, // total events
        .{ .rel = p + 16, .value = 0 }, // inputs
        .{ .rel = p + 24, .value = 2 }, // observations
        .{ .rel = p + 32, .value = 1 }, // checkpoints
    };
    for (cases) |c| {
        const b = try patched(gpa, data, term, c.rel, c.value);
        defer gpa.free(b);
        var t = try read(gpa, b);
        defer t.deinit(gpa);
        try std.testing.expectEqual(Reason.bad_terminal, t.reason);
        try std.testing.expectEqual(@as(?usize, term), t.first_bad_offset);
        try std.testing.expectEqual(@as(?Terminal, null), t.terminal);
        try std.testing.expectEqual(@as(usize, 2), t.chunks.items.len);
    }
}

test "a terminal payload of the wrong length is corrupt" {
    const gpa = std.testing.allocator;
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(gpa);
    try out.appendSlice(gpa, &(FileHeader{}).encode());
    const short: [40]u8 = @splat(0);
    try chunk.append(gpa, &out, .{ .chunk_type = .terminal, .sequence = 0, .payload_len = 40, .first_tick = 0, .event_count = 0 }, &short);
    var t = try read(gpa, out.items);
    defer t.deinit(gpa);
    try std.testing.expectEqual(Reason.bad_terminal, t.reason);
}

test "unknown chunk types and sequence gaps are corrupt" {
    const gpa = std.testing.allocator;
    const data = try sample(gpa);
    defer gpa.free(data);
    var full = try read(gpa, data);
    defer full.deinit(gpa);
    const c1 = full.chunks.items[1].offset;
    {
        const b = try patched(gpa, data, c1, 4, 7);
        defer gpa.free(b);
        var t = try read(gpa, b);
        defer t.deinit(gpa);
        try std.testing.expectEqual(Reason.unknown_chunk_type, t.reason);
        try std.testing.expectEqual(@as(?usize, c1), t.first_bad_offset);
    }
    {
        const b = try patched(gpa, data, c1, 8, 2);
        defer gpa.free(b);
        var t = try read(gpa, b);
        defer t.deinit(gpa);
        try std.testing.expectEqual(Reason.sequence_mismatch, t.reason);
        try std.testing.expectEqual(@as(?usize, c1), t.first_bad_offset);
        try std.testing.expectEqual(@as(usize, 2), t.events.items.len);
    }
}

test "no proper prefix of a trace reads as complete" {
    const gpa = std.testing.allocator;
    const data = try sample(gpa);
    defer gpa.free(data);
    var prev_chunks: usize = 0;
    for (0..data.len) |cut| {
        var t = try read(gpa, data[0..cut]);
        defer t.deinit(gpa);
        try std.testing.expect(t.status != .complete);
        if (cut < layout.file_header_len) {
            try std.testing.expectEqual(Reason.short_file_header, t.reason);
        } else {
            try std.testing.expectEqual(Status.incomplete, t.status);
        }
        // The verified prefix only grows as more bytes arrive.
        try std.testing.expect(t.chunks.items.len >= prev_chunks);
        prev_chunks = t.chunks.items.len;
    }
}

test "every single bit flip is caught or lands in an ignored field" {
    const gpa = std.testing.allocator;
    const data = try sample(gpa);
    defer gpa.free(data);
    const b = try gpa.dupe(u8, data);
    defer gpa.free(b);
    for (0..b.len) |i| {
        for (0..8) |bit| {
            const mask = @as(u8, 1) << @intCast(bit);
            b[i] ^= mask;
            defer b[i] ^= mask;
            var t = try read(gpa, b);
            defer t.deinit(gpa);
            if (t.status != .complete) continue;
            // Only file header fields that carry no checked meaning may change
            // without the reader noticing.
            try std.testing.expect(i < layout.file_header_len);
            try std.testing.expect(i >= 6 and i != 8 and i != 9);
        }
    }
}

test "tally-only validation retains no event metadata and rolls back corruption" {
    const gpa = std.testing.allocator;
    const data = try sample(gpa);
    defer gpa.free(data);
    var t = Trace{};
    const at = layout.file_header_len;
    const h = try chunk.ChunkHeader.decode(data[at..][0..layout.chunk_header_len]);
    const payload = data[at + layout.chunk_header_len ..][0..h.payload_len];
    try readEvents(null, &t, h, at, payload);
    try std.testing.expectEqual(@as(u64, 2), t.tally.events);
    try std.testing.expectEqual(@as(usize, 0), t.events.items.len);
    const before = t.tally;
    try std.testing.expectError(error.Stop, readEvents(null, &t, h, at, payload));
    try std.testing.expectEqual(Reason.duplicate_ordinal, t.reason);
    try std.testing.expectEqualDeep(before, t.tally);
}
