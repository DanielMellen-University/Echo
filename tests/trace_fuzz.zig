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

test "v1 corpus preserves the documented fixture classifications" {
    const ally = std.testing.allocator;
    for (seeds) |seed| {
        errdefer std.debug.print("v1 seed: {s}\n", .{seed.path});
        const bytes = try loadFixture(seed.path);
        defer ally.free(bytes);
        if (bytes.len > max_fixture_bytes) return error.OverBudgetFixture;
        var trace = try format.read(ally, bytes);
        defer trace.deinit(ally);
        try std.testing.expectEqual(seed.status, trace.status);
        try std.testing.expectEqual(@as(u16, 1), trace.info.major);
    }
}
