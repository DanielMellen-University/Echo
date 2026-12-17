//! Events inside an event chunk payload.

const std = @import("std");
const bytes = @import("bytes.zig");
const layout = @import("layout.zig");

pub const Class = enum(u8) {
    input = 1,
    observation = 2,
    checkpoint = 3,
    /// Other values are extensions.
    _,

    pub fn isKnown(self: Class) bool {
        return switch (self) {
            .input, .observation, .checkpoint => true,
            _ => false,
        };
    }
};

/// Flag bit 0: a reader that does not know the class may skip the event.
pub const flag_optional: u8 = 1;

pub const Event = struct {
    class: Class,
    flags: u8 = 0,
    tick: u64,
    /// Position within the tick, starting at 0.
    ordinal: u32,
    /// Opaque to the common reader. A decoded event borrows it from the trace.
    payload: []const u8 = "",

    pub fn isOptional(self: Event) bool {
        return self.flags & flag_optional != 0;
    }

    /// Bytes the event takes in a chunk payload, length field included.
    pub fn encodedLen(self: Event) u64 {
        return layout.event_header_len + @as(u64, self.payload.len);
    }
};

pub const max_event_payload: u64 = std.math.maxInt(u32) - layout.event_body_fixed;

/// Appends one encoded event to a chunk payload.
pub fn append(gpa: std.mem.Allocator, out: *std.ArrayList(u8), ev: Event) error{ OutOfMemory, EventTooLarge }!void {
    if (ev.payload.len > max_event_payload) return error.EventTooLarge;
    var h: [layout.event_header_len]u8 = @splat(0);
    bytes.writeU32(&h, 0, @intCast(layout.event_body_fixed + ev.payload.len));
    h[4] = @backingInt(ev.class);
    h[5] = ev.flags;
    bytes.writeU64(&h, 8, ev.tick);
    bytes.writeU32(&h, 16, ev.ordinal);
    bytes.writeU32(&h, 20, @intCast(ev.payload.len));
    try out.ensureUnusedCapacity(gpa, h.len + ev.payload.len);
    out.appendSliceAssumeCapacity(&h);
    out.appendSliceAssumeCapacity(ev.payload);
}

pub const DecodeError = error{
    /// The event length runs past its chunk, or its length fields disagree.
    EventSpill,
};

pub const Decoded = struct {
    event: Event,
    /// Bytes consumed, length field included.
    len: usize,
};

/// Decodes the event at the start of b, which is the rest of a chunk payload.
/// The payload slice borrows from b.
pub fn decode(b: []const u8) DecodeError!Decoded {
    if (b.len < 4) return error.EventSpill;
    const body_len = bytes.readU32(b, 0);
    if (body_len < layout.event_body_fixed or !bytes.fits(b.len, 4, body_len)) return error.EventSpill;
    const payload_len = bytes.readU32(b, 20);
    if (payload_len != body_len - layout.event_body_fixed) return error.EventSpill;
    return .{
        .len = 4 + @as(usize, body_len),
        .event = .{
            .class = @fromBackingInt(@intCast(b[4])),
            .flags = b[5],
            .tick = bytes.readU64(b, 8),
            .ordinal = bytes.readU32(b, 16),
            .payload = b[layout.event_header_len..][0..payload_len],
        },
    };
}

/// Walks the events of one chunk payload in order.
pub const Iterator = struct {
    payload: []const u8,
    pos: usize = 0,

    pub const Item = struct {
        event: Event,
        /// Offset of the event within the payload.
        offset: usize,
    };

    pub fn init(payload: []const u8) Iterator {
        return .{ .payload = payload };
    }

    pub fn next(self: *Iterator) DecodeError!?Item {
        if (self.pos == self.payload.len) return null;
        const d = try decode(self.payload[self.pos..]);
        const item = Item{ .event = d.event, .offset = self.pos };
        self.pos += d.len;
        return item;
    }
};

test "append matches the first seeded fixture event" {
    const gpa = std.testing.allocator;
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(gpa);
    const payload = [16]u8{ 1, 2, 2, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0 };
    try append(gpa, &out, .{ .class = .input, .tick = 0, .ordinal = 0, .payload = &payload });
    try std.testing.expectEqual(@as(usize, 40), out.items.len);
    try std.testing.expectEqual(@as(u32, 36), bytes.readU32(out.items, 0));
    try std.testing.expectEqual(@as(u8, 1), out.items[4]);
    try std.testing.expectEqual(@as(u32, 16), bytes.readU32(out.items, 20));
    try std.testing.expectEqualSlices(u8, &payload, out.items[24..]);
}

test "unknown classes are not known" {
    try std.testing.expect(Class.checkpoint.isKnown());
    try std.testing.expect(!@as(Class, @fromBackingInt(@intCast(0x42))).isKnown());
    try std.testing.expect(!@as(Class, @fromBackingInt(@intCast(0))).isKnown());
}

test "decode round trips append" {
    const gpa = std.testing.allocator;
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(gpa);
    const ev = Event{ .class = @fromBackingInt(@intCast(0x42)), .flags = flag_optional, .tick = 99, .ordinal = 3, .payload = "a\x00b" };
    try append(gpa, &out, ev);
    const d = try decode(out.items);
    try std.testing.expectEqual(out.items.len, d.len);
    try std.testing.expectEqual(ev.class, d.event.class);
    try std.testing.expect(d.event.isOptional());
    try std.testing.expectEqual(ev.tick, d.event.tick);
    try std.testing.expectEqual(ev.ordinal, d.event.ordinal);
    try std.testing.expectEqualSlices(u8, ev.payload, d.event.payload);
}

test "decode rejects lengths that spill or disagree" {
    const gpa = std.testing.allocator;
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(gpa);
    try append(gpa, &out, .{ .class = .observation, .tick = 1, .ordinal = 0, .payload = "12345678" });
    try std.testing.expectError(error.EventSpill, decode(out.items[0..3]));
    try std.testing.expectError(error.EventSpill, decode(out.items[0 .. out.items.len - 1]));

    const b = try gpa.dupe(u8, out.items);
    defer gpa.free(b);
    bytes.writeU32(b, 0, 19);
    try std.testing.expectError(error.EventSpill, decode(b));
    bytes.writeU32(b, 0, std.math.maxInt(u32));
    try std.testing.expectError(error.EventSpill, decode(b));
    bytes.writeU32(b, 0, 28);
    bytes.writeU32(b, 20, 7);
    try std.testing.expectError(error.EventSpill, decode(b));
}

test "iterator walks every event and reports offsets" {
    const gpa = std.testing.allocator;
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(gpa);
    try append(gpa, &out, .{ .class = .input, .tick = 0, .ordinal = 0, .payload = "abcd" });
    try append(gpa, &out, .{ .class = .observation, .tick = 0, .ordinal = 1 });
    try append(gpa, &out, .{ .class = .checkpoint, .tick = 1, .ordinal = 0, .payload = "x" });
    var it = Iterator.init(out.items);
    const offsets = [_]usize{ 0, 28, 52 };
    for (offsets) |want| {
        const item = (try it.next()).?;
        try std.testing.expectEqual(want, item.offset);
    }
    try std.testing.expect((try it.next()) == null);
}

test "iterator stops with an error on a partial trailing event" {
    const gpa = std.testing.allocator;
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(gpa);
    try append(gpa, &out, .{ .class = .input, .tick = 0, .ordinal = 0 });
    try out.appendSlice(gpa, &.{ 1, 2 });
    var it = Iterator.init(out.items);
    _ = try it.next();
    try std.testing.expectError(error.EventSpill, it.next());
}
