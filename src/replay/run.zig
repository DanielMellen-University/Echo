//! Recording and replaying the job queue on the virtual clock, and checking
//! a recorded trace against its replay.

const std = @import("std");
const format = @import("../format.zig");
const jobqueue = @import("../jobqueue.zig");
const Recording = @import("recording.zig").Recording;
const VirtualClock = @import("clock.zig").VirtualClock;

pub const RecordOptions = struct {
    seed: u64,
    ticks: u32,
    jobs: u32,
    /// Tick where the scheduler breaks a priority tie the other way.
    reverse_tie_at: ?u64 = null,
};

/// Runs the job queue from its seed and records every event.
pub fn record(gpa: std.mem.Allocator, options: RecordOptions) !Recording {
    const s = try jobqueue.setup(gpa, options.seed, options.ticks, options.jobs);
    defer gpa.free(s.jobs);
    var sim = jobqueue.Sim.init(options.seed, s.rng_state, options.reverse_tie_at);
    defer sim.deinit(gpa);
    var out = Recording.init(gpa);
    errdefer out.deinit();
    var arrivals: std.ArrayList(jobqueue.Arrival) = .empty;
    defer arrivals.deinit(gpa);
    var clock = VirtualClock.init(options.ticks);
    while (clock.next()) |tick| {
        arrivals.clearRetainingCapacity();
        for (s.jobs) |job| {
            if (job.arrival == tick) try arrivals.append(gpa, job.arrivalInput());
        }
        try sim.step(gpa, arrivals.items, &out);
    }
    return out;
}

test "record emits a checkpoint every tick" {
    var rec = try record(std.testing.allocator, .{ .seed = 6, .ticks = 12, .jobs = 8 });
    defer rec.deinit();
    var checkpoints: usize = 0;
    for (rec.items()) |r| {
        if (r.class == .checkpoint) checkpoints += 1;
    }
    try std.testing.expectEqual(@as(usize, 12), checkpoints);
    try std.testing.expectEqual(@as(u64, 11), rec.items()[rec.items().len - 1].tick);
}

/// Encodes a recording as a complete trace with the job queue header.
/// The caller owns the bytes.
pub fn encode(gpa: std.mem.Allocator, rec: Recording, seed: u64) ![]u8 {
    var w = try format.Writer.init(gpa, .{ .header = .{
        .producer_id = jobqueue.producer_id,
        .schema_id = jobqueue.schema_id,
        .schema_version = jobqueue.schema_version,
        .seed = seed,
    } });
    defer w.deinit();
    for (rec.items()) |r| {
        try w.append(.{ .class = r.class, .tick = r.tick, .ordinal = r.ordinal, .payload = r.payload });
    }
    return w.finish();
}

test "an encoded recording reads back complete" {
    const gpa = std.testing.allocator;
    var rec = try record(gpa, .{ .seed = 6, .ticks = 12, .jobs = 8 });
    defer rec.deinit();
    const data = try encode(gpa, rec, 6);
    defer gpa.free(data);
    var t = try format.read(gpa, data);
    defer t.deinit(gpa);
    try std.testing.expectEqual(format.Status.complete, t.status);
    try std.testing.expectEqual(rec.items().len, t.events.items.len);
    try std.testing.expectEqual(@as(u64, 6), t.header.?.seed);
}

/// The records of a trace as a transcript sees them: optional events are
/// left out.
pub fn fromTrace(gpa: std.mem.Allocator, trace: *const format.Trace) !Recording {
    var out = Recording.init(gpa);
    errdefer out.deinit();
    for (trace.events.items) |te| {
        const ev = te.event;
        if (ev.isOptional()) continue;
        try out.addRecord(.{ .tick = ev.tick, .ordinal = ev.ordinal, .class = ev.class, .payload = ev.payload });
    }
    return out;
}

test "fromTrace skips optional events" {
    const gpa = std.testing.allocator;
    var w = try format.Writer.init(gpa, .{});
    defer w.deinit();
    try w.append(.{ .class = .input, .tick = 0, .ordinal = 0, .payload = "a" });
    try w.append(.{ .class = @fromBackingInt(@intCast(0x40)), .flags = format.event.flag_optional, .tick = 0, .ordinal = 1 });
    try w.append(.{ .class = .checkpoint, .tick = 1, .ordinal = 0, .payload = "b" });
    const data = try w.finish();
    defer gpa.free(data);
    var t = try format.read(gpa, data);
    defer t.deinit(gpa);
    var rec = try fromTrace(gpa, &t);
    defer rec.deinit();
    try std.testing.expectEqual(@as(usize, 2), rec.items().len);
    try std.testing.expectEqual(format.Class.checkpoint, rec.items()[1].class);
}
