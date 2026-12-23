//! Packs repository-owned assets and WebAssembly into one static HTML file.
const std = @import("std");
const max_asset = 1024 * 1024;

const Slot = struct { marker: []const u8, content: []const u8 };

fn writePackage(template: []const u8, slots: []const Slot, output: *std.Io.Writer) !void {
    var remaining = template;
    for (slots) |slot| {
        const at = std.mem.indexOf(u8, remaining, slot.marker) orelse return error.MissingBrowserAsset;
        try output.writeAll(remaining[0..at]);
        try output.writeAll(slot.content);
        remaining = remaining[at + slot.marker.len ..];
        if (std.mem.indexOf(u8, remaining, slot.marker) != null) return error.RepeatedBrowserAsset;
    }
    try output.writeAll(remaining);
}

fn containsScriptEnd(text: []const u8) bool {
    const delimiter = "</script";
    if (text.len < delimiter.len) return false;
    for (0..text.len - delimiter.len + 1) |i| {
        if (std.ascii.eqlIgnoreCase(text[i..][0..delimiter.len], delimiter)) return true;
    }
    return false;
}

pub fn main(init: std.process.Init) !void {
    const gpa = init.arena.allocator();
    const args = try init.minimal.args.toSlice(gpa);
    if (args.len != 7) return error.InvalidArguments;
    const io = init.io;
    const cwd = std.Io.Dir.cwd();
    const page = try cwd.readFileAlloc(io, args[1], gpa, .limited(max_asset));
    const css = try cwd.readFileAlloc(io, args[2], gpa, .limited(max_asset));
    const wasm = try cwd.readFileAlloc(io, args[3], gpa, .limited(max_asset));
    const worker = try cwd.readFileAlloc(io, args[4], gpa, .limited(max_asset));
    const app = try cwd.readFileAlloc(io, args[5], gpa, .limited(max_asset));
    if (containsScriptEnd(worker) or containsScriptEnd(app)) return error.UnsafeScriptAsset;
    // Only the source-controlled scripts are embedded. Trace data is not
    // an argument to this tool, and no input file is included in the page.
    const enc = std.base64.standard.Encoder;
    const wasm_buf = try gpa.alloc(u8, enc.calcSize(wasm.len));
    const packed_bytes = enc.encode(wasm_buf, wasm);
    const file = try cwd.createFile(io, args[6], .{});
    defer file.close(io);
    var buffer: [8192]u8 = undefined;
    var output = file.writerStreaming(io, &buffer);
    try writePackage(page, &.{
        .{ .marker = "@@STYLE@@", .content = css },
        .{ .marker = "@@WASM@@", .content = packed_bytes },
        .{ .marker = "@@WORKER@@", .content = worker },
        .{ .marker = "@@APP@@", .content = app },
    }, &output.interface);
    try output.interface.flush();
}

test "asset packer inserts in order and rejects missing or repeated markers" {
    try std.testing.expect(containsScriptEnd("x</ScRiPt >"));
    try std.testing.expect(!containsScriptEnd("safe emitted text"));
    var bytes: [64]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&bytes);
    try writePackage("A[1]B[2]C", &.{
        .{ .marker = "[1]", .content = "one" },
        .{ .marker = "[2]", .content = "two" },
    }, &writer);
    try std.testing.expectEqualStrings("AoneBtwoC", writer.buffered());
    writer = .fixed(&bytes);
    try std.testing.expectError(error.MissingBrowserAsset, writePackage("A", &.{.{ .marker = "[1]", .content = "" }}, &writer));
    writer = .fixed(&bytes);
    try std.testing.expectError(error.RepeatedBrowserAsset, writePackage("A[1][1]", &.{.{ .marker = "[1]", .content = "" }}, &writer));
}
