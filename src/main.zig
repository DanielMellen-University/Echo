const std = @import("std");
const Io = std.Io;
const echo = @import("echo");

pub fn main(init: std.process.Init) !u8 {
    const arena: std.mem.Allocator = init.arena.allocator();
    const args = try init.minimal.args.toSlice(arena);
    const io = init.io;

    var stdout_buffer: [4096]u8 = undefined;
    var stdout_file_writer: Io.File.Writer = .init(.stdout(), io, &stdout_buffer);
    const out = &stdout_file_writer.interface;

    var stderr_buffer: [4096]u8 = undefined;
    var stderr_file_writer: Io.File.Writer = .init(.stderr(), io, &stderr_buffer);
    const err = &stderr_file_writer.interface;

    const code = try echo.cli.runTerminal(arena, io, args, echo.version, out, err);
    try out.flush();
    try err.flush();
    return code;
}
