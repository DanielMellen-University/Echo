//! Command-line interface for recording, inspecting, replaying, and comparing
//! Echo traces.

const std = @import("std");

pub const exit = @import("cli/exit.zig");
pub const args = @import("cli/args.zig");
pub const fs = @import("cli/fs.zig");

test {
    std.testing.refAllDecls(@This());
}
