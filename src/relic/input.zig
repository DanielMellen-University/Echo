//! The program's exact byte identity; traces never carry executable source.

const std = @import("std");

pub const max_source_bytes = 1024 * 1024;
pub const Digest = [std.crypto.hash.sha2.Sha256.digest_length]u8;

pub fn fingerprint(source: []const u8) error{SourceTooLarge}!Digest {
    if (source.len > max_source_bytes) return error.SourceTooLarge;
    var digest: Digest = undefined;
    std.crypto.hash.sha2.Sha256.hash(source, &digest, .{});
    return digest;
}

test "source identity is a byte-exact SHA-256 fingerprint" {
    const a = try fingerprint("abc");
    const hex = std.fmt.bytesToHex(a, .lower);
    try std.testing.expectEqualStrings("ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad", &hex);
    const b = try fingerprint("abc\r\n");
    const c = try fingerprint("abc\n");
    try std.testing.expect(!std.mem.eql(u8, &b, &c));
}
