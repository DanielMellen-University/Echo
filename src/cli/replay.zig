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
const replay_output = @import("replay_output.zig");
const relic = @import("relic.zig");
const relic_schema = @import("../relic/schema.zig");

pub const usage =
    \\Usage: echo replay <trace.echo> [options]
    \\
    \\Replays a complete trace with its producer and verifies every
    \\event, observation, and checkpoint digest against the recording.
    \\
    \\Options:
    \\  --stream                    Read and replay in bounded memory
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

    if (opts.transcript_path) |tpath| {
        if (!std.mem.eql(u8, tpath, "-") and try fs.samePath(gpa, io, opts.path, tpath)) {
            try err.print("echo replay: --transcript '{s}' names the input trace\n", .{tpath});
            return exit.usage;
        }
    }

    if (opts.stream) return stream_replay.run(gpa, io, opts.path, opts.reverse_tie_at, opts.transcript_path, opts.relic_opts, out, err);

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
        relic.replayTrace(gpa, io, &trace, opts.relic_opts) catch |e| return relic.report("replay", e, err)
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

    return replay_output.writeVerdict(gpa, io, &trace, &verdict, is_relic, opts.transcript_path, out, err);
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
    legacy.clearRetainingCapacity();
    try std.testing.expectEqual(exit.mismatch, try run(gpa, io, &.{ path, "--reverse-tie-at", "6" }, &legacy.writer, &err.writer));
    try std.testing.expectEqualStrings(legacy.written(), streamed.written());

    legacy.clearRetainingCapacity();
    streamed.clearRetainingCapacity();
    try std.testing.expectEqual(exit.ok, try run(gpa, io, &.{ path, "--transcript", "-" }, &legacy.writer, &err.writer));
    try std.testing.expectEqual(exit.ok, try run(gpa, io, &.{ path, "--stream", "--transcript", "-" }, &streamed.writer, &err.writer));
    try std.testing.expectEqualStrings(legacy.written(), streamed.written());
}

test "stream transcript file preserves canonical bytes and input alias checks" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = "fixtures/seeded-jobqueue.echo";
    const transcript = try std.fmt.allocPrint(gpa, ".zig-cache/tmp/{s}/stream.txt", .{tmp.sub_path});
    defer gpa.free(transcript);
    var stdout: std.Io.Writer.Allocating = .init(gpa);
    defer stdout.deinit();
    var stderr: std.Io.Writer.Allocating = .init(gpa);
    defer stderr.deinit();
    try std.testing.expectEqual(exit.ok, try run(gpa, io, &.{ path, "--stream", "--transcript", transcript }, &stdout.writer, &stderr.writer));
    const text = try fs.readAll(gpa, io, transcript);
    defer gpa.free(text);
    const canonical = try fs.readAll(gpa, io, "fixtures/replay/clean.transcript");
    defer gpa.free(canonical);
    try std.testing.expectEqualStrings(canonical, text);
    try std.testing.expectEqual(exit.usage, try run(gpa, io, &.{ path, "--stream", "--transcript", path }, &stdout.writer, &stderr.writer));
}

test "stream Orbit CLI preserves first mismatch output in both containers" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try std.fmt.allocPrint(gpa, ".zig-cache/tmp/{s}/stream-orbit.echo", .{tmp.sub_path});
    defer gpa.free(path);
    var orbit_run = try orbit.record(gpa, .{ .seed = 41, .ticks = 16, .bodies = 5 });
    defer orbit_run.deinit();
    const changed = for (orbit_run.records.items) |*r| {
        if (r.tick == 6 and r.class == .observation) {
            r.payload = "synthetically replaced";
            break true;
        }
    } else false;
    try std.testing.expect(changed);
    var original: std.Io.Writer.Allocating = .init(gpa);
    defer original.deinit();
    var streamed: std.Io.Writer.Allocating = .init(gpa);
    defer streamed.deinit();
    var errout: std.Io.Writer.Allocating = .init(gpa);
    defer errout.deinit();
    for ([_]u16{ 1, 2 }) |major| {
        const bytes = try orbit.encode(gpa, orbit_run, 41, major);
        defer gpa.free(bytes);
        try fs.writeAll(io, path, bytes);
        original.clearRetainingCapacity();
        streamed.clearRetainingCapacity();
        try std.testing.expectEqual(exit.mismatch, try run(gpa, io, &.{path}, &original.writer, &errout.writer));
        try std.testing.expectEqual(exit.mismatch, try run(gpa, io, &.{ path, "--stream" }, &streamed.writer, &errout.writer));
        try std.testing.expectEqualStrings(original.written(), streamed.written());
        try std.testing.expect(std.mem.indexOf(u8, streamed.written(), "first_mismatch_tick: 6\n") != null);
    }
}

test "Relic streaming rejects invocation mismatch before any external execution" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    const input = @import("../relic/input.zig");
    const recorder = @import("../relic/record.zig");
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const trace_path = try std.fmt.allocPrint(gpa, ".zig-cache/tmp/{s}/stream-relic.echo", .{tmp.sub_path});
    defer gpa.free(trace_path);
    const source_path = try std.fmt.allocPrint(gpa, ".zig-cache/tmp/{s}/local.relic", .{tmp.sub_path});
    defer gpa.free(source_path);
    const original = "only synthetic source bytes";
    const inv = input.Invocation{ .args = &.{"one"} };
    var rec = try recorder.makeInvocation(gpa, try input.fingerprint(original), inv, .{
        .exit_code = 7,
        .stdout = "synthetic",
        .stderr = "",
    });
    defer rec.deinit();
    var out: std.Io.Writer.Allocating = .init(gpa);
    defer out.deinit();
    var errout: std.Io.Writer.Allocating = .init(gpa);
    defer errout.deinit();
    for ([_]u16{ 1, 2 }) |major| {
        const raw = try recorder.encode(gpa, rec, major);
        defer gpa.free(raw);
        try fs.writeAll(io, trace_path, raw);
        try fs.writeAll(io, source_path, "different synthetic source");
        errout.clearRetainingCapacity();
        const bad_source = [_][]const u8{ trace_path, "--stream", "--relic", "would-not-run", "--program", source_path, "--", "one" };
        try std.testing.expectEqual(exit.mismatch, try run(gpa, io, &bad_source, &out.writer, &errout.writer));
        try std.testing.expect(std.mem.indexOf(u8, errout.written(), "source does not match") != null);
        try fs.writeAll(io, source_path, original);
        errout.clearRetainingCapacity();
        const bad_args = [_][]const u8{ trace_path, "--stream", "--relic", "would-not-run", "--program", source_path, "--", "changed" };
        try std.testing.expectEqual(exit.mismatch, try run(gpa, io, &bad_args, &out.writer, &errout.writer));
        try std.testing.expect(std.mem.indexOf(u8, errout.written(), "arguments or stdin do not match") != null);
    }
}
