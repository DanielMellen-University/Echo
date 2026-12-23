//! Probe the explicit interpreter path before accepting its output.

const std = @import("std");
const Io = std.Io;
const pin = @import("pin.zig");
const process = @import("process.zig");
const snapshot = @import("snapshot.zig");
const observation = @import("observation.zig");
const input = @import("input.zig");

pub fn checkVersion(gpa: std.mem.Allocator, io: Io, executable: []const u8) !void {
    const result = process.capture(gpa, io, &.{ executable, "--version" }, .inherit, 1024) catch |e| switch (e) {
        error.FileNotFound, error.AccessDenied => return error.RelicUnavailable,
        else => return e,
    };
    defer process.free(gpa, result);
    if (result.term != .exited or result.term.exited != 0 or result.stderr.len != 0 or
        !pin.matchesVersion(result.stdout))
        return error.RelicVersionMismatch;
}

test "a relative executable name does not trigger a PATH search" {
    try std.testing.expectError(error.AbsoluteExecutableRequired, checkVersion(std.testing.allocator, std.testing.io, "relic"));
}

pub const Captured = struct {
    exit_code: u8,
    stdout: []u8,
    stderr: []u8,

    pub fn deinit(self: Captured, gpa: std.mem.Allocator) void {
        gpa.free(self.stdout);
        gpa.free(self.stderr);
    }

    pub fn output(self: Captured) observation.Output {
        return .{ .exit_code = self.exit_code, .stdout = self.stdout, .stderr = self.stderr };
    }
};

pub fn readSource(gpa: std.mem.Allocator, io: Io, path: []const u8) ![]u8 {
    const file = try Io.Dir.cwd().statFile(io, path, .{});
    if (file.kind != .file) return error.SourceMustBeRegularFile;
    if (file.size > input.max_source_bytes) return error.SourceTooLarge;
    return Io.Dir.cwd().readFileAlloc(io, path, gpa, .limited(input.max_source_bytes)) catch |e| switch (e) {
        error.StreamTooLong => error.SourceTooLarge,
        else => e,
    };
}

/// Executes only the byte snapshot supplied by the caller in its scratch cwd.
pub fn execute(
    gpa: std.mem.Allocator,
    io: Io,
    executable: []const u8,
    source: []const u8,
    invocation: input.Invocation,
) !Captured {
    if (source.len > input.max_source_bytes) return error.SourceTooLarge;
    try invocation.validate();
    try checkVersion(gpa, io, executable);
    var scratch = try snapshot.Scratch.create(gpa, io, .cwd(), source);
    defer scratch.deinit(gpa, io);
    const cwd = try Io.Dir.cwd().realPathFileAlloc(io, scratch.path, gpa);
    defer gpa.free(cwd);
    var argv: [3 + input.max_args][]const u8 = undefined;
    argv[0..3].* = .{ executable, "--vm", snapshot.filename };
    @memcpy(argv[3..][0..invocation.args.len], invocation.args);
    const child = if (invocation.stdin.len == 0)
        try process.capture(gpa, io, argv[0 .. 3 + invocation.args.len], .{ .path = cwd }, observation.max_stream_bytes)
    else child: {
        var dir = try Io.Dir.cwd().openDir(io, scratch.path, .{});
        defer dir.close(io);
        try dir.writeFile(io, .{ .sub_path = "stdin", .data = invocation.stdin, .flags = .{ .exclusive = true } });
        const stdin_file = try dir.openFile(io, "stdin", .{});
        defer stdin_file.close(io);
        break :child try process.captureWithInput(gpa, io, argv[0 .. 3 + invocation.args.len], .{ .path = cwd }, observation.max_stream_bytes, stdin_file);
    };
    defer process.free(gpa, child);
    const code = switch (child.term) {
        .exited => |value| value,
        else => return error.RelicTerminated,
    };
    const stdout = try observation.normalize(gpa, child.stdout);
    errdefer gpa.free(stdout);
    const stderr = try observation.normalize(gpa, child.stderr);
    return .{ .exit_code = code, .stdout = stdout, .stderr = stderr };
}

test "source reads are bounded and reject directories" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try std.fs.path.join(gpa, &.{ ".zig-cache", "tmp", &tmp.sub_path });
    defer gpa.free(dir);
    try std.testing.expectError(error.SourceMustBeRegularFile, readSource(gpa, io, dir));
    try tmp.dir.writeFile(io, .{ .sub_path = "input.relic", .data = "42" });
    const p = try std.fs.path.join(gpa, &.{ dir, "input.relic" });
    defer gpa.free(p);
    const data = try readSource(gpa, io, p);
    defer gpa.free(data);
    try std.testing.expectEqualStrings("42", data);
}

pub fn readStdin(gpa: std.mem.Allocator, io: Io, path: []const u8) ![]u8 {
    const file = try Io.Dir.cwd().statFile(io, path, .{});
    if (file.kind != .file) return error.StdinMustBeRegularFile;
    if (file.size > input.max_stdin_bytes) return error.RelicStdinTooLarge;
    return Io.Dir.cwd().readFileAlloc(io, path, gpa, .limited(input.max_stdin_bytes)) catch |e| switch (e) {
        error.StreamTooLong => error.RelicStdinTooLarge,
        else => return e,
    };
}
