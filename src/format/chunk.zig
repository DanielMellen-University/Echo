//! Chunk framing: a 32 byte header, the payload, a CRC-32C over the header and
//! payload, and the end marker.

const std = @import("std");
const bytes = @import("bytes.zig");
const layout = @import("layout.zig");
const crc32c = @import("../crc32c.zig");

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

/// The CRC stored after a chunk: CRC-32C over the header bytes and payload.
pub fn checksum(header_bytes: *const [layout.chunk_header_len]u8, payload: []const u8) u32 {
    return crc32c.checksumParts(&.{ header_bytes, payload });
}

/// Appends one framed chunk to out. The header's payload length must match.
pub fn append(gpa: std.mem.Allocator, out: *std.ArrayList(u8), header: ChunkHeader, payload: []const u8) std.mem.Allocator.Error!void {
    std.debug.assert(header.payload_len == payload.len);
    const hb = header.encode();
    var crc: [4]u8 = undefined;
    bytes.writeU32(&crc, 0, checksum(&hb, payload));
    try out.ensureUnusedCapacity(gpa, layout.chunk_overhead + payload.len);
    out.appendSliceAssumeCapacity(&hb);
    out.appendSliceAssumeCapacity(payload);
    out.appendSliceAssumeCapacity(&crc);
    out.appendSliceAssumeCapacity(layout.end_marker);
}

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

test "append frames the minimal fixture terminal chunk" {
    const gpa = std.testing.allocator;
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(gpa);
    const payload: [44]u8 = @splat(0);
    try append(gpa, &out, .{ .chunk_type = .terminal, .sequence = 0, .payload_len = 44, .first_tick = 0, .event_count = 0 }, &payload);
    try std.testing.expectEqual(@as(usize, 84), out.items.len);
    // CRC 0x044aeb9d from fixtures/minimal-closed.json, then the end marker.
    try std.testing.expectEqualSlices(u8, &.{ 0x9d, 0xeb, 0x4a, 0x04 }, out.items[76..80]);
    try std.testing.expectEqualSlices(u8, "EHCE", out.items[80..84]);
}
