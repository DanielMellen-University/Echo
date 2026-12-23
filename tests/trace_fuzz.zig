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
    var harness = try Harness.init();
    defer harness.deinit();
    try harness.check(bytes, status);
}

const Harness = struct {
    backing: []u8,

    fn init() !Harness {
        return .{ .backing = try std.testing.allocator.alloc(u8, max_reader_memory) };
    }

    fn deinit(self: Harness) void {
        std.testing.allocator.free(self.backing);
    }

    fn check(self: Harness, bytes: []const u8, status: ?format.Status) !void {
        const found = try self.inspect(bytes);
        if (status) |expected| try std.testing.expectEqual(expected, found);
    }

    fn checkStatusNotComplete(self: Harness, bytes: []const u8) !void {
        try std.testing.expect(try self.inspect(bytes) != .complete);
    }

    fn inspect(self: Harness, bytes: []const u8) !format.Status {
        if (bytes.len > max_fixture_bytes) return error.OverBudgetCase;
        var budget = std.heap.FixedBufferAllocator.init(self.backing);
        const ally = budget.allocator();
        var trace = try format.read(ally, bytes);
        defer trace.deinit(ally);
        try checkClassification(bytes.len, &trace);
        try checkChunkBoundaries(bytes, &trace);
        try checkEventBoundaries(bytes, &trace);
        try checkTallyAndOrder(&trace);
        return trace.status;
    }
};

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

fn checkChunkBoundaries(file: []const u8, trace: *const format.Trace) !void {
    const logical = trace.owned orelse file;
    var offset = trace.header_len;
    for (trace.chunks.items, 0..) |ch, sequence| {
        try std.testing.expectEqual(sequence, @as(usize, ch.sequence));
        try std.testing.expectEqual(offset, ch.offset);
        try std.testing.expect(offset <= logical.len);
        const length = format.layout.chunk_overhead + @as(usize, ch.payload_len);
        try std.testing.expect(length <= logical.len - offset);
        offset += length;
        if (ch.chunk_type == .terminal) {
            try std.testing.expectEqual(sequence + 1, trace.chunks.items.len);
        }
    }
    if (trace.chunks.items.len > 0) {
        const verified_len = if (trace.status == .complete and trace.owned != null) file.len else offset;
        try std.testing.expectEqual(verified_len, trace.verified_end_offset);
    }
}

fn checkEventBoundaries(file: []const u8, trace: *const format.Trace) !void {
    const logical = trace.owned orelse file;
    for (trace.events.items) |item| {
        try std.testing.expect(item.chunk < trace.chunks.items.len);
        const owner = trace.chunks.items[item.chunk];
        try std.testing.expectEqual(format.ChunkType.events, owner.chunk_type);
        const first = owner.offset + format.layout.chunk_header_len;
        const last = first + owner.payload_len;
        try std.testing.expect(item.offset >= first and item.offset <= last);
        try std.testing.expect(item.event.encodedLen() <= last - item.offset);
        const payload_start = item.offset + format.layout.event_header_len;
        try std.testing.expectEqualSlices(u8, logical[payload_start..][0..item.event.payload.len], item.event.payload);
    }
}

fn checkTallyAndOrder(trace: *const format.Trace) !void {
    var inputs: u64 = 0;
    var observations: u64 = 0;
    var checkpoints: u64 = 0;
    var optional: u64 = 0;
    var previous: ?format.Event = null;
    for (trace.events.items) |item| {
        const ev = item.event;
        if (previous) |last| try std.testing.expect(ev.tick > last.tick or
            (ev.tick == last.tick and ev.ordinal > last.ordinal));
        previous = ev;
        switch (ev.class) {
            .input => inputs += 1,
            .observation => observations += 1,
            .checkpoint => checkpoints += 1,
            else => {
                try std.testing.expect(ev.isOptional());
                optional += 1;
            },
        }
    }
    try std.testing.expectEqual(inputs, trace.tally.inputs);
    try std.testing.expectEqual(observations, trace.tally.observations);
    try std.testing.expectEqual(checkpoints, trace.tally.checkpoints);
    try std.testing.expectEqual(optional, trace.tally.skipped_optional);
    try std.testing.expectEqual(@as(u64, trace.events.items.len), trace.tally.events);
    try std.testing.expectEqual(if (previous) |last| last.tick else 0, trace.tally.finalTick());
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

test "v1 strict prefixes never masquerade as a complete trace" {
    const ally = std.testing.allocator;
    var harness = try Harness.init();
    defer harness.deinit();
    for (seeds) |seed| {
        if (seed.status != .complete) continue;
        const bytes = try loadFixture(seed.path);
        defer ally.free(bytes);
        for (0..bytes.len) |n| {
            errdefer std.debug.print("v1 prefix: {s} length={d}\\n", .{ seed.path, n });
            const expected: format.Status = if (n < format.layout.file_header_len) .corrupt else .incomplete;
            try harness.check(bytes[0..n], expected);
        }
    }
}

test "v2 strict prefixes never verify as a complete trace" {
    const ally = std.testing.allocator;
    var harness = try Harness.init();
    defer harness.deinit();
    for (seeds) |seed| {
        if (seed.status != .complete) continue;
        const bytes = try loadFixture(seed.path);
        defer ally.free(bytes);
        const encoded = try format.container.encodeV2(ally, bytes);
        defer ally.free(encoded);
        for (0..encoded.len) |n| {
            errdefer std.debug.print("v2 prefix: {s} length={d}\n", .{ seed.path, n });
            // Leading prefixes lack the format selector and use the v1 short-file decision.
            // Later cuts may end with a partial footer and legitimately be corrupt.
            try harness.checkStatusNotComplete(encoded[0..n]);
        }
    }
}

const Corpus = struct {
    bytes: []const u8,
    owned: ?[]u8,

    fn init(source: []const u8, major: u16) !Corpus {
        if (major == 1) return .{ .bytes = source, .owned = null };
        const encoded = try format.container.encodeV2(std.testing.allocator, source);
        return .{ .bytes = encoded, .owned = encoded };
    }

    fn deinit(self: Corpus) void {
        if (self.owned) |encoded| std.testing.allocator.free(encoded);
    }
};

test "complete seeds reject single-bit corruption in both containers" {
    const ally = std.testing.allocator;
    var harness = try Harness.init();
    defer harness.deinit();
    for (seeds) |seed| {
        if (seed.status != .complete) continue;
        const bytes = try loadFixture(seed.path);
        defer ally.free(bytes);
        for ([_]u16{ 1, 2 }) |major| {
            const corpus = try Corpus.init(bytes, major);
            defer corpus.deinit();
            const copy = try ally.dupe(u8, corpus.bytes);
            defer ally.free(copy);
            // The format reserves some v1 header fields without validating
            // them. This operation stays in the framed chunk data for v1.
            const first: usize = if (major == 1) format.layout.file_header_len else 0;
            for (first..copy.len) |offset| {
                errdefer std.debug.print("bit flip: {s} v{d} offset={d}\n", .{ seed.path, major, offset });
                copy[offset] ^= 1;
                try harness.checkStatusNotComplete(copy);
                copy[offset] ^= 1;
            }
        }
    }
}

test "complete traces stop at their own end when ordinary bytes follow" {
    const ally = std.testing.allocator;
    var harness = try Harness.init();
    defer harness.deinit();
    for (seeds) |seed| {
        if (seed.status != .complete) continue;
        const bytes = try loadFixture(seed.path);
        defer ally.free(bytes);
        for ([_]u16{ 1, 2 }) |major| {
            const corpus = try Corpus.init(bytes, major);
            defer corpus.deinit();
            for ([_][]const u8{ "\x00", "\xff\xff\xff", "ordinary trailing suffix" }) |suffix| {
                errdefer std.debug.print("trailing bytes: {s} v{d} suffix_len={d}\n", .{ seed.path, major, suffix.len });
                const extended = try std.mem.concat(ally, u8, &.{ corpus.bytes, suffix });
                defer ally.free(extended);
                try harness.check(extended, .corrupt);
            }
        }
    }
}

test "unrelated short data terminates with bounded diagnostics" {
    var harness = try Harness.init();
    defer harness.deinit();
    var buffer: [128]u8 = undefined;
    for ([_]u8{ 0, 0xff, 0xa5 }) |value| {
        @memset(&buffer, value);
        for (0..buffer.len + 1) |n| {
            errdefer std.debug.print("short ordinary data: byte={x} length={d}\n", .{ value, n });
            try harness.check(buffer[0..n], .corrupt);
        }
    }
}

const Mutation = enum {
    sparse,
    delete_span,
    insert_span,
    repeat_span,
    replace_span,
};

const mutation_rounds = 32;
const fixed_seed: u64 = 0x4543484f_0000ec08;

// A fixed number of generator draws per edit, without rejection loops.
fn choose(rng: *echo.SplitMix64, count: usize) usize {
    std.debug.assert(count > 0);
    return @intCast(rng.next() % count);
}

fn mutate(dst: []u8, bytes: []const u8, kind: Mutation, rng: *echo.SplitMix64) []const u8 {
    @memcpy(dst[0..bytes.len], bytes);
    return switch (kind) {
        .sparse => sparse(dst[0..bytes.len], rng),
        .delete_span => removeSpan(dst, bytes, rng),
        .insert_span => insertSpan(dst, bytes, rng),
        .repeat_span => repeatSpan(dst, bytes, rng),
        .replace_span => replaceSpan(dst[0..bytes.len], rng),
    };
}

fn sparse(bytes: []u8, rng: *echo.SplitMix64) []const u8 {
    if (bytes.len == 0) return bytes;
    const edits = 1 + choose(rng, 6);
    for (0..edits) |_| {
        const offset = choose(rng, bytes.len);
        bytes[offset] ^= @as(u8, 1) << @as(u3, @intCast(choose(rng, 8)));
    }
    return bytes;
}

fn runMutationMatrix(kind: Mutation) !void {
    const ally = std.testing.allocator;
    var harness = try Harness.init();
    defer harness.deinit();
    var scratch: [max_fixture_bytes]u8 = undefined;
    for (seeds, 0..) |seed, seed_index| {
        const bytes = try loadFixture(seed.path);
        defer ally.free(bytes);
        for ([_]u16{ 1, 2 }) |major| {
            if (major == 2 and seed.status != .complete) continue;
            const corpus = try Corpus.init(bytes, major);
            defer corpus.deinit();
            if (corpus.bytes.len > scratch.len) return error.OverBudgetFixture;
            const seed_value = fixed_seed ^ (@as(u64, major) << 32) ^ @as(u64, seed_index);
            var rng = echo.SplitMix64.init(seed_value);
            for (0..mutation_rounds) |round| {
                errdefer std.debug.print("seed={x} fixture={s} v{d} edit={s} round={d}\n", .{
                    seed_value, seed.path, major, @tagName(kind), round,
                });
                const mutated = mutate(&scratch, corpus.bytes, kind, &rng);
                try harness.check(mutated, null);
            }
        }
    }
}

test "seeded sparse edits exercise v1 and v2 fixture variants" {
    try runMutationMatrix(.sparse);
}

fn removeSpan(dst: []u8, bytes: []const u8, rng: *echo.SplitMix64) []const u8 {
    if (bytes.len == 0) return dst[0..0];
    const start = choose(rng, bytes.len);
    const count = 1 + choose(rng, @min(16, bytes.len - start));
    @memcpy(dst[start .. bytes.len - count], bytes[start + count ..]);
    return dst[0 .. bytes.len - count];
}

test "seeded span deletion exercises shifted framing in either format" {
    try runMutationMatrix(.delete_span);
}

fn insertSpan(dst: []u8, bytes: []const u8, rng: *echo.SplitMix64) []const u8 {
    const available = @min(16, dst.len - bytes.len);
    if (available == 0) return dst[0..bytes.len];
    const start = choose(rng, bytes.len + 1);
    const count = 1 + choose(rng, available);
    for (dst[start..][0..count]) |*b| b.* = @truncate(rng.next());
    @memcpy(dst[start + count ..][0 .. bytes.len - start], bytes[start..]);
    return dst[0 .. bytes.len + count];
}

test "seeded insertion stays within the case buffer budget" {
    try runMutationMatrix(.insert_span);
}

fn repeatSpan(dst: []u8, bytes: []const u8, rng: *echo.SplitMix64) []const u8 {
    const available = @min(16, dst.len - bytes.len);
    if (bytes.len == 0 or available == 0) return dst[0..bytes.len];
    const start = choose(rng, bytes.len);
    const count = 1 + choose(rng, @min(available, bytes.len - start));
    const end = start + count;
    @memcpy(dst[end .. end + count], bytes[start..end]);
    @memcpy(dst[end + count ..][0 .. bytes.len - end], bytes[end..]);
    return dst[0 .. bytes.len + count];
}

test "seeded repeated spans do not expose unchecked events" {
    try runMutationMatrix(.repeat_span);
}

fn replaceSpan(bytes: []u8, rng: *echo.SplitMix64) []const u8 {
    if (bytes.len == 0) return bytes;
    const offset = choose(rng, bytes.len);
    const count = 1 + choose(rng, @min(32, bytes.len - offset));
    @memset(bytes[offset..][0..count], if (choose(rng, 2) == 0) 0 else 0xff);
    return bytes;
}

test "seeded repeated-byte replacement exercises empty and saturated fields" {
    try runMutationMatrix(.replace_span);
}

test "v1 and v2 give the same event offsets and optional records on every complete seed" {
    const ally = std.testing.allocator;
    for (seeds) |seed| {
        if (seed.status != .complete) continue;
        errdefer std.debug.print("container parity: {s}\n", .{seed.path});
        const bytes = try loadFixture(seed.path);
        defer ally.free(bytes);
        const encoded = try format.container.encodeV2(ally, bytes);
        defer ally.free(encoded);
        var logical = try format.read(ally, bytes);
        defer logical.deinit(ally);
        var packed_trace = try format.read(ally, encoded);
        defer packed_trace.deinit(ally);

        try std.testing.expectEqualDeep(logical.tally, packed_trace.tally);
        try std.testing.expectEqualDeep(logical.terminal, packed_trace.terminal);
        try std.testing.expectEqualDeep(logical.chunks.items, packed_trace.chunks.items);
        try std.testing.expectEqualDeep(logical.events.items, packed_trace.events.items);
    }
}

fn checkIndexProjection(bytes: []const u8) !void {
    const ally = std.testing.allocator;
    var full = try format.read(ally, bytes);
    defer full.deinit(ally);
    const index = try format.rebuildIndex(ally, bytes);
    defer ally.free(index);
    try std.testing.expectEqual(full.chunks.items.len, index.len);
    for (full.chunks.items, index) |ch, idx| {
        try std.testing.expectEqual(ch.sequence, idx.sequence);
        try std.testing.expectEqual(ch.offset, idx.offset);
        try std.testing.expectEqual(ch.chunk_type, idx.chunk_type);
        try std.testing.expectEqual(ch.first_tick, idx.first_tick);
        try std.testing.expectEqual(ch.event_count, idx.event_count);
    }
}

test "the public index projects only the verified corpus chunks" {
    const ally = std.testing.allocator;
    for (seeds) |seed| {
        errdefer std.debug.print("index projection: {s}\n", .{seed.path});
        const bytes = try loadFixture(seed.path);
        defer ally.free(bytes);
        try checkIndexProjection(bytes);
        if (seed.status == .complete) {
            const encoded = try format.container.encodeV2(ally, bytes);
            defer ally.free(encoded);
            try checkIndexProjection(encoded);
            try checkIndexProjection(encoded[0 .. encoded.len - 1]);
        }
    }
}

test "all five mutation sequences are deterministic for a fixed seed" {
    const input = "plain synthetic sample";
    var a: [64]u8 = undefined;
    var b: [64]u8 = undefined;
    for ([_]Mutation{ .sparse, .delete_span, .insert_span, .repeat_span, .replace_span }) |kind| {
        var left = echo.SplitMix64.init(fixed_seed);
        var right = echo.SplitMix64.init(fixed_seed);
        for (0..mutation_rounds) |_| {
            const l = mutate(&a, input, kind, &left);
            const r = mutate(&b, input, kind, &right);
            try std.testing.expectEqualSlices(u8, l, r);
            try std.testing.expectEqual(left.state, right.state);
        }
    }
}

test "format 2 recovery keeps the verified end before ordinary trailing data" {
    const ally = std.testing.allocator;
    const plain = try loadFixture("fixtures/minimal-closed.echo");
    defer ally.free(plain);
    const encoded = try format.container.encodeV2(ally, plain);
    defer ally.free(encoded);
    // Tiny synthetic trailer with text that resembles footer delimiters.
    // Only the original fixture's footer is valid.
    const appended = try std.mem.concat(ally, u8, &.{
        encoded,                        "notes: ",          format.layout.footer_start_magic, " and ",
        format.layout.footer_end_magic, " shown as labels",
    });
    defer ally.free(appended);
    var trace = try format.read(ally, appended);
    defer trace.deinit(ally);
    try std.testing.expectEqual(format.Status.corrupt, trace.status);
    try std.testing.expectEqual(format.Reason.trailing_bytes, trace.reason);
    try std.testing.expectEqual(@as(?usize, encoded.len), trace.first_bad_offset);
    try std.testing.expectEqual(format.reader.DigestStatus.verified, trace.info.digest);
    try std.testing.expectEqual(@as(usize, 0), trace.chunks.items.len);
}
