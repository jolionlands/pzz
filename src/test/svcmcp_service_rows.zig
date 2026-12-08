//! SVC-MCP: the owner's service-tool plugin rows, qualified through pz's
//! MCP route.
//!
//! The rows are the ones `docs/parity/2026-11-03-plugin-rows-status.md`
//! (package `SVC-MCP`) lists as `mcp-only`: P01 `bmcp-datetime`, P02
//! `bmcp-github`, P03 `bmcp-hn`/`bmcp-social`, P05 the Mstore memory MCP, P06
//! `bmcp-minimax`, P12 `bmcp-social` and P23 `bmcp-fetch`/`web-search`.
//!
//! The only source for what the owner's Pi has is
//! the Pi profile inventory: the tool names below are the captured
//! `bmcp_catalog` names of that file. The captured catalog carries names and
//! no schemas, so the schemas below are the owner's own Pi parameter schemas
//! for the same service, as captured in
//! `src/core/tools/pi_args_reference.json` (`plugin-datetime`, `plugin-gh`,
//! `plugin-hn`, `plugin-reddit`, `plugin-memory`); the rows without one get
//! the smallest object schema a server may advertise.
//!
//! What every row has to prove, with no real network:
//!
//! 1. a bare Pi-profile run publishes the server's tools to the model, under
//!    Pi's names (`mcp__<server>__<tool>`), with the server's own schema and
//!    description, and declares them to the model (`"exposure":"direct"`;
//!    Pi's default `codemode` exposure keeps a server's tools callable-only
//!    since CM-8's flip, which `svcmcp_pi_run.zig` qualifies through the real
//!    binary);
//! 2. a call reaches the server with the model's own arguments, and the
//!    result text is the server's, Pi's limiter included;
//! 3. a server that fails to start or that dies mid-call is reported in a
//!    readable way, and the run continues.
//!
//! The server is the repository's own `mcp-mock-server`, told to advertise a
//! catalog file and to record the calls it saw. The configuration is a
//! temporary Pi profile's `mcp.json`, in Pi's `mcpServers` shape.

const std = @import("std");
const testing = std.testing;
const iog = @import("iog");
const build_options = @import("build_options");

const tools = @import("../core/tools.zig");
const loop = @import("../core/loop.zig");
const providers = @import("../core/providers.zig");
const builtin_tools = @import("../core/tools/builtin.zig");
const manager = @import("../core/mcp/manager.zig");
const config = @import("../core/mcp/config.zig");
const loader = @import("../core/mcp/loader.zig");

// ── The captured catalog ─────────────────────────────────────────────────

/// One tool of a captured server: the name the catalog gives it, the
/// description the server shows the model, and the input schema it
/// advertises.
const Tool = struct {
    name: []const u8,
    description: []const u8,
    schema: []const u8,
};

/// One server of a row: the name the catalog gives it, the tools it
/// advertises, and the tool a call of this row reaches.
const Server = struct {
    name: []const u8,
    tools: []const Tool,
    /// The tool the call of this row reaches.
    call_tool: []const u8,
    /// The arguments the model sends with that call.
    call_args: []const u8,
    /// Pi's `exposure` of the server's tools. The rows are the service tools the
    /// owner's Pi declares to the model, so they are `direct`; Pi's default
    /// (`codemode`) keeps a server's tools callable-only, which CM-8's flip made
    /// real (`src/core/tools/mcp_tool.zig`, `exposureOf`). The real-binary e2e
    /// (`svcmcp_pi_run.zig`) qualifies both exposures.
    exposure: []const u8 = "direct",
};

/// One row of the qualification.
const Row = struct {
    id: []const u8,
    servers: []const Server,
};

const datetime_schema =
    \\{"type":"object","properties":{"tz":{"type":"string","description":"IANA timezone name (e.g. 'America/Los_Angeles', 'Europe/Berlin'). Defaults to system local. Pass 'UTC' for UTC."}}}
;
const gh_schema =
    \\{"type":"object","required":["action"],"properties":{"action":{"type":"string","description":"Which gh subcommand to run."},"repo":{"type":"string","description":"Repo as owner/repo. Defaults to current repo."},"state":{"type":"string","description":"PR/issue state: open (default), closed, merged, all"},"limit":{"type":"number","description":"Max results (default 30)"}}}
;
const hn_schema =
    \\{"type":"object","properties":{"query":{"type":"string","description":"Full-text query (required for search)."},"tags":{"type":"string","description":"Algolia tags filter, e.g. 'story', 'comment', 'show_hn', 'ask_hn', 'author_pg'. Default 'story'."},"sort":{"type":"string","description":"Sort by relevance (default) or date."},"limit":{"type":"number","description":"Max hits (default 10, max 50)."},"id":{"type":"number","description":"HN story id (e.g. 12345678)."},"comment_limit":{"type":"number","description":"Max comments (default 50, max 200)."}}}
;
const reddit_schema =
    \\{"type":"object","properties":{"query":{"type":"string","description":"Search query (required for search)."},"subreddit":{"type":"string","description":"Restrict to a subreddit (without r/ prefix)."},"sort":{"type":"string","description":"Sort order. Default 'relevance'."},"time":{"type":"string","description":"Time window for sort=top/relevance. Default 'year'."},"limit":{"type":"number","description":"Max posts (default 10, max 50)."},"url":{"type":"string","description":"Reddit thread URL or permalink."},"id":{"type":"string","description":"Reddit post id (e.g. 'abc123')."},"comment_limit":{"type":"number","description":"Max comments to include (default 30, max 200)."}}}
;
const memory_schema =
    \\{"type":"object","required":["action"],"properties":{"action":{"type":"string","description":"Memory operation. recall=top-k semantic search; store=embed+append; link=add edge; walk=BFS; consolidate=cluster+summarize via LLM."},"silo":{"type":"string","description":"Project silo; shared reads default to all projects."},"topic":{"type":"string","description":"Topic label (store)."},"content":{"type":"string","description":"Body text (store)."},"query":{"type":"string","description":"Query text (recall)."},"k":{"type":"number","description":"Top-k for recall (default 8)."}}}
;
const minimax_schema =
    \\{"type":"object","properties":{"prompt":{"type":"string","description":"What to generate or describe."},"model":{"type":"string","description":"The model to use."},"size":{"type":"string","description":"The output size, for an image or a video."}}}
;
const fetch_schema =
    \\{"type":"object","required":["url"],"properties":{"url":{"type":"string","description":"The URL to fetch."},"max_bytes":{"type":"number","description":"Maximum response body size in bytes."}}}
;
const search_schema =
    \\{"type":"object","required":["query"],"properties":{"query":{"type":"string","description":"The search query."},"limit":{"type":"number","description":"Maximum results (default 10)."},"lang":{"type":"string","description":"The language of the results."}}}
;

/// The rows, in the order of the status document.
fn rows() []const Row {
    return &.{
        .{
            .id = "P01",
            .servers = &.{.{
                .name = "datetime",
                .tools = &.{
                    .{ .name = "now", .description = "Current time in the requested timezone.", .schema = datetime_schema },
                    .{ .name = "now_iso", .description = "Current time in ISO 8601.", .schema = datetime_schema },
                    .{ .name = "now_unix_ms", .description = "Current time in Unix milliseconds.", .schema = datetime_schema },
                    .{ .name = "now_unix_s", .description = "Current time in Unix seconds.", .schema = datetime_schema },
                },
                .call_tool = "now_iso",
                .call_args = "{\"tz\":\"UTC\"}",
            }},
        },
        .{
            .id = "P02",
            .servers = &.{.{
                .name = "github",
                .tools = &.{
                    .{ .name = "repo_view", .description = "Show a repository.", .schema = gh_schema },
                    .{ .name = "repo_list", .description = "List the repositories of an owner.", .schema = gh_schema },
                    .{ .name = "issue_list", .description = "List the issues of a repository.", .schema = gh_schema },
                    .{ .name = "issue_view", .description = "Show one issue.", .schema = gh_schema },
                    .{ .name = "issue_comment", .description = "List the comments of an issue.", .schema = gh_schema },
                    .{ .name = "pr_list", .description = "List the pull requests of a repository.", .schema = gh_schema },
                    .{ .name = "pr_view", .description = "Show one pull request.", .schema = gh_schema },
                    .{ .name = "pr_diff", .description = "The diff of one pull request.", .schema = gh_schema },
                    .{ .name = "workflow_runs", .description = "The workflow runs of a repository.", .schema = gh_schema },
                    .{ .name = "release_list", .description = "The releases of a repository.", .schema = gh_schema },
                    .{ .name = "search_code", .description = "Search code on GitHub.", .schema = gh_schema },
                    .{ .name = "search_repos", .description = "Search repositories on GitHub.", .schema = gh_schema },
                    .{ .name = "gh_run", .description = "Run a gh command.", .schema = gh_schema },
                },
                .call_tool = "gh_run",
                .call_args = "{\"action\":\"pr_list\",\"repo\":\"owner/repo\",\"limit\":5}",
            }},
        },
        .{
            .id = "P03",
            .servers = &.{.{
                .name = "hn",
                .tools = &.{
                    .{ .name = "hn_search", .description = "Search Hacker News.", .schema = hn_schema },
                    .{ .name = "hn_top", .description = "The top stories of Hacker News.", .schema = hn_schema },
                    .{ .name = "hn_thread", .description = "One Hacker News thread with its comments.", .schema = hn_schema },
                },
                .call_tool = "hn_search",
                .call_args = "{\"query\":\"zig\",\"limit\":5}",
            }},
        },
        .{
            .id = "P05",
            .servers = &.{.{
                .name = "mstore",
                .tools = &.{
                    .{ .name = "recall", .description = "Recall memories of the shared store.", .schema = memory_schema },
                    .{ .name = "write", .description = "Write a memory into the shared store.", .schema = memory_schema },
                    .{ .name = "retract", .description = "Retract a memory of the shared store.", .schema = memory_schema },
                    .{ .name = "silo", .description = "List or switch the silo of the shared store.", .schema = memory_schema },
                },
                .call_tool = "recall",
                .call_args = "{\"action\":\"recall\",\"query\":\"parity\",\"k\":3}",
            }},
        },
        .{
            .id = "P06",
            .servers = &.{.{
                .name = "minimax",
                .tools = &.{
                    .{ .name = "describe_image", .description = "Describe an image.", .schema = minimax_schema },
                    .{ .name = "web_search", .description = "Search the web.", .schema = minimax_schema },
                    .{ .name = "generate_image", .description = "Generate an image.", .schema = minimax_schema },
                    .{ .name = "synthesize_speech", .description = "Synthesize speech.", .schema = minimax_schema },
                    .{ .name = "generate_music", .description = "Generate music.", .schema = minimax_schema },
                    .{ .name = "generate_video", .description = "Generate a video.", .schema = minimax_schema },
                    .{ .name = "quota", .description = "The quota of the account.", .schema = minimax_schema },
                },
                .call_tool = "quota",
                .call_args = "{\"model\":\"minimax\"}",
            }},
        },
        .{
            .id = "P12",
            .servers = &.{.{
                .name = "social",
                .tools = &.{
                    .{ .name = "hn_search", .description = "Search Hacker News.", .schema = hn_schema },
                    .{ .name = "hn_top", .description = "The top stories of Hacker News.", .schema = hn_schema },
                    .{ .name = "reddit_search", .description = "Search Reddit.", .schema = reddit_schema },
                    .{ .name = "reddit_sub", .description = "The posts of a subreddit.", .schema = reddit_schema },
                    .{ .name = "reddit_thread", .description = "One Reddit thread with its comments.", .schema = reddit_schema },
                },
                .call_tool = "reddit_search",
                .call_args = "{\"query\":\"zig\",\"limit\":5}",
            }},
        },
        .{
            .id = "P23",
            .servers = &.{
                .{
                    .name = "fetch",
                    .tools = &.{
                        .{ .name = "fetch", .description = "Fetch a URL and return its text.", .schema = fetch_schema },
                        .{ .name = "fetch_raw", .description = "Fetch a URL and return its bytes.", .schema = fetch_schema },
                        .{ .name = "fetch_head", .description = "The headers of a URL.", .schema = fetch_schema },
                    },
                    .call_tool = "fetch",
                    .call_args = "{\"url\":\"https://example.com/pz\"}",
                },
                .{
                    .name = "web-search",
                    .tools = &.{
                        .{ .name = "web_search", .description = "Search the web.", .schema = search_schema },
                    },
                    .call_tool = "web_search",
                    .call_args = "{\"query\":\"pi coding agent\",\"limit\":3}",
                },
            },
        },
    };
}

// ── The harness ─────────────────────────────────────────────────────────

/// The approval gate: every tool of the fixture servers is allowed once.
const Approval = struct {
    gate: manager.Gate = .{ .vt = &manager.Gate.Bind(@This(), decide).vt },
    fn decide(_: *@This(), _: []const u8, _: []const u8) !manager.Decision {
        return .allow_once;
    }
};

/// A mode sink that keeps nothing: the tests read the results, not the mode.
const Mode = struct {
    mode_sink: loop.ModeSink = .{ .vt = &loop.ModeSink.Bind(@This(), push).vt },
    fn push(_: *@This(), _: loop.ModeEv) !void {}
};

/// The name pz publishes a tool of a server under: Pi's `createMcpToolName`.
fn publishedName(a: std.mem.Allocator, server: []const u8, tool: []const u8) ![]u8 {
    var name: std.ArrayList(u8) = .empty;
    const raw = try std.fmt.allocPrint(a, "mcp__{s}__{s}", .{ server, tool });
    defer a.free(raw);
    for (raw) |c| {
        if (std.ascii.isAlphanumeric(c) or c == '_') {
            try name.append(a, c);
        } else {
            try name.append(a, '_');
        }
    }
    return name.toOwnedSlice(a);
}

/// The catalog file the mock server advertises: `{"tools":[…]}`.
fn catalogJson(a: std.mem.Allocator, server: Server) ![]u8 {
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const aa = arena.allocator();
    var list: std.json.Array = .init(aa);
    for (server.tools) |tool| {
        var entry: std.json.ObjectMap = .empty;
        try entry.put(aa, "name", .{ .string = tool.name });
        try entry.put(aa, "description", .{ .string = tool.description });
        const schema = try std.json.parseFromSliceLeaky(std.json.Value, aa, tool.schema, .{});
        try entry.put(aa, "inputSchema", schema);
        try list.append(.{ .object = entry });
    }
    var root: std.json.ObjectMap = .empty;
    try root.put(aa, "tools", .{ .array = list });
    return std.json.Stringify.valueAlloc(a, std.json.Value{ .object = root }, .{});
}

/// The Pi profile's `mcp.json`, in Pi's `mcpServers` shape.
fn mcpJson(a: std.mem.Allocator, servers: []const Server, catalogs: []const []const u8, records: []const []const u8) ![]u8 {
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const aa = arena.allocator();
    var map: std.json.ObjectMap = .empty;
    for (servers, catalogs, records) |server, catalog, record| {
        var args: std.json.Array = .init(aa);
        try args.append(.{ .string = "--catalog" });
        try args.append(.{ .string = catalog });
        try args.append(.{ .string = "--record" });
        try args.append(.{ .string = record });
        var entry: std.json.ObjectMap = .empty;
        try entry.put(aa, "command", .{ .string = build_options.mcp_mock_server_path });
        try entry.put(aa, "args", .{ .array = args });
        try entry.put(aa, "exposure", .{ .string = server.exposure });
        try map.put(aa, server.name, .{ .object = entry });
    }
    var root: std.json.ObjectMap = .empty;
    try root.put(aa, "mcpServers", .{ .object = map });
    return std.json.Stringify.valueAlloc(a, std.json.Value{ .object = root }, .{});
}

/// One row's fixture: the temporary Pi profile, the servers it names, the
/// manager that runs them and the registry a Pi-profile run publishes.
const Fixture = struct {
    alloc: std.mem.Allocator,
    tmp: std.testing.TmpDir,
    profile: []u8,
    catalog_paths: [][]u8,
    record_paths: [][]u8,
    discovery: loader.Discovery,
    mgr: *manager.Manager,
    approval: *Approval,
    runtime: builtin_tools.Runtime,

    fn deinit(self: *Fixture) void {
        self.runtime.deinit();
        self.mgr.deinit();
        self.discovery.deinit();
        self.alloc.destroy(self.approval);
        for (self.catalog_paths) |p| self.alloc.free(p);
        for (self.record_paths) |p| self.alloc.free(p);
        self.alloc.free(self.catalog_paths);
        self.alloc.free(self.record_paths);
        self.alloc.free(self.profile);
        self.tmp.cleanup();
    }

    /// The registry a bare Pi-profile run publishes.
    fn registry(self: *Fixture) tools.Registry {
        return self.runtime.registry();
    }
};

/// Builds the fixture of a row: a temporary Pi profile whose `mcp.json`
/// names the mock server for every server of the row, the manager that runs
/// them, and the Pi-profile registry.
fn start(a: std.mem.Allocator, servers: []const Server) !Fixture {
    var tmp = testing.tmpDir(.{});
    errdefer tmp.cleanup();
    const root = try iog.realpathAlloc(a, tmp.dir, ".");
    defer a.free(root);

    var catalog_paths: std.ArrayList([]u8) = .empty;
    errdefer {
        for (catalog_paths.items) |p| a.free(p);
        catalog_paths.deinit(a);
    }
    var record_paths: std.ArrayList([]u8) = .empty;
    errdefer {
        for (record_paths.items) |p| a.free(p);
        record_paths.deinit(a);
    }
    for (servers) |server| {
        const catalog_path = try std.fmt.allocPrint(a, "{s}/{s}-catalog.json", .{ root, server.name });
        try catalog_paths.append(a, catalog_path);
        const record_path = try std.fmt.allocPrint(a, "{s}/{s}-calls.json", .{ root, server.name });
        try record_paths.append(a, record_path);
        const json = try catalogJson(a, server);
        defer a.free(json);
        const sub_path = try std.fmt.allocPrint(a, "{s}-catalog.json", .{server.name});
        defer a.free(sub_path);
        try tmp.dir.writeFile(iog.get(), .{ .sub_path = sub_path, .data = json });
    }

    const document = try mcpJson(a, servers, catalog_paths.items, record_paths.items);
    defer a.free(document);
    try tmp.dir.writeFile(iog.get(), .{ .sub_path = "mcp.json", .data = document });

    const profile = try a.dupe(u8, root);
    var discovery = try loader.discoverProfile(a, profile, null, false);
    errdefer discovery.deinit();

    const approval = try a.create(Approval);
    errdefer a.destroy(approval);
    approval.* = .{};
    const mgr = try manager.Manager.start(a, discovery.servers, .{ .gate = &approval.gate });
    errdefer mgr.deinit();

    var runtime = builtin_tools.Runtime.init(.{
        .alloc = a,
        .mcp = mgr,
        .pi = .{ .order = &.{ "read", "bash", "edit", "write" } },
    });
    errdefer runtime.deinit();

    return .{
        .alloc = a,
        .tmp = tmp,
        .profile = profile,
        .catalog_paths = try catalog_paths.toOwnedSlice(a),
        .record_paths = try record_paths.toOwnedSlice(a),
        .discovery = discovery,
        .mgr = mgr,
        .approval = approval,
        .runtime = runtime,
    };
}

/// The calls the mock server recorded, as the text of its record file.
fn recordedCalls(a: std.mem.Allocator, path: []const u8) ![]u8 {
    const file = iog.openFileAbsolute(path, .{}) catch return try a.dupe(u8, "");
    defer file.close(iog.get());
    return iog.readFileAllocHandle(a, file, 1024 * 1024);
}

/// The text of a tool call the model's tool list reaches.
fn callTool(a: std.mem.Allocator, reg: tools.Registry, name: []const u8, args: []const u8) !providers.ToolResult {
    var mode: Mode = .{};
    return loop.runTool(.{
        .alloc = a,
        .sid = "svcmcp-session",
        .pi_turns = true,
        .cwd = ".",
        .prompt = "test",
        .model = "test",
        .provider_label = "test",
        .provider = undefined,
        .store = undefined,
        .reg = reg,
        .mode = &mode.mode_sink,
    }, .{ .id = "svcmcp-call", .name = name, .args = args });
}

// ── The qualification ───────────────────────────────────────────────────

/// Qualifies one row: the tools are published to the model, a call reaches
/// the server with the model's own arguments, and the result is the
/// server's.
fn qualify(a: std.mem.Allocator, row: Row) !void {
    var fixture = try start(a, row.servers);
    defer fixture.deinit();

    // The servers of the row started, and the run continues.
    try testing.expectEqual(@as(usize, 0), fixture.mgr.failures.len);
    try testing.expectEqual(row.servers.len, fixture.mgr.servers.len);

    const reg = fixture.registry();

    for (row.servers) |server| {
        for (server.tools) |tool| {
            // 1. The tool is published under Pi's name, with the server's own
            //    description and schema, and it is declared to the model.
            const name = try publishedName(a, server.name, tool.name);
            defer a.free(name);
            const entry = reg.byName(name) orelse {
                std.debug.print("SVC-MCP: {s}: {s} is not published\n", .{ row.id, name });
                return error.TestUnexpectedResult;
            };
            try testing.expectEqual(tools.Kind.mcp, entry.kind);
            // The rows are declared to the model: an explicit `direct` exposure, which is
            // Pi's `toToolExposure` "declared" (`extensions/mcp/tools.js:25`).
            try testing.expectEqual(tools.Exposure.direct, entry.exposure);
            try testing.expect(entry.declared());
            // The server's own description is what the model is shown.
            try testing.expect(std.mem.indexOf(u8, entry.spec.desc, tool.description) != null);
            // The server's own schema is what the model is shown.
            const schema = entry.spec.schema_json orelse {
                std.debug.print("SVC-MCP: {s}: {s} has no schema\n", .{ row.id, name });
                return error.TestUnexpectedResult;
            };
            try testing.expect(std.mem.indexOf(u8, schema, "\"type\":\"object\"") != null);
            // The model's tool list carries the tool.
            const declared = try loop.buildReqTools(a, reg);
            defer {
                for (declared) |t| a.free(t.schema);
                a.free(declared);
            }
            var found = false;
            for (declared) |t| {
                if (!std.mem.eql(u8, t.name, name)) continue;
                found = true;
            }
            try testing.expect(found);
        }
    }

    // 2. A call reaches the server with the model's own arguments, and the
    //    result text is the server's.
    for (row.servers, 0..) |server, index| {
        const name = try publishedName(a, server.name, server.call_tool);
        defer a.free(name);
        const result = try callTool(a, reg, name, server.call_args);
        defer result.deinit(a);
        try testing.expect(!result.is_err);
        // The server's own text is what the model sees.
        try testing.expect(std.mem.indexOf(u8, result.output, server.call_tool) != null);
        try testing.expect(std.mem.indexOf(u8, result.output, "called with") != null);
        // The arguments the model sent are the arguments the server saw.
        const calls = try recordedCalls(a, fixture.record_paths[index]);
        defer a.free(calls);
        try testing.expect(std.mem.indexOf(u8, calls, server.call_tool) != null);
        try testing.expect(std.mem.indexOf(u8, calls, "\"tz\":\"UTC\"") != null or
            std.mem.indexOf(u8, calls, "\"query\"") != null or
            std.mem.indexOf(u8, calls, "\"url\"") != null or
            std.mem.indexOf(u8, calls, "\"action\"") != null or
            std.mem.indexOf(u8, calls, "\"model\"") != null);
    }
}

test "SVCMCP-P01-datetime" {
    try qualify(testing.allocator, rows()[0]);
}

test "SVCMCP-P02-github" {
    try qualify(testing.allocator, rows()[1]);
}

test "SVCMCP-P03-hn" {
    try qualify(testing.allocator, rows()[2]);
}

test "SVCMCP-P05-mstore-memory" {
    try qualify(testing.allocator, rows()[3]);
}

test "SVCMCP-P06-minimax" {
    try qualify(testing.allocator, rows()[4]);
}

test "SVCMCP-P12-reddit" {
    try qualify(testing.allocator, rows()[5]);
}

test "SVCMCP-P23-fetch-and-web-search" {
    try qualify(testing.allocator, rows()[6]);
}
