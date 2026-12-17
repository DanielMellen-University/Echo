//! Little endian integer access for the trace format. Every integer on disk is
//! fixed width and little endian. Callers check bounds with fits() first.

const std = @import("std");

/// True when n bytes starting at off lie inside a buffer of length len.
/// Written so that off + n cannot overflow.
pub fn fits(len: usize, off: usize, n: usize) bool {
    return off <= len and n <= len - off;
}

pub fn readU16(b: []const u8, off: usize) u16 {
    return std.mem.readInt(u16, b[off..][0..2], .little);
}

pub fn readU32(b: []const u8, off: usize) u32 {
    return std.mem.readInt(u32, b[off..][0..4], .little);
}

pub fn readU64(b: []const u8, off: usize) u64 {
    return std.mem.readInt(u64, b[off..][0..8], .little);
}

pub fn writeU16(b: []u8, off: usize, v: u16) void {
    std.mem.writeInt(u16, b[off..][0..2], v, .little);
}

pub fn writeU32(b: []u8, off: usize, v: u32) void {
    std.mem.writeInt(u32, b[off..][0..4], v, .little);
}

pub fn writeU64(b: []u8, off: usize, v: u64) void {
    std.mem.writeInt(u64, b[off..][0..8], v, .little);
}

test "fits rejects ranges past the end without overflow" {
    try std.testing.expect(fits(10, 0, 10));
    try std.testing.expect(fits(10, 10, 0));
    try std.testing.expect(!fits(10, 11, 0));
    try std.testing.expect(!fits(10, 4, 7));
    try std.testing.expect(!fits(10, 1, std.math.maxInt(usize)));
}

test "reads are little endian" {
    const b = [_]u8{ 0x01, 0x02, 0x03, 0x04, 0x05, 0x06, 0x07, 0x08, 0x09 };
    try std.testing.expectEqual(@as(u16, 0x0201), readU16(&b, 0));
    try std.testing.expectEqual(@as(u32, 0x05040302), readU32(&b, 1));
    try std.testing.expectEqual(@as(u64, 0x0908070605040302), readU64(&b, 1));
}

test "writes round trip through reads" {
    var b: [14]u8 = @splat(0xaa);
    writeU16(&b, 0, 0xbeef);
    writeU32(&b, 2, 0xdeadbeef);
    writeU64(&b, 6, 0x0123456789abcdef);
    try std.testing.expectEqual(@as(u8, 0xef), b[0]);
    try std.testing.expectEqual(@as(u16, 0xbeef), readU16(&b, 0));
    try std.testing.expectEqual(@as(u32, 0xdeadbeef), readU32(&b, 2));
    try std.testing.expectEqual(@as(u64, 0x0123456789abcdef), readU64(&b, 6));
}
