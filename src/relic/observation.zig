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
