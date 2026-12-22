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
