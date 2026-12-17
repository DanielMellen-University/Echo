//! Sizes, magic values, and limits of the Echo v1 trace format. See DESIGN.md.

const std = @import("std");

pub const format_major: u16 = 1;
pub const format_minor: u16 = 0;

pub const file_magic = "ECHO";
pub const chunk_magic = "ECHC";
pub const end_marker = "EHCE";

pub const file_header_len = 36;
pub const chunk_header_len = 32;
/// CRC-32C and end marker after the payload.
pub const chunk_trailer_len = 8;
pub const chunk_overhead = chunk_header_len + chunk_trailer_len;
/// Largest chunk payload a reader accepts. Checked before allocating or slicing.
pub const max_chunk_payload: u32 = 16 * 1024 * 1024;

/// Length field, class, flags, reserved, tick, ordinal, payload length.
pub const event_header_len = 24;
/// Bytes of an event body before its payload. The body length field counts
/// these plus the payload.
pub const event_body_fixed = event_header_len - 4;

pub const terminal_payload_len = 44;

test "layout sizes add up" {
    try std.testing.expectEqual(4, file_magic.len);
    try std.testing.expectEqual(40, chunk_overhead);
    try std.testing.expectEqual(20, event_body_fixed);
    // The smallest complete trace is a header and an empty terminal chunk.
    try std.testing.expectEqual(120, file_header_len + chunk_overhead + terminal_payload_len);
}
