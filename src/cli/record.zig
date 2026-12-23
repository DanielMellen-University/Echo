//! The 'echo record' subcommand: runs the seeded job queue and writes a trace.

const std = @import("std");
const Io = std.Io;
const replay = @import("../replay.zig");
const orbit = @import("../orbit.zig");
const args_mod = @import("args.zig");
const exit = @import("exit.zig");
const fs = @import("fs.zig");
const output = @import("output.zig");
const relic = @import("relic.zig");
const relic_host = @import("../relic/host.zig");
const relic_input = @import("../relic/input.zig");
const relic_record = @import("../relic/record.zig");

pub const default_seed: u64 = 6;
pub const default_ticks: u32 = 12;
pub const default_jobs: u32 = 8;

pub const usage =
    \\Usage: echo record --out <path> [options]
    \\
    \\Records a seeded simulation or a trusted Relic program as an Echo trace.
    \\
    \\Options:
    \\  -o, --out <path>            Output trace file path (required)
    \\  --seed <u64>                PRNG seed (default: 6)
    \\  --ticks <u32>               Number of simulation ticks, >= 1 (default: 12)
    \\  --jobs <u32>                Number of jobs to schedule (default: 8)
    \\  --reverse-tie-at <tick>     Reverse equal-priority tie breaking at this tick
    \\  --transcript <path>         Also write canonical transcript to this path
    \\  --format <1|2>              Trace format version to write (default: 1)
    \\  --demo <jobqueue|orbit|relic>  Producer (default: jobqueue)
    \\  --relic <absolute path>    Pinned, trusted Relic executable
    \\  --program <path>           Local Relic source to snapshot
    \\  --stdin <path>             Optional finite stdin file
    \\  -- <args...>               Literal arguments to Relic (last option)
    \\  -h, --help                  Print this help
    \\
;

pub const Demo = enum { jobqueue, orbit, relic };

pub const Options = struct {
    out_path: []const u8,
    demo: Demo = .jobqueue,
    seed: u64 = default_seed,
    ticks: u32 = default_ticks,
    jobs: u32 = default_jobs,
    reverse_tie_at: ?u64 = null,
    transcript_path: ?[]const u8 = null,
    format_major: u16 = 1,
    relic_opts: relic.Options = .{},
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
    var relic_opts: relic.Options = .{};
    var has_simulation_opts = false;

    var c = args_mod.Cursor.init(argv);
    while (c.next()) |arg| {
        if (args_mod.isHelpFlag(arg)) {
            return .help;
        } else if (std.mem.eql(u8, arg, "--out") or std.mem.eql(u8, arg, "-o")) {
            out_path = c.nextValue() catch return .{ .err = "missing value for --out" };
        } else if (std.mem.eql(u8, arg, "--seed")) {
            has_simulation_opts = true;
            seed = c.nextU64() catch return .{ .err = "invalid integer for --seed" };
        } else if (std.mem.eql(u8, arg, "--ticks")) {
            has_simulation_opts = true;
            ticks = c.nextU32() catch return .{ .err = "invalid integer for --ticks" };
        } else if (std.mem.eql(u8, arg, "--jobs")) {
            has_simulation_opts = true;
            jobs = c.nextU32() catch return .{ .err = "invalid integer for --jobs" };
        } else if (std.mem.eql(u8, arg, "--reverse-tie-at")) {
            has_simulation_opts = true;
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
            } else if (std.mem.eql(u8, v, "relic")) {
                demo = .relic;
            } else {
                return .{ .err = "--demo must be jobqueue, orbit or relic" };
            }
        } else if (!(relic_opts.parse(arg, &c) catch return .{ .err = "missing or duplicate Relic option value" })) {
            return .{ .err = "unexpected argument" };
        }
    }

    const path = out_path orelse return .{ .err = "missing required option --out <path>" };
    if (demo == .relic and (relic_opts.executable == null or relic_opts.program == null))
        return .{ .err = "--demo relic requires --relic and --program" };
    if (demo == .relic and has_simulation_opts) return .{ .err = "simulation options cannot be used with --demo relic" };
    if (demo != .relic and relic_opts.present()) return .{ .err = "Relic options require --demo relic" };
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
        .relic_opts = relic_opts,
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

    if (opts.demo == .relic) return runRelic(gpa, io, opts, out, err);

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
        .relic => unreachable,
    };
    defer rec.deinit();

    const encoded = switch (opts.demo) {
        .jobqueue => try replay.encodeVersion(gpa, rec, opts.seed, opts.format_major),
        .orbit => try orbit.encode(gpa, rec, opts.seed, opts.format_major),
        .relic => unreachable,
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

fn runRelic(gpa: std.mem.Allocator, io: Io, opts: Options, out: anytype, err: anytype) !u8 {
    if (try opts.relic_opts.aliasesOutput(gpa, io, opts.out_path) or
        (if (opts.transcript_path) |path| try opts.relic_opts.aliasesOutput(gpa, io, path) else false))
    {
        try err.writeAll("echo record: output aliases a Relic input file\n");
        return exit.usage;
    }
    const local = relic.Local.read(gpa, io, opts.relic_opts) catch |e| return relic.report("record", e, err);
    defer local.deinit(gpa);
    const digest = try relic_input.fingerprint(local.source);
    const captured = relic_host.execute(gpa, io, opts.relic_opts.executable.?, local.source, local.invocation) catch |e| return relic.report("record", e, err);
    defer captured.deinit(gpa);
    var rec = try relic_record.makeInvocation(gpa, digest, local.invocation, captured.output());
    defer rec.deinit();
    const encoded = try relic_record.encode(gpa, rec, opts.format_major);
    defer gpa.free(encoded);

    fs.writeAll(io, opts.out_path, encoded) catch |e| {
        try err.print("echo record: cannot write '{s}': {s}\n", .{ opts.out_path, @errorName(e) });
        return exit.io_error;
    };
    if (opts.transcript_path) |path| {
        const text = try replay.transcript.render(gpa, rec.items());
        defer gpa.free(text);
        fs.writeAll(io, path, text) catch |e| {
            try err.print("echo record: cannot write transcript '{s}': {s}\n", .{ path, @errorName(e) });
            return exit.io_error;
        };
    }
    try out.print("recorded {s}\nproducer: relic\nprogram_exit: {d}\n", .{ opts.out_path, captured.exit_code });
    try output.writeCheckpointLine(out, "final_checkpoint", output.lastCheckpoint(rec.items()));
    return exit.ok;
}

test "Relic options require explicit producer and preserve literal arguments" {
    const opts = parseOptions(&.{ "--out", "r.echo", "--demo", "relic", "--relic", "/bin/relic", "--program", "p.relic", "--", "--help", "two words" });
    try std.testing.expectEqual(Demo.relic, opts.ok.demo);
    try std.testing.expectEqualStrings("--help", opts.ok.relic_opts.argv.?[0]);
    try std.testing.expectEqualStrings("two words", opts.ok.relic_opts.argv.?[1]);
    try std.testing.expect(parseOptions(&.{ "--out", "r.echo", "--program", "p.relic" }) == .err);
    try std.testing.expect(parseOptions(&.{ "--out", "r.echo", "--demo", "relic" }) == .err);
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
