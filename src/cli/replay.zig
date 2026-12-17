//! The 'echo replay' subcommand: replays a complete job queue trace on the
//! virtual clock and checks it against the recorded trace.

const std = @import("std");
const args_mod = @import("args.zig");

pub const usage =
    \\Usage: echo replay <trace.echo> [options]
    \\
    \\Replays a complete job queue trace on the virtual clock and verifies every
    \\event, observation, and checkpoint digest against the recording.
    \\
    \\Options:
    \\  --reverse-tie-at <tick>     Reverse equal-priority tie breaking at this tick
    \\  --transcript <path|->       Write canonical transcript to path (or '-' for stdout)
    \\  -h, --help                  Print this help
    \\
;

pub const Options = struct {
    path: []const u8,
    reverse_tie_at: ?u64 = null,
    transcript_path: ?[]const u8 = null,
};

pub const ParseOutcome = union(enum) {
    help,
    ok: Options,
    err: []const u8,
};

pub fn parseOptions(argv: []const []const u8) ParseOutcome {
    var path: ?[]const u8 = null;
    var reverse_tie_at: ?u64 = null;
    var transcript_path: ?[]const u8 = null;

    var c = args_mod.Cursor.init(argv);
    while (c.next()) |arg| {
        if (args_mod.isHelpFlag(arg)) {
            return .help;
        } else if (std.mem.eql(u8, arg, "--reverse-tie-at")) {
            reverse_tie_at = c.nextU64() catch return .{ .err = "invalid integer for --reverse-tie-at" };
        } else if (std.mem.eql(u8, arg, "--transcript")) {
            transcript_path = c.nextValue() catch return .{ .err = "missing value for --transcript" };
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
        .reverse_tie_at = reverse_tie_at,
        .transcript_path = transcript_path,
    } };
}

test "parseOptions handles trace path, flags, help, and errors" {
    const o = parseOptions(&.{ "demo.echo", "--reverse-tie-at", "6", "--transcript", "-" });
    try std.testing.expectEqualStrings("demo.echo", o.ok.path);
    try std.testing.expectEqual(@as(?u64, 6), o.ok.reverse_tie_at);
    try std.testing.expectEqualStrings("-", o.ok.transcript_path.?);

    try std.testing.expect(parseOptions(&.{"-h"}) == .help);
    try std.testing.expect(parseOptions(&.{}) == .err);
    try std.testing.expect(parseOptions(&.{ "a.echo", "b.echo" }) == .err);
    try std.testing.expect(parseOptions(&.{ "a.echo", "--reverse-tie-at", "bad" }) == .err);
}
