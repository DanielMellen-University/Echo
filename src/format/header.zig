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
