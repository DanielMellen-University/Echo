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
        try err.print("echo compare: cannot read '{s}': {s}\n", .{ opts.expected_path, @errorName(e) });
        return exit.io_error;
    };
    defer gpa.free(exp_bytes);

    const act_bytes = fs.readAll(gpa, io, opts.actual_path) catch |e| {
        try err.print("echo compare: cannot read '{s}': {s}\n", .{ opts.actual_path, @errorName(e) });
        return exit.io_error;
    };
    defer gpa.free(act_bytes);

    if (opts.transcript_mode) {
        var exp_rec = replay_mod.transcript.parse(gpa, exp_bytes) catch |e| {
            try err.print("echo compare: invalid expected transcript '{s}': {s}\n", .{ opts.expected_path, @errorName(e) });
            return exit.corrupt;
        };
        defer exp_rec.deinit();
        var act_rec = replay_mod.transcript.parse(gpa, act_bytes) catch |e| {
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

    var exp_rec = try replay_mod.run.fromTrace(gpa, &exp_trace);
    defer exp_rec.deinit();
    var act_rec = try replay_mod.run.fromTrace(gpa, &act_trace);
    defer act_rec.deinit();

    return compareRecordings(exp_rec.items(), act_rec.items(), out);
}
