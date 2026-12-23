//! Narrow wasm ABI: two bounded byte slots and one bounded JSON response.
const std = @import("std");
const model = @import("browser_model.zig");

const gpa = std.heap.wasm_allocator;
const Slot = struct {
    allocation: ?[]u8 = null,
    file_len: usize = 0,
    trace: ?model.Trace = null,

    fn bytes(self: Slot) []const u8 {
        return self.allocation.?[0..self.file_len];
    }

    fn clear(self: *Slot) void {
        if (self.allocation) |data| gpa.free(data);
        self.* = .{};
    }
};

var slots: [2]Slot = @splat(.{});
var response: [64 * 1024]u8 = undefined;
var response_len: usize = 0;

pub export fn maxFileBytes() u32 {
    return model.max_file_bytes;
}

pub export fn pageSize() u32 {
    return model.page_size;
}

pub export fn responsePtr() [*]const u8 {
    return &response;
}

pub export fn responseLen() u32 {
    return @intCast(response_len);
}

fn fail(code: []const u8) u32 {
    var out: std.Io.Writer = .fixed(&response);
    std.json.Stringify.value(.{ .error_code = code }, .{}, &out) catch unreachable;
    response_len = out.end;
    return 0;
}

pub export fn clear(slot: u32) void {
    if (slot < slots.len) slots[slot].clear();
}

/// The browser copies into this address only after the byte cap succeeds.
pub export fn reserve(slot: u32, bytes: u32) u32 {
    if (slot >= slots.len) return fail("bad_slot");
    slots[slot].clear();
    if (bytes > model.max_file_bytes) return fail("file_too_large");
    const allocation = gpa.alloc(u8, @as(usize, bytes) + 1) catch return fail("memory_limit");
    slots[slot] = .{ .allocation = allocation, .file_len = bytes };
    response_len = 0;
    return @intFromPtr(allocation.ptr);
}

pub export fn open(slot: u32) u32 {
    if (slot >= slots.len or slots[slot].allocation == null) return fail("no_file");
    const trace = model.open(gpa, slots[slot].bytes()) catch |e| {
        slots[slot].clear();
        return fail(switch (e) {
            error.FileTooLarge => "file_too_large",
            error.BodyTooLarge => "decoded_too_large",
            error.OutOfMemory => "memory_limit",
            else => "cannot_decode",
        });
    };
    slots[slot].trace = trace;
    var out: std.Io.Writer = .fixed(&response);
    model.writeSummary(trace, &out) catch return fail("response_limit");
    response_len = out.end;
    return 1;
}

pub export fn page(slot: u32, start: u32) u32 {
    if (slot >= slots.len) return fail("bad_slot");
    const trace = slots[slot].trace orelse return fail("no_file");
    var out: std.Io.Writer = .fixed(&response);
    model.writePage(gpa, trace, slots[slot].bytes(), start, &out) catch |e| return fail(switch (e) {
        error.OutOfMemory => "memory_limit",
        error.WriteFailed => "response_limit",
        else => "cannot_decode",
    });
    response_len = out.end;
    return 1;
}

pub export fn compare() u32 {
    const lhs = slots[0].trace orelse return fail("no_file");
    const rhs = slots[1].trace orelse return fail("no_file");
    const result = model.compare(gpa, lhs, slots[0].bytes(), rhs, slots[1].bytes()) catch |e| return fail(if (e == error.OutOfMemory) "memory_limit" else "cannot_decode");
    var out: std.Io.Writer = .fixed(&response);
    result.write(&out) catch return fail("response_limit");
    response_len = out.end;
    return 1;
}
