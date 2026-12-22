//! The 56 byte footer at the end of a format 2.0 trace.
//!
//! | Offset | Size | Field |
//! | --- | --- | --- |
//! | 0 | 4 | start magic `ECH2` |
//! | 4 | 8 | stored length, bytes between the file header and the footer |
//! | 12 | 8 | uncompressed length of the chunk stream |
//! | 20 | 32 | SHA-256 of every file byte except these 32 |
//! | 52 | 4 | end magic `2HCE` |
//!
//! The two magics sit at both ends of the footer, so a single flipped bit
//! can remove at most one of them and the footer is still recognized.

const std = @import("std");
const bytes = @import("bytes.zig");
const layout = @import("layout.zig");

pub const Sha256 = std.crypto.hash.sha2.Sha256;

pub const Footer = struct {
    stored_len: u64,
    uncompressed_len: u64,
    digest: [layout.digest_len]u8,

    pub fn encode(self: Footer) [layout.footer_len]u8 {
        var b: [layout.footer_len]u8 = @splat(0);
        @memcpy(b[0..4], layout.footer_start_magic);
        bytes.writeU64(&b, 4, self.stored_len);
        bytes.writeU64(&b, 12, self.uncompressed_len);
        @memcpy(b[layout.footer_digest_offset..][0..layout.digest_len], &self.digest);
        @memcpy(b[52..56], layout.footer_end_magic);
        return b;
    }

    /// Reads the fields of a footer. The magics are checked separately.
    pub fn decode(b: *const [layout.footer_len]u8) Footer {
        return .{
            .stored_len = bytes.readU64(b, 4),
            .uncompressed_len = bytes.readU64(b, 12),
            .digest = b[layout.footer_digest_offset..][0..layout.digest_len].*,
        };
    }
};

pub fn hasStartMagic(b: *const [layout.footer_len]u8) bool {
    return std.mem.eql(u8, b[0..4], layout.footer_start_magic);
}

pub fn hasEndMagic(b: *const [layout.footer_len]u8) bool {
    return std.mem.eql(u8, b[52..56], layout.footer_end_magic);
}

/// SHA-256 over file, leaving out the 32 digest bytes that start at
/// digest_offset.
pub fn fileDigest(file: []const u8, digest_offset: usize) [layout.digest_len]u8 {
    var h = Sha256.init(.{});
    h.update(file[0..digest_offset]);
    h.update(file[digest_offset + layout.digest_len ..]);
    var out: [layout.digest_len]u8 = undefined;
    h.final(&out);
    return out;
}

test "footer round trips and carries both magics" {
    const f = Footer{ .stored_len = 1234, .uncompressed_len = 5678, .digest = @splat(0xa5) };
    const b = f.encode();
    try std.testing.expectEqual(@as(usize, 56), b.len);
    try std.testing.expect(hasStartMagic(&b));
    try std.testing.expect(hasEndMagic(&b));
    const d = Footer.decode(&b);
    try std.testing.expectEqual(f.stored_len, d.stored_len);
    try std.testing.expectEqual(f.uncompressed_len, d.uncompressed_len);
    try std.testing.expectEqualSlices(u8, &f.digest, &d.digest);
    var c = b;
    c[0] ^= 1;
    try std.testing.expect(!hasStartMagic(&c));
    try std.testing.expect(hasEndMagic(&c));
}

test "file digest ignores only the digest field" {
    var file: [100]u8 = undefined;
    for (&file, 0..) |*x, i| x.* = @intCast(i);
    const a = fileDigest(&file, 60);
    @memset(file[60..92], 0xff);
    try std.testing.expectEqualSlices(u8, &a, &fileDigest(&file, 60));
    file[3] ^= 1;
    try std.testing.expect(!std.mem.eql(u8, &a, &fileDigest(&file, 60)));
    file[3] ^= 1;
    file[99] ^= 1;
    try std.testing.expect(!std.mem.eql(u8, &a, &fileDigest(&file, 60)));
}
