const std = @import("std");
const builtin = @import("builtin");
const pkg = @import("build.zig.zon");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const target_os_windows = target.result.os.tag == .windows;
    const optimize = b.standardOptimizeOption(.{});
    const dep_opt = .{
        .target = target,
        .optimize = optimize,
    };
    const policy_pk_hex = b.option(
        []const u8,
        "policy-pk-hex",
        "Trusted Ed25519 public key for policy bundles",
    ) orelse "2d6f7455d97b4a3a10d7293909d1a4f2058cb9a370e43fa8154bb280db839083";
    // zcheck's package build still shells out to git; import the module directly.
    const zcheck_mod = depMod(b, "zcheck", "src/zcheck.zig", target, optimize);
    const ohsnap_mod = if (b.lazyDependency("ohsnap", dep_opt)) |d| d.module("ohsnap") else null;

    // Build options: version, VCS hash, changelog
    const options = b.addOptions();
    const test_options = b.addOptions();

    const opts_pair = .{ options, test_options };
    addSharedOpt(opts_pair, []const u8, "version", pkg.version);

    const is_release = switch (optimize) {
        .Debug => false,
        .ReleaseSafe, .ReleaseFast, .ReleaseSmall => true,
    };

    const hash_override = b.option(
        []const u8,
        "git-hash",
        "Build metadata: commit hash (required for release; overrides jj in Debug)",
    );
    if (is_release) {
        // Release builds: fail closed on missing metadata.
        // Hash comes from -Dgit-hash=...; changelog is embedded from CHANGELOG.md.
        const git_hash = hash_override orelse {
            std.debug.print("error: release build requires -Dgit-hash=<hash>\n", .{});
            std.process.exit(1);
        };
        addSharedOpt(opts_pair, []const u8, "git_hash", git_hash);
        // State tracker key: version for release (matches ## [ver] headings).
        addSharedOpt(opts_pair, []const u8, "build_id", pkg.version);
        addSharedOpt(opts_pair, []const u8, "changelog", @embedFile("CHANGELOG.md"));
    } else if (hash_override) |hash| {
        addSharedOpt(opts_pair, []const u8, "git_hash", hash);
        addSharedOpt(opts_pair, []const u8, "build_id", hash);
        addSharedOpt(opts_pair, []const u8, "changelog", @embedFile("CHANGELOG.md"));
    } else {
        // jj's current revision/log are mutable inputs outside Zig's tracked
        // configuration dependencies. Reconfigure on every development build;
        // compilation artifacts remain cached normally.
        b.graph.poisonCache();
        const vcs_hash_raw = b.run(
            &.{ "jj", "--no-pager", "log", "--no-graph", "-r", "@", "-T", "commit_id.short()" },
        );
        const vcs_hash = std.mem.trimEnd(u8, vcs_hash_raw, "\n\r ");
        addSharedOpt(opts_pair, []const u8, "git_hash", vcs_hash);
        // State tracker key: hash for dev (matches line-start in VCS log).
        addSharedOpt(opts_pair, []const u8, "build_id", vcs_hash);

        const vcs_log_raw = b.run(
            &.{
                "jj",
                "--no-pager",
                "log",
                "--no-graph",
                "-r",
                "ancestors(@, 50)",
                "-T",
                "commit_id.short() ++ \" \" ++ description.first_line() ++ \"\\n\"",
            },
        );
        const vcs_log = std.mem.trimEnd(u8, vcs_log_raw, "\n\r ");
        addSharedOpt(opts_pair, []const u8, "changelog", vcs_log);
    }
    addSharedOpt(opts_pair, []const u8, "policy_pk_hex", policy_pk_hex);

    const iog_mod = b.createModule(.{
        .root_source_file = b.path("src/iog.zig"),
        .target = target,
        .optimize = optimize,
    });
    const core_agent_mod = b.createModule(.{
        // Rooted at src/ (facade) so core files may reach src/test helpers and src/env.zig,
        // exactly as they do when compiled by the main executable.
        .root_source_file = b.path("src/core_agent_module.zig"),
        .target = target,
        .optimize = optimize,
    });

    // CM-1: the vendored quickjs-ng engine (decision D-5). One static library per
    // build, compiled by zig cc from the four translation units upstream's
    // `qjs_sources` lists for v0.18.0, and shared by every artifact that can
    // reach src/core/codemode. Compiled once, never once per root module.
    const qjs_lib = quickJsLib(b, target, optimize);

    // PI140-B6: the vendored stb_image / stb_image_write, one static library per
    // build. src/core/image_jpeg.zig reads and writes JPEG through it; everything
    // that reaches src/core/tools/pi_image.zig links it, as with the engine above.
    const stb_lib = stbLib(b, target, optimize);

    // PI140-B6-WEBP: the vendored libwebp v1.6.0 decoder, one static library per
    // build. src/core/image_webp.zig reads WebP through it; everything that
    // reaches src/core/tools/pi_image.zig links it, as with the two above.
    const webp_lib = webpLib(b, target, optimize);

    const exe = b.addExecutable(.{
        .name = "pz",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/main.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    exe.root_module.addOptions("build_options", options);
    // std.c users (update.zig getpid, agent.zig W/getpid, bash.zig W) need libc on every target.
    exe.root_module.link_libc = true;
    exe.root_module.addImport("iog", iog_mod);
    if (target_os_windows) exe.root_module.linkSystemLibrary("ws2_32", .{});
    exe.root_module.linkLibrary(qjs_lib);
    exe.root_module.linkLibrary(stb_lib);
    exe.root_module.linkLibrary(webp_lib);
    b.installArtifact(exe);

    // Only the explicit voice targets need Cargo, Python or speech assets.
    const pack = b.addSystemCommand(&.{if (builtin.os.tag == .windows) "python" else "python3"});
    pack.addFileArg(b.path("src/voice/pack.py"));
    pack.addArg("--out");
    pack.addDirectoryArg2(b.graph.path(.install_bin, "voice"), .{});
    pack.has_side_effects = true;
    pack.addArgs(&.{
        "--os",   @tagName(target.result.os.tag),
        "--arch", @tagName(target.result.cpu.arch),
    });
    const voice = b.step("voice", "Install pz with offline English dictation and system playback");
    voice.dependOn(b.getInstallStep());
    voice.dependOn(&pack.step);

    const runtime_pack = b.addSystemCommand(&.{if (builtin.os.tag == .windows) "python" else "python3"});
    runtime_pack.addFileArg(b.path("src/voice/runtime_pack.py"));
    runtime_pack.addArg("--out");
    runtime_pack.addDirectoryArg2(b.graph.path(.install_bin, "voice-runtime"), .{});
    runtime_pack.has_side_effects = true;
    runtime_pack.addArgs(&.{
        "--os",   @tagName(target.result.os.tag),
        "--arch", @tagName(target.result.cpu.arch),
    });
    const full_voice = b.step("voice-full", "Install pz with English dictation and the Chotu speech runtime");
    full_voice.dependOn(voice);
    full_voice.dependOn(&runtime_pack.step);

    test_options.addOptionPath("pz_bin_path", exe.getEmittedBin());

    const build_step = b.step("build", "Build the executable");
    build_step.dependOn(&exe.step);
    b.default_step.dependOn(build_step);

    const run_cmd = b.addRunArtifact(exe);
    run_cmd.stdio = .inherit;
    const run_step = b.step("run", "Run pz");
    run_step.dependOn(&run_cmd.step);

    const agent_exit_harness = b.addExecutable(.{
        .name = "agent-exit-harness",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/test/agent_exit_harness.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    agent_exit_harness.root_module.link_libc = true;
    agent_exit_harness.root_module.addImport("iog", iog_mod);
    if (target_os_windows) agent_exit_harness.root_module.linkSystemLibrary("ws2_32", .{});
    agent_exit_harness.root_module.addImport("core_agent", core_agent_mod);
    agent_exit_harness.root_module.linkLibrary(qjs_lib);
    agent_exit_harness.root_module.linkLibrary(stb_lib);
    agent_exit_harness.root_module.linkLibrary(webp_lib);
    const agent_child_harness = b.addExecutable(.{
        .name = "agent-child-harness",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/test/agent_child_harness.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    agent_child_harness.root_module.link_libc = true;
    agent_child_harness.root_module.addImport("iog", iog_mod);
    if (target_os_windows) agent_child_harness.root_module.linkSystemLibrary("ws2_32", .{});
    agent_child_harness.root_module.addImport("core_agent", core_agent_mod);
    agent_child_harness.root_module.linkLibrary(qjs_lib);
    agent_child_harness.root_module.linkLibrary(stb_lib);
    agent_child_harness.root_module.linkLibrary(webp_lib);
    test_options.addOptionPath("agent_child_harness_path", agent_child_harness.getEmittedBin());
    // Tiny MCP stdio server used by core/mcp/client.zig tests (newline JSON-RPC).
    const mcp_mock_server = b.addExecutable(.{
        .name = "mcp-mock-server",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/test/mcp_mock_server.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    // Child that traps CTRL_BREAK_EVENT: the bash cancel test checks grace-then-kill against it.
    const ctrl_break_child = b.addExecutable(.{
        .name = "ctrl-break-child",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/test/ctrl_break_child.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    // The P23-TREE fixture tree on Windows (leader, child, grandchild), started in milliseconds.
    const proc_tree_child = b.addExecutable(.{
        .name = "proc-tree-child",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/test/proc_tree_child.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    // Child that stands in for Git Bash and prints its environment: the Pi bash environment tests (CB3) run it for real.
    const env_dump_child = b.addExecutable(.{
        .name = "env-dump-child",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/test/env_dump_child.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    mcp_mock_server.root_module.link_libc = true;
    mcp_mock_server.root_module.addImport("iog", iog_mod);
    if (target_os_windows) mcp_mock_server.root_module.linkSystemLibrary("ws2_32", .{});
    test_options.addOptionPath("mcp_mock_server_path", mcp_mock_server.getEmittedBin());

    // The stub command a test installs where pz expects a program: the
    // `mstore` binary of the owner's profile and the `python` interpreter of
    // the shared memory service (rows P05 and P13). On Windows the stub is
    // this executable, copied into the test's own directory under the name
    // of the command it stands for; on POSIX the test writes a shell script
    // with the same behaviour. The stub records the argv it was given and
    // prints a canned reply, so the tests that were Windows skips run.
    const stub_cli = b.addExecutable(.{
        .name = "stub-cli",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/test/stub_cli.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    stub_cli.root_module.link_libc = true;
    stub_cli.root_module.addImport("iog", iog_mod);
    if (target_os_windows) stub_cli.root_module.linkSystemLibrary("ws2_32", .{});
    test_options.addOptionPath("stub_cli_path", stub_cli.getEmittedBin());

    // IR8-HOST: the eyes and hands on a legacy conhost console (plan §7 item
    // 8). A classic console has no VT stream to read, so the PTY test attaches
    // to it with FreeConsole/AttachConsole and reads the screen buffer; that
    // cannot happen in the test runner itself, whose own stdio belongs to the
    // build. The helper is spawned per action and exits at once. Windows only
    // (it is nothing but kernel32 calls), so the option is absent elsewhere.
    const conhost_helper: ?*std.Build.Step.Compile = if (target_os_windows) b.addExecutable(.{
        .name = "conhost-helper",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/test/conhost_helper.zig"),
            .target = target,
            .optimize = optimize,
        }),
    }) else null;
    if (conhost_helper) |helper| {
        helper.root_module.link_libc = true;
        test_options.addOptionPath("conhost_helper_path", helper.getEmittedBin());
    }

    // `-Dtest-filter=<text>` keeps only the unit tests whose name contains the
    // text; repeat it to keep the tests that match any of the texts. Zig
    // 0.17's `zig build` has no --test-filter flag of its own.
    const test_filters: []const []const u8 = b.option([]const []const u8, "test-filter", "Run only the unit tests whose name contains this text (repeatable)") orelse &.{};
    // A copy of Zig 0.17.0's own test runner that adds one thing: in terminal
    // mode (the binary run by hand, or started again by a test as its own
    // child) PZ_TEST_ONLY keeps only the tests whose name contains it. Server
    // mode, which `zig build test` uses, is unchanged; no test here sets
    // use_llvm = false, so the build runner picks server mode for the default
    // runner too.
    const test_runner: std.Build.Step.Compile.TestRunner = .{ .path = b.path("tools/test_runner.zig"), .mode = .server };
    test_options.addOptionPath("ctrl_break_child_path", ctrl_break_child.getEmittedBin());
    test_options.addOptionPath("env_dump_child_path", env_dump_child.getEmittedBin());
    test_options.addOptionPath("proc_tree_child_path", proc_tree_child.getEmittedBin());

    // The unit suite and the terminal tests have thousands of tests and mostly wait, so on Linux several processes share
    // them (the header of the runner). It prints to the terminal itself instead of speaking the build runner's protocol.
    const parallel = target.result.os.tag == .linux;
    const long_test_runner: std.Build.Step.Compile.TestRunner = if (parallel)
        .{ .path = b.path("tools/parallel_test_runner.zig"), .mode = .simple }
    else
        test_runner;
    const exe_tests = b.addTest(.{
        .root_module = exe.root_module,
        .filters = test_filters,
        .test_runner = test_runner,
    });
    exe_tests.root_module.link_libc = true;
    exe_tests.root_module.addImport("iog", iog_mod);
    if (target_os_windows) exe_tests.root_module.linkSystemLibrary("ws2_32", .{});
    configTestMod(exe_tests.root_module, ohsnap_mod, zcheck_mod, null);
    const run_exe_tests = b.addRunArtifact(exe_tests);
    run_exe_tests.setEnvironmentVariable("PZ_DISABLE_BROWSER_OPEN", "1");

    const suite_tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/tests.zig"),
            .target = target,
            .optimize = optimize,
        }),
        .filters = test_filters,
        .test_runner = long_test_runner,
    });
    suite_tests.root_module.link_libc = true;
    suite_tests.root_module.addImport("iog", iog_mod);
    if (target_os_windows) suite_tests.root_module.linkSystemLibrary("ws2_32", .{});
    // CM-1: the codemode tests evaluate JavaScript for real.
    suite_tests.root_module.linkLibrary(qjs_lib);
    suite_tests.root_module.linkLibrary(stb_lib);
    suite_tests.root_module.linkLibrary(webp_lib);
    configTestMod(suite_tests.root_module, ohsnap_mod, zcheck_mod, test_options);
    // 0.17 removed @cImport: translate the PTY harness's C headers once and
    // hand the generated module to the suite as "pty_c" (imported by
    // src/test/pty_harness.zig). POSIX-only: tests.zig gates pty_harness to
    // non-windows, and the windows target lacks these headers.
    if (!target_os_windows) {
        const pty_c_src = b.addWriteFiles();
        const pty_c_header = pty_c_src.add("pty_harness_c.h",
            \\#include <errno.h>
            \\#include <fcntl.h>
            \\#include <signal.h>
            \\#include <stdlib.h>
            \\#include <sys/ioctl.h>
            \\#include <sys/wait.h>
            \\#include <unistd.h>
            \\#if defined(__linux__)
            \\#include <pty.h>
            \\#else
            \\#include <util.h>
            \\#endif
            \\
        );
        const pty_c = b.addTranslateC(.{
            .root_source_file = pty_c_header,
            .target = target,
            .optimize = optimize,
        });
        suite_tests.root_module.addImport("pty_c", pty_c.createModule());
    }
    const run_suite_tests = b.addRunArtifact(suite_tests);
    run_suite_tests.setEnvironmentVariable("PZ_DISABLE_BROWSER_OPEN", "1");
    if (parallel) run_suite_tests.stdio = .inherit;
    // The P05/P13 tests install the stub command in their own directory, so
    // the stub has to exist before the suite runs.
    run_suite_tests.step.dependOn(&stub_cli.step);

    // CM-1's ABI test (plan §3.3) compiles the real quickjs.h with translate-c
    // and checks the hand-written declarations in src/core/codemode/qjs.zig
    // against it. Suite tests only: nothing under src/ imports a translated
    // header (0.17 removed @cImport; plan finding F2).
    const qjs_c = b.addTranslateC(.{
        .root_source_file = b.path("vendor/quickjs-ng/quickjs.h"),
        .target = target,
        .optimize = optimize,
    });
    suite_tests.root_module.addImport("qjs_c", qjs_c.createModule());

    // Real-binary PTY integration tests, in their own process: they fork+exec
    // the actual `pz` binary and drive it through a terminal, and collecting
    // them into the unit suite's process made them order dependent (the same
    // test passed alone and lost its first frame when any other test had run
    // before it — HANDOFF-20261101.md, A1).
    //
    // The root (src/tests_pty.zig) names the platform file itself, so the
    // walkthroughs in src/test/pty_posix.zig are in this binary. A file of the
    // module that one of its tests imports by path brings its tests in too
    // (the header of src/tests_pty.zig).
    const pty_tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/tests_pty.zig"),
            .target = target,
            .optimize = optimize,
        }),
        .filters = test_filters,
        .test_runner = long_test_runner,
    });
    pty_tests.root_module.link_libc = true;
    pty_tests.root_module.addImport("iog", iog_mod);
    if (target_os_windows) pty_tests.root_module.linkSystemLibrary("ws2_32", .{});
    pty_tests.root_module.linkLibrary(qjs_lib);
    pty_tests.root_module.linkLibrary(stb_lib);
    pty_tests.root_module.linkLibrary(webp_lib);
    configTestMod(pty_tests.root_module, ohsnap_mod, zcheck_mod, test_options);
    if (!target_os_windows) {
        const pty_c_src = b.addWriteFiles();
        const pty_c_header = pty_c_src.add("pty_harness_c.h",
            \\#include <errno.h>
            \\#include <fcntl.h>
            \\#include <signal.h>
            \\#include <stdlib.h>
            \\#include <sys/ioctl.h>
            \\#include <sys/wait.h>
            \\#include <unistd.h>
            \\#if defined(__linux__)
            \\#include <pty.h>
            \\#else
            \\#include <util.h>
            \\#endif
            \\
        );
        const pty_c = b.addTranslateC(.{
            .root_source_file = pty_c_header,
            .target = target,
            .optimize = optimize,
        });
        pty_tests.root_module.addImport("pty_c", pty_c.createModule());
    }
    const run_pty_tests = b.addRunArtifact(pty_tests);
    run_pty_tests.setEnvironmentVariable("PZ_DISABLE_BROWSER_OPEN", "1");
    if (parallel) run_pty_tests.stdio = .inherit;
    // IR8-HOST: the legacy-conhost rows spawn this helper, so it has to exist
    // before the PTY tests run.
    if (conhost_helper) |helper| run_pty_tests.step.dependOn(&helper.step);

    const test_step = b.step("test", "Run unit tests");
    test_step.dependOn(&run_exe_tests.step);
    test_step.dependOn(&run_suite_tests.step);
    test_step.dependOn(&run_pty_tests.step);
    // The real-binary PTY tests alone (the unit suites are the heavy part of `test`).
    b.step("test-pty", "Run the PTY tests only").dependOn(&run_pty_tests.step);

    // The codemode facade as a module root: `src/test/qjs_smoke.zig` lives under
    // src/test/, whose module path cannot reach src/core/ by relative import.
    const codemode_mod = b.createModule(.{
        .root_source_file = b.path("src/core/codemode/mod.zig"),
        .target = target,
        .optimize = optimize,
    });

    // CM-1: `qjs-smoke` evaluates "1+1" and prints 2. It is installed so the two
    // Windows cross-builds prove the engine links into a PE as well; the run is
    // part of `zig build test` on the host and the first item of the Windows
    // checklist (plan section 6), because a cross-built PE cannot run here.
    const qjs_smoke = b.addExecutable(.{
        .name = "qjs-smoke",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/test/qjs_smoke.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    qjs_smoke.root_module.link_libc = true;
    qjs_smoke.root_module.addImport("iog", iog_mod);
    // Hand the harness the codemode facade as a named module, the way the agent
    // harnesses take "core_agent".
    qjs_smoke.root_module.addImport("codemode", codemode_mod);
    if (target_os_windows) qjs_smoke.root_module.linkSystemLibrary("ws2_32", .{});
    qjs_smoke.root_module.linkLibrary(qjs_lib);
    b.installArtifact(qjs_smoke);
    const run_qjs_smoke = b.addRunArtifact(qjs_smoke);
    run_qjs_smoke.expectStdOutEqual("2\n");
    const qjs_smoke_step = b.step("qjs-smoke", "Build the QuickJS smoke exe and check it prints 2");
    qjs_smoke_step.dependOn(&run_qjs_smoke.step);
    // Only run what can execute on this host (the Windows targets only compile here).
    if (target.result.cpu.arch == builtin.cpu.arch and target.result.os.tag == builtin.os.tag) {
        test_step.dependOn(&run_qjs_smoke.step);
    }

    const run_agent_exit_version = b.addRunArtifact(agent_exit_harness);
    run_agent_exit_version.addArg("version");
    run_agent_exit_version.expectExitCode(78);
    test_step.dependOn(&run_agent_exit_version.step);
    const run_agent_exit_other = b.addRunArtifact(agent_exit_harness);
    run_agent_exit_other.addArg("other");
    run_agent_exit_other.expectExitCode(0);
    test_step.dependOn(&run_agent_exit_other.step);
    const run_agent_child_hello = b.addRunArtifact(agent_child_harness);
    run_agent_child_hello.addArgs(&.{
        "hello",
        "agent-child",
        "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef",
        "1", // RPC fd: use stdout for standalone hello test
    });
    run_agent_child_hello.expectExitCode(0);
    test_step.dependOn(&run_agent_child_hello.step);

    // Phase-2 event-loop standalone harness (PORTING-WINDOWS.md gate):
    // timer-fires / wake-wakes / socket-readable / child-exit-reaped
    // (+ windows-only pipe-bridge). `test-eventloop` runs it on the host
    // target; `eventloop-harness` compiles it without running (cross targets).
    const event_loop_mod = b.createModule(.{
        .root_source_file = b.path("src/core/event_loop.zig"),
        .target = target,
        .optimize = optimize,
    });
    event_loop_mod.addImport("iog", iog_mod);
    const eventloop_harness = b.addExecutable(.{
        .name = "eventloop-harness",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/test/event_loop_harness.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    eventloop_harness.root_module.link_libc = true;
    eventloop_harness.root_module.addImport("iog", iog_mod);
    if (target_os_windows) eventloop_harness.root_module.linkSystemLibrary("ws2_32", .{});
    eventloop_harness.root_module.addImport("event_loop", event_loop_mod);
    const run_eventloop_harness = b.addRunArtifact(eventloop_harness);
    run_eventloop_harness.addArg("all");
    const eventloop_test_step = b.step("test-eventloop", "Run the event-loop standalone harness");
    eventloop_test_step.dependOn(&run_eventloop_harness.step);
    const eventloop_compile_step = b.step("eventloop-harness", "Compile the event-loop harness without running it");
    eventloop_compile_step.dependOn(&eventloop_harness.step);

    // Standalone MCP client tests (`test-mcp`): the stdio client alone, so its
    // tests run without the rest of the suite. Uses the same test options as the
    // suite, so the mock server path resolves.
    const mcp_client_tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/core/mcp/client.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    mcp_client_tests.root_module.link_libc = true;
    mcp_client_tests.root_module.addImport("iog", iog_mod);
    if (target_os_windows) mcp_client_tests.root_module.linkSystemLibrary("ws2_32", .{});
    mcp_client_tests.root_module.addOptions("build_options", test_options);
    const run_mcp_client_tests = b.addRunArtifact(mcp_client_tests);
    const mcp_test_step = b.step("test-mcp", "Run the MCP client tests only");
    mcp_test_step.dependOn(&run_mcp_client_tests.step);

    const perf_tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/perf_tests.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    perf_tests.root_module.link_libc = true;
    perf_tests.root_module.addImport("iog", iog_mod);
    if (target_os_windows) perf_tests.root_module.linkSystemLibrary("ws2_32", .{});
    configTestMod(perf_tests.root_module, ohsnap_mod, zcheck_mod, test_options);
    const run_perf_tests = b.addRunArtifact(perf_tests);
    run_perf_tests.setEnvironmentVariable("PZ_DISABLE_BROWSER_OPEN", "1");
    const perf_step = b.step("perf", "Run performance budget tests");
    perf_step.dependOn(&run_perf_tests.step);

    const tui_bench = b.addExecutable(.{
        .name = "pz-tui-bench",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/bench_tui.zig"),
            .target = target,
            .optimize = .ReleaseSafe,
        }),
    });
    tui_bench.root_module.link_libc = true;
    tui_bench.root_module.addImport("iog", iog_mod);
    tui_bench.root_module.addOptions("build_options", options);
    if (target_os_windows) tui_bench.root_module.linkSystemLibrary("ws2_32", .{});
    const run_tui_bench = b.addRunArtifact(tui_bench);
    b.step("bench-tui", "Measure regular TUI streaming frames").dependOn(&run_tui_bench.step);
    perf_step.dependOn(&run_tui_bench.step);

    // Dev tool (batch 4): the startup crest's intro as ANSI truecolor text,
    // `zig build crest-frames [-Dcrest-frames-dir=<dir>]`. It draws with the
    // TUI's own `crest.zig` and is not part of the pz binary.
    const crest_frames = b.addExecutable(.{
        .name = "pz-crest-frames",
        .root_module = b.createModule(.{
            .root_source_file = b.path("tools/crest_frames.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    crest_frames.root_module.addImport("crest", b.createModule(.{
        .root_source_file = b.path("src/modes/tui/crest.zig"),
        .target = target,
        .optimize = optimize,
    }));
    const run_crest_frames = b.addRunArtifact(crest_frames);
    run_crest_frames.addArg(b.option([]const u8, "crest-frames-dir", "Where crest-frames writes its .ans files") orelse "zig-out/crest-frames");
    b.step("crest-frames", "Write the startup crest's intro frames as ANSI text").dependOn(&run_crest_frames.step);

    const check_step = b.step("check", "Compile executable and tests");
    check_step.dependOn(&exe.step);
    check_step.dependOn(&agent_exit_harness.step);
    check_step.dependOn(&exe_tests.step);
    check_step.dependOn(&suite_tests.step);
    check_step.dependOn(&perf_tests.step);
    // B5: the frame dump compiles with the rest, so a change to `crest.zig`
    // cannot leave it broken.
    check_step.dependOn(&crest_frames.step);
}

/// CM-1 (plan §3.1/§3.2): the vendored quickjs-ng engine as one static library.
///
/// The translation units are the ones upstream's CMakeLists.txt `qjs_sources`
/// lists for v0.18.0 — dtoa.c, libregexp.c, libunicode.c, quickjs.c — and the
/// defines are the ones vendor/quickjs-ng/PROVENANCE.md records for a plain
/// library build. `CONFIG_ATOMICS` and the module loaders are deliberately not
/// defined: quickjs.c turns atomics on for itself when the compiler supports
/// C11 atomics, and pz's sandbox has no module loader (plan hard rule 3).
fn quickJsLib(
    b: *std.Build,
    target: std.Build.ResolvedTarget,
    optimize: std.builtin.OptimizeMode,
) *std.Build.Step.Compile {
    const qjs_mod = b.createModule(.{
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    qjs_mod.addIncludePath(b.path("vendor/quickjs-ng"));

    // C11, no host-specific flag and no -march: the same sources have to build
    // for x86_64 and for aarch64 Windows.
    //
    // `-O2` is always there, whatever `-Doptimize` the Zig code is built with.
    // It is not an optimization preference: a JavaScript interpreter's own C
    // frame *is* the script's stack budget. Measured 2026-11-03 on x86_64-linux:
    // unoptimized, quickjs.c needs ~180 KiB of C stack before the script starts
    // and ~54 KiB per JS call, so Pi's 256 KiB stack limit (`inline.js:5`) fits
    // one frame and even `Promise.resolve().then(f)` throws `RangeError`; at
    // `-O2` the same limit fits ~220 frames, which is the budget Pi's optimized
    // wasm build sees. NDEBUG is not defined, so quickjs's own `assert`s still
    // run: `JS_FreeRuntime`'s "no live GC object" assertion is what CM-2's leak
    // test relies on.
    const common_flags = [_][]const u8{
        "-std=gnu11",
        "-O2",
        "-fno-strict-aliasing",
        "-Wno-unused-parameter",
        "-DQUICKJS_NG_BUILD=1",
    };
    const posix_flags = common_flags ++ [_][]const u8{"-D_GNU_SOURCE=1"};
    const windows_flags = common_flags ++ [_][]const u8{
        "-DWIN32_LEAN_AND_MEAN=1",
        "-D_WIN32_WINNT=0x0601",
    };
    const qjs_flags: []const []const u8 = if (target.result.os.tag == .windows)
        &windows_flags
    else
        &posix_flags;

    for ([_][]const u8{ "dtoa.c", "libregexp.c", "libunicode.c", "quickjs.c" }) |name| {
        qjs_mod.addCSourceFile(.{
            .file = b.path(b.fmt("vendor/quickjs-ng/{s}", .{name})),
            .flags = qjs_flags,
        });
    }

    return b.addLibrary(.{
        .name = "quickjs-ng",
        .root_module = qjs_mod,
        .linkage = .static,
    });
}

/// PI140-B6: the vendored stb_image.h / stb_image_write.h as one static library.
///
/// `vendor/stb/pz_stb.c` is the single translation unit (it defines both
/// implementations and the four `pz_stb_*` functions the Zig side calls);
/// vendor/stb/PROVENANCE.md records the upstream commit and the defines. C11, no
/// host-specific flag and no -march, so the same source builds for x86_64 Linux
/// and for x86_64 and aarch64 Windows. `-O2` always: the JPEG decoder is the
/// cost of reading a picture, and an unoptimized one takes seconds on a photo.
fn stbLib(
    b: *std.Build,
    target: std.Build.ResolvedTarget,
    optimize: std.builtin.OptimizeMode,
) *std.Build.Step.Compile {
    // `sanitize_c = .off`: this is third-party code that is not written to be
    // UBSan-clean, and a sanitizer that traps would turn an overflow or shift its
    // authors consider harmless into a crash of the whole agent.
    const stb_mod = b.createModule(.{
        .target = target,
        .optimize = optimize,
        .link_libc = true,
        .sanitize_c = .off,
    });
    stb_mod.addIncludePath(b.path("vendor/stb"));
    stb_mod.addCSourceFile(.{
        .file = b.path("vendor/stb/pz_stb.c"),
        .flags = &.{ "-std=gnu11", "-O2", "-fno-strict-aliasing" },
    });
    return b.addLibrary(.{
        .name = "stb-image",
        .root_module = stb_mod,
        .linkage = .static,
    });
}

/// PI140-B6-WEBP: the vendored libwebp v1.6.0 decoder as one static library.
///
/// `vendor/libwebp/PROVENANCE.md` records the upstream commit; the translation
/// units are libwebp's own decoder lists (its `Makefile.am` files are not
/// vendored, so they are named here):
///
///  * `src/dec/*.c` — `WEBP_DEC_OBJS`, the VP8 and VP8L readers and the WebP
///    container;
///  * `src/demux/*.c` — `WEBP_DEMUX_OBJS`, so an animated file can be walked;
///  * every `src/dsp/*.c` that is left in the vendored tree — the
///    `WEBP_DSP_DEC_OBJS` list, SIMD files included (they guard themselves with
///    `WEBP_USE_SSE2`, `WEBP_USE_NEON`, `WEBP_USE_MIPS_DSP_R2`, `WEBP_USE_MSA`
///    and compile to nothing on a target that has none);
///  * the `src/utils` files the decoder needs — `WEBP_UTILS_DEC_OBJS` without the
///    encoder-only writers (`bit_writer_utils.c`, `huffman_encode_utils.c`,
///    `quant_levels_utils.c`), which are the ones the vendored tree leaves in
///    place.
///
/// No threads: `WEBP_USE_THREAD` is not defined, as in libwebp's
/// `--disable-threading` build, so a picture is decoded on the calling thread.
/// libwebp's own CPU detection is left alone: `src/dsp/cpu.c` still probes the
/// CPU and the `Init*` functions of each `src/dsp` file pick their SIMD kernel.
/// C11, no `-march`, so the same sources build for x86_64 Linux and for x86_64
/// and aarch64 Windows; `-O2` always, because the decoder is the cost of reading
/// a picture.
fn webpLib(
    b: *std.Build,
    target: std.Build.ResolvedTarget,
    optimize: std.builtin.OptimizeMode,
) *std.Build.Step.Compile {
    // `sanitize_c = .off`: libwebp is third-party code with a `-fno-sanitize`
    // discipline of its own (it relies on signed shifts and aliasing tricks the
    // SIMD paths are written around). A sanitizer that traps would turn one of
    // those into a crash of the whole agent, so it is off here and the flag is
    // named again in the source flags for the same reason stb names it.
    const webp_mod = b.createModule(.{
        .target = target,
        .optimize = optimize,
        .link_libc = true,
        .sanitize_c = .off,
    });
    // libwebp's sources include their headers as `src/dec/...`, from the root of
    // the libwebp tree.
    webp_mod.addIncludePath(b.path("vendor/libwebp"));

    const sources = [_][]const u8{
        // src/dec: the decoder proper.
        "src/dec/alpha_dec.c",
        "src/dec/buffer_dec.c",
        "src/dec/frame_dec.c",
        "src/dec/idec_dec.c",
        "src/dec/io_dec.c",
        "src/dec/quant_dec.c",
        "src/dec/tree_dec.c",
        "src/dec/vp8_dec.c",
        "src/dec/vp8l_dec.c",
        "src/dec/webp_dec.c",
        // src/demux: the container walk, for the first frame of an animation.
        "src/demux/anim_decode.c",
        "src/demux/demux.c",
        // src/dsp: the decoder's kernels, SIMD files included.
        "src/dsp/alpha_processing.c",
        "src/dsp/alpha_processing_mips_dsp_r2.c",
        "src/dsp/alpha_processing_neon.c",
        "src/dsp/alpha_processing_sse2.c",
        "src/dsp/alpha_processing_sse41.c",
        "src/dsp/cpu.c",
        "src/dsp/dec.c",
        "src/dsp/dec_clip_tables.c",
        "src/dsp/dec_mips32.c",
        "src/dsp/dec_mips_dsp_r2.c",
        "src/dsp/dec_msa.c",
        "src/dsp/dec_neon.c",
        "src/dsp/dec_sse2.c",
        "src/dsp/dec_sse41.c",
        "src/dsp/filters.c",
        "src/dsp/filters_mips_dsp_r2.c",
        "src/dsp/filters_msa.c",
        "src/dsp/filters_neon.c",
        "src/dsp/filters_sse2.c",
        "src/dsp/lossless.c",
        "src/dsp/lossless_avx2.c",
        "src/dsp/lossless_mips_dsp_r2.c",
        "src/dsp/lossless_msa.c",
        "src/dsp/lossless_neon.c",
        "src/dsp/lossless_sse2.c",
        "src/dsp/lossless_sse41.c",
        "src/dsp/rescaler.c",
        "src/dsp/rescaler_mips32.c",
        "src/dsp/rescaler_mips_dsp_r2.c",
        "src/dsp/rescaler_msa.c",
        "src/dsp/rescaler_neon.c",
        "src/dsp/rescaler_sse2.c",
        "src/dsp/upsampling.c",
        "src/dsp/upsampling_mips_dsp_r2.c",
        "src/dsp/upsampling_msa.c",
        "src/dsp/upsampling_neon.c",
        "src/dsp/upsampling_sse2.c",
        "src/dsp/upsampling_sse41.c",
        "src/dsp/yuv.c",
        "src/dsp/yuv_mips32.c",
        "src/dsp/yuv_mips_dsp_r2.c",
        "src/dsp/yuv_neon.c",
        "src/dsp/yuv_sse2.c",
        "src/dsp/yuv_sse41.c",
        // src/utils: the bit reader, the huffman tables, the colour cache, the
        // filters, the palette, the alpha-level undo, the rescaler and utils.
        "src/utils/bit_reader_utils.c",
        "src/utils/color_cache_utils.c",
        "src/utils/filters_utils.c",
        "src/utils/huffman_utils.c",
        "src/utils/palette.c",
        "src/utils/quant_levels_dec_utils.c",
        "src/utils/random_utils.c",
        "src/utils/rescaler_utils.c",
        "src/utils/thread_utils.c",
        "src/utils/utils.c",
    };

    const flags = [_][]const u8{
        "-std=gnu11",
        "-O2",
        "-fno-strict-aliasing",
        "-fno-sanitize=undefined",
        "-Wno-unused-parameter",
    };
    for (sources) |name| {
        webp_mod.addCSourceFile(.{
            .file = b.path(b.fmt("vendor/libwebp/{s}", .{name})),
            .flags = &flags,
        });
    }

    return b.addLibrary(.{
        .name = "webp",
        .root_module = webp_mod,
        .linkage = .static,
    });
}

fn addSharedOpt(
    opts: struct { *std.Build.Step.Options, *std.Build.Step.Options },
    comptime T: type,
    key: []const u8,
    value: T,
) void {
    opts[0].addOption(T, key, value);
    opts[1].addOption(T, key, value);
}

fn configTestMod(
    mod: *std.Build.Module,
    ohsnap_mod: ?*std.Build.Module,
    zcheck_mod: *std.Build.Module,
    build_options: ?*std.Build.Step.Options,
) void {
    if (ohsnap_mod) |m| mod.addImport("ohsnap", m);
    mod.addImport("zcheck", zcheck_mod);
    if (build_options) |opts| mod.addOptions("build_options", opts);
}

fn depMod(
    b: *std.Build,
    name: []const u8,
    sub_path: []const u8,
    target: std.Build.ResolvedTarget,
    optimize: std.builtin.OptimizeMode,
) *std.Build.Module {
    return b.createModule(.{
        .root_source_file = .{ .cwd_relative = b.fmt("{s}/{s}", .{ depRoot(b, name), sub_path }) },
        .target = target,
        .optimize = optimize,
    });
}

fn depRoot(b: *std.Build, name: []const u8) []const u8 {
    const pkgs = @import("root").dependencies.packages;

    for (b.available_deps) |dep| {
        const dep_name, const dep_hash = dep;
        if (!std.mem.eql(u8, dep_name, name)) continue;

        inline for (@typeInfo(pkgs).@"struct".decl_names) |decl_name| {
            if (std.mem.eql(u8, dep_hash, decl_name)) {
                return @field(pkgs, decl_name).build_root;
            }
        }
        unreachable;
    }

    std.debug.panic("missing dependency '{s}'", .{name});
}
