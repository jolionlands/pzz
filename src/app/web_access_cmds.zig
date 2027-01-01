//! Row P23, part B (`P23-CMDS`): the four slash commands, the two shortcuts and
//! the settings/retention files of the owner's `pi-web-access` 0.33.0 package,
//! native.
//!
//! Part A carries the package's four tools and its twelve search backends
//! (`core/tools/plugins/web_access*.zig`, `docs/parity/2026-11-04-p23-web-access.md`).
//! This file carries what the package's extension registers on top of them:
//! `/websearch`, `/curator`, `/google-account` and `/search`
//! (`index.ts:3265-3682`), the `ctrl+shift+s` and `ctrl+shift+w` shortcuts
//! (`index.ts:254`, `:1783-1812`), the `web-search.json` file the package reads
//! as its settings (`index.ts:104`, `utils.ts:12-40`), and the session-side
//! retention: the `web-search-results` custom entry (`index.ts:1167-1176`) and
//! the `web-search-cache/` files (`storage.ts:9-16`, `:294-330`).
//!
//! Every text below is the package's, pinned with `file:line`. Where the
//! package needs a UI pz does not have — the browser curator window
//! (`curator-server.ts`, `curator-page.ts`), the Google account of Gemini Web
//! (`gemini-web.ts`, `chrome-cookies.ts`) and the interactive
//! `ctx.ui.select` — the rest of the command is still implemented and the
//! missing part answers in the package's own words for that part.
const std = @import("std");
const iog = @import("iog");
const plugin = @import("../core/tools/plugin.zig");
const model_access = @import("../core/tools/model_access.zig");
const web_access = @import("../core/tools/plugins/web_access.zig");
const providers = @import("../core/tools/plugins/web_access_search.zig");
const session = @import("../core/session.zig");
const activity = @import("../core/tools/plugins/web_access_activity.zig");
const window = @import("web_access_curator.zig");

const Allocator = std.mem.Allocator;

pub const package_name = "pi-web-access";

/// The four command names, exactly as the package registers them
/// (`index.ts:3265`, `:3528`, `:3570`, `:3618`).
pub const names = [_][]const u8{ "websearch", "curator", "google-account", "search" };

/// One command of the package.
pub const Command = enum { websearch, curator, google_account, search };

const command_map = std.StaticStringMap(Command).initComptime(.{
    .{ "websearch", .websearch },
    .{ "curator", .curator },
    .{ "google-account", .google_account },
    .{ "search", .search },
});

/// The command a slash line names, or null when the line names none of the
/// package's commands.
pub fn commandNamed(name: []const u8) ?Command {
    return command_map.get(name);
}

/// The command's name, as the package registers it.
pub fn commandName(kind: Command) []const u8 {
    return switch (kind) {
        .websearch => "websearch",
        .curator => "curator",
        .google_account => "google-account",
        .search => "search",
    };
}

// ---------------------------------------------------------------------------
// What the package registers: description and usage hint
// ---------------------------------------------------------------------------

/// The `description` the package passes to `pi.registerCommand`, verbatim: Pi
/// shows it in its slash menu.
pub fn description(kind: Command) []const u8 {
    return switch (kind) {
        // index.ts:3266
        .websearch => "Open web search curator",
        // index.ts:3529
        .curator => "Toggle or configure the search curator workflow",
        // index.ts:3571
        .google_account => "Show the active Google account for Gemini Web",
        // index.ts:3619
        .search => "Browse stored web search results",
    };
}

/// The usage syntax the package's own handler accepts. The package registers
/// no `argumentHint` for any of the four (`index.ts:3265-3682`):
/// `pi.registerCommand` is called with `description` and `handler` only, so Pi
/// shows the description alone. The hint pz shows is the syntax the package's
/// own handler and README spell:
///
/// * `/websearch` splits its argument on commas (`index.ts:3272-3274`) and its
///   README documents `/websearch react hooks, next.js caching` (README:378);
/// * `/curator` names its own options in its error text (`index.ts:3549`);
/// * `/google-account` and `/search` take no argument at all.
pub fn argumentHint(kind: Command) []const u8 {
    return switch (kind) {
        .websearch => "[query, query, ...]",
        .curator => "[on|off|summary-review|auto-summary]",
        .google_account => "",
        .search => "[id] [delete]",
    };
}

/// The shortcut a run registers (`index.ts:254`).
pub const Shortcut = enum { curate, activity };

pub const shortcuts = [_]Shortcut{ .curate, .activity };

/// The `description` of `pi.registerShortcut` (`index.ts:1784`, `:1799`).
pub fn shortcutDescription(kind: Shortcut) []const u8 {
    return switch (kind) {
        .curate => "Review search results",
        .activity => "Toggle web search activity",
    };
}

/// `DEFAULT_SHORTCUTS` (`index.ts:254`): the chord the package binds when
/// `web-search.json` names none.
pub fn defaultShortcut(kind: Shortcut) []const u8 {
    return switch (kind) {
        .curate => "ctrl+shift+s",
        .activity => "ctrl+shift+w",
    };
}

// ---------------------------------------------------------------------------
// Availability: the package's commands and shortcuts exist only while the
// package's extension is loaded
// ---------------------------------------------------------------------------

pub const Availability = enum { absent, native };

var g_availability: Availability = .absent;
var g_cwd: ?[]const u8 = null;
var g_agent_dir: ?[]const u8 = null;
var g_store: ?*web_access.Store = null;
var g_http: ?*plugin.Http = null;
var g_env: plugin.Env = .{};
var g_has_ui: bool = false;
var g_now_ms: i64 = 0;
var g_tools_enabled: bool = true;
/// The config a run loaded, and where it came from.
var g_config: ?*const Config = null;
var g_models: ?*const model_access.Access = null;
/// The session the retained results are mirrored into.
var g_session: ?*session.SessionStore = null;
/// The id of that session. The run changes its session (`/resume`, `/fork`,
/// `/new`) and frees the id it had, so the module keeps a copy of its own.
var g_sid_buf: [max_sid_len]u8 = undefined;
var g_sid_len: usize = 0;
var g_sid_set: bool = false;
var g_retention_error: ?[]const u8 = null;

/// The longest session id the module keeps (a Pi session key is a timestamp, an
/// underscore and a 36 character id: 61 bytes).
pub const max_sid_len = 255;

fn currentSid() ?[]const u8 {
    if (!g_sid_set) return null;
    return g_sid_buf[0..g_sid_len];
}

fn setSid(sid: ?[]const u8) error{SessionIdTooLong}!void {
    const value = sid orelse {
        g_sid_set = false;
        g_sid_len = 0;
        return;
    };
    if (value.len > g_sid_buf.len) return error.SessionIdTooLong;
    @memcpy(g_sid_buf[0..value.len], value);
    g_sid_len = value.len;
    g_sid_set = true;
}

pub fn setAvailability(state: Availability) void {
    g_availability = state;
}

pub fn availability() Availability {
    return g_availability;
}

/// True when this run publishes the package's commands and shortcuts.
pub fn published() bool {
    return g_availability == .native;
}

/// The commands and the tools come from one extension: a run without the
/// package has neither.
pub fn availabilityFor(pi_run: bool, package_enabled: bool) Availability {
    return if (pi_run and package_enabled) .native else .absent;
}

/// `isCommandEnabled` (`index.ts:390-400`): the package registers a command
/// only when `commands.<name>.enabled` is not `false`, so a run whose settings
/// disable one has no such command at all.
pub fn commandEnabled(kind: Command) bool {
    const cfg = g_config orelse return true;
    return cfg.commandEnabled(kind);
}

/// True when this run lists and answers the command `name`: the package is
/// loaded and its settings do not disable that one command.
pub fn commandPublished(name: []const u8) bool {
    if (!published()) return false;
    const kind = commandNamed(name) orelse return false;
    return commandEnabled(kind);
}

/// The run's hooks. The slices stay borrowed; the caller restores what it found
/// when the run ends (`snapshot`/`restore`).
pub fn configure(
    cwd: ?[]const u8,
    agent_dir: ?[]const u8,
    store: ?*web_access.Store,
    http: ?*plugin.Http,
    env: plugin.Env,
    now_ms: i64,
    has_ui: bool,
    tools_enabled: bool,
) void {
    detachSettings();
    g_cwd = cwd;
    g_agent_dir = agent_dir;
    g_store = store;
    g_http = http;
    g_env = env;
    g_now_ms = now_ms;
    g_has_ui = has_ui;
    g_tools_enabled = tools_enabled;
    attachSettings();
    attachRetention();
}

/// The session the run mirrors its retained results into, or null for a run
/// with no session file (`--no-session`).
pub fn configureSession(store: ?*session.SessionStore, sid: ?[]const u8) void {
    if (g_store) |web| {
        if (web.on_retain != null) web.on_retain = null;
    }
    g_session = store;
    // An id this module cannot hold is a run with no mirror, not a mirror into
    // the wrong file.
    setSid(sid) catch {
        g_session = null;
        setSid(null) catch {};
    };
    attachRetention();
    syncBranchObserver();
}

/// A record is mirrored only when the run has both a store to keep it in and a
/// session to write it to; `configure` and `configureSession` are called in
/// either order, so both re-check.
fn attachRetention() void {
    const web = g_store orelse return;
    if (g_session == null or !g_sid_set) {
        web.on_retain = null;
        return;
    }
    web.on_retain = .{ .context = null, .func = retainHook };
}

/// The config the run reads; null restores "no file", the package's `{}`
/// (`index.ts:224`).
pub fn setConfig(config: ?*const Config) void {
    g_config = config;
    attachSettings();
}

// The pointer names the run-owned Value field, whose address stays stable when
// Config.save replaces the owned JSON tree. Stores borrow it only while bound.
fn attachSettings() void {
    if (g_store) |store| store.config.settings = if (g_config) |config| &config.root else null;
}

fn detachSettings() void {
    if (g_store) |store| store.config.settings = null;
}

/// Run-owned model access; command scopes restore the prior borrowed owner.
pub fn configureModels(models: ?*const model_access.Access) void {
    g_models = models;
}

pub fn current() ?*const Config {
    return g_config;
}

pub fn clear() void {
    detachSettings();
    g_models = null;
    g_availability = .absent;
    g_cwd = null;
    g_agent_dir = null;
    g_store = null;
    g_http = null;
    g_env = .{};
    g_has_ui = false;
    g_now_ms = 0;
    g_tools_enabled = true;
    g_config = null;
    g_session = null;
    g_sid_set = false;
    g_sid_len = 0;
    g_retention_error = null;
    activity.clear();
    syncBranchObserver();
}

/// What a run found in the process-global state, so it can put it back.
pub const Snapshot = struct {
    models: ?*const model_access.Access = null,
    availability: Availability,
    cwd: ?[]const u8,
    agent_dir: ?[]const u8,
    store: ?*web_access.Store,
    http: ?*plugin.Http,
    env: plugin.Env,
    has_ui: bool,
    now_ms: i64,
    tools_enabled: bool,
    config: ?*const Config,
    session: ?*session.SessionStore,
    /// The session id, by value: the module's own buffer changes under it.
    sid_buf: [max_sid_len]u8,
    sid_len: usize,
    sid_set: bool,
};

pub fn snapshot() Snapshot {
    return .{
        .models = g_models,
        .availability = g_availability,
        .cwd = g_cwd,
        .agent_dir = g_agent_dir,
        .store = g_store,
        .http = g_http,
        .env = g_env,
        .has_ui = g_has_ui,
        .now_ms = g_now_ms,
        .tools_enabled = g_tools_enabled,
        .config = g_config,
        .session = g_session,
        .sid_buf = g_sid_buf,
        .sid_len = g_sid_len,
        .sid_set = g_sid_set,
    };
}

pub fn restore(state: Snapshot) void {
    detachSettings();
    g_models = state.models;
    g_availability = state.availability;
    g_cwd = state.cwd;
    g_agent_dir = state.agent_dir;
    g_store = state.store;
    g_http = state.http;
    g_env = state.env;
    g_has_ui = state.has_ui;
    g_now_ms = state.now_ms;
    g_tools_enabled = state.tools_enabled;
    g_config = state.config;
    g_session = state.session;
    g_sid_buf = state.sid_buf;
    g_sid_len = state.sid_len;
    g_sid_set = state.sid_set;
    attachSettings();
    syncBranchObserver();
}

// ---------------------------------------------------------------------------
// `web-search.json`: the path (`utils.ts:12-40`) and the keys
// ---------------------------------------------------------------------------

/// `getWebSearchConfigDir` + `getWebSearchConfigPath` (`utils.ts:12-40`).
///
/// The package prefers `PI_CODING_AGENT_DIR`, then `$XDG_CONFIG_HOME/pi`, then
/// the legacy `~/.pi`, and in each case only a directory that already holds a
/// `web-search.json` wins over the next candidate (`existsSync` in
/// `getWebSearchConfigDir`). pz's backend texts name the path part A resolved
/// (`providers.configPath`), so a run reads that file when it is there and the
/// legacy file only when the tool's own path is missing — the two rules agree
/// on every path that exists.
pub fn configPath(alloc: Allocator, env: plugin.Env) Allocator.Error![]u8 {
    const primary = try providers.configPath(alloc, env);
    errdefer alloc.free(primary);
    if (pathExists(primary)) return primary;
    const home = homeDir(env) orelse return primary;
    const legacy = std.fs.path.join(alloc, &.{ home, ".pi", "web-search.json" }) catch return primary;
    if (pathExists(legacy)) {
        alloc.free(primary);
        return legacy;
    }
    alloc.free(legacy);
    return primary;
}

fn homeDir(env: plugin.Env) ?[]const u8 {
    if (env.get("HOME")) |home| return home;
    return env.get("USERPROFILE");
}

fn pathExists(path: []const u8) bool {
    return iog.pathExistsAbsolute(path);
}

/// The parsed settings file. `root` is `.null` when the file is not there, the
/// package's `{}` (`index.ts:224`); `error_text` carries the package's own
/// message when the file exists and does not parse (`index.ts:215`, `:218`).
pub const Config = struct {
    alloc: Allocator,
    path: []u8,
    root: std.json.Value = .null,
    /// `""` when the file parsed (or is absent).
    error_text: []const u8 = "",

    pub fn load(alloc: Allocator, env: plugin.Env) !Config {
        const path = try configPath(alloc, env);
        var out: Config = .{ .alloc = alloc, .path = path };
        errdefer out.deinit();
        const file = iog.openFileAbsolute(path, .{}) catch |err| switch (err) {
            error.FileNotFound, error.NotDir => return out,
            else => return err,
        };
        defer iog.close(file);
        const bytes = iog.readFileAllocHandle(alloc, file, 4 * 1024 * 1024) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => {
                out.error_text = try std.fmt.allocPrint(alloc, "Failed to parse {s}", .{path});
                return out;
            },
        };
        defer alloc.free(bytes);
        const parsed = parseWebJson(alloc, bytes) catch |err| switch (err) {
            error.OutOfMemory, error.LimitExceeded => return err,
            else => {
                out.error_text = try std.fmt.allocPrint(alloc, "Failed to parse {s}", .{path});
                return out;
            },
        };
        defer parsed.deinit();
        switch (parsed.value) {
            .object => out.root = try dupeValue(alloc, parsed.value),
            else => out.error_text = try std.fmt.allocPrint(alloc, "Invalid config in {s}: expected a JSON object", .{path}),
        }
        return out;
    }

    pub fn deinit(self: *Config) void {
        self.alloc.free(self.path);
        freeValue(self.alloc, self.root);
        if (self.error_text.len != 0) self.alloc.free(self.error_text);
        self.* = undefined;
    }

    /// A string key of the root object, trimmed empty values to null the way
    /// `normalize` does (`credential-source.ts:96-100`).
    pub fn string(self: *const Config, key: []const u8) ?[]const u8 {
        return objectString(self.root, key);
    }

    /// A string inside a nested object (`fetch.defaultMode`,
    /// `webSearch.allowedProviders`, ...).
    pub fn nested(self: *const Config, outer: []const u8, inner: []const u8) ?std.json.Value {
        const root = switch (self.root) {
            .object => |object| object,
            else => return null,
        };
        const value = root.get(outer) orelse return null;
        return switch (value) {
            .object => |object| object.get(inner),
            else => null,
        };
    }

    pub fn boolean(self: *const Config, key: []const u8) ?bool {
        const root = switch (self.root) {
            .object => |object| object,
            else => return null,
        };
        return switch (root.get(key) orelse return null) {
            .bool => |value| value,
            else => null,
        };
    }

    /// `toolNames`, `workflow`, `searchProvider`/`provider`, ... — the raw value
    /// of a root key.
    pub fn get(self: *const Config, key: []const u8) ?std.json.Value {
        const root = switch (self.root) {
            .object => |object| object,
            else => return null,
        };
        return root.get(key);
    }

    /// `webSearch.allowedProviders`: the provider ids the config allows, or an
    /// empty slice when the key is absent (`index.ts:1083-1087`).
    pub fn allowedProviders(self: *const Config, alloc: Allocator) Allocator.Error![]const []const u8 {
        const value = self.nested("webSearch", "allowedProviders") orelse return &.{};
        const array = switch (value) {
            .array => |array| array,
            else => return &.{},
        };
        var out: std.ArrayList([]const u8) = .empty;
        errdefer out.deinit(alloc);
        for (array.items) |item| switch (item) {
            .string => |text| if (text.len != 0) try out.append(alloc, text),
            else => {},
        };
        return out.toOwnedSlice(alloc);
    }

    /// `commands.<name>.enabled`: the package skips a command whose entry is
    /// `false` (`isCommandEnabled`, `index.ts:390-400`).
    pub fn commandEnabled(self: *const Config, kind: Command) bool {
        return switch (self.nested("commands", commandName(kind)) orelse return true) {
            .object => |object| switch (object.get("enabled") orelse return true) {
                .bool => |value| value,
                else => true,
            },
            else => true,
        };
    }

    /// `shortcuts.curate` / `shortcuts.activity` (`index.ts:1114-1115`).
    pub fn shortcut(self: *const Config, kind: Shortcut) []const u8 {
        const key = switch (kind) {
            .curate => "curate",
            .activity => "activity",
        };
        return objectString(self.nestedValue("shortcuts"), key) orelse defaultShortcut(kind);
    }

    fn nestedValue(self: *const Config, key: []const u8) std.json.Value {
        return self.get(key) orelse .null;
    }

    /// `workflow` (`index.ts:3535`).
    pub fn workflow(self: *const Config) ?[]const u8 {
        return self.string("workflow");
    }

    /// `searchProvider ?? provider` (`index.ts:3290-3292`): the provider the
    /// tools and `/websearch` use when the call does not name one.
    pub fn providerSelection(self: *const Config, alloc: Allocator) Allocator.Error![]const []const u8 {
        const value = self.get("searchProvider") orelse self.get("provider") orelse return &.{};
        switch (value) {
            .string => |text| {
                const trimmed_text = std.mem.trim(u8, text, " \t\r\n");
                if (trimmed_text.len == 0) return &.{};
                const one = try alloc.alloc([]const u8, 1);
                one[0] = trimmed_text;
                return one;
            },
            .array => |array| {
                var out: std.ArrayList([]const u8) = .empty;
                errdefer out.deinit(alloc);
                for (array.items) |item| switch (item) {
                    .string => |text| {
                        const trimmed_text = std.mem.trim(u8, text, " \t\r\n");
                        if (trimmed_text.len != 0) try out.append(alloc, trimmed_text);
                    },
                    else => {},
                };
                return out.toOwnedSlice(alloc);
            },
            else => return &.{},
        }
    }

    /// The value of the `web-search.json` key that holds a provider's
    /// credential or base URL, with the `$VAR` form `credential-source.ts`
    /// resolves (`:104`, `:150-160`). Null when the file has no such key or
    /// holds an empty value.
    pub fn configured(self: *const Config, key: []const u8, env: plugin.Env) ?[]const u8 {
        const raw = self.string(key) orelse return null;
        if (raw.len > 1 and raw[0] == '$') {
            if (raw[1] == '$') return raw[1..];
            const name = if (raw[1] == '{')
                std.mem.trimEnd(u8, raw[2..], "}")
            else
                raw[1..];
            if (name.len == 0) return null;
            const value = env.get(name) orelse return null;
            return if (value.len == 0) null else value;
        }
        if (raw.len > 1 and raw[0] == '!') return null;
        return raw;
    }

    /// `saveConfig` (`index.ts:228-238`): read the file, set the keys, write it
    /// back with a two-space indent and a trailing newline, creating the
    /// directory when it is missing.
    pub fn save(self: *Config, updates: []const Update) !void {
        if (self.error_text.len != 0) return error.InvalidConfig;
        try self.saveRaw(updates);
    }

    fn saveRaw(self: *Config, updates: []const Update) !void {
        if (std.fs.path.dirname(self.path)) |dir| iog.makePath(std.Io.Dir.cwd(), dir) catch {};
        var arena_state = std.heap.ArenaAllocator.init(self.alloc);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        var root: std.json.Value = .{ .object = .{} };
        if (pathExists(self.path)) {
            const file = try iog.openFileAbsolute(self.path, .{ .mode = .read_only });
            defer iog.close(file);
            const bytes = try iog.readFileAllocHandle(arena, file, 4 * 1024 * 1024);
            root = try @import("../core/session/pi_json.zig").parseLeaky(arena, bytes, .{ .max_bytes = max_cache_bytes, .max_work_bytes = max_cache_bytes * 16 });
            if (root != .object) return error.InvalidConfig;
        }
        for (updates) |update| {
            try root.object.put(arena, update.key, update.value);
        }
        const text = try @import("../core/tools/pi_args.zig").projectedAlloc(arena, root, .{ .whitespace = .indent_2 });
        // Complete every owned allocation before the file or live root changes.
        const owned_root = try dupeValue(self.alloc, root);
        errdefer freeValue(self.alloc, owned_root);
        const file = try iog.createFileAbsolute(self.path, .{ .truncate = true });
        defer iog.close(file);
        try iog.fileWriteAll(file, text);
        try iog.fileWriteAll(file, "\n");
        // The run's own copy follows the file it writes.
        const previous = self.root;
        self.root = owned_root;
        freeValue(self.alloc, previous);
    }
};

pub const Update = struct { key: []const u8, value: std.json.Value };

fn objectString(value: std.json.Value, key: []const u8) ?[]const u8 {
    const object = switch (value) {
        .object => |object| object,
        else => return null,
    };
    const item = object.get(key) orelse return null;
    return switch (item) {
        .string => |text| blk: {
            const trimmed_text = std.mem.trim(u8, text, " \t\r\n");
            break :blk if (trimmed_text.len == 0) null else trimmed_text;
        },
        else => null,
    };
}

pub fn dupeValue(alloc: Allocator, value: std.json.Value) Allocator.Error!std.json.Value {
    return switch (value) {
        .null, .bool, .integer, .float => value,
        .number_string => |text| .{ .number_string = try alloc.dupe(u8, text) },
        .string => |text| .{ .string = try alloc.dupe(u8, text) },
        .array => |array| blk: {
            var out = std.json.Array.init(alloc);
            errdefer freeValue(alloc, .{ .array = out });
            try out.ensureTotalCapacity(array.items.len);
            for (array.items) |item| out.appendAssumeCapacity(try dupeValue(alloc, item));
            break :blk .{ .array = out };
        },
        .object => |object| blk: {
            var out: std.json.ObjectMap = .empty;
            errdefer freeValue(alloc, .{ .object = out });
            var it = object.iterator();
            while (it.next()) |entry| {
                const key = try alloc.dupe(u8, entry.key_ptr.*);
                errdefer alloc.free(key);
                const child = try dupeValue(alloc, entry.value_ptr.*);
                errdefer freeValue(alloc, child);
                try out.put(alloc, key, child);
            }
            break :blk .{ .object = out };
        },
    };
}

fn freeValue(alloc: Allocator, value: std.json.Value) void {
    switch (value) {
        .null, .bool, .integer, .float => {},
        .number_string => |text| alloc.free(text),
        .string => |text| alloc.free(text),
        .array => |array| {
            for (array.items) |item| freeValue(alloc, item);
            var copy = array;
            copy.deinit();
        },
        .object => |object| {
            var copy = object;
            var it = copy.iterator();
            while (it.next()) |entry| {
                alloc.free(entry.key_ptr.*);
                freeValue(alloc, entry.value_ptr.*);
            }
            copy.deinit(alloc);
        },
    }
}

/// The `web-search.json` key that holds a backend's base URL (`searxngBaseUrl`,
/// `firecrawlBaseUrl`), or null for a provider whose endpoint is a constant
/// (`utils.ts:63-104`).
pub fn baseUrlKey(id: []const u8) ?[]const u8 {
    const requirement = providers.requirement(id) orelse return null;
    return requirement.config_key;
}

/// The environment the package's backends see: the process's own variables
/// first, then the keys of the run's `web-search.json`
/// (`credential-source.ts:196`: `normalize(options.environmentValue) ?? source`).
pub const BackendEnv = struct {
    /// The process environment, pz's own lookup.
    base: plugin.Env = .{},
    config: ?*const Config = null,

    pub fn env(self: *const BackendEnv) plugin.Env {
        return .{ .context = self, .get_fn = get, .get_owned_fn = getOwned, .snapshot_fn = snapshotEnv };
    }

    fn snapshotEnv(context: ?*const anyopaque, alloc: Allocator) plugin.Env.SnapshotError!std.process.Environ.Map {
        const self: *const BackendEnv = @ptrCast(@alignCast(context orelse return error.SnapshotUnavailable));
        return self.base.snapshot(alloc);
    }

    fn get(context: ?*const anyopaque, name: []const u8) ?[]const u8 {
        const self: *const BackendEnv = @ptrCast(@alignCast(context orelse return null));
        if (self.base.get(name)) |value| {
            if (value.len != 0) return value;
        }
        const config = self.config orelse return null;
        const requirement = providers.requirementFor(name) orelse return null;
        return config.configured(requirement, self.base);
    }

    /// The same read, owned. The run hands this `Env` to the tools that spawn a
    /// program (ssh, memory, mstore), and a Windows `PATH` is longer than the
    /// borrowed read's buffer: the owned read is what keeps it whole.
    fn getOwned(context: ?*const anyopaque, alloc: Allocator, name: []const u8) error{OutOfMemory}!?[]u8 {
        const self: *const BackendEnv = @ptrCast(@alignCast(context orelse return null));
        if (try self.base.getOwned(alloc, name)) |value| {
            if (value.len != 0) return value;
            alloc.free(value);
        }
        const config = self.config orelse return null;
        const requirement = providers.requirementFor(name) orelse return null;
        // The file's value is a string the parsed JSON owns, so it is copied
        // out rather than borrowed from a read that the next one overwrites.
        const configured = config.configured(requirement, self.base) orelse return null;
        return try alloc.dupe(u8, configured);
    }
};

// ---------------------------------------------------------------------------
// The context and the reply
// ---------------------------------------------------------------------------

pub const Error = anyerror;

pub const Ctx = struct {
    models: ?*const model_access.Access = null,
    alloc: Allocator,
    /// The run's retained web results.
    store: ?*web_access.Store = null,
    /// The run's settings, when it has a `web-search.json`.
    config: ?*const Config = null,
    /// The transport `/websearch` searches over.
    http: ?*plugin.Http = null,
    /// The environment the backends read their credentials from.
    env: plugin.Env = .{},
    now_ms: i64 = 0,
    has_ui: bool = false,
    /// True when the package's tools are active; `--offline` keeps them out,
    /// and `/websearch` then answers without a backend rather than searching.
    tools_enabled: bool = true,

    pub fn fromGlobals(alloc: Allocator) Ctx {
        return .{
            .models = g_models,
            .alloc = alloc,
            .store = g_store,
            .config = g_config,
            .http = g_http,
            .env = g_env,
            .now_ms = if (g_now_ms != 0) g_now_ms else iog.unixMilli(),
            .has_ui = g_has_ui,
            .tools_enabled = g_tools_enabled,
        };
    }

    /// The config, or `{}` when the run read none (`index.ts:224`).
    pub fn settings(self: Ctx) ?*const Config {
        return self.config;
    }
};

pub const Reply = struct {
    /// Owned by the caller's allocator.
    text: []u8,
    /// The package sends these through `ctx.ui.notify(…, "error")`.
    is_error: bool = false,
};

/// Runs one command. Every failure a command can meet is answered in its text,
/// the way the package's handlers do; only running out of memory fails.
pub fn execute(ctx: Ctx, kind: Command, arg: []const u8) Error!Reply {
    var arena_state = std.heap.ArenaAllocator.init(ctx.alloc);
    defer arena_state.deinit();
    var scoped = ctx;
    scoped.alloc = arena_state.allocator();
    const reply = try executeIn(scoped, kind, arg);
    return .{ .text = try ctx.alloc.dupe(u8, reply.text), .is_error = reply.is_error };
}

fn executeIn(ctx: Ctx, kind: Command, arg: []const u8) Error!Reply {
    return switch (kind) {
        .websearch => try websearch(ctx, arg),
        .curator => try curator(ctx, arg),
        .google_account => try googleAccount(ctx),
        .search => try search(ctx, arg),
    };
}

fn replyText(a: Allocator, value: []const u8, is_error: bool) Error!Reply {
    return .{ .text = try a.dupe(u8, value), .is_error = is_error };
}

fn trimmed(value: []const u8) []const u8 {
    return std.mem.trim(u8, value, " \t\r\n");
}

// ---------------------------------------------------------------------------
// `/websearch` (`index.ts:3265-3527`)
// ---------------------------------------------------------------------------

/// The notify the handler opens with (`index.ts:3302`).
pub const opening_text = "Opening web search curator...";

/// The notify of a curator whose browser did not open, without the URL the
/// package interpolates (`index.ts:3475-3476`): pz runs no curator server, so
/// there is no URL to name.
pub const curator_unavailable_text = "Search curator is running, but the browser did not open automatically.";

/// `normalizeQueryList(raw.split(","))`: the queries of a `/websearch` line.
/// The package trims each entry and drops the empties (`index.ts:3272-3274`,
/// `:307-331`).
pub fn parseQueries(alloc: Allocator, raw: []const u8) Allocator.Error![][]const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    errdefer out.deinit(alloc);
    var it = std.mem.splitScalar(u8, raw, ',');
    while (it.next()) |part| {
        const one = trimmed(part);
        if (one.len == 0) continue;
        try out.append(alloc, one);
    }
    return out.toOwnedSlice(alloc);
}

fn websearch(ctx: Ctx, arg: []const u8) Error!Reply {
    const a = ctx.alloc;
    const config = ctx.settings();
    var out: std.Io.Writer.Allocating = .init(a);
    defer out.deinit();
    // `ctx.ui.notify("Opening web search curator...", "info")`.
    try out.writer.print("{s}\n", .{opening_text});

    const queries = try parseQueries(a, arg);
    if (queries.len == 0) {
        // The curator page was the query form; without it there is nothing to
        // search, and the package's own fallback notify says the curator has
        // to be opened by hand.
        try out.writer.print("{s}\n", .{curator_unavailable_text});
        return .{ .text = try out.toOwnedSlice() };
    }
    const store = ctx.store orelse {
        // No store, no curator: the package's own failure branch
        // (`index.ts:3522`), with pz's reason.
        try out.writer.writeAll("Failed to open curator: the run has no search transport\n");
        return .{ .text = try out.toOwnedSlice(), .is_error = true };
    };
    const http = ctx.http orelse {
        try out.writer.writeAll("Failed to open curator: the run has no search transport\n");
        return .{ .text = try out.toOwnedSlice(), .is_error = true };
    };
    // `--offline` is pz's own promise: a command that would search does not.
    // The package has no such switch; its own failure branch names the reason
    // (`index.ts:3522`).
    if (!ctx.tools_enabled) {
        try out.writer.writeAll("Failed to open curator: the run is offline\n");
        return .{ .text = try out.toOwnedSlice(), .is_error = true };
    }

    // The queries the command runs, with the configured provider and no
    // override, exactly as `onSubmit` submits them (`index.ts:3354-3378`).
    var args: std.Io.Writer.Allocating = .init(a);
    defer args.deinit();
    try args.writer.writeAll("{\"queries\":[");
    for (queries, 0..) |query, i| {
        if (i != 0) try args.writer.writeByte(',');
        try writeJsonString(&args.writer, query);
    }
    try args.writer.writeByte(']');
    if (config) |cfg| {
        const selection = try cfg.providerSelection(a);
        if (selection.len == 1) {
            try args.writer.writeAll(",\"provider\":");
            try writeJsonString(&args.writer, selection[0]);
        } else if (selection.len > 1) {
            try args.writer.writeAll(",\"provider\":[");
            for (selection, 0..) |id, i| {
                if (i != 0) try args.writer.writeByte(',');
                try writeJsonString(&args.writer, id);
            }
            try args.writer.writeByte(']');
        }
    }
    try args.writer.writeByte('}');

    var parsed = try parseWebJson(a, args.written());
    defer parsed.deinit();
    const plugin_ctx: plugin.Ctx = .{
        .models = ctx.models,
        .alloc = a,
        .http = http,
        .env = ctx.env,
        .web_access = store,
        .now_ms = ctx.now_ms,
    };
    const outcome = web_access.search.handler(&plugin_ctx, parsed.value) catch |err| {
        const message = @errorName(err);
        try out.writer.print("Failed to open curator: {s}\n", .{message});
        return .{ .text = try out.toOwnedSlice(), .is_error = true };
    };
    defer outcome.deinit(a);
    try out.writer.writeAll(outcome.text);
    if (outcome.text.len == 0 or outcome.text[outcome.text.len - 1] != '\n') try out.writer.writeByte('\n');
    return .{ .text = try out.toOwnedSlice(), .is_error = outcome.is_err };
}

fn writeJsonString(writer: *std.Io.Writer, value: []const u8) !void {
    try @import("../core/tools/pi_args.zig").writeJsonString(writer, value);
}

/// The shared Pi JSON decoder accepts JS lone UTF-16 units as WTF-8.
/// Own its arena exactly as std.json.Parsed does, including parser failure.
fn parseWebJson(alloc: Allocator, json: []const u8) !std.json.Parsed(std.json.Value) {
    const arena = try alloc.create(std.heap.ArenaAllocator);
    arena.* = .init(alloc);
    errdefer {
        arena.deinit();
        alloc.destroy(arena);
    }
    return .{
        .arena = arena,
        .value = try @import("../core/session/pi_json.zig").parseLeaky(arena.allocator(), json, .{ .max_bytes = max_cache_bytes, .max_work_bytes = max_cache_bytes * 16 }),
    };
}

fn storedTimestamp(value: std.json.Value) ?i64 {
    const number: f64 = switch (value) {
        .integer => |n| return n,
        .float => |n| n,
        .number_string => |text| std.fmt.parseFloat(f64, text) catch return null,
        else => return null,
    };
    if (!std.math.isFinite(number) or number < -9223372036854775808.0 or number >= 9223372036854775808.0) return null;
    return @intFromFloat(number);
}

// ---------------------------------------------------------------------------
// `/curator` (`index.ts:3528-3568`)
// ---------------------------------------------------------------------------

/// `resolveWebSearchWorkflow` (`curator-run.ts:5-12`): the three workflows, and
/// `none` for anything else, including a run with no UI.
pub fn resolveWorkflow(input: ?[]const u8) []const u8 {
    const value = if (input) |raw| trimmed(raw) else "";
    if (std.mem.eql(u8, value, "auto-summary")) return "auto-summary";
    if (std.mem.eql(u8, value, "none")) return "none";
    if (std.mem.eql(u8, value, "summary-review")) return "summary-review";
    return "none";
}

/// The label the command sends back for a workflow (`index.ts:3558-3562`).
pub fn curatorLabel(workflow: []const u8) []const u8 {
    if (std.mem.eql(u8, workflow, "none")) return "Curator disabled — web_search will return raw results";
    if (std.mem.eql(u8, workflow, "auto-summary")) return "Auto-summary enabled — web_search will generate a summary without opening the curator";
    return "Curator enabled — web_search will open curator and auto-generate a summary draft";
}

fn curator(ctx: Ctx, arg: []const u8) Error!Reply {
    const a = ctx.alloc;
    const raw = arg;
    const value = trimmed(raw);
    var lower_buf: [64]u8 = undefined;
    const arg_lower = if (value.len <= lower_buf.len) blk: {
        for (value, 0..) |byte, i| lower_buf[i] = std.ascii.toLower(byte);
        break :blk lower_buf[0..value.len];
    } else value;

    var workflow: []const u8 = undefined;
    if (arg_lower.len == 0) {
        // The current workflow, then the other side of the toggle
        // (`index.ts:3534-3536`).
        const current_workflow = if (ctx.settings()) |cfg| resolveWorkflow(cfg.workflow()) else "none";
        workflow = if (std.mem.eql(u8, current_workflow, "none")) "summary-review" else "none";
    } else if (std.mem.eql(u8, arg_lower, "on")) {
        workflow = "summary-review";
    } else if (std.mem.eql(u8, arg_lower, "off")) {
        workflow = "none";
    } else if (std.mem.eql(u8, arg_lower, "none") or
        std.mem.eql(u8, arg_lower, "summary-review") or
        std.mem.eql(u8, arg_lower, "auto-summary"))
    {
        workflow = arg_lower;
    } else {
        // index.ts:3549
        return .{
            .text = try std.fmt.allocPrint(a, "Unknown option: {s}. Use on, off, summary-review, or auto-summary.", .{arg_lower}),
            .is_error = true,
        };
    }

    if (ctx.settings()) |cfg| {
        @constCast(cfg).save(&.{.{ .key = "workflow", .value = .{ .string = workflow } }}) catch |err| {
            // index.ts:3555
            return .{
                .text = try std.fmt.allocPrint(a, "Failed to save config: {s}", .{@errorName(err)}),
                .is_error = true,
            };
        };
    }
    return .{ .text = try a.dupe(u8, curatorLabel(workflow)) };
}

// ---------------------------------------------------------------------------
// `/google-account` (`index.ts:3570-3616`)
// ---------------------------------------------------------------------------

/// `isBrowserCookieAccessAllowed`'s refusal (`index.ts:3575-3577`).
pub fn cookiesDisabledText(alloc: Allocator, config_path: []const u8) Allocator.Error![]u8 {
    return std.fmt.allocPrint(alloc, "Gemini Web browser cookie access is disabled. Set allowBrowserCookies: true in {s} to enable it.", .{config_path});
}

/// The package's text for a Gemini Web with no usable session: pz cannot read
/// a Chromium cookie jar (`chrome-cookies.ts`), and this is the sentence the
/// package answers when no diagnostic names a profile (`index.ts:3592`).
pub const gemini_unavailable_text = "Gemini Web is unavailable. Sign into gemini.google.com in a supported Chromium-based browser.";

fn googleAccount(ctx: Ctx) Error!Reply {
    const a = ctx.alloc;
    const config = ctx.settings();
    const allowed = if (config) |cfg| cfg.boolean("allowBrowserCookies") orelse false else false;
    if (!allowed) {
        const path = if (config) |cfg| cfg.path else try providers.configPath(a, ctx.env);
        return .{ .text = try cookiesDisabledText(a, path) };
    }
    return .{ .text = try a.dupe(u8, gemini_unavailable_text) };
}

// ---------------------------------------------------------------------------
// `/search` (`index.ts:3618-3682`)
// ---------------------------------------------------------------------------

/// `No stored search results` (`index.ts:3623`).
pub const no_results_text = "No stored search results";

/// The title of the package's first `ctx.ui.select` (`index.ts:3626`).
pub const select_title = "Stored Search Results";

/// `[id6]` at the head of every option row (`index.ts:3636-3643`).
pub fn shortId(id: []const u8) []const u8 {
    return id[0..@min(id.len, 6)];
}

/// The age column of a row (`index.ts:3631-3632`): minutes under an hour, then
/// whole hours.
pub fn ageText(alloc: Allocator, now_ms: i64, at_ms: i64) Error![]u8 {
    const minutes: i64 = @divFloor(@max(now_ms - at_ms, 0), 60_000);
    if (minutes < 60) return std.fmt.allocPrint(alloc, "{d}m ago", .{minutes});
    return std.fmt.allocPrint(alloc, "{d}h ago", .{@divFloor(minutes, 60)});
}

/// One row of the stored-results list (`index.ts:3633-3643`).
pub fn optionRow(alloc: Allocator, record: *const web_access.Record, now_ms: i64) Error![]u8 {
    const age = try ageText(alloc, now_ms, record.at_ms);
    defer alloc.free(age);
    switch (record.kind) {
        .search => return std.fmt.allocPrint(alloc, "[{s}] \"{s}\" ({d} queries) - {s}", .{
            shortId(record.id),
            if (record.queries.len != 0) record.queries[0].query else "unknown",
            record.queries.len,
            age,
        }),
        .fetched => return std.fmt.allocPrint(alloc, "[{s}] {d} URLs fetched - {s}", .{ shortId(record.id), record.urls.len, age }),
        .research => return std.fmt.allocPrint(alloc, "[{s}] research - {s}", .{ shortId(record.id), age }),
    }
}

/// `deleteResult`'s cache cleanup (`storage.ts:427-445`): the fetched content's
/// file goes with the record. A missing file is not an error.
fn deleteCacheFile(a: Allocator, id: []const u8) void {
    const dir = fetchCacheDir(a, g_env) catch return;
    defer a.free(dir);
    const name = std.fmt.allocPrint(a, "{s}.json", .{id}) catch return;
    defer a.free(name);
    const path = std.fs.path.join(a, &.{ dir, name }) catch return;
    defer a.free(path);
    const open = std.Io.Dir.openDirAbsolute(iog.get(), dir, .{}) catch return;
    defer open.close(iog.get());
    open.deleteFile(iog.get(), name) catch {};
}

/// The `View details` text (`index.ts:3655-3678`).
pub fn detailsText(alloc: Allocator, record: *const web_access.Record, now_ms: i64) Error![]u8 {
    var out: std.Io.Writer.Allocating = .init(alloc);
    defer out.deinit();
    const kind = switch (record.kind) {
        .search => "search",
        .fetched => "fetch",
        .research => "research",
    };
    const age: i64 = @divFloor(@max(now_ms - record.at_ms, 0), 60_000);
    try out.writer.print("ID: {s}\nType: {s}\nAge: {d}m\n\n", .{ record.id, kind, age });
    if (record.kind == .search) {
        try out.writer.writeAll("Queries:\n");
        const shown = @min(record.queries.len, 10);
        for (record.queries[0..shown]) |query| {
            try out.writer.print("- \"{s}\" ({d} results)\n", .{ query.query, query.results.len });
        }
        if (record.queries.len > 10) try out.writer.print("... and {d} more\n", .{record.queries.len - 10});
    }
    if (record.kind == .fetched) {
        try out.writer.writeAll("URLs:\n");
        const shown = @min(record.urls.len, 10);
        for (record.urls[0..shown]) |url| {
            const display = if (url.url.len > 50)
                try std.fmt.allocPrint(alloc, "{s}...", .{url.url[0..47]})
            else
                try alloc.dupe(u8, url.url);
            defer alloc.free(display);
            if (url.@"error") |error_text| {
                try out.writer.print("- {s} ({s})\n", .{ display, error_text });
            } else {
                try out.writer.print("- {s} ({d} chars)\n", .{ display, web_access.utf16Length(url.content) });
            }
        }
        if (record.urls.len > 10) try out.writer.print("... and {d} more\n", .{record.urls.len - 10});
    }
    return out.toOwnedSlice();
}

fn search(ctx: Ctx, arg: []const u8) Error!Reply {
    const a = ctx.alloc;
    const store = ctx.store orelse return replyText(a, no_results_text, false);
    store.enter();
    defer store.leave();
    const now = ctx.now_ms;
    if (!hasRecords(store)) return replyText(a, no_results_text, false);

    var words_buf: [16][]const u8 = @splat("");
    var word_count: usize = 0;
    var it = std.mem.tokenizeAny(u8, arg, " \t\r\n");
    while (it.next()) |word| {
        if (word_count == words_buf.len) break;
        words_buf[word_count] = word;
        word_count += 1;
    }

    // No argument, and no terminal to ask in (print and RPC runs, the
    // line-mode TUI): the list the package's first `ctx.ui.select` shows
    // (`index.ts:3626-3646`) is the command's output. The interactive TUI opens
    // the select itself (`selectRows`), and never gets here.
    if (word_count == 0) {
        var out: std.Io.Writer.Allocating = .init(a);
        defer out.deinit();
        try out.writer.print("{s}\n", .{select_title});
        store.hold();
        defer store.release();
        for (store.records.items) |record| {
            const row = try optionRow(a, record, now);
            defer a.free(row);
            try out.writer.print("{s}\n", .{row});
        }
        return .{ .text = try out.toOwnedSlice() };
    }

    // `/search <id> [delete]`: the two selects' answers given as arguments.
    const record = recordWithPrefix(store, words_buf[0]) orelse return replyText(a, no_results_text, false);
    const action = if (word_count > 1 and std.mem.eql(u8, words_buf[1], "delete")) action_delete else action_view;
    return (try chosenAction(ctx, record.id, action)) orelse replyText(a, no_results_text, false);
}

// ---------------------------------------------------------------------------
// `/search`'s two `ctx.ui.select` steps (`index.ts:3641-3682`)
// ---------------------------------------------------------------------------

/// True when the run has a stored result to ask about: with none the package
/// notifies `No stored search results` and asks nothing (`index.ts:3621-3626`).
pub fn hasStoredResults() bool {
    return hasRecords(g_store orelse return false);
}

fn hasRecords(store: *const web_access.Store) bool {
    store.hold();
    defer store.release();
    return store.records.items.len != 0;
}

/// The second select's two options (`index.ts:3650`).
pub const action_view = "View details";
pub const action_delete = "Delete";
pub const select_actions = [_][]const u8{ action_view, action_delete };

/// The second select's title: `Result ${selected.id.slice(0, 6)}`
/// (`index.ts:3651`).
pub fn actionTitle(alloc: Allocator, id: []const u8) Allocator.Error![]u8 {
    return std.fmt.allocPrint(alloc, "Result {s}", .{shortId(id)});
}

/// The options of the first select: one row per stored result, in the order the
/// package's `getAllResults()` lists them (`index.ts:3628-3639`). Owned by the
/// caller; empty when nothing is stored (the package notifies
/// `No stored search results` and asks nothing, `index.ts:3623`).
pub fn selectRows(alloc: Allocator, store: *const web_access.Store, now_ms: i64) Error![][]u8 {
    var rows: std.ArrayList([]u8) = .empty;
    errdefer {
        for (rows.items) |row| alloc.free(row);
        rows.deinit(alloc);
    }
    store.hold();
    defer store.release();
    for (store.records.items) |record| try rows.append(alloc, try optionRow(alloc, record, now_ms));
    return rows.toOwnedSlice(alloc);
}

/// `choice.match(/^\[([a-z0-9]+)\]/)` (`index.ts:3644-3645`): the id prefix an
/// option row starts with, or null when the row does not start with one.
pub fn selectionPrefix(row: []const u8) ?[]const u8 {
    if (row.len < 3 or row[0] != '[') return null;
    var end: usize = 1;
    while (end < row.len and (std.ascii.isLower(row[end]) or std.ascii.isDigit(row[end]))) end += 1;
    if (end == 1 or end >= row.len or row[end] != ']') return null;
    return row[1..end];
}

/// `results.find((r) => r.id.startsWith(match[1]))` (`index.ts:3647`): the first
/// stored result whose id starts with `prefix`. Two results made within the
/// same second share their first six characters, and the package then acts on
/// the first of them; so does this. The caller has entered the store.
pub fn recordWithPrefix(store: *const web_access.Store, prefix: []const u8) ?*const web_access.Record {
    store.hold();
    defer store.release();
    for (store.records.items) |record| {
        if (std.mem.startsWith(u8, record.id, prefix)) return record;
    }
    return null;
}

/// What the second select's choice does (`index.ts:3653-3682`): `Delete` removes
/// the result (and its cache file, `storage.ts:427-445`) and notifies
/// `Deleted <id6>`; `View details` notifies the details. Any other choice (a
/// cancelled select) does nothing: null.
pub fn chosenAction(ctx: Ctx, record_id: []const u8, action: []const u8) Error!?Reply {
    const a = ctx.alloc;
    const store = ctx.store orelse return null;
    store.enter();
    defer store.leave();
    const record = store.find(record_id) orelse return null;
    if (std.mem.eql(u8, action, action_delete)) {
        const id = try a.dupe(u8, record.id);
        defer a.free(id);
        const kind = record.kind;
        _ = store.delete(id);
        // `deleteResult` removes the fetched content's cache file with the
        // record (`storage.ts:427-445`).
        if (kind == .fetched) deleteCacheFile(a, id);
        // `Deleted <id6>` (`index.ts:3651`).
        return .{ .text = try std.fmt.allocPrint(a, "Deleted {s}", .{shortId(id)}) };
    }
    if (std.mem.eql(u8, action, action_view)) {
        return .{ .text = try detailsText(a, record, ctx.now_ms) };
    }
    return null;
}

// ---------------------------------------------------------------------------
// The shortcuts (`index.ts:1783-1812`)
// ---------------------------------------------------------------------------

/// What `ctrl+shift+s` opens (`index.ts:1783-1796`): the curator window on the
/// newest retained result, or `/search`'s review list when nothing is retained
/// or the run has no terminal to show a window in.
pub const CurateAction = union(enum) {
    /// The window is open; these are its open notifies.
    curator: Reply,
    /// The list `/search` prints, or the package's no-results line.
    list: Reply,

    pub fn deinit(self: CurateAction, alloc: Allocator) void {
        switch (self) {
            .curator => |reply| alloc.free(reply.text),
            .list => |reply| alloc.free(reply.text),
        }
    }
};

/// The URL of the newest retained result: the last query's first search hit, or
/// the first page a fetch stored. Null when the newest record carries none.
pub fn newestRetainedUrl(alloc: Allocator, store: *const web_access.Store) Error!?[]u8 {
    store.hold();
    defer store.release();
    if (store.records.items.len == 0) return null;
    const record = store.records.items[store.records.items.len - 1];
    switch (record.kind) {
        .search => {
            var i = record.queries.len;
            while (i > 0) {
                i -= 1;
                if (record.queries[i].results.len != 0) return try alloc.dupe(u8, record.queries[i].results[0].url);
            }
            return null;
        },
        .fetched => {
            for (record.urls) |url| {
                if (url.@"error" == null and url.url.len != 0) return try alloc.dupe(u8, url.url);
            }
            return null;
        },
        else => return null,
    }
}

/// `ctrl+shift+s`, "Review search results" (`index.ts:1783-1796`): the package
/// opens the curator on its newest pending curation. pz keeps no pending
/// curation, so the chord opens the same window `/websearch` opens (`startCurator`)
/// on the newest retained result's URL. With nothing retained, no transport to
/// search with, or no terminal to show the window in, the answer is the list
/// `/search` prints.
pub fn curateKey(ctx: Ctx) Error!CurateAction {
    const a = ctx.alloc;
    const store = ctx.store orelse return .{ .list = try curateReply(ctx) };
    if (!ctx.has_ui or ctx.http == null) return .{ .list = try curateReply(ctx) };
    const url = (try newestRetainedUrl(a, store)) orelse return .{ .list = try curateReply(ctx) };
    defer a.free(url);
    return .{ .curator = try startCurator(ctx, url) };
}

/// The list `ctrl+shift+s` falls back to: `/search` with no argument.
pub fn curateReply(ctx: Ctx) Error!Reply {
    return search(ctx, "");
}

/// The widget `ctrl+shift+w` toggles (`index.ts:1798-1812`, `:995-1024`).
pub fn activityWidgetText(alloc: Allocator) Error![]u8 {
    var out: std.Io.Writer.Allocating = .init(alloc);
    defer out.deinit();
    try out.writer.writeAll("─── Web Search Activity ");
    try writeRepeat(&out.writer, "─", 36);
    try out.writer.writeByte('\n');
    var snapshot_buf: [activity.max_entries]activity.Entry = undefined;
    const entries = activity.snapshotEntries(&snapshot_buf);
    if (entries.len == 0) {
        try out.writer.writeAll("  No activity yet\n");
    } else {
        for (entries) |entry| {
            var line: [256]u8 = undefined;
            try out.writer.writeAll(activity.formatEntryLine(&line, entry));
            try out.writer.writeByte('\n');
        }
    }
    try writeRepeat(&out.writer, "─", 60);
    try out.writer.writeByte('\n');
    const rate = activity.rateLimit();
    if (rate.resets_in_ms > 0) {
        try out.writer.print("Rate: {d}/{d} (resets in {d}s)\n", .{ rate.used, rate.max, @divCeil(rate.resets_in_ms, 1000) });
    } else {
        try out.writer.print("Rate: {d}/{d}\n", .{ rate.used, rate.max });
    }
    return out.toOwnedSlice();
}

fn writeRepeat(out: *std.Io.Writer, value: []const u8, count: usize) !void {
    var i: usize = 0;
    while (i < count) : (i += 1) try out.writeAll(value);
}

// ---------------------------------------------------------------------------
// Retention: the `web-search-results` session entry and the cache files
// ---------------------------------------------------------------------------

/// `getFetchCacheDir` (`storage.ts:77-82`): `PI_WEB_ACCESS_CACHE_ROOT` or the
/// config directory, then `web-search-cache`.
pub fn fetchCacheDir(alloc: Allocator, env: plugin.Env) Allocator.Error![]u8 {
    if (env.get("PI_WEB_ACCESS_CACHE_ROOT")) |root| {
        if (root.len != 0) return std.fs.path.join(alloc, &.{ root, "web-search-cache" }) catch return error.OutOfMemory;
    }
    // `dirname` is a prefix of the path it was given: the whole path is what
    // the allocator owns, so that is what is freed.
    const config = try providers.configPath(alloc, env);
    defer alloc.free(config);
    const dir = std.fs.path.dirname(config) orelse ".";
    return std.fs.path.join(alloc, &.{ dir, "web-search-cache" }) catch return error.OutOfMemory;
}

/// The custom entry's type (`index.ts:1173`).
pub const entry_type = "web-search-results";

/// `CACHE_TTL_MS` (`storage.ts:9`): a retained result older than an hour is
/// not restored from a session, and its cache file is pruned.
pub const cache_ttl_ms: i64 = 60 * 60 * 1000;

/// The limits of the fetched-content cache (`storage.ts:16`).
pub const max_cache_entries: usize = 128;
pub const max_cache_bytes: usize = 128 * 1024 * 1024;

/// The `data` the package appends for a retained record
/// (`storage.ts:44-56`, `:64-68`, `:481-500`).
fn recordJson(alloc: Allocator, record: *const web_access.Record) Error![]u8 {
    var out: std.Io.Writer.Allocating = .init(alloc);
    defer out.deinit();
    const kind = switch (record.kind) {
        .search => "search",
        .fetched => "fetch",
        .research => "research",
    };
    try out.writer.print("{{\"id\":", .{});
    try writeJsonString(&out.writer, record.id);
    try out.writer.print(",\"type\":\"{s}\",\"timestamp\":{d}", .{ kind, record.at_ms });
    switch (record.kind) {
        .search => {
            try out.writer.writeAll(",\"queries\":[");
            for (record.queries, 0..) |query, i| {
                if (i != 0) try out.writer.writeByte(',');
                try out.writer.writeAll("{\"query\":");
                try writeJsonString(&out.writer, query.query);
                try out.writer.writeAll(",\"answer\":");
                try writeJsonString(&out.writer, query.answer);
                try out.writer.writeAll(",\"results\":[");
                for (query.results, 0..) |result, j| {
                    if (j != 0) try out.writer.writeByte(',');
                    try out.writer.writeAll("{\"title\":");
                    try writeJsonString(&out.writer, result.title);
                    try out.writer.writeAll(",\"url\":");
                    try writeJsonString(&out.writer, result.url);
                    try out.writer.writeAll(",\"snippet\":");
                    try writeJsonString(&out.writer, result.snippet);
                    try out.writer.writeByte('}');
                }
                try out.writer.writeAll("],\"error\":");
                if (query.@"error") |error_text| try writeJsonString(&out.writer, error_text) else try out.writer.writeAll("null");
                try out.writer.writeAll(",\"provider\":");
                try writeJsonString(&out.writer, query.provider);
                try out.writer.writeByte('}');
            }
            try out.writer.writeByte(']');
        },
        .fetched => {
            // `urlMetadata` and the cache reference (`storage.ts:206-217`).
            try out.writer.writeAll(",\"urlMetadata\":[");
            for (record.urls, 0..) |url, i| {
                if (i != 0) try out.writer.writeByte(',');
                try out.writer.writeAll("{\"url\":");
                try writeJsonString(&out.writer, url.url);
                try out.writer.writeAll(",\"title\":");
                try writeJsonString(&out.writer, url.title);
                try out.writer.writeAll(",\"error\":");
                if (url.@"error") |error_text| try writeJsonString(&out.writer, error_text) else try out.writer.writeAll("null");
                try out.writer.print(",\"contentLength\":{d}}}", .{try std.unicode.calcWtf16LeLen(url.content)});
            }
            try out.writer.writeAll("],\"fetchCache\":{\"version\":1,\"key\":");
            var key: [160]u8 = undefined;
            try writeJsonString(&out.writer, try std.fmt.bufPrint(&key, "{s}.json", .{record.id}));
            try out.writer.print(",\"storedAt\":{d}}}", .{record.at_ms});
        },
        .research => {
            try out.writer.writeAll(",\"artifact\":");
            try out.writer.writeAll(record.artifact orelse "null");
        },
    }
    try out.writer.writeByte('}');
    return out.toOwnedSlice();
}

/// The cache file's body: the record in its full form, content included
/// (`storage.ts:291-300`).
fn cacheFileJson(alloc: Allocator, record: *const web_access.Record) Error![]u8 {
    var out: std.Io.Writer.Allocating = .init(alloc);
    defer out.deinit();
    try out.writer.writeAll("{\"id\":");
    try writeJsonString(&out.writer, record.id);
    try out.writer.print(",\"type\":\"fetch\",\"timestamp\":{d},\"urls\":[", .{record.at_ms});
    for (record.urls, 0..) |url, i| {
        if (i != 0) try out.writer.writeByte(',');
        try out.writer.writeAll("{\"url\":");
        try writeJsonString(&out.writer, url.url);
        try out.writer.writeAll(",\"title\":");
        try writeJsonString(&out.writer, url.title);
        try out.writer.writeAll(",\"content\":");
        try writeJsonString(&out.writer, url.content);
        try out.writer.writeAll(",\"error\":");
        if (url.@"error") |error_text| try writeJsonString(&out.writer, error_text) else try out.writer.writeAll("null");
        try out.writer.writeByte('}');
    }
    try out.writer.writeAll("]}");
    return out.toOwnedSlice();
}

/// What `pi.appendEntry("web-search-results", data)` and
/// `storeFetchedContentResult` do with a new record: mirror it into the session
/// as a custom entry, write the fetched content to
/// `<config dir>/web-search-cache/<id>.json`, and prune the cache
/// (`storage.ts:294-330`, `:409-413`, `index.ts:1167-1176`).
fn retainHook(_: ?*const anyopaque, record: *const web_access.Record) void {
    const store = g_session orelse return;
    const sid = currentSid() orelse return;
    var arena_state = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    if (record.kind == .fetched) writeCacheFile(a, record) catch |err| {
        if (g_retention_error) |previous| std.heap.page_allocator.free(previous);
        g_retention_error = std.fmt.allocPrint(std.heap.page_allocator, "Failed to write fetched content cache: {s}", .{@errorName(err)}) catch null;
    };
    const data = recordJson(a, record) catch return;
    const records = [_]session.Event.Custom{.{ .custom_type = entry_type, .data_json = data }};
    store.append(sid, .{ .at_ms = record.at_ms, .custom = &records }) catch |err| std.debug.print("P23B retention append failed: {s}\n", .{@errorName(err)});
}

/// One cache file, and the pruning `pruneFetchCache` does around it
/// (`storage.ts:294-330`, `:409-413`).
fn writeCacheFile(a: Allocator, record: *const web_access.Record) !void {
    const dir = try fetchCacheDir(a, g_env);
    defer a.free(dir);
    try iog.makePath(std.Io.Dir.cwd(), dir);
    const body = try cacheFileJson(a, record);
    defer a.free(body);
    if (body.len > max_cache_bytes) return error.StreamTooLong;
    const name = try std.fmt.allocPrint(a, "{s}.json", .{record.id});
    defer a.free(name);
    const path = try std.fs.path.join(a, &.{ dir, name });
    defer a.free(path);
    try pruneCache(a, dir, record.at_ms, name, body.len);
    const file = try iog.createFileAbsolute(path, .{ .truncate = true });
    defer iog.close(file);
    try iog.fileWriteAll(file, body);
}

const CacheEntry = struct { name: []const u8, size: u64, timestamp: i128 };

/// Drop expired files, then the oldest entries until the cache meets its
/// limits, retaining the file being written (storage.ts:236-289).
/// Filesystem mtime determines expiry and eviction order, independently of
/// the retained record's timestamp (storage.ts:252-267).
fn pruneCache(a: Allocator, dir: []const u8, now_ms: i64, keep: []const u8, reserve: usize) !void {
    var open = std.Io.Dir.openDirAbsolute(iog.get(), dir, .{ .iterate = true }) catch |err| switch (err) {
        error.FileNotFound => return,
        else => return err,
    };
    defer open.close(iog.get());
    var entries: std.ArrayList(CacheEntry) = .empty;
    defer {
        for (entries.items) |entry| a.free(entry.name);
        entries.deinit(a);
    }
    var it = open.iterate();
    while (try it.next(iog.get())) |entry| {
        if (entry.kind != .file) continue;
        if (!std.mem.endsWith(u8, entry.name, ".json")) continue;
        const stat = open.statFile(iog.get(), entry.name, .{}) catch |err| switch (err) {
            error.FileNotFound => continue,
            else => return err,
        };
        const timestamp = @divFloor(@as(i128, stat.mtime.nanoseconds), std.time.ns_per_ms);
        if (@as(i128, now_ms) - timestamp >= cache_ttl_ms and !std.mem.eql(u8, entry.name, keep)) {
            try deletePrunedFile(open, entry.name);
            continue;
        }
        const name = try a.dupe(u8, entry.name);
        errdefer a.free(name);
        try entries.append(a, .{ .name = name, .size = stat.size, .timestamp = timestamp });
    }
    // Widen before summing file sizes: a directory's aggregate is not bounded
    // by one file's u64 size or the address space of the current process.
    var total: u128 = reserve;
    var count: usize = if (keep.len == 0) 0 else 1;
    for (entries.items) |entry| {
        if (std.mem.eql(u8, entry.name, keep)) continue;
        total += entry.size;
        count += 1;
    }
    std.mem.sort(CacheEntry, entries.items, {}, struct {
        fn lessThan(_: void, left: CacheEntry, right: CacheEntry) bool {
            if (left.timestamp != right.timestamp) return left.timestamp < right.timestamp;
            return std.mem.lessThan(u8, left.name, right.name);
        }
    }.lessThan);
    for (entries.items) |entry| {
        if (count <= max_cache_entries and total <= max_cache_bytes) break;
        if (std.mem.eql(u8, entry.name, keep)) continue;
        try deletePrunedFile(open, entry.name);
        total -= entry.size;
        count -= 1;
    }
}

/// A file concurrently removed by another prune is already absent. Other
/// failures are observable to the caller and must not become successful pruning.
fn deletePrunedFile(dir: std.Io.Dir, name: []const u8) !void {
    dir.deleteFile(iog.get(), name) catch |err| switch (err) {
        error.FileNotFound => return,
        else => return err,
    };
}

/// `restoreFromSession` (`storage.ts:481-500`): the map is cleared, the expired
/// cache files are pruned, and then the current branch's `web-search-results`
/// entries are put back, kept while they are younger than an hour. A fetch
/// record reads its body back from the cache file (`storage.ts:341-383`).
///
/// The package puts the records straight into its map (`storedResults.set`): it
/// does not append them to the session again, and neither does this.
/// Restored records and the destination Store share ownership: alloc must be
/// the allocator used to initialize store.
pub fn restoreFromSession(alloc: Allocator, store: *web_access.Store, session_store: *session.SessionStore, sid: []const u8, now_ms: i64) !usize {
    store.clear();
    try pruneExpiredFetchCache(alloc, now_ms);
    // The records are small custom entries: a view of the session holds
    // them, and leaves a tool result of megabytes on disk.
    var reader = session_store.replayView(sid) catch |err| switch (err) {
        error.FileNotFound => return 0,
        else => return err,
    };
    defer reader.deinit();
    var restored: usize = 0;
    while (try reader.next()) |event| {
        const records = event.custom orelse continue;
        for (records) |custom| {
            if (!std.mem.eql(u8, custom.custom_type, entry_type)) continue;
            if (custom.message) continue;
            const record = (try parseStoredRecord(alloc, custom.data_json, now_ms)) orelse continue;
            _ = store.adopt(record) catch |err| {
                // adopt transfers ownership only on success.
                record.deinit(alloc);
                return err;
            };
            restored += 1;
        }
    }
    return restored;
}

/// `pruneExpiredFetchCache(now)` (`storage.ts:409-413`): the files past the
/// hour, and the oldest ones past the cache limits.
fn pruneExpiredFetchCache(alloc: Allocator, now_ms: i64) !void {
    const dir = try fetchCacheDir(alloc, g_env);
    defer alloc.free(dir);
    try pruneCache(alloc, dir, now_ms, "", 0);
}

/// `handleSessionChange` (`index.ts:1056-1071`), which the package runs on
/// `session_start` (a new, resumed or forked session) and on `session_tree`
/// (a move along the tree): its curators close, its in-memory results are
/// replaced by those the new branch retained, and its activity monitor is
/// cleared.
///
/// pz also points the retention at `sid`: the package asks the session manager
/// for the current session at each write, where pz keeps the id, and a resume
/// or a fork changes it. Answers how many results the branch brought back.
pub fn sessionChanged(sid: []const u8, now_ms: i64) Error!usize {
    closeCurators();
    try setSid(sid);
    attachRetention();
    activity.clear();
    const store = g_store orelse return 0;
    const session_store = g_session orelse {
        store.clear();
        return 0;
    };
    // The records are the store's from here on, so they use its allocator.
    return restoreFromSession(store.alloc, store, session_store, sid, now_ms);
}

/// The run's session id changed behind the retention's back (`/resume`,
/// `/fork`, `/new`): Pi's `session_start` with a reason other than `startup`.
/// A run with no session file mirrors nothing and has nothing to re-read.
pub fn syncSession(sid: []const u8, now_ms: i64) Error!void {
    if (g_session == null) return;
    if (currentSid()) |held| {
        if (std.mem.eql(u8, held, sid)) return;
    }
    _ = try sessionChanged(sid, now_ms);
}

/// The cursor of the current session moved (`/tree`, `/undo`, an RPC
/// navigation): Pi's `session_tree`. A move in another session file is not this
/// run's branch.
fn branchPublished(sid: []const u8) void {
    const held = currentSid() orelse return;
    if (!std.mem.eql(u8, held, sid)) return;
    _ = sessionChanged(sid, iog.unixMilli()) catch |err| {
        // The tree moved but the results of its new branch could not be read
        // back; say so rather than keep the old branch's results.
        std.debug.print("P23-C session_tree: could not restore the retained web results: {s}\n", .{@errorName(err)});
    };
}

/// The observer follows the retention: it is installed while the run mirrors
/// into a session, and gone when it does not.
fn syncBranchObserver() void {
    if (g_session != null and g_sid_set) {
        session.history.branch_observer = .{ .func = branchPublished };
    } else if (session.history.branch_observer) |observer| {
        if (observer.func == &branchPublished) session.history.branch_observer = null;
    }
}

/// Every curator the run has open goes (`closeCurator()`, `index.ts:826-851`).
fn closeCurators() void {
    window.closeAll();
}

/// The end of the run: the curators close and their servers finish what they
/// are answering before the run's store and environment go.
pub fn shutdown() void {
    window.shutdown();
}

/// `normalizeCuratorTimeoutSeconds` over `curatorTimeoutSeconds`
/// (`index.ts:397-402`, `:441-447`): a whole number of seconds from 1 to 600,
/// else 20.
fn curatorTimeout(config: ?*const Config) u32 {
    const cfg = config orelse return window.default_timeout_seconds;
    const value = cfg.get("curatorTimeoutSeconds") orelse return window.default_timeout_seconds;
    const seconds: f64 = switch (value) {
        .integer => |n| @floatFromInt(n),
        .float => |n| n,
        else => return window.default_timeout_seconds,
    };
    if (!std.math.isFinite(seconds) or @floor(seconds) < 1) return window.default_timeout_seconds;
    return @intFromFloat(@min(@floor(seconds), @as(f64, window.max_timeout_seconds)));
}

/// `/websearch` in a run that has a terminal (`index.ts:3265-3527`): the curator
/// window opens on a local URL, the queries run behind it, and what the user
/// picks comes back through `pollCurator`. The reply is the command's notifies.
/// The curator needs a search backend, so a run with none, and `--offline`, say
/// why in the package's own failure line (`:3523`).
pub fn startCurator(ctx: Ctx, arg: []const u8) Error!Reply {
    const a = ctx.alloc;
    const queries = try parseQueries(a, arg);
    if (ctx.store == null or ctx.http == null) {
        return .{ .text = try a.dupe(u8, opening_text ++ "\nFailed to open curator: the run has no search transport"), .is_error = true };
    }
    if (!ctx.tools_enabled) {
        return .{ .text = try a.dupe(u8, opening_text ++ "\nFailed to open curator: the run is offline"), .is_error = true };
    }
    const config = ctx.settings();
    const auto_open = if (config) |cfg| (cfg.boolean("autoOpenBrowser") orelse true) else true;
    const started = try window.start(.{
        .alloc = std.heap.smp_allocator,
        .http = ctx.http,
        .env = ctx.env,
        .config = ctx.store.?.config,
        .models = ctx.models,
        .queries = queries,
        .timeout_seconds = curatorTimeout(config),
        .auto_open_browser = auto_open,
        .configured = web_access.defaultSelection(),
    }, null);
    defer std.heap.smp_allocator.free(started.text);
    const text = std.mem.trimEnd(u8, started.text, "\n");
    return .{ .text = try a.dupe(u8, text), .is_error = started.is_error };
}

/// What the curator windows left for the run (`window.poll`): the notifies to
/// print and the follow-up messages that start a turn. The provider the page
/// chose is written to `web-search.json` here (`saveConfig({ provider })`,
/// `index.ts:3401`), on the run's own thread.
pub fn pollCurator(alloc: Allocator) Allocator.Error![]window.Event {
    if (window.openCount() == 0 and !window.hasPending()) return &.{};
    const events = try window.poll(alloc, g_store, iog.unixMilli());
    var keep: std.ArrayList(window.Event) = .empty;
    errdefer window.freeEvents(alloc, keep.items);
    for (events) |event| {
        if (event.kind != .save_provider) {
            try keep.append(alloc, event);
            continue;
        }
        defer alloc.free(event.text);
        const cfg = g_config orelse continue;
        @constCast(cfg).save(&.{.{ .key = "provider", .value = .{ .string = event.text } }}) catch |err| {
            // `console.error("Failed to persist default provider: ...")`.
            const message = try std.fmt.allocPrint(alloc, "Failed to persist default provider: {s}", .{@errorName(err)});
            try keep.append(alloc, .{ .kind = .notify, .text = message });
        };
    }
    if (events.len != 0) alloc.free(events);
    return keep.toOwnedSlice(alloc);
}

pub const CuratorEvent = window.Event;
pub const freeCuratorEvents = window.freeEvents;

/// One `web-search-results` payload, as `isValidStoredData` accepts it
/// (`storage.ts:446-471`), or null when it is stale or malformed.
fn parseStoredRecord(alloc: Allocator, json: []const u8, now_ms: i64) !?web_access.Record {
    var parsed = parseWebJson(alloc, json) catch |err| switch (err) {
        error.OutOfMemory, error.LimitExceeded => return err,
        else => return null,
    };
    defer parsed.deinit();
    const root = switch (parsed.value) {
        .object => |object| object,
        else => return null,
    };
    const id = objectString(parsed.value, "id") orelse return null;
    const kind_text = objectString(parsed.value, "type") orelse return null;
    const kind: web_access.Kind = if (std.mem.eql(u8, kind_text, "search"))
        .search
    else if (std.mem.eql(u8, kind_text, "fetch"))
        .fetched
    else if (std.mem.eql(u8, kind_text, "research"))
        .research
    else
        return null;
    const timestamp = storedTimestamp(root.get("timestamp") orelse return null) orelse return null;
    if (@as(i128, now_ms) - timestamp >= cache_ttl_ms) return null;
    const query_items: []const std.json.Value = if (kind == .search) switch (root.get("queries") orelse return null) {
        .array => |array| array.items,
        else => return null,
    } else &.{};
    var record: web_access.Record = .{ .id = try alloc.dupe(u8, id), .kind = kind, .at_ms = timestamp };
    errdefer record.deinit(alloc);
    switch (kind) {
        .search => record.queries = try storedQueries(alloc, query_items),
        .fetched => record.urls = (try readCachedUrls(alloc, id)) orelse &.{},
        .research => if (root.get("artifact")) |artifact| {
            record.artifact = try @import("../core/tools/pi_args.zig").projectedAlloc(alloc, artifact, .{});
        },
    }
    return record;
}

fn storedQueries(alloc: Allocator, items: []const std.json.Value) ![]web_access.QueryResult {
    var queries: std.ArrayList(web_access.QueryResult) = .empty;
    errdefer {
        for (queries.items) |query| query.deinit(alloc);
        queries.deinit(alloc);
    }
    for (items) |item| {
        if (item != .object) continue;
        var query: web_access.QueryResult = .{ .query = &.{}, .answer = &.{}, .provider = &.{}, .results = &.{}, .@"error" = null };
        errdefer query.deinit(alloc);
        query.query = try alloc.dupe(u8, stringOf(item, "query"));
        query.answer = try alloc.dupe(u8, stringOf(item, "answer"));
        query.provider = try alloc.dupe(u8, stringOf(item, "provider"));
        query.@"error" = if (objectString(item, "error")) |text| try alloc.dupe(u8, text) else null;
        if (item.object.get("results")) |results| {
            if (results == .array) query.results = try storedSearchResults(alloc, results.array.items);
        }
        try queries.append(alloc, query);
    }
    return queries.toOwnedSlice(alloc);
}

fn storedSearchResults(alloc: Allocator, items: []const std.json.Value) ![]providers.SearchResult {
    var results: std.ArrayList(providers.SearchResult) = .empty;
    errdefer {
        for (results.items) |result| result.deinit(alloc);
        results.deinit(alloc);
    }
    for (items) |item| {
        var result: providers.SearchResult = .{ .title = &.{}, .url = &.{}, .snippet = &.{} };
        errdefer result.deinit(alloc);
        result.title = try alloc.dupe(u8, stringOf(item, "title"));
        result.url = try alloc.dupe(u8, stringOf(item, "url"));
        result.snippet = try alloc.dupe(u8, stringOf(item, "snippet"));
        try results.append(alloc, result);
    }
    return results.toOwnedSlice(alloc);
}

fn stringOf(value: std.json.Value, key: []const u8) []const u8 {
    return objectString(value, key) orelse "";
}

/// The body of `<config dir>/web-search-cache/<id>.json`, or null when the file
/// is gone (`storage.ts:341-383`).
fn readCachedUrls(alloc: Allocator, id: []const u8) !?[]web_access.UrlContent {
    const dir = try fetchCacheDir(alloc, g_env);
    defer alloc.free(dir);
    const name = try std.fmt.allocPrint(alloc, "{s}.json", .{id});
    defer alloc.free(name);
    const path = try std.fs.path.join(alloc, &.{ dir, name });
    defer alloc.free(path);
    const file = iog.openFileAbsolute(path, .{ .mode = .read_only }) catch |err| switch (err) {
        error.FileNotFound => return null,
        else => return err,
    };
    defer iog.close(file);
    const bytes = try iog.readFileAllocHandle(alloc, file, max_cache_bytes);
    defer alloc.free(bytes);
    var parsed = parseWebJson(alloc, bytes) catch |err| switch (err) {
        error.OutOfMemory, error.LimitExceeded => return err,
        else => return null,
    };
    defer parsed.deinit();
    if (parsed.value != .object) return null;
    const value = parsed.value.object.get("urls") orelse return null;
    if (value != .array) return null;
    var urls: std.ArrayList(web_access.UrlContent) = .empty;
    errdefer {
        for (urls.items) |url| url.deinit(alloc);
        urls.deinit(alloc);
    }
    for (value.array.items) |item| {
        if (item != .object) continue;
        var url: web_access.UrlContent = .{ .url = &.{}, .title = &.{}, .content = &.{}, .@"error" = null };
        errdefer url.deinit(alloc);
        url.url = try alloc.dupe(u8, stringOf(item, "url"));
        url.title = try alloc.dupe(u8, stringOf(item, "title"));
        url.content = try alloc.dupe(u8, stringOf(item, "content"));
        url.@"error" = if (objectString(item, "error")) |text| try alloc.dupe(u8, text) else null;
        try urls.append(alloc, url);
    }
    return try urls.toOwnedSlice(alloc);
}

// ---------------------------------------------------------------------------
// Tests: the texts the package publishes, and the files it reads and writes
// ---------------------------------------------------------------------------

const testing = std.testing;
const http_mock = @import("../test/http_mock.zig");
const plugin_http = @import("plugin_http.zig");

/// A credential the tests invent. Nothing outside this file has it.
const fake_key = "fake-p23b-key-not-a-credential";

/// The environment a test hands a command: a fixed table of names and values,
/// spelled the way a process environment is.
const Lookup = struct {
    vars: []const [2][]const u8 = &.{},

    fn get(context: ?*const anyopaque, name: []const u8) ?[]const u8 {
        const self: *const Lookup = @ptrCast(@alignCast(context orelse return null));
        for (self.vars) |pair| {
            if (std.mem.eql(u8, pair[0], name)) return pair[1];
        }
        return null;
    }

    fn env(self: *const Lookup) plugin.Env {
        return .{ .context = self, .get_fn = get };
    }
};

/// A temp profile: `<root>/agent` is the profile's agent directory (where
/// `web-search.json` lives), `<root>/cache` the cache root, `<root>/sess` the
/// session directory.
const Fixture = struct {
    tmp: testing.TmpDir,
    arena: std.heap.ArenaAllocator,
    root: []const u8,
    agent_dir: []const u8,
    cache_dir: []const u8,
    sess_dir: []const u8,

    fn init() !Fixture {
        var tmp = testing.tmpDir(.{});
        errdefer tmp.cleanup();
        var arena = std.heap.ArenaAllocator.init(testing.allocator);
        errdefer arena.deinit();
        const a = arena.allocator();
        const root = try iog.realpathAlloc(a, tmp.dir, ".");
        try iog.makePath(tmp.dir, "agent");
        try iog.makePath(tmp.dir, "cache");
        try iog.makePath(tmp.dir, "sess");
        return .{
            .tmp = tmp,
            .arena = arena,
            .root = root,
            .agent_dir = try std.fs.path.join(a, &.{ root, "agent" }),
            .cache_dir = try std.fs.path.join(a, &.{ root, "cache" }),
            .sess_dir = try std.fs.path.join(a, &.{ root, "sess" }),
        };
    }

    fn deinit(self: *Fixture) void {
        self.arena.deinit();
        self.tmp.cleanup();
    }

    fn alloc(self: *Fixture) Allocator {
        return self.arena.allocator();
    }

    fn lookup(self: *Fixture, extra: []const [2][]const u8) Lookup {
        const a = self.alloc();
        var vars: std.ArrayList([2][]const u8) = .empty;
        vars.append(a, .{ "PI_CODING_AGENT_DIR", self.agent_dir }) catch {};
        vars.append(a, .{ "PI_WEB_ACCESS_CACHE_ROOT", self.cache_dir }) catch {};
        for (extra) |pair| vars.append(a, pair) catch {};
        return .{ .vars = vars.items };
    }

    fn writeConfig(self: *Fixture, json: []const u8) !void {
        try iog.writeFile(self.tmp.dir, "agent/web-search.json", json);
    }

    fn readConfig(self: *Fixture) ![]u8 {
        const file = try self.tmp.dir.openFile(iog.get(), "agent/web-search.json", .{ .mode = .read_only });
        defer file.close(iog.get());
        return iog.readFileAllocHandle(self.alloc(), file, 1 << 20);
    }
};

fn searchRecord(a: Allocator, id: []const u8, at_ms: i64) !web_access.Record {
    const results = try a.alloc(providers.SearchResult, 1);
    results[0] = .{
        .title = try a.dupe(u8, "Result One"),
        .url = try a.dupe(u8, "https://one.example/a"),
        .snippet = try a.dupe(u8, "first"),
    };
    const queries = try a.alloc(web_access.QueryResult, 1);
    queries[0] = .{
        .query = try a.dupe(u8, "react hooks"),
        .answer = try a.dupe(u8, ""),
        .provider = try a.dupe(u8, "brave"),
        .results = results,
        .@"error" = null,
    };
    return .{ .id = try a.dupe(u8, id), .kind = .search, .at_ms = at_ms, .queries = queries };
}

fn fetchRecord(a: Allocator, id: []const u8, at_ms: i64) !web_access.Record {
    const urls = try a.alloc(web_access.UrlContent, 1);
    urls[0] = .{
        .url = try a.dupe(u8, "https://docs.example.com/article"),
        .title = try a.dupe(u8, "Docs"),
        .content = try a.dupe(u8, "the whole page"),
        .@"error" = null,
    };
    return .{ .id = try a.dupe(u8, id), .kind = .fetched, .at_ms = at_ms, .urls = urls };
}

fn expectReply(reply: Reply, want: []const u8) !void {
    try testing.expectEqualStrings(want, reply.text);
}

test "P23B commands: the package's four names, descriptions and hints" {
    // index.ts:3265, :3528, :3570, :3618
    try testing.expectEqual(@as(usize, 4), names.len);
    for (names) |name| {
        const kind = commandNamed(name) orelse return error.TestUnexpectedResult;
        try testing.expectEqualStrings(name, commandName(kind));
    }
    // The descriptions are the package's `description` strings, verbatim.
    try testing.expectEqualStrings("Open web search curator", description(.websearch));
    try testing.expectEqualStrings("Toggle or configure the search curator workflow", description(.curator));
    try testing.expectEqualStrings("Show the active Google account for Gemini Web", description(.google_account));
    try testing.expectEqualStrings("Browse stored web search results", description(.search));
    // The package registers no `argumentHint`; the hint is the usage its own
    // handler and README spell (README:378, index.ts:3549).
    try testing.expectEqualStrings("[query, query, ...]", argumentHint(.websearch));
    try testing.expectEqualStrings("[on|off|summary-review|auto-summary]", argumentHint(.curator));
    try testing.expectEqualStrings("", argumentHint(.google_account));
    // The two shortcuts (`index.ts:254`, `:1784`, `:1799`).
    try testing.expectEqualStrings("Review search results", shortcutDescription(.curate));
    try testing.expectEqualStrings("Toggle web search activity", shortcutDescription(.activity));
    try testing.expectEqualStrings("ctrl+shift+s", defaultShortcut(.curate));
    try testing.expectEqualStrings("ctrl+shift+w", defaultShortcut(.activity));
    // A run without the package has neither the commands nor the shortcuts.
    try testing.expectEqual(Availability.absent, availabilityFor(false, true));
    try testing.expectEqual(Availability.absent, availabilityFor(true, false));
    try testing.expectEqual(Availability.native, availabilityFor(true, true));
}

test "P23B config: commands.<name>.enabled unregisters one command" {
    var fx = try Fixture.init();
    defer fx.deinit();
    const a = fx.alloc();
    try fx.writeConfig("{\"commands\":{\"websearch\":{\"enabled\":false}}}\n");
    var lookup = fx.lookup(&.{});
    var cfg = try Config.load(a, lookup.env());
    defer cfg.deinit();
    setConfig(&cfg);
    defer clear();
    // `isCommandEnabled` (`index.ts:390-400`).
    try testing.expect(!cfg.commandEnabled(.websearch));
    try testing.expect(cfg.commandEnabled(.curator));
    try testing.expect(!commandEnabled(.websearch));
    try testing.expect(commandEnabled(.search));
    // An empty file keeps every command.
    try fx.writeConfig("{}\n");
    var empty_cfg = try Config.load(a, lookup.env());
    defer empty_cfg.deinit();
    setConfig(&empty_cfg);
    try testing.expect(commandEnabled(.websearch));
}

test "P23B config: the path is the package's, an existing file first" {
    var fx = try Fixture.init();
    defer fx.deinit();
    const a = fx.alloc();

    // `PI_CODING_AGENT_DIR` always wins (`utils.ts:15-16`).
    var explicit = fx.lookup(&.{.{ "HOME", fx.root }});
    const explicit_path = try configPath(a, explicit.env());
    const explicit_want = try std.fs.path.join(a, &.{ fx.agent_dir, "web-search.json" });
    try testing.expectEqualStrings(explicit_want, explicit_path);

    // Without it, the legacy `~/.pi/web-search.json` is read when it exists
    // and the agent directory has none (`utils.ts:35-38`).
    try iog.makePath(fx.tmp.dir, ".pi");
    try iog.writeFile(fx.tmp.dir, ".pi/web-search.json", "{}");
    var legacy = Lookup{ .vars = &.{.{ "HOME", fx.root }} };
    const legacy_path = try configPath(a, legacy.env());
    try testing.expectEqualStrings(try std.fs.path.join(a, &.{ fx.root, ".pi", "web-search.json" }), legacy_path);
    try testing.expect(pathExists(legacy_path));
}

test "P23B config: the file's keys feed a backend that has no environment variable" {
    var fx = try Fixture.init();
    defer fx.deinit();
    const a = fx.alloc();
    try fx.writeConfig("{\n  \"provider\": \"brave\",\n  \"braveApiKey\": \"" ++ fake_key ++ "\",\n  \"webSearch\": { \"allowedProviders\": [\"brave\", \"exa\"] },\n  \"shortcuts\": { \"curate\": \"ctrl+shift+r\" }\n}\n");
    var lookup = fx.lookup(&.{}); // no BRAVE_API_KEY in the environment
    var cfg = try Config.load(a, lookup.env());
    defer cfg.deinit();
    try testing.expect(cfg.error_text.len == 0);
    const cfg_want = try std.fs.path.join(a, &.{ fx.agent_dir, "web-search.json" });
    try testing.expectEqualStrings(cfg_want, cfg.path);

    // The selection, the allowlist and a rebound shortcut come from the file.
    const selection = try cfg.providerSelection(a);
    try testing.expectEqual(@as(usize, 1), selection.len);
    try testing.expectEqualStrings("brave", selection[0]);
    const allowed = try cfg.allowedProviders(a);
    try testing.expectEqual(@as(usize, 2), allowed.len);
    try testing.expectEqualStrings("exa", allowed[1]);
    try testing.expectEqualStrings("ctrl+shift+r", cfg.shortcut(.curate));
    try testing.expectEqualStrings("ctrl+shift+w", cfg.shortcut(.activity));

    // The credential the file holds is the credential the backend sends:
    // `credential-source.ts:196` prefers the environment, then the file.
    var backend: BackendEnv = .{ .base = lookup.env(), .config = &cfg };
    const credential = providers.credential(backend.env(), "brave") orelse return error.TestUnexpectedResult;
    try testing.expectEqualStrings(fake_key, credential);
    var empty: Lookup = .{};
    backend.base = empty.env();
    try testing.expectEqualStrings(fake_key, providers.credential(backend.env(), "brave").?);
    // An environment value still wins over the file.
    var with_env = fx.lookup(&.{.{ "BRAVE_API_KEY", "from-the-environment" }});
    backend.base = with_env.env();
    try testing.expectEqualStrings("from-the-environment", providers.credential(backend.env(), "brave").?);

    // End to end: the stub sees the file's key as the provider's auth header,
    // and the key never reaches a result. The environment is empty here.
    backend.base = empty.env();
    var resps = [_]http_mock.Response{.{
        .status = "200 OK",
        .headers = &.{"Content-Type: application/json"},
        .body = "{\"web\":{\"results\":[{\"title\":\"Brave One\",\"url\":\"https://one.example/a\",\"description\":\"first\"}]}}",
    }};
    var server = try http_mock.Server.initSeqOwned(a, &resps);
    defer server.deinit();
    const thread = try server.spawn();
    const url = try server.urlAlloc(a, "/res/v1/web/search");
    defer a.free(url);
    var client: plugin_http.Client = .{};
    var store = web_access.Store.init(a);
    defer store.deinit();
    store.config.setBase("brave", url);
    const ctx: plugin.Ctx = .{
        .alloc = a,
        .http = &client.http,
        .env = backend.env(),
        .web_access = &store,
        .now_ms = 1_700_000_000_000,
    };
    var call = try std.json.parseFromSlice(std.json.Value, a, "{\"query\":\"zig\",\"provider\":\"brave\"}", .{});
    defer call.deinit();
    const outcome = try web_access.search.handler(&ctx, call.value);
    defer outcome.deinit(a);
    try server.join(thread);
    try testing.expectEqual(@as(usize, 1), server.requestCount());
    const header = http_mock.header(server.request(0), "x-subscription-token") orelse return error.TestUnexpectedResult;
    try testing.expectEqualStrings(fake_key, header);
    try testing.expect(std.mem.indexOf(u8, outcome.text, fake_key) == null);
    try testing.expect(std.mem.indexOf(u8, outcome.text, "Brave One") != null);
}

test "P23B curator: the toggle writes workflow and prints the package's labels" {
    var fx = try Fixture.init();
    defer fx.deinit();
    const a = fx.alloc();
    try fx.writeConfig("{}\n");
    var lookup = fx.lookup(&.{});
    var cfg = try Config.load(a, lookup.env());
    defer cfg.deinit();
    var store = web_access.Store.init(a);
    defer store.deinit();
    const ctx: Ctx = .{ .alloc = a, .store = &store, .config = &cfg, .env = lookup.env(), .now_ms = 1_700_000_000_000 };
    defer clear();

    // No argument flips `none` to `summary-review` (`index.ts:3534-3536`).
    const on = try execute(ctx, .curator, "");
    defer a.free(on.text);
    try expectReply(on, "Curator enabled — web_search will open curator and auto-generate a summary draft");
    const written = try fx.readConfig();
    defer a.free(written);
    try testing.expect(std.mem.indexOf(u8, written, "\"workflow\": \"summary-review\"") != null);

    // The same line flips it back.
    const off = try execute(ctx, .curator, "");
    defer a.free(off.text);
    try expectReply(off, "Curator disabled — web_search will return raw results");
    const written_off = try fx.readConfig();
    defer a.free(written_off);
    try testing.expect(std.mem.indexOf(u8, written_off, "\"workflow\": \"none\"") != null);

    // `off`, `on` and the three literals are the package's own options.
    const auto = try execute(ctx, .curator, "auto-summary");
    defer a.free(auto.text);
    try expectReply(auto, "Auto-summary enabled — web_search will generate a summary without opening the curator");
    const explicit = try execute(ctx, .curator, " NONE ");
    defer a.free(explicit.text);
    try expectReply(explicit, curatorLabel("none"));

    // Anything else is refused in the package's words (`index.ts:3549`).
    const unknown = try execute(ctx, .curator, "bogus");
    defer a.free(unknown.text);
    try testing.expect(unknown.is_error);
    try expectReply(unknown, "Unknown option: bogus. Use on, off, summary-review, or auto-summary.");
}

test "P23B google-account: the package's cookie refusal and its unavailable text" {
    var fx = try Fixture.init();
    defer fx.deinit();
    const a = fx.alloc();
    var lookup = fx.lookup(&.{});
    var store = web_access.Store.init(a);
    defer store.deinit();
    defer clear();

    // `allowBrowserCookies` absent: the refusal names the config path
    // (`index.ts:3575-3577`).
    try fx.writeConfig("{}\n");
    var off_cfg = try Config.load(a, lookup.env());
    defer off_cfg.deinit();
    {
        const ctx: Ctx = .{ .alloc = a, .store = &store, .config = &off_cfg, .env = lookup.env() };
        const reply = try execute(ctx, .google_account, "");
        defer a.free(reply.text);
        const want = try std.fmt.allocPrint(a, "Gemini Web browser cookie access is disabled. Set allowBrowserCookies: true in {s} to enable it.", .{off_cfg.path});
        defer a.free(want);
        try expectReply(reply, want);
    }

    // Allowed: pz cannot read a Chromium cookie jar, and answers the sentence
    // the package uses when no diagnostic names a profile (`index.ts:3592`).
    try fx.writeConfig("{\"allowBrowserCookies\": true}\n");
    var on_cfg = try Config.load(a, lookup.env());
    defer on_cfg.deinit();
    const ctx: Ctx = .{ .alloc = a, .store = &store, .config = &on_cfg, .env = lookup.env() };
    const reply = try execute(ctx, .google_account, "");
    defer a.free(reply.text);
    try expectReply(reply, "Gemini Web is unavailable. Sign into gemini.google.com in a supported Chromium-based browser.");
}

test "P23B search: the stored list, the details view and delete are the package's rows" {
    var fx = try Fixture.init();
    defer fx.deinit();
    const a = fx.alloc();
    var store = web_access.Store.init(a);
    defer store.deinit();
    defer clear();
    const now: i64 = 1_700_000_000_000;
    const search_id = try store.retain(try searchRecord(a, "abc123def", now - 3 * 60_000));
    const fetch_id = try store.retain(try fetchRecord(a, "url456ghi", now - 2 * 60 * 60_000));
    // The fetched content's cache file, which `deleteResult` removes with the
    // record (`storage.ts:427-445`).
    var lookup = fx.lookup(&.{});
    configure(null, null, &store, null, lookup.env(), now, false, true);
    const cache_path = try std.fs.path.join(a, &.{ fx.cache_dir, "web-search-cache", "url456ghi.json" });
    try iog.makePath(std.Io.Dir.cwd(), std.fs.path.dirname(cache_path).?);
    const cache_file = try iog.createFileAbsolute(cache_path, .{ .truncate = true });
    iog.close(cache_file);
    try testing.expect(pathExists(cache_path));
    const ctx: Ctx = .{ .alloc = a, .store = &store, .now_ms = now };

    // index.ts:3626-3643: the title and the two rows.
    const list = try execute(ctx, .search, "");
    defer a.free(list.text);
    var want: std.Io.Writer.Allocating = .init(a);
    defer want.deinit();
    try want.writer.print("Stored Search Results\n[{s}] \"react hooks\" (1 queries) - 3m ago\n[{s}] 1 URLs fetched - 2h ago\n", .{ shortId(search_id), shortId(fetch_id) });
    try testing.expectEqualStrings(want.written(), list.text);

    // index.ts:3655-3673: `View details`.
    const details = try execute(ctx, .search, shortId(search_id));
    defer a.free(details.text);
    try testing.expectEqualStrings("ID: abc123def\nType: search\nAge: 3m\n\nQueries:\n- \"react hooks\" (1 results)\n", details.text);
    const fetch_details = try execute(ctx, .search, shortId(fetch_id));
    defer a.free(fetch_details.text);
    try testing.expectEqualStrings("ID: url456ghi\nType: fetch\nAge: 120m\n\nURLs:\n- https://docs.example.com/article (14 chars)\n", fetch_details.text);

    // index.ts:3649-3652: `Delete` and its notify.
    const delete_arg = try std.fmt.allocPrint(a, "{s} delete", .{shortId(fetch_id)});
    const deleted = try execute(ctx, .search, delete_arg);
    defer a.free(deleted.text);
    try expectReply(deleted, "Deleted url456");
    try testing.expect(store.find(fetch_id) == null);
    try testing.expect(!pathExists(cache_path));

    // An empty store answers the package's own line (`index.ts:3623`).
    _ = store.delete(search_id);
    const empty = try execute(ctx, .search, "");
    defer a.free(empty.text);
    try expectReply(empty, "No stored search results");
}

test "P23-C search select: the options, the id the choice names and what each action does" {
    var fx = try Fixture.init();
    defer fx.deinit();
    const a = fx.alloc();
    var store = web_access.Store.init(a);
    defer store.deinit();
    defer clear();
    const now: i64 = 1_700_000_000_000;
    const first = try store.retain(try searchRecord(a, "abc123xyz", now - 3 * 60_000));
    // Two results of the same second share their first six characters.
    const twin = try store.retain(try searchRecord(a, "abc123qrs", now - 60_000));
    // The store frees an id with its record, so the test keeps a copy of the
    // one it deletes.
    const fetch_id = try a.dupe(u8, try store.retain(try fetchRecord(a, "url456ghi", now - 2 * 60 * 60_000)));
    var lookup = fx.lookup(&.{});
    configure(null, null, &store, null, lookup.env(), now, false, true);
    const cache_path = try std.fs.path.join(a, &.{ fx.cache_dir, "web-search-cache", "url456ghi.json" });
    try iog.makePath(std.Io.Dir.cwd(), std.fs.path.dirname(cache_path).?);
    const cache_file = try iog.createFileAbsolute(cache_path, .{ .truncate = true });
    iog.close(cache_file);
    const ctx: Ctx = .{ .alloc = a, .store = &store, .now_ms = now };

    // index.ts:3628-3639: one option per stored result, in store order.
    const rows = try selectRows(a, &store, now);
    try testing.expectEqual(@as(usize, 3), rows.len);
    try testing.expectEqualStrings("[abc123] \"react hooks\" (1 queries) - 3m ago", rows[0]);
    try testing.expectEqualStrings("[abc123] \"react hooks\" (1 queries) - 1m ago", rows[1]);
    try testing.expectEqualStrings("[url456] 1 URLs fetched - 2h ago", rows[2]);
    try testing.expectEqualStrings("Stored Search Results", select_title);
    try testing.expectEqualStrings("View details", select_actions[0]);
    try testing.expectEqualStrings("Delete", select_actions[1]);
    const title = try actionTitle(a, first);
    try testing.expectEqualStrings("Result abc123", title);

    // index.ts:3644: `^\[([a-z0-9]+)\]`.
    try testing.expectEqualStrings("abc123", selectionPrefix(rows[0]).?);
    try testing.expectEqualStrings("url456", selectionPrefix(rows[2]).?);
    try testing.expect(selectionPrefix("abc123] x") == null);
    try testing.expect(selectionPrefix("[ABC123] x") == null);
    try testing.expect(selectionPrefix("[] x") == null);
    try testing.expect(selectionPrefix("[abc123 x") == null);
    try testing.expect(selectionPrefix("") == null);

    // index.ts:3647: the first result that starts with the id. The twin's row
    // names the same six characters, so the package acts on the first.
    const found = recordWithPrefix(&store, selectionPrefix(rows[1]).?).?;
    try testing.expectEqualStrings(first, found.id);
    try testing.expect(!std.mem.eql(u8, twin, found.id));
    try testing.expect(recordWithPrefix(&store, "zzz") == null);

    // index.ts:3656-3681: `View details`.
    const details = (try chosenAction(ctx, first, action_view)).?;
    try testing.expectEqualStrings("ID: abc123xyz\nType: search\nAge: 3m\n\nQueries:\n- \"react hooks\" (1 results)\n", details.text);
    // A cancelled second select (`action` undefined) does nothing.
    try testing.expect((try chosenAction(ctx, first, "")) == null);
    try testing.expectEqual(@as(usize, 3), store.records.items.len);

    // index.ts:3653-3655: `Delete`, with the fetched content's file.
    try testing.expect(pathExists(cache_path));
    const deleted = (try chosenAction(ctx, fetch_id, action_delete)).?;
    try testing.expectEqualStrings("Deleted url456", deleted.text);
    try testing.expect(store.find(fetch_id) == null);
    try testing.expect(!pathExists(cache_path));
    try testing.expectEqual(@as(usize, 2), store.records.items.len);
    // A result that is gone answers nothing.
    try testing.expect((try chosenAction(ctx, fetch_id, action_view)) == null);
}

test "P23B websearch: comma-separated queries reach the backend and the reply is the package's text" {
    var fx = try Fixture.init();
    defer fx.deinit();
    const a = fx.alloc();
    try fx.writeConfig("{\n  \"provider\": \"brave\",\n  \"braveApiKey\": \"" ++ fake_key ++ "\"\n}\n");
    var lookup = fx.lookup(&.{});
    var cfg = try Config.load(a, lookup.env());
    defer cfg.deinit();
    var backend: BackendEnv = .{ .base = lookup.env(), .config = &cfg };

    var resps = [_]http_mock.Response{
        .{
            .status = "200 OK",
            .headers = &.{"Content-Type: application/json"},
            .body = "{\"web\":{\"results\":[{\"title\":\"Hooks One\",\"url\":\"https://one.example/a\",\"description\":\"first\"}]}}",
        },
        .{
            .status = "200 OK",
            .headers = &.{"Content-Type: application/json"},
            .body = "{\"web\":{\"results\":[{\"title\":\"Caching Two\",\"url\":\"https://two.example/b\",\"description\":\"second\"}]}}",
        },
    };
    var server = try http_mock.Server.initSeqOwned(a, &resps);
    defer server.deinit();
    const thread = try server.spawn();
    const url = try server.urlAlloc(a, "/res/v1/web/search");
    defer a.free(url);
    var client: plugin_http.Client = .{};
    var store = web_access.Store.init(a);
    defer store.deinit();
    store.config.setBase("brave", url);
    const ctx: Ctx = .{
        .alloc = a,
        .store = &store,
        .config = &cfg,
        .http = &client.http,
        .env = backend.env(),
        .now_ms = 1_700_000_000_000,
    };
    defer clear();
    activity.clear();
    defer activity.clear();

    const reply = try execute(ctx, .websearch, " react hooks ,  , next.js caching ");
    defer a.free(reply.text);
    try server.join(thread);
    // `normalizeQueryList(raw.split(","))`: two queries, the empty dropped.
    try testing.expectEqual(@as(usize, 2), server.requestCount());
    try testing.expect(std.mem.startsWith(u8, reply.text, "Opening web search curator...\n"));
    try testing.expect(std.mem.indexOf(u8, reply.text, "**Providers used:** Query 1: brave; Query 2: brave") != null);
    try testing.expect(std.mem.indexOf(u8, reply.text, "## Query: \"react hooks\"") != null);
    try testing.expect(std.mem.indexOf(u8, reply.text, "## Query: \"next.js caching\"") != null);
    try testing.expect(std.mem.indexOf(u8, reply.text, "1. Hooks One") != null);
    try testing.expect(std.mem.indexOf(u8, reply.text, "1. Caching Two") != null);
    try testing.expect(std.mem.indexOf(u8, reply.text, "Full search results are stored as responseId \"") != null);
    try testing.expect(std.mem.indexOf(u8, reply.text, fake_key) == null);
    // The command retained what it searched: the store holds one record.
    try testing.expectEqual(@as(usize, 1), store.records.items.len);
    try testing.expectEqual(web_access.Kind.search, store.records.items[0].kind);
    // Each request is one row of the activity monitor (`activity.ts:46-79`),
    // and `/search` can read the record back.
    try testing.expectEqual(@as(usize, 2), activity.entries().len);
    const stored = try execute(ctx, .search, "");
    defer a.free(stored.text);
    try testing.expect(std.mem.indexOf(u8, stored.text, "\"react hooks\" (2 queries)") != null);

    // With no queries the curator page was the query form: the package says the
    // curator has to be opened by hand (`index.ts:3475-3476`).
    const empty = try execute(ctx, .websearch, "  ");
    defer a.free(empty.text);
    try expectReply(empty, "Opening web search curator...\nSearch curator is running, but the browser did not open automatically.\n");

    // `--offline` runs no search at all, and says why in the package's own
    // failure branch (`index.ts:3522`).
    var offline_ctx = ctx;
    offline_ctx.tools_enabled = false;
    const offline = try execute(offline_ctx, .websearch, "react hooks");
    defer a.free(offline.text);
    try testing.expect(offline.is_error);
    try expectReply(offline, "Opening web search curator...\nFailed to open curator: the run is offline\n");
    // Two requests before, and none for the offline run.
    try testing.expectEqual(@as(usize, 2), server.requestCount());
}

test "P23B retention: a search is a session entry, a fetch is a cache file, and both restore" {
    var fx = try Fixture.init();
    defer fx.deinit();
    const a = fx.alloc();
    var lookup = fx.lookup(&.{});
    defer clear();

    // A real session store in the temp directory, the way the runtime opens one.
    // The store owns the directory handle and closes it when the test ends.
    const sess_dir = try iog.cwd().openDir(iog.get(), fx.sess_dir, .{ .iterate = true });
    var fs_store = try session.fs_store.Store.init(.{
        .alloc = a,
        .dir = sess_dir,
        .flush = .{ .always = {} },
        .replay = .{ .pi_carriers = true },
    });
    defer fs_store.deinit();
    var store = web_access.Store.init(a);
    defer store.deinit();
    configureSession(&fs_store.session_store, "s1");
    defer configureSession(null, null);
    configure(null, fx.agent_dir, &store, null, lookup.env(), 1_700_000_000_000, false, true);

    const now: i64 = 1_700_000_000_000;
    // A session file exists only once the run has an answered turn: the writer
    // withholds a session that holds no assistant message (`flushSid`,
    // `writer.zig:148`), and a custom entry waits in its queue until then.
    try fs_store.session_store.append("s1", .{ .at_ms = now - 10, .data = .{ .text = .{ .text = "looking" } } });
    try fs_store.session_store.append("s1", .{ .at_ms = now - 9, .data = .{ .stop = .{ .reason = .done } } });
    const search_id = try store.retain(try searchRecord(a, "abc123", now));
    const fetch_id = try store.retain(try fetchRecord(a, "fed789", now));

    // index.ts:1173: a `web-search-results` custom entry per record, on disk in
    // the session file the run writes.
    const sess_file = try std.fs.path.join(a, &.{ fx.sess_dir, "s1.jsonl" });
    const body_file = try iog.openFileAbsolute(sess_file, .{ .mode = .read_only });
    defer iog.close(body_file);
    const body = try iog.readFileAllocHandle(a, body_file, 1 << 20);
    if (std.mem.indexOf(u8, body, entry_type) == null) {
        std.debug.print("P23B retention: the session file has no {s} entry:\n{s}\n", .{ entry_type, body });
        return error.TestUnexpectedResult;
    }
    try testing.expect(std.mem.indexOf(u8, body, "\"customType\":\"web-search-results\"") != null);
    try testing.expect(std.mem.indexOf(u8, body, "\"type\":\"search\"") != null);
    try testing.expect(std.mem.indexOf(u8, body, "\"query\":\"react hooks\"") != null);
    try testing.expect(std.mem.indexOf(u8, body, "\"type\":\"fetch\"") != null);
    try testing.expect(std.mem.indexOf(u8, body, "\"fetchCache\":{\"version\":1,\"key\":\"fed789.json\"") != null);

    // `storage.ts:294-330`: the fetched body is on disk, under
    // `<config dir>/web-search-cache/<id>.json`.
    const cache_dir = try fetchCacheDir(a, lookup.env());
    defer a.free(cache_dir);
    const cache_path = try std.fs.path.join(a, &.{ cache_dir, "fed789.json" });
    defer a.free(cache_path);
    const cache_file = try iog.openFileAbsolute(cache_path, .{ .mode = .read_only });
    defer iog.close(cache_file);
    const cache_body = try iog.readFileAllocHandle(a, cache_file, 1 << 20);
    defer a.free(cache_body);
    try testing.expect(std.mem.indexOf(u8, cache_body, "\"content\":\"the whole page\"") != null);
    try testing.expect(std.mem.indexOf(u8, cache_body, "\"type\":\"fetch\"") != null);

    // `restoreFromSession` (`storage.ts:481-500`) reads them back in a later
    // run, and the fetched body comes from the cache file (`:341-383`).
    var restored = web_access.Store.init(a);
    defer restored.deinit();
    const count = try restoreFromSession(a, &restored, &fs_store.session_store, "s1", now + 1000);
    try testing.expectEqual(@as(usize, 2), count);
    try testing.expect(restored.find(search_id) != null);
    const fetched = restored.find(fetch_id) orelse return error.TestUnexpectedResult;
    try testing.expectEqual(@as(usize, 1), fetched.urls.len);
    try testing.expectEqualStrings("the whole page", fetched.urls[0].content);
    // A result older than the hour TTL is not restored (`storage.ts:486`).
    var stale = web_access.Store.init(a);
    defer stale.deinit();
    try testing.expectEqual(@as(usize, 0), try restoreFromSession(a, &stale, &fs_store.session_store, "s1", now + cache_ttl_ms + 1));
}

// ---------------------------------------------------------------------------
// P23-C: `session_tree` / `session_start` (`index.ts:1056-1071`, `:1813-1814`)
// ---------------------------------------------------------------------------

/// A session whose two branches each retain a result:
/// `u1 - a1 - w1(alpha1) - u2 - a2 - w2(beta22)`, the leaf being `w2`.
fn treeSession(a: Allocator, header_id: []const u8, alpha_id: []const u8, beta_id: []const u8, at_ms: i64) ![]u8 {
    const entry = "{{\"id\":\"{s}\",\"type\":\"search\",\"timestamp\":{d},\"queries\":[{{\"query\":\"{s}\",\"answer\":\"\",\"results\":[{{\"title\":\"T\",\"url\":\"https://{s}.example/\",\"snippet\":\"s\"}}],\"error\":null,\"provider\":\"brave\"}}]}}";
    const alpha = try std.fmt.allocPrint(a, entry, .{ alpha_id, at_ms - 60_000, "alpha", "alpha" });
    const beta = try std.fmt.allocPrint(a, entry, .{ beta_id, at_ms - 30_000, "beta", "beta" });
    return std.fmt.allocPrint(
        a,
        "{{\"type\":\"session\",\"version\":3,\"id\":\"{s}\",\"timestamp\":\"2023-11-14T22:13:20.000Z\",\"cwd\":\"/work\"}}\n" ++
            "{{\"type\":\"message\",\"id\":\"u1\",\"parentId\":null,\"message\":{{\"role\":\"user\",\"content\":\"first\"}}}}\n" ++
            "{{\"type\":\"message\",\"id\":\"a1\",\"parentId\":\"u1\",\"message\":{{\"role\":\"assistant\",\"content\":[{{\"type\":\"text\",\"text\":\"one\"}}]}}}}\n" ++
            "{{\"type\":\"custom\",\"id\":\"w1\",\"parentId\":\"a1\",\"customType\":\"web-search-results\",\"data\":{s}}}\n" ++
            "{{\"type\":\"message\",\"id\":\"u2\",\"parentId\":\"w1\",\"message\":{{\"role\":\"user\",\"content\":\"second\"}}}}\n" ++
            "{{\"type\":\"message\",\"id\":\"a2\",\"parentId\":\"u2\",\"message\":{{\"role\":\"assistant\",\"content\":[{{\"type\":\"text\",\"text\":\"two\"}}]}}}}\n" ++
            "{{\"type\":\"custom\",\"id\":\"w2\",\"parentId\":\"a2\",\"customType\":\"web-search-results\",\"data\":{s}}}\n",
        .{ header_id, alpha, beta },
    );
}

fn countOf(haystack: []const u8, needle: []const u8) usize {
    return std.mem.count(u8, haystack, needle);
}

fn readSessionText(a: Allocator, fx: *Fixture, name: []const u8) ![]u8 {
    const path = try std.fs.path.join(a, &.{ fx.sess_dir, name });
    const file = try iog.openFileAbsolute(path, .{ .mode = .read_only });
    defer iog.close(file);
    return iog.readFileAllocHandle(a, file, 1 << 20);
}

test "P23-C session_tree: a branch change restores the new branch's retained results, and nothing is written" {
    var fx = try Fixture.init();
    defer fx.deinit();
    const a = fx.alloc();
    // The observer of the tree reads the clock itself, so the fixture is dated by it.
    const now: i64 = iog.unixMilli();
    try iog.writeFile(fx.tmp.dir, "sess/s1.jsonl", try treeSession(a, "s1", "alpha1", "beta22", now));
    var lookup = fx.lookup(&.{});
    defer clear();
    const sess_dir = try iog.cwd().openDir(iog.get(), fx.sess_dir, .{ .iterate = true });
    var fs_store = try session.fs_store.Store.init(.{
        .alloc = a,
        .dir = sess_dir,
        .flush = .{ .always = {} },
        .replay = .{ .pi_carriers = true },
    });
    defer fs_store.deinit();
    var store = web_access.Store.init(a);
    defer store.deinit();
    configure(null, fx.agent_dir, &store, null, lookup.env(), now, false, true);
    configureSession(&fs_store.session_store, "s1");
    defer configureSession(null, null);
    var nav_dir = try fx.tmp.dir.openDir(iog.get(), "sess", .{});
    defer nav_dir.close(iog.get());
    const entry_mark = "\"customType\":\"web-search-results\"";

    // `session_start` of a resumed run: the leaf is `w2`, so both are restored.
    try testing.expectEqual(@as(usize, 2), try sessionChanged("s1", now));
    try testing.expect(store.find("alpha1") != null);
    try testing.expect(store.find("beta22") != null);
    // `restoreFromSession` is the one reader of the branch; the observer of the
    // tree is installed once a session is attached.
    try testing.expect(session.history.branch_observer != null);

    // `/tree` to `a1`: the branch is `u1 - a1`, which holds neither result. The
    // package's `restoreFromSession` clears the map first (`storage.ts:482`),
    // so the results of the branch left behind are gone. Publishing the cursor
    // is the `session_tree` event: nothing here calls the restore by hand.
    try session.history.navigate(a, nav_dir, "s1", "a1");
    try testing.expectEqual(@as(usize, 0), store.records.items.len);

    // To `w1`: only `alpha1` is on that branch.
    try session.history.navigate(a, nav_dir, "s1", "w1");
    try testing.expectEqual(@as(usize, 1), store.records.items.len);
    try testing.expect(store.find("alpha1") != null);
    try testing.expect(store.find("beta22") == null);

    // Back to `w2`: both again, in session order.
    try session.history.navigate(a, nav_dir, "s1", "w2");
    try testing.expectEqual(@as(usize, 2), store.records.items.len);
    try testing.expectEqualStrings("alpha1", store.records.items[0].id);
    try testing.expectEqualStrings("beta22", store.records.items[1].id);

    // A cursor published in some other session file is not this run's branch.
    try iog.writeFile(fx.tmp.dir, "sess/other.jsonl", try treeSession(a, "other", "zeta99", "eta00", now));
    try session.history.navigate(a, nav_dir, "other", "a1");
    try testing.expectEqual(@as(usize, 2), store.records.items.len);

    // The package writes nothing when it restores (`storedResults.set`, not
    // `appendEntry`): the session still holds exactly its two entries.
    const text = try readSessionText(a, &fx, "s1.jsonl");
    try testing.expectEqual(@as(usize, 2), countOf(text, entry_mark));
    // And a restore does not fire the retention hook of a new result.
    try testing.expectEqual(@as(usize, 2), store.records.items.len);
}

test "P23-C session_start: a resume rebinds the retention to the new session and clears the old results" {
    var fx = try Fixture.init();
    defer fx.deinit();
    const a = fx.alloc();
    const now: i64 = iog.unixMilli();
    try iog.writeFile(fx.tmp.dir, "sess/s1.jsonl", try treeSession(a, "s1", "alpha1", "beta22", now));
    try iog.writeFile(fx.tmp.dir, "sess/s2.jsonl", try treeSession(a, "s2", "gamma33", "delta44", now));
    var lookup = fx.lookup(&.{});
    defer clear();
    activity.clear();
    defer activity.clear();
    const sess_dir = try iog.cwd().openDir(iog.get(), fx.sess_dir, .{ .iterate = true });
    var fs_store = try session.fs_store.Store.init(.{
        .alloc = a,
        .dir = sess_dir,
        .flush = .{ .always = {} },
        .replay = .{ .pi_carriers = true },
    });
    defer fs_store.deinit();
    var store = web_access.Store.init(a);
    defer store.deinit();
    configure(null, fx.agent_dir, &store, null, lookup.env(), now, false, true);
    configureSession(&fs_store.session_store, "s1");
    defer configureSession(null, null);
    try testing.expectEqual(@as(usize, 2), try sessionChanged("s1", now));

    // The activity monitor is cleared on a session change (`index.ts:1065`).
    const token = activity.start(.api, "brave", "q");
    activity.complete(token, 200);
    try testing.expectEqual(@as(usize, 1), activity.entries().len);

    // The loop calls `syncSession` with the run's id every turn: the same id is
    // not a session change, so the monitor is left alone.
    try syncSession("s1", now);
    try testing.expectEqual(@as(usize, 1), activity.entries().len);

    // `/resume s2`: the caller's id buffer is reused afterwards, so the
    // retention must have its own copy of the id.
    var sid_buf = [_]u8{ 's', '2' };
    try syncSession(sid_buf[0..], now);
    @memset(&sid_buf, 'x');
    try testing.expectEqual(@as(usize, 0), activity.entries().len);
    try testing.expect(store.find("alpha1") == null);
    try testing.expect(store.find("gamma33") != null);
    try testing.expect(store.find("delta44") != null);

    // A result retained now goes into `s2`, not `s1`.
    _ = try store.retain(try searchRecord(a, "fresh55", now));
    const s2_text = try readSessionText(a, &fx, "s2.jsonl");
    const s1_text = try readSessionText(a, &fx, "s1.jsonl");
    try testing.expect(std.mem.indexOf(u8, s2_text, "fresh55") != null);
    try testing.expect(std.mem.indexOf(u8, s1_text, "fresh55") == null);
    // The restore itself appended nothing to either file.
    try testing.expectEqual(@as(usize, 2), countOf(s1_text, "\"customType\":\"web-search-results\""));
    try testing.expectEqual(@as(usize, 3), countOf(s2_text, "\"customType\":\"web-search-results\""));
}

test "P23-C session_tree: expired fetched content is pruned from the cache, as the package's restore does" {
    var fx = try Fixture.init();
    defer fx.deinit();
    const a = fx.alloc();
    const now: i64 = 1_700_000_000_000;
    try iog.writeFile(fx.tmp.dir, "sess/s1.jsonl", try treeSession(a, "s1", "alpha1", "beta22", now));
    var lookup = fx.lookup(&.{});
    defer clear();
    const sess_dir = try iog.cwd().openDir(iog.get(), fx.sess_dir, .{ .iterate = true });
    var fs_store = try session.fs_store.Store.init(.{
        .alloc = a,
        .dir = sess_dir,
        .flush = .{ .always = {} },
        .replay = .{ .pi_carriers = true },
    });
    defer fs_store.deinit();
    var store = web_access.Store.init(a);
    defer store.deinit();
    configure(null, fx.agent_dir, &store, null, lookup.env(), now, false, true);
    configureSession(&fs_store.session_store, "s1");
    defer configureSession(null, null);
    const cache_dir = try fetchCacheDir(a, lookup.env());
    try iog.makePath(std.Io.Dir.cwd(), cache_dir);
    const old_path = try std.fs.path.join(a, &.{ cache_dir, "old111.json" });
    const fresh_path = try std.fs.path.join(a, &.{ cache_dir, "new222.json" });
    const old_file = try iog.createFileAbsolute(old_path, .{ .truncate = true });
    try iog.fileWriteAll(old_file, try std.fmt.allocPrint(a, "{{\"id\":\"old111\",\"type\":\"fetch\",\"timestamp\":{d},\"urls\":[]}}", .{now - 2 * 60 * 60_000}));
    try old_file.setTimestamps(iog.get(), .{ .modify_timestamp = .{ .new = .{ .nanoseconds = @as(i128, now - 2 * 60 * 60_000) * std.time.ns_per_ms } } });
    iog.close(old_file);
    const fresh_file = try iog.createFileAbsolute(fresh_path, .{ .truncate = true });
    try iog.fileWriteAll(fresh_file, try std.fmt.allocPrint(a, "{{\"id\":\"new222\",\"type\":\"fetch\",\"timestamp\":{d},\"urls\":[]}}", .{now - 1000}));
    try fresh_file.setTimestamps(iog.get(), .{ .modify_timestamp = .{ .new = .{ .nanoseconds = @as(i128, now - 1000) * std.time.ns_per_ms } } });
    iog.close(fresh_file);
    _ = try sessionChanged("s1", now);
    try testing.expect(!pathExists(old_path));
    try testing.expect(pathExists(fresh_path));
}

test "P23B shortcuts: the widget's text is the package's, and ctrl+shift+s reviews the results" {
    var fx = try Fixture.init();
    defer fx.deinit();
    const a = fx.alloc();
    var store = web_access.Store.init(a);
    defer store.deinit();
    defer clear();
    defer activity.clear();

    // `index.ts:995-1024`: the widget's header, its empty line and its rate.
    activity.clear();
    const widget = try activityWidgetText(a);
    defer a.free(widget);
    try testing.expect(std.mem.startsWith(u8, widget, "─── Web Search Activity "));
    try testing.expect(std.mem.indexOf(u8, widget, "  No activity yet") != null);
    try testing.expect(std.mem.indexOf(u8, widget, "Rate: 0/10") != null);
    try testing.expect(std.mem.endsWith(u8, widget, "\n"));

    // With a logged request the widget carries the package's entry line.
    const token = activity.start(.api, "brave", "typescript best practices");
    activity.complete(token, 200);
    const widget2 = try activityWidgetText(a);
    defer a.free(widget2);
    try testing.expect(std.mem.indexOf(u8, widget2, "API  \"typescript best practices\"") != null);

    // `ctrl+shift+s` opens the review of the stored results: the same rows
    // `/search` prints, or the package's empty line.
    const ctx: Ctx = .{ .alloc = a, .store = &store, .now_ms = 1_700_000_000_000 };
    const empty = try curateReply(ctx);
    defer a.free(empty.text);
    try expectReply(empty, "No stored search results");
    _ = try store.retain(try searchRecord(a, "abc123def", ctx.now_ms));
    const review = try curateReply(ctx);
    defer a.free(review.text);
    try testing.expect(std.mem.indexOf(u8, review.text, "Stored Search Results") != null);
    try testing.expect(std.mem.indexOf(u8, review.text, "[abc123] \"react hooks\" (1 queries) - 0m ago") != null);
}

test "P23-C curate key: ctrl+shift+s opens the curator on the newest retained result, the list otherwise" {
    // `index.ts:1783-1796`:
    //     pi.registerShortcut(curateKey, {
    //         description: "Review search results",
    //         handler: async (ctx) => {
    //             const entries = [...pendingCurates.entries()];
    //             if (entries.length === 0) return;
    //             const [callId, pc] = entries[entries.length - 1];
    //             if (pc.phase === "searching") { pc.browserPromise = openCuratorBrowser(callId, pc, ctx, false); ...
    // The chord opens the curator, not the transcript list: with a retained
    // result it starts the same window `/websearch` starts, on the newest
    // record's URL; with nothing retained — and in a run with no terminal to
    // show a window in — the list `/search` prints is the answer.
    var fx = try Fixture.init();
    defer fx.deinit();
    const a = fx.alloc();
    var store = web_access.Store.init(a);
    defer store.deinit();
    defer clear();
    defer window.shutdown();
    // A fake transport, so the curator's own searches never leave the machine,
    // and `autoOpenBrowser: false`, so no browser is opened.
    var fake: CurateKeyHttp = .{};
    try fx.writeConfig("{\"autoOpenBrowser\":false}");
    var lookup = fx.lookup(&.{});
    var cfg = try Config.load(a, lookup.env());
    defer cfg.deinit();
    const now: i64 = 1_700_000_000_000;

    var ctx: Ctx = .{
        .alloc = a,
        .store = &store,
        .config = &cfg,
        .http = &fake.http,
        .env = lookup.env(),
        .now_ms = now,
        .has_ui = true,
        .tools_enabled = true,
    };

    // Nothing retained: the list (`No stored search results`).
    const empty = try curateKey(ctx);
    defer empty.deinit(a);
    try std.testing.expect(empty == .list);
    try expectReply(empty.list, "No stored search results");
    try std.testing.expectEqual(@as(usize, 0), window.openCount());

    // One retained search: the curator opens on the newest record's URL.
    _ = try store.retain(try searchRecord(a, "abc123def", now));
    const opened = try curateKey(ctx);
    defer opened.deinit(a);
    try std.testing.expect(opened == .curator);
    try std.testing.expect(std.mem.startsWith(u8, opened.curator.text, "Opening web search curator..."));
    try std.testing.expectEqual(@as(usize, 1), window.openCount());
    try std.testing.expect((try window.newestUrl(a)) != null);
    const queries = (try window.newestQueries(a)) orelse return error.TestUnexpectedResult;
    defer {
        for (queries) |q| a.free(q);
        a.free(queries);
    }
    try std.testing.expectEqual(@as(usize, 1), queries.len);
    try std.testing.expectEqualStrings("https://one.example/a", queries[0]);
    window.shutdown();

    // A run with no terminal still prints the list.
    ctx.has_ui = false;
    const listed = try curateKey(ctx);
    defer listed.deinit(a);
    try std.testing.expect(listed == .list);
    try std.testing.expect(std.mem.indexOf(u8, listed.list.text, "Stored Search Results") != null);
    try std.testing.expectEqual(@as(usize, 0), window.openCount());
}

/// The transport the `ctrl+shift+s` test hands the curator: every request is
/// answered with an empty search so no connection is made.
const CurateKeyHttp = struct {
    http: plugin.Http = .{ .vt = &plugin.Http.Bind(@This(), fetch).vt },
    calls: usize = 0,

    fn fetch(self: *@This(), a: Allocator, _: plugin.Http.Request, _: ?*@import("../core/tools.zig").CancelSrc) Allocator.Error!plugin.Http.Reply {
        self.calls += 1;
        return .{ .response = .{
            .status = 200,
            .final_url = null,
            .content_type = try a.dupe(u8, "application/json"),
            .body = try a.dupe(u8, "{\"web\":{\"results\":[]}}"),
        } };
    }
};

// ---------------------------------------------------------------------------
// ENV-WIN: the environment the backends read, as Windows hands it out.
// ---------------------------------------------------------------------------

test "ENV-WIN: the backends' owned read keeps a PATH the borrowed read loses" {
    const a = testing.allocator;
    // A Windows PATH is routinely several kilobytes, longer than the kilobyte
    // the borrowed read copies into; such a value reads as unset there.
    var long_path: [2000]u8 = undefined;
    @memset(&long_path, 'p');
    var base: plugin.WindowsEnv = .{ .entries = &.{.{ .key = "PATH", .value = &long_path }} };
    var backend: BackendEnv = .{ .base = base.env() };

    // The borrowed read hands the run a PATH it cannot see...
    try testing.expect(backend.base.get("PATH") == null);
    // ...and the owned read keeps it whole, which is what the ssh and memory
    // tools ask for.
    const owned = (try backend.env().getOwned(a, "PATH")) orelse return error.TestUnexpectedResult;
    defer a.free(owned);
    try testing.expectEqualStrings(&long_path, owned);
}

test "RUNTIME-FINAL backend preserves the credential command environment snapshot" {
    var fx = try Fixture.init();
    defer fx.deinit();
    const a = fx.alloc();
    try fx.writeConfig("{\"braveApiKey\":\"config-only-placeholder\"}");
    var lookup = fx.lookup(&.{});
    var cfg = try Config.load(a, lookup.env());
    defer cfg.deinit();
    var base: plugin.WindowsEnv = .{ .entries = &.{
        .{ .key = "PATH", .value = "synthetic-path" },
        .{ .key = "OP_SESSION_fixture", .value = "synthetic-session" },
    } };
    var backend: BackendEnv = .{ .base = base.env(), .config = &cfg };
    var env_snapshot = try backend.env().snapshot(a);
    defer env_snapshot.deinit();
    try testing.expectEqualStrings("synthetic-path", env_snapshot.get("PATH").?);
    try testing.expectEqualStrings("synthetic-session", env_snapshot.get("OP_SESSION_fixture").?);
    try testing.expect(env_snapshot.get("BRAVE_API_KEY") == null);
    try testing.expect(env_snapshot.get("HOME") == null);
    try testing.expectEqualStrings("config-only-placeholder", backend.env().get("BRAVE_API_KEY").?);
}

test "P23-MODEL-CMDS run models stay live through command contexts" {
    const saved = snapshot();
    defer restore(saved);
    clear();
    const Owner = struct {
        id: []const u8 = "first",
        calls: usize = 0,
        fn current(context: ?*anyopaque) ?model_access.ModelInfo {
            const self: *@This() = @ptrCast(@alignCast(context orelse return null));
            self.calls += 1;
            return .{ .provider = "test-provider", .id = self.id, .api = "test-api" };
        }
    };
    var owner: Owner = .{};
    const access: model_access.Access = .{ .context = &owner, .current_fn = Owner.current };
    configureModels(&access);
    const ctx = Ctx.fromGlobals(std.testing.allocator);
    const live = ctx.models orelse return error.TestUnexpectedResult;
    const first = live.current() orelse return error.TestUnexpectedResult;
    try std.testing.expectEqualStrings("first", first.id);
    owner.id = "switched";
    const switched = live.current() orelse return error.TestUnexpectedResult;
    try std.testing.expectEqualStrings("switched", switched.id);
    try std.testing.expectEqual(@as(usize, 2), owner.calls);
}

test "P23-MODEL-CMDS nested restoration detaches inner model owner" {
    const saved = snapshot();
    defer restore(saved);
    clear();
    const outer: model_access.Access = .{ .models = &.{.{ .provider = "outer", .id = "one", .api = "test" }} };
    const inner: model_access.Access = .{ .models = &.{.{ .provider = "inner", .id = "two", .api = "test" }} };
    configureModels(&outer);
    const parent = snapshot();
    configureModels(&inner);
    const nested = Ctx.fromGlobals(std.testing.allocator).models orelse return error.TestUnexpectedResult;
    try std.testing.expectEqualStrings("inner", nested.getAll()[0].provider);
    restore(parent);
    const resumed = Ctx.fromGlobals(std.testing.allocator).models orelse return error.TestUnexpectedResult;
    try std.testing.expectEqualStrings("outer", resumed.getAll()[0].provider);
    clear();
    try std.testing.expect(Ctx.fromGlobals(std.testing.allocator).models == null);
}

test "P23-WTF8-FOLLOW retention emits JSON escapes for lone units" {
    const a = testing.allocator;
    var record = try fetchRecord(a, "surrogate1", 1_700_000_000_000);
    defer record.deinit(a);
    a.free(record.urls[0].title);
    a.free(record.urls[0].content);
    record.urls[0].title = try a.dupe(u8, "x\xed\xa0\x80");
    record.urls[0].content = try a.dupe(u8, "A\xed\xb0\x80Z😀");
    const metadata = try recordJson(a, &record);
    defer a.free(metadata);
    const body = try cacheFileJson(a, &record);
    defer a.free(body);
    try testing.expect(std.unicode.utf8ValidateSlice(metadata));
    try testing.expect(std.unicode.utf8ValidateSlice(body));
    const oh = @import("ohsnap"){};
    try oh.snap(@src(),
        \\{"id":"surrogate1","type":"fetch","timestamp":1700000000000,"urlMetadata":[{"url":"https://docs.example.com/article","title":"x\ud800","error":null,"contentLength":5}],"fetchCache":{"version":1,"key":"surrogate1.json","storedAt":1700000000000}}
    ).expectEqualFmt(FollowJson{ .text = metadata });
    try oh.snap(@src(),
        \\{"id":"surrogate1","type":"fetch","timestamp":1700000000000,"urls":[{"url":"https://docs.example.com/article","title":"x\ud800","content":"A\udc00Z😀","error":null}]}
    ).expectEqualFmt(FollowJson{ .text = body });
}

test "P23-WTF8-FOLLOW escaped search and research entries restore losslessly" {
    const a = testing.allocator;
    const now: i64 = 1_700_000_000_000;
    var search_record = (try parseStoredRecord(a, "{\"id\":\"s1\",\"type\":\"search\",\"timestamp\":1700000000000,\"queries\":[{\"query\":\"\\ud800\",\"answer\":\"😀\",\"provider\":\"brave\",\"results\":[{\"title\":\"\\udc00\",\"url\":\"https://fixture.test\",\"snippet\":\"\\ud800\"}],\"error\":null}]}", now)) orelse return error.TestUnexpectedResult;
    defer search_record.deinit(a);
    try testing.expectEqualStrings("\xed\xa0\x80", search_record.queries[0].query);
    try testing.expectEqualStrings("\xed\xb0\x80", search_record.queries[0].results[0].title);
    var research = (try parseStoredRecord(a, "{\"id\":\"r1\",\"type\":\"research\",\"timestamp\":1700000000000,\"artifact\":{\"text\":\"\\ud800\",\"emoji\":\"😀\"}}", now)) orelse return error.TestUnexpectedResult;
    defer research.deinit(a);
    const oh = @import("ohsnap"){};
    try oh.snap(@src(),
        \\{"text":"\ud800","emoji":"😀"}
    ).expectEqualFmt(FollowJson{ .text = research.artifact.? });
}

test "P23-WTF8-FOLLOW fetched session and cache restore preserve lone units" {
    var fx = try Fixture.init();
    defer fx.deinit();
    const a = fx.alloc();
    var lookup = fx.lookup(&.{});
    defer clear();
    const dir = try iog.cwd().openDir(iog.get(), fx.sess_dir, .{ .iterate = true });
    var fs_store = try session.fs_store.Store.init(.{
        .alloc = a,
        .dir = dir,
        .flush = .{ .always = {} },
        .replay = .{ .pi_carriers = true },
    });
    defer fs_store.deinit();
    var store = web_access.Store.init(a);
    defer store.deinit();
    configureSession(&fs_store.session_store, "s1");
    defer configureSession(null, null);
    const now: i64 = 1_700_000_000_000;
    configure(null, fx.agent_dir, &store, null, lookup.env(), now, false, true);
    try fs_store.session_store.append("s1", .{ .at_ms = now - 10, .data = .{ .text = .{ .text = "ready" } } });
    try fs_store.session_store.append("s1", .{ .at_ms = now - 9, .data = .{ .stop = .{ .reason = .done } } });
    var record = try fetchRecord(a, "surrogate2", now);
    a.free(record.urls[0].title);
    a.free(record.urls[0].content);
    record.urls[0].title = try a.dupe(u8, "title\xed\xa0\x80");
    record.urls[0].content = try a.dupe(u8, "content\xed\xb0\x80😀");
    _ = try store.retain(record);
    var restored = web_access.Store.init(a);
    defer restored.deinit();
    try testing.expectEqual(@as(usize, 1), try restoreFromSession(a, &restored, &fs_store.session_store, "s1", now + 1));
    const fetched = restored.find("surrogate2") orelse return error.TestUnexpectedResult;
    try testing.expectEqual(@as(usize, 1), fetched.urls.len);
    try testing.expectEqualStrings("title\xed\xa0\x80", fetched.urls[0].title);
    try testing.expectEqualStrings("content\xed\xb0\x80😀", fetched.urls[0].content);
}

const FollowJson = struct {
    text: []const u8,
    pub fn format(self: @This(), writer: *std.Io.Writer) !void {
        try writer.writeAll(self.text);
    }
};

fn restoredSearchAllocationCase(alloc: Allocator) !void {
    const value = (try parseStoredRecord(alloc, "{\"id\":\"s1\",\"type\":\"search\",\"timestamp\":1700000000000,\"queries\":[{\"query\":\"query\",\"answer\":\"answer\",\"provider\":\"brave\",\"results\":[{\"title\":\"title\",\"url\":\"https://fixture.test\",\"snippet\":\"snippet\"}],\"error\":\"detail\"}]}", 1_700_000_000_001)) orelse return error.TestUnexpectedResult;
    defer value.deinit(alloc);
    try testing.expectEqual(@as(usize, 1), value.queries.len);
    try testing.expectEqual(@as(usize, 1), value.queries[0].results.len);
}

test "P23-RESTORE-ALLOC search restore rolls back every allocation" {
    try testing.checkAllAllocationFailures(testing.allocator, restoredSearchAllocationCase, .{});
}

fn restoredCacheAllocationCase(alloc: Allocator) !void {
    const urls = (try readCachedUrls(alloc, "cached1")) orelse return error.TestUnexpectedResult;
    defer {
        for (urls) |url| url.deinit(alloc);
        alloc.free(urls);
    }
    try testing.expectEqual(@as(usize, 1), urls.len);
}

test "P23-RESTORE-ALLOC fetched cache restore rolls back every allocation" {
    var fx = try Fixture.init();
    defer fx.deinit();
    const a = fx.alloc();
    var lookup = fx.lookup(&.{});
    defer clear();
    configure(null, fx.agent_dir, null, null, lookup.env(), 1_700_000_000_000, false, true);
    const dir_path = try fetchCacheDir(a, lookup.env());
    try iog.makePath(std.Io.Dir.cwd(), dir_path);
    const path = try std.fs.path.join(a, &.{ dir_path, "cached1.json" });
    try iog.writeFile(std.Io.Dir.cwd(), path, "{\"id\":\"cached1\",\"type\":\"fetch\",\"timestamp\":1700000000000,\"urls\":[{\"url\":\"https://fixture.test\",\"title\":\"title\",\"content\":\"body\",\"error\":\"detail\"}]}");
    try testing.checkAllAllocationFailures(testing.allocator, restoredCacheAllocationCase, .{});
}

test "P23-RESTORE-ALLOC malformed metadata frees copied IDs" {
    const a = testing.allocator;
    const unknown = try parseStoredRecord(a, "{\"id\":\"bad1\",\"type\":\"unknown\",\"timestamp\":1700000000000}", 1_700_000_000_001);
    if (unknown) |record| record.deinit(a);
    try testing.expect(unknown == null);
    const bad_queries = try parseStoredRecord(a, "{\"id\":\"bad2\",\"type\":\"search\",\"timestamp\":1700000000000,\"queries\":42}", 1_700_000_000_001);
    if (bad_queries) |record| record.deinit(a);
    try testing.expect(bad_queries == null);
}

test "P23-EDGE slash details count UTF16 units" {
    const a = testing.allocator;
    var record = try fetchRecord(a, "edge1", 1_700_000_000_000);
    defer record.deinit(a);
    a.free(record.urls[0].content);
    record.urls[0].content = try a.dupe(u8, "é😀");
    const text = try detailsText(a, &record, 1_700_000_000_000);
    defer a.free(text);
    try review_edge_oh.snap(@src(),
        \\ID: edge1
        \\Type: fetch
        \\Age: 0m
        \\
        \\URLs:
        \\- https://docs.example.com/article (3 chars)
        \\
    ).expectEqualFmt(FollowJson{ .text = text });
}

test "P23-EDGE session records larger than one MiB restore queries" {
    const a = testing.allocator;
    const now = 1_700_000_000_000;
    var record = try searchRecord(a, "large1", now);
    defer record.deinit(a);
    const query = try a.alloc(u8, 1024 * 1024 + 17);
    @memset(query, 'q');
    a.free(record.queries[0].query);
    record.queries[0].query = query;
    const json = try recordJson(a, &record);
    defer a.free(json);
    const restored = (try parseStoredRecord(a, json, now + 1)) orelse return error.LargeSessionRecordLost;
    defer restored.deinit(a);
    try testing.expectEqualStrings(query, restored.queries[0].query);
}

test "P23-EDGE full eight MiB page survives actual cache restore" {
    var fx = try Fixture.init();
    defer fx.deinit();
    const a = testing.allocator;
    var lookup = fx.lookup(&.{});
    defer clear();
    const now = 1_700_000_000_000;
    configure(null, fx.agent_dir, null, null, lookup.env(), now, false, true);
    var record = try fetchRecord(a, "largecache", now);
    defer record.deinit(a);
    const content = try a.alloc(u8, 8 * 1024 * 1024);
    @memset(content, 'c');
    a.free(record.urls[0].content);
    record.urls[0].content = content;
    const json = try cacheFileJson(a, &record);
    defer a.free(json);
    const dir = try fetchCacheDir(fx.alloc(), lookup.env());
    try iog.makePath(std.Io.Dir.cwd(), dir);
    const path = try std.fs.path.join(fx.alloc(), &.{ dir, "largecache.json" });
    try iog.writeFile(std.Io.Dir.cwd(), path, json);
    const restored = (try readCachedUrls(a, "largecache")) orelse return error.LargeCacheLost;
    defer {
        for (restored) |url| url.deinit(a);
        a.free(restored);
    }
    try testing.expectEqual(@as(usize, 1), restored.len);
    try testing.expectEqualStrings(content, restored[0].content);
}

test "P23-EDGE configuration loads escaped lone UTF16 units" {
    var fx = try Fixture.init();
    defer fx.deinit();
    try fx.writeConfig("{\"marker\":\"\\ud800\"}");
    var lookup = fx.lookup(&.{});
    var config = try Config.load(testing.allocator, lookup.env());
    defer config.deinit();
    const json = try @import("../core/tools/pi_args.zig").projectedAlloc(testing.allocator, config.root, .{});
    defer testing.allocator.free(json);
    try review_edge_oh.snap(@src(),
        \\{"marker":"\ud800"}
    ).expectEqualFmt(FollowJson{ .text = json });
}

test "P23-EDGE configuration save preserves escaped lone UTF16 units" {
    var fx = try Fixture.init();
    defer fx.deinit();
    try fx.writeConfig("{\"marker\":\"\\ud800\"}");
    const path = try std.fs.path.join(testing.allocator, &.{ fx.agent_dir, "web-search.json" });
    var config: Config = .{ .alloc = testing.allocator, .path = path };
    defer config.deinit();
    try config.save(&.{.{ .key = "other", .value = .{ .integer = 1 } }});
    const disk = try fx.readConfig();
    try testing.expect(std.unicode.utf8ValidateSlice(disk));
    try review_edge_oh.snap(@src(),
        \\{
        \\  "marker": "\ud800",
        \\  "other": 1
        \\}
        \\
    ).expectEqualFmt(FollowJson{ .text = disk });
}

const review_edge_oh = @import("ohsnap"){};

fn reviewConfigLoadAllocation(alloc: Allocator, env: plugin.Env) !void {
    var config = try Config.load(alloc, env);
    defer config.deinit();
    try testing.expectEqual(@as(usize, 0), config.error_text.len);
    try testing.expect(config.root == .object);
}

test "P23-EDGE configuration load rolls back nested ownership on OOM" {
    var fx = try Fixture.init();
    defer fx.deinit();
    try fx.writeConfig("{\"nested\":[\"first\",{\"second\":\"third\"}]}");
    var lookup = fx.lookup(&.{});
    try testing.checkAllAllocationFailures(testing.allocator, reviewConfigLoadAllocation, .{lookup.env()});
}

fn reviewConfigSaveAllocation(alloc: Allocator, fx: *Fixture) !void {
    const original = "{\"prior\":{\"first\":\"one\",\"second\":[\"two\",\"three\"]}}";
    try fx.writeConfig(original);
    const path = try std.fs.path.join(alloc, &.{ fx.agent_dir, "web-search.json" });
    var config: Config = .{ .alloc = alloc, .path = path };
    defer config.deinit();
    config.save(&.{.{ .key = "other", .value = .{ .integer = 1 } }}) catch |err| {
        if (err == error.OutOfMemory) {
            const disk = try fx.readConfig();
            try testing.expectEqualStrings(original, disk);
        }
        return err;
    };
}

test "P23-EDGE configuration save allocates owned state before disk mutation" {
    var fx = try Fixture.init();
    defer fx.deinit();
    try testing.checkAllAllocationFailures(testing.allocator, reviewConfigSaveAllocation, .{&fx});
}

fn retentionSession(fx: *Fixture, alloc: Allocator) !session.fs_store.Store {
    const dir = try iog.cwd().openDir(iog.get(), fx.sess_dir, .{ .iterate = true });
    errdefer dir.close(iog.get());
    return session.fs_store.Store.init(.{
        .alloc = alloc,
        // The replay reader owns its events through the work allocator.
        // Keep those allocations visible to the fixture's failure sweep.
        .work = alloc,
        .dir = dir,
        .flush = .{ .always = {} },
        .replay = .{ .pi_carriers = true },
    });
}

fn seedRetentionSession(store: *session.SessionStore) !void {
    try store.append("s1", .{ .at_ms = 1_699_999_999_990, .data = .{ .text = .{ .text = "fixture answer" } } });
    try store.append("s1", .{ .at_ms = 1_699_999_999_991, .data = .{ .stop = .{ .reason = .done } } });
}

fn publicRestoreAllocationCase(alloc: Allocator, session_store: *session.SessionStore) !void {
    // The restored Store and every restored Record must have the same owner.
    // The durable fixture/replay reader deliberately use the base allocator.
    var restored = web_access.Store.init(alloc);
    defer restored.deinit();
    try testing.expectEqual(@as(usize, 2), try restoreFromSession(alloc, &restored, session_store, "s1", 1_700_000_000_001));
    const restored_search = restored.find("search1") orelse return error.TestUnexpectedResult;
    const fetched = restored.find("cached1") orelse return error.TestUnexpectedResult;
    try testing.expectEqualStrings("react hooks", restored_search.queries[0].query);
    try testing.expectEqualStrings("the whole page", fetched.urls[0].content);
}

fn sweepPublicRestoreAllocations(session_store: *session.SessionStore) !void {
    // Disallow backing in-place resize/remap in both passes so the number of
    // allocation sites cannot depend on the heap addresses a prior pass used.
    var counted = testing.FailingAllocator.init(testing.allocator, .{ .resize_fail_index = 0 });
    try publicRestoreAllocationCase(counted.allocator(), session_store);
    for (0..counted.alloc_index) |index| {
        var failing = testing.FailingAllocator.init(testing.allocator, .{ .fail_index = index, .resize_fail_index = 0 });
        const attempt = publicRestoreAllocationCase(failing.allocator(), session_store);
        try testing.expect(failing.has_induced_failure);
        try testing.expectError(error.OutOfMemory, attempt);
        try testing.expectEqual(failing.allocated_bytes, failing.freed_bytes);
    }
    try testing.expectEqual(counted.allocated_bytes, counted.freed_bytes);
}

test "P23-RETENTION public restore reports every allocation failure and frees adopted ownership" {
    var fx = try Fixture.init();
    defer fx.deinit();
    const a = fx.alloc();
    var lookup = fx.lookup(&.{});
    defer clear();
    var fs_store = try retentionSession(&fx, a);
    defer fs_store.deinit();
    try seedRetentionSession(&fs_store.session_store);
    var retained = web_access.Store.init(a);
    defer retained.deinit();
    configureSession(&fs_store.session_store, "s1");
    defer configureSession(null, null);
    configure(null, fx.agent_dir, &retained, null, lookup.env(), 1_700_000_000_000, false, true);
    _ = try retained.retain(try searchRecord(a, "search1", 1_700_000_000_000));
    _ = try retained.retain(try fetchRecord(a, "cached1", 1_700_000_000_000));
    try sweepPublicRestoreAllocations(&fs_store.session_store);
}

test "P23-RETENTION public write prune and resume preserve a page larger than four KiB" {
    var fx = try Fixture.init();
    defer fx.deinit();
    const a = fx.alloc();
    var lookup = fx.lookup(&.{});
    defer clear();
    var fs_store = try retentionSession(&fx, a);
    defer fs_store.deinit();
    try seedRetentionSession(&fs_store.session_store);
    var retained = web_access.Store.init(a);
    defer retained.deinit();
    configureSession(&fs_store.session_store, "s1");
    defer configureSession(null, null);
    configure(null, fx.agent_dir, &retained, null, lookup.env(), 1_700_000_000_000, false, true);
    var page = try fetchRecord(a, "large1", 1_700_000_000_000);
    a.free(page.urls[0].content);
    page.urls[0].content = try a.alloc(u8, 8192);
    @memset(@constCast(page.urls[0].content), 'x');
    _ = try retained.retain(page);
    const cache_dir = try fetchCacheDir(a, lookup.env());
    const cache_path = try std.fs.path.join(a, &.{ cache_dir, "large1.json" });
    try testing.expect(pathExists(cache_path));
    // A second real retained fetch invokes the normal pre-write prune.
    _ = try retained.retain(try fetchRecord(a, "next22", 1_700_000_000_001));
    try testing.expect(pathExists(cache_path));
    var restored = web_access.Store.init(testing.allocator);
    defer restored.deinit();
    try testing.expectEqual(@as(usize, 2), try restoreFromSession(testing.allocator, &restored, &fs_store.session_store, "s1", 1_700_000_000_002));
    const fetched = restored.find("large1") orelse return error.TestUnexpectedResult;
    try testing.expectEqual(@as(usize, 1), fetched.urls.len);
    try testing.expectEqualStrings(page.urls[0].content, fetched.urls[0].content);
    try testing.expect(pathExists(cache_path));
}

test "P23-RETENTION public restore reports replay allocation failure" {
    var fx = try Fixture.init();
    defer fx.deinit();
    var lookup = fx.lookup(&.{});
    defer clear();
    configure(null, fx.agent_dir, null, null, lookup.env(), 1_700_000_000_000, false, true);
    var failing = testing.FailingAllocator.init(testing.allocator, .{});
    var fs_store = try retentionSession(&fx, failing.allocator());
    defer fs_store.deinit();
    try seedRetentionSession(&fs_store.session_store);
    // Only replay's first allocation fails; the fixture is already durable.
    failing.fail_index = failing.alloc_index;
    var restored = web_access.Store.init(testing.allocator);
    defer restored.deinit();
    try testing.expectError(error.OutOfMemory, restoreFromSession(testing.allocator, &restored, &fs_store.session_store, "s1", 1_700_000_000_001));
}

test "P23-RETENTION public restore reports an unreadable cache and preserves it" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    var fx = try Fixture.init();
    defer fx.deinit();
    const a = fx.alloc();
    var lookup = fx.lookup(&.{});
    defer clear();
    var fs_store = try retentionSession(&fx, a);
    defer fs_store.deinit();
    try seedRetentionSession(&fs_store.session_store);
    var retained = web_access.Store.init(a);
    defer retained.deinit();
    configureSession(&fs_store.session_store, "s1");
    defer configureSession(null, null);
    configure(null, fx.agent_dir, &retained, null, lookup.env(), 1_700_000_000_000, false, true);
    _ = try retained.retain(try fetchRecord(a, "cached1", 1_700_000_000_000));
    const cache_dir = try fetchCacheDir(a, lookup.env());
    const cache_path = try std.fs.path.join(a, &.{ cache_dir, "cached1.json" });
    try iog.deleteFileAbsolute(cache_path);
    // Linux open succeeds on a directory; the real file reader returns ReadFailed.
    try iog.makePath(iog.cwd(), cache_path);
    var restored = web_access.Store.init(testing.allocator);
    defer restored.deinit();
    try testing.expectError(error.ReadFailed, restoreFromSession(testing.allocator, &restored, &fs_store.session_store, "s1", 1_700_000_000_001));
    try testing.expect(pathExists(cache_path));
    try testing.expectEqual(@as(usize, 0), restored.records.items.len);
}

test "P23-RETENTION public restore reports a cache directory open failure" {
    var fx = try Fixture.init();
    defer fx.deinit();
    const a = fx.alloc();
    var lookup = fx.lookup(&.{});
    defer clear();
    configure(null, fx.agent_dir, null, null, lookup.env(), 1_700_000_000_000, false, true);
    var fs_store = try retentionSession(&fx, a);
    defer fs_store.deinit();
    try seedRetentionSession(&fs_store.session_store);
    const cache_dir = try fetchCacheDir(a, lookup.env());
    try iog.writeFile(iog.cwd(), cache_dir, "not a directory");
    var restored = web_access.Store.init(testing.allocator);
    defer restored.deinit();
    try testing.expectError(error.NotDir, restoreFromSession(testing.allocator, &restored, &fs_store.session_store, "s1", 1_700_000_000_001));
    try testing.expect(pathExists(cache_dir));
}

test "P23-RETENTION direct cache read cap remains a resource error at the possible race boundary" {
    var fx = try Fixture.init();
    defer fx.deinit();
    const a = fx.alloc();
    var lookup = fx.lookup(&.{});
    defer clear();
    configure(null, fx.agent_dir, null, null, lookup.env(), 1_700_000_000_000, false, true);
    const cache_dir = try fetchCacheDir(a, lookup.env());
    try iog.makePath(iog.cwd(), cache_dir);
    const cache_path = try std.fs.path.join(a, &.{ cache_dir, "capped1.json" });
    const file = try iog.createFileAbsolute(cache_path, .{ .truncate = true });
    defer iog.close(file);
    try file.setLength(iog.get(), max_cache_bytes + 1);
    // Public restore prunes a file this large by design. This direct boundary
    // represents a cache growing between pruning and its later bounded read.
    const bounded_read: anyerror!void = blk: {
        const restored = parseStoredRecord(testing.allocator, "{\"id\":\"capped1\",\"type\":\"fetch\",\"timestamp\":1700000000000}", 1_700_000_000_001) catch |err| break :blk err;
        if (restored) |record| record.deinit(testing.allocator);
        break :blk {};
    };
    try testing.expectError(error.StreamTooLong, bounded_read);
    try testing.expect(pathExists(cache_path));
}

test "P23-RETENTION public prune evicts a file exceeding cache capacity" {
    var fx = try Fixture.init();
    defer fx.deinit();
    const a = fx.alloc();
    var lookup = fx.lookup(&.{});
    defer clear();
    configure(null, fx.agent_dir, null, null, lookup.env(), 1_700_000_000_000, false, true);
    var fs_store = try retentionSession(&fx, a);
    defer fs_store.deinit();
    try seedRetentionSession(&fs_store.session_store);
    const cache_dir = try fetchCacheDir(a, lookup.env());
    try iog.makePath(iog.cwd(), cache_dir);
    const cache_path = try std.fs.path.join(a, &.{ cache_dir, "huge11.json" });
    const file = try iog.createFileAbsolute(cache_path, .{ .truncate = true });
    try file.setLength(iog.get(), max_cache_bytes + 1);
    iog.close(file);
    var restored = web_access.Store.init(testing.allocator);
    defer restored.deinit();
    try testing.expectEqual(@as(usize, 0), try restoreFromSession(testing.allocator, &restored, &fs_store.session_store, "s1", 1_700_000_000_001));
    try testing.expect(!pathExists(cache_path));
}

test "P23-RETENTION public prune TTL subtraction cannot overflow" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    var fx = try Fixture.init();
    defer fx.deinit();
    const a = fx.alloc();
    var lookup = fx.lookup(&.{});
    defer clear();
    configure(null, fx.agent_dir, null, null, lookup.env(), 1_700_000_000_000, false, true);
    var fs_store = try retentionSession(&fx, a);
    defer fs_store.deinit();
    try seedRetentionSession(&fs_store.session_store);
    const cache_dir = try fetchCacheDir(a, lookup.env());
    try iog.makePath(iog.cwd(), cache_dir);
    const cache_path = try std.fs.path.join(a, &.{ cache_dir, "old111.json" });
    const file = try iog.createFileAbsolute(cache_path, .{ .truncate = true });
    try iog.fileWriteAll(file, "{\"id\":\"old111\",\"type\":\"fetch\",\"timestamp\":-1,\"urls\":[]}");
    try file.setTimestamps(iog.get(), .{ .modify_timestamp = .{ .new = .{ .nanoseconds = -1_000_000 } } });
    iog.close(file);
    var restored = web_access.Store.init(testing.allocator);
    defer restored.deinit();
    try testing.expectEqual(@as(usize, 0), try restoreFromSession(testing.allocator, &restored, &fs_store.session_store, "s1", std.math.maxInt(i64)));
    try testing.expect(!pathExists(cache_path));
}

test "P23-RETENTION public prune uses filesystem mtime independently of record timestamp" {
    var fx = try Fixture.init();
    defer fx.deinit();
    const a = fx.alloc();
    const now: i64 = 1_700_000_000_000;
    var lookup = fx.lookup(&.{});
    defer clear();
    configure(null, fx.agent_dir, null, null, lookup.env(), now, false, true);
    var fs_store = try retentionSession(&fx, a);
    defer fs_store.deinit();
    try seedRetentionSession(&fs_store.session_store);
    const cache_dir = try fetchCacheDir(a, lookup.env());
    try iog.makePath(iog.cwd(), cache_dir);
    const old_path = try std.fs.path.join(a, &.{ cache_dir, "mtime1.json" });
    const fresh_path = try std.fs.path.join(a, &.{ cache_dir, "record1.json" });
    const old = try iog.createFileAbsolute(old_path, .{ .truncate = true });
    try iog.fileWriteAll(old, "{\"id\":\"mtime1\",\"type\":\"fetch\",\"timestamp\":1700000000000,\"urls\":[]}");
    try old.setTimestamps(iog.get(), .{ .modify_timestamp = .{ .new = .{ .nanoseconds = @as(i128, now - 2 * cache_ttl_ms) * std.time.ns_per_ms } } });
    iog.close(old);
    const fresh = try iog.createFileAbsolute(fresh_path, .{ .truncate = true });
    try iog.fileWriteAll(fresh, "{\"id\":\"record1\",\"type\":\"fetch\",\"timestamp\":0,\"urls\":[]}");
    try fresh.setTimestamps(iog.get(), .{ .modify_timestamp = .{ .new = .{ .nanoseconds = @as(i128, now) * std.time.ns_per_ms } } });
    iog.close(fresh);
    var restored = web_access.Store.init(testing.allocator);
    defer restored.deinit();
    try testing.expectEqual(@as(usize, 0), try restoreFromSession(testing.allocator, &restored, &fs_store.session_store, "s1", now));
    try testing.expect(!pathExists(old_path));
    try testing.expect(pathExists(fresh_path));
}

test "P23-RETENTION public restore tolerates missing and malformed optional cache data" {
    var fx = try Fixture.init();
    defer fx.deinit();
    const a = fx.alloc();
    var lookup = fx.lookup(&.{});
    defer clear();
    var fs_store = try retentionSession(&fx, a);
    defer fs_store.deinit();
    try seedRetentionSession(&fs_store.session_store);
    var retained = web_access.Store.init(a);
    defer retained.deinit();
    configureSession(&fs_store.session_store, "s1");
    defer configureSession(null, null);
    configure(null, fx.agent_dir, &retained, null, lookup.env(), 1_700_000_000_000, false, true);
    for ([_][]const u8{ "badjs1", "badobj1", "gone11" }) |id| {
        _ = try retained.retain(try fetchRecord(a, id, 1_700_000_000_000));
    }
    const invalid_metadata = [_]session.Event.Custom{.{
        .custom_type = entry_type,
        .data_json = "{\"id\":\"badmeta\",\"type\":\"search\",\"timestamp\":1700000000000,\"queries\":42}",
    }};
    try fs_store.session_store.append("s1", .{ .at_ms = 1_700_000_000_000, .custom = &invalid_metadata });
    const cache_dir = try fetchCacheDir(a, lookup.env());
    const bad_json = try std.fs.path.join(a, &.{ cache_dir, "badjs1.json" });
    const bad_shape = try std.fs.path.join(a, &.{ cache_dir, "badobj1.json" });
    const missing = try std.fs.path.join(a, &.{ cache_dir, "gone11.json" });
    try iog.writeFile(iog.cwd(), bad_json, "{");
    try iog.writeFile(iog.cwd(), bad_shape, "{\"urls\":42}");
    try iog.deleteFileAbsolute(missing);
    var restored = web_access.Store.init(testing.allocator);
    defer restored.deinit();
    try testing.expectEqual(@as(usize, 3), try restoreFromSession(testing.allocator, &restored, &fs_store.session_store, "s1", 1_700_000_000_001));
    for ([_][]const u8{ "badjs1", "badobj1", "gone11" }) |id| {
        const record = restored.find(id) orelse return error.TestUnexpectedResult;
        try testing.expectEqual(@as(usize, 0), record.urls.len);
    }
    try testing.expect(restored.find("badmeta") == null);
    try testing.expect(pathExists(bad_json));
    try testing.expect(pathExists(bad_shape));
    try testing.expect(!pathExists(missing));
    try testing.expectEqual(@as(usize, 0), try restoreFromSession(testing.allocator, &restored, &fs_store.session_store, "missing-session", 1_700_000_000_001));
}

test "P23-RETENTION public restore preserves cache on a parser resource limit" {
    var fx = try Fixture.init();
    defer fx.deinit();
    const a = fx.alloc();
    var lookup = fx.lookup(&.{});
    defer clear();
    var fs_store = try retentionSession(&fx, a);
    defer fs_store.deinit();
    try seedRetentionSession(&fs_store.session_store);
    var retained = web_access.Store.init(a);
    defer retained.deinit();
    configureSession(&fs_store.session_store, "s1");
    defer configureSession(null, null);
    configure(null, fx.agent_dir, &retained, null, lookup.env(), 1_700_000_000_000, false, true);
    _ = try retained.retain(try fetchRecord(a, "cached1", 1_700_000_000_000));
    const cache_dir = try fetchCacheDir(a, lookup.env());
    const cache_path = try std.fs.path.join(a, &.{ cache_dir, "cached1.json" });
    // The cache body remains valid JSON and has valid fetched URLs. An extra
    // field exceeds the actual native parser's default container-depth limit.
    const limits: @import("../core/pi_stream_json.zig").Limits = .{};
    const levels = limits.max_depth + 1;
    const prefix = "{\"id\":\"cached1\",\"type\":\"fetch\",\"timestamp\":1700000000000,\"urls\":[{\"url\":\"https://fixture.test\",\"title\":\"title\",\"content\":\"body\"}],\"extra\":";
    const body = try a.alloc(u8, prefix.len + 2 * levels + 5);
    @memcpy(body[0..prefix.len], prefix);
    @memset(body[prefix.len..][0..levels], '[');
    @memcpy(body[prefix.len + levels ..][0..4], "null");
    @memset(body[prefix.len + levels + 4 ..][0..levels], ']');
    body[body.len - 1] = '}';
    try iog.writeFile(iog.cwd(), cache_path, body);
    var restored = web_access.Store.init(testing.allocator);
    defer restored.deinit();
    try testing.expectError(error.LimitExceeded, restoreFromSession(testing.allocator, &restored, &fs_store.session_store, "s1", 1_700_000_000_001));
    try testing.expect(pathExists(cache_path));
    try testing.expectEqual(@as(usize, 0), restored.records.items.len);
}

fn boundSetting(store: *const web_access.Store, key: []const u8) ?[]const u8 {
    const value = store.config.setting(key) orelse return null;
    return if (value == .string) value.string else null;
}

fn settingsBindingOrder(config_first: bool) !void {
    const prior = snapshot();
    defer restore(prior);
    clear();
    var fx = try Fixture.init();
    defer fx.deinit();
    try fx.writeConfig("{\"serplyApiKey\":\"first-public-key\"}");
    var lookup = fx.lookup(&.{});
    var config = try Config.load(testing.allocator, lookup.env());
    defer config.deinit();
    var store = web_access.Store.init(testing.allocator);
    defer store.deinit();
    defer clear();
    if (config_first) setConfig(&config);
    configure(fx.root, fx.agent_dir, &store, null, lookup.env(), 0, false, true);
    if (!config_first) setConfig(&config);
    try testing.expect(store.config.settings == &config.root);
    try testing.expectEqualStrings("first-public-key", boundSetting(&store, "serplyApiKey") orelse return error.TestUnexpectedResult);
    const root_address = &config.root;
    try config.save(&.{.{ .key = "serplyApiKey", .value = .{ .string = "updated-public-key" } }});
    try testing.expect(store.config.settings == root_address);
    try testing.expectEqualStrings("updated-public-key", boundSetting(&store, "serplyApiKey") orelse return error.TestUnexpectedResult);
    setConfig(null);
    try testing.expect(store.config.settings == null);
}

test "P23-SETTINGS-BIND config before store follows saved root and detaches" {
    try settingsBindingOrder(true);
}

test "P23-SETTINGS-BIND store before config follows saved root and detaches" {
    try settingsBindingOrder(false);
}

test "P23-SETTINGS-BIND store replacement clear and nested restore release borrowed config" {
    const prior = snapshot();
    defer restore(prior);
    clear();
    var outer_fx = try Fixture.init();
    defer outer_fx.deinit();
    var inner_fx = try Fixture.init();
    defer inner_fx.deinit();
    try outer_fx.writeConfig("{\"serplyApiKey\":\"outer-public-key\"}");
    try inner_fx.writeConfig("{\"serplyApiKey\":\"inner-public-key\"}");
    var outer_env = outer_fx.lookup(&.{});
    var inner_env = inner_fx.lookup(&.{});
    var outer_config = try Config.load(testing.allocator, outer_env.env());
    defer outer_config.deinit();
    var inner_config = try Config.load(testing.allocator, inner_env.env());
    defer inner_config.deinit();
    var outer_store = web_access.Store.init(testing.allocator);
    defer outer_store.deinit();
    var inner_store = web_access.Store.init(testing.allocator);
    defer inner_store.deinit();
    defer clear();

    configure(outer_fx.root, outer_fx.agent_dir, &outer_store, null, outer_env.env(), 0, false, true);
    setConfig(&outer_config);
    try testing.expectEqualStrings("outer-public-key", boundSetting(&outer_store, "serplyApiKey") orelse return error.TestUnexpectedResult);
    const parent = snapshot();
    configure(inner_fx.root, inner_fx.agent_dir, &inner_store, null, inner_env.env(), 0, false, true);
    try testing.expect(outer_store.config.settings == null);
    setConfig(&inner_config);
    try testing.expectEqualStrings("inner-public-key", boundSetting(&inner_store, "serplyApiKey") orelse return error.TestUnexpectedResult);
    restore(parent);
    try testing.expect(inner_store.config.settings == null);
    try testing.expectEqualStrings("outer-public-key", boundSetting(&outer_store, "serplyApiKey") orelse return error.TestUnexpectedResult);
    clear();
    try testing.expect(outer_store.config.settings == null);
    try testing.expect(inner_store.config.settings == null);
}
