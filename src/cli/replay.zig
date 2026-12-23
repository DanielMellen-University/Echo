//! The 'echo replay' subcommand: replays a complete job queue trace on the
//! virtual clock and checks it against the recorded trace.

const std = @import("std");
const Io = std.Io;
const format = @import("../format.zig");
const replay_mod = @import("../replay.zig");
const orbit = @import("../orbit.zig");
const args_mod = @import("args.zig");
const exit = @import("exit.zig");
const fs = @import("fs.zig");
const stream_replay = @import("stream_replay.zig");
const output = @import("output.zig");
const relic = @import("relic.zig");
const relic_host = @import("../relic/host.zig");
const relic_record = @import("../relic/record.zig");
const relic_schema = @import("../relic/schema.zig");
const relic_verify = @import("../relic/verify.zig");

pub const usage =
    \\Usage: echo replay <trace.echo> [options]
    \\
    \\Replays a complete trace with its producer and verifies every
    \\event, observation, and checkpoint digest against the recording.
    \\
    \\Options:
    \\  --stream                    Use bounded-memory job-queue replay (no transcript)
    \\  --reverse-tie-at <tick>     Reverse equal-priority tie breaking at this tick
    \\  --transcript <path|->       Write canonical transcript to path (or '-' for stdout)
    \\  --relic <absolute path>     Pinned trusted executable for Relic traces
    \\  --program <path>            Local source; must match the trace fingerprint
    \\  --stdin <path>              Same finite stdin file used for recording
    \\  -- <args...>                Same literal program arguments (last option)
    \\  -h, --help                  Print this help
    \\
;

pub const Options = struct {
    path: []const u8,
    stream: bool = false,
    reverse_tie_at: ?u64 = null,
    transcript_path: ?[]const u8 = null,
    relic_opts: relic.Options = .{},
};

pub const ParseOutcome = union(enum) {
    help,
    ok: Options,
    err: []const u8,
};

pub fn parseOptions(argv: []const []const u8) ParseOutcome {
    var path: ?[]const u8 = null;
    var stream = false;
    var reverse_tie_at: ?u64 = null;
    var transcript_path: ?[]const u8 = null;
    var relic_opts: relic.Options = .{};

    var c = args_mod.Cursor.init(argv);
    while (c.next()) |arg| {
        if (args_mod.isHelpFlag(arg)) {
            return .help;
        } else if (std.mem.eql(u8, arg, "--stream")) {
            stream = true;
        } else if (std.mem.eql(u8, arg, "--reverse-tie-at")) {
            reverse_tie_at = c.nextU64() catch return .{ .err = "invalid integer for --reverse-tie-at" };
        } else if (std.mem.eql(u8, arg, "--transcript")) {
            transcript_path = c.nextValue() catch return .{ .err = "missing value for --transcript" };
        } else if (relic_opts.parse(arg, &c) catch return .{ .err = "missing or duplicate Relic option value" }) {
            continue;
        } else if (std.mem.startsWith(u8, arg, "-")) {
            return .{ .err = "unknown option" };
        } else if (path == null) {
            path = arg;
        } else {
            return .{ .err = "unexpected extra positional argument" };
        }
    }

    const p = path orelse return .{ .err = "missing required trace path" };
    return .{ .ok = .{
        .path = p,
        .stream = stream,
        .reverse_tie_at = reverse_tie_at,
        .transcript_path = transcript_path,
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
            try err.print("echo replay: {s}\n\n{s}", .{ msg, usage });
            return exit.usage;
        },
        .ok => |o| o,
    };

    if (opts.stream) {
        if (opts.transcript_path != null or opts.relic_opts.present()) {
            try err.writeAll("echo replay: --stream does not support transcripts or Relic options\n");
            return exit.usage;
        }
        return stream_replay.run(gpa, io, opts.path, opts.reverse_tie_at, out, err);
    }

    if (opts.transcript_path) |tpath| {
        if (!std.mem.eql(u8, tpath, "-") and try fs.samePath(gpa, io, opts.path, tpath)) {
            try err.print("echo replay: --transcript '{s}' names the input trace\n", .{tpath});
            return exit.usage;
        }
    }

    const data = fs.readAll(gpa, io, opts.path) catch |e| {
        if (e == error.OutOfMemory) return e;
        try err.print("echo replay: cannot read '{s}': {s}\n", .{ opts.path, @errorName(e) });
        return exit.io_error;
    };
    defer gpa.free(data);

    var trace = try format.read(gpa, data);
    defer trace.deinit(gpa);

    if (trace.status != .complete) {
        try err.print("echo replay: trace '{s}' is {s} ({s}", .{
            opts.path,
            @tagName(trace.status),
            @tagName(trace.reason),
        });
        if (trace.first_bad_offset) |off| {
            try err.print(" at offset {d}", .{off});
        }
        try err.writeAll(")\n");
        return exit.fromStatus(trace.status);
    }

    const is_relic = trace.header.?.schema_id == relic_schema.schema_id;
    if (is_relic and opts.reverse_tie_at != null) {
        try err.writeAll("echo replay: --reverse-tie-at is not a Relic option\n");
        return exit.usage;
    }
    if (!is_relic and opts.relic_opts.present()) {
        try err.writeAll("echo replay: Relic options require a Relic trace\n");
        return exit.usage;
    }
    if (is_relic) {
        if (opts.transcript_path) |path| {
            if (!std.mem.eql(u8, path, "-") and try opts.relic_opts.aliasesOutput(gpa, io, path)) {
                try err.writeAll("echo replay: --transcript aliases a Relic input file\n");
                return exit.usage;
            }
        }
    }
    var verdict = if (is_relic)
        runRelic(gpa, io, &trace, opts.relic_opts) catch |e| return relic.report("replay", e, err)
    else
        (if (trace.header.?.schema_id == orbit.schema_id)
            orbit.verify(gpa, &trace)
        else
            replay_mod.verify(gpa, &trace, .{ .reverse_tie_at = opts.reverse_tie_at })) catch |e| {
            switch (e) {
                error.SchemaMismatch => {
                    const h = trace.header.?;
                    try err.print("echo replay: unsupported schema {d}.{d} (expected 1.1, 2.1, or 3.1)\n", .{ h.schema_id, h.schema_version });
                    return exit.corrupt;
                },
                error.BadInput => {
                    try err.writeAll("echo replay: malformed input payload\n");
                    return exit.corrupt;
                },
                error.TooLarge => {
                    try err.writeAll("echo replay: trace exceeds adapter limits\n");
                    return exit.corrupt;
                },
                error.TraceNotComplete => return exit.incomplete,
                else => return e,
            }
        };
    defer verdict.deinit();

    const transcript_to_stdout = if (opts.transcript_path) |tp| std.mem.eql(u8, tp, "-") else false;
    if (opts.transcript_path) |tp| {
        const text = try replay_mod.transcript.render(gpa, verdict.replayed.items());
        defer gpa.free(text);
        if (transcript_to_stdout) {
            try out.writeAll(text);
        } else {
            fs.writeAll(io, tp, text) catch |e| {
                try err.print("echo replay: cannot write transcript '{s}': {s}\n", .{ tp, @errorName(e) });
                return exit.io_error;
            };
        }
    }

    if (verdict.mismatch()) |m| {
        if (transcript_to_stdout) {
            try output.writeMismatch(err, m);
        } else {
            try output.writeMismatch(out, m);
        }
        return exit.mismatch;
    }

    if (!transcript_to_stdout) {
        const h = trace.header.?;
        try out.writeAll("result: match\n");
        if (is_relic) {
            try out.writeAll("producer: relic\n");
        } else {
            try out.print("seed: {d}\n", .{h.seed});
        }
        try out.print("ticks: {d}\n", .{trace.tally.finalTick() + 1});
        try out.print("records: {d}\n", .{verdict.replayed.items().len});
        try output.writeCheckpointLine(out, "final_checkpoint", output.lastCheckpoint(verdict.replayed.items()));
        if (opts.transcript_path) |tp| {
            try out.print("transcript: {s}\n", .{tp});
        }
    }
    return exit.ok;
}

fn runRelic(gpa: std.mem.Allocator, io: Io, trace: *const format.Trace, opts: relic.Options) !replay_mod.Verdict {
    _ = try relic_verify.validate(trace);
    const executable = opts.executable orelse return error.RelicOptionsRequired;
    const local = try relic.Local.read(gpa, io, opts);
    defer local.deinit(gpa);
    const digest = try relic_verify.requireInvocation(gpa, trace, local.source, local.invocation);
    var recorded = try replay_mod.run.fromTrace(gpa, trace);
    errdefer recorded.deinit();
    const captured = try relic_host.execute(gpa, io, executable, local.source, local.invocation);
    defer captured.deinit(gpa);
    const replayed = try relic_record.makeInvocation(gpa, digest, local.invocation, captured.output());
    return .{ .recorded = recorded, .replayed = replayed };
}

test "replay keeps options for an explicitly selected Relic invocation" {
    const o = parseOptions(&.{ "demo.echo", "--relic", "/bin/relic", "--program", "local.relic", "--stdin", "input.txt", "--", "--help" });
    try std.testing.expectEqualStrings("local.relic", o.ok.relic_opts.program.?);
    try std.testing.expectEqualStrings("input.txt", o.ok.relic_opts.stdin_path.?);
    try std.testing.expectEqualStrings("--help", o.ok.relic_opts.argv.?[0]);
    try std.testing.expect(parseOptions(&.{ "demo.echo", "--relic" }) == .err);
}

test "parseOptions handles trace path, flags, help, and errors" {
    const o = parseOptions(&.{ "demo.echo", "--reverse-tie-at", "6", "--transcript", "-" });
    try std.testing.expectEqualStrings("demo.echo", o.ok.path);
    try std.testing.expectEqual(@as(?u64, 6), o.ok.reverse_tie_at);
    try std.testing.expectEqualStrings("-", o.ok.transcript_path.?);

    try std.testing.expect(parseOptions(&.{"-h"}) == .help);
    try std.testing.expect(parseOptions(&.{}) == .err);
    try std.testing.expect(parseOptions(&.{ "a.echo", "b.echo" }) == .err);
    try std.testing.expect(parseOptions(&.{ "a.echo", "--reverse-tie-at", "bad" }) == .err);
}

test "run verifies clean trace and reports tick-6 divergence" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var rec = try replay_mod.record(gpa, .{ .seed = 6, .ticks = 12, .jobs = 8 });
    defer rec.deinit();
    const encoded = try replay_mod.encode(gpa, rec, 6);
    defer gpa.free(encoded);

    const path = try std.fmt.allocPrint(gpa, ".zig-cache/tmp/{s}/clean.echo", .{tmp.sub_path});
    defer gpa.free(path);
    try fs.writeAll(io, path, encoded);

    var out_buf: std.Io.Writer.Allocating = .init(gpa);
    defer out_buf.deinit();
    var err_buf: std.Io.Writer.Allocating = .init(gpa);
    defer err_buf.deinit();

    const c_ok = try run(gpa, io, &.{path}, &out_buf.writer, &err_buf.writer);
    try std.testing.expectEqual(exit.ok, c_ok);
    try std.testing.expect(std.mem.indexOf(u8, out_buf.written(), "result: match\n") != null);

    out_buf.clearRetainingCapacity();
    const c_div = try run(gpa, io, &.{ path, "--reverse-tie-at", "6" }, &out_buf.writer, &err_buf.writer);
    try std.testing.expectEqual(exit.mismatch, c_div);
    try std.testing.expect(std.mem.indexOf(u8, out_buf.written(), "first_mismatch_tick: 6\n") != null);
}

test "run writes transcript to file or stdout" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var rec = try replay_mod.record(gpa, .{ .seed = 6, .ticks = 12, .jobs = 8 });
    defer rec.deinit();
    const encoded = try replay_mod.encode(gpa, rec, 6);
    defer gpa.free(encoded);

    const trace_path = try std.fmt.allocPrint(gpa, ".zig-cache/tmp/{s}/clean.echo", .{tmp.sub_path});
    defer gpa.free(trace_path);
    const trans_path = try std.fmt.allocPrint(gpa, ".zig-cache/tmp/{s}/out.transcript", .{tmp.sub_path});
    defer gpa.free(trans_path);
    try fs.writeAll(io, trace_path, encoded);

    var out_buf: std.Io.Writer.Allocating = .init(gpa);
    defer out_buf.deinit();
    var err_buf: std.Io.Writer.Allocating = .init(gpa);
    defer err_buf.deinit();

    const c_file = try run(gpa, io, &.{ trace_path, "--transcript", trans_path }, &out_buf.writer, &err_buf.writer);
    try std.testing.expectEqual(exit.ok, c_file);
    const file_text = try fs.readAll(gpa, io, trans_path);
    defer gpa.free(file_text);

    out_buf.clearRetainingCapacity();
    const c_stdout = try run(gpa, io, &.{ trace_path, "--transcript", "-" }, &out_buf.writer, &err_buf.writer);
    try std.testing.expectEqual(exit.ok, c_stdout);
    try std.testing.expectEqualStrings(file_text, out_buf.written());
}

test "run refuses a transcript path that names the input trace" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var rec = try replay_mod.record(gpa, .{ .seed = 6, .ticks = 12, .jobs = 8 });
    defer rec.deinit();
    const encoded = try replay_mod.encode(gpa, rec, 6);
    defer gpa.free(encoded);

    const path = try std.fmt.allocPrint(gpa, ".zig-cache/tmp/{s}/input.echo", .{tmp.sub_path});
    defer gpa.free(path);
    const dotted = try std.fmt.allocPrint(gpa, ".zig-cache/tmp/{s}/./input.echo", .{tmp.sub_path});
    defer gpa.free(dotted);
    try fs.writeAll(io, path, encoded);

    var out_buf: std.Io.Writer.Allocating = .init(gpa);
    defer out_buf.deinit();
    var err_buf: std.Io.Writer.Allocating = .init(gpa);
    defer err_buf.deinit();

    const code = try run(gpa, io, &.{ path, "--transcript", dotted }, &out_buf.writer, &err_buf.writer);
    try std.testing.expectEqual(exit.usage, code);
    try std.testing.expect(std.mem.indexOf(u8, err_buf.written(), "names the input trace") != null);
    const after = try fs.readAll(gpa, io, path);
    defer gpa.free(after);
    try std.testing.expectEqualSlices(u8, encoded, after);
}

test "run verifies an orbit trace" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var rec = try orbit.record(gpa, .{ .seed = 6, .ticks = 12, .bodies = 8 });
    defer rec.deinit();
    const encoded = try orbit.encode(gpa, rec, 6, 1);
    defer gpa.free(encoded);
    const path = try std.fmt.allocPrint(gpa, ".zig-cache/tmp/{s}/orbit.echo", .{tmp.sub_path});
    defer gpa.free(path);
    try fs.writeAll(io, path, encoded);
    var out_buf: std.Io.Writer.Allocating = .init(gpa);
    defer out_buf.deinit();
    var err_buf: std.Io.Writer.Allocating = .init(gpa);
    defer err_buf.deinit();
    const code = try run(gpa, io, &.{path}, &out_buf.writer, &err_buf.writer);
    try std.testing.expectEqual(exit.ok, code);
    try std.testing.expect(std.mem.indexOf(u8, out_buf.written(), "result: match\n") != null);
}

test "stream CLI preserves matched output and reports the first divergence" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var legacy: std.Io.Writer.Allocating = .init(gpa);
    defer legacy.deinit();
    var streamed: std.Io.Writer.Allocating = .init(gpa);
    defer streamed.deinit();
    var err: std.Io.Writer.Allocating = .init(gpa);
    defer err.deinit();
    const path = "fixtures/seeded-jobqueue.echo";
    try std.testing.expectEqual(exit.ok, try run(gpa, io, &.{path}, &legacy.writer, &err.writer));
    try std.testing.expectEqual(exit.ok, try run(gpa, io, &.{ path, "--stream" }, &streamed.writer, &err.writer));
    try std.testing.expectEqualStrings(legacy.written(), streamed.written());
    streamed.clearRetainingCapacity();
    try std.testing.expectEqual(exit.mismatch, try run(gpa, io, &.{ path, "--reverse-tie-at", "6", "--stream" }, &streamed.writer, &err.writer));
    try std.testing.expect(std.mem.indexOf(u8, streamed.written(), "first_mismatch_tick: 6\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, streamed.written(), "expected_checkpoint: ") != null);
    try std.testing.expectEqual(exit.usage, try run(gpa, io, &.{ path, "--stream", "--transcript", "-" }, &streamed.writer, &err.writer));
}
