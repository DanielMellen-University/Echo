//! Viewer navigation state: which event the cursor is on, which event is
//! at the top of the frame, and what the frame shows. Key handling is a
//! pure function over the state and the model, so navigation is tested
//! without a terminal.

const std = @import("std");
const Model = @import("model.zig").Model;
const Key = @import("keys.zig").Key;

pub const Mode = enum {
    browse,
    help,
    detail,
};

pub const State = struct {
    /// Index of the selected event.
    cursor: usize = 0,
    /// Index of the first event the frame tries to show.
    top: usize = 0,
    /// Event rows a page move covers. The terminal layer sets this from
    /// the frame height; tests set it directly.
    page_rows: usize = 10,
    mode: Mode = .browse,
    quit: bool = false,

    /// Keeps the cursor inside the event list and the top at or before
    /// the cursor. Called after every move and before rendering.
    pub fn clamp(self: *State, model: Model) void {
        const count = model.eventCount();
        if (count == 0) {
            self.cursor = 0;
            self.top = 0;
            return;
        }
        if (self.cursor >= count) self.cursor = count - 1;
        if (self.top > self.cursor) self.top = self.cursor;
        if (self.top >= count) self.top = count - 1;
    }

    /// Moves the cursor by a signed number of events, stopping at the
    /// first and last event instead of wrapping.
    pub fn moveBy(self: *State, model: Model, delta: isize) void {
        const count = model.eventCount();
        if (count == 0) return;
        self.clamp(model);
        if (delta >= 0) {
            self.cursor = @min(count - 1, self.cursor + @as(usize, @intCast(delta)));
        } else {
            const back: usize = @intCast(-delta);
            self.cursor = if (back > self.cursor) 0 else self.cursor - back;
        }
        self.ensureVisible();
    }

    /// Scrolls so the cursor is inside the page window starting at top.
    pub fn ensureVisible(self: *State) void {
        const rows = @max(self.page_rows, 1);
        if (self.cursor < self.top) {
            self.top = self.cursor;
        } else if (self.cursor >= self.top + rows) {
            self.top = self.cursor + 1 - rows;
        }
    }

    fn pageBy(self: *State, model: Model, pages: isize) void {
        const rows: isize = @intCast(@max(self.page_rows, 1));
        self.moveBy(model, pages * rows);
    }

    fn halfPageBy(self: *State, model: Model, direction: isize) void {
        const rows: isize = @intCast(@max(self.page_rows / 2, 1));
        self.moveBy(model, direction * rows);
    }

    fn jumpToIndex(self: *State, index: ?usize) void {
        if (index) |i| {
            self.cursor = i;
            self.ensureVisible();
        }
    }

    /// Jumps to the first event at the mismatch tick. When only the
    /// other trace has that tick, lands on the first later event, or
    /// the last event when the divergence is past the end.
    fn jumpToMismatch(self: *State, model: Model) void {
        const tick = model.mismatch_tick orelse return;
        if (model.mismatchIndex()) |i| {
            self.jumpToIndex(i);
            return;
        }
        for (model.events(), 0..) |te, i| {
            if (te.event.tick > tick) {
                self.jumpToIndex(i);
                return;
            }
        }
        self.handleKey(model, .end);
    }

    pub fn handleKey(self: *State, model: Model, key: Key) void {
        if (key == .quit) {
            self.quit = true;
            return;
        }
        if (self.mode != .browse) {
            switch (key) {
                .escape => self.mode = .browse,
                .help => self.mode = if (self.mode == .help) .browse else .help,
                .detail => self.mode = if (self.mode == .detail) .browse else .detail,
                // In detail, movement steps through events one detail
                // at a time. In help, movement keys do nothing.
                .down, .up, .page_down, .page_up, .half_down, .half_up, .home, .end, .next_tick, .prev_tick, .mismatch => {
                    if (self.mode == .detail) self.moveInBrowse(model, key);
                },
                else => {},
            }
            self.clamp(model);
            return;
        }
        switch (key) {
            .help => self.mode = .help,
            .detail => {
                if (!model.isEmpty()) self.mode = .detail;
            },
            .escape => self.quit = true,
            else => self.moveInBrowse(model, key),
        }
        self.clamp(model);
    }

    fn moveInBrowse(self: *State, model: Model, key: Key) void {
        switch (key) {
            .down => self.moveBy(model, 1),
            .up => self.moveBy(model, -1),
            .page_down => self.pageBy(model, 1),
            .page_up => self.pageBy(model, -1),
            .half_down => self.halfPageBy(model, 1),
            .half_up => self.halfPageBy(model, -1),
            .home => {
                self.cursor = 0;
                self.top = 0;
            },
            .end => {
                const count = model.eventCount();
                if (count > 0) self.cursor = count - 1;
                self.ensureVisible();
            },
            .next_tick => self.jumpToIndex(model.nextTickIndex(self.cursor)),
            .prev_tick => self.jumpToIndex(model.prevTickIndex(self.cursor)),
            .mismatch => self.jumpToMismatch(model),
            else => {},
        }
    }
};

/// A model with a known number of events for navigation tests. The trace
/// storage is leaked into the test arena the caller passes.
fn testModel(gpa: std.mem.Allocator, events: usize) !Model {
    const format = @import("../format.zig");
    var w = try format.Writer.init(gpa, .{});
    defer w.deinit();
    for (0..events) |i| {
        try w.append(.{
            .class = .checkpoint,
            .tick = @intCast(i / 2),
            .ordinal = @intCast(i % 2),
            .payload = "d",
        });
    }
    const data = try w.finish();
    const trace = try gpa.create(format.Trace);
    trace.* = try format.read(gpa, data);
    return Model.init(trace);
}

test "down and up move the cursor and stop at the ends" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const model = try testModel(arena.allocator(), 5);

    var state = State{};
    state.handleKey(model, .up);
    try std.testing.expectEqual(@as(usize, 0), state.cursor);
    state.handleKey(model, .down);
    state.handleKey(model, .down);
    try std.testing.expectEqual(@as(usize, 2), state.cursor);
    state.handleKey(model, .up);
    try std.testing.expectEqual(@as(usize, 1), state.cursor);
    for (0..10) |_| state.handleKey(model, .down);
    try std.testing.expectEqual(@as(usize, 4), state.cursor);
    try std.testing.expect(!state.quit);
}

test "home and end jump to the first and last event" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const model = try testModel(arena.allocator(), 30);

    var state = State{ .page_rows = 10 };
    state.handleKey(model, .end);
    try std.testing.expectEqual(@as(usize, 29), state.cursor);
    try std.testing.expectEqual(@as(usize, 20), state.top);
    state.handleKey(model, .home);
    try std.testing.expectEqual(@as(usize, 0), state.cursor);
    try std.testing.expectEqual(@as(usize, 0), state.top);
}

test "the top follows the cursor out of the page window" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const model = try testModel(arena.allocator(), 30);

    var state = State{ .page_rows = 4 };
    for (0..3) |_| state.handleKey(model, .down);
    try std.testing.expectEqual(@as(usize, 0), state.top);
    state.handleKey(model, .down);
    try std.testing.expectEqual(@as(usize, 4), state.cursor);
    try std.testing.expectEqual(@as(usize, 1), state.top);
    for (0..4) |_| state.handleKey(model, .up);
    try std.testing.expectEqual(@as(usize, 0), state.cursor);
    try std.testing.expectEqual(@as(usize, 0), state.top);
}

test "quit sets the flag and an empty trace stays at zero" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const model = try testModel(arena.allocator(), 0);

    var state = State{ .cursor = 9, .top = 9 };
    state.handleKey(model, .down);
    try std.testing.expectEqual(@as(usize, 0), state.cursor);
    try std.testing.expectEqual(@as(usize, 0), state.top);
    state.handleKey(model, .end);
    try std.testing.expectEqual(@as(usize, 0), state.cursor);
    state.handleKey(model, .quit);
    try std.testing.expect(state.quit);
}

test "unknown keys do not move the cursor" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const model = try testModel(arena.allocator(), 5);

    var state = State{ .cursor = 2 };
    state.handleKey(model, .unknown);
    try std.testing.expectEqual(@as(usize, 2), state.cursor);
    try std.testing.expectEqual(Mode.browse, state.mode);
}

test "page and half page moves cover page_rows events" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const model = try testModel(arena.allocator(), 100);

    var state = State{ .page_rows = 10 };
    state.handleKey(model, .page_down);
    try std.testing.expectEqual(@as(usize, 10), state.cursor);
    state.handleKey(model, .half_down);
    try std.testing.expectEqual(@as(usize, 15), state.cursor);
    state.handleKey(model, .half_up);
    try std.testing.expectEqual(@as(usize, 10), state.cursor);
    state.handleKey(model, .page_up);
    try std.testing.expectEqual(@as(usize, 0), state.cursor);
    for (0..20) |_| state.handleKey(model, .page_down);
    try std.testing.expectEqual(@as(usize, 99), state.cursor);
}

test "tick keys jump between tick starts" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    // Two events per tick: ticks 0, 0, 1, 1, 2, 2, ...
    const model = try testModel(arena.allocator(), 12);

    var state = State{};
    state.handleKey(model, .next_tick);
    try std.testing.expectEqual(@as(usize, 2), state.cursor);
    state.handleKey(model, .down);
    try std.testing.expectEqual(@as(usize, 3), state.cursor);
    state.handleKey(model, .next_tick);
    try std.testing.expectEqual(@as(usize, 4), state.cursor);
    state.handleKey(model, .prev_tick);
    try std.testing.expectEqual(@as(usize, 2), state.cursor);
    state.handleKey(model, .prev_tick);
    try std.testing.expectEqual(@as(usize, 0), state.cursor);
    state.handleKey(model, .prev_tick);
    try std.testing.expectEqual(@as(usize, 0), state.cursor);
}

test "mismatch key jumps to the divergence and nowhere without one" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var model = try testModel(arena.allocator(), 12);

    var state = State{ .cursor = 9 };
    state.handleKey(model, .mismatch);
    try std.testing.expectEqual(@as(usize, 9), state.cursor);

    model.mismatch_tick = 2;
    state.handleKey(model, .mismatch);
    try std.testing.expectEqual(@as(usize, 4), state.cursor);

    // A mismatch past the last tick lands on the last event.
    model.mismatch_tick = 99;
    state.cursor = 0;
    state.handleKey(model, .mismatch);
    try std.testing.expectEqual(@as(usize, 11), state.cursor);
}

test "help and detail modes toggle and escape returns to the list" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const model = try testModel(arena.allocator(), 6);

    var state = State{};
    state.handleKey(model, .help);
    try std.testing.expectEqual(Mode.help, state.mode);
    state.handleKey(model, .down);
    try std.testing.expectEqual(@as(usize, 0), state.cursor);
    state.handleKey(model, .help);
    try std.testing.expectEqual(Mode.browse, state.mode);

    state.handleKey(model, .detail);
    try std.testing.expectEqual(Mode.detail, state.mode);
    state.handleKey(model, .down);
    try std.testing.expectEqual(@as(usize, 1), state.cursor);
    try std.testing.expectEqual(Mode.detail, state.mode);
    state.handleKey(model, .escape);
    try std.testing.expectEqual(Mode.browse, state.mode);
    try std.testing.expect(!state.quit);

    state.handleKey(model, .detail);
    state.handleKey(model, .detail);
    try std.testing.expectEqual(Mode.browse, state.mode);
    state.handleKey(model, .escape);
    try std.testing.expect(state.quit);
}

test "detail does not open on an empty trace and quit works in help" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const model = try testModel(arena.allocator(), 0);

    var state = State{};
    state.handleKey(model, .detail);
    try std.testing.expectEqual(Mode.browse, state.mode);
    state.handleKey(model, .help);
    state.handleKey(model, .quit);
    try std.testing.expect(state.quit);
}
