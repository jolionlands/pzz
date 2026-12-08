//! Pi 1.4.0's `<agent-dir>/mcp-auth.json`: the OAuth state of remote MCP
//! servers.
//!
//! Pi keeps one file per agent directory, keyed by server and URL, with the
//! server's client registration and its tokens in it
//! (`extensions/mcp/oauth.js`, `McpOAuthCredentialStore`):
//!
//! ```json
//! {
//!   "mcp__sentry|https://mcp.sentry.dev/mcp": {
//!     "clientInformation": {"client_id": "..."},
//!     "tokens": {"access_token": "...", "token_type": "Bearer",
//!                "expires_in": 3600, "refresh_token": "...",
//!                "scope": "mcp:tools"},
//!     "tokensExpireAt": 1793000000000
//!   }
//! }
//! ```
//!
//! ## The key
//!
//! `mcpNamespace(name)` is `mcp__` followed by the server name with every
//! `-` replaced by `_` (`core/mcp-servers.js:50`), and the key is that
//! namespace, a `|`, and the server URL. Servers sharing a URL therefore keep
//! separate accounts. Pi also reads a legacy key, the URL alone, which older
//! versions wrote; `stateOf` falls back to it and `remove` deletes it.
//!
//! ## The file
//!
//! * `<agent-dir>/mcp-auth.json`. In pz that directory is the one
//!   `--pi-profile <dir>` names; the real `~/.pi` is never resolved.
//! * Owner-only: the file is written through `fs_secure.atomicWriteAt`, which
//!   creates a 0600 temp file and renames it into place, so every write leaves
//!   a 0600 file. Pi asks for `{ mode: 0o600 }` on creation
//!   (`core/auth-storage.js`); pz's mode is never weaker.
//! * The parent directory is created with mode 0700 only when it is missing,
//!   the way Pi's `ensureParentDir` does it.
//! * A read-modify-write holds `<mcp-auth.json>.lock`, the lock directory
//!   P-28's `pi_auth.Lock` already implements, so two processes never lose
//!   each other's servers.
//! * Everything the file holds is preserved on a write: the document is
//!   parsed as a JSON object, the one server's state is replaced, and the
//!   object is printed again with two-space indentation and a trailing
//!   newline, which is Pi's `JSON.stringify(states, null, 2)`.
//!
//! ## Secrets
//!
//! A token in this file is a credential. Nothing here logs, prints or copies
//! one anywhere else: the accessors hand out slices into the loaded document
//! and the writers write, and the failure text for a broken file names the
//! file, never its contents.

const std = @import("std");
const builtin = @import("builtin");
const iog = @import("iog");
const fs_secure = @import("../fs_secure.zig");
const pi_auth = @import("../providers/pi_auth.zig");

const Allocator = std.mem.Allocator;

/// The file's name in the agent directory.
pub const file_name = "mcp-auth.json";

/// The largest file pz reads. A server's state is a few kilobytes; the cap
/// keeps a runaway file from exhausting memory.
pub const max_bytes: usize = 1024 * 1024;

/// Access tokens within this many milliseconds of `tokensExpireAt` are
/// refreshed before they are used: Pi's `REFRESH_SKEW_MS`
/// (`extensions/mcp/oauth.js:41`).
pub const refresh_skew_ms: i64 = 30_000;

/// The failures of this module. `error.OutOfMemory` and the `iog` errors pass
/// through untouched.
pub const Error = error{
    /// The file is there but is not a JSON object of server states.
    InvalidAuthFile,
    /// The file is larger than `max_bytes`.
    AuthFileTooLarge,
    /// A stored value is not the shape Pi writes (a token without an access
    /// token, an `expires_in` that is not a number).
    InvalidAuthState,
    /// Another process held the file's lock for longer than the wait.
    AuthStoreBusy,
};

/// The tokens of one server, Pi's `tokens` object.
pub const Tokens = struct {
    access_token: []const u8,
    token_type: ?[]const u8 = null,
    expires_in: ?i64 = null,
    refresh_token: ?[]const u8 = null,
    scope: ?[]const u8 = null,
};

/// The client registration of one server, Pi's `clientInformation` object.
pub const ClientInformation = struct {
    client_id: []const u8,
    client_secret: ?[]const u8 = null,
    token_endpoint_auth_method: ?[]const u8 = null,
};

/// One server's OAuth state.
pub const State = struct {
    client_information: ?ClientInformation = null,
    tokens: ?Tokens = null,
    /// When the access token expires, in milliseconds since the epoch. Pi's
    /// `tokensExpireAt`.
    tokens_expire_at: ?i64 = null,
};

/// The path of the token file inside `agent_dir`. The bytes belong to the
/// caller.
pub fn pathAlloc(alloc: Allocator, agent_dir: []const u8) Allocator.Error![]u8 {
    return std.fs.path.join(alloc, &.{ agent_dir, file_name });
}

/// Pi's `mcpNamespace(server)`: `mcp__` and the server name with `-` as `_`.
pub fn namespaceAlloc(alloc: Allocator, server: []const u8) Allocator.Error![]u8 {
    const out = try alloc.alloc(u8, "mcp__".len + server.len);
    @memcpy(out[0.."mcp__".len], "mcp__");
    for (server, 0..) |c, i| out["mcp__".len + i] = if (c == '-') '_' else c;
    return out;
}

/// The key one server's state is stored under: `<namespace>|<url>`.
pub fn keyAlloc(alloc: Allocator, server: []const u8, url: []const u8) Allocator.Error![]u8 {
    const namespace = try namespaceAlloc(alloc, server);
    defer alloc.free(namespace);
    return std.fmt.allocPrint(alloc, "{s}|{s}", .{ namespace, url });
}

/// The legacy key older Pi versions wrote: the URL alone, as
/// `String(new URL(url))` prints it.
///
/// pz normalises the parts that need no resolver: the scheme and host are
/// lowercased, a default port (`:80` for http, `:443` for https) is dropped,
/// an empty path becomes `/`, and the fragment is dropped. User information is
/// kept, because Pi's URL keeps it.
pub fn legacyKeyAlloc(alloc: Allocator, url: []const u8) Allocator.Error![]u8 {
    const sep = std.mem.indexOf(u8, url, "://") orelse return alloc.dupe(u8, url);
    const scheme = url[0..sep];
    var rest = url[sep + "://".len ..];
    // The fragment never reaches the key.
    if (std.mem.indexOfScalar(u8, rest, '#')) |hash| rest = rest[0..hash];
    // The authority ends at the first `/` or `?`.
    const authority_end = std.mem.indexOfAny(u8, rest, "/?") orelse rest.len;
    const authority = rest[0..authority_end];
    const tail = rest[authority_end..];

    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(alloc);
    for (scheme) |c| try out.append(alloc, std.ascii.toLower(c));
    try out.appendSlice(alloc, "://");

    // Split the host from the port; the user information (if any) stays.
    const at = std.mem.lastIndexOfScalar(u8, authority, '@');
    const host_start = if (at) |index| index + 1 else 0;
    const host_port = authority[host_start..];
    var host = host_port;
    var port_text: []const u8 = "";
    if (std.mem.lastIndexOfScalar(u8, host_port, ':')) |colon| {
        // An IPv6 literal keeps its colons inside brackets.
        const inside_brackets = std.mem.lastIndexOfScalar(u8, host_port[0..colon], ']') != null;
        if (!inside_brackets) {
            host = host_port[0..colon];
            port_text = host_port[colon + 1 ..];
        }
    }
    try out.appendSlice(alloc, authority[0..host_start]);
    for (host) |c| try out.append(alloc, std.ascii.toLower(c));
    const is_http = std.ascii.eqlIgnoreCase(scheme, "http");
    const is_https = std.ascii.eqlIgnoreCase(scheme, "https");
    const port = std.fmt.parseInt(u16, port_text, 10) catch 0;
    const is_default = (is_http and port == 80) or (is_https and port == 443);
    if (port != 0 and !is_default) {
        const port_str = try std.fmt.allocPrint(alloc, ":{d}", .{port});
        defer alloc.free(port_str);
        try out.appendSlice(alloc, port_str);
    }

    const path_len = std.mem.indexOfAny(u8, tail, "?") orelse tail.len;
    const path = tail[0..path_len];
    if (path.len == 0 or path[0] != '/') try out.append(alloc, '/');
    try out.appendSlice(alloc, path);
    try out.appendSlice(alloc, tail[path_len..]);
    return out.toOwnedSlice(alloc);
}

/// Whether the tokens are close enough to expiry that Pi refreshes them
/// before use (`expired` in `createMcpAuthProvider`).
pub fn expired(tokens_expire_at: ?i64, now_ms: i64) bool {
    const at = tokens_expire_at orelse return false;
    return at - refresh_skew_ms <= now_ms;
}

/// A loaded token file. An empty or missing file is an empty store.
pub const Store = struct {
    arena: std.heap.ArenaAllocator,
    /// The allocator the store was loaded with, used for the keys a lookup
    /// builds.
    parent: Allocator = std.heap.page_allocator,
    /// The path the store was loaded from, owned by `arena`.
    path: []const u8,
    /// The server states, owned by `arena`.
    states: std.json.ObjectMap = .empty,
    /// Set when the file is there but could not be read or parsed. The store
    /// is then empty, and a write refuses rather than overwrite what it could
    /// not read.
    load_error: ?anyerror = null,

    pub fn deinit(self: *Store) void {
        self.arena.deinit();
        self.* = undefined;
    }

    /// One server's state, or null when the file holds none. The returned
    /// slices belong to the store.
    pub fn stateOf(self: *const Store, server: []const u8, url: []const u8) (Error || Allocator.Error)!?State {
        const key = try keyAlloc(self.parent, server, url);
        defer self.parent.free(key);
        const legacy = try legacyKeyAlloc(self.parent, url);
        defer self.parent.free(legacy);
        const value = self.states.get(key) orelse self.states.get(legacy) orelse return null;
        if (!ownerMatches(value, server, false)) return null;
        return try parseState(value);
    }

    /// Transport credentials require a literal server name and exact URL.
    /// Only explicit sign-in can claim an older URL-only or ambiguous Pi key.
    pub fn scopedStateOf(self: *const Store, server: []const u8, url: []const u8) (Error || Allocator.Error)!?State {
        const key = try keyAlloc(self.parent, server, url);
        defer self.parent.free(key);
        const value = self.states.get(key) orelse return null;
        if (!ownerMatches(value, server, true)) return null;
        return parseState(value);
    }

    /// One server's tokens, or null when the file holds none.
    pub fn tokensOf(self: *const Store, server: []const u8, url: []const u8) (Error || Allocator.Error)!?Tokens {
        const state = (try self.stateOf(server, url)) orelse return null;
        return state.tokens;
    }
};

/// Load the token file at `path`. A file that is not there is an empty store;
/// a file that is there but broken sets `load_error` and is empty.
pub fn load(alloc: Allocator, path: []const u8) !Store {
    var arena = std.heap.ArenaAllocator.init(alloc);
    errdefer arena.deinit();
    const ar = arena.allocator();
    const path_copy = try ar.dupe(u8, path);

    var states: std.json.ObjectMap = .empty;
    var load_error: ?anyerror = null;
    const raw = readRaw(ar, path_copy) catch |err| switch (err) {
        error.AuthFileTooLarge => blk: {
            load_error = err;
            break :blk null;
        },
        else => return err,
    };
    if (raw) |body_raw| {
        const body = if (std.mem.startsWith(u8, body_raw, "\xef\xbb\xbf")) body_raw[3..] else body_raw;
        if (std.json.parseFromSliceLeaky(std.json.Value, ar, body, .{})) |parsed| {
            if (parsed == .object) states = parsed.object else load_error = error.InvalidAuthFile;
        } else |_| {
            load_error = error.InvalidAuthFile;
        }
    }

    // The arena moves into the store: nothing below may fail.
    return .{ .arena = arena, .parent = alloc, .path = path_copy, .states = states, .load_error = load_error };
}

/// Read the file's bytes, or null when it is not there.
fn readRaw(ar: Allocator, path: []const u8) !?[]u8 {
    const file = iog.openFileAbsolute(path, .{}) catch |err| switch (err) {
        error.FileNotFound, error.NotDir => return null,
        else => return err,
    };
    defer iog.close(file);
    return iog.readFileAllocHandle(ar, file, max_bytes) catch |err| switch (err) {
        error.StreamTooLong => return error.AuthFileTooLarge,
        else => return err,
    };
}

/// One server's state as the file holds it.
fn parseState(value: std.json.Value) Error!?State {
    if (value != .object) return null;
    var state: State = .{};
    if (value.object.get("clientInformation")) |client| {
        if (client == .object) {
            if (client.object.get("client_id")) |id| {
                if (id != .string) return error.InvalidAuthState;
                state.client_information = .{
                    .client_id = id.string,
                    .client_secret = stringField(client, "client_secret"),
                    .token_endpoint_auth_method = stringField(client, "token_endpoint_auth_method"),
                };
            }
        }
    }
    if (value.object.get("tokens")) |tokens| {
        if (tokens == .object) {
            const access = tokens.object.get("access_token") orelse return error.InvalidAuthState;
            if (access != .string) return error.InvalidAuthState;
            state.tokens = .{
                .access_token = access.string,
                .token_type = stringField(tokens, "token_type"),
                .expires_in = intField(tokens, "expires_in"),
                .refresh_token = stringField(tokens, "refresh_token"),
                .scope = stringField(tokens, "scope"),
            };
        }
    }
    state.tokens_expire_at = intField(value, "tokensExpireAt");
    return state;
}

fn stringField(value: std.json.Value, name: []const u8) ?[]const u8 {
    const field = value.object.get(name) orelse return null;
    if (field != .string) return null;
    return field.string;
}

fn intField(value: std.json.Value, name: []const u8) ?i64 {
    const field = value.object.get(name) orelse return null;
    if (field != .integer) return null;
    return field.integer;
}

/// Write one server's state, keeping every other server's state in the file.
///
/// A file that could not be parsed is refused: pz does not overwrite state it
/// cannot read. The write holds `<path>.lock` (P-28's lock, the directory Pi's
/// `proper-lockfile` also creates) so a concurrent writer cannot drop the
/// entry written here.
pub fn put(alloc: Allocator, path: []const u8, server: []const u8, url: []const u8, state: State) !void {
    _ = try update(alloc, path, server, url, .{ .put = state });
}

/// Delete one server's state. Returns whether the file held any, and writes
/// the file only when it did.
pub fn remove(alloc: Allocator, path: []const u8, server: []const u8, url: []const u8) !bool {
    return update(alloc, path, server, url, .remove);
}

pub fn removeScoped(alloc: Allocator, path: []const u8, server: []const u8, url: []const u8) !bool {
    return update(alloc, path, server, url, .remove_scoped);
}

const Change = union(enum) {
    put: State,
    remove,
    remove_scoped,
    claim,
};

fn ambiguousName(server: []const u8) bool {
    return std.mem.indexOfAny(u8, server, "-_") != null;
}

fn ownerMatches(value: std.json.Value, name: []const u8, strict: bool) bool {
    if (value != .object) return false;
    const owner = value.object.get("pzServerName") orelse return !strict or !ambiguousName(name);
    return owner == .string and std.mem.eql(u8, owner.string, name);
}

/// Re-read and bind an existing credential under the same lock as logout and
/// refresh. Never restore a stale snapshot after another writer removed it.
pub fn claim(alloc: Allocator, path: []const u8, server: []const u8, url: []const u8) !void {
    if (!try update(alloc, path, server, url, .claim)) return error.CredentialsChanged;
}

fn update(alloc: Allocator, path: []const u8, server: []const u8, url: []const u8, change: Change) !bool {
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    const ar = arena.allocator();

    try ensureParentDir(ar, path);
    const lock_path = try pi_auth.lockPath(ar, path);
    var held = try pi_auth.Lock.acquire(alloc, lock_path, .{});
    defer held.release();

    // The document is read under the lock, so two writers never lose each
    // other's entries.
    var value: std.json.Value = blk: {
        const raw = (try readRaw(ar, path)) orelse break :blk .{ .object = .empty };
        const body = if (std.mem.startsWith(u8, raw, "\xef\xbb\xbf")) raw[3..] else raw;
        break :blk std.json.parseFromSliceLeaky(std.json.Value, ar, body, .{}) catch
            return error.InvalidAuthFile;
    };
    if (value != .object) return error.InvalidAuthFile;

    const key = try keyAlloc(ar, server, url);
    const legacy = try legacyKeyAlloc(ar, url);
    switch (change) {
        .put => |state| {
            if (value.object.get(key)) |existing| if (!ownerMatches(existing, server, false)) return error.CredentialNameCollision;
            var entry = try stateValue(ar, state);
            if (ambiguousName(server)) try entry.object.put(ar, "pzServerName", .{ .string = server });
            try value.object.put(ar, key, entry);
        },
        .claim => {
            const scoped = value.object.get(key);
            var entry = scoped orelse value.object.get(legacy) orelse return false;
            if (!ownerMatches(entry, server, false)) return false;
            if (scoped != null and ownerMatches(entry, server, true)) return true;
            if (ambiguousName(server)) try entry.object.put(ar, "pzServerName", .{ .string = server });
            if (scoped == null) _ = value.object.orderedRemove(legacy);
            try value.object.put(ar, key, entry);
        },
        .remove, .remove_scoped => {
            const stored: ?[]const u8 = if (value.object.contains(key))
                key
            else if (change == .remove and value.object.contains(legacy))
                legacy
            else
                null;
            const found = stored orelse return false;
            if (!ownerMatches(value.object.get(found).?, server, change == .remove_scoped)) return false;
            _ = value.object.orderedRemove(found);
        },
    }

    const text = try std.json.Stringify.valueAlloc(ar, value, .{ .whitespace = .indent_2 });
    // Pi writes `${JSON.stringify(states, null, 2)}\n` (`extensions/mcp/
    // oauth.js`), so the file ends with a newline.
    const body = try std.fmt.allocPrint(ar, "{s}\n", .{text});
    try writePath(ar, path, body);
    return true;
}

/// The parent directory of `path`, created with mode 0700 only when it is
/// missing, the way Pi's `ensureParentDir` creates the agent directory.
fn ensureParentDir(ar: Allocator, path: []const u8) !void {
    const dir_path = std.fs.path.dirname(path) orelse return;
    const exists = if (std.fs.path.isAbsolute(dir_path))
        iog.pathExistsAbsolute(dir_path)
    else blk: {
        iog.cwd().access(iog.get(), dir_path, .{}) catch break :blk false;
        break :blk true;
    };
    if (exists) return;
    try fs_secure.ensureDirPath(try ar.dupe(u8, dir_path));
}

/// Write `text` into `path` atomically, with owner-only permissions.
fn writePath(ar: Allocator, path: []const u8, text: []const u8) !void {
    const dir_path = std.fs.path.dirname(path) orelse return error.InvalidAuthFile;
    const owned = try ar.dupe(u8, dir_path);
    var dir = if (std.fs.path.isAbsolute(owned))
        try std.Io.Dir.openDirAbsolute(iog.get(), owned, .{})
    else
        try iog.cwd().openDir(iog.get(), owned, .{});
    defer dir.close(iog.get());
    try fs_secure.atomicWriteAt(dir, std.fs.path.basename(path), text);
}

/// One server's state as the JSON object Pi writes: `clientInformation`,
/// `tokens` and `tokensExpireAt`, in that order, with an absent field left
/// out.
fn stateValue(ar: Allocator, state: State) Allocator.Error!std.json.Value {
    var obj: std.json.ObjectMap = .empty;
    if (state.client_information) |client| {
        var info: std.json.ObjectMap = .empty;
        try info.put(ar, "client_id", .{ .string = client.client_id });
        if (client.client_secret) |secret| try info.put(ar, "client_secret", .{ .string = secret });
        if (client.token_endpoint_auth_method) |method|
            try info.put(ar, "token_endpoint_auth_method", .{ .string = method });
        try obj.put(ar, "clientInformation", .{ .object = info });
    }
    if (state.tokens) |tokens| {
        var map: std.json.ObjectMap = .empty;
        try map.put(ar, "access_token", .{ .string = tokens.access_token });
        if (tokens.token_type) |kind| try map.put(ar, "token_type", .{ .string = kind });
        if (tokens.expires_in) |seconds| try map.put(ar, "expires_in", .{ .integer = seconds });
        if (tokens.refresh_token) |refresh| try map.put(ar, "refresh_token", .{ .string = refresh });
        if (tokens.scope) |scope| try map.put(ar, "scope", .{ .string = scope });
        try obj.put(ar, "tokens", .{ .object = map });
    }
    if (state.tokens_expire_at) |at| try obj.put(ar, "tokensExpireAt", .{ .integer = at });
    return .{ .object = obj };
}

// ── Tests ────────────────────────────────────────────────────────────────

const testing = std.testing;

/// The path of the token file of a fresh `agent` directory under the temp
/// dir, created.
fn testPath(alloc: Allocator, tmp: *testing.TmpDir) ![]u8 {
    const root = try iog.realpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(root);
    const dir = try std.fs.path.join(alloc, &.{ root, "agent" });
    defer alloc.free(dir);
    return pathAlloc(alloc, dir);
}

/// Write `data` into the absolute `path`, creating its directory.
fn writeAbsolute(alloc: Allocator, path: []const u8, data: []const u8) !void {
    _ = alloc;
    if (std.fs.path.dirname(path)) |dir_path| {
        try std.Io.Dir.cwd().createDirPath(iog.get(), dir_path);
    }
    const file = try iog.createFileAbsolute(path, .{ .truncate = true });
    defer iog.close(file);
    try iog.fileWriteAll(file, data);
}

/// The bytes of the absolute file at `path`.
fn readAbsolute(alloc: Allocator, path: []const u8) ![]u8 {
    const file = try iog.openFileAbsolute(path, .{});
    defer iog.close(file);
    return iog.readFileAllocHandle(alloc, file, max_bytes);
}

test "PI140-P47-mcp-auth-store key is pi's namespace and url" {
    const a = testing.allocator;
    const key = try keyAlloc(a, "my-server", "https://example.test/mcp");
    defer a.free(key);
    try testing.expectEqualStrings("mcp__my_server|https://example.test/mcp", key);

    const legacy = try legacyKeyAlloc(a, "HTTP://Example.TEST:80/mcp#frag");
    defer a.free(legacy);
    try testing.expectEqualStrings("http://example.test/mcp", legacy);

    // A port that is not the default is kept; an empty path becomes `/`.
    const ported = try legacyKeyAlloc(a, "HTTPS://Example.test:8443?x=1");
    defer a.free(ported);
    try testing.expectEqualStrings("https://example.test:8443/?x=1", ported);
}

test "PI140-P47-mcp-auth-store writes the file owner-only and reads it back" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const a = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try testPath(a, &tmp);
    defer a.free(path);

    try put(a, path, "sentry", "https://mcp.example.test/mcp", .{
        .client_information = .{ .client_id = "client-1" },
        .tokens = .{
            .access_token = "token-abc",
            .token_type = "Bearer",
            .expires_in = 3600,
            .refresh_token = "refresh-abc",
            .scope = "mcp:tools",
        },
        .tokens_expire_at = 1_700_000_000_000,
    });

    // Owner-only: a credential file another account could read is a leak.
    var dir = try std.Io.Dir.openDirAbsolute(iog.get(), std.fs.path.dirname(path).?, .{});
    defer dir.close(iog.get());
    const st = try dir.statFile(iog.get(), std.fs.path.basename(path), .{});
    try testing.expectEqual(@as(u32, 0o600), @as(u32, @intCast(@backingInt(st.permissions))) & 0o777);
    // The directory the file was created in is 0700 as well.
    var parent = try std.Io.Dir.openDirAbsolute(iog.get(), std.fs.path.dirname(path).?, .{});
    defer parent.close(iog.get());
    const dst = try parent.stat(iog.get());
    if (builtin.os.tag != .windows) {
        try testing.expectEqual(@as(u32, 0o700), @as(u32, @intCast(@backingInt(dst.permissions))) & 0o777);
    }

    var store = try load(a, path);
    defer store.deinit();
    try testing.expect(store.load_error == null);
    const state = (try store.stateOf("sentry", "https://mcp.example.test/mcp")).?;
    try testing.expectEqualStrings("token-abc", state.tokens.?.access_token);
    try testing.expectEqualStrings("refresh-abc", state.tokens.?.refresh_token.?);
    try testing.expectEqualStrings("client-1", state.client_information.?.client_id);
    try testing.expectEqual(@as(i64, 1_700_000_000_000), state.tokens_expire_at.?);

    // Pi's shape: two-space indentation and a trailing newline.
    const raw = try readAbsolute(a, path);
    defer a.free(raw);
    try testing.expect(std.mem.indexOf(u8, raw, "\n  \"mcp__sentry|https://mcp.example.test/mcp\": {") != null);
    try testing.expect(std.mem.endsWith(u8, raw, "}\n"));
}

test "PI140-P47-mcp-auth-store keeps the state of other servers" {
    const a = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try testPath(a, &tmp);
    defer a.free(path);

    try put(a, path, "one", "https://one.test/mcp", .{ .tokens = .{ .access_token = "tok-one" } });
    try put(a, path, "two", "https://two.test/mcp", .{ .tokens = .{ .access_token = "tok-two" } });

    var store = try load(a, path);
    defer store.deinit();
    try testing.expectEqualStrings("tok-one", (try store.tokensOf("one", "https://one.test/mcp")).?.access_token);
    try testing.expectEqualStrings("tok-two", (try store.tokensOf("two", "https://two.test/mcp")).?.access_token);

    // A field pz does not model survives a write of another server.
    try writeAbsolute(a, path, "{\"other\":{\"tokens\":{\"access_token\":\"x\"},\"customField\":42}}\n");
    try put(a, path, "three", "https://three.test/mcp", .{ .tokens = .{ .access_token = "tok-three" } });
    const raw = try readAbsolute(a, path);
    defer a.free(raw);
    try testing.expect(std.mem.indexOf(u8, raw, "\"customField\": 42") != null);
}

test "PI140-P47-mcp-auth-store remove deletes only that server" {
    const a = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try testPath(a, &tmp);
    defer a.free(path);

    try put(a, path, "one", "https://one.test/mcp", .{ .tokens = .{ .access_token = "tok-one" } });
    try put(a, path, "two", "https://two.test/mcp", .{ .tokens = .{ .access_token = "tok-two" } });

    try testing.expect(try remove(a, path, "one", "https://one.test/mcp"));
    // A second remove has nothing to do and says so.
    try testing.expect(!try remove(a, path, "one", "https://one.test/mcp"));
    try testing.expect(!try remove(a, path, "absent", "https://absent.test/mcp"));

    var store = try load(a, path);
    defer store.deinit();
    try testing.expect((try store.tokensOf("one", "https://one.test/mcp")) == null);
    try testing.expectEqualStrings("tok-two", (try store.tokensOf("two", "https://two.test/mcp")).?.access_token);
}

test "PI140-P47-mcp-auth-store takes over a legacy url key" {
    const a = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try testPath(a, &tmp);
    defer a.free(path);

    try writeAbsolute(a, path, "{\"https://legacy.test/mcp\":{\"tokens\":{\"access_token\":\"legacy-token\"}}}\n");

    var store = try load(a, path);
    defer store.deinit();
    try testing.expectEqualStrings("legacy-token", (try store.tokensOf("legacy", "https://legacy.test/mcp")).?.access_token);

    // Removing finds and deletes the legacy entry.
    try testing.expect(try remove(a, path, "legacy", "https://legacy.test/mcp"));
    var after = try load(a, path);
    defer after.deinit();
    try testing.expect((try after.tokensOf("legacy", "https://legacy.test/mcp")) == null);
}

test "MCP management runtime credentials require literal server name and URL" {
    const a = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try testPath(a, &tmp);
    defer a.free(path);
    const url = "https://legacy.test/mcp";
    try writeAbsolute(a, path, "{\"https://legacy.test/mcp\":{\"tokens\":{\"access_token\":\"fixture\"}}}\n");
    {
        var store = try load(a, path);
        defer store.deinit();
        try testing.expect((try store.scopedStateOf("demo", url)) == null);
        try testing.expect((try store.scopedStateOf("other", url)) == null);
        try testing.expect((try store.stateOf("demo", url)) != null);
    }
    try claim(a, path, "foo-bar", url);
    try testing.expectError(error.CredentialNameCollision, put(a, path, "foo_bar", url, .{ .tokens = .{ .access_token = "different" } }));
    try testing.expect(!try remove(a, path, "foo_bar", url));
    var after = try load(a, path);
    defer after.deinit();
    try testing.expect((try after.scopedStateOf("foo_bar", url)) == null);
    try testing.expect((try after.scopedStateOf("foo-bar", "https://other.test/mcp")) == null);
    try testing.expect((try after.stateOf("other", url)) == null);
    try testing.expectEqualStrings("fixture", (try after.scopedStateOf("foo-bar", url)).?.tokens.?.access_token);
}

test "PI140-P47-mcp-auth-store a missing file is an empty store" {
    const a = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try testPath(a, &tmp);
    defer a.free(path);

    var store = try load(a, path);
    defer store.deinit();
    try testing.expect(store.load_error == null);
    try testing.expect((try store.tokensOf("one", "https://one.test/mcp")) == null);
    try testing.expect(!try remove(a, path, "one", "https://one.test/mcp"));
}

test "PI140-P47-mcp-auth-store refuses to overwrite a file it cannot read" {
    const a = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try testPath(a, &tmp);
    defer a.free(path);

    try writeAbsolute(a, path, "{not json");
    var store = try load(a, path);
    defer store.deinit();
    try testing.expectEqual(error.InvalidAuthFile, store.load_error.?);
    try testing.expectError(error.InvalidAuthFile, put(a, path, "one", "https://one.test/mcp", .{ .tokens = .{ .access_token = "t" } }));

    // The broken file is still there, byte for byte.
    const raw = try readAbsolute(a, path);
    defer a.free(raw);
    try testing.expectEqualStrings("{not json", raw);
}

test "PI140-P47-mcp-auth-store expiry uses pi's skew" {
    try testing.expect(expired(1_000_000, 1_000_000 - refresh_skew_ms));
    try testing.expect(!expired(1_000_000, 1_000_000 - refresh_skew_ms - 1));
    try testing.expect(!expired(null, 9_999_999_999));
}
