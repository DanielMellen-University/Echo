//! Options shared by explicitly requested Relic record and replay.

const std = @import("std");
const Io = std.Io;
const host = @import("../relic/host.zig");
const input = @import("../relic/input.zig");
const pin = @import("../relic/pin.zig");
const args = @import("args.zig");
const exit = @import("exit.zig");
const fs = @import("fs.zig");
const format = @import("../format.zig");
const replay_mod = @import("../replay.zig");
const relic_verify = @import("../relic/verify.zig");
const relic_record = @import("../relic/record.zig");

pub const Options = struct {
    executable: ?[]const u8 = null,
    program: ?[]const u8 = null,
    stdin_path: ?[]const u8 = null,
    argv: ?[]const []const u8 = null,

    pub fn present(self: Options) bool {
        return self.executable != null or self.program != null or self.stdin_path != null or self.argv != null;
    }

    /// Returns false for flags belonging to the enclosing command.
    pub fn parse(self: *Options, arg: []const u8, cursor: *args.Cursor) !bool {
        if (std.mem.eql(u8, arg, "--")) {
            self.argv = cursor.items[cursor.index..];
            cursor.index = cursor.items.len;
        } else {
            const slot = if (std.mem.eql(u8, arg, "--relic")) &self.executable else if (std.mem.eql(u8, arg, "--program")) &self.program else if (std.mem.eql(u8, arg, "--stdin")) &self.stdin_path else return false;
            if (slot.* != null) return error.DuplicateRelicOption;
            const path = try cursor.nextValue();
            if (path.len == 0) return error.MissingValue;
            slot.* = path;
        }
        return true;
    }

    pub fn aliasesOutput(self: Options, gpa: std.mem.Allocator, io: Io, path: []const u8) !bool {
        for ([_]?[]const u8{ self.executable, self.program, self.stdin_path }) |candidate| {
            if (candidate) |source| {
                if (try fs.samePath(gpa, io, source, path)) return true;
            }
        }
        return false;
    }
};

pub const Local = struct {
    source: []u8,
    stdin: ?[]u8,
    invocation: input.Invocation,

    pub fn read(gpa: std.mem.Allocator, io: Io, opts: Options) !Local {
        const source = try host.readSource(gpa, io, opts.program orelse return error.RelicOptionsRequired);
        errdefer gpa.free(source);
        const stdin = if (opts.stdin_path) |path| try host.readStdin(gpa, io, path) else null;
        errdefer if (stdin) |bytes| gpa.free(bytes);
        const invocation: input.Invocation = .{ .args = opts.argv orelse &.{}, .stdin = stdin orelse "" };
        try invocation.validate();
        return .{ .source = source, .stdin = stdin, .invocation = invocation };
    }

    pub fn deinit(self: Local, gpa: std.mem.Allocator) void {
        gpa.free(self.source);
        if (self.stdin) |bytes| gpa.free(bytes);
    }
};

pub fn report(command: []const u8, failure: anyerror, err: anytype) !u8 {
    if (failure == error.OutOfMemory) return failure;
    const message: []const u8 = switch (failure) {
        error.RelicUnavailable, error.InvalidExe => "cannot run the Relic executable; provide an installed Relic " ++ pin.version,
        error.RelicVersionMismatch => "wrong Relic version; expected " ++ pin.version,
        error.AbsoluteExecutableRequired => "--relic needs the absolute path to a trusted executable",
        error.WindowsExeRequired => "--relic needs a native .exe on Windows",
        error.RelicOptionsRequired => "provide --relic <absolute executable> and --program <local source>",
        error.RelicSourceMismatch => "local source does not match the trace; Relic was not run",
        error.RelicInvocationMismatch => "arguments or stdin do not match the trace; Relic was not run",
        error.RelicSchemaMismatch, error.MalformedRelicTrace, error.MalformedRelicInput, error.MalformedRelicObservation, error.RelicCheckpointMismatch => "invalid Relic trace schema, payload, or checkpoint",
        error.Timeout => "Relic exceeded the subprocess time limit",
        error.StreamTooLong => "Relic exceeded the output limit",
        error.TooManyRelicArgs, error.RelicArgsTooLarge, error.InvalidRelicArg => "Relic arguments exceed limits or contain invalid UTF-8 or NUL",
        error.RelicStdinTooLarge => "Relic stdin exceeds the 64 KiB limit",
        error.SourceTooLarge => "Relic source exceeds the 1 MiB limit",
        else => @errorName(failure),
    };
    try err.print("echo {s}: {s}\n", .{ command, message });
    return switch (failure) {
        error.RelicSourceMismatch, error.RelicInvocationMismatch => exit.mismatch,
        error.RelicSchemaMismatch, error.MalformedRelicTrace, error.MalformedRelicInput, error.MalformedRelicObservation, error.RelicCheckpointMismatch => exit.corrupt,
        error.RelicOptionsRequired, error.AbsoluteExecutableRequired, error.WindowsExeRequired, error.TooManyRelicArgs, error.RelicArgsTooLarge, error.InvalidRelicArg => exit.usage,
        else => exit.io_error,
    };
}

pub fn replayTrace(gpa: std.mem.Allocator, io: Io, trace: *const format.Trace, opts: Options) !replay_mod.Verdict {
    _ = try relic_verify.validate(trace);
    const executable = opts.executable orelse return error.RelicOptionsRequired;
    const local = try Local.read(gpa, io, opts);
    defer local.deinit(gpa);
    const digest = try relic_verify.requireInvocation(gpa, trace, local.source, local.invocation);
    var recorded = try replay_mod.run.fromTrace(gpa, trace);
    errdefer recorded.deinit();
    const captured = try host.execute(gpa, io, executable, local.source, local.invocation);
    defer captured.deinit(gpa);
    const replayed = try relic_record.makeInvocation(gpa, digest, local.invocation, captured.output());
    return .{ .recorded = recorded, .replayed = replayed };
}
