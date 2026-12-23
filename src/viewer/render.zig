//! Rendering a trace listing to text. Every function writes to a plain
//! writer, so tests render into a buffer and compare exact lines. The
//! static listing and the interactive frame share the event lines; the
//! frame adds a cursor marker, a viewport, and optional ANSI styling.

const std = @import("std");
const format = @import("../format.zig");
const transcript = @import("../replay/transcript.zig");

const hex_digits = "0123456789abcdef";

pub fn writeHex(writer: anytype, bytes: []const u8) !void {
    for (bytes) |b| {
        try writer.writeAll(&[_]u8{ hex_digits[b >> 4], hex_digits[b & 0xf] });
    }
}

/// Name of an event class for display. Known classes use the transcript
/// names; extension classes show their class byte.
pub fn classLabel(class: format.Class, buf: []u8) []const u8 {
    if (transcript.className(class)) |name| return name;
    return std.fmt.bufPrint(buf, "extension(0x{x:0>2})", .{@backingInt(class)}) catch "extension";
}

pub const LineOptions = struct {
    /// Mark the line as the cursor line.
    cursor: bool = false,
    /// Column budget for the line. Zero means no budget, used by the
    /// static listing for ordinary payloads.
    width: usize = 0,
    /// Wrap the cursor line in reverse video.
    ansi: bool = false,
};

/// Most payload hex characters a listing line shows before it truncates
/// with a byte count. A checkpoint digest is 64 characters, so it always
/// fits whole. The detail frame shows the full payload.
pub const max_hex_chars: usize = 128;

/// Writes one event line without a trailing newline:
/// `> 6 0 observation 0102`, where the marker is `>` on the cursor line
/// and a space elsewhere. Optional extension events say so after the
/// class label. Long payloads truncate to the width budget, or to
/// max_hex_chars when there is no budget.
pub fn writeEventLine(writer: anytype, te: format.reader.TraceEvent, options: LineOptions) !void {
    const ev = te.event;
    var label_buf: [24]u8 = undefined;
    const label = classLabel(ev.class, &label_buf);
    const optional = if (ev.isOptional()) " optional" else "";
    const marker: []const u8 = if (options.cursor) "> " else "  ";

    if (options.ansi and options.cursor) try writer.writeAll("\x1b[7m");
    try writer.print("{s}{d} {d} {s}{s}", .{ marker, ev.tick, ev.ordinal, label, optional });
    if (ev.payload.len > 0) {
        try writer.writeAll(" ");
        const prefix_len = marker.len + std.fmt.count("{d} {d} {s}{s} ", .{ ev.tick, ev.ordinal, label, optional });
        try writePayloadHex(writer, ev.payload, hexBudget(options.width, prefix_len));
    }
    if (options.ansi and options.cursor) try writer.writeAll("\x1b[0m");
}

/// Hex characters that fit after a prefix of prefix_len columns.
/// Zero width means the static budget.
fn hexBudget(width: usize, prefix_len: usize) usize {
    if (width == 0) return max_hex_chars;
    if (width <= prefix_len) return 0;
    return @min(max_hex_chars, width - prefix_len);
}

fn writePayloadHex(writer: anytype, payload: []const u8, budget: usize) !void {
    if (payload.len * 2 <= budget) {
        try writeHex(writer, payload);
        return;
    }
    if (budget < 8) {
        // No room for hex and a marker; the frame truncates the line.
        try writeHex(writer, payload[0..@min(payload.len, budget / 2)]);
        return;
    }
    const suffix = "...";
    const shown = (budget - suffix.len) / 2;
    try writeHex(writer, payload[0..shown]);
    try writer.writeAll(suffix);
    // In the static listing there is room to say how much was cut.
    if (budget >= max_hex_chars) {
        try writer.print(" ({d} bytes)", .{payload.len});
    }
}

/// Writes text truncated to width columns with a trailing ellipsis,
/// backing off so a multi-byte UTF-8 sequence is not split.
pub fn writeTruncated(writer: anytype, text: []const u8, width: usize) !void {
    if (width == 0 or text.len <= width) {
        try writer.writeAll(text);
        return;
    }
    if (width <= 3) {
        try writer.writeAll(text[0..width]);
        return;
    }
    var cut = width - 3;
    while (cut > 0 and (text[cut] & 0xc0) == 0x80) cut -= 1;
    try writer.writeAll(text[0..cut]);
    try writer.writeAll("...");
}

fn renderLine(te: format.reader.TraceEvent, options: LineOptions) ![]u8 {
    var aw: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer aw.deinit();
    try writeEventLine(&aw.writer, te, options);
    return std.testing.allocator.dupe(u8, aw.written());
}

fn traceEvent(class: format.Class, tick: u64, ordinal: u32, payload: []const u8) format.reader.TraceEvent {
    return .{
        .event = .{ .class = class, .tick = tick, .ordinal = ordinal, .payload = payload },
        .chunk = 0,
        .offset = 0,
    };
}

test "event lines show tick, ordinal, class, and payload hex" {
    const gpa = std.testing.allocator;
    const line = try renderLine(traceEvent(.observation, 6, 0, &.{ 0x01, 0x02 }), .{});
    defer gpa.free(line);
    try std.testing.expectEqualStrings("  6 0 observation 0102", line);

    const cursor = try renderLine(traceEvent(.input, 0, 1, "hi"), .{ .cursor = true });
    defer gpa.free(cursor);
    try std.testing.expectEqualStrings("> 0 1 input 6869", cursor);

    const empty = try renderLine(traceEvent(.checkpoint, 3, 0, ""), .{});
    defer gpa.free(empty);
    try std.testing.expectEqualStrings("  3 0 checkpoint", empty);
}

test "checkpoint digests render whole" {
    const gpa = std.testing.allocator;
    const digest: [32]u8 = @splat(0xab);
    const line = try renderLine(traceEvent(.checkpoint, 6, 1, &digest), .{ .width = 100 });
    defer gpa.free(line);
    try std.testing.expect(std.mem.indexOf(u8, line, "checkpoint ababab") != null);
    try std.testing.expect(std.mem.endsWith(u8, line, "abab"));
    try std.testing.expect(std.mem.indexOf(u8, line, "...") == null);
}

test "extension classes show their byte and optional flag" {
    const gpa = std.testing.allocator;
    var te = traceEvent(@fromBackingInt(@intCast(0x42)), 1, 2, &.{0xff});
    te.event.flags = format.event.flag_optional;
    const line = try renderLine(te, .{});
    defer gpa.free(line);
    try std.testing.expectEqualStrings("  1 2 extension(0x42) optional ff", line);
}

test "long payloads truncate with a byte count in the static listing" {
    const gpa = std.testing.allocator;
    const payload: [200]u8 = @splat(0x5a);
    const line = try renderLine(traceEvent(.observation, 1, 0, &payload), .{});
    defer gpa.free(line);
    try std.testing.expect(std.mem.endsWith(u8, line, "... (200 bytes)"));
    // The 128 character budget covers 124 hex characters and the ellipsis.
    try std.testing.expectEqual(@as(usize, 18 + 124 + 3 + 12), line.len);
}

test "long payloads truncate to the frame width" {
    const gpa = std.testing.allocator;
    const payload: [200]u8 = @splat(0x5a);
    const line = try renderLine(traceEvent(.observation, 1, 0, &payload), .{ .width = 40 });
    defer gpa.free(line);
    try std.testing.expect(line.len <= 40);
    try std.testing.expect(std.mem.endsWith(u8, line, "..."));
}

test "the cursor line carries reverse video only with ansi" {
    const gpa = std.testing.allocator;
    const line = try renderLine(traceEvent(.input, 0, 0, "x"), .{ .cursor = true, .ansi = true });
    defer gpa.free(line);
    try std.testing.expectEqualStrings("\x1b[7m> 0 0 input 78\x1b[0m", line);

    const plain = try renderLine(traceEvent(.input, 0, 0, "x"), .{ .ansi = true });
    defer gpa.free(plain);
    try std.testing.expectEqualStrings("  0 0 input 78", plain);
}

test "writeTruncated cuts long text and keeps utf-8 whole" {
    const gpa = std.testing.allocator;
    var aw: std.Io.Writer.Allocating = .init(gpa);
    defer aw.deinit();
    try writeTruncated(&aw.writer, "short", 10);
    try std.testing.expectEqualStrings("short", aw.written());

    aw.clearRetainingCapacity();
    try writeTruncated(&aw.writer, "a longer line", 8);
    try std.testing.expectEqualStrings("a lon...", aw.written());

    aw.clearRetainingCapacity();
    // The two byte sequence for e-acute starts at index 4; cutting at 5
    // would split it, so the cut backs off to 4.
    try writeTruncated(&aw.writer, "abcd\xc3\xa9xyz", 8);
    try std.testing.expectEqualStrings("abcd...", aw.written());
}
