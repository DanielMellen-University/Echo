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
