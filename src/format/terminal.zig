//! The terminal record, the 44 byte payload of the last chunk. It proves the
//! writer finished and carries the counts a reader checks.

const std = @import("std");
const bytes = @import("bytes.zig");
const layout = @import("layout.zig");

pub const Terminal = struct {
    event_chunk_count: u64 = 0,
    /// Includes skipped optional events.
    event_count: u64 = 0,
    input_count: u64 = 0,
    observation_count: u64 = 0,
    checkpoint_count: u64 = 0,
    /// 0 means completed.
    status: u8 = 0,

    pub fn encode(self: Terminal) [layout.terminal_payload_len]u8 {
        var b: [layout.terminal_payload_len]u8 = @splat(0);
        bytes.writeU64(&b, 0, self.event_chunk_count);
        bytes.writeU64(&b, 8, self.event_count);
        bytes.writeU64(&b, 16, self.input_count);
        bytes.writeU64(&b, 24, self.observation_count);
        bytes.writeU64(&b, 32, self.checkpoint_count);
        b[40] = self.status;
        return b;
    }

    /// Decodes a terminal payload. Reserved bytes are ignored. Whether the
    /// counts agree with the trace is the reader's check.
    pub fn decode(payload: []const u8) error{BadTerminal}!Terminal {
        if (payload.len != layout.terminal_payload_len) return error.BadTerminal;
        return .{
            .event_chunk_count = bytes.readU64(payload, 0),
            .event_count = bytes.readU64(payload, 8),
            .input_count = bytes.readU64(payload, 16),
            .observation_count = bytes.readU64(payload, 24),
            .checkpoint_count = bytes.readU64(payload, 32),
            .status = payload[40],
        };
    }
};

test "encode places counts and status" {
    const t = Terminal{ .event_chunk_count = 5, .event_count = 32, .input_count = 8, .observation_count = 11, .checkpoint_count = 12 };
    const b = t.encode();
    try std.testing.expectEqual(@as(u64, 5), bytes.readU64(&b, 0));
    try std.testing.expectEqual(@as(u64, 32), bytes.readU64(&b, 8));
    try std.testing.expectEqual(@as(u64, 12), bytes.readU64(&b, 32));
    try std.testing.expectEqualSlices(u8, &.{ 0, 0, 0, 0 }, b[40..44]);
}

test "decode round trips encode" {
    const t = Terminal{ .event_chunk_count = 1, .event_count = 2, .input_count = 3, .observation_count = 4, .checkpoint_count = 5, .status = 1 };
    try std.testing.expectEqual(t, try Terminal.decode(&t.encode()));
}

test "decode rejects a payload that is not 44 bytes" {
    const b = (Terminal{}).encode();
    try std.testing.expectError(error.BadTerminal, Terminal.decode(b[0..43]));
    const long: [45]u8 = @splat(0);
    try std.testing.expectError(error.BadTerminal, Terminal.decode(&long));
}
