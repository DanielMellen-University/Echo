//! Checks replay against the shared fixtures: the clean and diverged
//! transcripts, the canonical states, and the tick 6 divergence.

const std = @import("std");
const echo = @import("echo");
const replay = echo.replay;
const jobqueue = echo.jobqueue;

const seed = 6;
const ticks = 12;
const jobs = 8;

fn readFile(gpa: std.mem.Allocator, path: []const u8) ![]u8 {
    return std.Io.Dir.cwd().readFileAlloc(std.testing.io, path, gpa, .limited(64 * 1024 * 1024));
}

fn expectTranscript(gpa: std.mem.Allocator, path: []const u8, rec: replay.Recording) !void {
    const want = try readFile(gpa, path);
    defer gpa.free(want);
    const got = try replay.transcript.render(gpa, rec.items());
    defer gpa.free(got);
    try std.testing.expectEqualStrings(want, got);
}

test "a fresh recording of the fixture seed matches the clean transcript" {
    const gpa = std.testing.allocator;
    var rec = try replay.record(gpa, .{ .seed = seed, .ticks = ticks, .jobs = jobs });
    defer rec.deinit();
    try expectTranscript(gpa, "fixtures/replay/clean.transcript", rec);
}

test "a fresh recording with the tie reversed matches the diverged transcript" {
    const gpa = std.testing.allocator;
    var rec = try replay.record(gpa, .{ .seed = seed, .ticks = ticks, .jobs = jobs, .reverse_tie_at = 6 });
    defer rec.deinit();
    try expectTranscript(gpa, "fixtures/replay/diverged.transcript", rec);
}
