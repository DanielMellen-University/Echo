//! Checks the shared fixtures in fixtures/ against an independent reader.
//!
//! This reader exists only for the fixture checks. It confirms that the
//! checked-in bytes, checksums, and expected results agree with DESIGN.md.
//! The real implementation is the codec in src/format/, which
//! tests/codec_test.zig checks against the same fixtures.

const std = @import("std");
const echo = @import("echo");

const file_header_len = 36;
const chunk_header_len = 32;
const chunk_trailer_len = 8;
const max_chunk_payload = 16 * 1024 * 1024;

const Status = enum { complete, incomplete, corrupt };

const Reason = enum {
    none,
    short_file_header,
    bad_magic,
    unsupported_major,
    unverified_tail,
    missing_terminal,
    bad_checksum,
    trailing_bytes,
    chunk_too_large,
    event_spill,
    event_count_mismatch,
    unknown_required_record,
    backwards_tick,
    duplicate_ordinal,
    bad_terminal,
    sequence_mismatch,
};

const Event = struct {
    class: u8,
    flags: u8,
    tick: u64,
    ordinal: u32,
    payload: []const u8,
};

const Result = struct {
    status: Status,
    reason: Reason = .none,
    first_bad_offset: ?usize = null,
    verified_chunks: u32 = 0,
    events: std.ArrayList(Event) = .empty,
    skipped_optional: u32 = 0,
};

fn le16(b: []const u8, off: usize) u16 {
    return std.mem.readInt(u16, b[off..][0..2], .little);
}
fn le32(b: []const u8, off: usize) u32 {
    return std.mem.readInt(u32, b[off..][0..4], .little);
}
fn le64(b: []const u8, off: usize) u64 {
    return std.mem.readInt(u64, b[off..][0..8], .little);
}

fn fail(r: *Result, reason: Reason, off: usize) Result {
    r.status = .corrupt;
    r.reason = reason;
    r.first_bad_offset = off;
    return r.*;
}

fn incomplete(r: *Result, reason: Reason, off: usize) Result {
    r.status = .incomplete;
    r.reason = reason;
    r.first_bad_offset = off;
    return r.*;
}

fn scan(gpa: std.mem.Allocator, data: []const u8) !Result {
    var r = Result{ .status = .complete };

    if (data.len < file_header_len) return fail(&r, .short_file_header, 0);
    if (!std.mem.eql(u8, data[0..4], "ECHO")) return fail(&r, .bad_magic, 0);
    if (le16(data, 4) != echo.format_major) return fail(&r, .unsupported_major, 4);
    const header_len = le16(data, 8);
    if (header_len < file_header_len or header_len > data.len) return fail(&r, .short_file_header, 8);

    var off: usize = header_len;
    var expected_seq: u32 = 0;
    var have_prev = false;
    var prev_tick: u64 = 0;
    var prev_ordinal: u32 = 0;
    var counts = [3]u64{ 0, 0, 0 };
    var total: u64 = 0;
    var last_tick: u64 = 0;
    var event_chunks: u64 = 0;

    while (true) {
        if (off == data.len) return incomplete(&r, .missing_terminal, off);
        if (data.len - off < chunk_header_len) return incomplete(&r, .unverified_tail, off);
        if (!std.mem.eql(u8, data[off..][0..4], "ECHC")) return incomplete(&r, .unverified_tail, off);
        const ctype = le16(data, off + 4);
        const seq = le32(data, off + 8);
        const payload_len = le32(data, off + 12);
        const chunk_first_tick = le64(data, off + 16);
        const event_count = le32(data, off + 24);
        if (payload_len > max_chunk_payload) return fail(&r, .chunk_too_large, off);
        const end = off + chunk_header_len + payload_len;
        if (data.len - off < chunk_header_len + payload_len + chunk_trailer_len) return incomplete(&r, .unverified_tail, off);
        const stored_crc = le32(data, end);
        if (stored_crc != echo.crc32c.checksum(data[off..end])) return fail(&r, .bad_checksum, off);
        if (!std.mem.eql(u8, data[end + 4 ..][0..4], "EHCE")) return incomplete(&r, .unverified_tail, off);
        if (seq != expected_seq) return fail(&r, .sequence_mismatch, off);
        const payload = data[off + chunk_header_len .. end];

        if (ctype == 2) {
            if (payload.len != 44) return fail(&r, .bad_terminal, off);
            const ok = le64(payload, 0) == event_chunks and
                le64(payload, 8) == total and
                le64(payload, 16) == counts[0] and
                le64(payload, 24) == counts[1] and
                le64(payload, 32) == counts[2] and
                chunk_first_tick == last_tick and
                event_count == 0;
            if (!ok) return fail(&r, .bad_terminal, off);
            const next = end + chunk_trailer_len;
            if (next != data.len) return fail(&r, .trailing_bytes, next);
            r.status = .complete;
            return r;
        }
        if (ctype != 1) return fail(&r, .bad_terminal, off);

        var p: usize = 0;
        var seen: u32 = 0;
        var first_in_chunk = true;
        while (p < payload.len) {
            if (payload.len - p < 4) return fail(&r, .event_spill, off);
            const body_len = le32(payload, p);
            if (body_len < 20 or body_len > payload.len - p - 4) return fail(&r, .event_spill, off);
            const body = payload[p + 4 ..][0..body_len];
            const class = body[0];
            const flags = body[1];
            const tick = le64(body, 4);
            const ordinal = le32(body, 12);
            const plen = le32(body, 16);
            if (plen != body_len - 20) return fail(&r, .event_spill, off);
            if (first_in_chunk and tick != chunk_first_tick) return fail(&r, .event_count_mismatch, off);
            first_in_chunk = false;
            if (have_prev) {
                if (tick < prev_tick) return fail(&r, .backwards_tick, off + chunk_header_len + p);
                if (tick == prev_tick and ordinal <= prev_ordinal) return fail(&r, .duplicate_ordinal, off + chunk_header_len + p);
            }
            prev_tick = tick;
            prev_ordinal = ordinal;
            have_prev = true;
            last_tick = tick;
            const known = class >= 1 and class <= 3;
            if (!known and (flags & 1) == 0) return fail(&r, .unknown_required_record, off + chunk_header_len + p);
            if (!known) r.skipped_optional += 1;
            if (known) counts[class - 1] += 1;
            total += 1;
            try r.events.append(gpa, .{ .class = class, .flags = flags, .tick = tick, .ordinal = ordinal, .payload = body[20..] });
            seen += 1;
            p += 4 + body_len;
        }
        if (seen != event_count) return fail(&r, .event_count_mismatch, off);
        event_chunks += 1;
        r.verified_chunks += 1;
        expected_seq += 1;
        off = end + chunk_trailer_len;
    }
}

fn readFixture(gpa: std.mem.Allocator, path: []const u8) ![]u8 {
    return std.Io.Dir.cwd().readFileAlloc(std.testing.io, path, gpa, .limited(64 * 1024 * 1024));
}

const Case = struct {
    file: []const u8,
    status: Status,
    reason: Reason = .none,
};

test "trace fixtures report the expected status" {
    const gpa = std.testing.allocator;
    const cases = [_]Case{
        .{ .file = "fixtures/minimal-closed.echo", .status = .complete },
        .{ .file = "fixtures/seeded-jobqueue.echo", .status = .complete },
        .{ .file = "fixtures/unknown-optional.echo", .status = .complete },
        .{ .file = "fixtures/other-producer.echo", .status = .complete },
        .{ .file = "fixtures/truncated-header.echo", .status = .incomplete, .reason = .unverified_tail },
        .{ .file = "fixtures/truncated-payload.echo", .status = .incomplete, .reason = .unverified_tail },
        .{ .file = "fixtures/truncated-checksum.echo", .status = .incomplete, .reason = .unverified_tail },
        .{ .file = "fixtures/truncated-end_marker.echo", .status = .incomplete, .reason = .unverified_tail },
        .{ .file = "fixtures/missing-terminal.echo", .status = .incomplete, .reason = .missing_terminal },
        .{ .file = "fixtures/truncated-file-header.echo", .status = .corrupt, .reason = .short_file_header },
        .{ .file = "fixtures/trailing-bytes.echo", .status = .corrupt, .reason = .trailing_bytes },
        .{ .file = "fixtures/bad-checksum.echo", .status = .corrupt, .reason = .bad_checksum },
        .{ .file = "fixtures/bad-checksum-middle.echo", .status = .corrupt, .reason = .bad_checksum },
        .{ .file = "fixtures/unsupported-major.echo", .status = .corrupt, .reason = .unsupported_major },
        .{ .file = "fixtures/unknown-required.echo", .status = .corrupt, .reason = .unknown_required_record },
        .{ .file = "fixtures/oversized-chunk.echo", .status = .corrupt, .reason = .chunk_too_large },
        .{ .file = "fixtures/event-spill.echo", .status = .corrupt, .reason = .event_spill },
        .{ .file = "fixtures/event-count-mismatch.echo", .status = .corrupt, .reason = .event_count_mismatch },
        .{ .file = "fixtures/backwards-tick.echo", .status = .corrupt, .reason = .backwards_tick },
        .{ .file = "fixtures/duplicate-ordinal.echo", .status = .corrupt, .reason = .duplicate_ordinal },
    };
    for (cases) |c| {
        const data = try readFixture(gpa, c.file);
        defer gpa.free(data);
        var res = try scan(gpa, data);
        defer res.events.deinit(gpa);
        std.testing.expectEqual(c.status, res.status) catch |e| {
            std.debug.print("{s}: expected {s}, got {s} ({s})\n", .{ c.file, @tagName(c.status), @tagName(res.status), @tagName(res.reason) });
            return e;
        };
        if (c.status != .complete) try std.testing.expectEqual(c.reason, res.reason);
    }
}

test "seeded trace decodes to the checked-in event list" {
    const gpa = std.testing.allocator;
    const data = try readFixture(gpa, "fixtures/seeded-jobqueue.echo");
    defer gpa.free(data);
    var res = try scan(gpa, data);
    defer res.events.deinit(gpa);
    try std.testing.expectEqual(Status.complete, res.status);
    try std.testing.expectEqual(@as(usize, 32), res.events.items.len);
    try std.testing.expectEqual(@as(u32, 1), res.skipped_optional);

    // Compare against the transcript of the clean run, which lists the same
    // records in the same order without the optional opaque record.
    const transcript = try readFixture(gpa, "fixtures/replay/clean.transcript");
    defer gpa.free(transcript);
    var lines = std.mem.tokenizeScalar(u8, transcript, '\n');
    var i: usize = 0;
    while (lines.next()) |line| {
        while (i < res.events.items.len and !(res.events.items[i].class >= 1 and res.events.items[i].class <= 3)) i += 1;
        try std.testing.expect(i < res.events.items.len);
        const ev = res.events.items[i];
        var parts = std.mem.tokenizeScalar(u8, line, ' ');
        const tick = try std.fmt.parseInt(u64, parts.next().?, 10);
        const ordinal = try std.fmt.parseInt(u32, parts.next().?, 10);
        const name = parts.next().?;
        const hex = parts.next().?;
        const class: u8 = if (std.mem.eql(u8, name, "input")) 1 else if (std.mem.eql(u8, name, "observation")) 2 else 3;
        try std.testing.expectEqual(tick, ev.tick);
        try std.testing.expectEqual(ordinal, ev.ordinal);
        try std.testing.expectEqual(class, ev.class);
        const payload = try gpa.alloc(u8, hex.len / 2);
        defer gpa.free(payload);
        _ = try std.fmt.hexToBytes(payload, hex);
        try std.testing.expectEqualSlices(u8, payload, ev.payload);
        i += 1;
    }
}

test "checkpoint digests match the canonical state bytes" {
    const gpa = std.testing.allocator;
    const state = try readFixture(gpa, "fixtures/canonical/state-tick6.bin");
    defer gpa.free(state);
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(state, &digest, .{});
    const hex = std.fmt.bytesToHex(digest, .lower);

    const transcript = try readFixture(gpa, "fixtures/replay/clean.transcript");
    defer gpa.free(transcript);
    var lines = std.mem.tokenizeScalar(u8, transcript, '\n');
    var found = false;
    while (lines.next()) |line| {
        if (std.mem.startsWith(u8, line, "6 ") and std.mem.indexOf(u8, line, " checkpoint ") != null) {
            try std.testing.expect(std.mem.endsWith(u8, line, &hex));
            found = true;
        }
    }
    try std.testing.expect(found);
}

test "divergence fixture differs first at tick 6 and converges at the end" {
    const gpa = std.testing.allocator;
    const clean = try readFixture(gpa, "fixtures/replay/clean.transcript");
    defer gpa.free(clean);
    const diverged = try readFixture(gpa, "fixtures/replay/diverged.transcript");
    defer gpa.free(diverged);

    var a = std.mem.tokenizeScalar(u8, clean, '\n');
    var b = std.mem.tokenizeScalar(u8, diverged, '\n');
    var first: ?u64 = null;
    var last_a: []const u8 = "";
    var last_b: []const u8 = "";
    while (true) {
        const la = a.next();
        const lb = b.next();
        if (la == null and lb == null) break;
        if (la) |l| last_a = l;
        if (lb) |l| last_b = l;
        if (first == null and (la == null or lb == null or !std.mem.eql(u8, la.?, lb.?))) {
            const l = la orelse lb.?;
            first = try std.fmt.parseInt(u64, l[0..std.mem.indexOfScalar(u8, l, ' ').?], 10);
        }
    }
    try std.testing.expectEqual(@as(?u64, 6), first);
    // The final checkpoint digests are equal, so only the earliest mismatch finds the bug.
    const da = last_a[std.mem.lastIndexOfScalar(u8, last_a, ' ').? + 1 ..];
    const db = last_b[std.mem.lastIndexOfScalar(u8, last_b, ' ').? + 1 ..];
    try std.testing.expectEqualStrings(da, db);
}
