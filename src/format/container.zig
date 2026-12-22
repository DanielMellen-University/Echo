//! Writes format 2.0 traces: a 36 byte file header, the deflate compressed
//! chunk stream of a format 1.0 trace, and a footer with the whole file
//! SHA-256 digest.

const std = @import("std");
const Allocator = std.mem.Allocator;
const bytes = @import("bytes.zig");
const layout = @import("layout.zig");
const deflate = @import("deflate.zig");
const footer = @import("footer.zig");
const reader = @import("reader.zig");

pub const Error = Allocator.Error || error{
    /// The input is not a complete format 1.0 trace.
    NotV1Trace,
};

/// Wraps a complete format 1.0 trace as a format 2.0 trace. The caller owns
/// the returned bytes.
pub fn encodeV2(gpa: Allocator, v1: []const u8) Error![]u8 {
    var t = try reader.read(gpa, v1);
    defer t.deinit(gpa);
    if (t.status != .complete or t.header.?.major != layout.format_major) return error.NotV1Trace;
    const header_len = t.header_len;
    const chunks = v1[header_len..];

    const stored = try deflate.compress(gpa, chunks);
    defer gpa.free(stored);

    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    try out.appendSlice(gpa, v1[0..header_len]);
    bytes.writeU16(out.items, 4, layout.format_v2_major);
    bytes.writeU16(out.items, 6, 0);
    bytes.writeU16(out.items, 10, t.header.?.flags | layout.flag_v2_container);
    // Bytes past offset 36 of a longer header stay as they are. The reserved
    // field at offset 26 names the compression and the digest.
    if (header_len >= 28) {
        bytes.writeU16(out.items, 26, layout.compression_deflate);
    }
    try out.appendSlice(gpa, stored);

    var f = footer.Footer{
        .stored_len = stored.len,
        .uncompressed_len = chunks.len,
        .digest = @splat(0),
    };
    try out.appendSlice(gpa, &f.encode());
    const digest_offset = out.items.len - layout.footer_len + layout.footer_digest_offset;
    f.digest = footer.fileDigest(out.items, digest_offset);
    @memcpy(out.items[digest_offset..][0..layout.digest_len], &f.digest);
    return out.toOwnedSlice(gpa);
}

test "a format 2.0 trace has the v2 header, a compressed body, and a footer" {
    const gpa = std.testing.allocator;
    const v1 = try std.Io.Dir.cwd().readFileAlloc(std.testing.io, "fixtures/seeded-jobqueue.echo", gpa, .limited(1 << 20));
    defer gpa.free(v1);
    const v2 = try encodeV2(gpa, v1);
    defer gpa.free(v2);
    try std.testing.expectEqual(@as(u16, 2), bytes.readU16(v2, 4));
    try std.testing.expectEqual(layout.flag_v2_container, bytes.readU16(v2, 10) & layout.flag_v2_container);
    try std.testing.expectEqualSlices(u8, layout.footer_start_magic, v2[v2.len - 56 ..][0..4]);
    try std.testing.expectEqualSlices(u8, layout.footer_end_magic, v2[v2.len - 4 ..]);
    try std.testing.expectEqual(v1.len - 36, bytes.readU64(v2, v2.len - 56 + 12));
    try std.testing.expect(v2.len < v1.len);
    const again = try encodeV2(gpa, v1);
    defer gpa.free(again);
    try std.testing.expectEqualSlices(u8, v2, again);
}

test "only complete format 1.0 traces can be wrapped" {
    const gpa = std.testing.allocator;
    const cut = try std.Io.Dir.cwd().readFileAlloc(std.testing.io, "fixtures/truncated-payload.echo", gpa, .limited(1 << 20));
    defer gpa.free(cut);
    try std.testing.expectError(error.NotV1Trace, encodeV2(gpa, cut));
}
