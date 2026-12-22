//! Checks format 2.0 traces: compression, the whole file digest, and reading
//! format 1.0 traces unchanged.

const std = @import("std");
const echo = @import("echo");
const format = echo.format;

fn readFile(gpa: std.mem.Allocator, path: []const u8) ![]u8 {
    return std.Io.Dir.cwd().readFileAlloc(std.testing.io, path, gpa, .limited(64 * 1024 * 1024));
}

fn seededV2(gpa: std.mem.Allocator) ![]u8 {
    const v1 = try readFile(gpa, "fixtures/seeded-jobqueue.echo");
    defer gpa.free(v1);
    return format.container.encodeV2(gpa, v1);
}

test "a format 2.0 trace round trips to the events of its format 1.0 source" {
    const gpa = std.testing.allocator;
    const v1 = try readFile(gpa, "fixtures/seeded-jobqueue.echo");
    defer gpa.free(v1);
    const v2 = try format.container.encodeV2(gpa, v1);
    defer gpa.free(v2);

    var a = try format.read(gpa, v1);
    defer a.deinit(gpa);
    var b = try format.read(gpa, v2);
    defer b.deinit(gpa);
    try std.testing.expectEqual(format.Status.complete, b.status);
    try std.testing.expectEqual(@as(u16, 2), b.info.major);
    try std.testing.expectEqual(format.reader.Compression.deflate, b.info.compression);
    try std.testing.expectEqual(format.reader.DigestStatus.verified, b.info.digest);
    try std.testing.expectEqual(a.events.items.len, b.events.items.len);
    for (a.events.items, b.events.items) |x, y| {
        try std.testing.expectEqual(x.event.tick, y.event.tick);
        try std.testing.expectEqual(x.event.ordinal, y.event.ordinal);
        try std.testing.expectEqual(x.event.class, y.event.class);
        try std.testing.expectEqualSlices(u8, x.event.payload, y.event.payload);
    }
    try std.testing.expectEqual(a.chunks.items.len, b.chunks.items.len);
    try std.testing.expectEqual(v2.len, b.verified_end_offset);
    try std.testing.expectEqual(@as(u64, 6), b.header.?.seed);
    try std.testing.expectEqual(v1.len - 36, b.info.uncompressed_len);
}

test "a repetitive trace compresses well below its format 1.0 size" {
    const gpa = std.testing.allocator;
    var rec = try echo.replay.record(gpa, .{ .seed = 6, .ticks = 400, .jobs = 60 });
    defer rec.deinit();
    const v1 = try echo.replay.encode(gpa, rec, 6);
    defer gpa.free(v1);
    const v2 = try format.container.encodeV2(gpa, v1);
    defer gpa.free(v2);
    try std.testing.expect(v2.len * 4 < v1.len * 3);
    var t = try format.read(gpa, v2);
    defer t.deinit(gpa);
    try std.testing.expectEqual(format.Status.complete, t.status);
    try std.testing.expectEqual(v1.len - 36, t.info.uncompressed_len);
}

test "format 2.0 output is deterministic" {
    const gpa = std.testing.allocator;
    const a = try seededV2(gpa);
    defer gpa.free(a);
    const b = try seededV2(gpa);
    defer gpa.free(b);
    try std.testing.expectEqualSlices(u8, a, b);
}

fn expectCorruptFlip(gpa: std.mem.Allocator, data: []const u8, offset: usize, bit: u3) !void {
    const b = try gpa.dupe(u8, data);
    defer gpa.free(b);
    b[offset] ^= @as(u8, 1) << bit;
    var t = try format.read(gpa, b);
    defer t.deinit(gpa);
    if (t.status != .corrupt) {
        std.debug.print("flip at {d} bit {d} gave {s} {s}\n", .{ offset, bit, @tagName(t.status), @tagName(t.reason) });
        return error.FlipNotCorrupt;
    }
}

test "a single bit flip in the header of a format 2.0 trace is corrupt" {
    const gpa = std.testing.allocator;
    const v2 = try seededV2(gpa);
    defer gpa.free(v2);
    for (0..36) |i| for (0..8) |bit| try expectCorruptFlip(gpa, v2, i, @intCast(bit));
}

test "a single bit flip in the compressed body of a format 2.0 trace is corrupt" {
    const gpa = std.testing.allocator;
    const v2 = try seededV2(gpa);
    defer gpa.free(v2);
    const body_end = v2.len - 56;
    try std.testing.expect(body_end > 36);
    for (36..body_end) |i| for (0..8) |bit| try expectCorruptFlip(gpa, v2, i, @intCast(bit));
}

test "a single bit flip in the footer of a format 2.0 trace is corrupt" {
    const gpa = std.testing.allocator;
    const v2 = try seededV2(gpa);
    defer gpa.free(v2);
    for (v2.len - 56..v2.len) |i| for (0..8) |bit| try expectCorruptFlip(gpa, v2, i, @intCast(bit));

    // A flipped digest byte is reported as a digest mismatch.
    const b = try gpa.dupe(u8, v2);
    defer gpa.free(b);
    b[v2.len - 56 + 20] ^= 0x80;
    var t = try format.read(gpa, b);
    defer t.deinit(gpa);
    try std.testing.expectEqual(format.Reason.digest_mismatch, t.reason);
    try std.testing.expectEqual(format.reader.DigestStatus.mismatch, t.info.digest);
}

test "every single bit flip in a format 2.0 trace is corrupt, including the smallest trace" {
    const gpa = std.testing.allocator;
    const m1 = try readFile(gpa, "fixtures/minimal-closed.echo");
    defer gpa.free(m1);
    const traces = [_][]u8{ try seededV2(gpa), try format.container.encodeV2(gpa, m1) };
    defer for (traces) |x| gpa.free(x);
    for (traces) |v2| {
        for (0..v2.len) |i| for (0..8) |bit| try expectCorruptFlip(gpa, v2, i, @intCast(bit));
    }
}

test "every proper prefix of a format 2.0 trace is incomplete or a short header" {
    const gpa = std.testing.allocator;
    const v2 = try seededV2(gpa);
    defer gpa.free(v2);
    for (0..v2.len) |cut| {
        var t = try format.read(gpa, v2[0..cut]);
        defer t.deinit(gpa);
        if (cut < 12) {
            // Too short to tell the format, reported like a short format 1.0 header.
            try std.testing.expectEqual(format.Reason.short_file_header, t.reason);
        } else {
            if (t.status != .incomplete) std.debug.print("prefix {d}: {s} {s}\n", .{ cut, @tagName(t.status), @tagName(t.reason) });
            try std.testing.expectEqual(format.Status.incomplete, t.status);
        }
    }
}

test "a format 2.0 trace cut inside its footer is incomplete" {
    const gpa = std.testing.allocator;
    const v2 = try seededV2(gpa);
    defer gpa.free(v2);
    for ([_]usize{ 1, 4, 20, 36, 52, 55 }) |drop| {
        var t = try format.read(gpa, v2[0 .. v2.len - drop]);
        defer t.deinit(gpa);
        try std.testing.expectEqual(format.Status.incomplete, t.status);
        try std.testing.expectEqual(format.reader.DigestStatus.missing, t.info.digest);
    }
}

test "bytes after the footer of a format 2.0 trace are corrupt" {
    const gpa = std.testing.allocator;
    const v2 = try seededV2(gpa);
    defer gpa.free(v2);
    const b = try std.mem.concat(gpa, u8, &.{ v2, "xyz" });
    defer gpa.free(b);
    var t = try format.read(gpa, b);
    defer t.deinit(gpa);
    try std.testing.expectEqual(format.Status.corrupt, t.status);
    try std.testing.expectEqual(format.Reason.trailing_bytes, t.reason);
    try std.testing.expectEqual(@as(?usize, v2.len), t.first_bad_offset);
}

const v1_fixtures = [_][]const u8{
    "minimal-closed",
    "seeded-jobqueue",
    "unknown-optional",
    "other-producer",
    "truncated-header",
    "truncated-payload",
    "truncated-checksum",
    "truncated-end_marker",
    "missing-terminal",
    "truncated-file-header",
    "trailing-bytes",
    "bad-checksum",
    "bad-checksum-middle",
    "unsupported-major",
    "unknown-required",
    "oversized-chunk",
    "event-spill",
    "event-count-mismatch",
    "backwards-tick",
    "duplicate-ordinal",
};

test "format 1.0 fixtures keep their classification and report no compression or digest" {
    const gpa = std.testing.allocator;
    for (v1_fixtures) |name| {
        const path = try std.fmt.allocPrint(gpa, "fixtures/{s}.echo", .{name});
        defer gpa.free(path);
        const data = try readFile(gpa, path);
        defer gpa.free(data);
        var t = try format.read(gpa, data);
        defer t.deinit(gpa);
        try std.testing.expectEqual(format.reader.Compression.none, t.info.compression);
        try std.testing.expectEqual(format.reader.DigestStatus.none, t.info.digest);
        if (std.mem.eql(u8, name, "unsupported-major")) {
            try std.testing.expectEqual(format.Status.corrupt, t.status);
            try std.testing.expectEqual(format.Reason.unsupported_major, t.reason);
        }
        if (std.mem.eql(u8, name, "seeded-jobqueue")) {
            try std.testing.expectEqual(format.Status.complete, t.status);
            try std.testing.expectEqual(@as(u16, 1), t.info.major);
        }
    }
}

test "every valid format 1.0 fixture wraps as format 2.0 and reads back with the same events" {
    const gpa = std.testing.allocator;
    for ([_][]const u8{ "minimal-closed", "seeded-jobqueue", "unknown-optional", "other-producer" }) |name| {
        const path = try std.fmt.allocPrint(gpa, "fixtures/{s}.echo", .{name});
        defer gpa.free(path);
        const v1 = try readFile(gpa, path);
        defer gpa.free(v1);
        const v2 = try format.container.encodeV2(gpa, v1);
        defer gpa.free(v2);
        var a = try format.read(gpa, v1);
        defer a.deinit(gpa);
        var b = try format.read(gpa, v2);
        defer b.deinit(gpa);
        try std.testing.expectEqual(format.Status.complete, b.status);
        try std.testing.expectEqual(a.events.items.len, b.events.items.len);
        try std.testing.expectEqual(a.tally.events, b.tally.events);
        try std.testing.expectEqual(a.terminal.?, b.terminal.?);
    }
}

test "a format 2.0 trace replays and verifies like its format 1.0 source" {
    const gpa = std.testing.allocator;
    const v1 = try readFile(gpa, "fixtures/seeded-jobqueue.echo");
    defer gpa.free(v1);
    const v2 = try format.container.encodeV2(gpa, v1);
    defer gpa.free(v2);
    var t = try format.read(gpa, v2);
    defer t.deinit(gpa);
    var verdict = try echo.replay.verify(gpa, &t, .{});
    defer verdict.deinit();
    try std.testing.expect(verdict.mismatch() == null);

    var diverged = try echo.replay.verify(gpa, &t, .{ .reverse_tie_at = 6 });
    defer diverged.deinit();
    try std.testing.expectEqual(@as(u64, 6), diverged.mismatch().?.tick);
}

test "recordings compare equal across format 1.0 and format 2.0" {
    const gpa = std.testing.allocator;
    var clean = try echo.replay.record(gpa, .{ .seed = 6, .ticks = 12, .jobs = 8 });
    defer clean.deinit();
    var div = try echo.replay.record(gpa, .{ .seed = 6, .ticks = 12, .jobs = 8, .reverse_tie_at = 6 });
    defer div.deinit();

    const clean1 = try echo.replay.encodeVersion(gpa, clean, 6, 1);
    defer gpa.free(clean1);
    const clean2 = try echo.replay.encodeVersion(gpa, clean, 6, 2);
    defer gpa.free(clean2);
    const div2 = try echo.replay.encodeVersion(gpa, div, 6, 2);
    defer gpa.free(div2);
    try std.testing.expect(!std.mem.eql(u8, clean1, clean2));

    var a = try format.read(gpa, clean1);
    defer a.deinit(gpa);
    var b = try format.read(gpa, clean2);
    defer b.deinit(gpa);
    var d = try format.read(gpa, div2);
    defer d.deinit(gpa);
    var ra = try echo.replay.run.fromTrace(gpa, &a);
    defer ra.deinit();
    var rb = try echo.replay.run.fromTrace(gpa, &b);
    defer rb.deinit();
    var rd = try echo.replay.run.fromTrace(gpa, &d);
    defer rd.deinit();
    try std.testing.expect(echo.replay.firstMismatch(ra.items(), rb.items()) == null);
    const m = echo.replay.firstMismatch(ra.items(), rd.items()).?;
    try std.testing.expectEqual(@as(u64, 6), m.tick);
}
