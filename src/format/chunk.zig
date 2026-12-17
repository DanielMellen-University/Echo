//! Chunk framing: a 32 byte header, the payload, a CRC-32C over the header and
//! payload, and the end marker.

const std = @import("std");
const bytes = @import("bytes.zig");
const layout = @import("layout.zig");

pub const ChunkType = enum(u16) {
    events = 1,
    terminal = 2,
    _,
};

pub const ChunkHeader = struct {
    chunk_type: ChunkType,
    flags: u16 = 0,
    sequence: u32,
    payload_len: u32,
    /// Tick of the first event, or the final tick for the terminal chunk.
    first_tick: u64,
    /// Events in the payload, 0 for the terminal chunk.
    event_count: u32,

    pub fn encode(self: ChunkHeader) [layout.chunk_header_len]u8 {
        var b: [layout.chunk_header_len]u8 = @splat(0);
        @memcpy(b[0..4], layout.chunk_magic);
        bytes.writeU16(&b, 4, @backingInt(self.chunk_type));
        bytes.writeU16(&b, 6, self.flags);
        bytes.writeU32(&b, 8, self.sequence);
        bytes.writeU32(&b, 12, self.payload_len);
        bytes.writeU64(&b, 16, self.first_tick);
        bytes.writeU32(&b, 24, self.event_count);
        return b;
    }

    /// Decodes a chunk header. Only the magic is checked here. Length limits,
    /// sequence, and type are the reader's job, since they need context.
    pub fn decode(b: *const [layout.chunk_header_len]u8) error{BadChunkMagic}!ChunkHeader {
        if (!std.mem.eql(u8, b[0..4], layout.chunk_magic)) return error.BadChunkMagic;
        return .{
            .chunk_type = @fromBackingInt(@intCast(bytes.readU16(b, 4))),
            .flags = bytes.readU16(b, 6),
            .sequence = bytes.readU32(b, 8),
            .payload_len = bytes.readU32(b, 12),
            .first_tick = bytes.readU64(b, 16),
            .event_count = bytes.readU32(b, 24),
        };
    }
};

test "encode lays out the terminal chunk header of the minimal fixture" {
    const h = ChunkHeader{ .chunk_type = .terminal, .sequence = 0, .payload_len = 44, .first_tick = 0, .event_count = 0 };
    const b = h.encode();
    try std.testing.expectEqualSlices(u8, "ECHC", b[0..4]);
    try std.testing.expectEqualSlices(u8, &.{ 0x02, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x2c, 0x00, 0x00, 0x00 }, b[4..16]);
}

test "decode round trips encode and keeps unknown chunk types" {
    const h = ChunkHeader{ .chunk_type = @fromBackingInt(@intCast(9)), .sequence = 70000, .payload_len = 1234, .first_tick = 1 << 40, .event_count = 5 };
    try std.testing.expectEqual(h, try ChunkHeader.decode(&h.encode()));
}

test "decode rejects a bad chunk magic" {
    var b = (ChunkHeader{ .chunk_type = .events, .sequence = 0, .payload_len = 0, .first_tick = 0, .event_count = 0 }).encode();
    b[0] = 'X';
    try std.testing.expectError(error.BadChunkMagic, ChunkHeader.decode(&b));
}
