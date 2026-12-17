//! The canonical transcript of DESIGN.md: one line per record,
//! `<tick> <ordinal> <class> <payload hex>`, each ending in a line feed.
//! Optional records and chunk boundaries are not part of it.

const std = @import("std");
const Class = @import("../format.zig").Class;
const recording = @import("recording.zig");
const Record = recording.Record;
const Recording = recording.Recording;

pub fn className(class: Class) ?[]const u8 {
    return switch (class) {
        .input => "input",
        .observation => "observation",
        .checkpoint => "checkpoint",
        _ => null,
    };
}

pub fn parseClassName(name: []const u8) ?Class {
    if (std.mem.eql(u8, name, "input")) return .input;
    if (std.mem.eql(u8, name, "observation")) return .observation;
    if (std.mem.eql(u8, name, "checkpoint")) return .checkpoint;
    return null;
}

test "class names round trip" {
    for ([_]Class{ .input, .observation, .checkpoint }) |c| {
        try std.testing.expectEqual(c, parseClassName(className(c).?).?);
    }
    try std.testing.expect(className(@fromBackingInt(@intCast(0x40))) == null);
    try std.testing.expect(parseClassName("Input") == null);
}

/// Renders records as transcript text. Records of an extension class are
/// left out. The caller owns the result.
pub fn render(gpa: std.mem.Allocator, records: []const Record) error{OutOfMemory}![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    const digits = "0123456789abcdef";
    for (records) |r| {
        const name = className(r.class) orelse continue;
        var head: [64]u8 = undefined;
        const prefix = std.fmt.bufPrint(&head, "{d} {d} {s} ", .{ r.tick, r.ordinal, name }) catch unreachable;
        try out.ensureUnusedCapacity(gpa, prefix.len + r.payload.len * 2 + 1);
        out.appendSliceAssumeCapacity(prefix);
        for (r.payload) |b| {
            out.appendAssumeCapacity(digits[b >> 4]);
            out.appendAssumeCapacity(digits[b & 0xf]);
        }
        out.appendAssumeCapacity('\n');
    }
    return out.toOwnedSlice(gpa);
}

test "render writes one line per record with lowercase hex" {
    const gpa = std.testing.allocator;
    const records = [_]Record{
        .{ .tick = 0, .ordinal = 0, .class = .input, .payload = &.{ 0x01, 0xab } },
        .{ .tick = 0, .ordinal = 1, .class = @fromBackingInt(@intCast(0x40)), .payload = "skip" },
        .{ .tick = 12, .ordinal = 3, .class = .checkpoint, .payload = "" },
    };
    const text = try render(gpa, &records);
    defer gpa.free(text);
    try std.testing.expectEqualStrings("0 0 input 01ab\n12 3 checkpoint \n", text);
}
