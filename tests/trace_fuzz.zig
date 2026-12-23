//! Defensive reader exercise over committed synthetic fixture data.

const std = @import("std");
const echo = @import("echo");
const format = echo.format;

const max_fixture_bytes = 16 * 1024;

fn loadFixture(path: []const u8) ![]u8 {
    return std.Io.Dir.cwd().readFileAlloc(std.testing.io, path, std.testing.allocator, .limited(max_fixture_bytes + 1));
}

const Seed = struct { path: []const u8, status: format.Status };
const seeds = [_]Seed{
    .{ .path = "fixtures/minimal-closed.echo", .status = .complete },
    .{ .path = "fixtures/seeded-jobqueue.echo", .status = .complete },
    .{ .path = "fixtures/unknown-optional.echo", .status = .complete },
    .{ .path = "fixtures/missing-terminal.echo", .status = .incomplete },
    .{ .path = "fixtures/truncated-payload.echo", .status = .incomplete },
    .{ .path = "fixtures/bad-checksum-middle.echo", .status = .corrupt },
    .{ .path = "fixtures/backwards-tick.echo", .status = .corrupt },
    .{ .path = "fixtures/duplicate-ordinal.echo", .status = .corrupt },
};

const max_reader_memory = 2 * 1024 * 1024;

fn expectBoundedRead(bytes: []const u8, status: ?format.Status) !void {
    if (bytes.len > max_fixture_bytes) return error.OverBudgetCase;
    const heap = std.testing.allocator;
    const backing = try heap.alloc(u8, max_reader_memory);
    defer heap.free(backing);
    var budget = std.heap.FixedBufferAllocator.init(backing);
    const ally = budget.allocator();
    var trace = try format.read(ally, bytes);
    defer trace.deinit(ally);
    if (status) |expected| try std.testing.expectEqual(expected, trace.status);
    try checkClassification(bytes.len, &trace);
}

fn checkClassification(file_len: usize, trace: *const format.Trace) !void {
    const logical_len = if (trace.owned) |decoded| decoded.len else file_len;
    if (trace.status == .complete) {
        try std.testing.expectEqual(format.Reason.none, trace.reason);
        try std.testing.expectEqual(@as(?usize, null), trace.first_bad_offset);
        try std.testing.expectEqual(file_len, trace.verified_end_offset);
        try std.testing.expect(trace.header != null and trace.terminal != null);
    } else {
        try std.testing.expect(trace.reason != .none);
        try std.testing.expect(trace.first_bad_offset != null);
        try std.testing.expect(trace.first_bad_offset.? <= logical_len);
        try std.testing.expect(trace.verified_end_offset <= logical_len);
    }
}

test "v1 corpus preserves the documented fixture classifications" {
    const ally = std.testing.allocator;
    for (seeds) |seed| {
        errdefer std.debug.print("v1 seed: {s}\n", .{seed.path});
        const bytes = try loadFixture(seed.path);
        defer ally.free(bytes);
        try expectBoundedRead(bytes, seed.status);
        var trace = try format.read(ally, bytes);
        defer trace.deinit(ally);
        try std.testing.expectEqual(seed.status, trace.status);
        try std.testing.expectEqual(@as(u16, 1), trace.info.major);
    }
}

test "derive equivalent v2 corpus seeds from valid repository fixtures" {
    const ally = std.testing.allocator;
    for (seeds) |seed| {
        if (seed.status != .complete) continue;
        errdefer std.debug.print("v2 seed derived from: {s}\n", .{seed.path});
        const bytes = try loadFixture(seed.path);
        defer ally.free(bytes);
        if (bytes.len > max_fixture_bytes) return error.OverBudgetFixture;
        const packed_bytes = try format.container.encodeV2(ally, bytes);
        defer ally.free(packed_bytes);
        try expectBoundedRead(packed_bytes, seed.status);
        var trace = try format.read(ally, packed_bytes);
        defer trace.deinit(ally);
        try std.testing.expectEqual(format.Status.complete, trace.status);
        try std.testing.expectEqual(@as(u16, 2), trace.info.major);
        try std.testing.expectEqual(packed_bytes.len, trace.verified_end_offset);
    }
}
