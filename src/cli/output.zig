//! Shared formatting helpers for hex digests, records, and mismatches.

const std = @import("std");
const replay = @import("../replay.zig");
const Record = replay.Record;
const Mismatch = replay.Mismatch;

const hex_digits = "0123456789abcdef";

pub fn writeHex(writer: anytype, bytes: []const u8) !void {
    for (bytes) |b| {
        try writer.writeAll(&[_]u8{ hex_digits[b >> 4], hex_digits[b & 0xf] });
    }
}

pub fn lastCheckpoint(records: []const Record) ?[]const u8 {
    var i = records.len;
    while (i > 0) {
        i -= 1;
        if (records[i].class == .checkpoint) return records[i].payload;
    }
    return null;
}

pub fn writeCheckpointLine(writer: anytype, label: []const u8, digest: ?[]const u8) !void {
    try writer.print("{s}: ", .{label});
    if (digest) |d| {
        try writeHex(writer, d);
    } else {
        try writer.writeAll("none");
    }
    try writer.writeAll("\n");
}

pub fn writeRecordLine(writer: anytype, r: Record) !void {
    const class_name = replay.transcript.className(r.class) orelse "extension";
    try writer.print("  {d} {d} {s} ", .{ r.tick, r.ordinal, class_name });
    try writeHex(writer, r.payload);
    try writer.writeAll("\n");
}

pub fn writeMismatch(writer: anytype, m: Mismatch) !void {
    try writer.writeAll("result: mismatch\n");
    try writer.print("first_mismatch_tick: {d}\n", .{m.tick});
    try writeCheckpointLine(writer, "expected_checkpoint", m.expectedCheckpoint());
    try writeCheckpointLine(writer, "actual_checkpoint", m.actualCheckpoint());
    try writer.print("expected_records ({d}):\n", .{m.expected.len});
    for (m.expected) |r| try writeRecordLine(writer, r);
    try writer.print("actual_records ({d}):\n", .{m.actual.len});
    for (m.actual) |r| try writeRecordLine(writer, r);
}

test "writeHex formats lowercase hex" {
    var aw: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer aw.deinit();
    try writeHex(&aw.writer, &.{ 0x00, 0x0a, 0xfe, 0x19 });
    try std.testing.expectEqualStrings("000afe19", aw.written());
}

test "writeMismatch formats tick, checkpoints, and records" {
    const gpa = std.testing.allocator;
    const exp = [_]Record{
        .{ .tick = 6, .ordinal = 0, .class = .observation, .payload = &.{ 0x01, 0x02 } },
        .{ .tick = 6, .ordinal = 1, .class = .checkpoint, .payload = &.{ 0xaa, 0xbb } },
    };
    const act = [_]Record{
        .{ .tick = 6, .ordinal = 0, .class = .checkpoint, .payload = &.{ 0xcc, 0xdd } },
    };
    const m = Mismatch{ .tick = 6, .expected = &exp, .actual = &act };
    var aw: std.Io.Writer.Allocating = .init(gpa);
    defer aw.deinit();
    try writeMismatch(&aw.writer, m);
    const want =
        \\result: mismatch
        \\first_mismatch_tick: 6
        \\expected_checkpoint: aabb
        \\actual_checkpoint: ccdd
        \\expected_records (2):
        \\  6 0 observation 0102
        \\  6 1 checkpoint aabb
        \\actual_records (1):
        \\  6 0 checkpoint ccdd
        \\
    ;
    try std.testing.expectEqualStrings(want, aw.written());
}
