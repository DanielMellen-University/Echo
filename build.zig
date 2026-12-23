const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    const mod = b.addModule("echo", .{
        .root_source_file = b.path("src/root.zig"),
        .target = target,
    });

    const exe = b.addExecutable(.{
        .name = "echo",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/main.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{
                .{ .name = "echo", .module = mod },
            },
        }),
    });
    b.installArtifact(exe);

    const run_step = b.step("run", "Run the echo CLI");
    const run_cmd = b.addRunArtifact(exe);
    run_step.dependOn(&run_cmd.step);
    run_cmd.step.dependOn(b.getInstallStep());
    run_cmd.addPassthruArgs();

    const test_step = b.step("test", "Run tests");

    const mod_tests = b.addTest(.{ .root_module = mod });
    test_step.dependOn(&b.addRunArtifact(mod_tests).step);

    const exe_tests = b.addTest(.{ .root_module = exe.root_module });
    test_step.dependOn(&b.addRunArtifact(exe_tests).step);

    // Fixture checks read files from fixtures/ in the repository root.
    const fixture_mod = b.createModule(.{
        .root_source_file = b.path("tests/fixtures_test.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{
            .{ .name = "echo", .module = mod },
        },
    });
    const fixture_tests = b.addTest(.{ .root_module = fixture_mod });
    const run_fixture_tests = b.addRunArtifact(fixture_tests);
    run_fixture_tests.setCwd(b.path("."));
    test_step.dependOn(&run_fixture_tests.step);

    const codec_mod = b.createModule(.{
        .root_source_file = b.path("tests/codec_test.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{
            .{ .name = "echo", .module = mod },
        },
    });
    const codec_tests = b.addTest(.{ .root_module = codec_mod });
    const run_codec_tests = b.addRunArtifact(codec_tests);
    run_codec_tests.setCwd(b.path("."));
    test_step.dependOn(&run_codec_tests.step);

    const v2_mod = b.createModule(.{
        .root_source_file = b.path("tests/v2_test.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{
            .{ .name = "echo", .module = mod },
        },
    });
    const v2_tests = b.addTest(.{ .root_module = v2_mod });
    const run_v2_tests = b.addRunArtifact(v2_tests);
    run_v2_tests.setCwd(b.path("."));
    test_step.dependOn(&run_v2_tests.step);

    const replay_mod = b.createModule(.{
        .root_source_file = b.path("tests/replay_test.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{
            .{ .name = "echo", .module = mod },
        },
    });
    const replay_tests = b.addTest(.{ .root_module = replay_mod });
    const run_replay_tests = b.addRunArtifact(replay_tests);
    run_replay_tests.setCwd(b.path("."));
    test_step.dependOn(&run_replay_tests.step);

    const cli_mod = b.createModule(.{
        .root_source_file = b.path("tests/cli_test.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{
            .{ .name = "echo", .module = mod },
        },
    });
    const cli_tests = b.addTest(.{ .root_module = cli_mod });
    const run_cli_tests = b.addRunArtifact(cli_tests);
    run_cli_tests.setCwd(b.path("."));
    run_cli_tests.step.dependOn(b.getInstallStep());
    test_step.dependOn(&run_cli_tests.step);
    // The corpus target is deliberately separate so CI can show its result.
    const fuzz_step = b.step("fuzz-traces", "Run the bounded trace reader corpus");
    const fuzz_tests = b.addTest(.{ .root_module = b.createModule(.{
        .root_source_file = b.path("tests/trace_fuzz.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{.{ .name = "echo", .module = mod }},
    }) });
    const run_fuzz = b.addRunArtifact(fuzz_tests);
    run_fuzz.setCwd(b.path("."));
    fuzz_step.dependOn(&run_fuzz.step);
}
