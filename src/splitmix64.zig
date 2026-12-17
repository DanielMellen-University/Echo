//! SplitMix64, the PRNG of the seeded job queue demo.
//! Reference: https://prng.di.unimi.it/splitmix.c
//!
//! The state starts at the seed, zero included. Each step advances the state by
//! the golden gamma, then mixes it. All arithmetic wraps modulo 2^64.

const std = @import("std");

pub const SplitMix64 = struct {
    state: u64,

    pub fn init(seed: u64) SplitMix64 {
        return .{ .state = seed };
    }

    pub fn next(self: *SplitMix64) u64 {
        self.state +%= 0x9E3779B97F4A7C15;
        var z = self.state;
        z = (z ^ (z >> 30)) *% 0xBF58476D1CE4E5B9;
        z = (z ^ (z >> 27)) *% 0x94D049BB133111EB;
        return z ^ (z >> 31);
    }

    /// Uniform value in [0, n) by rejection sampling on the low bits, so every
    /// platform consumes the same number of words. n must be in [1, 2^32].
    pub fn bounded(self: *SplitMix64, n: u32) u32 {
        std.debug.assert(n >= 1);
        const bits: u6 = @intCast(32 - @clz(n - 1));
        const mask: u64 = if (bits == 0) 0 else (@as(u64, 1) << bits) - 1;
        while (true) {
            const v = self.next() & mask;
            if (v < n) return @intCast(v);
        }
    }
};

test "SplitMix64 matches the agreed vectors" {
    const cases = [_]struct { seed: u64, want: [3]u64 }{
        .{ .seed = 0, .want = .{ 0xe220a8397b1dcdaf, 0x6e789e6aa1b965f4, 0x06c45d188009454f } },
        .{ .seed = 1, .want = .{ 0x910a2dec89025cc1, 0xbeeb8da1658eec67, 0xf893a2eefb32555e } },
    };
    for (cases) |c| {
        var rng = SplitMix64.init(c.seed);
        for (c.want) |w| try std.testing.expectEqual(w, rng.next());
    }
}

test "bounded draws stay in range and n = 1 consumes one word" {
    var rng = SplitMix64.init(6);
    var i: usize = 0;
    while (i < 1000) : (i += 1) try std.testing.expect(rng.bounded(12) < 12);
    var a = SplitMix64.init(3);
    try std.testing.expectEqual(@as(u32, 0), a.bounded(1));
    var b = SplitMix64.init(3);
    _ = b.next();
    try std.testing.expectEqual(b.state, a.state);
}
