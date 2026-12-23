//! Finds v2 footer framing using fixed storage over a seekable source.
const std = @import("std");
const source = @import("source.zig");
const layout = @import("layout.zig");
const footer = @import("footer.zig");
const v2 = @import("v2read.zig");

const width = 16 * 1024;

pub const Candidates = struct {
    verified: ?v2.FooterAt = null,
    eof: ?v2.FooterAt = null,
};

pub fn detect(src: source.Source) error{ReadFailed}!Candidates {
    const n = layout.footer_len;
    const first_end = n + 12;
    if (src.len < first_end) return .{};
    var tail: [n]u8 = undefined;
    const tail_at = src.len - n;
    try src.readAll(tail_at, &tail);
    var result = Candidates{};
    if (v2.isFooterCandidate(&tail)) {
        result.eof = .{ .start = tail_at, .footer = footer.Footer.decode(&tail) };
        var hash = footer.Sha256.init(.{});
        try hashRange(src, tail_at + layout.footer_digest_offset, &hash);
        if (verify(hash, &tail)) {
            result.verified = result.eof;
            return result;
        }
    }
    // For recovery, a copied hash state validates each candidate. The live
    // prefix describes original bytes, including any earlier footer bytes.
    var carry: [width + n - 1]u8 = undefined;
    var base: usize = 0;
    var block_len: usize = 0;
    var from: usize = 0;
    var next_end: usize = first_end;
    var prefix = footer.Sha256.init(.{});
    var hashed: usize = 0;
    while (from < src.len - 1) {
        const count = @min(width, src.len - 1 - from);
        try src.readAll(from, carry[block_len..][0..count]);
        block_len += count;
        from += count;
        const end = base + block_len;
        while (next_end <= end) : (next_end += 1) {
            const start = next_end - n;
            const f = carry[start - base ..][0..n];
            if (!v2.isFooterCandidate(f)) continue;
            const digest_start = start + layout.footer_digest_offset;
            prefix.update(carry[hashed - base .. digest_start - base]);
            hashed = digest_start;
            if (verify(prefix, f)) result.verified = .{ .start = start, .footer = footer.Footer.decode(f) };
        }
        const keep = @min(block_len, n - 1);
        const next_base = end - keep;
        if (hashed < next_base) {
            prefix.update(carry[hashed - base .. next_base - base]);
            hashed = next_base;
        }
        @memmove(carry[0..keep], carry[block_len - keep .. block_len]);
        base = next_base;
        block_len = keep;
    }
    return result;
}

fn hashRange(src: source.Source, end: usize, hash: *footer.Sha256) error{ReadFailed}!void {
    var buffer: [width]u8 = undefined;
    var off: usize = 0;
    while (off < end) {
        const chunk = buffer[0..@min(end - off, buffer.len)];
        try src.readAll(off, chunk);
        hash.update(chunk);
        off += chunk.len;
    }
}

fn verify(prefix: footer.Sha256, raw: *const [layout.footer_len]u8) bool {
    const pos = layout.footer_digest_offset;
    var hash = prefix;
    hash.update(raw[pos + layout.digest_len ..]);
    var got: [layout.digest_len]u8 = undefined;
    hash.final(&got);
    return std.mem.eql(u8, &got, raw[pos..][0..layout.digest_len]);
}

test "a verified tail spanning a read boundary is found before trailing bytes" {
    const gpa = std.testing.allocator;
    const end = width + 7;
    const start = end - layout.footer_len;
    const raw = try gpa.alloc(u8, end + 15);
    defer gpa.free(raw);
    @memset(raw, 'x');
    const f = footer.Footer{ .stored_len = start - 36, .uncompressed_len = 200, .digest = @splat(0) };
    @memcpy(raw[start..end], &f.encode());
    const digest_start = start + layout.footer_digest_offset;
    @memcpy(raw[digest_start..][0..layout.digest_len], &footer.fileDigest(raw[0..end], digest_start));
    const memory = source.Memory{ .data = raw, .max_read = 63 };
    const candidates = try detect(memory.source());
    try std.testing.expectEqual(@as(usize, start), candidates.verified.?.start);
    try std.testing.expectEqual(@as(?v2.FooterAt, null), candidates.eof);
}
