//! The 36 byte file header at the start of every trace.

const std = @import("std");
const bytes = @import("bytes.zig");
const layout = @import("layout.zig");

pub const FileHeader = struct {
    major: u16 = layout.format_major,
    minor: u16 = layout.format_minor,
    flags: u16 = 0,
    /// 1 for the job queue demo, 0 for none.
    producer_id: u32 = 0,
    producer_version: u32 = 1,
    /// 1 for the job queue state, 0 for none.
    schema_id: u16 = 0,
    schema_version: u16 = 1,
    /// 1 means one simulation step.
    tick_unit: u16 = 1,
    seed: u64 = 0,

    /// Encodes the v1 header. A writer always emits the 36 byte form.
    pub fn encode(self: FileHeader) [layout.file_header_len]u8 {
        var b: [layout.file_header_len]u8 = @splat(0);
        @memcpy(b[0..4], layout.file_magic);
        bytes.writeU16(&b, 4, self.major);
        bytes.writeU16(&b, 6, self.minor);
        bytes.writeU16(&b, 8, layout.file_header_len);
        bytes.writeU16(&b, 10, self.flags);
        bytes.writeU32(&b, 12, self.producer_id);
        bytes.writeU32(&b, 16, self.producer_version);
        bytes.writeU16(&b, 20, self.schema_id);
        bytes.writeU16(&b, 22, self.schema_version);
        bytes.writeU16(&b, 24, self.tick_unit);
        bytes.writeU64(&b, 28, self.seed);
        return b;
    }

    pub const DecodeError = error{
        /// Fewer than 36 bytes.
        ShortFileHeader,
        /// Header length field below 36 or past the end of the data.
        BadHeaderLength,
        BadMagic,
        UnsupportedMajor,
    };

    pub const Decoded = struct {
        header: FileHeader,
        /// Where the first chunk starts.
        len: u16,
    };

    /// Decodes the header at the start of data. Checks run in a fixed order:
    /// length, magic, major version, then the header length field.
    pub fn decode(data: []const u8) DecodeError!Decoded {
        return decodePrefix(data, data.len);
    }

    /// Reads fixed header fields while checking an extended header against
    /// the source length, without requiring its uninterpreted bytes in RAM.
    pub fn decodePrefix(data: []const u8, total_len: usize) DecodeError!Decoded {
        if (data.len < layout.file_header_len or total_len < layout.file_header_len) return error.ShortFileHeader;
        if (!std.mem.eql(u8, data[0..4], layout.file_magic)) return error.BadMagic;
        const major = bytes.readU16(data, 4);
        if (major != layout.format_major) return error.UnsupportedMajor;
        const len = bytes.readU16(data, 8);
        if (len < layout.file_header_len or len > total_len) return error.BadHeaderLength;
        return .{
            .len = len,
            .header = .{
                .major = major,
                .minor = bytes.readU16(data, 6),
                .flags = bytes.readU16(data, 10),
                .producer_id = bytes.readU32(data, 12),
                .producer_version = bytes.readU32(data, 16),
                .schema_id = bytes.readU16(data, 20),
                .schema_version = bytes.readU16(data, 22),
                .tick_unit = bytes.readU16(data, 24),
                .seed = bytes.readU64(data, 28),
            },
        };
    }
};

test "encode matches the minimal fixture header" {
    // First 36 bytes of fixtures/minimal-closed.echo.
    const want = [_]u8{
        0x45, 0x43, 0x48, 0x4f, 0x01, 0x00, 0x00, 0x00, 0x24, 0x00, 0x00, 0x00,
        0x00, 0x00, 0x00, 0x00, 0x01, 0x00, 0x00, 0x00, 0x00, 0x00, 0x01, 0x00,
        0x01, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00,
    };
    const got = (FileHeader{}).encode();
    try std.testing.expectEqualSlices(u8, &want, &got);
}

test "encode places the seed and ids" {
    const h = FileHeader{ .producer_id = 1, .schema_id = 1, .seed = 6 };
    const b = h.encode();
    try std.testing.expectEqual(@as(u32, 1), bytes.readU32(&b, 12));
    try std.testing.expectEqual(@as(u16, 1), bytes.readU16(&b, 20));
    try std.testing.expectEqual(@as(u64, 6), bytes.readU64(&b, 28));
}

test "decode round trips encode" {
    const h = FileHeader{ .producer_id = 7, .producer_version = 3, .schema_id = 9, .schema_version = 2, .seed = 0xfedcba9876543210 };
    const d = try FileHeader.decode(&h.encode());
    try std.testing.expectEqual(h, d.header);
    try std.testing.expectEqual(@as(u16, 36), d.len);
}

test "decode rejects short, foreign, and future major headers" {
    var b = (FileHeader{}).encode();
    try std.testing.expectError(error.ShortFileHeader, FileHeader.decode(b[0..35]));
    try std.testing.expectError(error.ShortFileHeader, FileHeader.decode(""));
    b[3] = 'X';
    try std.testing.expectError(error.BadMagic, FileHeader.decode(&b));
    b[3] = 'O';
    bytes.writeU16(&b, 4, 2);
    try std.testing.expectError(error.UnsupportedMajor, FileHeader.decode(&b));
    bytes.writeU16(&b, 4, 0);
    try std.testing.expectError(error.UnsupportedMajor, FileHeader.decode(&b));
}

test "decode rejects a header length below 36 or past the data" {
    var b = (FileHeader{}).encode();
    bytes.writeU16(&b, 8, 35);
    try std.testing.expectError(error.BadHeaderLength, FileHeader.decode(&b));
    bytes.writeU16(&b, 8, 37);
    try std.testing.expectError(error.BadHeaderLength, FileHeader.decode(&b));
}

test "decode accepts a higher minor version and skips extra header bytes" {
    var b: [40]u8 = @splat(0xee);
    const base = (FileHeader{ .minor = 3, .seed = 42 }).encode();
    @memcpy(b[0..36], &base);
    bytes.writeU16(&b, 8, 40);
    const d = try FileHeader.decode(&b);
    try std.testing.expectEqual(@as(u16, 3), d.header.minor);
    try std.testing.expectEqual(@as(u64, 42), d.header.seed);
    try std.testing.expectEqual(@as(u16, 40), d.len);
}

test "decodePrefix checks a longer header without borrowing its extension" {
    var prefix = (FileHeader{ .seed = 9 }).encode();
    bytes.writeU16(&prefix, 8, 65535);
    const decoded = try FileHeader.decodePrefix(&prefix, 65535);
    try std.testing.expectEqual(@as(u16, 65535), decoded.len);
    try std.testing.expectEqual(@as(u64, 9), decoded.header.seed);
    try std.testing.expectError(error.BadHeaderLength, FileHeader.decodePrefix(&prefix, 65534));
    try std.testing.expectError(error.ShortFileHeader, FileHeader.decodePrefix(prefix[0..35], 65535));
}
