//! Raw DEFLATE (RFC 1951) compression for format 2.0 traces, built on the
//! standard library flate implementation. Output depends only on the input
//! bytes, so Linux and Windows write the same trace.

const std = @import("std");
const Allocator = std.mem.Allocator;
const flate = std.compress.flate;

pub const CompressError = Allocator.Error;

pub const DecompressError = Allocator.Error || error{
    /// The stream is not valid DEFLATE, ends early, or does not match the
    /// expected length.
    BadStream,
    /// The stream expands past the expected length.
    TooLarge,
};

/// Compresses input and returns the raw DEFLATE stream. The caller owns it.
pub fn compress(gpa: Allocator, input: []const u8) CompressError![]u8 {
    var out: std.Io.Writer.Allocating = try .initCapacity(gpa, 64);
    defer out.deinit();
    const buf = try gpa.alloc(u8, flate.max_window_len);
    defer gpa.free(buf);
    var c = flate.Compress.init(&out.writer, buf, .raw, .default) catch return error.OutOfMemory;
    c.writer.writeAll(input) catch return error.OutOfMemory;
    c.finish() catch return error.OutOfMemory;
    return out.toOwnedSlice();
}

/// Decompresses a raw DEFLATE stream that must expand to exactly
/// expected_len bytes and use up the whole input. The caller owns the result.
pub fn decompress(gpa: Allocator, input: []const u8, expected_len: usize) DecompressError![]u8 {
    const buf = try gpa.alloc(u8, flate.max_window_len);
    defer gpa.free(buf);
    var in: std.Io.Reader = .fixed(input);
    var d = flate.Decompress.init(&in, .raw, buf);
    const plain = d.reader.allocRemaining(gpa, .limited(expected_len)) catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        error.StreamTooLong => return error.TooLarge,
        else => return error.BadStream,
    };
    errdefer gpa.free(plain);
    if (plain.len != expected_len) return error.BadStream;
    // Every input byte must belong to the stream.
    if (in.seek != in.end) return error.BadStream;
    return plain;
}

test "deflate round trips and shrinks repetitive input" {
    const gpa = std.testing.allocator;
    var input: std.ArrayList(u8) = .empty;
    defer input.deinit(gpa);
    for (0..500) |_| try input.appendSlice(gpa, "checkpoint digest checkpoint digest ");
    const packed_bytes = try compress(gpa, input.items);
    defer gpa.free(packed_bytes);
    try std.testing.expect(packed_bytes.len * 4 < input.items.len);
    const plain = try decompress(gpa, packed_bytes, input.items.len);
    defer gpa.free(plain);
    try std.testing.expectEqualSlices(u8, input.items, plain);
}

test "deflate is deterministic and handles empty input" {
    const gpa = std.testing.allocator;
    const a = try compress(gpa, "");
    defer gpa.free(a);
    const b = try compress(gpa, "");
    defer gpa.free(b);
    try std.testing.expectEqualSlices(u8, a, b);
    const plain = try decompress(gpa, a, 0);
    defer gpa.free(plain);
    try std.testing.expectEqual(@as(usize, 0), plain.len);

    const c1 = try compress(gpa, "abcabcabc");
    defer gpa.free(c1);
    const c2 = try compress(gpa, "abcabcabc");
    defer gpa.free(c2);
    try std.testing.expectEqualSlices(u8, c1, c2);
}

test "decompress rejects wrong lengths, damage, and trailing bytes" {
    const gpa = std.testing.allocator;
    const packed_bytes = try compress(gpa, "some bytes to compress, some bytes to compress");
    defer gpa.free(packed_bytes);
    try std.testing.expectError(error.TooLarge, decompress(gpa, packed_bytes, 10));
    try std.testing.expectError(error.BadStream, decompress(gpa, packed_bytes, 1000));
    try std.testing.expectError(error.BadStream, decompress(gpa, packed_bytes[0 .. packed_bytes.len - 1], 46));
    const extra = try std.mem.concat(gpa, u8, &.{ packed_bytes, "zz" });
    defer gpa.free(extra);
    try std.testing.expectError(error.BadStream, decompress(gpa, extra, 46));
}
