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

    const web = b.addExecutable(.{
        .name = "echo-browser-reader",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/browser_wasm.zig"),
            .target = b.resolveTargetQuery(.{ .cpu_arch = .wasm32, .os_tag = .freestanding }),
            .optimize = .ReleaseSafe,
        }),
    });
    web.entry = .disabled;
    web.rdynamic = true;
    web.export_memory = true;
    web.stack_size = 1024 * 1024;
    web.max_memory = 96 * 1024 * 1024;

    const pack = b.addExecutable(.{
        .name = "echo-pack-browser",
        .root_module = b.createModule(.{
            .root_source_file = b.path("tools/build_browser.zig"),
            .target = b.graph.host,
            .optimize = optimize,
        }),
    });
    const package = b.addRunArtifact(pack);
    package.addFileArg(b.path("browser/index.html"));
    package.addFileArg(b.path("browser/styles.css"));
    package.addFileArg(web.getEmittedBin());
    package.addFileArg(b.path("browser/worker.js"));
    package.addFileArg(b.path("browser/app.js"));
    const page = package.addOutputFileArg("echo-viewer.html");
    const install_page = b.addInstallFile(page, "share/echo-viewer.html");
    const browser_step = b.step("browser", "Build the standalone offline browser trace viewer");
    browser_step.dependOn(&install_page.step);

    // Replay speed benchmarks (EC-009): report-only. The CI test step
    // prints bench lines via tests/bench_test.zig; this step is the
    // ReleaseFast run for comparable numbers.
    // Extra workload options pass through, e.g.
    // `zig build bench -Doptimize=ReleaseFast -- --iterations 5`.
    const bench_step = b.step("bench", "Run record, replay, and compare benchmarks (report only)");
    const run_bench = b.addRunArtifact(exe);
    run_bench.addArg("bench");
    run_bench.addPassthruArgs();
    bench_step.dependOn(&run_bench.step);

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
    const bench_mod = b.createModule(.{
        .root_source_file = b.path("tests/bench_test.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{
            .{ .name = "echo", .module = mod },
        },
    });
    const bench_tests = b.addTest(.{ .root_module = bench_mod });
    const run_bench_tests = b.addRunArtifact(bench_tests);
    run_bench_tests.setCwd(b.path("."));
    test_step.dependOn(&run_bench_tests.step);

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
