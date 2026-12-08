//! P25: the owner's `pi-simplify` 0.2.3 `/simplify`, end to end.
//!
//! Every test here runs the real binary with a HOME and a Pi agent directory of
//! its own, against a local stub standing in for the provider (an Anthropic
//! baseUrl on the loopback interface, a fake key). The run's working directory
//! is a real git repository, because the command's whole input is `git diff`.
//!
//! The command's request to the model is the package's own prompt
//! (`src/prompt-builder.ts:18-47`); `src/app/simplify_cmd.zig` pins that text
//! byte for byte, and these tests pin that the run sends exactly it, and that a
//! run without the package sends the typed line instead.
const std = @import("std");
const builtin = @import("builtin");
const iog = @import("iog");
const build_options = @import("build_options");
const http_mock = @import("http_mock.zig");
const simplify_cmd = @import("../app/simplify_cmd.zig");

/// The stub's answer: one text delta and the end of the message.
fn anthropicSse(alloc: std.mem.Allocator, text: []const u8) ![]u8 {
    return std.fmt.allocPrint(alloc,
        "event: message_start\n" ++
            "data: {{\"type\":\"message_start\",\"message\":{{\"id\":\"msg_1\",\"model\":\"claude-sonnet-4-5\",\"usage\":{{\"input_tokens\":3,\"output_tokens\":1}}}}}}\n\n" ++
            "event: content_block_delta\n" ++
            "data: {{\"type\":\"content_block_delta\",\"index\":0,\"delta\":{{\"type\":\"text_delta\",\"text\":\"{s}\"}}}}\n\n" ++
            "event: message_delta\n" ++
            "data: {{\"type\":\"message_delta\",\"delta\":{{\"stop_reason\":\"end_turn\"}},\"usage\":{{\"output_tokens\":1}}}}\n\n" ++
            "event: message_stop\n" ++
            "data: {{\"type\":\"message_stop\"}}\n\n",
        .{text},
    );
}

fn sseResponse(body: []const u8) http_mock.Response {
    return .{
        .status = "200 OK",
        .headers = &.{
            "Content-Type: text/event-stream",
            "Connection: close",
        },
        .body = body,
    };
}

/// `git <argv>` in the fixture's repository.
fn gitIn(alloc: std.mem.Allocator, dir: []const u8, argv: []const []const u8) !void {
    const ran = try std.process.run(alloc, iog.get(), .{
        .argv = argv,
        .cwd = .{ .path = dir },
        .create_no_window = true,
        .stdout_limit = .limited(1024 * 1024),
        .stderr_limit = .limited(1024 * 1024),
    });
    defer alloc.free(ran.stdout);
    defer alloc.free(ran.stderr);
    const code: i32 = switch (ran.term) {
        .exited => |status| status,
        else => -1,
    };
    if (code == 0) return;
    std.debug.print("P25 git {s} in {s} failed ({d}):\n{s}\n", .{ argv[1], dir, code, ran.stderr });
    return error.TestGitFailed;
}

/// A HOME with a Pi agent directory, a working directory that is a git
/// repository, and the installed package.
const Fixture = struct {
    alloc: std.mem.Allocator,
    tmp: *std.testing.TmpDir,
    root: []u8,
    home: []u8,
    agent: []u8,
    cwd: []u8,

    fn init(alloc: std.mem.Allocator, tmp: *std.testing.TmpDir) !Fixture {
        try iog.makePath(tmp.dir, "home/.pi/agent");
        try iog.makePath(tmp.dir, "cwd");
        const root = try iog.realpathAlloc(alloc, tmp.dir, ".");
        errdefer alloc.free(root);
        const home = try std.fs.path.join(alloc, &.{ root, "home" });
        errdefer alloc.free(home);
        const agent = try std.fs.path.join(alloc, &.{ home, ".pi", "agent" });
        errdefer alloc.free(agent);
        const cwd = try std.fs.path.join(alloc, &.{ root, "cwd" });
        return .{ .alloc = alloc, .tmp = tmp, .root = root, .home = home, .agent = agent, .cwd = cwd };
    }

    fn deinit(self: *Fixture) void {
        self.alloc.free(self.root);
        self.alloc.free(self.home);
        self.alloc.free(self.agent);
        self.alloc.free(self.cwd);
    }

    /// A repository with one commit; `changed` then edits a tracked file and
    /// adds a staged file, which is what `git diff --name-status HEAD` reports.
    fn initRepo(self: *Fixture, changed: bool) !void {
        try self.tmp.dir.writeFile(iog.get(), .{ .sub_path = "cwd/kept.txt", .data = "one\ntwo\nthree\n" });
        try gitIn(self.alloc, self.cwd, &.{ "git", "init", "-q", "-b", "main" });
        try gitIn(self.alloc, self.cwd, &.{ "git", "config", "user.email", "p25@example.invalid" });
        try gitIn(self.alloc, self.cwd, &.{ "git", "config", "user.name", "p25 test" });
        try gitIn(self.alloc, self.cwd, &.{ "git", "config", "commit.gpgsign", "false" });
        try gitIn(self.alloc, self.cwd, &.{ "git", "add", "-A" });
        try gitIn(self.alloc, self.cwd, &.{ "git", "commit", "-q", "-m", "init" });
        if (!changed) return;
        try self.tmp.dir.writeFile(iog.get(), .{ .sub_path = "cwd/kept.txt", .data = "one\nTWO\nthree\n" });
        try self.tmp.dir.writeFile(iog.get(), .{ .sub_path = "cwd/fresh.txt", .data = "brand new\n" });
        try gitIn(self.alloc, self.cwd, &.{ "git", "add", "fresh.txt" });
    }

    /// The profile Pi reads before the run: the provider (the stub), the
    /// credential, and the packages the profile installs.
    fn writeProfile(self: *Fixture, url: []const u8, with_package: bool) !void {
        const settings = if (with_package)
            try std.fmt.allocPrint(self.alloc, "{{\"packages\":[\"npm:{s}\"],\"defaultProvider\":\"anthropic\",\"defaultModel\":\"claude-sonnet-4-5\"}}", .{simplify_cmd.package_name})
        else
            try self.alloc.dupe(u8, "{\"defaultProvider\":\"anthropic\",\"defaultModel\":\"claude-sonnet-4-5\"}");
        defer self.alloc.free(settings);
        try iog.writeFile(self.tmp.dir, "home/.pi/agent/settings.json", settings);
        try iog.writeFile(self.tmp.dir, "home/.pi/agent/auth.json", "{\"anthropic\":{\"type\":\"api_key\",\"key\":\"sk-ant-fake\"}}");
        const models = try std.fmt.allocPrint(self.alloc, "{{\"providers\":{{\"anthropic\":{{\"baseUrl\":\"{s}\"}}}}}}", .{url});
        defer self.alloc.free(models);
        try iog.writeFile(self.tmp.dir, "home/.pi/agent/models.json", models);
        if (with_package) try self.installPackage();
    }

    /// The captured manifest of the installed package (`docs/parity`'s
    /// inventory: `pi-simplify` 0.2.3, `pi.extensions = ["dist/index.js"]`) and
    /// the extension file it names.
    fn installPackage(self: *Fixture) !void {
        try iog.makePath(self.tmp.dir, "home/.pi/agent/npm/node_modules/pi-simplify/dist");
        try iog.writeFile(self.tmp.dir, "home/.pi/agent/npm/node_modules/pi-simplify/package.json",
            \\{"name":"pi-simplify","version":"0.2.3","pi":{"extensions":["dist/index.js"]}}
        );
        try iog.writeFile(self.tmp.dir, "home/.pi/agent/npm/node_modules/pi-simplify/dist/index.js",
            "// the installed extension: pz ports its command, it does not run this file\n");
    }

    /// The package's prompt for this repository's changes, computed with the
    /// module the run itself uses and the system `git`.
    fn expectedPrompt(self: *Fixture) !?[]u8 {
        var options = try simplify_cmd.parseArgs(self.alloc, "");
        defer options.deinit(self.alloc);
        const files = try simplify_cmd.getChangedFiles(self.alloc, simplify_cmd.system_runner, self.cwd, options);
        defer simplify_cmd.freeFiles(self.alloc, files);
        if (files.len == 0) return null;
        return try simplify_cmd.buildPrompt(self.alloc, files);
    }

    /// Run the real binary with this fixture's HOME, cwd and a pipe on stdin.
    fn run(self: *Fixture, argv: []const []const u8, stdin_text: []const u8) !Run {
        const exe = try iog.realpathAlloc(self.alloc, iog.cwd(), build_options.pz_bin_path);
        defer self.alloc.free(exe);
        const full = try self.alloc.alloc([]const u8, argv.len + 1);
        defer self.alloc.free(full);
        full[0] = exe;
        @memcpy(full[1..], argv);
        var env = try iog.environMap(self.alloc);
        defer env.deinit();
        try env.put("HOME", self.home);
        try env.put("PZ_SKIP_VERSION_CHECK", "1");
        if (builtin.os.tag == .windows) {
            try env.put("USERPROFILE", self.home);
            try env.put("LOCALAPPDATA", self.home);
            try env.put("APPDATA", self.home);
            try env.put("TEMP", self.home);
            try env.put("TMP", self.home);
        }
        // D-12: the Pi agent directory decides whether a plain `pz` starts in
        // Pi mode, so the developer's own value must not reach the child.
        _ = env.swapRemove("PI_CODING_AGENT_DIR");
        _ = env.swapRemove("PZ_NATIVE");
        // The child's output goes to files, not pipes: reading stdout to its
        // end before stderr deadlocks once the child fills the stderr pipe,
        // and a Windows pipe fills at a few KiB. P25's `--no-extensions` run
        // hung the int25 Windows gate this way for its whole 90 minutes.
        const out_file = try self.tmp.dir.createFile(iog.get(), "stdout.txt", .{ .truncate = true });
        defer out_file.close(iog.get());
        const err_file = try self.tmp.dir.createFile(iog.get(), "stderr.txt", .{ .truncate = true });
        defer err_file.close(iog.get());
        var child = try std.process.spawn(iog.get(), .{
            .argv = full,
            .cwd = .{ .path = self.cwd },
            .environ_map = &env,
            .stdin = .pipe,
            .stdout = .{ .file = out_file },
            .stderr = .{ .file = err_file },
        });
        if (child.stdin) |*pipe| {
            try iog.fileWriteAll(pipe.*, stdin_text);
            pipe.close(iog.get());
            child.stdin = null;
        }
        const term = try child.wait(iog.get());
        const code: u8 = switch (term) {
            .exited => |status| status,
            else => return error.TestUnexpectedResult,
        };
        const stdout = try self.tmp.dir.readFileAlloc(iog.get(), "stdout.txt", self.alloc, .limited(512 * 1024));
        errdefer self.alloc.free(stdout);
        const stderr = try self.tmp.dir.readFileAlloc(iog.get(), "stderr.txt", self.alloc, .limited(256 * 1024));
        return .{ .code = code, .stdout = stdout, .stderr = stderr };
    }
};

/// What a run of the real binary left behind.
const Run = struct {
    code: u8,
    stdout: []u8,
    stderr: []u8,

    fn deinit(self: *Run, alloc: std.mem.Allocator) void {
        alloc.free(self.stdout);
        alloc.free(self.stderr);
    }

    /// Both streams: the TUI draws its frames on stderr and prints the final
    /// transcript on stdout, so a line the user saw can be in either.
    fn output(self: Run, alloc: std.mem.Allocator) ![]u8 {
        return std.fmt.allocPrint(alloc, "{s}{s}", .{ self.stdout, self.stderr });
    }
};

/// The text of the first `user` message in an Anthropic request body
/// (`{"messages":[{"role":"user","content":[{"type":"text","text":"…"}]}]}`).
fn firstUserText(alloc: std.mem.Allocator, raw: []const u8) ![]u8 {
    const split = std.mem.indexOf(u8, raw, "\r\n\r\n") orelse return error.TestUnexpectedResult;
    var parsed = try std.json.parseFromSlice(std.json.Value, alloc, raw[split + 4 ..], .{});
    defer parsed.deinit();
    const messages = parsed.value.object.get("messages") orelse return error.TestUnexpectedResult;
    for (messages.array.items) |message| {
        const role = message.object.get("role") orelse continue;
        if (!std.mem.eql(u8, role.string, "user")) continue;
        for (message.object.get("content").?.array.items) |part| {
            const kind = part.object.get("type") orelse continue;
            if (!std.mem.eql(u8, kind.string, "text")) continue;
            return alloc.dupe(u8, part.object.get("text").?.string);
        }
    }
    return error.TestUnexpectedResult;
}

/// A failing expectation that prints the whole run, so a red test says why.
fn expectIn(haystack: []const u8, needle: []const u8, run: Run) !void {
    if (std.mem.indexOf(u8, haystack, needle) != null) return;
    std.debug.print("P25: \"{s}\" is not in the output\n", .{needle});
    std.debug.print("P25: stdout: {s}\n", .{run.stdout});
    std.debug.print("P25: stderr: {s}\n", .{run.stderr});
    return error.TestUnexpectedResult;
}

/// The mode a slash command is dispatched in. A Pi-profile run with a piped
/// stdin is `print` mode (`cli.zig:selectModeWithTtys`), where the piped text is
/// the initial message and no command runs — exactly as `pi -p` behaves
/// (`modes/print-mode.js`: `session.prompt(initialMessage)`). `--mode tui` with
/// the same pipes is pz's line-buffered input loop, which is the loop a person
/// typing `/simplify` reaches.
const tui_argv = [_][]const u8{ "--mode", "tui" };

// The fixture's on-disk layout is the one a real profile has: the selected
// package's manifest under the agent directory's `npm/node_modules`, and the
// extension file the manifest names. This pins the layout the run's
// `plugin_enable.commandPackageEnabled` reads.
test "P25 the fixture's profile resolves pi-simplify and publishes the command" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var fixture = try Fixture.init(alloc, &tmp);
    defer fixture.deinit();
    try fixture.writeProfile("http://127.0.0.1:1", true);
    const profile_startup = @import("../app/profile_startup.zig");
    const plugin_enable = @import("../app/plugin_enable.zig");
    var dir = try tmp.dir.openDir(iog.get(), ".", .{});
    defer dir.close(iog.get());
    var profile = try profile_startup.load(alloc, dir, fixture.agent, fixture.home);
    defer profile.deinit();
    try std.testing.expectEqual(@as(usize, 1), profile.packages.len);
    try std.testing.expectEqualStrings(simplify_cmd.package_name, profile.packages[0].name);
    try std.testing.expectEqualStrings("0.2.3", profile.packages[0].version);
    // The manifest's `pi.extensions` is the run's extension resource.
    var extension_resources: usize = 0;
    for (profile.resources) |resource| {
        if (resource.kind != .extensions) continue;
        if (!std.mem.eql(u8, resource.root, profile.packages[0].root)) continue;
        extension_resources += 1;
    }
    try std.testing.expectEqual(@as(usize, 1), extension_resources);
    try std.testing.expect(plugin_enable.commandPackageEnabled(&profile, simplify_cmd.package_name, .{}));
    try std.testing.expect(!plugin_enable.commandPackageEnabled(&profile, simplify_cmd.package_name, .{ .no_extensions = true }));
}

test "P25 a Pi profile with pi-simplify sends the package's review prompt" {    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var fixture = try Fixture.init(alloc, &tmp);
    defer fixture.deinit();
    try fixture.initRepo(true);

    const answer = try anthropicSse(alloc, "simplified");
    defer alloc.free(answer);
    const responses = [_]http_mock.Response{sseResponse(answer)};
    var server = try http_mock.Server.initSeqOwned(alloc, &responses);
    defer server.deinit();
    const url = try server.urlAlloc(alloc, "");
    defer alloc.free(url);
    try fixture.writeProfile(url, true);

    // The package's prompt, from the same repository, before the run.
    const expected = (try fixture.expectedPrompt()) orelse return error.TestUnexpectedResult;
    defer alloc.free(expected);
    try std.testing.expect(std.mem.indexOf(u8, expected, "- fresh.txt (added; entire file is in scope)\n- kept.txt (modified; changed lines: 2)\n") != null);

    const thr = try server.spawn();
    var run = try fixture.run(&tui_argv, "/simplify\n");
    defer run.deinit(alloc);
    try server.join(thr);

    try std.testing.expectEqual(@as(u8, 0), run.code);
    try std.testing.expectEqual(@as(usize, 1), server.requestCount());
    // The request's user message is the package's prompt, byte for byte
    // (`src/simplify-command.ts:46-47`, `src/prompt-builder.ts:18-47`).
    const sent = try firstUserText(alloc, server.request(0));
    defer alloc.free(sent);
    try std.testing.expectEqualStrings(expected, sent);
    // And the run reports the model's answer, as any turn does.
    const seen = try run.output(alloc);
    defer alloc.free(seen);
    try expectIn(seen, "simplified", run);
}

test "P25 /simplify with nothing to review reports the package's notice and calls no model" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var fixture = try Fixture.init(alloc, &tmp);
    defer fixture.deinit();
    // One commit and no change: `git diff --name-status HEAD` is empty and the
    // package's `HEAD~1` fallback has no previous commit to name.
    try fixture.initRepo(false);

    const answer = try anthropicSse(alloc, "should not be reached");
    defer alloc.free(answer);
    const responses = [_]http_mock.Response{sseResponse(answer)};
    var server = try http_mock.Server.initSeqOwned(alloc, &responses);
    defer server.deinit();
    const url = try server.urlAlloc(alloc, "");
    defer alloc.free(url);
    try fixture.writeProfile(url, true);
    try std.testing.expect((try fixture.expectedPrompt()) == null);

    const thr = try server.spawn();
    var run = try fixture.run(&tui_argv, "/simplify\n");
    defer run.deinit(alloc);
    try server.join(thr);

    try std.testing.expectEqual(@as(u8, 0), run.code);
    // `ctx.ui.notify("No changed files found. …", "info")`
    // (`src/simplify-command.ts:38-44`) is the whole answer, and it is not a
    // prompt: the stub saw no request.
    const seen = try run.output(alloc);
    defer alloc.free(seen);
    try expectIn(seen, simplify_cmd.no_files_text, run);
    try std.testing.expectEqual(@as(usize, 0), server.requestCount());
}

test "P25 a Pi profile without the package sends the typed line, not the package's prompt" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var fixture = try Fixture.init(alloc, &tmp);
    defer fixture.deinit();
    try fixture.initRepo(true);

    // Without the package: `/simplify` is not a command, and Pi hands an
    // unmatched line to the model as the prompt.
    {
        const answer = try anthropicSse(alloc, "plain prompt");
        defer alloc.free(answer);
        const responses = [_]http_mock.Response{sseResponse(answer)};
        var server = try http_mock.Server.initSeqOwned(alloc, &responses);
        defer server.deinit();
        const url = try server.urlAlloc(alloc, "");
        defer alloc.free(url);
        try fixture.writeProfile(url, false);

        const thr = try server.spawn();
        var run = try fixture.run(&tui_argv, "/simplify\n");
        defer run.deinit(alloc);
        try server.join(thr);

        try std.testing.expectEqual(@as(u8, 0), run.code);
        try std.testing.expectEqual(@as(usize, 1), server.requestCount());
        const sent = try firstUserText(alloc, server.request(0));
        defer alloc.free(sent);
        try std.testing.expectEqualStrings("/simplify", sent);
        try std.testing.expect(std.mem.indexOf(u8, server.request(0), "## Principles") == null);
    }

    // The same profile with the package installed, but `--no-extensions`: Pi
    // loads none of them, so the command does not exist either.
    {
        const answer = try anthropicSse(alloc, "no extensions");
        defer alloc.free(answer);
        const responses = [_]http_mock.Response{sseResponse(answer)};
        var server = try http_mock.Server.initSeqOwned(alloc, &responses);
        defer server.deinit();
        const url = try server.urlAlloc(alloc, "");
        defer alloc.free(url);
        try fixture.writeProfile(url, true);

        const thr = try server.spawn();
        var run = try fixture.run(&.{ "--mode", "tui", "--no-extensions" }, "/simplify\n");
        defer run.deinit(alloc);
        try server.join(thr);

        try std.testing.expectEqual(@as(u8, 0), run.code);
        try std.testing.expectEqual(@as(usize, 1), server.requestCount());
        const sent = try firstUserText(alloc, server.request(0));
        defer alloc.free(sent);
        try std.testing.expectEqualStrings("/simplify", sent);
    }
}

test "P25 /simplify passes its arguments to the package's parser in the run" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var fixture = try Fixture.init(alloc, &tmp);
    defer fixture.deinit();
    try fixture.initRepo(true);

    const answer = try anthropicSse(alloc, "named file");
    defer alloc.free(answer);
    const responses = [_]http_mock.Response{sseResponse(answer)};
    var server = try http_mock.Server.initSeqOwned(alloc, &responses);
    defer server.deinit();
    const url = try server.urlAlloc(alloc, "");
    defer alloc.free(url);
    try fixture.writeProfile(url, true);

    // `/simplify kept.txt` names the file, so the package diffs that path
    // (`src/git-diff.ts:94-97`) and the prompt lists only it.
    var options = try simplify_cmd.parseArgs(alloc, "kept.txt");
    defer options.deinit(alloc);
    const files = try simplify_cmd.getChangedFiles(alloc, simplify_cmd.system_runner, fixture.cwd, options);
    defer simplify_cmd.freeFiles(alloc, files);
    try std.testing.expectEqual(@as(usize, 1), files.len);
    const expected = try simplify_cmd.buildPrompt(alloc, files);
    defer alloc.free(expected);

    const thr = try server.spawn();
    var run = try fixture.run(&tui_argv, "/simplify kept.txt\n");
    defer run.deinit(alloc);
    try server.join(thr);

    try std.testing.expectEqual(@as(u8, 0), run.code);
    try std.testing.expectEqual(@as(usize, 1), server.requestCount());
    const sent = try firstUserText(alloc, server.request(0));
    defer alloc.free(sent);
    try std.testing.expectEqualStrings(expected, sent);
    try std.testing.expect(std.mem.indexOf(u8, sent, "fresh.txt") == null);
}
