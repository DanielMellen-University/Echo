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

fn className(class: format.Class) []const u8 {
    return switch (class) {
        .input => "input",
        .observation => "observation",
        .checkpoint => "checkpoint",
        else => "extension",
    };
}

fn writeEvent(json: *std.json.Stringify, item: format.reader.TraceEvent) !void {
    const ev = item.event;
    const preview = ev.payload[0..@min(ev.payload.len, max_preview_bytes)];
    var hex: [max_preview_bytes * 2]u8 = undefined;
    const digits = "0123456789abcdef";
    for (preview, 0..) |b, i| {
        hex[i * 2] = digits[b >> 4];
        hex[i * 2 + 1] = digits[b & 15];
    }
    var tick: [20]u8 = undefined;
    try json.write(.{
        .tick = std.fmt.bufPrint(&tick, "{d}", .{ev.tick}) catch unreachable,
        .ordinal = ev.ordinal,
        .class = className(ev.class),
        .optional = ev.isOptional(),
        .chunk = item.chunk,
        .offset = item.offset,
        .preview = hex[0 .. preview.len * 2],
        .payload_bytes = ev.payload.len,
    });
}

/// Writes just one bounded page of verified events in (tick, ordinal)
/// order. Payloads are display-only hexadecimal, never markup or code.
pub fn writePage(gpa: std.mem.Allocator, trace: Trace, bytes: []const u8, start: usize, writer: *std.Io.Writer) !void {
    const mem = format.source.Memory{ .data = bytes };
    var body: format.stream.BodyReader = undefined;
    var scanner = trace.plan.scanner(gpa, body.init(mem.source(), trace.plan));
    defer scanner.deinit();
    var cursor = format.stream.EventCursor{ .scanner = &scanner };
    var json = std.json.Stringify{ .writer = writer };
    try json.beginArray();
    const count = trace.summary.trace.tally.events;
    if (start < count) {
        var index: usize = 0;
        while (try cursor.next()) |record| : (index += 1) {
            if (index < start) continue;
            try writeEvent(&json, record);
            if (index - start + 1 == page_size) break;
        }
    }
    try json.endArray();
}

test "paging bounds payload, preserves checkpoints and excludes an unverified tail" {
    const gpa = std.testing.allocator;
    var w = try format.Writer.init(gpa, .{});
    defer w.deinit();
    const large: [250]u8 = @splat('x');
    try w.append(.{ .class = .observation, .tick = 2, .ordinal = 0, .payload = &large });
    try w.endChunk();
    try w.append(.{ .class = .checkpoint, .tick = 3, .ordinal = 0, .payload = "<script>alert(1)</script>" });
    const bytes = try w.finish();
    defer gpa.free(bytes);
    const trace = try open(gpa, bytes);
    var output: std.Io.Writer.Allocating = .init(gpa);
    defer output.deinit();
    try writePage(gpa, trace, bytes, 1, &output.writer);
    try std.testing.expect(std.mem.indexOf(u8, output.written(), "\"class\":\"checkpoint\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, output.written(), "<script>") == null);
    output.clearRetainingCapacity();
    const cut = bytes[0 .. bytes.len - 90];
    try writePage(gpa, try open(gpa, cut), cut, 0, &output.writer);
    try std.testing.expect(std.mem.indexOf(u8, output.written(), "\"payload_bytes\":250") != null);
    try std.testing.expect(std.mem.indexOf(u8, output.written(), "\"class\":\"checkpoint\"") == null);
    try std.testing.expect(output.written().len < 512);
}

pub const CompareStatus = enum { match, mismatch, incomplete_or_corrupt, schema_mismatch, invalid_relic };

pub const Comparison = struct {
    status: CompareStatus,
    tick: ?u64 = null,
    left_index: usize = 0,
    right_index: usize = 0,

    pub fn write(self: Comparison, writer: *std.Io.Writer) !void {
        var tick: [20]u8 = undefined;
        try std.json.Stringify.value(.{
            .status = @tagName(self.status),
            .tick = if (self.tick) |t| std.fmt.bufPrint(&tick, "{d}", .{t}) catch unreachable else null,
            .left_index = self.left_index,
            .right_index = self.right_index,
        }, .{}, writer);
    }
};

const AtTick = struct { record: format.reader.TraceEvent, start: usize };

const IndexedCursor = struct {
    cursor: format.stream.EventCursor,
    offset: usize = 0,
    tick: ?u64 = null,
    tick_start: usize = 0,

    fn next(self: *IndexedCursor) !?AtTick {
        while (try self.cursor.next()) |record| {
            const tick = record.event.tick;
            if (self.tick == null or self.tick.? != tick) {
                self.tick = tick;
                self.tick_start = self.offset;
            }
            self.offset += 1;
            if (record.event.isOptional()) continue;
            return .{ .record = record, .start = self.tick_start };
        }
        return null;
    }
};

/// Compare complete same-schema recordings without replaying or executing
/// either one. Only one verified chunk per side can be held at a time.
pub fn compare(gpa: std.mem.Allocator, left: Trace, left_bytes: []const u8, right: Trace, right_bytes: []const u8) !Comparison {
    const lhs = left.summary.trace;
    const rhs = right.summary.trace;
    if (lhs.status != .complete or rhs.status != .complete) return .{ .status = .incomplete_or_corrupt };
    const a = lhs.header.?;
    const b = rhs.header.?;
    if (a.schema_id != b.schema_id or a.schema_version != b.schema_version) return .{ .status = .schema_mismatch };
    const lmem = format.source.Memory{ .data = left_bytes };
    const rmem = format.source.Memory{ .data = right_bytes };
    if (a.schema_id == @import("relic/schema.zig").schema_id) {
        if (!try validRelic(gpa, lmem.source(), left) or !try validRelic(gpa, rmem.source(), right)) return .{ .status = .invalid_relic };
    }
    var lbody: format.stream.BodyReader = undefined;
    var rbody: format.stream.BodyReader = undefined;
    var lscanner = left.plan.scanner(gpa, lbody.init(lmem.source(), left.plan));
    defer lscanner.deinit();
    var rscanner = right.plan.scanner(gpa, rbody.init(rmem.source(), right.plan));
    defer rscanner.deinit();
    var lcursor = IndexedCursor{ .cursor = .{ .scanner = &lscanner } };
    var rcursor = IndexedCursor{ .cursor = .{ .scanner = &rscanner } };
    while (true) {
        const l = try lcursor.next();
        const r = try rcursor.next();
        if (l == null and r == null) return .{ .status = .match };
        if (l != null and r != null) {
            const le = l.?.record.event;
            const re = r.?.record.event;
            if (le.tick == re.tick and le.ordinal == re.ordinal and le.class == re.class and std.mem.eql(u8, le.payload, re.payload)) continue;
        }
        const lt = if (l) |entry| entry.record.event.tick else std.math.maxInt(u64);
        const rt = if (r) |entry| entry.record.event.tick else std.math.maxInt(u64);
        return .{
            .status = .mismatch,
            .tick = @min(lt, rt),
            .left_index = if (l) |at| at.start else lcursor.offset -| 1,
            .right_index = if (r) |at| at.start else rcursor.offset -| 1,
        };
    }
}

fn sampleComparison(gpa: std.mem.Allocator, changed: bool) ![]u8 {
    var w = try format.Writer.init(gpa, .{});
    defer w.deinit();
    const ext: format.Class = @fromBackingInt(@intCast(80));
    try w.append(.{ .class = ext, .flags = format.event.flag_optional, .tick = 1, .ordinal = 0, .payload = if (changed) "b" else "a" });
    try w.append(.{ .class = .checkpoint, .tick = 1, .ordinal = 1, .payload = "constant" });
    try w.endChunk();
    var payload: [max_preview_bytes + 1]u8 = @splat('x');
    if (changed) payload[payload.len - 1] = 'y';
    try w.append(.{ .class = .observation, .tick = 4, .ordinal = 0, .payload = &payload });
    try w.append(.{ .class = .checkpoint, .tick = 6, .ordinal = 0, .payload = "constant" });
    return w.finish();
}

test "comparison chooses earliest difference beyond previews and ignores optional data" {
    const gpa = std.testing.allocator;
    const lhs = try sampleComparison(gpa, false);
    defer gpa.free(lhs);
    const rhs_raw = try sampleComparison(gpa, true);
    defer gpa.free(rhs_raw);
    const rhs = try format.container.encodeV2(gpa, rhs_raw);
    defer gpa.free(rhs);
    const l = try open(gpa, lhs);
    const r = try open(gpa, rhs);
    const m = try compare(gpa, l, lhs, r, rhs);
    try std.testing.expectEqual(CompareStatus.mismatch, m.status);
    try std.testing.expectEqual(@as(?u64, 4), m.tick);
    try std.testing.expectEqual(@as(usize, 2), m.left_index);
    try std.testing.expectEqual(@as(usize, 2), m.right_index);
    try std.testing.expectEqual(CompareStatus.match, (try compare(gpa, l, lhs, l, lhs)).status);
    try std.testing.expectEqual(CompareStatus.incomplete_or_corrupt, (try compare(gpa, l, lhs, try open(gpa, rhs[0 .. rhs.len - 1]), rhs[0 .. rhs.len - 1])).status);
}

fn validRelic(gpa: std.mem.Allocator, input: format.source.Source, trace: Trace) !bool {
    const collect = @import("replay/stream.zig").RelicRecords.collect;
    var records = collect(gpa, input, .{ .plan = trace.plan, .summary = trace.summary.trace, .malformed_input = false }) catch |e| switch (e) {
        error.OutOfMemory, error.ReadFailed => |f| return f,
        else => return false,
    };
    defer records.deinit();
    return true;
}

test "comparison rejects a structurally sound but invalid Relic schema payload" {
    const gpa = std.testing.allocator;
    var w = try format.Writer.init(gpa, .{ .header = @import("relic/schema.zig").header });
    defer w.deinit();
    try w.append(.{ .class = .input, .tick = 0, .ordinal = 0, .payload = "not a valid invocation" });
    const bytes = try w.finish();
    defer gpa.free(bytes);
    const opened = try open(gpa, bytes);
    try std.testing.expectEqual(format.Status.complete, opened.summary.trace.status);
    try std.testing.expectEqual(CompareStatus.invalid_relic, (try compare(gpa, opened, bytes, opened, bytes)).status);
}
