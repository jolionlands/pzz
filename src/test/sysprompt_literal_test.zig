//! SYSPROMPT-LIT: `--system-prompt` and `--append-system-prompt` take either a
//! file or the text itself.
//!
//! Pi 1.4.0 decides with `existsSync(input)` (`core/resource-loader.js:100-114`,
//! `resolvePromptInput`): when it is true the file is read, and otherwise the
//! input is the prompt. `existsSync` answers false for every path error, so a
//! text that is too long for a name, holds a newline, a NUL, or characters no
//! Windows path may hold is plain text. pz's probe must say the same.
const std = @import("std");
const builtin = @import("builtin");
const iog = @import("iog");
const build_options = @import("build_options");
const pc = @import("../core/pi_context.zig");
const e2e = @import("../app/pi_provider_e2e_test.zig");
const http_mock = @import("http_mock.zig");

/// Texts that are no path on any system the suite runs on. The long ones are
/// longer than a name (255 bytes) and a path (4096 on Linux, 260 on Windows).
const long_array: [5000]u8 = @splat('a');
const long_text: []const u8 = &long_array;
const component_array: [300]u8 = @splat('b');
const newline_text = "You are terse.\nAnswer in one line.";
const reserved_text = "what? *this* <is> | \"it\"";
const nul_text = "left\x00right";

fn promptCtx() pc.Ctx {
    return .{ .fs = pc.SysFs.fs() };
}

test "SYSPROMPT-LIT a value that names no file is the prompt text, however it is spelled" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const alloc = std.testing.allocator;
    try iog.makePath(tmp.dir, "agent");
    try iog.makePath(tmp.dir, "proj");
    const agent = try iog.realpathAlloc(alloc, tmp.dir, "agent");
    defer alloc.free(agent);
    const cwd = try iog.realpathAlloc(alloc, tmp.dir, "proj");
    defer alloc.free(cwd);

    // One name of 300 bytes, then a second component.
    const slashed_text = try std.mem.concat(alloc, u8, &.{ &component_array, "/c" });
    defer alloc.free(slashed_text);
    for ([_][]const u8{ long_text, slashed_text, newline_text, reserved_text, nul_text }) |text| {
        var prompts = try pc.resolvePrompts(alloc, promptCtx(), cwd, agent, .{ .system_prompt = text });
        defer prompts.deinit();
        try std.testing.expectEqualStrings(text, prompts.custom_prompt.?);

        var appended = try pc.resolvePrompts(alloc, promptCtx(), cwd, agent, .{ .append_system_prompts = &.{ text, "second" } });
        defer appended.deinit();
        const want = try std.fmt.allocPrint(alloc, "{s}\n\nsecond", .{text});
        defer alloc.free(want);
        try std.testing.expectEqualStrings(want, appended.append_system_prompt.?);
    }
}

test "SYSPROMPT-LIT a value that names an existing file is the file's text" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const alloc = std.testing.allocator;
    try iog.makePath(tmp.dir, "agent");
    try iog.makePath(tmp.dir, "proj");
    try iog.writeFile(tmp.dir, "proj/prompt.md", "\xEF\xBB\xBFFrom the file.\n");
    const agent = try iog.realpathAlloc(alloc, tmp.dir, "agent");
    defer alloc.free(agent);
    const cwd = try iog.realpathAlloc(alloc, tmp.dir, "proj");
    defer alloc.free(cwd);
    const path = try std.fs.path.join(alloc, &.{ cwd, "prompt.md" });
    defer alloc.free(path);

    var prompts = try pc.resolvePrompts(alloc, promptCtx(), cwd, agent, .{ .system_prompt = path, .append_system_prompts = &.{path} });
    defer prompts.deinit();
    try std.testing.expectEqualStrings("From the file.\n", prompts.custom_prompt.?);
    try std.testing.expectEqualStrings("From the file.\n", prompts.append_system_prompt.?);
}

test "SYSPROMPT-LIT the run's binary sends a long literal system prompt and does not panic" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var profile = try e2e.Profile.init(alloc, &tmp);
    defer profile.deinit();
    try profile.writeSettings("{\"defaultProvider\":\"anthropic\",\"defaultModel\":\"claude-sonnet-4-5\"}");
    try profile.writeAuth("{\"anthropic\":{\"type\":\"api_key\",\"key\":\"sk-ant-fake\"}}");
    const resps = [_]http_mock.Response{.{
        .status = "200 OK",
        .headers = &.{ "Content-Type: text/event-stream", "Connection: close" },
        .body = e2e.anthropic_sse,
    }};
    var server = try http_mock.Server.initSeqOwned(alloc, &resps);
    defer server.deinit();
    const url = try server.urlAlloc(alloc, "");
    defer alloc.free(url);
    const models = try e2e.patchEndpoint(alloc, "anthropic", url);
    defer alloc.free(models);
    try profile.writeModels(models);

    const thread = try server.spawn();
    // 300 bytes without a separator is shorter than a path and longer than a name:
    // the kernel answers ENAMETOOLONG, which std treats as a bug. The long text
    // is longer than a path, and the last is spelled with characters no Windows
    // path may hold.
    var run = try profile.run(&.{ "-p", "--system-prompt", &component_array, "--append-system-prompt", long_text, "--append-system-prompt", reserved_text, "say hi" });
    defer run.deinit(alloc);
    try server.join(thread);

    try std.testing.expectEqualStrings("", run.stderr);
    try std.testing.expectEqual(@as(u8, 0), run.code);
    try std.testing.expect(std.mem.indexOf(u8, run.stdout, "pong") != null);
    try std.testing.expectEqual(@as(usize, 1), server.requestCount());
    // The request carries the literals as the system prompt, whole.
    try std.testing.expect(std.mem.indexOf(u8, server.request(0), &component_array) != null);
    try std.testing.expect(std.mem.indexOf(u8, server.request(0), long_text) != null);
    try std.testing.expect(std.mem.indexOf(u8, server.request(0), "what? *this* <is> | ") != null);
}
