//! Relic's discrete event stream, built without depending on child process IO.

const std = @import("std");
const input = @import("input.zig");
const observation = @import("observation.zig");
const replay = @import("../replay.zig");
const format = @import("../format.zig");
const schema = @import("schema.zig");

/// Canonical state is domain separated and binds the input and result bytes.
pub fn checkpoint(invocation: []const u8, payload: []const u8) input.Digest {
    var hash = std.crypto.hash.sha2.Sha256.init(.{});
    hash.update("echo:relic:1\x00");
    hash.update(invocation);
    hash.update(payload);
    return hash.finalResult();
}

pub const input_tick = 0;
pub const result_tick = 1;

/// Tick zero identifies the program and tick one records its observable exit.
pub fn make(gpa: std.mem.Allocator, source: input.Digest, output: observation.Output) !replay.Recording {
    return makeInvocation(gpa, source, .{}, output);
}

pub fn makeInvocation(gpa: std.mem.Allocator, source: input.Digest, invocation: input.Invocation, output: observation.Output) !replay.Recording {
    var rec = replay.Recording.init(gpa);
    errdefer rec.deinit();
    const encoded_input = try input.encode(gpa, source, invocation);
    defer gpa.free(encoded_input);
    try rec.add(.input, input_tick, encoded_input);
    const payload = try output.encode(gpa);
    defer gpa.free(payload);
    try rec.add(.observation, result_tick, payload);
    const digest = checkpoint(encoded_input, payload);
    try rec.add(.checkpoint, result_tick, &digest);
    return rec;
}

test "Relic recorder puts a program identity before its result" {
    const gpa = std.testing.allocator;
    const source = try input.fingerprint("print(42)");
    var r = try make(gpa, source, .{ .exit_code = 0, .stdout = "42\n", .stderr = "" });
    defer r.deinit();
    const ev = r.items();
    try std.testing.expectEqual(@as(usize, 3), ev.len);
    try std.testing.expectEqual(@as(u64, input_tick), ev[0].tick);
    try std.testing.expectEqual(source, try input.validatePayload(ev[0].payload));
    try std.testing.expectEqual(@as(u64, result_tick), ev[1].tick);
    try std.testing.expectEqualStrings("42\n", (try observation.Output.decode(ev[1].payload)).stdout);
    const expected = checkpoint(ev[0].payload, ev[1].payload);
    try std.testing.expectEqualSlices(u8, &expected, ev[2].payload);
    try std.testing.expectEqual(@as(u32, 1), ev[2].ordinal);
    const different = checkpoint(ev[0].payload, "different");
    try std.testing.expect(!std.mem.eql(u8, &expected, &different));
}

/// Write the same events to either supported Echo container version.
pub fn encode(gpa: std.mem.Allocator, rec: replay.Recording, major: u16) ![]u8 {
    if (major != 1 and major != 2) return error.UnsupportedMajor;
    var writer = try format.Writer.init(gpa, .{ .header = schema.header });
    defer writer.deinit();
    for (rec.items()) |r| {
        try writer.append(.{ .class = r.class, .tick = r.tick, .ordinal = r.ordinal, .payload = r.payload });
    }
    const v1 = try writer.finish();
    if (major == 1) return v1;
    defer gpa.free(v1);
    return format.container.encodeV2(gpa, v1);
}

test "Relic records survive either container without changing their payloads" {
    const gpa = std.testing.allocator;
    var rec = try make(gpa, try input.fingerprint("print(42)"), .{ .exit_code = 0, .stdout = "42\n", .stderr = "" });
    defer rec.deinit();
    for ([_]u16{ 1, 2 }) |major| {
        const data = try encode(gpa, rec, major);
        defer gpa.free(data);
        var t = try format.read(gpa, data);
        defer t.deinit(gpa);
        try std.testing.expectEqual(format.Status.complete, t.status);
        try std.testing.expect(schema.matches(t.header.?));
        var records = try replay.run.fromTrace(gpa, &t);
        defer records.deinit();
        try std.testing.expect(replay.firstMismatch(rec.items(), records.items()) == null);
    }
    try std.testing.expectError(error.UnsupportedMajor, encode(gpa, rec, 9));
}
