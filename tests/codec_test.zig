//! Runs the format codec against every byte fixture in fixtures/ and checks
//! the result against the fixture's JSON file.

const std = @import("std");
const echo = @import("echo");
const format = echo.format;

const byte_fixtures = [_][]const u8{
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

fn readFile(gpa: std.mem.Allocator, path: []const u8) ![]u8 {
    return std.Io.Dir.cwd().readFileAlloc(std.testing.io, path, gpa, .limited(64 * 1024 * 1024));
}

const Fixture = struct {
    name: []const u8,
    data: []u8,
    parsed: std.json.Parsed(std.json.Value),

    fn load(gpa: std.mem.Allocator, name: []const u8) !Fixture {
        const echo_path = try std.fmt.allocPrint(gpa, "fixtures/{s}.echo", .{name});
        defer gpa.free(echo_path);
        const json_path = try std.fmt.allocPrint(gpa, "fixtures/{s}.json", .{name});
        defer gpa.free(json_path);
        const data = try readFile(gpa, echo_path);
        errdefer gpa.free(data);
        const text = try readFile(gpa, json_path);
        defer gpa.free(text);
        const parsed = try std.json.parseFromSlice(std.json.Value, gpa, text, .{});
        return .{ .name = name, .data = data, .parsed = parsed };
    }

    fn deinit(self: *Fixture, gpa: std.mem.Allocator) void {
        gpa.free(self.data);
        self.parsed.deinit();
    }

    fn get(self: Fixture, key: []const u8) ?std.json.Value {
        return self.parsed.value.object.get(key);
    }
};

fn int(v: std.json.Value) u64 {
    return @intCast(v.integer);
}

fn intField(v: std.json.Value, key: []const u8) u64 {
    return int(v.object.get(key).?);
}

fn expectInt(name: []const u8, key: []const u8, want: u64, got: u64) !void {
    if (want != got) {
        std.debug.print("{s}: {s} expected {d}, got {d}\n", .{ name, key, want, got });
        return error.TestExpectedEqual;
    }
}

fn expectStr(name: []const u8, key: []const u8, want: []const u8, got: []const u8) !void {
    if (!std.mem.eql(u8, want, got)) {
        std.debug.print("{s}: {s} expected {s}, got {s}\n", .{ name, key, want, got });
        return error.TestExpectedEqual;
    }
}

test "every byte fixture reads with the status, reason, and offsets of its JSON" {
    const gpa = std.testing.allocator;
    for (byte_fixtures) |name| {
        var fx = try Fixture.load(gpa, name);
        defer fx.deinit(gpa);
        var t = try format.read(gpa, fx.data);
        defer t.deinit(gpa);

        try expectStr(name, "status", fx.get("status").?.string, @tagName(t.status));
        const reason = if (fx.get("reason")) |r| r.string else "none";
        try expectStr(name, "reason", reason, @tagName(t.reason));
        if (fx.get("size")) |v| try expectInt(name, "size", int(v), fx.data.len);
        if (fx.get("first_bad_offset")) |v| try expectInt(name, "first_bad_offset", int(v), t.first_bad_offset.?);
        if (fx.get("verified_chunks")) |v| try expectInt(name, "verified_chunks", int(v), t.chunks.items.len);
        if (fx.get("verified_end_offset")) |v| try expectInt(name, "verified_end_offset", int(v), t.verified_end_offset);
        if (t.status == .complete) {
            try std.testing.expect(t.first_bad_offset == null);
            try std.testing.expect(t.terminal != null);
        }
    }
}
