//! Shell-free bounded subprocess capture for explicitly trusted executables.

const std = @import("std");
const Io = std.Io;
const builtin = @import("builtin");

pub const timeout_seconds = 5;
const Result = std.process.RunResult;
const Completion = union(enum) {
    process: anyerror!Result,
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
    try validateExecutable(argv);
    // Do not pass Echo's inherited environment (which may contain secrets).
    var env = std.process.Environ.Map.init(gpa);
    defer env.deinit();
    const timeout: Io.Timeout = .{ .duration = .{
        .clock = .awake,
        .raw = .fromSeconds(timeout_seconds),
    } };
    const deadline = timeout.toDeadline(io);
    return raceCapture(gpa, io, argv, cwd, stream_limit, .ignore, &env, deadline);
}

pub fn captureWithInput(
    gpa: std.mem.Allocator,
    io: Io,
    argv: []const []const u8,
    cwd: std.process.Child.Cwd,
    stream_limit: usize,
    stdin_file: Io.File,
) !Result {
    try validateExecutable(argv);
    var env = std.process.Environ.Map.init(gpa);
    defer env.deinit();
    const timeout: Io.Timeout = .{ .duration = .{ .clock = .awake, .raw = .fromSeconds(timeout_seconds) } };
    return raceCapture(gpa, io, argv, cwd, stream_limit, .{ .file = stdin_file }, &env, timeout.toDeadline(io));
}

fn validateExecutable(argv: []const []const u8) !void {
    if (argv.len == 0 or !std.fs.path.isAbsolute(argv[0])) return error.AbsoluteExecutableRequired;
    if (builtin.os.tag == .windows and !std.ascii.endsWithIgnoreCase(argv[0], ".exe"))
        return error.WindowsExeRequired;
}

fn raceCapture(
    gpa: std.mem.Allocator,
    io: Io,
    argv: []const []const u8,
    cwd: std.process.Child.Cwd,
    stream_limit: usize,
    stdin_kind: std.process.SpawnOptions.StdIo,
    env: *const std.process.Environ.Map,
    deadline: Io.Timeout,
) !Result {
    var slots: [2]Completion = undefined;
    var race = Io.Select(Completion).init(io, &slots);
    defer while (race.cancel()) |pending| {
        if (pending == .process) {
            if (pending.process) |result| free(gpa, result) else |_| {}
        }
    };
    try race.concurrent(.deadline, Io.Timeout.sleep, .{ deadline, io });
    try race.concurrent(.process, collect, .{ gpa, io, .{
        .exe = .{ .path = .cwd() },
        .argv = argv,
        .cwd = cwd,
        .environ_map = env,
        .stdin = stdin_kind,
        .stdout = .pipe,
        .stderr = .pipe,
        .create_no_window = true,
    }, stream_limit, deadline });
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

fn collect(
    gpa: std.mem.Allocator,
    io: Io,
    options: std.process.SpawnOptions,
    limit: usize,
    deadline: Io.Timeout,
) anyerror!Result {
    var child = try std.process.spawn(io, options);
    defer child.kill(io);
    var buffer: Io.File.MultiReader.Buffer(2) = undefined;
    var streams: Io.File.MultiReader = undefined;
    streams.init(gpa, io, buffer.toStreams(), &.{ child.stdout.?, child.stderr.? });
    defer streams.deinit();
    while (true) {
        streams.fill(64, deadline) catch |failure| {
            if (failure == error.EndOfStream) break;
            return failure;
        };
        if (streams.reader(0).buffered().len > limit or streams.reader(1).buffered().len > limit)
            return error.StreamTooLong;
    }
    try streams.checkAnyError();
    const term = try child.wait(io);
    const stdout = try streams.toOwnedSlice(0);
    errdefer gpa.free(stdout);
    const stderr = try streams.toOwnedSlice(1);
    return .{ .stdout = stdout, .stderr = stderr, .term = term };
}

test "process entry point rejects ambiguous executable paths before spawning" {
    const gpa = std.testing.allocator;
    try std.testing.expectError(error.AbsoluteExecutableRequired, capture(gpa, std.testing.io, &.{}, .inherit, 64));
    try std.testing.expectError(error.AbsoluteExecutableRequired, capture(gpa, std.testing.io, &.{"relic"}, .inherit, 64));
}
