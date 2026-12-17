//! Small argument parsing helpers shared by the CLI subcommands.

const std = @import("std");

pub const ParseError = error{
    MissingValue,
    InvalidNumber,
};

pub const Cursor = struct {
    items: []const []const u8,
    index: usize = 0,

    pub fn init(items: []const []const u8) Cursor {
        return .{ .items = items };
    }

    pub fn next(self: *Cursor) ?[]const u8 {
        if (self.index >= self.items.len) return null;
        const item = self.items[self.index];
        self.index += 1;
        return item;
    }

    pub fn nextValue(self: *Cursor) ParseError![]const u8 {
        return self.next() orelse error.MissingValue;
    }

    pub fn nextU64(self: *Cursor) ParseError!u64 {
        const raw = try self.nextValue();
        return std.fmt.parseInt(u64, raw, 10) catch error.InvalidNumber;
    }

    pub fn nextU32(self: *Cursor) ParseError!u32 {
        const raw = try self.nextValue();
        return std.fmt.parseInt(u32, raw, 10) catch error.InvalidNumber;
    }
};

pub fn isHelpFlag(arg: []const u8) bool {
    return std.mem.eql(u8, arg, "--help") or std.mem.eql(u8, arg, "-h");
}

test "cursor reads values and integers" {
    const argv = [_][]const u8{ "--seed", "6", "--ticks", "12" };
    var c = Cursor.init(&argv);
    try std.testing.expectEqualStrings("--seed", c.next().?);
    try std.testing.expectEqual(@as(u64, 6), try c.nextU64());
    try std.testing.expectEqualStrings("--ticks", c.next().?);
    try std.testing.expectEqual(@as(u32, 12), try c.nextU32());
    try std.testing.expect(c.next() == null);
}

test "cursor reports missing values and invalid numbers" {
    const empty = [_][]const u8{};
    var c0 = Cursor.init(&empty);
    try std.testing.expectError(error.MissingValue, c0.nextValue());
    try std.testing.expectError(error.MissingValue, c0.nextU64());

    const bad = [_][]const u8{ "abc", "-1" };
    var c1 = Cursor.init(&bad);
    try std.testing.expectError(error.InvalidNumber, c1.nextU64());
    try std.testing.expectError(error.InvalidNumber, c1.nextU32());
}

test "isHelpFlag recognizes short and long help flags" {
    try std.testing.expect(isHelpFlag("-h"));
    try std.testing.expect(isHelpFlag("--help"));
    try std.testing.expect(!isHelpFlag("help"));
}
