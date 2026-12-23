//! The opt-in bounded-memory job-queue replay CLI.
const std = @import("std");
const format = @import("../format.zig");
const stream = @import("../replay/stream.zig");
const exit = @import("exit.zig");
const fs = @import("fs.zig");
const output = @import("output.zig");

pub fn run(gpa: std.mem.Allocator, io: std.Io, path: []const u8, reverse_tie_at: ?u64, out: anytype, err: anytype) !u8 {
    const file = fs.openTrace(io, path) catch |e| return reportRead(err, path, e);
    defer file.handle.close(io);
    const source = file.source();
    const prep = stream.prepare(gpa, source) catch |e| return reportRead(err, path, e);
    if (prep.summary.status != .complete) {
        try err.print("echo replay: trace '{s}' is {s} ({s}", .{
            path,
            @tagName(prep.summary.status),
            @tagName(prep.summary.reason),
        });
        if (prep.summary.first_bad_offset) |at| try err.print(" at offset {d}", .{at});
        try err.writeAll(")\n");
        return exit.fromStatus(prep.summary.status);
    }
    var result = stream.verify(gpa, source, prep, .{ .reverse_tie_at = reverse_tie_at }) catch |e| switch (e) {
        error.SchemaMismatch => {
            try err.writeAll("echo replay: --stream supports only the job-queue schema; omit --stream for other producers\n");
            return exit.usage;
        },
        error.BadInput => {
            try err.writeAll("echo replay: malformed input payload\n");
            return exit.corrupt;
        },
        error.TooLarge => {
            try err.writeAll("echo replay: trace exceeds streaming adapter limits\n");
            return exit.corrupt;
        },
        else => return reportRead(err, path, e),
    };
    defer result.deinit(gpa);
    if (result.mismatch) |m| {
        try out.writeAll("result: mismatch\n");
        try out.print("first_mismatch_tick: {d}\n", .{m.tick});
        try output.writeCheckpointLine(out, "expected_checkpoint", m.expected_checkpoint);
        try output.writeCheckpointLine(out, "actual_checkpoint", if (m.actual_checkpoint) |*d| d else null);
        try out.print("expected_records: {d}\nactual_records: {d}\n", .{ m.expected_records, m.actual_records });
        return exit.mismatch;
    }
    try out.writeAll("result: match\n");
    try out.print("seed: {d}\nticks: {d}\nrecords: {d}\n", .{ prep.summary.header.?.seed, prep.summary.tally.finalTick() + 1, result.records });
    try output.writeCheckpointLine(out, "final_checkpoint", if (result.final_checkpoint) |*d| d else null);
    return exit.ok;
}

fn reportRead(err: anytype, path: []const u8, e: anyerror) !u8 {
    if (e == error.OutOfMemory) return error.OutOfMemory;
    try err.print("echo replay: cannot read '{s}': {s}\n", .{ path, @errorName(e) });
    return exit.io_error;
}
