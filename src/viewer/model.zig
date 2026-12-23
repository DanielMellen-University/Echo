//! The data a trace viewer shows: one trace, optionally a second trace to
//! compare against, and the tick where the two first diverge. The model
//! borrows from the traces, so it owns nothing and needs no terminal.

const std = @import("std");
const format = @import("../format.zig");

pub const Model = struct {
    /// The trace being listed. Its verified events are shown even when the
    /// trace is incomplete or corrupt.
    trace: *const format.Trace,
    /// The trace compared against, when the user asked for a comparison.
    other: ?*const format.Trace = null,
    /// First tick where the two traces differ, null when they match or
    /// when there is no comparison.
    mismatch_tick: ?u64 = null,
    /// Checkpoint payloads at the mismatch tick, borrowed from the traces.
    expected_checkpoint: ?[]const u8 = null,
    actual_checkpoint: ?[]const u8 = null,

    pub fn init(trace: *const format.Trace) Model {
        return .{ .trace = trace };
    }

    pub fn events(self: Model) []const format.reader.TraceEvent {
        return self.trace.events.items;
    }

    pub fn eventCount(self: Model) usize {
        return self.trace.events.items.len;
    }

    pub fn isEmpty(self: Model) bool {
        return self.eventCount() == 0;
    }

    /// Tick of the event at index, or null when index is out of range.
    pub fn tickAt(self: Model, index: usize) ?u64 {
        if (index >= self.eventCount()) return null;
        return self.events()[index].event.tick;
    }

    /// Number of distinct ticks among the verified events.
    pub fn tickCount(self: Model) usize {
        var count: usize = 0;
        var prev: ?u64 = null;
        for (self.events()) |te| {
            if (prev == null or prev.? != te.event.tick) count += 1;
            prev = te.event.tick;
        }
        return count;
    }

    /// Index of the first event at tick, or null when no event has it.
    pub fn firstIndexOfTick(self: Model, tick: u64) ?usize {
        for (self.events(), 0..) |te, i| {
            if (te.event.tick == tick) return i;
            if (te.event.tick > tick) return null;
        }
        return null;
    }

    /// Index of the first event of the tick after the tick at index.
    /// Null when index is already in the last tick.
    pub fn nextTickIndex(self: Model, index: usize) ?usize {
        const tick = self.tickAt(index) orelse return null;
        var i = index + 1;
        while (i < self.eventCount()) : (i += 1) {
            if (self.events()[i].event.tick != tick) return i;
        }
        return null;
    }

    /// Index of the first event of the tick before the tick at index.
    /// When index is inside a tick, this is the start of the previous
    /// tick, not the start of its own tick.
    pub fn prevTickIndex(self: Model, index: usize) ?usize {
        const tick = self.tickAt(index) orelse return null;
        var i = index;
        while (i > 0 and self.events()[i].event.tick == tick) i -= 1;
        if (self.events()[i].event.tick == tick) return null;
        const prev_tick = self.events()[i].event.tick;
        while (i > 0 and self.events()[i - 1].event.tick == prev_tick) i -= 1;
        return i;
    }

    /// True when tick is the first mismatching tick of the comparison.
    pub fn isMismatchTick(self: Model, tick: u64) bool {
        return self.mismatch_tick != null and self.mismatch_tick.? == tick;
    }
};

/// Builds a trace in memory for viewer tests and reads it back.
fn sampleTrace(gpa: std.mem.Allocator) !struct { data: []u8, trace: format.Trace } {
    var w = try format.Writer.init(gpa, .{ .header = .{ .seed = 6 } });
    defer w.deinit();
    try w.append(.{ .class = .input, .tick = 0, .ordinal = 0, .payload = "arrive" });
    try w.append(.{ .class = .checkpoint, .tick = 0, .ordinal = 1, .payload = "digest0" });
    try w.append(.{ .class = .observation, .tick = 2, .ordinal = 0, .payload = "start" });
    try w.append(.{ .class = .checkpoint, .tick = 2, .ordinal = 1, .payload = "digest2" });
    try w.append(.{ .class = .checkpoint, .tick = 5, .ordinal = 0, .payload = "digest5" });
    const data = try w.finish();
    errdefer gpa.free(data);
    return .{ .data = data, .trace = try format.read(gpa, data) };
}

test "model counts events and ticks and finds tick starts" {
    const gpa = std.testing.allocator;
    var sample = try sampleTrace(gpa);
    defer gpa.free(sample.data);
    defer sample.trace.deinit(gpa);

    const model = Model.init(&sample.trace);
    try std.testing.expectEqual(@as(usize, 5), model.eventCount());
    try std.testing.expect(!model.isEmpty());
    try std.testing.expectEqual(@as(usize, 3), model.tickCount());
    try std.testing.expectEqual(@as(?u64, 2), model.tickAt(2));
    try std.testing.expectEqual(@as(?u64, null), model.tickAt(5));
    try std.testing.expectEqual(@as(?usize, 0), model.firstIndexOfTick(0));
    try std.testing.expectEqual(@as(?usize, 2), model.firstIndexOfTick(2));
    try std.testing.expectEqual(@as(?usize, null), model.firstIndexOfTick(3));
    try std.testing.expectEqual(@as(?usize, null), model.firstIndexOfTick(99));
}

test "model steps between ticks in both directions" {
    const gpa = std.testing.allocator;
    var sample = try sampleTrace(gpa);
    defer gpa.free(sample.data);
    defer sample.trace.deinit(gpa);

    const model = Model.init(&sample.trace);
    try std.testing.expectEqual(@as(?usize, 2), model.nextTickIndex(0));
    try std.testing.expectEqual(@as(?usize, 2), model.nextTickIndex(1));
    try std.testing.expectEqual(@as(?usize, 4), model.nextTickIndex(3));
    try std.testing.expectEqual(@as(?usize, null), model.nextTickIndex(4));
    try std.testing.expectEqual(@as(?usize, null), model.prevTickIndex(0));
    try std.testing.expectEqual(@as(?usize, null), model.prevTickIndex(1));
    try std.testing.expectEqual(@as(?usize, 0), model.prevTickIndex(2));
    try std.testing.expectEqual(@as(?usize, 0), model.prevTickIndex(3));
    try std.testing.expectEqual(@as(?usize, 2), model.prevTickIndex(4));
}

test "an empty trace has no ticks to find" {
    const gpa = std.testing.allocator;
    var w = try format.Writer.init(gpa, .{});
    defer w.deinit();
    const data = try w.finish();
    defer gpa.free(data);
    var trace = try format.read(gpa, data);
    defer trace.deinit(gpa);

    const model = Model.init(&trace);
    try std.testing.expect(model.isEmpty());
    try std.testing.expectEqual(@as(usize, 0), model.tickCount());
    try std.testing.expectEqual(@as(?usize, null), model.firstIndexOfTick(0));
    try std.testing.expectEqual(@as(?usize, null), model.nextTickIndex(0));
    try std.testing.expectEqual(@as(?usize, null), model.prevTickIndex(0));
    try std.testing.expect(!model.isMismatchTick(0));
}
