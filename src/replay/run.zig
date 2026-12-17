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
