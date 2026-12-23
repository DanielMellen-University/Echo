//! Bounded browser-viewer data supplied by the existing trace scanner.
//! The core accepts bytes only. It cannot open a path or execute a trace.
const std = @import("std");
const format = @import("format.zig");

pub const max_file_bytes: usize = 8 * 1024 * 1024;
pub const max_decoded_bytes: usize = 16 * 1024 * 1024;
pub const page_size: usize = 100;
pub const max_preview_bytes: usize = 96;

pub const Trace = struct {
    plan: format.stream.Plan,
    summary: format.stream.Summary,
};

pub fn open(gpa: std.mem.Allocator, bytes: []const u8) !Trace {
    if (bytes.len > max_file_bytes) return error.FileTooLarge;
    const mem = format.source.Memory{ .data = bytes };
    const plan = try format.stream.Plan.prepareBounded(mem.source(), max_decoded_bytes);
    return .{ .plan = plan, .summary = try format.stream.summarize(gpa, mem.source(), plan) };
}

pub fn writeSummary(trace: Trace, writer: *std.Io.Writer) !void {
    const t = trace.summary.trace;
    const header = t.header;
    var last_tick: [20]u8 = undefined;
    const digest_hex = if (t.info.digest_value) |d| std.fmt.bytesToHex(d, .lower) else null;
    try std.json.Stringify.value(.{
        .status = @tagName(t.status),
        .reason = @tagName(t.reason),
        .first_bad_offset = t.first_bad_offset,
        .verified_end_offset = t.verified_end_offset,
        .major = t.info.major,
        .minor = t.info.minor,
        .compression = @tagName(t.info.compression),
        .digest_status = @tagName(t.info.digest),
        .digest = if (digest_hex) |*d| d[0..] else null,
        .producer = if (header) |h| h.producer_id else null,
        .schema = if (header) |h| h.schema_id else null,
        .schema_version = if (header) |h| h.schema_version else null,
        .chunks = trace.summary.chunk_count,
        .events = t.tally.events,
        .checkpoints = t.tally.checkpoints,
        .optional_events = t.tally.skipped_optional,
        .final_tick = std.fmt.bufPrint(&last_tick, "{d}", .{t.tally.finalTick()}) catch unreachable,
    }, .{}, writer);
}

test "browser summary keeps both format versions and exact corrupt offsets" {
    const gpa = std.testing.allocator;
    var w = try format.Writer.init(gpa, .{});
    defer w.deinit();
    try w.append(.{ .class = .checkpoint, .tick = 9007199254740997, .ordinal = 0, .payload = "test" });
    const raw = try w.finish();
    defer gpa.free(raw);
    const packed_bytes = try format.container.encodeV2(gpa, raw);
    defer gpa.free(packed_bytes);
    for ([_][]const u8{ raw, packed_bytes }) |data| {
        const trace = try open(gpa, data);
        try std.testing.expectEqual(format.Status.complete, trace.summary.trace.status);
        var out: std.Io.Writer.Allocating = .init(gpa);
        defer out.deinit();
        try writeSummary(trace, &out.writer);
        try std.testing.expect(std.mem.indexOf(u8, out.written(), "\"final_tick\":\"9007199254740997\"") != null);
        const cut = try open(gpa, data[0 .. data.len - 2]);
        var expected = try format.read(gpa, data[0 .. data.len - 2]);
        defer expected.deinit(gpa);
        try std.testing.expectEqual(expected.status, cut.summary.trace.status);
        try std.testing.expectEqual(expected.first_bad_offset, cut.summary.trace.first_bad_offset);
    }
}
