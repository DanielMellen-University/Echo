//! The program's exact byte identity; traces never carry executable source.

const std = @import("std");

pub const max_source_bytes = 1024 * 1024;
pub const Digest = [std.crypto.hash.sha2.Sha256.digest_length]u8;

pub fn fingerprint(source: []const u8) error{SourceTooLarge}!Digest {
    if (source.len > max_source_bytes) return error.SourceTooLarge;
    var digest: Digest = undefined;
    std.crypto.hash.sha2.Sha256.hash(source, &digest, .{});
    return digest;
}

test "source identity is a byte-exact SHA-256 fingerprint" {
    const a = try fingerprint("abc");
    const hex = std.fmt.bytesToHex(a, .lower);
    try std.testing.expectEqualStrings("ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad", &hex);
    const b = try fingerprint("abc\r\n");
    const c = try fingerprint("abc\n");
    try std.testing.expect(!std.mem.eql(u8, &b, &c));
}

pub const max_args = 64;
pub const max_arg_bytes = 8192;
pub const max_stdin_bytes = 64 * 1024;

pub const Invocation = struct {
    args: []const []const u8 = &.{},
    stdin: []const u8 = "",

    pub fn validate(self: Invocation) !void {
        if (self.args.len > max_args) return error.TooManyRelicArgs;
        if (self.stdin.len > max_stdin_bytes) return error.RelicStdinTooLarge;
        var total: usize = 0;
        for (self.args) |arg| {
            if (arg.len > max_arg_bytes - total) return error.RelicArgsTooLarge;
            if (!std.unicode.utf8ValidateSlice(arg) or std.mem.indexOfScalar(u8, arg, 0) != null)
                return error.InvalidRelicArg;
            total += arg.len;
        }
    }
};

/// Fixed source identity followed by counted arguments and exact stdin bytes.
pub fn encode(gpa: std.mem.Allocator, digest: Digest, invocation: Invocation) ![]u8 {
    try invocation.validate();
    var size: usize = digest.len + 2 + 4 + invocation.stdin.len;
    for (invocation.args) |arg| size += 2 + arg.len;
    const bytes = try gpa.alloc(u8, size);
    @memcpy(bytes[0..digest.len], &digest);
    std.mem.writeInt(u16, bytes[digest.len..][0..2], @intCast(invocation.args.len), .little);
    var offset: usize = digest.len + 2;
    for (invocation.args) |arg| {
        std.mem.writeInt(u16, bytes[offset..][0..2], @intCast(arg.len), .little);
        offset += 2;
        @memcpy(bytes[offset..][0..arg.len], arg);
        offset += arg.len;
    }
    std.mem.writeInt(u32, bytes[offset..][0..4], @intCast(invocation.stdin.len), .little);
    @memcpy(bytes[offset + 4 ..], invocation.stdin);
    return bytes;
}

/// Verify an encoded input without allocating argv or treating it as executable.
pub fn validatePayload(bytes: []const u8) !Digest {
    const size = @sizeOf(Digest);
    if (bytes.len < size + 2 + 4) return error.MalformedRelicInput;
    var rest = bytes[size..];
    const count = std.mem.readInt(u16, rest[0..2], .little);
    if (count > max_args) return error.MalformedRelicInput;
    rest = rest[2..];
    var total: usize = 0;
    for (0..count) |_| {
        if (rest.len < 2) return error.MalformedRelicInput;
        const len = std.mem.readInt(u16, rest[0..2], .little);
        rest = rest[2..];
        if (len > rest.len or len > max_arg_bytes - total) return error.MalformedRelicInput;
        const arg = rest[0..len];
        if (!std.unicode.utf8ValidateSlice(arg) or std.mem.indexOfScalar(u8, arg, 0) != null)
            return error.MalformedRelicInput;
        rest = rest[len..];
        total += len;
    }
    if (rest.len < 4) return error.MalformedRelicInput;
    const stdin_len = std.mem.readInt(u32, rest[0..4], .little);
    if (stdin_len > max_stdin_bytes or stdin_len != rest.len - 4) return error.MalformedRelicInput;
    return bytes[0..size].*;
}

test "Relic input binds argument boundaries and stdin bytes independently" {
    const gpa = std.testing.allocator;
    const digest = try fingerprint("print(42)");
    const a = try encode(gpa, digest, .{ .args = &.{ "", "--option", "two words" }, .stdin = "one\r\ntwo\n" });
    defer gpa.free(a);
    const b = try encode(gpa, digest, .{ .args = &.{ "", "--option", "two", "words" }, .stdin = "one\r\ntwo\n" });
    defer gpa.free(b);
    try std.testing.expect(!std.mem.eql(u8, a, b));
    try std.testing.expectEqualSlices(u8, &digest, &(try validatePayload(a)));
    for (0..a.len) |end| try std.testing.expectError(error.MalformedRelicInput, validatePayload(a[0..end]));
    try std.testing.expectError(error.InvalidRelicArg, encode(gpa, digest, .{ .args = &.{"a\x00b"} }));
}
