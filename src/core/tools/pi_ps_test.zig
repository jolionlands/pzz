//! Slice C increment 2: how a `powershell` tool call starts in a Pi-profile run, replayed from the installed
//! Pi 0.85.1 (`dist/core/tools/powershell.js` over `bash.js`) on Windows 11 arm64 with Windows PowerShell 5.1.
//!
//! `pi_ps_reference_win32.json` (from `tools/slice_c_oracle/ps_oracle.mjs`) records, per case, the argv Pi gave
//! `spawn`, the cwd, the head of the child's PATH, its PI_* variables, the exit status and the raw stdout and
//! stderr bytes. Replays: pz's launch plan equals the recorded argv (CC4b); the refusals have Pi's texts and
//! order (CC4b); the environment has the managed bin dir first on PATH and the PI_* names (CC4c); running the
//! plan for real gives the recorded raw bytes and exit status (CC4a). The result shaping after the child exits is
//! the shared bash machinery and is not part of this module.
const std = @import("std");
const builtin = @import("builtin");
const iog = @import("iog");
const pi_ps = @import("pi_powershell.zig");
const pi_shell = @import("../pi_shell.zig");

const Allocator = std.mem.Allocator;
const Value = std.json.Value;

const reference = @embedFile("pi_ps_reference_win32.json");
const case_count: usize = 23;

fn requireWindows() !void {
    if (builtin.os.tag != .windows) return error.SkipZigTest;
}

fn decodeBase64(alloc: Allocator, text: []const u8) ![]u8 {
    const decoder = std.base64.standard.Decoder;
    const out = try alloc.alloc(u8, try decoder.calcSizeForSlice(text));
    errdefer alloc.free(out);
    try decoder.decode(out, text);
    return out;
}

fn replaceAll(alloc: Allocator, text: []const u8, needle: []const u8, with: []const u8) ![]u8 {
    if (needle.len == 0) return alloc.dupe(u8, text);
    return std.mem.replaceOwned(u8, alloc, text, needle, with);
}

/// Pi's `norm` for the case directory and the managed bin directory.
fn normalize(alloc: Allocator, text: []const u8, cwd: []const u8, bin: []const u8) ![]u8 {
    const a = try replaceAll(alloc, text, bin, "$BIN");
    defer alloc.free(a);
    const b = try replaceAll(alloc, a, cwd, "$CWD");
    defer alloc.free(b);
    const forward = try alloc.dupe(u8, cwd);
    defer alloc.free(forward);
    std.mem.replaceScalar(u8, forward, '\\', '/');
    return replaceAll(alloc, b, forward, "$CWD");
}

fn processPath(alloc: Allocator) !?[]u8 {
    var env = try iog.environMap(alloc);
    defer env.deinit();
    var it = env.iterator();
    while (it.next()) |entry| {
        if (std.ascii.eqlIgnoreCase(entry.key_ptr.*, "PATH")) return try alloc.dupe(u8, entry.value_ptr.*);
    }
    return null;
}

/// The PATH as the reference's host had it. `pi_ps_reference_win32.json` was recorded with Windows PowerShell 5.1
/// and no PowerShell 7, so Pi's rule (the first `pwsh.exe`, else the first `powershell.exe`) chose
/// `powershell.exe`, and PowerShell 7's own PATH change (it puts its directory first) is not in the recorded
/// bytes. A host with PowerShell 7 on PATH, such as a GitHub Windows runner, gets the recorded precondition by
/// leaving out every entry that holds a `pwsh.exe`. The preference for `pwsh.exe` is "CC4b shell choice".
fn recordedHostPath(alloc: Allocator) !?[]u8 {
    const full = (try processPath(alloc)) orelse return null;
    defer alloc.free(full);
    var kept: std.ArrayList(u8) = .empty;
    errdefer kept.deinit(alloc);
    var it = std.mem.splitScalar(u8, full, ';');
    while (it.next()) |entry| {
        if (try pi_ps.findOnPath(alloc, entry, "pwsh.exe")) |pwsh| {
            alloc.free(pwsh);
            continue;
        }
        if (kept.items.len != 0) try kept.append(alloc, ';');
        try kept.appendSlice(alloc, entry);
    }
    // Without Windows PowerShell every case would be refused; name the cause once instead.
    const powershell = (try pi_ps.findOnPath(alloc, kept.items, "powershell.exe")) orelse return error.NoWindowsPowerShellOnPath;
    alloc.free(powershell);
    return try kept.toOwnedSlice(alloc);
}

fn timeoutOf(args: Value) ?f64 {
    const v = args.object.get("timeout") orelse return null;
    return switch (v) {
        .integer => |i| @floatFromInt(i),
        .float => |f| f,
        else => null,
    };
}

test "CC4b the launch plan equals Pi's argv, and the refusals have Pi's texts in Pi's order" {
    try requireWindows();
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const root = try std.json.parseFromSliceLeaky(Value, arena, reference, .{});
    try std.testing.expectEqualStrings("0.85.1", root.object.get("piPackage").?.string);
    const cases = root.object.get("cases").?.array.items;
    try std.testing.expectEqual(case_count, cases.len);
    const path_env = (try recordedHostPath(arena)) orelse return error.NoPathInEnvironment;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var planned: usize = 0;
    var refused: usize = 0;
    for (cases) |case| {
        const name = case.object.get("name").?.string;
        try tmp.dir.createDirPath(iog.get(), name);
        const cwd_real = try iog.realpathAlloc(arena, tmp.dir, name);
        const missing = case.object.get("opts").?.object.get("missingCwd").?.bool;
        const cwd = if (missing) try std.fmt.allocPrint(arena, "{s}\\gone", .{cwd_real}) else cwd_real;
        const command = case.object.get("args").?.object.get("command").?.string;
        const result = try pi_ps.plan(std.testing.allocator, .{ .command = command, .cwd = cwd, .timeout = timeoutOf(case.object.get("args").?), .path_env = path_env });
        defer result.deinit(std.testing.allocator);
        const spawns = case.object.get("spawns").?.array.items;
        const want_text = case.object.get("result").?.object.get("content").?.array.items[0].object.get("text").?.string;
        switch (result) {
            .refused => |refusal| {
                // Pi never spawned for a refusal.
                try std.testing.expectEqual(@as(usize, 0), spawns.len);
                const got = try normalize(std.testing.allocator, refusal.text, cwd, "\x00");
                defer std.testing.allocator.free(got);
                try std.testing.expectEqualStrings(want_text, got);
                refused += 1;
            },
            .run => |run| {
                // The timeout case also spawns taskkill; the shell is the first spawn.
                try std.testing.expect(spawns.len >= 1);
                const spawn = spawns[0];
                try std.testing.expect(std.ascii.endsWithIgnoreCase(run.argv[0], spawn.object.get("shellName").?.string));
                const want = spawn.object.get("args").?.array.items;
                try std.testing.expectEqual(want.len, run.argv.len - 1);
                for (want, run.argv[1..]) |w, g| {
                    const shown = try normalize(std.testing.allocator, g, cwd, "\x00");
                    defer std.testing.allocator.free(shown);
                    try std.testing.expectEqualStrings(w.string, shown);
                }
                planned += 1;
            },
        }
    }
    try std.testing.expect(planned >= 17);
    try std.testing.expectEqual(@as(usize, 4), refused);
}

test "CC4b refusal order: timeout, then abort, then platform, then shell, then working directory" {
    const alloc = std.testing.allocator;
    // Everything wrong at once: the timeout is reported.
    const a = try pi_ps.plan(alloc, .{ .command = "x", .cwd = "/nonexistent", .timeout = 0, .path_env = "", .windows = false, .aborted = true });
    defer a.deinit(alloc);
    try std.testing.expectEqualStrings("Invalid timeout: must be a finite number of seconds", a.refused.text);
    const b = try pi_ps.plan(alloc, .{ .command = "x", .cwd = "/nonexistent", .path_env = "", .windows = false, .aborted = true });
    defer b.deinit(alloc);
    try std.testing.expect(b.refused.aborted);
    const c = try pi_ps.plan(alloc, .{ .command = "x", .cwd = "/nonexistent", .path_env = "", .windows = false });
    defer c.deinit(alloc);
    try std.testing.expectEqualStrings("The powershell tool is only available on Windows.", c.refused.text);
    const d = try pi_ps.plan(alloc, .{ .command = "x", .cwd = "/nonexistent", .path_env = "relative;.", .windows = true });
    defer d.deinit(alloc);
    try std.testing.expectEqualStrings("No PowerShell executable found. Install PowerShell or add powershell.exe/pwsh.exe to PATH.", d.refused.text);
    // Timeout values: NaN and infinity are not finite; the maximum is 2147483.647 seconds.
    try std.testing.expectEqualStrings("Invalid timeout: must be a finite number of seconds", pi_ps.resolveTimeout(std.math.inf(f64)).invalid);
    try std.testing.expectEqualStrings("Invalid timeout: must be a finite number of seconds", pi_ps.resolveTimeout(std.math.nan(f64)).invalid);
    try std.testing.expectEqualStrings("Invalid timeout: maximum is 2147483.647 seconds", pi_ps.resolveTimeout(2147483.648).invalid);
    try std.testing.expectEqual(@as(f64, 2147483647), pi_ps.resolveTimeout(2147483.647).ms);
    try std.testing.expect(pi_ps.resolveTimeout(null) == .none);
}

test "CC4b shell choice: pwsh.exe before powershell.exe, absolute PATH entries only, never the cwd" {
    try requireWindows();
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(iog.get(), "a");
    try tmp.dir.createDirPath(iog.get(), "b");
    try tmp.dir.writeFile(iog.get(), .{ .sub_path = "a/powershell.exe", .data = "" });
    try tmp.dir.writeFile(iog.get(), .{ .sub_path = "b/pwsh.exe", .data = "" });
    try tmp.dir.writeFile(iog.get(), .{ .sub_path = "pwsh.exe", .data = "" });
    const root = try iog.realpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(root);
    const path_env = try std.fmt.allocPrint(alloc, "{s}\\a;pwsh.exe;.;{s}\\b", .{ root, root });
    defer alloc.free(path_env);
    const got = try pi_ps.plan(alloc, .{ .command = "x", .cwd = root, .path_env = path_env });
    defer got.deinit(alloc);
    // pwsh.exe in `b` wins over powershell.exe in `a`; the decoy in the cwd and the relative entries are skipped.
    try std.testing.expect(std.mem.endsWith(u8, got.run.argv[0], "\\b\\pwsh.exe"));
}

test "CC4c command text: Pi's UTF-8 prefix, a real newline, the model's text untouched" {
    const alloc = std.testing.allocator;
    const text = try pi_ps.commandText(alloc, "Write-Output 'a'\r\n\"q\\\"");
    defer alloc.free(text);
    try std.testing.expectEqualStrings("try { [Console]::OutputEncoding=[System.Text.Encoding]::UTF8 } catch {}\nWrite-Output 'a'\r\n\"q\\\"", text);
    var buf: [40]u8 = undefined;
    try std.testing.expectEqualStrings("pi-powershell-0011223344556677.log", pi_ps.spillName(&buf, .{ 0, 0x11, 0x22, 0x33, 0x44, 0x55, 0x66, 0x77 }));
}

test "CC4c environment: managed bin dir first on PATH unless already an exact entry; PI_* names set by the tool" {
    try requireWindows();
    const alloc = std.testing.allocator;
    var env = std.process.Environ.Map.init(alloc);
    defer env.deinit();
    try env.put("Path", "C:\\Windows;C:\\x");
    try pi_shell.prepareEnv(alloc, &env, "C:\\agent\\bin");
    try std.testing.expectEqualStrings("C:\\agent\\bin;C:\\Windows;C:\\x", env.get("Path").?);
    try pi_shell.prepareEnv(alloc, &env, "C:\\agent\\bin");
    try std.testing.expectEqualStrings("C:\\agent\\bin;C:\\Windows;C:\\x", env.get("Path").?);
}

fn runPlanned(alloc: Allocator, argv: []const []u8, cwd: []const u8, bin: []const u8, case: Value) !std.process.RunResult {
    var env = try iog.environMap(alloc);
    defer env.deinit();
    try pi_shell.prepareEnv(alloc, &env, bin);
    // bash.js:119-141: the five names are cleared, then set from the tool context.
    for ([_][]const u8{ "PI_SESSION_ID", "PI_SESSION_FILE", "PI_PROVIDER", "PI_MODEL", "PI_REASONING_LEVEL" }) |k| _ = env.swapRemove(k);
    try env.put("PI_SESSION_ID", "oracle-session");
    try env.put("PI_PROVIDER", "oracle-provider");
    try env.put("PI_MODEL", "oracle-model");
    try env.put("PI_REASONING_LEVEL", case.object.get("opts").?.object.get("thinking").?.string);
    if (case.object.get("opts").?.object.get("sessionFile").? == .string) try env.put("PI_SESSION_FILE", case.object.get("opts").?.object.get("sessionFile").?.string);
    return std.process.run(alloc, iog.get(), .{ .argv = @ptrCast(argv), .cwd = .{ .path = cwd }, .environ_map = &env, .create_no_window = true });
}

test "CC4a the plan, run for real, gives the recorded exit status and raw bytes" {
    try requireWindows();
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const root = try std.json.parseFromSliceLeaky(Value, arena, reference, .{});
    const path_env = (try recordedHostPath(arena)) orelse return error.NoPathInEnvironment;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(iog.get(), "agent/bin");
    const bin = try iog.realpathAlloc(arena, tmp.dir, "agent/bin");
    var compared: usize = 0;
    var failures: usize = 0;
    for (root.object.get("cases").?.array.items) |case| {
        const spawns = case.object.get("spawns").?.array.items;
        if (spawns.len == 0 or !case.object.get("deterministicOutput").?.bool) continue;
        const name = case.object.get("name").?.string;
        try tmp.dir.createDirPath(iog.get(), name);
        const cwd = try iog.realpathAlloc(arena, tmp.dir, name);
        const command = case.object.get("args").?.object.get("command").?.string;
        const result = try pi_ps.plan(std.testing.allocator, .{ .command = command, .cwd = cwd, .timeout = timeoutOf(case.object.get("args").?), .path_env = path_env });
        defer result.deinit(std.testing.allocator);
        const run = try runPlanned(std.testing.allocator, @ptrCast(result.run.argv), cwd, bin, case);
        defer std.testing.allocator.free(run.stdout);
        defer std.testing.allocator.free(run.stderr);
        const spawn = spawns[0];
        const want_out = try decodeBase64(arena, spawn.object.get("stdoutBase64").?.string);
        const want_err = try decodeBase64(arena, spawn.object.get("stderrBase64").?.string);
        const got_out = try normalize(std.testing.allocator, run.stdout, cwd, bin);
        defer std.testing.allocator.free(got_out);
        const got_err = try normalize(std.testing.allocator, run.stderr, cwd, bin);
        defer std.testing.allocator.free(got_err);
        const code: i64 = switch (run.term) {
            .exited => |c| c,
            else => -1,
        };
        const want_code: i64 = switch (spawn.object.get("exit").?) {
            .integer => |c| c,
            else => -1,
        };
        if (!std.mem.eql(u8, want_out, got_out) or !std.mem.eql(u8, want_err, got_err) or code != want_code) {
            failures += 1;
            std.debug.print("ps case {s}: exit pi={d} pz={d}\n--- pi stdout ---\n{s}\n--- pz stdout ---\n{s}\n--- pi stderr ---\n{s}\n--- pz stderr ---\n{s}\n", .{ name, want_code, code, want_out, got_out, want_err, got_err });
            continue;
        }
        compared += 1;
    }
    try std.testing.expectEqual(@as(usize, 0), failures);
    try std.testing.expect(compared >= 14);
}

fn planRun(alloc: Allocator) anyerror!void {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(iog.get(), "a");
    try tmp.dir.writeFile(iog.get(), .{ .sub_path = "a/powershell.exe", .data = "" });
    const root = try iog.realpathAlloc(std.testing.allocator, tmp.dir, ".");
    defer std.testing.allocator.free(root);
    const path_env = try std.fmt.allocPrint(std.testing.allocator, "{s}\\a", .{root});
    defer std.testing.allocator.free(path_env);
    const ok = try pi_ps.plan(alloc, .{ .command = "Write-Output 1", .cwd = root, .path_env = path_env });
    defer ok.deinit(alloc);
    try std.testing.expectEqual(@as(usize, 7), ok.run.argv.len);
    const missing = try pi_ps.plan(alloc, .{ .command = "x", .cwd = "C:\\no\\such\\dir", .path_env = path_env });
    defer missing.deinit(alloc);
    try std.testing.expect(missing == .refused);
}

test "CC2f powershell plan: allocation-failure sweep over a resize-declining backing, then a plain run" {
    try requireWindows();
    var index: usize = 0;
    while (true) : (index += 1) {
        var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{ .fail_index = index, .resize_fail_index = 0 });
        if (planRun(failing.allocator())) |_| {
            if (!failing.has_induced_failure) break;
            return error.FailureSwallowed;
        } else |err| {
            if (err != error.OutOfMemory) return err;
        }
    }
    try planRun(std.testing.allocator);
}
