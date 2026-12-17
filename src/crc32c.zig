//! CRC-32C (Castagnoli), the checksum Echo stores after every chunk.
//! Reflected polynomial 0x82F63B78, initial value and final xor 0xFFFFFFFF.

const std = @import("std");

pub const Crc32c = std.hash.crc.@"CRC-32/ISCSI";

pub fn checksum(bytes: []const u8) u32 {
    return Crc32c.hash(bytes);
}

/// CRC-32C over several byte slices in order, as if they were one buffer.
/// A chunk CRC covers the chunk header and the payload, which are not
/// contiguous while a writer builds them.
pub fn checksumParts(parts: []const []const u8) u32 {
    var c = Crc32c.init();
    for (parts) |part| c.update(part);
    return c.final();
}

test "CRC-32C check value" {
    try std.testing.expectEqual(@as(u32, 0xE3069283), checksum("123456789"));
    try std.testing.expectEqual(@as(u32, 0x00000000), checksum(""));
}

test "CRC-32C of split input matches one pass" {
    try std.testing.expectEqual(checksum("123456789"), checksumParts(&.{ "1234", "", "56789" }));
    try std.testing.expectEqual(checksum(""), checksumParts(&.{}));
}

test "CRC-32C known vectors" {
    // RFC 3720 appendix B.4: 32 bytes of zeros and 32 bytes of 0xff.
    const zeros: [32]u8 = @splat(0);
    const ones: [32]u8 = @splat(0xff);
    try std.testing.expectEqual(@as(u32, 0x8A9136AA), checksum(&zeros));
    try std.testing.expectEqual(@as(u32, 0x62A8AB43), checksum(&ones));
}
