//! The 'echo bench' subcommand: replay speed benchmarks (EC-009) on a
//! fixed seeded job queue workload. Report-only, see docs/benchmarks.md.

const std = @import("std");
const Io = std.Io;
const bench = @import("../bench.zig");
const args_mod = @import("args.zig");
const exit = @import("exit.zig");

pub const usage =
    \\Usage: echo bench [options]
    \\
    \\Measures record, replay, and compare throughput on a fixed seeded
    \\job queue workload and prints one line per phase. Report only:
    \\there is no pass or fail threshold. The CI test step prints these lines.
    \\
    \\Options:
    \\  --seed <u64>        Workload seed (default: 6)
    \\  --ticks <u32>       Simulation ticks per iteration (default: 2000)
    \\  --jobs <u32>        Jobs scheduled per iteration (default: 500)
    \\  --iterations <u32>  Repetitions per phase (default: 20)
    \\  -h, --help          Print this help
    \\
;

pub const Options = struct {
    workload: bench.Workload = .default,
};

pub const ParseOutcome = union(enum) {
    help,
    ok: Options,
    err: []const u8,
};

pub fn parseOptions(argv: []const []const u8) ParseOutcome {
    var w = bench.Workload.default;
    var c = args_mod.Cursor.init(argv);
    while (c.next()) |arg| {
        if (args_mod.isHelpFlag(arg)) {
            return .help;
        } else if (std.mem.eql(u8, arg, "--seed")) {
            w.seed = c.nextU64() catch return .{ .err = "invalid integer for --seed" };
        } else if (std.mem.eql(u8, arg, "--ticks")) {
            w.ticks = c.nextU32() catch return .{ .err = "invalid integer for --ticks" };
        } else if (std.mem.eql(u8, arg, "--jobs")) {
            w.jobs = c.nextU32() catch return .{ .err = "invalid integer for --jobs" };
        } else if (std.mem.eql(u8, arg, "--iterations")) {
            w.iterations = c.nextU32() catch return .{ .err = "invalid integer for --iterations" };
        } else {
            return .{ .err = "unexpected argument" };
        }
    }
    if (w.ticks == 0) return .{ .err = "--ticks must be at least 1" };
    if (w.jobs == 0) return .{ .err = "--jobs must be at least 1" };
    if (w.iterations == 0) return .{ .err = "--iterations must be at least 1" };
    if (w.ticks > bench.max_ticks) return .{ .err = "--ticks is too large" };
    if (w.jobs > bench.max_jobs) return .{ .err = "--jobs is too large" };
    if (w.iterations > bench.max_iterations) return .{ .err = "--iterations is too large" };
    return .{ .ok = .{ .workload = w } };
}

pub fn run(gpa: std.mem.Allocator, io: Io, argv: []const []const u8, out: anytype, err: anytype) !u8 {
    const opts = switch (parseOptions(argv)) {
        .help => {
            try out.writeAll(usage);
            return exit.ok;
        },
        .err => |msg| {
            try err.print("echo bench: {s}\n\n{s}", .{ msg, usage });
            return exit.usage;
        },
        .ok => |o| o,
    };
    const report = bench.run(gpa, io, opts.workload) catch |e| switch (e) {
        error.OutOfMemory => return e,
        error.InvalidWorkload => {
            try err.print("echo bench: invalid workload\n\n{s}", .{usage});
            return exit.usage;
        },
        error.BenchmarkMismatch => {
            try err.writeAll("echo bench: a phase did not reproduce the fixed workload\n");
            return exit.mismatch;
        },
        else => return e,
    };
    try bench.writeReport(report, out);
    return exit.ok;
}

test "bench command prints a report for a small workload" {
    const gpa = std.testing.allocator;
    var out_buf: std.Io.Writer.Allocating = .init(gpa);
    defer out_buf.deinit();
    var err_buf: std.Io.Writer.Allocating = .init(gpa);
    defer err_buf.deinit();
    const code = try run(gpa, std.testing.io, &.{ "--ticks", "60", "--jobs", "12", "--iterations", "2" }, &out_buf.writer, &err_buf.writer);
    try std.testing.expectEqual(exit.ok, code);
    try std.testing.expect(std.mem.indexOf(u8, out_buf.written(), "bench record:") != null);
    try std.testing.expect(std.mem.indexOf(u8, out_buf.written(), "bench replay:") != null);
    try std.testing.expect(std.mem.indexOf(u8, out_buf.written(), "bench compare:") != null);
    try std.testing.expectEqual(@as(usize, 0), err_buf.written().len);
}

test "bench options default to the fixed workload" {
    const outcome = parseOptions(&.{});
    try std.testing.expectEqual(bench.Workload.default, outcome.ok.workload);
    try std.testing.expect(parseOptions(&.{"--help"}) == .help);
}

test "bench options parse overrides" {
    const outcome = parseOptions(&.{ "--seed", "9", "--ticks", "100", "--jobs", "10", "--iterations", "2" });
    try std.testing.expectEqual(@as(u64, 9), outcome.ok.workload.seed);
    try std.testing.expectEqual(@as(u32, 100), outcome.ok.workload.ticks);
    try std.testing.expectEqual(@as(u32, 10), outcome.ok.workload.jobs);
    try std.testing.expectEqual(@as(u32, 2), outcome.ok.workload.iterations);
}

test "bench options reject bad values" {
    try std.testing.expectEqualStrings("--ticks must be at least 1", parseOptions(&.{ "--ticks", "0" }).err);
    try std.testing.expectEqualStrings("--iterations must be at least 1", parseOptions(&.{ "--iterations", "0" }).err);
    try std.testing.expectEqualStrings("invalid integer for --jobs", parseOptions(&.{ "--jobs", "many" }).err);
    try std.testing.expectEqualStrings("unexpected argument", parseOptions(&.{"--fast"}).err);
    try std.testing.expectEqualStrings("--iterations is too large", parseOptions(&.{ "--iterations", "100001" }).err);
}
