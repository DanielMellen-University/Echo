//! The 'echo inspect' subcommand: classifies a trace and prints its summary.

const std = @import("std");
const Io = std.Io;
const format = @import("../format.zig");
const args_mod = @import("args.zig");
const exit = @import("exit.zig");
const fs = @import("fs.zig");

pub const usage =
    \\Usage: echo inspect <trace.echo> [--index]
    \\
    \\Reads a trace file, classifies it as complete, incomplete, or corrupt,
    \\and prints its header, chunk, and event summary.
    \\
    \\Options:
    \\  --index       Also print the rebuilt chunk index over verified chunks
    \\  -h, --help    Print this help
    \\
;

pub const Options = struct {
    path: []const u8,
    show_index: bool = false,
};

pub const ParseOutcome = union(enum) {
    help,
    ok: Options,
    err: []const u8,
};

pub fn parseOptions(argv: []const []const u8) ParseOutcome {
    var path: ?[]const u8 = null;
    var show_index = false;

    var c = args_mod.Cursor.init(argv);
    while (c.next()) |arg| {
        if (args_mod.isHelpFlag(arg)) {
            return .help;
        } else if (std.mem.eql(u8, arg, "--index")) {
            show_index = true;
        } else if (std.mem.startsWith(u8, arg, "-")) {
            return .{ .err = "unknown option" };
        } else if (path == null) {
            path = arg;
        } else {
            return .{ .err = "unexpected extra positional argument" };
        }
    }

    const p = path orelse return .{ .err = "missing required trace path" };
    return .{ .ok = .{ .path = p, .show_index = show_index } };
}

pub fn writeSummary(writer: anytype, trace: *const format.Trace) !void {
    try writeSummaryCount(writer, trace, trace.chunks.items.len);
}

fn writeSummaryCount(writer: anytype, trace: *const format.Trace, chunk_count: usize) !void {
    try writer.print("status: {s}\n", .{@tagName(trace.status)});
    if (trace.reason != .none) {
        try writer.print("reason: {s}\n", .{@tagName(trace.reason)});
    }
    if (trace.first_bad_offset) |off| {
        try writer.print("first_bad_offset: {d}\n", .{off});
    }
    try writer.print("verified_end_offset: {d}\n", .{trace.verified_end_offset});
    if (trace.header) |h| {
        try writer.print(
            "header: version={d}.{d} len={d} producer={d}.{d} schema={d}.{d} tick_unit={d} seed={d}\n",
            .{
                if (trace.info.major != 0) trace.info.major else h.major,
                if (trace.info.major != 0) trace.info.minor else h.minor,
                trace.header_len,
                h.producer_id,
                h.producer_version,
                h.schema_id,
                h.schema_version,
                h.tick_unit,
                h.seed,
            },
        );
    }
    if (trace.info.major != 0 or trace.header != null) {
        try writer.print("format: {d}.{d}\n", .{ trace.info.major, trace.info.minor });
        try writer.print("compression: {s}\n", .{@tagName(trace.info.compression)});
        switch (trace.info.digest) {
            .none => try writer.writeAll("digest: none\n"),
            .missing => try writer.writeAll("digest: sha256 missing\n"),
            .verified, .mismatch => {
                try writer.print("digest: sha256 {s} ", .{@tagName(trace.info.digest)});
                if (trace.info.digest_value) |d| {
                    for (d) |b| try writer.print("{x:0>2}", .{b});
                }
                try writer.writeAll("\n");
            },
        }
        if (trace.info.major == 2 and trace.info.digest == .verified) {
            try writer.print("stored_bytes: {d}\n", .{trace.info.stored_len});
            try writer.print("uncompressed_bytes: {d}\n", .{trace.info.uncompressed_len});
        }
    }
    const has_terminal = trace.terminal != null;
    try writer.print("chunks: {d} (event_chunks: {d}, terminal: {s})\n", .{
        chunk_count,
        trace.tally.event_chunks,
        if (has_terminal) "yes" else "no",
    });
    try writer.print(
        "events: {d} (inputs: {d}, observations: {d}, checkpoints: {d}, skipped_optional: {d})\n",
        .{
            trace.tally.events,
            trace.tally.inputs,
            trace.tally.observations,
            trace.tally.checkpoints,
            trace.tally.skipped_optional,
        },
    );
    try writer.print("final_tick: {d}\n", .{trace.tally.finalTick()});
}

pub fn run(gpa: std.mem.Allocator, io: Io, argv: []const []const u8, out: anytype, err: anytype) !u8 {
    const opts = switch (parseOptions(argv)) {
        .help => {
            try out.writeAll(usage);
            return exit.ok;
        },
        .err => |msg| {
            try err.print("echo inspect: {s}\n\n{s}", .{ msg, usage });
            return exit.usage;
        },
        .ok => |o| o,
    };

    const file = fs.openTrace(io, opts.path) catch |e| return reportRead(opts.path, e, err);
    defer file.handle.close(io);
    const src = file.source();
    const plan = format.stream.Plan.prepare(src) catch |e| return reportRead(opts.path, e, err);
    const summary = format.stream.summarize(gpa, src, plan) catch |e| return reportRead(opts.path, e, err);
    try writeSummaryCount(out, &summary.trace, summary.chunk_count);

    if (opts.show_index) {
        // The heading needs a verified count. Re-read one chunk at a time
        // to emit the index, rather than storing all rows in the first pass.
        var input: format.stream.BodyReader = undefined;
        var scanner = plan.scanner(gpa, input.init(src, plan));
        defer scanner.deinit();
        try out.print("index ({d} entries):\n", .{summary.chunk_count});
        while (scanner.nextChunk() catch |e| return reportRead(opts.path, e, err)) |verified| {
            const e = verified.info;
            try out.print("  seq={d} offset={d} type={s} first_tick={d} events={d}\n", .{
                e.sequence,
                e.offset,
                @tagName(e.chunk_type),
                e.first_tick,
                e.event_count,
            });
        }
    }
    return exit.fromStatus(summary.trace.status);
}

fn reportRead(path: []const u8, e: anyerror, err: anytype) !u8 {
    if (e == error.OutOfMemory) return error.OutOfMemory;
    try err.print("echo inspect: cannot read '{s}': {s}\n", .{ path, @errorName(e) });
    return exit.io_error;
}

test "parseOptions handles path, --index, help, and errors" {
    const o = parseOptions(&.{ "trace.echo", "--index" });
    try std.testing.expectEqualStrings("trace.echo", o.ok.path);
    try std.testing.expect(o.ok.show_index);
    try std.testing.expect(parseOptions(&.{"--help"}) == .help);
    try std.testing.expect(parseOptions(&.{}) == .err);
    try std.testing.expect(parseOptions(&.{ "a.echo", "b.echo" }) == .err);
    try std.testing.expect(parseOptions(&.{ "a.echo", "--unknown" }) == .err);
}

test "run reports complete, incomplete, and corrupt traces with distinct exit codes" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var w = try format.Writer.init(gpa, .{ .header = .{ .seed = 7 } });
    defer w.deinit();
    try w.append(.{ .class = .input, .tick = 0, .ordinal = 0, .payload = "hi" });
    const full = try w.finish();
    defer gpa.free(full);

    const ok_path = try std.fmt.allocPrint(gpa, ".zig-cache/tmp/{s}/ok.echo", .{tmp.sub_path});
    defer gpa.free(ok_path);
    const inc_path = try std.fmt.allocPrint(gpa, ".zig-cache/tmp/{s}/inc.echo", .{tmp.sub_path});
    defer gpa.free(inc_path);
    const bad_path = try std.fmt.allocPrint(gpa, ".zig-cache/tmp/{s}/bad.echo", .{tmp.sub_path});
    defer gpa.free(bad_path);

    try fs.writeAll(io, ok_path, full);
    try fs.writeAll(io, inc_path, full[0 .. full.len - 2]);
    try fs.writeAll(io, bad_path, "NOT_ECHO_HEADER_BYTES_AT_ALL_0123456789");

    var out_buf: std.Io.Writer.Allocating = .init(gpa);
    defer out_buf.deinit();
    var err_buf: std.Io.Writer.Allocating = .init(gpa);
    defer err_buf.deinit();

    const c_ok = try run(gpa, io, &.{ ok_path, "--index" }, &out_buf.writer, &err_buf.writer);
    try std.testing.expectEqual(exit.ok, c_ok);
    try std.testing.expect(std.mem.indexOf(u8, out_buf.written(), "status: complete\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, out_buf.written(), "index (2 entries):\n") != null);

    out_buf.clearRetainingCapacity();
    const c_inc = try run(gpa, io, &.{inc_path}, &out_buf.writer, &err_buf.writer);
    try std.testing.expectEqual(exit.incomplete, c_inc);
    try std.testing.expect(std.mem.indexOf(u8, out_buf.written(), "status: incomplete\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, out_buf.written(), "reason: unverified_tail\n") != null);

    out_buf.clearRetainingCapacity();
    const c_bad = try run(gpa, io, &.{bad_path}, &out_buf.writer, &err_buf.writer);
    try std.testing.expectEqual(exit.corrupt, c_bad);
    try std.testing.expect(std.mem.indexOf(u8, out_buf.written(), "status: corrupt\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, out_buf.written(), "reason: bad_magic\n") != null);
}
