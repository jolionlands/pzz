//! Page answer payloads and boundary order from actual pinned page-query.ts.
const std = @import("std");
const iog = @import("iog");
const oh = @import("ohsnap"){};
const plugin = @import("../plugin.zig");
const access_mod = @import("../model_access.zig");
const providers = @import("../../providers.zig");
const tools = @import("../../tools.zig");
const query = @import("web_access_page_query.zig");
const uni = @import("web_access_unicode.zig");
const pj = @import("../../session/pi_json.zig");
const A = std.mem.Allocator;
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
fn truth(value: Value) bool {
    return value == .bool and value.bool;
}
fn uint(value: Value) u32 {
    return switch (value) {
        .integer => |n| @intCast(n),
        .number_string => |n| std.fmt.parseInt(u32, n, 10) catch 0,
        else => 0,
    };
}
fn models(a: A, values: Value) ![]access_mod.ModelInfo {
    const out = try a.alloc(access_mod.ModelInfo, array(values).len);
    for (out, array(values)) |*m, v| m.* = try model(a, v);
    return out;
}
fn model(a: A, value: Value) !access_mod.ModelInfo {
    const input = try a.alloc([]const u8, array(get(value, "input")).len);
    for (input, array(get(value, "input"))) |*out, v| out.* = text(v);
    return .{ .provider = text(get(value, "provider")), .id = text(get(value, "id")), .api = text(get(value, "api")), .base_url = if (get(value, "baseUrl") == .string) text(get(value, "baseUrl")) else null, .input = input, .context_window = uint(get(value, "contextWindow")) };
}
const Trace = struct {
    kind: []const u8,
    provider: ?[]const u8 = null,
    id: ?[]const u8 = null,
    model: ?[]const u8 = null,
    systemPrompt: ?uni.JsonString = null,
    prompt: ?uni.JsonString = null,
    maxTokens: ?u32 = null,
    headers: ?Value = null,
    aborted: ?bool = null,
};
const Public = struct {
    a: A,
    input: Value,
    current_model: ?access_mod.ModelInfo,
    trace: std.ArrayList(Trace) = .empty,
    aborted: bool = false,
    cancel_src: tools.CancelSrc = .{ .vt = &tools.CancelSrc.Bind(Public, canceled).vt },
    fn canceled(self: *Public) bool {
        return self.aborted;
    }
    fn access(self: *Public, catalog: []const access_mod.ModelInfo) access_mod.Access {
        return .{ .models = catalog, .context = self, .current_fn = current, .auth_fn = auth, .complete_fn = complete };
    }
    fn current(raw: ?*anyopaque) ?access_mod.ModelInfo {
        const self: *Public = @ptrCast(@alignCast(raw.?));
        return self.current_model;
    }
    fn auth(raw: ?*anyopaque, _: A, m: access_mod.ModelInfo) !access_mod.Auth {
        const self: *Public = @ptrCast(@alignCast(raw.?));
        try self.trace.append(self.a, .{ .kind = "auth", .provider = m.provider, .id = m.id });
        if (truth(get(self.input, "abortAfterAuth"))) self.aborted = true;
        const v = get(self.input, "auth");
        return .{ .ok = if (v == .null) true else truth(get(v, "ok")), .api_key = if (v == .null) "public-fixture" else if (get(v, "apiKey") == .string) text(get(v, "apiKey")) else null };
    }
    fn complete(raw: ?*anyopaque, a: A, req: access_mod.CompletionRequest) !access_mod.CompletionResult {
        const self: *Public = @ptrCast(@alignCast(raw.?));
        try std.testing.expectEqual(@as(usize, 2), req.msgs.len);
        try std.testing.expectEqual(providers.Role.system, req.msgs[0].role);
        try std.testing.expectEqual(providers.Role.user, req.msgs[1].role);
        try std.testing.expect(req.abort_slot != null and req.cancel != null and req.timeout_ms == null);
        var headers: std.json.ObjectMap = .empty;
        try headers.put(self.a, "x-public", .{ .string = "fixture" });
        try headers.put(self.a, "x-opencode-client", .{ .string = "before" });
        for (req.headers) |h| try headers.put(self.a, h.name, .{ .string = h.value });
        try self.trace.append(self.a, .{ .kind = "complete", .model = try std.fmt.allocPrint(self.a, "{s}/{s}", .{ req.model.provider, req.model.id }), .systemPrompt = .{ .wtf8 = req.msgs[0].parts[0].text }, .prompt = .{ .wtf8 = try self.a.dupe(u8, req.msgs[1].parts[0].text) }, .maxTokens = req.opts.max_out, .headers = .{ .object = headers }, .aborted = req.cancel.?.isCanceled() });
        if (get(self.input, "completeError") == .string) return error.PublicCompletionException;
        const response = get(self.input, "response");
        const stop = text(get(response, "stopReason"));
        const blocks = try a.alloc(access_mod.CompletionPart, array(get(response, "content")).len);
        var done: usize = 0;
        errdefer {
            for (blocks[0..done]) |b| switch (b) {
                .text => |v| a.free(v),
                .other => {},
            };
            a.free(blocks);
        }
        for (blocks, array(get(response, "content"))) |*out, v| {
            out.* = if (get(v, "text") == .string) .{ .text = try a.dupe(u8, text(get(v, "text"))) } else .{ .other = {} };
            done += 1;
        }
        return .{ .content = blocks, .stop_reason = if (std.mem.eql(u8, stop, "aborted")) .canceled else if (std.mem.eql(u8, stop, "error")) .err else .done, .error_text = if (get(response, "errorMessage") == .string) try a.dupe(u8, text(get(response, "errorMessage"))) else null };
    }
};
fn fixture(a: A, name: []const u8) !Value {
    const all = try pj.parseLeaky(a, @embedFile("web_access_page_query_fixtures.json"), .{});
    for (all.array.items) |v| if (std.mem.eql(u8, text(get(v, "name")), name)) return v;
    return error.MissingPublicFixture;
}
fn runCase(a: A, name: []const u8) ![]u8 {
    const f = try fixture(a, name);
    const input = get(f, "input");
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try iog.realpathAlloc(a, tmp.dir, ".");
    if (get(input, "configRaw") == .string) try iog.writeFile(tmp.dir, "web-search.json", text(get(input, "configRaw"))) else if (get(input, "config") != .null) try iog.writeFile(tmp.dir, "web-search.json", try std.json.Stringify.valueAlloc(a, get(input, "config"), .{}));
    var env: plugin.WindowsEnv = .{ .entries = &.{ .{ .key = "PI_CODING_AGENT_DIR", .value = root }, .{ .key = "HOME", .value = root } } };
    var public: Public = .{ .a = a, .input = input, .current_model = if (get(input, "current") == .object) try model(a, get(input, "current")) else null, .aborted = truth(get(input, "aborted")) };
    const access = public.access(try models(a, get(input, "models")));
    const scopes = try a.alloc(query.ModelRef, array(get(input, "scope")).len);
    for (scopes, array(get(input, "scope"))) |*s, v| s.* = .{ .provider = text(get(v, "provider")), .id = text(get(v, "id")) };
    const ctx: plugin.Ctx = .{ .alloc = a, .env = env.env(), .models = &access, .cancel = &public.cancel_src };
    const in = get(input, "input");
    const result = try query.answerFromPage(&ctx, .{ .question = text(get(in, "question")), .page_text = text(get(in, "pageText")), .source_url = text(get(in, "sourceUrl")), .model = if (get(in, "model") == .string) text(get(in, "model")) else null }, .{ .session_id = if (get(input, "sessionId") == .string) text(get(input, "sessionId")) else null, .scoped_models = scopes, .available_models = try models(a, get(input, "available")) });
    defer result.deinit(a);
    if (result == .ok) {
        const answer = result.ok;
        return std.json.Stringify.valueAlloc(a, .{ .result = .{ .answer = .{ .text = uni.JsonString{ .wtf8 = answer.text }, .model = uni.JsonString{ .wtf8 = answer.model }, .inputChars = answer.input_chars, .originalInputChars = answer.original_input_chars, .truncated = answer.truncated } }, .trace = public.trace.items }, .{ .emit_null_optional_fields = false });
    }
    // The source builds this path with Node's `path.join`
    // (`utils.ts:getWebSearchConfigPath`), so the fixture's placeholder directory is joined the
    // way the host joins a directory and a file: the separator is the platform's, and the
    // normalized text uses the fixture's `/`.
    const root_with_sep = try std.fmt.allocPrint(a, "{s}{c}", .{ root, std.fs.path.sep });
    const placeholder_with_sep = try std.fmt.allocPrint(a, "{s}{c}", .{ "/public-fixture-profile", '/' });
    const relative = try std.mem.replaceOwned(u8, a, result.failed, root_with_sep, placeholder_with_sep);
    const normalized = try std.mem.replaceOwned(u8, a, relative, root, "/public-fixture-profile");
    return std.json.Stringify.valueAlloc(a, .{ .result = .{ .thrown = uni.JsonString{ .wtf8 = normalized } }, .trace = public.trace.items }, .{ .emit_null_optional_fields = false });
}
fn expectCase(name: []const u8) !void {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const actual = try runCase(a, name);
    const expected = text(get(try fixture(a, name), "expected"));
    try oh.snap(@src(), try std.fmt.allocPrint(a, "[]u8\n  \"{s}\"", .{expected})).expectEqual(actual);
}
test "P23-PAGE current" {
    try expectCase("current");
}
test "P23-PAGE blocks trim" {
    try expectCase("blocks_trim");
}
test "P23-PAGE override bypasses invalid config" {
    try expectCase("override_bypasses_bad_config");
}
test "P23-PAGE direct available selector wins" {
    try expectCase("selector_available_direct");
}
test "P23-PAGE first available router wins" {
    try expectCase("selector_router_order");
}
test "P23-PAGE registry fallback" {
    try expectCase("selector_registry_fallback");
}
test "P23-PAGE missing selector" {
    try expectCase("selector_missing");
}
test "P23-PAGE invalid selector" {
    try expectCase("invalid_selector");
}
test "P23-PAGE no current model" {
    try expectCase("current_absent");
}
test "P23-PAGE text input required" {
    try expectCase("text_input_required");
}
test "P23-PAGE scoped model rejected" {
    try expectCase("scope_rejected");
}
test "P23-PAGE exact scoped model accepted" {
    try expectCase("scope_accepts_exact");
}
test "P23-PAGE configured selector trims JS spaces" {
    try expectCase("configured");
}
test "P23-PAGE partial config" {
    try expectCase("config_partial");
}
test "P23-PAGE invalid config provider" {
    try expectCase("config_bad_provider");
}
test "P23-PAGE invalid config model" {
    try expectCase("config_bad_model");
}
test "P23-PAGE missing configured model" {
    try expectCase("config_missing_model");
}
test "P23-PAGE unavailable auth" {
    try expectCase("auth_unavailable");
}
test "P23-PAGE empty auth" {
    try expectCase("auth_empty");
}
test "P23-PAGE auth precedes cancel" {
    try expectCase("auth_before_cancel");
}
test "P23-PAGE pre-cancel" {
    try expectCase("aborted");
}
test "P23-PAGE abort during auth" {
    try expectCase("abort_during_auth");
}
test "P23-PAGE aborted response" {
    try expectCase("response_aborted");
}
test "P23-PAGE error response" {
    try expectCase("response_error");
}
test "P23-PAGE default response error" {
    try expectCase("response_error_default");
}
test "P23-PAGE empty response" {
    try expectCase("response_empty");
}
test "P23-PAGE completion exception" {
    try expectCase("completion_throws");
}
test "P23-PAGE UTF16 split surrogate clipping" {
    try expectCase("utf16_clip");
}
test "P23-PAGE context safety clipping" {
    try expectCase("safety_clip");
}
test "P23-PAGE OpenCode provider attribution" {
    try expectCase("session_provider");
}
test "P23-PAGE OpenCode host attribution" {
    try expectCase("session_host");
}
test "P23-PAGE other host has no attribution" {
    try expectCase("session_other_host");
}

const Tiny = struct {
    auth_calls: usize = 0,
    fail_response: bool = false,
    const info: access_mod.ModelInfo = .{ .provider = "public", .id = "text", .api = "openai-completions", .input = &.{"text"}, .context_window = 1 };
    fn auth(raw: ?*anyopaque, a: A, _: access_mod.ModelInfo) !access_mod.Auth {
        const self: *Tiny = @ptrCast(@alignCast(raw.?));
        self.auth_calls += 1;
        return .{ .ok = true, .api_key = try a.dupe(u8, "public-fixture") };
    }
    fn complete(raw: ?*anyopaque, a: A, _: access_mod.CompletionRequest) !access_mod.CompletionResult {
        const self: *Tiny = @ptrCast(@alignCast(raw.?));
        const parts = try a.alloc(access_mod.CompletionPart, 3);
        errdefer a.free(parts);
        parts[0] = .{ .text = try a.dupe(u8, "Public") };
        errdefer a.free(parts[0].text);
        parts[1] = .{ .other = {} };
        parts[2] = .{ .text = try a.dupe(u8, " answer ") };
        errdefer a.free(parts[2].text);
        return .{ .content = parts, .stop_reason = if (self.fail_response) .err else .done, .error_text = if (self.fail_response) try a.dupe(u8, "Public provider failed") else null };
    }
    fn access(self: *Tiny) access_mod.Access {
        return .{ .context = self, .models = &.{info}, .auth_fn = auth, .complete_fn = complete };
    }
};
fn ownedAnswerOom(a: A, root: []const u8, fail_response: bool) !void {
    var public: Tiny = .{ .fail_response = fail_response };
    const access = public.access();
    var env: plugin.WindowsEnv = .{ .entries = &.{ .{ .key = "PI_CODING_AGENT_DIR", .value = root }, .{ .key = "HOME", .value = root } } };
    const ctx: plugin.Ctx = .{ .alloc = a, .env = env.env(), .models = &access };
    const result = try query.answerFromPage(&ctx, .{ .question = "Exact command?", .page_text = "AB😀Z", .source_url = "https://example.test/page" }, .{ .available_models = &.{Tiny.info}, .scoped_models = &.{.{ .provider = "public", .id = "text" }} });
    defer result.deinit(a);
    try std.testing.expectEqual(fail_response, result == .failed);
    if (result == .ok) {
        try std.testing.expectEqual(@as(usize, 3), result.ok.input_chars);
        try std.testing.expectEqual(@as(usize, 5), result.ok.original_input_chars);
    }
}
test "P23-PAGE every allocation releases successful and error answers" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try iog.writeFile(tmp.dir, "web-search.json", "{\"fetch\":{\"answerProvider\":\"public\",\"answerModel\":\"text\"}}");
    const root = try iog.realpathAlloc(std.testing.allocator, tmp.dir, ".");
    defer std.testing.allocator.free(root);
    try std.testing.checkAllAllocationFailures(std.testing.allocator, ownedAnswerOom, .{ root, false });
    try std.testing.checkAllAllocationFailures(std.testing.allocator, ownedAnswerOom, .{ root, true });
}
test "P23-PAGE unknown availability never falls back to full catalog" {
    const a = std.testing.allocator;
    var public: Tiny = .{};
    const access = public.access();
    const ctx: plugin.Ctx = .{ .alloc = a, .models = &access };
    const result = try query.answerFromPage(&ctx, .{ .question = "q", .page_text = "p", .source_url = "https://example.test", .model = "public/text" }, .{});
    defer result.deinit(a);
    try std.testing.expectEqual(@as(usize, 0), public.auth_calls);
    try oh.snap(@src(),
        \\[]u8
        \\  "Page answer model availability snapshot is unavailable"
    ).expectEqual(result.failed);
}
