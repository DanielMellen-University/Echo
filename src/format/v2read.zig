//! Recognizes and opens format 2.0 traces for the reader.
//!
//! A file is a format 2.0 candidate when its header says so (major 2 and
//! file header flag bit 0) or when a footer with a valid digest sits at or
//! before the end of the file. The digest decides, so a flipped bit in the
//! version or flag fields cannot pass a format 2.0 file off as format 1.0.

const std = @import("std");
const Allocator = std.mem.Allocator;
const bytes = @import("bytes.zig");
const layout = @import("layout.zig");
const deflate = @import("deflate.zig");
const footer_mod = @import("footer.zig");
const reader = @import("reader.zig");
const Trace = reader.Trace;

pub const Opened = union(enum) {
    /// The trace was classified without a chunk stream to scan.
    done,
    /// A logical format 1.0 image: the file header rewritten as 1.0,
    /// followed by the decompressed chunk stream. The caller owns it.
    body: []u8,
};

/// Largest chunk stream a reader decompresses.
pub const max_uncompressed: u64 = 1 << 31;

fn headerSaysV2(data: []const u8) bool {
    if (data.len < 12) return false;
    if (!std.mem.eql(u8, data[0..4], layout.file_magic)) return false;
    return bytes.readU16(data, 4) == layout.format_v2_major and
        bytes.readU16(data, 10) & layout.flag_v2_container != 0;
}

const Candidate = struct {
    /// Offset of the footer.
    start: usize,
    intact: bool,
};

/// Checks a footer candidate that ends at end.
fn candidateAt(data: []const u8, end: usize) ?Candidate {
    const start = end - layout.footer_len;
    const f = data[start..end][0..layout.footer_len];
    const s = footer_mod.hasStartMagic(f);
    const e = footer_mod.hasEndMagic(f);
    if (!s and !e) return null;
    return .{ .start = start, .intact = s and e };
}

/// The context has consumed the bytes preceding this candidate's digest field.
fn finishCandidate(data: []const u8, start: usize, prefix: footer_mod.Sha256) bool {
    const digest_start = start + layout.footer_digest_offset;
    const stored = data[digest_start..][0..layout.digest_len];
    const end = start + layout.footer_len;
    var hash = prefix;
    hash.update(data[digest_start + layout.digest_len .. end]);
    var got: [layout.digest_len]u8 = undefined;
    hash.final(&got);
    return std.mem.eql(u8, stored, &got);
}

/// Prefer a verified footer at EOF. In recovery, reuse the running hash of
/// the unmodified prefix so each input byte joins the shared hash once.
/// Finishing a candidate adds only its fixed-width tail to a copied state.
fn findVerifiedFooter(data: []const u8) ?usize {
    const first_end = layout.footer_len + 12;
    if (data.len < first_end) return null;

    if (candidateAt(data, data.len)) |c| {
        var prefix = footer_mod.Sha256.init(.{});
        prefix.update(data[0 .. c.start + layout.footer_digest_offset]);
        if (finishCandidate(data, c.start, prefix)) return c.start;
    }

    var prefix = footer_mod.Sha256.init(.{});
    var hashed_until: usize = 0;
    var verified: ?usize = null;
    for (first_end..data.len) |end| {
        const c = candidateAt(data, end) orelse continue;
        const digest_start = c.start + layout.footer_digest_offset;
        prefix.update(data[hashed_until..digest_start]);
        hashed_until = digest_start;
        if (finishCandidate(data, c.start, prefix)) verified = c.start;
    }
    return verified;
}

fn stop(t: *Trace, status: reader.Status, reason: reader.Reason, offset: usize) ?Opened {
    t.status = status;
    t.reason = reason;
    t.first_bad_offset = offset;
    return .done;
}

pub const FooterAt = struct { start: usize, footer: footer_mod.Footer };
pub const Body = struct { first: usize, end: usize, plain_len: usize };
pub const Classification = union(enum) { not_v2, done, body: Body };

pub fn isFooterCandidate(f: *const [layout.footer_len]u8) bool {
    return footer_mod.hasStartMagic(f) or footer_mod.hasEndMagic(f);
}

/// Classifies the container from its fixed header and footer facts. Callers
/// are responsible for checking the digest before supplying verified data.
pub fn classify(prefix: []const u8, len: usize, verified: ?FooterAt, eof_candidate: ?FooterAt, t: *Trace) Classification {
    const says_v2 = headerSaysV2(prefix);
    if (!says_v2 and verified == null) return .not_v2;

    t.info.compression = .deflate;
    t.info.digest = .missing;
    t.info.major = bytes.readU16(prefix, 4);
    t.info.minor = bytes.readU16(prefix, 6);
    if (verified) |v| {
        t.info.digest = .verified;
        return if (verifiedBody(prefix, len, t, v, says_v2)) |body| .{ .body = body } else .done;
    }

    if (len < layout.file_header_len) {
        _ = stop(t, .incomplete, .unverified_tail, 0);
        return .done;
    }
    if (len >= layout.file_header_len + layout.footer_len) {
        if (eof_candidate) |c| {
            t.info.digest = .mismatch;
            t.info.digest_value = c.footer.digest;
            _ = stop(t, .corrupt, .digest_mismatch, c.start + layout.footer_digest_offset);
            return .done;
        }
    }
    const header_len = bytes.readU16(prefix, 8);
    if (header_len < layout.file_header_len or header_len > len) {
        _ = stop(t, .corrupt, .short_file_header, 8);
        return .done;
    }
    t.header_len = header_len;
    t.verified_end_offset = header_len;
    _ = stop(t, .incomplete, .unverified_tail, header_len);
    return .done;
}

fn rejectBody(t: *Trace, reason: reader.Reason, offset: usize) ?Body {
    _ = stop(t, .corrupt, reason, offset);
    return null;
}

fn verifiedBody(data: []const u8, len: usize, t: *Trace, verified: FooterAt, says_v2: bool) ?Body {
    const start = verified.start;
    const end = start + layout.footer_len;
    const f = verified.footer;
    t.info.digest_value = f.digest;
    t.info.stored_len = f.stored_len;
    t.info.uncompressed_len = f.uncompressed_len;

    if (len < layout.file_header_len) return rejectBody(t, .short_file_header, 0);
    // The digest matched, so the header is exactly as written.
    if (!says_v2 or bytes.readU16(data, 4) != layout.format_v2_major) {
        return rejectBody(t, .unsupported_major, 4);
    }
    const header_len = bytes.readU16(data, 8);
    if (header_len < layout.file_header_len or header_len > start) {
        return rejectBody(t, .short_file_header, 8);
    }
    t.header_len = header_len;
    if (end != len) return rejectBody(t, .trailing_bytes, end);
    if (f.stored_len != start - header_len) return rejectBody(t, .bad_footer, start);
    if (header_len < 28 or bytes.readU16(data, 26) != layout.compression_deflate) {
        return rejectBody(t, .bad_footer, 26);
    }
    if (f.uncompressed_len > max_uncompressed) return rejectBody(t, .bad_footer, start + 12);

    t.header = .{
        .major = layout.format_v2_major,
        .minor = bytes.readU16(data, 6),
        .flags = bytes.readU16(data, 10),
        .producer_id = bytes.readU32(data, 12),
        .producer_version = bytes.readU32(data, 16),
        .schema_id = bytes.readU16(data, 20),
        .schema_version = bytes.readU16(data, 22),
        .tick_unit = bytes.readU16(data, 24),
        .seed = bytes.readU64(data, 28),
    };

    return .{ .first = header_len, .end = start, .plain_len = @intCast(f.uncompressed_len) };
}

/// Returns null when data is not a format 2.0 trace.
pub fn detect(gpa: Allocator, data: []const u8, t: *Trace) Allocator.Error!?Opened {
    const verified_offset = findVerifiedFooter(data);
    const verified: ?FooterAt = if (verified_offset) |start| .{
        .start = start,
        .footer = footer_mod.Footer.decode(data[start..][0..layout.footer_len]),
    } else null;
    const eof: ?FooterAt = if (data.len >= layout.file_header_len + layout.footer_len)
        if (candidateAt(data, data.len)) |c| .{
            .start = c.start,
            .footer = footer_mod.Footer.decode(data[c.start..][0..layout.footer_len]),
        } else null
    else
        null;
    const body = switch (classify(data[0..@min(layout.file_header_len, data.len)], data.len, verified, eof, t)) {
        .not_v2 => return null,
        .done => return .done,
        .body => |b| b,
    };
    const header_len = body.first;
    const plain = deflate.decompress(gpa, data[header_len..body.end], body.plain_len) catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return stop(t, .corrupt, .bad_compression, header_len).?,
    };
    defer gpa.free(plain);

    const logical = try gpa.alloc(u8, header_len + plain.len);
    @memcpy(logical[0..header_len], data[0..header_len]);
    @memcpy(logical[header_len..], plain);
    bytes.writeU16(logical, 4, layout.format_major);
    bytes.writeU16(logical, 10, bytes.readU16(logical, 10) & ~layout.flag_v2_container);
    bytes.writeU16(logical, 26, 0);
    return .{ .body = logical };
}
