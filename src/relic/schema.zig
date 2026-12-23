//! IDs for the Relic producer, independent of the trace container version.

const std = @import("std");
const format = @import("../format.zig");

pub const producer_id: u32 = 3;
pub const producer_version: u32 = 1;
pub const schema_id: u16 = 3;
pub const schema_version: u16 = 1;

pub const header: format.FileHeader = .{
    .producer_id = producer_id,
    .producer_version = producer_version,
    .schema_id = schema_id,
    .schema_version = schema_version,
};

pub fn matches(h: format.FileHeader) bool {
    return h.producer_id == producer_id and h.producer_version == producer_version and
        h.schema_id == schema_id and h.schema_version == schema_version and
        h.tick_unit == header.tick_unit and h.seed == header.seed;
}

test "Relic identity survives generic header encoding" {
    const h = (try format.FileHeader.decode(&header.encode())).header;
    try std.testing.expect(matches(h));
    try std.testing.expect(!matches(.{ .producer_id = 1, .schema_id = 1 }));
    var changed = h;
    changed.schema_version += 1;
    try std.testing.expect(!matches(changed));
}
