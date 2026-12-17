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
