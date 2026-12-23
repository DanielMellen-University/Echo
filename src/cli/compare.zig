//! The 'echo compare' subcommand: compares two traces (or two canonical
//! transcripts with --transcript) and reports the earliest mismatching tick.

const std = @import("std");
const Io = std.Io;
const format = @import("../format.zig");
const replay_mod = @import("../replay.zig");
const args_mod = @import("args.zig");
const exit = @import("exit.zig");
const fs = @import("fs.zig");
const output = @import("output.zig");
const relic_schema = @import("../relic/schema.zig");
const relic_verify = @import("../relic/verify.zig");
const relic = @import("relic.zig");

pub const usage =
    \\Usage: echo compare [--transcript] <expected> <actual>
    \\
    \\Compares two complete trace files (or two canonical transcript files when
    \\--transcript is passed) and reports the earliest tick where they differ.
    \\
    \\Options:
    \\  --transcript    Compare two canonical transcript files instead of traces
    \\  -h, --help      Print this help
    \\
;

pub const Options = struct {
    expected_path: []const u8,
    actual_path: []const u8,
    transcript_mode: bool = false,
};

pub const ParseOutcome = union(enum) {
    help,
    ok: Options,
    err: []const u8,
};

pub fn parseOptions(argv: []const []const u8) ParseOutcome {
    var expected_path: ?[]const u8 = null;
    var actual_path: ?[]const u8 = null;
    var transcript_mode = false;

    var c = args_mod.Cursor.init(argv);
    while (c.next()) |arg| {
        if (args_mod.isHelpFlag(arg)) {
            return .help;
        } else if (std.mem.eql(u8, arg, "--transcript")) {
            transcript_mode = true;
        } else if (std.mem.startsWith(u8, arg, "-")) {
            return .{ .err = "unknown option" };
        } else if (expected_path == null) {
            expected_path = arg;
        } else if (actual_path == null) {
            actual_path = arg;
        } else {
            return .{ .err = "unexpected extra positional argument" };
        }
    }

    const exp = expected_path orelse return .{ .err = "missing expected and actual paths" };
    const act = actual_path orelse return .{ .err = "missing actual path" };
    return .{ .ok = .{
        .expected_path = exp,
        .actual_path = act,
        .transcript_mode = transcript_mode,
    } };
}

fn reportBadTrace(err: anytype, label: []const u8, path: []const u8, trace: *const format.Trace) !u8 {
    try err.print("echo compare: {s} trace '{s}' is {s} ({s}", .{
        label,
        path,
        @tagName(trace.status),
        @tagName(trace.reason),
    });
    if (trace.first_bad_offset) |off| {
        try err.print(" at offset {d}", .{off});
    }
    try err.writeAll(")\n");
    return exit.fromStatus(trace.status);
}

fn compareRecordings(expected: []const replay_mod.Record, actual: []const replay_mod.Record, out: anytype) !u8 {
    if (replay_mod.firstMismatch(expected, actual)) |m| {
        try output.writeMismatch(out, m);
        return exit.mismatch;
    }
    try out.writeAll("result: match\n");
    try out.print("records: {d}\n", .{expected.len});
    try output.writeCheckpointLine(out, "final_checkpoint", output.lastCheckpoint(expected));
    return exit.ok;
}

pub fn run(gpa: std.mem.Allocator, io: Io, argv: []const []const u8, out: anytype, err: anytype) !u8 {
    const opts = switch (parseOptions(argv)) {
        .help => {
            try out.writeAll(usage);
            return exit.ok;
        },
        .err => |msg| {
            try err.print("echo compare: {s}\n\n{s}", .{ msg, usage });
            return exit.usage;
        },
        .ok => |o| o,
    };

    const exp_bytes = fs.readAll(gpa, io, opts.expected_path) catch |e| {
        if (e == error.OutOfMemory) return e;
        try err.print("echo compare: cannot read '{s}': {s}\n", .{ opts.expected_path, @errorName(e) });
        return exit.io_error;
    };
    defer gpa.free(exp_bytes);

    const act_bytes = fs.readAll(gpa, io, opts.actual_path) catch |e| {
        if (e == error.OutOfMemory) return e;
        try err.print("echo compare: cannot read '{s}': {s}\n", .{ opts.actual_path, @errorName(e) });
        return exit.io_error;
    };
    defer gpa.free(act_bytes);

    if (opts.transcript_mode) {
        var exp_rec = replay_mod.transcript.parse(gpa, exp_bytes) catch |e| {
            if (e == error.OutOfMemory) return e;
            try err.print("echo compare: invalid expected transcript '{s}': {s}\n", .{ opts.expected_path, @errorName(e) });
            return exit.corrupt;
        };
        defer exp_rec.deinit();
        var act_rec = replay_mod.transcript.parse(gpa, act_bytes) catch |e| {
            if (e == error.OutOfMemory) return e;
            try err.print("echo compare: invalid actual transcript '{s}': {s}\n", .{ opts.actual_path, @errorName(e) });
            return exit.corrupt;
        };
        defer act_rec.deinit();
        return compareRecordings(exp_rec.items(), act_rec.items(), out);
    }

    var exp_trace = try format.read(gpa, exp_bytes);
    defer exp_trace.deinit(gpa);
    if (exp_trace.status != .complete) return reportBadTrace(err, "expected", opts.expected_path, &exp_trace);

    var act_trace = try format.read(gpa, act_bytes);
    defer act_trace.deinit(gpa);
    if (act_trace.status != .complete) return reportBadTrace(err, "actual", opts.actual_path, &act_trace);

    const exp_h = exp_trace.header.?;
    const act_h = act_trace.header.?;
    if (exp_h.schema_id != act_h.schema_id or exp_h.schema_version != act_h.schema_version) {
        try err.print("echo compare: schema mismatch (expected {d}.{d}, actual {d}.{d})\n", .{
            exp_h.schema_id,
            exp_h.schema_version,
            act_h.schema_id,
            act_h.schema_version,
        });
        return exit.corrupt;
    }

    if (exp_h.schema_id == relic_schema.schema_id) {
        _ = relic_verify.validate(&exp_trace) catch |e| return relic.report("compare", e, err);
        _ = relic_verify.validate(&act_trace) catch |e| return relic.report("compare", e, err);
    }

    var exp_rec = try replay_mod.run.fromTrace(gpa, &exp_trace);
    defer exp_rec.deinit();
    var act_rec = try replay_mod.run.fromTrace(gpa, &act_trace);
    defer act_rec.deinit();

    return compareRecordings(exp_rec.items(), act_rec.items(), out);
}

test "parseOptions handles trace and transcript modes" {
    const o1 = parseOptions(&.{ "a.echo", "b.echo" });
    try std.testing.expectEqualStrings("a.echo", o1.ok.expected_path);
    try std.testing.expectEqualStrings("b.echo", o1.ok.actual_path);
    try std.testing.expect(!o1.ok.transcript_mode);

    const o2 = parseOptions(&.{ "--transcript", "a.txt", "b.txt" });
    try std.testing.expect(o2.ok.transcript_mode);

    try std.testing.expect(parseOptions(&.{"--help"}) == .help);
    try std.testing.expect(parseOptions(&.{"only_one"}) == .err);
    try std.testing.expect(parseOptions(&.{ "a", "b", "c" }) == .err);
}

test "run compares matching traces, diverged traces, and rejects schema mismatch" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var clean = try replay_mod.record(gpa, .{ .seed = 6, .ticks = 12, .jobs = 8 });
    defer clean.deinit();
    const clean_bytes = try replay_mod.encode(gpa, clean, 6);
    defer gpa.free(clean_bytes);

    var div = try replay_mod.record(gpa, .{ .seed = 6, .ticks = 12, .jobs = 8, .reverse_tie_at = 6 });
    defer div.deinit();
    const div_bytes = try replay_mod.encode(gpa, div, 6);
    defer gpa.free(div_bytes);

    var other_w = try format.Writer.init(gpa, .{ .header = .{ .schema_id = 2, .schema_version = 1 } });
    defer other_w.deinit();
    const other_bytes = try other_w.finish();
    defer gpa.free(other_bytes);

    const p_clean = try std.fmt.allocPrint(gpa, ".zig-cache/tmp/{s}/clean.echo", .{tmp.sub_path});
    defer gpa.free(p_clean);
    const p_div = try std.fmt.allocPrint(gpa, ".zig-cache/tmp/{s}/div.echo", .{tmp.sub_path});
    defer gpa.free(p_div);
    const p_other = try std.fmt.allocPrint(gpa, ".zig-cache/tmp/{s}/other.echo", .{tmp.sub_path});
    defer gpa.free(p_other);

    try fs.writeAll(io, p_clean, clean_bytes);
    try fs.writeAll(io, p_div, div_bytes);
    try fs.writeAll(io, p_other, other_bytes);

    var out_buf: std.Io.Writer.Allocating = .init(gpa);
    defer out_buf.deinit();
    var err_buf: std.Io.Writer.Allocating = .init(gpa);
    defer err_buf.deinit();

    const c_same = try run(gpa, io, &.{ p_clean, p_clean }, &out_buf.writer, &err_buf.writer);
    try std.testing.expectEqual(exit.ok, c_same);
    try std.testing.expect(std.mem.indexOf(u8, out_buf.written(), "result: match\n") != null);

    out_buf.clearRetainingCapacity();
    const c_div = try run(gpa, io, &.{ p_clean, p_div }, &out_buf.writer, &err_buf.writer);
    try std.testing.expectEqual(exit.mismatch, c_div);
    try std.testing.expect(std.mem.indexOf(u8, out_buf.written(), "first_mismatch_tick: 6\n") != null);

    err_buf.clearRetainingCapacity();
    const c_schema = try run(gpa, io, &.{ p_clean, p_other }, &out_buf.writer, &err_buf.writer);
    try std.testing.expectEqual(exit.corrupt, c_schema);
    try std.testing.expect(std.mem.indexOf(u8, err_buf.written(), "schema mismatch") != null);
}
