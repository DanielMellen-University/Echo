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

test "chunk tables, terminal records, and header fields match the JSON" {
    const gpa = std.testing.allocator;
    for (byte_fixtures) |name| {
        var fx = try Fixture.load(gpa, name);
        defer fx.deinit(gpa);
        var t = try format.read(gpa, fx.data);
        defer t.deinit(gpa);

        if (fx.get("producer_id")) |v| try expectInt(name, "producer_id", int(v), t.header.?.producer_id);
        if (fx.get("schema_id")) |v| try expectInt(name, "schema_id", int(v), t.header.?.schema_id);
        if (fx.get("seed")) |v| try expectInt(name, "seed", int(v), t.header.?.seed);
        if (fx.get("skipped_optional_records")) |v| try expectInt(name, "skipped_optional_records", int(v), t.tally.skipped_optional);

        if (fx.get("chunks")) |chunks| {
            try expectInt(name, "chunk count", chunks.array.items.len, t.chunks.items.len);
            for (chunks.array.items, t.chunks.items) |want, got| {
                try expectInt(name, "chunk offset", intField(want, "offset"), got.offset);
                try expectInt(name, "chunk type", intField(want, "type"), @backingInt(got.chunk_type));
                try expectInt(name, "chunk seq", intField(want, "seq"), got.sequence);
                try expectInt(name, "chunk payload_len", intField(want, "payload_len"), got.payload_len);
                try expectInt(name, "chunk payload_offset", intField(want, "payload_offset"), got.offset + format.layout.chunk_header_len);
                try expectInt(name, "chunk first_tick", intField(want, "first_tick"), got.first_tick);
                try expectInt(name, "chunk event_count", intField(want, "event_count"), got.event_count);
                var hex: [8]u8 = undefined;
                _ = try std.fmt.bufPrint(&hex, "{x:0>8}", .{got.crc});
                try expectStr(name, "chunk crc32c", want.object.get("crc32c").?.string, &hex);
            }
        }

        if (fx.get("terminal")) |want| {
            const got = t.terminal.?;
            try expectInt(name, "terminal chunk_count", intField(want, "chunk_count"), got.event_chunk_count);
            try expectInt(name, "terminal event_count", intField(want, "event_count"), got.event_count);
            try expectInt(name, "terminal input_count", intField(want, "input_count"), got.input_count);
            try expectInt(name, "terminal observation_count", intField(want, "observation_count"), got.observation_count);
            try expectInt(name, "terminal checkpoint_count", intField(want, "checkpoint_count"), got.checkpoint_count);
            try expectInt(name, "terminal status", intField(want, "status"), got.status);
            const last = t.chunks.items[t.chunks.items.len - 1];
            try expectInt(name, "terminal final_tick", intField(want, "final_tick"), last.first_tick);
        }
    }
}

test "decoded events match the JSON event lists" {
    const gpa = std.testing.allocator;
    for (byte_fixtures) |name| {
        var fx = try Fixture.load(gpa, name);
        defer fx.deinit(gpa);
        const events = fx.get("events") orelse continue;
        var t = try format.read(gpa, fx.data);
        defer t.deinit(gpa);

        try expectInt(name, "event count", events.array.items.len, t.events.items.len);
        for (events.array.items, t.events.items) |want, got| {
            try expectInt(name, "event chunk", intField(want, "chunk"), got.chunk);
            try expectInt(name, "event class", intField(want, "cls"), @backingInt(got.event.class));
            try expectInt(name, "event flags", intField(want, "flags"), got.event.flags);
            try expectInt(name, "event tick", intField(want, "tick"), got.event.tick);
            try expectInt(name, "event ordinal", intField(want, "ordinal"), got.event.ordinal);
            const hex = want.object.get("payload").?.string;
            const buf = try gpa.alloc(u8, hex.len / 2);
            defer gpa.free(buf);
            const payload = try std.fmt.hexToBytes(buf, hex);
            try std.testing.expectEqualSlices(u8, payload, got.event.payload);
        }
    }
}

/// Writes the decoded events of a trace again, closing chunks where the
/// original closed them.
fn reencode(gpa: std.mem.Allocator, t: format.Trace) ![]u8 {
    var w = try format.Writer.init(gpa, .{ .header = t.header.? });
    defer w.deinit();
    var current: ?u32 = null;
    for (t.events.items) |e| {
        if (current != null and current.? != e.chunk) try w.endChunk();
        current = e.chunk;
        try w.append(e.event);
    }
    return w.finish();
}

test "encoding the decoded events of the valid fixtures reproduces their bytes" {
    const gpa = std.testing.allocator;
    var checked: usize = 0;
    for (byte_fixtures) |name| {
        var fx = try Fixture.load(gpa, name);
        defer fx.deinit(gpa);
        var t = try format.read(gpa, fx.data);
        defer t.deinit(gpa);
        if (t.status != .complete) continue;
        const again = try reencode(gpa, t);
        defer gpa.free(again);
        std.testing.expectEqualSlices(u8, fx.data, again) catch |e| {
            std.debug.print("{s}: re-encoded bytes differ\n", .{name});
            return e;
        };
        checked += 1;
    }
    try std.testing.expectEqual(@as(usize, 4), checked);
}

test "rebuilt chunk indexes match the index fixtures and repeat exactly" {
    const gpa = std.testing.allocator;
    const index_fixtures = [_][]const u8{
        "fixtures/index/seeded-jobqueue.index.json",
        "fixtures/index/truncated-payload.index.json",
    };
    for (index_fixtures) |path| {
        const text = try readFile(gpa, path);
        defer gpa.free(text);
        const parsed = try std.json.parseFromSlice(std.json.Value, gpa, text, .{});
        defer parsed.deinit();
        const source = try std.fmt.allocPrint(gpa, "fixtures/{s}", .{parsed.value.object.get("source").?.string});
        defer gpa.free(source);
        const data = try readFile(gpa, source);
        defer gpa.free(data);

        const first = try format.rebuildIndex(gpa, data);
        defer gpa.free(first);
        const second = try format.rebuildIndex(gpa, data);
        defer gpa.free(second);
        try std.testing.expectEqualSlices(format.index.Entry, first, second);

        const want = parsed.value.object.get("index").?.array.items;
        try expectInt(path, "index length", want.len, first.len);
        for (want, first) |w, got| {
            try expectInt(path, "seq", intField(w, "seq"), got.sequence);
            try expectInt(path, "offset", intField(w, "offset"), got.offset);
            try expectInt(path, "first_tick", intField(w, "first_tick"), got.first_tick);
            try expectInt(path, "event_count", intField(w, "event_count"), got.event_count);
            try expectInt(path, "type", intField(w, "type"), @backingInt(got.chunk_type));
        }
    }
}

test "the verified prefix of an incomplete fixture reads back cleanly" {
    const gpa = std.testing.allocator;
    for (byte_fixtures) |name| {
        var fx = try Fixture.load(gpa, name);
        defer fx.deinit(gpa);
        var t = try format.read(gpa, fx.data);
        defer t.deinit(gpa);
        if (t.status != .incomplete) continue;
        // Cutting at the verified end leaves a trace that stops on a clean
        // chunk boundary with the same chunks and events.
        var p = try format.read(gpa, fx.data[0..t.verified_end_offset]);
        defer p.deinit(gpa);
        try expectStr(name, "prefix reason", "missing_terminal", @tagName(p.reason));
        try expectInt(name, "prefix chunks", t.chunks.items.len, p.chunks.items.len);
        try expectInt(name, "prefix events", t.events.items.len, p.events.items.len);
    }
}

test "the seeded fixture can be read from any indexed chunk" {
    const gpa = std.testing.allocator;
    var fx = try Fixture.load(gpa, "seeded-jobqueue");
    defer fx.deinit(gpa);
    var t = try format.read(gpa, fx.data);
    defer t.deinit(gpa);
    const entries = try format.rebuildIndex(gpa, fx.data);
    defer gpa.free(entries);
    // Every event at or after a tick lives in or after the chunk findTick picks.
    for (0..13) |tick| {
        const start = format.index.findTick(entries, tick).?;
        for (t.events.items) |e| {
            if (e.event.tick >= tick) try std.testing.expect(e.chunk >= entries[start].sequence);
        }
    }
}

test "v1 fixture bytes match the pinned SHA-256 digests" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    const list = try readFile(gpa, "fixtures/v1.sha256");
    defer gpa.free(list);

    var lines = std.mem.tokenizeScalar(u8, list, '\n');
    var checked: usize = 0;
    var traces: usize = 0;
    while (lines.next()) |line| {
        const sep = std.mem.indexOf(u8, line, "  ") orelse return error.BadDigestList;
        const want = line[0..sep];
        const path = line[sep + 2 ..];
        try std.testing.expectEqual(@as(usize, 64), want.len);

        const data = try readFile(gpa, path);
        defer gpa.free(data);
        var digest: [32]u8 = undefined;
        std.crypto.hash.sha2.Sha256.hash(data, &digest, .{});
        const got = std.fmt.bytesToHex(digest, .lower);
        std.testing.expectEqualStrings(want, &got) catch |e| {
            std.debug.print("{s}: expected {s}, got {s}\n", .{ path, want, &got });
            return e;
        };
        checked += 1;
        if (std.mem.endsWith(u8, path, ".echo")) traces += 1;
    }
    try std.testing.expectEqual(@as(usize, 23), checked);
    try std.testing.expectEqual(@as(usize, 20), traces);

    // Every checked-in trace fixture is pinned.
    var dir = try std.Io.Dir.cwd().openDir(io, "fixtures", .{ .iterate = true });
    defer dir.close(io);
    var it = dir.iterate();
    var found: usize = 0;
    while (try it.next(io)) |entry| {
        if (entry.kind == .file and std.mem.endsWith(u8, entry.name, ".echo")) found += 1;
    }
    try std.testing.expectEqual(traces, found);
}

test "package version in build.zig.zon matches the library version" {
    const gpa = std.testing.allocator;
    const zon = try readFile(gpa, "build.zig.zon");
    defer gpa.free(zon);
    const want = try std.fmt.allocPrint(gpa, ".version = \"{s}\",", .{echo.version});
    defer gpa.free(want);
    try std.testing.expect(std.mem.indexOf(u8, zon, want) != null);
}
