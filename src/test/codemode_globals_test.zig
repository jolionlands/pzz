//! CM-6: the globals a codemode script sees — `text`, `image`, `console.*`, `store`/`load`, `exit`,
//! `searchTools`, `describeTool` and `describeNamespace`.
//!
//! Plan: `docs/ux/2026-11-03-codemode-plan.md` §1.3 (the prelude, with Pi's file:line references),
//! §1.4 (the host half), §1.7 (how the items are rendered) and package CM-6. Selected with
//! `zig build test -Dtest-filter=CM6`.
//!
//! Every expected value comes from Pi 1.4.0's own code through `tools/codemode_globals_oracle.mjs`
//! (`codemode_globals_140.json`): Pi's `PRELUDE_SOURCE` runs in a `node:vm` realm with a recording
//! bridge, and `checkGlobals`/`createDiscoveryGlobals` are Pi's functions, extracted verbatim and
//! evaluated with Pi's own `toCodemodeIdentifier`, `renderToolSample`, `toCodemodeDeclaration`,
//! `Bm25Ranker` and `createToolSearchDocument`. Nothing here hard-codes a Pi string that the
//! fixture does not carry.
//!
//! The tests run the real engine (`src/core/codemode/engine.zig`, real QuickJS) with the embedded
//! prelude, and — where the fixture is a host-side call — the real `Discovery`
//! (`src/core/codemode/globals.zig`) over a catalogue built from the fixture's tool definitions. The
//! `searchTools` test goes through `bridge.serve`, so a `bridge("global", …)` request, the host's
//! answer and the prelude's `settle` are all exercised, not just the host function in isolation.

const std = @import("std");
const engine_mod = @import("../core/codemode/engine.zig");
const globals_mod = @import("../core/codemode/globals.zig");
const bridge = @import("../core/codemode/bridge.zig");
const render = @import("../core/codemode/render.zig");
const types = @import("../core/codemode/types.zig");
const catalogue_mod = @import("../core/tools/codemode_catalogue.zig");
const tool_search = @import("../core/tools/tool_search.zig");
const tools = @import("../core/tools.zig");

const Engine = engine_mod.Engine;
const testing = std.testing;

const fixture_json = @embedFile("codemode_globals_140.json");

// ---------------------------------------------------------------- the fixture

/// Pi's four caps (`prelude-source.js:34-43`), which the engine substitutes into `prelude.js`.
const CapsJson = struct {
    store_value: usize,
    store_total: usize,
    output_chars: usize,
    output_items: usize,

    fn caps(self: CapsJson, override: ?CapsOverride) engine_mod.Caps {
        const given = override orelse CapsOverride{};
        return .{
            .store_value_chars = given.store_value orelse self.store_value,
            .store_total_chars = given.store_total orelse self.store_total,
            .output_chars = given.output_chars orelse self.output_chars,
            .output_items = given.output_items orelse self.output_items,
        };
    }
};

/// A prelude case's smaller caps, for the limit tests that would otherwise need 16 MiB (plan §R7).
const CapsOverride = struct {
    store_value: ?usize = null,
    store_total: ?usize = null,
    output_chars: ?usize = null,
    output_items: ?usize = null,
};

const Done = struct {
    ok: bool,
    /// The value the prelude reported, as JSON text; null for `undefined`.
    value: ?[]const u8 = null,
    /// The `store()` writes the prelude reported, as JSON text; null when it reported none.
    writes: ?[]const u8 = null,
    /// The failure's name and message. The stack is not a fixture: it carries engine frames.
    @"error": ?ErrorInfo = null,
};

const ErrorInfo = struct {
    name: ?[]const u8 = null,
    message: []const u8,
};

const Case = struct {
    name: []const u8,
    code: []const u8,
    tools: std.json.Value = .null,
    globals: std.json.Value = .null,
    store: std.json.Value = .null,
    caps: ?CapsOverride = null,
    /// The `bridge("output", …)` items, in order.
    items: []const std.json.Value = &.{},
    calls: []const std.json.Value = &.{},
    done: Done,
};

const LimitCase = struct {
    code: []const u8,
    @"error": ErrorInfo,
};

const LimitsFixture = struct {
    value: LimitCase,
    total: LimitCase,
};

const OutputLimitsFixture = struct {
    chars: LimitCase,
    items: LimitCase,
};

const CheckDef = struct {
    name: []const u8,
    spread: bool = false,
};

const CheckCase = struct {
    definitions: []const CheckDef,
    @"error": ?[]const u8 = null,
};

const DiscoveryNamespace = struct {
    name: []const u8,
    description: ?[]const u8 = null,
    instructions: ?[]const u8 = null,
};

const DiscoveryTool = struct {
    name: []const u8,
    description: []const u8,
    parameters: std.json.Value,
    outputSchema: ?std.json.Value = null,
    namespace: ?DiscoveryNamespace = null,
};

const DiscoveryCase = struct {
    global: []const u8,
    args: []const std.json.Value,
    /// `JSON.stringify(value)`, or null for `undefined`.
    result: ?[]const u8 = null,
    @"error": ?[]const u8 = null,
};

const DiscoveryFixture = struct {
    tools: []const DiscoveryTool,
    cases: []const DiscoveryCase,
};

const Fixture = struct {
    source: std.json.Value,
    caps: CapsJson,
    prelude_body_matches_pi: bool,
    prelude_cases: []const Case,
    store_limits: LimitsFixture,
    output_limits: OutputLimitsFixture,
    checks: []const CheckCase,
    discovery: DiscoveryFixture,
};

fn loadFixture(a: std.mem.Allocator) !std.json.Parsed(Fixture) {
    return std.json.parseFromSlice(Fixture, a, fixture_json, .{});
}

fn caseByName(fixture: *const Fixture, name: []const u8) *const Case {
    for (fixture.prelude_cases) |*case| {
        if (std.mem.eql(u8, case.name, name)) return case;
    }
    @panic("the CM6 fixture lost a case");
}

// ---------------------------------------------------------------- running a prelude case

fn jsonText(a: std.mem.Allocator, value: std.json.Value) ![]u8 {
    return std.json.Stringify.valueAlloc(a, value, .{});
}

/// A real engine, with the fixture's caps and documents, and the case's script started.
fn initCase(engine: *Engine, a: std.mem.Allocator, fixture: *const Fixture, case: *const Case) !void {
    const tools_json = try jsonText(a, case.tools);
    defer a.free(tools_json);
    const globals_json = try jsonText(a, case.globals);
    defer a.free(globals_json);
    const store_json = try jsonText(a, case.store);
    defer a.free(store_json);
    engine.* = try Engine.init(a, .{
        .caps = fixture.caps.caps(case.caps),
        .tools_json = tools_json,
        .globals_json = globals_json,
        .store_json = store_json,
    });
    try engine.start(case.code);
}

fn expectOptionalText(expected: ?[]const u8, actual: ?[]const u8) !void {
    if (expected) |text| {
        try testing.expect(actual != null);
        try testing.expectEqualStrings(text, actual.?);
    } else {
        try testing.expect(actual == null);
    }
}

fn expectFailure(expected: ErrorInfo, actual: ?types.Failure) !void {
    const failure = actual orelse return error.ExpectedFailure;
    if (expected.name) |name| {
        try testing.expect(failure.name != null);
        try testing.expectEqualStrings(name, failure.name.?);
    } else {
        try testing.expect(failure.name == null);
    }
    try testing.expectEqualStrings(expected.message, failure.message);
}

/// The assertion every prelude case shares: the output items, the `done` report, no unanswered call.
fn expectCase(engine: *Engine, case: *const Case) !void {
    try testing.expectEqual(engine_mod.Drain.done, engine.drain());
    const report = engine.report();

    const items = engine.outputItems();
    try testing.expectEqual(case.items.len, items.len);
    for (case.items, items) |expected, item| {
        const kind = expected.object.get("kind").?.string;
        if (std.mem.eql(u8, kind, "text")) {
            switch (item) {
                .text => |text| try testing.expectEqualStrings(expected.object.get("text").?.string, text),
                else => return error.ExpectedTextItem,
            }
        } else if (std.mem.eql(u8, kind, "console")) {
            switch (item) {
                .console => |text| try testing.expectEqualStrings(expected.object.get("text").?.string, text),
                else => return error.ExpectedConsoleItem,
            }
        } else if (std.mem.eql(u8, kind, "image")) {
            switch (item) {
                .image => |image| {
                    try testing.expectEqualStrings(expected.object.get("data").?.string, image.data);
                    try testing.expectEqualStrings(expected.object.get("mimeType").?.string, image.mime_type);
                },
                else => return error.ExpectedImageItem,
            }
        } else return error.UnknownItemKind;
    }

    try testing.expectEqual(@as(usize, 0), engine.pendingCount());
    try testing.expectEqual(case.done.ok, report.ok);
    if (report.ok) {
        try expectOptionalText(case.done.value, report.value_json);
        // A successful run always reports its writes; Pi's `serializeWrites()` is `"[]"` when the
        // script wrote nothing (`prelude:325-329`).
        try expectOptionalText(case.done.writes, report.writes_json);
    } else {
        try expectFailure(case.done.@"error".?, report.failure);
    }
}

/// Runs one named fixture case to its end.
fn runCase(a: std.mem.Allocator, fixture: *const Fixture, name: []const u8) !void {
    const case = caseByName(fixture, name);
    var engine: Engine = undefined;
    try initCase(&engine, a, fixture, case);
    defer engine.deinit();
    try expectCase(&engine, case);
}

// ---------------------------------------------------------------- the prelude and the globals

test "CM6 prelude: the built-ins are frozen before the script runs" {
    const a = std.testing.allocator;
    var fixture = try loadFixture(a);
    defer fixture.deinit();
    // The case reports effects, not engine-specific error texts: `Array.prototype.toJSON` is a new
    // property on a frozen object (silently dropped in sloppy mode), `Object.prototype.toString` is
    // one of Pi's OVERRIDABLE accessors (throws Pi's own TypeError), a built-in global cannot be
    // replaced, and an Error subclass can still set `name` (the "override mistake" fixup).
    try runCase(a, &fixture.value, "lockdown");
}

test "CM6 globals: text() adds one item and returns nothing" {
    const a = std.testing.allocator;
    var fixture = try loadFixture(a);
    defer fixture.deinit();
    try runCase(a, &fixture.value, "text");
}

test "CM6 globals: console goes into one console_output block after everything else" {
    const a = std.testing.allocator;
    var fixture = try loadFixture(a);
    defer fixture.deinit();
    const case = caseByName(&fixture.value, "console");

    var engine: Engine = undefined;
    try initCase(&engine, a, &fixture.value, case);
    defer engine.deinit();
    try expectCase(&engine, case);

    // CM-4's `formatOutput` (Pi's `execute.js:263-284`) is what the model sees: the one text item
    // first, then every console line — five levels, arguments joined with spaces, Errors as
    // "Name: message" — in one trailing block. A dedicated arena owns the formatted items; the text
    // items themselves stay the engine's.
    var formatting = std.heap.ArenaAllocator.init(a);
    defer formatting.deinit();
    const formatted = try render.formatOutput(formatting.allocator(), engine.outputItems());
    try testing.expectEqual(@as(usize, 2), formatted.len);
    try testing.expectEqualStrings("first", formatted[0].text);
    try testing.expectEqualStrings(
        "<console_output>\na 1 {\"b\":2}\ninfo\nTypeError: bad\nError: boom\ndebug\n</console_output>",
        formatted[1].text,
    );
}

test "CM6 globals: exit() ends the script successfully with its writes" {
    const a = std.testing.allocator;
    var fixture = try loadFixture(a);
    defer fixture.deinit();
    // `text("before")` survives, `store("k", {a:1})` is reported, `text("after")` never runs.
    try runCase(a, &fixture.value, "exit");
    // Catching the private sentinel does not resume output: `finished` is already true.
    try runCase(a, &fixture.value, "exit-caught");

    const case = caseByName(&fixture.value, "exit");
    // The fixture is Pi's `serializeWrites()` output for this script.
    try testing.expectEqualStrings("[[\"k\",\"{\\\"a\\\":1}\"]]", case.done.writes.?);
}

test "CM6 globals: store/load round-trip, undefined deletes, limits are Pi's" {
    const a = std.testing.allocator;
    var fixture = try loadFixture(a);
    defer fixture.deinit();
    try runCase(a, &fixture.value, "store-round-trip");
    try runCase(a, &fixture.value, "store-name-error");
    // The small-cap cases prove the message and the `key + JSON` arithmetic; the default-cap cases
    // prove the numbers are Pi's 262144 and 1048576.
    try runCase(a, &fixture.value, "store-value-limit");
    try runCase(a, &fixture.value, "store-total-limit");

    var engine: Engine = undefined;
    const value_case = &fixture.value.store_limits.value;
    engine = try Engine.init(a, .{});
    defer engine.deinit();
    try engine.start(value_case.code);
    try testing.expectEqual(engine_mod.Drain.done, engine.drain());
    try expectFailure(value_case.@"error", engine.report().failure);
    try testing.expectEqualStrings(
        "store(\"k\") value has 262145 characters of JSON, more than the limit of 262144. " ++
            "store() is for small state such as IDs or summaries. Show images with image(), keep large data in variables, or write it to a file with a tool.",
        engine.report().failure.?.message,
    );

    var total_engine: Engine = undefined;
    const total_case = &fixture.value.store_limits.total;
    total_engine = try Engine.init(a, .{});
    defer total_engine.deinit();
    try total_engine.start(total_case.code);
    try testing.expectEqual(engine_mod.Drain.done, total_engine.drain());
    try expectFailure(total_case.@"error", total_engine.report().failure);
}

test "CM6 globals: a store value that is not JSON-serializable throws a TypeError" {
    const a = std.testing.allocator;
    var fixture = try loadFixture(a);
    defer fixture.deinit();
    // A function (JSON.stringify drops it) and a `toJSON` that throws: Pi's two messages.
    try runCase(a, &fixture.value, "store-not-serializable");
}

test "CM6 globals: image() accepts a base64 data URL and detects the type" {
    const a = std.testing.allocator;
    var fixture = try loadFixture(a);
    defer fixture.deinit();
    // PNG, JPEG, GIF and WebP headers; the declared mime types disagree on purpose.
    try runCase(a, &fixture.value, "image-detected");
}

test "CM6 globals: image() rejects remote URLs and bad base64" {
    const a = std.testing.allocator;
    var fixture = try loadFixture(a);
    defer fixture.deinit();
    try runCase(a, &fixture.value, "image-errors");
}

test "CM6 globals: image() accepts an image block and an {image_url} object" {
    const a = std.testing.allocator;
    var fixture = try loadFixture(a);
    defer fixture.deinit();
    // An MCP-shaped `{ image_url }`, an image block with raw base64, and one with a data URL; the
    // detected type wins over the block's `mimeType`.
    try runCase(a, &fixture.value, "image-blocks");
}

test "CM6 globals: output over 16 MiB or 100k items fails the script" {
    const a = std.testing.allocator;
    var fixture = try loadFixture(a);
    defer fixture.deinit();
    // Injected caps (plan §R7): the cap message and the failure-before-bridge rule.
    try runCase(a, &fixture.value, "output-chars");
    try runCase(a, &fixture.value, "output-items");
    try runCase(a, &fixture.value, "output-capped-caught");

    // Pi's own character cap: 16 MiB of text plus one character. The message names both caps.
    var engine: Engine = undefined;
    const chars = &fixture.value.output_limits.chars;
    engine = try Engine.init(a, .{});
    defer engine.deinit();
    try engine.start(chars.code);
    try testing.expectEqual(engine_mod.Drain.done, engine.drain());
    try expectFailure(chars.@"error", engine.report().failure);
    try testing.expectEqualStrings(
        "script output exceeded the limit of 16777216 characters or 100000 text(), image(), and console calls. " ++
            "Print a summary instead, or write large data to a file with a tool.",
        engine.report().failure.?.message,
    );
}

test "CM6 globals: searchTools uses the tool_search ranker and its default limit" {
    const a = std.testing.allocator;
    var fixture = try loadFixture(a);
    defer fixture.deinit();
    var catalogue = try buildCatalogue(a, &fixture.value.discovery);
    defer catalogue.deinit();

    // One ranker, two users: `searchTools` must agree with P-48's `rank` over documents built by
    // P-48's `createDocument` from the same catalogue entries (`tool_search.zig` is the only BM25
    // implementation; `globals.zig` only assembles the documents and the result shape).
    var discovery = globals_mod.Discovery.init(&catalogue);
    const reply = try discovery.execute(a, "searchTools", "[\"documentation\"]");
    defer switch (reply) {
        .value => |payload| if (payload) |text| a.free(text),
        .err => |message| a.free(message),
    };
    const payload = switch (reply) {
        .value => |value| value orelse return error.ExpectedSearchResults,
        .err => return error.UnexpectedSearchError,
    };

    var documents: std.ArrayList(tool_search.Document) = .empty;
    defer {
        for (documents.items) |document| a.free(@constCast(document.text));
        documents.deinit(a);
    }
    for (catalogue.entries) |entry| {
        const namespace = if (entry.namespace) |group| tool_search.Meta.Namespace{
            .name = group,
            .description = if (entry.namespace_info) |info| info.description else null,
            .instructions = if (entry.namespace_info) |info| info.instructions else null,
        } else null;
        try documents.append(a, try tool_search.createDocument(a, .{
            .name = entry.name,
            .description = entry.raw_description,
            .parameters = entry.parameters,
            .namespace = namespace,
        }));
    }
    const matches = try tool_search.rank(a, "documentation", documents.items, globals_mod.default_limit, .{});
    defer a.free(matches);

    // P-48's ranker, over P-48's documents, must produce Pi's order: the fixture's first searchTools
    // result is `[{"name":"mcp__docs__search",…},{"name":"mcp__docs__fetch",…}]`.
    var expected = try std.json.parseFromSlice(std.json.Value, a, fixture.value.discovery.cases[0].result.?, .{});
    defer expected.deinit();
    const expected_names = expected.value.array.items;
    try testing.expectEqual(expected_names.len, matches.len);
    for (expected_names, matches) |want, match| {
        const entry = catalogue.find(match.name) orelse return error.UnknownMatch;
        try testing.expectEqualStrings(want.object.get("name").?.string, entry.js_name);
    }
    // ... and `searchTools` is that answer (`prelude` parsed it and handed the script the objects).
    try testing.expectEqualStrings(fixture.value.discovery.cases[0].result.?, payload);
    try testing.expectEqual(@as(usize, 8), globals_mod.default_limit);
    try testing.expectEqual(@as(usize, 8), tool_search.default_limit);
}

test "CM6 globals: a namespaced global is a frozen object with a guard" {
    const a = std.testing.allocator;
    var fixture = try loadFixture(a);
    defer fixture.deinit();
    // `models` is frozen, `models.getModel` is callable, and an unknown member throws the guard's
    // error with the available members.
    try runCase(a, &fixture.value, "namespaced-global");
}

test "CM6 globals: a namespaced global call reaches the host through the bridge" {
    const a = std.testing.allocator;
    const globals_json = try std.json.Stringify.valueAlloc(a, [_]globals_mod.Definition{
        .{ .name = "models.getModel", .spread = true },
    }, .{});
    defer a.free(globals_json);

    var engine = try Engine.init(a, .{ .globals_json = globals_json });
    defer engine.deinit();
    // A spread global receives the call's arguments as an array (`prelude:194-208,252-268`).
    try engine.start("return await models.getModel({ id: \"small\" });");
    try testing.expectEqual(engine_mod.Drain.awaiting_call, engine.drain());
    const call = engine.pending() orelse return error.ExpectedPendingCall;
    try testing.expectEqual(@as(@TypeOf(call.target), .global), call.target);
    try testing.expectEqualStrings("models.getModel", call.name);
    try testing.expectEqualStrings("[{\"id\":\"small\"}]", call.args_json.?);

    try engine.settle(call.id, true, "{\"provider\":\"mock\",\"id\":\"small\"}", null);
    try testing.expectEqual(engine_mod.Drain.done, engine.drain());
    try testing.expectEqualStrings("{\"provider\":\"mock\",\"id\":\"small\"}", engine.report().value_json.?);
}

// ---------------------------------------------------------------- the discovery globals

/// A nested dispatcher that would fail the test: the discovery globals never call a tool.
const NoNested = struct {
    nested: tools.Nested = .{ .vt = &tools.Nested.Bind(@This(), run).vt },

    fn run(_: *@This(), _: tools.Nested.Request) anyerror!tools.Nested.Outcome {
        return error.UnexpectedToolCall;
    }
};

const DummyDispatch = struct {
    dispatch: tools.Dispatch = .{ .vt = &tools.Dispatch.Bind(@This(), run).vt },

    fn run(_: *@This(), _: tools.Call, _: *tools.Sink) anyerror!tools.Result {
        return error.UnexpectedDispatch;
    }
};

/// The catalogue of the fixture's tools, with the namespaces Pi's `getToolNamespace` would provide.
fn buildCatalogue(backing: std.mem.Allocator, discovery: *const DiscoveryFixture) !catalogue_mod.Catalogue {
    var temp = std.heap.ArenaAllocator.init(backing);
    defer temp.deinit();
    const ta = temp.allocator();

    var namespaces: std.ArrayList(catalogue_mod.NamespaceInfo) = .empty;
    for (discovery.tools) |tool| {
        const given = tool.namespace orelse continue;
        var known = false;
        for (namespaces.items) |entry| {
            if (std.mem.eql(u8, entry.name, given.name)) known = true;
        }
        if (known) continue;
        try namespaces.append(ta, .{
            .name = given.name,
            .description = given.description,
            .instructions = given.instructions,
        });
    }

    var dummy = DummyDispatch{};
    const entries = try ta.alloc(tools.Entry, discovery.tools.len);
    for (discovery.tools, entries) |tool, *entry| {
        const kind: tools.Kind = if (std.mem.startsWith(u8, tool.name, "mcp__")) .mcp else .read;
        entry.* = .{
            .name = tool.name,
            .kind = kind,
            .spec = .{
                .kind = kind,
                .desc = tool.description,
                .params = &.{},
                .schema_json = try jsonText(ta, tool.parameters),
                .output_schema_json = if (tool.outputSchema) |schema| try jsonText(ta, schema) else null,
                .out = .{ .max_bytes = 64 * 1024, .stream = false },
                .timeout_ms = 0,
                .destructive = false,
            },
            .dispatch = &dummy.dispatch,
        };
    }
    const registry = tools.Registry.init(entries);
    return catalogue_mod.Catalogue.initWith(backing, registry, .{ .namespaces = namespaces.items });
}

/// Runs the fixture's discovery cases whose global is `name` and compares the host's answer with
/// Pi's, byte for byte.
fn runDiscoveryCases(
    a: std.mem.Allocator,
    catalogue: *const catalogue_mod.Catalogue,
    cases: []const DiscoveryCase,
    name: []const u8,
) !void {
    var discovery = globals_mod.Discovery.init(catalogue);
    var seen: usize = 0;
    for (cases) |case| {
        if (!std.mem.eql(u8, case.global, name)) continue;
        seen += 1;
        const args = try std.json.Stringify.valueAlloc(a, case.args, .{});
        defer a.free(args);
        const reply = try discovery.execute(a, case.global, args);
        switch (reply) {
            .value => |payload| {
                defer if (payload) |text| a.free(text);
                if (case.@"error") |message| {
                    std.debug.print("CM6: {s} {s} unexpectedly resolved (expected: {s})\n", .{ case.global, args, message });
                    return error.ExpectedGlobalError;
                }
                try expectOptionalText(case.result, payload);
            },
            .err => |message| {
                defer a.free(message);
                if (case.@"error") |expected| {
                    try testing.expectEqualStrings(expected, message);
                } else {
                    std.debug.print("CM6: {s} {s} failed: {s}\n", .{ case.global, args, message });
                    return error.UnexpectedGlobalError;
                }
            },
        }
    }
    try testing.expect(seen > 0);
}

test "CM6 globals: searchTools ranks the catalogue and honours limit and namespace" {
    const a = std.testing.allocator;
    var fixture = try loadFixture(a);
    defer fixture.deinit();
    var catalogue = try buildCatalogue(a, &fixture.value.discovery);
    defer catalogue.deinit();

    // Pi's `createDiscoveryGlobals` (ranked results, a limit, a namespace filter, and the three
    // argument errors) against P-48's ranker over the same documents.
    try runDiscoveryCases(a, &catalogue, fixture.value.discovery.cases, "searchTools");

    // The same call through the bridge: `await searchTools(…)` in a real script is answered by
    // `bridge.serve`, settled in the prelude, and reported as the script's value.
    const globals_json = try globals_mod.discoveryJson(a);
    defer a.free(globals_json);
    var discovery = globals_mod.Discovery.init(&catalogue);
    var engine = try Engine.init(a, .{ .globals_json = globals_json });
    defer engine.deinit();
    var nested = NoNested{};
    try engine.start("return await searchTools(\"documentation\");");
    const verdict = try bridge.serve(&engine, &nested.nested, .{
        .catalogue = &catalogue,
        .discovery = &discovery,
    }, null);
    try testing.expectEqual(engine_mod.Drain.done, verdict);
    try testing.expectEqualStrings(fixture.value.discovery.cases[0].result.?, engine.report().value_json.?);
}

test "CM6 globals: describeTool returns the sample or undefined" {
    const a = std.testing.allocator;
    var fixture = try loadFixture(a);
    defer fixture.deinit();
    var catalogue = try buildCatalogue(a, &fixture.value.discovery);
    defer catalogue.deinit();
    // A raw name and an identifier both hit; an unknown name is `undefined`, not an error.
    try runDiscoveryCases(a, &catalogue, fixture.value.discovery.cases, "describeTool");
}

test "CM6 globals: describeNamespace returns the namespace's tools" {
    const a = std.testing.allocator;
    var fixture = try loadFixture(a);
    defer fixture.deinit();
    var catalogue = try buildCatalogue(a, &fixture.value.discovery);
    defer catalogue.deinit();
    // `{name, description?, instructions?, tools}` — and a namespace reached by its identifier
    // (`mcp__dev-radius` is `mcp__dev_radius`).
    try runDiscoveryCases(a, &catalogue, fixture.value.discovery.cases, "describeNamespace");
}

// ---------------------------------------------------------------- the global-name rules

test "CM6 globals: a global name outside the rules is refused" {
    const a = std.testing.allocator;
    var fixture = try loadFixture(a);
    defer fixture.deinit();

    for (fixture.value.checks) |check| {
        const definitions = try a.alloc(globals_mod.Definition, check.definitions.len);
        defer a.free(definitions);
        for (check.definitions, definitions) |given, *definition| {
            definition.* = .{ .name = given.name, .spread = given.spread };
        }
        const problem = globals_mod.check(definitions);
        if (check.@"error") |expected| {
            const actual = problem orelse return error.ExpectedGlobalProblem;
            const message = try globals_mod.describe(a, actual);
            defer a.free(message);
            try testing.expectEqualStrings(expected, message);
        } else {
            try testing.expect(problem == null);
        }
    }

    // `execute.js:512-515`'s discovery list is what a run declares by default.
    const json = try globals_mod.discoveryJson(a);
    defer a.free(json);
    try testing.expectEqualStrings(
        "[{\"name\":\"searchTools\",\"spread\":true},{\"name\":\"describeTool\",\"spread\":true},{\"name\":\"describeNamespace\",\"spread\":true}]",
        json,
    );
    try testing.expect(globals_mod.check(&globals_mod.discovery) == null);
    try testing.expect(globals_mod.Discovery.known("searchTools"));
    try testing.expect(!globals_mod.Discovery.known("models.getModel"));
}
