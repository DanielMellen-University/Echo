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
