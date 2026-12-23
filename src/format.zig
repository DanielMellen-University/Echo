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
pub const source = @import("format/source.zig");
pub const stream = @import("format/stream.zig");
pub const stream_footer = @import("format/stream_footer.zig");
pub const index = @import("format/index.zig");
pub const deflate = @import("format/deflate.zig");
pub const footer = @import("format/footer.zig");
pub const container = @import("format/container.zig");

pub const FileHeader = header.FileHeader;
pub const ChunkType = chunk.ChunkType;
pub const Class = event.Class;
pub const Event = event.Event;
pub const Terminal = terminal.Terminal;
pub const Writer = writer.Writer;
pub const Trace = reader.Trace;
pub const Status = reader.Status;
pub const Reason = reader.Reason;
pub const read = reader.read;
pub const rebuildIndex = index.rebuild;

test {
    std.testing.refAllDecls(@This());
}
