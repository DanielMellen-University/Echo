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

const Divergence = struct {
    parsed: std.json.Parsed(std.json.Value),

    fn load(gpa: std.mem.Allocator) !Divergence {
        const text = try readFile(gpa, "fixtures/replay/divergence.json");
        defer gpa.free(text);
        return .{ .parsed = try std.json.parseFromSlice(std.json.Value, gpa, text, .{}) };
    }

    fn deinit(self: *Divergence) void {
        self.parsed.deinit();
    }

    fn str(self: Divergence, key: []const u8) []const u8 {
        return self.parsed.value.object.get(key).?.string;
    }

    fn records(self: Divergence, key: []const u8) []const std.json.Value {
        return self.parsed.value.object.get(key).?.array.items;
    }
};

fn expectRecords(gpa: std.mem.Allocator, want: []const std.json.Value, got: []const replay.Record) !void {
    try std.testing.expectEqual(want.len, got.len);
    for (want, got) |w, g| {
        try std.testing.expectEqualStrings(w.object.get("cls").?.string, replay.transcript.className(g.class).?);
        try std.testing.expectEqual(w.object.get("ordinal").?.integer, @as(i64, g.ordinal));
        const hex = try hexAlloc(gpa, g.payload);
        defer gpa.free(hex);
        try std.testing.expectEqualStrings(w.object.get("payload").?.string, hex);
    }
}

fn expectFixtureMismatch(gpa: std.mem.Allocator, d: Divergence, m: replay.Mismatch) !void {
    try std.testing.expectEqual(@as(u64, @intCast(d.parsed.value.object.get("first_mismatch_tick").?.integer)), m.tick);
    try std.testing.expectEqualStrings(d.str("expected_checkpoint"), &std.fmt.bytesToHex(m.expectedCheckpoint().?[0..32].*, .lower));
    try std.testing.expectEqualStrings(d.str("actual_checkpoint"), &std.fmt.bytesToHex(m.actualCheckpoint().?[0..32].*, .lower));
    try expectRecords(gpa, d.records("expected_records_at_tick"), m.expected);
    try expectRecords(gpa, d.records("actual_records_at_tick"), m.actual);
}

test "the fixture transcripts first differ at tick 6 with the expected digests" {
    const gpa = std.testing.allocator;
    var d = try Divergence.load(gpa);
    defer d.deinit();
    const clean_text = try readFile(gpa, "fixtures/replay/clean.transcript");
    defer gpa.free(clean_text);
    const diverged_text = try readFile(gpa, "fixtures/replay/diverged.transcript");
    defer gpa.free(diverged_text);
    var clean = try replay.transcript.parse(gpa, clean_text);
    defer clean.deinit();
    var diverged = try replay.transcript.parse(gpa, diverged_text);
    defer diverged.deinit();
    try expectFixtureMismatch(gpa, d, replay.firstMismatch(clean.items(), diverged.items()).?);

    // The runs converge: the final checkpoints are equal.
    const a = clean.items();
    const b = diverged.items();
    try std.testing.expect(d.parsed.value.object.get("final_checkpoint_equal").?.bool);
    try std.testing.expectEqualSlices(u8, a[a.len - 1].payload, b[b.len - 1].payload);
}

test "replaying the seeded trace with the tie reversed reports tick 6" {
    const gpa = std.testing.allocator;
    var d = try Divergence.load(gpa);
    defer d.deinit();
    var l = try loadTrace(gpa, "fixtures/seeded-jobqueue.echo");
    defer gpa.free(l.data);
    defer l.trace.deinit(gpa);

    var v = try replay.verify(gpa, &l.trace, .{ .reverse_tie_at = 6 });
    defer v.deinit();
    try expectTranscript(gpa, "fixtures/replay/diverged.transcript", v.replayed);
    try expectFixtureMismatch(gpa, d, v.mismatch().?);
}

test "two fresh recordings report the same divergence as the fixture" {
    const gpa = std.testing.allocator;
    var d = try Divergence.load(gpa);
    defer d.deinit();
    var clean = try replay.record(gpa, .{ .seed = seed, .ticks = ticks, .jobs = jobs });
    defer clean.deinit();
    var diverged = try replay.record(gpa, .{ .seed = seed, .ticks = ticks, .jobs = jobs, .reverse_tie_at = 6 });
    defer diverged.deinit();
    try expectFixtureMismatch(gpa, d, replay.firstMismatch(clean.items(), diverged.items()).?);
}

test "replay refuses fixtures it cannot replay" {
    const gpa = std.testing.allocator;
    const Case = struct { file: []const u8, err: anyerror };
    const cases = [_]Case{
        .{ .file = "fixtures/other-producer.echo", .err = error.SchemaMismatch },
        .{ .file = "fixtures/minimal-closed.echo", .err = error.SchemaMismatch },
        .{ .file = "fixtures/truncated-payload.echo", .err = error.TraceNotComplete },
        .{ .file = "fixtures/missing-terminal.echo", .err = error.TraceNotComplete },
        .{ .file = "fixtures/bad-checksum.echo", .err = error.TraceNotComplete },
    };
    for (cases) |c| {
        var l = try loadTrace(gpa, c.file);
        defer gpa.free(l.data);
        defer l.trace.deinit(gpa);
        try std.testing.expectError(c.err, replay.replay(gpa, &l.trace, .{}));
    }
}
