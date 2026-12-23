//! The orbit demo adapter, schema 2 in DESIGN.md: bodies pulled toward the
//! origin by springs, integrated in floating point. It is the float
//! simulation of the v2 roadmap: every float in an event payload or in the
//! canonical state uses the canonical encoding of float.zig, and the
//! integration uses only addition and multiplication by exact binary
//! constants, so Linux and Windows produce identical checkpoints.

const std = @import("std");
const float = @import("float.zig");
const format = @import("format.zig");
const replay = @import("replay.zig");
const SplitMix64 = @import("splitmix64.zig").SplitMix64;
const Recording = replay.Recording;

pub const producer_id: u32 = 2;
pub const schema_id: u16 = 2;
pub const schema_version: u16 = 1;

/// Spring constant and tick length. Both are exact binary fractions, and a
/// step is only additions and multiplications, which IEEE 754 rounds the
/// same way on every platform Zig targets. No division, no transcendentals,
/// and no fused multiply-add: Zig keeps float arithmetic strict unless a
/// function opts into optimized float mode, which this file never does.
pub const spring_k: f64 = 0.00390625; // 1/256
pub const dt: f64 = 0.0625; // 1/16

pub const Body = struct {
    x: f64,
    y: f64,
    vx: f64,
    vy: f64,

    pub fn speed2(self: Body) f64 {
        return self.vx * self.vx + self.vy * self.vy;
    }

    pub fn isFinite(self: Body) bool {
        return float.isFinite64(self.x) and float.isFinite64(self.y) and
            float.isFinite64(self.vx) and float.isFinite64(self.vy);
    }
};

/// Input kind byte of the setup record that opens every orbit trace.
pub const input_setup: u8 = 0;
/// Input kind byte of an impulse.
pub const input_impulse: u8 = 1;

pub const setup_payload_len = 16;

/// The first input of an orbit trace: how many bodies and ticks the run has,
/// so replay needs nothing but the trace.
pub const SetupInput = struct {
    bodies: u32,
    ticks: u64,

    pub fn encode(self: SetupInput) [setup_payload_len]u8 {
        var b: [setup_payload_len]u8 = @splat(0);
        b[0] = input_setup;
        std.mem.writeInt(u32, b[4..8], self.bodies, .little);
        std.mem.writeInt(u64, b[8..16], self.ticks, .little);
        return b;
    }

    pub fn decode(b: []const u8) error{BadInput}!SetupInput {
        if (b.len != setup_payload_len or b[0] != input_setup) return error.BadInput;
        const s = SetupInput{
            .bodies = std.mem.readInt(u32, b[4..8], .little),
            .ticks = std.mem.readInt(u64, b[8..16], .little),
        };
        if (s.bodies == 0 or s.ticks == 0) return error.BadInput;
        return s;
    }
};

test "setup input payload round trips and rejects bad payloads" {
    const s = SetupInput{ .bodies = 8, .ticks = 12 };
    try std.testing.expectEqual(s, try SetupInput.decode(&s.encode()));
    var p = s.encode();
    p[0] = input_impulse;
    try std.testing.expectError(error.BadInput, SetupInput.decode(&p));
    try std.testing.expectError(error.BadInput, SetupInput.decode(p[0..15]));
    const zero = SetupInput{ .bodies = 0, .ticks = 12 };
    try std.testing.expectError(error.BadInput, SetupInput.decode(&zero.encode()));
}

pub const impulse_payload_len = 24;

/// An impulse adds dvx, dvy to one body's velocity at its tick.
pub const Impulse = struct {
    body: u32,
    dvx: f64,
    dvy: f64,
    tick: u64,

    pub fn encode(self: Impulse) [impulse_payload_len]u8 {
        var b: [impulse_payload_len]u8 = @splat(0);
        b[0] = input_impulse;
        std.mem.writeInt(u32, b[4..8], self.body, .little);
        float.write64(&b, 8, self.dvx);
        float.write64(&b, 16, self.dvy);
        return b;
    }

    /// Decodes an impulse payload recorded at tick. The floats must be
    /// canonical and finite: a NaN or infinite impulse is a malformed
    /// input, not a divergence.
    pub fn decode(b: []const u8, tick: u64) error{BadInput}!Impulse {
        if (b.len != impulse_payload_len or b[0] != input_impulse) return error.BadInput;
        const dvx = float.read64(b, 8) catch return error.BadInput;
        const dvy = float.read64(b, 16) catch return error.BadInput;
        if (!float.isFinite64(dvx) or !float.isFinite64(dvy)) return error.BadInput;
        return .{
            .body = std.mem.readInt(u32, b[4..8], .little),
            .dvx = dvx,
            .dvy = dvy,
            .tick = tick,
        };
    }
};

test "impulse payload carries canonical floats" {
    const im = Impulse{ .body = 3, .dvx = 0.5, .dvy = -0.25, .tick = 4 };
    const p = im.encode();
    try std.testing.expectEqual(im, try Impulse.decode(&p, 4));
    try std.testing.expectEqualSlices(u8, &float.encode64(0.5), p[8..16]);
    // A -0.0 impulse is recorded as +0.0.
    const neg = Impulse{ .body = 0, .dvx = -0.0, .dvy = 0.0, .tick = 0 };
    try std.testing.expectEqualSlices(u8, &@as([8]u8, @splat(0)), neg.encode()[8..16]);
}

test "impulse decode rejects non-canonical and non-finite floats" {
    var p = (Impulse{ .body = 0, .dvx = 1.0, .dvy = 0.0, .tick = 0 }).encode();
    std.mem.writeInt(u64, p[8..16], 0x8000000000000000, .little); // -0.0 bytes
    try std.testing.expectError(error.BadInput, Impulse.decode(&p, 0));
    std.mem.writeInt(u64, p[8..16], float.canonical_nan64, .little);
    try std.testing.expectError(error.BadInput, Impulse.decode(&p, 0));
    float.write64(&p, 8, std.math.inf(f64));
    try std.testing.expectError(error.BadInput, Impulse.decode(&p, 0));
    p[0] = input_setup;
    try std.testing.expectError(error.BadInput, Impulse.decode(&p, 0));
}

pub const observation_payload_len = 16;
/// Observation kind byte of the fastest-body report.
pub const observation_fastest: u8 = 1;

/// Each tick reports the fastest body and its squared speed, so observation
/// bytes carry floats too and a divergence shows in observations as well as
/// in the checkpoint digest.
pub const Observation = struct {
    body: u32,
    speed2: f64,

    pub fn encode(self: Observation) [observation_payload_len]u8 {
        var b: [observation_payload_len]u8 = @splat(0);
        b[0] = observation_fastest;
        std.mem.writeInt(u32, b[4..8], self.body, .little);
        float.write64(&b, 8, self.speed2);
        return b;
    }
};

/// Index of the fastest body. Ties go to the lowest index, never to hash or
/// completion order.
pub fn fastest(bodies: []const Body) usize {
    var best: usize = 0;
    for (bodies, 0..) |b, i| {
        if (b.speed2() > bodies[best].speed2()) best = i;
    }
    return best;
}

test "observation payload and fastest body tie break" {
    const obs = Observation{ .body = 2, .speed2 = 0.25 };
    const p = obs.encode();
    try std.testing.expectEqual(@as(u8, 1), p[0]);
    try std.testing.expectEqual(@as(u32, 2), std.mem.readInt(u32, p[4..8], .little));
    try std.testing.expectEqual(@as(f64, 0.25), try float.read64(&p, 8));
    const bodies = [_]Body{
        .{ .x = 0, .y = 0, .vx = 1, .vy = 0 },
        .{ .x = 0, .y = 0, .vx = 0, .vy = -1 },
        .{ .x = 0, .y = 0, .vx = 0.5, .vy = 0 },
    };
    try std.testing.expectEqual(@as(usize, 0), fastest(&bodies));
}

pub const Setup = struct {
    /// Bodies in index order. The caller owns the slice.
    bodies: []Body,
    /// Generator state after every body was drawn.
    rng_state: u64,
};

/// Draws the bodies from SplitMix64 in index order. Positions are multiples
/// of 1/256 in [-1000/256, 1000/256] and velocities multiples of 1/1024 in
/// [-256/1024, 256/1024]. Every draw converts an integer below 2^11 by a
/// power of two, which is exact in f64 on every platform.
pub fn setup(gpa: std.mem.Allocator, seed: u64, bodies: u32) error{ OutOfMemory, NoBodies }!Setup {
    if (bodies == 0) return error.NoBodies;
    const out = try gpa.alloc(Body, bodies);
    var rng = SplitMix64.init(seed);
    for (out) |*b| {
        b.* = .{
            .x = @as(f64, @floatFromInt(@as(i64, rng.bounded(2001)) - 1000)) / 256.0,
            .y = @as(f64, @floatFromInt(@as(i64, rng.bounded(2001)) - 1000)) / 256.0,
            .vx = @as(f64, @floatFromInt(@as(i64, rng.bounded(513)) - 256)) / 1024.0,
            .vy = @as(f64, @floatFromInt(@as(i64, rng.bounded(513)) - 256)) / 1024.0,
        };
    }
    return .{ .bodies = out, .rng_state = rng.state };
}

test "setup draws exact binary fractions and is repeatable" {
    const gpa = std.testing.allocator;
    const a = try setup(gpa, 6, 8);
    defer gpa.free(a.bodies);
    const b = try setup(gpa, 6, 8);
    defer gpa.free(b.bodies);
    try std.testing.expectEqual(a.rng_state, b.rng_state);
    for (a.bodies, b.bodies) |x, y| {
        try std.testing.expectEqual(x, y);
        try std.testing.expect(x.isFinite());
        // Multiples of 1/256 and 1/1024 scale back to integers exactly.
        try std.testing.expectEqual(@round(x.x * 256.0), x.x * 256.0);
        try std.testing.expectEqual(@round(x.vx * 1024.0), x.vx * 1024.0);
    }
    try std.testing.expectError(error.NoBodies, setup(gpa, 6, 0));
}

pub const domain_tag = "echo.orbit.state.v1\x00";
/// Bytes of the canonical state before the bodies.
pub const canonical_fixed_len = domain_tag.len + 8 * 3 + 4 + 4;
pub const canonical_body_len = 32;
pub const Digest = [std.crypto.hash.sha2.Sha256.digest_length]u8;

pub const State = struct {
    seed: u64,
    rng_state: u64,
    /// Virtual clock: the number of finished ticks.
    clock: u64 = 0,
    bodies: []Body,

    fn fixedPart(self: State) [canonical_fixed_len]u8 {
        var b: [canonical_fixed_len]u8 = @splat(0);
        @memcpy(b[0..domain_tag.len], domain_tag);
        const p = domain_tag.len;
        std.mem.writeInt(u64, b[p..][0..8], self.seed, .little);
        std.mem.writeInt(u64, b[p + 8 ..][0..8], self.rng_state, .little);
        std.mem.writeInt(u64, b[p + 16 ..][0..8], self.clock, .little);
        std.mem.writeInt(u32, b[p + 24 ..][0..4], @intCast(self.bodies.len), .little);
        return b;
    }

    fn bodyBytes(body: Body) [canonical_body_len]u8 {
        var b: [canonical_body_len]u8 = undefined;
        float.write64(&b, 0, body.x);
        float.write64(&b, 8, body.y);
        float.write64(&b, 16, body.vx);
        float.write64(&b, 24, body.vy);
        return b;
    }

    /// The canonical bytes of DESIGN.md. The caller owns the result.
    pub fn canonical(self: State, gpa: std.mem.Allocator) error{OutOfMemory}![]u8 {
        const out = try gpa.alloc(u8, canonical_fixed_len + canonical_body_len * self.bodies.len);
        @memcpy(out[0..canonical_fixed_len], &self.fixedPart());
        for (self.bodies, 0..) |body, i| {
            @memcpy(out[canonical_fixed_len + i * canonical_body_len ..][0..canonical_body_len], &bodyBytes(body));
        }
        return out;
    }

    /// SHA-256 of the canonical bytes, computed without allocating.
    pub fn digest(self: State) Digest {
        var h = std.crypto.hash.sha2.Sha256.init(.{});
        h.update(&self.fixedPart());
        for (self.bodies) |body| h.update(&bodyBytes(body));
        var out: Digest = undefined;
        h.final(&out);
        return out;
    }
};

test "canonical state carries floats in canonical encoding" {
    const gpa = std.testing.allocator;
    var bodies = [_]Body{.{ .x = 1.0, .y = -0.0, .vx = 0.5, .vy = -0.25 }};
    const s = State{ .seed = 6, .rng_state = 7, .clock = 3, .bodies = &bodies };
    const bytes = try s.canonical(gpa);
    defer gpa.free(bytes);
    try std.testing.expectEqual(canonical_fixed_len + 32, bytes.len);
    try std.testing.expectEqualStrings(domain_tag, bytes[0..domain_tag.len]);
    const body = bytes[canonical_fixed_len..];
    try std.testing.expectEqualSlices(u8, &float.encode64(1.0), body[0..8]);
    // -0.0 in state hashes as +0.0.
    try std.testing.expectEqualSlices(u8, &@as([8]u8, @splat(0)), body[8..16]);
    var want: Digest = undefined;
    std.crypto.hash.sha2.Sha256.hash(bytes, &want, .{});
    try std.testing.expectEqualSlices(u8, &want, &s.digest());
    bodies[0].y = 0.0;
    try std.testing.expectEqualSlices(u8, &want, &s.digest());
    bodies[0].x = 1.0 + 0.00390625;
    try std.testing.expect(!std.mem.eql(u8, &want, &s.digest()));
}

pub const Sim = struct {
    state: State,

    pub fn init(seed: u64, rng_state: u64, bodies: []Body) Sim {
        return .{ .state = .{ .seed = seed, .rng_state = rng_state, .bodies = bodies } };
    }

    /// Runs the tick the virtual clock points at. impulses are the tick's
    /// inputs in order. Each record goes to out.add(class, tick, payload):
    /// the impulses, the fastest-body observation, then the checkpoint.
    /// A body that stops being finite is an error, never a checkpoint.
    pub fn step(self: *Sim, impulses: []const Impulse, out: anytype) !void {
        const s = &self.state;
        const tick = s.clock;
        for (impulses) |im| {
            if (im.tick != tick or im.body >= s.bodies.len) return error.BadInput;
            if (!float.isFinite64(im.dvx) or !float.isFinite64(im.dvy)) return error.BadInput;
            s.bodies[im.body].vx += im.dvx;
            s.bodies[im.body].vy += im.dvy;
            try out.add(.input, tick, &im.encode());
        }
        for (s.bodies) |*b| {
            b.vx += (-b.x * spring_k) * dt;
            b.vy += (-b.y * spring_k) * dt;
            b.x += b.vx * dt;
            b.y += b.vy * dt;
            if (!b.isFinite()) return error.NonFinite;
        }
        const fast = fastest(s.bodies);
        const obs = Observation{ .body = @intCast(fast), .speed2 = s.bodies[fast].speed2() };
        try out.add(.observation, tick, &obs.encode());
        s.clock = try std.math.add(u64, tick, 1);
        const d = s.digest();
        try out.add(.checkpoint, tick, &d);
    }
};

test "a tick applies impulses, integrates, observes, and checkpoints" {
    const gpa = std.testing.allocator;
    var bodies = [_]Body{.{ .x = 1.0, .y = 0.0, .vx = 0.0, .vy = 0.0 }};
    var sim = Sim.init(6, 7, &bodies);
    var out = Recording.init(gpa);
    defer out.deinit();
    try sim.step(&.{}, &out);
    // vx = -(1/256)(1/16) and x moves by vx/16, all exact binary fractions.
    try std.testing.expectEqual(@as(f64, -0.000244140625), bodies[0].vx);
    try std.testing.expectEqual(@as(f64, 1.0 - 0.0000152587890625), bodies[0].x);
    try std.testing.expectEqual(@as(usize, 2), out.items().len);
    try std.testing.expectEqual(format.Class.observation, out.items()[0].class);
    try std.testing.expectEqual(format.Class.checkpoint, out.items()[1].class);

    var out2 = Recording.init(gpa);
    defer out2.deinit();
    const im = Impulse{ .body = 0, .dvx = 0.5, .dvy = 0.0, .tick = 1 };
    try sim.step(&.{im}, &out2);
    try std.testing.expectEqual(format.Class.input, out2.items()[0].class);
    try std.testing.expectError(error.BadInput, sim.step(&.{im}, &out2));
    const bad = Impulse{ .body = 9, .dvx = 0.0, .dvy = 0.0, .tick = 2 };
    try std.testing.expectError(error.BadInput, sim.step(&.{bad}, &out2));
}

pub const RecordOptions = struct {
    seed: u64,
    ticks: u32,
    bodies: u32,
    /// Tick where the recorded impulse is applied with the opposite sign,
    /// the controlled divergence of the orbit demo. Null for a clean run.
    reverse_impulse_at: ?u64 = null,
};

/// Runs the orbit demo from its seed and records every event. The impulse
/// schedule comes from a second SplitMix64 stream seeded from the run seed:
/// each tick has a one in four chance of an impulse to a drawn body, with
/// components that are multiples of 1/512. Replay does not redraw the
/// schedule; it takes the impulses from the recorded input events.
pub fn record(gpa: std.mem.Allocator, options: RecordOptions) !Recording {
    if (options.ticks == 0) return error.NoTicks;
    const s = try setup(gpa, options.seed, options.bodies);
    defer gpa.free(s.bodies);
    var sim = Sim.init(options.seed, s.rng_state, s.bodies);
    var out = Recording.init(gpa);
    errdefer out.deinit();
    const setup_input = SetupInput{ .bodies = options.bodies, .ticks = options.ticks };
    try out.add(.input, 0, &setup_input.encode());
    var schedule = SplitMix64.init(options.seed ^ 0x6f726269742e696d);
    var clock = replay.VirtualClock.init(options.ticks);
    while (clock.next()) |tick| {
        var impulses: [1]Impulse = undefined;
        var n: usize = 0;
        if (schedule.bounded(4) == 0) {
            var im = Impulse{
                .body = schedule.bounded(options.bodies),
                .dvx = @as(f64, @floatFromInt(@as(i64, schedule.bounded(129)) - 64)) / 512.0,
                .dvy = @as(f64, @floatFromInt(@as(i64, schedule.bounded(129)) - 64)) / 512.0,
                .tick = tick,
            };
            if (options.reverse_impulse_at) |t| {
                if (t == tick) {
                    im.dvx = -im.dvx;
                    im.dvy = -im.dvy;
                }
            }
            impulses[0] = im;
            n = 1;
        }
        try sim.step(impulses[0..n], &out);
    }
    return out;
}

test "record emits a setup input and a checkpoint every tick" {
    const gpa = std.testing.allocator;
    var rec = try record(gpa, .{ .seed = 6, .ticks = 12, .bodies = 8 });
    defer rec.deinit();
    var checkpoints: usize = 0;
    for (rec.items()) |r| {
        if (r.class == .checkpoint) checkpoints += 1;
    }
    try std.testing.expectEqual(@as(usize, 12), checkpoints);
    try std.testing.expectEqual(format.Class.input, rec.items()[0].class);
    const s = try SetupInput.decode(rec.items()[0].payload);
    try std.testing.expectEqual(@as(u32, 8), s.bodies);
    try std.testing.expectEqual(@as(u64, 12), s.ticks);
    // Recording again gives the identical run, float checkpoints included.
    var again = try record(gpa, .{ .seed = 6, .ticks = 12, .bodies = 8 });
    defer again.deinit();
    try std.testing.expectEqual(rec.items().len, again.items().len);
    for (rec.items(), again.items()) |a, b| try std.testing.expect(a.eql(b));
    try std.testing.expectError(error.NoTicks, record(gpa, .{ .seed = 6, .ticks = 0, .bodies = 8 }));
}

/// Encodes a recording as a complete trace with the orbit header, in format
/// 1.0 or format 2.0. The caller owns the bytes.
pub fn encode(gpa: std.mem.Allocator, rec: Recording, seed: u64, format_major: u16) ![]u8 {
    var w = try format.Writer.init(gpa, .{ .header = .{
        .producer_id = producer_id,
        .schema_id = schema_id,
        .schema_version = schema_version,
        .seed = seed,
    } });
    defer w.deinit();
    for (rec.items()) |r| {
        try w.append(.{ .class = r.class, .tick = r.tick, .ordinal = r.ordinal, .payload = r.payload });
    }
    const v1 = try w.finish();
    if (format_major != 2) return v1;
    defer gpa.free(v1);
    return format.container.encodeV2(gpa, v1);
}

test "an encoded orbit recording reads back complete in both formats" {
    const gpa = std.testing.allocator;
    var rec = try record(gpa, .{ .seed = 6, .ticks = 12, .bodies = 8 });
    defer rec.deinit();
    for ([_]u16{ 1, 2 }) |major| {
        const data = try encode(gpa, rec, 6, major);
        defer gpa.free(data);
        var t = try format.read(gpa, data);
        defer t.deinit(gpa);
        try std.testing.expectEqual(format.Status.complete, t.status);
        try std.testing.expectEqual(schema_id, t.header.?.schema_id);
        try std.testing.expectEqual(rec.items().len, t.events.items.len);
    }
}

pub const ReplayError = error{
    TraceNotComplete,
    SchemaMismatch,
    TooLarge,
};

/// Replays a complete orbit trace on the virtual clock. The adapter starts
/// from the header seed, takes the body and tick counts from the setup
/// input, and takes its impulses from the recorded input events.
pub fn replayTrace(gpa: std.mem.Allocator, trace: *const format.Trace) !Recording {
    if (trace.status != .complete) return error.TraceNotComplete;
    const h = trace.header orelse return error.TraceNotComplete;
    if (h.schema_id != schema_id or h.schema_version != schema_version) return error.SchemaMismatch;
    const events = trace.events.items;
    if (events.len == 0 or events[0].event.class != .input) return error.BadInput;
    const setup_input = try SetupInput.decode(events[0].event.payload);
    if (setup_input.ticks > std.math.maxInt(u32)) return error.TooLarge;
    const ticks: u32 = @intCast(setup_input.ticks);

    const s = try setup(gpa, h.seed, setup_input.bodies);
    defer gpa.free(s.bodies);
    var sim = Sim.init(h.seed, s.rng_state, s.bodies);
    var out = Recording.init(gpa);
    errdefer out.deinit();
    try out.add(.input, 0, &setup_input.encode());

    var impulses: std.ArrayList(Impulse) = .empty;
    defer impulses.deinit(gpa);
    var next: usize = 1;
    var clock = replay.VirtualClock.init(ticks);
    while (clock.next()) |tick| {
        impulses.clearRetainingCapacity();
        while (next < events.len and events[next].event.tick == tick) : (next += 1) {
            const ev = events[next].event;
            if (ev.class == .input) try impulses.append(gpa, try Impulse.decode(ev.payload, tick));
        }
        try sim.step(impulses.items, &out);
    }
    return out;
}

/// Replays an orbit trace and keeps both runs for comparison.
pub fn verify(gpa: std.mem.Allocator, trace: *const format.Trace) !replay.Verdict {
    var recorded = try replay.run.fromTrace(gpa, trace);
    errdefer recorded.deinit();
    const replayed = try replayTrace(gpa, trace);
    return .{ .recorded = recorded, .replayed = replayed };
}

test "replay reproduces a fresh orbit recording exactly" {
    const gpa = std.testing.allocator;
    var rec = try record(gpa, .{ .seed = 41, .ticks = 30, .bodies = 5 });
    defer rec.deinit();
    const data = try encode(gpa, rec, 41, 2);
    defer gpa.free(data);
    var t = try format.read(gpa, data);
    defer t.deinit(gpa);
    var v = try verify(gpa, &t);
    defer v.deinit();
    try std.testing.expect(v.mismatch() == null);
}

test "a reversed impulse diverges at its tick and other schemas are refused" {
    const gpa = std.testing.allocator;
    // Find a tick that carries an impulse in the clean run.
    var clean = try record(gpa, .{ .seed = 6, .ticks = 40, .bodies = 4 });
    defer clean.deinit();
    var impulse_tick: ?u64 = null;
    for (clean.items()) |r| {
        if (r.class == .input and r.payload.len == impulse_payload_len) {
            impulse_tick = r.tick;
            break;
        }
    }
    const tick = impulse_tick.?;
    var diverged = try record(gpa, .{ .seed = 6, .ticks = 40, .bodies = 4, .reverse_impulse_at = tick });
    defer diverged.deinit();
    const m = replay.firstMismatch(clean.items(), diverged.items()).?;
    try std.testing.expectEqual(tick, m.tick);

    var w = try format.Writer.init(gpa, .{ .header = .{ .schema_id = 1 } });
    defer w.deinit();
    const data = try w.finish();
    defer gpa.free(data);
    var t = try format.read(gpa, data);
    defer t.deinit(gpa);
    try std.testing.expectError(error.SchemaMismatch, replayTrace(gpa, &t));
}
