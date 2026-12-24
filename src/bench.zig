//! Replay speed benchmarks (EC-009): record, replay, and compare
//! throughput on a fixed seeded job queue workload.
//!
//! The benchmark is report-only. The CI test step prints the numbers (from
//! tests/bench_test.zig) so a large slowdown
//! is visible in the log, but no hard threshold fails the build: shared CI
//! runners are too noisy for that. The only assertion anywhere is a very
//! generous floor in the tests, far below any healthy run, which exists to
//! catch a hang or a pathological regression rather than normal variance.
//! See docs/benchmarks.md for how to run and read the output.

const std = @import("std");
const Io = std.Io;
const format = @import("format.zig");
const replay = @import("replay.zig");

/// Fixed default workload. Changing these numbers changes what CI prints,
/// so treat them as part of the benchmark definition, not tuning knobs.
pub const default_seed: u64 = 6;
pub const default_ticks: u32 = 2000;
pub const default_jobs: u32 = 500;
pub const default_iterations: u32 = 20;

/// Upper bounds that keep a typo from turning a benchmark into a hang.
pub const max_ticks: u32 = 1_000_000;
pub const max_jobs: u32 = 1_000_000;
pub const max_iterations: u32 = 100_000;

pub const Error = error{
    InvalidWorkload,
    /// A phase produced different records or bytes than the prepared
    /// workload, so the timing would not be measuring the fixed workload.
    BenchmarkMismatch,
};

pub const Workload = struct {
    seed: u64 = default_seed,
    ticks: u32 = default_ticks,
    jobs: u32 = default_jobs,
    iterations: u32 = default_iterations,

    pub const default: Workload = .{};

    pub fn validate(self: Workload) Error!void {
        if (self.ticks == 0 or self.ticks > max_ticks) return error.InvalidWorkload;
        if (self.jobs == 0 or self.jobs > max_jobs) return error.InvalidWorkload;
        if (self.iterations == 0 or self.iterations > max_iterations) return error.InvalidWorkload;
    }
};

pub const Phase = enum {
    record,
    replay,
    compare,

    pub fn name(self: Phase) []const u8 {
        return @tagName(self);
    }
};

test "default workload is the fixed CI workload and validates" {
    const w = Workload.default;
    try std.testing.expectEqual(@as(u64, 6), w.seed);
    try std.testing.expectEqual(@as(u32, 2000), w.ticks);
    try std.testing.expectEqual(@as(u32, 500), w.jobs);
    try std.testing.expectEqual(@as(u32, 20), w.iterations);
    try w.validate();
}

test "workload validation rejects zero and oversized fields" {
    try std.testing.expectError(error.InvalidWorkload, (Workload{ .ticks = 0 }).validate());
    try std.testing.expectError(error.InvalidWorkload, (Workload{ .jobs = 0 }).validate());
    try std.testing.expectError(error.InvalidWorkload, (Workload{ .iterations = 0 }).validate());
    try std.testing.expectError(error.InvalidWorkload, (Workload{ .ticks = max_ticks + 1 }).validate());
    try std.testing.expectError(error.InvalidWorkload, (Workload{ .iterations = max_iterations + 1 }).validate());
}

test "phase names match the report labels" {
    try std.testing.expectEqualStrings("record", Phase.record.name());
    try std.testing.expectEqualStrings("replay", Phase.replay.name());
    try std.testing.expectEqualStrings("compare", Phase.compare.name());
}

/// One timed phase: how much work ran and how long it took.
pub const PhaseResult = struct {
    phase: Phase,
    iterations: u32,
    /// Records processed across all iterations.
    records: u64,
    /// Trace bytes processed across all iterations.
    bytes: u64,
    elapsed_ns: u64,

    pub fn elapsedMs(self: PhaseResult) f64 {
        return @as(f64, @floatFromInt(self.elapsed_ns)) / std.time.ns_per_ms;
    }

    pub fn recordsPerSecond(self: PhaseResult) f64 {
        if (self.elapsed_ns == 0) return 0;
        return @as(f64, @floatFromInt(self.records)) * std.time.ns_per_s /
            @as(f64, @floatFromInt(self.elapsed_ns));
    }

    pub fn bytesPerSecond(self: PhaseResult) f64 {
        if (self.elapsed_ns == 0) return 0;
        return @as(f64, @floatFromInt(self.bytes)) * std.time.ns_per_s /
            @as(f64, @floatFromInt(self.elapsed_ns));
    }

    pub fn mebibytesPerSecond(self: PhaseResult) f64 {
        return self.bytesPerSecond() / (1024 * 1024);
    }
};

test "phase throughput math" {
    const r: PhaseResult = .{
        .phase = .replay,
        .iterations = 2,
        .records = 2000,
        .bytes = 1024 * 1024,
        .elapsed_ns = 500 * std.time.ns_per_ms,
    };
    try std.testing.expectApproxEqAbs(@as(f64, 500), r.elapsedMs(), 0.001);
    try std.testing.expectApproxEqAbs(@as(f64, 4000), r.recordsPerSecond(), 0.001);
    try std.testing.expectApproxEqAbs(@as(f64, 2), r.mebibytesPerSecond(), 0.001);
}

test "zero elapsed time reports zero throughput instead of dividing by zero" {
    const r: PhaseResult = .{ .phase = .compare, .iterations = 1, .records = 10, .bytes = 10, .elapsed_ns = 0 };
    try std.testing.expectEqual(@as(f64, 0), r.recordsPerSecond());
    try std.testing.expectEqual(@as(f64, 0), r.mebibytesPerSecond());
}

/// Monotonic stopwatch on the awake clock, so wall clock adjustments do
/// not distort a phase timing.
const Stopwatch = struct {
    io: Io,
    start: Io.Clock.Timestamp,

    fn init(io: Io) Stopwatch {
        return .{ .io = io, .start = .now(io, .awake) };
    }

    fn elapsedNs(self: Stopwatch) u64 {
        const d = self.start.durationTo(.now(self.io, .awake));
        return @intCast(@max(d.raw.nanoseconds, 0));
    }
};

test "stopwatch elapsed time is non-negative and grows" {
    const sw = Stopwatch.init(std.testing.io);
    var sink: u64 = 0;
    for (0..100_000) |i| sink +%= i;
    std.mem.doNotOptimizeAway(sink);
    try std.testing.expect(sw.elapsedNs() > 0);
}

/// The fixed workload materialized once, outside the timed phases: one
/// encoded trace plus the record count every phase must reproduce.
const Prepared = struct {
    trace: []u8,
    records: usize,

    fn deinit(self: *Prepared, gpa: std.mem.Allocator) void {
        gpa.free(self.trace);
        self.* = undefined;
    }
};

fn prepare(gpa: std.mem.Allocator, w: Workload) !Prepared {
    var rec = try replay.record(gpa, .{ .seed = w.seed, .ticks = w.ticks, .jobs = w.jobs });
    defer rec.deinit();
    const trace = try replay.encode(gpa, rec, w.seed);
    return .{ .trace = trace, .records = rec.items().len };
}

/// Times recording plus encoding: each iteration runs the seeded job
/// queue from scratch and encodes the complete trace, which is the work
/// `echo record` does before writing the file.
fn benchRecord(gpa: std.mem.Allocator, io: Io, w: Workload, expected: Prepared) !PhaseResult {
    var records: u64 = 0;
    var bytes: u64 = 0;
    const sw = Stopwatch.init(io);
    for (0..w.iterations) |_| {
        var rec = try replay.record(gpa, .{ .seed = w.seed, .ticks = w.ticks, .jobs = w.jobs });
        defer rec.deinit();
        const encoded = try replay.encode(gpa, rec, w.seed);
        defer gpa.free(encoded);
        if (rec.items().len != expected.records or encoded.len != expected.trace.len)
            return error.BenchmarkMismatch;
        records += rec.items().len;
        bytes += encoded.len;
    }
    return .{
        .phase = .record,
        .iterations = w.iterations,
        .records = records,
        .bytes = bytes,
        .elapsed_ns = sw.elapsedNs(),
    };
}

test "record phase reproduces the prepared workload every iteration" {
    const gpa = std.testing.allocator;
    const w: Workload = .{ .ticks = 40, .jobs = 8, .iterations = 3 };
    var prep = try prepare(gpa, w);
    defer prep.deinit(gpa);
    const r = try benchRecord(gpa, std.testing.io, w, prep);
    try std.testing.expectEqual(Phase.record, r.phase);
    try std.testing.expectEqual(@as(u64, @intCast(prep.records * 3)), r.records);
    try std.testing.expectEqual(@as(u64, @intCast(prep.trace.len * 3)), r.bytes);
}

const ReplayOutcome = struct {
    result: PhaseResult,
    /// Verdict from the last iteration, kept so the compare phase times
    /// comparison of the same two runs the replay phase verified.
    verdict: replay.Verdict,
};

/// Times reading plus replay verification: each iteration decodes the
/// prepared trace and replays it on the virtual clock, checking every
/// record against the recording, which is the work `echo replay` does.
fn benchReplay(gpa: std.mem.Allocator, io: Io, w: Workload, trace_bytes: []const u8) !ReplayOutcome {
    var records: u64 = 0;
    var bytes: u64 = 0;
    var last: ?replay.Verdict = null;
    errdefer if (last) |*v| v.deinit();
    const sw = Stopwatch.init(io);
    for (0..w.iterations) |_| {
        var trace = try format.read(gpa, trace_bytes);
        defer trace.deinit(gpa);
        if (trace.status != .complete) return error.BenchmarkMismatch;
        var verdict = try replay.verify(gpa, &trace, .{});
        if (verdict.mismatch() != null) {
            verdict.deinit();
            return error.BenchmarkMismatch;
        }
        records += verdict.replayed.items().len;
        bytes += trace_bytes.len;
        if (last) |*old| old.deinit();
        last = verdict;
    }
    return .{
        .result = .{
            .phase = .replay,
            .iterations = w.iterations,
            .records = records,
            .bytes = bytes,
            .elapsed_ns = sw.elapsedNs(),
        },
        .verdict = last.?,
    };
}

test "replay phase verifies the prepared trace every iteration" {
    const gpa = std.testing.allocator;
    const w: Workload = .{ .ticks = 40, .jobs = 8, .iterations = 3 };
    var prep = try prepare(gpa, w);
    defer prep.deinit(gpa);
    var outcome = try benchReplay(gpa, std.testing.io, w, prep.trace);
    defer outcome.verdict.deinit();
    try std.testing.expectEqual(Phase.replay, outcome.result.phase);
    try std.testing.expectEqual(@as(u64, @intCast(prep.records * 3)), outcome.result.records);
    try std.testing.expect(outcome.verdict.mismatch() == null);
}

/// Times first-mismatch comparison of the recorded and replayed runs,
/// which is the core work `echo compare` does after reading both traces.
/// Bytes are counted as trace bytes per iteration so the three phases
/// report throughput on the same basis.
fn benchCompare(io: Io, w: Workload, recorded: []const replay.Record, replayed: []const replay.Record, trace_bytes: usize) Error!PhaseResult {
    var records: u64 = 0;
    var bytes: u64 = 0;
    const sw = Stopwatch.init(io);
    for (0..w.iterations) |_| {
        if (replay.firstMismatch(recorded, replayed) != null) return error.BenchmarkMismatch;
        records += recorded.len;
        bytes += trace_bytes;
    }
    return .{
        .phase = .compare,
        .iterations = w.iterations,
        .records = records,
        .bytes = bytes,
        .elapsed_ns = sw.elapsedNs(),
    };
}

/// The full benchmark result for one workload.
pub const Report = struct {
    workload: Workload,
    records_per_iteration: usize,
    trace_bytes: usize,
    record: PhaseResult,
    replay: PhaseResult,
    compare: PhaseResult,

    pub fn phases(self: Report) [3]PhaseResult {
        return .{ self.record, self.replay, self.compare };
    }

    pub fn totalElapsedNs(self: Report) u64 {
        return self.record.elapsed_ns + self.replay.elapsed_ns + self.compare.elapsed_ns;
    }
};

/// Runs all three phases on the workload. Setup (materializing the fixed
/// trace) is not timed; each phase then repeats the same work
/// `iterations` times and verifies it reproduced the fixed workload, so
/// a fast number cannot come from silently doing less work.
pub fn run(gpa: std.mem.Allocator, io: Io, w: Workload) !Report {
    try w.validate();
    var prep = try prepare(gpa, w);
    defer prep.deinit(gpa);
    const record_result = try benchRecord(gpa, io, w, prep);
    var replay_outcome = try benchReplay(gpa, io, w, prep.trace);
    defer replay_outcome.verdict.deinit();
    const compare_result = try benchCompare(
        io,
        w,
        replay_outcome.verdict.recorded.items(),
        replay_outcome.verdict.replayed.items(),
        prep.trace.len,
    );
    return .{
        .workload = w,
        .records_per_iteration = prep.records,
        .trace_bytes = prep.trace.len,
        .record = record_result,
        .replay = replay_outcome.result,
        .compare = compare_result,
    };
}

test "run measures all three phases on a small workload" {
    const gpa = std.testing.allocator;
    const w: Workload = .{ .ticks = 60, .jobs = 12, .iterations = 3 };
    const report = try run(gpa, std.testing.io, w);
    try std.testing.expect(report.records_per_iteration > 60);
    try std.testing.expect(report.trace_bytes > 0);
    for (report.phases()) |p| {
        try std.testing.expectEqual(@as(u32, 3), p.iterations);
        try std.testing.expectEqual(@as(u64, @intCast(report.records_per_iteration * 3)), p.records);
        try std.testing.expectEqual(@as(u64, @intCast(report.trace_bytes * 3)), p.bytes);
    }
    try std.testing.expect(report.totalElapsedNs() > 0);
}

test "run rejects an invalid workload before doing any work" {
    try std.testing.expectError(
        error.InvalidWorkload,
        run(std.testing.allocator, std.testing.io, .{ .iterations = 0 }),
    );
}

/// Prints the report in the stable line format CI logs and
/// docs/benchmarks.md describe. One line per phase, keys first, so the
/// output stays greppable and diffable between runs.
pub fn writeReport(report: Report, writer: anytype) !void {
    const w = report.workload;
    try writer.print("bench workload: seed={d} ticks={d} jobs={d} iterations={d}\n", .{
        w.seed, w.ticks, w.jobs, w.iterations,
    });
    try writer.print("bench trace: records={d} bytes={d}\n", .{
        report.records_per_iteration, report.trace_bytes,
    });
    for (report.phases()) |p| {
        try writer.print(
            "bench {s}: iterations={d} elapsed_ms={d:.3} records_per_sec={d:.0} mib_per_sec={d:.2}\n",
            .{ p.phase.name(), p.iterations, p.elapsedMs(), p.recordsPerSecond(), p.mebibytesPerSecond() },
        );
    }
    try writer.writeAll("bench note: report only, no pass or fail threshold; see docs/benchmarks.md\n");
}

test "writeReport prints workload, trace, and one line per phase" {
    const gpa = std.testing.allocator;
    var buf: std.Io.Writer.Allocating = .init(gpa);
    defer buf.deinit();
    const phase = struct {
        fn make(p: Phase) PhaseResult {
            return .{ .phase = p, .iterations = 20, .records = 100_000, .bytes = 4 * 1024 * 1024, .elapsed_ns = 250 * std.time.ns_per_ms };
        }
    };
    try writeReport(.{
        .workload = .default,
        .records_per_iteration = 5000,
        .trace_bytes = 200_000,
        .record = phase.make(.record),
        .replay = phase.make(.replay),
        .compare = phase.make(.compare),
    }, &buf.writer);
    const text = buf.written();
    try std.testing.expect(std.mem.indexOf(u8, text, "bench workload: seed=6 ticks=2000 jobs=500 iterations=20\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "bench trace: records=5000 bytes=200000\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "bench record: iterations=20 elapsed_ms=250.000 records_per_sec=400000") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "bench replay:") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "bench compare:") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "report only, no pass or fail threshold") != null);
}

/// The only speed assertion anywhere, and deliberately not a real
/// threshold: 100 records per second is orders of magnitude below a
/// healthy run on any hardware, so crossing it means a hang or a
/// pathological regression, never CI noise. Everything above this floor
/// is report-only.
pub const generous_floor_records_per_sec: f64 = 100;

pub fn meetsGenerousFloor(report: Report) bool {
    for (report.phases()) |p| {
        // Too fast for the clock to measure counts as passing.
        if (p.elapsed_ns == 0) continue;
        if (p.recordsPerSecond() < generous_floor_records_per_sec) return false;
    }
    return true;
}

test "generous floor accepts healthy speeds and rejects a crawl" {
    const healthy: PhaseResult = .{ .phase = .record, .iterations = 1, .records = 5000, .bytes = 1, .elapsed_ns = std.time.ns_per_ms };
    const crawl: PhaseResult = .{ .phase = .record, .iterations = 1, .records = 10, .bytes = 1, .elapsed_ns = std.time.ns_per_s };
    var report: Report = .{
        .workload = .default,
        .records_per_iteration = 5000,
        .trace_bytes = 1,
        .record = healthy,
        .replay = healthy,
        .compare = healthy,
    };
    try std.testing.expect(meetsGenerousFloor(report));
    report.replay = crawl;
    try std.testing.expect(!meetsGenerousFloor(report));
}
