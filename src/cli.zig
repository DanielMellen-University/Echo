//! Command-line interface for recording, inspecting, replaying, and comparing
//! Echo traces.

const std = @import("std");

pub const exit = @import("cli/exit.zig");

test {
    std.testing.refAllDecls(@This());
}
