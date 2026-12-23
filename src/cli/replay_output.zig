//! Shared presentation of bounded captured-adapter and legacy replay results.
const std = @import("std");
const format = @import("../format.zig");
const replay = @import("../replay.zig");
const output = @import("output.zig");
const fs = @import("fs.zig");
const exit = @import("exit.zig");

pub fn writeVerdict(
    gpa: std.mem.Allocator,
    io: std.Io,
    trace: *const format.Trace,
    verdict: *const replay.Verdict,
    is_relic: bool,
    transcript_path: ?[]const u8,
    out: anytype,
    err: anytype,
) !u8 {
    const transcript_to_stdout = if (transcript_path) |tp| std.mem.eql(u8, tp, "-") else false;
    if (transcript_path) |tp| {
        const text = try replay.transcript.render(gpa, verdict.replayed.items());
        defer gpa.free(text);
        if (transcript_to_stdout) {
            try out.writeAll(text);
        } else {
            fs.writeAll(io, tp, text) catch |e| {
                try err.print("echo replay: cannot write transcript '{s}': {s}\n", .{ tp, @errorName(e) });
                return exit.io_error;
            };
        }
    }

    if (verdict.mismatch()) |m| {
        if (transcript_to_stdout) {
            try output.writeMismatch(err, m);
        } else {
            try output.writeMismatch(out, m);
        }
        return exit.mismatch;
    }

    if (!transcript_to_stdout) {
        const h = trace.header.?;
        try out.writeAll("result: match\n");
        if (is_relic) {
            try out.writeAll("producer: relic\n");
        } else {
            try out.print("seed: {d}\n", .{h.seed});
        }
        try out.print("ticks: {d}\n", .{trace.tally.finalTick() + 1});
        try out.print("records: {d}\n", .{verdict.replayed.items().len});
        try output.writeCheckpointLine(out, "final_checkpoint", output.lastCheckpoint(verdict.replayed.items()));
        if (transcript_path) |tp| {
            try out.print("transcript: {s}\n", .{tp});
        }
    }
    return exit.ok;
}
