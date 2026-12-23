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

pub const ParseError = recording.Error || error{BadTranscript};

/// Parses transcript text into records. A carriage return before a line
/// feed is ignored, so a checkout with CRLF line endings still parses.
pub fn parse(gpa: std.mem.Allocator, text: []const u8) ParseError!Recording {
    var out = Recording.init(gpa);
    errdefer out.deinit();
    var payload: std.ArrayList(u8) = .empty;
    defer payload.deinit(gpa);
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |raw| {
        const line = std.mem.trimEnd(u8, raw, "\r");
        if (line.len == 0) {
            if (lines.peek() == null) break;
            return error.BadTranscript;
        }
        var fields = std.mem.splitScalar(u8, line, ' ');
        const tick = std.fmt.parseInt(u64, fields.next().?, 10) catch return error.BadTranscript;
        const ordinal = std.fmt.parseInt(u32, fields.next() orelse return error.BadTranscript, 10) catch return error.BadTranscript;
        const class = parseClassName(fields.next() orelse return error.BadTranscript) orelse return error.BadTranscript;
        const hex = fields.next() orelse return error.BadTranscript;
        if (fields.next() != null or hex.len % 2 != 0) return error.BadTranscript;
        try payload.resize(gpa, hex.len / 2);
        _ = std.fmt.hexToBytes(payload.items, hex) catch return error.BadTranscript;
        try out.addRecord(.{ .tick = tick, .ordinal = ordinal, .class = class, .payload = payload.items });
    }
    return out;
}

test "parse reads what render writes" {
    const gpa = std.testing.allocator;
    const text = "0 0 input 01ab\n0 1 observation 00\n3 0 checkpoint \n";
    var r = try parse(gpa, text);
    defer r.deinit();
    try std.testing.expectEqual(@as(usize, 3), r.items().len);
    try std.testing.expectEqualSlices(u8, &.{ 0x01, 0xab }, r.items()[0].payload);
    const again = try render(gpa, r.items());
    defer gpa.free(again);
    try std.testing.expectEqualStrings(text, again);
}

test "parse accepts CRLF and rejects malformed lines" {
    const gpa = std.testing.allocator;
    var r = try parse(gpa, "1 0 input 00\r\n1 1 checkpoint ff\r\n");
    r.deinit();
    const bad = [_][]const u8{
        "x 0 input 00\n",
        "0 0 thing 00\n",
        "0 0 input 0\n",
        "0 0 input zz\n",
        "0 0 input 00 extra\n",
        "0 0\n",
        "0 0 input 00\n\n0 1 input 00\n",
    };
    for (bad) |text| try std.testing.expectError(error.BadTranscript, parse(gpa, text));
    try std.testing.expectError(error.BackwardsTick, parse(gpa, "2 0 input 00\n1 0 input 00\n"));
}

/// Writes a canonical record without materializing its hex representation.
pub fn writeLine(writer: anytype, r: Record, indent: []const u8) !void {
    const name = className(r.class) orelse return;
    try writer.print("{s}{d} {d} {s} ", .{ indent, r.tick, r.ordinal, name });
    const digits = "0123456789abcdef";
    var hex: [512]u8 = undefined;
    var payload = r.payload;
    while (payload.len > 0) {
        const n: usize = @min(payload.len, hex.len / 2);
        for (payload[0..n], 0..) |b, i| {
            hex[2 * i] = digits[b >> 4];
            hex[2 * i + 1] = digits[b & 0xf];
        }
        try writer.writeAll(hex[0 .. n * 2]);
        payload = payload[n..];
    }
    try writer.writeAll("\n");
}

test "streamed transcript lines match the memory renderer across buffers" {
    const gpa = std.testing.allocator;
    const many: [2049]u8 = @splat(0xad);
    const records = [_]Record{
        .{ .tick = 8, .ordinal = 1, .class = .observation, .payload = &many },
        .{ .tick = 10, .ordinal = 0, .class = .checkpoint, .payload = "" },
    };
    const legacy = try render(gpa, &records);
    defer gpa.free(legacy);
    var writer: std.Io.Writer.Allocating = .init(gpa);
    defer writer.deinit();
    for (records) |r| try writeLine(&writer.writer, r, "");
    try std.testing.expectEqualStrings(legacy, writer.written());
}
