//! Command-line interface for recording, inspecting, replaying, and comparing
//! Echo traces.

const std = @import("std");
const Io = std.Io;
const format = @import("format.zig");

pub const exit = @import("cli/exit.zig");
pub const args = @import("cli/args.zig");
pub const fs = @import("cli/fs.zig");
pub const output = @import("cli/output.zig");
pub const record = @import("cli/record.zig");
pub const inspect = @import("cli/inspect.zig");
pub const replay = @import("cli/replay.zig");
pub const compare = @import("cli/compare.zig");
pub const view = @import("cli/view.zig");
pub const terminal = @import("cli/terminal.zig");
pub const bench = @import("cli/bench.zig");

pub const usage =
    \\Echo, a trace recorder, inspector, and deterministic replay tool.
    \\
    \\Usage: echo <command> [options]
    \\
    \\Commands:
    \\  record    Record a seeded job queue run as a trace file
    \\  inspect   Classify a trace file and print its summary or chunk index
    \\  replay    Replay a trace on the virtual clock and verify checkpoints
    \\  compare   Compare two traces or canonical transcripts for divergence
    \\  view      List a trace by tick in the terminal, marking divergence
    \\  bench     Measure record, replay, and compare throughput (report only)
    \\  version   Print the Echo version and the trace format version
    \\  help      Print this help or help for a command
    \\
    \\Exit codes:
    \\  0  Success or runs match
    \\  1  Divergence or mismatch detected
    \\  2  Usage or argument error
    \\  3  Incomplete trace
    \\  4  Corrupt trace, schema mismatch, or invalid transcript
    \\  5  I/O error or out of memory
    \\
    \\Run 'echo help <command>' or 'echo <command> --help' for command options.
    \\
;

pub fn printCommandHelp(cmd: []const u8, out: anytype, err: anytype) !u8 {
    if (std.mem.eql(u8, cmd, "record")) {
        try out.writeAll(record.usage);
        return exit.ok;
    } else if (std.mem.eql(u8, cmd, "inspect")) {
        try out.writeAll(inspect.usage);
        return exit.ok;
    } else if (std.mem.eql(u8, cmd, "replay")) {
        try out.writeAll(replay.usage);
        return exit.ok;
    } else if (std.mem.eql(u8, cmd, "compare")) {
        try out.writeAll(compare.usage);
        return exit.ok;
    } else if (std.mem.eql(u8, cmd, "view")) {
        try out.writeAll(view.usage);
        return exit.ok;
    } else if (std.mem.eql(u8, cmd, "bench")) {
        try out.writeAll(bench.usage);
        return exit.ok;
    }
    try err.print("echo: unknown command '{s}'\n\n{s}", .{ cmd, usage });
    return exit.usage;
}

pub fn run(
    gpa: std.mem.Allocator,
    io: Io,
    argv: []const []const u8,
    version_str: []const u8,
    out: anytype,
    err: anytype,
) !u8 {
    return runInner(gpa, io, argv, version_str, out, err, false);
}

/// Like run, but the view command may open its interactive viewer when
/// stdin and stdout are terminals. Only main calls this, so tests that
/// pass buffer writers never wait for keys.
pub fn runTerminal(
    gpa: std.mem.Allocator,
    io: Io,
    argv: []const []const u8,
    version_str: []const u8,
    out: anytype,
    err: anytype,
) !u8 {
    return runInner(gpa, io, argv, version_str, out, err, true);
}

fn runInner(
    gpa: std.mem.Allocator,
    io: Io,
    argv: []const []const u8,
    version_str: []const u8,
    out: anytype,
    err: anytype,
    allow_interactive: bool,
) !u8 {
    return dispatch(gpa, io, argv, version_str, out, err, allow_interactive) catch |e| {
        if (e == error.OutOfMemory) {
            // Report OOM without allocating. Exit 5 covers I/O and resource errors.
            err.writeAll("echo: out of memory\n") catch {};
            return exit.io_error;
        }
        return e;
    };
}

fn dispatch(
    gpa: std.mem.Allocator,
    io: Io,
    argv: []const []const u8,
    version_str: []const u8,
    out: anytype,
    err: anytype,
    allow_interactive: bool,
) !u8 {
    const cmd: []const u8 = if (argv.len > 1) argv[1] else "help";
    const rest: []const []const u8 = if (argv.len > 2) argv[2..] else &.{};

    if (std.mem.eql(u8, cmd, "version") or std.mem.eql(u8, cmd, "--version") or std.mem.eql(u8, cmd, "-V")) {
        if (rest.len > 0) {
            try err.print("echo version: unexpected argument '{s}'\n", .{rest[0]});
            return exit.usage;
        }
        try out.print("echo {s} (trace format {d}.{d})\n", .{
            version_str,
            format.layout.format_major,
            format.layout.format_minor,
        });
        return exit.ok;
    }
    if (std.mem.eql(u8, cmd, "help") or std.mem.eql(u8, cmd, "--help") or std.mem.eql(u8, cmd, "-h")) {
        if (rest.len > 1) {
            try err.print("echo help: unexpected argument '{s}'\n", .{rest[1]});
            return exit.usage;
        }
        if (rest.len == 1) return printCommandHelp(rest[0], out, err);
        try out.writeAll(usage);
        return exit.ok;
    }
    if (std.mem.eql(u8, cmd, "record")) {
        return record.run(gpa, io, rest, out, err);
    }
    if (std.mem.eql(u8, cmd, "inspect")) {
        return inspect.run(gpa, io, rest, out, err);
    }
    if (std.mem.eql(u8, cmd, "replay")) {
        return replay.run(gpa, io, rest, out, err);
    }
    if (std.mem.eql(u8, cmd, "compare")) {
        return compare.run(gpa, io, rest, out, err);
    }
    if (std.mem.eql(u8, cmd, "view")) {
        return view.runWithTerminal(gpa, io, rest, out, err, allow_interactive);
    }
    if (std.mem.eql(u8, cmd, "bench")) {
        return bench.run(gpa, io, rest, out, err);
    }

    try err.print("echo: unknown command '{s}'\n\n{s}", .{ cmd, usage });
    return exit.usage;
}

test "dispatcher handles version, help, subcommand help, and unknown command" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var out_buf: std.Io.Writer.Allocating = .init(gpa);
    defer out_buf.deinit();
    var err_buf: std.Io.Writer.Allocating = .init(gpa);
    defer err_buf.deinit();

    const c_ver = try run(gpa, io, &.{ "echo", "version" }, "1.0.0", &out_buf.writer, &err_buf.writer);
    try std.testing.expectEqual(exit.ok, c_ver);
    try std.testing.expectEqualStrings("echo 1.0.0 (trace format 1.0)\n", out_buf.written());

    out_buf.clearRetainingCapacity();
    const c_help_view = try run(gpa, io, &.{ "echo", "help", "view" }, "1.0.0", &out_buf.writer, &err_buf.writer);
    try std.testing.expectEqual(exit.ok, c_help_view);
    try std.testing.expect(std.mem.indexOf(u8, out_buf.written(), "Usage: echo view") != null);

    out_buf.clearRetainingCapacity();
    const c_help_bench = try run(gpa, io, &.{ "echo", "help", "bench" }, "1.0.0", &out_buf.writer, &err_buf.writer);
    try std.testing.expectEqual(exit.ok, c_help_bench);
    try std.testing.expect(std.mem.indexOf(u8, out_buf.written(), "Usage: echo bench") != null);
    try std.testing.expect(std.mem.indexOf(u8, usage, "bench     Measure record, replay, and compare throughput") != null);

    out_buf.clearRetainingCapacity();
    const c_help = try run(gpa, io, &.{ "echo", "help", "record" }, "1.0.0", &out_buf.writer, &err_buf.writer);
    try std.testing.expectEqual(exit.ok, c_help);
    try std.testing.expect(std.mem.indexOf(u8, out_buf.written(), "Usage: echo record") != null);

    err_buf.clearRetainingCapacity();
    const c_help_extra = try run(gpa, io, &.{ "echo", "help", "record", "extra" }, "1.0.0", &out_buf.writer, &err_buf.writer);
    try std.testing.expectEqual(exit.usage, c_help_extra);
    try std.testing.expect(std.mem.indexOf(u8, err_buf.written(), "echo help: unexpected argument 'extra'") != null);

    err_buf.clearRetainingCapacity();
    const c_extra = try run(gpa, io, &.{ "echo", "version", "extra" }, "1.0.0", &out_buf.writer, &err_buf.writer);
    try std.testing.expectEqual(exit.usage, c_extra);
    try std.testing.expect(std.mem.indexOf(u8, err_buf.written(), "unexpected argument 'extra'") != null);

    err_buf.clearRetainingCapacity();
    const c_bad = try run(gpa, io, &.{ "echo", "bogus" }, "1.0.0", &out_buf.writer, &err_buf.writer);
    try std.testing.expectEqual(exit.usage, c_bad);
    try std.testing.expect(std.mem.indexOf(u8, err_buf.written(), "unknown command 'bogus'") != null);
}

test {
    std.testing.refAllDecls(@This());
}

test "record reports out of memory with exit code 5 instead of crashing" {
    const io = std.testing.io;
    var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{ .fail_index = 0 });
    var out_buf: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer out_buf.deinit();
    var err_buf: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer err_buf.deinit();

    const code = try run(failing.allocator(), io, &.{ "echo", "record", "--out", ".zig-cache/oom-record.echo", "--jobs", "4294967295" }, "1.0.0", &out_buf.writer, &err_buf.writer);
    try std.testing.expectEqual(exit.io_error, code);
    try std.testing.expectEqualStrings("echo: out of memory\n", err_buf.written());
    try std.testing.expectEqual(@as(usize, 0), out_buf.written().len);
}

test "inspect, replay, compare, and view report out of memory with exit code 5" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const path = try std.fmt.allocPrint(gpa, ".zig-cache/tmp/{s}/oom.echo", .{tmp.sub_path});
    defer gpa.free(path);
    const tpath = try std.fmt.allocPrint(gpa, ".zig-cache/tmp/{s}/oom.transcript", .{tmp.sub_path});
    defer gpa.free(tpath);

    var out_buf: std.Io.Writer.Allocating = .init(gpa);
    defer out_buf.deinit();
    var err_buf: std.Io.Writer.Allocating = .init(gpa);
    defer err_buf.deinit();
    const c_rec = try run(gpa, io, &.{ "echo", "record", "--out", path, "--transcript", tpath }, "1.0.0", &out_buf.writer, &err_buf.writer);
    try std.testing.expectEqual(exit.ok, c_rec);

    const cases = [_][]const []const u8{
        &.{ "echo", "inspect", path, "--index" },
        &.{ "echo", "replay", path },
        &.{ "echo", "compare", path, path },
        &.{ "echo", "compare", "--transcript", tpath, tpath },
        &.{ "echo", "view", path },
        &.{ "echo", "view", path, "--compare", path },
    };
    for (cases) |argv| {
        // Fail the first allocation, then every later one in turn, so the
        // failure lands in reading, decoding, or replaying.
        var fail_index: usize = 0;
        while (fail_index < 400) : (fail_index += 1) {
            var failing = std.testing.FailingAllocator.init(gpa, .{ .fail_index = fail_index });
            out_buf.clearRetainingCapacity();
            err_buf.clearRetainingCapacity();
            const code = try run(failing.allocator(), io, argv, "1.0.0", &out_buf.writer, &err_buf.writer);
            if (!failing.has_induced_failure) {
                try std.testing.expectEqual(exit.ok, code);
                break;
            }
            if (code != exit.io_error or !std.mem.eql(u8, err_buf.written(), "echo: out of memory\n")) {
                std.debug.print("{s}: fail_index {d}, exit {d}, stderr {s}\n", .{ argv[1], fail_index, code, err_buf.written() });
                return error.OutOfMemoryNotReported;
            }
        }
    }
}
