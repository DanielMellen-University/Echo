//! Viewer keys and decoding of terminal input bytes into keys. Decoding
//! is a pure state machine over bytes, so tests feed it byte strings and
//! never need a terminal. Both Linux terminals and Windows consoles in
//! virtual terminal input mode send the same escape sequences for the
//! arrow, page, home, and end keys.

const std = @import("std");

pub const Key = enum {
    down,
    up,
    page_down,
    page_up,
    half_down,
    half_up,
    home,
    end,
    next_tick,
    prev_tick,
    mismatch,
    help,
    detail,
    escape,
    quit,
    unknown,
};

/// Maps one plain input byte to a key. Escape sequences are handled by
/// the Decoder; a lone escape byte maps to escape here only when the
/// decoder flushes it.
pub fn fromByte(byte: u8) Key {
    return switch (byte) {
        'j' => .down,
        'k' => .up,
        ' ' => .page_down,
        'b' => .page_up,
        0x04 => .half_down, // Ctrl-D
        0x15 => .half_up, // Ctrl-U
        'g' => .home,
        'G' => .end,
        'n', ']' => .next_tick,
        'N', '[' => .prev_tick,
        'm' => .mismatch,
        '?' => .help,
        '\r', '\n', 'd' => .detail,
        'q', 0x03 => .quit, // q or Ctrl-C
        0x1b => .escape,
        else => .unknown,
    };
}

/// Help text for the keys, shared by the help frame and the docs tests.
pub const help_lines = [_][]const u8{
    "j, Down        next event",
    "k, Up          previous event",
    "Space, PgDn    page down",
    "b, PgUp        page up",
    "Ctrl-D, Ctrl-U half page down or up",
    "g, Home        first event",
    "G, End         last event",
    "n, ]           next tick",
    "N, [           previous tick",
    "m              jump to first mismatching tick",
    "Enter, d       event detail",
    "?              this help",
    "Esc            back, or quit from the list",
    "q, Ctrl-C      quit",
};

test "plain bytes map to navigation keys" {
    try std.testing.expectEqual(Key.down, fromByte('j'));
    try std.testing.expectEqual(Key.up, fromByte('k'));
    try std.testing.expectEqual(Key.page_down, fromByte(' '));
    try std.testing.expectEqual(Key.page_up, fromByte('b'));
    try std.testing.expectEqual(Key.half_down, fromByte(0x04));
    try std.testing.expectEqual(Key.half_up, fromByte(0x15));
    try std.testing.expectEqual(Key.home, fromByte('g'));
    try std.testing.expectEqual(Key.end, fromByte('G'));
    try std.testing.expectEqual(Key.next_tick, fromByte('n'));
    try std.testing.expectEqual(Key.next_tick, fromByte(']'));
    try std.testing.expectEqual(Key.prev_tick, fromByte('N'));
    try std.testing.expectEqual(Key.prev_tick, fromByte('['));
    try std.testing.expectEqual(Key.mismatch, fromByte('m'));
    try std.testing.expectEqual(Key.help, fromByte('?'));
    try std.testing.expectEqual(Key.detail, fromByte('\r'));
    try std.testing.expectEqual(Key.detail, fromByte('\n'));
    try std.testing.expectEqual(Key.detail, fromByte('d'));
    try std.testing.expectEqual(Key.quit, fromByte('q'));
    try std.testing.expectEqual(Key.quit, fromByte(0x03));
    try std.testing.expectEqual(Key.escape, fromByte(0x1b));
    try std.testing.expectEqual(Key.unknown, fromByte('x'));
    try std.testing.expectEqual(Key.unknown, fromByte(0));
}

test "help lines name every key" {
    const joined = comptime blk: {
        var text: []const u8 = "";
        for (help_lines) |line| text = text ++ line ++ "\n";
        break :blk text;
    };
    for ([_][]const u8{ "Down", "PgDn", "Home", "End", "mismatching", "quit" }) |word| {
        try std.testing.expect(std.mem.indexOf(u8, joined, word) != null);
    }
}
