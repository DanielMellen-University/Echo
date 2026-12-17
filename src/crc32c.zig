//! CRC-32C (Castagnoli), the checksum Echo stores after every chunk.
//! Reflected polynomial 0x82F63B78, initial value and final xor 0xFFFFFFFF.

const std = @import("std");

pub const Crc32c = std.hash.crc.@"CRC-32/ISCSI";

pub fn checksum(bytes: []const u8) u32 {
    return Crc32c.hash(bytes);
}

test "CRC-32C check value" {
    try std.testing.expectEqual(@as(u32, 0xE3069283), checksum("123456789"));
    try std.testing.expectEqual(@as(u32, 0x00000000), checksum(""));
}
