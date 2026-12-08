//! Pure Hub route preparation. No environment, filesystem or transport access.
const std = @import("std");
const hubnames = @import("../names.zig");
const models_json = @import("models_json.zig");
const pi_wire = @import("pi_wire.zig");
const no_grow = @import("../no_grow.zig");
const locale_order = @import("../locale_order.zig");
const Allocator = std.mem.Allocator;

pub const CredentialRefs = struct {
    file: ?[]const u8 = null,
    environment: ?[]const u8 = null,
    automatic_local: ?[]const u8 = null,
};
pub const Credential = union(enum) {
    file: []const u8,
    environment: []const u8,
    automatic_local: []const u8,
    /// The key itself, already resolved from a provider's `apiKey` spec. Used
    /// by the Pi extension route (`provider-hub.ts`), whose provider entry
    /// carries the key rather than a token-file reference.
    literal: []const u8,
};
pub const ConnectionInput = struct {
    base_url: []const u8 = "http://127.0.0.1:8280/v1",
    mcp_url: ?[]const u8 = null,
    instance_dir: ?[]const u8 = null,
    identity: ?[]const u8 = null,
    client_host: ?[]const u8 = null,
    harness_version: ?[]const u8 = null,
    timeout_ms: u32 = 15000,
    credential: CredentialRefs,
};
pub const Header = struct { name: []const u8, value: []const u8 };
pub const Connection = struct {
    base_url: []const u8,
    mcp_url: []const u8,
    origin: []const u8,
    mcp_origin: []const u8,
    refresh_url: []const u8,
    timeout_ms: u32,
    refresh_timeout_ms: u32,
    credential: Credential,
    headers: []const Header,
    /// Consumers must configure the existing provider/MCP clients accordingly.
    reject_redirects: bool = true,
};
pub const Model = struct {
    definition: models_json.Model,
    tools: ?bool,
    context_known: bool,
    output_known: bool,
    output_budget_only: bool,
    default_output_tokens: u32,
    /// Frozen normalized endpoint, already checked against the credential origin.
    base_url: []const u8,
};
pub const Request = struct {
    model: []const u8,
    thinking: []const u8,
    wire_thinking: ?[]const u8,
    max_tokens: u32,
    vision: bool,
    tools: ?bool,
    max_tokens_field: []const u8 = "max_tokens",
};
pub const ModelEndpoint = struct { model: []const u8, base_url: []const u8 };
pub const Input = struct {
    connection: ConnectionInput,
    catalog_json: []const u8,
    limits_json: ?[]const u8 = null,
    models_json: ?[]const u8 = null,
    live_catalog: bool = false,
    /// The hub's live catalog (`GET <base>/api/router/providers`, or pz's
    /// cache of it), read with live semantics: a provider without a key lists
    /// nothing. An id it lists replaces the file catalog's entry with the same
    /// id and a new id is added, the merge Pi's `/hub-refresh` makes
    /// (`provider-hub.ts`). The smart route's lanes still come from the
    /// file's `routing`, which the live document does not carry.
    live_json: ?[]const u8 = null,
    selected_model: []const u8,
    thinking: []const u8 = "off",
    caller_output_tokens: ?u32 = null,
    model_endpoints: []const ModelEndpoint = &.{},
    /// The ids listed when the catalog carries none: the extension's own
    /// thirteen (`buildModels`). Empty for a caller that requires a catalog.
    fallback_ids: []const []const u8 = &.{},
};
pub const Prepared = struct {
    arena: no_grow.Arena,
    connection: Connection,
    models: []const Model,
    selected: Model,
    request: Request,

    pub fn deinit(self: *Prepared) void {
        // A literal is the token itself, not the name of a file or a variable
        // that could be re-read.
        switch (self.connection.credential) {
            .literal => |bytes| std.crypto.secureZero(u8, @constCast(bytes)),
            else => {},
        }
        self.arena.deinit();
        self.* = undefined;
    }
};

/// A prepared connection without a model catalogue: the Pi extension route
/// (`provider-hub.ts`) reaches the hub with the provider's own `baseUrl`
/// and `apiKey`, and needs no catalog or selected model.
pub const Route = struct {
    arena: no_grow.Arena,
    connection: Connection,

    pub fn deinit(self: *Route) void {
        // The literal is the key itself, never the name of a file or a
        // variable that could be re-read.
        switch (self.connection.credential) {
            .literal => |bytes| std.crypto.secureZero(u8, @constCast(bytes)),
            else => {},
        }
        self.arena.deinit();
        self.* = undefined;
    }
};

/// Prepare a connection from an already-resolved credential. The route copies
/// the credential into its arena, so the caller may release the bytes when this
/// returns. The `credential` field of `input` is not consulted; the argument
/// names the one credential the route keeps.
pub fn prepareRoute(allocator: Allocator, input: ConnectionInput, credential: Credential) !Route {
    var arena = try no_grow.Arena.init(allocator);
    errdefer arena.deinit();
    const ar = arena.allocator();
    const owned = try copyCredential(ar, credential);
    const connection = try prepareConnectionWith(ar, input, owned);
    return .{ .arena = arena, .connection = connection };
}

/// The reader receives a bounded destination, never an allocator. It must not
/// retain the buffer or return bytes beyond its capacity. Errors are redacted.
pub const SecretReader = struct {
    context: ?*anyopaque,
    read: *const fn (?*anyopaque, Credential, []u8) anyerror!usize,
};
pub const Secret = struct {
    allocator: Allocator,
    storage: []u8,
    bytes: []const u8,
    pub fn deinit(self: *Secret) void {
        std.crypto.secureZero(u8, self.storage);
        self.allocator.free(self.storage);
        self.* = undefined;
    }
};

pub fn prepare(allocator: Allocator, input: Input) !Prepared {
    return prepareWith(allocator, input, null);
}

/// `prepare` over an already-resolved credential, for the Pi extension route
/// (`provider-hub.ts`): its token is the value of `HUB_MCP_TOKEN`, or the
/// file `HUB_MCP_TOKEN_FILE` names, which is a `Credential` rather than an
/// `Input` reference.
pub fn prepareWith(allocator: Allocator, input: Input, credential: ?Credential) !Prepared {
    // The arenas never grow a block in place: whether an in-place growth
    // succeeds depends on the heap layout, so the number of allocations a
    // preparation performs could differ between two identical runs, and an
    // allocation-failure sweep would then report NondeterministicMemoryUsage.
    var arena = try no_grow.Arena.init(allocator);
    errdefer arena.deinit();
    const ar = arena.allocator();
    // Raw documents can contain provider keys. They never enter the published
    // arena; only characterized nonsecret fields are copied out of this scratch.
    var scratch_grow = no_grow.NoGrow.init(allocator);
    var scratch = std.heap.ArenaAllocator.init(scratch_grow.allocator());
    defer scratch.deinit();
    const tmp = scratch.allocator();
    const connection = if (credential) |given|
        try prepareConnectionWith(ar, input.connection, try copyCredential(ar, given))
    else
        try prepareConnection(ar, input.connection);
    const catalog = try parseDocument(tmp, input.catalog_json, error.InvalidCatalog);
    // B5b: a provider the hub's live catalog lists (fresh or cached) is the
    // hub's: its live list replaces the file's list for that provider, whole.
    // The file supplies only the providers the live catalog does not list.
    const live: ?Value = if (input.live_json) |bytes| try parseLiveDocument(tmp, bytes) else null;
    const file_source: Source = .{ .catalog = catalog, .live = input.live_catalog, .from_hub = false, .failure = error.InvalidCatalog, .skip = if (live) |doc| try providerNames(tmp, doc) else &.{} };
    var source_buf: [2]Source = .{ file_source, undefined };
    var source_count: usize = 1;
    if (live) |doc| {
        source_buf[1] = .{ .catalog = doc, .live = true, .from_hub = true, .failure = error.InvalidLiveCatalog };
        source_count = 2;
    }
    var entry_list: std.ArrayListUnmanaged(Entry) = .empty;
    try entry_list.appendSlice(ar, try parseSources(ar, tmp, source_buf[0..source_count]));
    if (entry_list.items.len == 0) {
        // `buildModels` of the extension: a catalog that carries no id lists
        // the thirteen it falls back to, with no provider.
        for (input.fallback_ids) |id| {
            if (std.mem.eql(u8, id, hubnames.real("hub-auto"))) continue;
            try entry_list.append(ar, .{ .id = try ar.dupe(u8, id) });
        }
        if (entry_list.items.len == 0) return error.EmptyCatalog;
    }
    std.mem.sort(Entry, entry_list.items, {}, entryLessThan);
    const entries = entry_list.items;
    const limit_index = if (input.limits_json) |bytes| try parseLimits(tmp, bytes) else null;
    const limits: ?*const Limits = if (limit_index) |*index| index else null;
    const native = if (input.models_json) |bytes| try parseNative(ar, tmp, bytes) else null;

    var models: std.ArrayListUnmanaged(Model) = .empty;
    const auto_budget = try autoBudget(ar, catalog, entries, limits, input.live_catalog);
    var automatic = try prepareModel(ar, .{ .id = hubnames.real("hub-auto") }, null, connection.base_url);
    automatic.definition.name = try std.fmt.allocPrint(ar, "{s} (smart route)", .{hubnames.real("hub-auto")});
    automatic.definition.context_window = auto_budget.context;
    automatic.definition.max_tokens = @min(auto_budget.output, @max(1, auto_budget.context -| 1));
    automatic.default_output_tokens = auto_budget.default_output;
    automatic.context_known = auto_budget.context_known;
    automatic.output_known = auto_budget.output_known;
    automatic.output_budget_only = auto_budget.output_budget_only;
    try models.append(ar, automatic);
    for (entries) |entry| {
        if (!std.mem.eql(u8, entry.id, hubnames.real("hub-auto"))) try models.append(ar, try prepareModel(ar, entry, limits, connection.base_url));
    }
    for (models.items) |*model| {
        // The extension replaces the original models, then modelOverrides is
        // the highest layer. Original definitions cannot resurrect a missing id.
        if (native) |provider| {
            model.definition.headers = try models_json.mergeHeaders(ar, provider.headers, model.definition.headers);
            for (provider.model_overrides) |override| {
                if (std.mem.eql(u8, override.id, model.definition.id)) {
                    model.definition = try models_json.applyOverride(ar, model.definition, override);
                    if (override.context_window != null) model.context_known = true;
                    if (override.max_tokens != null) {
                        model.output_known = true;
                        model.output_budget_only = false;
                    }
                }
            }
        }
        for (input.model_endpoints) |endpoint| {
            if (std.mem.eql(u8, endpoint.model, model.definition.id)) {
                const url = try normalizeUrl(ar, endpoint.base_url, .plain);
                try checkOrigin(connection, url);
                model.base_url = url.full;
            }
        }
        if (model.definition.context_window == 0 or model.definition.max_tokens == 0) return error.InvalidModel;
        model.definition.max_tokens = @min(model.definition.max_tokens, @max(1, model.definition.context_window -| 1));
        model.default_output_tokens = @min(model.default_output_tokens, model.definition.max_tokens);
    }
    // Check even an unmatched override: a future selection/refresh must never
    // promote a previously unchecked endpoint into a credential-bearing route.
    for (input.model_endpoints) |endpoint| try checkOrigin(connection, try normalizeUrl(ar, endpoint.base_url, .plain));
    const owned_models = try models.toOwnedSlice(ar);
    var selected: ?Model = null;
    for (owned_models) |model| {
        if (std.mem.eql(u8, model.definition.id, input.selected_model)) selected = model;
    }
    const chosen = selected orelse return error.SelectedModelMissing;
    if (!thinking_names.has(input.thinking)) return error.UnsupportedThinking;
    // Pi's session clamps the level to the ones the model offers
    // (`clampThinkingLevel`): a profile's `xhigh` runs at the nearest level the
    // model has, and with thinking off on a model without reasoning.
    const effective_thinking = pi_wire.clampLevelName(chosen.definition.reasoning, chosen.definition.thinking_level_map, input.thinking);
    var wire_thinking: ?[]const u8 = null;
    if (!std.mem.eql(u8, effective_thinking, "off")) {
        wire_thinking = effective_thinking;
        if (chosen.definition.thinking_level_map) |map| wire_thinking = map.wire(effective_thinking) orelse effective_thinking;
    }
    if (input.caller_output_tokens == 0) return error.InvalidOutputAllowance;
    const request: Request = .{
        .model = chosen.definition.id,
        .thinking = try ar.dupe(u8, effective_thinking),
        .wire_thinking = if (wire_thinking) |value| try ar.dupe(u8, value) else null,
        .max_tokens = @min(input.caller_output_tokens orelse chosen.default_output_tokens, chosen.definition.max_tokens),
        .vision = chosen.definition.modelSupports("image"),
        .tools = chosen.tools,
        .max_tokens_field = try maxTokensField(chosen.definition.compat),
    };
    return .{ .arena = arena, .connection = connection, .models = owned_models, .selected = chosen, .request = request };
}
/// A live catalog as pz keeps it: only what `prepare` reads of each provider
/// that has a key, and how many models it lists (Pi's `live.length`).
pub const LiveCatalog = struct {
    json: []u8,
    models: usize,

    pub fn deinit(self: *LiveCatalog, allocator: Allocator) void {
        allocator.free(self.json);
        self.* = undefined;
    }
};
/// The reduced live catalog, field by field (B5b): only typed, known fields
/// survive, so nothing of the hub's document but strings, numbers and
/// booleans reaches pz's cache. `max_output_tokens`, `max_tokens` and
/// `default_output_tokens` are read for the day the hub publishes them; its
/// `/api/router/providers` sends none of them today.
const LiveDetailOut = struct {
    id: []const u8,
    context_length: ?u32 = null,
    max_output_tokens: ?u32 = null,
    max_tokens: ?u32 = null,
    default_output_tokens: ?u32 = null,
    reasoning: ?bool = null,
    vision: ?bool = null,
    tools: ?bool = null,
    reasoning_levels: ?[]const []const u8 = null,
};
const LiveProviderOut = struct {
    name: []const u8,
    has_key: ?bool = null,
    fallback: ?bool = null,
    default_model: ?[]const u8 = null,
    available_models: ?[]const []const u8 = null,
    models: ?[]const []const u8 = null,
    models_exclude: ?[]const []const u8 = null,
    disabled_models: ?[]const []const u8 = null,
    models_detailed: ?[]const LiveDetailOut = null,
};
/// The strings of an array field, anything else in it dropped; null when the
/// field is not an array.
fn liveStrings(tmp: Allocator, value: Value, key: []const u8) !?[]const []const u8 {
    const v = field(value, key) orelse return null;
    if (v != .array) return null;
    var out: std.ArrayListUnmanaged([]const u8) = .empty;
    for (v.array.items) |item| if (string(item)) |text| try out.append(tmp, text);
    return try out.toOwnedSlice(tmp);
}
fn liveString(value: Value, key: []const u8) ?[]const u8 {
    return string(field(value, key) orelse return null);
}
/// The deepest the hub's live catalog may nest arrays and objects. Its own
/// document nests six deep (`providers[].models_detailed[].reasoning_levels`);
/// a deeper one is refused before it is parsed, so a hostile answer can
/// neither exhaust memory in the parse nor reach a recursive writer.
const live_max_depth: usize = 32;
/// Whether `bytes` nests arrays and objects at most `limit` deep, outside
/// strings.
fn nestingWithin(bytes: []const u8, limit: usize) bool {
    var depth: usize = 0;
    var in_string = false;
    var escaped = false;
    for (bytes) |c| {
        if (in_string) {
            if (escaped) {
                escaped = false;
            } else if (c == '\\') {
                escaped = true;
            } else if (c == '"') {
                in_string = false;
            }
            continue;
        }
        switch (c) {
            '"' => in_string = true,
            '[', '{' => {
                depth += 1;
                if (depth > limit) return false;
            },
            ']', '}' => depth -|= 1,
            else => {},
        }
    }
    return true;
}
/// A live catalog (the hub's answer, or pz's cache of it) as a JSON value:
/// bounded in size by `parseDocument` and in depth here.
fn parseLiveDocument(tmp: Allocator, bytes: []const u8) !Value {
    if (!nestingWithin(bytes, live_max_depth)) return error.InvalidLiveCatalog;
    return parseDocument(tmp, bytes, error.InvalidLiveCatalog);
}

/// Check a live catalog the way `prepare` reads it (`live_json`) and reduce it
/// to the fields that reading uses. A document that is not a catalog is
/// `error.InvalidLiveCatalog`; one that lists no model is
/// `error.EmptyLiveCatalog` (Pi: "Hub returned no available models"). The
/// hub's document also carries endpoints, key paths and live counters; none
/// of that is kept.
pub fn reduceLive(allocator: Allocator, bytes: []const u8) !LiveCatalog {
    var scratch_grow = no_grow.NoGrow.init(allocator);
    var scratch = std.heap.ArenaAllocator.init(scratch_grow.allocator());
    defer scratch.deinit();
    const tmp = scratch.allocator();
    const doc = try parseLiveDocument(tmp, bytes);
    const entries = parseEntries(tmp, tmp, doc, true, true) catch |err| switch (err) {
        error.InvalidCatalog => return error.InvalidLiveCatalog,
        else => return err,
    };
    if (entries.len == 0) return error.EmptyLiveCatalog;
    // parseEntries checked that `providers` is an array of objects with names.
    const items = doc.object.get("providers").?.array.items;
    var providers: std.ArrayListUnmanaged(LiveProviderOut) = .empty;
    for (items) |provider| {
        const name = liveString(provider, "name") orelse return error.InvalidLiveCatalog;
        // A provider the hub lists without a key is kept by name: it still
        // replaces the file's list for that provider (with nothing).
        if (boolField(provider, "has_key") == false) {
            try providers.append(tmp, .{ .name = name, .has_key = false });
            continue;
        }
        var details: std.ArrayListUnmanaged(LiveDetailOut) = .empty;
        if (field(provider, "models_detailed")) |detailed| if (detailed == .array) for (detailed.array.items) |detail| {
            const id = liveString(detail, "id") orelse continue;
            try details.append(tmp, .{
                .id = id,
                .context_length = number(detail, "context_length"),
                .max_output_tokens = number(detail, "max_output_tokens"),
                .max_tokens = number(detail, "max_tokens"),
                .default_output_tokens = number(detail, "default_output_tokens"),
                .reasoning = boolField(detail, "reasoning"),
                .vision = boolField(detail, "vision"),
                .tools = boolField(detail, "tools"),
                .reasoning_levels = try liveStrings(tmp, detail, "reasoning_levels"),
            });
        };
        try providers.append(tmp, .{
            .name = name,
            .has_key = boolField(provider, "has_key"),
            .fallback = boolField(provider, "fallback"),
            .default_model = liveString(provider, "default_model"),
            .available_models = try liveStrings(tmp, provider, "available_models"),
            .models = try liveStrings(tmp, provider, "models"),
            .models_exclude = try liveStrings(tmp, provider, "models_exclude"),
            .disabled_models = try liveStrings(tmp, provider, "disabled_models"),
            .models_detailed = if (field(provider, "models_detailed") != null) try details.toOwnedSlice(tmp) else null,
        });
    }
    const json = try std.json.Stringify.valueAlloc(allocator, .{ .providers = providers.items }, .{ .emit_null_optional_fields = false });
    return .{ .json = json, .models = entries.len };
}

pub fn validateToken(bytes: []const u8) ![]const u8 {
    if (bytes.len > 4098) return error.InvalidToken;
    const token = trimToken(bytes);
    if (token.len < 16 or token.len > 4096) return error.InvalidToken;
    for (token) |byte| if (byte < 33 or byte > 126) return error.InvalidToken;
    return token;
}

/// A literal credential is the provider's own `apiKey`, not a token file: it
/// may be shorter than the 16-byte floor the file/environment forms use. It
/// still has to be printable, non-empty and bounded.
pub fn validateLiteralToken(bytes: []const u8) ![]const u8 {
    if (bytes.len > 4098) return error.InvalidToken;
    const token = trimToken(bytes);
    if (token.len == 0 or token.len > 4096) return error.InvalidToken;
    for (token) |byte| if (byte < 33 or byte > 126) return error.InvalidToken;
    return token;
}

fn trimToken(bytes: []const u8) []const u8 {
    return if (std.mem.endsWith(u8, bytes, "\r\n"))
        bytes[0 .. bytes.len - 2]
    else if (std.mem.endsWith(u8, bytes, "\n"))
        bytes[0 .. bytes.len - 1]
    else
        bytes;
}
/// Normalize an MCP URL using the same rules as prepared connections. The
/// caller owns the returned slice; intermediate URL storage is not retained.
pub fn normalizeMcpUrl(allocator: Allocator, raw: []const u8) ![]u8 {
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const url = try normalizeUrl(arena.allocator(), raw, .plain);
    return allocator.dupe(u8, url.full);
}

/// A base URL the way a prepared connection writes it (`Connection.base_url`).
/// The caller owns the returned slice.
pub fn normalizeBaseUrl(allocator: Allocator, raw: []const u8) ![]u8 {
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const url = try normalizeUrl(arena.allocator(), raw, .provider);
    return allocator.dupe(u8, url.full);
}

pub fn checkTarget(connection: Connection, target_url: []const u8) !void {
    // A stack-backed arena avoids allocating through the caller's live state.
    // normalizeUrl accepts at most 4096 input bytes. This also accommodates its
    // path-component vector and all normalized copies for a worst-case path.
    var buffer: [65536]u8 = undefined;
    var fixed = std.heap.FixedBufferAllocator.init(&buffer);
    const target = try normalizeUrl(fixed.allocator(), target_url, .plain);
    try checkOrigin(connection, target);
}
pub fn resolveToken(allocator: Allocator, connection: Connection, target_url: []const u8, reader: SecretReader) !Secret {
    try checkTarget(connection, target_url);
    const storage = try allocator.alloc(u8, 4099);
    errdefer {
        std.crypto.secureZero(u8, storage);
        allocator.free(storage);
    }
    @memset(storage, 0);
    const count = reader.read(reader.context, connection.credential, storage) catch return error.CredentialReadFailed;
    if (count > 4098) return error.InvalidToken;
    const token = switch (connection.credential) {
        .literal => try validateLiteralToken(storage[0..count]),
        else => try validateToken(storage[0..count]),
    };
    return .{ .allocator = allocator, .storage = storage, .bytes = token };
}

const thinking_names = std.StaticStringMap(void).initComptime(.{
    .{ "off", {} }, .{ "minimal", {} }, .{ "low", {} }, .{ "medium", {} }, .{ "high", {} }, .{ "xhigh", {} }, .{ "max", {} },
});
const token_fields = std.StaticStringMap(void).initComptime(.{ .{ "max_tokens", {} }, .{ "max_completion_tokens", {} }, .{ "max_output_tokens", {} } });
fn maxTokensField(compat: models_json.Compat) ![]const u8 {
    const value = compat.get("maxTokensField") orelse return "max_tokens";
    if (value != .string or !token_fields.has(value.string)) return error.InvalidModel;
    return value.string;
}
const UrlMode = enum { plain, provider };
const Url = struct { full: []const u8, origin: []const u8, path: []const u8, query: []const u8, local: bool };
const schemes = std.StaticStringMap(u16).initComptime(.{ .{ "http", 80 }, .{ "https", 443 } });

fn normalizeUrl(ar: Allocator, raw: []const u8, mode: UrlMode) !Url {
    if (raw.len == 0 or raw.len > 4096) return error.InvalidUrl;
    for (raw) |c| if (c < 33 or c > 126 or c == '\\' or c == '#') return error.InvalidUrl;
    const separator = std.mem.indexOf(u8, raw, "://") orelse return error.InvalidUrl;
    const scheme = try std.ascii.allocLowerString(ar, raw[0..separator]);
    const default_port = schemes.get(scheme) orelse return error.InvalidUrl;
    const rest = raw[separator + 3 ..];
    const authority_end = std.mem.indexOfAny(u8, rest, "/?") orelse rest.len;
    const authority = rest[0..authority_end];
    if (authority.len == 0 or std.mem.indexOfScalar(u8, authority, '@') != null) return error.InvalidUrl;
    var host: []const u8 = undefined;
    var port_text: ?[]const u8 = null;
    if (authority[0] == '[') {
        const end = std.mem.indexOfScalar(u8, authority, ']') orelse return error.InvalidUrl;
        host = try canonicalIpv6(ar, authority[1..end]);
        if (end + 1 < authority.len) {
            if (authority[end + 1] != ':') return error.InvalidUrl;
            port_text = authority[end + 2 ..];
        }
    } else {
        const colon = std.mem.indexOfScalar(u8, authority, ':');
        host = authority[0 .. colon orelse authority.len];
        if (colon) |at| port_text = authority[at + 1 ..];
        if (host.len == 0) return error.InvalidUrl;
        for (host) |c| if (!std.ascii.isAlphanumeric(c) and c != '-' and c != '.' and c != '_') return error.InvalidUrl;
        if (host[0] == '.' or std.mem.indexOf(u8, host, "..") != null) return error.InvalidUrl;
    }
    var port: ?u16 = null;
    if (port_text) |text| {
        if (text.len == 0) return error.InvalidUrl;
        for (text) |c| if (!std.ascii.isDigit(c)) return error.InvalidUrl;
        port = std.fmt.parseInt(u16, text, 10) catch return error.InvalidUrl;
    }
    const lower_host = try std.ascii.allocLowerString(ar, host);
    const origin = if (port != null and port.? != default_port)
        try std.fmt.allocPrint(ar, "{s}://{s}:{d}", .{ scheme, lower_host, port.? })
    else
        try std.fmt.allocPrint(ar, "{s}://{s}", .{ scheme, lower_host });
    const suffix = rest[authority_end..];
    const query_at = std.mem.indexOfScalar(u8, suffix, '?') orelse suffix.len;
    const query = suffix[query_at..];
    const raw_path = suffix[0..query_at];
    // Percent escapes are preserved, but malformed escapes are not URLs.
    var index: usize = 0;
    while (index < suffix.len) : (index += 1) {
        if (suffix[index] == '%') {
            if (index + 2 >= suffix.len or !std.ascii.isHex(suffix[index + 1]) or !std.ascii.isHex(suffix[index + 2])) return error.InvalidUrl;
            index += 2;
        }
    }
    const normalized_path = try normalizeUrlPath(ar, if (raw_path.len == 0) "/" else raw_path);
    const path = switch (mode) {
        .plain => normalized_path,
        .provider => blk: {
            const trimmed = std.mem.trimEnd(u8, normalized_path, "/");
            break :blk if (std.mem.endsWith(u8, trimmed, "/v1")) trimmed else try std.fmt.allocPrint(ar, "{s}/v1", .{trimmed});
        },
    };
    return .{
        .full = try std.fmt.allocPrint(ar, "{s}{s}{s}", .{ origin, path, query }),
        .origin = origin,
        .path = path,
        .query = try ar.dupe(u8, query),
        .local = std.mem.eql(u8, scheme, "http") and port == 8280 and loopback_hosts.has(lower_host),
    };
}
const loopback_hosts = std.StaticStringMap(void).initComptime(.{ .{ "localhost", {} }, .{ "127.0.0.1", {} }, .{ "[::1]", {} } });
const Ip6Parts = struct { values: [8]u16 = @splat(0), len: usize = 0 };
fn ip6Parts(side: []const u8) !Ip6Parts {
    var result: Ip6Parts = .{};
    if (side.len == 0) return result;
    var it = std.mem.splitScalar(u8, side, ':');
    while (it.next()) |part| {
        if (part.len == 0 or result.len == 8) return error.InvalidUrl;
        if (std.mem.indexOfScalar(u8, part, '.') != null) {
            if (result.len > 6 or it.next() != null) return error.InvalidUrl;
            var octets: [4]u8 = undefined;
            var decimal = std.mem.splitScalar(u8, part, '.');
            for (&octets) |*octet| {
                const digits = decimal.next() orelse return error.InvalidUrl;
                if (digits.len == 0 or digits.len > 3 or (digits.len > 1 and digits[0] == '0')) return error.InvalidUrl;
                for (digits) |c| if (!std.ascii.isDigit(c)) return error.InvalidUrl;
                octet.* = std.fmt.parseInt(u8, digits, 10) catch return error.InvalidUrl;
            }
            if (decimal.next() != null) return error.InvalidUrl;
            result.values[result.len] = (@as(u16, octets[0]) << 8) | octets[1];
            result.values[result.len + 1] = (@as(u16, octets[2]) << 8) | octets[3];
            result.len += 2;
        } else {
            if (part.len > 4) return error.InvalidUrl;
            for (part) |c| if (!std.ascii.isHex(c)) return error.InvalidUrl;
            result.values[result.len] = std.fmt.parseInt(u16, part, 16) catch return error.InvalidUrl;
            result.len += 1;
        }
    }
    return result;
}
fn canonicalIpv6(ar: Allocator, host: []const u8) ![]const u8 {
    var groups: [8]u16 = @splat(0);
    if (std.mem.indexOf(u8, host, "::")) |at| {
        if (std.mem.indexOfScalar(u8, host[0..at], '.') != null) return error.InvalidUrl;
        const left = try ip6Parts(host[0..at]);
        const right = try ip6Parts(host[at + 2 ..]);
        if (left.len + right.len >= 8) return error.InvalidUrl;
        @memcpy(groups[0..left.len], left.values[0..left.len]);
        @memcpy(groups[8 - right.len ..], right.values[0..right.len]);
    } else {
        const parts = try ip6Parts(host);
        if (parts.len != 8) return error.InvalidUrl;
        groups = parts.values;
    }
    var best_start: usize = 0;
    var best_len: usize = 0;
    var index: usize = 0;
    while (index < groups.len) {
        if (groups[index] != 0) {
            index += 1;
            continue;
        }
        const start = index;
        while (index < groups.len and groups[index] == 0) : (index += 1) {}
        if (index - start > best_len) {
            best_start = start;
            best_len = index - start;
        }
    }
    var components: [8][]const u8 = undefined;
    for (groups, 0..) |group, i| components[i] = try std.fmt.allocPrint(ar, "{x}", .{group});
    const address = if (best_len < 2) try std.mem.join(ar, ":", &components) else try std.fmt.allocPrint(ar, "{s}::{s}", .{
        try std.mem.join(ar, ":", components[0..best_start]),
        try std.mem.join(ar, ":", components[best_start + best_len ..]),
    });
    return std.fmt.allocPrint(ar, "[{s}]", .{address});
}
fn normalizeUrlPath(ar: Allocator, path: []const u8) ![]const u8 {
    var parts: std.ArrayListUnmanaged([]const u8) = .empty;
    var it = std.mem.splitScalar(u8, path, '/');
    _ = it.next();
    while (it.next()) |part| {
        var decoded: [3]u8 = undefined;
        var len: usize = 0;
        var at: usize = 0;
        while (at < part.len and len < decoded.len) : (len += 1) {
            if (part[at] == '%' and at + 2 < part.len and part[at + 1] == '2' and std.ascii.toLower(part[at + 2]) == 'e') {
                decoded[len] = '.';
                at += 3;
            } else {
                decoded[len] = part[at];
                at += 1;
            }
        }
        const dot = at == part.len and std.mem.eql(u8, decoded[0..len], ".");
        const parent = at == part.len and std.mem.eql(u8, decoded[0..len], "..");
        if (dot) continue;
        if (parent) {
            if (parts.items.len > 0) _ = parts.pop();
        } else try parts.append(ar, part);
    }
    return std.fmt.allocPrint(ar, "/{s}", .{try std.mem.join(ar, "/", parts.items)});
}
fn checkedIdentity(value: []const u8) !void {
    if (value.len == 0 or value.len > 128) return error.InvalidIdentity;
    for (value) |c| if (c < 33 or c > 126) return error.InvalidIdentity;
}
fn prepareConnection(ar: Allocator, input: ConnectionInput) !Connection {
    const credential = try resolveCredential(ar, input.credential, input.instance_dir);
    return prepareConnectionWith(ar, input, credential);
}

fn resolveCredential(ar: Allocator, refs: CredentialRefs, instance_dir: ?[]const u8) !Credential {
    const count = @as(usize, @intFromBool(refs.file != null)) + @intFromBool(refs.environment != null) + @intFromBool(refs.automatic_local != null);
    if (count != 1) return error.InvalidCredentialReference;
    return if (refs.file) |file| .{ .file = try absoluteRef(ar, file, instance_dir) } else if (refs.environment) |name| blk: {
        if (name.len == 0 or (!std.ascii.isAlphabetic(name[0]) and name[0] != '_')) return error.InvalidCredentialReference;
        for (name[1..]) |c| if (!std.ascii.isAlphanumeric(c) and c != '_') return error.InvalidCredentialReference;
        break :blk .{ .environment = try ar.dupe(u8, name) };
    } else .{ .automatic_local = try absoluteRef(ar, refs.automatic_local.?, null) };
}

fn copyCredential(ar: Allocator, credential: Credential) !Credential {
    return switch (credential) {
        .file => |value| .{ .file = try ar.dupe(u8, value) },
        .environment => |value| .{ .environment = try ar.dupe(u8, value) },
        .automatic_local => |value| .{ .automatic_local = try ar.dupe(u8, value) },
        .literal => |value| .{ .literal = try ar.dupe(u8, value) },
    };
}

fn prepareConnectionWith(ar: Allocator, input: ConnectionInput, credential: Credential) !Connection {
    const base = try normalizeUrl(ar, input.base_url, .provider);
    const mcp_raw = input.mcp_url orelse try std.fmt.allocPrint(ar, "{s}{s}/mcp{s}", .{ base.origin, base.path[0 .. base.path.len - 3], base.query });
    const mcp = try normalizeUrl(ar, mcp_raw, .plain);
    switch (credential) {
        .automatic_local => if (!base.local or !mcp.local) return error.CredentialOriginMismatch,
        else => if (!std.mem.eql(u8, base.origin, mcp.origin)) return error.CredentialOriginMismatch,
    }
    if (input.timeout_ms == 0) return error.InvalidTimeout;
    var headers: std.ArrayListUnmanaged(Header) = .empty;
    const identity_fields = [_]struct { name: []const u8, value: ?[]const u8 }{
        .{ .name = hubnames.real("X-Hub-Identity"), .value = input.identity },
        .{ .name = hubnames.real("X-Hub-Client-Host"), .value = input.client_host },
        .{ .name = hubnames.real("X-Hub-Harness-Version"), .value = input.harness_version },
    };
    for (identity_fields) |header_field| if (header_field.value) |value| {
        try checkedIdentity(value);
        try headers.append(ar, .{ .name = header_field.name, .value = try ar.dupe(u8, value) });
    };
    return .{
        .base_url = base.full,
        .mcp_url = mcp.full,
        .origin = base.origin,
        .mcp_origin = mcp.origin,
        .refresh_url = try std.fmt.allocPrint(ar, "{s}{s}/api/router/providers{s}", .{ base.origin, base.path[0 .. base.path.len - 3], base.query }),
        .timeout_ms = input.timeout_ms,
        .refresh_timeout_ms = @min(input.timeout_ms, 4000),
        .credential = credential,
        .headers = try headers.toOwnedSlice(ar),
    };
}
fn checkOrigin(connection: Connection, url: Url) !void {
    switch (connection.credential) {
        .automatic_local => if (!url.local) return error.CredentialOriginMismatch,
        else => if (!std.mem.eql(u8, url.origin, connection.origin)) return error.CredentialOriginMismatch,
    }
}
fn isAbsolute(path: []const u8) bool {
    return (path.len > 0 and path[0] == '/') or
        (path.len > 2 and std.ascii.isAlphabetic(path[0]) and path[1] == ':' and (path[2] == '/' or path[2] == '\\')) or
        (path.len > 2 and path[0] == '\\' and path[1] == '\\');
}
fn absoluteRef(ar: Allocator, raw: []const u8, instance: ?[]const u8) ![]const u8 {
    if (raw.len == 0) return error.InvalidCredentialReference;
    for (raw) |c| if (c < 32 or c == 127) return error.InvalidCredentialReference;
    const joined = if (isAbsolute(raw)) raw else blk: {
        const directory = instance orelse return error.InvalidCredentialReference;
        if (!isAbsolute(directory)) return error.InvalidCredentialReference;
        break :blk try std.fmt.allocPrint(ar, "{s}/{s}", .{ directory, raw });
    };
    const normalized = try ar.dupe(u8, joined);
    for (normalized) |*c| if (c.* == '\\') {
        c.* = '/';
    };
    const prefix: usize = if (normalized.len > 2 and normalized[1] == ':') 3 else if (std.mem.startsWith(u8, normalized, "//")) 2 else 1;
    var parts: std.ArrayListUnmanaged([]const u8) = .empty;
    var it = std.mem.splitScalar(u8, normalized[prefix..], '/');
    while (it.next()) |part| {
        if (part.len == 0 or std.mem.eql(u8, part, ".")) continue;
        if (std.mem.eql(u8, part, "..")) {
            if (parts.items.len > 0) _ = parts.pop();
        } else try parts.append(ar, part);
    }
    return std.fmt.allocPrint(ar, "{s}{s}", .{ normalized[0..prefix], try std.mem.join(ar, "/", parts.items) });
}

const Value = std.json.Value;
fn parseDocument(ar: Allocator, bytes: []const u8, failure: anyerror) !Value {
    if (bytes.len == 0 or bytes.len > 16 * 1024 * 1024) return failure;
    return std.json.parseFromSliceLeaky(Value, ar, bytes, .{ .allocate = .alloc_always }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return failure,
    };
}
fn object(value: Value, failure: anyerror) !std.json.ObjectMap {
    return switch (value) {
        .object => |map| map,
        else => failure,
    };
}
fn field(value: Value, key: []const u8) ?Value {
    return if (value == .object) value.object.get(key) else null;
}
fn string(value: Value) ?[]const u8 {
    return if (value == .string and value.string.len > 0) value.string else null;
}
fn boolField(value: Value, key: []const u8) ?bool {
    const v = field(value, key) orelse return null;
    return if (v == .bool) v.bool else null;
}
fn positive(value: ?Value) ?u32 {
    const v = value orelse return null;
    const n: f64 = switch (v) {
        .integer => |i| @floatFromInt(i),
        .float => |f| f,
        else => return null,
    };
    if (!std.math.isFinite(n) or n < 1 or n > std.math.maxInt(u32)) return null;
    return @intFromFloat(@floor(n));
}
fn number(value: Value, key: []const u8) ?u32 {
    return positive(field(value, key));
}
fn arrayField(value: Value, key: []const u8, failure: anyerror) ![]const Value {
    const v = field(value, key) orelse return &.{};
    return if (v == .array) v.array.items else failure;
}
fn stringList(ar: Allocator, value: ?Value) ![]const []const u8 {
    const v = value orelse return &.{};
    if (v != .array) return error.InvalidCatalog;
    var result: std.ArrayListUnmanaged([]const u8) = .empty;
    for (v.array.items) |item| if (string(item)) |text| try result.append(ar, try ar.dupe(u8, text));
    return result.toOwnedSlice(ar);
}
fn contains(strings: []const []const u8, needle: []const u8) bool {
    for (strings) |item| if (std.mem.eql(u8, item, needle)) return true;
    return false;
}
const Lane = struct { name: []const u8, vision: ?bool = null, tools: ?bool = null };
const Entry = struct {
    /// The id pz lists and asks the hub for: the provider's own id, or
    /// `<provider>/<id>` for an explicit-only provider (`catalog.ts` laneId).
    id: []const u8,
    /// The provider's own id when `id` is a lane (`catalog.ts`
    /// `upstreamModel`); null when the two are the same. Limits are looked up
    /// under it.
    upstream: ?[]const u8 = null,
    lanes: std.ArrayListUnmanaged(Lane) = .empty,
    context: ?u32 = null,
    output: ?u32 = null,
    /// `models_detailed[].default_output_tokens`, when the catalog has it.
    default_output: ?u32 = null,
    /// The entry came from the hub's live catalog (B5): its detail stands in
    /// for the limits' fallback.
    live: bool = false,
    reasoning: bool = false,
    levels: []const []const u8 = &.{},
    /// A provider names the id as its `default_model` (`catalog.ts` entry
    /// `defaultOn`). `buildModels` lists those first.
    default_on: bool = false,

    fn upstreamId(self: Entry) []const u8 {
        return self.upstream orelse self.id;
    }
};

/// The ids `buildModels` of the extension lists when its catalog reads as
/// nothing (`catalog.ts`): thirteen names, no provider.
pub const fallback_model_ids = [_][]const u8{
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

/// Pi's order for one provider's models: the entries a provider names as its
/// `default_model` first, then by id with `localeCompare` (`catalog.ts`
/// `buildModels`).
fn entryLessThan(_: void, a: Entry, b: Entry) bool {
    if (a.default_on != b.default_on) return a.default_on;
    return locale_order.lessThan(a.id, b.id);
}
/// The lane id an explicit-only provider's model is listed and requested
/// under, and the provider's own id of it. The hub resolves
/// `<provider>/<rest>` to that provider serving `<rest>`
/// (`resolveRequestedModel`), so an id the catalog already wrote as
/// `<provider>/<id>` (Pi's catalog copy of `hub01`) is the lane as it stands:
/// prefixing it again asks the hub for a model no provider serves. The rule
/// is for stale Pi catalog copies only (the laptop's copy of `hub01`), and
/// only for a provider the hub's live catalog does not list: the live
/// catalog writes each provider's ids as the hub's config does, and a live
/// lane is always `<provider>/<live id>` (B5b).
const LaneName = struct { id: []const u8, upstream: []const u8, fresh: bool };
fn laneName(ar: Allocator, provider: []const u8, id: []const u8, live: bool) !LaneName {
    if (!live) if (qualifiedRest(provider, id)) |rest| return .{ .id = id, .upstream = rest, .fresh = false };
    return .{ .id = try std.fmt.allocPrint(ar, "{s}/{s}", .{ provider, id }), .upstream = id, .fresh = true };
}
/// The part after `<provider>/` of an id that starts with it.
fn qualifiedRest(provider: []const u8, id: []const u8) ?[]const u8 {
    if (id.len <= provider.len + 1 or id[provider.len] != '/') return null;
    if (!std.mem.eql(u8, id[0..provider.len], provider)) return null;
    return id[provider.len + 1 ..];
}
/// One catalog document of a preparation. `live` is Pi's parse with live
/// semantics (`parseCatalog(raw, live)`), which a file catalog may take too
/// (`Input.live_catalog`); `from_hub` says the document is the hub's own live
/// catalog (B5): its ids are upstream ids and its detail stands in for the
/// limits' fallback. `skip` names the providers this document does not
/// supply (B5b: those the live catalog lists), and `failure` is the error a
/// document that is not a catalog gives.
const Source = struct {
    catalog: Value,
    live: bool,
    from_hub: bool,
    failure: anyerror,
    skip: []const []const u8 = &.{},
};
fn parseEntries(ar: Allocator, tmp: Allocator, catalog: Value, live: bool, from_hub: bool) ![]const Entry {
    return parseSources(ar, tmp, &.{.{ .catalog = catalog, .live = live, .from_hub = from_hub, .failure = error.InvalidCatalog }});
}
/// The names of the providers a catalog document lists; a provider without
/// a string name is left to `parseSources` to refuse.
fn providerNames(tmp: Allocator, catalog: Value) ![]const []const u8 {
    var names: std.ArrayListUnmanaged([]const u8) = .empty;
    const providers = field(catalog, "providers") orelse return &.{};
    if (providers != .array) return &.{};
    for (providers.array.items) |provider| if (string(field(provider, "name") orelse continue)) |name| try names.append(tmp, name);
    return names.toOwnedSlice(tmp);
}
fn parseSources(ar: Allocator, tmp: Allocator, sources: []const Source) ![]const Entry {
    var entries: std.ArrayListUnmanaged(Entry) = .empty;
    // A live catalog lists thousands of ids: find an entry by its id in a
    // map, not by scanning the list once per id.
    var by_id: std.StringHashMapUnmanaged(usize) = .empty;
    for (sources) |source| addProviders(ar, tmp, &entries, &by_id, source) catch |err| switch (err) {
        error.InvalidCatalog => return source.failure,
        else => return err,
    };
    return entries.toOwnedSlice(ar);
}
fn addProviders(ar: Allocator, tmp: Allocator, entries: *std.ArrayListUnmanaged(Entry), by_id: *std.StringHashMapUnmanaged(usize), source: Source) !void {
    const catalog = source.catalog;
    const live = source.live;
    const from_hub = source.from_hub;
    _ = try object(catalog, error.InvalidCatalog);
    if (field(catalog, "providers") == null) return error.InvalidCatalog;
    const providers = try arrayField(catalog, "providers", error.InvalidCatalog);
    for (providers) |provider| {
        _ = try object(provider, error.InvalidCatalog);
        const name = string(field(provider, "name") orelse return error.InvalidCatalog) orelse return error.InvalidCatalog;
        if (contains(source.skip, name)) continue;
        if (live and boolField(provider, "has_key") == false) continue;
        // `models_exclude` (a lane that lists an id it cannot serve) and the
        // hub's `disabled_models` (`providers.enabledModel` refuses them): the
        // hub serves neither, so neither is listed.
        const excluded = try stringList(tmp, field(provider, "models_exclude"));
        const disabled = try stringList(tmp, field(provider, "disabled_models"));
        // `catalog.ts`: a provider with `fallback: false` never joins a routed
        // chain; the hub serves it only when a request names the lane, so its
        // models are listed (and requested) as `<provider>/<id>`.
        const explicit_only = boolField(provider, "fallback") == false;
        var ids: std.ArrayListUnmanaged([]const u8) = .empty;
        for ([_][]const u8{ "available_models", "models" }) |key| try ids.appendSlice(tmp, try stringList(tmp, field(provider, key)));
        if (field(provider, "default_model")) |v| if (string(v)) |id| try ids.append(tmp, id);
        const detailed = try arrayField(provider, "models_detailed", error.InvalidCatalog);
        for (detailed) |detail| if (field(detail, "id")) |v| if (string(v)) |id| try ids.append(tmp, id);
        for (ids.items) |id| {
            if (contains(excluded, id) or contains(disabled, id)) continue;
            const lane_name: ?LaneName = if (explicit_only) try laneName(ar, name, id, from_hub) else null;
            const lane_id = if (lane_name) |l| l.id else id;
            const slot = try by_id.getOrPut(tmp, lane_id);
            if (!slot.found_existing) {
                slot.value_ptr.* = entries.items.len;
                const fresh: Entry = if (lane_name) |l|
                    .{ .id = if (l.fresh) l.id else try ar.dupe(u8, l.id), .upstream = try ar.dupe(u8, l.upstream), .live = from_hub }
                else
                    .{ .id = try ar.dupe(u8, id), .live = from_hub };
                // The map's key must outlive the catalog's scratch strings.
                slot.key_ptr.* = fresh.id;
                try entries.append(ar, fresh);
            }
            const entry = &entries.items[slot.value_ptr.*];
            var lane_index: ?usize = null;
            for (entry.lanes.items, 0..) |lane, i| if (std.mem.eql(u8, lane.name, name)) {
                lane_index = i;
                break;
            };
            if (lane_index == null) {
                lane_index = entry.lanes.items.len;
                try entry.lanes.append(ar, .{ .name = try ar.dupe(u8, name) });
            }
            for (detailed) |detail| {
                const detail_id = string(field(detail, "id") orelse continue) orelse continue;
                if (!std.mem.eql(u8, detail_id, id)) continue;
                entry.reasoning = entry.reasoning or boolField(detail, "reasoning") == true;
                entry.context = number(detail, "context_length") orelse entry.context;
                entry.output = number(detail, "max_output_tokens") orelse number(detail, "max_tokens") orelse entry.output;
                entry.default_output = number(detail, "default_output_tokens") orelse entry.default_output;
                const lane = &entry.lanes.items[lane_index.?];
                lane.vision = boolField(detail, "vision") orelse lane.vision;
                lane.tools = boolField(detail, "tools") orelse lane.tools;
                const levels = try stringList(ar, field(detail, "reasoning_levels"));
                if (levels.len > 0) entry.levels = levels;
                break;
            }
            // `default_model` of this provider: `catalog.ts` marks the entry
            // `defaultOn`, and `buildModels` lists it before the other ids.
            if (field(provider, "default_model")) |value| if (string(value)) |default_id| {
                if (std.mem.eql(u8, default_id, id)) entry.default_on = true;
            };
        }
    }
}
// Each lookup used to scan an entire table for a single lane. Index the
// borrowed records once, under the same scratch arena as the JSON document.
const LimitTable = enum { models, overrides, provider_defaults, documentation };
const LimitKey = struct {
    table: LimitTable,
    provider: []const u8,
    model: []const u8,

    const Context = struct {
        pub fn hash(_: @This(), key: LimitKey) u64 {
            const seed = std.hash.Wyhash.hash(@backingInt(key.table), key.provider);
            return std.hash.Wyhash.hash(seed, key.model);
        }

        pub fn eql(_: @This(), a: LimitKey, b: LimitKey) bool {
            return a.table == b.table and std.mem.eql(u8, a.provider, b.provider) and std.mem.eql(u8, a.model, b.model);
        }
    };
};
const Limits = struct {
    fallback: ?Value,
    records: std.HashMapUnmanaged(LimitKey, *const Value, LimitKey.Context, std.hash_map.default_max_load_percentage) = .empty,
};

fn parseLimits(ar: Allocator, bytes: []const u8) !Limits {
    const value = try parseDocument(ar, bytes, error.InvalidLimits);
    _ = try object(value, error.InvalidLimits);
    const version = field(value, "schema_version") orelse return error.InvalidLimits;
    const version_one = switch (version) {
        .integer => |v| v == 1,
        .float => |v| v == 1,
        else => false,
    };
    if (!version_one) return error.InvalidLimits;
    for ([_][]const u8{ "models", "overrides" }) |key| {
        if (field(value, key) == null) return error.InvalidLimits;
        _ = try arrayField(value, key, error.InvalidLimits);
    }
    var index: Limits = .{ .fallback = field(value, "fallback") };
    for ([_]LimitTable{ .models, .overrides, .provider_defaults, .documentation }) |table| {
        for (try arrayField(value, @tagName(table), error.InvalidLimits)) |*item| {
            const limit_record = item.*;
            _ = try object(limit_record, error.InvalidLimits);
            if (field(limit_record, "reasoning_levels")) |levels| if (levels != .array) return error.InvalidLimits;
            const provider = string(field(limit_record, "provider") orelse continue) orelse continue;
            const id = if (table == .provider_defaults) "" else string(field(limit_record, "model") orelse continue) orelse continue;
            const slot = try index.records.getOrPut(ar, .{ .table = table, .provider = provider, .model = id });
            // The linear lookup returned the first matching record.
            if (!slot.found_existing) slot.value_ptr.* = item;
        }
    }
    if (index.fallback) |fallback| _ = try object(fallback, error.InvalidLimits);
    return index;
}

fn record(limits: ?*const Limits, table: LimitTable, provider: []const u8, model: []const u8) ?Value {
    const index = limits orelse return null;
    const item = index.records.get(.{ .table = table, .provider = provider, .model = model }) orelse return null;
    return item.*;
}
/// The key `<provider>/<model>` under `provider`, looked up without building
/// the string: the hash streams the three parts, which Wyhash hashes the same
/// as the joined text.
const QualifiedKey = struct {
    table: LimitTable,
    provider: []const u8,
    model: []const u8,

    const Context = struct {
        pub fn hash(_: @This(), key: QualifiedKey) u64 {
            var hasher = std.hash.Wyhash.init(std.hash.Wyhash.hash(@backingInt(key.table), key.provider));
            hasher.update(key.provider);
            hasher.update("/");
            hasher.update(key.model);
            return hasher.final();
        }

        pub fn eql(_: @This(), a: QualifiedKey, b: LimitKey) bool {
            if (a.table != b.table or !std.mem.eql(u8, a.provider, b.provider)) return false;
            const rest = qualifiedRest(a.provider, b.model) orelse return false;
            return std.mem.eql(u8, rest, a.model);
        }
    };
};
/// The record of `provider`'s own `model`. For a lane of an explicit-only
/// provider, a record written under the lane's spelling `<provider>/<model>`
/// counts as well: Pi's catalog copy of `hub01` wrote its ids that way, and
/// the limits beside them (`config/model_limits.json`) follow it. A record
/// under the provider's own spelling wins.
fn laneRecord(limits: ?*const Limits, table: LimitTable, provider: []const u8, model: []const u8, lane: bool) ?Value {
    if (record(limits, table, provider, model)) |found| return found;
    if (!lane) return null;
    const index = limits orelse return null;
    const item = index.records.getAdapted(QualifiedKey{ .table = table, .provider = provider, .model = model }, QualifiedKey.Context{}) orelse return null;
    return item.*;
}
fn recNumber(rec: ?Value, key: []const u8) ?u32 {
    return number(rec orelse return null, key);
}
fn recBool(rec: ?Value, key: []const u8) ?bool {
    return boolField(rec orelse return null, key);
}
const Budget = struct {
    context: u32,
    output: u32,
    default_output: u32,
    context_known: bool,
    output_known: bool,
    output_budget_only: bool = false,
};
/// What the catalog itself says of a model (`models_detailed`): the context,
/// the largest output and the default output, each when it is there, and
/// whether the entry came from the hub's live catalog.
const Detail = struct { context: ?u32 = null, output: ?u32 = null, default_output: ?u32 = null, live: bool = false };
fn laneBudget(limits: ?*const Limits, provider: []const u8, id: []const u8, detail: Detail, lane: bool) Budget {
    const context = detail.context;
    const output = detail.output;
    // A live entry's default output is the hub's; a file entry keeps the
    // base's (Pi's) 1024.
    const live_default: ?u32 = if (detail.live) detail.default_output else null;
    if (limits == null) return .{ .context = context orelse 4096, .output = output orelse 1024, .default_output = @min(output orelse 1024, live_default orelse 1024), .context_known = context != null, .output_known = output != null };
    const fallback = limits.?.fallback;
    const model = if (id.len == 0 or std.mem.eql(u8, id, "auto")) record(limits, .provider_defaults, provider, "") else laneRecord(limits, .models, provider, id, lane);
    const provider_override = record(limits, .overrides, provider, "*");
    const exact = laneRecord(limits, .overrides, provider, id, lane);
    // A live entry's numbers stand in for the fallback, never for a record:
    // a lane the limits file has no record of (one only the hub's live
    // catalog lists) gets the context the hub publishes, not 4096. A
    // `models` record is the lane's own, so the catalog detail, which an
    // entry shares across its lanes, does not reach it. A file entry keeps
    // the fallback, as before B5 (and as Pi).
    const stand_in = model == null and detail.live;
    const own_context = if (stand_in) context else null;
    const own_output = if (stand_in) output else null;
    var result: Budget = .{
        .context = own_context orelse recNumber(fallback, "context_window") orelse 4096,
        .output = own_output orelse recNumber(fallback, "max_output_tokens") orelse 1024,
        .default_output = (if (stand_in) detail.default_output else null) orelse recNumber(fallback, "default_output_tokens") orelse 1024,
        .context_known = if (model != null) recNumber(model, "context_window") != null and recBool(model, "context_known") != false else own_context != null,
        .output_known = if (model != null) recNumber(model, "max_output_tokens") != null and recBool(model, "output_known") != false else own_output != null,
    };
    var max_input: ?u32 = null;
    for ([_]?Value{ model, provider_override, exact }) |rec| {
        result.context = recNumber(rec, "context_window") orelse result.context;
        result.output = recNumber(rec, "max_output_tokens") orelse result.output;
        result.default_output = recNumber(rec, "default_output_tokens") orelse result.default_output;
        max_input = recNumber(rec, "max_input_tokens") orelse max_input;
    }
    if (recNumber(provider_override, "max_output_tokens") != null or recNumber(exact, "max_output_tokens") != null) result.output_known = true;
    if (recNumber(provider_override, "context_window") != null or recNumber(exact, "context_window") != null or max_input != null) result.context_known = true;
    result.context = @min(result.context, max_input orelse result.context);
    const exact_default = if (id.len > 0 and !std.mem.eql(u8, id, "auto")) recNumber(exact, "default_output_tokens") orelse recNumber(model, "default_output_tokens") else null;
    result.output_budget_only = !result.output_known and exact_default != null and result.default_output > result.output;
    if (result.output_budget_only) result.output = @max(1, @min(result.default_output, result.context -| 1, 1048576));
    result.default_output = @min(result.default_output, result.output);
    return result;
}
fn combineBudgets(budgets: []const Budget) Budget {
    var context_known = false;
    var output_bounded = false;
    var output_known = false;
    for (budgets) |budget| {
        context_known = context_known or budget.context_known;
        output_bounded = output_bounded or budget.output_known or budget.output_budget_only;
        output_known = output_known or budget.output_known;
    }
    var result: Budget = .{ .context = std.math.maxInt(u32), .output = std.math.maxInt(u32), .default_output = std.math.maxInt(u32), .context_known = context_known, .output_known = output_known };
    for (budgets) |budget| {
        if (!context_known or budget.context_known) result.context = @min(result.context, budget.context);
        if (!output_bounded or budget.output_known or budget.output_budget_only) {
            result.output = @min(result.output, budget.output);
            result.default_output = @min(result.default_output, budget.default_output);
            result.output_budget_only = result.output_budget_only or budget.output_budget_only;
        }
    }
    return result;
}
fn configuredProvider(catalog: Value, name: []const u8, live: bool) ?Value {
    const providers = field(catalog, "providers") orelse return null;
    if (providers != .array) return null;
    for (providers.array.items) |provider| {
        if (live and boolField(provider, "has_key") == false) continue;
        const provider_name = string(field(provider, "name") orelse continue) orelse continue;
        if (std.mem.eql(u8, provider_name, name)) return provider;
    }
    return null;
}
/// `autoBudget`'s lookups (`model-limits.ts`): with a provider, the entry that
/// provider serves under its own id (`upstreamModel ?? id`); without one, the
/// entry listed under exactly `id`.
fn catalogEntry(entries: []const Entry, id: []const u8, provider: ?[]const u8) ?Entry {
    for (entries) |entry| {
        if (provider) |name| {
            if (!std.mem.eql(u8, entry.upstreamId(), id)) continue;
            for (entry.lanes.items) |lane| if (std.mem.eql(u8, lane.name, name)) return entry;
        } else if (std.mem.eql(u8, entry.id, id)) return entry;
    }
    return null;
}
fn autoBudget(ar: Allocator, catalog: Value, entries: []const Entry, limits: ?*const Limits, live: bool) !Budget {
    const routing = field(catalog, "routing") orelse Value.null;
    var lanes: std.ArrayListUnmanaged([]const u8) = .empty;
    const routing_provider = string(field(routing, "provider") orelse Value.null);
    const routing_model = string(field(routing, "model") orelse Value.null);
    if (routing_provider) |provider| {
        const configured = configuredProvider(catalog, provider, live);
        const id = routing_model orelse string(field(configured orelse Value.null, "default_model") orelse Value.null);
        try lanes.append(ar, if (id) |model| try std.fmt.allocPrint(ar, "{s}/{s}", .{ provider, model }) else provider);
    } else if (routing_model) |model| {
        try lanes.append(ar, model);
    } else {
        try lanes.appendSlice(ar, try stringList(ar, field(routing, "worker_models")));
        if (string(field(catalog, "default_provider") orelse Value.null)) |provider| {
            if (configuredProvider(catalog, provider, live) != null) try lanes.append(ar, provider);
        }
        if (lanes.items.len == 0) {
            for (try arrayField(catalog, "providers", error.InvalidCatalog)) |provider| {
                if (live and boolField(provider, "has_key") == false) continue;
                const name = string(field(provider, "name") orelse continue) orelse continue;
                const id = string(field(provider, "default_model") orelse continue) orelse continue;
                try lanes.append(ar, try std.fmt.allocPrint(ar, "{s}/{s}", .{ name, id }));
            }
        }
    }
    if (lanes.items.len == 0) return laneBudget(limits, "", "", .{}, false);
    var result: Budget = .{
        .context = std.math.maxInt(u32),
        .output = std.math.maxInt(u32),
        .default_output = std.math.maxInt(u32),
        .context_known = true,
        .output_known = true,
    };
    for (lanes.items) |lane| {
        const slash = std.mem.indexOfScalar(u8, lane, '/');
        const provider_name = lane[0 .. slash orelse lane.len];
        var budget: Budget = undefined;
        if (configuredProvider(catalog, provider_name, live)) |provider| {
            const named = if (slash) |at| lane[at + 1 ..] else string(field(provider, "default_model") orelse Value.null) orelse "auto";
            // An explicit-only provider's id may already carry its lane
            // (`laneName`); its entry and its limits are under its own id.
            const explicit_only = boolField(provider, "fallback") == false;
            const id = if (explicit_only) qualifiedRest(provider_name, named) orelse named else named;
            const entry = catalogEntry(entries, id, provider_name);
            budget = laneBudget(limits, provider_name, id, detailOf(entry), explicit_only);
        } else if (catalogEntry(entries, lane, null)) |entry| {
            var budgets: std.ArrayListUnmanaged(Budget) = .empty;
            for (entry.lanes.items) |provider| try budgets.append(ar, laneBudget(limits, provider.name, lane, detailOf(entry), false));
            budget = combineBudgets(budgets.items);
        } else budget = laneBudget(limits, "", lane, .{}, false);
        // Route lanes are combined conservatively, as autoBudget does. The
        // known-only lane aggregation applies within each model, not here.
        result.context = @min(result.context, budget.context);
        result.output = @min(result.output, budget.output);
        result.default_output = @min(result.default_output, budget.default_output);
        result.context_known = result.context_known and budget.context_known;
        result.output_known = result.output_known and budget.output_known;
        result.output_budget_only = result.output_budget_only or budget.output_budget_only;
    }
    return result;
}
fn detailOf(entry: ?Entry) Detail {
    const e = entry orelse return .{};
    return .{ .context = e.context, .output = e.output, .default_output = e.default_output, .live = e.live };
}
fn prepareModel(ar: Allocator, entry: Entry, limits: ?*const Limits, base_url: []const u8) !Model {
    var budgets: std.ArrayListUnmanaged(Budget) = .empty;
    var reasoning = entry.reasoning;
    var vision = entry.lanes.items.len > 0;
    var tools: ?bool = if (entry.lanes.items.len > 0) true else null;
    var levels: []const []const u8 = &.{};
    // `buildModels`: every limit is read under the provider's own id, never
    // under a `<provider>/<id>` lane.
    const upstream = entry.upstreamId();
    // A lane of an explicit-only provider (`laneName`).
    const is_lane = entry.upstream != null;
    for (entry.lanes.items) |lane| {
        try budgets.append(ar, laneBudget(limits, lane.name, upstream, detailOf(entry), is_lane));
        const exact = laneRecord(limits, .overrides, lane.name, upstream, is_lane);
        const documented = laneRecord(limits, .documentation, lane.name, upstream, is_lane);
        const model = laneRecord(limits, .models, lane.name, upstream, is_lane);
        reasoning = reasoning or (recBool(exact, "reasoning") orelse recBool(documented, "reasoning") orelse recBool(model, "reasoning") orelse false);
        vision = vision and (recBool(exact, "vision") orelse recBool(model, "vision") orelse lane.vision orelse false);
        const lane_tools = recBool(exact, "tools") orelse recBool(model, "tools") orelse lane.tools;
        if (lane_tools == false) tools = false else if (lane_tools == null and tools != false) tools = null;
        if (levels.len == 0) for ([_]?Value{ exact, documented, model }) |rec| {
            const candidate = try stringList(ar, field(rec orelse continue, "reasoning_levels"));
            if (candidate.len > 0) {
                levels = candidate;
                break;
            }
        };
    }
    if (budgets.items.len == 0) try budgets.append(ar, laneBudget(limits, "", upstream, detailOf(entry), false));
    const budget = combineBudgets(budgets.items);
    if (levels.len == 0) levels = if (entry.levels.len > 0) entry.levels else &.{ "low", "medium", "high" };
    var level_map: models_json.ThinkingLevelMap = .{};
    inline for (.{ "minimal", "low", "medium", "high", "xhigh", "max" }) |level| {
        @field(level_map, level) = if (contains(levels, level)) .{ .value = level } else .unsupported;
    }
    const compat_entries = try ar.dupe(models_json.CompatEntry, &.{
        .{ .key = "supportsStore", .value = .{ .bool = false } },
        .{ .key = "supportsDeveloperRole", .value = .{ .bool = false } },
        .{ .key = "supportsReasoningEffort", .value = .{ .bool = true } },
        .{ .key = "supportsStrictMode", .value = .{ .bool = false } },
        .{ .key = "maxTokensField", .value = .{ .string = "max_tokens" } },
    });
    return .{
        .definition = .{
            .id = entry.id,
            .name = entry.id,
            .reasoning = reasoning,
            .input = if (vision) &.{ "text", "image" } else &.{"text"},
            .context_window = budget.context,
            .max_tokens = @min(budget.output, @max(1, budget.context -| 1)),
            .compat = .{ .entries = compat_entries },
            .api = .openai_completions,
            .base_url = null,
            .headers = &.{},
            .cost = null,
            .sampling_params = &.{},
            .thinking_level_map = if (reasoning) level_map else null,
        },
        .tools = tools,
        .context_known = budget.context_known,
        .output_known = budget.output_known,
        .output_budget_only = budget.output_budget_only,
        .default_output_tokens = budget.default_output,
        .base_url = base_url,
    };
}
fn sanitize(value: *Value, tmp: Allocator) !void {
    switch (value.*) {
        .object => |*map| {
            _ = map.swapRemove("apiKey");
            if (map.get("baseUrl")) |base| {
                const text = string(base) orelse return error.InvalidModel;
                // The extension's explicit connection replaces raw definitions.
                // Validate their syntax; bind credentials only to effective URLs.
                _ = try normalizeUrl(tmp, text, .plain);
            }
            if (map.getPtr("headers")) |headers| {
                if (headers.* != .object) return error.InvalidModel;
                // SDK rawModelHeaders/resolveCompatibilityRequestConfig retain
                // raw header configuration separately from replacement models.
                // This boundary has no origin-bound reference representation for
                // those values. Reject the unsupported configuration explicitly;
                // no arbitrary header value may become inspectable model data.
                if (headers.object.count() != 0) return error.UnsupportedHeaders;
            }
            for (map.values()) |*child| try sanitize(child, tmp);
        },
        .array => |*arr| for (arr.items) |*child| try sanitize(child, tmp),
        else => {},
    }
}
fn parseNative(ar: Allocator, tmp: Allocator, bytes: []const u8) !?models_json.Provider {
    const value = try parseDocument(tmp, bytes, error.InvalidModels);
    const root = try object(value, error.InvalidModels);
    const providers = if (root.get("providers")) |p| try object(p, error.InvalidModels) else root;
    var provider = providers.get(hubnames.real("hub")) orelse return null;
    var selected: std.json.ObjectMap = .empty;
    try selected.put(tmp, hubnames.real("hub"), provider);
    // Validate the original shape in scratch only. apiKey is never resolved and
    // its bytes never reach the published arena. Source accepts a credential-only
    // provider; the extension supplies its endpoint and complete model catalog.
    const original_bytes = try std.json.Stringify.valueAlloc(tmp, Value{ .object = selected }, .{});
    const original_config = try nativeConfig(tmp, original_bytes);
    const original = original_config.get(hubnames.real("hub")) orelse return error.InvalidModels;
    try sanitize(&provider, tmp);
    const contributes = original.base_url != null or original.models.len != 0 or original.model_overrides.len != 0 or
        original.headers.len != 0 or original.compat.entries.len != 0 or original.oauth != null or original.auth_header;
    if (original.api_key) |key| {
        if (key.len != 0 and !contributes) return null;
    }
    try selected.put(tmp, hubnames.real("hub"), provider);
    const sanitized = try std.json.Stringify.valueAlloc(tmp, Value{ .object = selected }, .{});
    // The parser's nested arena is backed by the single Prepared arena. All of
    // its allocations are reclaimed by Prepared.deinit, including on failure.
    const config = try nativeConfig(ar, sanitized);
    return config.get(hubnames.real("hub"));
}
fn nativeConfig(ar: Allocator, bytes: []const u8) !models_json.Config {
    return models_json.parse(ar, bytes) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.InvalidModels,
    };
}

const test_catalog =
    \\{"providers":[{"name":"known","models":["chosen","excluded"],"default_model":"excluded","models_exclude":["excluded"],"models_detailed":[{"id":"chosen","reasoning":true,"context_length":9000,"max_output_tokens":1500,"vision":true,"tools":true,"reasoning_levels":["high","max"]}]},{"name":"placeholder","models":["chosen"],"models_detailed":[{"id":"chosen","vision":true,"tools":false}]},{"name":"disabled","has_key":false,"models":["unavailable"]}]}
;
const test_limits =
    \\{"schema_version":1,"fallback":{"context_window":4096,"max_output_tokens":1024,"default_output_tokens":512},"models":[{"provider":"known","model":"chosen","context_window":32768,"max_output_tokens":8192,"default_output_tokens":4096,"vision":true,"tools":true,"reasoning":true,"reasoning_levels":["high","max"]},{"provider":"placeholder","model":"chosen","context_window":4096,"max_output_tokens":1024,"context_known":false,"output_known":false,"vision":true,"tools":false}],"overrides":[{"provider":"known","model":"*","context_window":20000,"max_output_tokens":7000,"default_output_tokens":3000},{"provider":"known","model":"chosen","max_input_tokens":16000,"max_output_tokens":6000,"default_output_tokens":2500}]}
;
fn testInput() Input {
    return .{
        .connection = .{ .credential = .{ .automatic_local = "C:/fake hub" }, .identity = "laptop", .client_host = "test-host", .harness_version = "pz/0.0-test" },
        .catalog_json = test_catalog,
        .limits_json = test_limits,
        .selected_model = "chosen",
        .thinking = "max",
        .live_catalog = true,
    };
}
fn summary(allocator: Allocator, prepared: Prepared) ![]u8 {
    return std.fmt.allocPrint(allocator, "{s}|{s}|{s}|{s}|{d}/{d}|{s}|ctx={d},out={d},default={d},request={d},known={any}/{any},budget={any},vision={any},tools={any},thinking={s}", .{
        prepared.connection.base_url,                prepared.connection.mcp_url,             prepared.connection.refresh_url, prepared.selected.base_url,
        prepared.connection.timeout_ms,              prepared.connection.refresh_timeout_ms,  prepared.request.model,          prepared.selected.definition.context_window,
        prepared.selected.definition.max_tokens,     prepared.selected.default_output_tokens, prepared.request.max_tokens,     prepared.selected.context_known,
        prepared.selected.output_known,              prepared.selected.output_budget_only,    prepared.request.vision,         prepared.request.tools,
        prepared.request.wire_thinking orelse "off",
    });
}
test "hub normalized connection and known limits ignore placeholder lanes" {
    var input = testInput();
    input.connection.base_url = "HTTP://LOCALHOST:8280/prefix///";
    var prepared = try prepare(std.testing.allocator, input);
    defer prepared.deinit();
    const got = try summary(std.testing.allocator, prepared);
    defer std.testing.allocator.free(got);
    try (@import("ohsnap"){}).snap(@src(),
        \\[]u8
        \\  "http://localhost:8280/prefix/v1|http://localhost:8280/prefix/mcp|http://localhost:8280/prefix/api/router/providers|http://localhost:8280/prefix/v1|15000/4000|chosen|ctx=16000,out=6000,default=2500,request=2500,known=true/true,budget=false,vision=true,tools=false,thinking=max"
    ).expectEqual(got);
    try std.testing.expectEqual(@as(usize, 2), prepared.models.len);
    try std.testing.expectEqual(@as(usize, 3), prepared.connection.headers.len);
}
test "hub URL derivation IPv6 remote and explicit MCP preserve query" {
    var input = testInput();
    input.connection.base_url = "https://GATEWAY.example:443/pool/v1/?lane=x";
    input.connection.mcp_url = "https://gateway.example/custom/mcp?lane=x";
    input.connection.credential = .{ .environment = "HUB_TEST_TOKEN" };
    input.connection.timeout_ms = 2000;
    var prepared = try prepare(std.testing.allocator, input);
    defer prepared.deinit();
    const got = try summary(std.testing.allocator, prepared);
    defer std.testing.allocator.free(got);
    try (@import("ohsnap"){}).snap(@src(),
        \\[]u8
        \\  "https://gateway.example/pool/v1?lane=x|https://gateway.example/custom/mcp?lane=x|https://gateway.example/pool/api/router/providers?lane=x|https://gateway.example/pool/v1?lane=x|2000/2000|chosen|ctx=16000,out=6000,default=2500,request=2500,known=true/true,budget=false,vision=true,tools=false,thinking=max"
    ).expectEqual(got);
    input.connection.base_url = "http://[::1]:8280/";
    input.connection.mcp_url = null;
    input.connection.credential = .{ .automatic_local = "C:/fake" };
    var ipv6 = try prepare(std.testing.allocator, input);
    defer ipv6.deinit();
    try std.testing.expectEqualStrings("http://[::1]:8280/v1", ipv6.connection.base_url);
}
test "hub URL identity and credential references reject unsafe input" {
    for ([_][]const u8{ "ftp://host/v1", "https://user:pass@host/v1", "https://host/v1#", "http://", "http://host:65536", "http://bad host", "http://[invalid]:8280", "https://host/\\evil", "https://host/%zz" }) |url| {
        var input = testInput();
        input.connection.base_url = url;
        try std.testing.expectError(error.InvalidUrl, prepare(std.testing.allocator, input));
    }
    for ([_][]const u8{ "", "has space", "bad\r\nheader", "\x80" }) |identity| {
        var input = testInput();
        input.connection.identity = identity;
        try std.testing.expectError(error.InvalidIdentity, prepare(std.testing.allocator, input));
    }
    var input = testInput();
    input.connection.credential = .{};
    try std.testing.expectError(error.InvalidCredentialReference, prepare(std.testing.allocator, input));
    input.connection.credential = .{ .file = "C:/fake/token", .environment = "TOKEN" };
    try std.testing.expectError(error.InvalidCredentialReference, prepare(std.testing.allocator, input));
    for ([_][]const u8{ "", "literal token", "$TOKEN", "!command", "2TOKEN" }) |name| {
        input.connection.credential = .{ .environment = name };
        try std.testing.expectError(error.InvalidCredentialReference, prepare(std.testing.allocator, input));
    }
    input.connection.credential = .{ .file = "relative/token" };
    try std.testing.expectError(error.InvalidCredentialReference, prepare(std.testing.allocator, input));
    input.connection.instance_dir = "C:/fixture";
    var anchored = try prepare(std.testing.allocator, input);
    defer anchored.deinit();
    try std.testing.expectEqualStrings("C:/fixture/relative/token", anchored.connection.credential.file);
}
test "hub credential origin binding includes both endpoints and model overrides" {
    var input = testInput();
    input.connection.base_url = "https://gateway.example/v1";
    try std.testing.expectError(error.CredentialOriginMismatch, prepare(std.testing.allocator, input));
    input = testInput();
    input.connection.mcp_url = "http://localhost:8281/mcp";
    try std.testing.expectError(error.CredentialOriginMismatch, prepare(std.testing.allocator, input));
    input = testInput();
    input.model_endpoints = &.{.{ .model = "chosen", .base_url = "https://remote.example/v1" }};
    try std.testing.expectError(error.CredentialOriginMismatch, prepare(std.testing.allocator, input));
    input.connection.base_url = "https://gateway.example/v1";
    input.connection.credential = .{ .file = "C:/fake/token" };
    try std.testing.expectError(error.CredentialOriginMismatch, prepare(std.testing.allocator, input));
    input.model_endpoints = &.{.{ .model = "chosen", .base_url = "https://gateway.example/other/v1" }};
    var prepared = try prepare(std.testing.allocator, input);
    defer prepared.deinit();
    try checkTarget(prepared.connection, "https://gateway.example/other/v1/chat/completions");
    try std.testing.expectError(error.CredentialOriginMismatch, checkTarget(prepared.connection, "https://redirect.example/stolen"));
}
test "hub bounded token validation accepts one newline only" {
    const token = "FAKE-token-1234567890";
    try std.testing.expectEqualStrings(token, try validateToken(token));
    try std.testing.expectEqualStrings(token, try validateToken(token ++ "\n"));
    try std.testing.expectEqualStrings(token, try validateToken(token ++ "\r\n"));
    for ([_][]const u8{ "", "short", token ++ "\n\n", token ++ "\r", "FAKE token-1234567890", "FAKE\x00token-1234567890", "FAKE\x7ftoken-1234567890" }) |invalid|
        try std.testing.expectError(error.InvalidToken, validateToken(invalid));
    const maximal: [4096]u8 = @splat('x');
    try std.testing.expectEqual(@as(usize, 4096), (try validateToken(&maximal)).len);
    const oversize: [4097]u8 = @splat('x');
    try std.testing.expectError(error.InvalidToken, validateToken(&oversize));
}
const FakeReader = struct {
    calls: usize = 0,
    value: []const u8 = "FAKE-token-1234567890\r\n",
    reported_length: ?usize = null,
    fail: bool = false,
    fn read(context: ?*anyopaque, _: Credential, destination: []u8) !usize {
        const self: *FakeReader = @ptrCast(@alignCast(context.?));
        self.calls += 1;
        if (self.fail) return error.FAKE_SECRET_MUST_NOT_ESCAPE;
        const len = @min(self.value.len, destination.len);
        @memcpy(destination[0..len], self.value[0..len]);
        return self.reported_length orelse len;
    }
    fn reader(self: *FakeReader) SecretReader {
        return .{ .context = self, .read = read };
    }
};
test "hub injected secret reader is bounded redacted and called after origin validation" {
    var prepared = try prepare(std.testing.allocator, testInput());
    defer prepared.deinit();
    var fake: FakeReader = .{};
    try std.testing.expectError(error.CredentialOriginMismatch, resolveToken(std.testing.allocator, prepared.connection, "http://remote.example:8280/v1", fake.reader()));
    try std.testing.expectEqual(@as(usize, 0), fake.calls);
    var secret = try resolveToken(std.testing.allocator, prepared.connection, prepared.connection.base_url, fake.reader());
    defer secret.deinit();
    try std.testing.expectEqualStrings("FAKE-token-1234567890", secret.bytes);
    fake.reported_length = 100000;
    try std.testing.expectError(error.InvalidToken, resolveToken(std.testing.allocator, prepared.connection, prepared.connection.base_url, fake.reader()));
    fake.reported_length = null;
    fake.fail = true;
    try std.testing.expectError(error.CredentialReadFailed, resolveToken(std.testing.allocator, prepared.connection, prepared.connection.base_url, fake.reader()));
}
test "hub exact selection thinking exclusions and refresh failure preserve old result" {
    var input = testInput();
    var old = try prepare(std.testing.allocator, input);
    defer old.deinit();
    const before = try summary(std.testing.allocator, old);
    defer std.testing.allocator.free(before);
    for ([_][]const u8{ "absent", "excluded", "unavailable" }) |id| {
        input.selected_model = id;
        try std.testing.expectError(error.SelectedModelMissing, prepare(std.testing.allocator, input));
    }
    // A level name Pi does not have is refused; a level the model does not
    // offer is clamped (the "real profile" clamp test).
    input = testInput();
    input.thinking = "extreme";
    try std.testing.expectError(error.UnsupportedThinking, prepare(std.testing.allocator, input));
    input = testInput();
    input.catalog_json = "{\"providers\":[]}";
    try std.testing.expectError(error.EmptyCatalog, prepare(std.testing.allocator, input));
    input.catalog_json = "{\"providers\":[";
    try std.testing.expectError(error.InvalidCatalog, prepare(std.testing.allocator, input));
    const after = try summary(std.testing.allocator, old);
    defer std.testing.allocator.free(after);
    try std.testing.expectEqualStrings(before, after);
}
test "hub models extension replacement then highest priority overrides and request allowance" {
    var input = testInput();
    input.models_json =
        \\{"providers":{"hub":{"baseUrl":"http://127.0.0.1:8280/v1","api":"openai-completions","apiKey":"FAKE-RAW-SECRET-1234567890","models":[{"id":"chosen","contextWindow":123,"maxTokens":12,"reasoning":false},{"id":"raw-only"}],"modelOverrides":{"chosen":{"contextWindow":12000,"maxTokens":4000,"thinkingLevelMap":{"max":"maximum"},"samplingParams":{"temperature":0.2}}}}}}
    ;
    input.caller_output_tokens = 3500;
    var prepared = try prepare(std.testing.allocator, input);
    defer prepared.deinit();
    const got = try summary(std.testing.allocator, prepared);
    defer std.testing.allocator.free(got);
    try (@import("ohsnap"){}).snap(@src(),
        \\[]u8
        \\  "http://127.0.0.1:8280/v1|http://127.0.0.1:8280/mcp|http://127.0.0.1:8280/api/router/providers|http://127.0.0.1:8280/v1|15000/4000|chosen|ctx=12000,out=4000,default=2500,request=3500,known=true/true,budget=false,vision=true,tools=false,thinking=maximum"
    ).expectEqual(got);
    try std.testing.expectEqual(@as(usize, 2), prepared.models.len);
    const inspection = try std.json.Stringify.valueAlloc(std.testing.allocator, .{ .connection = prepared.connection, .models = prepared.models, .request = prepared.request }, .{});
    defer std.testing.allocator.free(inspection);
    try std.testing.expect(std.mem.indexOf(u8, inspection, "FAKE-RAW-SECRET") == null);
    input.caller_output_tokens = 99999;
    var clamped = try prepare(std.testing.allocator, input);
    defer clamped.deinit();
    try std.testing.expectEqual(@as(u32, 4000), clamped.request.max_tokens);
}
test "hub exact default output above unknown maximum is a bounded budget" {
    var input = testInput();
    input.catalog_json = "{\"providers\":[{\"name\":\"lane\",\"models\":[\"chosen\"]}]}";
    input.limits_json = "{\"schema_version\":1,\"fallback\":{\"context_window\":10000,\"max_output_tokens\":1024},\"models\":[{\"provider\":\"lane\",\"model\":\"chosen\",\"default_output_tokens\":8000,\"reasoning\":true,\"reasoning_levels\":[\"max\"]}],\"overrides\":[]}";
    var prepared = try prepare(std.testing.allocator, input);
    defer prepared.deinit();
    const got = try summary(std.testing.allocator, prepared);
    defer std.testing.allocator.free(got);
    try (@import("ohsnap"){}).snap(@src(),
        \\[]u8
        \\  "http://127.0.0.1:8280/v1|http://127.0.0.1:8280/mcp|http://127.0.0.1:8280/api/router/providers|http://127.0.0.1:8280/v1|15000/4000|chosen|ctx=10000,out=8000,default=8000,request=8000,known=false/false,budget=true,vision=false,tools=null,thinking=max"
    ).expectEqual(got);
    input.limits_json = "{\"schema_version\":2,\"models\":[],\"overrides\":[]}";
    try std.testing.expectError(error.InvalidLimits, prepare(std.testing.allocator, input));
}
test "hub automatic route is explicit and uses routing provider-default limits" {
    var input = testInput();
    input.catalog_json = "{\"providers\":[{\"name\":\"lane\",\"default_model\":\"auto\",\"models\":[\"auto\"]}],\"routing\":{\"provider\":\"lane\"}}";
    input.limits_json = "{\"schema_version\":1,\"models\":[],\"overrides\":[],\"provider_defaults\":[{\"provider\":\"lane\",\"context_window\":20000,\"max_output_tokens\":6000,\"default_output_tokens\":111}]}";
    input.selected_model = "hub-auto";
    input.thinking = "off";
    var prepared = try prepare(std.testing.allocator, input);
    defer prepared.deinit();
    const got = try summary(std.testing.allocator, prepared);
    defer std.testing.allocator.free(got);
    try (@import("ohsnap"){}).snap(@src(),
        \\[]u8
        \\  "http://127.0.0.1:8280/v1|http://127.0.0.1:8280/mcp|http://127.0.0.1:8280/api/router/providers|http://127.0.0.1:8280/v1|15000/4000|hub-auto|ctx=20000,out=6000,default=111,request=111,known=true/true,budget=false,vision=false,tools=null,thinking=off"
    ).expectEqual(got);
}
test "hub native writer consumes exact selected max reasoning image budget and tool capability" {
    const api = @import("api.zig");
    const transport = @import("openai_compat.zig");
    var prepared = try prepare(std.testing.allocator, testInput());
    defer prepared.deinit();
    const parts = [_]api.Part{
        .{ .text = "image test" },
        .{ .image = .{ .mime_type = "image/png", .data = "AAEC" } },
    };
    const messages = [_]api.Msg{.{ .role = .user, .parts = &parts }};
    const tools = [_]api.Tool{.{ .name = "read", .desc = "Read", .schema = "{\"type\":\"object\"}" }};
    // This is the consumer contract for the existing native writer. Live client
    // construction and policy/cancellation remain owned by the root adapters.
    const body = try transport.writeChatBodyWithThinking(std.testing.allocator, .{
        .model = prepared.request.model,
        .msgs = &messages,
        .tools = if (prepared.request.tools == false) &.{} else &tools,
        .opts = .{ .max_out = prepared.request.max_tokens, .thinking = .budget, .thinking_budget = 131072 },
    }, .{ .max_tokens_field = .max_tokens }, .{ .thinking_level_map = prepared.selected.definition.thinking_level_map });
    defer std.testing.allocator.free(body);
    try std.testing.expect(prepared.request.vision);
    try std.testing.expectEqualStrings("max_tokens", prepared.request.max_tokens_field);
    try (@import("ohsnap"){}).snap(@src(),
        \\[]u8
        \\  "{"model":"chosen","stream":true,"stream_options":{"include_usage":true},"max_tokens":2500,"reasoning_effort":"max","messages":[{"role":"user","content":[{"type":"text","text":"image test"},{"type":"image_url","image_url":{"url":"data:image/png;base64,AAEC"}}]}]}"
    ).expectEqual(body);
}
test "hub extension replaces superseded raw endpoints and provider compat" {
    var input = testInput();
    input.connection.base_url = "https://gateway.example/v1";
    input.connection.credential = .{ .file = "C:/fake/upstream-token" };
    input.models_json =
        \\{"providers":{"hub":{"baseUrl":"http://127.0.0.1:8280/v1","api":"openai-completions","compat":{"thinkingFormat":"openrouter"},"models":[{"id":"chosen","baseUrl":"http://localhost:8280/old/v1","contextWindow":123,"maxTokens":12}],"modelOverrides":{"chosen":{"maxTokens":4000}}}}}
    ;
    var prepared = try prepare(std.testing.allocator, input);
    defer prepared.deinit();
    try std.testing.expectEqualStrings("https://gateway.example/v1", prepared.selected.base_url);
    try std.testing.expect(prepared.selected.definition.compat.get("thinkingFormat") == null);
    try std.testing.expectEqual(@as(u32, 4000), prepared.selected.definition.max_tokens);
    try checkTarget(prepared.connection, prepared.selected.base_url);
    try std.testing.expectError(error.CredentialOriginMismatch, checkTarget(prepared.connection, "http://127.0.0.1:8280/v1"));
}
test "hub limits schema version must equal one without numeric rounding" {
    var input = testInput();
    input.thinking = "off";
    input.limits_json = "{\"schema_version\":1.5,\"models\":[],\"overrides\":[]}";
    var unexpected = prepare(std.testing.allocator, input) catch |err| {
        try std.testing.expectEqual(error.InvalidLimits, err);
        return;
    };
    defer unexpected.deinit();
    return error.TestExpectedError;
}
test "hub expanded IPv6 loopback normalizes to the same credential origin" {
    var input = testInput();
    input.connection.base_url = "http://[0:0:0:0:0:0:0:1]:8280/";
    var prepared = try prepare(std.testing.allocator, input);
    defer prepared.deinit();
    try std.testing.expectEqualStrings("http://[::1]:8280/v1", prepared.connection.base_url);
    try checkTarget(prepared.connection, "http://[0:0:0:0:0:0:0:1]:8280/v1/chat/completions");
}
test "hub bounded long target URLs retain origin validation" {
    var prepared = try prepare(std.testing.allocator, testInput());
    defer prepared.deinit();
    const path: [3000]u8 = @splat('x');
    const url = try std.fmt.allocPrint(std.testing.allocator, "http://127.0.0.1:8280/{s}", .{path});
    defer std.testing.allocator.free(url);
    try checkTarget(prepared.connection, url);
}
fn expectRejectedHeader(input: Input) !void {
    var unexpected = prepare(std.testing.allocator, input) catch |err| {
        const diagnostic = try std.fmt.allocPrint(std.testing.allocator, "error={s}", .{@errorName(err)});
        defer std.testing.allocator.free(diagnostic);
        try (@import("ohsnap"){}).snap(@src(),
            \\[]u8
            \\  "error=UnsupportedHeaders"
        ).expectEqual(diagnostic);
        try std.testing.expect(std.mem.indexOf(u8, diagnostic, "FAKE-") == null);
        return;
    };
    defer unexpected.deinit();
    return error.TestExpectedError;
}
test "hub R1 rejects arbitrary provider and raw model headers with redacted diagnostics" {
    for ([_][]const u8{
        \\{"providers":{"hub":{"headers":{"X-Auth-Token":"FAKE-HEADER-TOKEN-1234567890"}}}}
        ,
        \\{"providers":{"hub":{"headers":{"Authorization":"Bearer FAKE-HEADER-TOKEN-1234567890"}}}}
        ,
        \\{"providers":{"hub":{"baseUrl":"http://127.0.0.1:8280/v1","api":"openai-completions","models":[{"id":"chosen","headers":{"X-Session-Credential":"FAKE-HEADER-TOKEN-1234567890"}}]}}}
        ,
    }) |bytes| {
        var input = testInput();
        input.models_json = bytes;
        try expectRejectedHeader(input);
    }
}
test "hub R1 rejects arbitrary model override headers with redacted diagnostics" {
    var input = testInput();
    input.models_json =
        \\{"providers":{"hub":{"modelOverrides":{"chosen":{"headers":{"X-Auth-Token":"FAKE-OVERRIDE-TOKEN-1234567890"}}}}}}
    ;
    try expectRejectedHeader(input);
}
test "hub R1 superseded credential only provider retains exact selected request without secret metadata" {
    var input = testInput();
    input.connection.base_url = "https://gateway.example/v1";
    input.connection.credential = .{ .environment = "HUB_SELECTED_TOKEN" };
    input.models_json =
        \\{"providers":{"hub":{"apiKey":"FAKE-SUPERSEDED-1234567890"}}}
    ;
    var prepared = try prepare(std.testing.allocator, input);
    defer prepared.deinit();
    const got = try summary(std.testing.allocator, prepared);
    defer std.testing.allocator.free(got);
    try (@import("ohsnap"){}).snap(@src(),
        \\[]u8
        \\  "https://gateway.example/v1|https://gateway.example/mcp|https://gateway.example/api/router/providers|https://gateway.example/v1|15000/4000|chosen|ctx=16000,out=6000,default=2500,request=2500,known=true/true,budget=false,vision=true,tools=false,thinking=max"
    ).expectEqual(got);
    try std.testing.expectEqualStrings("HUB_SELECTED_TOKEN", prepared.connection.credential.environment);
    const inspection = try std.json.Stringify.valueAlloc(std.testing.allocator, .{ .connection = prepared.connection, .models = prepared.models, .selected = prepared.selected, .request = prepared.request }, .{});
    defer std.testing.allocator.free(inspection);
    try std.testing.expect(std.mem.indexOf(u8, inspection, "FAKE-SUPERSEDED") == null);
    try std.testing.expectEqual(@as(usize, 3), prepared.connection.headers.len);
    for (prepared.models) |model| try std.testing.expectEqual(@as(usize, 0), model.definition.headers.len);
}
test "hub R1 originally empty and invalid credential only provider remain rejected" {
    for ([_][]const u8{
        "{\"providers\":{\"hub\":{}}}",
        "{\"providers\":{\"hub\":{\"apiKey\":\"\"}}}",
        "{\"providers\":{\"hub\":{\"apiKey\":false}}}",
    }) |bytes| {
        var input = testInput();
        input.models_json = bytes;
        try std.testing.expectError(error.InvalidModels, prepare(std.testing.allocator, input));
    }
}
fn allocationCase(allocator: Allocator) anyerror!void {
    var input = testInput();
    input.models_json = "{\"providers\":{\"hub\":{\"modelOverrides\":{\"chosen\":{\"maxTokens\":4500}}}}}";
    var prepared = try prepare(allocator, input);
    defer prepared.deinit();
    var fake: FakeReader = .{};
    var secret = try resolveToken(allocator, prepared.connection, prepared.connection.base_url, fake.reader());
    defer secret.deinit();
    input.models_json = "{\"providers\":{\"hub\":{\"apiKey\":\"FAKE-SUPERSEDED-1234567890\"}}}";
    var credential_only = try prepare(allocator, input);
    defer credential_only.deinit();
}
test "hub preparation and live secret allocation failures clean every owner" {
    try std.testing.checkAllAllocationFailures(std.testing.allocator, allocationCase, .{});
}

test "PI-ORDER the extension's models are its defaults first, then localeCompare order" {
    var entries = [_]Entry{
        .{ .id = "MiniMax-M3.1-Flash" },
        .{ .id = "01-ai/yi-large" },
        .{ .id = "deepseek-v4.1-flash" },
        .{ .id = "@cf/meta/llama-3.1-8b-instruct" },
        .{ .id = "zeta", .default_on = true },
        .{ .id = "~anthropic/claude-fable-latest" },
        .{ .id = "AiHubmix-Phi-4-mini-reasoning" },
    };
    std.mem.sort(Entry, &entries, {}, entryLessThan);
    const want = [_][]const u8{
        "zeta",
        "@cf/meta/llama-3.1-8b-instruct",
        "~anthropic/claude-fable-latest",
        "01-ai/yi-large",
        "AiHubmix-Phi-4-mini-reasoning",
        "deepseek-v4.1-flash",
        "MiniMax-M3.1-Flash",
    };
    for (want, entries) |id, entry| try std.testing.expectEqualStrings(id, entry.id);
}

test "hub lane ids: explicit-only providers list provider-qualified lanes with upstream limits" {
    // `catalog.ts` (hub-port, 2026-11-28): a provider with `fallback: false`
    // never joins a routed chain, so the hub answers it only when a request
    // names the lane ("left out of routed chains (fallback off): ask for
    // gateway-dsv41/dsv41"). Pi lists such a model as `<provider>/<id>`, sends
    // that id, and reads every limit under the provider's own id
    // (`upstreamModel`).
    var input = testInput();
    input.catalog_json =
        \\{"providers":[{"name":"routed","models":["shared"],"models_detailed":[{"id":"shared","context_length":8192,"max_output_tokens":2048}]},{"name":"solo","fallback":false,"default_model":"shared","models":["shared","lonely"],"models_detailed":[{"id":"shared","context_length":77777,"max_output_tokens":7777,"reasoning":true,"reasoning_levels":["high","max"]}]}],"routing":{"provider":"solo"}}
    ;
    input.limits_json =
        \\{"schema_version":1,"fallback":{"context_window":4096,"max_output_tokens":1024,"default_output_tokens":512},"models":[{"provider":"solo","model":"shared","context_window":524288,"max_output_tokens":131072,"default_output_tokens":32768,"reasoning":true,"reasoning_levels":["high","max"]}],"overrides":[]}
    ;
    input.selected_model = "solo/shared";
    input.thinking = "max";
    var lane = try prepare(std.testing.allocator, input);
    defer lane.deinit();
    // The hub is asked for the lane; its limits are the ones recorded for
    // provider `solo`, model `shared`.
    try std.testing.expectEqualStrings("solo/shared", lane.request.model);
    try std.testing.expectEqual(@as(u32, 524288), lane.selected.definition.context_window);
    try std.testing.expectEqualStrings("max", lane.request.wire_thinking.?);
    // `buildModels` order: hub-auto, the default lane, then localeCompare.
    const want = [_][]const u8{ "hub-auto", "solo/shared", "shared", "solo/lonely" };
    try std.testing.expectEqual(want.len, lane.models.len);
    for (want, lane.models) |id, model| try std.testing.expectEqualStrings(id, model.definition.id);

    // The routed `shared` is another model: only `routed` serves it, and that
    // lane has no recorded limit, so the explicit-only lane must not lend it
    // 524288.
    input.selected_model = "shared";
    var routed = try prepare(std.testing.allocator, input);
    defer routed.deinit();
    try std.testing.expectEqualStrings("shared", routed.request.model);
    try std.testing.expectEqual(@as(u32, 4096), routed.selected.definition.context_window);

    // A bare id that only an explicit-only provider serves is not listed.
    input.selected_model = "lonely";
    try std.testing.expectError(error.SelectedModelMissing, prepare(std.testing.allocator, input));

    // `autoBudget`: routing provider `solo` names the lane `solo/shared`, and
    // its entry is found by the provider's own id; without a limits file the
    // entry's own context (77777) bounds the smart route.
    input.limits_json = null;
    input.selected_model = "hub-auto";
    input.thinking = "off";
    var auto = try prepare(std.testing.allocator, input);
    defer auto.deinit();
    try std.testing.expectEqual(@as(u32, 77777), auto.selected.definition.context_window);
}

// B5 (live catalog): the hub's `GET /api/router/providers` as pz reads it.
const test_live =
    \\{"providers":[{"name":"known","has_key":true,"api_base":"http://198.51.100.9:9/v1","key_path":"vault/known","models":["chosen"],"models_detailed":[{"id":"chosen","context_length":12000,"vision_source":"probe"}]},{"name":"hub01","has_key":true,"fallback":false,"default_model":"qwen3.8-27b-nvfp4","models":["qwen4-35b-a3b","retired"],"disabled_models":["retired"],"models_detailed":[{"id":"qwen4-35b-a3b","context_length":524288,"reasoning":true,"tools":true,"vision":false,"reasoning_levels":["none","low","high","max"]}]},{"name":"keyless","has_key":false,"models":["ghost"]}],"count":3,"hidden_providers":[]}
;

fn modelIds(allocator: Allocator, prepared: Prepared) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    for (prepared.models, 0..) |model, i| {
        if (i > 0) try out.append(allocator, ' ');
        try out.appendSlice(allocator, model.definition.id);
    }
    return out.toOwnedSlice(allocator);
}

test "B5-LIVE-MERGE a provider the live catalog lists takes its list from it; the others keep the file's" {
    var input = testInput();
    input.live_json = test_live;
    input.selected_model = "hub01/qwen4-35b-a3b";
    input.thinking = "high";
    var prepared = try prepare(std.testing.allocator, input);
    defer prepared.deinit();
    const ids = try modelIds(std.testing.allocator, prepared);
    defer std.testing.allocator.free(ids);
    // `hub01` has no key problem and `fallback: false`: its models are lanes,
    // its default included; the keyless provider and the disabled id are not
    // listed (the hub serves neither).
    try (@import("ohsnap"){}).snap(@src(),
        \\[]u8
        \\  "hub-auto hub01/qwen3.8-27b-nvfp4 chosen hub01/qwen4-35b-a3b"
    ).expectEqual(ids);
    try std.testing.expectEqualStrings("hub01/qwen4-35b-a3b", prepared.request.model);
    try std.testing.expectEqualStrings("high", prepared.request.wire_thinking.?);
    // `known` is listed live, so its list is the live one; `placeholder` is
    // not, so the file still supplies its lane of `chosen` (B5b), and that
    // lane's tools=false record still holds.
    for (prepared.models) |model| {
        if (std.mem.eql(u8, model.definition.id, "chosen")) try std.testing.expectEqual(@as(?bool, false), model.tools);
    }
}

test "B5B-REPLACE a live provider replaces the file's list for that provider, whole" {
    // The laptop's copy writes hub01's 27B with its provider in front and
    // still lists a retired model; the hub writes hub01 bare. The live list
    // replaces the file's for hub01: no stale lane, no second spelling of
    // the same model. `solo`, which the live catalog does not list, keeps
    // the file's list.
    var input = testInput();
    input.catalog_json =
        \\{"providers":[{"name":"hub01","fallback":false,"default_model":"hub01/qwen3.8-27b-nvfp4","models":["hub01/qwen3.8-27b-nvfp4","hub01/retired"]},{"name":"solo","models":["lonely"]}]}
    ;
    input.live_json =
        \\{"providers":[{"name":"hub01","has_key":true,"fallback":false,"default_model":"qwen3.8-27b-nvfp4","models":["qwen4-35b-a3b"]}]}
    ;
    input.selected_model = "hub01/qwen4-35b-a3b";
    input.thinking = "off";
    var prepared = try prepare(std.testing.allocator, input);
    defer prepared.deinit();
    const ids = try modelIds(std.testing.allocator, prepared);
    defer std.testing.allocator.free(ids);
    try std.testing.expectEqualStrings("hub-auto hub01/qwen3.8-27b-nvfp4 hub01/qwen4-35b-a3b lonely", ids);
    try std.testing.expectEqualStrings("hub01/qwen4-35b-a3b", prepared.request.model);
    // The 27B is the live lane: `hub01/` + the live id, sent to the hub as
    // the hub resolves it.
    input.selected_model = "hub01/qwen3.8-27b-nvfp4";
    var q27 = try prepare(std.testing.allocator, input);
    defer q27.deinit();
    try std.testing.expectEqualStrings("hub01/qwen3.8-27b-nvfp4", q27.request.model);
    // A live provider that has no key lists nothing, and the file's list of
    // it is gone too: the hub cannot serve it.
    input.live_json =
        \\{"providers":[{"name":"solo","has_key":false},{"name":"hub01","has_key":true,"fallback":false,"default_model":"qwen3.8-27b-nvfp4","models":[]}]}
    ;
    input.selected_model = "hub01/qwen3.8-27b-nvfp4";
    var keyless = try prepare(std.testing.allocator, input);
    defer keyless.deinit();
    const keyless_ids = try modelIds(std.testing.allocator, keyless);
    defer std.testing.allocator.free(keyless_ids);
    try std.testing.expectEqualStrings("hub-auto hub01/qwen3.8-27b-nvfp4", keyless_ids);
}

test "B5-LIVE-LIMITS a hub-only lane takes the hub's context; its output comes from a record or the fallback" {
    var input = testInput();
    input.live_json = test_live;
    input.selected_model = "hub01/qwen4-35b-a3b";
    input.thinking = "off";
    var prepared = try prepare(std.testing.allocator, input);
    defer prepared.deinit();
    // The hub's real shape (`handleRouterProviders`): `context_length`, no
    // output limit. No record in the limits file: the live context (524288)
    // stands in for the fallback's 4096; the output is the fallback's and is
    // marked unknown.
    try std.testing.expectEqual(@as(u32, 524288), prepared.selected.definition.context_window);
    try std.testing.expect(prepared.selected.context_known);
    try std.testing.expectEqual(@as(u32, 1024), prepared.selected.definition.max_tokens);
    try std.testing.expect(!prepared.selected.output_known);
    // Not the hub's shape today: a live entry that one day publishes its
    // output and default output is used whole.
    input.live_json =
        \\{"providers":[{"name":"hub01","has_key":true,"fallback":false,"models":["qwen4-35b-a3b"],"models_detailed":[{"id":"qwen4-35b-a3b","context_length":524288,"max_output_tokens":65536,"default_output_tokens":16384}]}]}
    ;
    var full = try prepare(std.testing.allocator, input);
    defer full.deinit();
    try std.testing.expectEqual(@as(u32, 524288), full.selected.definition.context_window);
    try std.testing.expectEqual(@as(u32, 65536), full.selected.definition.max_tokens);
    try std.testing.expectEqual(@as(u32, 16384), full.request.max_tokens);
    try std.testing.expect(full.selected.output_known);
}

test "B5-LIVE-PREFIX a live id is the provider's own upstream id and always takes the prefix" {
    // The hub's live catalog lists what each provider serves upstream. An
    // explicit-only `deepseek` that serves `deepseek/deepseek-chat` is asked
    // for `deepseek/deepseek/deepseek-chat`: the hub splits at the first `/`
    // and finds `deepseek` serving `deepseek/deepseek-chat`. Only the file
    // catalog writes its ids with the provider in front.
    var input = testInput();
    input.catalog_json =
        \\{"providers":[{"name":"deepseek","fallback":false,"default_model":"deepseek/deepseek-chat","models":[]}]}
    ;
    input.thinking = "off";
    // No live catalog covers `deepseek`: the file's self-prefixed id is the
    // stale-copy convention and is sent as written.
    input.selected_model = "deepseek/deepseek-chat";
    var file_only = try prepare(std.testing.allocator, input);
    defer file_only.deinit();
    try std.testing.expectEqualStrings("deepseek/deepseek-chat", file_only.request.model);
    // The live catalog covers it: its list replaces the file's, and its id
    // always takes the prefix.
    input.live_json =
        \\{"providers":[{"name":"deepseek","has_key":true,"fallback":false,"default_model":"deepseek/deepseek-chat","models":[]}]}
    ;
    input.selected_model = "deepseek/deepseek/deepseek-chat";
    var prepared = try prepare(std.testing.allocator, input);
    defer prepared.deinit();
    try std.testing.expectEqualStrings("deepseek/deepseek/deepseek-chat", prepared.request.model);
    const ids = try modelIds(std.testing.allocator, prepared);
    defer std.testing.allocator.free(ids);
    try std.testing.expectEqualStrings("hub-auto deepseek/deepseek/deepseek-chat", ids);
    input.selected_model = "deepseek/deepseek-chat";
    try std.testing.expectError(error.SelectedModelMissing, prepare(std.testing.allocator, input));
}

test "B5-NO-DOUBLE an id that already names its lane is not prefixed again, and keeps its limits" {
    // Pi's catalog copy of `hub01` (hub-port config/providers.json) wrote
    // the 27B as `hub01/qwen3.8-27b-nvfp4`, and its limits override under
    // that spelling. The hub resolves `hub01/<rest>` to hub01 serving
    // `<rest>`, so `hub01/hub01/...` names nothing it serves.
    var input = testInput();
    input.catalog_json =
        \\{"providers":[{"name":"hub01","fallback":false,"default_model":"hub01/q27","available_models":["hub01/q27","q4"],"models_detailed":[{"id":"hub01/q27","context_length":131072}]}]}
    ;
    input.limits_json =
        \\{"schema_version":1,"fallback":{"context_window":4096,"max_output_tokens":1024,"default_output_tokens":1024},"models":[],"overrides":[{"provider":"hub01","model":"hub01/q27","context_window":131072,"max_output_tokens":16384,"default_output_tokens":16384}]}
    ;
    input.selected_model = "hub01/q27";
    input.thinking = "off";
    var file_only = try prepare(std.testing.allocator, input);
    defer file_only.deinit();
    const ids = try modelIds(std.testing.allocator, file_only);
    defer std.testing.allocator.free(ids);
    try (@import("ohsnap"){}).snap(@src(),
        \\[]u8
        \\  "hub-auto hub01/q27 hub01/q4"
    ).expectEqual(ids);
    try std.testing.expectEqualStrings("hub01/q27", file_only.request.model);
    try std.testing.expectEqual(@as(u32, 16384), file_only.selected.definition.max_tokens);
    try std.testing.expectEqual(@as(u32, 16384), file_only.request.max_tokens);
    // The hub publishes the same lane with its own bare id: one entry, the
    // live one, and the override written as `hub01/q27` still reaches it.
    input.live_json =
        \\{"providers":[{"name":"hub01","has_key":true,"fallback":false,"default_model":"q27","models":["q4"]}]}
    ;
    var merged = try prepare(std.testing.allocator, input);
    defer merged.deinit();
    const merged_ids = try modelIds(std.testing.allocator, merged);
    defer std.testing.allocator.free(merged_ids);
    try (@import("ohsnap"){}).snap(@src(),
        \\[]u8
        \\  "hub-auto hub01/q27 hub01/q4"
    ).expectEqual(merged_ids);
    try std.testing.expectEqualStrings("hub01/q27", merged.request.model);
    try std.testing.expectEqual(@as(u32, 131072), merged.selected.definition.context_window);
    try std.testing.expectEqual(@as(u32, 16384), merged.selected.definition.max_tokens);
}

test "B5-LIVE-INVALID a live document that is not a catalog is refused by its own name" {
    var input = testInput();
    for ([_][]const u8{ "[1]", "{\"providers\":[{\"name\":3}]}", "{\"count\":2}", "not json" }) |bytes| {
        input.live_json = bytes;
        try std.testing.expectError(error.InvalidLiveCatalog, prepare(std.testing.allocator, input));
        try std.testing.expectError(error.InvalidLiveCatalog, reduceLive(std.testing.allocator, bytes));
    }
    try std.testing.expectError(error.EmptyLiveCatalog, reduceLive(std.testing.allocator, "{\"providers\":[{\"name\":\"k\",\"has_key\":false,\"models\":[\"x\"]}]}"));
}

test "B5-REDUCE the cached live catalog keeps only what pz reads" {
    var live = try reduceLive(std.testing.allocator, test_live);
    defer live.deinit(std.testing.allocator);
    // Three models: chosen, hub01/qwen4-35b-a3b and hub01's default lane.
    try std.testing.expectEqual(@as(usize, 3), live.models);
    try (@import("ohsnap"){}).snap(@src(),
        \\[]u8
        \\  "{"providers":[{"name":"known","has_key":true,"models":["chosen"],"models_detailed":[{"id":"chosen","context_length":12000}]},{"name":"hub01","has_key":true,"fallback":false,"default_model":"qwen3.8-27b-nvfp4","models":["qwen4-35b-a3b","retired"],"disabled_models":["retired"],"models_detailed":[{"id":"qwen4-35b-a3b","context_length":524288,"reasoning":true,"vision":false,"tools":true,"reasoning_levels":["none","low","high","max"]}]},{"name":"keyless","has_key":false}]}"
    ).expectEqual(live.json);
    // Read back as `live_json`, the reduced document lists what the full one did.
    var input = testInput();
    input.live_json = live.json;
    input.selected_model = "hub01/qwen4-35b-a3b";
    input.thinking = "off";
    var prepared = try prepare(std.testing.allocator, input);
    defer prepared.deinit();
    try std.testing.expectEqual(@as(u32, 524288), prepared.selected.definition.context_window);
}

fn liveAllocationCase(allocator: Allocator) anyerror!void {
    var live = try reduceLive(allocator, test_live);
    defer live.deinit(allocator);
    var input = testInput();
    input.live_json = live.json;
    input.selected_model = "hub01/qwen4-35b-a3b";
    var prepared = try prepare(allocator, input);
    defer prepared.deinit();
}
test "B5-LIVE-ALLOC every allocation failure of the live merge and its reduction cleans up" {
    try std.testing.checkAllAllocationFailures(std.testing.allocator, liveAllocationCase, .{});
}

const HostileAt = enum { models, detailed, unknown };
/// A live catalog whose `p` provider nests `depth` arrays at `where`.
fn hostileLive(allocator: Allocator, where: HostileAt, depth: usize) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    try out.appendSlice(allocator, "{\"providers\":[{\"name\":\"p\",\"has_key\":true,");
    switch (where) {
        .models => try out.appendSlice(allocator, "\"models\":[\"m\","),
        .detailed => try out.appendSlice(allocator, "\"models\":[\"m\"],\"models_detailed\":[{\"id\":\"m\",\"probe\":"),
        .unknown => try out.appendSlice(allocator, "\"models\":[\"m\"],\"health\":"),
    }
    try out.appendNTimes(allocator, '[', depth);
    try out.appendNTimes(allocator, ']', depth);
    switch (where) {
        .models => try out.appendSlice(allocator, "]}]}"),
        .detailed => try out.appendSlice(allocator, "}]}]}"),
        .unknown => try out.appendSlice(allocator, "}]}"),
    }
    return out.toOwnedSlice(allocator);
}

test "B5B-HOSTILE a live answer nested 300 or 100k deep is refused, never a crash" {
    // `"models":["m",[[[...]]]]` used to pass the parse, survive the
    // reduction as an arbitrary value, and reach the writer, whose 256-deep
    // assertion aborted pz (a deeper value overflowed the stack in a release
    // build). The live document is refused by its depth before it is parsed.
    const alloc = std.testing.allocator;
    for ([_]usize{ 300, 100_000 }) |depth| {
        for ([_]HostileAt{ .models, .detailed, .unknown }) |where| {
            const bytes = try hostileLive(alloc, where, depth);
            defer alloc.free(bytes);
            try std.testing.expectError(error.InvalidLiveCatalog, reduceLive(alloc, bytes));
            var input = testInput();
            input.live_json = bytes;
            try std.testing.expectError(error.InvalidLiveCatalog, prepare(alloc, input));
        }
    }
    // std.json's parse itself is iterative: a 100k-deep file catalog parses
    // without exhausting the stack, and the catalog reader skips the value.
    const deep = try hostileLive(alloc, .models, 100_000);
    defer alloc.free(deep);
    var scratch = std.heap.ArenaAllocator.init(alloc);
    defer scratch.deinit();
    const doc = try parseDocument(scratch.allocator(), deep, error.InvalidCatalog);
    const entries = try parseEntries(scratch.allocator(), scratch.allocator(), doc, true, false);
    try std.testing.expectEqual(@as(usize, 1), entries.len);
}

test "B5B-TYPED the reduced catalog keeps typed known fields only" {
    // Within the depth bound, anything that is not a known scalar or a
    // string is dropped: nothing of the hub's document but strings, numbers
    // and booleans reaches the cache.
    const alloc = std.testing.allocator;
    var live = try reduceLive(alloc,
        \\{"providers":[{"name":"p","has_key":true,"models":["m",[["x"]],{"a":{"b":1}},7],"health":{"a":[[[1]]]},"default_model":["no"],"models_detailed":[{"id":"m","context_length":1000,"probe":{"x":[[1]]},"reasoning_levels":["high",["max"]],"tools":"yes"},{"id":["q"]}]}],"extra":[[[[1]]]]}
    );
    defer live.deinit(alloc);
    try std.testing.expectEqualStrings(
        \\{"providers":[{"name":"p","has_key":true,"models":["m"],"models_detailed":[{"id":"m","context_length":1000,"reasoning_levels":["high"]}]}]}
    , live.json);
}

test "hub real profile: prepare clamps the thinking level the way Pi's clampThinkingLevel does" {
    // pi-ai `models.js` `clampThinkingLevel`: the level itself when the model
    // offers it, else the nearest one above, else the nearest one below.
    // `chosen` offers high and max (its `reasoning_levels`).
    for ([_][2][]const u8{ .{ "xhigh", "max" }, .{ "medium", "high" }, .{ "minimal", "high" }, .{ "high", "high" }, .{ "max", "max" } }) |case| {
        var input = testInput();
        input.thinking = case[0];
        var prepared = try prepare(std.testing.allocator, input);
        defer prepared.deinit();
        try std.testing.expectEqualStrings(case[1], prepared.request.thinking);
        try std.testing.expectEqualStrings(case[1], prepared.request.wire_thinking.?);
    }
    // A model without reasoning runs with thinking off.
    var input = testInput();
    input.catalog_json =
        \\{"providers":[{"name":"plain","models":["flat"],"models_detailed":[{"id":"flat","context_length":9000,"max_output_tokens":1500}]}]}
    ;
    input.selected_model = "flat";
    input.thinking = "xhigh";
    var flat = try prepare(std.testing.allocator, input);
    defer flat.deinit();
    try std.testing.expectEqualStrings("off", flat.request.thinking);
    try std.testing.expect(flat.request.wire_thinking == null);
}

test "hub limit index retains first matches, table boundaries and exact provider and model names" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const ar = arena.allocator();
    const limits = try parseLimits(ar,
        \\{"schema_version":1,"models":[{"provider":"a/b","model":"c","context":11},{"provider":"a/b","model":"c","context":12},{"provider":"a","model":"b/c","context":13},{"provider":"A","model":"b/c","context":14},{"provider":"a","context":21}],
        \\"overrides":[{"provider":"a","model":"*","context":15},{"provider":"a","model":"b/c","context":16}],
        \\"provider_defaults":[{"provider":"a","model":"ignored","context":17},{"provider":"a","context":18}],
        \\"documentation":[{"provider":"a","model":"b/c","context":19}],"fallback":{"context":20}}
    );
    const cases = [_]struct { table: LimitTable, provider: []const u8, id: []const u8, context: u32 }{
        .{ .table = .models, .provider = "a/b", .id = "c", .context = 11 },
        .{ .table = .models, .provider = "a", .id = "b/c", .context = 13 },
        .{ .table = .models, .provider = "A", .id = "b/c", .context = 14 },
        .{ .table = .overrides, .provider = "a", .id = "*", .context = 15 },
        .{ .table = .overrides, .provider = "a", .id = "b/c", .context = 16 },
        .{ .table = .provider_defaults, .provider = "a", .id = "", .context = 17 },
        .{ .table = .documentation, .provider = "a", .id = "b/c", .context = 19 },
    };
    for (cases) |case| try std.testing.expectEqual(case.context, recNumber(record(&limits, case.table, case.provider, case.id), "context").?);
    try std.testing.expect(record(&limits, .models, "a", "") == null);
    try std.testing.expectEqual(@as(u32, 20), recNumber(limits.fallback, "context").?);
}
