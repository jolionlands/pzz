//! Tests for the CLI flag surface: the tool mask, the flags pi has and pz
//! did not, and the help text.
const std = @import("std");
const iog = @import("iog");
const args = @import("../app/args.zig");
const cli = @import("../app/cli.zig");
const core = @import("../core.zig");
const builtin = @import("../core/tools/builtin.zig");
const noop = @import("../core/testutil/noop_sink.zig");
const tui_theme = @import("../modes/tui/theme.zig");
const theme_fixture = @import("theme_fixture.zig");
const build_options = @import("build_options");

/// Parse a command line the way the CLI does, with a temporary config
/// directory so the user's own config cannot change the result.
fn parseArgv(argv: []const []const u8) !cli.Command {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    return cli.parse(std.testing.allocator, tmp.dir, argv, .{});
}

// --- GAP A: the tool mask is applied, not only computed ---

/// The absolute path of a file in a temporary directory.
fn tmpPath(alloc: std.mem.Allocator, tmp: *std.testing.TmpDir, name: []const u8) ![]u8 {
    const base = try iog.realpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(base);
    return try std.fmt.allocPrint(alloc, "{s}{c}{s}", .{ base, std.fs.path.sep, name });
}

test "exclude-tools keeps the tool out of the runtime mask" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var cmd = try cli.parse(std.testing.allocator, tmp.dir, &.{"--exclude-tools", "bash"}, .{});
    defer cmd.deinit(std.testing.allocator);

    switch (cmd) {
        .run => |run| {
            try std.testing.expectEqual(
                builtin.mask_all & ~builtin.mask_bash,
                run.tool_mask,
            );
            try std.testing.expectEqual(@as(u16, 0), run.tool_mask & builtin.mask_bash);
        },
        else => return error.TestUnexpectedResult,
    }
}

test "exclude-tools takes the tool out of the registry and blocks the call" {
    const alloc = std.testing.allocator;

    // The mask the CLI hands to the runtime.
    const parsed = try args.parse(&.{ "--exclude-tools", "bash" });
    const mask = parsed.effectiveToolMask();

    var rt = builtin.Runtime.init(.{ .alloc = alloc, .tool_mask = mask });
    defer rt.deinit();
    const reg = rt.registry();

    // The tool is not offered to the model any more.
    try std.testing.expect(reg.byName("bash") == null);
    try std.testing.expect(reg.byName("read") != null);

    // And it cannot be called.
    const sink = noop.sink();
    const call = core.tools.Call{
        .id = "c1",
        .kind = .bash,
        .args = .{ .bash = .{ .cmd = "echo hi" } },
        .src = .model,
        .at_ms = 0,
    };
    try std.testing.expectError(error.NotFound, reg.run("bash", call, sink));
}

test "no-builtin-tools empties the runtime mask" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var cmd = try cli.parse(std.testing.allocator, tmp.dir, &.{"--no-builtin-tools"}, .{});
    defer cmd.deinit(std.testing.allocator);

    switch (cmd) {
        .run => |run| {
            try std.testing.expectEqual(@as(u16, 0), run.tool_mask);
            try std.testing.expect(run.no_builtin_tools);
        },
        else => return error.TestUnexpectedResult,
    }
}

test "no-builtin-tools keeps the tool out of the registry" {
    const alloc = std.testing.allocator;
    const parsed = try args.parse(&.{"--no-builtin-tools"});
    var rt = builtin.Runtime.init(.{ .alloc = alloc, .tool_mask = parsed.effectiveToolMask() });
    defer rt.deinit();
    const reg = rt.registry();
    try std.testing.expect(reg.byName("read") == null);
    try std.testing.expect(reg.byName("bash") == null);
}

test "no-tools empties the runtime mask" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var cmd = try cli.parse(std.testing.allocator, tmp.dir, &.{"--no-tools"}, .{});
    defer cmd.deinit(std.testing.allocator);

    switch (cmd) {
        .run => |run| {
            try std.testing.expectEqual(@as(u16, 0), run.tool_mask);
            try std.testing.expect(run.no_tools);
        },
        else => return error.TestUnexpectedResult,
    }
}

test "tools is honoured at runtime" {
    const alloc = std.testing.allocator;
    const parsed = try args.parse(&.{ "--tools", "read" });
    var rt = builtin.Runtime.init(.{ .alloc = alloc, .tool_mask = parsed.effectiveToolMask() });
    defer rt.deinit();
    const reg = rt.registry();
    try std.testing.expect(reg.byName("read") != null);
    try std.testing.expect(reg.byName("bash") == null);
}

test "a tool set set again during the run does not bring the excluded tool back" {
    const alloc = std.testing.allocator;
    const parsed = try args.parse(&.{ "--exclude-tools", "bash" });

    var rt = builtin.Runtime.init(.{
        .alloc = alloc,
        .tool_mask = parsed.effectiveToolMask(),
        .tool_ceiling = builtin.mask_all & ~builtin.mask_bash,
    });
    defer rt.deinit();

    // The control command that sets the tool set asks for everything.
    rt.tool_mask = builtin.mask_all;
    const reg = rt.registry();
    try std.testing.expect(reg.byName("bash") == null);
    try std.testing.expect(reg.byName("read") != null);
}

// --- GAP B: the flags pi has and pz did not ---

test "session-id names an exact session id" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var cmd = try cli.parse(std.testing.allocator, tmp.dir, &.{ "--session-id", "abc123" }, .{});
    defer cmd.deinit(std.testing.allocator);

    switch (cmd) {
        .run => |run| try std.testing.expectEqualStrings("abc123", run.session_id.?),
        else => return error.TestUnexpectedResult,
    }
}

test "fork names the session to fork" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var cmd = try cli.parse(std.testing.allocator, tmp.dir, &.{ "--fork", "old.jsonl" }, .{});
    defer cmd.deinit(std.testing.allocator);

    switch (cmd) {
        .run => |run| try std.testing.expectEqualStrings("old.jsonl", run.fork.?),
        else => return error.TestUnexpectedResult,
    }
}

test "name sets the session display name and is trimmed" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var cmd = try cli.parse(std.testing.allocator, tmp.dir, &.{ "--name", "  refactor  " }, .{});
    defer cmd.deinit(std.testing.allocator);

    switch (cmd) {
        .run => |run| try std.testing.expectEqualStrings("refactor", run.session_name.?),
        else => return error.TestUnexpectedResult,
    }
}

test "an empty name is a usage error" {
    try std.testing.expectError(error.EmptyName, args.parse(&.{ "--name", "   " }));
}

test "export asks for a session export" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var cmd = try cli.parse(std.testing.allocator, tmp.dir, &.{ "--export", "s1.jsonl" }, .{});
    defer cmd.deinit(std.testing.allocator);

    switch (cmd) {
        .export_session => |req| {
            try std.testing.expectEqualStrings("s1.jsonl", req.session_path);
            try std.testing.expect(req.out_path == null);
        },
        else => return error.TestUnexpectedResult,
    }
}

test "export takes the output path as the first positional" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var cmd = try cli.parse(std.testing.allocator, tmp.dir, &.{ "--export", "s1.jsonl", "out.html" }, .{});
    defer cmd.deinit(std.testing.allocator);

    switch (cmd) {
        .export_session => |req| {
            try std.testing.expectEqualStrings("s1.jsonl", req.session_path);
            try std.testing.expectEqualStrings("out.html", req.out_path.?);
        },
        else => return error.TestUnexpectedResult,
    }
}

test "no-context-files turns the context discovery off" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var cmd = try cli.parse(std.testing.allocator, tmp.dir, &.{"--no-context-files"}, .{});
    defer cmd.deinit(std.testing.allocator);

    switch (cmd) {
        .run => |run| try std.testing.expect(run.no_context_files),
        else => return error.TestUnexpectedResult,
    }
}

test "tui-mode picks the layout" {
    const parsed = try args.parse(&.{ "--tui-mode", "fullscreen" });
    try std.testing.expectEqual(args.TuiMode.fullscreen, parsed.tui_mode.?);
    // Without the flag the command line names no layout; a Pi-profile run
    // reads pi's `tuiMode` setting instead (IR-8).
    try std.testing.expect((try args.parse(&.{})).tui_mode == null);
    try std.testing.expectError(error.InvalidTuiMode, args.parse(&.{ "--tui-mode", "hologram" }));
}

test "PZZ-21 --permission-mode takes ask, accept-edits and full, and refuses the rest" {
    try std.testing.expectEqual(@import("../core/permission.zig").Mode.ask, (try args.parse(&.{ "--permission-mode", "ask" })).permission_mode.?);
    try std.testing.expectEqual(@import("../core/permission.zig").Mode.accept_edits, (try args.parse(&.{ "--permission-mode", "accept-edits" })).permission_mode.?);
    try std.testing.expectEqual(@import("../core/permission.zig").Mode.full, (try args.parse(&.{ "--permission-mode=full" })).permission_mode.?);
    // Without the flag the command line names no mode: the setting or the
    // full default decides.
    try std.testing.expect((try args.parse(&.{})).permission_mode == null);
    try std.testing.expectError(error.InvalidPermissionMode, args.parse(&.{ "--permission-mode", "yes" }));
    try std.testing.expectError(error.MissingPermissionModeValue, args.parse(&.{ "--permission-mode" }));
    try std.testing.expectError(error.MissingPermissionModeValue, args.parse(&.{ "--permission-mode=" }));
}

test "approve and no-approve carry the per-run trust decision" {
    const yes = try args.parse(&.{"--approve"});
    try std.testing.expectEqual(true, yes.approve.?);
    const no = try args.parse(&.{"--no-approve"});
    try std.testing.expectEqual(false, no.approve.?);
    // Both at once is a usage error, not a silent override.
    try std.testing.expectError(error.ApproveConflict, args.parse(&.{ "--approve", "--no-approve" }));
}

test "an undecided project is not trusted" {
    const parsed = try args.parse(&.{});
    try std.testing.expect(parsed.approve == null);
}

test "skill takes a path and no-skills turns the discovery off" {
    const parsed = try args.parse(&.{ "--skill", "a.md", "--skill", "b.md" });
    try std.testing.expectEqual(@as(usize, 2), parsed.skill_count);
    try std.testing.expectEqualStrings("a.md", parsed.skillPathSlice()[0]);

    const off = try args.parse(&.{"--no-skills"});
    try std.testing.expect(off.no_skills);
}

test "prompt-template takes a path and no-prompt-templates turns the discovery off" {
    const parsed = try args.parse(&.{ "--prompt-template", "review.md" });
    try std.testing.expectEqual(@as(usize, 1), parsed.prompt_template_count);
    try std.testing.expectEqualStrings("review.md", parsed.promptTemplatePathSlice()[0]);

    const off = try args.parse(&.{"--no-prompt-templates"});
    try std.testing.expect(off.no_prompt_templates);
}

test "theme takes a path, use-theme names one and no-themes turns the discovery off" {
    const parsed = try args.parse(&.{ "--theme", "dark.json" });
    try std.testing.expectEqual(@as(usize, 1), parsed.theme_count);
    try std.testing.expectEqualStrings("dark.json", parsed.themePathSlice()[0]);

    const named = try args.parse(&.{"--use-theme", "midnight"});
    try std.testing.expectEqualStrings("midnight", named.use_theme.?);

    const off = try args.parse(&.{"--no-themes"});
    try std.testing.expect(off.no_themes);
}

test "a theme file is loaded by name and a broken one is an error" {
    // One test for the theme registry: the registry is global, and the tests
    // run in parallel.
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const theme_json = try theme_fixture.themeJson(alloc, "midnight", &.{
        .{ "accent", "\"#ff00ff\"" },
        .{ "border", "\"#101010\"" },
    });
    defer alloc.free(theme_json);
    try tmp.dir.writeFile(iog.get(), .{
        .sub_path = "midnight.json",
        .data = theme_json,
    });
    try tmp.dir.writeFile(iog.get(), .{ .sub_path = "broken.json", .data = "{ not json" });

    const theme_path = try tmpPath(alloc, &tmp, "midnight.json");
    defer alloc.free(theme_path);
    const broken_path = try tmpPath(alloc, &tmp, "broken.json");
    defer alloc.free(broken_path);

    defer tui_theme.resetLoaded();
    try tui_theme.loadPaths(alloc, &.{theme_path});

    // The theme is registered under the name the file declares, with the
    // colours the file gives.
    const found = tui_theme.find("midnight") orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(u24, 0xff00ff), found.accent.rgb);
    try std.testing.expectEqual(@as(u24, 0x101010), found.border_c.rgb);

    // The theme can be picked by name.
    try std.testing.expect(tui_theme.resolves("midnight"));

    // A theme file that does not parse is an error, not a silent default.
    try std.testing.expectError(error.InvalidThemeFile, tui_theme.loadPaths(alloc, &.{broken_path}));
}

test "the end of options marker makes the rest a message" {
    const parsed = try args.parse(&.{ "-p", "--", "- leading dash" });
    try std.testing.expectEqual(@as(usize, 1), parsed.post_arg_count);
    try std.testing.expectEqualStrings("- leading dash", parsed.postArgSlice()[0]);
}

test "a message after the end of options marker reaches the run" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var cmd = try cli.parse(std.testing.allocator, tmp.dir, &.{ "-p", "--", "- leading dash" }, .{});
    defer cmd.deinit(std.testing.allocator);

    switch (cmd) {
        .run => |run| {
            try std.testing.expectEqual(args.Mode.print, run.mode);
            try std.testing.expectEqualStrings("- leading dash", run.prompt.?);
        },
        else => return error.TestUnexpectedResult,
    }
}

test "mode text is an alias of print" {
    const parsed = try args.parse(&.{ "--mode", "text", "hello" });
    try std.testing.expectEqual(args.Mode.print, parsed.mode);
    try std.testing.expect(parsed.mode_set);
}

test "update is a subcommand" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var cmd = try cli.parse(std.testing.allocator, tmp.dir, &.{"update"}, .{});
    defer cmd.deinit(std.testing.allocator);
    try std.testing.expect(cmd == .upgrade);
}

test "v is an alias of version" {
    const parsed = try args.parse(&.{"-v"});
    try std.testing.expect(parsed.show_version);
}

test "ne is an alias of no-extensions" {
    const parsed = try args.parse(&.{"-ne"});
    try std.testing.expect(parsed.no_extensions);
}

// --- GAP C: the bugs in the surface that was already there ---

test "the help text lists every flag pi lists" {
    const wanted = [_][]const u8{
        "--provider",
        "--model",
        "--api-key",
        "--system-prompt",
        "--append-system-prompt",
        "--mode",
        "--print",
        "-p",
        "--continue",
        "-c",
        "--resume",
        "-r",
        "--session",
        "--session-id",
        "--fork",
        "--session-dir",
        "--no-session",
        "--name",
        "-n",
        "--models",
        "--no-tools",
        "-nt",
        "--no-builtin-tools",
        "-nbt",
        "--tools",
        "-t",
        "--exclude-tools",
        "-xt",
        "--thinking",
        "--extension",
        "-e",
        "--no-extensions",
        "-ne",
        "--skill",
        "--no-skills",
        "-ns",
        "--prompt-template",
        "--no-prompt-templates",
        "-np",
        "--theme",
        "--use-theme",
        "--no-themes",
        "--no-context-files",
        "-nc",
        "--export",
        "--list-models",
        "--verbose",
        "--tui-mode",
        "--approve",
        "-a",
        "--no-approve",
        "-na",
        "--offline",
        "--help",
        "-h",
        "--version",
        "-v",
    };
    for (wanted) |flag| {
        if (std.mem.indexOf(u8, cli.help_text, flag) == null) {
            std.debug.print("help text is missing {s}\n", .{flag});
            return error.TestUnexpectedResult;
        }
    }
}

test "the help text lists the mcp command" {
    try std.testing.expect(std.mem.indexOf(u8, cli.help_text, "mcp <command>") != null);
    // The subcommands the mcp command really takes.
    try std.testing.expect(std.mem.indexOf(u8, cli.help_text, "list") != null);
    try std.testing.expect(std.mem.indexOf(u8, cli.help_text, "approve <server> <tool>") != null);
}

test "a theme name that does not resolve is an error" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    // An unknown theme name must not fall back to the dark theme.
    try std.testing.expectError(
        error.UnknownTheme,
        cli.parse(std.testing.allocator, tmp.dir, &.{ "--use-theme", "nonsense" }, .{}),
    );
}

test "a theme name that resolves is accepted" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var cmd = try cli.parse(std.testing.allocator, tmp.dir, &.{ "--use-theme", "light" }, .{});
    defer cmd.deinit(std.testing.allocator);

    switch (cmd) {
        .run => |run| try std.testing.expectEqualStrings("light", run.cfg.theme.?),
        else => return error.TestUnexpectedResult,
    }
}

test "the help text does not claim that -p takes a prompt" {
    // `-p` is the print mode, the way pi has it.
    try std.testing.expect(std.mem.indexOf(u8, cli.help_text, "-p, --prompt") == null);
    try std.testing.expect(std.mem.indexOf(u8, cli.help_text, "-p, --print") != null);
}

test "append-system-prompt is repeatable" {
    const parsed = try args.parse(&.{ "--append-system-prompt", "one", "--append-system-prompt", "two" });
    try std.testing.expectEqual(@as(usize, 2), parsed.append_system_prompt_count);
    try std.testing.expectEqualStrings("one", parsed.appendSystemPromptSlice()[0]);
    try std.testing.expectEqualStrings("two", parsed.appendSystemPromptSlice()[1]);
}

test "append-system-prompt reads a file" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.writeFile(iog.get(), .{ .sub_path = "extra.md", .data = "from the file" });
    const prompt_path = try tmpPath(alloc, &tmp, "extra.md");
    defer alloc.free(prompt_path);

    var cmd = try cli.parse(std.testing.allocator, tmp.dir, &.{ "--append-system-prompt", prompt_path }, .{});
    defer cmd.deinit(std.testing.allocator);

    switch (cmd) {
        .run => |run| try std.testing.expectEqualStrings("from the file", run.append_system_prompt.?),
        else => return error.TestUnexpectedResult,
    }
}

test "append-system-prompt joins the values" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var cmd = try cli.parse(std.testing.allocator, tmp.dir, &.{ "--append-system-prompt", "one", "--append-system-prompt", "two" }, .{});
    defer cmd.deinit(std.testing.allocator);

    switch (cmd) {
        .run => |run| try std.testing.expectEqualStrings("one\ntwo", run.append_system_prompt.?),
        else => return error.TestUnexpectedResult,
    }
}

test "thinking max is its own level" {
    const max = try args.parse(&.{"--thinking", "max"});
    const xhigh = try args.parse(&.{"--thinking", "xhigh"});
    try std.testing.expect(max.thinking != xhigh.thinking);

    const max_opts = max.thinking.toProviderOpts();
    const xhigh_opts = xhigh.thinking.toProviderOpts();
    try std.testing.expect(max_opts.thinking_budget > xhigh_opts.thinking_budget);
}

test "adaptive is kept as a pz level" {
    const parsed = try args.parse(&.{"--thinking", "adaptive"});
    try std.testing.expectEqual(args.ThinkingLevel.adaptive, parsed.thinking);
}

test "verbose is the verbose startup and print-metadata is the metadata block" {
    const verbose = try args.parse(&.{"--verbose"});
    try std.testing.expect(verbose.verbose);
    try std.testing.expect(!verbose.print_metadata);

    const metadata = try args.parse(&.{"--print-metadata"});
    try std.testing.expect(metadata.print_metadata);
    try std.testing.expect(!metadata.verbose);
}

test "the run carries the verbose decision apart from the metadata block" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var cmd = try cli.parse(std.testing.allocator, tmp.dir, &.{"--verbose"}, .{});
    defer cmd.deinit(std.testing.allocator);
    switch (cmd) {
        .run => |run| {
            try std.testing.expect(run.verbose_startup);
            try std.testing.expect(!run.verbose);
        },
        else => return error.TestUnexpectedResult,
    }
}

// --- the error text goes to stderr, stdout stays clean ---

test "a parse error leaves stdout empty and the text on stderr" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const out_file = try tmp.dir.createFile(iog.get(), "stdout.txt", .{});
    defer out_file.close(iog.get());
    const err_file = try tmp.dir.createFile(iog.get(), "stderr.txt", .{});
    defer err_file.close(iog.get());

    const exe = try iog.realpathAlloc(alloc, iog.cwd(), build_options.pz_bin_path);
    defer alloc.free(exe);

    const spawn_opts: std.process.SpawnOptions = .{
        .argv = &.{ exe, "--not-a-flag" },
        .stdin = .ignore,
        .stdout = .{ .file = out_file },
        .stderr = .{ .file = err_file },
    };
    var child = try std.process.spawn(iog.get(), spawn_opts);
    const term = try child.wait(iog.get());
    switch (term) {
        .exited => |code| try std.testing.expect(code != 0),
        else => return error.TestUnexpectedResult,
    }

    const stdout_text = try tmp.dir.readFileAlloc(iog.get(), "stdout.txt", alloc, .limited(64 * 1024));
    defer alloc.free(stdout_text);
    const stderr_text = try tmp.dir.readFileAlloc(iog.get(), "stderr.txt", alloc, .limited(64 * 1024));
    defer alloc.free(stderr_text);

    // stdout is empty: a script that captures it never reads the error.
    try std.testing.expectEqualStrings("", stdout_text);
    // The error text is on stderr.
    try std.testing.expect(std.mem.indexOf(u8, stderr_text, "error") != null);
}

// --- Pi v1.4.0: the parser diagnostics, the help lines, --no-mcp ---

/// Run the real binary, capture both streams and the exit status.
const Spawned = struct {
    code: u8,
    stdout: []u8,
    stderr: []u8,
};

fn spawnPz(alloc: std.mem.Allocator, tmp: *std.testing.TmpDir, argv: []const []const u8) !Spawned {
    const out_file = try tmp.dir.createFile(iog.get(), "stdout.txt", .{ .truncate = true });
    defer out_file.close(iog.get());
    const err_file = try tmp.dir.createFile(iog.get(), "stderr.txt", .{ .truncate = true });
    defer err_file.close(iog.get());
    const exe = try iog.realpathAlloc(alloc, iog.cwd(), build_options.pz_bin_path);
    defer alloc.free(exe);
    const full = try alloc.alloc([]const u8, argv.len + 1);
    defer alloc.free(full);
    full[0] = exe;
    @memcpy(full[1..], argv);
    // D-12: a plain `pz` starts in Pi mode when Pi's agent directory exists, so
    // an environment that names one must not decide what this test measures.
    var env = try iog.environMap(alloc);
    defer env.deinit();
    _ = env.swapRemove("PI_CODING_AGENT_DIR");
    _ = env.swapRemove("PZ_NATIVE");
    var child = try std.process.spawn(iog.get(), .{
        .argv = full,
        .environ_map = &env,
        .stdin = .ignore,
        .stdout = .{ .file = out_file },
        .stderr = .{ .file = err_file },
    });
    const term = try child.wait(iog.get());
    const code: u8 = switch (term) {
        .exited => |status| status,
        else => return error.TestUnexpectedResult,
    };
    return .{
        .code = code,
        .stdout = try tmp.dir.readFileAlloc(iog.get(), "stdout.txt", alloc, .limited(64 * 1024)),
        .stderr = try tmp.dir.readFileAlloc(iog.get(), "stderr.txt", alloc, .limited(64 * 1024)),
    };
}

test "pi 1.4.0 CLI: --mode and --tools report Pi's diagnostics on stderr and exit 1" {
    // main.js:493-500: every error diagnostic is printed as `Error: <message>` and the run exits
    // 1, before --help, --version or any mode decision. The texts are cli/args.js:41-56 and
    // :114-126 with core/settings-manager.js:45-55.
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const cases = [_]struct { argv: []const []const u8, want: []const u8 }{
        .{ .argv = &.{ "--pi-profile", "absent-profile", "--mode", "hologram" }, .want = "Error: Invalid mode \"hologram\". Valid values: text, json, rpc\n" },
        .{ .argv = &.{ "--pi-profile", "absent-profile", "--mode" }, .want = "Error: --mode requires text, json, rpc\n" },
        .{ .argv = &.{ "--pi-profile", "absent-profile", "--tools", "read,+bash" }, .want = "Error: --tools: tool names cannot be mixed with +name or -name entries\n" },
        .{ .argv = &.{ "--pi-profile", "absent-profile", "-t", "+mcp__*,-read" }, .want = "Error: -t: +name and -name entries take exact tool names, not patterns: +mcp__*\n" },
        .{ .argv = &.{ "--pi-profile", "absent-profile", "--tui-mode", "hologram" }, .want = "Error: Invalid TUI mode \"hologram\". Valid values: regular, fullscreen\n" },
        // A diagnostic wins over --help too, as it does in Pi.
        .{ .argv = &.{ "--pi-profile", "absent-profile", "--mode", "hologram", "--help" }, .want = "Error: Invalid mode \"hologram\". Valid values: text, json, rpc\n" },
    };
    for (cases) |case| {
        const got = try spawnPz(alloc, &tmp, case.argv);
        defer alloc.free(got.stdout);
        defer alloc.free(got.stderr);
        std.testing.expectEqual(@as(u8, 1), got.code) catch |err| {
            std.debug.print("argv={s} code={d} stderr={s}", .{ case.argv[0], got.code, got.stderr });
            return err;
        };
        try std.testing.expectEqualStrings("", got.stdout);
        try std.testing.expectEqualStrings(case.want, got.stderr);
    }

    // A native run validates the mode with Pi's text as well, and a valid
    // command line has none of the above.
    const native = try spawnPz(alloc, &tmp, &.{ "--mode", "hologram" });
    defer alloc.free(native.stdout);
    defer alloc.free(native.stderr);
    try std.testing.expectEqual(@as(u8, 1), native.code);
    try std.testing.expectEqualStrings(
        "Error: Invalid mode \"hologram\". Valid values: text, json, rpc\n",
        native.stderr,
    );
}

test "pi 1.4.0 help quotes the tool and MCP lines of cli/args.js verbatim" {
    const text = cli.help_text;
    // cli/args.js:313-318, and :216-226 for the TUI mode default, :320 for --no-mcp.
    for ([_][]const u8{
        "  --tools, -t <tools>            Comma-separated allowlist of tool names or patterns (*) to enable\n" ++
            "                                 Keeps MCP tools unless an entry starts with mcp__\n" ++
            "                                 Only +name/-name entries add to or remove from the defaults\n",
        "  --exclude-tools, -xt <tools>   Comma-separated denylist of tool names or patterns (*) to disable\n" ++
            "                                 Applies to all tools, MCP tools included\n",
        "  --no-mcp                       Disable built-in MCP support: no servers connect and no MCP tools\n",
        "  --tui-mode <mode>              TUI mode: fullscreen (default) or regular\n",
    }) |line| {
        std.testing.expect(std.mem.indexOf(u8, text, line) != null) catch |err| {
            std.debug.print("missing help line:\n{s}\n", .{line});
            return err;
        };
    }
    // The 0.85.1 wording of the TUI mode line is gone.
    try std.testing.expect(std.mem.indexOf(u8, text, "--tui-mode <regular|fullscreen>") == null);
}

test "pi 1.4.0 --no-mcp starts no MCP server for a selected profile" {
    // cli/args.js:163-165 turns the built-in MCP support off (main.js:637
    // `disabledBuiltinExtensions: parsed.noMcp ? ["mcp"] : undefined`), so no server connects and
    // no MCP tool exists. pz discovers the profile's servers in app/cli.zig.
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try iog.makePath(tmp.dir, "selected");
    try tmp.dir.writeFile(iog.get(), .{ .sub_path = "selected/settings.json", .data = "{}" });
    try tmp.dir.writeFile(iog.get(), .{ .sub_path = "selected/mcp.json", .data =
        \\{"frozen":{"command":"PZ_TEST_MUST_NOT_SPAWN"}}
    });
    const home = try iog.realpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(home);
    const path = try std.fs.path.join(alloc, &.{ home, "selected" });
    defer alloc.free(path);

    var started = try cli.parse(alloc, tmp.dir, &.{ "--pi-profile", path, "--print", "hi" }, .{ .home = home });
    defer started.deinit(alloc);
    try std.testing.expect(started.run.prepared_mcp != null);

    var stopped = try cli.parse(alloc, tmp.dir, &.{ "--pi-profile", path, "--no-mcp", "--print", "hi" }, .{ .home = home });
    defer stopped.deinit(alloc);
    try std.testing.expect(stopped.run.prepared_mcp == null);
    try std.testing.expect(stopped.run.profile != null);
}
