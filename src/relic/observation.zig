//! Canonical bytes for observable Relic process results.

const std = @import("std");

pub const max_stream_bytes = 1024 * 1024;

/// Normalize the platform text-mode CRLF expansion, preserving lone CRs.
pub fn normalize(gpa: std.mem.Allocator, data: []const u8) ![]u8 {
    if (data.len > max_stream_bytes) return error.OutputTooLarge;
    var size = data.len;
    for (data, 0..) |b, i| {
        if (b == '\r' and i + 1 < data.len and data[i + 1] == '\n') size -= 1;
    }
    const out = try gpa.alloc(u8, size);
    var cursor: usize = 0;
    for (data, 0..) |b, i| {
        if (b == '\r' and i + 1 < data.len and data[i + 1] == '\n') continue;
        out[cursor] = b;
        cursor += 1;
    }
    return out;
}

test "Windows text line endings normalize without swallowing other bytes" {
    const gpa = std.testing.allocator;
    const actual = try normalize(gpa, "a\r\nb\r\r\n\x00");
    defer gpa.free(actual);
    try std.testing.expectEqualSlices(u8, "a\nb\r\n\x00", actual);
    const empty = try normalize(gpa, "");
    defer gpa.free(empty);
    try std.testing.expectEqual(@as(usize, 0), empty.len);
}

const bytes = @import("../format/bytes.zig");
const prefix_len = 9;

pub const Output = struct {
    exit_code: u8,
    stdout: []const u8,
    stderr: []const u8,

    pub fn encode(self: Output, gpa: std.mem.Allocator) ![]u8 {
        if (self.stdout.len > max_stream_bytes or self.stderr.len > max_stream_bytes)
            return error.OutputTooLarge;
        const out = try gpa.alloc(u8, prefix_len + self.stdout.len + self.stderr.len);
        out[0] = self.exit_code;
        bytes.writeU32(out, 1, @intCast(self.stdout.len));
        bytes.writeU32(out, 5, @intCast(self.stderr.len));
        @memcpy(out[prefix_len..][0..self.stdout.len], self.stdout);
        @memcpy(out[prefix_len + self.stdout.len ..], self.stderr);
        return out;
    }

    pub fn decode(payload: []const u8) error{MalformedRelicObservation}!Output {
        if (payload.len < prefix_len) return error.MalformedRelicObservation;
        const stdout_size = bytes.readU32(payload, 1);
        const stderr_size = bytes.readU32(payload, 5);
        if (stdout_size > max_stream_bytes or stderr_size > max_stream_bytes)
            return error.MalformedRelicObservation;
        if (payload.len - prefix_len != stdout_size + stderr_size)
            return error.MalformedRelicObservation;
        const stderr_start = prefix_len + stdout_size;
        return .{
            .exit_code = payload[0],
            .stdout = payload[prefix_len..stderr_start],
            .stderr = payload[stderr_start..],
        };
    }
};

test "observations serialize return code and two length-delimited streams" {
    const gpa = std.testing.allocator;
    const data = try (Output{ .exit_code = 7, .stdout = "abc", .stderr = "!" }).encode(gpa);
    defer gpa.free(data);
    try std.testing.expectEqualSlices(u8, &.{ 7, 3, 0, 0, 0, 1, 0, 0, 0, 'a', 'b', 'c', '!' }, data);
    const decoded = try Output.decode(data);
    try std.testing.expectEqual(@as(u8, 7), decoded.exit_code);
    try std.testing.expectEqualStrings("abc", decoded.stdout);
    try std.testing.expectEqualStrings("!", decoded.stderr);
    try std.testing.expectError(error.MalformedRelicObservation, Output.decode(data[0 .. data.len - 1]));
    data[4] = 0xff;
    try std.testing.expectError(error.MalformedRelicObservation, Output.decode(data));
}
