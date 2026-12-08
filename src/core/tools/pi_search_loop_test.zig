//! Slice C wiring: a Pi-profile tool call through `loop.runTool` (argument parsing, the Pi path resolution, the
//! registry, the handler) for `ls`, `find`, `grep` and `powershell`, with the text and error flag Pi gives.
//! The Pi reference texts are the ones recorded in `pi_ls_reference_*.json`, `pi_search_reference_win32.json`
//! and `pi_ps_reference_win32.json`; these tests prove the same answers arrive through the loop.
//! The pinned rg and fd (`C:/tmp/pzwf/tools/pinned-x64`, or `PZ_PI_TOOLS_PINNED`) are TEST-ONLY: production
//! looks in `<profile>/bin` and the PATH only; here the pinned directory plays the profile's `bin`.
const std = @import("std");
const builtin = @import("builtin");
const iog = @import("iog");
const providers = @import("../providers.zig");
const builtin_tools = @import("builtin.zig");
const loop = @import("../loop.zig");
const path_guard = @import("path_guard.zig");
const pi_proc = @import("pi_proc.zig");
const pinned_tools = @import("../testutil/pinned.zig");

const Allocator = std.mem.Allocator;

const Mode = struct {
    mode_sink: loop.ModeSink = .{ .vt = &loop.ModeSink.Bind(@This(), push).vt },
    fn push(_: *@This(), _: loop.ModeEv) !void {}
};

fn requireWindows() !void {
    if (builtin.os.tag != .windows) return error.SkipZigTest;
}

/// The pinned directory, after proving both binaries are there: a host without
/// them cannot run the call, so the test skips (one line each naming the path).
fn pinnedDir(a: Allocator) ![]const u8 {
    const dir = try pinned_tools.dir(a);
    _ = try pinned_tools.require(a, dir, "rg");
    _ = try pinned_tools.require(a, dir, "fd");
    return dir;
}

const Answer = struct { text: []const u8, is_err: bool, details: ?[]const u8 };

/// One call of `tool` with the JSON `args`, the way a Pi-profile turn runs it, in the process working directory.
fn call(a: Allocator, tool: []const u8, args: []const u8, cwd: []const u8, bin_dir: ?[]const u8) !Answer {
    const names = [_][]const u8{ "read", "bash", "edit", "write", "grep", "find", "ls", "powershell" };
    var rt = builtin_tools.Runtime.init(.{ .alloc = a, .pi = .{ .order = &names, .bin_dir = bin_dir } });
    defer rt.deinit();
    var mode: Mode = .{};
    const result = try loop.runTool(.{
        .alloc = a,
        .sid = "loop-session",
        .pi_turns = true,
        .cwd = cwd,
        .prompt = "test",
        .model = "m",
        .provider_label = "p",
        .provider = undefined,
        .store = undefined,
        .reg = rt.registry(),
        .mode = &mode.mode_sink,
        .provider_opts = .{ .thinking = .off },
    }, .{ .id = "call-1", .name = tool, .args = args });
    return .{ .text = result.output, .is_err = result.is_err, .details = result.details_json };
}

const Fixture = struct {
    tmp: std.testing.TmpDir,
    /// Owned by the test's arena.
    cwd: []u8,
    guard: path_guard.CwdGuard,

    fn deinit(self: *Fixture) void {
        self.guard.deinit();
        self.tmp.cleanup();
    }
};

fn fixture(a: Allocator) !Fixture {
    var tmp = std.testing.tmpDir(.{});
    errdefer tmp.cleanup();
    try tmp.dir.writeFile(iog.get(), .{ .sub_path = "a.txt", .data = "alpha\nbeta needle\ngamma\n" });
    try tmp.dir.createDirPath(iog.get(), "sub");
    try tmp.dir.writeFile(iog.get(), .{ .sub_path = "sub/b.ts", .data = "needle one\nneedle two\n" });
    const cwd = try iog.realpathAlloc(a, tmp.dir, ".");
    const guard = try path_guard.CwdGuard.enter(tmp.dir);
    return .{ .tmp = tmp, .cwd = cwd, .guard = guard };
}

test "CC5a loop: ls gives Pi's listing and Pi's error text with details {}" {
    try requireWindows();
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var fx = try fixture(a);
    defer fx.deinit();
    const listing = try call(a, "ls", "{}", fx.cwd, null);
    try std.testing.expect(!listing.is_err);
    try std.testing.expectEqualStrings("a.txt\nsub/", listing.text);
    const limited = try call(a, "ls", "{\"path\":\".\",\"limit\":1}", fx.cwd, null);
    try std.testing.expectEqualStrings("a.txt\n\n[1 entries limit reached. Use limit=2 for more]", limited.text);
    try std.testing.expectEqualStrings("{\"entryLimitReached\":1}", limited.details.?);
    const missing = try call(a, "ls", "{\"path\":\"nope\"}", fx.cwd, null);
    try std.testing.expect(missing.is_err);
    try std.testing.expect(std.mem.startsWith(u8, missing.text, "Path not found: "));
    try std.testing.expectEqualStrings("{}", missing.details.?);
    // Extra properties are ignored, a string `limit` is refused by the schema check.
    const extra = try call(a, "ls", "{\"path\":\"sub\",\"extra\":1}", fx.cwd, null);
    try std.testing.expectEqualStrings("b.ts", extra.text);
}

test "CC5b loop: find and grep run the profile's fd and rg and give Pi's text" {
    try requireWindows();
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const bin = try pinnedDir(a);
    var fx = try fixture(a);
    defer fx.deinit();
    const found = try call(a, "find", "{\"pattern\":\"*.ts\"}", fx.cwd, bin);
    try std.testing.expect(!found.is_err);
    try std.testing.expectEqualStrings("sub/b.ts", found.text);
    const none = try call(a, "find", "{\"pattern\":\"*.zzz\"}", fx.cwd, bin);
    try std.testing.expectEqualStrings("No files found matching pattern", none.text);
    const hit = try call(a, "grep", "{\"pattern\":\"beta\",\"path\":\"a.txt\"}", fx.cwd, bin);
    try std.testing.expectEqualStrings("a.txt:2: beta needle", hit.text);
    const ctx = try call(a, "grep", "{\"pattern\":\"beta\",\"path\":\"a.txt\",\"context\":1}", fx.cwd, bin);
    try std.testing.expectEqualStrings("a.txt-1- alpha\na.txt:2: beta needle\na.txt-3- gamma", ctx.text);
    const limited = try call(a, "grep", "{\"pattern\":\"needle\",\"path\":\"sub\",\"limit\":1}", fx.cwd, bin);
    try std.testing.expectEqualStrings("b.ts:1: needle one\n\n[1 matches limit reached. Use limit=2 for more, or refine pattern]", limited.text);
    try std.testing.expectEqualStrings("{\"matchLimitReached\":1}", limited.details.?);
    const bad = try call(a, "grep", "{\"pattern\":\"(\"}", fx.cwd, bin);
    try std.testing.expect(bad.is_err);
    try std.testing.expect(std.mem.startsWith(u8, bad.text, "rg: regex parse error"));
    try std.testing.expectEqualStrings("{}", bad.details.?);
}

test "CC5c loop: a missing rg or fd gives Pi's text; the pinned directory is never a production fallback" {
    try requireWindows();
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var fx = try fixture(a);
    defer fx.deinit();
    // Skip on a machine that has rg or fd on its PATH: the lookup would (rightly) find it.
    var env = try iog.environMap(a);
    defer env.deinit();
    const path_env = pi_proc.pathValue(&env);
    if (try pi_proc.locate(a, null, path_env, .rg) != null or try pi_proc.locate(a, null, path_env, .fd) != null) return error.SkipZigTest;
    const grep = try call(a, "grep", "{\"pattern\":\"x\"}", fx.cwd, null);
    try std.testing.expect(grep.is_err);
    try std.testing.expectEqualStrings("ripgrep (rg) is not available and could not be downloaded", grep.text);
    const find = try call(a, "find", "{\"pattern\":\"x\"}", fx.cwd, null);
    try std.testing.expectEqualStrings("fd is not available and could not be downloaded", find.text);
    try std.testing.expectEqualStrings("{}", find.details.?);
}

test "CC5d loop: powershell runs PowerShell with Pi's output, exit-code and timeout texts" {
    try requireWindows();
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var fx = try fixture(a);
    defer fx.deinit();
    const hello = try call(a, "powershell", "{\"command\":\"Write-Output hello\"}", fx.cwd, null);
    try std.testing.expect(!hello.is_err);
    try std.testing.expectEqualStrings("hello\r\n", hello.text);
    const unicode = try call(a, "powershell", "{\"command\":\"'\u{e9}\u{65e5}\u{672c}'\"}", fx.cwd, null);
    try std.testing.expectEqualStrings("\u{e9}\u{65e5}\u{672c}\r\n", unicode.text);
    const exit3 = try call(a, "powershell", "{\"command\":\"exit 3\"}", fx.cwd, null);
    try std.testing.expect(exit3.is_err);
    try std.testing.expectEqualStrings("(no output)\n\nCommand exited with code 3", exit3.text);
    // Pi 1.4.0 bash.js:294-300 returns a non-zero exit *with* `details` (undefined here), not `{}`:
    // only a thrown error (invalid timeout, abort, timeout) becomes createErrorToolResult's `{}`.
    try std.testing.expect(exit3.details == null);
    const empty = try call(a, "powershell", "{\"command\":\"$null\"}", fx.cwd, null);
    try std.testing.expectEqualStrings("(no output)", empty.text);
    const invalid = try call(a, "powershell", "{\"command\":\"x\",\"timeout\":0}", fx.cwd, null);
    try std.testing.expect(invalid.is_err);
    try std.testing.expectEqualStrings("Invalid timeout: must be a finite number of seconds", invalid.text);
    try std.testing.expectEqualStrings("{}", invalid.details.?);
    const timed = try call(a, "powershell", "{\"command\":\"Start-Sleep 5\",\"timeout\":1}", fx.cwd, null);
    try std.testing.expect(timed.is_err);
    try std.testing.expect(std.mem.endsWith(u8, timed.text, "Command timed out after 1 seconds"));
    // The shell is PowerShell: its cwd is the working directory as given, and bin_dir leads PATH.
    const pwd = try call(a, "powershell", "{\"command\":\"(Get-Location).Path\"}", fx.cwd, null);
    try std.testing.expect(std.mem.startsWith(u8, pwd.text, fx.cwd));
}

test "CC5e registry: the four tools are published with Pi's definitions" {
    try requireWindows();
    const a = std.testing.allocator;
    const names = [_][]const u8{ "read", "bash", "edit", "write", "grep", "find", "ls", "powershell" };
    var rt = builtin_tools.Runtime.init(.{ .alloc = a, .pi = .{ .order = &names } });
    defer rt.deinit();
    const reg = rt.registry();
    for (names) |name| try std.testing.expect(reg.byName(name) != null);
    try std.testing.expectEqualStrings("powershell", reg.byName("powershell").?.name);
    try std.testing.expect(reg.byName("powershell").?.spec.pi_args);
    try std.testing.expectEqualStrings("Execute a PowerShell command in the current working directory. Returns stdout and stderr. Output is truncated to last 2000 lines or 50KB (whichever is hit first). If truncated, full output is saved to a temp file. Optionally provide a timeout in seconds.", reg.byName("powershell").?.spec.desc);
    try std.testing.expectEqualStrings("Search file contents for a pattern. Returns matching lines with file paths and line numbers. Respects .gitignore. Output is truncated to 100 matches or 50KB (whichever is hit first). Long lines are truncated to 500 chars.", reg.byName("grep").?.spec.desc);
}
