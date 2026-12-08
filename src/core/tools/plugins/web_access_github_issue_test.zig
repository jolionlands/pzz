//! Exact pinned TS oracle outputs with public process/HTTP fixtures only.
const std = @import("std");
const oh = @import("ohsnap"){};
const iog = @import("iog");
const plugin = @import("../plugin.zig");
const proc_mod = @import("../pi_proc.zig");
const tools = @import("../../tools.zig");
const github = @import("web_access_github.zig");
const issue = @import("web_access_github_issue.zig");
const uni = @import("web_access_unicode.zig");
const fetch = @import("web_access_fetch.zig");
const Allocator = std.mem.Allocator;
const Value = std.json.Value;
fn get(value: Value, key: []const u8) Value {
    return if (value == .object) value.object.get(key) orelse .null else .null;
}
fn text(value: Value) []const u8 {
    return if (value == .string) value.string else "";
}
fn array(value: Value) []const Value {
    return if (value == .array) value.array.items else &.{};
}
fn case(a: Allocator, name: []const u8) !Value {
    const all = try std.json.parseFromSliceLeaky(Value, a, @embedFile("web_access_github_issue_fixtures.json"), .{});
    for (all.array.items) |entry| if (std.mem.eql(u8, text(get(entry, "name")), name)) return entry;
    return error.MissingPublicFixture;
}
const Public = struct {
    input: Value,
    proc_calls: usize = 0,
    http_calls: usize = 0,
    policy_ok: bool = true,
    cancel_requested: bool = false,
    cancel_src: tools.CancelSrc = .{ .vt = &tools.CancelSrc.Bind(Public, canceled).vt },
    http: plugin.Http = .{ .vt = &plugin.Http.Bind(Public, requestHttp).vt },
    fn canceled(self: *Public) bool {
        return self.cancel_requested;
    }
    fn runner(self: *Public) proc_mod.Runner {
        return .{ .ctx = self, .run_fn = forbidden, .request_fn = requestProc };
    }
    fn forbidden(_: ?*anyopaque, _: Allocator, _: []const []const u8) proc_mod.RunError!proc_mod.RunResult {
        return error.SpawnFailed;
    }
    fn result(a: Allocator, stdout: []const u8, stderr: []const u8, code: i32) proc_mod.RequestError!proc_mod.RunResult {
        const out = try a.dupe(u8, stdout);
        errdefer a.free(out);
        return .{ .stdout = out, .stderr = try a.dupe(u8, stderr), .code = code };
    }
    fn requestProc(raw: ?*anyopaque, a: Allocator, req: proc_mod.Request) proc_mod.RequestError!proc_mod.RunResult {
        const self: *Public = @ptrCast(@alignCast(raw.?));
        const commands = array(get(self.input, "commands"));
        const index = self.proc_calls;
        self.proc_calls += 1;
        if (index >= commands.len) {
            self.policy_ok = false;
            return result(a, "", "", 97);
        }
        const entry = commands[index];
        const after = get(self.input, "abortAfterCommand");
        if (after == .integer and after.integer == self.proc_calls) self.cancel_requested = true;
        const expected = array(get(entry, "argv"));
        if (expected.len != req.argv.len) self.policy_ok = false else {
            for (expected, req.argv) |want, got| if (!std.mem.eql(u8, text(want), got)) {
                self.policy_ok = false;
            };
        }
        const version = req.argv.len == 2 and std.mem.eql(u8, req.argv[1], "--version");
        if (version) self.policy_ok = self.policy_ok and req.timeout_ms == 5000 else {
            self.policy_ok = self.policy_ok and req.timeout_ms != null and req.timeout_ms.? >= 1 and req.timeout_ms.? <= 10_000 and req.stdout_limit == 10 * 1024 * 1024 and req.stderr_limit == 10 * 1024 * 1024;
            const env = req.env_map;
            self.policy_ok = self.policy_ok and env != null;
            if (env) |map| self.policy_ok = self.policy_ok and std.mem.eql(u8, map.get("GH_PROMPT_DISABLED") orelse "", "1") and std.mem.eql(u8, map.get("GIT_TERMINAL_PROMPT") orelse "", "0") and std.mem.eql(u8, map.get("PUBLIC_GH_FIXTURE") orelse "", "retained");
        }
        return result(a, text(get(entry, "stdout")), text(get(entry, "stderr")), if (get(entry, "ok") == .bool and !get(entry, "ok").bool) 1 else 0);
    }
    fn requestHttp(self: *Public, a: Allocator, req: plugin.Http.Request, _: ?*tools.CancelSrc) error{OutOfMemory}!plugin.Http.Reply {
        const responses = array(get(self.input, "http"));
        const index = self.http_calls;
        self.http_calls += 1;
        if (index >= responses.len) {
            self.policy_ok = false;
            return .{ .failed = .{ .phase = .fetch, .message = try a.dupe(u8, "Unexpected public fixture request") } };
        }
        const entry = responses[index];
        self.policy_ok = self.policy_ok and std.mem.eql(u8, req.url, text(get(entry, "url"))) and req.method == .get;
        var accept = false;
        var agent = false;
        for (req.headers) |header| {
            if (std.ascii.eqlIgnoreCase(header.name, "Accept")) accept = std.mem.eql(u8, header.value, "application/vnd.github+json");
            if (std.ascii.eqlIgnoreCase(header.name, "User-Agent")) agent = std.mem.eql(u8, header.value, "pi-web-access");
        }
        self.policy_ok = self.policy_ok and accept and agent;
        const failure = get(entry, "error");
        if (failure == .string) return .{ .failed = .{ .phase = .fetch, .message = try a.dupe(u8, failure.string) } };
        const status = get(entry, "status");
        const headers = get(entry, "headers");
        var owned_headers: std.ArrayList(plugin.Http.ResponseHeader) = .empty;
        if (headers == .object) {
            var it = headers.object.iterator();
            while (it.next()) |field| {
                const name = try a.dupe(u8, field.key_ptr.*);
                errdefer a.free(name);
                const value = try a.dupe(u8, text(field.value_ptr.*));
                errdefer a.free(value);
                try owned_headers.append(a, .{ .name = name, .value = value });
            }
        }
        const body = get(entry, "body");
        return .{ .response = .{ .status = if (status == .integer) @intCast(status.integer) else 200, .final_url = null, .content_type = null, .headers = try owned_headers.toOwnedSlice(a), .body = if (body == .string) try a.dupe(u8, body.string) else try std.json.Stringify.valueAlloc(a, body, .{}) } };
    }
};
fn wire(a: Allocator, url: []const u8, result: issue.Result) ![]u8 {
    const title: uni.JsonString = .{ .wtf8 = result.title };
    const content: uni.JsonString = .{ .wtf8 = result.content };
    const message: ?uni.JsonString = if (result.message) |m| .{ .wtf8 = m } else null;
    if (result.status != 0) return std.json.Stringify.valueAlloc(a, .{ .url = url, .title = title, .content = content, .@"error" = message, .status = result.status }, .{});
    return std.json.Stringify.valueAlloc(a, .{ .url = url, .title = title, .content = content, .@"error" = message }, .{});
}
fn projectedException(a: Allocator, err: anyerror) ![]u8 {
    if (err == error.CannotConvertToPrimitive) return std.json.Stringify.valueAlloc(a, .{ .thrown = "Cannot convert object to primitive value" }, .{});
    return err;
}
fn runCase(a: Allocator, name: []const u8) ![]u8 {
    const fixture = try case(a, name);
    const input = get(fixture, "input");
    const mode = text(get(input, "mode"));
    if (std.mem.eql(u8, mode, "parse")) {
        var parsed: std.ArrayList(?issue.Info) = .empty;
        for (array(get(input, "urls"))) |url| try parsed.append(a, try issue.parse(a, text(url)));
        return std.json.Stringify.valueAlloc(a, parsed.items, .{ .emit_null_optional_fields = false });
    }
    if (std.mem.eql(u8, mode, "render")) {
        const data = get(input, "data");
        const info: issue.Info = .{ .owner = text(get(data, "owner")), .repo = text(get(data, "repo")), .number = @intCast(get(data, "number").integer), .kind = if (std.mem.eql(u8, text(get(data, "kind")), "pull")) .pull else .issue, .anchor = if (get(data, "anchor") == .string) get(data, "anchor").string else null };
        const result = issue.render(a, .{ .url = text(get(data, "url")), .info = info, .view = get(data, "view"), .threads = array(get(data, "reviewThreads")) }) catch |err| return projectedException(a, err);
        return wire(a, text(get(data, "url")), result);
    }
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try iog.realpathAlloc(a, tmp.dir, ".");
    const cfg = get(input, "config");
    if (cfg != .null) try iog.writeFile(tmp.dir, "web-search.json", try std.json.Stringify.valueAlloc(a, cfg, .{}));
    var env: plugin.WindowsEnv = .{ .entries = &.{ .{ .key = "PI_CODING_AGENT_DIR", .value = root }, .{ .key = "HOME", .value = root }, .{ .key = "PUBLIC_GH_FIXTURE", .value = "retained" } } };
    var public: Public = .{ .input = input, .cancel_requested = get(input, "aborted") == .bool and get(input, "aborted").bool };
    const ctx: plugin.Ctx = .{ .alloc = a, .env = env.env(), .proc = public.runner(), .http = &public.http, .cancel = &public.cancel_src };
    var cache: github.Cache = .{};
    defer cache.deinit(a);
    const url = text(get(input, "url"));
    const outcome = issue.extract(&ctx, a, url, &cache) catch |err| return projectedException(a, err);
    try std.testing.expect(public.policy_ok);
    try std.testing.expectEqual(array(get(input, "commands")).len, public.proc_calls);
    try std.testing.expectEqual(array(get(input, "http")).len, public.http_calls);
    if (outcome == .skipped) return a.dupe(u8, "null");
    if (std.mem.eql(u8, mode, "config_error")) {
        const actual = outcome.page.message orelse return error.MissingConfigError;
        // Pi builds this path with Node's `path.join` (`utils.ts:getWebSearchConfigPath`), which
        // spells the separator the way the host does, so the expectation is joined the same way.
        const expected_path = try std.fs.path.join(a, &.{ root, "web-search.json" });
        try std.testing.expectEqualStrings(try std.fmt.allocPrint(a, "githubPrIssue in {s} must be an object", .{expected_path}), actual);
        // The native tool reports source exceptions through its Page error field.
        return std.json.Stringify.valueAlloc(a, .{ .thrown = "githubPrIssue in /public-fixture-profile/web-search.json must be an object" }, .{});
    }
    return wire(a, url, outcome.page);
}
fn expectCase(name: []const u8) !void {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const actual = try runCase(a, name);
    const expected = text(get(try case(a, name), "expected"));
    try oh.snap(@src(), std.mem.trimEnd(u8, expected, "\n")).expectEqual(actual);
}
test "P23-GHI URL routes and validated anchors match pinned parser" {
    try expectCase("parse");
}
test "P23-GHI issue document renders metadata comments and linked PR" {
    try expectCase("render_issue");
}
test "P23-GHI pull document renders latest review checks files and commits" {
    try expectCase("render_pull");
}
test "P23-GHI UTF16 truncation retains appendix and split surrogate" {
    try expectCase("render_utf16");
}
test "P23-GHI full document cap matches pinned source" {
    try expectCase("render_cap");
}
test "P23-GHI gh issue view uses inherited environment and bounded request" {
    try expectCase("cli_issue");
}
test "P23-GHI old gh JSON fields retry with availability notes" {
    try expectCase("cli_retry");
}
test "P23-GHI disabled config avoids all commands and HTTP" {
    try expectCase("config_disabled");
}
test "P23-GHI REST issue fetch includes validated anchor outside first page" {
    try expectCase("rest_issue_anchor");
}
test "P23-GHI foreign issue anchor cannot inject unrelated comment" {
    try expectCase("rest_foreign_anchor");
}
test "P23-GHI REST rate limit retains reset headers and actionable error" {
    try expectCase("rest_rate");
}
test "P23-GHI review pagination bounded at three pages still fetches requested anchor" {
    try expectCase("cli_threads_bounded");
}

test "P23-GHI REST pull fetch preserves availability counts files and forced review anchor" {
    try expectCase("rest_pull_anchor");
}
test "P23-GHI cancellation before availability has no side effects" {
    try expectCase("aborted");
}
test "P23-GHI cancellation after view discards partial success" {
    try expectCase("abort_cli");
}
test "P23-GHI nonboolean enabled config retains source default" {
    try expectCase("config_nonboolean");
}
test "P23-GHI malformed config type preserves source failure" {
    try expectCase("config_error");
}
test "P23-GHI REST network failure remains a structured error" {
    try expectCase("rest_error");
}
fn allocationCase(a: Allocator, name: []const u8) !void {
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    _ = try runCase(arena.allocator(), name);
}
test "P23-GHI CLI extraction propagates allocation failures without leaks" {
    try std.testing.checkAllAllocationFailures(std.testing.allocator, allocationCase, .{"cli_issue"});
}
test "P23-GHI REST extraction propagates allocation failures without leaks" {
    try std.testing.checkAllAllocationFailures(std.testing.allocator, allocationCase, .{"rest_pull_anchor"});
}
test "P23-GHI readable fetch dispatches issue before repository extraction" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const fixture = try case(a, "cli_issue");
    const input = get(fixture, "input");
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try iog.realpathAlloc(a, tmp.dir, ".");
    var env: plugin.WindowsEnv = .{ .entries = &.{ .{ .key = "PI_CODING_AGENT_DIR", .value = root }, .{ .key = "HOME", .value = root }, .{ .key = "PUBLIC_GH_FIXTURE", .value = "retained" } } };
    var public: Public = .{ .input = input };
    const ctx: plugin.Ctx = .{ .alloc = a, .env = env.env(), .proc = public.runner(), .http = &public.http };
    const url = text(get(input, "url"));
    const page = try fetch.extract(&ctx, std.testing.allocator, url, .{});
    defer page.deinit(std.testing.allocator);
    try std.testing.expect(public.policy_ok);
    try std.testing.expectEqual(@as(usize, 2), public.proc_calls);
    try std.testing.expectEqual(@as(usize, 0), public.http_calls);
    const actual = try wire(a, url, .{ .title = page.title, .content = page.content, .message = page.@"error" });
    try oh.snap(@src(), std.mem.trimEnd(u8, text(get(fixture, "expected")), "\n")).expectEqual(actual);
}
const Raw = struct {
    calls: usize = 0,
    http: plugin.Http = .{ .vt = &plugin.Http.Bind(Raw, request).vt },
    fn request(self: *Raw, a: Allocator, req: plugin.Http.Request, _: ?*tools.CancelSrc) error{OutOfMemory}!plugin.Http.Reply {
        self.calls += 1;
        const allowed = req.head_policy.?.check(req.head_policy.?.context, .{ .status = 200, .status_text = "OK", .content_type = "text/plain", .content_length = 18 });
        std.debug.assert(allowed == .read);
        return .{ .response = .{ .status = 200, .final_url = null, .content_type = try a.dupe(u8, "text/plain"), .body = try a.dupe(u8, "raw <b>GitHub</b>\n") } };
    }
};
test "P23-GHI raw issue URL bypasses gh and returns exact direct body" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const root = try iog.realpathAlloc(a, tmp.dir, ".");
    var env: plugin.WindowsEnv = .{ .entries = &.{ .{ .key = "PI_CODING_AGENT_DIR", .value = root }, .{ .key = "HOME", .value = root } } };
    const empty = try std.json.parseFromSliceLeaky(Value, a, "{}", .{});
    var public: Public = .{ .input = empty };
    var raw: Raw = .{};
    const ctx: plugin.Ctx = .{ .alloc = a, .env = env.env(), .proc = public.runner(), .http = &raw.http };
    const page = try fetch.extract(&ctx, std.testing.allocator, "https://github.com/public/repo/issues/7", .{ .mode = .raw });
    defer page.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(usize, 0), public.proc_calls);
    try std.testing.expectEqual(@as(usize, 1), raw.calls);
    try oh.snap(@src(),
        \\[]u8
        \\  "raw <b>GitHub</b>
        \\"
    ).expectEqual(page.content);
}
test "P23-GHI CLI JSON preserves escaped lone UTF16 surrogates" {
    try expectCase("cli_lone");
}
test "P23-GHI REST JSON preserves escaped lone UTF16 surrogates" {
    try expectCase("rest_lone");
}

test "P23-GHI-ID renderer retains source primitive-conversion exception" {
    try expectCase("render_coercion");
}
test "P23-GHI-ID CLI result retains source primitive-conversion exception" {
    try expectCase("cli_coercion");
}
test "P23-GHI-ID REST anchored ID conversion keeps source structured error" {
    try expectCase("rest_anchor_coercion");
}
test "P23-GHI-ID ordinary object array boolean and zero IDs keep String semantics" {
    try expectCase("render_id_shapes");
}
const CoercionHttp = struct {
    public: *Public,
    direct_calls: usize = 0,
    http: plugin.Http = .{ .vt = &plugin.Http.Bind(CoercionHttp, request).vt },
    fn request(self: *CoercionHttp, a: Allocator, req: plugin.Http.Request, cancel: ?*tools.CancelSrc) error{OutOfMemory}!plugin.Http.Reply {
        if (std.mem.startsWith(u8, req.url, "https://api.github.com/")) return self.public.requestHttp(a, req, cancel);
        self.direct_calls += 1;
        std.debug.assert(std.mem.eql(u8, req.url, "https://github.com/public/repo/issues/7"));
        const action = req.head_policy.?.check(req.head_policy.?.context, .{ .status = 200, .status_text = "OK", .content_type = "text/plain", .content_length = 20 });
        std.debug.assert(action == .read);
        return .{ .response = .{ .status = 200, .final_url = null, .content_type = try a.dupe(u8, "text/plain"), .body = try a.dupe(u8, "public HTTP fallback") } };
    }
};
test "P23-GHI-ID source caller continues direct HTTP after CLI renderer TypeError" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const input = get(try case(a, "cli_coercion"), "input");
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try iog.realpathAlloc(a, tmp.dir, ".");
    var env: plugin.WindowsEnv = .{ .entries = &.{ .{ .key = "PI_CODING_AGENT_DIR", .value = home }, .{ .key = "HOME", .value = home }, .{ .key = "PUBLIC_GH_FIXTURE", .value = "retained" } } };
    var public: Public = .{ .input = input };
    var transport: CoercionHttp = .{ .public = &public };
    const ctx: plugin.Ctx = .{ .alloc = a, .env = env.env(), .proc = public.runner(), .http = &transport.http };
    const page = try fetch.extract(&ctx, std.testing.allocator, text(get(input, "url")), .{});
    defer page.deinit(std.testing.allocator);
    try std.testing.expect(public.policy_ok);
    try std.testing.expectEqual(@as(usize, 2), public.proc_calls);
    try std.testing.expectEqual(@as(usize, 0), public.http_calls);
    try std.testing.expectEqual(@as(usize, 1), transport.direct_calls);
    try oh.snap(@src(),
        \\[]u8
        \\  "public HTTP fallback"
    ).expectEqual(page.content);
}

test "P23-GHI-ID REST renderer exception escapes the fallback catch" {
    try expectCase("rest_render_coercion");
}
