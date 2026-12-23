//! Bounded event-driven verification of the seeded job-queue adapter.
const std = @import("std");
const format = @import("../format.zig");
const io_stream = format.stream;
const jobqueue = @import("../jobqueue.zig");
const Source = format.source.Source;

pub const Prepared = struct {
    plan: io_stream.Plan,
    summary: format.Trace,
    malformed_input: bool,
};

/// Validate the complete source before replay. A structural trace problem
/// retains priority over adapter-specific malformed input, as before.
pub fn prepare(gpa: std.mem.Allocator, src: Source) io_stream.Scanner.Error!Prepared {
    const plan = try io_stream.Plan.prepare(src);
    var body: io_stream.BodyReader = undefined;
    var scanner = plan.scanner(gpa, body.init(src, plan));
    defer scanner.deinit();
    var events = io_stream.EventCursor{ .scanner = &scanner };
    var malformed = false;
    const is_queue = if (plan.trace.header) |h| h.schema_id == jobqueue.schema_id and h.schema_version == jobqueue.schema_version else false;
    while (try events.next()) |item| {
        if (!is_queue or item.event.class != .input) continue;
        const arrival = jobqueue.Arrival.decode(item.event.payload) catch {
            malformed = true;
            continue;
        };
        if (arrival.tick != item.event.tick) malformed = true;
    }
    return .{ .plan = plan, .summary = scanner.trace, .malformed_input = malformed };
}

test "preflight distinguishes malformed arrivals from structural trace status" {
    const gpa = std.testing.allocator;
    var w = try format.Writer.init(gpa, .{ .header = .{ .schema_id = jobqueue.schema_id } });
    defer w.deinit();
    try w.append(.{ .class = .input, .tick = 0, .ordinal = 0, .payload = "not an arrival" });
    const data = try w.finish();
    defer gpa.free(data);
    const full = format.source.Memory{ .data = data };
    const prepared = try prepare(gpa, full.source());
    try std.testing.expectEqual(format.Status.complete, prepared.summary.status);
    try std.testing.expect(prepared.malformed_input);
    const cut = format.source.Memory{ .data = data[0 .. data.len - 1] };
    const before_terminal = try prepare(gpa, cut.source());
    try std.testing.expectEqual(format.Status.incomplete, before_terminal.summary.status);
    try std.testing.expect(before_terminal.malformed_input);
}

pub const Mismatch = struct {
    tick: u64,
    expected_checkpoint: ?[]u8,
    actual_checkpoint: ?jobqueue.Digest,
    expected_records: u64,
    actual_records: u64,
};

const Matcher = struct {
    gpa: std.mem.Allocator,
    expected: *io_stream.EventCursor,
    current: ?format.reader.TraceEvent = null,
    cached: bool = false,
    expected_bytes: std.ArrayList(u8) = .empty,
    has_expected_checkpoint: bool = false,
    actual_digest: ?jobqueue.Digest = null,
    tick: u64 = 0,
    expected_count: u64 = 0,
    actual_count: u64 = 0,
    mismatch: bool = false,

    pub fn deinit(self: *Matcher) void {
        self.expected_bytes.deinit(self.gpa);
    }

    fn start(self: *Matcher, tick: u64) void {
        self.tick = tick;
        self.expected_count = 0;
        self.actual_count = 0;
        self.mismatch = false;
        self.has_expected_checkpoint = false;
        self.expected_bytes.clearRetainingCapacity();
        self.actual_digest = null;
    }

    fn peek(self: *Matcher) !?format.reader.TraceEvent {
        while (!self.cached) {
            self.current = try self.expected.next();
            if (self.current == null and self.expected.scanner.trace.status != .complete) return error.ReadFailed;
            if (self.current) |r| if (r.event.isOptional()) continue;
            self.cached = true;
        }
        return self.current;
    }

    fn pop(self: *Matcher, item: format.reader.TraceEvent) !void {
        self.expected_count += 1;
        if (item.event.class == .checkpoint) {
            try self.expected_bytes.resize(self.gpa, item.event.payload.len);
            @memcpy(self.expected_bytes.items, item.event.payload);
            self.has_expected_checkpoint = true;
        }
        self.cached = false;
    }

    /// The job queue calls this once per generated record in tick order.
    pub fn add(self: *Matcher, class: format.Class, tick: u64, payload: []const u8) !void {
        std.debug.assert(tick == self.tick);
        const ordinal = std.math.cast(u32, self.actual_count) orelse return error.TooLarge;
        self.actual_count += 1;
        if (class == .checkpoint) {
            std.debug.assert(payload.len == @sizeOf(jobqueue.Digest));
            self.actual_digest = payload[0..@sizeOf(jobqueue.Digest)].*;
        }
        const current = try self.peek();
        if (current == null or current.?.event.tick != tick) {
            self.mismatch = true;
            return;
        }
        const ev = current.?.event;
        if (ev.class != class or ev.ordinal != ordinal or !std.mem.eql(u8, ev.payload, payload)) self.mismatch = true;
        try self.pop(current.?);
    }

    fn finish(self: *Matcher) !?Mismatch {
        while (try self.peek()) |r| {
            if (r.event.tick != self.tick) break;
            self.mismatch = true;
            try self.pop(r);
        }
        if (!self.mismatch) return null;
        return .{
            .tick = self.tick,
            .expected_checkpoint = if (self.has_expected_checkpoint) try self.expected_bytes.toOwnedSlice(self.gpa) else null,
            .actual_checkpoint = self.actual_digest,
            .expected_records = self.expected_count,
            .actual_records = self.actual_count,
        };
    }
};

test "stream matcher keeps only first tick details and skips extensions" {
    const gpa = std.testing.allocator;
    var w = try format.Writer.init(gpa, .{});
    defer w.deinit();
    const ext: format.Class = @fromBackingInt(@intCast(0x40));
    try w.append(.{ .class = ext, .flags = format.event.flag_optional, .tick = 0, .ordinal = 0, .payload = "skip" });
    try w.endChunk();
    try w.append(.{ .class = .checkpoint, .tick = 0, .ordinal = 1, .payload = "expected" });
    const data = try w.finish();
    defer gpa.free(data);
    const mem = format.source.Memory{ .data = data };
    const plan = try io_stream.Plan.prepare(mem.source());
    var body: io_stream.BodyReader = undefined;
    var scanner = plan.scanner(gpa, body.init(mem.source(), plan));
    defer scanner.deinit();
    var cursor = io_stream.EventCursor{ .scanner = &scanner };
    var matcher = Matcher{ .gpa = gpa, .expected = &cursor };
    defer matcher.deinit();
    matcher.start(0);
    const actual: jobqueue.Digest = @splat(0x42);
    try matcher.add(.checkpoint, 0, &actual);
    const mismatch = (try matcher.finish()).?;
    defer gpa.free(mismatch.expected_checkpoint.?);
    try std.testing.expectEqual(@as(u64, 0), mismatch.tick);
    try std.testing.expectEqual(@as(u64, 1), mismatch.expected_records);
    try std.testing.expectEqual(@as(u64, 1), mismatch.actual_records);
    try std.testing.expectEqualStrings("expected", mismatch.expected_checkpoint.?);
    try std.testing.expectEqual(actual, mismatch.actual_checkpoint.?);
}
