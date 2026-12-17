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
                h.major,
                h.minor,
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
    const has_terminal = trace.terminal != null;
    try writer.print("chunks: {d} (event_chunks: {d}, terminal: {s})\n", .{
        trace.chunks.items.len,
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

    const data = fs.readAll(gpa, io, opts.path) catch |e| {
        try err.print("echo inspect: cannot read '{s}': {s}\n", .{ opts.path, @errorName(e) });
        return exit.io_error;
    };
    defer gpa.free(data);

    var trace = try format.read(gpa, data);
    defer trace.deinit(gpa);

    try writeSummary(out, &trace);

    if (opts.show_index) {
        const entries = try format.rebuildIndex(gpa, data);
        defer gpa.free(entries);
        try out.print("index ({d} entries):\n", .{entries.len});
        for (entries) |e| {
            try out.print("  seq={d} offset={d} type={s} first_tick={d} events={d}\n", .{
                e.sequence,
                e.offset,
                @tagName(e.chunk_type),
                e.first_tick,
                e.event_count,
            });
        }
    }

    return exit.fromStatus(trace.status);
}
