//! The 'echo view' subcommand: lists a trace by tick in the terminal.
//! With a terminal on stdin and stdout it opens an interactive viewer
//! with navigation keys. Otherwise, and with --static, it prints a
//! static listing that scripts can read. A second trace given with
//! --compare marks the first tick where the two diverge.

const std = @import("std");
const Io = std.Io;
const format = @import("../format.zig");
const viewer = @import("../viewer.zig");
const args_mod = @import("args.zig");
const exit = @import("exit.zig");
const fs = @import("fs.zig");
const relic = @import("relic.zig");
const relic_schema = @import("../relic/schema.zig");
const relic_verify = @import("../relic/verify.zig");
const terminal = @import("terminal.zig");

pub const usage =
    \\Usage: echo view <trace.echo> [--compare <other.echo>] [--static]
    \\
    \\Lists a trace by tick, with checkpoints shown in place. In a
    \\terminal the viewer is interactive: j/k or the arrow keys move,
    \\Space and b or PgDn and PgUp page, g and G jump to the ends,
    \\n and N step by tick, m jumps to the first mismatching tick,
    \\Enter shows event detail, ? shows help, and q quits.
    \\
    \\Without a terminal on stdin and stdout, or with --static, the
    \\whole listing is printed at once. An incomplete or corrupt trace
    \\lists its verified prefix and exits with code 3 or 4.
    \\
    \\Options:
    \\  --compare <other.echo>  Mark the first tick where the traces diverge
    \\  --static                Print the listing instead of opening the viewer
    \\  -h, --help              Print this help
    \\
;

pub const Options = struct {
    path: []const u8,
    compare_path: ?[]const u8 = null,
    static_listing: bool = false,
};

pub const ParseOutcome = union(enum) {
    help,
    ok: Options,
    err: []const u8,
};

pub fn parseOptions(argv: []const []const u8) ParseOutcome {
    var path: ?[]const u8 = null;
    var compare_path: ?[]const u8 = null;
    var static_listing = false;

    var c = args_mod.Cursor.init(argv);
    while (c.next()) |arg| {
        if (args_mod.isHelpFlag(arg)) {
            return .help;
        } else if (std.mem.eql(u8, arg, "--compare")) {
            compare_path = c.nextValue() catch return .{ .err = "missing value for --compare" };
        } else if (std.mem.eql(u8, arg, "--static")) {
            static_listing = true;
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
        .compare_path = compare_path,
        .static_listing = static_listing,
    } };
}

/// Reads and decodes one trace file. On a read failure it prints the
/// error and returns the exit code instead of a trace.
const Loaded = union(enum) {
    ok: struct { data: []u8, trace: format.Trace },
    failed: u8,
};

fn load(gpa: std.mem.Allocator, io: Io, path: []const u8, err: anytype) !Loaded {
    const data = fs.readAll(gpa, io, path) catch |e| {
        if (e == error.OutOfMemory) return e;
        try err.print("echo view: cannot read '{s}': {s}\n", .{ path, @errorName(e) });
        return .{ .failed = exit.io_error };
    };
    errdefer gpa.free(data);
    return .{ .ok = .{ .data = data, .trace = try format.read(gpa, data) } };
}

fn reportBadTrace(err: anytype, label: []const u8, path: []const u8, trace: *const format.Trace) !u8 {
    try err.print("echo view: {s} '{s}' is {s} ({s}", .{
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

/// Runs the command with a static listing. This is the entry tests and
/// pipes use; it never waits for keys.
pub fn run(gpa: std.mem.Allocator, io: Io, argv: []const []const u8, out: anytype, err: anytype) !u8 {
    return runWithTerminal(gpa, io, argv, out, err, false);
}

/// Runs the command, opening the interactive viewer when the caller
/// allows it, --static is absent, and stdin and stdout are terminals.
/// Otherwise the static listing is printed, so pipes and scripts never
/// hang waiting for keys.
pub fn runWithTerminal(
    gpa: std.mem.Allocator,
    io: Io,
    argv: []const []const u8,
    out: anytype,
    err: anytype,
    allow_interactive: bool,
) !u8 {
    const opts = switch (parseOptions(argv)) {
        .help => {
            try out.writeAll(usage);
            return exit.ok;
        },
        .err => |msg| {
            try err.print("echo view: {s}\n\n{s}", .{ msg, usage });
            return exit.usage;
        },
        .ok => |o| o,
    };

    var loaded = switch (try load(gpa, io, opts.path, err)) {
        .failed => |code| return code,
        .ok => |ok| ok,
    };
    defer gpa.free(loaded.data);
    defer loaded.trace.deinit(gpa);

    var other: ?Loaded = null;
    defer if (other) |*o| {
        gpa.free(o.ok.data);
        o.ok.trace.deinit(gpa);
    };

    const prepared = try prepare(gpa, io, opts, &loaded.trace, &other, err);
    const model = switch (prepared) {
        .failed => |code| return code,
        .ok => |m| m,
    };
    const result_code = if (opts.compare_path != null)
        (if (model.mismatch_tick != null) exit.mismatch else exit.ok)
    else
        exit.fromStatus(loaded.trace.status);

    const render_options = viewer.render.Options{
        .title = opts.path,
        .compare_title = opts.compare_path,
    };
    if (decideInteractive(allow_interactive, opts.static_listing, terminal.isInteractive(io))) {
        runViewer(gpa, io, model, render_options, out) catch |e| {
            if (e == error.OutOfMemory) return e;
            if (e == error.NotTerminal) {
                try err.writeAll("echo view: cannot set raw terminal mode, printing static listing\n");
                try viewer.render.writeStatic(out, model, render_options);
                return result_code;
            }
            try err.print("echo view: terminal error: {s}\n", .{@errorName(e)});
            return exit.io_error;
        };
        return result_code;
    }

    try viewer.render.writeStatic(out, model, render_options);
    return result_code;
}

/// The interactive viewer opens only when the caller allows it, the
/// user did not ask for the static listing, and both standard streams
/// are terminals.
pub fn decideInteractive(allow_interactive: bool, static_listing: bool, streams_are_terminals: bool) bool {
    return allow_interactive and !static_listing and streams_are_terminals;
}

const Prepared = union(enum) {
    ok: viewer.Model,
    failed: u8,
};

/// Builds the model, loading and checking the comparison trace when one
/// was asked for. Comparison follows `echo compare`: both traces must
/// be complete with matching schema.
fn prepare(
    gpa: std.mem.Allocator,
    io: Io,
    opts: Options,
    trace: *format.Trace,
    other: *?Loaded,
    err: anytype,
) !Prepared {
    const compare_path = opts.compare_path orelse return .{ .ok = viewer.Model.init(trace) };

    other.* = try load(gpa, io, compare_path, err);
    const other_trace = switch (other.*.?) {
        .failed => |code| return .{ .failed = code },
        .ok => |*ok| &ok.trace,
    };

    if (trace.status != .complete) {
        return .{ .failed = try reportBadTrace(err, "trace", opts.path, trace) };
    }
    if (other_trace.status != .complete) {
        return .{ .failed = try reportBadTrace(err, "compare trace", compare_path, other_trace) };
    }

    const expected_h = trace.header.?;
    const actual_h = other_trace.header.?;
    if (expected_h.schema_id != actual_h.schema_id or
        expected_h.schema_version != actual_h.schema_version)
    {
        try err.print("echo view: schema mismatch (expected {d}.{d}, actual {d}.{d})\n", .{
            expected_h.schema_id,
            expected_h.schema_version,
            actual_h.schema_id,
            actual_h.schema_version,
        });
        return .{ .failed = exit.corrupt };
    }
    if (expected_h.schema_id == relic_schema.schema_id) {
        _ = relic_verify.validate(trace) catch |e| return .{ .failed = try relic.report("view", e, err) };
        _ = relic_verify.validate(other_trace) catch |e| return .{ .failed = try relic.report("view", e, err) };
    }

    return .{ .ok = try viewer.Model.initCompare(gpa, trace, other_trace) };
}

/// Starting state for the viewer. A comparison opens on the first
/// mismatching tick, so the divergence is on screen at once.
pub fn initialState(model: viewer.Model) viewer.State {
    var state = viewer.State{};
    if (model.mismatch_tick != null) state.handleKey(model, .mismatch);
    return state;
}

/// The interactive loop: raw mode, alternate screen, one frame per key
/// batch. The terminal mode and screen are restored on every exit,
/// including errors. End of input quits, like q.
fn runViewer(
    gpa: std.mem.Allocator,
    io: Io,
    model: viewer.Model,
    render_options: viewer.render.Options,
    out: anytype,
) !void {
    var raw = try terminal.RawMode.enter(io);
    defer raw.restore(io);
    try out.writeAll("\x1b[?1049h\x1b[?25l");
    defer {
        out.writeAll("\x1b[?25h\x1b[?1049l") catch {};
        out.flush() catch {};
    }

    var state = initialState(model);
    var decoder = viewer.keys.Decoder{};
    var frame_arena = std.heap.ArenaAllocator.init(gpa);
    defer frame_arena.deinit();

    while (!state.quit) {
        const term_size = terminal.size(io);
        var frame_options = render_options;
        frame_options.width = term_size.cols;
        frame_options.height = term_size.rows;
        frame_options.ansi = true;
        frame_options.crlf = true;

        var frame: std.Io.Writer.Allocating = .init(frame_arena.allocator());
        try viewer.render.writeFrame(frame_arena.allocator(), &frame.writer, model, &state, frame_options);
        try out.writeAll("\x1b[H");
        var lines = std.mem.splitSequence(u8, frame.written(), "\r\n");
        var first = true;
        while (lines.next()) |line| {
            if (!first) try out.writeAll("\r\n");
            first = false;
            try out.writeAll(line);
            try out.writeAll("\x1b[K");
        }
        try out.flush();
        _ = frame_arena.reset(.retain_capacity);

        var buf: [64]u8 = undefined;
        const n = Io.File.stdin().readStreaming(io, &.{&buf}) catch |e| switch (e) {
            error.EndOfStream => break,
            else => return e,
        };
        if (n == 0) continue;
        decoder.feed(buf[0..n]);
        // A read holding only the escape byte is the escape key, not
        // the start of a sequence split across reads.
        if (n == 1 and buf[0] == 0x1b) decoder.flushEscape();
        while (decoder.next()) |key| {
            state.handleKey(model, key);
            if (state.quit) break;
        }
    }
}

test "parseOptions handles path, compare, static, help, and errors" {
    const o = parseOptions(&.{ "trace.echo", "--compare", "other.echo", "--static" });
    try std.testing.expectEqualStrings("trace.echo", o.ok.path);
    try std.testing.expectEqualStrings("other.echo", o.ok.compare_path.?);
    try std.testing.expect(o.ok.static_listing);

    const plain = parseOptions(&.{"trace.echo"});
    try std.testing.expect(plain.ok.compare_path == null);
    try std.testing.expect(!plain.ok.static_listing);

    try std.testing.expect(parseOptions(&.{"--help"}) == .help);
    try std.testing.expect(parseOptions(&.{}) == .err);
    try std.testing.expect(parseOptions(&.{ "a.echo", "b.echo" }) == .err);
    try std.testing.expect(parseOptions(&.{ "a.echo", "--compare" }) == .err);
    try std.testing.expect(parseOptions(&.{ "a.echo", "--unknown" }) == .err);
}

/// Writes a small trace file in a temp dir and returns its path.
fn writeTrace(
    gpa: std.mem.Allocator,
    io: Io,
    tmp: *std.testing.TmpDir,
    name: []const u8,
    data: []const u8,
) ![]u8 {
    const path = try std.fmt.allocPrint(gpa, ".zig-cache/tmp/{s}/{s}", .{ tmp.sub_path, name });
    try fs.writeAll(io, path, data);
    return path;
}

fn smallTrace(gpa: std.mem.Allocator, digest: []const u8) ![]u8 {
    var w = try format.Writer.init(gpa, .{ .header = .{ .producer_id = 1, .schema_id = 1, .seed = 6 } });
    defer w.deinit();
    try w.append(.{ .class = .input, .tick = 0, .ordinal = 0, .payload = &.{0x01} });
    try w.append(.{ .class = .checkpoint, .tick = 0, .ordinal = 1, .payload = digest });
    return w.finish();
}

test "run lists a complete trace and exits 0" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const data = try smallTrace(gpa, &.{ 0xaa, 0xbb });
    defer gpa.free(data);
    const path = try writeTrace(gpa, io, &tmp, "ok.echo", data);
    defer gpa.free(path);

    var out_buf: std.Io.Writer.Allocating = .init(gpa);
    defer out_buf.deinit();
    var err_buf: std.Io.Writer.Allocating = .init(gpa);
    defer err_buf.deinit();

    const code = try run(gpa, io, &.{path}, &out_buf.writer, &err_buf.writer);
    try std.testing.expectEqual(exit.ok, code);
    try std.testing.expect(std.mem.indexOf(u8, out_buf.written(), "status: complete\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, out_buf.written(), "tick 0\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, out_buf.written(), "checkpoint aabb\n") != null);
}

test "run lists the verified prefix of incomplete and corrupt traces" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const data = try smallTrace(gpa, &.{ 0xaa, 0xbb });
    defer gpa.free(data);
    const inc_path = try writeTrace(gpa, io, &tmp, "inc.echo", data[0 .. data.len - 2]);
    defer gpa.free(inc_path);
    const bad_path = try writeTrace(gpa, io, &tmp, "bad.echo", "NOT_ECHO_HEADER_BYTES_AT_ALL_0123456789");
    defer gpa.free(bad_path);

    var out_buf: std.Io.Writer.Allocating = .init(gpa);
    defer out_buf.deinit();
    var err_buf: std.Io.Writer.Allocating = .init(gpa);
    defer err_buf.deinit();

    const c_inc = try run(gpa, io, &.{inc_path}, &out_buf.writer, &err_buf.writer);
    try std.testing.expectEqual(exit.incomplete, c_inc);
    try std.testing.expect(std.mem.indexOf(u8, out_buf.written(), "status: incomplete\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, out_buf.written(), "tick 0\n") != null);

    out_buf.clearRetainingCapacity();
    const c_bad = try run(gpa, io, &.{bad_path}, &out_buf.writer, &err_buf.writer);
    try std.testing.expectEqual(exit.corrupt, c_bad);
    try std.testing.expect(std.mem.indexOf(u8, out_buf.written(), "status: corrupt\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, out_buf.written(), "no verified events\n") != null);

    err_buf.clearRetainingCapacity();
    const c_missing = try run(gpa, io, &.{"no-such-trace.echo"}, &out_buf.writer, &err_buf.writer);
    try std.testing.expectEqual(exit.io_error, c_missing);
    try std.testing.expect(std.mem.indexOf(u8, err_buf.written(), "cannot read") != null);
}

test "run with compare marks divergence and exits 1, match exits 0" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const clean = try smallTrace(gpa, &.{ 0xaa, 0xbb });
    defer gpa.free(clean);
    const diverged = try smallTrace(gpa, &.{ 0xcc, 0xdd });
    defer gpa.free(diverged);
    const clean_path = try writeTrace(gpa, io, &tmp, "clean.echo", clean);
    defer gpa.free(clean_path);
    const div_path = try writeTrace(gpa, io, &tmp, "div.echo", diverged);
    defer gpa.free(div_path);

    var out_buf: std.Io.Writer.Allocating = .init(gpa);
    defer out_buf.deinit();
    var err_buf: std.Io.Writer.Allocating = .init(gpa);
    defer err_buf.deinit();

    const c_div = try run(gpa, io, &.{ clean_path, "--compare", div_path }, &out_buf.writer, &err_buf.writer);
    try std.testing.expectEqual(exit.mismatch, c_div);
    try std.testing.expect(std.mem.indexOf(u8, out_buf.written(), "first_mismatch_tick: 0\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, out_buf.written(), "tick 0 <-- first mismatch\n") != null);

    out_buf.clearRetainingCapacity();
    const c_same = try run(gpa, io, &.{ clean_path, "--compare", clean_path }, &out_buf.writer, &err_buf.writer);
    try std.testing.expectEqual(exit.ok, c_same);
    try std.testing.expect(std.mem.indexOf(u8, out_buf.written(), "result: match\n") != null);
}

test "run with compare rejects bad traces and schema mismatch" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const clean = try smallTrace(gpa, &.{ 0xaa, 0xbb });
    defer gpa.free(clean);
    const clean_path = try writeTrace(gpa, io, &tmp, "clean.echo", clean);
    defer gpa.free(clean_path);
    const inc_path = try writeTrace(gpa, io, &tmp, "inc.echo", clean[0 .. clean.len - 2]);
    defer gpa.free(inc_path);

    var other_w = try format.Writer.init(gpa, .{ .header = .{ .schema_id = 2, .schema_version = 1 } });
    defer other_w.deinit();
    const other = try other_w.finish();
    defer gpa.free(other);
    const other_path = try writeTrace(gpa, io, &tmp, "other.echo", other);
    defer gpa.free(other_path);

    var out_buf: std.Io.Writer.Allocating = .init(gpa);
    defer out_buf.deinit();
    var err_buf: std.Io.Writer.Allocating = .init(gpa);
    defer err_buf.deinit();

    const c_inc = try run(gpa, io, &.{ clean_path, "--compare", inc_path }, &out_buf.writer, &err_buf.writer);
    try std.testing.expectEqual(exit.incomplete, c_inc);
    try std.testing.expect(std.mem.indexOf(u8, err_buf.written(), "compare trace") != null);
    try std.testing.expect(std.mem.indexOf(u8, err_buf.written(), "is incomplete") != null);

    err_buf.clearRetainingCapacity();
    const c_schema = try run(gpa, io, &.{ clean_path, "--compare", other_path }, &out_buf.writer, &err_buf.writer);
    try std.testing.expectEqual(exit.corrupt, c_schema);
    try std.testing.expect(std.mem.indexOf(u8, err_buf.written(), "schema mismatch") != null);
}

test "decideInteractive needs permission, no --static, and terminals" {
    try std.testing.expect(decideInteractive(true, false, true));
    try std.testing.expect(!decideInteractive(false, false, true));
    try std.testing.expect(!decideInteractive(true, true, true));
    try std.testing.expect(!decideInteractive(true, false, false));
    try std.testing.expect(!decideInteractive(false, true, false));
}

test "initialState opens a comparison on the mismatching tick" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const clean = try smallTrace(gpa, &.{ 0xaa, 0xbb });
    defer gpa.free(clean);
    var clean_trace = try format.read(gpa, clean);
    defer clean_trace.deinit(gpa);
    const diverged = try smallTrace(gpa, &.{ 0xcc, 0xdd });
    defer gpa.free(diverged);
    var div_trace = try format.read(gpa, diverged);
    defer div_trace.deinit(gpa);

    const plain = initialState(viewer.Model.init(&clean_trace));
    try std.testing.expectEqual(@as(usize, 0), plain.cursor);

    const model = try viewer.Model.initCompare(gpa, &clean_trace, &div_trace);
    const state = initialState(model);
    // Tick 0 holds the input and the differing checkpoint; the cursor
    // lands on the first event of that tick.
    try std.testing.expectEqual(@as(usize, 0), state.cursor);
    try std.testing.expectEqual(@as(?u64, 0), model.tickAt(state.cursor));
    _ = io;
}

test "run compares a format 1.0 trace with a format 2.0 trace" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const v1 = try smallTrace(gpa, &.{ 0xaa, 0xbb });
    defer gpa.free(v1);
    const v2 = try format.container.encodeV2(gpa, v1);
    defer gpa.free(v2);
    const v1_path = try writeTrace(gpa, io, &tmp, "v1.echo", v1);
    defer gpa.free(v1_path);
    const v2_path = try writeTrace(gpa, io, &tmp, "v2.echo", v2);
    defer gpa.free(v2_path);

    var out_buf: std.Io.Writer.Allocating = .init(gpa);
    defer out_buf.deinit();
    var err_buf: std.Io.Writer.Allocating = .init(gpa);
    defer err_buf.deinit();

    const code = try run(gpa, io, &.{ v2_path, "--compare", v1_path }, &out_buf.writer, &err_buf.writer);
    try std.testing.expectEqual(exit.ok, code);
    try std.testing.expect(std.mem.indexOf(u8, out_buf.written(), "format: 2.0") != null);
    try std.testing.expect(std.mem.indexOf(u8, out_buf.written(), "result: match\n") != null);
}

test "run lists an empty complete trace and optional extension events" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var empty_w = try format.Writer.init(gpa, .{});
    defer empty_w.deinit();
    const empty = try empty_w.finish();
    defer gpa.free(empty);
    const empty_path = try writeTrace(gpa, io, &tmp, "empty.echo", empty);
    defer gpa.free(empty_path);

    var opt_w = try format.Writer.init(gpa, .{});
    defer opt_w.deinit();
    try opt_w.append(.{ .class = .checkpoint, .tick = 0, .ordinal = 0, .payload = &.{0x01} });
    try opt_w.append(.{
        .class = @fromBackingInt(@intCast(0x42)),
        .flags = format.event.flag_optional,
        .tick = 0,
        .ordinal = 1,
        .payload = &.{0xff},
    });
    const with_optional = try opt_w.finish();
    defer gpa.free(with_optional);
    const opt_path = try writeTrace(gpa, io, &tmp, "optional.echo", with_optional);
    defer gpa.free(opt_path);

    var out_buf: std.Io.Writer.Allocating = .init(gpa);
    defer out_buf.deinit();
    var err_buf: std.Io.Writer.Allocating = .init(gpa);
    defer err_buf.deinit();

    const c_empty = try run(gpa, io, &.{empty_path}, &out_buf.writer, &err_buf.writer);
    try std.testing.expectEqual(exit.ok, c_empty);
    try std.testing.expect(std.mem.indexOf(u8, out_buf.written(), "no verified events\n") != null);

    out_buf.clearRetainingCapacity();
    const c_opt = try run(gpa, io, &.{opt_path}, &out_buf.writer, &err_buf.writer);
    try std.testing.expectEqual(exit.ok, c_opt);
    try std.testing.expect(std.mem.indexOf(u8, out_buf.written(), "extension(0x42) optional ff\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, out_buf.written(), "skipped_optional: 1") != null);
}
