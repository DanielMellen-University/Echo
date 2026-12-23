//! Bounded-memory replay CLI for seekable trace files.
const std = @import("std");
const format = @import("../format.zig");
const stream = @import("../replay/stream.zig");
const exit = @import("exit.zig");
const fs = @import("fs.zig");
const output = @import("output.zig");
const relic = @import("relic.zig");
const relic_schema = @import("../relic/schema.zig");
const replay_output = @import("replay_output.zig");

pub fn run(
    gpa: std.mem.Allocator,
    io: std.Io,
    path: []const u8,
    reverse_tie_at: ?u64,
    transcript_path: ?[]const u8,
    relic_opts: relic.Options,
    out: anytype,
    err: anytype,
) !u8 {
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
    const h = prep.summary.header.?;
    if (h.schema_id == relic_schema.schema_id) {
        if (reverse_tie_at != null) {
            try err.writeAll("echo replay: --reverse-tie-at is not a Relic option\n");
            return exit.usage;
        }
        if (transcript_path) |tp| {
            if (!std.mem.eql(u8, tp, "-") and try relic_opts.aliasesOutput(gpa, io, tp)) {
                try err.writeAll("echo replay: --transcript aliases a Relic input file\n");
                return exit.usage;
            }
        }
        var records = stream.RelicRecords.collect(gpa, source, prep) catch |e| {
            if (e == error.ReadFailed) return reportRead(err, path, e);
            return relic.report("replay", e, err);
        };
        defer records.deinit();
        var verdict = relic.replayTrace(gpa, io, &records.trace, relic_opts) catch |e| return relic.report("replay", e, err);
        defer verdict.deinit();
        return replay_output.writeVerdict(gpa, io, &records.trace, &verdict, true, transcript_path, out, err);
    }
    if (relic_opts.present()) {
        try err.writeAll("echo replay: Relic options require a Relic trace\n");
        return exit.usage;
    }

    var result = stream.verifyBuiltin(gpa, source, prep, .{ .reverse_tie_at = reverse_tie_at }) catch |e| switch (e) {
        error.SchemaMismatch => {
            try err.print("echo replay: unsupported schema {d}.{d} (expected 1.1, 2.1, or 3.1)\n", .{ h.schema_id, h.schema_version });
            return exit.corrupt;
        },
        error.BadInput => {
            try err.writeAll("echo replay: malformed input payload\n");
            return exit.corrupt;
        },
        error.TooLarge => {
            try err.writeAll("echo replay: trace exceeds adapter limits\n");
            return exit.corrupt;
        },
        error.ReadFailed => return reportRead(err, path, e),
        else => return e,
    };
    defer result.deinit(gpa);

    const transcript_to_stdout = if (transcript_path) |tp| std.mem.eql(u8, tp, "-") else false;
    if (transcript_path) |tp| {
        if (transcript_to_stdout) {
            try emitActual(gpa, source, prep, reverse_tie_at, .{ .writer = out });
        } else {
            writeTranscript(gpa, io, source, prep, reverse_tie_at, tp) catch |e| {
                if (e == error.OutOfMemory) return e;
                try err.print("echo replay: cannot write transcript '{s}': {s}\n", .{ tp, @errorName(e) });
                return exit.io_error;
            };
        }
    }
    if (result.mismatch) |m| {
        if (transcript_to_stdout) {
            try writeMismatch(gpa, source, prep, reverse_tie_at, m, err);
        } else {
            try writeMismatch(gpa, source, prep, reverse_tie_at, m, out);
        }
        return exit.mismatch;
    }
    if (!transcript_to_stdout) {
        try out.writeAll("result: match\n");
        try out.print("seed: {d}\nticks: {d}\nrecords: {d}\n", .{ h.seed, prep.summary.tally.finalTick() + 1, result.records });
        try output.writeCheckpointLine(out, "final_checkpoint", if (result.final_checkpoint) |*d| d else null);
        if (transcript_path) |tp| try out.print("transcript: {s}\n", .{tp});
    }
    return exit.ok;
}

fn emitActual(gpa: std.mem.Allocator, src: format.source.Source, prep: stream.Prepared, reverse: ?u64, emitter: stream.Emitter) !void {
    var generated = try stream.verifyBuiltin(gpa, src, prep, .{ .reverse_tie_at = reverse, .emitter = emitter });
    defer generated.deinit(gpa);
}

fn writeTranscript(gpa: std.mem.Allocator, io: std.Io, src: format.source.Source, prep: stream.Prepared, reverse: ?u64, path: []const u8) !void {
    var atomic = try std.Io.Dir.cwd().createFileAtomic(io, path, .{ .replace = true });
    defer atomic.deinit(io);
    var buffer: [8192]u8 = undefined;
    var writer = atomic.file.writerStreaming(io, &buffer);
    try emitActual(gpa, src, prep, reverse, .{ .writer = &writer.interface });
    try writer.interface.flush();
    try atomic.replace(io);
}

fn writeMismatch(gpa: std.mem.Allocator, src: format.source.Source, prep: stream.Prepared, reverse: ?u64, m: stream.Mismatch, out: *std.Io.Writer) !void {
    try out.writeAll("result: mismatch\n");
    try out.print("first_mismatch_tick: {d}\n", .{m.tick});
    try output.writeCheckpointLine(out, "expected_checkpoint", m.expected_checkpoint);
    try output.writeCheckpointLine(out, "actual_checkpoint", if (m.actual_checkpoint) |*d| d else null);
    try out.print("expected_records ({d}):\n", .{m.expected_records});
    var body: format.stream.BodyReader = undefined;
    var scanner = prep.plan.scanner(gpa, body.init(src, prep.plan));
    defer scanner.deinit();
    var cursor = format.stream.EventCursor{ .scanner = &scanner };
    while (try cursor.next()) |r| {
        if (r.event.tick > m.tick) break;
        if (r.event.tick == m.tick and !r.event.isOptional()) {
            try output.writeRecordLine(out, .{ .class = r.event.class, .tick = r.event.tick, .ordinal = r.event.ordinal, .payload = r.event.payload });
        }
    }
    if (scanner.trace.status != .complete) return error.ReadFailed;
    try out.print("actual_records ({d}):\n", .{m.actual_records});
    try emitActual(gpa, src, prep, reverse, .{ .writer = out, .tick = m.tick, .indent = "  " });
}

fn reportRead(err: anytype, path: []const u8, e: anyerror) !u8 {
    if (e == error.OutOfMemory) return error.OutOfMemory;
    try err.print("echo replay: cannot read '{s}': {s}\n", .{ path, @errorName(e) });
    return exit.io_error;
}
