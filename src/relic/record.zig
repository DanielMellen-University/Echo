//! Relic's discrete event stream, built without depending on child process IO.

const std = @import("std");
const input = @import("input.zig");
const observation = @import("observation.zig");
const replay = @import("../replay.zig");

/// Canonical state is domain separated and binds the input and result bytes.
pub fn checkpoint(source: input.Digest, payload: []const u8) input.Digest {
    var hash = std.crypto.hash.sha2.Sha256.init(.{});
    hash.update("echo:relic:1\x00");
    hash.update(&source);
    hash.update(payload);
    return hash.finalResult();
}

pub const input_tick = 0;
pub const result_tick = 1;

/// Tick zero identifies the program and tick one records its observable exit.
pub fn make(gpa: std.mem.Allocator, source: input.Digest, output: observation.Output) !replay.Recording {
    var rec = replay.Recording.init(gpa);
    errdefer rec.deinit();
    try rec.add(.input, input_tick, &source);
    const payload = try output.encode(gpa);
    defer gpa.free(payload);
    try rec.add(.observation, result_tick, payload);
    const digest = checkpoint(source, payload);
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
    try std.testing.expectEqualSlices(u8, &source, ev[0].payload);
    try std.testing.expectEqual(@as(u64, result_tick), ev[1].tick);
    try std.testing.expectEqualStrings("42\n", (try observation.Output.decode(ev[1].payload)).stdout);
    const expected = checkpoint(source, ev[1].payload);
    try std.testing.expectEqualSlices(u8, &expected, ev[2].payload);
    try std.testing.expectEqual(@as(u32, 1), ev[2].ordinal);
    const different = checkpoint(source, "different");
    try std.testing.expect(!std.mem.eql(u8, &expected, &different));
}
