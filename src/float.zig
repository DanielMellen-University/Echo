//! Canonical floating-point encoding for trace payloads and canonical state.
//! See the floating point section of DESIGN.md.
//!
//! A canonical float is its IEEE 754 bit pattern in little endian, with two
//! normalizations: every NaN, whatever its sign or payload, becomes the
//! canonical quiet NaN, and negative zero becomes positive zero. Subnormals
//! and infinities keep their exact bits. The same value therefore always
//! gives the same bytes and the same checkpoint digest, on every platform.

const std = @import("std");

/// The one NaN bit pattern a canonical f64 may carry.
pub const canonical_nan64: u64 = 0x7ff8000000000000;
/// The one NaN bit pattern a canonical f32 may carry.
pub const canonical_nan32: u32 = 0x7fc00000;

const sign64: u64 = 0x8000000000000000;
const exponent64: u64 = 0x7ff0000000000000;
const fraction64: u64 = 0x000fffffffffffff;
const sign32: u32 = 0x80000000;
const exponent32: u32 = 0x7f800000;
const fraction32: u32 = 0x007fffff;

/// True when the f64 bit pattern is a NaN of any sign or payload.
pub fn isNanBits64(bits: u64) bool {
    return bits & exponent64 == exponent64 and bits & fraction64 != 0;
}

/// True when the f32 bit pattern is a NaN of any sign or payload.
pub fn isNanBits32(bits: u32) bool {
    return bits & exponent32 == exponent32 and bits & fraction32 != 0;
}

/// The canonical bit pattern of a value: NaNs collapse to the canonical
/// quiet NaN and -0.0 collapses to +0.0. Every other value, subnormals and
/// infinities included, keeps its exact bits.
pub fn canonicalBits64(v: f64) u64 {
    if (std.math.isNan(v)) return canonical_nan64;
    if (v == 0) return 0;
    return @bitCast(v);
}

/// The canonical f32 bit pattern of a value. See canonicalBits64.
pub fn canonicalBits32(v: f32) u32 {
    if (std.math.isNan(v)) return canonical_nan32;
    if (v == 0) return 0;
    return @bitCast(v);
}

/// True when a bit pattern is already canonical: the only NaN allowed is
/// the canonical quiet NaN, and negative zero is not allowed.
pub fn isCanonicalBits64(bits: u64) bool {
    if (bits == sign64) return false;
    if (isNanBits64(bits)) return bits == canonical_nan64;
    return true;
}

/// True when an f32 bit pattern is already canonical. See isCanonicalBits64.
pub fn isCanonicalBits32(bits: u32) bool {
    if (bits == sign32) return false;
    if (isNanBits32(bits)) return bits == canonical_nan32;
    return true;
}

test "canonical bits normalize NaN payloads and signed zero" {
    try std.testing.expectEqual(canonical_nan64, canonicalBits64(std.math.nan(f64)));
    try std.testing.expectEqual(canonical_nan64, canonicalBits64(@bitCast(@as(u64, 0xfff8000000000001))));
    try std.testing.expectEqual(canonical_nan64, canonicalBits64(@bitCast(@as(u64, 0x7ff0000000000001))));
    try std.testing.expectEqual(@as(u64, 0), canonicalBits64(0.0));
    try std.testing.expectEqual(@as(u64, 0), canonicalBits64(-0.0));
    try std.testing.expectEqual(canonical_nan32, canonicalBits32(std.math.nan(f32)));
    try std.testing.expectEqual(canonical_nan32, canonicalBits32(@bitCast(@as(u32, 0xffc00001))));
    try std.testing.expectEqual(@as(u32, 0), canonicalBits32(-0.0));
}

test "canonical bits keep subnormals, infinities, and ordinary values exact" {
    const cases64 = [_]u64{
        0x0000000000000001, // smallest subnormal
        0x000fffffffffffff, // largest subnormal
        0x8000000000000001, // negative smallest subnormal
        0x7ff0000000000000, // +infinity
        0xfff0000000000000, // -infinity
        0x3ff0000000000000, // 1.0
        0xc004000000000000, // -2.5
    };
    for (cases64) |bits| {
        try std.testing.expectEqual(bits, canonicalBits64(@bitCast(bits)));
        try std.testing.expect(isCanonicalBits64(bits));
    }
    const cases32 = [_]u32{ 0x00000001, 0x007fffff, 0x7f800000, 0xff800000, 0x3f800000 };
    for (cases32) |bits| {
        try std.testing.expectEqual(bits, canonicalBits32(@bitCast(bits)));
        try std.testing.expect(isCanonicalBits32(bits));
    }
    try std.testing.expect(!isCanonicalBits64(sign64));
    try std.testing.expect(!isCanonicalBits64(0x7ff8000000000001));
    try std.testing.expect(!isCanonicalBits32(sign32));
    try std.testing.expect(!isCanonicalBits32(0xffc00000));
}

pub const DecodeError = error{
    /// The bytes are a NaN other than the canonical quiet NaN, or -0.0.
    NonCanonical,
};

/// Encodes a value as 8 canonical little endian bytes.
pub fn encode64(v: f64) [8]u8 {
    var b: [8]u8 = undefined;
    std.mem.writeInt(u64, &b, canonicalBits64(v), .little);
    return b;
}

/// Decodes 8 canonical little endian bytes. Non-canonical bytes are an
/// error, so a payload that was not written canonically is never silently
/// accepted as a different value.
pub fn decode64(b: *const [8]u8) DecodeError!f64 {
    const bits = std.mem.readInt(u64, b, .little);
    if (!isCanonicalBits64(bits)) return error.NonCanonical;
    return @bitCast(bits);
}

test "encode64 is little endian and decode64 round trips" {
    try std.testing.expectEqualSlices(u8, &.{ 0, 0, 0, 0, 0, 0, 0xf0, 0x3f }, &encode64(1.0));
    try std.testing.expectEqualSlices(u8, &.{ 0, 0, 0, 0, 0, 0, 0xf8, 0x7f }, &encode64(std.math.nan(f64)));
    try std.testing.expectEqualSlices(u8, &@as([8]u8, @splat(0)), &encode64(-0.0));
    const values = [_]f64{ 0.0, 1.5, -2.25, std.math.inf(f64), -std.math.inf(f64), 1e300, -1e-300 };
    for (values) |v| try std.testing.expectEqual(v, try decode64(&encode64(v)));
    const nan = try decode64(&encode64(std.math.nan(f64)));
    try std.testing.expect(std.math.isNan(nan));
    const sub: f64 = @bitCast(@as(u64, 1));
    try std.testing.expectEqual(sub, try decode64(&encode64(sub)));
}

test "decode64 rejects non-canonical bytes" {
    var b: [8]u8 = undefined;
    for ([_]u64{ sign64, 0x7ff8000000000001, 0xfff8000000000000, 0x7ff0000000000001 }) |bits| {
        std.mem.writeInt(u64, &b, bits, .little);
        try std.testing.expectError(error.NonCanonical, decode64(&b));
    }
}

/// Encodes a value as 4 canonical little endian bytes.
pub fn encode32(v: f32) [4]u8 {
    var b: [4]u8 = undefined;
    std.mem.writeInt(u32, &b, canonicalBits32(v), .little);
    return b;
}

/// Decodes 4 canonical little endian bytes. See decode64.
pub fn decode32(b: *const [4]u8) DecodeError!f32 {
    const bits = std.mem.readInt(u32, b, .little);
    if (!isCanonicalBits32(bits)) return error.NonCanonical;
    return @bitCast(bits);
}

test "encode32 is little endian and decode32 round trips or rejects" {
    try std.testing.expectEqualSlices(u8, &.{ 0, 0, 0x80, 0x3f }, &encode32(1.0));
    try std.testing.expectEqualSlices(u8, &.{ 0, 0, 0xc0, 0x7f }, &encode32(std.math.nan(f32)));
    const values = [_]f32{ 0.0, -0.5, 3.25, std.math.inf(f32), -std.math.inf(f32) };
    for (values) |v| try std.testing.expectEqual(v, try decode32(&encode32(v)));
    var b: [4]u8 = undefined;
    for ([_]u32{ sign32, 0x7fc00001, 0xffc00000 }) |bits| {
        std.mem.writeInt(u32, &b, bits, .little);
        try std.testing.expectError(error.NonCanonical, decode32(&b));
    }
}

/// The kind of a float value, for reporting and validation.
pub const Class = enum { zero, subnormal, normal, infinite, nan };

/// Classifies an f64 by its canonical bits, so -0.0 is zero and every NaN
/// is nan.
pub fn classify64(v: f64) Class {
    const bits = canonicalBits64(v);
    if (isNanBits64(bits)) return .nan;
    const exp = bits & exponent64;
    if (exp == exponent64) return .infinite;
    if (exp == 0) return if (bits & fraction64 == 0) .zero else .subnormal;
    return .normal;
}

/// Classifies an f32. See classify64.
pub fn classify32(v: f32) Class {
    const bits = canonicalBits32(v);
    if (isNanBits32(bits)) return .nan;
    const exp = bits & exponent32;
    if (exp == exponent32) return .infinite;
    if (exp == 0) return if (bits & fraction32 == 0) .zero else .subnormal;
    return .normal;
}

/// True when a value may take part in a simulation step: finite, so neither
/// NaN nor infinite. Subnormals and zero are finite.
pub fn isFinite64(v: f64) bool {
    return std.math.isFinite(v);
}

test "classify covers every float kind" {
    try std.testing.expectEqual(Class.zero, classify64(-0.0));
    try std.testing.expectEqual(Class.subnormal, classify64(@bitCast(@as(u64, 1))));
    try std.testing.expectEqual(Class.normal, classify64(-1.5));
    try std.testing.expectEqual(Class.infinite, classify64(std.math.inf(f64)));
    try std.testing.expectEqual(Class.nan, classify64(std.math.nan(f64)));
    try std.testing.expectEqual(Class.zero, classify32(0.0));
    try std.testing.expectEqual(Class.subnormal, classify32(@bitCast(@as(u32, 1))));
    try std.testing.expectEqual(Class.normal, classify32(2.5));
    try std.testing.expectEqual(Class.infinite, classify32(-std.math.inf(f32)));
    try std.testing.expectEqual(Class.nan, classify32(std.math.nan(f32)));
    try std.testing.expect(isFinite64(@bitCast(@as(u64, 1))));
    try std.testing.expect(!isFinite64(std.math.inf(f64)));
    try std.testing.expect(!isFinite64(std.math.nan(f64)));
}

/// A key that sorts canonical values in numeric order, with the canonical
/// NaN above +infinity and -0.0 equal to +0.0. Comparing keys compares the
/// values, which is what a canonical state encoding needs when floats take
/// part in an ordering.
pub fn orderKey64(v: f64) u64 {
    const bits = canonicalBits64(v);
    return if (bits & sign64 != 0) ~bits else bits | sign64;
}

/// The f32 total-order key. See orderKey64.
pub fn orderKey32(v: f32) u32 {
    const bits = canonicalBits32(v);
    return if (bits & sign32 != 0) ~bits else bits | sign32;
}

test "order keys sort values numerically with NaN last" {
    const values = [_]f64{
        -std.math.inf(f64),                     -1e300, -2.5,  -1.0,
        @bitCast(@as(u64, 0x8000000000000001)), -0.0,   0.0,   @bitCast(@as(u64, 1)),
        0.5,                                    1.0,    1e300, std.math.inf(f64),
        std.math.nan(f64),
    };
    var i: usize = 1;
    while (i < values.len) : (i += 1) {
        try std.testing.expect(orderKey64(values[i - 1]) <= orderKey64(values[i]));
    }
    try std.testing.expectEqual(orderKey64(-0.0), orderKey64(0.0));
    try std.testing.expect(orderKey64(-1.0) < orderKey64(1.0));
    try std.testing.expect(orderKey32(-1.0) < orderKey32(-0.0));
    try std.testing.expectEqual(orderKey32(-0.0), orderKey32(0.0));
    try std.testing.expect(orderKey32(std.math.inf(f32)) < orderKey32(std.math.nan(f32)));
}

/// Writes the canonical encoding of v into buf at offset. The caller checks
/// that 8 bytes fit, as with the integer writers in format/bytes.zig.
pub fn write64(buf: []u8, offset: usize, v: f64) void {
    @memcpy(buf[offset..][0..8], &encode64(v));
}

/// Writes the canonical f32 encoding of v into buf at offset.
pub fn write32(buf: []u8, offset: usize, v: f32) void {
    @memcpy(buf[offset..][0..4], &encode32(v));
}

pub const ReadError = DecodeError || error{OutOfBounds};

/// Reads a canonical f64 from buf at offset.
pub fn read64(buf: []const u8, offset: usize) ReadError!f64 {
    if (offset > buf.len or buf.len - offset < 8) return error.OutOfBounds;
    return decode64(buf[offset..][0..8]);
}

/// Reads a canonical f32 from buf at offset.
pub fn read32(buf: []const u8, offset: usize) ReadError!f32 {
    if (offset > buf.len or buf.len - offset < 4) return error.OutOfBounds;
    return decode32(buf[offset..][0..4]);
}

/// Appends the canonical encoding of v to a byte list being built, for
/// canonical state and event payloads.
pub fn append64(gpa: std.mem.Allocator, out: *std.ArrayList(u8), v: f64) std.mem.Allocator.Error!void {
    try out.appendSlice(gpa, &encode64(v));
}

/// Appends the canonical f32 encoding of v to a byte list.
pub fn append32(gpa: std.mem.Allocator, out: *std.ArrayList(u8), v: f32) std.mem.Allocator.Error!void {
    try out.appendSlice(gpa, &encode32(v));
}

test "write, read, and append agree with encode" {
    const gpa = std.testing.allocator;
    var buf: [16]u8 = @splat(0xaa);
    write64(&buf, 2, -2.5);
    write32(&buf, 10, 0.5);
    try std.testing.expectEqual(@as(f64, -2.5), try read64(&buf, 2));
    try std.testing.expectEqual(@as(f32, 0.5), try read32(&buf, 10));
    try std.testing.expectError(error.OutOfBounds, read64(&buf, 9));
    try std.testing.expectError(error.OutOfBounds, read32(&buf, 13));
    try std.testing.expectError(error.OutOfBounds, read64(&buf, 100));

    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(gpa);
    try append64(gpa, &out, 1.0);
    try append32(gpa, &out, -0.0);
    try std.testing.expectEqualSlices(u8, &encode64(1.0), out.items[0..8]);
    try std.testing.expectEqualSlices(u8, &@as([4]u8, @splat(0)), out.items[8..12]);
}
