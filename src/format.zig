//! The Echo v1 trace format codec. DESIGN.md specifies the bytes and the
//! fixtures in fixtures/ pin them.

const std = @import("std");

pub const bytes = @import("format/bytes.zig");
pub const layout = @import("format/layout.zig");
pub const header = @import("format/header.zig");
pub const chunk = @import("format/chunk.zig");
pub const event = @import("format/event.zig");
pub const terminal = @import("format/terminal.zig");
pub const writer = @import("format/writer.zig");
pub const reader = @import("format/reader.zig");
pub const index = @import("format/index.zig");

test {
    std.testing.refAllDecls(@This());
}
