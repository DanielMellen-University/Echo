//! Shell-free bounded subprocess capture for explicitly trusted executables.

const std = @import("std");
const Io = std.Io;

pub const timeout_seconds = 5;
const Result = std.process.RunResult;
const Completion = union(enum) {
    process: std.process.RunError!Result,
    deadline: Io.Cancelable!void,
};

pub fn free(gpa: std.mem.Allocator, result: Result) void {
    gpa.free(result.stdout);
    gpa.free(result.stderr);
}

/// Limit elapsed time even if a child closes its output pipes before exiting.
pub fn capture(
    gpa: std.mem.Allocator,
    io: Io,
    argv: []const []const u8,
    cwd: std.process.Child.Cwd,
    stream_limit: usize,
) !Result {
    if (argv.len == 0 or !std.fs.path.isAbsolute(argv[0])) return error.AbsoluteExecutableRequired;
    // Do not pass Echo's inherited environment (which may contain secrets).
    var env = std.process.Environ.Map.init(gpa);
    defer env.deinit();
    const timeout: Io.Timeout = .{ .duration = .{
        .clock = .awake,
        .raw = .fromSeconds(timeout_seconds),
    } };
    const deadline = timeout.toDeadline(io);
    const options: std.process.RunOptions = .{
        .exe = .{ .path = .cwd() },
        .argv = argv,
        .cwd = cwd,
        .environ_map = &env,
        .stdout_limit = .limited(stream_limit),
        .stderr_limit = .limited(stream_limit),
        .timeout = deadline,
    };

    var slots: [2]Completion = undefined;
    var race = Io.Select(Completion).init(io, &slots);
    defer while (race.cancel()) |pending| {
        if (pending == .process) {
            if (pending.process) |result| free(gpa, result) else |_| {}
        }
    };
    try race.concurrent(.deadline, Io.Timeout.sleep, .{ deadline, io });
    try race.concurrent(.process, std.process.run, .{ gpa, io, options });
    switch (try race.await()) {
        .process => |result| {
            const value = try result;
            if (value.stdout.len > stream_limit or value.stderr.len > stream_limit) {
                free(gpa, value);
                return error.StreamTooLong;
            }
            return value;
        },
        .deadline => |elapsed| {
            try elapsed;
            return error.Timeout;
        },
    }
}

test "process entry point rejects ambiguous executable paths before spawning" {
    const gpa = std.testing.allocator;
    try std.testing.expectError(error.AbsoluteExecutableRequired, capture(gpa, std.testing.io, &.{}, .inherit, 64));
    try std.testing.expectError(error.AbsoluteExecutableRequired, capture(gpa, std.testing.io, &.{"relic"}, .inherit, 64));
}
