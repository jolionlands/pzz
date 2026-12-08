//! P18: the owner's `pi-spark` 0.23.1 package, end to end.
//!
//! Every test here runs the real binary with a HOME and a Pi agent directory
//! of its own, against a local stub standing in for the provider (an
//! Anthropic baseUrl on the loopback interface, a fake key). Nothing reaches
//! the network.
//!
//! The fixture is the on-disk layout a real profile has: the installed
//! package under the agent directory's `npm/node_modules`, the extension file
//! its manifest names, and the `spark.json` the package reads
//! (`.pi-ref/packages/pi-spark@0.23.1/src/config/index.ts:57-59`).
const std = @import("std");
const builtin = @import("builtin");
const iog = @import("iog");
const build_options = @import("build_options");
const http_mock = @import("http_mock.zig");
const spark = @import("../app/spark.zig");
const plugin_enable = @import("../app/plugin_enable.zig");

/// The stub's answer: one text delta and the end of the message.
fn anthropicSse(alloc: std.mem.Allocator, text: []const u8) ![]u8 {
    return std.fmt.allocPrint(alloc,
        "event: message_start\n" ++
            "data: {{\"type\":\"message_start\",\"message\":{{\"id\":\"msg_1\",\"model\":\"claude-opus-4-5\",\"usage\":{{\"input_tokens\":3,\"output_tokens\":1}}}}}}\n\n" ++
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

/// A HOME with a Pi agent directory and a working directory.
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

    /// The profile Pi reads before the run: the provider (the stub), the
    /// credential, the installed package and the `spark.json` the package
    /// reads.
    fn writeProfile(self: *Fixture, url: []const u8, with_package: bool) !void {
        const settings = if (with_package)
            try std.fmt.allocPrint(self.alloc, "{{\"packages\":[\"npm:{s}@{s}\"],\"defaultProvider\":\"anthropic\",\"defaultModel\":\"claude-sonnet-4-5\"}}", .{ spark.package_name, spark.version })
        else
            try self.alloc.dupe(u8, "{\"defaultProvider\":\"anthropic\",\"defaultModel\":\"claude-sonnet-4-5\"}");
        defer self.alloc.free(settings);
        try iog.writeFile(self.tmp.dir, "home/.pi/agent/settings.json", settings);
        try iog.writeFile(self.tmp.dir, "home/.pi/agent/auth.json", "{\"anthropic\":{\"type\":\"api_key\",\"key\":\"sk-ant-fake\"}}");
        const models = try std.fmt.allocPrint(self.alloc, "{{\"providers\":{{\"anthropic\":{{\"baseUrl\":\"{s}\",\"models\":[{{\"id\":\"claude-sonnet-4-20250514\",\"name\":\"Sonnet\",\"reasoning\":true}},{{\"id\":\"claude-opus-4-20250514\",\"name\":\"Opus\",\"reasoning\":true}}]}}}}}}", .{url});
        defer self.alloc.free(models);
        try iog.writeFile(self.tmp.dir, "home/.pi/agent/models.json", models);
        // The package's settings: the preset the run starts on, and the three
        // features the owner turned off.
        try iog.writeFile(self.tmp.dir, "home/.pi/agent/spark.json",
            \\{"credits":false,"recap":false,"title":false,"presets":{"opus":{"provider":"anthropic","model":"claude-opus-4-20250514","thinkingLevel":"high"}}}
        );
        if (with_package) try self.installPackage();
    }

    /// The captured manifest of the installed package (`docs/parity`'s
    /// inventory: `pi-spark` 0.23.1, `pi.extensions = ["./index.ts"]`) and the
    /// extension file it names.
    fn installPackage(self: *Fixture) !void {
        try iog.makePath(self.tmp.dir, "home/.pi/agent/npm/node_modules/pi-spark");
        try iog.writeFile(self.tmp.dir, "home/.pi/agent/npm/node_modules/pi-spark/package.json",
            \\{"name":"pi-spark","version":"0.23.1","pi":{"extensions":["./index.ts"],"themes":["./themes"]}}
        );
        try iog.writeFile(self.tmp.dir, "home/.pi/agent/npm/node_modules/pi-spark/index.ts",
            "// the installed extension: pz ports its command, it does not run this file\n"
        );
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

const Run = struct {
    code: u8,
    stdout: []u8,
    stderr: []u8,

    fn deinit(self: *Run, alloc: std.mem.Allocator) void {
        alloc.free(self.stdout);
        alloc.free(self.stderr);
    }
};

// The fixture's on-disk layout is the one a real profile has: the selected
// package's manifest under the agent directory's `npm/node_modules`, and the
// extension file the manifest names. This pins the layout the run's
// `plugin_enable` reads.
test "P18 the fixture's profile resolves pi-spark and publishes the package" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var fixture = try Fixture.init(alloc, &tmp);
    defer fixture.deinit();
    try fixture.writeProfile("http://127.0.0.1:1", true);
    const profile_startup = @import("../app/profile_startup.zig");
    var dir = try tmp.dir.openDir(iog.get(), ".", .{});
    defer dir.close(iog.get());
    var profile = try profile_startup.load(alloc, dir, fixture.agent, fixture.home);
    defer profile.deinit();
    try std.testing.expectEqual(@as(usize, 1), profile.packages.len);
    try std.testing.expectEqualStrings(spark.package_name, profile.packages[0].name);
    try std.testing.expectEqualStrings("0.23.1", profile.packages[0].version);
    // The manifest's `pi.extensions` is the run's extension resource.
    var extension_resources: usize = 0;
    for (profile.resources) |resource| {
        if (resource.kind != .extensions) continue;
        if (!std.mem.eql(u8, resource.root, profile.packages[0].root)) continue;
        extension_resources += 1;
    }
    try std.testing.expectEqual(@as(usize, 1), extension_resources);
    // The package's settings are read: the preset and the three features the
    // owner turned off.
    try std.testing.expectEqual(@as(usize, 1), profile.spark.presets.len);
    try std.testing.expectEqualStrings("opus", profile.spark.presets[0].name);
    try std.testing.expectEqualStrings("anthropic", profile.spark.presets[0].provider.?);
    try std.testing.expectEqualStrings("claude-opus-4-20250514", profile.spark.presets[0].model.?);
    try std.testing.expectEqualStrings("high", profile.spark.presets[0].thinking_level.?);
    try std.testing.expectEqual(false, profile.spark.credits.?);
    try std.testing.expectEqual(false, profile.spark.recap.?);
    try std.testing.expectEqual(false, profile.spark.title.?);
    // The run publishes the package.
    var resolved = try plugin_enable.resolve(alloc, &profile, plugin_enable.SysFs.fs(), .{});
    defer resolved.deinit();
    try std.testing.expect(resolved.spark);
    // A run with `--no-extensions` loads no extension, so no package.
    var without = try plugin_enable.resolve(alloc, &profile, plugin_enable.SysFs.fs(), .{ .no_extensions = true });
    defer without.deinit();
    try std.testing.expect(!without.spark);
}

test "P18 the --preset flag starts the run on the preset's model and thinking level" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var fixture = try Fixture.init(alloc, &tmp);
    defer fixture.deinit();

    const answer = try anthropicSse(alloc, "ok");
    defer alloc.free(answer);
    const responses = [_]http_mock.Response{sseResponse(answer)};
    var server = try http_mock.Server.initSeqOwned(alloc, &responses);
    defer server.deinit();
    const url = try server.urlAlloc(alloc, "");
    defer alloc.free(url);
    try fixture.writeProfile(url, true);
    const thr = try server.spawn();

    var run = try fixture.run(&.{ "--mode", "print", "--preset", "opus", "hi" }, "");
    defer run.deinit(alloc);
    try server.join(thr);
    try std.testing.expectEqual(@as(u8, 0), run.code);
    try std.testing.expectEqual(@as(usize, 1), server.requestCount());
    const request = server.request(0);
    // The preset's model, not the profile's default one.
    try std.testing.expect(std.mem.indexOf(u8, request, "\"model\":\"claude-opus-4-20250514\"") != null);
}

test "P18 a run without the package has no preset and keeps the profile's model" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var fixture = try Fixture.init(alloc, &tmp);
    defer fixture.deinit();

    const answer = try anthropicSse(alloc, "ok");
    defer alloc.free(answer);
    const responses = [_]http_mock.Response{sseResponse(answer)};
    var server = try http_mock.Server.initSeqOwned(alloc, &responses);
    defer server.deinit();
    const url = try server.urlAlloc(alloc, "");
    defer alloc.free(url);
    // The profile has the `spark.json` but not the package: the flag names a
    // preset nobody published, and the run keeps the profile's model.
    try fixture.writeProfile(url, false);
    const thr = try server.spawn();

    var run = try fixture.run(&.{ "--mode", "print", "--preset", "opus", "hi" }, "");
    defer run.deinit(alloc);
    try server.join(thr);
    try std.testing.expectEqual(@as(u8, 0), run.code);
    try std.testing.expectEqual(@as(usize, 1), server.requestCount());
    const request = server.request(0);
    // The flag is the package's: `registerPresets` calls
    // `pi.registerFlag("preset", …)` (`src/features/presets/index.ts:12-15`),
    // so a profile that does not load the package registers no flag and the
    // run starts on the profile's `defaultModel` from settings.json,
    // `claude-sonnet-4-5` — not on a preset (there is none) and not on the
    // first row of models.json. Pi resolves that saved default exactly
    // (`findInitialModel`, `core/model-resolver.js:398-410`), and 1.4.0's
    // built-in anthropic catalog carries `claude-sonnet-4-5`.
    try std.testing.expect(std.mem.indexOf(u8, request, "\"model\":\"claude-sonnet-4-5\"") != null);
}
