//! The 'echo record' subcommand: runs the seeded job queue and writes a trace.

const std = @import("std");
const Io = std.Io;
const replay = @import("../replay.zig");
const orbit = @import("../orbit.zig");
const args_mod = @import("args.zig");
const exit = @import("exit.zig");
const fs = @import("fs.zig");
const output = @import("output.zig");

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
    \\  --format <1|2>              Trace format version to write (default: 1)
    \\  --demo <jobqueue|orbit>     Demo to record (default: jobqueue)
    \\  -h, --help                  Print this help
    \\
;

pub const Demo = enum { jobqueue, orbit };

pub const Options = struct {
    out_path: []const u8,
    demo: Demo = .jobqueue,
    seed: u64 = default_seed,
    ticks: u32 = default_ticks,
    jobs: u32 = default_jobs,
    reverse_tie_at: ?u64 = null,
    transcript_path: ?[]const u8 = null,
    format_major: u16 = 1,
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
    var format_major: u16 = 1;
    var demo: Demo = .jobqueue;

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
        } else if (std.mem.eql(u8, arg, "--format")) {
            const v = c.nextValue() catch return .{ .err = "missing value for --format" };
            if (std.mem.eql(u8, v, "1")) {
                format_major = 1;
            } else if (std.mem.eql(u8, v, "2")) {
                format_major = 2;
            } else {
                return .{ .err = "--format must be 1 or 2" };
            }
        } else if (std.mem.eql(u8, arg, "--demo")) {
            const v = c.nextValue() catch return .{ .err = "missing value for --demo" };
            if (std.mem.eql(u8, v, "jobqueue")) {
                demo = .jobqueue;
            } else if (std.mem.eql(u8, v, "orbit")) {
                demo = .orbit;
            } else {
                return .{ .err = "--demo must be jobqueue or orbit" };
            }
        } else {
            return .{ .err = "unexpected argument" };
        }
    }

    const path = out_path orelse return .{ .err = "missing required option --out <path>" };
    if (ticks == 0) return .{ .err = "--ticks must be at least 1" };
    if (demo == .orbit and jobs == 0) return .{ .err = "--jobs (bodies) must be at least 1 for the orbit demo" };

    return .{ .ok = .{
        .out_path = path,
        .demo = demo,
        .seed = seed,
        .ticks = ticks,
        .jobs = jobs,
        .reverse_tie_at = reverse_tie_at,
        .transcript_path = transcript_path,
        .format_major = format_major,
    } };
}

pub fn run(gpa: std.mem.Allocator, io: Io, argv: []const []const u8, out: anytype, err: anytype) !u8 {
    const opts = switch (parseOptions(argv)) {
        .help => {
            try out.writeAll(usage);
            return exit.ok;
        },
        .err => |msg| {
            try err.print("echo record: {s}\n\n{s}", .{ msg, usage });
            return exit.usage;
        },
        .ok => |o| o,
    };

    if (opts.transcript_path) |tpath| {
        if (try fs.samePath(gpa, io, opts.out_path, tpath)) {
            try err.print("echo record: --transcript '{s}' names the same file as --out\n", .{tpath});
            return exit.usage;
        }
    }

    var rec = switch (opts.demo) {
        .jobqueue => try replay.record(gpa, .{
            .seed = opts.seed,
            .ticks = opts.ticks,
            .jobs = opts.jobs,
            .reverse_tie_at = opts.reverse_tie_at,
        }),
        .orbit => try orbit.record(gpa, .{
            .seed = opts.seed,
            .ticks = opts.ticks,
            .bodies = opts.jobs,
            .reverse_impulse_at = opts.reverse_tie_at,
        }),
    };
    defer rec.deinit();

    const encoded = switch (opts.demo) {
        .jobqueue => try replay.encodeVersion(gpa, rec, opts.seed, opts.format_major),
        .orbit => try orbit.encode(gpa, rec, opts.seed, opts.format_major),
    };
    defer gpa.free(encoded);

    fs.writeAll(io, opts.out_path, encoded) catch |e| {
        try err.print("echo record: cannot write '{s}': {s}\n", .{ opts.out_path, @errorName(e) });
        return exit.io_error;
    };

    var inputs: usize = 0;
    var observations: usize = 0;
    var checkpoints: usize = 0;
    for (rec.items()) |r| {
        switch (r.class) {
            .input => inputs += 1,
            .observation => observations += 1,
            .checkpoint => checkpoints += 1,
            _ => {},
        }
    }

    try out.print("recorded {s}\n", .{opts.out_path});
    try out.print("seed: {d}\n", .{opts.seed});
    try out.print("ticks: {d}\n", .{opts.ticks});
    if (opts.demo == .orbit) {
        try out.writeAll("demo: orbit\n");
        try out.print("bodies: {d}\n", .{opts.jobs});
    } else {
        try out.print("jobs: {d}\n", .{opts.jobs});
    }
    if (opts.reverse_tie_at) |t| try out.print("reverse_tie_at: {d}\n", .{t});
    try out.print("events: {d} (inputs: {d}, observations: {d}, checkpoints: {d})\n", .{
        rec.items().len,
        inputs,
        observations,
        checkpoints,
    });
    try out.print("bytes: {d}\n", .{encoded.len});
    try output.writeCheckpointLine(out, "final_checkpoint", output.lastCheckpoint(rec.items()));

    if (opts.transcript_path) |tpath| {
        const text = try replay.transcript.render(gpa, rec.items());
        defer gpa.free(text);
        fs.writeAll(io, tpath, text) catch |e| {
            try err.print("echo record: cannot write transcript '{s}': {s}\n", .{ tpath, @errorName(e) });
            return exit.io_error;
        };
        try out.print("transcript: {s}\n", .{tpath});
    }
    return exit.ok;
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

test "run writes a complete trace and prints summary" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const path = try std.fmt.allocPrint(gpa, ".zig-cache/tmp/{s}/demo.echo", .{tmp.sub_path});
    defer gpa.free(path);

    var out_buf: std.Io.Writer.Allocating = .init(gpa);
    defer out_buf.deinit();
    var err_buf: std.Io.Writer.Allocating = .init(gpa);
    defer err_buf.deinit();

    const code = try run(gpa, io, &.{ "--out", path }, &out_buf.writer, &err_buf.writer);
    try std.testing.expectEqual(exit.ok, code);
    try std.testing.expectEqual(@as(usize, 0), err_buf.written().len);
    try std.testing.expect(std.mem.indexOf(u8, out_buf.written(), "seed: 6\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, out_buf.written(), "ticks: 12\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, out_buf.written(), "jobs: 8\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, out_buf.written(), "final_checkpoint: ") != null);
}

test "run writes optional transcript file when requested" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const trace_path = try std.fmt.allocPrint(gpa, ".zig-cache/tmp/{s}/demo.echo", .{tmp.sub_path});
    defer gpa.free(trace_path);
    const trans_path = try std.fmt.allocPrint(gpa, ".zig-cache/tmp/{s}/demo.transcript", .{tmp.sub_path});
    defer gpa.free(trans_path);

    var out_buf: std.Io.Writer.Allocating = .init(gpa);
    defer out_buf.deinit();
    var err_buf: std.Io.Writer.Allocating = .init(gpa);
    defer err_buf.deinit();

    const code = try run(gpa, io, &.{ "--out", trace_path, "--transcript", trans_path }, &out_buf.writer, &err_buf.writer);
    try std.testing.expectEqual(exit.ok, code);
    try std.testing.expect(std.mem.indexOf(u8, out_buf.written(), "transcript: ") != null);

    const got = try fs.readAll(gpa, io, trans_path);
    defer gpa.free(got);
    try std.testing.expect(got.len > 0);
    try std.testing.expect(std.mem.startsWith(u8, got, "0 0 input "));
}

test "run refuses a transcript path that names the output trace" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const path = try std.fmt.allocPrint(gpa, ".zig-cache/tmp/{s}/same.echo", .{tmp.sub_path});
    defer gpa.free(path);
    const dotted = try std.fmt.allocPrint(gpa, ".zig-cache/tmp/{s}/./same.echo", .{tmp.sub_path});
    defer gpa.free(dotted);

    var out_buf: std.Io.Writer.Allocating = .init(gpa);
    defer out_buf.deinit();
    var err_buf: std.Io.Writer.Allocating = .init(gpa);
    defer err_buf.deinit();

    const code = try run(gpa, io, &.{ "--out", path, "--transcript", dotted }, &out_buf.writer, &err_buf.writer);
    try std.testing.expectEqual(exit.usage, code);
    try std.testing.expect(std.mem.indexOf(u8, err_buf.written(), "names the same file as --out") != null);
    try std.testing.expectError(error.FileNotFound, tmp.dir.statFile(io, "same.echo", .{}));
}

test "parseOptions selects the demo" {
    const o = parseOptions(&.{ "--out", "o.echo", "--demo", "orbit" });
    try std.testing.expectEqual(Demo.orbit, o.ok.demo);
    const d = parseOptions(&.{ "--out", "o.echo" });
    try std.testing.expectEqual(Demo.jobqueue, d.ok.demo);
    try std.testing.expect(parseOptions(&.{ "--out", "o.echo", "--demo", "bogus" }) == .err);
    try std.testing.expect(parseOptions(&.{ "--out", "o.echo", "--demo" }) == .err);
}

test "run records the orbit demo" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try std.fmt.allocPrint(gpa, ".zig-cache/tmp/{s}/orbit.echo", .{tmp.sub_path});
    defer gpa.free(path);
    var out_buf: std.Io.Writer.Allocating = .init(gpa);
    defer out_buf.deinit();
    var err_buf: std.Io.Writer.Allocating = .init(gpa);
    defer err_buf.deinit();
    const code = try run(gpa, io, &.{ "--out", path, "--demo", "orbit", "--format", "2" }, &out_buf.writer, &err_buf.writer);
    try std.testing.expectEqual(exit.ok, code);
    try std.testing.expect(std.mem.indexOf(u8, out_buf.written(), "demo: orbit\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, out_buf.written(), "bodies: 8\n") != null);
}
