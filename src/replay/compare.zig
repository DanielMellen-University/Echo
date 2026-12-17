//! Compares two runs tick by tick and reports the first tick where they
//! differ. A matching final checkpoint is not enough: a run can diverge and
//! converge again, so the earliest mismatch is what counts.

const std = @import("std");
const Record = @import("recording.zig").Record;

pub const Mismatch = struct {
    tick: u64,
    /// Records of the mismatching tick in each run. Empty when the run has
    /// no records at that tick. Slices borrow from the compared runs.
    expected: []const Record,
    actual: []const Record,

    /// Payload of the last checkpoint at the tick, or null if there is none.
    pub fn expectedCheckpoint(self: Mismatch) ?[]const u8 {
        return lastCheckpoint(self.expected);
    }

    pub fn actualCheckpoint(self: Mismatch) ?[]const u8 {
        return lastCheckpoint(self.actual);
    }
};

fn lastCheckpoint(records: []const Record) ?[]const u8 {
    var i = records.len;
    while (i > 0) {
        i -= 1;
        if (records[i].class == .checkpoint) return records[i].payload;
    }
    return null;
}

/// The records of the tick that starts at records[0].
fn tickGroup(records: []const Record) []const Record {
    var n: usize = 0;
    while (n < records.len and records[n].tick == records[0].tick) n += 1;
    return records[0..n];
}

fn sameGroup(a: []const Record, b: []const Record) bool {
    if (a.len != b.len) return false;
    for (a, b) |x, y| if (!x.eql(y)) return false;
    return true;
}

/// Returns the first tick where the runs differ in event order, record
/// bytes, or checkpoint digest, or null when they match. Both inputs are in
/// (tick, ordinal) order. A tick that only one run has is a mismatch, so a
/// different final tick is caught too.
pub fn firstMismatch(expected: []const Record, actual: []const Record) ?Mismatch {
    var e = expected;
    var a = actual;
    while (e.len > 0 or a.len > 0) {
        const eg = if (e.len > 0) tickGroup(e) else e[0..0];
        const ag = if (a.len > 0) tickGroup(a) else a[0..0];
        if (eg.len == 0 or ag.len == 0 or eg[0].tick != ag[0].tick) {
            const tick = if (eg.len == 0) ag[0].tick else if (ag.len == 0) eg[0].tick else @min(eg[0].tick, ag[0].tick);
            return .{
                .tick = tick,
                .expected = if (eg.len > 0 and eg[0].tick == tick) eg else eg[0..0],
                .actual = if (ag.len > 0 and ag[0].tick == tick) ag else ag[0..0],
            };
        }
        if (!sameGroup(eg, ag)) return .{ .tick = eg[0].tick, .expected = eg, .actual = ag };
        e = e[eg.len..];
        a = a[ag.len..];
    }
    return null;
}

fn r(tick: u64, ordinal: u32, class: @import("../format.zig").Class, payload: []const u8) Record {
    return .{ .tick = tick, .ordinal = ordinal, .class = class, .payload = payload };
}

test "identical runs have no mismatch" {
    const run = [_]Record{ r(0, 0, .input, "a"), r(0, 1, .checkpoint, "c0"), r(1, 0, .checkpoint, "c1") };
    try std.testing.expect(firstMismatch(&run, &run) == null);
    try std.testing.expect(firstMismatch(&.{}, &.{}) == null);
}

test "the earliest differing tick wins even if the runs converge" {
    const a = [_]Record{ r(0, 0, .checkpoint, "c0"), r(1, 0, .observation, "s1"), r(1, 1, .checkpoint, "x"), r(2, 0, .checkpoint, "z") };
    const b = [_]Record{ r(0, 0, .checkpoint, "c0"), r(1, 0, .checkpoint, "y"), r(2, 0, .checkpoint, "z") };
    const m = firstMismatch(&a, &b).?;
    try std.testing.expectEqual(@as(u64, 1), m.tick);
    try std.testing.expectEqual(@as(usize, 2), m.expected.len);
    try std.testing.expectEqual(@as(usize, 1), m.actual.len);
    try std.testing.expectEqualStrings("x", m.expectedCheckpoint().?);
    try std.testing.expectEqualStrings("y", m.actualCheckpoint().?);
}

test "a missing or extra tick is a mismatch at that tick" {
    const a = [_]Record{ r(0, 0, .checkpoint, "c0"), r(1, 0, .checkpoint, "c1") };
    const short = [_]Record{r(0, 0, .checkpoint, "c0")};
    const m = firstMismatch(&a, &short).?;
    try std.testing.expectEqual(@as(u64, 1), m.tick);
    try std.testing.expectEqual(@as(usize, 0), m.actual.len);
    try std.testing.expect(m.actualCheckpoint() == null);
    const n = firstMismatch(&short, &a).?;
    try std.testing.expectEqual(@as(u64, 1), n.tick);
    try std.testing.expectEqual(@as(usize, 0), n.expected.len);

    const skip = [_]Record{ r(0, 0, .checkpoint, "c0"), r(2, 0, .checkpoint, "c2") };
    const g = firstMismatch(&a, &skip).?;
    try std.testing.expectEqual(@as(u64, 1), g.tick);
    try std.testing.expectEqual(@as(usize, 1), g.expected.len);
    try std.testing.expectEqual(@as(usize, 0), g.actual.len);
}

test "ordinal and class differences count" {
    const a = [_]Record{r(0, 0, .observation, "p")};
    const b = [_]Record{r(0, 1, .observation, "p")};
    const c = [_]Record{r(0, 0, .input, "p")};
    try std.testing.expectEqual(@as(u64, 0), firstMismatch(&a, &b).?.tick);
    try std.testing.expectEqual(@as(u64, 0), firstMismatch(&a, &c).?.tick);
}
