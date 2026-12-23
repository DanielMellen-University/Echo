//! Validate untrusted trace data before using it as a replay expectation.

const std = @import("std");
const format = @import("../format.zig");
const replay = @import("../replay.zig");
const input = @import("input.zig");
const observation = @import("observation.zig");
const record = @import("record.zig");
const schema = @import("schema.zig");

pub fn validate(trace: *const format.Trace) !input.Digest {
    if (trace.status != .complete) return error.TraceNotComplete;
    if (!schema.matches(trace.header orelse return error.RelicSchemaMismatch))
        return error.RelicSchemaMismatch;

    var required: [3]format.Event = undefined;
    var count: usize = 0;
    for (trace.events.items) |entry| {
        if (entry.event.isOptional()) continue;
        if (count == required.len) return error.MalformedRelicTrace;
        required[count] = entry.event;
        count += 1;
    }
    if (count != required.len) return error.MalformedRelicTrace;

    const start = required[0];
    const result = required[1];
    const check = required[2];
    if (start.tick != record.input_tick or start.ordinal != 0 or start.class != .input or
        start.payload.len != @sizeOf(input.Digest) or
        result.tick != record.result_tick or result.ordinal != 0 or result.class != .observation or
        check.tick != record.result_tick or check.ordinal != 1 or check.class != .checkpoint or
        check.payload.len != @sizeOf(input.Digest))
        return error.MalformedRelicTrace;
    _ = try observation.Output.decode(result.payload);
    const fingerprint = start.payload[0..@sizeOf(input.Digest)].*;
    const expected = record.checkpoint(fingerprint, result.payload);
    if (!std.mem.eql(u8, &expected, check.payload)) return error.RelicCheckpointMismatch;
    return fingerprint;
}

test "decode enforces Relic header and both ticks before accepting a fingerprint" {
    const gpa = std.testing.allocator;
    const digest = try input.fingerprint("print(42)");
    var rec = try record.make(gpa, digest, .{ .exit_code = 0, .stdout = "42\n", .stderr = "" });
    defer rec.deinit();
    const data = try record.encode(gpa, rec, 1);
    defer gpa.free(data);
    var t = try format.read(gpa, data);
    defer t.deinit(gpa);
    const actual = try validate(&t);
    try std.testing.expectEqualSlices(u8, &digest, &actual);

    const saved = t.events.items[2].event.payload;
    const invalid: input.Digest = @splat(0);
    t.events.items[2].event.payload = &invalid;
    try std.testing.expectError(error.RelicCheckpointMismatch, validate(&t));
    t.events.items[2].event.payload = saved;

    t.events.items[2].event.ordinal = 2;
    try std.testing.expectError(error.MalformedRelicTrace, validate(&t));
    t.header.?.schema_id = 7;
    try std.testing.expectError(error.RelicSchemaMismatch, validate(&t));
    t.status = .incomplete;
    try std.testing.expectError(error.TraceNotComplete, validate(&t));
}

/// Only an explicitly selected, byte-matching local program may be run.
/// A trace contains no executable, path, source, or command-line switches.
pub fn requireSource(trace: *const format.Trace, source: []const u8) !input.Digest {
    const expected = try validate(trace);
    const actual = try input.fingerprint(source);
    if (!std.mem.eql(u8, &expected, &actual)) return error.RelicSourceMismatch;
    return actual;
}

test "replay refuses a different local source before running it" {
    const gpa = std.testing.allocator;
    const source = "print(42)";
    const digest = try input.fingerprint(source);
    var rec = try record.make(gpa, digest, .{ .exit_code = 0, .stdout = "42\n", .stderr = "" });
    defer rec.deinit();
    const data = try record.encode(gpa, rec, 1);
    defer gpa.free(data);
    var t = try format.read(gpa, data);
    defer t.deinit(gpa);
    _ = try requireSource(&t, source);
    try std.testing.expectError(error.RelicSourceMismatch, requireSource(&t, "print(41)"));
}
