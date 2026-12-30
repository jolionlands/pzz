//! P-48: Pi 1.4.0's `tool_search` tool (`dist/extensions/tool-search/tool.js`).
//!
//! The acceptance test `PI140-P48-tool-search` asserts the three things the
//! package promises:
//!
//! * the tool's description is Pi's, byte for byte;
//! * a query over the fixture catalogue returns the expected tools in Pi's BM25
//!   order, with the limit of 8;
//! * the matched tools are declared to the model on the **next** model call, and
//!   not on the current one.
//!
//! The other tests of the file cover the parts around it: Pi's tokenizer, the
//! limit, the other queries of the catalogue, and the activation of the tool
//! when a server's tools are deferred (Pi's `ensureDiscoveryActive`).
const std = @import("std");
const providers = @import("../core/providers.zig");
const tools = @import("../core/tools.zig");
const builtin_tools = @import("../core/tools/builtin.zig");
const tool_search = @import("../core/tools/tool_search.zig");
const mcp_tool = @import("../core/tools/mcp_tool.zig");
const pi_mode = @import("../app/pi_mode.zig");
const loop = @import("../core/loop.zig");
const manager = @import("../core/mcp/manager.zig");
const config = @import("../core/mcp/config.zig");
const session = @import("../core/session.zig");
const mock = @import("mcp_http_mock.zig");

const catalogue_json = @embedFile("p48_tool_search_catalogue.json");

const Mode = struct {
    mode_sink: loop.ModeSink = .{ .vt = &loop.ModeSink.Bind(@This(), push).vt },
    fn push(_: *@This(), _: loop.ModeEv) !void {}
};

const Approval = struct {
    gate: manager.Gate = .{ .vt = &manager.Gate.Bind(@This(), decide).vt },
    fn decide(_: *@This(), _: manager.Request) !manager.Decision {
        return .allow_once;
    }
};

fn opts(a: std.mem.Allocator, reg: tools.Registry, mode: *Mode) loop.Opts {
    return .{
        .alloc = a,
        .sid = "p48-session",
        .pi_turns = true,
        .cwd = ".",
        .prompt = "test",
        .model = "test",
        .provider_label = "test",
        .provider = undefined,
        .store = undefined,
        .reg = reg,
        .mode = &mode.mode_sink,
    };
}

/// The names of the tools the fixture query returns, in Pi's BM25 order.
///
/// The derivation (Pi's own ranker, run on `p48_tool_search_catalogue.json`):
///
/// The query "create a new issue in a repository" tokenizes to the four terms
/// `create`, `new`, `issue`, `repository` (Pi's `tokenize`: camelCase split,
/// non-alphanumerics split, stop words dropped, naive singular). The catalogue
/// has 16 documents; their token counts (the document length) are
///
///     mcp__github__create_issue        23      mcp__github__update_issue    19
///     mcp__github__list_issues         15      mcp__jira__add_comment       18
///     mcp__github__search_issues       15      mcp__linear__list_issues     17
///     mcp__github__create_pull_request 25      mcp__asana__create_task      19
///     mcp__jira__create_issue          22      mcp__slack__post_message     18
///     mcp__jira__transition_issue      17      mcp__slack__list_channels    12
///     mcp__linear__create_issue        19      mcp__notion__create_page     19
///     mcp__weather__forecast           13      mcp__files__search_files     18
///
/// so the average length is 289 / 16 = 18.0625. The inverse document frequency
/// of a term is `ln(1 + (N - df + 0.5) / (df + 0.5))` with N = 16:
///
///     create     df=6  idf=0.961411
///     new        df=2  idf=1.916923
///     issue      df=9  idf=0.581922
///     repository df=2  idf=1.916923
///
/// The score of a document is the sum over the query terms of
/// `idf * (tf * (k1 + 1)) / (tf + k1 * (1 - b + b * length / average))` with
/// k1 = 1.2 and b = 0.75:
///
///     mcp__github__create_issue        1.427189 + 1.724119 + 0.993037 + 1.724119 = 5.868463
///     mcp__github__list_issues                            1.014563 + 2.059793 = 3.074356
///     mcp__github__update_issue                   1.877067 + 1.024721         = 2.901788
///     mcp__linear__create_issue        1.494171           + 1.024721         = 2.518892
///     mcp__jira__create_issue          1.443365           + 1.038556         = 2.481922
///     mcp__notion__create_page         1.494171                             = 1.494171
///     mcp__asana__create_task          1.494171                             = 1.494171
///     mcp__github__create_pull_request 1.193062                             = 1.193062
///     mcp__jira__transition_issue                                    1.041333 = 1.041333
///     mcp__linear__list_issues                                       0.994920 = 0.994920
///     mcp__github__search_issues                                      0.948925 = 0.948925
///     mcp__jira__add_comment                                         0.915127 = 0.915127
///
/// Twelve documents score above zero; the limit of 8 keeps the first eight.
/// `mcp__notion__create_page` and `mcp__asana__create_task` score the same, and
/// the tie keeps the catalogue order (Pi's sort is stable).
fn expectedOrder() []const []const u8 {
    return &.{
        "mcp__github__create_issue",
        "mcp__github__list_issues",
        "mcp__github__update_issue",
        "mcp__linear__create_issue",
        "mcp__jira__create_issue",
        "mcp__notion__create_page",
        "mcp__asana__create_task",
        "mcp__github__create_pull_request",
    };
}

/// A JSON number as an integer.
fn jsonInt(value: std.json.Value) usize {
    return switch (value) {
        .integer => |number| @intCast(number),
        .float => |number| @intFromFloat(number),
        else => unreachable,
    };
}

/// The catalogue of the fixture, as the metadata the ranker reads.
fn fixtureMetas(a: std.mem.Allocator) !struct { query: []const u8, limit: usize, metas: []tool_search.Meta } {
    const parsed = try std.json.parseFromSlice(std.json.Value, a, catalogue_json, .{});
    defer parsed.deinit();
    const root = parsed.value.object;
    const query = root.get("query").?.string;
    const limit: usize = jsonInt(root.get("limit").?);
    const items = root.get("tools").?.array.items;
    const metas = try a.alloc(tool_search.Meta, items.len);
    for (items, metas) |item, *meta| {
        const object = item.object;
        var parameters: ?[]const u8 = null;
        if (object.get("parameters")) |schema| {
            parameters = try std.json.Stringify.valueAlloc(a, schema, .{});
        }
        meta.* = .{
            .name = object.get("name").?.string,
            .description = object.get("description").?.string,
            .parameters = parameters,
        };
    }
    return .{ .query = query, .limit = limit, .metas = metas };
}

test "PI140-P48-tool-search" {
    const a = std.testing.allocator;

    // 1. The description is Pi's, byte for byte (`TOOL_SEARCH_DESCRIPTION`).
    try std.testing.expectEqualStrings(
        "# Tool discovery\n\nSearches over deferred tool metadata with BM25 and exposes matching tools for the next model call.\n\nSome of the tools, such as tools of MCP servers, may not have been provided to you upfront, and you should use this tool (`tool_search`) to search for the required tools. For MCP tool discovery, always use `tool_search`.",
        tool_search.description,
    );
    try std.testing.expectEqualStrings("tool_search", tool_search.tool_name);
    try std.testing.expectEqual(@as(usize, 8), tool_search.default_limit);

    // 2. The BM25 order over the fixture catalogue, with the limit of 8.
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const alloc = arena.allocator();
    const fixture = try fixtureMetas(alloc);
    try std.testing.expectEqual(@as(usize, 8), fixture.limit);
    const loaded = try tool_search.search(alloc, fixture.metas, &.{}, fixture.query, fixture.limit);
    try std.testing.expectEqual(expectedOrder().len, loaded.len);
    for (loaded, expectedOrder()) |got, want| {
        try std.testing.expectEqualStrings(want, got.name);
    }

    // 3. The matched tools are declared on the next model call, not on the current one.
    var server = try mock.Server.init(a, .{});
    defer server.deinit();
    const url = try server.urlAlloc(a, "/mcp");
    defer a.free(url);
    const thread = try server.spawn();
    defer server.join(thread) catch @panic("P48 mock join failed");

    var approval: Approval = .{};
    var mgr = try manager.Manager.start(a, &.{.{ .name = "s", .command = "", .url = url, .exposure = .deferred, .timeout_ms = 2000 }}, .{ .gate = &approval.gate });
    defer mgr.deinit();
    var runtime = builtin_tools.Runtime.init(.{
        .alloc = a,
        .mcp = mgr,
        .pi = .{ .order = &.{"tool_search"} },
    });
    defer runtime.deinit();
    const reg = runtime.registry();

    // The tool itself is published with Pi's description and schema.
    const entry = reg.byName("tool_search") orelse return error.TestUnexpectedResult;
    try std.testing.expectEqualStrings(tool_search.description, entry.spec.desc);
    try std.testing.expectEqualStrings(tool_search.schema_json, entry.spec.schema_json orelse return error.TestUnexpectedResult);

    // The current model call: the deferred MCP tools are not declared yet.
    const before = try loop.buildReqTools(alloc, reg);
    try std.testing.expectEqual(@as(usize, 1), before.len);
    try std.testing.expectEqualStrings("tool_search", before[0].name);

    // The search loads the match.
    var mode: Mode = .{};
    const result = try loop.runTool(opts(a, reg, &mode), .{
        .id = "search-1",
        .name = "tool_search",
        .args = "{\"query\":\"echo\"}",
    });
    defer result.deinit(a);
    try std.testing.expect(!result.is_err);
    const echo_description = reg.byName("mcp__s__echo").?.spec.desc;
    const expected_text = try std.fmt.allocPrint(alloc, "Loaded 1 tool. They are available from your next call:\n- mcp__s__echo: {s}", .{echo_description});
    try std.testing.expectEqualStrings(expected_text, result.output);
    try std.testing.expectEqualStrings("{\"loaded\":[\"mcp__s__echo\"]}", result.details_json orelse return error.TestUnexpectedResult);

    // The shared entry is not mutated: it keeps its exposure.
    const echo = reg.byName("mcp__s__echo") orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(tools.Exposure.deferred, echo.exposure);
    try std.testing.expect(!echo.declared());

    // The next model call declares the loaded tool, and only that one.
    const after = try loop.buildReqTools(alloc, reg);
    try std.testing.expectEqual(@as(usize, 2), after.len);
    try std.testing.expectEqualStrings("tool_search", after[0].name);
    try std.testing.expectEqualStrings("mcp__s__echo", after[1].name);
}

/// The provider of the loop test: it answers the first turn with a `tool_search`
/// call and records the tool list every request carries.
const Scripted = struct {
    const StreamImpl = struct {
        stream: providers.Stream = .{ .vt = &providers.Stream.Bind(@This(), @This().next, @This().deinit).vt },
        evs: []const providers.Event = &.{},
        idx: usize = 0,
        fn next(self: *@This()) !?providers.Event {
            if (self.idx >= self.evs.len) return null;
            const ev = self.evs[self.idx];
            self.idx += 1;
            return ev;
        }
        fn deinit(_: *@This()) void {}
    };

    provider: providers.Provider = .{ .vt = &providers.Provider.Bind(@This(), @This().start).vt },
    stream_impl: StreamImpl = .{},
    turns: []const []const providers.Event,
    start_ct: usize = 0,
    /// The tool names of every request, in order. The names are copied: the
    /// request carries the loop's tool list, and the loop rebuilds that list
    /// when `tool_search` loads tools.
    requests: [4][16][]const u8 = undefined,
    request_len: [4]usize = @splat(0),

    fn start(self: *@This(), req: providers.Request) !*providers.Stream {
        if (self.start_ct >= self.turns.len) return error.TestUnexpectedResult;
        if (req.tools.len > self.requests[self.start_ct].len) return error.TestUnexpectedResult;
        for (req.tools, 0..) |tool, index| self.requests[self.start_ct][index] = tool.name;
        self.request_len[self.start_ct] = req.tools.len;
        self.stream_impl = .{ .evs = self.turns[self.start_ct] };
        self.start_ct += 1;
        return &self.stream_impl.stream;
    }
};

/// A store that keeps nothing: the loop test reads the requests, not the session.
const Store = struct {
    const ReaderImpl = struct {
        reader: session.Reader = .{ .vt = &session.Reader.Bind(@This(), @This().next, @This().deinit).vt },
        fn next(_: *@This()) !?session.Event {
            return null;
        }
        fn deinit(_: *@This()) void {}
    };
    session_store: session.SessionStore = .{ .vt = &session.SessionStore.Bind(@This(), @This().append, @This().replay, @This().deinit).vt },
    rdr: ReaderImpl = .{},
    fn append(_: *@This(), _: []const u8, _: session.Event) !void {}
    fn replay(self: *@This(), _: []const u8) !*session.Reader {
        return &self.rdr.reader;
    }
    fn deinit(_: *@This()) void {}
};

test "PI140-P48-tool-search-next-call" {
    const a = std.testing.allocator;
    var server = try mock.Server.init(a, .{});
    defer server.deinit();
    const url = try server.urlAlloc(a, "/mcp");
    defer a.free(url);
    const thread = try server.spawn();
    defer server.join(thread) catch @panic("P48 mock join failed");

    var approval: Approval = .{};
    var mgr = try manager.Manager.start(a, &.{.{ .name = "s", .command = "", .url = url, .exposure = .deferred, .timeout_ms = 2000 }}, .{ .gate = &approval.gate });
    defer mgr.deinit();
    var runtime = builtin_tools.Runtime.init(.{
        .alloc = a,
        .mcp = mgr,
        .pi = .{ .order = &.{"tool_search"} },
    });
    defer runtime.deinit();

    // The first turn calls `tool_search`; the second one ends the run.
    const first = [_]providers.Event{
        .{ .tool_call = .{ .id = "search-1", .name = "tool_search", .args = "{\"query\":\"echo\"}" } },
        .{ .stop = .{ .reason = .tool } },
    };
    const second = [_]providers.Event{.{ .stop = .{ .reason = .done } }};
    const turns = [_][]const providers.Event{&first, &second};
    var provider = Scripted{ .turns = &turns };
    var store = Store{};
    var mode: Mode = .{};

    _ = try loop.run(.{
        .alloc = a,
        .sid = "p48-loop",
        .pi_turns = true,
        .prompt = "find the echo tool",
        .model = "test",
        .provider_label = "test",
        .provider = &provider.provider,
        .store = &store.session_store,
        .reg = runtime.registry(),
        .mode = &mode.mode_sink,
        .max_turns = 4,
    });

    // Two requests: the one that carried the search, and the one after it.
    try std.testing.expectEqual(@as(usize, 2), provider.start_ct);
    // The request that carried the search declares the search tool only: the
    // deferred MCP tools are not declared yet.
    try std.testing.expectEqual(@as(usize, 1), provider.request_len[0]);
    try std.testing.expectEqualStrings("tool_search", provider.requests[0][0]);
    // The next request declares the tool the search loaded.
    try std.testing.expectEqual(@as(usize, 2), provider.request_len[1]);
    try std.testing.expectEqualStrings("tool_search", provider.requests[1][0]);
    try std.testing.expectEqualStrings("mcp__s__echo", provider.requests[1][1]);
}

/// The other queries Pi's own ranker answers on the same catalogue. They are
/// the cross-check of the port: the tokeniser, the BM25 score and the tie
/// order all have to agree with Pi.
fn expectedOrders() []const struct { query: []const u8, names: []const []const u8 } {
    return &.{
        .{
            .query = "post a message to a slack channel",
            .names = &.{ "mcp__slack__post_message", "mcp__slack__list_channels" },
        },
        .{
            .query = "search files by name",
            .names = &.{ "mcp__files__search_files", "mcp__github__search_issues", "mcp__asana__create_task" },
        },
        .{
            .query = "create issue",
            .names = &.{
                "mcp__linear__create_issue",
                "mcp__jira__create_issue",
                "mcp__github__create_issue",
                "mcp__notion__create_page",
                "mcp__asana__create_task",
                "mcp__github__create_pull_request",
                "mcp__jira__transition_issue",
                "mcp__github__update_issue",
            },
        },
    };
}

test "PI140-P48-tool-search-queries" {
    const a = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const alloc = arena.allocator();
    const fixture = try fixtureMetas(alloc);
    for (expectedOrders()) |expected| {
        const loaded = try tool_search.search(alloc, fixture.metas, &.{}, expected.query, fixture.limit);
        try std.testing.expectEqual(expected.names.len, loaded.len);
        for (loaded, expected.names) |got, want| {
            try std.testing.expectEqualStrings(want, got.name);
        }
    }
}

test "PI140-P48-tool-search-tokenize" {    const a = std.testing.allocator;
    // Pi's `tokenize`: camelCase split, non-alphanumerics split, stop words
    // dropped, and the naive singular form.
    const cases = [_]struct { text: []const u8, want: []const []const u8 }{
        .{ .text = "mcp__github__create_issue", .want = &.{ "mcp", "github", "create", "issue" } },
        .{ .text = "create a new issue in a repository", .want = &.{ "create", "new", "issue", "repository" } },
        .{ .text = "readFile", .want = &.{ "read", "file" } },
        .{ .text = "HTTPServer", .want = &.{ "http", "server" } },
        .{ .text = "issues and searches and boxes", .want = &.{ "issue", "search", "box" } },
        .{ .text = "queries and stories and ties", .want = &.{ "query", "story", "tie" } },
        .{ .text = "the a an and are", .want = &.{} },
    };
    for (cases) |case| {
        const terms = try tool_search.tokenize(a, case.text);
        defer a.free(terms);
        defer for (terms) |term| a.free(term);
        try std.testing.expectEqual(case.want.len, terms.len);
        for (terms, case.want) |got, want| try std.testing.expectEqualStrings(want, got);
    }
}

test "PI140-P48-tool-search-limit" {
    const a = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const alloc = arena.allocator();
    const fixture = try fixtureMetas(alloc);

    // Pi's limit of 8 keeps the eight best matches; a smaller limit keeps fewer.
    const limited = try tool_search.search(alloc, fixture.metas, &.{}, fixture.query, 3);
    try std.testing.expectEqual(@as(usize, 3), limited.len);
    try std.testing.expectEqualStrings("mcp__github__create_issue", limited[0].name);
    try std.testing.expectEqualStrings("mcp__github__list_issues", limited[1].name);
    try std.testing.expectEqualStrings("mcp__github__update_issue", limited[2].name);

    // A tool that is active already is not searched again.
    const active = [_][]const u8{"mcp__github__create_issue"};
    const again = try tool_search.search(alloc, fixture.metas, &active, fixture.query, fixture.limit);
    try std.testing.expectEqual(@as(usize, 8), again.len);
    try std.testing.expectEqualStrings("mcp__github__list_issues", again[0].name);
    for (again) |tool| try std.testing.expect(!std.mem.eql(u8, tool.name, "mcp__github__create_issue"));
}

/// Whether the tool list holds a name.
fn holds(list: []const []const u8, name: []const u8) bool {
    for (list) |item| {
        if (std.mem.eql(u8, item, name)) return true;
    }
    return false;
}

/// Whether the declared tools hold a name.
fn declares(list: []const providers.Tool, name: []const u8) bool {
    for (list) |tool| {
        if (std.mem.eql(u8, tool.name, name)) return true;
    }
    return false;
}

// Pi's `ensureDiscoveryActive` (`extensions/mcp/index.js:389-428`): the tools that
// are not declared to the model are reached through a discovery tool, and the
// tool that reaches them is activated.
//
// `tool_search` is a built-in extension: Pi registers it inactive
// (`extensions/tool-search/index.js`), so it is active only when the run names
// it or when a server's tools are deferred.
test "PI140-P48-tool-search-activation" {
    const a = std.testing.allocator;

    // Without a deferred server the tool stays inactive.
    var plain = try pi_mode.selectTools(a, null, .{}, &.{});
    defer plain.deinit();
    try std.testing.expect(!holds(plain.active, "tool_search"));

    // A server whose tools are deferred activates it.
    var deferred = try pi_mode.selectTools(a, null, .{ .deferred_mcp_tools = true }, &.{});
    defer deferred.deinit();
    try std.testing.expect(holds(deferred.active, "tool_search"));
    // It is the last of the active tools, as in Pi (`[...active, ...activate]`).
    try std.testing.expectEqualStrings("tool_search", deferred.active[deferred.active.len - 1]);

    // An allowlist that does not name it leaves it unregistered, and Pi cannot
    // activate a tool that is not registered either.
    var listed = try pi_mode.selectTools(a, null, .{ .tools_raw = "read", .deferred_mcp_tools = true }, &.{});
    defer listed.deinit();
    try std.testing.expect(!holds(listed.active, "tool_search"));

    // The exposure of the servers decides. A deferred server needs the tool; a
    // direct or a hidden one does not.
    const deferred_server = [_]config.ServerConfig{.{ .name = "s", .command = "c", .exposure = .deferred }};
    const direct_server = [_]config.ServerConfig{.{ .name = "s", .command = "c", .exposure = .direct }};
    const hidden_server = [_]config.ServerConfig{.{ .name = "s", .command = "c", .exposure = .hidden }};
    try std.testing.expect(mcp_tool.needsToolSearch(&deferred_server));
    try std.testing.expect(!mcp_tool.needsToolSearch(&direct_server));
    try std.testing.expect(!mcp_tool.needsToolSearch(&hidden_server));

    // A single tool with the deferred exposure needs it as well
    // (`toolExposure`, `extensions/mcp/config.js`).
    const one_tool = [_]config.ServerConfig{.{
        .name = "s",
        .command = "c",
        .exposure = .direct,
        .tool_exposures = &.{.{ .pattern = "read", .exposure = .deferred }},
    }};
    try std.testing.expect(mcp_tool.needsToolSearch(&one_tool));
}

// The whole path of a deferred server: the tool is active, the server's tools
// are not declared to the model, and a search declares them for the next model
// call.
test "PI140-P48-tool-search-deferred-server" {
    const a = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const alloc = arena.allocator();

    var server = try mock.Server.init(a, .{});
    defer server.deinit();
    const url = try server.urlAlloc(a, "/mcp");
    defer a.free(url);
    const thread = try server.spawn();
    defer server.join(thread) catch @panic("P48 mock join failed");

    var approval: Approval = .{};
    var mgr = try manager.Manager.start(a, &.{.{ .name = "s", .command = "", .url = url, .exposure = .deferred, .timeout_ms = 2000 }}, .{ .gate = &approval.gate });
    defer mgr.deinit();

    // The run selects its tools with Pi's rules, and the server's deferred tools
    // activate the search tool.
    var selected = try pi_mode.selectTools(a, null, .{ .deferred_mcp_tools = true }, &.{});
    defer selected.deinit();
    try std.testing.expect(holds(selected.active, "tool_search"));

    var runtime = builtin_tools.Runtime.init(.{
        .alloc = a,
        .mcp = mgr,
        .pi = selected.mode,
    });
    defer runtime.deinit();
    const reg = runtime.registry();

    // The registry publishes the search tool and the server's tools; only the
    // search tool is declared to the model.
    const entry = reg.byName("tool_search") orelse return error.TestUnexpectedResult;
    try std.testing.expectEqualStrings(tool_search.description, entry.spec.desc);
    const before = try loop.buildReqTools(alloc, reg);
    try std.testing.expect(declares(before, "tool_search"));
    try std.testing.expect(!declares(before, "mcp__s__echo"));

    // The search loads the server's tool, and the next model call declares it.
    var mode: Mode = .{};
    const result = try loop.runTool(opts(a, reg, &mode), .{
        .id = "search-1",
        .name = "tool_search",
        .args = "{\"query\":\"echo\"}",
    });
    defer result.deinit(a);
    try std.testing.expect(!result.is_err);
    try std.testing.expectEqualStrings("{\"loaded\":[\"mcp__s__echo\"]}", result.details_json orelse return error.TestUnexpectedResult);

    const after = try loop.buildReqTools(alloc, reg);
    try std.testing.expect(declares(after, "tool_search"));
    try std.testing.expect(declares(after, "mcp__s__echo"));
}

const hub_tool = @import("../core/tools/hub_tool.zig");

/// One row of the P41 snapshot: a label, then the names with `hub_` written as `~`.
fn p41Row(a: std.mem.Allocator, text: *std.ArrayList(u8), label: []const u8, names: []const []const u8) !void {
    if (text.items.len != 0) try text.append(a, '\n');
    try text.appendSlice(a, label);
    try text.append(a, ':');
    if (names.len == 0) try text.appendSlice(a, " (none)");
    for (names) |name| {
        try text.append(a, ' ');
        if (std.mem.startsWith(u8, name, "hub_")) {
            try text.append(a, '~');
            try text.appendSlice(a, name["hub_".len..]);
        } else try text.appendSlice(a, name);
    }
}

/// The names a request built from the registry declares, in request order.
fn p41Declared(a: std.mem.Allocator, reg: tools.Registry) ![]const []const u8 {
    const request = try loop.buildReqTools(a, reg);
    const names = try a.alloc([]const u8, request.len);
    for (request, names) |tool, *name| name.* = tool.name;
    return names;
}

/// The registered tools a request does not declare, in registry order.
fn p41Rest(a: std.mem.Allocator, reg: tools.Registry, declared: []const []const u8) ![]const []const u8 {
    var rest: std.ArrayList([]const u8) = .empty;
    for (reg.entries) |entry| {
        if (!holds(declared, entry.name)) try rest.append(a, entry.name);
    }
    return rest.items;
}

/// The names a `tool_search` result loaded (`details.loaded`), sorted: the rank order is the
/// ranker's own business (`PI140-P48-tool-search`).
fn p41Loaded(a: std.mem.Allocator, details: []const u8) ![]const []const u8 {
    const parsed = try std.json.parseFromSliceLeaky(std.json.Value, a, details, .{});
    const loaded = parsed.object.get("loaded") orelse return error.TestUnexpectedResult;
    const names = try a.alloc([]const u8, loaded.array.items.len);
    for (loaded.array.items, names) |item, *name| name.* = try a.dupe(u8, item.string);
    std.mem.sort([]const u8, names, {}, struct {
        fn before(_: void, left: []const u8, right: []const u8) bool {
            return std.mem.lessThan(u8, left, right);
        }
    }.before);
    return names;
}

// The owner's Hub extension registers four rarely used admin tools with
// `exposure: "deferred"`: registered but not declared until `tool_search` finds them. Pi 1.4.0 then
//
// - leaves such a tool out of the active set when it registers and when a `--tools` pattern
//   matches it (`_isActivatedOnRegistration`, `_isDeclarable`, `agent-session.js:2927-2940`,
//   `2954-2961`), but keeps a tool the run names (`options.activeToolNames`);
// - declares every tool of the active set (`_applyToolLoadout`, `agent-session.js:1171-1177`);
// - lets `tool_search` load the registered tools that are `deferred` and not active
//   (`searchAndLoad`, `extensions/tool-search/tool.js:141-149`);
// - hides, with `codemode.mode = "only"`, the declarations of direct tools only
//   (`hiddenDeclarations`, `extensions/codemode/tool.js:236-240`).
test "P41-hub-deferred: the rarely used Hub tools are registered, and a request declares them only once the run names them or tool_search loads them" {
    const gpa = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    var text: std.ArrayList(u8) = .empty;
    const registered = hub_tool.publicNames();

    // The owner's profile: `defaultTools: ["+tool_search"]` and the extension's twenty tools.
    {
        var selected = try pi_mode.selectTools(gpa, &.{"+tool_search"}, .{}, registered);
        defer selected.deinit();
        var runtime = builtin_tools.Runtime.init(.{ .alloc = gpa, .tool_mask = builtin_tools.mask_all, .tool_ceiling = builtin_tools.mask_all, .pi = selected.mode });
        defer runtime.deinit();
        const reg = runtime.registry();
        const before = try p41Declared(a, reg);
        try p41Row(a, &text, "profile declared", before);
        try p41Row(a, &text, "profile registered only", try p41Rest(a, reg, before));

        var sink: Mode = .{};
        const found = try loop.runTool(opts(gpa, reg, &sink), .{ .id = "p41-1", .name = "tool_search", .args = "{\"query\":\"supervisor\"}" });
        defer found.deinit(gpa);
        try std.testing.expect(!found.is_err);
        try p41Row(a, &text, "profile tool_search supervisor loaded", try p41Loaded(a, found.details_json orelse return error.TestUnexpectedResult));
        const after = try p41Declared(a, reg);
        var fresh: std.ArrayList([]const u8) = .empty;
        for (after) |name| {
            if (!holds(before, name)) try fresh.append(a, name);
        }
        try p41Row(a, &text, "profile declared next, new", fresh.items);
        // Nothing that was declared is lost.
        try std.testing.expectEqual(before.len + fresh.items.len, after.len);

        const again = try loop.runTool(opts(gpa, reg, &sink), .{ .id = "p41-2", .name = "tool_search", .args = "{\"query\":\"supervisor\"}" });
        defer again.deinit(gpa);
        try std.testing.expect(!again.is_err);
        try p41Row(a, &text, "profile tool_search again loaded", try p41Loaded(a, again.details_json orelse return error.TestUnexpectedResult));
    }

    const Case = struct { label: []const u8, defaults: ?[]const []const u8 = null, flags: pi_mode.ToolFlags = .{}, full: bool = true };
    for ([_]Case{
        // A pattern matches them, and they stay inactive.
        .{ .label = "--tools read,tool_search,hub_*", .flags = .{ .tools_raw = "read,tool_search,hub_*" } },
        // A name activates one of them, and Pi declares it. The pattern matches more that wait, so
        // the list brings the search with it.
        .{ .label = "--tools read,hub_supervisor_config,hub_s*", .flags = .{ .tools_raw = "read,hub_supervisor_config,hub_s*" } },
        // An excluded one is not registered at all.
        .{ .label = "--exclude-tools hub_supervisor_config", .defaults = &.{"+tool_search"}, .flags = .{ .exclude_raw = "hub_supervisor_config" }, .full = false },
        // A profile that does not name `tool_search` gets it: they would be out of reach.
        .{ .label = "no tool_search named", .full = false },
        // An excluded one stays away.
        .{ .label = "--exclude-tools tool_search", .flags = .{ .exclude_raw = "tool_search" }, .full = false },
    }) |case| {
        var selected = try pi_mode.selectTools(gpa, case.defaults, case.flags, registered);
        defer selected.deinit();
        var runtime = builtin_tools.Runtime.init(.{ .alloc = gpa, .tool_mask = builtin_tools.mask_all, .tool_ceiling = builtin_tools.mask_all, .pi = selected.mode });
        defer runtime.deinit();
        const reg = runtime.registry();
        const declared = try p41Declared(a, reg);
        if (case.full) {
            try p41Row(a, &text, try std.fmt.allocPrint(a, "{s} declared", .{case.label}), declared);
        } else {
            try p41Row(a, &text, try std.fmt.allocPrint(a, "{s} declared count", .{case.label}), &.{try std.fmt.allocPrint(a, "{d}", .{declared.len})});
        }
        try p41Row(a, &text, try std.fmt.allocPrint(a, "{s} registered only", .{case.label}), try p41Rest(a, reg, declared));
    }

    // `codemode.mode = "only"`: the direct tools a script can call are not declared, and a
    // deferred tool that was loaded is.
    {
        var selected = try pi_mode.selectTools(gpa, &.{ "+tool_search", "+codemode" }, .{ .codemode_mode = .only }, registered);
        defer selected.deinit();
        var runtime = builtin_tools.Runtime.init(.{ .alloc = gpa, .tool_mask = builtin_tools.mask_all, .tool_ceiling = builtin_tools.mask_all, .pi = selected.mode });
        defer runtime.deinit();
        const reg = runtime.registry();
        try p41Row(a, &text, "codemode only declared", try p41Declared(a, reg));
        try runtime.activation.activate(&.{ "hub_supervisor_list", "hub_supervisor_config" });
        try p41Row(a, &text, "codemode only declared after a load", try p41Declared(a, reg));
    }

    try (@import("ohsnap"){}).snap(@src(),
        \\[]u8
        \\  "profile declared: read bash edit write tool_search ~subagent_spawn ~subagent_status ~subagent_results ~subagent_send ~subagent_cancel ~subagent_wait
        \\profile registered only: ~supervisor_submit ~supervisor_status ~supervisor_results ~supervisor_list ~supervisor_cancel ~supervisor_resume ~supervisor_config ~supervisor_resolve ~supervisor_configure ~context_read ~model_limits ~audit_calls ~subagent_batch ~subagent_stats
        \\profile tool_search supervisor loaded: ~supervisor_cancel ~supervisor_config ~supervisor_configure ~supervisor_list ~supervisor_resolve ~supervisor_resume ~supervisor_status ~supervisor_submit
        \\profile declared next, new: ~supervisor_submit ~supervisor_status ~supervisor_list ~supervisor_cancel ~supervisor_resume ~supervisor_config ~supervisor_resolve ~supervisor_configure
        \\profile tool_search again loaded: ~supervisor_results
        \\--tools read,tool_search,hub_* declared: read tool_search ~subagent_spawn ~subagent_status ~subagent_results ~subagent_send ~subagent_cancel ~subagent_wait
        \\--tools read,tool_search,hub_* registered only: ~supervisor_submit ~supervisor_status ~supervisor_results ~supervisor_list ~supervisor_cancel ~supervisor_resume ~supervisor_config ~supervisor_resolve ~supervisor_configure ~context_read ~model_limits ~audit_calls ~subagent_batch ~subagent_stats
        \\--tools read,hub_supervisor_config,hub_s* declared: read ~supervisor_config ~subagent_spawn ~subagent_status ~subagent_results ~subagent_send ~subagent_cancel ~subagent_wait tool_search
        \\--tools read,hub_supervisor_config,hub_s* registered only: ~supervisor_submit ~supervisor_status ~supervisor_results ~supervisor_list ~supervisor_cancel ~supervisor_resume ~supervisor_resolve ~supervisor_configure ~subagent_batch ~subagent_stats
        \\--exclude-tools hub_supervisor_config declared count: 11
        \\--exclude-tools hub_supervisor_config registered only: ~supervisor_submit ~supervisor_status ~supervisor_results ~supervisor_list ~supervisor_cancel ~supervisor_resume ~supervisor_resolve ~supervisor_configure ~context_read ~model_limits ~audit_calls ~subagent_batch ~subagent_stats
        \\no tool_search named declared count: 11
        \\no tool_search named registered only: ~supervisor_submit ~supervisor_status ~supervisor_results ~supervisor_list ~supervisor_cancel ~supervisor_resume ~supervisor_config ~supervisor_resolve ~supervisor_configure ~context_read ~model_limits ~audit_calls ~subagent_batch ~subagent_stats
        \\--exclude-tools tool_search declared count: 10
        \\--exclude-tools tool_search registered only: ~supervisor_submit ~supervisor_status ~supervisor_results ~supervisor_list ~supervisor_cancel ~supervisor_resume ~supervisor_config ~supervisor_resolve ~supervisor_configure ~context_read ~model_limits ~audit_calls ~subagent_batch ~subagent_stats
        \\codemode only declared: codemode
        \\codemode only declared after a load: codemode ~supervisor_list ~supervisor_config"
    ).expectEqual(text.items);
}
