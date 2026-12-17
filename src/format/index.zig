//! Chunk index rebuilt by scanning the verified chunks of a trace. The index
//! never covers unverified tail bytes, and scanning the same bytes again gives
//! the same index.

const std = @import("std");
const Allocator = std.mem.Allocator;
const chunk = @import("chunk.zig");
const reader = @import("reader.zig");

pub const Entry = struct {
    sequence: u32,
    offset: usize,
    chunk_type: chunk.ChunkType,
    first_tick: u64,
    event_count: u32,
};

/// Rebuilds the index of data. The caller owns the returned slice.
pub fn rebuild(gpa: Allocator, data: []const u8) Allocator.Error![]Entry {
    var t = try reader.read(gpa, data);
    defer t.deinit(gpa);
    const entries = try gpa.alloc(Entry, t.chunks.items.len);
    for (t.chunks.items, entries) |c, *e| {
        e.* = .{
            .sequence = c.sequence,
            .offset = c.offset,
            .chunk_type = c.chunk_type,
            .first_tick = c.first_tick,
            .event_count = c.event_count,
        };
    }
    return entries;
}

/// Position of the event chunk to start reading from to see every event at
/// or after tick, or null if there are no event chunks. Events of one tick
/// can span chunks, so this is the last event chunk that starts before tick,
/// or the first event chunk when none does.
pub fn findTick(entries: []const Entry, tick: u64) ?usize {
    var n: usize = entries.len;
    while (n > 0 and entries[n - 1].chunk_type != .events) n -= 1;
    if (n == 0) return null;
    // Count the event chunks with first_tick < tick. They come first.
    var lo: usize = 0;
    var hi: usize = n;
    while (lo < hi) {
        const mid = lo + (hi - lo) / 2;
        if (entries[mid].first_tick < tick) lo = mid + 1 else hi = mid;
    }
    return if (lo == 0) 0 else lo - 1;
}

const writer = @import("writer.zig");
const layout = @import("layout.zig");

fn sample(gpa: Allocator) ![]u8 {
    var w = try writer.Writer.init(gpa, .{});
    defer w.deinit();
    for (0..3) |tick| {
        try w.append(.{ .class = .input, .tick = tick, .ordinal = 0, .payload = "abc" });
        try w.append(.{ .class = .checkpoint, .tick = tick, .ordinal = 1, .payload = "digest" });
        try w.endChunk();
    }
    return w.finish();
}

test "rebuild lists every chunk and repeats exactly" {
    const gpa = std.testing.allocator;
    const data = try sample(gpa);
    defer gpa.free(data);
    const a = try rebuild(gpa, data);
    defer gpa.free(a);
    const b = try rebuild(gpa, data);
    defer gpa.free(b);
    try std.testing.expectEqualSlices(Entry, a, b);
    try std.testing.expectEqual(@as(usize, 4), a.len);
    try std.testing.expectEqual(@as(usize, layout.file_header_len), a[0].offset);
    try std.testing.expectEqual(chunk.ChunkType.terminal, a[3].chunk_type);
    try std.testing.expectEqual(@as(u64, 2), a[3].first_tick);
}

test "rebuild leaves out an unverified tail" {
    const gpa = std.testing.allocator;
    const data = try sample(gpa);
    defer gpa.free(data);
    const full = try rebuild(gpa, data);
    defer gpa.free(full);
    const cut = try rebuild(gpa, data[0 .. full[2].offset + 5]);
    defer gpa.free(cut);
    try std.testing.expectEqualSlices(Entry, full[0..2], cut);
}

test "findTick picks the chunk to start reading from" {
    const E = Entry;
    const entries = [_]E{
        .{ .sequence = 0, .offset = 36, .chunk_type = .events, .first_tick = 0, .event_count = 8 },
        .{ .sequence = 1, .offset = 412, .chunk_type = .events, .first_tick = 2, .event_count = 6 },
        .{ .sequence = 2, .offset = 738, .chunk_type = .events, .first_tick = 5, .event_count = 7 },
        .{ .sequence = 3, .offset = 1074, .chunk_type = .events, .first_tick = 5, .event_count = 2 },
        .{ .sequence = 4, .offset = 1200, .chunk_type = .terminal, .first_tick = 9, .event_count = 0 },
    };
    try std.testing.expectEqual(@as(?usize, 0), findTick(&entries, 0));
    try std.testing.expectEqual(@as(?usize, 0), findTick(&entries, 1));
    // Chunk 0 may end with tick 2 events, so it is the safe start.
    try std.testing.expectEqual(@as(?usize, 0), findTick(&entries, 2));
    try std.testing.expectEqual(@as(?usize, 1), findTick(&entries, 4));
    try std.testing.expectEqual(@as(?usize, 1), findTick(&entries, 5));
    try std.testing.expectEqual(@as(?usize, 3), findTick(&entries, 6));
    try std.testing.expectEqual(@as(?usize, 3), findTick(&entries, 100));
    try std.testing.expectEqual(@as(?usize, null), findTick(entries[4..], 3));
    try std.testing.expectEqual(@as(?usize, null), findTick(&.{}, 3));
}
