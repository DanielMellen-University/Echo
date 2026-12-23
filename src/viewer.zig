//! Terminal viewer core: the trace model, navigation state, key decoding,
//! and rendering to a text buffer. Nothing here touches a terminal, so
//! rendering and navigation are tested without a TTY. The `echo view`
//! command in cli/view.zig owns terminal input and output.

const std = @import("std");

pub const model = @import("viewer/model.zig");
pub const Model = model.Model;
pub const keys = @import("viewer/keys.zig");
pub const Key = keys.Key;
pub const state = @import("viewer/state.zig");
pub const State = state.State;
pub const Mode = state.Mode;
pub const render = @import("viewer/render.zig");

test {
    std.testing.refAllDecls(@This());
    _ = model;
    _ = keys;
    _ = state;
    _ = render;
}
