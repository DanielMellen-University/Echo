//! End-to-end integration tests invoking the built echo binary.

const std = @import("std");
const builtin = @import("builtin");

const echo_bin = if (builtin.os.tag == .windows) "zig-out\\bin\\echo.exe" else "zig-out/bin/echo";

const RunOutput = struct {
    code: u8,
    stdout: []u8,
    stderr: []u8,

    fn deinit(self: *RunOutput, gpa: std.mem.Allocator) void {
        gpa.free(self.stdout);
        gpa.free(self.stderr);
    }
};

fn runEcho(gpa: std.mem.Allocator, args: []const []const u8) !RunOutput {
    var argv: std.ArrayList([]const u8) = .empty;
    defer argv.deinit(gpa);
    try argv.append(gpa, echo_bin);
    try argv.appendSlice(gpa, args);

    const res = try std.process.run(gpa, std.testing.io, .{ .argv = argv.items });
    const code: u8 = switch (res.term) {
        .exited => |c| c,
        else => 255,
    };
    return .{ .code = code, .stdout = res.stdout, .stderr = res.stderr };
}

fn readFile(gpa: std.mem.Allocator, path: []const u8) ![]u8 {
    return std.Io.Dir.cwd().readFileAlloc(std.testing.io, path, gpa, .limited(64 * 1024 * 1024));
}

fn tmpFile(gpa: std.mem.Allocator, sub_path: []const u8, name: []const u8) ![]u8 {
    return std.fs.path.join(gpa, &.{ ".zig-cache", "tmp", sub_path, name });
}

test "version, help, subcommand help, and unknown command" {
    const gpa = std.testing.allocator;

    var ver = try runEcho(gpa, &.{"version"});
    defer ver.deinit(gpa);
    try std.testing.expectEqual(@as(u8, 0), ver.code);
    try std.testing.expectEqualStrings("echo 0.1.0 (trace format 1.0)\n", ver.stdout);

    var help = try runEcho(gpa, &.{"help"});
    defer help.deinit(gpa);
    try std.testing.expectEqual(@as(u8, 0), help.code);
    try std.testing.expect(std.mem.indexOf(u8, help.stdout, "record") != null);
    try std.testing.expect(std.mem.indexOf(u8, help.stdout, "inspect") != null);
    try std.testing.expect(std.mem.indexOf(u8, help.stdout, "replay") != null);
    try std.testing.expect(std.mem.indexOf(u8, help.stdout, "compare") != null);

    var sub_help = try runEcho(gpa, &.{ "compare", "--help" });
    defer sub_help.deinit(gpa);
    try std.testing.expectEqual(@as(u8, 0), sub_help.code);
    try std.testing.expect(std.mem.indexOf(u8, sub_help.stdout, "Usage: echo compare") != null);

    var bad = try runEcho(gpa, &.{"not-a-command"});
    defer bad.deinit(gpa);
    try std.testing.expectEqual(@as(u8, 2), bad.code);
    try std.testing.expect(std.mem.indexOf(u8, bad.stderr, "unknown command") != null);
}
