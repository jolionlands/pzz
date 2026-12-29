//! The Pi 1.4.0 CLI parity of the 2026-11-02 lane: the mode rule of a
//! redirected stdout (P-55), the native flag grammar (P-56) and the
//! `--thinking` warning (P-57).
const std = @import("std");
const iog = @import("iog");
const args = @import("../app/args.zig");
const builtin = @import("../core/tools/builtin.zig");
const build_options = @import("build_options");

/// What a run of the real binary left behind.
const Spawned = struct {
    code: u8,
    stdout: []u8,
    stderr: []u8,
};

/// The real binary, run in a directory of its own with a HOME of its own, so
/// the run cannot touch the developer's profile, session store or cwd.
fn spawnPzAt(
    alloc: std.mem.Allocator,
    tmp: *std.testing.TmpDir,
    cwd: []const u8,
    home: []const u8,
    argv: []const []const u8,
) !Spawned {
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
    var env = try iog.environMap(alloc);
    defer env.deinit();
    try env.put("HOME", home);
    try env.put("PZ_SKIP_VERSION_CHECK", "1");
    // D-12: the Pi agent directory decides whether a plain `pz` starts in Pi
    // mode, so the developer's own value must not reach the child.
    _ = env.swapRemove("PI_CODING_AGENT_DIR");
    _ = env.swapRemove("PZ_NATIVE");
    var child = try std.process.spawn(iog.get(), .{
        .argv = full,
        .cwd = .{ .path = cwd },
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

/// A Pi profile with one model, so a run has a model to name.
fn writePiProfile(tmp: *std.testing.TmpDir) !void {
    try iog.makePath(tmp.dir, "profile");
    try tmp.dir.writeFile(iog.get(), .{ .sub_path = "profile/models.json", .data =
        \\{"providers":{"stub":{"baseUrl":"http://127.0.0.1:1/v1","api":"openai-completions","apiKey":"x",
        \\"models":[{"id":"stub-1","contextWindow":128000,"maxTokens":8192}]}}}
    });
    try tmp.dir.writeFile(iog.get(), .{ .sub_path = "profile/settings.json", .data = "{}" });
}

/// Every non-empty line of `text` is one JSON object with a string `type`
/// field; returns the number of records.
fn expectJsonLines(alloc: std.mem.Allocator, text: []const u8) !usize {
    var lines: usize = 0;
    var it = std.mem.splitScalar(u8, text, '\n');
    while (it.next()) |line| {
        if (line.len == 0) continue;
        lines += 1;
        var parsed = try std.json.parseFromSlice(std.json.Value, alloc, line, .{});
        defer parsed.deinit();
        if (parsed.value != .object) return error.TestUnexpectedResult;
        const typ = parsed.value.object.get("type") orelse return error.TestUnexpectedResult;
        if (typ != .string) return error.TestUnexpectedResult;
    }
    return lines;
}

// --- P-56: the native flag grammar ---

test "PI140-P56-native-tool-flags" {
    // The native `--tools` list takes Pi's grammar (`cli/args.js:114-126`,
    // `core/settings-manager.js:39-73`): plain names, `*` patterns, and
    // `+name`/`-name` modifiers.
    const pattern = try args.parse(&.{ "--tools", "read,*_fetch" });
    try std.testing.expect(pattern.tools_set);
    // The pattern matches no built-in of pz, and a pattern that matches
    // nothing is not an error.
    try std.testing.expectEqual(builtin.mask_read, pattern.tool_mask);

    // A pattern that matches pz's own tools selects them.
    const globbed = try args.parse(&.{ "--tools", "read,*_read" });
    try std.testing.expectEqual(builtin.mask_read | builtin.mask_todo_read, globbed.tool_mask);

    // A list of only modifiers changes the defaults instead of replacing them.
    const modified = try args.parse(&.{ "--tools", "+grep,-bash" });
    try std.testing.expectEqual(builtin.mask_all & ~builtin.mask_bash, modified.tool_mask);

    // A list that mixes names and modifiers is refused, and a modifier names
    // one tool: a pattern is not a name.
    try std.testing.expectError(error.InvalidTool, args.parse(&.{ "--tools", "read,+bash" }));
    try std.testing.expectError(error.InvalidTool, args.parse(&.{ "--tools", "+ba*" }));
    try std.testing.expectError(error.InvalidTool, args.parse(&.{ "--tools", "-nosuchtool" }));

    // `--models ""` clears the scope instead of being a usage error
    // (`cli/args.js:102-106`).
    const scope = try args.parse(&.{ "--models", "" });
    try std.testing.expectEqualStrings("", scope.models.?);
}

test "IO-29 CLI --export refuses a locked or uncommitted source and retries after publication" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try iog.makePath(tmp.dir, "home");
    const home = try iog.realpathAlloc(a, tmp.dir, "home");
    const cwd = try iog.realpathAlloc(a, tmp.dir, ".");
    const raw =
        \\{"type":"session","version":3,"id":"s","timestamp":"2026-10-20T00:00:00.000Z","cwd":"/work"}
        \\{"type":"message","id":"u","parentId":null,"timestamp":"2026-10-20T00:00:00.000Z","message":{"role":"user","content":"hello","timestamp":1}}
        \\
    ;
    try iog.writeFile(tmp.dir, "s.jsonl", raw);
    try iog.writeFile(tmp.dir, "out.html", "original");
    const export_args = &[_][]const u8{ "--export", "s.jsonl", "out.html" };
    for ([_]bool{ true, false }) |locked| {
        const writer = try tmp.dir.openFile(iog.get(), "s.jsonl", .{ .mode = .read_write });
        defer writer.close(iog.get());
        if (locked) try writer.lock(iog.get(), .exclusive) else try iog.writeFile(tmp.dir, "s.jsonl.lock", "pending");
        const refused = try spawnPzAt(a, &tmp, cwd, home, export_args);
        try std.testing.expectEqual(@as(u8, 1), refused.code);
        try std.testing.expectEqualStrings("", refused.stdout);
        try std.testing.expect(std.mem.indexOf(u8, refused.stderr, "SessionBusy") != null);
        try std.testing.expectEqualStrings("original", try tmp.dir.readFileAlloc(iog.get(), "out.html", a, .limited(64)));
    }
    try std.testing.expectEqualStrings("pending", try tmp.dir.readFileAlloc(iog.get(), "s.jsonl.lock", a, .limited(64)));
    try tmp.dir.deleteFile(iog.get(), "s.jsonl.lock");
    const done = try spawnPzAt(a, &tmp, cwd, home, export_args);
    try std.testing.expectEqual(@as(u8, 0), done.code);
    const html = try tmp.dir.readFileAlloc(iog.get(), "out.html", a, .limited(1024 * 1024));
    try std.testing.expect(std.mem.indexOf(u8, html, "hello") != null);
    try std.testing.expectEqualStrings(raw, try tmp.dir.readFileAlloc(iog.get(), "s.jsonl", a, .limited(1024)));
}

test "PI140-P56-native-mode-validation" {
    // Pi v1.4.0 `cli/args.js:41-56`: `--mode` validates its value in every
    // run, and the diagnostic is printed as `Error: <message>` on stderr with
    // the exit status 1 (`main.js:493-500`).
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try iog.makePath(tmp.dir, "home");
    const home = try iog.realpathAlloc(alloc, tmp.dir, "home");
    defer alloc.free(home);
    const cwd = try iog.realpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(cwd);

    const bad = try spawnPzAt(alloc, &tmp, cwd, home, &.{ "--mode", "bogus" });
    defer alloc.free(bad.stdout);
    defer alloc.free(bad.stderr);
    try std.testing.expectEqual(@as(u8, 1), bad.code);
    try std.testing.expectEqualStrings(
        "Error: Invalid mode \"bogus\". Valid values: text, json, rpc\n",
        bad.stderr,
    );
    try std.testing.expectEqualStrings("", bad.stdout);
}

test "PI140-P57-thinking-bogus" {
    // Pi v1.4.0 `cli/args.js:133-143`: `--thinking` validates its value and,
    // when it is not a level, pushes a *warning* diagnostic instead of
    // stopping. `main.js:493-500` prints it as `Warning: <message>` on stderr
    // and continues — only an `error` diagnostic exits 1. The run keeps the
    // level it would have had without the flag.
    const warning = "Invalid thinking level \"bogus\". Valid values: off, minimal, low, medium, high, xhigh, max";

    // The parse: a Pi-profile command line records the warning and leaves the
    // level alone; the same value in a native command line is still pz's own
    // refusal (a native run keeps its behaviour).
    const pi_default = try args.parse(&.{ "--pi-profile", "p" });
    const pi_warned = try args.parse(&.{ "--pi-profile", "p", "--thinking", "bogus" });
    try std.testing.expect(!pi_warned.thinking_set);
    try std.testing.expectEqual(pi_default.thinking, pi_warned.thinking);
    try std.testing.expectEqual(@as(usize, 1), pi_warned.piDiagnostics().len);
    try std.testing.expectEqualStrings(warning, pi_warned.piDiagnostics()[0].text());
    try std.testing.expectError(error.InvalidThinking, args.parse(&.{ "--thinking", "bogus" }));

    // A level Pi knows is not a diagnostic, and it does set the level.
    const pi_level = try args.parse(&.{ "--pi-profile", "p", "--thinking", "max" });
    try std.testing.expectEqual(@as(usize, 0), pi_level.piDiagnostics().len);
    try std.testing.expect(pi_level.thinking_set);

    // The run: the same warning on stderr, the exit status 0, and the turn
    // still happens.
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try iog.makePath(tmp.dir, "home");
    try writePiProfile(&tmp);
    const home = try iog.realpathAlloc(alloc, tmp.dir, "home");
    defer alloc.free(home);
    const cwd = try iog.realpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(cwd);
    const profile = try std.fs.path.join(alloc, &.{ cwd, "profile" });
    defer alloc.free(profile);
    const provider_cmd = "cat >/dev/null; printf 'text:pong\\nstop:done\\n'";

    const bogus = try spawnPzAt(alloc, &tmp, cwd, home, &.{
        "--pi-profile", profile, "--provider-cmd", provider_cmd, "--model", "stub-1",
        "--thinking", "bogus", "--print", "hi",
    });
    defer alloc.free(bogus.stdout);
    defer alloc.free(bogus.stderr);
    try std.testing.expectEqual(@as(u8, 0), bogus.code);
    try std.testing.expectEqualStrings("Warning: " ++ warning ++ "\n", bogus.stderr);
    try std.testing.expect(std.mem.indexOf(u8, bogus.stdout, "pong") != null);

    // A level Pi knows warns about nothing.
    const valid = try spawnPzAt(alloc, &tmp, cwd, home, &.{
        "--pi-profile", profile, "--provider-cmd", provider_cmd, "--model", "stub-1",
        "--thinking", "low", "--print", "hi",
    });
    defer alloc.free(valid.stdout);
    defer alloc.free(valid.stderr);
    try std.testing.expectEqual(@as(u8, 0), valid.code);
    try std.testing.expectEqualStrings("", valid.stderr);
}

test "PI140-P55-redirected-stdout keeps stdout clean" {
    // The run itself: `-c` with a redirected stdout runs in print mode, prints
    // no TUI frame into the pipe and ends with the exit status 0.
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try iog.makePath(tmp.dir, "home");
    try writePiProfile(&tmp);
    const home = try iog.realpathAlloc(alloc, tmp.dir, "home");
    defer alloc.free(home);
    const cwd = try iog.realpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(cwd);
    const profile = try std.fs.path.join(alloc, &.{ cwd, "profile" });
    defer alloc.free(profile);
    const provider_cmd = "cat >/dev/null; printf 'text:noop\\nstop:done\\n'";

    // The first turn writes the session that `-c` continues.
    const first = try spawnPzAt(alloc, &tmp, cwd, home, &.{
        "--pi-profile", profile, "--provider-cmd", provider_cmd, "--model", "stub-1", "--print", "hi",
    });
    defer alloc.free(first.stdout);
    defer alloc.free(first.stderr);
    try std.testing.expectEqual(@as(u8, 0), first.code);

    // The continued run: stdout is a file here, so the mode is print mode.
    const second = try spawnPzAt(alloc, &tmp, cwd, home, &.{
        "--pi-profile", profile, "--provider-cmd", provider_cmd, "--model", "stub-1", "-c",
    });
    defer alloc.free(second.stdout);
    defer alloc.free(second.stderr);
    try std.testing.expectEqual(@as(u8, 0), second.code);
    // No TUI frame reached the pipe: no alternate screen, no cursor moves.
    try std.testing.expect(std.mem.indexOf(u8, second.stdout, "\x1b[?1049h") == null);
    try std.testing.expect(std.mem.indexOf(u8, second.stdout, "\x1b[?47h") == null);
    try std.testing.expect(std.mem.indexOf(u8, second.stdout, "\x1b[") == null);
}

test "CLI-MODE --mode json -p writes the JSON records, as Pi resolves it" {
    // Pi v1.4.0 `main.js:81-95`: `--mode json` beats the `-p` boolean in
    // `resolveAppMode`, and the print runner then writes JSON because
    // `toPrintOutputMode` answers "json" for the json app mode. The real binary
    // must reach pz's json runner (`runJson`), whose stdout is one JSON record
    // per line (`modes/json_event.zig`, Pi's docs/json.md) — not a
    // `parse arguments failed reason: ModeConflict`.
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try iog.makePath(tmp.dir, "home");
    try writePiProfile(&tmp);
    const home = try iog.realpathAlloc(alloc, tmp.dir, "home");
    defer alloc.free(home);
    const cwd = try iog.realpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(cwd);
    const profile = try std.fs.path.join(alloc, &.{ cwd, "profile" });
    defer alloc.free(profile);
    const provider_cmd = "cat >/dev/null; printf 'text:pong\\nstop:done\\n'";

    const run = try spawnPzAt(alloc, &tmp, cwd, home, &.{
        "--pi-profile", profile, "--provider-cmd", provider_cmd, "--model", "stub-1",
        "--mode", "json", "-p", "hi",
    });
    defer alloc.free(run.stdout);
    defer alloc.free(run.stderr);
    try std.testing.expectEqual(@as(u8, 0), run.code);
    const lines = try expectJsonLines(alloc, run.stdout);
    try std.testing.expect(lines > 0);
    // The json mode opens with Pi's session header (`json_event.Writer.begin`).
    try std.testing.expect(std.mem.startsWith(u8, run.stdout, "{\"type\":\"session\""));
    // The turn's text is in the stream, so this is the runner that ran.
    try std.testing.expect(std.mem.indexOf(u8, run.stdout, "pong") != null);

    // The reported command line itself, on pz's native path: the flags resolve
    // to json there too, so pz's own JSON sink writes the lines.
    const native = try spawnPzAt(alloc, &tmp, cwd, home, &.{
        "--no-config", "--no-session", "--provider-cmd", provider_cmd, "--mode", "json", "-p", "hi",
    });
    defer alloc.free(native.stdout);
    defer alloc.free(native.stderr);
    try std.testing.expectEqual(@as(u8, 0), native.code);
    try std.testing.expect(try expectJsonLines(alloc, native.stdout) > 0);
    try std.testing.expect(std.mem.indexOf(u8, native.stderr, "ModeConflict") == null);
}
