//! Checks replay against the shared fixtures: the clean and diverged
//! transcripts, the canonical states, and the tick 6 divergence.

const std = @import("std");
const echo = @import("echo");
const replay = echo.replay;
const jobqueue = echo.jobqueue;

const seed = 6;
const ticks = 12;
const jobs = 8;

fn readFile(gpa: std.mem.Allocator, path: []const u8) ![]u8 {
    return std.Io.Dir.cwd().readFileAlloc(std.testing.io, path, gpa, .limited(64 * 1024 * 1024));
}

fn expectTranscript(gpa: std.mem.Allocator, path: []const u8, rec: replay.Recording) !void {
    const want = try readFile(gpa, path);
    defer gpa.free(want);
    const got = try replay.transcript.render(gpa, rec.items());
    defer gpa.free(got);
    try std.testing.expectEqualStrings(want, got);
}

test "a fresh recording of the fixture seed matches the clean transcript" {
    const gpa = std.testing.allocator;
    var rec = try replay.record(gpa, .{ .seed = seed, .ticks = ticks, .jobs = jobs });
    defer rec.deinit();
    try expectTranscript(gpa, "fixtures/replay/clean.transcript", rec);
}

test "a fresh recording with the tie reversed matches the diverged transcript" {
    const gpa = std.testing.allocator;
    var rec = try replay.record(gpa, .{ .seed = seed, .ticks = ticks, .jobs = jobs, .reverse_tie_at = 6 });
    defer rec.deinit();
    try expectTranscript(gpa, "fixtures/replay/diverged.transcript", rec);
}

/// The seeded run, stepped one tick at a time so tests can read its state.
const Stepper = struct {
    jobs: []jobqueue.Job,
    sim: jobqueue.Sim,
    sink: replay.Recording,
    arrivals: std.ArrayList(jobqueue.Arrival) = .empty,

    fn init(gpa: std.mem.Allocator) !Stepper {
        const s = try jobqueue.setup(gpa, seed, ticks, jobs);
        return .{ .jobs = s.jobs, .sim = jobqueue.Sim.init(seed, s.rng_state, null), .sink = replay.Recording.init(gpa) };
    }

    fn deinit(self: *Stepper, gpa: std.mem.Allocator) void {
        gpa.free(self.jobs);
        self.sim.deinit(gpa);
        self.sink.deinit();
        self.arrivals.deinit(gpa);
    }

    fn step(self: *Stepper, gpa: std.mem.Allocator) !void {
        const tick = self.sim.state.clock;
        self.arrivals.clearRetainingCapacity();
        for (self.jobs) |job| {
            if (job.arrival == tick) try self.arrivals.append(gpa, job.arrivalInput());
        }
        try self.sim.step(gpa, self.arrivals.items, &self.sink);
    }
};

fn hexAlloc(gpa: std.mem.Allocator, bytes: []const u8) ![]u8 {
    const digits = "0123456789abcdef";
    const out = try gpa.alloc(u8, bytes.len * 2);
    for (bytes, 0..) |b, i| {
        out[i * 2] = digits[b >> 4];
        out[i * 2 + 1] = digits[b & 0xf];
    }
    return out;
}

test "canonical state after every tick matches states.json" {
    const gpa = std.testing.allocator;
    const text = try readFile(gpa, "fixtures/canonical/states.json");
    defer gpa.free(text);
    const parsed = try std.json.parseFromSlice(std.json.Value, gpa, text, .{});
    defer parsed.deinit();
    const checkpoints = parsed.value.object.get("checkpoints").?.array.items;
    try std.testing.expectEqual(@as(usize, ticks), checkpoints.len);

    var st = try Stepper.init(gpa);
    defer st.deinit(gpa);
    for (checkpoints, 0..) |cp, tick| {
        try std.testing.expectEqual(@as(i64, @intCast(tick)), cp.object.get("tick").?.integer);
        try st.step(gpa);
        const bytes = try st.sim.state.canonical(gpa);
        defer gpa.free(bytes);
        const hex = try hexAlloc(gpa, bytes);
        defer gpa.free(hex);
        try std.testing.expectEqualStrings(cp.object.get("canonical").?.string, hex);
        const digest = st.sim.state.digest();
        try std.testing.expectEqualStrings(cp.object.get("sha256").?.string, &std.fmt.bytesToHex(digest, .lower));
    }
}

test "tick 6 canonical state matches state-tick6.bin" {
    const gpa = std.testing.allocator;
    const want = try readFile(gpa, "fixtures/canonical/state-tick6.bin");
    defer gpa.free(want);
    var st = try Stepper.init(gpa);
    defer st.deinit(gpa);
    while (st.sim.state.clock <= 6) try st.step(gpa);
    const got = try st.sim.state.canonical(gpa);
    defer gpa.free(got);
    try std.testing.expectEqualSlices(u8, want, got);
}

fn loadTrace(gpa: std.mem.Allocator, path: []const u8) !struct { data: []u8, trace: echo.format.Trace } {
    const data = try readFile(gpa, path);
    errdefer gpa.free(data);
    return .{ .data = data, .trace = try echo.format.read(gpa, data) };
}

test "the seeded trace replays to the clean transcript twice, byte for byte" {
    const gpa = std.testing.allocator;
    var l = try loadTrace(gpa, "fixtures/seeded-jobqueue.echo");
    defer gpa.free(l.data);
    defer l.trace.deinit(gpa);

    var first = try replay.replay(gpa, &l.trace, .{});
    defer first.deinit();
    var second = try replay.replay(gpa, &l.trace, .{});
    defer second.deinit();
    try expectTranscript(gpa, "fixtures/replay/clean.transcript", first);
    try expectTranscript(gpa, "fixtures/replay/clean.transcript", second);
    try std.testing.expect(replay.firstMismatch(first.items(), second.items()) == null);

    var v = try replay.verify(gpa, &l.trace, .{});
    defer v.deinit();
    try std.testing.expect(v.mismatch() == null);
}

test "optional records do not change the replay" {
    const gpa = std.testing.allocator;
    var l = try loadTrace(gpa, "fixtures/unknown-optional.echo");
    defer gpa.free(l.data);
    defer l.trace.deinit(gpa);
    var v = try replay.verify(gpa, &l.trace, .{});
    defer v.deinit();
    try std.testing.expect(v.mismatch() == null);
    try expectTranscript(gpa, "fixtures/replay/clean.transcript", v.recorded);
}
