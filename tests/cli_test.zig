//! End-to-end integration tests invoking the built echo binary.

const std = @import("std");
const builtin = @import("builtin");

const echo_bin = if (builtin.os.tag == .windows) "zig-out\\bin\\echo.exe" else "zig-out/bin/echo";

const RunOutput = struct {
    code: u8,
    stdout: []u8,
    stderr: []u8,

    fn deinit(self: *RunOutput, gpa: std.mem.Allocator) void {
        gpa.free(self.stdout);
        gpa.free(self.stderr);
    }
};

fn runEcho(gpa: std.mem.Allocator, args: []const []const u8) !RunOutput {
    var argv: std.ArrayList([]const u8) = .empty;
    defer argv.deinit(gpa);
    try argv.append(gpa, echo_bin);
    try argv.appendSlice(gpa, args);

    const res = try std.process.run(gpa, std.testing.io, .{ .argv = argv.items });
    const code: u8 = switch (res.term) {
        .exited => |c| c,
        else => 255,
    };
    return .{ .code = code, .stdout = res.stdout, .stderr = res.stderr };
}

fn readFile(gpa: std.mem.Allocator, path: []const u8) ![]u8 {
    return std.Io.Dir.cwd().readFileAlloc(std.testing.io, path, gpa, .limited(64 * 1024 * 1024));
}

fn tmpFile(gpa: std.mem.Allocator, sub_path: []const u8, name: []const u8) ![]u8 {
    return std.fs.path.join(gpa, &.{ ".zig-cache", "tmp", sub_path, name });
}

test "version, help, subcommand help, and unknown command" {
    const gpa = std.testing.allocator;

    var ver = try runEcho(gpa, &.{"version"});
    defer ver.deinit(gpa);
    try std.testing.expectEqual(@as(u8, 0), ver.code);
    try std.testing.expectEqualStrings("echo 2.0.0 (trace format 1.0)\n", ver.stdout);

    var help = try runEcho(gpa, &.{"help"});
    defer help.deinit(gpa);
    try std.testing.expectEqual(@as(u8, 0), help.code);
    try std.testing.expect(std.mem.indexOf(u8, help.stdout, "record") != null);
    try std.testing.expect(std.mem.indexOf(u8, help.stdout, "inspect") != null);
    try std.testing.expect(std.mem.indexOf(u8, help.stdout, "replay") != null);
    try std.testing.expect(std.mem.indexOf(u8, help.stdout, "compare") != null);
    try std.testing.expect(std.mem.indexOf(u8, help.stdout, "view") != null);

    var sub_help = try runEcho(gpa, &.{ "compare", "--help" });
    defer sub_help.deinit(gpa);
    try std.testing.expectEqual(@as(u8, 0), sub_help.code);
    try std.testing.expect(std.mem.indexOf(u8, sub_help.stdout, "Usage: echo compare") != null);

    var bad = try runEcho(gpa, &.{"not-a-command"});
    defer bad.deinit(gpa);
    try std.testing.expectEqual(@as(u8, 2), bad.code);
    try std.testing.expect(std.mem.indexOf(u8, bad.stderr, "unknown command") != null);
}

test "all version aliases report 2.0.0 and the same default trace format" {
    const gpa = std.testing.allocator;
    for ([_][]const u8{ "--version", "-V" }) |alias| {
        var result = try runEcho(gpa, &.{alias});
        defer result.deinit(gpa);
        try std.testing.expectEqual(@as(u8, 0), result.code);
        try std.testing.expectEqualStrings("echo 2.0.0 (trace format 1.0)\n", result.stdout);
        try std.testing.expectEqualStrings("", result.stderr);
    }
}

test "record writes the demo seed trace and inspect classifies it complete" {
    const gpa = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const trace_path = try tmpFile(gpa, &tmp.sub_path, "demo.echo");
    defer gpa.free(trace_path);
    const trans_path = try tmpFile(gpa, &tmp.sub_path, "demo.transcript");
    defer gpa.free(trans_path);

    var rec = try runEcho(gpa, &.{ "record", "--out", trace_path, "--transcript", trans_path });
    defer rec.deinit(gpa);
    try std.testing.expectEqual(@as(u8, 0), rec.code);
    try std.testing.expect(std.mem.indexOf(u8, rec.stdout, "seed: 6\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, rec.stdout, "ticks: 12\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, rec.stdout, "jobs: 8\n") != null);

    const want_trans = try readFile(gpa, "fixtures/replay/clean.transcript");
    defer gpa.free(want_trans);
    const got_trans = try readFile(gpa, trans_path);
    defer gpa.free(got_trans);
    try std.testing.expectEqualStrings(want_trans, got_trans);

    var insp = try runEcho(gpa, &.{ "inspect", trace_path, "--index" });
    defer insp.deinit(gpa);
    try std.testing.expectEqual(@as(u8, 0), insp.code);
    try std.testing.expect(std.mem.indexOf(u8, insp.stdout, "status: complete\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, insp.stdout, "seed=6\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, insp.stdout, "index (") != null);
}

test "default recordings match explicit format 1 bytes and transcripts" {
    const gpa = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const implicit_trace = try tmpFile(gpa, &tmp.sub_path, "implicit.echo");
    defer gpa.free(implicit_trace);
    const explicit_trace = try tmpFile(gpa, &tmp.sub_path, "explicit.echo");
    defer gpa.free(explicit_trace);
    const implicit_transcript = try tmpFile(gpa, &tmp.sub_path, "implicit.transcript");
    defer gpa.free(implicit_transcript);
    const explicit_transcript = try tmpFile(gpa, &tmp.sub_path, "explicit.transcript");
    defer gpa.free(explicit_transcript);

    var default_record = try runEcho(gpa, &.{ "record", "--out", implicit_trace, "--transcript", implicit_transcript });
    defer default_record.deinit(gpa);
    try std.testing.expectEqual(@as(u8, 0), default_record.code);
    var format_one = try runEcho(gpa, &.{ "record", "--out", explicit_trace, "--transcript", explicit_transcript, "--format", "1" });
    defer format_one.deinit(gpa);
    try std.testing.expectEqual(@as(u8, 0), format_one.code);

    const default_bytes = try readFile(gpa, implicit_trace);
    defer gpa.free(default_bytes);
    const format_one_bytes = try readFile(gpa, explicit_trace);
    defer gpa.free(format_one_bytes);
    try std.testing.expectEqualSlices(u8, default_bytes, format_one_bytes);
    const default_lines = try readFile(gpa, implicit_transcript);
    defer gpa.free(default_lines);
    const format_one_lines = try readFile(gpa, explicit_transcript);
    defer gpa.free(format_one_lines);
    try std.testing.expectEqualSlices(u8, default_lines, format_one_lines);
}

test "inspect returns exact exit codes on complete, incomplete, and corrupt fixtures" {
    const gpa = std.testing.allocator;

    var ok = try runEcho(gpa, &.{ "inspect", "fixtures/seeded-jobqueue.echo" });
    defer ok.deinit(gpa);
    try std.testing.expectEqual(@as(u8, 0), ok.code);
    try std.testing.expect(std.mem.indexOf(u8, ok.stdout, "status: complete\n") != null);

    var inc = try runEcho(gpa, &.{ "inspect", "fixtures/truncated-payload.echo" });
    defer inc.deinit(gpa);
    try std.testing.expectEqual(@as(u8, 3), inc.code);
    try std.testing.expect(std.mem.indexOf(u8, inc.stdout, "status: incomplete\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, inc.stdout, "reason: unverified_tail\n") != null);

    var missing_term = try runEcho(gpa, &.{ "inspect", "fixtures/missing-terminal.echo" });
    defer missing_term.deinit(gpa);
    try std.testing.expectEqual(@as(u8, 3), missing_term.code);
    try std.testing.expect(std.mem.indexOf(u8, missing_term.stdout, "reason: missing_terminal\n") != null);

    var bad_crc = try runEcho(gpa, &.{ "inspect", "fixtures/bad-checksum.echo" });
    defer bad_crc.deinit(gpa);
    try std.testing.expectEqual(@as(u8, 4), bad_crc.code);
    try std.testing.expect(std.mem.indexOf(u8, bad_crc.stdout, "status: corrupt\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, bad_crc.stdout, "reason: bad_checksum\n") != null);

    var missing = try runEcho(gpa, &.{ "inspect", "fixtures/does-not-exist.echo" });
    defer missing.deinit(gpa);
    try std.testing.expectEqual(@as(u8, 5), missing.code);
}

test "replay produces byte-identical transcripts across two runs on the fixture" {
    const gpa = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const t1 = try tmpFile(gpa, &tmp.sub_path, "run1.transcript");
    defer gpa.free(t1);
    const t2 = try tmpFile(gpa, &tmp.sub_path, "run2.transcript");
    defer gpa.free(t2);

    var r1 = try runEcho(gpa, &.{ "replay", "fixtures/seeded-jobqueue.echo", "--transcript", t1 });
    defer r1.deinit(gpa);
    try std.testing.expectEqual(@as(u8, 0), r1.code);
    try std.testing.expect(std.mem.indexOf(u8, r1.stdout, "result: match\n") != null);

    var r2 = try runEcho(gpa, &.{ "replay", "fixtures/seeded-jobqueue.echo", "--transcript", t2 });
    defer r2.deinit(gpa);
    try std.testing.expectEqual(@as(u8, 0), r2.code);

    var r_stdout = try runEcho(gpa, &.{ "replay", "fixtures/seeded-jobqueue.echo", "--transcript", "-" });
    defer r_stdout.deinit(gpa);
    try std.testing.expectEqual(@as(u8, 0), r_stdout.code);

    const want = try readFile(gpa, "fixtures/replay/clean.transcript");
    defer gpa.free(want);
    const got1 = try readFile(gpa, t1);
    defer gpa.free(got1);
    const got2 = try readFile(gpa, t2);
    defer gpa.free(got2);

    try std.testing.expectEqualStrings(want, got1);
    try std.testing.expectEqualStrings(got1, got2);
    try std.testing.expectEqualStrings(want, r_stdout.stdout);
}

test "replay and compare reproduce the tick-6 divergence with exact digests" {
    const gpa = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const clean_path = try tmpFile(gpa, &tmp.sub_path, "clean.echo");
    defer gpa.free(clean_path);
    const div_path = try tmpFile(gpa, &tmp.sub_path, "diverged.echo");
    defer gpa.free(div_path);
    const div_trans = try tmpFile(gpa, &tmp.sub_path, "diverged.transcript");
    defer gpa.free(div_trans);

    var rec_clean = try runEcho(gpa, &.{ "record", "--out", clean_path, "--seed", "6", "--ticks", "12", "--jobs", "8" });
    defer rec_clean.deinit(gpa);
    try std.testing.expectEqual(@as(u8, 0), rec_clean.code);

    var rec_div = try runEcho(gpa, &.{ "record", "--out", div_path, "--seed", "6", "--ticks", "12", "--jobs", "8", "--reverse-tie-at", "6" });
    defer rec_div.deinit(gpa);
    try std.testing.expectEqual(@as(u8, 0), rec_div.code);

    const expected_cp = "expected_checkpoint: c468d673eed978bb8b9e570371fd5f06cca864eed3dffc33360b444cba03438a\n";
    const actual_cp = "actual_checkpoint: bcde4a024d1577e722e9c0b89b456a5ca6276fc5a30bc13ca5ae74db7d37c323\n";

    var rep_div = try runEcho(gpa, &.{ "replay", clean_path, "--reverse-tie-at", "6", "--transcript", div_trans });
    defer rep_div.deinit(gpa);
    try std.testing.expectEqual(@as(u8, 1), rep_div.code);
    try std.testing.expect(std.mem.indexOf(u8, rep_div.stdout, "first_mismatch_tick: 6\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, rep_div.stdout, expected_cp) != null);
    try std.testing.expect(std.mem.indexOf(u8, rep_div.stdout, actual_cp) != null);

    const want_div = try readFile(gpa, "fixtures/replay/diverged.transcript");
    defer gpa.free(want_div);
    const got_div = try readFile(gpa, div_trans);
    defer gpa.free(got_div);
    try std.testing.expectEqualStrings(want_div, got_div);

    var cmp = try runEcho(gpa, &.{ "compare", clean_path, div_path });
    defer cmp.deinit(gpa);
    try std.testing.expectEqual(@as(u8, 1), cmp.code);
    try std.testing.expect(std.mem.indexOf(u8, cmp.stdout, "first_mismatch_tick: 6\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, cmp.stdout, expected_cp) != null);
    try std.testing.expect(std.mem.indexOf(u8, cmp.stdout, actual_cp) != null);

    var cmp_same = try runEcho(gpa, &.{ "compare", "fixtures/seeded-jobqueue.echo", clean_path });
    defer cmp_same.deinit(gpa);
    try std.testing.expectEqual(@as(u8, 0), cmp_same.code);
    try std.testing.expect(std.mem.indexOf(u8, cmp_same.stdout, "result: match\n") != null);
}

test "compare supports --transcript mode and rejects incomplete, corrupt, and schema mismatches" {
    const gpa = std.testing.allocator;

    var tr_ok = try runEcho(gpa, &.{ "compare", "--transcript", "fixtures/replay/clean.transcript", "fixtures/replay/clean.transcript" });
    defer tr_ok.deinit(gpa);
    try std.testing.expectEqual(@as(u8, 0), tr_ok.code);

    var tr_div = try runEcho(gpa, &.{ "compare", "--transcript", "fixtures/replay/clean.transcript", "fixtures/replay/diverged.transcript" });
    defer tr_div.deinit(gpa);
    try std.testing.expectEqual(@as(u8, 1), tr_div.code);
    try std.testing.expect(std.mem.indexOf(u8, tr_div.stdout, "first_mismatch_tick: 6\n") != null);

    var schema_err = try runEcho(gpa, &.{ "compare", "fixtures/seeded-jobqueue.echo", "fixtures/other-producer.echo" });
    defer schema_err.deinit(gpa);
    try std.testing.expectEqual(@as(u8, 4), schema_err.code);
    try std.testing.expect(std.mem.indexOf(u8, schema_err.stderr, "schema mismatch") != null);

    var rep_schema = try runEcho(gpa, &.{ "replay", "fixtures/other-producer.echo" });
    defer rep_schema.deinit(gpa);
    try std.testing.expectEqual(@as(u8, 4), rep_schema.code);
    try std.testing.expect(std.mem.indexOf(u8, rep_schema.stderr, "unsupported schema") != null);

    var rep_inc = try runEcho(gpa, &.{ "replay", "fixtures/missing-terminal.echo" });
    defer rep_inc.deinit(gpa);
    try std.testing.expectEqual(@as(u8, 3), rep_inc.code);

    var rep_corrupt = try runEcho(gpa, &.{ "replay", "fixtures/bad-checksum.echo" });
    defer rep_corrupt.deinit(gpa);
    try std.testing.expectEqual(@as(u8, 4), rep_corrupt.code);
}

test "DESIGN.md release check passes end to end through the CLI" {
    const gpa = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const fresh_trace = try tmpFile(gpa, &tmp.sub_path, "fresh.echo");
    defer gpa.free(fresh_trace);
    const fresh_trans = try tmpFile(gpa, &tmp.sub_path, "fresh.transcript");
    defer gpa.free(fresh_trans);
    const fixture_trans = try tmpFile(gpa, &tmp.sub_path, "fixture.transcript");
    defer gpa.free(fixture_trans);
    const fresh_replay_trans = try tmpFile(gpa, &tmp.sub_path, "fresh-replay.transcript");
    defer gpa.free(fresh_replay_trans);
    const div_trace = try tmpFile(gpa, &tmp.sub_path, "diverged.echo");
    defer gpa.free(div_trace);

    var r_rec = try runEcho(gpa, &.{ "record", "--out", fresh_trace, "--seed", "6", "--ticks", "12", "--jobs", "8", "--transcript", fresh_trans });
    defer r_rec.deinit(gpa);
    try std.testing.expectEqual(@as(u8, 0), r_rec.code);

    var r_fix = try runEcho(gpa, &.{ "replay", "fixtures/seeded-jobqueue.echo", "--transcript", fixture_trans });
    defer r_fix.deinit(gpa);
    try std.testing.expectEqual(@as(u8, 0), r_fix.code);

    var r_fresh = try runEcho(gpa, &.{ "replay", fresh_trace, "--transcript", fresh_replay_trans });
    defer r_fresh.deinit(gpa);
    try std.testing.expectEqual(@as(u8, 0), r_fresh.code);

    const want = try readFile(gpa, "fixtures/replay/clean.transcript");
    defer gpa.free(want);
    const got_fresh = try readFile(gpa, fresh_trans);
    defer gpa.free(got_fresh);
    const got_fix = try readFile(gpa, fixture_trans);
    defer gpa.free(got_fix);
    const got_replay = try readFile(gpa, fresh_replay_trans);
    defer gpa.free(got_replay);

    try std.testing.expectEqualStrings(want, got_fresh);
    try std.testing.expectEqualStrings(want, got_fix);
    try std.testing.expectEqualStrings(want, got_replay);

    var r_div_rec = try runEcho(gpa, &.{ "record", "--out", div_trace, "--seed", "6", "--ticks", "12", "--jobs", "8", "--reverse-tie-at", "6" });
    defer r_div_rec.deinit(gpa);
    try std.testing.expectEqual(@as(u8, 0), r_div_rec.code);

    var r_cmp = try runEcho(gpa, &.{ "compare", fresh_trace, div_trace });
    defer r_cmp.deinit(gpa);
    try std.testing.expectEqual(@as(u8, 1), r_cmp.code);
    try std.testing.expect(std.mem.indexOf(u8, r_cmp.stdout, "first_mismatch_tick: 6\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, r_cmp.stdout, "expected_checkpoint: c468d673eed978bb8b9e570371fd5f06cca864eed3dffc33360b444cba03438a\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, r_cmp.stdout, "actual_checkpoint: bcde4a024d1577e722e9c0b89b456a5ca6276fc5a30bc13ca5ae74db7d37c323\n") != null);
}

fn expectContains(haystack: []const u8, needle: []const u8) !void {
    if (std.mem.indexOf(u8, haystack, needle) == null) {
        std.debug.print("missing '{s}' in:\n{s}\n", .{ needle, haystack });
        return error.MissingText;
    }
}

test "record --format 2 writes a format 2.0 trace that inspect, replay, and compare read" {
    const gpa = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const v1 = try tmpFile(gpa, &tmp.sub_path, "v1.echo");
    defer gpa.free(v1);
    const v2 = try tmpFile(gpa, &tmp.sub_path, "v2.echo");
    defer gpa.free(v2);
    const d2 = try tmpFile(gpa, &tmp.sub_path, "d2.echo");
    defer gpa.free(d2);

    var r1 = try runEcho(gpa, &.{ "record", "--out", v1 });
    defer r1.deinit(gpa);
    try std.testing.expectEqual(@as(u8, 0), r1.code);
    var r2 = try runEcho(gpa, &.{ "record", "--out", v2, "--format", "2" });
    defer r2.deinit(gpa);
    try std.testing.expectEqual(@as(u8, 0), r2.code);
    var r3 = try runEcho(gpa, &.{ "record", "--out", d2, "--format", "2", "--reverse-tie-at", "6" });
    defer r3.deinit(gpa);
    try std.testing.expectEqual(@as(u8, 0), r3.code);

    var bad = try runEcho(gpa, &.{ "record", "--out", v2, "--format", "3" });
    defer bad.deinit(gpa);
    try std.testing.expectEqual(@as(u8, 2), bad.code);

    var ins1 = try runEcho(gpa, &.{ "inspect", v1 });
    defer ins1.deinit(gpa);
    try expectContains(ins1.stdout, "format: 1.0\ncompression: none\ndigest: none\n");

    var ins2 = try runEcho(gpa, &.{ "inspect", v2, "--index" });
    defer ins2.deinit(gpa);
    try std.testing.expectEqual(@as(u8, 0), ins2.code);
    try expectContains(ins2.stdout, "status: complete\n");
    try expectContains(ins2.stdout, "header: version=2.0 ");
    try expectContains(ins2.stdout, "format: 2.0\ncompression: deflate\ndigest: sha256 verified ");
    try expectContains(ins2.stdout, "index (2 entries):\n");

    var rp = try runEcho(gpa, &.{ "replay", v2 });
    defer rp.deinit(gpa);
    try std.testing.expectEqual(@as(u8, 0), rp.code);
    try expectContains(rp.stdout, "result: match\n");

    var c12 = try runEcho(gpa, &.{ "compare", v1, v2 });
    defer c12.deinit(gpa);
    try std.testing.expectEqual(@as(u8, 0), c12.code);
    try expectContains(c12.stdout, "result: match\n");

    var c21 = try runEcho(gpa, &.{ "compare", v2, "fixtures/seeded-jobqueue.echo" });
    defer c21.deinit(gpa);
    try std.testing.expectEqual(@as(u8, 0), c21.code);

    var cd = try runEcho(gpa, &.{ "compare", v1, d2 });
    defer cd.deinit(gpa);
    try std.testing.expectEqual(@as(u8, 1), cd.code);
    try expectContains(cd.stdout, "first_mismatch_tick: 6\n");
}

test "damaged and cut format 2.0 traces exit 4 and 3 from inspect and replay" {
    const gpa = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const v2 = try tmpFile(gpa, &tmp.sub_path, "v2.echo");
    defer gpa.free(v2);
    var r2 = try runEcho(gpa, &.{ "record", "--out", v2, "--format", "2" });
    defer r2.deinit(gpa);
    const data = try readFile(gpa, v2);
    defer gpa.free(data);

    const cut = try tmpFile(gpa, &tmp.sub_path, "cut.echo");
    defer gpa.free(cut);
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "cut.echo", .data = data[0 .. data.len - 10] });
    var ic = try runEcho(gpa, &.{ "inspect", cut });
    defer ic.deinit(gpa);
    try std.testing.expectEqual(@as(u8, 3), ic.code);
    try expectContains(ic.stdout, "status: incomplete\n");
    try expectContains(ic.stdout, "digest: sha256 missing\n");
    var rc = try runEcho(gpa, &.{ "replay", cut });
    defer rc.deinit(gpa);
    try std.testing.expectEqual(@as(u8, 3), rc.code);

    const bad = try gpa.dupe(u8, data);
    defer gpa.free(bad);
    bad[100] ^= 0x01;
    const bad_path = try tmpFile(gpa, &tmp.sub_path, "bad.echo");
    defer gpa.free(bad_path);
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "bad.echo", .data = bad });
    var ib = try runEcho(gpa, &.{ "inspect", bad_path });
    defer ib.deinit(gpa);
    try std.testing.expectEqual(@as(u8, 4), ib.code);
    try expectContains(ib.stdout, "reason: digest_mismatch\n");
    var rb = try runEcho(gpa, &.{ "replay", bad_path });
    defer rb.deinit(gpa);
    try std.testing.expectEqual(@as(u8, 4), rb.code);
    var cb = try runEcho(gpa, &.{ "compare", v2, bad_path });
    defer cb.deinit(gpa);
    try std.testing.expectEqual(@as(u8, 4), cb.code);
}

test "view prints a static listing through pipes and marks divergence" {
    const gpa = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const clean = try tmpFile(gpa, &tmp.sub_path, "clean.echo");
    defer gpa.free(clean);
    const diverged = try tmpFile(gpa, &tmp.sub_path, "diverged.echo");
    defer gpa.free(diverged);
    const compact = try tmpFile(gpa, &tmp.sub_path, "compact.echo");
    defer gpa.free(compact);

    var rec = try runEcho(gpa, &.{ "record", "--out", clean });
    defer rec.deinit(gpa);
    try std.testing.expectEqual(@as(u8, 0), rec.code);
    var rec_div = try runEcho(gpa, &.{ "record", "--out", diverged, "--reverse-tie-at", "6" });
    defer rec_div.deinit(gpa);
    try std.testing.expectEqual(@as(u8, 0), rec_div.code);
    var rec_v2 = try runEcho(gpa, &.{ "record", "--out", compact, "--format", "2" });
    defer rec_v2.deinit(gpa);
    try std.testing.expectEqual(@as(u8, 0), rec_v2.code);

    // The test harness pipes stdout, so view must print the static
    // listing instead of waiting for keys.
    var view = try runEcho(gpa, &.{ "view", clean });
    defer view.deinit(gpa);
    try std.testing.expectEqual(@as(u8, 0), view.code);
    try expectContains(view.stdout, "status: complete\n");
    try expectContains(view.stdout, "format: 1.0 compression: none digest: none\n");
    try expectContains(view.stdout, "tick 6\n");
    try expectContains(view.stdout, "checkpoint c468d673eed978bb8b9e570371fd5f06cca864eed3dffc33360b444cba03438a\n");

    var view_div = try runEcho(gpa, &.{ "view", clean, "--compare", diverged });
    defer view_div.deinit(gpa);
    try std.testing.expectEqual(@as(u8, 1), view_div.code);
    try expectContains(view_div.stdout, "result: mismatch\n");
    try expectContains(view_div.stdout, "first_mismatch_tick: 6\n");
    try expectContains(view_div.stdout, "tick 6 <-- first mismatch\n");

    var view_v2 = try runEcho(gpa, &.{ "view", compact, "--compare", clean, "--static" });
    defer view_v2.deinit(gpa);
    try std.testing.expectEqual(@as(u8, 0), view_v2.code);
    try expectContains(view_v2.stdout, "format: 2.0 compression: deflate digest: sha256 verified\n");
    try expectContains(view_v2.stdout, "result: match\n");

    var view_help = try runEcho(gpa, &.{ "view", "--help" });
    defer view_help.deinit(gpa);
    try std.testing.expectEqual(@as(u8, 0), view_help.code);
    try expectContains(view_help.stdout, "Usage: echo view");
    try expectContains(view_help.stdout, "--compare");
}

test "view returns exact exit codes on incomplete and corrupt fixtures" {
    const gpa = std.testing.allocator;

    var inc = try runEcho(gpa, &.{ "view", "fixtures/truncated-payload.echo" });
    defer inc.deinit(gpa);
    try std.testing.expectEqual(@as(u8, 3), inc.code);
    try expectContains(inc.stdout, "status: incomplete\n");
    try expectContains(inc.stdout, "tick 0\n");

    var bad = try runEcho(gpa, &.{ "view", "fixtures/bad-checksum.echo" });
    defer bad.deinit(gpa);
    try std.testing.expectEqual(@as(u8, 4), bad.code);
    try expectContains(bad.stdout, "status: corrupt\n");
    try expectContains(bad.stdout, "reason: bad_checksum\n");

    var usage = try runEcho(gpa, &.{"view"});
    defer usage.deinit(gpa);
    try std.testing.expectEqual(@as(u8, 2), usage.code);
    try expectContains(usage.stderr, "missing required trace path");
}

test "bench prints record, replay, and compare throughput lines" {
    const gpa = std.testing.allocator;
    var out = try runEcho(gpa, &.{ "bench", "--ticks", "100", "--jobs", "20", "--iterations", "2" });
    defer out.deinit(gpa);
    try std.testing.expectEqual(@as(u8, 0), out.code);
    try expectContains(out.stdout, "bench workload: seed=6 ticks=100 jobs=20 iterations=2\n");
    try expectContains(out.stdout, "bench record:");
    try expectContains(out.stdout, "bench replay:");
    try expectContains(out.stdout, "bench compare:");
    try expectContains(out.stdout, "records_per_sec=");
    try expectContains(out.stdout, "report only, no pass or fail threshold");

    var help = try runEcho(gpa, &.{ "help", "bench" });
    defer help.deinit(gpa);
    try std.testing.expectEqual(@as(u8, 0), help.code);
    try expectContains(help.stdout, "Usage: echo bench");
    try expectContains(help.stdout, "--iterations");

    var bad = try runEcho(gpa, &.{ "bench", "--iterations", "0" });
    defer bad.deinit(gpa);
    try std.testing.expectEqual(@as(u8, 2), bad.code);
    try expectContains(bad.stderr, "--iterations must be at least 1");
}
