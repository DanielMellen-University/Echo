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
