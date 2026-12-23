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
