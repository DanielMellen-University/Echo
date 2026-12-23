//! Bounded event-driven verification of supported replay adapters.
const std = @import("std");
const format = @import("../format.zig");
const io_stream = format.stream;
const jobqueue = @import("../jobqueue.zig");
const orbit = @import("../orbit.zig");
const Source = format.source.Source;
const transcript = @import("transcript.zig");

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
    emitter: ?Emitter = null,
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
        if (self.emitter) |emitter| {
            if (emitter.tick == null or emitter.tick.? == tick) {
                try transcript.writeLine(emitter.writer, .{ .class = class, .tick = tick, .ordinal = ordinal, .payload = payload }, emitter.indent);
            }
        }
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

    fn finish(self: *Matcher, keep_mismatch: bool) !?Mismatch {
        while (try self.peek()) |r| {
            if (r.event.tick != self.tick) break;
            self.mismatch = true;
            try self.pop(r);
        }
        if (!self.mismatch or !keep_mismatch) return null;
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
    const mismatch = (try matcher.finish(true)).?;
    defer gpa.free(mismatch.expected_checkpoint.?);
    try std.testing.expectEqual(@as(u64, 0), mismatch.tick);
    try std.testing.expectEqual(@as(u64, 1), mismatch.expected_records);
    try std.testing.expectEqual(@as(u64, 1), mismatch.actual_records);
    try std.testing.expectEqualStrings("expected", mismatch.expected_checkpoint.?);
    try std.testing.expectEqual(actual, mismatch.actual_checkpoint.?);
}

pub const Emitter = struct {
    writer: *std.Io.Writer,
    tick: ?u64 = null,
    indent: []const u8 = "",
};

pub const Options = struct {
    reverse_tie_at: ?u64 = null,
    emitter: ?Emitter = null,
    /// A simulation can accumulate live state independently of trace
    /// length. Keep the opt-in bounded replay predictable even then.
    max_waiting_jobs: usize = 256 * 1024,
    max_bodies: usize = 256 * 1024,
    max_impulses_at_tick: usize = 256 * 1024,
};

pub const Result = struct {
    records: u64 = 0,
    final_checkpoint: ?jobqueue.Digest = null,
    mismatch: ?Mismatch = null,

    pub fn deinit(self: *Result, gpa: std.mem.Allocator) void {
        if (self.mismatch) |m| if (m.expected_checkpoint) |checkpoint| gpa.free(checkpoint);
        self.* = undefined;
    }
};

/// The two cursors advance independently over the same source. One feeds
/// arrivals directly into the simulator; the other matches generated
/// records without retaining a tick, recording, or transcript.
pub fn verify(gpa: std.mem.Allocator, src: Source, prepared: Prepared, options: Options) !Result {
    const trace = prepared.summary;
    if (trace.status != .complete) return error.TraceNotComplete;
    const h = trace.header orelse return error.TraceNotComplete;
    if (h.schema_id != jobqueue.schema_id or h.schema_version != jobqueue.schema_version) return error.SchemaMismatch;
    if (trace.tally.finalTick() >= std.math.maxInt(u32)) return error.TooLarge;
    const ticks: u32 = @intCast(trace.tally.finalTick() + 1);
    const count = std.math.cast(u32, trace.tally.inputs) orelse return error.TooLarge;
    if (prepared.malformed_input) return error.BadInput;

    var arrivals_body: io_stream.BodyReader = undefined;
    var arrivals_scanner = prepared.plan.scanner(gpa, arrivals_body.init(src, prepared.plan));
    defer arrivals_scanner.deinit();
    var arrivals = io_stream.EventCursor{ .scanner = &arrivals_scanner };
    var next = try nextInput(&arrivals);

    var expected_body: io_stream.BodyReader = undefined;
    var expected_scanner = prepared.plan.scanner(gpa, expected_body.init(src, prepared.plan));
    defer expected_scanner.deinit();
    var expected = io_stream.EventCursor{ .scanner = &expected_scanner };
    var matcher = Matcher{ .gpa = gpa, .expected = &expected, .emitter = options.emitter };
    defer matcher.deinit();
    var sim = jobqueue.Sim.init(h.seed, try jobqueue.setupState(h.seed, ticks, count), options.reverse_tie_at);
    defer sim.deinit(gpa);

    var result = Result{};
    errdefer result.deinit(gpa);
    var tick: u64 = 0;
    while (tick < ticks) : (tick += 1) {
        matcher.start(tick);
        while (next) |a| {
            if (a.tick != tick) break;
            if (sim.state.queue.items.len >= options.max_waiting_jobs) return error.TooLarge;
            try sim.acceptArrival(gpa, a, &matcher);
            next = try nextInput(&arrivals);
        }
        try sim.finishTick(&matcher);
        const mismatch = try matcher.finish(result.mismatch == null);
        result.records += matcher.actual_count;
        result.final_checkpoint = matcher.actual_digest;
        if (mismatch) |m| result.mismatch = m;
    }
    return result;
}

fn nextInput(cursor: *io_stream.EventCursor) !?jobqueue.Arrival {
    while (try cursor.next()) |r| {
        if (r.event.class == .input) return try jobqueue.Arrival.decode(r.event.payload);
    }
    if (cursor.scanner.trace.status != .complete) return error.ReadFailed;
    return null;
}

test "bounded replay reproduces legacy match and tick-six divergence" {
    const gpa = std.testing.allocator;
    const baseline = @import("run.zig");
    var recorded = try baseline.record(gpa, .{ .seed = 6, .ticks = 12, .jobs = 8 });
    defer recorded.deinit();
    for ([_]u16{ 1, 2 }) |version| {
        const data = try baseline.encodeVersion(gpa, recorded, 6, version);
        defer gpa.free(data);
        const mem = format.source.Memory{ .data = data, .max_read = 17 };
        const prep = try prepare(gpa, mem.source());
        var same = try verify(gpa, mem.source(), prep, .{});
        defer same.deinit(gpa);
        try std.testing.expect(same.mismatch == null);
        try std.testing.expectEqual(recorded.items().len, same.records);
        var diverged = try verify(gpa, mem.source(), prep, .{ .reverse_tie_at = 6 });
        defer diverged.deinit(gpa);
        var trace = try format.read(gpa, data);
        defer trace.deinit(gpa);
        var legacy = try baseline.verify(gpa, &trace, .{ .reverse_tie_at = 6 });
        defer legacy.deinit();
        const expected = legacy.mismatch().?;
        const actual = diverged.mismatch.?;
        try std.testing.expectEqual(expected.tick, actual.tick);
        try std.testing.expectEqual(expected.expected.len, actual.expected_records);
        try std.testing.expectEqual(expected.actual.len, actual.actual_records);
        try std.testing.expectEqualSlices(u8, expected.expectedCheckpoint().?, actual.expected_checkpoint.?);
        try std.testing.expectEqualSlices(u8, expected.actualCheckpoint().?, &actual.actual_checkpoint.?);
    }
}

test "large synthetic replay fits a deterministic fixed allocator in both formats" {
    const gpa = std.testing.allocator;
    const ticks: u32 = 32 * 1024;
    var writer = try format.Writer.init(gpa, .{
        .header = .{ .producer_id = jobqueue.producer_id, .schema_id = jobqueue.schema_id, .seed = 41 },
        .max_chunk_payload = 4096,
    });
    defer writer.deinit();
    const Sink = struct {
        out: *format.Writer,

        pub fn add(self: *@This(), class: format.Class, tick: u64, payload: []const u8) !void {
            try self.out.append(.{ .class = class, .tick = tick, .ordinal = 0, .payload = payload });
        }
    };
    var sink = Sink{ .out = &writer };
    var sim = jobqueue.Sim.init(41, 41, null);
    defer sim.deinit(gpa);
    for (0..ticks) |_| try sim.finishTick(&sink);
    const raw = try writer.finish();
    defer gpa.free(raw);
    const packed_bytes = try format.container.encodeV2(gpa, raw);
    defer gpa.free(packed_bytes);

    const capacity = 96 * 1024;
    try std.testing.expect(raw.len > capacity * 18);
    const memory = try gpa.alloc(u8, capacity);
    defer gpa.free(memory);
    for ([_][]const u8{ raw, packed_bytes }) |bytes_| {
        var fixed = std.heap.FixedBufferAllocator.init(memory);
        const alloc = fixed.allocator();
        const mem = format.source.Memory{ .data = bytes_ };
        const prep = try prepare(alloc, mem.source());
        try std.testing.expectEqual(format.Status.complete, prep.summary.status);
        try std.testing.expect(prep.summary.tally.event_chunks > 400);
        var result = try verify(alloc, mem.source(), prep, .{});
        defer result.deinit(alloc);
        try std.testing.expect(result.mismatch == null);
        try std.testing.expectEqual(ticks, result.records);
        try std.testing.expectEqual(sim.state.digest(), result.final_checkpoint.?);
    }
}

test "bounded replay reports explicit live job limit without collecting arrivals" {
    const gpa = std.testing.allocator;
    const baseline = @import("run.zig");
    var rec = try baseline.record(gpa, .{ .seed = 9, .ticks = 1, .jobs = 6 });
    defer rec.deinit();
    const full = try baseline.encode(gpa, rec, 9);
    defer gpa.free(full);
    const mem = format.source.Memory{ .data = full };
    const prep = try prepare(gpa, mem.source());
    try std.testing.expectError(error.TooLarge, verify(gpa, mem.source(), prep, .{ .max_waiting_jobs = 1 }));
    var bounded = try verify(gpa, mem.source(), prep, .{ .max_waiting_jobs = 6 });
    defer bounded.deinit(gpa);
    try std.testing.expect(bounded.mismatch == null);
}

/// Uses Orbit's existing integration unchanged. Only the current tick's
/// impulses are collected, and both impulses and live bodies are capped.
pub fn verifyOrbit(gpa: std.mem.Allocator, src: Source, prepared: Prepared, options: Options) !Result {
    const trace = prepared.summary;
    if (trace.status != .complete) return error.TraceNotComplete;
    const h = trace.header orelse return error.TraceNotComplete;
    if (h.schema_id != orbit.schema_id or h.schema_version != orbit.schema_version) return error.SchemaMismatch;

    var impulse_body: io_stream.BodyReader = undefined;
    var impulse_scanner = prepared.plan.scanner(gpa, impulse_body.init(src, prepared.plan));
    defer impulse_scanner.deinit();
    var inputs = io_stream.EventCursor{ .scanner = &impulse_scanner };
    const first = (try inputs.next()) orelse return error.BadInput;
    if (first.event.class != .input) return error.BadInput;
    const shape = try orbit.SetupInput.decode(first.event.payload);
    if (shape.ticks > std.math.maxInt(u32) or shape.bodies > options.max_bodies) return error.TooLarge;

    const setup = try orbit.setup(gpa, h.seed, shape.bodies);
    defer gpa.free(setup.bodies);
    var sim = orbit.Sim.init(h.seed, setup.rng_state, setup.bodies);
    var expected_body: io_stream.BodyReader = undefined;
    var expected_scanner = prepared.plan.scanner(gpa, expected_body.init(src, prepared.plan));
    defer expected_scanner.deinit();
    var expected = io_stream.EventCursor{ .scanner = &expected_scanner };
    var matcher = Matcher{ .gpa = gpa, .expected = &expected, .emitter = options.emitter };
    defer matcher.deinit();

    var impulses: std.ArrayList(orbit.Impulse) = .empty;
    defer impulses.deinit(gpa);
    var next = try inputs.next();
    var result = Result{};
    errdefer result.deinit(gpa);
    var tick: u64 = 0;
    while (tick < shape.ticks) : (tick += 1) {
        matcher.start(tick);
        if (tick == 0) try matcher.add(.input, 0, &shape.encode());
        impulses.clearRetainingCapacity();
        while (next) |item| {
            if (item.event.tick != tick) break;
            if (item.event.class == .input) {
                if (impulses.items.len == options.max_impulses_at_tick) return error.TooLarge;
                try impulses.append(gpa, try orbit.Impulse.decode(item.event.payload, tick));
            }
            next = try inputs.next();
        }
        try sim.step(impulses.items, &matcher);
        if (try matcher.finish(result.mismatch == null)) |m| result.mismatch = m;
        result.records += matcher.actual_count;
        result.final_checkpoint = matcher.actual_digest;
    }
    if (result.mismatch == null) {
        if (try matcher.peek()) |leftover| {
            matcher.start(leftover.event.tick);
            result.mismatch = try matcher.finish(true);
        }
    }
    return result;
}

test "Orbit stream replay matches both containers and detects a recorded difference" {
    const gpa = std.testing.allocator;
    var rec = try orbit.record(gpa, .{ .seed = 41, .ticks = 30, .bodies = 5 });
    defer rec.deinit();
    for ([_]u16{ 1, 2 }) |major| {
        const data = try orbit.encode(gpa, rec, 41, major);
        defer gpa.free(data);
        const mem = format.source.Memory{ .data = data, .max_read = 17 };
        var result = try verifyOrbit(gpa, mem.source(), try prepare(gpa, mem.source()), .{});
        defer result.deinit(gpa);
        try std.testing.expect(result.mismatch == null);
        try std.testing.expectEqual(rec.items().len, result.records);
    }

    // Re-encode a synthetic altered observation with valid record framing.
    var modified = @import("recording.zig").Recording.init(gpa);
    defer modified.deinit();
    for (rec.items()) |r| {
        var copy = r;
        if (r.tick == 14 and r.class == .observation) copy.payload = "changed observation";
        try modified.addRecord(copy);
    }
    const data = try orbit.encode(gpa, modified, 41, 2);
    defer gpa.free(data);
    const mem = format.source.Memory{ .data = data };
    var actual = try verifyOrbit(gpa, mem.source(), try prepare(gpa, mem.source()), .{});
    defer actual.deinit(gpa);
    var trace = try format.read(gpa, data);
    defer trace.deinit(gpa);
    var legacy = try orbit.verify(gpa, &trace);
    defer legacy.deinit();
    const a = actual.mismatch.?;
    const b = legacy.mismatch().?;
    try std.testing.expectEqual(b.tick, a.tick);
    try std.testing.expectEqualSlices(u8, b.expectedCheckpoint().?, a.expected_checkpoint.?);
    try std.testing.expectEqualSlices(u8, b.actualCheckpoint().?, &a.actual_checkpoint.?);
}

/// Relic has exactly three non-optional records with finite schema limits.
/// Keep only those three so the existing explicit-invocation verifier can
/// run unchanged. Arbitrarily many optional records never enter the arena.
pub const RelicRecords = struct {
    arena: std.heap.ArenaAllocator,
    trace: format.Trace,

    pub fn deinit(self: *RelicRecords) void {
        self.arena.deinit();
        self.* = undefined;
    }

    pub fn collect(gpa: std.mem.Allocator, src: Source, prepared: Prepared) !RelicRecords {
        const schema = @import("../relic/schema.zig");
        const invocation = @import("../relic/input.zig");
        const observation = @import("../relic/observation.zig");
        const verifier = @import("../relic/verify.zig");
        if (prepared.summary.status != .complete) return error.TraceNotComplete;
        if (!schema.matches(prepared.summary.header orelse return error.RelicSchemaMismatch)) return error.RelicSchemaMismatch;
        var out = RelicRecords{ .arena = .init(gpa), .trace = prepared.summary };
        errdefer out.deinit();
        const alloc = out.arena.allocator();
        var body: io_stream.BodyReader = undefined;
        var scanner = prepared.plan.scanner(gpa, body.init(src, prepared.plan));
        defer scanner.deinit();
        var cursor = io_stream.EventCursor{ .scanner = &scanner };
        while (try cursor.next()) |r| {
            if (r.event.isOptional()) continue;
            const maximum: usize = switch (out.trace.events.items.len) {
                0 => @sizeOf(invocation.Digest) + 2 + invocation.max_args * 2 + invocation.max_arg_bytes + 4 + invocation.max_stdin_bytes,
                1 => 9 + 2 * observation.max_stream_bytes,
                2 => @sizeOf(invocation.Digest),
                else => return error.MalformedRelicTrace,
            };
            if (r.event.payload.len > maximum) return error.MalformedRelicTrace;
            var owned = r;
            owned.event.payload = try alloc.dupe(u8, r.event.payload);
            try out.trace.events.append(alloc, owned);
        }
        if (scanner.trace.status != .complete) return error.ReadFailed;
        _ = try verifier.validate(&out.trace);
        return out;
    }
};

test "streaming Relic retains only three bounded records and preserves invocation checks" {
    const gpa = std.testing.allocator;
    const relic_input = @import("../relic/input.zig");
    const relic_record = @import("../relic/record.zig");
    const relic_schema = @import("../relic/schema.zig");
    const relic_verify = @import("../relic/verify.zig");
    const program = "synthetic source identity";
    const inv = relic_input.Invocation{ .args = &.{"test"}, .stdin = "test stdin" };
    var rec = try relic_record.makeInvocation(gpa, try relic_input.fingerprint(program), inv, .{
        .exit_code = 7,
        .stdout = "synthetic output",
        .stderr = "",
    });
    defer rec.deinit();
    var w = try format.Writer.init(gpa, .{ .header = relic_schema.header, .max_chunk_payload = 4096 });
    defer w.deinit();
    for (rec.items()) |r| {
        try w.append(.{ .class = r.class, .tick = r.tick, .ordinal = r.ordinal, .payload = r.payload });
    }
    const extension: format.Class = @fromBackingInt(@intCast(0x40));
    for (0..8192) |i| try w.append(.{ .class = extension, .flags = format.event.flag_optional, .tick = i + 2, .ordinal = 0, .payload = "unretained optional test bytes" });
    const raw = try w.finish();
    defer gpa.free(raw);
    const v2 = try format.container.encodeV2(gpa, raw);
    defer gpa.free(v2);
    const storage = try gpa.alloc(u8, 64 * 1024);
    defer gpa.free(storage);
    for ([_][]const u8{ raw, v2 }) |container| {
        var fixed = std.heap.FixedBufferAllocator.init(storage);
        const b = fixed.allocator();
        const mem = format.source.Memory{ .data = container };
        var records = try RelicRecords.collect(b, mem.source(), try prepare(b, mem.source()));
        defer records.deinit();
        try std.testing.expectEqual(@as(usize, 3), records.trace.events.items.len);
        try std.testing.expectEqual(@as(u64, 8192), records.trace.tally.skipped_optional);
        _ = try relic_verify.requireInvocation(b, &records.trace, program, inv);
        try std.testing.expectError(error.RelicSourceMismatch, relic_verify.requireInvocation(b, &records.trace, "changed", inv));
        try std.testing.expectError(error.RelicInvocationMismatch, relic_verify.requireInvocation(b, &records.trace, program, .{}));
    }
}

/// Replays either built-in simulation; no subprocess adapter is dispatched here.
pub fn verifyBuiltin(gpa: std.mem.Allocator, src: Source, prepared: Prepared, options: Options) !Result {
    const h = prepared.summary.header orelse return error.TraceNotComplete;
    return if (h.schema_id == orbit.schema_id)
        verifyOrbit(gpa, src, prepared, options)
    else
        verify(gpa, src, prepared, options);
}

test "generated stream transcript matches the canonical replay bytes" {
    const gpa = std.testing.allocator;
    const baseline = @import("run.zig");
    var recorded = try baseline.record(gpa, .{ .seed = 6, .ticks = 12, .jobs = 8 });
    defer recorded.deinit();
    const data = try baseline.encodeVersion(gpa, recorded, 6, 2);
    defer gpa.free(data);
    var legacy_trace = try format.read(gpa, data);
    defer legacy_trace.deinit(gpa);
    var legacy = try baseline.verify(gpa, &legacy_trace, .{ .reverse_tie_at = 6 });
    defer legacy.deinit();
    const expected = try transcript.render(gpa, legacy.replayed.items());
    defer gpa.free(expected);
    const mem = format.source.Memory{ .data = data };
    const prep = try prepare(gpa, mem.source());
    var actual: std.Io.Writer.Allocating = .init(gpa);
    defer actual.deinit();
    var result = try verifyBuiltin(gpa, mem.source(), prep, .{ .reverse_tie_at = 6, .emitter = .{ .writer = &actual.writer } });
    defer result.deinit(gpa);
    try std.testing.expectEqual(@as(u64, 6), result.mismatch.?.tick);
    try std.testing.expectEqualStrings(expected, actual.written());
}
