const std = @import("std");
const Io = std.Io;
const echo = @import("echo");

const usage =
    \\Echo, a trace recorder, inspector, and deterministic replay tool.
    \\
    \\Usage: echo <command>
    \\
    \\Commands:
    \\  version   Print the Echo version and the trace format version
    \\  help      Print this help
    \\
    \\The record, inspect, replay, and compare commands arrive with the CLI work
    \\in BACKLOG.md.
    \\
;

pub fn main(init: std.process.Init) !u8 {
    const arena: std.mem.Allocator = init.arena.allocator();
    const args = try init.minimal.args.toSlice(arena);
    const io = init.io;

    var stdout_buffer: [1024]u8 = undefined;
    var stdout_file_writer: Io.File.Writer = .init(.stdout(), io, &stdout_buffer);
    const out = &stdout_file_writer.interface;

    var stderr_buffer: [1024]u8 = undefined;
    var stderr_file_writer: Io.File.Writer = .init(.stderr(), io, &stderr_buffer);
    const err = &stderr_file_writer.interface;

    const cmd: []const u8 = if (args.len > 1) args[1] else "help";
    var code: u8 = 0;
    if (std.mem.eql(u8, cmd, "version") or std.mem.eql(u8, cmd, "--version")) {
        try out.print("echo {s} (trace format {d}.{d})\n", .{ echo.version, echo.format_major, echo.format_minor });
    } else if (std.mem.eql(u8, cmd, "help") or std.mem.eql(u8, cmd, "--help") or std.mem.eql(u8, cmd, "-h")) {
        try out.writeAll(usage);
    } else {
        try err.print("echo: unknown command '{s}'\n\n{s}", .{ cmd, usage });
        code = 2;
    }
    try out.flush();
    try err.flush();
    return code;
}
