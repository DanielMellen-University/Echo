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

pub fn run(gpa: std.mem.Allocator, io: Io, argv: []const []const u8, out: anytype, err: anytype) !u8 {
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

    if (opts.compare_path) |compare_path| {
        return runCompare(gpa, io, opts, compare_path, &loaded.trace, out, err);
    }

    const model = viewer.Model.init(&loaded.trace);
    try viewer.render.writeStatic(out, model, .{ .title = opts.path });
    return exit.fromStatus(loaded.trace.status);
}

/// Comparison mode follows `echo compare`: both traces must be complete
/// with matching schema, and a divergence exits with code 1.
fn runCompare(
    gpa: std.mem.Allocator,
    io: Io,
    opts: Options,
    compare_path: []const u8,
    trace: *format.Trace,
    out: anytype,
    err: anytype,
) !u8 {
    var other = switch (try load(gpa, io, compare_path, err)) {
        .failed => |code| return code,
        .ok => |ok| ok,
    };
    defer gpa.free(other.data);
    defer other.trace.deinit(gpa);

    if (trace.status != .complete) return reportBadTrace(err, "trace", opts.path, trace);
    if (other.trace.status != .complete) {
        return reportBadTrace(err, "compare trace", compare_path, &other.trace);
    }

    const expected_h = trace.header.?;
    const actual_h = other.trace.header.?;
    if (expected_h.schema_id != actual_h.schema_id or
        expected_h.schema_version != actual_h.schema_version)
    {
        try err.print("echo view: schema mismatch (expected {d}.{d}, actual {d}.{d})\n", .{
            expected_h.schema_id,
            expected_h.schema_version,
            actual_h.schema_id,
            actual_h.schema_version,
        });
        return exit.corrupt;
    }
    if (expected_h.schema_id == relic_schema.schema_id) {
        _ = relic_verify.validate(trace) catch |e| return relic.report("view", e, err);
        _ = relic_verify.validate(&other.trace) catch |e| return relic.report("view", e, err);
    }

    const model = try viewer.Model.initCompare(gpa, trace, &other.trace);
    try viewer.render.writeStatic(out, model, .{
        .title = opts.path,
        .compare_title = compare_path,
    });
    return if (model.mismatch_tick != null) exit.mismatch else exit.ok;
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
