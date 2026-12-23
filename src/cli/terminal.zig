//! Raw terminal mode for the interactive viewer, on Linux and Windows.
//! Entering raw mode turns off echo and line editing so each keypress
//! arrives as bytes at once, and turns on virtual terminal sequences
//! on Windows so arrow keys and styling match Linux. The saved mode is
//! restored when the viewer exits, on every path.

const std = @import("std");
const builtin = @import("builtin");
const Io = std.Io;

pub const Size = struct {
    cols: usize = 80,
    rows: usize = 24,
};

/// True when both stdin and stdout are terminals, so the interactive
/// viewer can read keys and draw frames. Any doubt means static.
pub fn isInteractive(io: Io) bool {
    const in_tty = Io.File.stdin().isTty(io) catch return false;
    const out_tty = Io.File.stdout().isTty(io) catch return false;
    return in_tty and out_tty;
}

/// Current terminal size, or 80 by 24 when it cannot be read.
pub fn size(io: Io) Size {
    switch (builtin.os.tag) {
        .windows => {
            var info = std.os.windows.CONSOLE.USER_IO.GET_SCREEN_BUFFER_INFO;
            const status = info.operate(io, Io.File.stdout()) catch return .{};
            if (status != .SUCCESS) return .{};
            const window = info.Data.dwWindowSize;
            if (window.X <= 0 or window.Y <= 0) return .{};
            return .{ .cols = @intCast(window.X), .rows = @intCast(window.Y) };
        },
        .linux => {
            var winsize: std.posix.winsize = undefined;
            const rc = std.os.linux.ioctl(
                std.posix.STDOUT_FILENO,
                std.os.linux.T.IOCGWINSZ,
                @intFromPtr(&winsize),
            );
            if (std.os.linux.errno(rc) != .SUCCESS) return .{};
            if (winsize.col == 0 or winsize.row == 0) return .{};
            return .{ .cols = winsize.col, .rows = winsize.row };
        },
        else => return .{},
    }
}

// Windows console mode flags. The standard library names only the
// virtual terminal processing flag, so the input flags are spelled
// out here with their documented values.
const enable_processed_input: u32 = 0x0001;
const enable_line_input: u32 = 0x0002;
const enable_echo_input: u32 = 0x0004;
const enable_window_input: u32 = 0x0008;
const enable_mouse_input: u32 = 0x0010;
const enable_quick_edit_mode: u32 = 0x0040;
const enable_extended_flags: u32 = 0x0080;
const enable_virtual_terminal_input: u32 = 0x0200;
const enable_virtual_terminal_processing: u32 = 0x0004;

/// Console input mode for raw key reading: no line editing, echo, or
/// processed Ctrl-C, and virtual terminal input so special keys arrive
/// as the same escape sequences a Linux terminal sends.
pub fn windowsRawInputMode(mode: u32) u32 {
    const cleared = enable_processed_input | enable_line_input |
        enable_echo_input | enable_window_input | enable_mouse_input |
        enable_quick_edit_mode;
    return (mode & ~cleared) | enable_extended_flags | enable_virtual_terminal_input;
}

/// Console output mode for the viewer: virtual terminal processing so
/// ANSI styling and cursor movement work.
pub fn windowsRawOutputMode(mode: u32) u32 {
    return mode | enable_virtual_terminal_processing;
}

/// Termios for raw key reading on Linux: no echo, canonical mode,
/// signals, or input and output translation, one byte at a time.
pub fn linuxRawTermios(saved: std.posix.termios) std.posix.termios {
    var raw = saved;
    raw.lflag.ECHO = false;
    raw.lflag.ICANON = false;
    raw.lflag.ISIG = false;
    raw.lflag.IEXTEN = false;
    raw.iflag.ICRNL = false;
    raw.iflag.IXON = false;
    raw.oflag.OPOST = false;
    raw.cc[@backingInt(std.posix.V.MIN)] = 1;
    raw.cc[@backingInt(std.posix.V.TIME)] = 0;
    return raw;
}

const Saved = switch (builtin.os.tag) {
    .windows => struct { input: u32, output: u32 },
    .linux => std.posix.termios,
    else => void,
};

pub const RawMode = struct {
    saved: Saved,
    active: bool = true,

    pub const EnterError = error{NotTerminal} || Io.Cancelable;

    /// Puts stdin (and stdout on Windows) into raw mode. Fails with
    /// NotTerminal when the console mode cannot be read or set, so the
    /// caller can fall back to the static listing.
    pub fn enter(io: Io) EnterError!RawMode {
        switch (builtin.os.tag) {
            .windows => {
                const input = try consoleMode(io, Io.File.stdin());
                const output = try consoleMode(io, Io.File.stdout());
                try setConsoleMode(io, Io.File.stdin(), windowsRawInputMode(input));
                setConsoleMode(io, Io.File.stdout(), windowsRawOutputMode(output)) catch |e| {
                    setConsoleMode(io, Io.File.stdin(), input) catch {};
                    return e;
                };
                return .{ .saved = .{ .input = input, .output = output } };
            },
            .linux => {
                const saved = std.posix.tcgetattr(std.posix.STDIN_FILENO) catch
                    return error.NotTerminal;
                std.posix.tcsetattr(std.posix.STDIN_FILENO, .FLUSH, linuxRawTermios(saved)) catch
                    return error.NotTerminal;
                return .{ .saved = saved };
            },
            else => return error.NotTerminal,
        }
    }

    /// Restores the saved mode. Safe to call more than once; errors are
    /// ignored because there is nothing useful left to do about them.
    pub fn restore(self: *RawMode, io: Io) void {
        if (!self.active) return;
        self.active = false;
        switch (builtin.os.tag) {
            .windows => {
                setConsoleMode(io, Io.File.stdin(), self.saved.input) catch {};
                setConsoleMode(io, Io.File.stdout(), self.saved.output) catch {};
            },
            .linux => {
                std.posix.tcsetattr(std.posix.STDIN_FILENO, .NOW, self.saved) catch {};
            },
            else => {},
        }
    }
};

fn consoleMode(io: Io, file: Io.File) RawMode.EnterError!u32 {
    var get_mode = std.os.windows.CONSOLE.USER_IO.GET_MODE;
    const status = try get_mode.operate(io, file);
    if (status != .SUCCESS) return error.NotTerminal;
    return get_mode.Data;
}

fn setConsoleMode(io: Io, file: Io.File, mode: u32) RawMode.EnterError!void {
    var set_mode = std.os.windows.CONSOLE.USER_IO.SET_MODE(mode);
    const status = try set_mode.operate(io, file);
    if (status != .SUCCESS) return error.NotTerminal;
}

test "windows raw input mode clears editing and sets virtual terminal input" {
    const cooked = enable_processed_input | enable_line_input | enable_echo_input |
        enable_window_input | enable_mouse_input | enable_quick_edit_mode;
    const raw = windowsRawInputMode(cooked);
    try std.testing.expect(raw & cooked == 0);
    try std.testing.expect(raw & enable_virtual_terminal_input != 0);
    try std.testing.expect(raw & enable_extended_flags != 0);
    // Unrelated flags survive.
    try std.testing.expect(windowsRawInputMode(0x8000) & 0x8000 != 0);
}

test "windows raw output mode enables virtual terminal processing" {
    try std.testing.expect(windowsRawOutputMode(0) == enable_virtual_terminal_processing);
    try std.testing.expect(windowsRawOutputMode(0x1) & 0x1 != 0);
}

test "linux raw termios turns off echo, canonical mode, and translation" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var saved = std.mem.zeroes(std.posix.termios);
    saved.lflag.ECHO = true;
    saved.lflag.ICANON = true;
    saved.lflag.ISIG = true;
    saved.lflag.IEXTEN = true;
    saved.iflag.ICRNL = true;
    saved.iflag.IXON = true;
    saved.oflag.OPOST = true;

    const raw = linuxRawTermios(saved);
    try std.testing.expect(!raw.lflag.ECHO);
    try std.testing.expect(!raw.lflag.ICANON);
    try std.testing.expect(!raw.lflag.ISIG);
    try std.testing.expect(!raw.lflag.IEXTEN);
    try std.testing.expect(!raw.iflag.ICRNL);
    try std.testing.expect(!raw.iflag.IXON);
    try std.testing.expect(!raw.oflag.OPOST);
    try std.testing.expectEqual(@as(u8, 1), raw.cc[@backingInt(std.posix.V.MIN)]);
    try std.testing.expectEqual(@as(u8, 0), raw.cc[@backingInt(std.posix.V.TIME)]);
    // The saved value is untouched, so restore brings it back.
    try std.testing.expect(saved.lflag.ECHO);
}
