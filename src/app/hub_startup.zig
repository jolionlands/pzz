//! Explicit native Hub launch context. Loading never resolves credentials.
const std = @import("std");
const hubnames = @import("../core/names.zig");
const iog = @import("iog");
const hub = @import("../core/providers/hub.zig");
const models_json = @import("../core/providers/models_json.zig");
const no_grow = @import("../core/no_grow.zig");
const hub_catalog = @import("hub_catalog.zig");
const Allocator = std.mem.Allocator;

pub const LoadInput = struct {
    context_path: []const u8,
    models_path: ?[]const u8 = null,
    selected_model: []const u8,
    thinking: []const u8 = "off",
    client_host: []const u8,
    harness_version: []const u8,
};

/// Owns the prepared route and native registry from one models.json snapshot.
/// Config may contain unrelated provider keys and is never inspection metadata.
pub const State = struct {
    prepared: hub.Prepared,
    config: models_json.Config,
    /// The run's selected model when the run calls it (`ExtensionLoadInput.required`)
    /// and no catalog lists it: not `config/providers.json`, not pz's cache of
    /// the hub's live catalog, not the live catalog fetched once to decide.
    /// The catalog is prepared with the smart route selected, but the run
    /// keeps its own model and says this one is missing; it is never swapped
    /// for `hub-auto`. Owned by `prepared`.
    missing: ?[]const u8 = null,
    /// One warning of the load for the startup line (a damaged cache, a live
    /// fetch that failed, a cache that could not be saved). Owned by
    /// `prepared`.
    notice: ?[]const u8 = null,
    /// The load fetched the hub's live catalog (the selected model was in
    /// neither the file nor the cache): the start has nothing to refresh.
    fetched: bool = false,
    /// The load read the hub's catalog file alone: no cache of the live
    /// catalog and no fetch (`--file-catalog`, or no home to keep a cache
    /// in). A line that names what was read must say so.
    file_only: bool = false,

    pub fn copyConfig(self: *const State, allocator: Allocator) Allocator.Error!models_json.Config {
        // The arena never grows a block in place: whether an in-place growth
        // succeeds depends on the heap layout, so the number of allocations a
        // copy performs could differ between two identical runs, and an
        // allocation-failure sweep would then report NondeterministicMemoryUsage.
        var arena = try no_grow.Arena.init(allocator);
        errdefer arena.deinit();
        const providers = try ownedCopy(arena.allocator(), self.config.providers);
        return .{ .arena = arena, .providers = providers };
    }

    pub fn deinit(self: *State) void {
        self.config.deinit();
        self.prepared.deinit();
        self.* = undefined;
    }
};

pub const Error = error{
    OutOfMemory, InvalidContext, InvalidReference, ContextReadFailed,
    DocumentReadFailed, DocumentTooLarge, CatalogRequired, InvalidModels,
    InvalidCatalog, InvalidLimits, InvalidModel, InvalidOutputAllowance,
    InvalidCredentialReference, CredentialOriginMismatch, InvalidIdentity,
    InvalidTimeout, InvalidUrl, EmptyCatalog, SelectedModelMissing,
    UnsupportedHeaders, UnsupportedThinking, InvalidPreparation,
    /// The live catalog (pz's cache of it) is not a catalog.
    InvalidLiveCatalog,
    /// `HUB_HOME` is set and empty (`credentials.ts` `instanceHome()`).
    HubHomeEmpty,
    /// The endpoint is not the default loopback and the extension has no
    /// explicit token (`credentials.ts` `loadToken()`).
    HubTokenRequired,
};
const context_limit = 64 * 1024;
const document_limit = 4 * 1024 * 1024;
const Context = struct {
    connection: struct {
        base_url: []const u8 = "http://127.0.0.1:8280/v1",
        mcp_url: ?[]const u8 = null,
        instance_dir: ?[]const u8 = null,
        identity: ?[]const u8 = null,
        timeout_ms: u32 = 15000,
        credential: hub.CredentialRefs,
    },
    catalog_file: ?[]const u8 = null,
    limits_file: ?[]const u8 = null,
};

/// All I/O is limited to the explicitly selected metadata documents. Credential
/// references are copied into Prepared and resolved only by a live consumer.
pub fn load(allocator: Allocator, input: LoadInput) Error!hub.Prepared {
    var state = try loadState(allocator, input);
    state.config.deinit();
    return state.prepared;
}

/// Prepare both route and registry from the same bounded models.json read.
/// Neither owner is published until all validation and allocations succeed.
pub fn loadState(allocator: Allocator, input: LoadInput) Error!State {
    try checkPath(input.context_path);
    if (input.models_path) |path| try checkPath(path);
    // The documents and the JSON parses below live and die inside this
    // function, so they use an allocator that never grows a block in place:
    // whether an in-place growth succeeds depends on the heap layout, so the
    // number of allocations this function performs could differ between two
    // identical runs, and an allocation-failure sweep would then report
    // NondeterministicMemoryUsage. The published state keeps the caller's
    // allocator, because it outlives this function.
    var local_grow = no_grow.NoGrow.init(allocator);
    const local = local_grow.allocator();
    const raw_context = readDocument(local, input.context_path, context_limit, false) catch |err| switch (err) {
        error.DocumentReadFailed => return error.ContextReadFailed,
        else => return err,
    };
    defer clearFree(local, raw_context);
    // std.json's typed integer parser accepts numeric strings. Validate JSON
    // token kinds before converting, so context has a strict external schema.
    const shape = std.json.parseFromSlice(std.json.Value, local, raw_context.?, .{}) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.InvalidContext,
    };
    defer shape.deinit();
    try checkShape(Context, shape.value);
    const parsed = std.json.parseFromSlice(Context, local, raw_context.?, .{ .ignore_unknown_fields = false }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.InvalidContext,
    };
    defer parsed.deinit();
    const context = parsed.value;
    if (context.connection.instance_dir) |dir| try checkPath(dir);
    var paths_grow = no_grow.NoGrow.init(allocator);
    var paths = std.heap.ArenaAllocator.init(paths_grow.allocator());
    defer paths.deinit();
    const scratch = paths.allocator();
    const catalog_path = if (context.catalog_file) |path| path else if (context.connection.instance_dir) |dir|
        try std.fs.path.join(scratch, &.{ dir, "config", "providers.json" })
    else return error.CatalogRequired;
    try checkPath(catalog_path);
    const limits_path = if (context.limits_file) |path| path else if (context.connection.instance_dir) |dir|
        try std.fs.path.join(scratch, &.{ dir, "config", "model_limits.json" })
    else null;
    if (limits_path) |path| try checkPath(path);
    const catalog = try readDocument(local, catalog_path, document_limit, false);
    defer clearFree(local, catalog);
    const limits = if (limits_path) |path| try readDocument(local, path, document_limit, context.limits_file == null) else null;
    defer clearFree(local, limits);
    const models = if (input.models_path) |path| try readDocument(local, path, document_limit, true) else null;
    defer clearFree(local, models);
    var prepared = hub.prepare(allocator, .{
        .connection = .{
            .base_url = context.connection.base_url,
            .mcp_url = context.connection.mcp_url,
            .instance_dir = context.connection.instance_dir,
            .identity = context.connection.identity,
            .timeout_ms = context.connection.timeout_ms,
            .credential = context.connection.credential,
            .client_host = input.client_host,
            .harness_version = input.harness_version,
        },
        .catalog_json = catalog.?,
        .limits_json = limits,
        .models_json = models,
        .selected_model = input.selected_model,
        .thinking = input.thinking,
    }) catch |err| return preparationError(err);
    errdefer prepared.deinit();
    const config = try registryConfig(allocator, models, &prepared);
    // A launch context carries its own catalog: no cache, no fetch.
    return .{ .prepared = prepared, .config = config, .file_only = true };
}

/// The Pi extension route (`provider-hub.ts`): the hub endpoint and the
/// credential come from the profile's `models.json` `hub` provider, not
/// from an `mcp.json`. The extension derives the endpoint the same way the
/// Hub service does (PARITY.md MEY-01): the provider's `baseUrl` is
/// normalized to end in `/v1`, and the MCP URL is that with `/v1` replaced by
/// `/mcp`. `HUB_MCP_URL` overrides the endpoint and
/// `HUB_REQUEST_TIMEOUT_MS` overrides the timeout (MEY-01, MEY-02); the
/// transport is the existing HTTP MCP client.
///
/// Returns null when the profile has no `hub` provider entry. The caller
/// owns the route.
pub const ExtensionInput = struct {
    models_path: []const u8,
    mcp_url: ?[]const u8 = null,
    timeout_ms: ?u32 = null,
    client_host: []const u8 = "",
    harness_version: []const u8 = "",
    env: models_json.EnvLookup,
};

pub fn extensionRoute(allocator: Allocator, input: ExtensionInput) Error!?hub.Route {
    try checkPath(input.models_path);
    var local_grow = no_grow.NoGrow.init(allocator);
    const local = local_grow.allocator();
    const raw = try readDocument(local, input.models_path, document_limit, true);
    defer clearFree(local, raw);
    const bytes = raw orelse return null;
    const parsed = std.json.parseFromSlice(std.json.Value, local, bytes, .{}) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.InvalidModels,
    };
    defer parsed.deinit();
    if (parsed.value != .object) return error.InvalidModels;
    const providers = providerMap(parsed.value.object);
    var provider: ?std.json.ObjectMap = null;
    var it = providers.iterator();
    while (it.next()) |entry| {
        if (!hubnames.isHubIgnoreCase(entry.key_ptr.*)) continue;
        if (provider != null) return error.InvalidModels;
        if (entry.value_ptr.* != .object) return error.InvalidModels;
        provider = entry.value_ptr.object;
    }
    const fields = provider orelse return null;
    const base_url = (try optionalString(fields, "baseUrl")) orelse "http://127.0.0.1:8280/v1";
    const api_key = try optionalString(fields, "apiKey");
    // The resolved key is the credential itself. It is copied into the route
    // before this scratch allocator is released, and wiped here after.
    var resolved_key: ?[]u8 = null;
    defer if (resolved_key) |key| {
        std.crypto.secureZero(u8, key);
        local.free(key);
    };
    const credential: hub.Credential = blk: {
        const spec = api_key orelse break :blk .{ .literal = "" };
        const trimmed = std.mem.trim(u8, spec, " \t\r\n");
        if (trimmed.len == 0) break :blk .{ .literal = "" };
        const key = models_json.resolveKey(local, trimmed, input.env, null) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            // An unset `$NAME` is read when the call resolves its token, so
            // the tool reports the credential failure instead of losing the
            // route. A template with more than one variable has no single
            // name to read later; its failure is the empty credential.
            error.KeyUnset => if (singleEnvironmentName(trimmed)) |name| break :blk .{ .environment = name } else break :blk .{ .literal = "" },
            else => break :blk .{ .literal = "" },
        };
        switch (key) {
            .literal => |bytes_value| {
                resolved_key = bytes_value;
                break :blk .{ .literal = bytes_value };
            },
            .command => |command| {
                // A `!command` apiKey is not run here: the profile's own
                // credential command belongs to the model provider, and the
                // extension route needs only the hub key. An empty literal
                // keeps the route so a call reports the missing token.
                std.crypto.secureZero(u8, command);
                local.free(command);
                break :blk .{ .literal = "" };
            },
        }
    };
    const timeout_ms = input.timeout_ms orelse 15000;
    return try hub.prepareRoute(allocator, .{
        .base_url = base_url,
        .mcp_url = input.mcp_url,
        .timeout_ms = if (timeout_ms == 0) 15000 else timeout_ms,
        .credential = .{},
        .client_host = if (input.client_host.len == 0) null else input.client_host,
        .harness_version = if (input.harness_version.len == 0) null else input.harness_version,
    }, credential);
}

/// The Pi extension's own sources (`provider-hub.ts`, `credentials.ts`,
/// `client.ts`, `catalog.ts`): the `hub` provider a profile gets when it
/// loads the extension and the command line names no `--hub-context`.
///
/// Pi's extension never reads the profile's `models.json` `hub` entry. The
/// instance home is `HUB_HOME` (absolute, or relative to the checkout root
/// two levels above the directory the extension was loaded from, as
/// `credentials.ts` resolves it) else that root; the connection is
/// `HUB_BASE_URL`, `HUB_MCP_URL` and `HUB_IDENTITY`; the token is
/// `HUB_MCP_TOKEN`, else `HUB_MCP_TOKEN_FILE` (resolved against the
/// home), else `<home>/.hub-private/mcp-token` when every URL is the
/// default loopback; the catalog is `<home>/config/providers.json` and the
/// limits are `<home>/config/model_limits.json`. The profile's
/// `modelOverrides` for `hub` still apply on top (pz's own rule).
///
/// No input error carries a token, a URL or any part of one: the failures are
/// named, and the two the extension itself refuses (an empty `HUB_HOME`, a
/// remote endpoint without an explicit token) name their variable.
pub const ExtensionLoadInput = struct {
    /// The directory the loaded `provider-hub.ts` sits in
    /// (`<agent dir>/extensions`), Pi's `dirname(<credentials.ts>)`.
    extension_dir: []const u8,
    models_path: ?[]const u8 = null,
    selected_model: []const u8,
    thinking: []const u8 = "off",
    client_host: []const u8 = "",
    harness_version: []const u8 = "",
    env: models_json.EnvLookup,
    /// pz's cache of the hub's live catalog (`hub_catalog.cachePath`),
    /// merged over the file catalog when it was written for this hub. Null
    /// reads none.
    cache_path: ?[]const u8 = null,
    /// The run calls the selected model (its provider is `hub`). When
    /// neither the file nor the cache lists it, `fetch` is asked once before
    /// deciding; a model still missing is named in `State.missing`.
    required: bool = false,
    /// The bounded live fetch (`hub_catalog.fetch`). Null where the load
    /// may not reach the network (`--offline`, a reload).
    fetch: ?LiveFetch = null,
};

/// The bounded fetch of the hub's live catalog, behind a callback so a test
/// can stand in for the hub.
pub const LiveFetch = struct {
    context: ?*const anyopaque = null,
    run: *const fn (context: ?*const anyopaque, allocator: Allocator, connection: hub.Connection) anyerror!hub.LiveCatalog,
};

/// The production fetch: `hub_catalog.fetch` with pz's secret reader.
/// `context` is a `*const ?[]const u8`, the run's CA bundle.
pub fn liveFetch(ca_file: *const ?[]const u8) LiveFetch {
    return .{ .context = ca_file, .run = runLiveFetch };
}
fn runLiveFetch(context: ?*const anyopaque, allocator: Allocator, connection: hub.Connection) anyerror!hub.LiveCatalog {
    const ca_file: *const ?[]const u8 = @ptrCast(@alignCast(context.?));
    return hub_catalog.fetch(allocator, .{ .connection = connection, .reader = secretReader(), .ca_file = ca_file.* });
}

/// Pi's `parseCatalog` of a document it cannot use is `[]`, and
/// `buildModels` then lists the thirteen fallback ids.
const empty_catalog = "{\"providers\":[]}";

pub fn loadExtensionState(allocator: Allocator, input: ExtensionLoadInput) Error!State {
    try checkPath(input.extension_dir);
    if (input.models_path) |path| try checkPath(path);
    // The documents and the parses below live and die inside this function
    // (see `loadState`); the published state keeps the caller's allocator.
    var local_grow = no_grow.NoGrow.init(allocator);
    var local_arena = std.heap.ArenaAllocator.init(local_grow.allocator());
    defer local_arena.deinit();
    const tmp = local_arena.allocator();

    const extension_dir = std.mem.trimEnd(u8, input.extension_dir, "/\\");
    // Pi runs the file a re-export names, not the loader: Hub's installer
    // writes a two-line `export { default } from "..."` into the profile's
    // `extensions` directory (`scripts/setup_pi.py`), and `credentials.ts`
    // resolves its checkout root beside the target.
    const source = try reexportSource(tmp, extension_dir);
    const root = blk: {
        if (source) |target| if (checkoutRoot(target)) |checkout| break :blk checkout;
        break :blk std.fs.path.dirname(extension_dir) orelse return error.InvalidReference;
    };
    // `credentials.ts` `instanceHome()`: `HUB_HOME` when it is set - an
    // absolute path, or one relative to the checkout root - else the checkout
    // root itself. An empty value is an error, not the root.
    const home: []const u8 = blk: {
        const raw = try envText(tmp, input.env, hubnames.real("HUB_HOME"));
        const text = raw orelse break :blk try tmp.dupe(u8, root);
        if (text.len == 0) return error.HubHomeEmpty;
        break :blk if (std.fs.path.isAbsolute(text)) try tmp.dupe(u8, text) else try std.fs.path.join(tmp, &.{ root, text });
    };
    try checkPath(home);

    // `client.ts` `connectionFromEnv()`: the hub endpoint, its MCP URL and the
    // optional identity. The extension's own timeout override is pz's.
    const base_url = blk: {
        const raw = try envText(tmp, input.env, hubnames.real("HUB_BASE_URL"));
        break :blk if (raw) |text| if (text.len == 0) "http://127.0.0.1:8280/v1" else text else "http://127.0.0.1:8280/v1";
    };
    const mcp_url = blk: {
        const raw = try envText(tmp, input.env, hubnames.real("HUB_MCP_URL"));
        break :blk if (raw) |text| if (text.len == 0) null else text else null;
    };
    const identity = blk: {
        const raw = try envText(tmp, input.env, hubnames.real("HUB_IDENTITY"));
        break :blk if (raw) |text| if (text.len == 0) null else text else null;
    };
    const timeout_ms: u32 = blk: {
        const raw = try envText(tmp, input.env, hubnames.real("HUB_REQUEST_TIMEOUT_MS"));
        const text = raw orelse break :blk 15000;
        const value = std.fmt.parseInt(u32, std.mem.trim(u8, text, " \t\r\n"), 10) catch break :blk 15000;
        break :blk if (value == 0) 15000 else value;
    };

    // `credentials.ts` `loadToken()`: the exported token wins, then the token
    // file, then the automatic file of a loopback instance. Anything else is
    // refused by name, because the extension refuses it too.
    const credential: hub.Credential = blk: {
        const token = try envText(tmp, input.env, hubnames.real("HUB_MCP_TOKEN"));
        if (token) |bytes| if (bytes.len != 0) break :blk .{ .literal = bytes };
        const token_file = try envText(tmp, input.env, hubnames.real("HUB_MCP_TOKEN_FILE"));
        if (token_file) |path| if (path.len != 0) break :blk .{ .file = try homePath(tmp, home, path) };
        break :blk .{ .automatic_local = home };
    };

    // `catalog.ts` `readFileCatalog`/`parseCatalog`: a document the extension
    // cannot read is no catalog at all, and a catalog without an id falls back
    // to its thirteen names. `prepareExtension` walks the same fallbacks.
    const catalog_path = try std.fs.path.join(tmp, &.{ home, "config", "providers.json" });
    const limits_path = try std.fs.path.join(tmp, &.{ home, "config", "model_limits.json" });
    const catalog = try readOptional(tmp, catalog_path);
    const limits = try readOptional(tmp, limits_path);
    const models = if (input.models_path) |path| try readOptional(tmp, path) else null;

    const connection: hub.ConnectionInput = .{
        .base_url = base_url,
        .mcp_url = mcp_url,
        .identity = identity,
        .timeout_ms = timeout_ms,
        .credential = .{},
        .client_host = if (input.client_host.len == 0) null else input.client_host,
        .harness_version = if (input.harness_version.len == 0) null else input.harness_version,
    };
    // B5: pz's cache of the hub's live catalog goes over the file catalog, so
    // the start knows the hub's lanes without waiting on the network. A cache
    // written for another hub is not this hub's catalog.
    var notice: ?[]const u8 = null;
    var live_json: ?[]const u8 = null;
    if (input.cache_path) |path| {
        const base = hub.normalizeBaseUrl(tmp, base_url) catch |err| return preparationError(err);
        const read = hub_catalog.readCache(tmp, path, base) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => blk: {
                notice = try std.fmt.allocPrint(tmp, "Hub: pz's catalog cache ({s}) could not be read ({s}); the next refresh replaces it.", .{ path, @errorName(err) });
                break :blk .none;
            },
        };
        switch (read) {
            .none, .other_hub => {},
            .ok => |cached| live_json = cached.catalog,
        }
    }
    var attempt: hub.Input = .{
        .connection = connection,
        .catalog_json = catalog orelse empty_catalog,
        .limits_json = limits,
        .models_json = models,
        .live_json = live_json,
        .selected_model = input.selected_model,
        .thinking = input.thinking,
        .fallback_ids = &hub.fallback_model_ids,
    };
    var fetched: ?hub.LiveCatalog = null;
    defer if (fetched) |*live| live.deinit(allocator);
    var missing = false;
    var prepared = while (true) {
        if (prepareExtension(allocator, attempt, credential, input.required and !missing)) |ready| break ready else |err| switch (err) {
            error.InvalidLiveCatalog => {
                // The cache's catalog part is damaged: the file catalog alone,
                // and a warning that says so.
                if (attempt.live_json == null) return err;
                attempt.live_json = null;
                notice = try std.fmt.allocPrint(tmp, "Hub: pz's catalog cache is not a catalog; the next refresh replaces it.", .{});
            },
            error.SelectedModelMissing => {
                if (!input.required or missing) return err;
                // The run calls a model neither the file nor the cache lists:
                // the hub is asked once, within its bound, before deciding.
                if (fetched == null) if (input.fetch) |live_fetch| {
                    var route = hub.prepareRoute(allocator, connection, credential) catch |route_err| return extensionError(route_err, credential);
                    defer route.deinit();
                    if (live_fetch.run(live_fetch.context, allocator, route.connection)) |live| {
                        fetched = live;
                        attempt.live_json = live.json;
                        if (input.cache_path) |path| hub_catalog.writeCache(allocator, path, route.connection.base_url, live, iog.unixMilli()) catch |write_err| switch (write_err) {
                            error.OutOfMemory => return error.OutOfMemory,
                            else => notice = try std.fmt.allocPrint(tmp, "Hub: the live catalog could not be saved to {s} ({s}).", .{ path, @errorName(write_err) }),
                        };
                        continue;
                    } else |fetch_err| switch (fetch_err) {
                        error.OutOfMemory => return error.OutOfMemory,
                        else => notice = try std.fmt.allocPrint(tmp, "Hub: the hub's live catalog could not be read: {s}.", .{hub_catalog.failureText(fetch_err)}),
                    }
                };
                // Still missing. The catalog is prepared with the smart route
                // selected so the run can list and pick models; the run keeps
                // its own model and names it in `State.missing`.
                missing = true;
                attempt.selected_model = hubnames.real("hub-auto");
                attempt.thinking = "off";
            },
            else => return err,
        }
    };
    errdefer prepared.deinit();
    const ar = prepared.arena.allocator();
    const missing_owned: ?[]const u8 = if (missing) try ar.dupe(u8, input.selected_model) else null;
    const notice_owned: ?[]const u8 = if (notice) |text| try ar.dupe(u8, text) else null;
    const config = try registryConfig(allocator, models, &prepared);
    return .{
        .prepared = prepared,
        .config = config,
        .missing = missing_owned,
        .notice = notice_owned,
        .fetched = fetched != null,
        .file_only = input.cache_path == null and input.fetch == null,
    };
}

/// The preparation of the extension, with the fallbacks Pi's own readers make:
/// a catalog it cannot use is no catalog (thirteen ids), a limits document it
/// cannot use is no limits, and a `models.json` `hub` entry it cannot use
/// contributes nothing - the entry is not the provider. A selected model the
/// catalog does not carry leaves the smart route selected when the run does
/// not call it (its provider is not `hub`), the way Pi's own `/model` list
/// keeps working when the profile's default is gone. When the run does call it
/// (`required`), the miss is the caller's to decide (`loadExtensionState`):
/// never a silent switch to `hub-auto` with thinking off.
fn prepareExtension(allocator: Allocator, input: hub.Input, credential: hub.Credential, required: bool) Error!hub.Prepared {
    var attempt = input;
    var catalog_fell_back = std.mem.eql(u8, attempt.catalog_json, empty_catalog);
    var limits_cleared = attempt.limits_json == null;
    var models_cleared = attempt.models_json == null;
    var selection_fell_back = false;
    while (true) {
        if (hub.prepareWith(allocator, attempt, credential)) |prepared| return prepared else |err| {
            switch (err) {
                error.InvalidCatalog, error.EmptyCatalog => {
                    if (catalog_fell_back) return extensionError(err, credential);
                    catalog_fell_back = true;
                    attempt.catalog_json = empty_catalog;
                    attempt.live_catalog = false;
                },
                error.InvalidLimits => {
                    if (limits_cleared) return extensionError(err, credential);
                    limits_cleared = true;
                    attempt.limits_json = null;
                },
                error.InvalidModels, error.UnsupportedHeaders => {
                    if (models_cleared) return extensionError(err, credential);
                    models_cleared = true;
                    attempt.models_json = null;
                },
                error.InvalidLiveCatalog => return error.InvalidLiveCatalog,
                error.SelectedModelMissing => {
                    if (required or selection_fell_back) return extensionError(err, credential);
                    selection_fell_back = true;
                    attempt.selected_model = hubnames.real("hub-auto");
                    attempt.thinking = "off";
                },
                error.UnsupportedThinking => {
                    if (selection_fell_back and std.mem.eql(u8, attempt.thinking, "off")) return extensionError(err, credential);
                    attempt.thinking = "off";
                },
                else => return extensionError(err, credential),
            }
        }
    }
}

/// The extension's token forms differ from a `mcp.json` credential: the
/// automatic loopback file is the extension's own rule, so an endpoint that is
/// not the default loopback is refused by naming the variables the user has to
/// set, never the URL that refused it.
fn extensionError(err: anyerror, credential: hub.Credential) Error {
    if (err == error.CredentialOriginMismatch) switch (credential) {
        .automatic_local => return error.HubTokenRequired,
        else => {},
    };
    return preparationError(err);
}

/// One environment value, copied: on Windows the process lookup hands out one
/// per-thread buffer, and the next read would overwrite the bytes of the last.
fn envText(tmp: Allocator, env: models_json.EnvLookup, name: []const u8) Error!?[]const u8 {
    const value = env(name) orelse return null;
    return try tmp.dupe(u8, value);
}

/// A credential path of the extension, resolved against the instance home the
/// way `credentials.ts` resolves `HUB_MCP_TOKEN_FILE`.
fn homePath(tmp: Allocator, home: []const u8, raw: []const u8) Error![]const u8 {
    return if (std.fs.path.isAbsolute(raw)) try tmp.dupe(u8, raw) else try std.fs.path.join(tmp, &.{ home, raw });
}

/// A metadata document the extension may not have: any read or size failure is
/// "no such document", never a failure of the run.
fn readOptional(tmp: Allocator, path: []const u8) Error!?[]const u8 {
    return readDocument(tmp, path, document_limit, true) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => null,
    };
}

/// The file Hub's installer names: `scripts/setup_pi.py` writes the loader
/// as `<agent dir>/extensions/provider-hub.ts` (`plugin_enable.hub_extension`).
const extension_file_name = "provider-hub.ts";

fn extensionFileName() []const u8 {
    return hubnames.real(extension_file_name);
}

/// How many re-exports the walk follows. The installer writes one; a chain of
/// a few is still followed, and nothing walks far enough to matter.
const reexport_hops = 4;

/// A loader is two lines; a chain of them is a handful of bytes.
const reexport_limit = 64 * 1024;

/// The file Pi's loader actually runs, or null when the extension is the file
/// itself.
///
/// Hub's installer writes
/// `export { default } from "<checkout>/integrations/pi/provider-hub.ts";`
/// into the profile's `extensions` directory, and Pi follows the re-export:
/// the module it loads - and the directory `credentials.ts` resolves the
/// checkout root from - is the target. One `export ... from "<specifier>"`
/// statement is read per file (no TypeScript is evaluated), at most
/// `reexport_hops` of them are followed, and the walk stops at the last file
/// that resolved: a missing target, a plain file and a loop all leave the
/// caller with the rule for the extension file itself.
fn reexportSource(tmp: Allocator, extension_dir: []const u8) Error!?[]const u8 {
    var visited: [reexport_hops][]const u8 = undefined;
    var path = try std.fs.path.join(tmp, &.{ extension_dir, extensionFileName() });
    var source: ?[]const u8 = null;
    var hops: usize = 0;
    while (hops < reexport_hops) : (hops += 1) {
        visited[hops] = path;
        const document = (readDocument(tmp, path, reexport_limit, true) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return source,
        }) orelse return source;
        const specifier = (try reexportSpecifier(tmp, document)) orelse return source;
        const base = std.fs.path.dirname(path) orelse extension_dir;
        const target = try std.fs.path.resolve(tmp, if (std.fs.path.isAbsolute(specifier)) &.{specifier} else &.{ base, specifier });
        checkPath(target) catch return source;
        // A loop goes nowhere: compare against every file visited so far.
        for (visited[0..hops]) |earlier| {
            if (std.mem.eql(u8, earlier, target)) return null;
        }
        // The target has to be there to be the file Pi runs.
        _ = (readDocument(tmp, target, reexport_limit, true) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return source,
        }) orelse return source;
        source = target;
        path = target;
    }
    return source;
}

/// `credentials.ts` `checkoutRoot = resolve(dirname(<credentials.ts>), "../..")`:
/// the directory two levels above the one that holds the extension's files.
fn checkoutRoot(file: []const u8) ?[]const u8 {
    var dir = std.fs.path.dirname(file) orelse return null;
    var levels: usize = 0;
    while (levels < 2) : (levels += 1) dir = std.fs.path.dirname(dir) orelse return null;
    return dir;
}

/// The specifier of one `export { ... } from "<specifier>"` or
/// `export * from '<specifier>'` statement, or null when the document is not
/// that form. pz reads this one statement shape; it does not evaluate
/// TypeScript.
fn reexportSpecifier(tmp: Allocator, document: []const u8) Error!?[]const u8 {
    const at = std.mem.indexOf(u8, document, "export") orelse return null;
    var rest = std.mem.trimStart(u8, document[at + "export".len ..], " \t\r\n");
    if (std.mem.startsWith(u8, rest, "*")) {
        rest = rest[1..];
    } else if (std.mem.startsWith(u8, rest, "{")) {
        const close = std.mem.indexOfScalar(u8, rest, '}') orelse return null;
        rest = rest[close + 1 ..];
    } else return null;
    rest = std.mem.trimStart(u8, rest, " \t\r\n");
    if (!std.mem.startsWith(u8, rest, "from")) return null;
    rest = std.mem.trimStart(u8, rest["from".len..], " \t\r\n");
    if (rest.len < 2) return null;
    const quote = rest[0];
    if (quote != '"' and quote != '\'') return null;
    const end = std.mem.indexOfScalar(u8, rest[1..], quote) orelse return null;
    return try unescapeSpecifier(tmp, rest[1 .. 1 + end]);
}

/// A specifier as the string it denotes: a JSON-quoted Windows path carries
/// `\\` and `\/`, and a plain one carries neither.
fn unescapeSpecifier(tmp: Allocator, raw: []const u8) Error!?[]const u8 {
    if (raw.len == 0) return null;
    if (std.mem.indexOfScalar(u8, raw, '\\') == null) return try tmp.dupe(u8, raw);
    var out: std.ArrayListUnmanaged(u8) = .empty;
    var index: usize = 0;
    while (index < raw.len) : (index += 1) {
        if (raw[index] != '\\') {
            try out.append(tmp, raw[index]);
            continue;
        }
        index += 1;
        if (index >= raw.len) return null;
        try out.append(tmp, switch (raw[index]) {
            '\\' => '\\',
            '"' => '"',
            '\'' => '\'',
            '/' => '/',
            else => return null,
        });
    }
    return try out.toOwnedSlice(tmp);
}

fn optionalString(fields: std.json.ObjectMap, key: []const u8) Error!?[]const u8 {
    const value = fields.get(key) orelse return null;
    return switch (value) {
        .string => |text| text,
        else => error.InvalidModels,
    };
}

fn singleEnvironmentName(spec: []const u8) ?[]const u8 {
    if (spec.len < 2 or spec[0] != '$') return null;
    const name = if (spec[1] == '{') blk: {
        if (spec.len < 4 or spec[spec.len - 1] != '}') return null;
        break :blk spec[2 .. spec.len - 1];
    } else spec[1..];
    if (name.len == 0 or (!std.ascii.isAlphabetic(name[0]) and name[0] != '_')) return null;
    for (name[1..]) |c| if (!std.ascii.isAlphanumeric(c) and c != '_') return null;
    return name;
}

fn checkPath(path: []const u8) Error!void {
    if (path.len == 0 or !std.fs.path.isAbsolute(path)) return error.InvalidReference;
    // UNC and Win32 device namespaces can initiate network authentication or
    // open pipes/devices. They are outside this local metadata-file contract.
    if (path.len >= 2 and separator(path[0]) and separator(path[1])) return error.InvalidReference;
    for (path) |c| if (c < 32 or c == 127) return error.InvalidReference;
}
fn separator(c: u8) bool {
    return c == '/' or c == '\\';
}
fn checkShape(comptime T: type, value: std.json.Value) Error!void {
    switch (@typeInfo(T)) {
        .optional => |info| if (value != .null) {
            try checkShape(info.child, value);
        },
        .int => if (value != .integer) return error.InvalidContext,
        .pointer => |info| {
            if (info.size != .slice or info.child != u8) @compileError("Context strings must be byte slices");
            if (value != .string) return error.InvalidContext;
        },
        .@"struct" => |info| {
            if (value != .object) return error.InvalidContext;
            for (value.object.keys(), value.object.values()) |key, child| {
                var known = false;
                inline for (info.field_names, info.field_types) |name, Child| {
                    if (std.mem.eql(u8, key, name)) {
                        known = true;
                        try checkShape(Child, child);
                    }
                }
                if (!known) return error.InvalidContext;
            }
        },
        else => @compileError("Unsupported context schema field"),
    }
}
fn clearFree(allocator: Allocator, bytes: ?[]u8) void {
    if (bytes) |owned| {
        std.crypto.secureZero(u8, owned);
        allocator.free(owned);
    }
}
fn readDocument(allocator: Allocator, path: []const u8, limit: usize, optional: bool) Error!?[]u8 {
    const file = iog.openFileAbsolute(path, .{}) catch |err| switch (@as(anyerror, err)) {
        error.FileNotFound => if (optional) return null else return error.DocumentReadFailed,
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.DocumentReadFailed,
    };
    defer iog.close(file);
    var bytes: std.ArrayListUnmanaged(u8) = .empty;
    errdefer {
        std.crypto.secureZero(u8, bytes.allocatedSlice());
        bytes.deinit(allocator);
    }
    var buffer: [8192]u8 = undefined;
    defer std.crypto.secureZero(u8, &buffer);
    while (true) {
        const capacity = @min(buffer.len, limit + 1 - bytes.items.len);
        const n = iog.fileRead(file, buffer[0..capacity]) catch |err| switch (@as(anyerror, err)) {
            error.EndOfStream => 0,
            error.OutOfMemory => return error.OutOfMemory,
            else => return error.DocumentReadFailed,
        };
        if (n == 0) break;
        try bytes.appendSlice(allocator, buffer[0..n]);
        if (bytes.items.len > limit) return error.DocumentTooLarge;
    }
    return try bytes.toOwnedSlice(allocator);
}
fn preparationError(err: anyerror) Error {
    return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        error.InvalidModels => error.InvalidModels,
        error.InvalidCatalog => error.InvalidCatalog,
        error.InvalidLimits => error.InvalidLimits,
        error.InvalidModel => error.InvalidModel,
        error.InvalidOutputAllowance => error.InvalidOutputAllowance,
        error.InvalidCredentialReference => error.InvalidCredentialReference,
        error.CredentialOriginMismatch => error.CredentialOriginMismatch,
        error.InvalidIdentity => error.InvalidIdentity,
        error.InvalidTimeout => error.InvalidTimeout,
        error.InvalidUrl => error.InvalidUrl,
        error.EmptyCatalog => error.EmptyCatalog,
        error.SelectedModelMissing => error.SelectedModelMissing,
        error.InvalidLiveCatalog => error.InvalidLiveCatalog,
        error.UnsupportedHeaders => error.UnsupportedHeaders,
        error.UnsupportedThinking => error.UnsupportedThinking,
        else => error.InvalidPreparation,
    };
}

/// Return an independently owned native registry. Superseded Hub metadata is
/// removed before native parsing, then replaced by the already prepared route.
pub fn registryConfig(allocator: Allocator, raw_models_json: ?[]const u8, prepared: *const hub.Prepared) Error!models_json.Config {
    // The scratch arena never grows a block in place, so the number of
    // allocations a parse performs is a function of the parsed bytes alone.
    var scratch_grow = no_grow.NoGrow.init(allocator);
    var scratch = std.heap.ArenaAllocator.init(scratch_grow.allocator());
    defer scratch.deinit();
    const tmp = scratch.allocator();
    var source: std.json.ObjectMap = .empty;
    if (raw_models_json) |raw| {
        if (raw.len > document_limit) return error.DocumentTooLarge;
        const parsed = std.json.parseFromSliceLeaky(std.json.Value, tmp, raw, .{}) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return error.InvalidModels,
        };
        if (parsed != .object) return error.InvalidModels;
        source = providerMap(parsed.object);
        const keys = source.keys();
        for (keys, 0..) |key, i| {
            for (keys[0..i]) |earlier| if (std.ascii.eqlIgnoreCase(key, earlier)) return error.InvalidModels;
        }
        // Remove case-insensitively, as the native registry rejects provider
        // names which differ only by case and routes names case-insensitively.
        for (keys) |key| if (hubnames.isHubIgnoreCase(key)) {
            _ = source.swapRemove(key);
            break;
        };
    }
    const sanitized = try std.json.Stringify.valueAlloc(tmp, std.json.Value{ .object = source }, .{});
    // The scratch serializer can contain unrelated providers' credentials.
    defer std.crypto.secureZero(u8, sanitized);
    var config = models_json.parse(allocator, sanitized) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.InvalidModels,
    };
    errdefer config.deinit();
    const ar = config.arena.allocator();
    const providers = try ar.alloc(models_json.Provider, config.providers.len + 1);
    @memcpy(providers[0..config.providers.len], config.providers);
    const definitions = try ar.alloc(models_json.Model, prepared.models.len);
    for (prepared.models, definitions) |model, *definition| {
        definition.* = try ownedCopy(ar, model.definition);
        definition.base_url = try ar.dupe(u8, model.base_url);
    }
    const headers = try ar.alloc(models_json.Header, prepared.connection.headers.len);
    for (prepared.connection.headers, headers) |header, *out| out.* = .{
        .name = try ar.dupe(u8, header.name),
        .value = try ar.dupe(u8, header.value),
    };
    providers[config.providers.len] = .{
        .name = try ar.dupe(u8, hubnames.real("hub")),
        .base_url = try ar.dupe(u8, prepared.connection.base_url),
        .api = .openai_completions,
        .api_name = try ar.dupe(u8, "openai-completions"),
        .api_key = null,
        .headers = headers,
        .auth_header = true,
        .compat = .{},
        .model_overrides = &.{},
        .models = definitions,
    };
    config.providers = providers;
    return config;
}

const provider_fields = std.StaticStringMap(void).initComptime(.{
    .{ "name", {} },
    .{ "baseUrl", {} }, .{ "api", {} }, .{ "apiKey", {} }, .{ "headers", {} },
    .{ "authHeader", {} }, .{ "compat", {} }, .{ "oauth", {} },
    .{ "models", {} }, .{ "modelOverrides", {} },
});
fn providerMap(root: std.json.ObjectMap) std.json.ObjectMap {
    if (root.count() != 1) return root;
    const inner = root.get("providers") orelse return root;
    if (inner != .object) return root;
    for (inner.object.keys(), inner.object.values()) |key, value| {
        if (provider_fields.has(key) or value != .object) return root;
    }
    return inner.object;
}

/// Models contain only scalars, tagged unions, structs, optionals and slices.
/// Copy recursively so nested compat and thinking strings cannot alias Prepared.
fn ownedCopy(ar: Allocator, value: anytype) Allocator.Error!@TypeOf(value) {
    const T = @TypeOf(value);
    switch (@typeInfo(T)) {
        .pointer => |pointer| {
            if (pointer.size != .slice) @compileError("ownedCopy requires slices");
            const out = try ar.alloc(pointer.child, value.len);
            for (value, out) |child, *dest| dest.* = try ownedCopy(ar, child);
            return out;
        },
        .optional => return if (value) |child| try ownedCopy(ar, child) else null,
        .@"struct" => |info| {
            var out: T = undefined;
            inline for (info.field_names) |name| @field(out, name) = try ownedCopy(ar, @field(value, name));
            return out;
        },
        .@"union" => switch (value) {
            inline else => |child, tag| return @unionInit(T, @tagName(tag), try ownedCopy(ar, child)),
        },
        else => return value,
    }
}

pub fn secretReader() hub.SecretReader {
    return .{ .context = null, .read = readSecret };
}
fn readSecret(_: ?*anyopaque, credential: hub.Credential, destination: []u8) anyerror!usize {
    return readSecretInner(credential, destination) catch return error.CredentialReadFailed;
}
fn readSecretInner(credential: hub.Credential, destination: []u8) !usize {
    switch (credential) {
        .environment => |name| return readEnvironment(name, destination),
        .literal => |bytes| {
            const count = @min(bytes.len, destination.len);
            @memcpy(destination[0..count], bytes[0..count]);
            return count;
        },
        .file => |path| {
            try checkPath(path);
            return readSecretFile(path, destination);
        },
        .automatic_local => |instance| {
            // credentials.ts loadToken: automatic_local references the instance
            // directory, not a token filename. No fallback to process HUB_HOME.
            try checkPath(instance);
            var path_storage: [std.Io.Dir.max_path_bytes]u8 = undefined;
            var fixed = std.heap.FixedBufferAllocator.init(&path_storage);
            const path = try std.fs.path.join(fixed.allocator(), &.{ instance, hubnames.real(".hub-private"), "mcp-token" });
            return readSecretFile(path, destination);
        },
    }
}
fn readSecretFile(path: []const u8, destination: []u8) !usize {
    const file = try iog.openFileAbsolute(path, .{});
    defer iog.close(file);
    var count: usize = 0;
    while (count < destination.len) {
        const n = iog.fileRead(file, destination[count..]) catch |err| switch (err) {
            error.EndOfStream => 0,
            else => return err,
        };
        if (n == 0) break;
        count += n;
    }
    return count;
}
fn readEnvironment(name: []const u8, destination: []u8) !usize {
    if (@import("builtin").os.tag == .windows) {
        var key: [4096:0]u16 = undefined;
        if (name.len >= key.len) return error.CredentialReadFailed;
        const key_n = try std.unicode.utf8ToUtf16Le(&key, name);
        key[key_n] = 0;
        const value = std.process.Environ.getWindows(.{ .block = .global }, key[0..key_n :0]) orelse return error.CredentialReadFailed;
        if (value.len > destination.len) return error.CredentialReadFailed;
        for (value, destination[0..value.len]) |unit, *out| {
            if (unit < 33 or unit > 126) return error.CredentialReadFailed;
            out.* = @intCast(unit);
        }
        return value.len;
    } else {
        var count: usize = 0;
        while (std.c.environ[count] != null) : (count += 1) {}
        const environment: std.process.Environ = .{ .block = .{ .slice = @ptrCast(std.c.environ[0..count :null]) } };
        const value = std.process.Environ.getPosix(environment, name) orelse return error.CredentialReadFailed;
        if (value.len > destination.len) return error.CredentialReadFailed;
        for (value) |byte| if (byte < 33 or byte > 126) return error.CredentialReadFailed;
        @memcpy(destination[0..value.len], value);
        return value.len;
    }
}

const catalog_fixture =
    \\{"providers":[{"name":"lane","models":["deepseek/deepseek-v4"],"models_detailed":[{"id":"deepseek/deepseek-v4","context_length":9000,"max_output_tokens":1500,"vision":true,"tools":true}]}]}
;
const models_fixture =
    \\{"providers":{"other":{"baseUrl":"https://other.test/v1","api":"openai-completions","apiKey":"$OTHER_KEY","models":[{"id":"keep","contextWindow":6000,"maxTokens":500}]},"hub":{"baseUrl":"https://superseded.example/v1","api":"openai-completions","apiKey":"FAKE-SUPERSEDED-SECRET","models":[{"id":"stale"}],"modelOverrides":{"deepseek/deepseek-v4":{"name":"Selected pretty name","maxTokens":700,"samplingParams":{"temperature":0.25},"compat":{"maxTokensField":"max_completion_tokens","chatTemplateKwargs":{"flag":true}},"thinkingLevelMap":{"high":"enabled"}}}}}}
;

const Fixture = struct {
    tmp: std.testing.TmpDir,
    root: []u8,
    context: []u8,
    models: []u8,
    fn init() !Fixture {
        var tmp = std.testing.tmpDir(.{});
        errdefer tmp.cleanup();
        const a = std.testing.allocator;
        const root = try iog.realpathAlloc(a, tmp.dir, ".");
        errdefer a.free(root);
        const context = try std.fs.path.join(a, &.{root, "context.json"});
        errdefer a.free(context);
        const models = try std.fs.path.join(a, &.{root, "models.json"});
        errdefer a.free(models);
        try iog.makePath(tmp.dir, "config");
        try iog.writeFile(tmp.dir, "config/providers.json", catalog_fixture);
        try iog.writeFile(tmp.dir, "models.json", models_fixture);
        const raw = try std.json.Stringify.valueAlloc(a, .{ .connection = .{ .instance_dir = root, .credential = .{ .automatic_local = root }, .identity = "fixture" } }, .{});
        defer a.free(raw);
        try iog.writeFile(tmp.dir, "context.json", raw);
        return .{ .tmp = tmp, .root = root, .context = context, .models = models };
    }
    fn deinit(self: *Fixture) void {
        std.testing.allocator.free(self.root);
        std.testing.allocator.free(self.context);
        std.testing.allocator.free(self.models);
        self.tmp.cleanup();
    }
    fn input(self: Fixture) LoadInput {
        return .{ .context_path = self.context, .models_path = self.models, .selected_model = "deepseek/deepseek-v4", .client_host = "actual-host", .harness_version = "pz/test" };
    }
};

test "hub startup loads explicit context without reading absent credential and owns metadata" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    var prepared = try load(std.testing.allocator, fixture.input());
    defer prepared.deinit();
    const got = try std.fmt.allocPrint(std.testing.allocator, "{s}|{s}|{s}|{s}|{s}|{d}|{s}|{d}", .{ prepared.connection.base_url, prepared.request.model, prepared.connection.headers[0].value, prepared.connection.headers[1].value, prepared.connection.headers[2].value, prepared.selected.definition.max_tokens, prepared.selected.definition.name, prepared.models.len });
    defer std.testing.allocator.free(got);
    try (@import("ohsnap"){}).snap(@src(),
        \\[]u8
        \\  "http://127.0.0.1:8280/v1|deepseek/deepseek-v4|fixture|actual-host|pz/test|700|Selected pretty name|2"
    ).expectEqual(got);
}

test "hub startup rejects unknown identity fields wrong types duplicate fields and relative references" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    for ([_][]const u8{
        "{\"connection\":{\"client_host\":\"spoofed\",\"credential\":{\"environment\":\"TOKEN\"}}}",
        "{\"connection\":{\"harness_version\":\"spoofed\",\"credential\":{\"environment\":\"TOKEN\"}}}",
        "{\"connection\":{\"timeout_ms\":\"15000\",\"credential\":{\"environment\":\"TOKEN\"}}}",
        "{\"connection\":{\"timeout_ms\":15000.0,\"credential\":{\"environment\":\"TOKEN\"}}}",
        "{\"connection\":{\"base_url\":[104,116,116,112],\"credential\":{\"environment\":\"TOKEN\"}}}",
        "{\"connection\":{\"credential\":{\"literal\":\"FAKE-SECRET\"}}}",
        "{\"connection\":{},\"connection\":{}}",
    }) |raw| {
        try iog.writeFile(fixture.tmp.dir, "context.json", raw);
        try std.testing.expectError(error.InvalidContext, load(std.testing.allocator, fixture.input()));
    }
    try iog.writeFile(fixture.tmp.dir, "context.json", "{\"connection\":{\"credential\":{\"environment\":\"TOKEN\"}},\"catalog_file\":\"relative.json\"}");
    try std.testing.expectError(error.InvalidReference, load(std.testing.allocator, fixture.input()));
    var input = fixture.input();
    input.context_path = "relative.json";
    try std.testing.expectError(error.InvalidReference, load(std.testing.allocator, input));
}

test "hub startup missing default limits and profile models optional explicit limits required" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    try fixture.tmp.dir.deleteFile(iog.get(), "models.json");
    var prepared = try load(std.testing.allocator, fixture.input());
    defer prepared.deinit();
    const raw = try std.json.Stringify.valueAlloc(std.testing.allocator, .{ .connection = .{ .instance_dir = fixture.root, .credential = .{ .automatic_local = fixture.root } }, .limits_file = fixture.models }, .{});
    defer std.testing.allocator.free(raw);
    try iog.writeFile(fixture.tmp.dir, "context.json", raw);
    try std.testing.expectError(error.DocumentReadFailed, load(std.testing.allocator, fixture.input()));
}

test "hub startup context and document reads are bounded and failure leaves prepared usable" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    var prepared = try load(std.testing.allocator, fixture.input());
    defer prepared.deinit();
    const huge_document = try std.testing.allocator.alloc(u8, document_limit + 1);
    defer std.testing.allocator.free(huge_document);
    @memset(huge_document, ' ');
    try iog.writeFile(fixture.tmp.dir, "config/providers.json", huge_document);
    try std.testing.expectError(error.DocumentTooLarge, load(std.testing.allocator, fixture.input()));
    try iog.writeFile(fixture.tmp.dir, "config/providers.json", catalog_fixture);
    const huge = try std.testing.allocator.alloc(u8, 65537);
    defer std.testing.allocator.free(huge);
    @memset(huge, ' ');
    try iog.writeFile(fixture.tmp.dir, "context.json", huge);
    try std.testing.expectError(error.DocumentTooLarge, load(std.testing.allocator, fixture.input()));
    try std.testing.expectEqualStrings("deepseek/deepseek-v4", prepared.request.model);
}

test "hub startup injected identity and remote automatic origin fail before publication" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    var input = fixture.input();
    input.client_host = "forbidden\nheader";
    try std.testing.expectError(error.InvalidIdentity, load(std.testing.allocator, input));
    input = fixture.input();
    input.harness_version = "";
    try std.testing.expectError(error.InvalidIdentity, load(std.testing.allocator, input));
    const raw = try std.json.Stringify.valueAlloc(std.testing.allocator, .{ .connection = .{ .base_url = "https://remote.example/v1", .instance_dir = fixture.root, .credential = .{ .automatic_local = fixture.root } } }, .{});
    defer std.testing.allocator.free(raw);
    try iog.writeFile(fixture.tmp.dir, "context.json", raw);
    try std.testing.expectError(error.CredentialOriginMismatch, load(std.testing.allocator, fixture.input()));
}

test "hub startup registry replaces superseded hub preserves others and owns prepared fields" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    var prepared = try load(std.testing.allocator, fixture.input());
    var owned = try registryConfig(std.testing.allocator, models_fixture, &prepared);
    prepared.deinit();
    defer owned.deinit();
    const p = owned.get("hub").?;
    const m = owned.findModel("hub", "deepseek/deepseek-v4").?;
    const got = try std.fmt.allocPrint(std.testing.allocator, "providers={d}|other={s}|key={any}|headers={d}|models={d}|stale={any}|{s}|{s}|{d}|{s}|{d}|{s}|{any}", .{ owned.providers.len, owned.get("other").?.api_key.?, p.api_key, p.headers.len, p.models.len, owned.findModel("hub", "stale") != null, m.name, m.base_url.?, m.max_tokens, m.compat.get("maxTokensField").?.string, m.sampling_params.len, m.thinking_level_map.?.wire("high").?, m.modelSupports("image") });
    defer std.testing.allocator.free(got);
    try (@import("ohsnap"){}).snap(@src(),
        \\[]u8
        \\  "providers=2|other=$OTHER_KEY|key=null|headers=3|models=2|stale=false|Selected pretty name|http://127.0.0.1:8280/v1|700|max_completion_tokens|1|enabled|true"
    ).expectEqual(got);
}

fn compositionAllocationCase(a: Allocator) !void {
    var prepared = try hub.prepare(a, .{ .connection = .{ .credential = .{ .environment = "FAKE_MISSING_TOKEN" } }, .catalog_json = catalog_fixture, .models_json = models_fixture, .selected_model = "deepseek/deepseek-v4" });
    defer prepared.deinit();
    var owned = try registryConfig(a, models_fixture, &prepared);
    defer owned.deinit();
}
test "hub startup registry allocation failures release every owner" {
    try std.testing.checkAllAllocationFailures(std.testing.allocator, compositionAllocationCase, .{});
}

test "hub startup live reader reads only fake referenced files and bounds credentials" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    const fake_token = "FAKE-ONLY-1234567890123456\r\n";
    try iog.makePath(fixture.tmp.dir, ".hub-private");
    try iog.writeFile(fixture.tmp.dir, ".hub-private/mcp-token", fake_token);
    try iog.writeFile(fixture.tmp.dir, "fake-token", fake_token);
    const path = try std.fs.path.join(std.testing.allocator, &.{fixture.root, "fake-token"});
    defer std.testing.allocator.free(path);
    const reader = secretReader();
    var buffer: [4099]u8 = undefined;
    defer std.crypto.secureZero(u8, &buffer);
    const file_n = try reader.read(reader.context, .{ .file = path }, &buffer);
    try std.testing.expectEqualStrings(fake_token, buffer[0..file_n]);
    const auto_n = try reader.read(reader.context, .{ .automatic_local = fixture.root }, &buffer);
    try std.testing.expectEqualStrings(fake_token, buffer[0..auto_n]);
    var prepared = try load(std.testing.allocator, fixture.input());
    defer prepared.deinit();
    var token = try hub.resolveToken(std.testing.allocator, prepared.connection, prepared.connection.base_url, reader);
    defer token.deinit();
    try std.testing.expectEqualStrings("FAKE-ONLY-1234567890123456", token.bytes);
    const huge = try std.testing.allocator.alloc(u8, 4100);
    defer std.testing.allocator.free(huge);
    @memset(huge, 'X');
    try iog.writeFile(fixture.tmp.dir, ".hub-private/mcp-token", huge);
    try std.testing.expectError(error.InvalidToken, hub.resolveToken(std.testing.allocator, prepared.connection, prepared.connection.base_url, reader));
    try fixture.tmp.dir.deleteFile(iog.get(), ".hub-private/mcp-token");
    try std.testing.expectError(error.CredentialReadFailed, hub.resolveToken(std.testing.allocator, prepared.connection, prepared.connection.base_url, reader));
}

test "hub startup registry replacement discards raw headers auth and malformed superseded models" {
    var prepared = try hub.prepare(std.testing.allocator, .{ .connection = .{ .credential = .{ .environment = "FAKE_MISSING_TOKEN" } }, .catalog_json = catalog_fixture, .selected_model = "deepseek/deepseek-v4" });
    defer prepared.deinit();
    var owned = try registryConfig(std.testing.allocator, "{\"providers\":{\"hub\":{\"apiKey\":\"FAKE-SUPERSEDED-SECRET\",\"headers\":{\"Authorization\":\"FAKE-SUPERSEDED-HEADER\"},\"models\":false}}}", &prepared);
    defer owned.deinit();
    const p = owned.get("hub").?;
    const got = try std.fmt.allocPrint(std.testing.allocator, "key={any}|headers={d}|models={d}|overrides={d}", .{p.api_key, p.headers.len, p.models.len, p.model_overrides.len});
    defer std.testing.allocator.free(got);
    try (@import("ohsnap"){}).snap(@src(),
        \\[]u8
        \\  "key=null|headers=0|models=2|overrides=0"
    ).expectEqual(got);
}

test "hub startup native load allocation failures clean owners without publishing" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    var succeeded = false;
    for (0..512) |index| {
        var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{ .fail_index = index });
        var prepared = load(failing.allocator(), fixture.input()) catch |err| switch (err) {
            error.OutOfMemory => continue,
            else => return err,
        };
        prepared.deinit();
        succeeded = true;
        break;
    }
    try std.testing.expect(succeeded);
}

test "hub startup state atomically owns prepared and registry from the selected models snapshot" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    var state = try loadState(std.testing.allocator, fixture.input());
    defer state.deinit();
    try fixture.tmp.dir.deleteFile(iog.get(), "models.json");
    const model = state.config.findModel("hub", state.prepared.request.model).?;
    const got = try std.fmt.allocPrint(std.testing.allocator, "{s}|{s}|{d}/{d}|{s}|{s}", .{state.prepared.selected.definition.name, model.name, state.prepared.selected.definition.max_tokens, model.max_tokens, state.config.get("other").?.api_key.?, model.base_url.?});
    defer std.testing.allocator.free(got);
    try (@import("ohsnap"){}).snap(@src(),
        \\[]u8
        \\  "Selected pretty name|Selected pretty name|700/700|$OTHER_KEY|http://127.0.0.1:8280/v1"
    ).expectEqual(got);
}

test "hub startup local path policy refuses UNC network and device namespaces without opening them" {
    for ([_][]const u8{
        "\\\\server\\share\\context.json",
        "//server/share/context.json",
        "\\\\?\\C:\\context.json",
        "\\\\.\\pipe\\credential",
    }) |path| try std.testing.expectError(error.InvalidReference, checkPath(path));
}

test "hub startup copied config survives state destruction with independent nested provider and model fields" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    var state = try loadState(std.testing.allocator, fixture.input());
    var copy = block: {
        defer state.deinit();
        break :block try state.copyConfig(std.testing.allocator);
    };
    defer copy.deinit();
    const provider = copy.get("hub").?;
    const model = copy.findModel("hub", "deepseek/deepseek-v4").?;
    const nested = models_json.compatObject(model.compat.get("chatTemplateKwargs").?).?;
    const got = try std.fmt.allocPrint(std.testing.allocator, "{d}|{s}|{s}|{s}|{d}|{s}|{any}|{s}", .{ copy.providers.len, copy.get("other").?.api_key.?, provider.headers[1].value, model.name, model.max_tokens, model.thinking_level_map.?.wire("high").?, models_json.compatEntry(nested, "flag").?.bool, model.base_url.? });
    defer std.testing.allocator.free(got);
    try (@import("ohsnap"){}).snap(@src(),
        \\[]u8
        \\  "2|$OTHER_KEY|actual-host|Selected pretty name|700|enabled|true|http://127.0.0.1:8280/v1"
    ).expectEqual(got);
}

fn copyConfigAllocationCase(allocator: Allocator) !void {
    var state = block: {
        var prepared = try hub.prepare(allocator, .{ .connection = .{ .credential = .{ .environment = "FAKE_MISSING_TOKEN" } }, .catalog_json = catalog_fixture, .models_json = models_fixture, .selected_model = "deepseek/deepseek-v4" });
        errdefer prepared.deinit();
        const config = try registryConfig(allocator, models_fixture, &prepared);
        break :block State{ .prepared = prepared, .config = config };
    };
    defer state.deinit();
    var copy = try state.copyConfig(allocator);
    defer copy.deinit();
}

test "hub startup copied config allocation failures preserve and release independent owners" {
    try std.testing.checkAllAllocationFailures(std.testing.allocator, copyConfigAllocationCase, .{});
}

/// The environment the extension tests read: the pairs a test sets, and
/// nothing else, so a variable of the developer's shell never decides one.
var extension_env_pairs: []const [2][]const u8 = &.{};

fn extensionEnv(name: []const u8) ?[]const u8 {
    for (extension_env_pairs) |pair| {
        if (std.mem.eql(u8, pair[0], name)) return pair[1];
    }
    return null;
}

test "HUBCAT-3 the extension token order and instance home follow credentials.ts" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try iog.makePath(tmp.dir, "agent/extensions");
    const root = try iog.realpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(root);
    const home = try std.fs.path.join(alloc, &.{ root, "hub" });
    defer alloc.free(home);
    const extensions = try std.fs.path.join(alloc, &.{ root, "agent", "extensions" });
    defer alloc.free(extensions);
    const input: ExtensionLoadInput = .{
        .extension_dir = extensions,
        .selected_model = "hub-auto",
        .client_host = "fixture-host",
        .harness_version = "pz/hubcat",
        .env = &extensionEnv,
    };

    // `HUB_MCP_TOKEN` first: the exported token is the credential, and it
    // wins over the token file.
    const token_pairs = [_][2][]const u8{
        .{ "HUB_HOME", home },
        .{ "HUB_MCP_TOKEN", "hubcat-token-0123456789" },
        .{ "HUB_MCP_TOKEN_FILE", "ignored-token-file" },
        .{ "HUB_IDENTITY", "hubcat-laptop" },
    };
    extension_env_pairs = &token_pairs;
    var exported = try loadExtensionState(alloc, input);
    defer exported.deinit();
    try std.testing.expectEqualStrings("http://127.0.0.1:8280/v1", exported.prepared.connection.base_url);
    try std.testing.expectEqualStrings("hubcat-token-0123456789", exported.prepared.connection.credential.literal);
    try std.testing.expectEqual(@as(usize, 3), exported.prepared.connection.headers.len);
    try std.testing.expectEqualStrings("hubcat-laptop", exported.prepared.connection.headers[0].value);

    // Then `HUB_MCP_TOKEN_FILE`, resolved against the instance home.
    const file_pairs = [_][2][]const u8{
        .{ "HUB_HOME", home },
        .{ "HUB_MCP_TOKEN_FILE", "private/mcp-token" },
    };
    extension_env_pairs = &file_pairs;
    var from_file = try loadExtensionState(alloc, input);
    defer from_file.deinit();
    // The credential path is owned by the prepared arena.
    const token_file = from_file.prepared.connection.credential.file;
    try std.testing.expect(std.mem.startsWith(u8, token_file, home));
    try std.testing.expect(std.mem.endsWith(u8, token_file, "private/mcp-token"));

    // With neither, the automatic file of a loopback instance.
    const loopback_pairs = [_][2][]const u8{.{ "HUB_HOME", home }};
    extension_env_pairs = &loopback_pairs;
    var automatic = try loadExtensionState(alloc, input);
    defer automatic.deinit();
    try std.testing.expectEqualStrings(home, automatic.prepared.connection.credential.automatic_local);
    try std.testing.expectEqualStrings("http://127.0.0.1:8280/mcp", automatic.prepared.connection.mcp_url);

    // Any other endpoint needs an explicit token, and the refusal names the
    // variables - never the URL.
    const remote_pairs = [_][2][]const u8{
        .{ "HUB_HOME", home },
        .{ "HUB_BASE_URL", "https://hub.example/v1" },
    };
    extension_env_pairs = &remote_pairs;
    try std.testing.expectError(error.HubTokenRequired, loadExtensionState(alloc, input));

    // An empty `HUB_HOME` is an error, not the checkout root.
    const empty_pairs = [_][2][]const u8{.{ "HUB_HOME", "" }};
    extension_env_pairs = &empty_pairs;
    try std.testing.expectError(error.HubHomeEmpty, loadExtensionState(alloc, input));

    // Unset: the checkout root, two levels above the extension's directory.
    const checkout_root = try std.fs.path.join(alloc, &.{ root, "agent" });
    defer alloc.free(checkout_root);
    extension_env_pairs = &.{};
    var checkout = try loadExtensionState(alloc, input);
    defer checkout.deinit();
    try std.testing.expectEqualStrings(checkout_root, checkout.prepared.connection.credential.automatic_local);

    // A relative `HUB_HOME` resolves against that root.
    const relative_home = try std.fs.path.join(alloc, &.{ root, "agent", "hub" });
    defer alloc.free(relative_home);
    const relative_pairs = [_][2][]const u8{.{ "HUB_HOME", "hub" }};
    extension_env_pairs = &relative_pairs;
    var relative = try loadExtensionState(alloc, input);
    defer relative.deinit();
    try std.testing.expectEqualStrings(relative_home, relative.prepared.connection.credential.automatic_local);
}

test "HUBCAT-5 the profile's modelOverrides for hub apply on top of the extension's catalog" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try iog.makePath(tmp.dir, "agent/extensions");
    try iog.makePath(tmp.dir, "hub/config");
    try iog.writeFile(tmp.dir, "hub/config/providers.json",
        \\{"providers":[{"name":"minimax","models":["MiniMax-M3.1-Flash"],"models_detailed":[{"id":"MiniMax-M3.1-Flash","context_length":200000,"max_output_tokens":16000,"tools":true}]}]}
    );
    try iog.writeFile(tmp.dir, "hub/config/model_limits.json",
        \\{"schema_version":1,"fallback":{"context_window":4096,"max_output_tokens":1024,"default_output_tokens":512},"models":[],"overrides":[{"provider":"minimax","model":"MiniMax-M3.1-Flash","context_window":200000,"max_output_tokens":16000,"default_output_tokens":777}]}
    );
    // The profile's entry: two static models pz must not list, and the one
    // override pz keeps (the extension's provider carries no models).
    try iog.writeFile(tmp.dir, "agent/models.json",
        \\{"providers":{"hub":{"baseUrl":"https://static.invalid/v1","api":"openai-completions","apiKey":"FAKE-STATIC","models":[{"id":"static-one"},{"id":"static-two"}],"modelOverrides":{"MiniMax-M3.1-Flash":{"name":"Big Mini","maxTokens":9000}}}}}
    );
    const root = try iog.realpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(root);
    const extensions = try std.fs.path.join(alloc, &.{ root, "agent", "extensions" });
    defer alloc.free(extensions);
    const models_path = try std.fs.path.join(alloc, &.{ root, "agent", "models.json" });
    defer alloc.free(models_path);

    const pairs = [_][2][]const u8{
        .{ "HUB_HOME", try std.fs.path.join(alloc, &.{ root, "hub" }) },
        .{ "HUB_MCP_TOKEN", "hubcat-token-0123456789" },
    };
    defer alloc.free(pairs[0][1]);
    extension_env_pairs = &pairs;
    var state = try loadExtensionState(alloc, .{
        .extension_dir = extensions,
        .models_path = models_path,
        .selected_model = "MiniMax-M3.1-Flash",
        .client_host = "fixture-host",
        .harness_version = "pz/hubcat",
        .env = &extensionEnv,
    });
    defer state.deinit();
    // The catalog, and nothing of the static entry.
    try std.testing.expectEqual(@as(usize, 2), state.prepared.models.len);
    try std.testing.expect(state.config.findModel("hub", "static-one") == null);
    try std.testing.expect(state.config.findModel("hub", "static-two") == null);
    // The override applies on top of the catalog's own values.
    const model = state.config.findModel("hub", "MiniMax-M3.1-Flash").?;
    try std.testing.expectEqualStrings("Big Mini", model.name);
    try std.testing.expectEqual(@as(u32, 9000), model.max_tokens);
    try std.testing.expectEqualStrings("MiniMax-M3.1-Flash", state.prepared.request.model);
    // The limits' default output still bounds a request that names none.
    try std.testing.expectEqual(@as(u32, 777), state.prepared.request.max_tokens);
}

// B5: the live catalog at startup. The file catalog predates the hub's
// `hub01/qwen4-35b-a3b` lane, as the owner's did on 2026-12-05.
const b5_file_catalog =
    \\{"providers":[{"name":"minimax","models":["MiniMax-M3.1-Flash"],"models_detailed":[{"id":"MiniMax-M3.1-Flash","context_length":200000,"tools":true}]},{"name":"hub01","fallback":false,"default_model":"hub01/qwen3.8-27b-nvfp4","available_models":["hub01/qwen3.8-27b-nvfp4"]}]}
;
const b5_live_catalog =
    \\{"providers":[{"name":"hub01","has_key":true,"fallback":false,"default_model":"qwen3.8-27b-nvfp4","models":["qwen4-35b-a3b"],"models_detailed":[{"id":"qwen4-35b-a3b","context_length":524288,"reasoning":true,"tools":true,"reasoning_levels":["none","low","medium","high","xhigh","max"]}]}]}
;

/// A hub stand-in for `LiveFetch`: it answers `body`, or fails with `fail`,
/// and counts the calls.
const B5Hub = struct {
    body: []const u8 = b5_live_catalog,
    fail: ?anyerror = null,
    calls: *usize,

    fn fetchOf(self: *const B5Hub) LiveFetch {
        return .{ .context = self, .run = run };
    }

    fn run(context: ?*const anyopaque, allocator: Allocator, connection: hub.Connection) anyerror!hub.LiveCatalog {
        const self: *const B5Hub = @ptrCast(@alignCast(context.?));
        self.calls.* += 1;
        // The fetch is handed the hub's own connection: the refresh route of
        // the configured base.
        if (!std.mem.endsWith(u8, connection.refresh_url, "/api/router/providers")) return error.TestUnexpectedResult;
        if (self.fail) |err| return err;
        return hub.reduceLive(allocator, self.body);
    }
};

const B5Fixture = struct {
    tmp: std.testing.TmpDir,
    root: []u8,
    extensions: []u8,
    cache: []u8,
    pairs: [2][2][]const u8,

    fn init(alloc: Allocator) !B5Fixture {
        var tmp = std.testing.tmpDir(.{});
        errdefer tmp.cleanup();
        try iog.makePath(tmp.dir, "agent/extensions");
        try iog.makePath(tmp.dir, "hub/config");
        try iog.writeFile(tmp.dir, "hub/config/providers.json", b5_file_catalog);
        const root = try iog.realpathAlloc(alloc, tmp.dir, ".");
        errdefer alloc.free(root);
        const extensions = try std.fs.path.join(alloc, &.{ root, "agent", "extensions" });
        errdefer alloc.free(extensions);
        const cache = try hub_catalog.cachePath(alloc, root);
        errdefer alloc.free(cache);
        const home = try std.fs.path.join(alloc, &.{ root, "hub" });
        return .{ .tmp = tmp, .root = root, .extensions = extensions, .cache = cache, .pairs = .{
            .{ "HUB_HOME", home },
            .{ "HUB_MCP_TOKEN", "b5-start-token-0123456789" },
        } };
    }

    fn deinit(self: *B5Fixture, alloc: Allocator) void {
        alloc.free(self.pairs[0][1]);
        alloc.free(self.cache);
        alloc.free(self.extensions);
        alloc.free(self.root);
        self.tmp.cleanup();
    }

    fn input(self: *B5Fixture, selected: []const u8, required: bool, fetch: ?LiveFetch) ExtensionLoadInput {
        extension_env_pairs = &self.pairs;
        return .{
            .extension_dir = self.extensions,
            .selected_model = selected,
            .thinking = "high",
            .client_host = "fixture-host",
            .harness_version = "pz/b5",
            .env = &extensionEnv,
            .cache_path = self.cache,
            .required = required,
            .fetch = fetch,
        };
    }

    fn writeCache(self: *B5Fixture, alloc: Allocator, base_url: []const u8, body: []const u8) !void {
        var live = try hub.reduceLive(alloc, body);
        defer live.deinit(alloc);
        try hub_catalog.writeCache(alloc, self.cache, base_url, live, 1_796_500_000_000);
    }
};

test "B5-START a start with a cached live catalog lists the hub's lanes without the network" {
    const alloc = std.testing.allocator;
    var fixture = try B5Fixture.init(alloc);
    defer fixture.deinit(alloc);
    try fixture.writeCache(alloc, "http://127.0.0.1:8280/v1", b5_live_catalog);
    var calls: usize = 0;
    const srv: B5Hub = .{ .calls = &calls };
    var state = try loadExtensionState(alloc, fixture.input("hub01/qwen4-35b-a3b", true, srv.fetchOf()));
    defer state.deinit();
    try std.testing.expectEqual(@as(usize, 0), calls);
    try std.testing.expect(state.missing == null);
    try std.testing.expect(state.notice == null);
    try std.testing.expectEqualStrings("hub01/qwen4-35b-a3b", state.prepared.request.model);
    try std.testing.expectEqualStrings("high", state.prepared.request.thinking);
    try std.testing.expectEqual(@as(u32, 524288), state.prepared.selected.definition.context_window);
    // The 27B lane is listed once, never as `hub01/hub01/...`.
    try std.testing.expect(state.config.findModel("hub", "hub01/qwen3.8-27b-nvfp4") != null);
    try std.testing.expect(state.config.findModel("hub", "hub01/hub01/qwen3.8-27b-nvfp4") == null);
    // A cache written for another srv is not this srv's catalog.
    try fixture.writeCache(alloc, "http://hub.elsewhere:8280/v1", b5_live_catalog);
    var other = try loadExtensionState(alloc, fixture.input("MiniMax-M3.1-Flash", true, srv.fetchOf()));
    defer other.deinit();
    try std.testing.expect(other.config.findModel("hub", "hub01/qwen4-35b-a3b") == null);
    try std.testing.expectEqual(@as(usize, 0), calls);
}

test "B5-MISS a selected model the file and the cache lack is fetched once, found, and cached" {
    const alloc = std.testing.allocator;
    var fixture = try B5Fixture.init(alloc);
    defer fixture.deinit(alloc);
    var calls: usize = 0;
    const srv: B5Hub = .{ .calls = &calls };
    var state = try loadExtensionState(alloc, fixture.input("hub01/qwen4-35b-a3b", true, srv.fetchOf()));
    defer state.deinit();
    try std.testing.expectEqual(@as(usize, 1), calls);
    try std.testing.expect(state.missing == null);
    try std.testing.expectEqualStrings("hub01/qwen4-35b-a3b", state.prepared.request.model);
    try std.testing.expectEqualStrings("high", state.prepared.request.thinking);
    // The fetched catalog is cached for the next start.
    var read = try hub_catalog.readCache(alloc, fixture.cache, state.prepared.connection.base_url);
    switch (read) {
        .ok => |*cached| cached.deinit(alloc),
        else => return error.TestUnexpectedResult,
    }
    var again = try loadExtensionState(alloc, fixture.input("hub01/qwen4-35b-a3b", true, srv.fetchOf()));
    defer again.deinit();
    try std.testing.expectEqual(@as(usize, 1), calls);
}

test "B5-MISS-2 a model still missing after the fetch is named, never swapped for hub-auto" {
    const alloc = std.testing.allocator;
    var fixture = try B5Fixture.init(alloc);
    defer fixture.deinit(alloc);
    var calls: usize = 0;
    // The hub answers, but does not list the model.
    const srv: B5Hub = .{ .calls = &calls };
    var state = try loadExtensionState(alloc, fixture.input("hub01/qwen9-gone", true, srv.fetchOf()));
    defer state.deinit();
    try std.testing.expectEqual(@as(usize, 1), calls);
    try std.testing.expectEqualStrings("hub01/qwen9-gone", state.missing orelse return error.TestUnexpectedResult);
    // The catalog is still there to pick another model from.
    try std.testing.expect(state.config.findModel("hub", "hub01/qwen4-35b-a3b") != null);
    // The srv cannot be reached: the miss names the model, and the notice the
    // reason the live catalog was not read.
    const down: B5Hub = .{ .calls = &calls, .fail = error.Timeout };
    var offline = try loadExtensionState(alloc, fixture.input("hub01/qwen9-gone", true, down.fetchOf()));
    defer offline.deinit();
    try std.testing.expectEqual(@as(usize, 2), calls);
    try std.testing.expectEqualStrings("hub01/qwen9-gone", offline.missing orelse return error.TestUnexpectedResult);
    try std.testing.expect(std.mem.indexOf(u8, offline.notice orelse "", "did not answer within 4 s") != null);
}

/// A live catalog that nests `depth` arrays in hub01's `models`.
fn b5bDeepLive(alloc: Allocator, depth: usize) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(alloc);
    try out.appendSlice(alloc, "{\"providers\":[{\"name\":\"hub01\",\"has_key\":true,\"fallback\":false,\"models\":[\"qwen4-35b-a3b\",");
    try out.appendNTimes(alloc, '[', depth);
    try out.appendNTimes(alloc, ']', depth);
    try out.appendSlice(alloc, "]}]}");
    return out.toOwnedSlice(alloc);
}

test "B5B-HOSTILE-START a hostile live answer or cache at startup is a named notice, never a crash" {
    const alloc = std.testing.allocator;
    for ([_]usize{ 300, 100_000 }) |depth| {
        const body = try b5bDeepLive(alloc, depth);
        defer alloc.free(body);
        // The startup fetch for a model the file lacks: the hub's answer is
        // refused, the run names its model, the notice names the reason.
        var fixture = try B5Fixture.init(alloc);
        defer fixture.deinit(alloc);
        var calls: usize = 0;
        const srv: B5Hub = .{ .calls = &calls, .body = body };
        var state = try loadExtensionState(alloc, fixture.input("hub01/qwen4-35b-a3b", true, srv.fetchOf()));
        defer state.deinit();
        try std.testing.expectEqual(@as(usize, 1), calls);
        try std.testing.expectEqualStrings("hub01/qwen4-35b-a3b", state.missing orelse return error.TestUnexpectedResult);
        try std.testing.expect(std.mem.indexOf(u8, state.notice orelse "", "not a model catalog") != null);
        // A cache whose catalog part nests as deep (written by hand: pz never
        // writes one) is set aside the same way; the file catalog serves.
        var file = try std.ArrayList(u8).initCapacity(alloc, body.len + 128);
        defer file.deinit(alloc);
        try file.appendSlice(alloc, "{\"schema\":1,\"base_url\":\"http://127.0.0.1:8280/v1\",\"fetched_at_ms\":1,\"models\":1}\n");
        try file.appendSlice(alloc, body);
        try iog.makePath(fixture.tmp.dir, ".pz");
        try iog.writeFile(fixture.tmp.dir, ".pz/hub-catalog.json", file.items);
        var cached = try loadExtensionState(alloc, fixture.input("hub01/qwen3.8-27b-nvfp4", true, null));
        defer cached.deinit();
        try std.testing.expect(cached.missing == null);
        try std.testing.expect(std.mem.indexOf(u8, cached.notice orelse "", "not a catalog") != null);
    }
}

test "B5-MISS-3 a run whose provider is not hub keeps the smart route and asks no hub" {
    const alloc = std.testing.allocator;
    var fixture = try B5Fixture.init(alloc);
    defer fixture.deinit(alloc);
    var calls: usize = 0;
    const srv: B5Hub = .{ .calls = &calls };
    // The profile's default names another provider's model: the Hub
    // selection is not the run's model.
    var state = try loadExtensionState(alloc, fixture.input("claude-sonnet-4-5", false, srv.fetchOf()));
    defer state.deinit();
    try std.testing.expectEqual(@as(usize, 0), calls);
    try std.testing.expect(state.missing == null);
    try std.testing.expectEqualStrings("hub-auto", state.prepared.request.model);
}

test "B5-CACHE-DAMAGED a damaged cache is named and the file catalog still serves" {
    const alloc = std.testing.allocator;
    var fixture = try B5Fixture.init(alloc);
    defer fixture.deinit(alloc);
    try iog.makePath(fixture.tmp.dir, ".pz");
    try iog.writeFile(fixture.tmp.dir, ".pz/hub-catalog.json", "{\"schema\":1,\"base_url\":\"http://127.0.0.1:8280/v1\",\"fetched_at_ms\":1,\"models\":3}\n{\"providers\":7}");
    var calls: usize = 0;
    const srv: B5Hub = .{ .calls = &calls };
    var state = try loadExtensionState(alloc, fixture.input("MiniMax-M3.1-Flash", true, srv.fetchOf()));
    defer state.deinit();
    try std.testing.expectEqualStrings("MiniMax-M3.1-Flash", state.prepared.request.model);
    try std.testing.expect(std.mem.indexOf(u8, state.notice orelse "", "cache is not a catalog") != null);
    try std.testing.expectEqual(@as(usize, 0), calls);
}
