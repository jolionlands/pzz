//! MCP (Model Context Protocol) server configuration parsing.
//!
//! Pure and std-only: no I/O, no environment access. The input is a JSON byte
//! slice holding a single object that maps server names to their definitions:
//!
//! ```json
//! {
//!   "filesystem": {
//!     "command": "pz-mcp-fs",
//!     "args": ["--root", "."],
//!     "env": ["API_KEY"],
//!     "cwd": "K:\\work",
//!     "timeout_ms": 30000,
//!     "enabled": true
//!   }
//! }
//! ```
//!
//! `command` is required and must be non-empty, unless the definition names a
//! `url` instead: a server is reached either by running a command (stdio) or
//! by posting to a URL (HTTP). Exactly one of the two must be given.
//!
//! ```json
//! {
//!   "hub": {
//!     "url": "http://198.51.100.35:8280/mcp",
//!     "token_file": "/run/secrets/hub_mcp_token"
//!   }
//! }
//! ```
//!
//! `args` is an optional array of strings. `env` is either an array of
//! names, whose values are resolved by the caller at spawn time, or a map of
//! names to values, whose values the definition carries itself.
//! `cwd`, `timeout_ms` and `enabled` are optional. `token_file` names a file
//! that holds the bearer token of an HTTP server, `token_env` names an
//! environment variable that holds it; at most one of the two is given, and
//! only an HTTP server may name one.
//!
//! The live per-server files also carry `platforms`, `hosts`, `tags` and
//! `disabled`: a server that names platforms or hosts applies only there,
//! `disabled` takes a server out of the run, and `tags` are labels for the
//! operator.
//!
//! Fail closed: unknown keys, duplicate keys (including duplicate server
//! names), empty commands, non-string args/env entries, and timeouts outside
//! [min_timeout_ms, max_timeout_ms] are all explicit errors.
//!
//! ## Pi's shape
//!
//! Pi writes the same servers in the `mcpServers` shape every other MCP
//! client uses, so an existing configuration can be copied over:
//!
//! ```json
//! {
//!   "mcpServers": {
//!     "filesystem": { "command": "npx", "args": ["-y", "@modelcontextprotocol/server-filesystem", "."] },
//!     "docs": { "url": "https://example.com/mcp", "headers": { "Authorization": "Bearer ${DOCS_TOKEN}" } }
//!   }
//! }
//! ```
//!
//! `parseDocument` reads that shape as well as pz's own `servers` shape.
//! The keys Pi writes are `command`/`args`/`env`/`cwd` for a stdio server
//! and `url`/`headers`/`oauth`/`auth` for an HTTP one, plus `type`,
//! `enabled`, `exposure`, `toolExposure`, `description` and `timeout`. The
//! document-level `autoEnableCodemode` switch is read as well.
//!
//! Pi reports every problem it finds in a configuration and keeps the
//! servers that are fine. `parseDocument` does the same: a broken entry is
//! named in `Config.diagnostics` and skipped, and the other entries are
//! loaded. `parse` stays strict and fails on the first problem it finds.

const std = @import("std");
const builtin = @import("builtin");

/// Smallest accepted tool-call timeout: 1 ms (0 would disable the timeout).
pub const min_timeout_ms: u64 = 1;
/// Largest accepted tool-call timeout: ten minutes.
pub const max_timeout_ms: u64 = 600_000;
/// Timeout applied when a server definition omits `timeout_ms`.
pub const default_timeout_ms: u64 = 30_000;

/// Length in bytes of the TrustRecord identity digest (SHA-256).
pub const identity_hash_len: usize = std.crypto.hash.sha2.Sha256.digest_length;

/// How much of a server's tool surface reaches the model. Pi's four
/// exposure modes, in Pi's order.
pub const Exposure = enum {
    /// The tools are only callable from codemode scripts; they are not
    /// declared to the model.
    codemode,
    /// The tools are declared to the model once `tool_search` loads them.
    deferred,
    /// The tools are declared to the model like built-in tools.
    direct,
    /// The tools are unreachable.
    hidden,

    /// The name a configuration spells this exposure with.
    pub fn name(self: Exposure) []const u8 {
        return switch (self) {
            .codemode => "codemode",
            .deferred => "deferred",
            .direct => "direct",
            .hidden => "hidden",
        };
    }

    /// The exposure a configuration string names. Pi's older name
    /// `codemode-deferred` is read as `codemode`, the way Pi reads it.
    pub fn parse(text: []const u8) ?Exposure {
        if (std.mem.eql(u8, text, "codemode-deferred")) return .codemode;
        if (std.mem.eql(u8, text, "codemode")) return .codemode;
        if (std.mem.eql(u8, text, "deferred")) return .deferred;
        if (std.mem.eql(u8, text, "direct")) return .direct;
        if (std.mem.eql(u8, text, "hidden")) return .hidden;
        return null;
    }
};

/// The exposure of one tool of a server. `pattern` is a tool name or a
/// pattern with `*` in it, which matches any characters.
pub const ToolExposure = struct {
    pattern: []const u8,
    exposure: Exposure,
};

/// The transport a server definition names with `type`.
pub const Transport = enum {
    /// The server runs as a child process speaking JSON-RPC over stdio.
    stdio,
    /// The server is reached over streamable HTTP.
    http,
    /// The server is reached over streamable HTTP. Pi spells this
    /// `streamable-http`.
    streamable_http,
};

/// One HTTP header an MCP server is called with.
pub const Header = struct {
    name: []const u8,
    value: []const u8,
};

/// The OAuth settings of an HTTP server: Pi's `oauth` object.
pub const OAuth = struct {
    client_id: ?[]const u8 = null,
    client_secret: ?[]const u8 = null,
    scope: ?[]const u8 = null,
    client_name: ?[]const u8 = null,
    callback_port: ?u16 = null,
    callback_url: ?[]const u8 = null,
    client_registration: ?[]const u8 = null,
    auth_server_metadata_url: ?[]const u8 = null,
};

/// The credential an HTTP server is reached with: the token of a `/login`
/// provider.
pub const Auth = struct {
    provider: []const u8,
};

/// What kind of problem a diagnostic names.
pub const DiagnosticKind = enum {
    /// A key inside a server entry that pz does not know.
    unknown_field,
    /// A value of the wrong type, or out of range.
    invalid_value,
    /// A document-level setting with the wrong type.
    invalid_document_value,
    /// A server entry that names no transport and no server to override.
    orphan_override,
    /// Two settings that cannot both be there.
    conflicting_keys,
};

/// One problem the configuration parser found.
///
/// Pi reports every problem it finds in a configuration and keeps the
/// servers that are fine. pz does the same and names the server and the
/// key the problem is about.
pub const Diagnostic = struct {
    /// What kind of problem this is.
    kind: DiagnosticKind,
    /// The server the problem is about. Empty for a document-level
    /// problem.
    server: []const u8 = "",
    /// The key the problem is about. Empty when no single key did.
    field: []const u8 = "",
    /// What is wrong, in Pi's words. The server name and the key are not
    /// part of it: `renderDiagnostic` puts them in.
    text: []const u8 = "",
};

/// The diagnostic as it is reported: `server "fs": unknown field "bogus"`.
/// The text is written into `buf`; the returned slice is the part of `buf`
/// that was used. A text that does not fit is cut off.
pub fn renderDiagnostic(diag: Diagnostic, buf: []u8) []const u8 {
    var used: usize = 0;
    if (diag.server.len != 0) {
        const head = std.fmt.bufPrint(buf[used..], "server \"{s}\": ", .{diag.server}) catch return buf[0..used];
        used += head.len;
    }
    const body = std.fmt.bufPrint(buf[used..], "{s}", .{diag.text}) catch return buf[0..used];
    used += body.len;
    if (diag.kind == .unknown_field and diag.field.len != 0) {
        const tail = std.fmt.bufPrint(buf[used..], " \"{s}\"", .{diag.field}) catch return buf[0..used];
        used += tail.len;
    }
    return buf[0..used];
}

pub const ParseError = std.json.ParseError(std.json.Scanner) || error{
    /// The root of the document is not a JSON object.
    ExpectedRootObject,
    /// A server name is the empty string.
    EmptyServerName,
    /// A server definition is not a JSON object.
    ExpectedServerObject,
    /// A key inside a server definition is not one of the known fields.
    UnknownField,
    /// A server definition names neither a command nor a URL.
    MissingTransport,
    /// A server definition names both a command and a URL.
    ConflictingTransport,
    /// A server definition has an empty `command` string.
    EmptyCommand,
    /// A server definition has an empty `url` string.
    EmptyUrl,
    /// A server definition has an empty `url_env` variable name.
    EmptyUrlSource,
    /// A server definition has an empty token file path or token variable name.
    EmptyTokenSource,
    /// A server definition names both a token file and a token variable.
    ConflictingTokenSource,
    /// A token source is named for a server that has no `url`.
    TokenSourceWithoutUrl,
    /// A field only a stdio server can have was given to an HTTP server.
    FieldNotAllowedForUrl,
    /// A field only an HTTP server can have was given to a stdio server.
    FieldNotAllowedForCommand,
    /// A tool name in `tools` or `exclude_tools` is the empty string.
    EmptyToolName,
    /// A field that must hold a string holds something else.
    ExpectedString,
    /// `args` or `env` is not a JSON array.
    ExpectedStringArray,
    /// An element of `args` is not a string.
    NonStringArg,
    /// An element of `env` is not a string.
    NonStringEnvName,
    /// A value in the `env` map is not a string.
    NonStringEnvValue,
    /// `env` is neither a list of names nor a map of names to values.
    ExpectedEnvArrayOrObject,
    /// An element of `env` is the empty string (not a usable variable name).
    EmptyEnvName,
    /// `timeout_ms` is not a JSON integer.
    ExpectedInteger,
    /// `timeout_ms` is an integer outside [min_timeout_ms, max_timeout_ms].
    TimeoutOutOfRange,
    /// `enabled` is not a JSON boolean.
    ExpectedBool,
    /// The `servers` key of a document does not hold an object.
    ExpectedServersObject,
    /// A single-server document has no `name`.
    MissingServerName,
    /// A server name contains the namespace separator, which would make the
    /// namespaced tool name ambiguous.
    InvalidServerName,
    /// `exposure` is not one of Pi's four exposure names.
    ExpectedExposure,
    /// `toolExposure` does not map tool names to exposures.
    ExpectedToolExposure,
    /// `type` is not a string.
    ExpectedTransport,
    /// `type` is a transport pz does not know.
    UnknownTransport,
    /// `type` is Pi's legacy `sse`, which pz does not support.
    LegacySseTransport,
    /// `headers` does not map names to strings.
    ExpectedHeaderMap,
    /// `oauth` is not an object, or one of its fields has the wrong type.
    ExpectedOAuthObject,
    /// `auth` is not an object.
    ExpectedAuthObject,
    /// `auth` does not name a provider.
    ExpectedAuthProvider,
    /// `auth` names a provider but the server is not reached over a
    /// secure URL.
    InvalidAuthUrl,
};

/// One environment variable a server is given, with its value. The live
/// per-server files carry these as a map of name to value.
pub const EnvVar = struct {
    name: []const u8,
    value: []const u8,
};

/// One MCP server definition. All slices borrow memory owned by `Config`;
/// they stay valid until `Config.deinit()`.
pub const ServerConfig = struct {
    name: []const u8,
    /// Command to run for a stdio server. Empty for an HTTP server.
    command: []const u8,
    /// Endpoint of an HTTP server. Null for a stdio server.
    url: ?[]const u8 = null,
    /// Base URL the MCP endpoint is derived from. Null for a stdio server
    /// and for a server that names its endpoint outright.
    url_base: ?[]const u8 = null,
    /// Name of the environment variable that holds the endpoint. It
    /// overrides `url` and `url_base`.
    url_env: ?[]const u8 = null,
    /// File that holds the bearer token of an HTTP server.
    token_file: ?[]const u8 = null,
    /// Name of the environment variable that holds the bearer token.
    token_env: ?[]const u8 = null,
    /// Name of the environment variable that holds the request timeout in
    /// milliseconds. It overrides `timeout_ms`.
    timeout_env: ?[]const u8 = null,
    /// The arguments the command is run with.
    args: []const []const u8 = &.{},
    /// Names of environment variables whose values come from the parent
    /// environment. The server is started with the whole parent
    /// environment anyway (Pi's rule, `pi-mcp/dist/transports/stdio.js:75`),
    /// so naming a variable does not narrow what the server sees.
    env_names: []const []const u8 = &.{},
    /// Environment variables whose values the definition carries itself.
    env_values: []const EnvVar = &.{},
    /// The platforms the server applies to ("windows", "darwin", "linux").
    /// Empty means every platform.
    platforms: []const []const u8 = &.{},
    /// The hosts the server applies to. Empty means every host.
    hosts: []const []const u8 = &.{},
    /// Free-form labels for the operator. Accepted and ignored.
    tags: []const []const u8 = &.{},
    /// The tools of this server that are published. Empty means every tool
    /// the server advertises, except the ones in `exclude_tools`.
    tools: []const []const u8 = &.{},
    /// The tools of this server that are published, by pattern with `*` in
    /// it. Empty means no pattern limit.
    ///
    /// This is an internal field, not a configuration key: Pi's own
    /// `mcp.json` has no pattern allow-list, and no document sets it. The
    /// BMCP route of the owner's local Pi extensions sets it
    /// (`src/app/bmcp_route.zig`), because `reddit.ts` publishes only the
    /// `reddit_*` tools of `bmcp-social`, which also advertises the HN tools
    /// that `hn.ts` covers.
    tool_patterns: []const []const u8 = &.{},
    /// True when the server stands in for code the owner installed instead
    /// of for a definition in an `mcp.json`. Its tools run with no approval:
    /// the approval store is not consulted, no gate is asked, nothing is
    /// refused and nothing is pinned.
    ///
    /// This is an internal field too, and it is set in two places: the BMCP
    /// route (`src/app/bmcp_route.zig`), for the server that replaces an
    /// extension the Pi profile loads, and the P09-WIRE Hub route
    /// (`src/app/runtime.zig`), for the hub `provider-hub.ts` reaches by
    /// itself. Both stand in for code Pi runs in-process. Pi registers such
    /// tools with `pi.registerTool` and executes them directly, so no
    /// approval exists in Pi to carry over. The profile's own server of the
    /// name wins the row before a route creates one, and a document cannot
    /// set this field (an unknown key is an error), so a server `mcp.json`
    /// configures keeps pz's normal per-tool approval.
    preapproved: bool = false,
    /// The tools of this server that are not published.
    exclude_tools: []const []const u8 = &.{},
    cwd: ?[]const u8 = null,
    timeout_ms: u64 = default_timeout_ms,
    enabled: bool = true,
    /// True when the definition came from a project location (under
    /// `<cwd>/.pi`). A project server is never taken on trust: it asks
    /// every time.
    project_scoped: bool = false,
    /// Set by discovery for user-profile extensions. JSON cannot opt an arbitrary command into host sharing.
    profile_extension: bool = false,
    /// Selected internally after discovery. The trust and pin stores still see the configured stdio command.
    shared_executable: ?[]const u8 = null,
    /// The transport the definition names with `type`. Null when the
    /// definition does not name one, which is the usual case: the
    /// transport follows from `command` or `url`.
    transport: ?Transport = null,
    /// How much of this server's tool surface reaches the model. Pi's
    /// default is `codemode`: the tools are not declared to the model.
    exposure: Exposure = .codemode,
    /// The exposures of single tools, which override `exposure`. The key
    /// is a tool name or a pattern with `*` in it.
    tool_exposures: []const ToolExposure = &.{},
    /// True when the entry names `exposure` itself.
    exposure_named: bool = false,
    /// True when the entry names `toolExposure` itself.
    tool_exposures_named: bool = false,
    /// True when the entry names `enabled` itself.
    enabled_named: bool = false,
    /// The headers an HTTP server is called with. pz reads them but does
    /// not send them yet.
    headers: []const Header = &.{},
    /// The OAuth settings of an HTTP server.
    oauth: ?OAuth = null,
    /// The credential an HTTP server is reached with.
    auth: ?Auth = null,
    /// One line about the server, for the prompt that names the servers.
    description: ?[]const u8 = null,
    /// True when the entry names no transport: it only switches a server
    /// that is defined elsewhere. Pi's project `mcp.json` uses this to
    /// turn a global server off.
    override: bool = false,

    /// True when the server is reached over HTTP rather than by running a
    /// command.
    pub fn isHttp(self: ServerConfig) bool {
        return self.url != null;
    }
};

/// The exposure one tool of a server has: the tool's own `toolExposure`
/// entry (an exact name first, then a pattern with `*`), else the
/// server's own exposure. Pi's `getMcpToolExposure`.
pub fn exposureFor(server: ServerConfig, tool: []const u8) Exposure {
    for (server.tool_exposures) |entry| {
        if (std.mem.indexOf(u8, entry.pattern, "*") == null and std.mem.eql(u8, entry.pattern, tool)) {
            return entry.exposure;
        }
    }
    for (server.tool_exposures) |entry| {
        if (std.mem.indexOf(u8, entry.pattern, "*") != null and wildcardMatch(entry.pattern, tool)) {
            return entry.exposure;
        }
    }
    return server.exposure;
}

/// Whether a tool name matches a pattern in which `*` stands for any
/// characters. The pattern has to match the whole name.
pub fn wildcardMatch(pattern: []const u8, name: []const u8) bool {
    var p: usize = 0;
    var n: usize = 0;
    var star: ?usize = null;
    var back: usize = 0;
    while (n < name.len) {
        if (p < pattern.len and pattern[p] == '*') {
            star = p;
            p += 1;
            back = n;
        } else if (p < pattern.len and pattern[p] == name[n]) {
            p += 1;
            n += 1;
        } else if (star) |at| {
            p = at + 1;
            back += 1;
            n = back;
        } else {
            return false;
        }
    }
    while (p < pattern.len and pattern[p] == '*') p += 1;
    return p == pattern.len;
}

/// Trust anchor for the per-tool approval gate: the stable identity of one
/// MCP server, namely its name plus the SHA-256 of its identity string (its
/// command for a stdio server, its URL for an HTTP server).
/// Pure value type; computing it performs no I/O. `name` borrows the memory
/// of the `ServerConfig` it was built from.
pub const TrustRecord = struct {
    name: []const u8,
    identity_hash: [identity_hash_len]u8,

    pub fn eql(a: TrustRecord, b: TrustRecord) bool {
        return std.mem.eql(u8, a.name, b.name) and
            std.mem.eql(u8, &a.identity_hash, &b.identity_hash);
    }
};

/// The string that identifies a server for the approval store: its command
/// for a stdio server, its URL for an HTTP server. A server whose identity
/// string changes loses every approval it had.
pub fn identityString(server: ServerConfig) []const u8 {
    return server.url orelse server.url_base orelse server.command;
}

/// The separator between the server name and the tool name in a pin key.
/// A server name may not contain it, so the key can always be split back.
pub const pin_key_separator = "/";

/// The MCP endpoint of a server whose base URL is given.
///
/// The base URL is normalised to end in `/v1`, and the endpoint is that URL
/// with the `/v1` replaced by `/mcp`. This is the rule the Hub service
/// uses: its base is `http://host:port/v1` and its MCP endpoint is
/// `http://host:port/mcp`.
///
/// The returned bytes belong to the caller.
pub fn deriveEndpoint(alloc: std.mem.Allocator, base: []const u8) ![]u8 {
    const trimmed = std.mem.trimEnd(u8, base, "/");
    if (trimmed.len == 0) return error.EmptyUrl;
    var with_v1: []const u8 = trimmed;
    var owned: ?[]u8 = null;
    defer if (owned) |o| alloc.free(o);
    if (!std.mem.endsWith(u8, with_v1, "/v1")) {
        owned = try std.fmt.allocPrint(alloc, "{s}/v1", .{with_v1});
        with_v1 = owned.?;
    }
    return try std.fmt.allocPrint(alloc, "{s}/mcp", .{with_v1[0 .. with_v1.len - "/v1".len]});
}

/// True when the tool of that server is published.
///
/// `tools` is an allowlist: when it is not empty, only the tools it names
/// are published. `tool_patterns` is an allowlist of patterns with `*` in
/// it, which the BMCP route uses to publish `reddit_*` but not the HN tools
/// of the same server. `exclude_tools` is a denylist, and it wins over both
/// allowlists. A server that names none of them publishes every tool it
/// advertises.
pub fn toolAllowed(server: ServerConfig, tool: []const u8) bool {
    for (server.exclude_tools) |t| {
        if (std.mem.eql(u8, t, tool)) return false;
    }
    if (server.tools.len == 0 and server.tool_patterns.len == 0) return true;
    for (server.tools) |t| {
        if (std.mem.eql(u8, t, tool)) return true;
    }
    for (server.tool_patterns) |pattern| {
        if (wildcardMatch(pattern, tool)) return true;
    }
    return false;
}

/// The name of the platform pz runs on, in the spelling the server
/// definitions use.
pub fn platformName() []const u8 {
    return switch (builtin.os.tag) {
        .windows => "windows",
        .macos => "darwin",
        .linux => "linux",
        else => "other",
    };
}

/// True when the definition applies to this platform and this host.
///
/// A definition that names no platform and no host applies everywhere. A
/// definition that names them applies only there: a server that belongs to
/// another machine is not started here.
pub fn appliesHere(server: ServerConfig, host_name: ?[]const u8) bool {
    if (server.platforms.len != 0) {
        const here = platformName();
        var found = false;
        for (server.platforms) |p| {
            if (std.ascii.eqlIgnoreCase(p, here)) found = true;
        }
        if (!found) return false;
    }
    if (server.hosts.len != 0) {
        const here = host_name orelse return false;
        var found = false;
        for (server.hosts) |h| {
            if (std.ascii.eqlIgnoreCase(h, here)) found = true;
        }
        if (!found) return false;
    }
    return true;
}

/// Compute the trust record for a parsed server definition.
pub fn trustRecord(server: ServerConfig) TrustRecord {
    var rec: TrustRecord = .{ .name = server.name, .identity_hash = undefined };
    std.crypto.hash.sha2.Sha256.hash(identityString(server), &rec.identity_hash, .{});
    return rec;
}

/// A parsed MCP configuration. Owns every byte reachable from `servers`.
pub const Config = struct {
    parsed: std.json.Parsed(std.json.Value),
    servers: []const ServerConfig,
    /// Pi's document-level switch: whether a server with `codemode`
    /// exposure activates the codemode tool. True unless the document
    /// says otherwise.
    auto_enable_codemode: bool = true,
    /// Whether the document names `autoEnableCodemode` itself. Pi keeps
    /// the last document that does (`extensions/mcp/config.js:61-64`), so
    /// a merge has to be able to tell "true" from "not said".
    auto_enable_codemode_named: bool = false,
    /// Every problem the parser found. The servers that are fine are
    /// still there; the broken ones are named here.
    diagnostics: []const Diagnostic = &.{},

    pub fn deinit(self: *Config) void {
        self.parsed.deinit();
    }

    /// Look up a server definition by name, preserving definition order.
    pub fn find(self: *const Config, name: []const u8) ?ServerConfig {
        for (self.servers) |server| {
            if (std.mem.eql(u8, server.name, name)) return server;
        }
        return null;
    }
};

/// Parse MCP server definitions from a JSON byte slice. The returned Config
/// owns all memory derived from `json_bytes`, which may be reused or freed
/// once parse returns. Call `Config.deinit()` when done.
///
/// The document must be a map from server name to server definition.
pub fn parse(alloc: std.mem.Allocator, json_bytes: []const u8) ParseError!Config {
    var parsed = try std.json.parseFromSlice(std.json.Value, alloc, json_bytes, .{
        // Strings/arrays are copied into the parsed arena, so the result does
        // not alias `json_bytes`. duplicate_field_behavior defaults to
        // .@"error", which makes duplicate keys fail closed as
        // error.DuplicateField (this also covers duplicate server names).
        .allocate = .alloc_always,
    });
    errdefer parsed.deinit();

    const root = parsed.value;
    if (root != .object) return error.ExpectedRootObject;

    return parseNameMap(parsed, root.object);
}

/// Parse a server registry in any of the four shapes pz accepts:
///
/// 1. A map from server name to server definition:
///    `{"fs": {"command": "..."}}`
/// 2. A single server definition with its name inside:
///    `{"name": "fs", "command": "..."}`
/// 3. A wrapper around shape 1:
///    `{"servers": {"fs": {"command": "..."}}}`
/// 4. Pi's shape, which is shape 3 with Pi's key:
///    `{"mcpServers": {"fs": {"command": "..."}}}`
///
/// Shape 2 is the per-server `mcp.json` file layout; shape 3 is the
/// single-file layout. Shape 1 stays the shape `parse` requires.
///
/// `default_name` names a server that does not carry a name of its own.
/// It is used by the per-server file layout, where the directory the file
/// lives in names the server. Null means a nameless server is an error.
///
/// Keys that start with `_` are annotations, not configuration: they are
/// ignored wherever they appear.
///
/// Pi reports every problem it finds in a configuration and keeps the
/// servers that are fine. This parser does the same: an entry that does
/// not parse is named in `Config.diagnostics` and skipped, and the other
/// entries are loaded. Only a document that is not an object at all, or
/// whose server map is not an object, is an error.
pub fn parseDocument(
    alloc: std.mem.Allocator,
    json_bytes: []const u8,
    default_name: ?[]const u8,
) ParseError!Config {
    var parsed = try std.json.parseFromSlice(std.json.Value, alloc, json_bytes, .{
        .allocate = .alloc_always,
    });
    errdefer parsed.deinit();

    const root = parsed.value;
    if (root != .object) return error.ExpectedRootObject;
    const obj = root.object;
    const ar = parsed.arena.allocator();

    var diags: std.ArrayList(Diagnostic) = .empty;

    // Pi's document-level switch: whether a server with `codemode`
    // exposure activates the codemode tool.
    var auto_enable_codemode = true;
    var auto_enable_codemode_named = false;
    if (obj.get("autoEnableCodemode")) |v| {
        auto_enable_codemode_named = true;
        switch (v) {
            .bool => |b| auto_enable_codemode = b,
            else => try diags.append(ar, .{
                .kind = .invalid_document_value,
                .field = "autoEnableCodemode",
                .text = "autoEnableCodemode must be a boolean",
            }),
        }
    }

    // Pi's shape and pz's own shape differ only in the key that holds the
    // servers. A document that names both is ambiguous: Pi's key wins and
    // the conflict is named.
    const mcp_servers = obj.get("mcpServers");
    const pz_servers = obj.get("servers");
    if (mcp_servers != null and pz_servers != null) {
        try diags.append(ar, .{
            .kind = .conflicting_keys,
            .field = "servers",
            .text = "the document names both \"mcpServers\" and \"servers\"; \"mcpServers\" is used",
        });
    }

    var servers: []const ServerConfig = &.{};
    if (mcp_servers orelse pz_servers) |v| {
        if (v != .object) return error.ExpectedServersObject;
        servers = try parseServerMap(ar, v.object, &diags, false);
    } else if (isSingleServer(obj)) {
        servers = try parseSingleServer(ar, obj, default_name, &diags);
    } else {
        // pz's own shape: the document maps server names to definitions.
        servers = try parseServerMap(ar, obj, &diags, true);
    }

    return .{
        .parsed = parsed,
        .servers = servers,
        .auto_enable_codemode = auto_enable_codemode,
        .auto_enable_codemode_named = auto_enable_codemode_named,
        .diagnostics = try diags.toOwnedSlice(ar),
    };
}

/// Whether the document is one server definition rather than a map of
/// server names. A definition names its transport, or names itself.
fn isSingleServer(obj: std.json.ObjectMap) bool {
    for ([_][]const u8{ "command", "url", "url_base" }) |key| {
        if (obj.get(key)) |v| {
            if (v == .string) return true;
        }
    }
    if (obj.get("name")) |v| {
        if (v == .string) return true;
    }
    return false;
}

/// Parses every server of a map. A broken entry is named and skipped, the
/// way Pi reports it; the entries that are fine are kept.
fn parseServerMap(
    ar: std.mem.Allocator,
    obj: std.json.ObjectMap,
    diags: *std.ArrayList(Diagnostic),
    skip_document_fields: bool,
) ParseError![]const ServerConfig {
    var servers: std.ArrayList(ServerConfig) = .empty;
    for (obj.keys(), obj.values()) |name, val| {
        // A document-level setting is not a server.
        if (skip_document_fields and document_fields.has(name)) continue;
        if (name.len == 0) {
            try diags.append(ar, .{
                .kind = .invalid_value,
                .text = "server name must not be empty",
            });
            continue;
        }
        if (val != .object) {
            try diags.append(ar, .{
                .kind = .invalid_value,
                .server = name,
                .text = "must be an object",
            });
            continue;
        }
        const srv = try parseServerEntry(ar, name, val.object, false, diags);
        if (srv) |s| try servers.append(ar, s);
    }
    return servers.toOwnedSlice(ar);
}

/// Parses a document that holds one server definition.
fn parseSingleServer(
    ar: std.mem.Allocator,
    obj: std.json.ObjectMap,
    default_name: ?[]const u8,
    diags: *std.ArrayList(Diagnostic),
) ParseError![]const ServerConfig {
    const name_v = obj.get("name");
    const name: []const u8 = if (name_v) |v| blk: {
        if (v != .string) return error.ExpectedString;
        if (v.string.len == 0) return error.EmptyServerName;
        break :blk v.string;
    } else blk: {
        const d = default_name orelse return error.MissingServerName;
        // The caller owns the name it passes in, so the server keeps a
        // copy of its own.
        break :blk try ar.dupe(u8, d);
    };
    const srv = try parseServerEntry(ar, name, obj, true, diags);
    if (srv) |s| {
        const one = try ar.alloc(ServerConfig, 1);
        one[0] = s;
        return one;
    }
    return &.{};
}

/// Parses one server entry. A broken entry is named in `diags` and
/// skipped; the other entries of the document are kept.
fn parseServerEntry(
    ar: std.mem.Allocator,
    name: []const u8,
    obj: std.json.ObjectMap,
    allow_name: bool,
    diags: *std.ArrayList(Diagnostic),
) ParseError!?ServerConfig {
    var problem: Diagnostic = .{ .kind = .invalid_value };
    const srv = parseServer(ar, name, obj, allow_name, true, &problem) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => {
            if (problem.text.len == 0) {
                problem.text = messageFor(err);
                if (problem.field.len == 0) problem.field = fieldFor(err);
            }
            problem.server = name;
            try diags.append(ar, problem);
            return null;
        },
    };
    return srv;
}

/// What a parse error means, in Pi's words. The server name and the key
/// are not part of it: the diagnostic puts them in.
fn messageFor(err: ParseError) []const u8 {
    return switch (err) {
        error.ExpectedServerObject => "must be an object",
        error.MissingTransport => "needs either \"command\" (stdio) or \"url\" (streamable HTTP)",
        error.ConflictingTransport => "names both a command and a URL",
        error.EmptyCommand => "\"command\" must be a non-empty string",
        error.EmptyUrl => "\"url\" must be a non-empty string",
        error.EmptyUrlSource => "\"url_env\" must be a non-empty string",
        error.EmptyTokenSource => "the token source must be a non-empty string",
        error.ConflictingTokenSource => "names both a token file and a token variable",
        error.TokenSourceWithoutUrl => "names a token but no \"url\"",
        error.FieldNotAllowedForUrl => "may not be used with an HTTP server",
        error.FieldNotAllowedForCommand => "may only be used with an HTTP server",
        error.EmptyToolName => "a tool name must not be empty",
        error.ExpectedString => "must be a string",
        error.ExpectedStringArray => "must be an array of strings",
        error.NonStringArg => "\"args\" must be an array of strings",
        error.NonStringEnvName => "\"env\" must map names to strings",
        error.NonStringEnvValue => "\"env\" must map names to strings",
        error.ExpectedEnvArrayOrObject => "\"env\" must map names to strings",
        error.EmptyEnvName => "an environment variable name must not be empty",
        error.ExpectedInteger => "must be a whole number",
        error.TimeoutOutOfRange => "must be a positive number of seconds",
        error.ExpectedBool => "must be a boolean",
        error.ExpectedServersObject => "must be an object",
        error.MissingServerName => "needs a \"name\"",
        error.InvalidServerName => "has an invalid name (use letters, digits, \"_\" and \"-\")",
        error.EmptyServerName => "has an empty name",
        error.UnknownField => "unknown field",
        error.ExpectedExposure => "exposure must be one of \"codemode\", \"deferred\", \"direct\", \"hidden\"",
        error.ExpectedToolExposure => "toolExposure must map tool names to exposures",
        error.ExpectedTransport => "\"type\" must be a string",
        error.UnknownTransport => "\"type\" must be one of \"stdio\", \"http\", \"streamable-http\"",
        error.LegacySseTransport => "legacy SSE transport is not supported; use the streamable HTTP URL",
        error.ExpectedHeaderMap => "\"headers\" must map names to strings",
        error.ExpectedOAuthObject => "\"oauth\" must be an object with the OAuth settings",
        error.ExpectedAuthObject => "\"auth\" must be an object",
        error.ExpectedAuthProvider => "\"auth\" must name a provider",
        error.InvalidAuthUrl => "\"auth\" needs an https URL, or http on localhost, 127.0.0.1, or [::1]",
        else => "is not valid",
    };
}

/// The key a parse error is about, when there is one.
fn fieldFor(err: ParseError) []const u8 {
    return switch (err) {
        error.EmptyCommand => "command",
        error.EmptyUrl => "url",
        error.EmptyUrlSource => "url_env",
        error.NonStringArg => "args",
        error.NonStringEnvName, error.NonStringEnvValue, error.ExpectedEnvArrayOrObject, error.EmptyEnvName => "env",
        error.EmptyToolName => "tools",
        error.ExpectedInteger, error.TimeoutOutOfRange => "timeout_ms",
        error.ExpectedBool => "enabled",
        error.ExpectedExposure => "exposure",
        error.ExpectedToolExposure => "toolExposure",
        error.ExpectedTransport, error.UnknownTransport, error.LegacySseTransport => "type",
        error.ExpectedHeaderMap => "headers",
        error.ExpectedOAuthObject => "oauth",
        error.ExpectedAuthObject, error.ExpectedAuthProvider, error.InvalidAuthUrl => "auth",
        else => "",
    };
}

// â”€â”€ Internals â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€

fn parseNameMap(parsed: std.json.Parsed(std.json.Value), obj: std.json.ObjectMap) ParseError!Config {
    const ar = parsed.arena.allocator();
    const servers = try ar.alloc(ServerConfig, obj.count());
    for (obj.keys(), obj.values(), 0..) |name, val, i| {
        if (name.len == 0) return error.EmptyServerName;
        if (val != .object) return error.ExpectedServerObject;
        var problem: Diagnostic = .{ .kind = .invalid_value };
        servers[i] = try parseServer(ar, name, val.object, false, false, &problem);
    }
    return .{ .parsed = parsed, .servers = servers };
}

/// The keys a server entry may hold.
const known_fields = std.StaticStringMap(void).initComptime(.{
    .{ "command", {} },
    .{ "url", {} },
    .{ "url_base", {} },
    .{ "url_env", {} },
    .{ "token_file", {} },
    .{ "token_env", {} },
    .{ "timeout_env", {} },
    .{ "args", {} },
    .{ "env", {} },
    .{ "cwd", {} },
    .{ "timeout_ms", {} },
    .{ "timeout", {} },
    .{ "enabled", {} },
    .{ "platforms", {} },
    .{ "hosts", {} },
    .{ "tags", {} },
    .{ "tools", {} },
    .{ "exclude_tools", {} },
    .{ "disabled", {} },
    // Pi's keys.
    .{ "type", {} },
    .{ "headers", {} },
    .{ "oauth", {} },
    .{ "auth", {} },
    .{ "exposure", {} },
    .{ "toolExposure", {} },
    .{ "description", {} },
});

/// The keys that belong to the document, not to a server.
const document_fields = std.StaticStringMap(void).initComptime(.{
    .{ "autoEnableCodemode", {} },
});

/// The namespace separator of a namespaced MCP tool name. A server name may
/// not contain it, so `mcp__<server>__<tool>` can always be split back.
pub const name_separator = "__";

fn parseServer(
    ar: std.mem.Allocator,
    name: []const u8,
    obj: std.json.ObjectMap,
    allow_name: bool,
    allow_override: bool,
    problem: *Diagnostic,
) ParseError!ServerConfig {
    // Fail closed on keys this parser does not understand. Keys that start
    // with an underscore are annotations, not configuration, and are ignored.
    for (obj.keys()) |k| {
        if (k.len != 0 and k[0] == '_') continue;
        if (allow_name and std.mem.eql(u8, k, "name")) continue;
        if (known_fields.has(k)) continue;
        if (document_fields.has(k)) {
            problem.* = .{
                .kind = .invalid_value,
                .field = k,
                .text = "is a document-level setting, not a server setting",
            };
            return error.UnknownField;
        }
        problem.* = .{ .kind = .unknown_field, .field = k };
        return error.UnknownField;
    }

    // A server name with the separator in it would make the namespaced tool
    // name ambiguous. A server name with a slash in it would make the pin
    // key ambiguous, and the pin key is how a tool is pinned.
    if (std.mem.indexOf(u8, name, name_separator) != null) return error.InvalidServerName;
    if (std.mem.indexOf(u8, name, pin_key_separator) != null) return error.InvalidServerName;

    var cfg = ServerConfig{ .name = name, .command = "" };

    // The transport the definition names outright. Pi writes `stdio`,
    // `http` and `streamable-http`; the legacy `sse` is refused.
    if (obj.get("type")) |v| {
        if (v != .string) return error.ExpectedTransport;
        if (std.mem.eql(u8, v.string, "stdio")) {
            cfg.transport = .stdio;
        } else if (std.mem.eql(u8, v.string, "http")) {
            cfg.transport = .http;
        } else if (std.mem.eql(u8, v.string, "streamable-http")) {
            cfg.transport = .streamable_http;
        } else if (std.mem.eql(u8, v.string, "sse")) {
            return error.LegacySseTransport;
        } else {
            return error.UnknownTransport;
        }
    }

    // Exactly one transport: a command to run, or a URL to post to. A server
    // that names both is ambiguous, and a server that names neither cannot
    // be reached at all. A base URL names the same transport as a URL: it
    // is the URL the endpoint is derived from.
    const command_v = obj.get("command");
    const url_v = obj.get("url");
    const url_base_v = obj.get("url_base");
    if (command_v != null and (url_v != null or url_base_v != null)) return error.ConflictingTransport;
    if (url_v != null and url_base_v != null) return error.ConflictingTransport;
    const has_command = command_v != null;
    const has_url = url_v != null or url_base_v != null;
    if (!has_command and !has_url) {
        // Pi's project file may hold an entry that names no transport: it
        // only switches a server that is defined elsewhere.
        if (!allow_override or !isOverride(obj)) return error.MissingTransport;
        cfg.override = true;
    } else if (has_command) {
        const v = command_v.?;
        if (v != .string) return error.ExpectedString;
        cfg.command = v.string;
        if (cfg.command.len == 0) return error.EmptyCommand;
    } else {
        if (url_v) |v| {
            if (v != .string) return error.ExpectedString;
            if (v.string.len == 0) return error.EmptyUrl;
            cfg.url = v.string;
        } else {
            const v = url_base_v.?;
            if (v != .string) return error.ExpectedString;
            if (v.string.len == 0) return error.EmptyUrl;
            cfg.url_base = v.string;
        }
    }
    // The transport the definition names has to be the one it uses.
    if (cfg.transport) |t| switch (t) {
        .stdio => if (!has_command) return error.MissingTransport,
        .http, .streamable_http => if (!has_url) return error.MissingTransport,
    };
    if (obj.get("url_env")) |v| {
        if (v != .string) return error.ExpectedString;
        if (v.string.len == 0) return error.EmptyUrlSource;
        cfg.url_env = v.string;
        // The endpoint may only be overridden for a server that is reached
        // over HTTP.
        if (cfg.command.len != 0) return error.FieldNotAllowedForCommand;
    }
    if (obj.get("timeout_env")) |v| {
        if (v != .string) return error.ExpectedString;
        if (v.string.len == 0) return error.EmptyEnvName;
        cfg.timeout_env = v.string;
    }

    if (obj.get("token_file")) |v| {
        if (v != .string) return error.ExpectedString;
        if (v.string.len == 0) return error.EmptyTokenSource;
        cfg.token_file = v.string;
    }
    if (obj.get("token_env")) |v| {
        if (v != .string) return error.ExpectedString;
        if (v.string.len == 0) return error.EmptyTokenSource;
        cfg.token_env = v.string;
    }
    if (cfg.token_file != null and cfg.token_env != null) return error.ConflictingTokenSource;
    // A token only means something for a server that is reached over HTTP.
    if (cfg.url == null and cfg.url_base == null and (cfg.token_file != null or cfg.token_env != null)) {
        return error.TokenSourceWithoutUrl;
    }

    if (obj.get("args")) |v| {
        if (cfg.url != null) return error.FieldNotAllowedForUrl;
        cfg.args = try parseStringArray(ar, v, error.NonStringArg);
    }
    if (obj.get("env")) |v| {
        if (cfg.url != null) return error.FieldNotAllowedForUrl;
        switch (v) {
            // A list of names: the values come from the parent environment.
            .array => {
                const names = try parseStringArray(ar, v, error.NonStringEnvName);
                for (names) |n| {
                    if (n.len == 0) return error.EmptyEnvName;
                }
                cfg.env_names = names;
            },
            // A map of names to values: the definition carries the values.
            .object => {
                const vars = try ar.alloc(EnvVar, v.object.count());
                var i: usize = 0;
                for (v.object.keys(), v.object.values()) |var_name, value| {
                    if (var_name.len == 0) return error.EmptyEnvName;
                    if (value != .string) return error.NonStringEnvValue;
                    vars[i] = .{ .name = var_name, .value = value.string };
                    i += 1;
                }
                cfg.env_values = vars;
            },
            else => return error.ExpectedEnvArrayOrObject,
        }
    }
    if (obj.get("platforms")) |v| {
        cfg.platforms = try parseStringArray(ar, v, error.NonStringArg);
    }
    if (obj.get("hosts")) |v| {
        cfg.hosts = try parseStringArray(ar, v, error.NonStringArg);
    }
    if (obj.get("tags")) |v| {
        cfg.tags = try parseStringArray(ar, v, error.NonStringArg);
    }
    if (obj.get("tools")) |v| {
        cfg.tools = try parseStringArray(ar, v, error.NonStringArg);
        for (cfg.tools) |t| {
            if (t.len == 0) return error.EmptyToolName;
        }
    }
    if (obj.get("exclude_tools")) |v| {
        cfg.exclude_tools = try parseStringArray(ar, v, error.NonStringArg);
        for (cfg.exclude_tools) |t| {
            if (t.len == 0) return error.EmptyToolName;
        }
    }
    if (obj.get("disabled")) |v| {
        if (v != .bool) return error.ExpectedBool;
        cfg.enabled = !v.bool;
    }
    if (obj.get("cwd")) |v| {
        if (cfg.url != null) return error.FieldNotAllowedForUrl;
        if (v != .string) return error.ExpectedString;
        cfg.cwd = v.string;
    }
    if (obj.get("exposure")) |v| {
        if (v != .string) return error.ExpectedExposure;
        cfg.exposure = Exposure.parse(v.string) orelse return error.ExpectedExposure;
        cfg.exposure_named = true;
    }
    if (obj.get("toolExposure")) |v| {
        if (v != .object) return error.ExpectedToolExposure;
        const entries = try ar.alloc(ToolExposure, v.object.count());
        var i: usize = 0;
        for (v.object.keys(), v.object.values()) |tool, value| {
            if (value != .string) return error.ExpectedToolExposure;
            const exposure = Exposure.parse(value.string) orelse return error.ExpectedToolExposure;
            entries[i] = .{ .pattern = tool, .exposure = exposure };
            i += 1;
        }
        cfg.tool_exposures = entries;
        cfg.tool_exposures_named = true;
    }
    if (obj.get("description")) |v| {
        if (v != .string) return error.ExpectedString;
        cfg.description = v.string;
    }
    if (obj.get("headers")) |v| {
        // Only an HTTP server is called with headers.
        if (!has_url) return error.FieldNotAllowedForCommand;
        if (v != .object) return error.ExpectedHeaderMap;
        const headers = try ar.alloc(Header, v.object.count());
        var i: usize = 0;
        for (v.object.keys(), v.object.values()) |header, value| {
            if (value != .string) return error.ExpectedHeaderMap;
            headers[i] = .{ .name = header, .value = value.string };
            i += 1;
        }
        cfg.headers = headers;
    }
    if (obj.get("oauth")) |v| {
        if (!has_url) return error.FieldNotAllowedForCommand;
        if (v != .object) return error.ExpectedOAuthObject;
        cfg.oauth = try parseOAuth(v.object);
    }
    if (obj.get("auth")) |v| {
        if (!has_url) return error.FieldNotAllowedForCommand;
        if (v != .object) return error.ExpectedAuthObject;
        const provider = v.object.get("provider") orelse return error.ExpectedAuthProvider;
        if (provider != .string or provider.string.len == 0) return error.ExpectedAuthProvider;
        // A credential of a login provider only travels over a secure
        // connection.
        if (cfg.url) |u| {
            if (!isSecureUrl(u)) return error.InvalidAuthUrl;
        }
        cfg.auth = .{ .provider = provider.string };
    }
    // Pi's timeout is a number of seconds. pz's own `timeout_ms` is read
    // after it and wins.
    if (obj.get("timeout")) |v| {
        cfg.timeout_ms = try parseSeconds(v);
    }
    if (obj.get("timeout_ms")) |v| {
        cfg.timeout_ms = try parseTimeout(v);
    }
    if (obj.get("enabled")) |v| {
        cfg.enabled = switch (v) {
            .bool => |b| b,
            else => return error.ExpectedBool,
        };
        cfg.enabled_named = true;
    }
    return cfg;
}

/// Whether the entry is an override: it names no transport and only sets
/// the keys an override may set.
fn isOverride(obj: std.json.ObjectMap) bool {
    for (obj.keys()) |k| {
        if (k.len != 0 and k[0] == '_') continue;
        if (std.mem.eql(u8, k, "enabled")) continue;
        if (std.mem.eql(u8, k, "exposure")) continue;
        if (std.mem.eql(u8, k, "toolExposure")) continue;
        return false;
    }
    return true;
}

/// Pi's `oauth` object, read the way Pi reads it.
fn parseOAuth(obj: std.json.ObjectMap) ParseError!OAuth {
    var oauth: OAuth = .{};
    if (obj.get("clientId")) |v| {
        if (v != .string) return error.ExpectedOAuthObject;
        oauth.client_id = v.string;
    }
    if (obj.get("clientSecret")) |v| {
        if (v != .string) return error.ExpectedOAuthObject;
        oauth.client_secret = v.string;
    }
    if (obj.get("scope")) |v| {
        if (v != .string) return error.ExpectedOAuthObject;
        oauth.scope = v.string;
    }
    if (obj.get("clientName")) |v| {
        if (v != .string or v.string.len == 0) return error.ExpectedOAuthObject;
        oauth.client_name = v.string;
    }
    if (obj.get("callbackPort")) |v| {
        const port = switch (v) {
            .integer => |i| i,
            else => return error.ExpectedOAuthObject,
        };
        if (port < 1 or port > 65535) return error.ExpectedOAuthObject;
        oauth.callback_port = @intCast(port);
    }
    if (obj.get("callbackUrl")) |v| {
        if (v != .string) return error.ExpectedOAuthObject;
        if (!isLoopbackCallbackUrl(v.string)) return error.ExpectedOAuthObject;
        oauth.callback_url = v.string;
    }
    if (obj.get("clientRegistration")) |v| {
        if (v != .string) return error.ExpectedOAuthObject;
        if (!std.mem.eql(u8, v.string, "dcr") and !std.mem.eql(u8, v.string, "cimd")) {
            return error.ExpectedOAuthObject;
        }
        oauth.client_registration = v.string;
    }
    if (obj.get("authServerMetadataUrl")) |v| {
        if (v != .string) return error.ExpectedOAuthObject;
        if (!isSecureUrl(v.string)) return error.ExpectedOAuthObject;
        oauth.auth_server_metadata_url = v.string;
    }
    return oauth;
}

/// Pi's `timeout`: a number of seconds. pz keeps milliseconds.
fn parseSeconds(v: std.json.Value) ParseError!u64 {
    const seconds: f64 = switch (v) {
        .integer => |i| if (i <= 0) return error.TimeoutOutOfRange else @floatFromInt(i),
        .float => |f| if (!(f > 0)) return error.TimeoutOutOfRange else f,
        else => return error.ExpectedInteger,
    };
    if (seconds > @as(f64, @floatFromInt(max_timeout_ms)) / 1000.0) return error.TimeoutOutOfRange;
    const ms: u64 = @intFromFloat(seconds * 1000.0);
    if (ms < min_timeout_ms) return error.TimeoutOutOfRange;
    return ms;
}

/// The hosts a loopback address may name.
fn isLoopbackHost(host: []const u8) bool {
    if (std.mem.eql(u8, host, "localhost")) return true;
    if (std.mem.eql(u8, host, "127.0.0.1")) return true;
    if (std.mem.eql(u8, host, "::1")) return true;
    if (std.mem.eql(u8, host, "[::1]")) return true;
    return false;
}

/// Whether a credential may travel over this URL: https, or http on a
/// loopback host.
fn isSecureUrl(url: []const u8) bool {
    const uri = std.Uri.parse(url) catch return false;
    if (std.mem.eql(u8, uri.scheme, "https")) return true;
    if (!std.mem.eql(u8, uri.scheme, "http")) return false;
    const host = if (uri.host) |h| h.percent_encoded else "";
    return isLoopbackHost(host);
}

/// Whether the URL is a redirect URI the loopback callback server can
/// serve: http on a loopback host, without a query or a fragment.
fn isLoopbackCallbackUrl(url: []const u8) bool {
    const uri = std.Uri.parse(url) catch return false;
    if (!std.mem.eql(u8, uri.scheme, "http")) return false;
    const host = if (uri.host) |h| h.percent_encoded else "";
    if (!isLoopbackHost(host)) return false;
    if (uri.query != null) return false;
    if (uri.fragment != null) return false;
    return true;
}

fn parseStringArray(ar: std.mem.Allocator, v: std.json.Value, comptime elem_err: ParseError) ParseError![]const []const u8 {
    if (v != .array) return error.ExpectedStringArray;
    const items = v.array.items;
    const out = try ar.alloc([]const u8, items.len);
    for (items, 0..) |item, i| {
        if (item != .string) return elem_err;
        out[i] = item.string;
    }
    return out;
}

fn parseTimeout(v: std.json.Value) ParseError!u64 {
    const n: u64 = switch (v) {
        .integer => |i| if (i < 0) return error.TimeoutOutOfRange else @intCast(i),
        // Floats, out-of-range number strings, and non-numbers are not a
        // valid millisecond count.
        else => return error.ExpectedInteger,
    };
    if (n < min_timeout_ms or n > max_timeout_ms) return error.TimeoutOutOfRange;
    return n;
}

// â”€â”€ Tests â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€

const testing = std.testing;

test "parse full config with two servers" {
    const raw =
        \\{
        \\  "filesystem": {
        \\    "command": "pz-mcp-fs",
        \\    "args": ["--root", ".", "--readonly"],
        \\    "env": ["HOME", "API_KEY"],
        \\    "cwd": "K:\\work",
        \\    "timeout_ms": 45000,
        \\    "enabled": false
        \\  },
        \\  "git": { "command": "pz-mcp-git" }
        \\}
    ;
    var cfg = try parse(testing.allocator, raw);
    defer cfg.deinit();

    try testing.expectEqual(@as(usize, 2), cfg.servers.len);

    const fs = cfg.servers[0];
    try testing.expectEqualStrings("filesystem", fs.name);
    try testing.expectEqualStrings("pz-mcp-fs", fs.command);
    try testing.expectEqual(@as(usize, 3), fs.args.len);
    try testing.expectEqualStrings("--root", fs.args[0]);
    try testing.expectEqualStrings(".", fs.args[1]);
    try testing.expectEqualStrings("--readonly", fs.args[2]);
    try testing.expectEqual(@as(usize, 2), fs.env_names.len);
    try testing.expectEqualStrings("HOME", fs.env_names[0]);
    try testing.expectEqualStrings("API_KEY", fs.env_names[1]);
    try testing.expectEqualStrings("K:\\work", fs.cwd.?);
    try testing.expectEqual(@as(u64, 45000), fs.timeout_ms);
    try testing.expect(!fs.enabled);

    // Second server gets all defaults.
    const git = cfg.servers[1];
    try testing.expectEqualStrings("git", git.name);
    try testing.expectEqualStrings("pz-mcp-git", git.command);
    try testing.expectEqual(@as(usize, 0), git.args.len);
    try testing.expectEqual(@as(usize, 0), git.env_names.len);
    try testing.expectEqual(@as(?[]const u8, null), git.cwd);
    try testing.expectEqual(default_timeout_ms, git.timeout_ms);
    try testing.expect(git.enabled);

    // find() by name.
    try testing.expectEqualStrings("pz-mcp-git", cfg.find("git").?.command);
    try testing.expect(cfg.find("nope") == null);
}

test "parse minimal config applies defaults" {
    var cfg = try parse(testing.allocator, "{\"s\":{\"command\":\"c\"}}");
    defer cfg.deinit();
    try testing.expectEqual(@as(usize, 1), cfg.servers.len);
    const s = cfg.servers[0];
    try testing.expectEqualStrings("s", s.name);
    try testing.expectEqualStrings("c", s.command);
    try testing.expectEqual(@as(usize, 0), s.args.len);
    try testing.expectEqual(@as(usize, 0), s.env_names.len);
    try testing.expect(s.cwd == null);
    try testing.expectEqual(default_timeout_ms, s.timeout_ms);
    try testing.expect(s.enabled);
}

test "parse empty root object yields zero servers" {
    var cfg = try parse(testing.allocator, "{}");
    defer cfg.deinit();
    try testing.expectEqual(@as(usize, 0), cfg.servers.len);
}

test "parse accepts empty args and env arrays" {
    var cfg = try parse(testing.allocator, "{\"s\":{\"command\":\"c\",\"args\":[],\"env\":[]}}");
    defer cfg.deinit();
    try testing.expectEqual(@as(usize, 0), cfg.servers[0].args.len);
    try testing.expectEqual(@as(usize, 0), cfg.servers[0].env_names.len);
}

test "parse decodes escaped strings" {
    var cfg = try parse(testing.allocator, "{\"s\":{\"command\":\"C:\\\\tools\\\\run.cmd --say \\\"hi\\\"\\n\"}}");
    defer cfg.deinit();
    try testing.expectEqualStrings("C:\\tools\\run.cmd --say \"hi\"\n", cfg.servers[0].command);
}

test "parse accepts boundary timeouts" {
    var lo = try parse(testing.allocator, "{\"s\":{\"command\":\"c\",\"timeout_ms\":1}}");
    defer lo.deinit();
    try testing.expectEqual(min_timeout_ms, lo.servers[0].timeout_ms);

    var hi = try parse(testing.allocator, "{\"s\":{\"command\":\"c\",\"timeout_ms\":600000}}");
    defer hi.deinit();
    try testing.expectEqual(max_timeout_ms, hi.servers[0].timeout_ms);
}

test "parse rejects non-object root" {
    try testing.expectError(error.ExpectedRootObject, parse(testing.allocator, "[]"));
    try testing.expectError(error.ExpectedRootObject, parse(testing.allocator, "42"));
    try testing.expectError(error.ExpectedRootObject, parse(testing.allocator, "\"s\""));
    try testing.expectError(error.ExpectedRootObject, parse(testing.allocator, "null"));
}

test "parse rejects malformed json" {
    const inputs = [_][]const u8{ "", "{", "{]", "{\"s\":", "{\"s\":{\"command\":\"c\"},}", "not json" };
    for (inputs) |raw| {
        var cfg = parse(testing.allocator, raw) catch continue;
        cfg.deinit();
        return error.TestUnexpectedSuccess;
    }
}

test "parse rejects non-object server definition" {
    try testing.expectError(error.ExpectedServerObject, parse(testing.allocator, "{\"s\":5}"));
    try testing.expectError(error.ExpectedServerObject, parse(testing.allocator, "{\"s\":null}"));
    try testing.expectError(error.ExpectedServerObject, parse(testing.allocator, "{\"s\":[]}"));
}

test "parse rejects empty server name" {
    try testing.expectError(error.EmptyServerName, parse(testing.allocator, "{\"\":{\"command\":\"c\"}}"));
}

test "parse rejects duplicate server names" {
    const raw = "{\"s\":{\"command\":\"a\"},\"s\":{\"command\":\"b\"}}";
    try testing.expectError(error.DuplicateField, parse(testing.allocator, raw));
}

test "parse rejects duplicate fields inside a server" {
    const raw = "{\"s\":{\"command\":\"a\",\"command\":\"b\"}}";
    try testing.expectError(error.DuplicateField, parse(testing.allocator, raw));
}

test "parse rejects unknown fields" {
    try testing.expectError(error.UnknownField, parse(testing.allocator, "{\"s\":{\"command\":\"c\",\"bogus\":1}}"));
    try testing.expectError(error.UnknownField, parse(testing.allocator, "{\"s\":{\"command\":\"c\",\"Command\":\"d\"}}"));
    try testing.expectError(error.UnknownField, parse(testing.allocator, "{\"s\":{\"env_names\":[]}}"));
}

test "parse rejects a server with no transport" {
    try testing.expectError(error.MissingTransport, parse(testing.allocator, "{\"s\":{}}"));
    try testing.expectError(error.MissingTransport, parse(testing.allocator, "{\"s\":{\"args\":[]}}"));
}

test "parse rejects empty command" {
    try testing.expectError(error.EmptyCommand, parse(testing.allocator, "{\"s\":{\"command\":\"\"}}"));
}

test "parse rejects non-string command and cwd" {
    try testing.expectError(error.ExpectedString, parse(testing.allocator, "{\"s\":{\"command\":5}}"));
    try testing.expectError(error.ExpectedString, parse(testing.allocator, "{\"s\":{\"command\":null}}"));
    try testing.expectError(error.ExpectedString, parse(testing.allocator, "{\"s\":{\"command\":[\"c\"]}}"));
    try testing.expectError(error.ExpectedString, parse(testing.allocator, "{\"s\":{\"command\":\"c\",\"cwd\":7}}"));
}

test "parse rejects non-array args and a bad env" {
    try testing.expectError(error.ExpectedStringArray, parse(testing.allocator, "{\"s\":{\"command\":\"c\",\"args\":\"x\"}}"));
    try testing.expectError(error.ExpectedStringArray, parse(testing.allocator, "{\"s\":{\"command\":\"c\",\"args\":{}}}"));
    // `env` is a list of names or a map of names to values, nothing else.
    try testing.expectError(error.ExpectedEnvArrayOrObject, parse(testing.allocator, "{\"s\":{\"command\":\"c\",\"env\":7}}"));
    try testing.expectError(error.NonStringEnvValue, parse(testing.allocator, "{\"s\":{\"command\":\"c\",\"env\":{\"A\":7}}}"));
}

test "parse reads the env map of the live per-server files" {
    var cfg = try parse(testing.allocator, "{\"s\":{\"command\":\"c\",\"env\":{\"A\":\"1\",\"B\":\"2\"}}}");
    defer cfg.deinit();
    const srv = cfg.servers[0];
    try testing.expectEqual(@as(usize, 2), srv.env_values.len);
    try testing.expectEqualStrings("A", srv.env_values[0].name);
    try testing.expectEqualStrings("1", srv.env_values[0].value);
    try testing.expectEqualStrings("B", srv.env_values[1].name);
    try testing.expectEqualStrings("2", srv.env_values[1].value);
    try testing.expectEqual(@as(usize, 0), srv.env_names.len);
}

test "parse reads the scoping fields of the live per-server files" {
    var cfg = try parse(testing.allocator,
        \\{"s":{"command":"c","platforms":["windows"],"hosts":["LAPTOP"],"tags":["weather"],"disabled":true}}
    );
    defer cfg.deinit();
    const srv = cfg.servers[0];
    try testing.expectEqual(@as(usize, 1), srv.platforms.len);
    try testing.expectEqualStrings("windows", srv.platforms[0]);
    try testing.expectEqualStrings("LAPTOP", srv.hosts[0]);
    try testing.expectEqualStrings("weather", srv.tags[0]);
    // A disabled server is not enabled.
    try testing.expect(!srv.enabled);
}

test "a server for another platform or another host does not apply here" {
    var cfg = try parse(testing.allocator, "{\"s\":{\"command\":\"c\",\"platforms\":[\"plan9\"]}}");
    defer cfg.deinit();
    try testing.expect(!appliesHere(cfg.servers[0], "LAPTOP"));

    var cfg2 = try parse(testing.allocator, "{\"s\":{\"command\":\"c\",\"hosts\":[\"OTHER-HOST\"]}}");
    defer cfg2.deinit();
    try testing.expect(!appliesHere(cfg2.servers[0], "LAPTOP"));
    try testing.expect(appliesHere(cfg2.servers[0], "other-host"));

    // A definition that names neither applies everywhere.
    var cfg3 = try parse(testing.allocator, "{\"s\":{\"command\":\"c\"}}");
    defer cfg3.deinit();
    try testing.expect(appliesHere(cfg3.servers[0], null));
}

test "parse rejects non-string args" {
    try testing.expectError(error.NonStringArg, parse(testing.allocator, "{\"s\":{\"command\":\"c\",\"args\":[1]}}"));
    try testing.expectError(error.NonStringArg, parse(testing.allocator, "{\"s\":{\"command\":\"c\",\"args\":[\"ok\",true]}}"));
    try testing.expectError(error.NonStringArg, parse(testing.allocator, "{\"s\":{\"command\":\"c\",\"args\":[null]}}"));
}

test "parse rejects non-string and empty env names" {
    try testing.expectError(error.NonStringEnvName, parse(testing.allocator, "{\"s\":{\"command\":\"c\",\"env\":[\"A\",2]}}"));
    try testing.expectError(error.EmptyEnvName, parse(testing.allocator, "{\"s\":{\"command\":\"c\",\"env\":[\"\"]}}"));
}

test "parse rejects timeouts outside the sane range" {
    try testing.expectError(error.TimeoutOutOfRange, parse(testing.allocator, "{\"s\":{\"command\":\"c\",\"timeout_ms\":0}}"));
    try testing.expectError(error.TimeoutOutOfRange, parse(testing.allocator, "{\"s\":{\"command\":\"c\",\"timeout_ms\":-5}}"));
    try testing.expectError(error.TimeoutOutOfRange, parse(testing.allocator, "{\"s\":{\"command\":\"c\",\"timeout_ms\":600001}}"));
    try testing.expectError(error.TimeoutOutOfRange, parse(testing.allocator, "{\"s\":{\"command\":\"c\",\"timeout_ms\":999999999999}}"));
}

test "parse rejects non-integer timeouts" {
    try testing.expectError(error.ExpectedInteger, parse(testing.allocator, "{\"s\":{\"command\":\"c\",\"timeout_ms\":1.5}}"));
    try testing.expectError(error.ExpectedInteger, parse(testing.allocator, "{\"s\":{\"command\":\"c\",\"timeout_ms\":\"5000\"}}"));
    try testing.expectError(error.ExpectedInteger, parse(testing.allocator, "{\"s\":{\"command\":\"c\",\"timeout_ms\":true}}"));
}

test "parse rejects non-boolean enabled" {
    try testing.expectError(error.ExpectedBool, parse(testing.allocator, "{\"s\":{\"command\":\"c\",\"enabled\":\"yes\"}}"));
    try testing.expectError(error.ExpectedBool, parse(testing.allocator, "{\"s\":{\"command\":\"c\",\"enabled\":1}}"));
}

test "parseDocument reads the single-server form used by mcp.json files" {
    const raw =
        \\{
        \\  "name": "fs",
        \\  "command": "C:/tools/bmcp-fs.exe",
        \\  "args": [],
        \\  "_rewired": "2026-08-01: node server.mjs -> bmcp-fs"
        \\}
    ;
    var cfg = try parseDocument(testing.allocator, raw, null);
    defer cfg.deinit();
    try testing.expectEqual(@as(usize, 1), cfg.servers.len);
    const s = cfg.servers[0];
    try testing.expectEqualStrings("fs", s.name);
    try testing.expectEqualStrings("C:/tools/bmcp-fs.exe", s.command);
    try testing.expectEqual(@as(usize, 0), s.args.len);
    try testing.expect(s.enabled);
}

test "parseDocument reads the servers map form" {
    const raw =
        \\{
        \\  "servers": {
        \\    "fs": { "command": "bmcp-fs.exe" },
        \\    "todo": { "command": "bmcp-todo.exe", "args": ["--x"] }
        \\  }
        \\}
    ;
    var cfg = try parseDocument(testing.allocator, raw, null);
    defer cfg.deinit();
    try testing.expectEqual(@as(usize, 2), cfg.servers.len);
    try testing.expectEqualStrings("fs", cfg.servers[0].name);
    try testing.expectEqualStrings("bmcp-fs.exe", cfg.servers[0].command);
    try testing.expectEqualStrings("todo", cfg.servers[1].name);
    try testing.expectEqualStrings("--x", cfg.servers[1].args[0]);
}

test "parseDocument still reads the plain name map" {
    var cfg = try parseDocument(testing.allocator, "{\"fs\":{\"command\":\"c\"}}", null);
    defer cfg.deinit();
    try testing.expectEqual(@as(usize, 1), cfg.servers.len);
    try testing.expectEqualStrings("fs", cfg.servers[0].name);
}

test "parseDocument rejects a single server without a name" {
    try testing.expectError(error.MissingServerName, parseDocument(testing.allocator, "{\"command\":\"c\"}", null));
}

test "parseDocument rejects a servers key that is not an object" {
    try testing.expectError(error.ExpectedServersObject, parseDocument(testing.allocator, "{\"servers\":[]}", null));
}

test "parseDocument ignores annotation keys" {
    var cfg = try parseDocument(testing.allocator, "{\"s\":{\"command\":\"c\",\"_note\":\"x\"}}", null);
    defer cfg.deinit();
    try testing.expectEqual(@as(usize, 1), cfg.servers.len);
}

test "parse rejects a server name that contains the namespace separator" {
    try testing.expectError(error.InvalidServerName, parse(testing.allocator, "{\"a__b\":{\"command\":\"c\"}}"));
    // The document path reports it and skips the server, the way Pi does.
    var cfg = try parseDocument(testing.allocator, "{\"name\":\"a__b\",\"command\":\"c\"}", null);
    defer cfg.deinit();
    try testing.expectEqual(@as(usize, 0), cfg.servers.len);
    try testing.expectEqual(@as(usize, 1), cfg.diagnostics.len);
    try testing.expectEqualStrings("a__b", cfg.diagnostics[0].server);
}

test "parseDocument names an unknown field of a server" {
    var cfg = try parseDocument(testing.allocator, "{\"name\":\"s\",\"command\":\"c\",\"bogus\":1}", null);
    defer cfg.deinit();
    try testing.expectEqual(@as(usize, 0), cfg.servers.len);
    try testing.expectEqual(@as(usize, 1), cfg.diagnostics.len);
    const diag = cfg.diagnostics[0];
    try testing.expectEqual(DiagnosticKind.unknown_field, diag.kind);
    try testing.expectEqualStrings("s", diag.server);
    try testing.expectEqualStrings("bogus", diag.field);
    var buf: [128]u8 = undefined;
    try testing.expectEqualStrings("server \"s\": unknown field \"bogus\"", renderDiagnostic(diag, &buf));
}

test "trustRecord is name plus identity hash" {
    var cfg = try parse(testing.allocator, "{\"fs\":{\"command\":\"pz-mcp-fs\",\"args\":[\"--root\",\".\"]}}");
    defer cfg.deinit();

    const rec = trustRecord(cfg.servers[0]);
    try testing.expectEqualStrings("fs", rec.name);

    var want: [identity_hash_len]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash("pz-mcp-fs", &want, .{});
    try testing.expectEqualSlices(u8, &want, &rec.identity_hash);
    try testing.expect(rec.eql(rec));

    // Same command under another name: same hash, different record.
    var cfg2 = try parse(testing.allocator, "{\"fs2\":{\"command\":\"pz-mcp-fs\"}}");
    defer cfg2.deinit();
    const rec2 = trustRecord(cfg2.servers[0]);
    try testing.expectEqualSlices(u8, &rec.identity_hash, &rec2.identity_hash);
    try testing.expect(!rec.eql(rec2));

    // Same name, different command: different hash, different record.
    var cfg3 = try parse(testing.allocator, "{\"fs\":{\"command\":\"pz-mcp-other\"}}");
    defer cfg3.deinit();
    const rec3 = trustRecord(cfg3.servers[0]);
    try testing.expect(!rec.eql(rec3));
}

test "trustRecord hash matches known sha256 vector" {
    // SHA-256("") is the well-known empty-message digest; an empty command
    // cannot come out of parse(), so build the struct literally.
    const empty: [identity_hash_len]u8 = .{
        0xe3, 0xb0, 0xc4, 0x42, 0x98, 0xfc, 0x1c, 0x14,
        0x9a, 0xfb, 0xf4, 0xc8, 0x99, 0x6f, 0xb9, 0x24,
        0x27, 0xae, 0x41, 0xe4, 0x64, 0x9b, 0x93, 0x4c,
        0xa4, 0x95, 0x99, 0x1b, 0x78, 0x52, 0xb8, 0x55,
    };
    const rec = trustRecord(.{ .name = "n", .command = "" });
    try testing.expectEqualSlices(u8, &empty, &rec.identity_hash);
}

test "an HTTP server is identified by its URL" {
    var cfg = try parse(testing.allocator, "{\"hub\":{\"url\":\"http://127.0.0.1:8280/mcp\"}}");
    defer cfg.deinit();

    const srv = cfg.servers[0];
    try testing.expect(srv.isHttp());
    try testing.expectEqualStrings("http://127.0.0.1:8280/mcp", srv.url.?);
    try testing.expectEqualStrings("", srv.command);

    var want: [identity_hash_len]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash("http://127.0.0.1:8280/mcp", &want, .{});
    const rec = trustRecord(srv);
    try testing.expectEqualSlices(u8, &want, &rec.identity_hash);
}

test "an HTTP server may name a token file or a token variable" {
    var cfg = try parseDocument(testing.allocator,
        \\{"servers":{
        \\  "hub":{"url":"http://127.0.0.1:8280/mcp","token_file":"/run/secrets/hub_mcp_token"},
        \\  "other":{"url":"http://127.0.0.1:8281/mcp","token_env":"HUB_MCP_TOKEN"}
        \\}}
    , null);
    defer cfg.deinit();
    try testing.expectEqual(@as(usize, 2), cfg.servers.len);
    try testing.expectEqualStrings("/run/secrets/hub_mcp_token", cfg.servers[0].token_file.?);
    try testing.expect(cfg.servers[0].token_env == null);
    try testing.expectEqualStrings("HUB_MCP_TOKEN", cfg.servers[1].token_env.?);
    try testing.expect(cfg.servers[1].token_file == null);
}

test "parse rejects a server with both transports" {
    try testing.expectError(error.ConflictingTransport, parse(testing.allocator, "{\"s\":{\"command\":\"c\",\"url\":\"http://x/mcp\"}}"));
}

test "parse rejects an empty url" {
    try testing.expectError(error.EmptyUrl, parse(testing.allocator, "{\"s\":{\"url\":\"\"}}"));
}

test "parse rejects two token sources" {
    try testing.expectError(error.ConflictingTokenSource, parse(testing.allocator, "{\"s\":{\"url\":\"http://x/mcp\",\"token_file\":\"/t\",\"token_env\":\"T\"}}"));
}

test "parse rejects a token source without a url" {
    try testing.expectError(error.TokenSourceWithoutUrl, parse(testing.allocator, "{\"s\":{\"command\":\"c\",\"token_file\":\"/t\"}}"));
    try testing.expectError(error.TokenSourceWithoutUrl, parse(testing.allocator, "{\"s\":{\"command\":\"c\",\"token_env\":\"T\"}}"));
}

test "parse rejects an empty token source" {
    try testing.expectError(error.EmptyTokenSource, parse(testing.allocator, "{\"s\":{\"url\":\"http://x/mcp\",\"token_file\":\"\"}}"));
    try testing.expectError(error.EmptyTokenSource, parse(testing.allocator, "{\"s\":{\"url\":\"http://x/mcp\",\"token_env\":\"\"}}"));
}

test "parse rejects stdio-only fields on an HTTP server" {
    try testing.expectError(error.FieldNotAllowedForUrl, parse(testing.allocator, "{\"s\":{\"url\":\"http://x/mcp\",\"args\":[\"a\"]}}"));
    try testing.expectError(error.FieldNotAllowedForUrl, parse(testing.allocator, "{\"s\":{\"url\":\"http://x/mcp\",\"env\":[\"A\"]}}"));
    try testing.expectError(error.FieldNotAllowedForUrl, parse(testing.allocator, "{\"s\":{\"url\":\"http://x/mcp\",\"cwd\":\"/tmp\"}}"));
}

test "mcp: the endpoint is derived from a base URL" {
    const alloc = testing.allocator;
    const a = try deriveEndpoint(alloc, "http://198.51.100.35:8280");
    defer alloc.free(a);
    try testing.expectEqualStrings("http://198.51.100.35:8280/mcp", a);

    const b = try deriveEndpoint(alloc, "http://198.51.100.35:8280/v1");
    defer alloc.free(b);
    try testing.expectEqualStrings("http://198.51.100.35:8280/mcp", b);

    const c = try deriveEndpoint(alloc, "http://198.51.100.35:8280/v1/");
    defer alloc.free(c);
    try testing.expectEqualStrings("http://198.51.100.35:8280/mcp", c);

    const d = try deriveEndpoint(alloc, "http://host/api");
    defer alloc.free(d);
    try testing.expectEqualStrings("http://host/api/mcp", d);
}

test "mcp: an empty base URL is refused" {
    try testing.expectError(error.EmptyUrl, deriveEndpoint(testing.allocator, "/"));
}

test "mcp: a server definition may name a base URL and an endpoint override" {
    var cfg = try parse(testing.allocator, "{\"s\":{\"url_base\":\"http://host:1/v1\",\"url_env\":\"PZ_MCP_URL\"}}");
    defer cfg.deinit();
    const s = cfg.servers[0];
    try testing.expectEqualStrings("http://host:1/v1", s.url_base.?);
    try testing.expectEqualStrings("PZ_MCP_URL", s.url_env.?);
    try testing.expectEqual(@as(?[]const u8, null), s.url);
}

test "mcp: a server definition may name the tools it publishes" {
    var cfg = try parse(testing.allocator, "{\"s\":{\"command\":\"c\",\"tools\":[\"a\",\"b\"],\"exclude_tools\":[\"b\"]}}");
    defer cfg.deinit();
    const s = cfg.servers[0];
    try testing.expectEqual(@as(usize, 2), s.tools.len);
    try testing.expectEqual(@as(usize, 1), s.exclude_tools.len);
    try testing.expect(toolAllowed(s, "a"));
    // The denylist wins over the allowlist.
    try testing.expect(!toolAllowed(s, "b"));
    // A tool that is in neither list is not published when the allowlist
    // is there.
    try testing.expect(!toolAllowed(s, "c"));
}

test "mcp: a server that names no tool list publishes every tool it advertises" {
    var cfg = try parse(testing.allocator, "{\"s\":{\"command\":\"c\"}}");
    defer cfg.deinit();
    const s = cfg.servers[0];
    try testing.expect(toolAllowed(s, "anything"));
}

test "BMCP an internal pattern allowlist publishes only the tools it matches" {
    // The BMCP route of `reddit.ts` publishes the `reddit_*` tools of
    // `bmcp-social` and not its HN tools, which `hn.ts` covers.
    var cfg = try parse(testing.allocator, "{\"reddit\":{\"command\":\"bmcp-social\"}}");
    defer cfg.deinit();
    var s = cfg.servers[0];
    s.tool_patterns = &.{"reddit_*"};
    try testing.expect(toolAllowed(s, "reddit_search"));
    try testing.expect(toolAllowed(s, "reddit_x"));
    try testing.expect(!toolAllowed(s, "hn_search"));
    try testing.expect(!toolAllowed(s, "reddit"));
    // The exact `tools` list and the patterns are one allowlist.
    s.tools = &.{"hn_top"};
    try testing.expect(toolAllowed(s, "hn_top"));
    try testing.expect(toolAllowed(s, "reddit_sub"));
    try testing.expect(!toolAllowed(s, "hn_search"));
    // The denylist still wins.
    s.exclude_tools = &.{"reddit_sub"};
    try testing.expect(!toolAllowed(s, "reddit_sub"));
    // No document parses the internal field: it is the route's alone.
    var parsed = try parse(testing.allocator, "{\"s\":{\"command\":\"c\",\"tools\":[\"a\"]}}");
    defer parsed.deinit();
    try testing.expectEqual(@as(usize, 0), parsed.servers[0].tool_patterns.len);
}

test "mcp: parse rejects a server that names both a url and a base url" {
    try testing.expectError(error.ConflictingTransport, parse(testing.allocator, "{\"s\":{\"url\":\"http://x/mcp\",\"url_base\":\"http://x/v1\"}}"));
}

test "mcp: parse rejects an endpoint override on a stdio server" {
    try testing.expectError(error.FieldNotAllowedForCommand, parse(testing.allocator, "{\"s\":{\"command\":\"c\",\"url_env\":\"PZ_MCP_URL\"}}"));
}

test "mcp: parse rejects a server name with a slash in it" {
    try testing.expectError(error.InvalidServerName, parse(testing.allocator, "{\"a/b\":{\"command\":\"c\"}}"));
}

test "mcp: parse rejects an empty tool name" {
    try testing.expectError(error.EmptyToolName, parse(testing.allocator, "{\"s\":{\"command\":\"c\",\"tools\":[\"\"]}}"));
    try testing.expectError(error.EmptyToolName, parse(testing.allocator, "{\"s\":{\"command\":\"c\",\"exclude_tools\":[\"\"]}}"));
}

test "PI140-P14-config-mcp-servers-shape" {
    const raw =
        \\{"mcpServers":{
        \\  "fs":{"command":"mcp-fs","args":[],"env":{}},
        \\  "docs":{"url":"https://example.com/mcp","type":"http","headers":{"X-Key":"v"},
        \\          "oauth":{"clientId":"id","callbackPort":8080,"callbackUrl":"http://127.0.0.1:8080/callback"},
        \\          "auth":{"provider":"github"},"timeout":5,"description":"the docs server"}
        \\}}
    ;
    var cfg = try parseDocument(testing.allocator, raw, null);
    defer cfg.deinit();

    try testing.expectEqual(@as(usize, 0), cfg.diagnostics.len);
    try testing.expectEqual(@as(usize, 2), cfg.servers.len);

    const fs = cfg.servers[0];
    try testing.expectEqualStrings("fs", fs.name);
    try testing.expectEqualStrings("mcp-fs", fs.command);
    try testing.expectEqual(@as(usize, 0), fs.args.len);
    try testing.expectEqual(@as(usize, 0), fs.env_values.len);

    const docs = cfg.servers[1];
    try testing.expectEqualStrings("https://example.com/mcp", docs.url.?);
    try testing.expectEqual(Transport.http, docs.transport.?);
    try testing.expectEqual(@as(usize, 1), docs.headers.len);
    try testing.expectEqualStrings("X-Key", docs.headers[0].name);
    try testing.expectEqualStrings("v", docs.headers[0].value);
    try testing.expectEqualStrings("id", docs.oauth.?.client_id.?);
    try testing.expectEqual(@as(u16, 8080), docs.oauth.?.callback_port.?);
    try testing.expectEqualStrings("http://127.0.0.1:8080/callback", docs.oauth.?.callback_url.?);
    try testing.expectEqualStrings("github", docs.auth.?.provider);
    // Pi's timeout is a number of seconds; pz keeps milliseconds.
    try testing.expectEqual(@as(u64, 5000), docs.timeout_ms);
    try testing.expectEqualStrings("the docs server", docs.description.?);
}

test "PI140-P14-config-exposure" {
    const raw =
        \\{"mcpServers":{
        \\  "plain":{"command":"c"},
        \\  "one":{"command":"c","exposure":"direct"},
        \\  "tools":{"command":"c","exposure":"deferred","toolExposure":{"read":"hidden","w*":"direct"}},
        \\  "old":{"command":"c","exposure":"codemode-deferred"}
        \\}}
    ;
    var cfg = try parseDocument(testing.allocator, raw, null);
    defer cfg.deinit();

    try testing.expectEqual(@as(usize, 0), cfg.diagnostics.len);
    // Pi's default exposure is `codemode`.
    try testing.expectEqual(Exposure.codemode, cfg.servers[0].exposure);
    try testing.expectEqual(Exposure.direct, cfg.servers[1].exposure);
    try testing.expectEqual(Exposure.deferred, cfg.servers[2].exposure);
    // Pi's older name for `codemode` is read as `codemode`.
    try testing.expectEqual(Exposure.codemode, cfg.servers[3].exposure);

    // The exact tool name wins over the pattern.
    const tools = cfg.servers[2];
    try testing.expectEqual(Exposure.hidden, exposureFor(tools, "read"));
    try testing.expectEqual(Exposure.direct, exposureFor(tools, "write"));
    try testing.expectEqual(Exposure.deferred, exposureFor(tools, "other"));
}

test "PI140-P14-config-diagnostics" {
    const raw =
        \\{"autoEnableCodemode":"yes","mcpServers":{
        \\  "good":{"command":"c"},
        \\  "bad":{"command":"c","bogus":1},
        \\  "worse":{"command":"c","exposure":"sideways"},
        \\  "worst":{"url":"http://example.com","type":"sse"}
        \\}}
    ;
    var cfg = try parseDocument(testing.allocator, raw, null);
    defer cfg.deinit();

    // The server that is fine is kept; the others are named.
    try testing.expectEqual(@as(usize, 1), cfg.servers.len);
    try testing.expectEqualStrings("good", cfg.servers[0].name);
    try testing.expectEqual(@as(usize, 4), cfg.diagnostics.len);

    var buf: [256]u8 = undefined;
    try testing.expectEqualStrings(
        "autoEnableCodemode must be a boolean",
        renderDiagnostic(cfg.diagnostics[0], &buf),
    );
    try testing.expectEqualStrings(
        "server \"bad\": unknown field \"bogus\"",
        renderDiagnostic(cfg.diagnostics[1], &buf),
    );
    try testing.expectEqualStrings(
        "server \"worse\": exposure must be one of \"codemode\", \"deferred\", \"direct\", \"hidden\"",
        renderDiagnostic(cfg.diagnostics[2], &buf),
    );
    try testing.expectEqualStrings(
        "server \"worst\": legacy SSE transport is not supported; use the streamable HTTP URL",
        renderDiagnostic(cfg.diagnostics[3], &buf),
    );
}

test "PI140-P14-config-override-entry" {
    // An entry that names no transport is an override: it switches a
    // server that is defined elsewhere.
    var cfg = try parseDocument(testing.allocator, "{\"mcpServers\":{\"fs\":{\"enabled\":false}}}", null);
    defer cfg.deinit();
    try testing.expectEqual(@as(usize, 1), cfg.servers.len);
    try testing.expect(cfg.servers[0].override);
    try testing.expect(cfg.servers[0].enabled_named);
    try testing.expect(!cfg.servers[0].enabled);

    // An entry that names no transport and something else is not an
    // override: it is broken, and it is named.
    var broken = try parseDocument(testing.allocator, "{\"mcpServers\":{\"fs\":{\"args\":[]}}}", null);
    defer broken.deinit();
    try testing.expectEqual(@as(usize, 0), broken.servers.len);
    try testing.expectEqual(@as(usize, 1), broken.diagnostics.len);
}

test "PI140-P14-config-document-switch" {
    // The document-level switch of pi.
    var on = try parseDocument(testing.allocator, "{\"autoEnableCodemode\":false,\"mcpServers\":{}}", null);
    defer on.deinit();
    try testing.expect(!on.auto_enable_codemode);
    try testing.expectEqual(@as(usize, 0), on.diagnostics.len);

    var off = try parseDocument(testing.allocator, "{\"mcpServers\":{}}", null);
    defer off.deinit();
    try testing.expect(off.auto_enable_codemode);

    // A document that names both server maps is named; pi's key is used.
    var both = try parseDocument(testing.allocator, "{\"mcpServers\":{\"a\":{\"command\":\"c\"}},\"servers\":{\"b\":{\"command\":\"c\"}}}", null);
    defer both.deinit();
    try testing.expectEqual(@as(usize, 1), both.servers.len);
    try testing.expectEqualStrings("a", both.servers[0].name);
    try testing.expectEqual(@as(usize, 1), both.diagnostics.len);
    try testing.expectEqual(DiagnosticKind.conflicting_keys, both.diagnostics[0].kind);
}

test "PI140-P14-config-transport-mismatch" {
    // The transport the entry names has to be the one it uses.
    var mismatch = try parseDocument(testing.allocator, "{\"mcpServers\":{\"a\":{\"url\":\"https://example.com\",\"type\":\"stdio\"}}}", null);
    defer mismatch.deinit();
    try testing.expectEqual(@as(usize, 0), mismatch.servers.len);
    try testing.expectEqual(@as(usize, 1), mismatch.diagnostics.len);
    var buf: [256]u8 = undefined;
    try testing.expectEqualStrings(
        "server \"a\": needs either \"command\" (stdio) or \"url\" (streamable HTTP)",
        renderDiagnostic(mismatch.diagnostics[0], &buf),
    );

    // A transport pi does not know is named as well.
    var unknown = try parseDocument(testing.allocator, "{\"mcpServers\":{\"a\":{\"command\":\"c\",\"type\":\"carrier-pigeon\"}}}", null);
    defer unknown.deinit();
    try testing.expectEqual(@as(usize, 0), unknown.servers.len);
    try testing.expectEqual(@as(usize, 1), unknown.diagnostics.len);
}
