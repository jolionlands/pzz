//! CM-8: `codemode.mode`, `autoEnableCodemode`, and decision D-11's flip.
//!
//! Plan: `docs/ux/2026-11-03-codemode-plan.md` §4, CM-8. Pi source:
//! `pi-coding-agent/dist/extensions/codemode/tool.js:202-241` (`describeScriptCall`,
//! `prepareCodemodeLoadout`), `extensions/mcp/index.js:389-420` (`ensureDiscoveryActive`),
//! `dist/extensions/mcp/index.js`'s exposure model, `core/settings-defaults.js:56-59` and
//! `docs/codemode.md`. Selected with `zig build test -Dtest-filter=CM8`.
//!
//! What the six tests prove:
//!
//! * mode `on` leaves every declaration alone and hands the model Pi's own description
//!   (`createCodemodeDescription`, P-49) with nothing listed;
//! * mode `only` hides the declared, script-callable tools from the request and lists them in the
//!   codemode description instead — while a script can still call them;
//! * `autoEnableCodemode` decides whether a `codemode`-exposed MCP server activates the tool;
//! * `+codemode` in `defaultTools` or `--tools` activates it;
//! * D-11 is flipped: a `codemode` exposure is callable-only again, and the `mcp_servers` section
//!   names the server as indirect again;
//! * the `codemode` settings reach the description builder.
//!
//! The tests build their own registry rows where a real one would need the codemode entry that
//! CM-9 registers (there is no `tools.Kind.codemode` yet); `src/test/codemode_tool_test.zig` uses
//! the same placeholder for the same reason.

const std = @import("std");
const testing = std.testing;
const iog = @import("iog");
const build_options = @import("build_options");

const tools = @import("../core/tools.zig");
const builtin_tools = @import("../core/tools/builtin.zig");
const codemode = @import("../core/tools/codemode.zig");
const codemode_loadout = @import("../core/tools/codemode_loadout.zig");
const mcp_tool = @import("../core/tools/mcp_tool.zig");
const mcp_config = @import("../core/mcp/config.zig");
const mcp_manager = @import("../core/mcp/manager.zig");
const mcp_section = @import("../core/mcp/section.zig");
const loop = @import("../core/loop.zig");
const pi_mode = @import("../app/pi_mode.zig");
const config = @import("../app/config.zig");
const args = @import("../app/args.zig");

/// The rows a test registry is made of. Dispatch never runs in these tests: the assertions are
/// about names, exposures and text.
const Stub = struct {
    dispatch: tools.Dispatch = .{ .vt = &tools.Dispatch.Bind(@This(), run).vt },

    fn run(_: *@This(), _: tools.Call, _: *tools.Sink) anyerror!tools.Result {
        return error.Unreachable;
    }

    fn row(name: []const u8, desc: []const u8, exposure: tools.Exposure) tools.Entry {
        return .{
            .name = name,
            .kind = .bash,
            .spec = .{
                .kind = .bash,
                .desc = desc,
                .params = &.{},
                .schema_json = "{\"type\":\"object\",\"properties\":{}}",
                .out = .{ .max_bytes = 64 * 1024, .stream = false },
                .timeout_ms = 0,
                .destructive = false,
            },
            .dispatch = undefined,
            .exposure = exposure,
        };
    }
};

/// The rows of the fixture registry: two declared tools a script can call, the codemode tool
/// itself (not callable from a script), and a deferred MCP tool (callable, never declared).
fn fixtureRows(stub: *Stub, with_deferred: bool) [4]tools.Entry {
    var rows: [4]tools.Entry = .{
        Stub.row("read", "Read a file from the local filesystem.", .direct),
        Stub.row("bash", "Execute a bash command in the current working directory.", .direct),
        Stub.row(codemode.CODEMODE_TOOL_NAME, "Run JavaScript that calls other tools.", .direct),
        // `hidden` is not a reachable exposure for a published row; the fourth slot is the
        // deferred MCP tool when the test wants one, and a duplicate `read` row otherwise (a
        // registry is a slice, and the loadout never looks at this one twice).
        Stub.row("mcp__docs__search", "Search the documentation.", .deferred),
    };
    for (&rows) |*row| row.dispatch = &stub.dispatch;
    if (!with_deferred) rows[3] = rows[0];
    return rows;
}

fn contains(list: []const []const u8, name: []const u8) bool {
    for (list) |item| {
        if (std.mem.eql(u8, item, name)) return true;
    }
    return false;
}

fn declaredNames(a: std.mem.Allocator, reg: tools.Registry) ![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    for (reg.entries) |entry| {
        if (!reg.declared(entry)) continue;
        try out.append(a, entry.name);
    }
    return out.toOwnedSlice(a);
}

test "CM8 mode: on keeps declared tools and leaves P-49's description alone" {
    const a = testing.allocator;
    var stub: Stub = .{};

    // A deferred MCP tool is in the registry too: it is callable, and mode `on` must not let it
    // change anything either.
    const rows = fixtureRows(&stub, true);
    const reg = tools.Registry.init(rows[0..]);

    var loadout = try codemode_loadout.prepare(a, reg, .{
        .active = true,
        .mode = .on,
        .inline_budget = codemode.DEFAULT_CODEMODE_INLINE_BUDGET,
    });
    defer loadout.deinit();

    // Every declared tool stays declared, and none of them is hidden.
    for ([_][]const u8{ "read", "bash", codemode.CODEMODE_TOOL_NAME }) |name| {
        const entry = reg.byName(name) orelse return error.TestUnexpectedResult;
        try testing.expect(reg.declared(entry.*));
        try testing.expect(!entry.hidden_declaration);
        try testing.expect(!loadout.hides(name));
    }
    try testing.expectEqual(@as(usize, 0), loadout.hidden.len);
    const declared_buf = try declaredNames(a, reg);
    defer a.free(declared_buf);
    try testing.expectEqual(@as(usize, 3), declared_buf.len);

    // The description is P-49's text for a run with nothing to list: the intro and the globals.
    // Mode `on` does not add a `Nested tools:` section — the declared tools are already declared,
    // and the deferred one is suppressed — which is also why the text stays the same while MCP
    // servers connect (`docs/codemode.md`). The comparison runs in an arena: P-49's builder hands
    // its scratch slices to the caller (`codemode.zig` says so), and an arena is how a caller uses
    // it.
    var scratch = std.heap.ArenaAllocator.init(a);
    defer scratch.deinit();
    const sa = scratch.allocator();
    const expected = try codemode.createCodemodeDescription(sa, &.{}, .{
        .inline_budget = codemode.DEFAULT_CODEMODE_INLINE_BUDGET,
    });
    try testing.expectEqualStrings(expected, loadout.description);
    try testing.expect(std.mem.startsWith(u8, loadout.description, codemode.DESCRIPTION_INTRO));
    try testing.expect(std.mem.indexOf(u8, loadout.description, "Nested tools:") == null);
    try testing.expect(std.mem.indexOf(u8, loadout.description, "### `") == null);

    // A `codemode`-exposed MCP tool is the one thing mode `on` does list: Pi keeps every callable
    // tool whose exposure is not `direct` and suppresses only the `deferred` ones
    // (`tool.js:222-232`), which is how a default Pi profile's model learns the names and
    // arguments of its MCP servers' tools.
    {
        var codemode_rows = fixtureRows(&stub, true);
        codemode_rows[3] = Stub.row("mcp__radius__now", "The radius server's clock.", .codemode);
        const codemode_reg = tools.Registry.init(codemode_rows[0..]);
        var codemode_loadout_on = try codemode_loadout.prepare(a, codemode_reg, .{
            .active = true,
            .mode = .on,
            .inline_budget = codemode.DEFAULT_CODEMODE_INLINE_BUDGET,
        });
        defer codemode_loadout_on.deinit();
        try testing.expect(std.mem.indexOf(u8, codemode_loadout_on.description, "### `mcp__radius__now`") != null);
        try testing.expect(std.mem.indexOf(u8, codemode_loadout_on.description, "The radius server's clock.") != null);
        // The tool stays registered — never declared — and nothing is hidden.
        try testing.expectEqual(@as(usize, 0), codemode_loadout_on.hidden.len);
        try testing.expect(!codemode_reg.declared(codemode_reg.byName("mcp__radius__now").?.*));
        // In mode `only` it is listed as well, and the request drops the declared tools instead.
        var codemode_loadout_only = try codemode_loadout.prepare(a, codemode_reg, .{
            .active = true,
            .mode = .only,
            .inline_budget = codemode.DEFAULT_CODEMODE_INLINE_BUDGET,
        });
        defer codemode_loadout_only.deinit();
        try testing.expect(std.mem.indexOf(u8, codemode_loadout_only.description, "### `mcp__radius__now`") != null);
        try testing.expect(!codemode_loadout_only.hides("mcp__radius__now"));
    }

    // An inactive tool prepares no description and hides nothing, whatever the mode says.
    var off = try codemode_loadout.prepare(a, reg, .{ .active = false, .mode = .only });
    defer off.deinit();
    try testing.expectEqual(@as(usize, 0), off.description.len);
    try testing.expectEqual(@as(usize, 0), off.hidden.len);
}

test "CM8 mode: only hides declared tools and lists every callable one" {
    const a = testing.allocator;
    var stub: Stub = .{};
    const rows = fixtureRows(&stub, true);
    const reg = tools.Registry.init(rows[0..]);

    var loadout = try codemode_loadout.prepare(a, reg, .{
        .active = true,
        .mode = .only,
        .inline_budget = codemode.DEFAULT_CODEMODE_INLINE_BUDGET,
    });
    defer loadout.deinit();

    // Pi's `hiddenDeclarations`: the callable, direct, declared tools — and not the codemode tool
    // itself, which a script cannot call, and not the deferred one, which was never declared.
    try testing.expectEqual(@as(usize, 2), loadout.hidden.len);
    try testing.expect(loadout.hides("read"));
    try testing.expect(loadout.hides("bash"));
    try testing.expect(!loadout.hides(codemode.CODEMODE_TOOL_NAME));
    try testing.expect(!loadout.hides("mcp__docs__search"));

    // The description lists every callable tool, including the ones the request no longer
    // declares, and never the codemode tool itself.
    try testing.expect(std.mem.indexOf(u8, loadout.description, "### `read`") != null);
    try testing.expect(std.mem.indexOf(u8, loadout.description, "### `bash`") != null);
    try testing.expect(std.mem.indexOf(u8, loadout.description, "### `codemode`") == null);
    // The deferred tool is callable but not listed, exactly as in mode `on`.
    try testing.expect(std.mem.indexOf(u8, loadout.description, "mcp__docs__search") == null);
    try testing.expect(std.mem.startsWith(u8, loadout.description, codemode.DESCRIPTION_INTRO));

    // And the wiring: a Pi-profile run whose codemode tool is active in mode `only` publishes the
    // same rows with their declarations hidden — the provider request drops them, the registry
    // keeps them, so a script can still call them.
    var runtime = tools.builtin.Runtime.init(.{
        .alloc = a,
        .pi = .{
            .order = &.{ "read", "bash" },
            .codemode = .{ .active = true, .mode = .only },
        },
    });
    defer runtime.deinit();
    const pi_reg = runtime.registry();
    for ([_][]const u8{ "read", "bash" }) |name| {
        const entry = pi_reg.byName(name) orelse return error.TestUnexpectedResult;
        try testing.expect(entry.hidden_declaration);
        try testing.expect(!pi_reg.declared(entry.*));
        try testing.expect(entry.exposure == .direct);
    }
    const request = try loop.buildReqTools(a, pi_reg);
    defer {
        for (request) |t| a.free(t.schema);
        a.free(request);
    }
    try testing.expectEqual(@as(usize, 0), request.len);

    // The same run in mode `on` declares both tools, and the codemode tool once it is registered
    // is the only one left (`codemode_active` reads the registry the request is built from).
    runtime.pi.?.codemode.mode = .on;
    const on_reg = runtime.registry();
    const on_request = try loop.buildReqTools(a, on_reg);
    defer {
        for (on_request) |t| a.free(t.schema);
        a.free(on_request);
    }
    try testing.expectEqual(@as(usize, 2), on_request.len);
    try testing.expect(!builtin_tools.codemodeActive(on_reg));
}

test "CM8 mode: an MCP server with codemode exposure activates the tool" {
    const a = testing.allocator;

    // Pi's `ensureDiscoveryActive` reads the configured exposures (`extensions/mcp/index.js:389-420`):
    // `codemode` asks for the codemode tool, `deferred` for `tool_search`, and never both ways.
    const codemode_server = mcp_config.ServerConfig{ .name = "radius", .command = "" };
    const deferred_server = mcp_config.ServerConfig{ .name = "docs", .command = "", .exposure = .deferred };
    const direct_server = mcp_config.ServerConfig{ .name = "local", .command = "", .exposure = .direct };
    const off_server = mcp_config.ServerConfig{ .name = "off", .command = "", .enabled = false };
    const mixed_server = mcp_config.ServerConfig{
        .name = "mixed",
        .command = "",
        .tool_exposures = &.{.{ .pattern = "search", .exposure = .codemode }},
    };
    try testing.expect(mcp_tool.needsCodemode(&.{codemode_server}));
    try testing.expect(!mcp_tool.needsToolSearch(&.{codemode_server}));
    try testing.expect(mcp_tool.needsCodemode(&.{mixed_server}));
    try testing.expect(mcp_tool.needsToolSearch(&.{deferred_server}));
    try testing.expect(!mcp_tool.needsCodemode(&.{deferred_server}));
    try testing.expect(!mcp_tool.needsCodemode(&.{direct_server}));
    try testing.expect(!mcp_tool.needsCodemode(&.{off_server}));
    try testing.expect(!mcp_tool.needsToolSearch(&.{off_server}));

    // `autoEnableCodemode` decides whether the tool is then activated.
    var on = try pi_mode.selectTools(a, null, .{ .codemode_mcp_tools = true }, &.{});
    defer on.deinit();
    try testing.expect(contains(on.active, codemode.CODEMODE_TOOL_NAME));
    try testing.expect(on.mode.codemode.active);

    var off = try pi_mode.selectTools(a, null, .{ .codemode_mcp_tools = true, .auto_enable_codemode = false }, &.{});
    defer off.deinit();
    try testing.expect(!contains(off.active, codemode.CODEMODE_TOOL_NAME));
    try testing.expect(!off.mode.codemode.active);

    // No such server, no activation.
    var unrelated = try pi_mode.selectTools(a, null, .{}, &.{});
    defer unrelated.deinit();
    try testing.expect(!contains(unrelated.active, codemode.CODEMODE_TOOL_NAME));

    // An allowlist that does not register the tool leaves the MCP tools unreachable, as in Pi:
    // `hasCodemode` is false, so nothing is activated.
    var narrowed = try pi_mode.selectTools(a, null, .{ .tools_raw = "read", .codemode_mcp_tools = true }, &.{});
    defer narrowed.deinit();
    try testing.expect(!contains(narrowed.active, codemode.CODEMODE_TOOL_NAME));
}

test "CM8 mode: +codemode in defaultTools or --tools activates it" {
    const a = testing.allocator;

    // `resolveDefaultTools` (`core/settings-manager.js:100-103`) keeps the inherited tools and adds
    // the named one.
    const resolved = try pi_mode.resolveDefaultTools(a, &.{"+codemode"});
    defer a.free(resolved);
    try testing.expect(contains(resolved, codemode.CODEMODE_TOOL_NAME));
    try testing.expect(contains(resolved, "read"));

    var from_settings = try pi_mode.selectTools(a, resolved, .{}, &.{});
    defer from_settings.deinit();
    try testing.expect(contains(from_settings.active, codemode.CODEMODE_TOOL_NAME));
    try testing.expect(from_settings.mode.codemode.active);

    // `--tools +codemode` is the same entry.
    var from_flag = try pi_mode.selectTools(a, null, .{ .tools_raw = "+codemode" }, &.{});
    defer from_flag.deinit();
    try testing.expect(contains(from_flag.active, codemode.CODEMODE_TOOL_NAME));

    // A plain list that does not name the tool does not activate it.
    var plain = try pi_mode.selectTools(a, &.{ "read", "bash" }, .{}, &.{});
    defer plain.deinit();
    try testing.expect(!contains(plain.active, codemode.CODEMODE_TOOL_NAME));
    try testing.expect(!plain.mode.codemode.active);

    // A plain `--tools` list that names it does.
    var named = try pi_mode.selectTools(a, null, .{ .tools_raw = "read,codemode" }, &.{});
    defer named.deinit();
    try testing.expect(contains(named.active, codemode.CODEMODE_TOOL_NAME));
    try testing.expectEqual(@as(usize, 0), named.ignored.len);
}

/// A gate that allows everything: the mock server's tools are read, never called.
const Approval = struct {
    gate: mcp_manager.Gate = .{ .vt = &mcp_manager.Gate.Bind(@This(), decide).vt },
    fn decide(_: *@This(), _: []const u8, _: []const u8) !mcp_manager.Decision {
        return .allow_once;
    }
};

test "CM8 d11: codemode-exposed MCP tools register callable-only, not direct" {
    const a = testing.allocator;
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const ta = arena.allocator();

    // Decision D-11, flipped by CM-8/P-50: the sandbox is in the binary, so a `codemode` exposure
    // is callable-only again, exactly as Pi registers it (`extensions/mcp/index.js:315` keeps the
    // configured name, so `definition.exposure` says `codemode`, not `deferred`).
    try testing.expect(mcp_tool.codemode_available);
    try testing.expectEqual(tools.Exposure.codemode, mcp_tool.exposureOf(.codemode));
    try testing.expectEqual(tools.Exposure.deferred, mcp_tool.exposureOf(.deferred));
    try testing.expectEqual(tools.Exposure.direct, mcp_tool.exposureOf(.direct));
    try testing.expectEqual(tools.Exposure.hidden, mcp_tool.exposureOf(.hidden));

    // A real server: the mock advertises `resources` too, so the resource tools are covered.
    const cfg = mcp_config.ServerConfig{
        .name = "mock",
        .command = build_options.mcp_mock_server_path,
        .args = &.{"--resources"},
        .timeout_ms = 10_000,
    };
    var approval: Approval = .{};
    const mgr = try mcp_manager.Manager.start(a, &.{cfg}, .{ .gate = &approval.gate });
    defer mgr.deinit();
    try testing.expectEqual(@as(usize, 0), mgr.failures.len);
    try testing.expect(mgr.servers.len == 1);
    const srv = &mgr.servers[0];
    try testing.expect(srv.has_resources);

    // The per-tool exposure follows the server's: callable-only in a Pi profile, direct in
    // native pz.
    try testing.expectEqual(tools.Exposure.codemode, mcp_tool.entryExposure(srv, "echo", true));
    try testing.expectEqual(tools.Exposure.direct, mcp_tool.entryExposure(srv, "echo", false));
    // The three resource tools take the widest exposure of their servers; none is `direct`, so
    // they are callable-only through a script, and `toToolExposure` makes them `deferred`
    // (`extensions/mcp/index.js:366-378`, `resources.js:197-229`).
    try testing.expectEqual(tools.Exposure.deferred, mcp_tool.resourceExposure(mgr).?);

    // What the model sees: the tools are registered (a script can call them) and not declared.
    var runtime = tools.builtin.Runtime.init(.{ .alloc = ta, .mcp = mgr, .pi = .{ .order = &.{} } });
    defer runtime.deinit();
    const reg = runtime.registry();
    try testing.expect(reg.byName("mcp__mock__echo") != null);
    try testing.expect(!reg.declared(reg.byName("mcp__mock__echo").?.*));
    const request = try loop.buildReqTools(ta, reg);
    for (request) |tool_def| try testing.expect(!std.mem.startsWith(u8, tool_def.name, "mcp__"));

    // And the system prompt names the server as indirect again: the codemode sentence is back.
    const servers = [_]mcp_section.Server{.{
        .name = "mock",
        .exposure = .codemode,
        .enabled = true,
        .description = "The mock server",
    }};
    const section = (try mcp_section.renderServersSection(ta, &servers, .{ .codemode_active = true })) orelse
        return error.TestUnexpectedResult;
    try testing.expect(std.mem.indexOf(u8, section, "Call the tools of `codemode` servers from codemode scripts.") != null);
    try testing.expect(std.mem.indexOf(u8, section, "- mcp__mock (codemode): The mock server") != null);
    // Without an active codemode tool the section promises nothing it cannot keep.
    try testing.expect(try mcp_section.renderServersSection(ta, &servers, .{ .codemode_active = false }) == null);
}

test "CM9 warn: Pi's unreachable-tools notice names the reason once neither discovery tool is active" {
    // Pi 1.4.0 `extensions/mcp/index.js:414-420`:
    //
    //   const reachable = [...active, ...activate];
    //   if (hasCodemode && reachable.includes(CODEMODE_TOOL_NAME)) return;
    //   if (hasToolSearch && reachable.includes(TOOL_SEARCH_TOOL_NAME)) return;
    //   if (warnedUnreachable) return;
    //   warnedUnreachable = true;
    //   const reason = needsCodemode && hasCodemode && !autoEnableCodemode ? " (autoEnableCodemode is false)" : "";
    //   ctx.ui.notify(`MCP tools are only reachable from the codemode or tool_search tool, but neither is active${reason}; they cannot be called.`, "warning");
    //
    // pz's `selectTools` computes the same final active set, so the warning is decided there and
    // printed once by the run (`src/app/runtime.zig`, stderr: Pi's non-interactive `ui.notify`).
    const a = testing.allocator;
    const plain = pi_mode.mcp_unreachable_notice ++ pi_mode.mcp_unreachable_suffix;
    const with_reason = pi_mode.mcp_unreachable_notice ++ pi_mode.mcp_unreachable_reason ++ pi_mode.mcp_unreachable_suffix;
    try testing.expectEqualStrings(
        "MCP tools are only reachable from the codemode or tool_search tool, but neither is active; they cannot be called.",
        plain,
    );
    try testing.expectEqualStrings(
        "MCP tools are only reachable from the codemode or tool_search tool, but neither is active (autoEnableCodemode is false); they cannot be called.",
        with_reason,
    );

    // No configured exposure asks for a discovery tool: no notice, even with no codemode tool.
    var quiet = try pi_mode.selectTools(a, null, .{}, &.{});
    defer quiet.deinit();
    try testing.expect(quiet.unreachable_warning == null);

    // A codemode server whose `autoEnableCodemode` is false, with the tool registered but not
    // active: Pi's reason arm, byte for byte.
    var off = try pi_mode.selectTools(a, null, .{
        .codemode_mcp_tools = true,
        .auto_enable_codemode = false,
    }, &.{});
    defer off.deinit();
    try testing.expectEqualStrings(with_reason, off.unreachable_warning.?);

    // The same exposure when the run's own selection kept the codemode tool out (`--tools` does not
    // name it and the defaults do not either): the plain sentence.
    var excluded = try pi_mode.selectTools(a, null, .{
        .codemode_mcp_tools = true,
        .tools_raw = "read,bash",
    }, &.{});
    defer excluded.deinit();
    try testing.expectEqualStrings(plain, excluded.unreachable_warning.?);

    // `autoEnableCodemode` true activates it, and then there is nothing to warn about.
    var on = try pi_mode.selectTools(a, null, .{ .codemode_mcp_tools = true }, &.{});
    defer on.deinit();
    try testing.expect(on.unreachable_warning == null);
    try testing.expect(contains(on.active, codemode.CODEMODE_TOOL_NAME));

    // A `deferred` server activates `tool_search` instead, which is the other reachable tool.
    var search = try pi_mode.selectTools(a, null, .{ .deferred_mcp_tools = true }, &.{});
    defer search.deinit();
    try testing.expect(search.unreachable_warning == null);
    try testing.expect(contains(search.active, builtin_tools.tool_search.tool_name));

    // A deferred server whose exposure cannot activate `tool_search` (it is not registered) leaves
    // the tools unreachable even though `tool_search` is not in the registry: Pi tests
    // `hasToolSearch` first, and without it only the codemode arm can be satisfied.
    var no_search = try pi_mode.selectTools(a, null, .{ .deferred_mcp_tools = true, .tools_raw = "read" }, &.{});
    defer no_search.deinit();
    // `tool_search` is registered (it is one of Pi's built-in extension tools) but the allowlist
    // keeps it out of the active set, so the notice fires.
    try testing.expectEqualStrings(plain, no_search.unreachable_warning.?);

    // The two selections above that are warned, when no server of the MCP configuration asked:
    // only a route pz adds itself did (the Hub route under `--no-mcp`). The sentence is about
    // MCP servers, and there are none, so it is not said. The discovery tool is switched on for
    // such a route like for any other.
    var own_excluded = try pi_mode.selectTools(a, null, .{
        .codemode_mcp_tools = true,
        .mcp_configured = false,
        .tools_raw = "read,bash",
    }, &.{});
    defer own_excluded.deinit();
    try testing.expect(own_excluded.unreachable_warning == null);
    var own_no_search = try pi_mode.selectTools(a, null, .{ .deferred_mcp_tools = true, .mcp_configured = false, .tools_raw = "read" }, &.{});
    defer own_no_search.deinit();
    try testing.expect(own_no_search.unreachable_warning == null);
    var own_on = try pi_mode.selectTools(a, null, .{ .codemode_mcp_tools = true, .mcp_configured = false }, &.{});
    defer own_on.deinit();
    try testing.expect(own_on.unreachable_warning == null);
    try testing.expect(contains(own_on.active, codemode.CODEMODE_TOOL_NAME));
}

test "CM9 describeScriptCall: mode on rewrites a declared tool's description, and only mode on" {
    // Pi 1.4.0 `tool.js:209-217`: `prepareCodemodeLoadout` builds `descriptions[tool.name]` for
    // every *declared* tool a script can call, and only in mode `on`. The request carries that
    // text instead of the tool's own description; mode `only` hides the declaration instead.
    const a = testing.allocator;
    var stub: Stub = .{};
    const rows = fixtureRows(&stub, true);
    const reg = tools.Registry.init(rows[0..]);

    var on = try codemode_loadout.prepare(a, reg, .{ .active = true, .mode = .on });
    defer on.deinit();
    // The two declared, callable rows; the codemode tool is not callable and the deferred MCP tool
    // is not declared, so neither is rewritten.
    try testing.expectEqual(@as(usize, 2), on.descriptions.len);
    const read = on.declarationOf("read") orelse return error.TestUnexpectedResult;
    // The row declares no `outputSchema`, so `toCodemodeDeclaration` gives it `{type:"string"}` and
    // a call resolves to the tool's text (`tool.js:35,73-81`).
    try testing.expectEqualStrings(
        "Read a file from the local filesystem.\n\nCodemode: `tools.read(args)` resolves to a string.",
        read,
    );
    try testing.expect(on.declarationOf("bash") != null);
    try testing.expect(on.declarationOf(codemode.CODEMODE_TOOL_NAME) == null);
    try testing.expect(on.declarationOf("mcp__docs__search") == null);
    // The codemode description itself is unchanged by the rewrite: mode `on` still lists nothing
    // that is declared, so the text is the intro and the globals.
    try testing.expect(std.mem.indexOf(u8, on.description, "Nested tools:") == null);

    var only = try codemode_loadout.prepare(a, reg, .{ .active = true, .mode = .only });
    defer only.deinit();
    try testing.expectEqual(@as(usize, 0), only.descriptions.len);
    try testing.expect(only.hides("read"));

    var off = try codemode_loadout.prepare(a, reg, .{ .active = false, .mode = .on });
    defer off.deinit();
    try testing.expectEqual(@as(usize, 0), off.descriptions.len);

    // The runtime publishes the rewritten text on the entry the request declares, and restores the
    // tool's own description when codemode is not active.
    var rt = builtin_tools.Runtime.init(.{ .alloc = a, .pi = .{ .order = &.{ "read", "bash", codemode.CODEMODE_TOOL_NAME }, .codemode = .{ .active = false } } });
    defer rt.deinit();
    const plain = try a.dupe(u8, rt.registry().byName("read").?.spec.desc);
    defer a.free(plain);
    rt.pi.?.codemode = .{ .active = true, .mode = .on };
    const rewritten = rt.registry().byName("read").?.spec.desc;
    const expected = try std.fmt.allocPrint(
        a,
        "{s}\n\nCodemode: `tools.read(args)` resolves to `string | {{ data: string; mimeType: string; note: string; type: \"image\"; }}`.",
        .{plain},
    );
    defer a.free(expected);
    try testing.expectEqualStrings(expected, rewritten);
    // A second registry build over the same inputs republishes the cached text, not a new render.
    const again = rt.registry().byName("read").?.spec.desc;
    try testing.expectEqualStrings(rewritten, again);
    try testing.expectEqual(@as(u64, 1), rt.codemode_cache.hits);
}

test "CM8 settings: codemode.mode and inlineBudget are honoured" {
    const a = testing.allocator;

    // The schema table says pz acts on the key now, and why (one line, no newline).
    var row: ?config.SettingsKey = null;
    for (config.pi_settings_keys) |key| {
        if (std.mem.eql(u8, key.name, "codemode")) row = key;
    }
    const entry = row orelse return error.TestUnexpectedResult;
    try testing.expectEqual(config.KeyStatus.honoured, entry.status);
    try testing.expect(std.mem.indexOf(u8, entry.reason, "codemode tool") != null);
    try testing.expect(std.mem.indexOf(u8, entry.reason, "change nothing") == null);
    try testing.expect(std.mem.indexOfScalar(u8, entry.reason, '\n') == null);

    // A settings file names the mode and the budget; the run resolves both.
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(iog.get(), ".pz");
    try tmp.dir.writeFile(iog.get(), .{
        .sub_path = ".pz/settings.json",
        .data = "{\"codemode\":{\"mode\":\"only\",\"inlineBudget\":8}}",
    });
    const parsed = try args.parse(&.{});
    var cfg = try config.discover(a, tmp.dir, parsed, .{});
    defer cfg.deinit(a);
    try testing.expectEqual(config.CodemodeMode.only, cfg.codemode_mode);
    try testing.expectEqual(@as(u64, 8), cfg.codemode_inline_budget);

    // The resolved values reach the codemode tool's options, and from there the description.
    var selected = try pi_mode.selectTools(a, null, .{
        .codemode_mode = cfg.codemode_mode,
        .codemode_inline_budget = @intCast(cfg.codemode_inline_budget),
    }, &.{});
    defer selected.deinit();
    try testing.expectEqual(codemode_loadout.Mode.only, selected.mode.codemode.mode);
    try testing.expectEqual(@as(usize, 8), selected.mode.codemode.inline_budget);

    var stub: Stub = .{};
    const rows = fixtureRows(&stub, false);
    const reg = tools.Registry.init(rows[0..]);

    // 8 estimated tokens leave no room for a tool's declaration, so nothing is listed; the same
    // catalogue at Pi's 3000 lists both callable tools.
    var tight = try codemode_loadout.prepare(a, reg, .{
        .active = true,
        .mode = selected.mode.codemode.mode,
        .inline_budget = selected.mode.codemode.inline_budget,
    });
    defer tight.deinit();
    try testing.expect(std.mem.indexOf(u8, tight.description, "### `") == null);
    try testing.expect(tight.description.len < 8 * codemode.CHARS_PER_TOKEN + 2000);
    try testing.expect(std.mem.startsWith(u8, tight.description, codemode.DESCRIPTION_INTRO));

    var roomy = try codemode_loadout.prepare(a, reg, .{
        .active = true,
        .mode = .only,
        .inline_budget = codemode.DEFAULT_CODEMODE_INLINE_BUDGET,
    });
    defer roomy.deinit();
    try testing.expect(std.mem.indexOf(u8, roomy.description, "### `read`") != null);
    try testing.expect(std.mem.indexOf(u8, roomy.description, "### `bash`") != null);
    try testing.expect(roomy.description.len > tight.description.len);

    // A run without the tool prepares neither a description nor a hidden declaration.
    var inactive = try codemode_loadout.prepare(a, reg, .{ .active = false, .mode = .only });
    defer inactive.deinit();
    try testing.expectEqual(@as(usize, 0), inactive.description.len);
    try testing.expectEqual(@as(usize, 0), inactive.hidden.len);
}
