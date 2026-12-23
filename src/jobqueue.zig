//! The seeded job queue adapter, schema 1 in DESIGN.md. It owns the
//! simulation state, its canonical encoding, and the payloads of its events.

const std = @import("std");
const SplitMix64 = @import("splitmix64.zig").SplitMix64;

pub const producer_id: u32 = 1;
pub const schema_id: u16 = 1;
pub const schema_version: u16 = 1;

pub const input_payload_len = 16;
pub const observation_payload_len = 8;

/// Input kind byte of an arrival.
pub const input_arrival: u8 = 1;

/// A job joins the back of the queue at its arrival tick.
pub const Arrival = struct {
    job_id: u32,
    priority: u8,
    /// Service time in ticks, at least 1.
    service: u8,
    tick: u64,

    pub fn encode(self: Arrival) [input_payload_len]u8 {
        var b: [input_payload_len]u8 = @splat(0);
        b[0] = input_arrival;
        b[1] = self.priority;
        b[2] = self.service;
        std.mem.writeInt(u32, b[4..8], self.job_id, .little);
        std.mem.writeInt(u64, b[8..16], self.tick, .little);
        return b;
    }

    pub fn decode(b: []const u8) error{BadInput}!Arrival {
        if (b.len != input_payload_len or b[0] != input_arrival) return error.BadInput;
        const a = Arrival{
            .priority = b[1],
            .service = b[2],
            .job_id = std.mem.readInt(u32, b[4..8], .little),
            .tick = std.mem.readInt(u64, b[8..16], .little),
        };
        if (a.service == 0) return error.BadInput;
        return a;
    }
};

test "arrival payload matches the first seeded input" {
    const a = Arrival{ .job_id = 0, .priority = 2, .service = 2, .tick = 0 };
    const want = [_]u8{ 1, 2, 2, 0 } ++ @as([12]u8, @splat(0));
    try std.testing.expectEqualSlices(u8, &want, &a.encode());
    const b = Arrival{ .job_id = 5, .priority = 0, .service = 1, .tick = 4 };
    try std.testing.expectEqual(b, try Arrival.decode(&b.encode()));
}

test "arrival decode rejects bad payloads" {
    var p = (Arrival{ .job_id = 1, .priority = 0, .service = 1, .tick = 0 }).encode();
    try std.testing.expectError(error.BadInput, Arrival.decode(p[0..15]));
    p[2] = 0;
    try std.testing.expectError(error.BadInput, Arrival.decode(&p));
    p[2] = 1;
    p[0] = 2;
    try std.testing.expectError(error.BadInput, Arrival.decode(&p));
}

pub const ObservationKind = enum(u8) { start = 1, finish = 2 };

/// The worker starts or finishes a job.
pub const Observation = struct {
    kind: ObservationKind,
    priority: u8,
    job_id: u32,

    pub fn encode(self: Observation) [observation_payload_len]u8 {
        var b: [observation_payload_len]u8 = @splat(0);
        b[0] = @backingInt(self.kind);
        b[1] = self.priority;
        std.mem.writeInt(u32, b[4..8], self.job_id, .little);
        return b;
    }
};

test "observation payloads match the seeded transcript" {
    const start = Observation{ .kind = .start, .priority = 2, .job_id = 0 };
    try std.testing.expectEqualSlices(u8, &.{ 1, 2, 0, 0, 0, 0, 0, 0 }, &start.encode());
    const finish = Observation{ .kind = .finish, .priority = 1, .job_id = 7 };
    try std.testing.expectEqualSlices(u8, &.{ 2, 1, 0, 0, 7, 0, 0, 0 }, &finish.encode());
}

pub const Job = struct {
    id: u32,
    arrival: u64,
    service: u8,
    priority: u8,

    pub fn arrivalInput(self: Job) Arrival {
        return .{ .job_id = self.id, .priority = self.priority, .service = self.service, .tick = self.arrival };
    }
};

pub const Setup = struct {
    /// Jobs in job id order. The caller owns the slice.
    jobs: []Job,
    /// Generator state after every job was drawn.
    rng_state: u64,
};

/// Draws the jobs from SplitMix64 in job id order: an arrival tick in
/// [0, ticks), a service time in [1, 5], and a priority in [0, 2].
pub fn setup(gpa: std.mem.Allocator, seed: u64, ticks: u32, jobs: u32) error{ OutOfMemory, NoTicks }!Setup {
    if (ticks == 0) return error.NoTicks;
    const out = try gpa.alloc(Job, jobs);
    var rng = SplitMix64.init(seed);
    for (out, 0..) |*job, i| {
        job.* = drawJob(&rng, ticks, @intCast(i));
    }
    return .{ .jobs = out, .rng_state = rng.state };
}

fn drawJob(rng: *SplitMix64, ticks: u32, id: u32) Job {
    const arrival = rng.bounded(ticks);
    const service = rng.bounded(5) + 1;
    const priority = rng.bounded(3);
    return .{ .id = id, .arrival = arrival, .service = @intCast(service), .priority = @intCast(priority) };
}

/// Advances the same setup generator without retaining a job table.
pub fn setupState(seed: u64, ticks: u32, jobs: u32) error{NoTicks}!u64 {
    if (ticks == 0) return error.NoTicks;
    var rng = SplitMix64.init(seed);
    for (0..jobs) |i| _ = drawJob(&rng, ticks, @intCast(i));
    return rng.state;
}

test "replay setup state needs no generated job table" {
    const gpa = std.testing.allocator;
    for ([_]u32{ 0, 1, 8, 101 }) |jobs| {
        const s = try setup(gpa, 6, 13, jobs);
        defer gpa.free(s.jobs);
        try std.testing.expectEqual(s.rng_state, try setupState(6, 13, jobs));
    }
    try std.testing.expectError(error.NoTicks, setupState(6, 0, 8));
}

test "setup draws the fixture jobs for seed 6" {
    const gpa = std.testing.allocator;
    const s = try setup(gpa, 6, 12, 8);
    defer gpa.free(s.jobs);
    try std.testing.expectEqual(@as(usize, 8), s.jobs.len);
    try std.testing.expectEqual(Job{ .id = 0, .arrival = 0, .service = 2, .priority = 2 }, s.jobs[0]);
    try std.testing.expectEqual(Job{ .id = 3, .arrival = 1, .service = 2, .priority = 0 }, s.jobs[3]);
    try std.testing.expectEqual(@as(u64, 0x6526b0e96899febb), s.rng_state);
    try std.testing.expectError(error.NoTicks, setup(gpa, 6, 0, 8));
}

/// A waiting or running job. For the running job, service is the time left.
pub const Slot = struct {
    id: u32,
    priority: u8,
    service: u8,
};

pub const domain_tag = "echo.jobqueue.state.v1\x00";
/// Bytes of the canonical state before the queued jobs.
pub const canonical_fixed_len = domain_tag.len + 8 * 3 + 4 + 4 * 4;
pub const canonical_slot_len = 8;
pub const Digest = [std.crypto.hash.sha2.Sha256.digest_length]u8;

pub const State = struct {
    seed: u64,
    rng_state: u64,
    /// Virtual clock: the number of finished ticks.
    clock: u64 = 0,
    running: ?Slot = null,
    /// Waiting jobs in arrival order.
    queue: std.ArrayList(Slot) = .empty,
    completed: u32 = 0,
    started: u32 = 0,

    pub fn deinit(self: *State, gpa: std.mem.Allocator) void {
        self.queue.deinit(gpa);
        self.* = undefined;
    }

    fn fixedPart(self: State) [canonical_fixed_len]u8 {
        var b: [canonical_fixed_len]u8 = @splat(0);
        @memcpy(b[0..domain_tag.len], domain_tag);
        const p = domain_tag.len;
        std.mem.writeInt(u64, b[p..][0..8], self.seed, .little);
        std.mem.writeInt(u64, b[p + 8 ..][0..8], self.rng_state, .little);
        std.mem.writeInt(u64, b[p + 16 ..][0..8], self.clock, .little);
        const r = self.running orelse Slot{ .id = 0, .priority = 0, .service = 0 };
        b[p + 24] = @intFromBool(self.running != null);
        b[p + 25] = r.priority;
        b[p + 26] = r.service;
        std.mem.writeInt(u32, b[p + 28 ..][0..4], r.id, .little);
        std.mem.writeInt(u32, b[p + 32 ..][0..4], @intCast(self.queue.items.len), .little);
        std.mem.writeInt(u32, b[p + 36 ..][0..4], self.completed, .little);
        std.mem.writeInt(u32, b[p + 40 ..][0..4], self.started, .little);
        return b;
    }

    fn slotBytes(s: Slot) [canonical_slot_len]u8 {
        var b: [canonical_slot_len]u8 = @splat(0);
        std.mem.writeInt(u32, b[0..4], s.id, .little);
        b[4] = s.priority;
        b[5] = s.service;
        return b;
    }

    /// The canonical bytes of DESIGN.md. The caller owns the result.
    pub fn canonical(self: State, gpa: std.mem.Allocator) error{OutOfMemory}![]u8 {
        const out = try gpa.alloc(u8, canonical_fixed_len + canonical_slot_len * self.queue.items.len);
        @memcpy(out[0..canonical_fixed_len], &self.fixedPart());
        for (self.queue.items, 0..) |s, i| {
            @memcpy(out[canonical_fixed_len + i * canonical_slot_len ..][0..canonical_slot_len], &slotBytes(s));
        }
        return out;
    }

    /// SHA-256 of the canonical bytes, computed without allocating.
    pub fn digest(self: State) Digest {
        var h = std.crypto.hash.sha2.Sha256.init(.{});
        h.update(&self.fixedPart());
        for (self.queue.items) |s| h.update(&slotBytes(s));
        var out: Digest = undefined;
        h.final(&out);
        return out;
    }
};

test "canonical state has the documented layout" {
    const gpa = std.testing.allocator;
    try std.testing.expectEqual(67, canonical_fixed_len);
    var s = State{ .seed = 6, .rng_state = 0x6526b0e96899febb, .clock = 1 };
    defer s.deinit(gpa);
    s.running = .{ .id = 0, .priority = 2, .service = 1 };
    s.started = 1;
    try s.queue.append(gpa, .{ .id = 1, .priority = 0, .service = 1 });
    try s.queue.append(gpa, .{ .id = 2, .priority = 2, .service = 4 });
    const bytes = try s.canonical(gpa);
    defer gpa.free(bytes);
    // Tick 0 of the seeded fixture, from fixtures/canonical/states.json.
    var want: [83]u8 = undefined;
    _ = try std.fmt.hexToBytes(&want, "6563686f2e6a6f6271756575652e73746174652e7631000600000000000000bbfe9968e9b026650100000000000000010201000000000002000000000000000100000001000000000100000200000002040000");
    try std.testing.expectEqualSlices(u8, &want, bytes);
}

test "digest hashes the canonical bytes and depends on queue order" {
    const gpa = std.testing.allocator;
    var s = State{ .seed = 6, .rng_state = 1 };
    defer s.deinit(gpa);
    try s.queue.append(gpa, .{ .id = 1, .priority = 0, .service = 1 });
    try s.queue.append(gpa, .{ .id = 2, .priority = 0, .service = 1 });
    const bytes = try s.canonical(gpa);
    defer gpa.free(bytes);
    var want: Digest = undefined;
    std.crypto.hash.sha2.Sha256.hash(bytes, &want, .{});
    const before = s.digest();
    try std.testing.expectEqualSlices(u8, &want, &before);
    std.mem.swap(Slot, &s.queue.items[0], &s.queue.items[1]);
    try std.testing.expect(!std.mem.eql(u8, &before, &s.digest()));
}

/// Index of the waiting job to start: highest priority, lowest job id on a
/// tie. With reverse_tie set, a tie for the top priority picks the second
/// job instead, which is how the controlled divergence is made.
pub fn pick(queue: []const Slot, reverse_tie: bool) ?usize {
    var best: ?usize = null;
    var second: ?usize = null;
    for (queue, 0..) |s, i| {
        if (best == null or ranksAbove(s, queue[best.?])) {
            second = best;
            best = i;
        } else if (second == null or ranksAbove(s, queue[second.?])) {
            second = i;
        }
    }
    const b = best orelse return null;
    if (reverse_tie) {
        if (second) |s| if (queue[s].priority == queue[b].priority) return s;
    }
    return b;
}

fn ranksAbove(a: Slot, b: Slot) bool {
    if (a.priority != b.priority) return a.priority > b.priority;
    return a.id < b.id;
}

test "pick prefers priority, then the lowest job id" {
    const q = [_]Slot{
        .{ .id = 4, .priority = 1, .service = 1 },
        .{ .id = 2, .priority = 0, .service = 1 },
        .{ .id = 3, .priority = 1, .service = 1 },
    };
    try std.testing.expectEqual(@as(?usize, 2), pick(&q, false));
    try std.testing.expectEqual(@as(?usize, 0), pick(&q, true));
    try std.testing.expectEqual(@as(?usize, null), pick(&.{}, false));
}

test "reverse tie does nothing without a tie" {
    const q = [_]Slot{
        .{ .id = 1, .priority = 0, .service = 1 },
        .{ .id = 2, .priority = 2, .service = 1 },
    };
    try std.testing.expectEqual(@as(?usize, 1), pick(&q, true));
    try std.testing.expectEqual(@as(?usize, 0), pick(q[0..1], true));
}

pub const Sim = struct {
    state: State,
    /// Tick where a priority tie is broken the other way, or null.
    reverse_tie_at: ?u64 = null,

    pub fn init(seed: u64, rng_state: u64, reverse_tie_at: ?u64) Sim {
        return .{ .state = .{ .seed = seed, .rng_state = rng_state }, .reverse_tie_at = reverse_tie_at };
    }

    pub fn deinit(self: *Sim, gpa: std.mem.Allocator) void {
        self.state.deinit(gpa);
        self.* = undefined;
    }

    /// Runs the tick the virtual clock points at. arrivals are the tick's
    /// inputs in order. Each record goes to out.add(class, tick, payload):
    /// the inputs, a start, a finish, then the checkpoint.
    pub fn step(self: *Sim, gpa: std.mem.Allocator, arrivals: []const Arrival, out: anytype) !void {
        for (arrivals) |arrival| try self.acceptArrival(gpa, arrival, out);
        try self.finishTick(out);
    }

    /// Accepts one arrival without a separate array for all inputs at a tick.
    pub fn acceptArrival(self: *Sim, gpa: std.mem.Allocator, arrival: Arrival, out: anytype) !void {
        const s = &self.state;
        if (arrival.tick != s.clock) return error.BadInput;
        try s.queue.append(gpa, .{ .id = arrival.job_id, .priority = arrival.priority, .service = arrival.service });
        try out.add(.input, s.clock, &arrival.encode());
    }

    /// Completes the current tick after its last arrival.
    pub fn finishTick(self: *Sim, out: anytype) !void {
        const s = &self.state;
        const tick = s.clock;
        if (s.running == null) {
            const reverse = if (self.reverse_tie_at) |t| t == tick else false;
            if (pick(s.queue.items, reverse)) |i| {
                const job = s.queue.orderedRemove(i);
                s.running = job;
                s.started = try std.math.add(u32, s.started, 1);
                const obs = Observation{ .kind = .start, .priority = job.priority, .job_id = job.id };
                try out.add(.observation, tick, &obs.encode());
            }
        }
        if (s.running) |job| {
            const left = job.service - 1;
            if (left == 0) {
                s.running = null;
                s.completed = try std.math.add(u32, s.completed, 1);
                const obs = Observation{ .kind = .finish, .priority = job.priority, .job_id = job.id };
                try out.add(.observation, tick, &obs.encode());
            } else {
                s.running.?.service = left;
            }
        }
        s.clock = try std.math.add(u64, tick, 1);
        const d = s.digest();
        try out.add(.checkpoint, tick, &d);
    }
};

const TestSink = struct {
    classes: [8]u8 = undefined,
    len: usize = 0,

    fn add(self: *TestSink, class: enum { input, observation, checkpoint }, tick: u64, payload: []const u8) !void {
        _ = tick;
        _ = payload;
        self.classes[self.len] = @backingInt(class);
        self.len += 1;
    }
};

test "a tick queues arrivals, starts, serves, and checkpoints" {
    const gpa = std.testing.allocator;
    var sim = Sim.init(6, 0x6526b0e96899febb, null);
    defer sim.deinit(gpa);
    var sink = TestSink{};
    const arrivals = [_]Arrival{
        .{ .job_id = 0, .priority = 2, .service = 2, .tick = 0 },
        .{ .job_id = 1, .priority = 0, .service = 1, .tick = 0 },
        .{ .job_id = 2, .priority = 2, .service = 4, .tick = 0 },
    };
    try sim.step(gpa, &arrivals, &sink);
    try std.testing.expectEqualSlices(u8, &.{ 0, 0, 0, 1, 2 }, sink.classes[0..sink.len]);
    try std.testing.expectEqual(@as(u64, 1), sim.state.clock);
    var want: Digest = undefined;
    _ = try std.fmt.hexToBytes(&want, "737fa54b932ddc2584a63bb2b6bc4d779fdeeea9e0a9c49111b7c4a490e551c4");
    try std.testing.expectEqualSlices(u8, &want, &sim.state.digest());
}

test "an arrival for another tick is rejected" {
    const gpa = std.testing.allocator;
    var sim = Sim.init(0, 0, null);
    defer sim.deinit(gpa);
    var sink = TestSink{};
    const late = [_]Arrival{.{ .job_id = 0, .priority = 0, .service = 1, .tick = 3 }};
    try std.testing.expectError(error.BadInput, sim.step(gpa, &late, &sink));
}
