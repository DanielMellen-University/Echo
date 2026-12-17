//! The virtual clock of a replay. Time is the number of finished ticks and
//! only moves when the replay finishes a tick, never from the wall clock.

const std = @import("std");

pub const VirtualClock = struct {
    /// Ticks finished so far, which is also the tick that runs next.
    now: u64 = 0,
    /// Number of ticks in the run.
    ticks: u64,

    pub fn init(ticks: u64) VirtualClock {
        return .{ .ticks = ticks };
    }

    /// Returns the tick to run and moves the clock past it, or null once the
    /// run is over.
    pub fn next(self: *VirtualClock) ?u64 {
        if (self.now >= self.ticks) return null;
        const t = self.now;
        self.now += 1;
        return t;
    }

    pub fn done(self: VirtualClock) bool {
        return self.now >= self.ticks;
    }
};

test "clock yields every tick once, in order" {
    var c = VirtualClock.init(3);
    try std.testing.expectEqual(@as(?u64, 0), c.next());
    try std.testing.expectEqual(@as(?u64, 1), c.next());
    try std.testing.expect(!c.done());
    try std.testing.expectEqual(@as(?u64, 2), c.next());
    try std.testing.expectEqual(@as(?u64, null), c.next());
    try std.testing.expect(c.done());
}

test "a run with no ticks never yields" {
    var c = VirtualClock.init(0);
    try std.testing.expectEqual(@as(?u64, null), c.next());
}
