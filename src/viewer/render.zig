//! Rendering a trace listing to text. Every function writes to a plain
//! writer, so tests render into a buffer and compare exact lines. The
//! static listing and the interactive frame share the event lines; the
//! frame adds a cursor marker, a viewport, and optional ANSI styling.

const std = @import("std");
const format = @import("../format.zig");
const transcript = @import("../replay/transcript.zig");
const Model = @import("model.zig").Model;
const State = @import("state.zig").State;
const keys = @import("keys.zig");

const hex_digits = "0123456789abcdef";

pub fn writeHex(writer: anytype, bytes: []const u8) !void {
    for (bytes) |b| {
        try writer.writeAll(&[_]u8{ hex_digits[b >> 4], hex_digits[b & 0xf] });
    }
}

/// Name of an event class for display. Known classes use the transcript
/// names; extension classes show their class byte.
pub fn classLabel(class: format.Class, buf: []u8) []const u8 {
    if (transcript.className(class)) |name| return name;
    return std.fmt.bufPrint(buf, "extension(0x{x:0>2})", .{@backingInt(class)}) catch "extension";
}

pub const LineOptions = struct {
    /// Mark the line as the cursor line.
    cursor: bool = false,
    /// Column budget for the line. Zero means no budget, used by the
    /// static listing for ordinary payloads.
    width: usize = 0,
    /// Wrap the cursor line in reverse video.
    ansi: bool = false,
};

/// Most payload hex characters a listing line shows before it truncates
/// with a byte count. A checkpoint digest is 64 characters, so it always
/// fits whole. The detail frame shows the full payload.
pub const max_hex_chars: usize = 128;

/// Writes one event line without a trailing newline:
/// `> 6 0 observation 0102`, where the marker is `>` on the cursor line
/// and a space elsewhere. Optional extension events say so after the
/// class label. Long payloads truncate to the width budget, or to
/// max_hex_chars when there is no budget.
pub fn writeEventLine(writer: anytype, te: format.reader.TraceEvent, options: LineOptions) !void {
    const ev = te.event;
    var label_buf: [24]u8 = undefined;
    const label = classLabel(ev.class, &label_buf);
    const optional = if (ev.isOptional()) " optional" else "";
    const marker: []const u8 = if (options.cursor) "> " else "  ";

    if (options.ansi and options.cursor) try writer.writeAll("\x1b[7m");
    try writer.print("{s}{d} {d} {s}{s}", .{ marker, ev.tick, ev.ordinal, label, optional });
    if (ev.payload.len > 0) {
        try writer.writeAll(" ");
        const prefix_len = marker.len + std.fmt.count("{d} {d} {s}{s} ", .{ ev.tick, ev.ordinal, label, optional });
        try writePayloadHex(writer, ev.payload, hexBudget(options.width, prefix_len));
    }
    if (options.ansi and options.cursor) try writer.writeAll("\x1b[0m");
}

/// Hex characters that fit after a prefix of prefix_len columns.
/// Zero width means the static budget.
fn hexBudget(width: usize, prefix_len: usize) usize {
    if (width == 0) return max_hex_chars;
    if (width <= prefix_len) return 0;
    return @min(max_hex_chars, width - prefix_len);
}

fn writePayloadHex(writer: anytype, payload: []const u8, budget: usize) !void {
    if (payload.len * 2 <= budget) {
        try writeHex(writer, payload);
        return;
    }
    if (budget < 8) {
        // No room for hex and a marker; the frame truncates the line.
        try writeHex(writer, payload[0..@min(payload.len, budget / 2)]);
        return;
    }
    const suffix = "...";
    const shown = (budget - suffix.len) / 2;
    try writeHex(writer, payload[0..shown]);
    try writer.writeAll(suffix);
    // In the static listing there is room to say how much was cut.
    if (budget >= max_hex_chars) {
        try writer.print(" ({d} bytes)", .{payload.len});
    }
}

/// Writes text truncated to width columns with a trailing ellipsis,
/// backing off so a multi-byte UTF-8 sequence is not split.
pub fn writeTruncated(writer: anytype, text: []const u8, width: usize) !void {
    if (width == 0 or text.len <= width) {
        try writer.writeAll(text);
        return;
    }
    if (width <= 3) {
        try writer.writeAll(text[0..width]);
        return;
    }
    var cut = width - 3;
    while (cut > 0 and (text[cut] & 0xc0) == 0x80) cut -= 1;
    try writer.writeAll(text[0..cut]);
    try writer.writeAll("...");
}

pub const Options = struct {
    /// Name of the listed trace, usually its path.
    title: []const u8,
    /// Name of the compared trace, when there is a comparison.
    compare_title: ?[]const u8 = null,
    /// Frame size in columns and rows for writeFrame. The static
    /// listing ignores both.
    width: usize = 80,
    height: usize = 24,
    /// ANSI styling for the cursor line and the mismatch tick.
    ansi: bool = false,
    /// End frame lines with CRLF, for a terminal in raw mode.
    crlf: bool = false,
};

/// Writes the listing header: trace name, reader status, format, and
/// event counts. Incomplete and corrupt traces name the reason and the
/// first bad offset, like `echo inspect`, and the listing that follows
/// holds the verified prefix.
pub fn writeHeader(writer: anytype, model: Model, options: Options) !void {
    const trace = model.trace;
    try writer.print("trace: {s}\n", .{options.title});
    try writer.print("status: {s}\n", .{@tagName(trace.status)});
    if (trace.reason != .none) {
        try writer.print("reason: {s}\n", .{@tagName(trace.reason)});
    }
    if (trace.first_bad_offset) |off| {
        try writer.print("first_bad_offset: {d}\n", .{off});
    }
    if (trace.status != .complete) {
        try writer.print("verified_end_offset: {d}\n", .{trace.verified_end_offset});
    }
    if (trace.info.major != 0) {
        try writer.print("format: {d}.{d} compression: {s} digest: {s}\n", .{
            trace.info.major,
            trace.info.minor,
            @tagName(trace.info.compression),
            digestLabel(trace),
        });
    }
    if (trace.header) |h| {
        try writer.print("header: producer={d}.{d} schema={d}.{d} tick_unit={d} seed={d}\n", .{
            h.producer_id,
            h.producer_version,
            h.schema_id,
            h.schema_version,
            h.tick_unit,
            h.seed,
        });
    }
    try writer.print(
        "events: {d} (inputs: {d}, observations: {d}, checkpoints: {d}, skipped_optional: {d})\n",
        .{
            trace.tally.events,
            trace.tally.inputs,
            trace.tally.observations,
            trace.tally.checkpoints,
            trace.tally.skipped_optional,
        },
    );
    try writer.print("ticks: {d} final_tick: {d}\n", .{ model.tickCount(), trace.tally.finalTick() });
    if (model.other != null) try writeCompareSummary(writer, model, options);
}

/// Writes the comparison result under the header, with the same labels
/// `echo compare` prints: result, first mismatching tick, and both
/// checkpoint payloads at that tick.
pub fn writeCompareSummary(writer: anytype, model: Model, options: Options) !void {
    try writer.print("compare: {s}\n", .{options.compare_title orelse "other trace"});
    if (model.mismatch_tick) |tick| {
        try writer.writeAll("result: mismatch\n");
        try writer.print("first_mismatch_tick: {d}\n", .{tick});
        try writeCheckpointLine(writer, "expected_checkpoint", model.expected_checkpoint);
        try writeCheckpointLine(writer, "actual_checkpoint", model.actual_checkpoint);
    } else {
        try writer.writeAll("result: match\n");
    }
}

fn writeCheckpointLine(writer: anytype, label: []const u8, payload: ?[]const u8) !void {
    try writer.print("{s}: ", .{label});
    if (payload) |bytes| {
        try writeHex(writer, bytes);
    } else {
        try writer.writeAll("none");
    }
    try writer.writeAll("\n");
}

fn digestLabel(trace: *const format.Trace) []const u8 {
    return switch (trace.info.digest) {
        .none => "none",
        .missing => "sha256 missing",
        .verified => "sha256 verified",
        .mismatch => "sha256 mismatch",
    };
}

/// Writes a tick group header line without a trailing newline. The
/// first mismatching tick of a comparison is marked in the text, and
/// in bold red when ANSI styling is on, so the highlight survives in
/// the static listing too.
pub fn writeTickHeader(writer: anytype, model: Model, tick: u64, ansi: bool) !void {
    const mismatch = model.isMismatchTick(tick);
    if (ansi and mismatch) try writer.writeAll("\x1b[1;31m");
    try writer.print("tick {d}", .{tick});
    if (mismatch) try writer.writeAll(" <-- first mismatch");
    if (ansi and mismatch) try writer.writeAll("\x1b[0m");
}

/// Writes the whole listing: header, then every verified event grouped
/// under its tick. This is the non-interactive output, so it carries no
/// cursor marker and no ANSI styling.
pub fn writeStatic(writer: anytype, model: Model, options: Options) !void {
    try writeHeader(writer, model, options);
    if (model.isEmpty()) {
        try writer.writeAll("no verified events\n");
        return;
    }
    var prev_tick: ?u64 = null;
    for (model.events()) |te| {
        if (prev_tick == null or prev_tick.? != te.event.tick) {
            try writeTickHeader(writer, model, te.event.tick, false);
            try writer.writeAll("\n");
            prev_tick = te.event.tick;
        }
        try writeEventLine(writer, te, .{});
        try writer.writeAll("\n");
    }
}

fn renderLine(te: format.reader.TraceEvent, options: LineOptions) ![]u8 {
    var aw: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer aw.deinit();
    try writeEventLine(&aw.writer, te, options);
    return std.testing.allocator.dupe(u8, aw.written());
}

fn traceEvent(class: format.Class, tick: u64, ordinal: u32, payload: []const u8) format.reader.TraceEvent {
    return .{
        .event = .{ .class = class, .tick = tick, .ordinal = ordinal, .payload = payload },
        .chunk = 0,
        .offset = 0,
    };
}

test "event lines show tick, ordinal, class, and payload hex" {
    const gpa = std.testing.allocator;
    const line = try renderLine(traceEvent(.observation, 6, 0, &.{ 0x01, 0x02 }), .{});
    defer gpa.free(line);
    try std.testing.expectEqualStrings("  6 0 observation 0102", line);

    const cursor = try renderLine(traceEvent(.input, 0, 1, "hi"), .{ .cursor = true });
    defer gpa.free(cursor);
    try std.testing.expectEqualStrings("> 0 1 input 6869", cursor);

    const empty = try renderLine(traceEvent(.checkpoint, 3, 0, ""), .{});
    defer gpa.free(empty);
    try std.testing.expectEqualStrings("  3 0 checkpoint", empty);
}

test "checkpoint digests render whole" {
    const gpa = std.testing.allocator;
    const digest: [32]u8 = @splat(0xab);
    const line = try renderLine(traceEvent(.checkpoint, 6, 1, &digest), .{ .width = 100 });
    defer gpa.free(line);
    try std.testing.expect(std.mem.indexOf(u8, line, "checkpoint ababab") != null);
    try std.testing.expect(std.mem.endsWith(u8, line, "abab"));
    try std.testing.expect(std.mem.indexOf(u8, line, "...") == null);
}

test "extension classes show their byte and optional flag" {
    const gpa = std.testing.allocator;
    var te = traceEvent(@fromBackingInt(@intCast(0x42)), 1, 2, &.{0xff});
    te.event.flags = format.event.flag_optional;
    const line = try renderLine(te, .{});
    defer gpa.free(line);
    try std.testing.expectEqualStrings("  1 2 extension(0x42) optional ff", line);
}

test "long payloads truncate with a byte count in the static listing" {
    const gpa = std.testing.allocator;
    const payload: [200]u8 = @splat(0x5a);
    const line = try renderLine(traceEvent(.observation, 1, 0, &payload), .{});
    defer gpa.free(line);
    try std.testing.expect(std.mem.endsWith(u8, line, "... (200 bytes)"));
    // The 128 character budget covers 124 hex characters and the ellipsis.
    try std.testing.expectEqual(@as(usize, 18 + 124 + 3 + 12), line.len);
}

test "long payloads truncate to the frame width" {
    const gpa = std.testing.allocator;
    const payload: [200]u8 = @splat(0x5a);
    const line = try renderLine(traceEvent(.observation, 1, 0, &payload), .{ .width = 40 });
    defer gpa.free(line);
    try std.testing.expect(line.len <= 40);
    try std.testing.expect(std.mem.endsWith(u8, line, "..."));
}

test "the cursor line carries reverse video only with ansi" {
    const gpa = std.testing.allocator;
    const line = try renderLine(traceEvent(.input, 0, 0, "x"), .{ .cursor = true, .ansi = true });
    defer gpa.free(line);
    try std.testing.expectEqualStrings("\x1b[7m> 0 0 input 78\x1b[0m", line);

    const plain = try renderLine(traceEvent(.input, 0, 0, "x"), .{ .ansi = true });
    defer gpa.free(plain);
    try std.testing.expectEqualStrings("  0 0 input 78", plain);
}

test "writeTruncated cuts long text and keeps utf-8 whole" {
    const gpa = std.testing.allocator;
    var aw: std.Io.Writer.Allocating = .init(gpa);
    defer aw.deinit();
    try writeTruncated(&aw.writer, "short", 10);
    try std.testing.expectEqualStrings("short", aw.written());

    aw.clearRetainingCapacity();
    try writeTruncated(&aw.writer, "a longer line", 8);
    try std.testing.expectEqualStrings("a lon...", aw.written());

    aw.clearRetainingCapacity();
    // The two byte sequence for e-acute starts at index 4; cutting at 5
    // would split it, so the cut backs off to 4.
    try writeTruncated(&aw.writer, "abcd\xc3\xa9xyz", 8);
    try std.testing.expectEqualStrings("abcd...", aw.written());
}

/// Builds a small complete trace and reads it back for listing tests.
fn listingTrace(gpa: std.mem.Allocator) !struct { data: []u8, trace: format.Trace } {
    var w = try format.Writer.init(gpa, .{ .header = .{ .producer_id = 1, .schema_id = 1, .seed = 6 } });
    defer w.deinit();
    try w.append(.{ .class = .input, .tick = 0, .ordinal = 0, .payload = &.{0x01} });
    try w.append(.{ .class = .checkpoint, .tick = 0, .ordinal = 1, .payload = &.{ 0xaa, 0xbb } });
    try w.append(.{ .class = .observation, .tick = 2, .ordinal = 0, .payload = &.{0x02} });
    try w.append(.{ .class = .checkpoint, .tick = 2, .ordinal = 1, .payload = &.{ 0xcc, 0xdd } });
    const data = try w.finish();
    errdefer gpa.free(data);
    return .{ .data = data, .trace = try format.read(gpa, data) };
}

test "static listing groups events by tick under a header" {
    const gpa = std.testing.allocator;
    var sample = try listingTrace(gpa);
    defer gpa.free(sample.data);
    defer sample.trace.deinit(gpa);

    var aw: std.Io.Writer.Allocating = .init(gpa);
    defer aw.deinit();
    try writeStatic(&aw.writer, Model.init(&sample.trace), .{ .title = "clean.echo" });
    const want =
        \\trace: clean.echo
        \\status: complete
        \\format: 1.0 compression: none digest: none
        \\header: producer=1.1 schema=1.1 tick_unit=1 seed=6
        \\events: 4 (inputs: 1, observations: 1, checkpoints: 2, skipped_optional: 0)
        \\ticks: 2 final_tick: 2
        \\tick 0
        \\  0 0 input 01
        \\  0 1 checkpoint aabb
        \\tick 2
        \\  2 0 observation 02
        \\  2 1 checkpoint ccdd
        \\
    ;
    try std.testing.expectEqualStrings(want, aw.written());
}

test "static listing of an incomplete trace shows the verified prefix" {
    const gpa = std.testing.allocator;
    var sample = try listingTrace(gpa);
    defer gpa.free(sample.data);
    defer sample.trace.deinit(gpa);

    var cut = try format.read(gpa, sample.data[0 .. sample.data.len - 2]);
    defer cut.deinit(gpa);
    try std.testing.expectEqual(format.Status.incomplete, cut.status);

    var aw: std.Io.Writer.Allocating = .init(gpa);
    defer aw.deinit();
    try writeStatic(&aw.writer, Model.init(&cut), .{ .title = "cut.echo" });
    try std.testing.expect(std.mem.indexOf(u8, aw.written(), "status: incomplete\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, aw.written(), "reason: unverified_tail\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, aw.written(), "first_bad_offset: ") != null);
    try std.testing.expect(std.mem.indexOf(u8, aw.written(), "verified_end_offset: ") != null);
    // The event chunk verified, so its events are still listed.
    try std.testing.expect(std.mem.indexOf(u8, aw.written(), "tick 0\n") != null);
}

test "static listing of a corrupt trace with no events says so" {
    const gpa = std.testing.allocator;
    var trace = try format.read(gpa, "NOT_ECHO_HEADER_BYTES_AT_ALL_0123456789");
    defer trace.deinit(gpa);

    var aw: std.Io.Writer.Allocating = .init(gpa);
    defer aw.deinit();
    try writeStatic(&aw.writer, Model.init(&trace), .{ .title = "bad.echo" });
    try std.testing.expect(std.mem.indexOf(u8, aw.written(), "status: corrupt\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, aw.written(), "reason: bad_magic\n") != null);
    try std.testing.expect(std.mem.endsWith(u8, aw.written(), "no verified events\n"));
}

test "static listing shows format 2.0 compression and digest" {
    const gpa = std.testing.allocator;
    var sample = try listingTrace(gpa);
    defer gpa.free(sample.data);
    defer sample.trace.deinit(gpa);

    const v2 = try format.container.encodeV2(gpa, sample.data);
    defer gpa.free(v2);
    var trace = try format.read(gpa, v2);
    defer trace.deinit(gpa);
    try std.testing.expectEqual(format.Status.complete, trace.status);

    var aw: std.Io.Writer.Allocating = .init(gpa);
    defer aw.deinit();
    try writeStatic(&aw.writer, Model.init(&trace), .{ .title = "compact.echo" });
    try std.testing.expect(std.mem.indexOf(u8, aw.written(), "format: 2.0 compression: deflate digest: sha256 verified\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, aw.written(), "tick 2\n") != null);
}

/// Writes a trace whose tick 1 checkpoint payload is given.
fn divergedTrace(gpa: std.mem.Allocator, digest1: []const u8) !struct { data: []u8, trace: format.Trace } {
    var w = try format.Writer.init(gpa, .{ .header = .{ .producer_id = 1, .schema_id = 1, .seed = 6 } });
    defer w.deinit();
    try w.append(.{ .class = .checkpoint, .tick = 0, .ordinal = 0, .payload = &.{0x00} });
    try w.append(.{ .class = .checkpoint, .tick = 1, .ordinal = 0, .payload = digest1 });
    try w.append(.{ .class = .checkpoint, .tick = 2, .ordinal = 0, .payload = &.{0x22} });
    const data = try w.finish();
    errdefer gpa.free(data);
    return .{ .data = data, .trace = try format.read(gpa, data) };
}

test "static listing marks the first mismatching tick and summarizes it" {
    const gpa = std.testing.allocator;
    var clean = try divergedTrace(gpa, &.{ 0xaa, 0xbb });
    defer gpa.free(clean.data);
    defer clean.trace.deinit(gpa);
    var diverged = try divergedTrace(gpa, &.{ 0xcc, 0xdd });
    defer gpa.free(diverged.data);
    defer diverged.trace.deinit(gpa);

    const model = try Model.initCompare(gpa, &clean.trace, &diverged.trace);
    var aw: std.Io.Writer.Allocating = .init(gpa);
    defer aw.deinit();
    try writeStatic(&aw.writer, model, .{ .title = "clean.echo", .compare_title = "diverged.echo" });
    const text = aw.written();
    try std.testing.expect(std.mem.indexOf(u8, text, "compare: diverged.echo\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "result: mismatch\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "first_mismatch_tick: 1\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "expected_checkpoint: aabb\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "actual_checkpoint: ccdd\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "tick 1 <-- first mismatch\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "tick 2 <--") == null);
    // The static listing carries no ANSI styling.
    try std.testing.expect(std.mem.indexOf(u8, text, "\x1b[") == null);
}

test "static listing reports a matching comparison" {
    const gpa = std.testing.allocator;
    var clean = try divergedTrace(gpa, &.{ 0xaa, 0xbb });
    defer gpa.free(clean.data);
    defer clean.trace.deinit(gpa);

    const model = try Model.initCompare(gpa, &clean.trace, &clean.trace);
    var aw: std.Io.Writer.Allocating = .init(gpa);
    defer aw.deinit();
    try writeStatic(&aw.writer, model, .{ .title = "clean.echo", .compare_title = "clean.echo" });
    try std.testing.expect(std.mem.indexOf(u8, aw.written(), "result: match\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, aw.written(), "first mismatch") == null);
}

test "tick header highlights the mismatch in ansi when asked" {
    const gpa = std.testing.allocator;
    var clean = try divergedTrace(gpa, &.{0xaa});
    defer gpa.free(clean.data);
    defer clean.trace.deinit(gpa);
    var diverged = try divergedTrace(gpa, &.{0xcc});
    defer gpa.free(diverged.data);
    defer diverged.trace.deinit(gpa);

    const model = try Model.initCompare(gpa, &clean.trace, &diverged.trace);
    var aw: std.Io.Writer.Allocating = .init(gpa);
    defer aw.deinit();
    try writeTickHeader(&aw.writer, model, 1, true);
    try std.testing.expectEqualStrings("\x1b[1;31mtick 1 <-- first mismatch\x1b[0m", aw.written());

    aw.clearRetainingCapacity();
    try writeTickHeader(&aw.writer, model, 0, true);
    try std.testing.expectEqualStrings("tick 0", aw.written());
}

const footer_keys = "j/k move  PgUp/PgDn page  g/G ends  n/N tick  m mismatch  Enter detail  ? help  q quit";

fn writeNewline(writer: anytype, options: Options) !void {
    try writer.writeAll(if (options.crlf) "\r\n" else "\n");
}

/// Writes one interactive frame: header, a viewport of tick groups and
/// events with the cursor marked, and a footer with the position and
/// the keys. The frame is exactly height lines, each at most width
/// columns, with blank lines padding a short listing. The state top is
/// adjusted so the cursor line is inside the viewport, counting tick
/// header lines against the body budget.
pub fn writeFrame(
    gpa: std.mem.Allocator,
    writer: anytype,
    model: Model,
    state: *State,
    options: Options,
) !void {
    const width = @max(options.width, 20);
    const height = @max(options.height, 5);

    var header_buf: std.Io.Writer.Allocating = .init(gpa);
    defer header_buf.deinit();
    try writeHeader(&header_buf.writer, model, options);

    var header_lines: std.ArrayList([]const u8) = .empty;
    defer header_lines.deinit(gpa);
    var split = std.mem.splitScalar(u8, header_buf.written(), '\n');
    while (split.next()) |line| {
        if (line.len > 0) try header_lines.append(gpa, line);
    }

    const footer_rows: usize = 2;
    const header_budget = height - footer_rows - 1;
    const header = pickHeaderLines(header_lines.items, header_budget);
    const body_rows = height - footer_rows - header.count();

    state.page_rows = body_rows;
    state.clamp(model);
    state.ensureVisible();

    var body: std.ArrayList([]u8) = .empty;
    defer {
        for (body.items) |line| gpa.free(line);
        body.deinit(gpa);
    }
    try buildBodyLines(gpa, &body, model, state, width, body_rows, options);

    var first = true;
    for (header.head) |line| {
        if (!first) try writeNewline(writer, options);
        first = false;
        try writeTruncated(writer, line, width);
    }
    for (header.tail) |line| {
        if (!first) try writeNewline(writer, options);
        first = false;
        try writeTruncated(writer, line, width);
    }
    var body_written: usize = 0;
    for (body.items[0..@min(body.items.len, body_rows)]) |line| {
        try writeNewline(writer, options);
        try writer.writeAll(line);
        body_written += 1;
    }
    while (body_written < body_rows) : (body_written += 1) {
        try writeNewline(writer, options);
    }

    try writeNewline(writer, options);
    if (model.isEmpty()) {
        try writer.writeAll("event 0/0");
    } else {
        try writer.print("event {d}/{d} tick {d}", .{
            state.cursor + 1,
            model.eventCount(),
            model.tickAt(state.cursor) orelse 0,
        });
    }
    if (model.mismatch_tick) |tick| {
        try writer.print("  first mismatch tick {d}", .{tick});
    }
    try writeNewline(writer, options);
    try writeTruncated(writer, footer_keys, width);
}

const HeaderPick = struct {
    head: []const []const u8,
    tail: []const []const u8,

    fn count(self: HeaderPick) usize {
        return self.head.len + self.tail.len;
    }
};

/// Picks the header lines that fit the budget. When the header is too
/// tall, the trace and status lines and the last lines (the counts and
/// the comparison summary) survive, and the middle is dropped.
fn pickHeaderLines(lines: []const []const u8, budget: usize) HeaderPick {
    if (lines.len <= budget) return .{ .head = lines, .tail = &.{} };
    const head_len = @min(2, budget);
    const tail_len = budget - head_len;
    return .{
        .head = lines[0..head_len],
        .tail = lines[lines.len - tail_len ..],
    };
}

/// Builds the body lines for the current mode. Lines are owned by the
/// list; the caller frees each line and the list.
fn buildBodyLines(
    gpa: std.mem.Allocator,
    body: *std.ArrayList([]u8),
    model: Model,
    state: *State,
    width: usize,
    body_rows: usize,
    options: Options,
) !void {
    switch (state.mode) {
        .help => return buildHelpLines(gpa, body, width, body_rows),
        .detail => return buildDetailLines(gpa, body, model, state, width, body_rows),
        .browse => {},
    }
    if (model.isEmpty()) {
        try body.append(gpa, try gpa.dupe(u8, "no verified events"));
        return;
    }
    const end = viewportEnd(model, state, body_rows);
    var prev_tick: ?u64 = null;
    var i = state.top;
    while (i < end) : (i += 1) {
        const te = model.events()[i];
        if (prev_tick == null or prev_tick.? != te.event.tick) {
            var line: std.Io.Writer.Allocating = .init(gpa);
            errdefer line.deinit();
            try writeTickHeader(&line.writer, model, te.event.tick, options.ansi);
            try body.append(gpa, try line.toOwnedSlice());
            prev_tick = te.event.tick;
        }
        var line: std.Io.Writer.Allocating = .init(gpa);
        errdefer line.deinit();
        try writeEventLine(&line.writer, te, .{
            .cursor = i == state.cursor,
            .width = width,
            .ansi = options.ansi,
        });
        try body.append(gpa, try line.toOwnedSlice());
    }
}

fn appendTruncatedLine(
    gpa: std.mem.Allocator,
    body: *std.ArrayList([]u8),
    text: []const u8,
    width: usize,
) !void {
    var line: std.Io.Writer.Allocating = .init(gpa);
    errdefer line.deinit();
    try writeTruncated(&line.writer, text, width);
    try body.append(gpa, try line.toOwnedSlice());
}

fn buildHelpLines(
    gpa: std.mem.Allocator,
    body: *std.ArrayList([]u8),
    width: usize,
    body_rows: usize,
) !void {
    try appendTruncatedLine(gpa, body, "keys:", width);
    for (keys.help_lines) |line| {
        if (body.items.len >= body_rows) return;
        try appendTruncatedLine(gpa, body, line, width);
    }
}

/// Detail for the cursor event: every field, then the full payload hex
/// wrapped to the frame width. A payload too long for the body ends
/// with a count of the bytes not shown.
fn buildDetailLines(
    gpa: std.mem.Allocator,
    body: *std.ArrayList([]u8),
    model: Model,
    state: *State,
    width: usize,
    body_rows: usize,
) !void {
    if (model.isEmpty()) {
        try body.append(gpa, try gpa.dupe(u8, "no verified events"));
        return;
    }
    const te = model.events()[@min(state.cursor, model.eventCount() - 1)];
    const ev = te.event;
    var label_buf: [24]u8 = undefined;
    const label = classLabel(ev.class, &label_buf);

    try appendTruncatedLine(gpa, body, "event detail", width);
    try appendPrintedLine(gpa, body, width, "tick: {d} ordinal: {d} class: {s}", .{
        ev.tick,
        ev.ordinal,
        label,
    });
    try appendPrintedLine(gpa, body, width, "flags: {d}{s} chunk: {d} offset: {d}", .{
        ev.flags,
        if (ev.isOptional()) " (optional)" else "",
        te.chunk,
        te.offset,
    });
    if (model.isMismatchTick(ev.tick)) {
        try appendTruncatedLine(gpa, body, "first_mismatch: yes", width);
    }
    try appendPrintedLine(gpa, body, width, "payload_bytes: {d}", .{ev.payload.len});
    try appendTruncatedLine(gpa, body, "payload_hex:", width);

    const chars_per_line = @max(width / 2 * 2, 2);
    const bytes_per_line = chars_per_line / 2;
    const hex_budget = if (body_rows > body.items.len) body_rows - body.items.len else 0;
    const hex_needed = (ev.payload.len + bytes_per_line - 1) / bytes_per_line;
    const cut = hex_needed > hex_budget;
    const hex_lines = if (cut and hex_budget > 0) hex_budget - 1 else @min(hex_needed, hex_budget);
    var shown: usize = 0;
    for (0..hex_lines) |_| {
        const take = @min(bytes_per_line, ev.payload.len - shown);
        var line: std.Io.Writer.Allocating = .init(gpa);
        errdefer line.deinit();
        try writeHex(&line.writer, ev.payload[shown..][0..take]);
        try body.append(gpa, try line.toOwnedSlice());
        shown += take;
    }
    if (cut and hex_budget > 0) {
        try appendPrintedLine(gpa, body, width, "... ({d} more bytes)", .{ev.payload.len - shown});
    }
}

fn appendPrintedLine(
    gpa: std.mem.Allocator,
    body: *std.ArrayList([]u8),
    width: usize,
    comptime fmt: []const u8,
    args: anytype,
) !void {
    const text = try std.fmt.allocPrint(gpa, fmt, args);
    defer gpa.free(text);
    try appendTruncatedLine(gpa, body, text, width);
}

/// Returns the index one past the last event the viewport shows, moving
/// state.top forward when tick headers push the cursor line past the
/// body budget.
fn viewportEnd(model: Model, state: *State, body_rows: usize) usize {
    while (true) {
        var lines: usize = 0;
        var prev_tick: ?u64 = null;
        var i = state.top;
        var cursor_visible = model.isEmpty();
        while (i < model.eventCount()) : (i += 1) {
            const tick = model.events()[i].event.tick;
            const header_lines: usize = if (prev_tick == null or prev_tick.? != tick) 1 else 0;
            if (lines + header_lines + 1 > body_rows) break;
            lines += header_lines + 1;
            prev_tick = tick;
            if (i == state.cursor) cursor_visible = true;
        }
        if (cursor_visible or state.top >= state.cursor) return i;
        state.top += 1;
    }
}

test "frame shows header, cursor line, and footer at the asked height" {
    const gpa = std.testing.allocator;
    var sample = try listingTrace(gpa);
    defer gpa.free(sample.data);
    defer sample.trace.deinit(gpa);
    const model = Model.init(&sample.trace);

    var state = State{ .cursor = 2 };
    var aw: std.Io.Writer.Allocating = .init(gpa);
    defer aw.deinit();
    try writeFrame(gpa, &aw.writer, model, &state, .{
        .title = "clean.echo",
        .width = 100,
        .height = 14,
    });
    const text = aw.written();
    try std.testing.expectEqual(@as(usize, 13), std.mem.count(u8, text, "\n"));
    try std.testing.expect(std.mem.indexOf(u8, text, "trace: clean.echo\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "> 2 0 observation 02\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "event 3/4 tick 2\n") != null);
    try std.testing.expect(std.mem.endsWith(u8, text, footer_keys));
}

test "frame viewport keeps the cursor visible past tick headers" {
    const gpa = std.testing.allocator;
    var w = try format.Writer.init(gpa, .{});
    defer w.deinit();
    for (0..30) |i| {
        try w.append(.{ .class = .checkpoint, .tick = @intCast(i), .ordinal = 0, .payload = "d" });
    }
    const data = try w.finish();
    defer gpa.free(data);
    var trace = try format.read(gpa, data);
    defer trace.deinit(gpa);
    const model = Model.init(&trace);

    // Every event has its own tick header, so a body of 6 rows shows
    // only 3 events. Jumping to the end must still show the cursor.
    var state = State{};
    state.handleKey(model, .end);
    var aw: std.Io.Writer.Allocating = .init(gpa);
    defer aw.deinit();
    try writeFrame(gpa, &aw.writer, model, &state, .{
        .title = "many.echo",
        .width = 60,
        .height = 12,
    });
    try std.testing.expect(std.mem.indexOf(u8, aw.written(), "> 29 0 checkpoint 64") != null);
    try std.testing.expect(std.mem.indexOf(u8, aw.written(), "event 30/30 tick 29") != null);
    try std.testing.expect(state.top <= state.cursor);
}

test "frame of an empty trace still renders header and footer" {
    const gpa = std.testing.allocator;
    var trace = try format.read(gpa, "NOT_ECHO_HEADER_BYTES_AT_ALL_0123456789");
    defer trace.deinit(gpa);
    const model = Model.init(&trace);

    var state = State{};
    var aw: std.Io.Writer.Allocating = .init(gpa);
    defer aw.deinit();
    try writeFrame(gpa, &aw.writer, model, &state, .{
        .title = "bad.echo",
        .width = 60,
        .height = 12,
    });
    try std.testing.expect(std.mem.indexOf(u8, aw.written(), "status: corrupt") != null);
    try std.testing.expect(std.mem.indexOf(u8, aw.written(), "no verified events") != null);
    try std.testing.expect(std.mem.indexOf(u8, aw.written(), "event 0/0") != null);
}

test "frame lines fit the width and crlf ends lines" {
    const gpa = std.testing.allocator;
    var sample = try listingTrace(gpa);
    defer gpa.free(sample.data);
    defer sample.trace.deinit(gpa);
    const model = Model.init(&sample.trace);

    var state = State{};
    var aw: std.Io.Writer.Allocating = .init(gpa);
    defer aw.deinit();
    try writeFrame(gpa, &aw.writer, model, &state, .{
        .title = "a-very-long-trace-name-that-keeps-going.echo",
        .width = 30,
        .height = 12,
        .crlf = true,
    });
    var lines = std.mem.splitSequence(u8, aw.written(), "\r\n");
    var count: usize = 0;
    while (lines.next()) |line| {
        count += 1;
        try std.testing.expect(line.len <= 30);
    }
    try std.testing.expectEqual(@as(usize, 12), count);
}

test "a short frame keeps the trace, status, and summary header lines" {
    const gpa = std.testing.allocator;
    var clean = try divergedTrace(gpa, &.{0xaa});
    defer gpa.free(clean.data);
    defer clean.trace.deinit(gpa);
    var diverged = try divergedTrace(gpa, &.{0xcc});
    defer gpa.free(diverged.data);
    defer diverged.trace.deinit(gpa);
    const model = try Model.initCompare(gpa, &clean.trace, &diverged.trace);

    var state = State{};
    var aw: std.Io.Writer.Allocating = .init(gpa);
    defer aw.deinit();
    try writeFrame(gpa, &aw.writer, model, &state, .{
        .title = "clean.echo",
        .compare_title = "diverged.echo",
        .width = 80,
        .height = 8,
    });
    const text = aw.written();
    try std.testing.expectEqual(@as(usize, 7), std.mem.count(u8, text, "\n"));
    try std.testing.expect(std.mem.indexOf(u8, text, "trace: clean.echo\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "status: complete\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "actual_checkpoint: cc\n") != null);
}

test "help frame lists the keys" {
    const gpa = std.testing.allocator;
    var sample = try listingTrace(gpa);
    defer gpa.free(sample.data);
    defer sample.trace.deinit(gpa);
    const model = Model.init(&sample.trace);

    var state = State{ .mode = .help };
    var aw: std.Io.Writer.Allocating = .init(gpa);
    defer aw.deinit();
    try writeFrame(gpa, &aw.writer, model, &state, .{
        .title = "clean.echo",
        .width = 80,
        .height = 24,
    });
    const text = aw.written();
    try std.testing.expect(std.mem.indexOf(u8, text, "keys:\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "next event") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "jump to first mismatching tick") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "q, Ctrl-C") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "\ntick 0\n") == null);
}

test "detail frame shows every field and the full payload hex" {
    const gpa = std.testing.allocator;
    var payload: [40]u8 = undefined;
    for (&payload, 0..) |*b, i| b.* = @intCast(i);
    var w = try format.Writer.init(gpa, .{});
    defer w.deinit();
    try w.append(.{ .class = .checkpoint, .tick = 6, .ordinal = 1, .payload = &payload });
    const data = try w.finish();
    defer gpa.free(data);
    var trace = try format.read(gpa, data);
    defer trace.deinit(gpa);
    const model = Model.init(&trace);

    var state = State{ .mode = .detail };
    var aw: std.Io.Writer.Allocating = .init(gpa);
    defer aw.deinit();
    try writeFrame(gpa, &aw.writer, model, &state, .{
        .title = "one.echo",
        .width = 40,
        .height = 24,
    });
    const text = aw.written();
    try std.testing.expect(std.mem.indexOf(u8, text, "event detail\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "tick: 6 ordinal: 1 class: checkpoint\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "flags: 0 chunk: 0 offset: ") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "payload_bytes: 40\n") != null);
    // Hex wraps at 40 columns: 20 bytes on the first line.
    try std.testing.expect(std.mem.indexOf(u8, text, "000102030405060708090a0b0c0d0e0f10111213\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "1415161718191a1b1c1d1e1f2021222324252627\n") != null);
}

test "detail frame counts payload bytes that do not fit" {
    const gpa = std.testing.allocator;
    const payload: [400]u8 = @splat(0x5a);
    var w = try format.Writer.init(gpa, .{});
    defer w.deinit();
    try w.append(.{ .class = .observation, .tick = 1, .ordinal = 0, .payload = &payload });
    const data = try w.finish();
    defer gpa.free(data);
    var trace = try format.read(gpa, data);
    defer trace.deinit(gpa);
    const model = Model.init(&trace);

    var state = State{ .mode = .detail };
    var aw: std.Io.Writer.Allocating = .init(gpa);
    defer aw.deinit();
    try writeFrame(gpa, &aw.writer, model, &state, .{
        .title = "big.echo",
        .width = 40,
        .height = 16,
    });
    try std.testing.expect(std.mem.indexOf(u8, aw.written(), "more bytes)") != null);
    try std.testing.expectEqual(@as(usize, 15), std.mem.count(u8, aw.written(), "\n"));
}

test "detail frame marks the mismatch tick" {
    const gpa = std.testing.allocator;
    var clean = try divergedTrace(gpa, &.{0xaa});
    defer gpa.free(clean.data);
    defer clean.trace.deinit(gpa);
    var diverged = try divergedTrace(gpa, &.{0xcc});
    defer gpa.free(diverged.data);
    defer diverged.trace.deinit(gpa);
    const model = try Model.initCompare(gpa, &clean.trace, &diverged.trace);

    var state = State{ .mode = .detail, .cursor = 1 };
    var aw: std.Io.Writer.Allocating = .init(gpa);
    defer aw.deinit();
    try writeFrame(gpa, &aw.writer, model, &state, .{
        .title = "clean.echo",
        .compare_title = "diverged.echo",
        .width = 80,
        .height = 24,
    });
    try std.testing.expect(std.mem.indexOf(u8, aw.written(), "first_mismatch: yes\n") != null);
}
