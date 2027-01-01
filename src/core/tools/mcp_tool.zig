//! MCP tools as model-visible pz tools.
//!
//! An MCP server publishes tools with names of its own choosing. Two servers
//! may publish the same tool name, and a server may publish a name that
//! collides with a built-in pz tool. Every MCP tool therefore reaches the
//! model under a namespaced name.
//!
//! Scheme: `mcp__<server>__<tool>`, sanitised and shortened the way Pi 1.4.0
//! publishes it (see `naming.createToolName`): everything but `[A-Za-z0-9_]`
//! becomes `_`, and a name that is longer than 64 characters, or that another
//! tool already holds, ends in `_` and 8 hex digits of a hash.
//!
//! The wild convention, the one the MCP configurations of the machines this
//! harness runs on use, is `<server>__<tool>` with no prefix:
//! `minimax__web_search`. pz keeps the prefix, so a name built for the wild
//! convention is not the name pz publishes, and a name pz publishes is not
//! the name the wild convention uses. The functions `wildName`,
//! `splitWildName`, `wildRuleKey` and `splitWildRuleKey` exist so that
//! difference is a tested fact and not a comment, and so a rule or a pin
//! written in the wild form can be read.
//!
//! - The `mcp__` prefix cannot collide with a built-in tool name (read,
//!   write, bash, edit, grep, find, ls, agent, web, ask, skill), so an MCP
//!   tool can never shadow a built-in one.
//! - The server name may not contain `__`; `config.parseServer` rejects such
//!   a name. With that rule the name is split back at the first `__` after the
//!   prefix: the left side is the server and the right side is the tool (a
//!   tool name may itself contain `__`).
//! - The halves a split reports are the *published* halves. Sanitisation and
//!   the hash suffix move them away from the names the server knows, so a call
//!   is dispatched through `resolveNames`, which republishes every tool of the
//!   manager's catalogue and compares: the scheme is deterministic, so exactly
//!   one tool matches.
//! - The scheme is deterministic: the same server and tool always produce
//!   the same name, so a session replay or a stored transcript refers to
//!   the same tool.
//!
//! Approval: an MCP tool is gated by the MCP layer, not by pz's per-kind
//! `destructive` gate. `manager.Manager.callTool` refuses any tool that is
//! not approved, and the approval is per server and per tool. MCP entries
//! therefore carry `destructive = false` so pz does not ask the user twice;
//! the MCP gate is the only place the decision is made.

const std = @import("std");
const hubnames = @import("../names.zig");
const iog = @import("iog");
const tools = @import("../tools.zig");
const shared = @import("shared.zig");
const fs_secure = @import("../fs_secure.zig");
const manager = @import("../mcp/manager.zig");
const config = @import("../mcp/config.zig");
const client = @import("../mcp/client.zig");
const naming = @import("../mcp/naming.zig");
const snippet = @import("../mcp/snippet.zig");
const resources = @import("../mcp/resources.zig");
const pi_exec = @import("pi_exec.zig");
const contracts = @import("hub_tool.zig");

/// Prefix every MCP tool name carries.
pub const name_prefix = naming.tool_name_prefix;
/// Separator between the server name and the tool name.
pub const name_sep = "__";
/// The prefix an approval rule key of the wild store carries.
pub const wild_rule_prefix = naming.wild_rule_prefix;
/// Pi 1.4.0 `extensions/mcp/tools.js:31` `MCP_OUTPUT_MAX_BYTES`: the model sees
/// at most this much of one MCP result, and what is cut is the middle.
pub const output_max_bytes: usize = 20 * 1024;
/// Longest MCP tool output kept for one MCP call: Pi's cap, not pz's.
pub const default_max_bytes: usize = output_max_bytes;
/// The registry's own head cap on what an MCP handler returns. It sits above
/// `output_max_bytes` so the limiter's warning, its `…N chars truncated…`
/// marker and its `[Full output: …]` line are not head-truncated a second time
/// by the executor.
pub const registry_max_bytes: usize = output_max_bytes + 4 * 1024;

/// The two halves of a namespaced tool name.
pub const Split = naming.Split;

/// The namespaced name a server's tool is published under: Pi's
/// `createMcpToolName` without a collision check — sanitised, and cut to 64
/// characters with an 8-hex suffix when it is longer. `createToolName` in
/// `naming.zig` is the same function with the names already in use.
pub fn namespacedName(alloc: std.mem.Allocator, server: []const u8, tool: []const u8) ![]u8 {
    return naming.createToolName(alloc, server, tool, &.{});
}

/// Splits a namespaced name back into its server and tool. Null when the
/// name is not an MCP tool name. The halves are the published ones; a call
/// resolves them to the server's own names through `resolveNames`.
pub fn splitName(name: []const u8) ?Split {
    if (!std.mem.startsWith(u8, name, name_prefix)) return null;
    const rest = name[name_prefix.len..];
    const idx = std.mem.indexOf(u8, rest, name_sep) orelse return null;
    const server = rest[0..idx];
    const tool = rest[idx + name_sep.len..];
    if (server.len == 0 or tool.len == 0) return null;
    return .{ .server = server, .tool = tool };
}

/// The server's own names for the tool a call names.
///
/// A call carries the halves `splitName` recovered from the published name, and
/// the published name is `mcp__<server>__<tool>` after Pi's sanitisation and
/// hash suffix: `a-b` and `a_b` publish the same name, and a long name keeps
/// only its first 55 characters. The raw names are not lost — they are in the
/// manager's catalogue, and the scheme is deterministic — so the pair is found
/// by republishing every catalogue tool and comparing both forms it can take:
/// the name itself, and the name with its hash suffix. The catalogue order is
/// the order `buildEntries` hands names out in, so the tool that kept a name
/// is the one that is found.
///
/// When nothing matches, `split` is returned and the manager refuses the call
/// with `unknown_server` / `unknown_tool`, which is the caller's error to
/// report.
pub fn resolveNames(alloc: std.mem.Allocator, servers: []const manager.Server, split: Split) Split {
    const published = std.fmt.allocPrint(alloc, "{s}{s}{s}{s}", .{ name_prefix, split.server, name_sep, split.tool }) catch return split;
    defer alloc.free(published);
    for (servers) |srv| {
        for (srv.tools) |tool| {
            const plain = naming.createToolName(alloc, srv.name, tool.name, &.{}) catch return split;
            defer alloc.free(plain);
            if (std.mem.eql(u8, plain, published)) return .{ .server = srv.name, .tool = tool.name };
            // The name this tool takes when `createToolName` had to suffix it
            // because another tool already published it.
            const suffixed = naming.suffixedToolName(alloc, plain, srv.name, tool.name) catch return split;
            defer alloc.free(suffixed);
            if (std.mem.eql(u8, suffixed, published)) return .{ .server = srv.name, .tool = tool.name };
        }
    }
    return split;
}

/// Splits a name in the wild convention back into its server and tool.
/// Null when the name is not one. The wild form is not a name pz publishes;
/// it is what a rule or a pin written by another tool looks like.
pub const splitWildName = naming.splitWildName;

/// The name the wild convention gives a tool: `<server>__<tool>`.
///
/// pz does not publish this name. It is here so the difference between the
/// two conventions is a tested fact rather than a comment.
pub const wildName = naming.wildName;

/// The key an approval rule of the wild store uses: `mcp:<server>/<tool>`.
pub const wildRuleKey = naming.wildRuleKey;

/// Splits an approval rule key of the wild store into its server and tool.
/// Null when the key is not one.
pub const splitWildRuleKey = naming.splitWildRuleKey;

/// The model-facing text of one MCP tool.
///
/// The manager synthesises it when the tool is loaded, and the tool owns
/// it. The function is here so a caller that has only a server and a tool
/// name can ask for the same text.
pub const synthesiseSnippet = snippet.synthesise;

/// The registry entries for every tool of every running server.
pub const Built = struct {
    /// One entry per tool, in server order then tool order.
    entries: []tools.Entry,
    /// The names the entries own; freed with `deinit`.
    names: [][]u8,
    aliases: []tools.Registry.Alias = &.{},

    pub fn deinit(self: *Built, alloc: std.mem.Allocator) void {
        for (self.names) |n| alloc.free(n);
        alloc.free(self.names);
        alloc.free(self.entries);
        alloc.free(self.aliases);
        self.entries = &.{};
        self.names = &.{};
        self.aliases = &.{};
    }
};

/// Where the P-44 exposure decision lives. Pi 1.4.0 registers every MCP tool with the exposure
/// `getMcpToolExposure` returned (`extensions/mcp/index.js:315`), so `definition.exposure` keeps
/// all four names: `codemode` tools are callable from a script and listed by the `codemode`
/// description, `deferred` ones are callable and never listed (`toToolExposure`,
/// `mcp/tools.js:25`, maps the two only for the three MCP *resource* tools). Without the exposure
/// model (native pz) every tool is direct, as it always was.
/// Decision D-11 (lead, 11-03): while pz had no codemode runtime, a tool Pi reaches through
/// codemode was declared directly, so the MCP servers of a Pi profile stayed usable. The sandbox
/// landed in CM-1..CM-7 and CM-8 is P-50, so the switch is on: a `codemode` exposure is
/// callable-only again, exactly as Pi registers it.
pub const codemode_available = true;

pub fn entryExposure(srv: *const manager.Server, tool: []const u8, exposure_model: bool) tools.Exposure {
    if (!exposure_model) return .direct;
    return exposureOf(srv.exposureFor(tool));
}

/// The registry exposure a configured exposure maps to: Pi registers the configured name
/// unchanged, except that the `codemode` runtime D-11 withheld is direct while it is off.
///
/// This is the one place the mapping lives, so flipping decision D-11's switch changes every
/// exposure at once.
pub fn exposureOf(exposure: config.Exposure) tools.Exposure {
    return switch (exposure) {
        .direct => .direct,
        .codemode => if (codemode_available) .codemode else .direct,
        .deferred => .deferred,
        .hidden => .hidden,
    };
}

/// The exposure of the three MCP resource tools, or null when no server has resources.
///
/// Pi `syncResourceTools` (`extensions/mcp/index.js:366-378`): the tools reach the enabled servers
/// whose exposure is not `hidden`, take the widest exposure of those servers — the first name of
/// `["direct", "codemode", "deferred"]` one of them has — and then register it through
/// `toToolExposure` (`extensions/mcp/resources.js:197-229`), which turns `codemode` into
/// `deferred`. Only a `direct` server declares them; every other one keeps them callable-only and
/// out of the `codemode` description. No such server, no tools.
pub fn resourceExposure(mgr: *manager.Manager) ?tools.Exposure {
    var any = false;
    var direct = false;
    // A server the tool cache declared counts with the capability the cache
    // recorded: its resources are reached the way its tools are, by starting it.
    for (mgr.servers) |*srv| {
        if (!srv.declared() or !srv.has_resources or srv.cfg.exposure == .hidden) continue;
        any = true;
        if (srv.cfg.exposure == .direct) direct = true;
    }
    if (!any) return null;
    return if (direct) .direct else .deferred;
}

/// The three resource tool entries. `entries` and `names` are the caller's, sized for them.
fn buildResourceEntries(
    mgr: *manager.Manager,
    alloc: std.mem.Allocator,
    dispatch: *tools.Dispatch,
    entries: []tools.Entry,
    names: [][]u8,
) !void {
    const exposure = resourceExposure(mgr) orelse return;
    var timeout_ms: u64 = 0;
    for (mgr.servers) |*srv| {
        if (!srv.declared() or !srv.has_resources or srv.cfg.exposure == .hidden) continue;
        if (srv.cfg.timeout_ms > timeout_ms) timeout_ms = srv.cfg.timeout_ms;
    }
    for (resources.tool_names, 0..) |tool_name, index| {
        names[index] = try alloc.dupe(u8, tool_name);
        entries[index] = .{
            .name = names[index],
            .kind = .mcp,
            .spec = .{
                .kind = .mcp,
                .desc = resources.description(tool_name).?,
                .params = &.{},
                .schema_json = resources.schema(tool_name).?,
                .out = .{ .max_bytes = registry_max_bytes, .stream = false },
                .timeout_ms = @intCast(timeout_ms),
                // Read-only tools; the MCP layer owns the approval decision.
                .destructive = false,
            },
            .dispatch = dispatch,
            .exposure = exposure,
        };
    }
}

/// Whether one of the servers' tools is reached through `tool_search`.
///
/// Pi's `ensureDiscoveryActive` (`extensions/mcp/index.js:389-399`) reads the
/// configured exposures, so the discovery tool is active before the servers
/// connect: a server whose tools are `deferred` is reached through `tool_search`,
/// and one whose tools are `codemode` through the codemode tool. The question is
/// the *configured* exposure, not the registry exposure (`exposureOf` maps both
/// to deferred), so a `codemode` server never activates `tool_search`.
pub fn needsToolSearch(servers: []const config.ServerConfig) bool {
    return hasExposure(servers, .deferred);
}

/// Whether one of the servers' tools is reached through the `codemode` tool.
///
/// Pi's `ensureDiscoveryActive` (`extensions/mcp/index.js:400-406`): a `codemode`
/// exposure asks for the codemode tool. Whether it is then activated is the
/// `autoEnableCodemode` question the manager carries (`../mcp/manager.zig:496`).
pub fn needsCodemode(servers: []const config.ServerConfig) bool {
    return hasExposure(servers, .codemode);
}

/// Whether an enabled server, or one of its tools, is configured with this exposure.
fn hasExposure(servers: []const config.ServerConfig, exposure: config.Exposure) bool {
    for (servers) |srv| {
        if (!srv.enabled) continue;
        if (srv.exposure == exposure) return true;
        for (srv.tool_exposures) |entry| {
            if (entry.exposure == exposure) return true;
        }
    }
    return false;
}

/// Builds the registry entries for the manager's tools. The descriptions and
/// schemas point into the manager's tool catalogue and stay valid as long as
/// the manager does.
///
/// `native_hub` says that the run publishes the twenty `hub_*` tools
/// itself (row P09: the owner's `provider-hub.ts` registers them, and pz
/// publishes them natively). The prepared Hub route's own rows would carry
/// the same public names, so they are left out: one tool, one row.
pub fn buildEntries(
    mgr: *manager.Manager,
    alloc: std.mem.Allocator,
    dispatch: *tools.Dispatch,
    exposure_model: bool,
    native_hub: bool,
) !Built {
    // Keep the counting and filling passes on the same published tool set.
    mgr.lockPublication();
    defer mgr.unlockPublication();
    var count: usize = 0;
    var alias_count: usize = 0;
    // A server that runs, and one the tool cache declared (lazy start): the
    // latter's tools are declared the same way and start it when called.
    for (mgr.servers) |*srv| {
        if (!srv.declared()) continue;
        for (srv.tools) |tool| {
            // A tool that was switched off for this session is not
            // published: the model cannot reach it at all.
            if (!mgr.isToolEnabled(srv.name, tool.name)) continue;
            if (exposure_model and entryExposure(srv, tool.name, true) == .hidden) continue;
            if (native_hub and workflowDefinition(srv, tool.name) != null) continue;
            count += 1;
            if (workflowDefinition(srv, tool.name) != null) alias_count += 1;
        }
    }
    // The resource tools exist only in a Pi-profile run: native pz keeps its own surface.
    const resource_count: usize = if (exposure_model and resourceExposure(mgr) != null) resources.tool_names.len else 0;
    if (count == 0 and resource_count == 0) return .{ .entries = &.{}, .names = &.{} };

    const entries = try alloc.alloc(tools.Entry, count + resource_count);
    errdefer alloc.free(entries);
    const names = try alloc.alloc([]u8, count + alias_count + resource_count);
    errdefer alloc.free(names);
    const aliases = try alloc.alloc(tools.Registry.Alias, alias_count);
    errdefer alloc.free(aliases);
    // The names are filled one at a time. The ones that are already in place
    // are freed when a later step fails.
    var filled: usize = 0;
    errdefer {
        for (names[0..filled]) |n| alloc.free(n);
    }

    var i: usize = 0;
    var alias_i: usize = 0;
    for (mgr.servers) |*srv| {
        if (!srv.declared()) continue;
        for (srv.tools) |tool| {
            if (!mgr.isToolEnabled(srv.name, tool.name)) continue;
            if (exposure_model and entryExposure(srv, tool.name, true) == .hidden) continue;
            if (native_hub and workflowDefinition(srv, tool.name) != null) continue;
            const definition = workflowDefinition(srv, tool.name);
            // A name another MCP tool already holds is republished with its own
            // hash suffix (Pi's `isTaken`); every name handed out so far is the
            // list to check.
            const name = if (definition) |def| try alloc.dupe(u8, def.public_name) else try naming.createToolName(alloc, srv.name, tool.name, names[0..filled]);
            names[filled] = name;
            filled += 1;
            if (definition) |def| {
                const hidden = try naming.createToolName(alloc, srv.name, tool.name, names[0..filled]);
                names[filled] = hidden;
                filled += 1;
                aliases[alias_i] = .{ .name = hidden, .target = def.public_name };
                alias_i += 1;
            }
            entries[i] = .{
                .name = name,
                .kind = .mcp,
                .spec = .{
                    .kind = .mcp,
                    // The model-facing text is the snippet the manager
                    // synthesised; the server's own description is the
                    // fallback when there is none.
                    .desc = if (definition) |def| def.description else if (tool.snippet.len != 0) tool.snippet else tool.description,
                    .params = &.{},
                    .schema_json = if (definition) |def| def.schema_json else tool.input_schema,
                    .out = .{ .max_bytes = registry_max_bytes, .stream = false },
                    .timeout_ms = @intCast(srv.cfg.timeout_ms),
                    // The MCP layer owns the approval decision; see the file
                    // header. pz must not ask a second time.
                    .destructive = false,
                },
                .dispatch = dispatch,
                .exposure = entryExposure(srv, tool.name, exposure_model),
            };
            i += 1;
        }
    }
    if (resource_count != 0) {
        const at = count;
        try buildResourceEntries(mgr, alloc, dispatch, entries[at..][0..resource_count], names[filled..][0..resource_count]);
        filled += resource_count;
    }
    return .{ .entries = entries, .names = names, .aliases = aliases };
}

pub fn isPreparedHub(srv: *const manager.Server) bool {
    if (!hubnames.isHub(srv.name) or !srv.ready()) return false;
    const conn = srv.conn orelse return false;
    return switch (conn) {
        .http => |connection| connection.prepared_hub != null and connection.workflow_route,
        .stdio => false,
    };
}

fn workflowDefinition(srv: *const manager.Server, remote_name: []const u8) ?*const contracts.Definition {
    if (!isPreparedHub(srv)) return null;
    for (contracts.definitions()) |*definition| {
        if (std.mem.eql(u8, definition.remote_name, remote_name)) return definition;
    }
    return null;
}

/// Runs one MCP tool call.
pub const Handler = struct {
    alloc: std.mem.Allocator,
    mgr: *manager.Manager,
    max_bytes: usize = default_max_bytes,
    now_ms: i64 = 0,
    /// Where the full text of a truncated result is written. Null leaves it
    /// unsaved, and the warning says so; the result is still the model's to
    /// read.
    save_output: ?SaveFn = saveToTempFile,

    pub fn init(opts: struct {
        alloc: std.mem.Allocator,
        mgr: *manager.Manager,
        max_bytes: usize = default_max_bytes,
        now_ms: i64 = 0,
        save_output: ?SaveFn = saveToTempFile,
    }) Handler {
        return .{
            .alloc = opts.alloc,
            .mgr = opts.mgr,
            .max_bytes = opts.max_bytes,
            .now_ms = opts.now_ms,
            .save_output = opts.save_output,
        };
    }

    pub fn run(self: Handler, call: tools.Call, sink: *tools.Sink) !tools.Result {
        if (call.kind != .mcp) return error.KindMismatch;
        if (std.meta.activeTag(call.args) != .mcp) return error.KindMismatch;

        const args = call.args.mcp;
        if (args.resource) return self.runResource(call, sink);
        if (args.server.len == 0 or args.tool.len == 0) return error.InvalidArgs;

        // The halves come from the published name; the server knows its own
        // names (see `resolveNames`). A server that starts on first use
        // replaces its tool list under the publication lock, so the lists are
        // read under it. The names it hands out stay valid after the swap:
        // a replaced list is retired, not freed.
        const names = blk: {
            self.mgr.lockPublication();
            defer self.mgr.unlockPublication();
            break :blk resolveNames(self.alloc, self.mgr.servers, .{ .server = args.server, .tool = args.tool });
        };
        const outcome = try self.mgr.callTool(self.alloc, names.server, names.tool, args.args_json, .{ .cancel = call.cancel, .call_id = call.id });
        return self.finish(call, names, outcome);
    }

    /// Consumes an owned Manager outcome through the ordinary native result path.
    pub fn finish(self: Handler, call: tools.Call, names: Split, outcome: manager.CallResult) !tools.Result {
        switch (outcome) {
            .refused => |why| switch (why) {
                // A server that did not come up names itself and why, so the
                // model (and the person reading the turn) knows which server
                // and that a second call may succeed.
                .server_starting => return self.failedOwned(call, refusalKind(why), "mcp: server \"{s}\" is still starting; call the tool again to wait for it", .{names.server}),
                .server_failed => {
                    const srv = self.mgr.findServer(names.server) orelse return shared.fail(call, .not_found, refusalMsg(.unknown_server));
                    return self.failedOwned(call, refusalKind(why), "mcp: server \"{s}\" could not start: {s}", .{ names.server, @errorName(srv.failure()) });
                },
                else => return shared.fail(call, refusalKind(why), refusalMsg(why)),
            },
            .ran => |res| return buildResult(
                self.alloc,
                call.id,
                self.now_ms,
                names,
                @min(self.max_bytes, output_max_bytes),
                self.save_output,
                res,
            ),
        }
    }

    /// One of the three MCP resource tools (`extensions/mcp/resources.js:180-262`). The arguments
    /// are the tool's own (`server`, `cursor`, `uri`), parsed here; the model's text is the JSON
    /// listing (Pi's `jsonResult`) or the resource's text, and the JSON payload is the result's
    /// `structuredContent`.
    pub fn runResource(self: Handler, call: tools.Call, _: *tools.Sink) !tools.Result {
        if (call.kind != .mcp) return error.KindMismatch;
        if (std.meta.activeTag(call.args) != .mcp) return error.KindMismatch;
        const args = call.args.mcp;
        var arena = std.heap.ArenaAllocator.init(self.alloc);
        defer arena.deinit();
        const a = arena.allocator();
        const wire = std.json.parseFromSliceLeaky(Wire, a, if (args.args_json.len != 0) args.args_json else "{}", .{
            .ignore_unknown_fields = true,
        }) catch return error.InvalidArgs;

        if (std.mem.eql(u8, args.tool, resources.read_resource)) return self.read(call, a, wire);
        if (std.mem.eql(u8, args.tool, resources.list_resources)) return self.list(call, a, wire, false);
        if (std.mem.eql(u8, args.tool, resources.list_resource_templates)) return self.list(call, a, wire, true);
        return error.InvalidArgs;
    }

    /// The arguments of the three resource tools (`stringArgument`, `resources.js:145-153`).
    const Wire = struct {
        server: ?[]const u8 = null,
        cursor: ?[]const u8 = null,
        uri: ?[]const u8 = null,

        fn clean(self: Wire, comptime field: enum { server, cursor, uri }) ?[]const u8 {
            const raw = @field(self, @tagName(field)) orelse return null;
            const trimmed = std.mem.trim(u8, raw, " \t\r\n");
            return if (trimmed.len == 0) null else trimmed;
        }
    };

    /// `readTable` of the three tools; the exposure was decided when the entries were built. A
    /// server the tool cache declared is one of them: a call that names it (`read`, a listing
    /// with `server`) starts it, and a listing without a server names it under `notStarted`.
    fn resourceServers(self: Handler, a: std.mem.Allocator) ![]*manager.Server {
        var out: std.ArrayList(*manager.Server) = .empty;
        for (self.mgr.servers) |*srv| {
            if (!srv.declared() or !srv.has_resources or srv.cfg.exposure == .hidden) continue;
            try out.append(a, srv);
        }
        return out.toOwnedSlice(a);
    }

    /// `findServer` of the resource tools (`resources.js:167-175`): the servers the tools reach,
    /// or the error text that names them.
    fn findResourceServer(self: Handler, a: std.mem.Allocator, name: []const u8) !union(enum) { found: *manager.Server, message: []const u8 } {
        for (self.mgr.servers) |*srv| {
            if (!std.mem.eql(u8, srv.name, name)) continue;
            if (!srv.declared()) continue;
            if (srv.has_resources and srv.cfg.exposure != .hidden) return .{ .found = srv };
            break;
        }
        var names: std.ArrayList(u8) = .empty;
        for (try self.resourceServers(a)) |srv| {
            if (names.items.len != 0) try names.appendSlice(a, ", ");
            try names.appendSlice(a, srv.name);
        }
        return .{ .message = try std.fmt.allocPrint(
            a,
            "MCP server \"{s}\" has no resources{s}{s}",
            .{ name, if (names.items.len != 0) ". Servers with resources: " else "" , names.items },
        ) };
    }

    fn read(self: Handler, call: tools.Call, a: std.mem.Allocator, wire: Wire) !tools.Result {
        const server_name = wire.clean(.server) orelse return self.failed(call, "server must be provided", .{});
        const uri = wire.clean(.uri) orelse return self.failed(call, "uri must be provided", .{});
        const found = try self.findResourceServer(a, server_name);
        const srv = switch (found) {
            .found => |srv| srv,
            .message => |text| return self.failed(call, "{s}", .{text}),
        };
        if (try self.startProblem(a, srv, call.cancel)) |text| return self.failed(call, "{s}", .{text});
        const contents_json = (srv.conn orelse return self.failed(call, "MCP server \"{s}\" is not connected yet", .{server_name})).readResource(a, uri) catch |err| return self.failed(
            call,
            "MCP server \"{s}\" could not read {s}: {s}",
            .{ srv.name, uri, @errorName(err) },
        );
        const contents = std.json.parseFromSliceLeaky(std.json.Value, a, contents_json, .{}) catch return error.MalformedResponse;
        const text = try resources.readText(a, uri, contents);
        const payload = try payloadJson(a, .{
            .server = srv.name,
            .uri = uri,
            .contents = contents,
        });
        return self.result(call, text, payload);
    }

    /// `list` of the listing tools (`resources.js:177-215`): one server's page, or every page of
    /// every running server with the failures collected under `errors` and the servers not
    /// started under `notStarted`.
    fn list(self: Handler, call: tools.Call, a: std.mem.Allocator, wire: Wire, templates: bool) !tools.Result {
        const key = if (templates) resources.resource_templates_key else resources.resources_key;
        var payload: std.json.ObjectMap = .empty;
        var timeout_ms: u64 = 0;

        if (wire.clean(.server)) |server_name| {
            const found = try self.findResourceServer(a, server_name);
            const srv = switch (found) {
                .found => |srv| srv,
                .message => |text| return self.failed(call, "{s}", .{text}),
            };
            timeout_ms = srv.cfg.timeout_ms;
            if (try self.startProblem(a, srv, call.cancel)) |text| return self.failed(call, "{s}", .{text});
            const page = pageOf(srv, a, templates, wire.clean(.cursor)) catch |err| return self.failed(
                call,
                "MCP server \"{s}\" could not list {s}: {s}",
                .{ srv.name, key, @errorName(err) },
            );
            try payload.put(a, "server", .{ .string = srv.name });
            var page_items: std.json.Array = .init(a);
            for (try listedItems(a, srv.name, page.items_json)) |item| try page_items.append(item);
            try payload.put(a, key, .{ .array = page_items });
            if (page.next_cursor) |cursor| try payload.put(a, "nextCursor", .{ .string = cursor });
        } else {
            // `cursor` without a server names no listing to continue.
            if (wire.clean(.cursor) != null) return shared.fail(call, .exec, "cursor can only be used when a server is specified");
            var items: std.json.Array = .init(a);
            var errors: std.json.Array = .init(a);
            var not_started: std.json.Array = .init(a);
            // Lazy start: a listing without a server starts none. It lists what the running
            // servers have and names the ones not started, so the model can ask for one by
            // name; a listing with `server` starts that one. Only the manager's preparation
            // makes a slot `.idle`, so a slot that is not idle here is running or was started
            // by another call, and `startProblem` only waits for it.
            for (try self.resourceServers(a)) |srv| {
                if (srv.idle()) {
                    try not_started.append(.{ .string = srv.name });
                    continue;
                }
                if (srv.cfg.timeout_ms > timeout_ms) timeout_ms = srv.cfg.timeout_ms;
                if (try self.startProblem(a, srv, call.cancel)) |text| {
                    try errors.append(try errorEntry(a, srv.name, text));
                    continue;
                }
                var cursor: ?[]const u8 = null;
                var pages: usize = 0;
                while (true) {
                    pages += 1;
                    if (pages > max_resource_pages) {
                        try errors.append(try errorEntry(a, srv.name, "too many pages"));
                        break;
                    }
                    const page = pageOf(srv, a, templates, cursor) catch |err| {
                        try errors.append(try errorEntry(a, srv.name, @errorName(err)));
                        break;
                    };
                    for (try listedItems(a, srv.name, page.items_json)) |item| try items.append(item);
                    cursor = page.next_cursor;
                    if (cursor == null) break;
                }
            }
            try payload.put(a, key, .{ .array = items });
            if (errors.items.len != 0) try payload.put(a, "errors", .{ .array = errors });
            if (not_started.items.len != 0) {
                try payload.put(a, "notStarted", .{ .array = not_started });
                try payload.put(a, "notStartedHint", .{ .string = if (templates) not_started_hint_templates else not_started_hint });
            }
        }
        const text = try std.json.Stringify.valueAlloc(a, std.json.Value{ .object = payload }, .{});
        return self.result(call, text, text);
    }

    /// `jsonResult`/`read`'s result: the model sees `text` (through Pi's limiter), the payload is
    /// the `structuredContent`.
    fn result(self: Handler, call: tools.Call, text: []const u8, payload: []const u8) !tools.Result {
        var limited = try limit(self.alloc, text, @min(self.max_bytes, output_max_bytes), self.save_output);
        defer limited.deinit(self.alloc);
        var out = try shared.buildSlicedResult(self.alloc, call.id, self.now_ms, .{
            .chunk = limited.text,
            .truncated = limited.truncated,
            .meta = null,
        });
        out.structured_json = try self.alloc.dupe(u8, payload);
        out.structured_owned = true;
        return out;
    }

    /// Lazy start: a resource server the tool cache declared is started here and waited for, as
    /// a call waits (`manager.Manager.callTool`). Null when it runs; otherwise the text that says
    /// which server and why, allocated in `a`.
    fn startProblem(self: Handler, a: std.mem.Allocator, srv: *manager.Server, cancel: ?*tools.CancelSrc) !?[]const u8 {
        self.mgr.startAndWait(srv, cancel) catch |err| switch (err) {
            error.Canceled => return error.Canceled,
            error.ServerFailed => return try std.fmt.allocPrint(a, "MCP server \"{s}\" could not start: {s}", .{ srv.name, @errorName(srv.failure()) }),
            error.ServerStillStarting, error.ServerNotStarted => return try std.fmt.allocPrint(a, "MCP server \"{s}\" is still starting; call the tool again to wait for it", .{srv.name}),
        };
        return null;
    }

    /// A refused call whose message names the server: the text is the result's own output chunk,
    /// and the failure message points at it, so both live as long as the result does.
    fn failedOwned(self: Handler, call: tools.Call, kind: tools.Result.ErrKind, comptime fmt: []const u8, fmt_args: anytype) !tools.Result {
        const text = try std.fmt.allocPrint(self.alloc, fmt, fmt_args);
        defer self.alloc.free(text);
        var out = try shared.buildSlicedResult(self.alloc, call.id, self.now_ms, .{
            .chunk = text,
            .truncated = false,
            .meta = null,
        });
        out.final = .{ .failed = .{ .kind = kind, .msg = out.out[0].chunk } };
        return out;
    }

    /// An error result that names the server or the argument, in Pi's shape: the tool failed and
    /// the text is the message. The text is the result's own (`failedOwned`): the resource tools
    /// build their arguments and listings in an arena that is gone when the call returns, so a
    /// message pointing into it would be read after it was freed.
    fn failed(self: Handler, call: tools.Call, comptime fmt: []const u8, fmt_args: anytype) !tools.Result {
        return self.failedOwned(call, .exec, fmt, fmt_args);
    }

    pub fn deinitResult(self: Handler, res: tools.Result) void {
        shared.deinitResult(self.alloc, res);
    }
};

/// Longest listing of one server the resource tools follow before they give up on the cursor.
const max_resource_pages: usize = 100;

/// What a listing without a server says about the servers it did not start (`notStarted`).
const not_started_hint = notStartedHint(resources.list_resources, "resources");
const not_started_hint_templates = notStartedHint(resources.list_resource_templates, "resource templates");

fn notStartedHint(comptime tool: []const u8, comptime what: []const u8) []const u8 {
    return "These servers have resources and are not running. Call " ++ tool ++
        " with server set to one of them to start it and list its " ++ what ++ ".";
}

/// One page of a server's resources or templates.
fn pageOf(srv: *manager.Server, a: std.mem.Allocator, templates: bool, cursor: ?[]const u8) !resources.Page {
    const conn = srv.conn orelse return error.ServerNotConnected;
    return if (templates) conn.resourceTemplatesPage(a, cursor) else conn.resourcesPage(a, cursor);
}

/// `listed(server, item)`: the page's items without MCP App resources, each tagged with its
/// server.
fn listedItems(a: std.mem.Allocator, server: []const u8, items_json: []const u8) ![]std.json.Value {
    const parsed = try std.json.parseFromSliceLeaky(std.json.Value, a, items_json, .{});
    if (parsed != .array) return error.MalformedResponse;
    var out: std.ArrayList(std.json.Value) = .empty;
    for (parsed.array.items) |item| {
        if (resources.isMcpAppResource(item)) continue;
        try out.append(a, try resources.listed(a, server, item));
    }
    return out.toOwnedSlice(a);
}

/// One entry of a listing's `errors` array (`resources.js:40-51`).
fn errorEntry(a: std.mem.Allocator, server: []const u8, message: []const u8) !std.json.Value {
    var map: std.json.ObjectMap = .empty;
    try map.put(a, "server", .{ .string = server });
    try map.put(a, "error", .{ .string = message });
    return .{ .object = map };
}

/// A JSON object from a Zig value, owned by `a`.
fn payloadJson(a: std.mem.Allocator, value: anytype) ![]const u8 {
    return std.json.Stringify.valueAlloc(a, value, .{});
}

/// The model-facing text of one MCP result, after Pi's limiter.
pub const Limited = struct {
    /// What the model sees. Owned by the caller.
    text: []u8,
    /// Whether the text was cut.
    truncated: bool,
    /// Where the full text was saved, when it was. Owned by the caller.
    full_output_path: ?[]u8 = null,

    pub fn deinit(self: *Limited, alloc: std.mem.Allocator) void {
        alloc.free(self.text);
        if (self.full_output_path) |path| alloc.free(path);
        self.* = undefined;
    }
};

/// Saves the full text of a truncated result and returns the path it wrote,
/// owned by `alloc`. Any failure is reported to the model instead of ending the
/// call.
pub const SaveFn = *const fn (alloc: std.mem.Allocator, text: []const u8) anyerror![]u8;

/// `saveToTempFile` (Pi 1.4.0 `extensions/mcp/tools.js:36-38` →
/// `utils/output-files.js` `writeOutputFile`): the full text of a truncated
/// result goes to `<tmp>/pi-mcp-<16 hex>.txt`, which the model reads with its
/// `read` tool. Only the user may read it (`fs_secure` creates it 0600).
pub fn saveToTempFile(alloc: std.mem.Allocator, text: []const u8) ![]u8 {
    const dir = try pi_exec.tempDir(alloc);
    defer alloc.free(dir);
    var id: [8]u8 = undefined;
    iog.randomBytes(&id);
    const hex = std.fmt.bytesToHex(id, .lower);
    const sep: []const u8 = if (pi_exec.is_windows) "\\" else "/";
    const path = try std.fmt.allocPrint(alloc, "{s}{s}pi-mcp-{s}.txt", .{ dir, sep, hex });
    errdefer alloc.free(path);
    const file = try fs_secure.createFilePath(path, .{ .exclusive = true });
    defer file.close(iog.get());
    try iog.fileWriteAll(file, text);
    return path;
}

/// `limitMcpContent` (Pi 1.4.0 `extensions/mcp/tools.js:127-152`): the model
/// sees at most `max_bytes` of an MCP result. Text beyond that keeps its start
/// and its end, the middle becomes `…N chars truncated…`
/// (`truncate.truncateMiddle`), and the whole text is prefixed with Pi's
/// warning: the original token count (`ceil(bytes / 4)`), the original line
/// count, and where the full text was saved.
pub fn limit(
    alloc: std.mem.Allocator,
    text: []const u8,
    max_bytes: usize,
    save_output: ?SaveFn,
) !Limited {
    const middle = try tools.truncate.truncateMiddle(alloc, text, max_bytes);
    if (!middle.truncated) return .{ .text = middle.content, .truncated = false };
    // The middle is the limiter's to free: only its text is kept.
    defer alloc.free(middle.content);

    var full_output_path: ?[]u8 = null;
    var save_error: ?anyerror = null;
    if (save_output) |save| {
        if (save(alloc, text)) |path| {
            full_output_path = path;
        } else |err| {
            save_error = err;
        }
    } else {
        save_error = error.NoOutputWriter;
    }
    errdefer if (full_output_path) |path| alloc.free(path);

    var out: std.Io.Writer.Allocating = .init(alloc);
    errdefer out.deinit();
    try out.writer.print("Warning: truncated output (original token count: {d})\nTotal output lines: {d}\n\n{s}\n\n", .{
        (middle.total_bytes + 3) / 4,
        middle.total_lines,
        middle.content,
    });
    if (full_output_path) |path| {
        try out.writer.print("[Full output: {s} (read it with offset/limit)]", .{path});
    } else {
        try out.writer.print("[Could not save the full output: {s}]", .{@errorName(save_error orelse error.OutputUnavailable)});
    }
    return .{ .text = try out.toOwnedSlice(), .truncated = true, .full_output_path = full_output_path };
}

/// The pz result for what the server returned: the limited text, the
/// structured content, and — for Pi's `isError` — an error result that still
/// carries the server's text.
///
/// `res` is consumed: its text and content are freed, and its structured
/// content is handed to the result.
pub fn buildResult(
    alloc: std.mem.Allocator,
    call_id: []const u8,
    now_ms: i64,
    names: Split,
    max_bytes: usize,
    save_output: ?SaveFn,
    res: client.CallResult,
) !tools.Result {
    defer alloc.free(res.text);
    defer if (res.content_json) |bytes| alloc.free(bytes);
    errdefer if (res.details_json) |bytes| alloc.free(bytes);

    var limited = try limit(alloc, res.text, max_bytes, save_output);
    defer limited.deinit(alloc);
    // Pi's `convertMcpResult`: an `isError` result with no content of its own
    // still says what happened, with the server's own names.
    const error_text: ?[]u8 = if (res.is_error and res.text.len == 0)
        try std.fmt.allocPrint(alloc, "MCP tool {s}/{s} returned an error", .{ names.server, names.tool })
    else
        null;
    defer if (error_text) |text| alloc.free(text);

    var result = try shared.buildSlicedResult(alloc, call_id, now_ms, .{
        .chunk = error_text orelse limited.text,
        .truncated = limited.truncated,
        .meta = null,
    });
    errdefer shared.deinitResult(alloc, result);
    result.details_json = res.details_json;
    result.details_owned = res.details_json != null;
    if (res.is_error) {
        // `resultOut` (loop.zig) gives the model `failed.msg` and nothing else,
        // so an error result carries its own text there: the content the server
        // sent, or the sentence above.
        result.final = .{ .failed = .{ .kind = .exec, .msg = result.out[0].chunk } };
    }
    return result;
}

test "MC02 Dispatch forwards actual Call.cancel through Manager to blocked HTTP" {
    try mc02Dispatch(true);
}

test "MC02 successful Dispatch transfers owned Manager text to output" {
    try mc02Dispatch(false);
}

fn mc02Dispatch(canceled: bool) !void {
    const mock = @import("../../test/mcp_deadline_mock.zig");
    const alloc = std.testing.allocator;
    var cancel: mock.Cancel = .{};
    var server = try mock.Server.init();
    defer server.deinit();
    server.cancel = if (canceled) &cancel else null;
    server.method = if (canceled) "tools/call" else "never";
    server.stage = .body;
    var future = try server.start();
    defer server.join(&future) catch @panic("MC02 mock join failed");
    const url = try server.url(alloc);
    defer alloc.free(url);
    const Approval = struct {
        gate: manager.Gate = .{ .vt = &manager.Gate.Bind(@This(), decide).vt },
        fn decide(_: *@This(), _: manager.Request) !manager.Decision {
            return .allow_once;
        }
    };
    var approval: Approval = .{};
    const mgr = try manager.Manager.start(alloc, &.{.{ .name = "mock", .command = "", .url = url, .timeout_ms = 2000 }}, .{ .gate = &approval.gate });
    defer mgr.deinit();
    try std.testing.expectEqual(@as(usize, 0), mgr.failures.len);
    const Wrap = struct {
        dispatch: tools.Dispatch = .{ .vt = &tools.Dispatch.Bind(@This(), run).vt },
        handler: Handler,
        fn run(self: *@This(), call: tools.Call, sink: *tools.Sink) !tools.Result {
            return self.handler.run(call, sink);
        }
    };
    var wrap = Wrap{ .handler = Handler.init(.{ .alloc = alloc, .mgr = mgr }) };
    const Events = struct {
        sink: tools.Sink = .{ .vt = &tools.Sink.Bind(@This(), push).vt },
        fn push(_: *@This(), _: tools.Event) !void {}
    };
    var events: Events = .{};
    const result = wrap.dispatch.run(.{
        .id = "MC02", .kind = .mcp,
        .args = .{ .mcp = .{ .server = "mock", .tool = "echo", .args_json = "{}" } },
        .src = .system, .at_ms = 0, .cancel = &cancel.cancel_src,
    }, &events.sink);
    if (result) |value| {
        wrap.handler.deinitResult(value);
        if (canceled) return error.TestExpectedError;
        try std.testing.expectEqual(.ok, std.meta.activeTag(value.final));
    } else |err| {
        if (!canceled) return err;
        try std.testing.expectEqual(error.Canceled, err);
    }
    if (canceled) try std.testing.expect(server.entered.load(.acquire));
}

fn refusalKind(why: manager.Refusal) tools.Result.ErrKind {
    return switch (why) {
        .unknown_server, .unknown_tool => .not_found,
        .not_approved, .gate_failed, .unanswered, .pin_mismatch, .tool_disabled => .denied,
        .server_starting, .server_failed => .exec,
    };
}

/// The fixed text of a refusal. `Handler.finish` names the server in the two about a server that
/// did not come up.
fn refusalMsg(why: manager.Refusal) []const u8 {
    return switch (why) {
        .unknown_server => "mcp: no such server",
        .unknown_tool => "mcp: server does not publish that tool",
        .not_approved => "mcp: tool not approved",
        .gate_failed => "mcp: approval gate failed",
        .unanswered => "mcp: tool not approved: the person was asked and nobody answered in time",
        .pin_mismatch => "mcp: the tool changed since it was pinned",
        .tool_disabled => "mcp: the tool is switched off for this session",
        .server_starting => "mcp: the server is still starting",
        .server_failed => "mcp: the server could not start",
    };
}

// ── Tests ────────────────────────────────────────────────────────────────

const testing = std.testing;

test "namespaced name is prefixed and reversible" {
    const name = try namespacedName(testing.allocator, "fs", "fs_glob");
    defer testing.allocator.free(name);
    try testing.expectEqualStrings("mcp__fs__fs_glob", name);

    const split = splitName(name) orelse return error.TestUnexpectedResult;
    try testing.expectEqualStrings("fs", split.server);
    try testing.expectEqualStrings("fs_glob", split.tool);
}

test "a tool name may contain the separator" {
    const name = try namespacedName(testing.allocator, "fs", "a__b");
    defer testing.allocator.free(name);
    try testing.expectEqualStrings("mcp__fs__a__b", name);
    const split = splitName(name) orelse return error.TestUnexpectedResult;
    try testing.expectEqualStrings("fs", split.server);
    try testing.expectEqualStrings("a__b", split.tool);
}

test "splitName rejects names that are not MCP tool names" {
    try testing.expect(splitName("read") == null);
    try testing.expect(splitName("mcp__fs") == null);
    try testing.expect(splitName("mcp____tool") == null);
    try testing.expect(splitName("mcp__fs__") == null);
    try testing.expect(splitName("") == null);
}

test "splitName never mistakes a builtin name for an MCP one" {
    for ([_][]const u8{ "read", "write", "bash", "edit", "grep", "find", "ls", "agent", "web", "ask", "skill" }) |name| {
        try testing.expect(splitName(name) == null);
    }
}

/// The two ways Pi's limiter can save the full text of a truncated result:
/// one that works and one that does not.
const SaveStub = struct {
    var saved: usize = 0;

    fn save(alloc: std.mem.Allocator, _: []const u8) anyerror![]u8 {
        saved += 1;
        return alloc.dupe(u8, "/tmp/pi-mcp-full.txt");
    }

    fn fail(_: std.mem.Allocator, _: []const u8) anyerror![]u8 {
        return error.AccessDenied;
    }
};

test "PI140-P13-mcp-name-cap" {
    const alloc = testing.allocator;
    try testing.expectEqual(@as(usize, 64), naming.max_tool_name_length);

    // A name that fits is published as it is, with Pi's `[^A-Za-z0-9_]` → `_`.
    const plain = try namespacedName(alloc, "fs", "read-file.txt");
    defer alloc.free(plain);
    try testing.expectEqualStrings("mcp__fs__read_file_txt", plain);

    // A longer name is cut to 64 characters and ends in `_` and the first 8 hex
    // digits of SHA-256 of `<server>` NUL `<tool>`.
    const server = "server-with-a-name-that-is-long-enough-to-need-cutting";
    const tool = "a_tool_name_that_is_also_rather_long_indeed";
    const long = try namespacedName(alloc, server, tool);
    defer alloc.free(long);
    try testing.expectEqual(naming.max_tool_name_length, long.len);
    try testing.expectEqual(@as(u8, '_'), long[long.len - 9]);
    const hash = naming.nameHash(server, tool);
    try testing.expectEqualStrings(&hash, long[long.len - 8 ..]);
    try testing.expect(std.mem.startsWith(u8, long, "mcp__server_with_a_name_that_is_long_enough"));

    // Sanitisation can map two tools onto one name (`a-b` and `a_b`); the tool
    // that gets there second takes the suffix, and it is its own suffix.
    const first = try naming.createToolName(alloc, "a-b", "x", &.{});
    defer alloc.free(first);
    try testing.expectEqualStrings("mcp__a_b__x", first);
    const second = try naming.createToolName(alloc, "a_b", "x", &.{first});
    defer alloc.free(second);
    try testing.expect(!std.mem.eql(u8, first, second));
    try testing.expectEqualStrings(first, second[0..first.len]);
    try testing.expectEqual(@as(u8, '_'), second[first.len]);
    const second_hash = naming.nameHash("a_b", "x");
    try testing.expectEqualStrings(&second_hash, second[first.len + 1 ..]);

    // The published name is what the registry carries: a name Pi had to rewrite
    // must still reach the server's own tool name. `a-b` sanitises to `a_b`,
    // which is also a legal server name, so the two collide; the tool that got
    // there second takes the suffix, and the catalogue is what tells them apart.
    // `client.Tool` fields are mutable; the test never writes them.
    const raw_tools = [_]client.Tool{.{
        .name = @constCast("x"),
        .description = @constCast(""),
        .input_schema = @constCast("{}"),
    }};
    const servers = [_]manager.Server{
        .{ .name = "a-b", .cfg = undefined, .rec = undefined, .conn = undefined, .tools = @constCast(&raw_tools) },
        .{ .name = "a_b", .cfg = undefined, .rec = undefined, .conn = undefined, .tools = @constCast(&raw_tools) },
    };
    const plain_pair = resolveNames(alloc, &servers, splitName(first).?);
    try testing.expectEqualStrings("a-b", plain_pair.server);
    try testing.expectEqualStrings("x", plain_pair.tool);
    const suffixed_pair = resolveNames(alloc, &servers, splitName(second).?);
    try testing.expectEqualStrings("a_b", suffixed_pair.server);
    try testing.expectEqualStrings("x", suffixed_pair.tool);
}

test "PI140-P13-mcp-result-limiter" {
    const alloc = testing.allocator;
    SaveStub.saved = 0;

    // Pi's cap: 20 KiB of model-facing MCP text, cut in the middle.
    try testing.expectEqual(@as(usize, 20 * 1024), output_max_bytes);
    try testing.expectEqual(output_max_bytes, default_max_bytes);

    var body: [output_max_bytes + 4096]u8 = undefined;
    @memset(&body, 'a');
    @memcpy(body[0..4], "HEAD");
    @memcpy(body[body.len - 4 ..], "TAIL");
    const middle_at = body.len / 2 - 3;
    for ("MIDDLE", 0..) |c, i| body[middle_at + i] = c;
    body[10] = '\n';

    var limited = try limit(alloc, &body, output_max_bytes, SaveStub.save);
    defer limited.deinit(alloc);
    try testing.expect(limited.truncated);
    try testing.expectEqual(@as(usize, 1), SaveStub.saved);
    try testing.expectEqualStrings("/tmp/pi-mcp-full.txt", limited.full_output_path.?);
    // The start and the end survive; the middle does not.
    try testing.expect(std.mem.indexOf(u8, limited.text, "HEAD") != null);
    try testing.expect(std.mem.indexOf(u8, limited.text, "TAIL") != null);
    try testing.expect(std.mem.indexOf(u8, limited.text, "MIDDLE") == null);
    try testing.expect(std.mem.indexOf(u8, limited.text, "…") != null);
    try testing.expect(std.mem.indexOf(u8, limited.text, " chars truncated…") != null);
    // Pi's warning: the original token and line counts, then the middle cut,
    // then where the full text went.
    const warning = try std.fmt.allocPrint(alloc, "Warning: truncated output (original token count: {d})\nTotal output lines: {d}\n\n", .{
        (body.len + 3) / 4,
        tools.truncate.countLines(&body),
    });
    defer alloc.free(warning);
    try testing.expect(std.mem.startsWith(u8, limited.text, warning));
    const full_line = "[Full output: /tmp/pi-mcp-full.txt (read it with offset/limit)]";
    try testing.expectEqualStrings(full_line, limited.text[limited.text.len - full_line.len ..]);

    // Under the cap the text is the server's own, and nothing is written.
    var small = try limit(alloc, "ok", output_max_bytes, SaveStub.save);
    defer small.deinit(alloc);
    try testing.expect(!small.truncated);
    try testing.expectEqualStrings("ok", small.text);
    try testing.expect(small.full_output_path == null);
    try testing.expectEqual(@as(usize, 1), SaveStub.saved);

    // A save that fails says so instead of losing the warning.
    var unsaved = try limit(alloc, &body, 256, SaveStub.fail);
    defer unsaved.deinit(alloc);
    try testing.expect(unsaved.truncated);
    try testing.expect(std.mem.endsWith(u8, unsaved.text, "[Could not save the full output: AccessDenied]"));

    // An `isError` result with nothing to show still says what happened, with
    // the server's own names.
    const names: Split = .{ .server = "fs", .tool = "glob" };
    const empty = try alloc.dupe(u8, "");
    const reported = try buildResult(alloc, "c1", 7, names, default_max_bytes, SaveStub.save, .{ .is_error = true, .text = empty });
    defer shared.deinitResult(alloc, reported);
    try testing.expectEqualStrings("MCP tool fs/glob returned an error", reported.final.failed.msg);

    // An `isError` result that does have text keeps that text.
    const boom = try alloc.dupe(u8, "boom");
    const content_error = try buildResult(alloc, "c2", 7, names, default_max_bytes, SaveStub.save, .{ .is_error = true, .text = boom });
    defer shared.deinitResult(alloc, content_error);
    try testing.expectEqualStrings("boom", content_error.final.failed.msg);
}
