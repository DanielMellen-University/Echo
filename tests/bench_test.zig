//! Integration tests for the EC-009 replay speed benchmarks: the fixed
//! workload shape, the printed report, and the generous floor.

const std = @import("std");
const echo = @import("echo");
const bench = echo.bench;

test "benchmark report covers record, replay, and compare on one workload" {
    const gpa = std.testing.allocator;
    const w: bench.Workload = .{ .ticks = 200, .jobs = 50, .iterations = 3 };
    const report = try bench.run(gpa, std.testing.io, w);
    try std.testing.expectEqual(w, report.workload);
    // 200 checkpoints plus inputs and observations.
    try std.testing.expect(report.records_per_iteration > 200);
    try std.testing.expect(report.trace_bytes > 0);
    const phases = report.phases();
    try std.testing.expectEqual(bench.Phase.record, phases[0].phase);
    try std.testing.expectEqual(bench.Phase.replay, phases[1].phase);
    try std.testing.expectEqual(bench.Phase.compare, phases[2].phase);
    for (phases) |p| {
        try std.testing.expect(p.records > 0);
        try std.testing.expect(p.bytes > 0);
    }
}

test "benchmark report prints the CI line format" {
    const gpa = std.testing.allocator;
    const report = try bench.run(gpa, std.testing.io, .{ .ticks = 100, .jobs = 20, .iterations = 2 });
    var buf: std.Io.Writer.Allocating = .init(gpa);
    defer buf.deinit();
    try bench.writeReport(report, &buf.writer);
    const text = buf.written();
    // Echo the lines so `zig build test` logs show the same shape CI
    // prints from the bench step, at test scale.
    std.debug.print("\n{s}", .{text});
    try std.testing.expect(std.mem.indexOf(u8, text, "bench workload: seed=6 ticks=100 jobs=20 iterations=2\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "records_per_sec=") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "mib_per_sec=") != null);
}

test "fixed workload shape clears the generous floor" {
    // Same seed, ticks, and jobs as the CI workload, fewer iterations so
    // the test suite stays fast. The floor is report-only insurance
    // against a hang or pathological regression, not a speed threshold:
    // see docs/benchmarks.md.
    const gpa = std.testing.allocator;
    var w = bench.Workload.default;
    w.iterations = 2;
    const report = try bench.run(gpa, std.testing.io, w);
    var buf: std.Io.Writer.Allocating = .init(gpa);
    defer buf.deinit();
    try bench.writeReport(report, &buf.writer);
    std.debug.print("\n{s}", .{buf.written()});
    try std.testing.expect(bench.meetsGenerousFloor(report));
    for (report.phases()) |p| {
        try std.testing.expect(p.recordsPerSecond() > bench.generous_floor_records_per_sec);
    }
}
