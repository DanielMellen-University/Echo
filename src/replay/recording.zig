//! An in-memory list of trace records, the unit that replay produces and
//! that transcripts and comparisons work on.

const std = @import("std");
const Class = @import("../format.zig").Class;

pub const Record = struct {
    tick: u64,
    ordinal: u32,
    class: Class,
    payload: []const u8,

    pub fn eql(a: Record, b: Record) bool {
        return a.tick == b.tick and a.ordinal == b.ordinal and a.class == b.class and
            std.mem.eql(u8, a.payload, b.payload);
    }
};

pub const Error = error{ OutOfMemory, BackwardsTick, DuplicateOrdinal, Overflow };

/// Records in (tick, ordinal) order. Payloads are copied into an arena that
/// the recording owns.
pub const Recording = struct {
    arena: std.heap.ArenaAllocator,
    records: std.ArrayList(Record) = .empty,

    pub fn init(gpa: std.mem.Allocator) Recording {
        return .{ .arena = std.heap.ArenaAllocator.init(gpa) };
    }

    pub fn deinit(self: *Recording) void {
        self.arena.deinit();
        self.* = undefined;
    }

    /// Appends a record with an explicit ordinal. Ticks never go backwards
    /// and ordinals strictly increase within a tick.
    pub fn addRecord(self: *Recording, r: Record) Error!void {
        if (self.records.items.len > 0) {
            const last = self.records.items[self.records.items.len - 1];
            if (r.tick < last.tick) return error.BackwardsTick;
            if (r.tick == last.tick and r.ordinal <= last.ordinal) return error.DuplicateOrdinal;
        }
        const a = self.arena.allocator();
        var copy = r;
        copy.payload = try a.dupe(u8, r.payload);
        try self.records.append(a, copy);
    }

    /// Appends a record at the next ordinal of its tick.
    pub fn add(self: *Recording, class: Class, tick: u64, payload: []const u8) Error!void {
        var ordinal: u32 = 0;
        if (self.records.items.len > 0) {
            const last = self.records.items[self.records.items.len - 1];
            if (last.tick == tick) ordinal = try std.math.add(u32, last.ordinal, 1);
        }
        try self.addRecord(.{ .tick = tick, .ordinal = ordinal, .class = class, .payload = payload });
    }

    pub fn items(self: Recording) []const Record {
        return self.records.items;
    }
};

test "add numbers ordinals per tick and copies payloads" {
    var r = Recording.init(std.testing.allocator);
    defer r.deinit();
    var buf = [_]u8{ 1, 2 };
    try r.add(.input, 0, &buf);
    try r.add(.observation, 0, "x");
    try r.add(.checkpoint, 1, "y");
    buf[0] = 9;
    const got = r.items();
    try std.testing.expectEqual(@as(usize, 3), got.len);
    try std.testing.expectEqual(@as(u32, 1), got[1].ordinal);
    try std.testing.expectEqual(@as(u32, 0), got[2].ordinal);
    try std.testing.expectEqualSlices(u8, &.{ 1, 2 }, got[0].payload);
}

test "addRecord keeps tick and ordinal order" {
    var r = Recording.init(std.testing.allocator);
    defer r.deinit();
    try r.addRecord(.{ .tick = 2, .ordinal = 1, .class = .input, .payload = "" });
    try std.testing.expectError(error.BackwardsTick, r.addRecord(.{ .tick = 1, .ordinal = 0, .class = .input, .payload = "" }));
    try std.testing.expectError(error.DuplicateOrdinal, r.addRecord(.{ .tick = 2, .ordinal = 1, .class = .input, .payload = "" }));
    try r.addRecord(.{ .tick = 2, .ordinal = 5, .class = .input, .payload = "" });
}
