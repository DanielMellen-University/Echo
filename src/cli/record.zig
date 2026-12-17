//! The 'echo record' subcommand: runs the seeded job queue and writes a trace.

const std = @import("std");
const args_mod = @import("args.zig");

pub const default_seed: u64 = 6;
pub const default_ticks: u32 = 12;
pub const default_jobs: u32 = 8;

pub const usage =
    \\Usage: echo record --out <path> [options]
    \\
    \\Records a seeded job queue run as an Echo trace file.
    \\
    \\Options:
    \\  -o, --out <path>            Output trace file path (required)
    \\  --seed <u64>                PRNG seed (default: 6)
    \\  --ticks <u32>               Number of simulation ticks, >= 1 (default: 12)
    \\  --jobs <u32>                Number of jobs to schedule (default: 8)
    \\  --reverse-tie-at <tick>     Reverse equal-priority tie breaking at this tick
    \\  --transcript <path>         Also write canonical transcript to this path
    \\  -h, --help                  Print this help
    \\
;

pub const Options = struct {
    out_path: []const u8,
    seed: u64 = default_seed,
    ticks: u32 = default_ticks,
    jobs: u32 = default_jobs,
    reverse_tie_at: ?u64 = null,
    transcript_path: ?[]const u8 = null,
};

pub const ParseOutcome = union(enum) {
    help,
    ok: Options,
    err: []const u8,
};

pub fn parseOptions(argv: []const []const u8) ParseOutcome {
    var out_path: ?[]const u8 = null;
    var seed: u64 = default_seed;
    var ticks: u32 = default_ticks;
    var jobs: u32 = default_jobs;
    var reverse_tie_at: ?u64 = null;
    var transcript_path: ?[]const u8 = null;

    var c = args_mod.Cursor.init(argv);
    while (c.next()) |arg| {
        if (args_mod.isHelpFlag(arg)) {
            return .help;
        } else if (std.mem.eql(u8, arg, "--out") or std.mem.eql(u8, arg, "-o")) {
            out_path = c.nextValue() catch return .{ .err = "missing value for --out" };
        } else if (std.mem.eql(u8, arg, "--seed")) {
            seed = c.nextU64() catch return .{ .err = "invalid integer for --seed" };
        } else if (std.mem.eql(u8, arg, "--ticks")) {
            ticks = c.nextU32() catch return .{ .err = "invalid integer for --ticks" };
        } else if (std.mem.eql(u8, arg, "--jobs")) {
            jobs = c.nextU32() catch return .{ .err = "invalid integer for --jobs" };
        } else if (std.mem.eql(u8, arg, "--reverse-tie-at")) {
            reverse_tie_at = c.nextU64() catch return .{ .err = "invalid integer for --reverse-tie-at" };
        } else if (std.mem.eql(u8, arg, "--transcript")) {
            transcript_path = c.nextValue() catch return .{ .err = "missing value for --transcript" };
        } else {
            return .{ .err = "unexpected argument" };
        }
    }

    const path = out_path orelse return .{ .err = "missing required option --out <path>" };
    if (ticks == 0) return .{ .err = "--ticks must be at least 1" };

    return .{ .ok = .{
        .out_path = path,
        .seed = seed,
        .ticks = ticks,
        .jobs = jobs,
        .reverse_tie_at = reverse_tie_at,
        .transcript_path = transcript_path,
    } };
}

test "parseOptions applies demo defaults and parses all flags" {
    const o1 = parseOptions(&.{ "--out", "demo.echo" });
    try std.testing.expectEqualStrings("demo.echo", o1.ok.out_path);
    try std.testing.expectEqual(@as(u64, 6), o1.ok.seed);
    try std.testing.expectEqual(@as(u32, 12), o1.ok.ticks);
    try std.testing.expectEqual(@as(u32, 8), o1.ok.jobs);
    try std.testing.expect(o1.ok.reverse_tie_at == null);
    try std.testing.expect(o1.ok.transcript_path == null);

    const o2 = parseOptions(&.{ "-o", "d.echo", "--seed", "99", "--ticks", "20", "--jobs", "5", "--reverse-tie-at", "6", "--transcript", "d.txt" });
    try std.testing.expectEqualStrings("d.echo", o2.ok.out_path);
    try std.testing.expectEqual(@as(u64, 99), o2.ok.seed);
    try std.testing.expectEqual(@as(u32, 20), o2.ok.ticks);
    try std.testing.expectEqual(@as(u32, 5), o2.ok.jobs);
    try std.testing.expectEqual(@as(?u64, 6), o2.ok.reverse_tie_at);
    try std.testing.expectEqualStrings("d.txt", o2.ok.transcript_path.?);
}

test "parseOptions rejects missing out, zero ticks, and unknown flags" {
    try std.testing.expect(parseOptions(&.{}) == .err);
    try std.testing.expect(parseOptions(&.{ "--out", "a.echo", "--ticks", "0" }) == .err);
    try std.testing.expect(parseOptions(&.{ "--out", "a.echo", "--bogus" }) == .err);
    try std.testing.expect(parseOptions(&.{"--help"}) == .help);
}
