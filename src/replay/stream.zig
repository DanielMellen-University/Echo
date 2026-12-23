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
