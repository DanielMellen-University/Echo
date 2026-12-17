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
