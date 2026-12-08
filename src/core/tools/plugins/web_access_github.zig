//! Native github-extract.ts / github-api.ts, pi-web-access@0.33.0.
//! Session state owns config and checkout paths; requests never retain a Ctx.
const std = @import("std");
const iog = @import("iog");
const plugin = @import("../plugin.zig");
const whatwg = @import("../../whatwg_url.zig");
const jstext = @import("../../jstext.zig");
const providers = @import("web_access_search.zig");
const uni = @import("web_access_unicode.zig");
const api = @import("web_access_github_api.zig");
const clone = @import("web_access_github_clone.zig");
const content = @import("web_access_github_content.zig");
const Allocator = std.mem.Allocator;

pub const Info = struct {
    owner: []const u8,
    repo: []const u8,
    ref: ?[]const u8 = null,
    ref_is_full_sha: bool = false,
    path: []const u8 = "",
    kind: enum { root, blob, tree } = .root,
};
pub const Config = struct {
    enabled: bool = true,
    max_repo_size_mb: f64 = 350,
    clone_timeout_seconds: f64 = 30,
    clone_path: []const u8 = "/tmp/pi-github-repos",
};
pub const Extracted = struct { title: []const u8, content: []const u8 };
pub const Outcome = union(enum) { skipped, failed: []const u8, ok: Extracted };

pub const Cache = struct {
    gh_available: ?bool = null,
    gh_hint_shown: bool = false,
    issue_enabled: ?bool = null,
    config: ?Config = null,
    runtime: ?clone.Runtime = null,
    clones: std.StringHashMapUnmanaged([]u8) = .empty,
    mutex: std.Io.Mutex = .init,

    /// The session tears down after its tool calls have joined. Filesystem
    /// cleanup is explicit and reported; owned memory is freed on every path.
    pub fn clear(self: *Cache, alloc: Allocator) !void {
        var first_error: ?anyerror = null;
        var it = self.clones.iterator();
        while (it.next()) |entry| {
            if (self.runtime) |runtime| clone.removeDestination(runtime.root, entry.value_ptr.*) catch |err| {
                if (first_error == null) first_error = err;
            };
            alloc.free(entry.key_ptr.*);
            alloc.free(entry.value_ptr.*);
        }
        self.clones.deinit(alloc);
        self.clones = .empty;
        if (self.runtime) |runtime| {
            clone.removeRuntime(runtime.parent, runtime.root) catch |err| {
                if (first_error == null) first_error = err;
            };
            alloc.free(runtime.parent);
            alloc.free(runtime.root);
            self.runtime = null;
        }
        if (self.config) |config| alloc.free(config.clone_path);
        self.config = null;
        if (first_error) |err| return err;
    }

    pub fn deinit(self: *Cache, alloc: Allocator) void {
        self.clear(alloc) catch |err| std.log.err("GitHub checkout cleanup failed: {s}", .{@errorName(err)});
        self.* = .{};
    }
};

const reserved = std.StaticStringMap(void).initComptime(.{
    .{ "issues", {} },    .{ "pull", {} },      .{ "pulls", {} },       .{ "discussions", {} },   .{ "releases", {} },   .{ "wiki", {} },
    .{ "actions", {} },   .{ "settings", {} },  .{ "security", {} },    .{ "projects", {} },      .{ "graphs", {} },     .{ "compare", {} },
    .{ "commits", {} },   .{ "tags", {} },      .{ "branches", {} },    .{ "stargazers", {} },    .{ "watchers", {} },   .{ "network", {} },
    .{ "forks", {} },     .{ "milestone", {} }, .{ "labels", {} },      .{ "packages", {} },      .{ "codespaces", {} }, .{ "contribute", {} },
    .{ "community", {} }, .{ "sponsors", {} },  .{ "invitations", {} }, .{ "notifications", {} }, .{ "insights", {} },
});

/// new URL + decodeURIComponent per segment. The caller supplies an arena.
pub fn parse(a: Allocator, raw: []const u8) Allocator.Error!?Info {
    const url = whatwg.parse(a, raw) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.InvalidUrl => return null,
    };
    const host = url.hostname();
    if (!std.mem.eql(u8, host, "github.com") and !std.mem.eql(u8, host, "www.github.com")) return null;
    const parts = switch (url.path) {
        .list => |p| p,
        .opaque_path => return null,
    };
    var segments: std.ArrayList([]const u8) = .empty;
    for (parts) |part| if (part.len != 0) {
        const decoded = try decodeSegment(a, part) orelse return null;
        try segments.append(a, decoded);
    };
    if (segments.items.len < 2) return null;
    const s = segments.items;
    const owner = s[0];
    const repo = if (std.mem.endsWith(u8, s[1], ".git")) s[1][0 .. s[1].len - 4] else s[1];
    if (!validOwner(owner) or !validRepo(repo)) return null;
    if (s.len == 2) return .{ .owner = owner, .repo = repo };
    const lower_action = try std.ascii.allocLowerString(a, s[2]);
    if (reserved.has(lower_action)) return null;
    const kind: @FieldType(Info, "kind") = if (std.mem.eql(u8, s[2], "blob")) .blob else if (std.mem.eql(u8, s[2], "tree")) .tree else return null;
    if (s.len < 4) return null;
    const ref = s[3];
    var units: usize = 0;
    var view = std.unicode.Utf8View.initUnchecked(ref).iterator();
    while (view.nextCodepoint()) |cp| {
        if (cp < 32 or cp == 127) return null;
        units += if (cp > 0xffff) @as(usize, 2) else 1;
    }
    if (units == 0 or units > 1024) return null;
    var sha = ref.len == 40;
    for (ref) |c| if (!std.ascii.isDigit(c) and !(c >= 'a' and c <= 'f')) {
        sha = false;
    };
    return .{ .owner = owner, .repo = repo, .ref = ref, .ref_is_full_sha = sha, .path = try std.mem.join(a, "/", s[4..]), .kind = kind };
}

pub fn validOwner(owner: []const u8) bool {
    if (owner.len == 0 or owner.len > 39 or !std.ascii.isAlphanumeric(owner[0]) or !std.ascii.isAlphanumeric(owner[owner.len - 1]) or std.mem.indexOf(u8, owner, "--") != null) return false;
    for (owner) |c| if (!std.ascii.isAlphanumeric(c) and c != '-') return false;
    return true;
}
pub fn validRepo(repo: []const u8) bool {
    if (repo.len == 0 or repo.len > 100 or std.mem.eql(u8, repo, ".") or std.mem.eql(u8, repo, "..")) return false;
    for (repo) |c| if (!std.ascii.isAlphanumeric(c) and c != '.' and c != '_' and c != '-') return false;
    return true;
}
pub fn decodeSegment(a: Allocator, s: []const u8) Allocator.Error!?[]const u8 {
    const out = try a.alloc(u8, s.len);
    var n: usize = 0;
    var i: usize = 0;
    while (i < s.len) {
        if (s[i] == '%') {
            if (i + 2 >= s.len) return null;
            const hi = std.fmt.charToDigit(s[i + 1], 16) catch return null;
            const lo = std.fmt.charToDigit(s[i + 2], 16) catch return null;
            out[n] = hi * 16 + lo;
            i += 3;
        } else {
            out[n] = s[i];
            i += 1;
        }
        n += 1;
    }
    if (!std.unicode.utf8ValidateSlice(out[0..n])) return null;
    return out[0..n];
}

fn positive(v: ?std.json.Value, fallback: f64) f64 {
    const value: f64 = switch (v orelse return fallback) {
        .integer => |i| @floatFromInt(i),
        .float => |f| f,
        else => return fallback,
    };
    return if (std.math.isFinite(value) and value > 0) value else fallback;
}
fn expand(a: Allocator, env: plugin.Env, raw: []const u8) Allocator.Error![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(a);
    const tilde = raw.len != 0 and raw[0] == '~' and (raw.len == 1 or raw[1] == '/');
    const home = if (tilde) try a.dupe(u8, env.get("HOME") orelse env.get("USERPROFILE") orelse "") else "";
    defer if (tilde) a.free(home);
    const text = if (tilde) try std.mem.concat(a, u8, &.{ home, raw[1..] }) else raw;
    defer if (tilde) a.free(text);
    var i: usize = 0;
    while (i < text.len) {
        if (text[i] == '$' and i + 1 < text.len and (std.ascii.isAlphabetic(text[i + 1]) or text[i + 1] == '_')) {
            var end = i + 2;
            while (end < text.len and (std.ascii.isAlphanumeric(text[end]) or text[end] == '_')) end += 1;
            try out.appendSlice(a, env.get(text[i + 1 .. end]) orelse text[i..end]);
            i = end;
        } else {
            try out.append(a, text[i]);
            i += 1;
        }
    }
    return out.toOwnedSlice(a);
}
const Loaded = union(enum) { ok, skipped, failed: []const u8 };
fn loadConfig(ctx: *const plugin.Ctx, a: Allocator, cache: *Cache, ca: Allocator) Allocator.Error!Loaded {
    if (cache.config != null) return .ok;
    var config: Config = .{};
    const path = try providers.configPath(a, ctx.env);
    const file = iog.openFile(iog.cwd(), path, .{}) catch |err| switch (err) {
        error.FileNotFound => {
            config.clone_path = try ca.dupe(u8, config.clone_path);
            cache.config = config;
            return .ok;
        },
        else => return .skipped,
    };
    defer iog.close(file);
    const text = iog.readFileAllocHandle(a, file, std.math.maxInt(usize)) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return .skipped,
    };
    const parsed = std.json.parseFromSliceLeaky(std.json.Value, a, text, .{}) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return .{ .failed = try std.fmt.allocPrint(a, "Failed to parse {s}: {s}", .{ path, @errorName(err) }) },
    };
    if (parsed == .null) return .skipped;
    var clone_path = config.clone_path;
    if (parsed == .object) if (parsed.object.get("githubClone")) |gc| if (gc == .object) {
        if (gc.object.get("enabled")) |v| if (v == .bool) {
            config.enabled = v.bool;
        };
        config.max_repo_size_mb = positive(gc.object.get("maxRepoSizeMB"), config.max_repo_size_mb);
        config.clone_timeout_seconds = positive(gc.object.get("cloneTimeoutSeconds"), config.clone_timeout_seconds);
        if (gc.object.get("clonePath")) |v| if (v == .string) {
            const units = try uni.utf16FromUtf8(a, v.string);
            var lo: usize = 0;
            var hi = units.len;
            while (lo < hi and uni.isJsSpace(units[lo])) lo += 1;
            while (hi > lo and uni.isJsSpace(units[hi - 1])) hi -= 1;
            if (hi > lo) clone_path = uni.utf8FromUtf16(a, units[lo..hi]) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                else => unreachable,
            };
        };
    };
    const expanded = try expand(a, ctx.env, clone_path);
    config.clone_path = try ca.dupe(u8, expanded);
    cache.config = config;
    return .ok;
}

pub fn title(a: Allocator, info: Info) Allocator.Error![]u8 {
    return if (info.path.len != 0) std.fmt.allocPrint(a, "{s}/{s} - {s}", .{ info.owner, info.repo, info.path }) else std.fmt.allocPrint(a, "{s}/{s}", .{ info.owner, info.repo });
}

pub fn extract(ctx: *const plugin.Ctx, a: Allocator, url: []const u8, force_clone: bool, cache: *Cache, ca: Allocator) Allocator.Error!Outcome {
    return extractImpl(ctx, a, url, force_clone, cache, ca) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.RequestUnsupported => return .{ .failed = "GitHub extraction requires the native process request capability" },
    };
}
fn extractImpl(ctx: *const plugin.Ctx, a: Allocator, url: []const u8, force_clone: bool, cache: *Cache, ca: Allocator) api.Error!Outcome {
    const info = try parse(a, url) orelse return .skipped;
    if (ctx.canceled()) return .skipped;
    // Synchronous native transport and child ownership stay within this call.
    cache.mutex.lockUncancelable(iog.get());
    defer cache.mutex.unlock(iog.get());
    switch (try loadConfig(ctx, a, cache, ca)) {
        .ok => {},
        .skipped => return .skipped,
        .failed => |message| return .{ .failed = message },
    }
    const config = cache.config.?;
    if (!config.enabled) return .skipped;
    const key = if (info.ref) |ref| try std.fmt.allocPrint(a, "{s}/{s}@{s}", .{ info.owner, info.repo, ref }) else try std.fmt.allocPrint(a, "{s}/{s}", .{ info.owner, info.repo });
    if (cache.clones.get(key)) |path| return .{ .ok = .{ .title = try title(a, info), .content = try content.generate(a, path, info) } };
    if (info.ref_is_full_sha) return if (try api.fetch(ctx, a, info, cache, "Note: Commit SHA URLs use the GitHub API instead of cloning.")) |value| .{ .ok = value } else .skipped;
    if (!force_clone) if (try api.repoSize(ctx, a, info, cache)) |kb| {
        if (ctx.canceled()) return .skipped;
        const mb = kb / 1024;
        if (mb > config.max_repo_size_mb) {
            const rounded = @floor(mb + 0.5);
            var size_buffer: [64]u8 = undefined;
            var threshold_buffer: [64]u8 = undefined;
            const size_text = jstext.numberText(&size_buffer, rounded) catch unreachable;
            const threshold_text = jstext.numberText(&threshold_buffer, config.max_repo_size_mb) catch unreachable;
            const note = try std.fmt.allocPrint(a, "Note: Repository is {s}MB (threshold: {s}MB). Showing API-fetched content instead of full clone. Ask the user if they'd like to clone the full repo -- if yes, call fetch_content again with the same URL and add forceClone: true to the params.", .{ size_text, threshold_text });
            return if (try api.fetch(ctx, a, info, cache, note)) |value| .{ .ok = value } else .skipped;
        }
    };
    if (ctx.canceled()) return .skipped;
    if (cache.runtime == null) {
        cache.runtime = clone.createRuntime(ca, config.clone_path) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return if (try api.fetch(ctx, a, info, cache, null)) |value| .{ .ok = value } else .skipped,
        };
    }
    const path = try clone.destination(a, cache.runtime.?.root, info);
    const cloned = clone.run(ctx, a, cache, info, config, path) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return .{ .failed = try std.fmt.allocPrint(a, "GitHub clone failed: {s}", .{@errorName(err)}) },
    };
    if (!cloned) return if (try api.fetch(ctx, a, info, cache, null)) |value| .{ .ok = value } else .skipped;
    var retained = false;
    errdefer if (!retained) clone.removeDestination(cache.runtime.?.root, path) catch |err| std.log.err("GitHub checkout rollback failed: {s}", .{@errorName(err)});
    {
        const owned_key = try ca.dupe(u8, key);
        errdefer ca.free(owned_key);
        const owned_path = try ca.dupe(u8, path);
        errdefer ca.free(owned_path);
        try cache.clones.put(ca, owned_key, owned_path);
    }
    retained = true;
    if (ctx.canceled()) return .skipped;
    return .{ .ok = .{ .title = try title(a, info), .content = try content.generate(a, path, info) } };
}
