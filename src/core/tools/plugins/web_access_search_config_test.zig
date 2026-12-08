//! P23 shared configuration credentials, using public fake keys and requests.
//! Pins: credential-source.ts resolveCredential; provider getApiKey functions.
const std = @import("std");
const plugin = @import("../plugin.zig");
const tools = @import("../../tools.zig");
const proc_api = @import("../pi_proc.zig");
const search = @import("web_access_search.zig");

const Entry = plugin.WindowsEnv.Entry;
const Fake = struct {
    const Bind = plugin.Http.Bind(Fake, fetch);
    http: plugin.Http = .{ .vt = &Bind.vt },
    arena: std.mem.Allocator,
    calls: usize = 0,
    auth: []const u8 = "",
    url: []const u8 = "",

    fn fetch(self: *Fake, alloc: std.mem.Allocator, req: plugin.Http.Request, _: ?*tools.CancelSrc) error{OutOfMemory}!plugin.Http.Reply {
        self.calls += 1;
        self.url = try self.arena.dupe(u8, req.url);
        for (req.headers) |h| {
            if (std.ascii.eqlIgnoreCase(h.name, "authorization") or
                std.ascii.eqlIgnoreCase(h.name, "x-api-key") or
                std.ascii.eqlIgnoreCase(h.name, "x-subscription-token") or
                std.ascii.eqlIgnoreCase(h.name, "x-api-key"))
            {
                self.auth = try self.arena.dupe(u8, h.value);
            }
        }
        return .{ .response = .{ .status = 200, .body = try alloc.dupe(u8, "{}"), .content_type = null, .final_url = null } };
    }
};

const Command = struct {
    calls: usize = 0,
    timeout_ms: ?u64 = null,
    stdout_limit: usize = 0,
    filtered: bool = false,
    code: ?i32 = 0,
    fn runner(self: *Command) proc_api.Runner {
        return .{ .ctx = self, .run_fn = run, .request_fn = request };
    }
    fn run(_: ?*anyopaque, _: std.mem.Allocator, _: []const []const u8) proc_api.RunError!proc_api.RunResult {
        return error.SpawnFailed;
    }
    fn request(context: ?*anyopaque, alloc: std.mem.Allocator, req: proc_api.Request) proc_api.RequestError!proc_api.RunResult {
        const self: *Command = @ptrCast(@alignCast(context.?));
        self.calls += 1;
        self.timeout_ms = req.timeout_ms;
        self.stdout_limit = req.stdout_limit;
        if (req.env_map) |env| {
            self.filtered = env.get("PATH") != null and env.get("PUBLIC_NOT_INHERITED") == null;
        }
        const stdout = try alloc.dupe(u8, " command-key \n");
        errdefer alloc.free(stdout);
        return .{ .stdout = stdout, .stderr = try alloc.dupe(u8, ""), .code = self.code };
    }
};

fn perform(a: std.mem.Allocator, fake: *Fake, id: []const u8, settings: []const u8, entries: []const Entry, command: ?*Command) !search.Outcome {
    var env: plugin.WindowsEnv = .{ .entries = entries };
    var fallback: Command = .{};
    const ctx: plugin.Ctx = .{ .alloc = a, .env = env.env(), .http = &fake.http, .proc = if (command) |c| c.runner() else fallback.runner() };
    var root = try std.json.parseFromSliceLeaky(std.json.Value, a, settings, .{});
    const config: search.Config = .{ .settings = &root };
    return search.search(&ctx, &config, id, "public query", .{});
}

const Key = struct { id: []const u8, config: []const u8, env: []const u8, bearer: bool = false, in_url: bool = false };
const keyed = [_]Key{
    .{ .id = "brave", .config = "braveApiKey", .env = "BRAVE_API_KEY" },
    .{ .id = "exa", .config = "exaApiKey", .env = "EXA_API_KEY" },
    .{ .id = "tavily", .config = "tavilyApiKey", .env = "TAVILY_API_KEY", .bearer = true },
    .{ .id = "perplexity", .config = "perplexityApiKey", .env = "PERPLEXITY_API_KEY", .bearer = true },
    .{ .id = "jina", .config = "jinaApiKey", .env = "JINA_API_KEY", .bearer = true },
    .{ .id = "serper", .config = "serperApiKey", .env = "SERPER_API_KEY" },
    .{ .id = "serpapi", .config = "serpapiApiKey", .env = "SERPAPI_KEY", .in_url = true },
    .{ .id = "you", .config = "youApiKey", .env = "YDC_API_KEY" },
    .{ .id = "kagi", .config = "kagiApiKey", .env = "KAGI_API_KEY", .bearer = true },
    .{ .id = "ollama", .config = "ollamaApiKey", .env = "OLLAMA_API_KEY", .bearer = true },
};

test "P23-CONFIG ten original keyed providers read configured escaped credentials" {
    for (keyed) |key| {
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        var fake: Fake = .{ .arena = a };
        const json = try std.fmt.allocPrint(a, "{{\"{s}\":\"$$config-key\"}}", .{key.config});
        const outcome = try perform(a, &fake, key.id, json, &.{}, null);
        defer outcome.deinit(a);
        try std.testing.expectEqual(@as(usize, 1), fake.calls);
        if (key.in_url) {
            try std.testing.expect(std.mem.indexOf(u8, fake.url, "api_key=%24config-key") != null);
        } else {
            try std.testing.expectEqualStrings(if (key.bearer) "Bearer $config-key" else "$config-key", fake.auth);
        }
    }
}

test "P23-CONFIG literal environment overrides literal configured source" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var fake: Fake = .{ .arena = a };
    const outcome = try perform(a, &fake, "brave", "{\"braveApiKey\":\"config-key\"}", &.{.{ .key = "BRAVE_API_KEY", .value = " env-key " }}, null);
    defer outcome.deinit(a);
    try std.testing.expectEqual(@as(usize, 1), fake.calls);
    try std.testing.expectEqualStrings("env-key", fake.auth);
}

test "P23-CONFIG dollar indirection overrides provider environment and keeps owned bytes" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var fake: Fake = .{ .arena = a };
    const outcome = try perform(a, &fake, "brave", "{\"braveApiKey\":\"$PUBLIC_KEY\"}", &.{
        .{ .key = "BRAVE_API_KEY", .value = "wrong-key" },
        .{ .key = "PUBLIC_KEY", .value = " indirect-key " },
    }, null);
    defer outcome.deinit(a);
    try std.testing.expectEqual(@as(usize, 1), fake.calls);
    try std.testing.expectEqualStrings("indirect-key", fake.auth);
}

test "P23-CONFIG shared command resolver uses bounded filtered request" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var fake: Fake = .{ .arena = a };
    var command: Command = .{};
    const outcome = try perform(a, &fake, "brave", "{\"braveApiKey\":\"!public-command\"}", &.{
        .{ .key = "BRAVE_API_KEY", .value = "wrong-key" },
        .{ .key = "PATH", .value = "/public-bin" },
        .{ .key = "PUBLIC_NOT_INHERITED", .value = "private" },
    }, &command);
    defer outcome.deinit(a);
    try std.testing.expectEqual(@as(usize, 1), command.calls);
    try std.testing.expectEqual(@as(?u64, 5000), command.timeout_ms);
    try std.testing.expectEqual(@as(usize, 16385), command.stdout_limit);
    try std.testing.expect(command.filtered);
    try std.testing.expectEqualStrings("command-key", fake.auth);
}

test "P23-CONFIG command failure is credential failure before HTTP" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var fake: Fake = .{ .arena = a };
    var command: Command = .{ .code = 7 };
    const outcome = try perform(a, &fake, "brave", "{\"braveApiKey\":\"!public-command\"}", &.{.{ .key = "BRAVE_API_KEY", .value = "wrong-key" }}, &command);
    defer outcome.deinit(a);
    try std.testing.expectEqual(@as(usize, 0), fake.calls);
    try std.testing.expectEqual(@as(usize, 1), command.calls);
    switch (outcome) {
        .failed => |f| {
            try std.testing.expectEqual(search.Failure.Kind.credential, f.kind);
            try std.testing.expectEqualStrings("Brave credential resolution failed: command-failed", f.message);
        },
        .ok => return error.TestExpectedError,
    }
}

test "P23-CONFIG plain environment credential remains supported" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var fake: Fake = .{ .arena = a };
    const outcome = try perform(a, &fake, "brave", "{}", &.{.{ .key = "BRAVE_API_KEY", .value = "public-key" }}, null);
    defer outcome.deinit(a);
    try std.testing.expectEqual(@as(usize, 1), fake.calls);
    try std.testing.expectEqualStrings("public-key", fake.auth);
}

