//! Lane HUB-CATALOG (HUBCAT): the `hub` provider of a profile that
//! loads `provider-hub.ts` is Pi's extension.
//!
//! Pi's `provider-hub.ts` never reads the `hub` entry of the profile's
//! `models.json`: it builds the provider from its own sources - the instance
//! home (`HUB_HOME`), the connection environment (`HUB_BASE_URL`,
//! `HUB_MCP_URL`, `HUB_IDENTITY`), the token (`HUB_MCP_TOKEN`,
//! `HUB_MCP_TOKEN_FILE`, else `<home>/.hub-private/mcp-token`), the
//! catalog (`<home>/config/providers.json`) and the limits
//! (`<home>/config/model_limits.json`). These tests run the real `pz` binary
//! against a profile of exactly that shape.
//!
//! No real `~/.pi`, `~/.pz` or credential is read: the profile lives under the
//! test's temporary HOME, the catalog under a temporary `HUB_HOME`, and
//! every key is synthetic.
const std = @import("std");
const builtin = @import("builtin");
const testing = std.testing;
const iog = @import("iog");
const build_options = @import("build_options");

const http_mock = @import("http_mock.zig");

/// The hub credential of the run. The stub requires exactly these bytes, so
/// the test proves the Bearer header came from `HUB_MCP_TOKEN` and never
/// from the profile's `models.json`.
const fake_token = "hubcat-fake-hub-token-0123456789";

/// The profile's static `hub` `apiKey`. Pi's extension never sends it, and
/// neither may pz.
const static_key = "hubcat-static-models-json-key-0123456789";

/// The hub's catalog: `MiniMax-M3.1-Flash` on `minimax`, `deepseek-v4.1-flash`
/// on two providers (one naming it the provider default), an excluded id, and
/// a model whose lane has no tools.
const catalog_json =
    \\{"providers":[
    \\ {"name":"minimax","models":["MiniMax-M3.1-Flash"],"models_detailed":[{"id":"MiniMax-M3.1-Flash","context_length":200000,"max_output_tokens":16000,"vision":true,"tools":true}]},
    \\ {"name":"deepseek","available_models":["deepseek-v4.1-flash","deepseek-v4-flash:0731"],"default_model":"deepseek-v4.1-flash","models_exclude":["deepseek-v4-flash:0731"],"models_detailed":[{"id":"deepseek-v4.1-flash","context_length":65536,"max_output_tokens":4096,"reasoning":true,"reasoning_levels":["high","max"]},{"id":"deepseek-v4-flash:0731","context_length":65536,"max_output_tokens":4096}]},
    \\ {"name":"deepseek-gateway","models":["deepseek-v4.1-flash","no-tools-model"],"models_detailed":[{"id":"deepseek-v4.1-flash","context_length":65536,"max_output_tokens":4096,"tools":true},{"id":"no-tools-model","context_length":32768,"max_output_tokens":2048,"tools":false}]}
    \\]}
;
const limits_json =
    \\{"schema_version":1,"fallback":{"context_length":4096,"context_window":4096,"max_output_tokens":1024,"default_output_tokens":512},"models":[],"overrides":[{"provider":"minimax","model":"MiniMax-M3.1-Flash","context_window":200000,"max_output_tokens":16000,"default_output_tokens":777},{"provider":"deepseek-gateway","model":"no-tools-model","tools":false,"default_output_tokens":123}]}
;

/// Pi's `buildModels` fallback: the ids it lists when the catalog reads as
/// nothing (`catalog.ts`). Thirteen ids, no provider.
const fallback_ids = [_][]const u8{
    "groq/compound",
    "groq/compound-mini",
    "minimaxai/minimax-m3",
    "MiniMax-M3",
    "moonshotai/kimi-k2",
    "kimi-k2.6",
    "deepseek-ai/deepseek-chat",
    "deepseek-ai/deepseek-reasoner",
    "openai/gpt-oss-120b",
    "openai/gpt-oss-20b",
    "gemini-3.1-pro-low",
    "gemini-3.8-flash-tiered",
    "gemini-3-flash",
};

/// The absolute path of the binary under test, resolved from the test
/// binary's own path (see `src/test/p09_wire_test.zig`).
fn resolveBinPath(alloc: std.mem.Allocator) ![]u8 {
    if (std.fs.path.isAbsolute(build_options.pz_bin_path)) {
        return try alloc.dupe(u8, build_options.pz_bin_path);
    }
    const exe = try iog.selfExePathAlloc(alloc);
    defer alloc.free(exe);
    var dir = std.fs.path.dirname(exe) orelse return error.TestUnexpectedResult;
    while (true) {
        const candidate = try std.fs.path.join(alloc, &.{ dir, build_options.pz_bin_path });
        if (iog.pathExistsAbsolute(candidate)) return candidate;
        alloc.free(candidate);
        const parent = std.fs.path.dirname(dir) orelse return error.TestUnexpectedResult;
        if (std.mem.eql(u8, parent, dir)) return error.TestUnexpectedResult;
        dir = parent;
    }
}

fn isRunVariable(name: []const u8) bool {
    const prefixes = [_][]const u8{ "PZ_", "PI_", "HUB_" };
    for (prefixes) |prefix| {
        if (name.len >= prefix.len and std.ascii.startsWithIgnoreCase(name, prefix)) return true;
    }
    return false;
}

const EnvPair = struct { name: []const u8, value: []const u8 };

const Fixture = struct {
    alloc: std.mem.Allocator,
    tmp: std.testing.TmpDir,
    root: []u8,
    home: []u8,
    agent: []u8,
    cwd: []u8,
    hub_home: []u8,

    fn init(alloc: std.mem.Allocator, tmp: *std.testing.TmpDir) !Fixture {
        try iog.makePath(tmp.dir, "home/.pi/agent/extensions");
        try iog.makePath(tmp.dir, "home/.pz");
        try iog.makePath(tmp.dir, "cwd");
        try iog.makePath(tmp.dir, "hub/config");
        const root = try iog.realpathAlloc(alloc, tmp.dir, ".");
        errdefer alloc.free(root);
        const home = try std.fs.path.join(alloc, &.{ root, "home" });
        errdefer alloc.free(home);
        const agent = try std.fs.path.join(alloc, &.{ home, ".pi", "agent" });
        errdefer alloc.free(agent);
        const cwd = try std.fs.path.join(alloc, &.{ root, "cwd" });
        errdefer alloc.free(cwd);
        const hub_home = try std.fs.path.join(alloc, &.{ root, "hub" });
        errdefer alloc.free(hub_home);
        return .{ .alloc = alloc, .tmp = tmp.*, .root = root, .home = home, .agent = agent, .cwd = cwd, .hub_home = hub_home };
    }

    fn deinit(self: *Fixture) void {
        self.alloc.free(self.root);
        self.alloc.free(self.home);
        self.alloc.free(self.agent);
        self.alloc.free(self.cwd);
        self.alloc.free(self.hub_home);
    }

    fn write(self: *Fixture, sub_path: []const u8, data: []const u8) !void {
        if (std.fs.path.dirname(sub_path)) |dir| try iog.makePath(self.tmp.dir, dir);
        try iog.writeFile(self.tmp.dir, sub_path, data);
    }

    /// The profile Pi builds for the owner: the extension file, a settings
    /// file that selects one of the hub's models, and a `models.json` whose
    /// `hub` entry names two unrelated static models and a fake key.
    fn writeProfile(self: *Fixture) !void {
        try self.write("home/.pi/agent/extensions/provider-hub.ts", "// the owner's extension\n");
        try self.write("home/.pi/agent/settings.json",
            \\{"defaultProvider":"hub","defaultModel":"deepseek-v4.1-flash"}
        );
        try self.write(
            "home/.pi/agent/models.json",
            "{\"providers\":{\"hub\":{\"baseUrl\":\"https://static.invalid/v1\",\"api\":\"openai-completions\",\"apiKey\":\"" ++
                static_key ++ "\",\"models\":[{\"id\":\"static-one\",\"contextWindow\":8000,\"maxTokens\":1000},{\"id\":\"static-two\",\"contextWindow\":8000,\"maxTokens\":1000}]}}}",
        );
    }

    fn writeCatalog(self: *Fixture) !void {
        try self.write("hub/config/providers.json", catalog_json);
        try self.write("hub/config/model_limits.json", limits_json);
    }

    /// Runs the real binary with this fixture's HOME, working directory and
    /// the Hub environment the extension reads. Every `PZ_`, `PI_` and
    /// `HUB_` variable of the developer's shell is removed first.
    fn run(self: *Fixture, argv: []const []const u8, extra_env: []const EnvPair) !Run {
        const out_file = try self.tmp.dir.createFile(iog.get(), "stdout.txt", .{ .truncate = true });
        defer out_file.close(iog.get());
        const err_file = try self.tmp.dir.createFile(iog.get(), "stderr.txt", .{ .truncate = true });
        defer err_file.close(iog.get());
        const exe = try resolveBinPath(self.alloc);
        defer self.alloc.free(exe);
        const full = try self.alloc.alloc([]const u8, argv.len + 1);
        defer self.alloc.free(full);
        full[0] = exe;
        @memcpy(full[1..], argv);
        var env = try iog.environMap(self.alloc);
        defer env.deinit();
        try env.put("HOME", self.home);
        if (builtin.os.tag == .windows) {
            try env.put("USERPROFILE", self.home);
            try env.put("LOCALAPPDATA", self.home);
            try env.put("APPDATA", self.home);
            try env.put("TEMP", self.home);
            try env.put("TMP", self.home);
        }
        var doomed: std.ArrayList([]const u8) = .empty;
        defer doomed.deinit(self.alloc);
        var entries = env.iterator();
        while (entries.next()) |entry| {
            if (isRunVariable(entry.key_ptr.*)) try doomed.append(self.alloc, entry.key_ptr.*);
        }
        for (doomed.items) |name| _ = env.swapRemove(name);
        try env.put("PZ_SKIP_VERSION_CHECK", "1");
        for (extra_env) |pair| try env.put(pair.name, pair.value);
        var child = try std.process.spawn(iog.get(), .{
            .argv = full,
            .cwd = .{ .path = self.cwd },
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
            .stdout = try self.tmp.dir.readFileAlloc(iog.get(), "stdout.txt", self.alloc, .limited(256 * 1024)),
            .stderr = try self.tmp.dir.readFileAlloc(iog.get(), "stderr.txt", self.alloc, .limited(256 * 1024)),
        };
    }

    /// The Hub environment of a run that reaches a stub at `base_url`.
    fn hubEnv(self: *Fixture, buf: *[2]EnvPair, base_url: []const u8) []const EnvPair {
        buf.* = .{
            .{ .name = "HUB_HOME", .value = self.hub_home },
            .{ .name = "HUB_BASE_URL", .value = base_url },
        };
        return buf;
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

fn fail(what: []const u8, run: Run) !void {
    std.debug.print("HUBCAT: {s} (exit {d})\n", .{ what, run.code });
    std.debug.print("HUBCAT: stdout: {s}\n", .{run.stdout});
    std.debug.print("HUBCAT: stderr: {s}\n", .{run.stderr});
    return error.TestUnexpectedResult;
}

fn expectRunClean(run: Run) !void {
    if (run.code == 0) return;
    try fail("the run did not exit cleanly", run);
}

/// How often `needle` appears in `haystack`.
fn countOccurrences(haystack: []const u8, needle: []const u8) usize {
    var count: usize = 0;
    var rest = haystack;
    while (std.mem.indexOf(u8, rest, needle)) |at| {
        count += 1;
        rest = rest[at + needle.len ..];
    }
    return count;
}

/// The `hub` rows of the `--list-models` table, one model id per line.
fn hubRows(alloc: std.mem.Allocator, text: []const u8) ![]const []const u8 {
    var rows: std.ArrayListUnmanaged([]const u8) = .empty;
    errdefer rows.deinit(alloc);
    var it = std.mem.splitScalar(u8, text, '\n');
    while (it.next()) |line| {
        if (!std.mem.startsWith(u8, line, "hub  ")) continue;
        const rest = std.mem.trimStart(u8, line["hub".len..], " ");
        const end = std.mem.indexOfAny(u8, rest, " \t") orelse rest.len;
        try rows.append(alloc, rest[0..end]);
    }
    return rows.toOwnedSlice(alloc);
}

fn hasRow(rows: []const []const u8, id: []const u8) bool {
    for (rows) |row| if (std.mem.eql(u8, row, id)) return true;
    return false;
}

test "HUBCAT-1 --list-models lists the extension's catalog, not the models.json entry" {
    const alloc = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var fixture = try Fixture.init(alloc, &tmp);
    defer fixture.deinit();
    try fixture.writeProfile();
    try fixture.writeCatalog();

    const extra = [_]EnvPair{.{ .name = "HUB_HOME", .value = fixture.hub_home }};
    var run = try fixture.run(&.{ "--pi-profile", fixture.agent, "--list-models" }, &extra);
    defer run.deinit(alloc);
    try expectRunClean(run);

    const rows = try hubRows(alloc, run.stdout);
    defer alloc.free(rows);
    // The hub's catalog, with `hub-auto` in front of it.
    for ([_][]const u8{ "hub-auto", "MiniMax-M3.1-Flash", "deepseek-v4.1-flash", "no-tools-model" }) |id| {
        if (!hasRow(rows, id)) try fail("a catalog model is missing from the listing", run);
    }
    if (rows.len != 4) try fail("the listing carries a model the extension does not list", run);
    // `models_exclude`, and the profile's static entry, are not the extension.
    for ([_][]const u8{ "deepseek-v4-flash:0731", "static-one", "static-two" }) |id| {
        if (hasRow(rows, id)) try fail("the listing carries an id Pi does not list", run);
    }
    // Pi's `--list-models` order: provider, then id with `localeCompare`
    // (`cli/list-models.js`). The `/model` order is HUBCAT-3's.
    for ([_][]const u8{ "deepseek-v4.1-flash", "hub-auto", "MiniMax-M3.1-Flash", "no-tools-model" }, rows) |want, row| {
        if (!std.mem.eql(u8, row, want)) try fail("the listing order is not Pi's", run);
    }
}

test "HUBCAT-2 a request carries the catalog id, the hub token and the identity headers" {
    const alloc = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var fixture = try Fixture.init(alloc, &tmp);
    defer fixture.deinit();
    try fixture.writeProfile();
    try fixture.writeCatalog();

    const sse = "data: {\"id\":\"hubcat\",\"object\":\"chat.completion.chunk\",\"created\":0,\"model\":\"m\",\"choices\":[{\"index\":0,\"delta\":{\"content\":\"hubcat says hi\"}}]}\n\n" ++
        "data: {\"id\":\"hubcat\",\"object\":\"chat.completion.chunk\",\"created\":0,\"model\":\"m\",\"choices\":[{\"index\":0,\"delta\":{},\"finish_reason\":\"stop\"}]}\n\n" ++
        "data: [DONE]\n\n";
    const responses = [_]http_mock.Response{.{
        .status = "200 OK",
        .headers = &.{ "Content-Type: text/event-stream", "Connection: close" },
        .body = sse,
    }};
    var server = try http_mock.Server.initSeqOwned(alloc, &responses);
    defer server.deinit();
    const base = try server.urlAlloc(alloc, "/v1");
    defer alloc.free(base);

    // The model of the run: the one whose limits override names a default of
    // 777 output tokens, so the request proves the limits reached the request.
    const extra = [_]EnvPair{
        .{ .name = "HUB_HOME", .value = fixture.hub_home },
        .{ .name = "HUB_BASE_URL", .value = base },
        .{ .name = "HUB_MCP_TOKEN", .value = fake_token },
        .{ .name = "HUB_IDENTITY", .value = "hubcat-identity" },
    };
    const thr = try server.spawn();
    var run = try fixture.run(&.{ "-nt", "-p", "say hi in one word", "--model", "MiniMax-M3.1-Flash" }, &extra);
    defer run.deinit(alloc);
    try server.join(thr);
    try expectRunClean(run);

    if (server.requestCount() == 0) try fail("the stub saw no request", run);
    const request = server.request(0);
    if (std.mem.indexOf(u8, request, "POST /v1/chat/completions HTTP/1.1") == null) try fail("the request is not a chat completion", run);
    if (std.mem.indexOf(u8, request, "Bearer " ++ fake_token) == null) try fail("the hub token is not the Bearer credential", run);
    if (std.mem.indexOf(u8, request, static_key) != null) try fail("the models.json apiKey reached the hub", run);
    if (std.mem.indexOf(u8, request, "X-Hub-Identity: hubcat-identity") == null) try fail("X-Hub-Identity is missing", run);
    if (std.mem.indexOf(u8, request, "X-Hub-Client-Host: ") == null) try fail("X-Hub-Client-Host is missing", run);
    if (std.mem.indexOf(u8, request, "X-Hub-Harness-Version: ") == null) try fail("X-Hub-Harness-Version is missing", run);
    if (std.mem.indexOf(u8, request, "\"model\":\"MiniMax-M3.1-Flash\"") == null) try fail("the request names another model", run);
    if (std.mem.indexOf(u8, request, "\"max_tokens\":777") == null) {
        std.debug.print("HUBCAT-2: the request was:\n{s}\n", .{request});
        try fail("the request does not use the limits' default output", run);
    }
}

/// The hub's catalog when two routes carry the same model name: the plain
/// `deepseek-v4.1-flash` and the gateway's `deepseek/deepseek-v4.1-flash`.
/// The owner's profile names the second one, and the hub serves a different
/// route for each, so a request that carries the wrong one gets an error.
const slashed_catalog_json =
    \\{"providers":[
    \\ {"name":"deepseek","models":["deepseek-v4.1-flash"],"models_detailed":[{"id":"deepseek-v4.1-flash","context_length":65536,"max_output_tokens":4096}]},
    \\ {"name":"deepseek-gateway","models":["deepseek/deepseek-v4.1-flash"],"models_detailed":[{"id":"deepseek/deepseek-v4.1-flash","context_length":65536,"max_output_tokens":4096}]}
    \\]}
;
const slashed_limits_json =
    \\{"schema_version":1,"models":[],"overrides":[]}
;

/// The model id the owner's profile names, and the id that must reach the hub.
const slashed_id = "deepseek/deepseek-v4.1-flash";

/// Writes the hub catalog that carries `deepseek/deepseek-v4.1-flash` beside
/// `deepseek-v4.1-flash`, and a settings.json naming `model` as the default.
fn writeSlashedProfile(fixture: *Fixture, model: []const u8) !void {
    try fixture.writeProfile();
    try fixture.write("hub/config/providers.json", slashed_catalog_json);
    try fixture.write("hub/config/model_limits.json", slashed_limits_json);
    const settings = try std.fmt.allocPrint(fixture.alloc, "{{\"defaultProvider\":\"hub\",\"defaultModel\":\"{s}\"}}", .{model});
    defer fixture.alloc.free(settings);
    try fixture.write("home/.pi/agent/settings.json", settings);
}

/// Runs one `-nt -p` turn against a stub hub and answers the request body the
/// stub received. The caller owns the returned text.
fn slashedRequestBody(
    alloc: std.mem.Allocator,
    argv: []const []const u8,
    settings_model: []const u8,
) ![]u8 {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var fixture = try Fixture.init(alloc, &tmp);
    defer fixture.deinit();
    try writeSlashedProfile(&fixture, settings_model);

    const sse = "data: {\"id\":\"hubcat\",\"object\":\"chat.completion.chunk\",\"created\":0,\"model\":\"m\",\"choices\":[{\"index\":0,\"delta\":{\"content\":\"hubcat says hi\"}}]}\n\n" ++
        "data: {\"id\":\"hubcat\",\"object\":\"chat.completion.chunk\",\"created\":0,\"model\":\"m\",\"choices\":[{\"index\":0,\"delta\":{},\"finish_reason\":\"stop\"}]}\n\n" ++
        "data: [DONE]\n\n";
    const responses = [_]http_mock.Response{.{
        .status = "200 OK",
        .headers = &.{ "Content-Type: text/event-stream", "Connection: close" },
        .body = sse,
    }};
    var server = try http_mock.Server.initSeqOwned(alloc, &responses);
    defer server.deinit();
    const base = try server.urlAlloc(alloc, "/v1");
    defer alloc.free(base);

    const extra = [_]EnvPair{
        .{ .name = "HUB_HOME", .value = fixture.hub_home },
        .{ .name = "HUB_BASE_URL", .value = base },
        .{ .name = "HUB_MCP_TOKEN", .value = fake_token },
    };
    const thr = try server.spawn();
    var run = try fixture.run(argv, &extra);
    defer run.deinit(alloc);
    try server.join(thr);
    try expectRunClean(run);
    if (server.requestCount() == 0) try fail("the stub saw no request", run);
    if (std.mem.indexOf(u8, server.request(0), "POST /v1/chat/completions HTTP/1.1") == null) {
        std.debug.print("HUBCAT-7: the request was:\n{s}\n", .{server.request(0)});
        try fail("the request is not a chat completion", run);
    }
    return try alloc.dupe(u8, server.request(0));
}

test "HUBCAT-7 a hub model id that contains a slash reaches the request whole" {
    const alloc = testing.allocator;
    // Pi 1.4.0 `core/model-resolver.js` treats `provider/rest` as a hint only
    // after an exact id match: `selectReference` filters `pool` by the WHOLE
    // text (`raw`), and `splitProviderPrefix` only answers a provider the pool
    // really has. The extension lists one provider (`hub`), so the whole
    // text is the id - for the settings' default (`findInitialModel` asks
    // `modelRuntime.getModel(defaultProvider, defaultModelId)`, verbatim) and
    // for both `--model` spellings.
    const cases = [_]struct { argv: []const []const u8, settings: []const u8 }{
        // The profile's default: no `--model` at all.
        .{ .argv = &.{ "-nt", "-p", "say hi in one word" }, .settings = slashed_id },
        // Pi's bare-id match: the first segment is not a provider of the pool.
        .{ .argv = &.{ "-nt", "-p", "say hi in one word", "--model", slashed_id }, .settings = slashed_id },
        // Pi's exact `provider/id` match: `hub` is the provider.
        .{ .argv = &.{ "-nt", "-p", "say hi in one word", "--model", "hub/" ++ slashed_id }, .settings = slashed_id },
    };
    for (cases) |case| {
        const body = try slashedRequestBody(alloc, case.argv, case.settings);
        defer alloc.free(body);
        const want = "\"model\":\"" ++ slashed_id ++ "\"";
        if (std.mem.indexOf(u8, body, want) == null) {
            std.debug.print("HUBCAT-7: argv {any}: the request body was:\n{s}\n", .{ case.argv, body });
            return error.TestUnexpectedResult;
        }
        // The id Pi found is the catalog's, not a route the hub does not serve:
        // the plain `deepseek-v4.1-flash` must not be the request's model.
        if (std.mem.indexOf(u8, body, "\"model\":\"deepseek-v4.1-flash\"") != null) {
            std.debug.print("HUBCAT-7: argv {any}: the request names the other route\n", .{case.argv});
            return error.TestUnexpectedResult;
        }
    }
}

test "HUBCAT-4 an empty or missing providers.json lists Pi's thirteen fallback ids" {
    const alloc = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var fixture = try Fixture.init(alloc, &tmp);
    defer fixture.deinit();
    try fixture.writeProfile();
    // The home is there, the catalog is not.
    try fixture.write("hub/config/model_limits.json", limits_json);

    const extra = [_]EnvPair{.{ .name = "HUB_HOME", .value = fixture.hub_home }};
    var run = try fixture.run(&.{ "--pi-profile", fixture.agent, "--list-models" }, &extra);
    defer run.deinit(alloc);
    try expectRunClean(run);

    const rows = try hubRows(alloc, run.stdout);
    defer alloc.free(rows);
    if (!hasRow(rows, "hub-auto")) try fail("hub-auto is missing from the fallback listing", run);
    for (fallback_ids) |id| {
        if (!hasRow(rows, id)) try fail("a fallback id of the extension is missing", run);
    }
    if (rows.len != fallback_ids.len + 1) try fail("the fallback listing carries another id", run);
    if (countOccurrences(run.stdout, "static-one") != 0) try fail("the models.json entry is listed without a catalog", run);
}

test "HUBCAT-4b a providers.json that does not parse lists the same fallback ids" {
    const alloc = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var fixture = try Fixture.init(alloc, &tmp);
    defer fixture.deinit();
    try fixture.writeProfile();
    try fixture.write("hub/config/providers.json", "{\"providers\": [");

    const extra = [_]EnvPair{.{ .name = "HUB_HOME", .value = fixture.hub_home }};
    var run = try fixture.run(&.{ "--pi-profile", fixture.agent, "--list-models" }, &extra);
    defer run.deinit(alloc);
    try expectRunClean(run);

    const rows = try hubRows(alloc, run.stdout);
    defer alloc.free(rows);
    if (rows.len != fallback_ids.len + 1) try fail("an unreadable catalog did not fall back", run);
}

// --- HUBCAT-RX: the installer's thin re-export loader ------------------------
//
// The owner's real profile does not hold Hub's extension: `scripts/setup_pi.py`
// writes a two-line loader into `<agent dir>/extensions/provider-hub.ts` that
// re-exports the checkout's own file. Pi follows the re-export, so the module it
// runs is the target, `credentials.ts` sits beside that target, and
// `instanceHome()` - without `HUB_HOME` - is the checkout, not the agent
// directory. pz must find home the same way or the real profile gets no catalog.

const hub_startup = @import("../app/hub_startup.zig");

/// The environment the unit-level RX tests read.
var rx_env_pairs: []const [2][]const u8 = &.{};

fn rxEnv(name: []const u8) ?[]const u8 {
    for (rx_env_pairs) |pair| {
        if (std.mem.eql(u8, pair[0], name)) return pair[1];
    }
    return null;
}

const ExportStyle = enum { default_export, star };

/// The absolute path in the spelling Hub's installer writes: forward
/// slashes.
fn forwardSlashes(alloc: std.mem.Allocator, path: []const u8) ![]u8 {
    const out = try alloc.dupe(u8, path);
    for (out) |*byte| {
        if (byte.* == '\\') byte.* = '/';
    }
    return out;
}

/// The loader `scripts/setup_pi.py` writes into the profile's `extensions`
/// directory: the managed-by comment, then one re-export of the checkout's
/// own file.
fn loaderText(alloc: std.mem.Allocator, style: ExportStyle, quote: u8, specifier: []const u8) ![]u8 {
    const form: []const u8 = switch (style) {
        .default_export => "{ default } ",
        .star => "* ",
    };
    return std.fmt.allocPrint(
        alloc,
        "// Hub integration; managed by scripts/setup_pi.py.\nexport {s}from {c}{s}{c};\n",
        .{ form, quote, specifier, quote },
    );
}

const Listing = struct {
    rows: [][]const u8,
    text: []u8,
    code: u8,

    fn deinit(self: *Listing, alloc: std.mem.Allocator) void {
        alloc.free(self.rows);
        alloc.free(self.text);
    }
};

fn listModels(alloc: std.mem.Allocator, fixture: *Fixture, extra: []const EnvPair) !Listing {
    var run = try fixture.run(&.{ "--pi-profile", fixture.agent, "--list-models" }, extra);
    defer run.deinit(alloc);
    const text = try alloc.dupe(u8, run.stdout);
    errdefer alloc.free(text);
    const rows = try hubRows(alloc, text);
    return .{ .rows = @constCast(rows), .text = text, .code = run.code };
}

fn failListing(what: []const u8, listing: Listing) !void {
    if (listing.code != 0) std.debug.print("HUBCAT-RX: the run exited {d}\n", .{listing.code});
    std.debug.print("HUBCAT-RX: {s}\nHUBCAT-RX: --list-models printed:\n{s}\n", .{ what, listing.text });
    return error.TestUnexpectedResult;
}

fn expectCheckoutRows(listing: Listing) !void {
    for ([_][]const u8{ "hub-auto", "MiniMax-M3.1-Flash", "deepseek-v4.1-flash", "no-tools-model" }) |id| {
        if (!hasRow(listing.rows, id)) try failListing("a model of the checkout's catalog is missing", listing);
    }
    if (listing.rows.len != 4) try failListing("the listing is not the checkout's catalog alone", listing);
    if (hasRow(listing.rows, "static-one")) try failListing("the profile's static models.json entry is listed", listing);
}

fn expectFallbackRows(listing: Listing) !void {
    if (!hasRow(listing.rows, "hub-auto")) try failListing("hub-auto is missing from the fallback listing", listing);
    for (fallback_ids) |id| {
        if (!hasRow(listing.rows, id)) try failListing("a fallback id of the extension is missing", listing);
    }
    if (listing.rows.len != fallback_ids.len + 1) try failListing("the fallback listing carries another id", listing);
}

/// The fixture's checkout, with Hub's own file inside it and the hub's
/// catalog under `config/`.
fn writeCheckout(fixture: *Fixture, prefix: []const u8) !void {
    const config = try std.fmt.allocPrint(fixture.alloc, "{s}/config/providers.json", .{prefix});
    defer fixture.alloc.free(config);
    try fixture.write(config, catalog_json);
    const limits = try std.fmt.allocPrint(fixture.alloc, "{s}/config/model_limits.json", .{prefix});
    defer fixture.alloc.free(limits);
    try fixture.write(limits, limits_json);
    const ext = try std.fmt.allocPrint(fixture.alloc, "{s}/integrations/pi/provider-hub.ts", .{prefix});
    defer fixture.alloc.free(ext);
    try fixture.write(ext, "// the owner's extension\n");
}

/// The absolute, forward-slash path of the checkout's own extension file.
fn checkoutExtension(fixture: *Fixture, prefix: []const u8) ![]u8 {
    const path = try std.fs.path.join(fixture.alloc, &.{ fixture.root, prefix, "integrations", "pi", "provider-hub.ts" });
    defer fixture.alloc.free(path);
    return forwardSlashes(fixture.alloc, path);
}

test "HUBCAT-RX-1 the installer's re-export loader resolves home to the checkout" {
    const alloc = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var fixture = try Fixture.init(alloc, &tmp);
    defer fixture.deinit();
    try fixture.writeProfile();
    try writeCheckout(&fixture, "checkout");
    const spec = try checkoutExtension(&fixture, "checkout");
    defer alloc.free(spec);
    // Byte for byte what `scripts/setup_pi.py` writes.
    const loader = try loaderText(alloc, .default_export, '"', spec);
    defer alloc.free(loader);
    try fixture.write("home/.pi/agent/extensions/provider-hub.ts", loader);

    // `HUB_HOME` is unset: the home is the checkout the loader names.
    var listing = try listModels(alloc, &fixture, &.{});
    defer listing.deinit(alloc);
    try expectCheckoutRows(listing);
}

test "HUBCAT-RX-2 a relative specifier resolves against the loader's directory" {
    const alloc = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var fixture = try Fixture.init(alloc, &tmp);
    defer fixture.deinit();
    try fixture.writeProfile();
    // `<agent>/extensions/../..` is `<tmp>/home/.pi`, so the specifier lands
    // there.
    try writeCheckout(&fixture, "home/.pi/checkout");
    const loader = try loaderText(alloc, .default_export, '"', "../../checkout/integrations/pi/provider-hub.ts");
    defer alloc.free(loader);
    try fixture.write("home/.pi/agent/extensions/provider-hub.ts", loader);

    var listing = try listModels(alloc, &fixture, &.{});
    defer listing.deinit(alloc);
    try expectCheckoutRows(listing);
}

test "HUBCAT-RX-3 HUB_HOME still wins over the re-export target" {
    const alloc = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var fixture = try Fixture.init(alloc, &tmp);
    defer fixture.deinit();
    try fixture.writeProfile();
    try writeCheckout(&fixture, "checkout");
    const spec = try checkoutExtension(&fixture, "checkout");
    defer alloc.free(spec);
    const loader = try loaderText(alloc, .default_export, '"', spec);
    defer alloc.free(loader);
    try fixture.write("home/.pi/agent/extensions/provider-hub.ts", loader);
    // The instance the variable names: its own catalog, one model.
    try fixture.write("hub/config/providers.json",
        \\{"providers":[{"name":"home","models":["home-only-model"],"models_detailed":[{"id":"home-only-model","context_length":9000,"max_output_tokens":1000}]}]}
    );
    try fixture.write("hub/config/model_limits.json", "{\"schema_version\":1,\"models\":[],\"overrides\":[]}");

    const extra = [_]EnvPair{.{ .name = "HUB_HOME", .value = fixture.hub_home }};
    var listing = try listModels(alloc, &fixture, &extra);
    defer listing.deinit(alloc);
    if (!hasRow(listing.rows, "home-only-model")) try failListing("HUB_HOME did not decide the catalog", listing);
    if (hasRow(listing.rows, "MiniMax-M3.1-Flash")) try failListing("the re-export target decided the catalog over HUB_HOME", listing);
    if (listing.rows.len != 2) try failListing("the listing is not the home's catalog alone", listing);
}

test "HUBCAT-RX-4 the re-export forms, a broken target, a plain file, a chain and a loop" {
    const alloc = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var fixture = try Fixture.init(alloc, &tmp);
    defer fixture.deinit();
    try fixture.writeProfile();
    try writeCheckout(&fixture, "checkout");
    const spec = try checkoutExtension(&fixture, "checkout");
    defer alloc.free(spec);

    // `export * from '<path>'`: the same statement form, a single quote.
    {
        const loader = try loaderText(alloc, .star, '\'', spec);
        defer alloc.free(loader);
        try fixture.write("home/.pi/agent/extensions/provider-hub.ts", loader);
        var listing = try listModels(alloc, &fixture, &.{});
        defer listing.deinit(alloc);
        try expectCheckoutRows(listing);
    }

    // A target that does not exist keeps the rule for the file itself: the
    // agent directory, which has no catalog, so the extension's thirteen ids.
    {
        const missing = try std.fmt.allocPrint(alloc, "{s}/missing/integrations/pi/provider-hub.ts", .{spec});
        defer alloc.free(missing);
        const loader = try loaderText(alloc, .default_export, '"', missing);
        defer alloc.free(loader);
        try fixture.write("home/.pi/agent/extensions/provider-hub.ts", loader);
        var listing = try listModels(alloc, &fixture, &.{});
        defer listing.deinit(alloc);
        try expectFallbackRows(listing);
    }

    // A file that is not a re-export is the extension itself.
    {
        try fixture.write("home/.pi/agent/extensions/provider-hub.ts", "const answer = 42;\n");
        var listing = try listModels(alloc, &fixture, &.{});
        defer listing.deinit(alloc);
        try expectFallbackRows(listing);
    }

    // A chain: the loader re-exports another loader, which names the checkout.
    {
        try fixture.write("chain/step.ts", "// a second loader\n");
        const step = try checkoutExtension(&fixture, "checkout");
        defer alloc.free(step);
        const second = try loaderText(alloc, .default_export, '"', step);
        defer alloc.free(second);
        try fixture.write("chain/step.ts", second);
        const step_path = try std.fs.path.join(alloc, &.{ fixture.root, "chain", "step.ts" });
        defer alloc.free(step_path);
        const step_spec = try forwardSlashes(alloc, step_path);
        defer alloc.free(step_spec);
        const first = try loaderText(alloc, .default_export, '"', step_spec);
        defer alloc.free(first);
        try fixture.write("home/.pi/agent/extensions/provider-hub.ts", first);
        var listing = try listModels(alloc, &fixture, &.{});
        defer listing.deinit(alloc);
        try expectCheckoutRows(listing);
    }

    // A loop of loaders is walked a bounded number of times and keeps the
    // rule for the file itself - and it ends.
    {
        const b_path = try std.fs.path.join(alloc, &.{ fixture.root, "loop", "b.ts" });
        defer alloc.free(b_path);
        const b_spec = try forwardSlashes(alloc, b_path);
        defer alloc.free(b_spec);
        const a_path = try std.fs.path.join(alloc, &.{ fixture.root, "loop", "a.ts" });
        defer alloc.free(a_path);
        const a_spec = try forwardSlashes(alloc, a_path);
        defer alloc.free(a_spec);
        const a_loader = try loaderText(alloc, .default_export, '"', b_spec);
        defer alloc.free(a_loader);
        try fixture.write("loop/a.ts", a_loader);
        const b_loader = try loaderText(alloc, .default_export, '"', a_spec);
        defer alloc.free(b_loader);
        try fixture.write("loop/b.ts", b_loader);
        const first = try loaderText(alloc, .default_export, '"', a_spec);
        defer alloc.free(first);
        try fixture.write("home/.pi/agent/extensions/provider-hub.ts", first);
        var listing = try listModels(alloc, &fixture, &.{});
        defer listing.deinit(alloc);
        try expectFallbackRows(listing);
    }
}

test "HUBCAT-RX-5 HUB_MCP_TOKEN_FILE keeps an absolute path and resolves a relative one against the resolved home" {
    const alloc = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var fixture = try Fixture.init(alloc, &tmp);
    defer fixture.deinit();
    try fixture.writeProfile();
    try writeCheckout(&fixture, "checkout");
    const spec = try checkoutExtension(&fixture, "checkout");
    defer alloc.free(spec);
    const loader = try loaderText(alloc, .default_export, '"', spec);
    defer alloc.free(loader);
    try fixture.write("home/.pi/agent/extensions/provider-hub.ts", loader);

    const extensions = try std.fs.path.join(alloc, &.{ fixture.agent, "extensions" });
    defer alloc.free(extensions);
    const input: hub_startup.ExtensionLoadInput = .{
        .extension_dir = extensions,
        .selected_model = "hub-auto",
        .client_host = "fixture-host",
        .harness_version = "pz/hubcat",
        .env = &rxEnv,
    };

    // The owner's launcher passes the absolute path of the token file.
    const absolute_token = try std.fs.path.join(alloc, &.{ fixture.root, "abs-token" });
    defer alloc.free(absolute_token);
    const absolute_pairs = [_][2][]const u8{.{ "HUB_MCP_TOKEN_FILE", absolute_token }};
    rx_env_pairs = &absolute_pairs;
    var absolute = try hub_startup.loadExtensionState(alloc, input);
    defer absolute.deinit();
    try std.testing.expectEqualStrings(absolute_token, absolute.prepared.connection.credential.file);

    // A relative one resolves against the home the re-export names.
    const relative_pairs = [_][2][]const u8{.{ "HUB_MCP_TOKEN_FILE", "private/mcp-token" }};
    rx_env_pairs = &relative_pairs;
    var relative = try hub_startup.loadExtensionState(alloc, input);
    defer relative.deinit();
    const home = try std.fs.path.join(alloc, &.{ fixture.root, "checkout" });
    defer alloc.free(home);
    const token_file = relative.prepared.connection.credential.file;
    if (!std.mem.startsWith(u8, token_file, home) or !std.mem.endsWith(u8, token_file, "private/mcp-token")) {
        std.debug.print("HUBCAT-RX-5: the token file is \"{s}\", not under \"{s}\"\n", .{ token_file, home });
        return error.TestUnexpectedResult;
    }
    // The catalog of that same home reached the prepared models.
    if (relative.config.findModel("hub", "MiniMax-M3.1-Flash") == null) {
        std.debug.print("HUBCAT-RX-5: the checkout's catalog did not reach the prepared models\n", .{});
        return error.TestUnexpectedResult;
    }
}

test "HUBCAT-5 real profile: a hub key in auth.json lists each catalog model once" {
    const alloc = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var fixture = try Fixture.init(alloc, &tmp);
    defer fixture.deinit();
    try fixture.writeProfile();
    try fixture.writeCatalog();
    // The owner's profile stores a `hub` credential in `auth.json`. Pi
    // lists the extension's catalog once all the same (`cli/list-models.js`).
    try fixture.write("home/.pi/agent/auth.json",
        \\{"hub":{"type":"api_key","key":"hubcat-auth-json-key"}}
    );

    const extra = [_]EnvPair{.{ .name = "HUB_HOME", .value = fixture.hub_home }};
    var run = try fixture.run(&.{ "--pi-profile", fixture.agent, "--list-models" }, &extra);
    defer run.deinit(alloc);
    try expectRunClean(run);

    const rows = try hubRows(alloc, run.stdout);
    defer alloc.free(rows);
    if (rows.len != 4) try fail("a catalog model is listed more than once", run);
    for ([_][]const u8{ "deepseek-v4.1-flash", "hub-auto", "MiniMax-M3.1-Flash", "no-tools-model" }, rows) |want, row| {
        if (!std.mem.eql(u8, row, want)) try fail("the listing order is not Pi's", run);
    }
}

test "HUBCAT-6 real profile: defaultThinkingLevel xhigh runs at a level the model offers" {
    const alloc = testing.allocator;
    // The owner's settings ask for xhigh. Pi's session clamps the level to the
    // ones the model offers (pi-ai `models.js` `clampThinkingLevel`):
    // MiniMax-M3.1-Flash has no reasoning and runs with thinking off, and
    // deepseek-v4.1-flash offers high and max but not xhigh.
    const sse = "data: {\"id\":\"hubcat\",\"object\":\"chat.completion.chunk\",\"created\":0,\"model\":\"m\",\"choices\":[{\"index\":0,\"delta\":{\"content\":\"hubcat says hi\"}}]}\n\n" ++
        "data: {\"id\":\"hubcat\",\"object\":\"chat.completion.chunk\",\"created\":0,\"model\":\"m\",\"choices\":[{\"index\":0,\"delta\":{},\"finish_reason\":\"stop\"}]}\n\n" ++
        "data: [DONE]\n\n";
    inline for ([_][]const u8{ "MiniMax-M3.1-Flash", "deepseek-v4.1-flash" }) |model| {
        var tmp = testing.tmpDir(.{});
        defer tmp.cleanup();
        var fixture = try Fixture.init(alloc, &tmp);
        defer fixture.deinit();
        try fixture.writeProfile();
        try fixture.writeCatalog();
        try fixture.write("home/.pi/agent/settings.json", "{\"defaultProvider\":\"hub\",\"defaultModel\":\"" ++ model ++ "\",\"defaultThinkingLevel\":\"xhigh\"}");

        const responses = [_]http_mock.Response{.{
            .status = "200 OK",
            .headers = &.{ "Content-Type: text/event-stream", "Connection: close" },
            .body = sse,
        }};
        var server = try http_mock.Server.initSeqOwned(alloc, &responses);
        defer server.deinit();
        const base = try server.urlAlloc(alloc, "/v1");
        defer alloc.free(base);
        const extra = [_]EnvPair{
            .{ .name = "HUB_HOME", .value = fixture.hub_home },
            .{ .name = "HUB_BASE_URL", .value = base },
            .{ .name = "HUB_MCP_TOKEN", .value = fake_token },
        };
        const thr = try server.spawn();
        var run = try fixture.run(&.{ "-nt", "-p", "say hi in one word" }, &extra);
        defer run.deinit(alloc);
        try server.join(thr);
        try expectRunClean(run);

        if (server.requestCount() == 0) try fail("the stub saw no request", run);
        const request = server.request(0);
        if (std.mem.indexOf(u8, request, "\"model\":\"" ++ model ++ "\"") == null) try fail("the request names another model", run);
        if (std.mem.indexOf(u8, request, "xhigh") != null) try fail("the request asks for a level the model does not offer", run);
        if (comptime std.mem.eql(u8, model, "MiniMax-M3.1-Flash")) {
            if (std.mem.indexOf(u8, request, "reasoning_effort") != null) try fail("a model without reasoning was asked to reason", run);
        }
    }
}

// ---------------------------------------------------------------------------
// B5: the hub's live catalog. What pz sends and lists matches what the hub
// serves: a model the hub serves but `config/providers.json` does not list yet
// is found with one bounded live fetch, cached under `~/.pz`, and called by
// the lane the hub routes (`hub01/qwen4-35b-a3b`, never `hub01/hub01/...`).
// ---------------------------------------------------------------------------

/// The working copy's catalog: hub01 lists only its 27B (an explicit-only
/// provider, ids written `<provider>/<model>`).
const b5_file_catalog_json =
    \\{"providers":[
    \\ {"name":"hub01","fallback":false,"default_model":"hub01/qwen3.8-27b-nvfp4","models":["hub01/qwen3.8-27b-nvfp4"],"models_detailed":[{"id":"hub01/qwen3.8-27b-nvfp4","context_length":131072,"max_output_tokens":16384}]}
    \\]}
;

/// The hub's live catalog (`/api/router/providers`): hub01 also serves the
/// Qwen4 lane. The hub's real shape (`handleRouterProviders`): each
/// `models_detailed` entry carries its context and capabilities, never an
/// output limit.
const b5_live_catalog_json =
    \\{"providers":[
    \\ {"name":"hub01","has_key":true,"fallback":false,"default_model":"qwen3.8-27b-nvfp4","models":["qwen4-35b-a3b"],"disabled_models":[],"models_detailed":[{"id":"qwen3.8-27b-nvfp4","context_length":131072},{"id":"qwen4-35b-a3b","context_length":524288,"reasoning":true,"tools":true}]}
    \\],"count":1}
;

/// The live catalog of a hub that does not serve the model either.
const b5_live_without_json =
    \\{"providers":[
    \\ {"name":"hub01","has_key":true,"fallback":false,"default_model":"qwen3.8-27b-nvfp4","models":[],"models_detailed":[{"id":"qwen3.8-27b-nvfp4","context_length":131072}]}
    \\],"count":1}
;

/// `limits_json` with a record of the Qwen4 lane, as hub-port's
/// model_limits.json carries one for each lane it knows: the output limits
/// of a live lane come from such a record (the hub publishes none).
const b5_limits_json =
    \\{"schema_version":1,"fallback":{"context_length":4096,"context_window":4096,"max_output_tokens":1024,"default_output_tokens":512},"models":[],"overrides":[{"provider":"hub01","model":"qwen4-35b-a3b","context_window":524288,"max_output_tokens":65536,"default_output_tokens":16384}]}
;

const b5_lane = "hub01/qwen4-35b-a3b";

const b5_sse = "data: {\"id\":\"b5\",\"object\":\"chat.completion.chunk\",\"created\":0,\"model\":\"m\",\"choices\":[{\"index\":0,\"delta\":{\"content\":\"qwen4 says hi\"}}]}\n\n" ++
    "data: {\"id\":\"b5\",\"object\":\"chat.completion.chunk\",\"created\":0,\"model\":\"m\",\"choices\":[{\"index\":0,\"delta\":{},\"finish_reason\":\"stop\"}]}\n\n" ++
    "data: [DONE]\n\n";

fn b5Json(body: []const u8) http_mock.Response {
    return .{ .status = "200 OK", .headers = &.{ "Content-Type: application/json", "Connection: close" }, .body = body };
}

fn b5Sse() http_mock.Response {
    return .{ .status = "200 OK", .headers = &.{ "Content-Type: text/event-stream", "Connection: close" }, .body = b5_sse };
}

/// The owner's profile with hub01's file catalog, the default model
/// `model`.
fn b5Profile(fixture: *Fixture, model: []const u8) !void {
    try fixture.writeProfile();
    try fixture.write("hub/config/providers.json", b5_file_catalog_json);
    try fixture.write("hub/config/model_limits.json", limits_json);
    const settings = try std.fmt.allocPrint(fixture.alloc, "{{\"defaultProvider\":\"hub\",\"defaultModel\":\"{s}\"}}", .{model});
    defer fixture.alloc.free(settings);
    try fixture.write("home/.pi/agent/settings.json", settings);
}

fn b5Env(fixture: *Fixture, buf: *[3]EnvPair, base: []const u8) []const EnvPair {
    buf.* = .{
        .{ .name = "HUB_HOME", .value = fixture.hub_home },
        .{ .name = "HUB_BASE_URL", .value = base },
        .{ .name = "HUB_MCP_TOKEN", .value = fake_token },
    };
    return buf;
}

test "B5-RUN-1 a model only the hub lists is fetched once, cached, and called by the hub's lane" {
    const alloc = testing.allocator;
    // The settings' default and both `--model` spellings.
    const cases = [_][]const []const u8{
        &.{ "-nt", "-p", "say hi in one word" },
        &.{ "-nt", "-p", "say hi in one word", "--model", b5_lane },
        &.{ "-nt", "-p", "say hi in one word", "--model", "hub/" ++ b5_lane },
    };
    for (cases) |argv| {
        var tmp = testing.tmpDir(.{});
        defer tmp.cleanup();
        var fixture = try Fixture.init(alloc, &tmp);
        defer fixture.deinit();
        try b5Profile(&fixture, b5_lane);
        try fixture.write("hub/config/model_limits.json", b5_limits_json);

        const responses = [_]http_mock.Response{ b5Json(b5_live_catalog_json), b5Sse() };
        var server = try http_mock.Server.initSeqOwned(alloc, &responses);
        defer server.deinit();
        const base = try server.urlAlloc(alloc, "/v1");
        defer alloc.free(base);
        var env_buf: [3]EnvPair = undefined;
        const thr = try server.spawn();
        var run = try fixture.run(argv, b5Env(&fixture, &env_buf, base));
        defer run.deinit(alloc);
        try server.join(thr);
        errdefer std.debug.print("B5-RUN-1: argv {any}\n", .{argv});
        try expectRunClean(run);

        // One live fetch, with the hub's token, before the turn.
        if (server.requestCount() != 2) try fail("the stub did not see the fetch and the turn", run);
        const fetch = server.request(0);
        if (!std.mem.startsWith(u8, fetch, "GET /api/router/providers")) try fail("the first request is not the live catalog", run);
        if (std.mem.indexOf(u8, fetch, "Bearer " ++ fake_token) == null) try fail("the live fetch did not carry the hub token", run);
        // The turn names the lane the hub routes. Its output (16384) comes
        // from the lane's model_limits.json record: the hub's entry carries
        // its context only.
        const turn = server.request(1);
        if (std.mem.indexOf(u8, turn, "POST /v1/chat/completions HTTP/1.1") == null) try fail("the second request is not the turn", run);
        if (std.mem.indexOf(u8, turn, "\"model\":\"" ++ b5_lane ++ "\"") == null) {
            std.debug.print("B5-RUN-1: the turn was:\n{s}\n", .{turn});
            try fail("the turn does not name the hub's lane", run);
        }
        if (std.mem.indexOf(u8, turn, "hub01/hub01/") != null) try fail("the turn carries a doubled provider prefix", run);
        if (std.mem.indexOf(u8, turn, "\"model\":\"hub-auto\"") != null) try fail("the run fell back to hub-auto", run);
        if (std.mem.indexOf(u8, turn, "\"max_tokens\":16384") == null) {
            std.debug.print("B5-RUN-1: the turn was:\n{s}\n", .{turn});
            try fail("the turn does not use the record's default output", run);
        }
        // The catalog is cached under pz's own state.
        const cache = tmp.dir.readFileAlloc(iog.get(), "home/.pz/hub-catalog.json", alloc, .limited(1 << 20)) catch |err| {
            std.debug.print("B5-RUN-1: no cache: {s}\n", .{@errorName(err)});
            return err;
        };
        defer alloc.free(cache);
        if (std.mem.indexOf(u8, cache, "qwen4-35b-a3b") == null) try fail("the cache does not hold the live catalog", run);
    }
}

test "B5B-RUN-NOREC a live lane without a limits record asks for the fallback's output" {
    // The hub publishes no output limit, so a lane model_limits.json has no
    // record of gets the hub's context and the fallback's output: the turn
    // asks for the fallback's default (512, within its 1024 max).
    const alloc = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var fixture = try Fixture.init(alloc, &tmp);
    defer fixture.deinit();
    try b5Profile(&fixture, b5_lane);

    const responses = [_]http_mock.Response{ b5Json(b5_live_catalog_json), b5Sse() };
    var server = try http_mock.Server.initSeqOwned(alloc, &responses);
    defer server.deinit();
    const base = try server.urlAlloc(alloc, "/v1");
    defer alloc.free(base);
    var env_buf: [3]EnvPair = undefined;
    const thr = try server.spawn();
    var run = try fixture.run(&.{ "-nt", "-p", "say hi in one word" }, b5Env(&fixture, &env_buf, base));
    defer run.deinit(alloc);
    try server.join(thr);
    try expectRunClean(run);
    if (server.requestCount() != 2) try fail("the stub did not see the fetch and the turn", run);
    const turn = server.request(1);
    if (std.mem.indexOf(u8, turn, "\"model\":\"" ++ b5_lane ++ "\"") == null) try fail("the turn does not name the hub's lane", run);
    if (std.mem.indexOf(u8, turn, "\"max_tokens\":512") == null) {
        std.debug.print("B5B-RUN-NOREC: the turn was:\n{s}\n", .{turn});
        try fail("the turn does not ask for the fallback's default output", run);
    }
}

test "B5-RUN-2 a model the hub does not serve either is named, and no turn is sent" {
    const alloc = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var fixture = try Fixture.init(alloc, &tmp);
    defer fixture.deinit();
    try b5Profile(&fixture, b5_lane);

    const responses = [_]http_mock.Response{ b5Json(b5_live_without_json), b5Sse() };
    var server = try http_mock.Server.initSeqOwned(alloc, &responses);
    defer server.deinit();
    const base = try server.urlAlloc(alloc, "/v1");
    defer alloc.free(base);
    var env_buf: [3]EnvPair = undefined;
    const thr = try server.spawn();
    var run = try fixture.run(&.{ "-nt", "-p", "say hi in one word" }, b5Env(&fixture, &env_buf, base));
    defer run.deinit(alloc);
    try server.join(thr);

    if (run.code == 0) try fail("a run whose model the hub does not serve exited 0", run);
    if (server.requestCount() != 1) try fail("the run sent more than the one live fetch", run);
    if (!std.mem.startsWith(u8, server.request(0), "GET /api/router/providers")) try fail("the one request is not the live catalog", run);
    if (std.mem.indexOf(u8, run.stderr, "Hub model \"" ++ b5_lane ++ "\" is not in the hub's catalog") == null) try fail("the error does not name the model", run);
    // The turn's own error names it too (the startup warning is the first
    // line that does), never a bare error name.
    const said = countOccurrences(run.stdout, "is not in the hub's catalog") + countOccurrences(run.stderr, "is not in the hub's catalog");
    if (said < 2) try fail("the turn's own error does not name the model", run);
    if (std.mem.indexOf(u8, run.stderr, "SelectedModelMissing") != null or std.mem.indexOf(u8, run.stdout, "SelectedModelMissing") != null) try fail("the turn failed with a bare error name", run);
}

test "B5-RUN-3 a start with a cached catalog calls the cached lane without a fetch" {
    const alloc = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var fixture = try Fixture.init(alloc, &tmp);
    defer fixture.deinit();
    try b5Profile(&fixture, b5_lane);

    const responses = [_]http_mock.Response{b5Sse()};
    var server = try http_mock.Server.initSeqOwned(alloc, &responses);
    defer server.deinit();
    const base = try server.urlAlloc(alloc, "/v1");
    defer alloc.free(base);
    // The cache a previous run wrote for this hub.
    const cache = try std.fmt.allocPrint(alloc, "{{\"schema\":1,\"base_url\":{f},\"fetched_at_ms\":1,\"models\":2}}\n{s}", .{ std.json.fmt(base, .{}), b5_live_catalog_json });
    defer alloc.free(cache);
    try fixture.write("home/.pz/hub-catalog.json", cache);

    var env_buf: [3]EnvPair = undefined;
    const thr = try server.spawn();
    var run = try fixture.run(&.{ "-nt", "-p", "say hi in one word" }, b5Env(&fixture, &env_buf, base));
    defer run.deinit(alloc);
    try server.join(thr);
    try expectRunClean(run);
    if (server.requestCount() != 1) try fail("the run reached the hub for more than the turn", run);
    const turn = server.request(0);
    if (std.mem.indexOf(u8, turn, "POST /v1/chat/completions HTTP/1.1") == null) try fail("the one request is not the turn", run);
    if (std.mem.indexOf(u8, turn, "\"model\":\"" ++ b5_lane ++ "\"") == null) try fail("the turn does not name the cached lane", run);
}

test "B5C-FILE --file-catalog lists the hub's file catalog alone, the way Pi's extension reads it" {
    // The installer's models probe compares `pz --list-models` with `pi
    // --list-models`. Since batch 5 pz merges its cache of the hub's live
    // catalog, which Pi never reads, so the two lists differ by design.
    // `--file-catalog` is the supported way to ask pz for the file catalog
    // alone: no cache merged, no hub asked.
    const alloc = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var fixture = try Fixture.init(alloc, &tmp);
    defer fixture.deinit();
    try b5Profile(&fixture, "hub01/qwen3.8-27b-nvfp4");

    // No hub answers here: a listing that reached one would fail.
    const base = "http://127.0.0.1:9/v1";
    const cache = try std.fmt.allocPrint(alloc, "{{\"schema\":1,\"base_url\":{f},\"fetched_at_ms\":1,\"models\":2}}\n{s}", .{ std.json.fmt(base, .{}), b5_live_catalog_json });
    defer alloc.free(cache);
    try fixture.write("home/.pz/hub-catalog.json", cache);
    var env_buf: [3]EnvPair = undefined;

    // The run's own listing merges the cache: the live-only lane is there.
    var live = try fixture.run(&.{ "--pi-profile", fixture.agent, "--list-models" }, b5Env(&fixture, &env_buf, base));
    defer live.deinit(alloc);
    try expectRunClean(live);
    if (std.mem.indexOf(u8, live.stdout, "qwen4-35b-a3b") == null) try fail("the listing does not merge the cache", live);

    // `--file-catalog`: the file's lanes, and nothing the cache adds.
    var file = try fixture.run(&.{ "--pi-profile", fixture.agent, "--file-catalog", "--list-models" }, b5Env(&fixture, &env_buf, base));
    defer file.deinit(alloc);
    try expectRunClean(file);
    if (std.mem.indexOf(u8, file.stdout, "hub01/qwen3.8-27b-nvfp4") == null) try fail("the file catalog's lane is missing", file);
    if (std.mem.indexOf(u8, file.stdout, "qwen4-35b-a3b") != null) try fail("--file-catalog listed a lane only the cache has", file);

    // The cache is pz's state: listing without it leaves it as it was.
    const after = try tmp.dir.readFileAlloc(iog.get(), "home/.pz/hub-catalog.json", alloc, .limited(1 << 20));
    defer alloc.free(after);
    try testing.expectEqualStrings(cache, after);
}

test "B5C-FILE-RUN a --file-catalog run neither fetches the hub's catalog nor reads or writes pz's cache" {
    // B5-RUN-1 fetches a model only the hub lists and caches the catalog;
    // B5-RUN-3 calls it from the cache. With `--file-catalog` the model is
    // not in the run's catalog: the run names it and sends nothing, with or
    // without a cache that holds it.
    const alloc = testing.allocator;
    for ([_]bool{ false, true }) |cached| {
        var tmp = testing.tmpDir(.{});
        defer tmp.cleanup();
        var fixture = try Fixture.init(alloc, &tmp);
        defer fixture.deinit();
        try b5Profile(&fixture, b5_lane);
        try fixture.write("hub/config/model_limits.json", b5_limits_json);

        const responses = [_]http_mock.Response{ b5Json(b5_live_catalog_json), b5Sse() };
        var server = try http_mock.Server.initSeqOwned(alloc, &responses);
        defer server.deinit();
        const base = try server.urlAlloc(alloc, "/v1");
        defer alloc.free(base);
        const cache = try std.fmt.allocPrint(alloc, "{{\"schema\":1,\"base_url\":{f},\"fetched_at_ms\":1,\"models\":2}}\n{s}", .{ std.json.fmt(base, .{}), b5_live_catalog_json });
        defer alloc.free(cache);
        if (cached) try fixture.write("home/.pz/hub-catalog.json", cache);
        var env_buf: [3]EnvPair = undefined;
        const thr = try server.spawn();
        var run = try fixture.run(&.{ "-nt", "-p", "say hi in one word", "--file-catalog" }, b5Env(&fixture, &env_buf, base));
        defer run.deinit(alloc);
        try server.join(thr);
        errdefer std.debug.print("B5C-FILE-RUN: cached {}\n", .{cached});

        if (run.code == 0) try fail("a run whose model only the hub lists exited 0 with --file-catalog", run);
        if (server.requestCount() != 0) try fail("--file-catalog reached the hub", run);
        if (std.mem.indexOf(u8, run.stderr, "Hub model \"" ++ b5_lane ++ "\" is not in the hub's catalog") == null) try fail("the error does not name the model", run);
        if (cached) {
            const after = try tmp.dir.readFileAlloc(iog.get(), "home/.pz/hub-catalog.json", alloc, .limited(1 << 20));
            defer alloc.free(after);
            try testing.expectEqualStrings(cache, after);
        } else {
            const absent = tmp.dir.readFileAlloc(iog.get(), "home/.pz/hub-catalog.json", alloc, .limited(1 << 20));
            if (absent) |text| {
                alloc.free(text);
                try fail("--file-catalog wrote pz's catalog cache", run);
            } else |err| try testing.expectEqual(error.FileNotFound, err);
        }
    }
}

test "B5-RUN-4 the file catalog's qualified ids reach the hub once prefixed" {
    // `hub01/qwen3.8-27b-nvfp4` is written with its provider in the file; the
    // hub routes `hub01/<model>`, and `hub01/hub01/...` reaches nothing.
    const alloc = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var fixture = try Fixture.init(alloc, &tmp);
    defer fixture.deinit();
    try b5Profile(&fixture, "hub01/qwen3.8-27b-nvfp4");

    const responses = [_]http_mock.Response{b5Sse()};
    var server = try http_mock.Server.initSeqOwned(alloc, &responses);
    defer server.deinit();
    const base = try server.urlAlloc(alloc, "/v1");
    defer alloc.free(base);
    var env_buf: [3]EnvPair = undefined;
    const thr = try server.spawn();
    var run = try fixture.run(&.{ "-nt", "-p", "say hi in one word" }, b5Env(&fixture, &env_buf, base));
    defer run.deinit(alloc);
    try server.join(thr);
    try expectRunClean(run);
    if (server.requestCount() != 1) try fail("the run reached the hub for more than the turn", run);
    const turn = server.request(0);
    if (std.mem.indexOf(u8, turn, "\"model\":\"hub01/qwen3.8-27b-nvfp4\"") == null) {
        std.debug.print("B5-RUN-4: the turn was:\n{s}\n", .{turn});
        try fail("the turn does not name hub01's lane once prefixed", run);
    }
    if (std.mem.indexOf(u8, turn, "hub01/hub01/") != null) try fail("the turn carries a doubled provider prefix", run);
}
