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

/// Encodes a recording as a complete trace in format 1.0 or format 2.0.
/// The caller owns the bytes.
pub fn encodeVersion(gpa: std.mem.Allocator, rec: Recording, seed: u64, format_major: u16) ![]u8 {
    const v1 = try encode(gpa, rec, seed);
    if (format_major != 2) return v1;
    defer gpa.free(v1);
    return format.container.encodeV2(gpa, v1);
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

pub const ReplayOptions = struct {
    /// Tick where the scheduler breaks a priority tie the other way.
    reverse_tie_at: ?u64 = null,
};

pub const ReplayError = error{
    /// Only a complete trace can be replayed. An incomplete or corrupt one
    /// is reported by the reader first.
    TraceNotComplete,
    /// The trace was not written under job queue schema 1. Digests from
    /// another schema are not comparable, so this is an error, not a
    /// divergence.
    SchemaMismatch,
    /// More ticks or input events than the adapter can number.
    TooLarge,
};

/// Replays a complete job queue trace on the virtual clock. The adapter
/// starts from the header seed, takes its arrivals from the recorded input
/// events, and runs every tick up to the trace's final tick. The run length
/// and job count that seeded setup needs are the final tick plus one and
/// the number of inputs, since every job arrives exactly once.
pub fn replay(gpa: std.mem.Allocator, trace: *const format.Trace, options: ReplayOptions) !Recording {
    if (trace.status != .complete) return error.TraceNotComplete;
    const h = trace.header orelse return error.TraceNotComplete;
    if (h.schema_id != jobqueue.schema_id or h.schema_version != jobqueue.schema_version) return error.SchemaMismatch;

    const events = trace.events.items;
    var inputs: u32 = 0;
    for (events) |te| {
        if (te.event.class == .input) inputs = std.math.add(u32, inputs, 1) catch return error.TooLarge;
    }
    const final_tick = trace.tally.finalTick();
    if (final_tick >= std.math.maxInt(u32)) return error.TooLarge;
    const ticks: u32 = @intCast(final_tick + 1);

    const s = try jobqueue.setup(gpa, h.seed, ticks, inputs);
    gpa.free(s.jobs);
    var sim = jobqueue.Sim.init(h.seed, s.rng_state, options.reverse_tie_at);
    defer sim.deinit(gpa);
    var out = Recording.init(gpa);
    errdefer out.deinit();
    var arrivals: std.ArrayList(jobqueue.Arrival) = .empty;
    defer arrivals.deinit(gpa);

    var next: usize = 0;
    var clock = VirtualClock.init(ticks);
    while (clock.next()) |tick| {
        arrivals.clearRetainingCapacity();
        while (next < events.len and events[next].event.tick == tick) : (next += 1) {
            const ev = events[next].event;
            if (ev.class == .input) try arrivals.append(gpa, try jobqueue.Arrival.decode(ev.payload));
        }
        try sim.step(gpa, arrivals.items, &out);
    }
    return out;
}

test "replay reproduces a fresh recording" {
    const gpa = std.testing.allocator;
    var rec = try record(gpa, .{ .seed = 41, .ticks = 20, .jobs = 9 });
    defer rec.deinit();
    const data = try encode(gpa, rec, 41);
    defer gpa.free(data);
    var t = try format.read(gpa, data);
    defer t.deinit(gpa);
    var again = try replay(gpa, &t, .{});
    defer again.deinit();
    try std.testing.expectEqual(rec.items().len, again.items().len);
    for (rec.items(), again.items()) |a, b| try std.testing.expect(a.eql(b));
}

test "replay refuses other schemas and unfinished traces" {
    const gpa = std.testing.allocator;
    var w = try format.Writer.init(gpa, .{ .header = .{ .schema_id = 0 } });
    defer w.deinit();
    const data = try w.finish();
    defer gpa.free(data);
    var t = try format.read(gpa, data);
    defer t.deinit(gpa);
    try std.testing.expectError(error.SchemaMismatch, replay(gpa, &t, .{}));

    var rec = try record(gpa, .{ .seed = 1, .ticks = 4, .jobs = 2 });
    defer rec.deinit();
    const full = try encode(gpa, rec, 1);
    defer gpa.free(full);
    var cut = try format.read(gpa, full[0 .. full.len - 1]);
    defer cut.deinit(gpa);
    try std.testing.expectError(error.TraceNotComplete, replay(gpa, &cut, .{}));
}

pub const Verdict = struct {
    /// The trace as recorded, optional events left out.
    recorded: Recording,
    /// The same run replayed on the virtual clock.
    replayed: Recording,

    pub fn deinit(self: *Verdict) void {
        self.recorded.deinit();
        self.replayed.deinit();
        self.* = undefined;
    }

    /// First tick where the replay differs from the recording, with the
    /// recorded side as expected. Null means the trace replays exactly.
    pub fn mismatch(self: *const Verdict) ?@import("compare.zig").Mismatch {
        return @import("compare.zig").firstMismatch(self.recorded.items(), self.replayed.items());
    }
};

/// Replays a trace and keeps both runs for comparison.
pub fn verify(gpa: std.mem.Allocator, trace: *const format.Trace, options: ReplayOptions) !Verdict {
    var recorded = try fromTrace(gpa, trace);
    errdefer recorded.deinit();
    const replayed = try replay(gpa, trace, options);
    return .{ .recorded = recorded, .replayed = replayed };
}

test "a diverged recording fails verification at the reversed tie" {
    const gpa = std.testing.allocator;
    var rec = try record(gpa, .{ .seed = 6, .ticks = 12, .jobs = 8, .reverse_tie_at = 6 });
    defer rec.deinit();
    const data = try encode(gpa, rec, 6);
    defer gpa.free(data);
    var t = try format.read(gpa, data);
    defer t.deinit(gpa);
    var v = try verify(gpa, &t, .{});
    defer v.deinit();
    try std.testing.expectEqual(@as(u64, 6), v.mismatch().?.tick);
    var same = try verify(gpa, &t, .{ .reverse_tie_at = 6 });
    defer same.deinit();
    try std.testing.expect(same.mismatch() == null);
}
