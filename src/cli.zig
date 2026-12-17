//! Command-line interface for recording, inspecting, replaying, and comparing
//! Echo traces.

const std = @import("std");

pub const exit = @import("cli/exit.zig");
pub const args = @import("cli/args.zig");
pub const fs = @import("cli/fs.zig");
pub const output = @import("cli/output.zig");
pub const record = @import("cli/record.zig");
pub const inspect = @import("cli/inspect.zig");
pub const replay = @import("cli/replay.zig");
pub const compare = @import("cli/compare.zig");

test {
    std.testing.refAllDecls(@This());
}
