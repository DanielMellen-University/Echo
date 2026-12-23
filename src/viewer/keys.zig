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
        'j', 0x0e => .down, // j or Ctrl-N
        'k', 0x10 => .up, // k or Ctrl-P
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
    "j, Down, Ctrl-N next event",
    "k, Up, Ctrl-P  previous event",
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
    try std.testing.expectEqual(Key.down, fromByte(0x0e));
    try std.testing.expectEqual(Key.up, fromByte(0x10));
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

/// Decodes terminal input bytes into keys. Plain bytes map through
/// fromByte. Escape sequences for the arrow, page, home, and end keys
/// are recognized in both CSI form (ESC [ A) and SS3 form (ESC O A),
/// which is what Linux terminals and Windows virtual terminal input
/// send. A sequence split across two reads stays pending until the
/// rest arrives. A lone escape byte stays pending until flushEscape,
/// so the caller decides when an escape is a key of its own.
pub const Decoder = struct {
    queue: [64]Key = undefined,
    head: usize = 0,
    count: usize = 0,
    pending: enum { none, esc, csi, ss3 } = .none,
    params: [16]u8 = undefined,
    params_len: usize = 0,

    pub fn feed(self: *Decoder, bytes: []const u8) void {
        for (bytes) |byte| self.feedByte(byte);
    }

    pub fn next(self: *Decoder) ?Key {
        if (self.count == 0) return null;
        const key = self.queue[self.head];
        self.head = (self.head + 1) % self.queue.len;
        self.count -= 1;
        return key;
    }

    /// True while an escape sequence is incomplete.
    pub fn hasPending(self: Decoder) bool {
        return self.pending != .none;
    }

    /// Turns a pending lone escape into the escape key. An incomplete
    /// CSI or SS3 sequence is left pending for its remaining bytes.
    pub fn flushEscape(self: *Decoder) void {
        if (self.pending == .esc) {
            self.pending = .none;
            self.push(.escape);
        }
    }

    fn push(self: *Decoder, key: Key) void {
        if (self.count == self.queue.len) return;
        self.queue[(self.head + self.count) % self.queue.len] = key;
        self.count += 1;
    }

    fn feedByte(self: *Decoder, byte: u8) void {
        switch (self.pending) {
            .none => {
                if (byte == 0x1b) {
                    self.pending = .esc;
                } else {
                    self.push(fromByte(byte));
                }
            },
            .esc => switch (byte) {
                '[' => {
                    self.pending = .csi;
                    self.params_len = 0;
                },
                'O' => self.pending = .ss3,
                else => {
                    self.pending = .none;
                    self.push(.escape);
                    self.feedByte(byte);
                },
            },
            .ss3 => {
                self.pending = .none;
                self.push(finalKey(byte));
            },
            .csi => {
                if (byte >= 0x40 and byte <= 0x7e) {
                    self.pending = .none;
                    self.push(self.csiKey(byte));
                } else if (self.params_len < self.params.len) {
                    self.params[self.params_len] = byte;
                    self.params_len += 1;
                }
            },
        }
    }

    fn csiKey(self: *Decoder, final: u8) Key {
        if (final == '~') {
            const code = self.firstParam() orelse return .unknown;
            return switch (code) {
                1, 7 => .home,
                4, 8 => .end,
                5 => .page_up,
                6 => .page_down,
                else => .unknown,
            };
        }
        return finalKey(final);
    }

    fn firstParam(self: *Decoder) ?u32 {
        var value: u32 = 0;
        var seen = false;
        for (self.params[0..self.params_len]) |byte| {
            if (byte == ';') break;
            if (byte < '0' or byte > '9') return null;
            seen = true;
            value = value * 10 + (byte - '0');
            if (value > 9999) return null;
        }
        return if (seen) value else null;
    }
};

/// Maps the final byte of a CSI or SS3 sequence to a key. Modifiers in
/// the parameters are ignored, so Ctrl-Up still moves up.
fn finalKey(final: u8) Key {
    return switch (final) {
        'A' => .up,
        'B' => .down,
        'C' => .next_tick,
        'D' => .prev_tick,
        'H' => .home,
        'F' => .end,
        else => .unknown,
    };
}

/// Feeds bytes and collects the decoded keys for tests.
fn decodeAll(bytes: []const u8, out: []Key) []Key {
    var decoder = Decoder{};
    decoder.feed(bytes);
    decoder.flushEscape();
    var n: usize = 0;
    while (decoder.next()) |key| {
        out[n] = key;
        n += 1;
    }
    return out[0..n];
}

test "decoder reads plain keys in order" {
    var buf: [8]Key = undefined;
    const got = decodeAll("jjkq", &buf);
    try std.testing.expectEqualSlices(Key, &.{ .down, .down, .up, .quit }, got);
}

test "decoder reads CSI arrow, home, and end keys" {
    var buf: [8]Key = undefined;
    const got = decodeAll("\x1b[A\x1b[B\x1b[C\x1b[D\x1b[H\x1b[F", &buf);
    try std.testing.expectEqualSlices(Key, &.{ .up, .down, .next_tick, .prev_tick, .home, .end }, got);
}

test "decoder reads CSI page, home, and end tilde keys" {
    var buf: [8]Key = undefined;
    const got = decodeAll("\x1b[5~\x1b[6~\x1b[1~\x1b[4~\x1b[7~\x1b[8~", &buf);
    try std.testing.expectEqualSlices(Key, &.{ .page_up, .page_down, .home, .end, .home, .end }, got);
}

test "decoder reads SS3 keys and ignores modifiers" {
    var buf: [8]Key = undefined;
    const got = decodeAll("\x1bOA\x1bOB\x1b[1;5A\x1b[6;2~", &buf);
    try std.testing.expectEqualSlices(Key, &.{ .up, .down, .up, .page_down }, got);
}

test "decoder keeps a split sequence pending until it completes" {
    var decoder = Decoder{};
    decoder.feed("\x1b[");
    try std.testing.expect(decoder.hasPending());
    try std.testing.expect(decoder.next() == null);
    decoder.feed("6");
    try std.testing.expect(decoder.next() == null);
    decoder.feed("~j");
    try std.testing.expect(!decoder.hasPending());
    try std.testing.expectEqual(Key.page_down, decoder.next().?);
    try std.testing.expectEqual(Key.down, decoder.next().?);
    try std.testing.expect(decoder.next() == null);
}

test "a lone escape flushes as the escape key" {
    var decoder = Decoder{};
    decoder.feed("\x1b");
    try std.testing.expect(decoder.next() == null);
    decoder.flushEscape();
    try std.testing.expectEqual(Key.escape, decoder.next().?);
}

test "escape before a plain byte yields escape then that key" {
    var buf: [8]Key = undefined;
    const got = decodeAll("\x1bj", &buf);
    try std.testing.expectEqualSlices(Key, &.{ .escape, .down }, got);
}

test "unknown sequences decode as one unknown key" {
    var buf: [8]Key = undefined;
    const got = decodeAll("\x1b[Z\x1b[3~\x1bOPx", &buf);
    try std.testing.expectEqualSlices(Key, &.{ .unknown, .unknown, .unknown, .unknown }, got);
}
