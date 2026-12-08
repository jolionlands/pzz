//! Finds MCP server definitions on disk.
//!
//! Two layouts are supported, the same ones the configuration parser
//! accepts:
//!
//! - A directory of per-server files. Each immediate subdirectory that
//!   holds an `mcp.json` is one server; the directory names the server when
//!   the file does not. A file directly in the directory named `mcp.json`
//!   or ending in `.mcp.json` is one server as well.
//! - A single file, parsed as one document.
//!
//! Fail closed: a file that does not parse is an error, not an empty
//! server. A directory that does not exist is an error too, so a mistyped
//! path is not silently ignored.
//!
//! A subdirectory that holds no `mcp.json` is not an MCP server, and it is
//! skipped: it must not cost the servers that sit next to it. A file the
//! user named directly is a different matter: that one must parse.

const std = @import("std");
const builtin = @import("builtin");
const iog = @import("iog");
const config = @import("config.zig");
const no_grow = @import("../no_grow.zig");

/// Name of the per-server configuration file.
pub const server_file_name = "mcp.json";

/// Longest configuration file accepted.
pub const max_file_bytes: usize = 1024 * 1024;

pub const Error = error{
    NotFound,
    NotAFile,
    ReadFailed,
    OutOfMemory,
    AccessDenied,
    PermissionDenied,
    SystemResources,
    Unexpected,
    Canceled,
} || config.ParseError;

/// The servers found on disk, with the documents they came from.
pub const Loaded = struct {
    alloc: std.mem.Allocator,
    /// The parsed documents. Each owns the memory its servers borrow.
    configs: []config.Config,
    /// Every server, in a stable order.
    servers: []config.ServerConfig,
    /// The problems the documents named, in the order they were found. A
    /// server that does not parse is named here and skipped; the servers
    /// that are fine are still in `servers`.
    diagnostics: []const config.Diagnostic,

    pub fn deinit(self: *Loaded) void {
        // The diagnostics name the servers and the keys of the documents,
        // so they go before the documents that own them.
        if (self.diagnostics.len != 0) self.alloc.free(self.diagnostics);
        for (self.configs) |*cfg| cfg.deinit();
        self.alloc.free(self.configs);
        self.alloc.free(self.servers);
        self.configs = &.{};
        self.servers = &.{};
        self.diagnostics = &.{};
    }
};

/// The MCP servers pz finds when the user names no path.
pub const Discovery = struct {
    alloc: std.mem.Allocator,
    /// The allocator the discovery grew its blocks with. It never grows a
    /// block in place: whether an in-place growth succeeds depends on the heap
    /// layout, so the number of allocations a discovery performs could differ
    /// between two identical runs, and an allocation-failure sweep would then
    /// report error.NondeterministicMemoryUsage. The loaded entries are freed
    /// with it, so it outlives them.
    grow: ?*no_grow.NoGrow = null,
    loaded: []Loaded,
    servers: []config.ServerConfig,
    /// Profile entries omitted from startup, retained for local status.
    disabled_names: []const []const u8 = &.{},
    /// The problems the documents named, followed by the problems of the
    /// merge between them.
    diagnostics: []const config.Diagnostic,

    pub fn deinit(self: *Discovery) void {
        self.alloc.free(self.disabled_names);
        self.disabled_names = &.{};
        if (self.diagnostics.len != 0) self.alloc.free(self.diagnostics);
        for (self.loaded) |*l| l.deinit();
        if (self.loaded.len != 0) self.alloc.free(self.loaded);
        if (self.servers.len != 0) self.alloc.free(self.servers);
        self.loaded = &.{};
        self.servers = &.{};
        self.diagnostics = &.{};
        // The loaded entries were freed with the wrapper, so it goes last.
        if (self.grow) |wrapper| {
            self.alloc.destroy(wrapper);
            self.grow = null;
        }
    }
};

/// Loads every MCP server pz can find without being told where to look.
///
/// The locations are the ones pi uses, in pi's order: the user's
/// `~/.pi/agent/mcp.json` and `~/.pi/agent/extensions` (which holds both the
/// flat `*.mcp.json` files and the per-extension directories), and the two
/// project counterparts under `<cwd>/.pi`. A location that is not there is
/// skipped; a location that is there but broken is reported and skipped, so
/// one bad file cannot cost the servers in the other locations.
pub fn discover(alloc: std.mem.Allocator, home: ?[]const u8, cwd: ?[]const u8) !Discovery {
    var grow = try alloc.create(no_grow.NoGrow);
    errdefer alloc.destroy(grow);
    grow.* = no_grow.NoGrow.init(alloc);
    const a = grow.allocator();
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const aa = arena.allocator();

    var loaded = std.ArrayList(Loaded).empty;
    errdefer {
        for (loaded.items) |*l| l.deinit();
        loaded.deinit(a);
    }
    var servers = std.ArrayList(config.ServerConfig).empty;
    errdefer servers.deinit(a);
    var diags = std.ArrayList(config.Diagnostic).empty;
    errdefer diags.deinit(a);

    if (home) |h| {
        try loadOne(a, &loaded, &servers, &diags, try std.fs.path.join(aa, &.{ h, ".pi", "agent", "mcp.json" }), false);
        try loadOne(a, &loaded, &servers, &diags, try std.fs.path.join(aa, &.{ h, ".pi", "agent", "extensions" }), false);
    }
    if (cwd) |c| {
        try loadOne(a, &loaded, &servers, &diags, try std.fs.path.join(aa, &.{ c, ".pi", "mcp.json" }), true);
        try loadOne(a, &loaded, &servers, &diags, try std.fs.path.join(aa, &.{ c, ".pi", "extensions" }), true);
    }

    return .{
        .alloc = alloc,
        .grow = grow,
        .loaded = try loaded.toOwnedSlice(a),
        .servers = try servers.toOwnedSlice(a),
        .diagnostics = try diags.toOwnedSlice(a),
    };
}

/// Selects user definitions from one explicit profile. Project definitions need
/// a separate trust decision; selection never imports approval from Pi.
pub const ProfileError = Error || error{DuplicateServerName};

pub fn discoverProfile(alloc: std.mem.Allocator, profile_dir: []const u8, cwd: ?[]const u8, project_trusted: bool) ProfileError!Discovery {
    return discoverProfileWithPaths(alloc, profile_dir, cwd, project_trusted, &.{});
}

pub fn discoverProfileWithPaths(alloc: std.mem.Allocator, profile_dir: []const u8, cwd: ?[]const u8, project_trusted: bool, paths: []const []const u8) ProfileError!Discovery {
    // The discovery never grows a block in place: whether an in-place growth
    // succeeds depends on the heap layout, so the number of allocations a
    // discovery performs could differ between two identical runs. The JSON
    // parse grows its arena node, the loader's arena grows its node, and the
    // server lists grow their buffers. An allocation-failure sweep would then
    // report error.NondeterministicMemoryUsage.
    var grow = try alloc.create(no_grow.NoGrow);
    errdefer alloc.destroy(grow);
    grow.* = no_grow.NoGrow.init(alloc);
    const a = grow.allocator();
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const aa = arena.allocator();
    var loaded = std.ArrayList(Loaded).empty;
    errdefer {
        for (loaded.items) |*l| l.deinit();
        loaded.deinit(a);
    }
    var servers = std.ArrayList(config.ServerConfig).empty;
    // The list is copied into the enabled one below, so it is freed when
    // the discovery returns.
    defer servers.deinit(a);
    var diags = std.ArrayList(config.Diagnostic).empty;
    errdefer diags.deinit(a);

    if (paths.len != 0) {
        for (paths) |path| try appendProfileLocation(a, &loaded, &servers, &diags, path, false);
    } else {
        try loadProfileLocation(a, &loaded, &servers, &diags, try std.fs.path.join(aa, &.{ profile_dir, "mcp.json" }), false);
        const first_extension = servers.items.len;
        try loadProfileLocation(a, &loaded, &servers, &diags, try std.fs.path.join(aa, &.{ profile_dir, "extensions" }), false);
        for (servers.items[first_extension..]) |*server| server.profile_extension = true;
        if (project_trusted) {
            if (cwd) |c| {
                try loadProfileLocation(a, &loaded, &servers, &diags, try std.fs.path.join(aa, &.{ c, ".pi", "mcp.json" }), true);
                try loadProfileLocation(a, &loaded, &servers, &diags, try std.fs.path.join(aa, &.{ c, ".pi", "extensions" }), true);
            }
        }
    }

    // The disabled servers are not started. They stay in the documents, but
    // they are not part of the run.
    var enabled = std.ArrayList(config.ServerConfig).empty;
    errdefer enabled.deinit(a);
    for (servers.items) |srv| {
        if (!srv.enabled) continue;
        try enabled.append(a, srv);
    }

    var names = std.StringHashMap(void).init(a);
    defer names.deinit();
    for (enabled.items) |srv| {
        if ((try names.getOrPut(srv.name)).found_existing) return error.DuplicateServerName;
    }

    var disabled = std.ArrayList([]const u8).empty;
    defer disabled.deinit(a);
    for (servers.items) |srv| {
        if (!srv.enabled and !(try names.getOrPut(srv.name)).found_existing) try disabled.append(a, srv.name);
    }

    var out = Discovery{ .alloc = alloc, .grow = null, .loaded = &.{}, .servers = &.{}, .diagnostics = &.{} };
    errdefer out.deinit();
    out.loaded = try loaded.toOwnedSlice(a);
    out.servers = try enabled.toOwnedSlice(a);
    out.disabled_names = try disabled.toOwnedSlice(a);
    out.diagnostics = try diags.toOwnedSlice(a);
    // The discovery owns the wrapper from here on; the errdefer above frees it
    // only while the discovery does not own it yet.
    out.grow = grow;
    return out;
}

test "selected profile MCP explicit paths are strict filtered and unique" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(iog.get(), .{ .sub_path = "extra.mcp.json", .data =
        \\{"servers":{"extra":{"command":"NOT_EXECUTED"},"disabled":{"command":"NOT_EXECUTED","enabled":false}}}
    });
    const root = try iog.realpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(root);
    const extra = try std.fs.path.join(alloc, &.{ root, "extra.mcp.json" });
    defer alloc.free(extra);
    var found = try discoverProfileWithPaths(alloc, root, null, false, &.{extra});
    defer found.deinit();
    try std.testing.expectEqual(@as(usize, 1), found.servers.len);
    try std.testing.expectEqualStrings("extra", found.servers[0].name);
    try std.testing.expectEqual(@as(usize, 1), found.disabled_names.len);
    try std.testing.expectEqualStrings("disabled", found.disabled_names[0]);
    try std.testing.expectError(error.DuplicateServerName, discoverProfileWithPaths(alloc, root, null, false, &.{ extra, extra }));
    try std.testing.expectError(error.NotFound, discoverProfileWithPaths(alloc, root, null, false, &.{"C:/PZ_MISSING_PROFILE_TEST/explicit.mcp.json"}));
}

fn loadProfileLocation(
    alloc: std.mem.Allocator,
    loaded: *std.ArrayList(Loaded),
    servers: *std.ArrayList(config.ServerConfig),
    diags: *std.ArrayList(config.Diagnostic),
    path: []const u8,
    project_scoped: bool,
) ProfileError!void {
    appendProfileLocation(alloc, loaded, servers, diags, path, project_scoped) catch |err| switch (err) {
        error.NotFound => return,
        else => return err,
    };
}

fn appendProfileLocation(
    alloc: std.mem.Allocator,
    loaded: *std.ArrayList(Loaded),
    servers: *std.ArrayList(config.ServerConfig),
    diags: *std.ArrayList(config.Diagnostic),
    path: []const u8,
    project_scoped: bool,
) ProfileError!void {
    var l = try loadPath(alloc, path);
    loaded.append(alloc, l) catch |err| {
        l.deinit();
        return err;
    };
    try appendServers(alloc, servers, diags, l, project_scoped);
}

/// Loads one location. A location that is not there is skipped; a location
/// that is broken is reported and skipped, so the other locations survive.
fn loadOne(
    alloc: std.mem.Allocator,
    loaded: *std.ArrayList(Loaded),
    servers: *std.ArrayList(config.ServerConfig),
    diags: *std.ArrayList(config.Diagnostic),
    path: []const u8,
    project_scoped: bool,
) !void {
    const l = loadPath(alloc, path) catch |err| {
        if (err == error.NotFound) return;
        std.log.warn("mcp: cannot load {s}: {s}", .{ path, @errorName(err) });
        return;
    };
    try loaded.append(alloc, l);
    try appendServers(alloc, servers, diags, l, project_scoped);
    for (l.diagnostics) |d| {
        var buf: [512]u8 = undefined;
        std.log.warn("mcp: {s}: {s}", .{ path, config.renderDiagnostic(d, &buf) });
    }
}

/// Adds the servers of one location to the list.
///
/// A project entry that names no transport is an override: it switches a
/// server that is defined elsewhere instead of adding one. Pi's project
/// `mcp.json` uses it to turn a global server off, or to change how its
/// tools reach the model.
fn appendServers(
    alloc: std.mem.Allocator,
    servers: *std.ArrayList(config.ServerConfig),
    diags: *std.ArrayList(config.Diagnostic),
    loaded: Loaded,
    project_scoped: bool,
) !void {
    for (loaded.diagnostics) |d| try diags.append(alloc, d);
    for (loaded.servers) |srv| {
        if (srv.override) {
            if (!applyOverride(servers.items, srv)) {
                const diag: config.Diagnostic = .{
                    .kind = .orphan_override,
                    .server = srv.name,
                    .text = "needs \"command\" or \"url\", or a server defined elsewhere to override",
                };
                try diags.append(alloc, diag);
                var buf: [512]u8 = undefined;
                std.log.warn("mcp: {s}", .{config.renderDiagnostic(diag, &buf)});
            }
            continue;
        }
        var copy = srv;
        copy.project_scoped = project_scoped;
        try servers.append(alloc, copy);
    }
}

/// Applies an override to the server it names. The override may set
/// `enabled`, `exposure` and `toolExposure`; the rest of the server is
/// kept, including the credentials the project could not set itself.
fn applyOverride(servers: []config.ServerConfig, override: config.ServerConfig) bool {
    for (servers) |*srv| {
        if (!std.mem.eql(u8, srv.name, override.name)) continue;
        if (override.enabled_named) srv.enabled = override.enabled;
        if (override.exposure_named) srv.exposure = override.exposure;
        if (override.tool_exposures_named) srv.tool_exposures = override.tool_exposures;
        return true;
    }
    return false;
}

/// Loads the server definitions at `path`. The path is a file or a
/// directory of them.
pub fn loadPath(alloc: std.mem.Allocator, path: []const u8) Error!Loaded {
    // The file API wants absolute paths, and the user may name a relative
    // one.
    const abs = try absolutePath(alloc, path);
    defer alloc.free(abs);
    const stat = std.Io.Dir.cwd().statFile(iog.get(), abs, .{}) catch |err| switch (err) {
        error.FileNotFound, error.NotDir => return error.NotFound,
        else => return error.ReadFailed,
    };
    if (stat.kind == .directory) return loadDir(alloc, abs);
    if (stat.kind != .file) return error.NotAFile;
    return loadFile(alloc, abs, null);
}

/// The absolute form of `path`, resolved against the working directory. It
/// is a pure path operation: nothing is read from the disk.
fn absolutePath(alloc: std.mem.Allocator, path: []const u8) Error![]u8 {
    if (std.fs.path.isAbsolute(path)) return resolvePath(alloc, &.{path});
    const cwd = iog.cwdAlloc(alloc) catch return error.ReadFailed;
    defer alloc.free(cwd);
    return resolvePath(alloc, &.{ cwd, path });
}

fn resolvePath(alloc: std.mem.Allocator, parts: []const []const u8) Error![]u8 {
    return std.fs.path.resolve(alloc, parts) catch error.OutOfMemory;
}

/// The name of this host, as the server definitions spell it. Null when it
/// cannot be found.
fn hostName(alloc: std.mem.Allocator) !?[]u8 {
    var env = try iog.environMap(alloc);
    defer env.deinit();
    const value = env.get(if (builtin.os.tag == .windows) "COMPUTERNAME" else "HOSTNAME") orelse return null;
    return try alloc.dupe(u8, value);
}

/// Keeps the servers that apply to this platform and this host. The servers
/// that do not apply are dropped: a server that belongs to another machine
/// is not one pz can start.
fn filterApplicable(alloc: std.mem.Allocator, servers: []config.ServerConfig) ![]config.ServerConfig {
    errdefer alloc.free(servers);
    const host = try hostName(alloc);
    defer if (host) |h| alloc.free(h);
    var kept: usize = 0;
    for (servers) |srv| {
        if (!config.appliesHere(srv, host)) continue;
        servers[kept] = srv;
        kept += 1;
    }
    if (kept == servers.len) return servers;
    const out = try alloc.alloc(config.ServerConfig, kept);
    @memcpy(out, servers[0..kept]);
    alloc.free(servers);
    return out;
}

/// Loads one configuration file. `default_name` names the server when the
/// file does not name it.
pub fn loadFile(alloc: std.mem.Allocator, path: []const u8, default_name: ?[]const u8) Error!Loaded {
    const abs = try absolutePath(alloc, path);
    defer alloc.free(abs);
    const raw = try readFile(alloc, abs);
    defer alloc.free(raw);
    var cfg = try config.parseDocument(alloc, raw, default_name);
    errdefer cfg.deinit();
    const configs = try alloc.alloc(config.Config, 1);
    errdefer alloc.free(configs);
    configs[0] = cfg;
    const servers = try alloc.alloc(config.ServerConfig, cfg.servers.len);
    @memcpy(servers, cfg.servers);
    const diagnostics = try alloc.dupe(config.Diagnostic, cfg.diagnostics);
    errdefer if (diagnostics.len != 0) alloc.free(diagnostics);
    return .{
        .alloc = alloc,
        .configs = configs,
        .servers = try filterApplicable(alloc, servers),
        .diagnostics = diagnostics,
    };
}

/// Loads every server under a directory.
pub fn loadDir(alloc: std.mem.Allocator, path: []const u8) Error!Loaded {
    var dir = std.Io.Dir.openDirAbsolute(iog.get(), path, .{ .iterate = true }) catch |err| switch (err) {
        error.FileNotFound, error.NotDir => return error.NotFound,
        else => return error.ReadFailed,
    };
    defer dir.close(iog.get());

    // Collect the files first so the order does not depend on the file
    // system.
    var files: std.ArrayList(File) = .empty;
    defer {
        for (files.items) |f| {
            alloc.free(f.path);
            if (f.default_name) |n| alloc.free(n);
        }
        files.deinit(alloc);
    }

    var it = dir.iterate();
    while (try it.next(iog.get())) |ent| {
        switch (ent.kind) {
            .directory => {
                const sub_path = try std.fs.path.join(alloc, &.{ path, ent.name, server_file_name });
                errdefer alloc.free(sub_path);
                // A subdirectory without an mcp.json is not an MCP server.
                // It is skipped: one directory that is not a server must not
                // cost the servers that are.
                const st = profileReviewChildStat(sub_path) catch |err| switch (err) {
                    error.FileNotFound, error.NotDir => {
                        alloc.free(sub_path);
                        continue;
                    },
                    else => return error.ReadFailed,
                };
                if (st.kind != .file) {
                    alloc.free(sub_path);
                    continue;
                }
                const name = try alloc.dupe(u8, ent.name);
                errdefer alloc.free(name);
                try files.append(alloc, .{ .path = sub_path, .default_name = name });
            },
            .file => {
                if (!isServerFile(ent.name)) continue;
                const sub_path = try std.fs.path.join(alloc, &.{ path, ent.name });
                errdefer alloc.free(sub_path);
                try files.append(alloc, .{ .path = sub_path, .default_name = null });
            },
            else => {},
        }
    }

    std.mem.sort(File, files.items, {}, lessThanFile);

    var configs: std.ArrayList(config.Config) = .empty;
    errdefer {
        for (configs.items) |*cfg| cfg.deinit();
        configs.deinit(alloc);
    }
    var servers: std.ArrayList(config.ServerConfig) = .empty;
    errdefer servers.deinit(alloc);
    var diagnostics: std.ArrayList(config.Diagnostic) = .empty;
    errdefer diagnostics.deinit(alloc);

    for (files.items) |file| {
        // A file that was there when the directory was scanned and is gone
        // now is skipped, like a directory without a server file.
        const raw = readFile(alloc, file.path) catch |err| switch (err) {
            error.NotFound => continue,
            else => return err,
        };
        defer alloc.free(raw);
        var cfg = try config.parseDocument(alloc, raw, file.default_name);
        configs.append(alloc, cfg) catch |err| {
            cfg.deinit();
            return err;
        };
        try diagnostics.appendSlice(alloc, cfg.diagnostics);
        try servers.appendSlice(alloc, cfg.servers);
    }

    var out = Loaded{ .alloc = alloc, .configs = &.{}, .servers = &.{}, .diagnostics = &.{} };
    errdefer out.deinit();
    out.configs = try configs.toOwnedSlice(alloc);
    out.servers = try filterApplicable(alloc, try servers.toOwnedSlice(alloc));
    out.diagnostics = try diagnostics.toOwnedSlice(alloc);
    return out;
}

// Test-only deterministic stat failure. The caller's error ownership is unchanged.
var profile_review_denied_child: ?[]const u8 = null;
fn profileReviewChildStat(path: []const u8) !std.Io.Dir.Stat {
    if (builtin.is_test) {
        if (profile_review_denied_child) |denied| {
            if (std.mem.eql(u8, denied, path)) return error.AccessDenied;
        }
    }
    return std.Io.Dir.cwd().statFile(iog.get(), path, .{});
}

const File = struct {
    path: []u8,
    default_name: ?[]u8,
};

fn lessThanFile(_: void, a: File, b: File) bool {
    return std.mem.lessThan(u8, a.path, b.path);
}

fn isServerFile(name: []const u8) bool {
    if (std.mem.eql(u8, name, server_file_name)) return true;
    return std.mem.endsWith(u8, name, "." ++ server_file_name);
}

fn readFile(alloc: std.mem.Allocator, path: []const u8) Error![]u8 {
    const file = iog.openFileAbsolute(path, .{}) catch |err| switch (err) {
        error.FileNotFound, error.NotDir => return error.NotFound,
        else => return error.ReadFailed,
    };
    defer iog.close(file);
    return iog.readFileAllocHandle(alloc, file, max_file_bytes) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.ReadFailed,
    };
}

// ── Tests ────────────────────────────────────────────────────────────────

const testing = std.testing;

test "loadFile reads a single-server file" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(iog.get(), .{ .sub_path = "mcp.json", .data =
        \\{"name":"fs","command":"bmcp-fs.exe"}
    });
    const dir = try iog.realpathAlloc(testing.allocator, tmp.dir, ".");
    defer testing.allocator.free(dir);
    const path = try std.fs.path.join(testing.allocator, &.{ dir, "mcp.json" });
    defer testing.allocator.free(path);

    var loaded = try loadFile(testing.allocator, path, null);
    defer loaded.deinit();
    try testing.expectEqual(@as(usize, 1), loaded.servers.len);
    try testing.expectEqualStrings("fs", loaded.servers[0].name);
    try testing.expectEqualStrings("bmcp-fs.exe", loaded.servers[0].command);
}

test "loadFile uses the default name when the file has none" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(iog.get(), .{ .sub_path = "mcp.json", .data =
        \\{"command":"bmcp-fs.exe"}
    });
    const dir = try iog.realpathAlloc(testing.allocator, tmp.dir, ".");
    defer testing.allocator.free(dir);
    const path = try std.fs.path.join(testing.allocator, &.{ dir, "mcp.json" });
    defer testing.allocator.free(path);

    var loaded = try loadFile(testing.allocator, path, "from-dir");
    defer loaded.deinit();
    try testing.expectEqual(@as(usize, 1), loaded.servers.len);
    try testing.expectEqualStrings("from-dir", loaded.servers[0].name);
}

test "loadPath reads a directory of per-server files" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try iog.makePath(tmp.dir, "fs");
    try iog.makePath(tmp.dir, "todo");
    try tmp.dir.writeFile(iog.get(), .{ .sub_path = "fs/mcp.json", .data =
        \\{"name":"fs","command":"bmcp-fs.exe"}
    });
    try tmp.dir.writeFile(iog.get(), .{ .sub_path = "todo/mcp.json", .data =
        \\{"command":"bmcp-todo.exe"}
    });
    const dir = try iog.realpathAlloc(testing.allocator, tmp.dir, ".");
    defer testing.allocator.free(dir);

    var loaded = try loadPath(testing.allocator, dir);
    defer loaded.deinit();
    try testing.expectEqual(@as(usize, 2), loaded.servers.len);
    // Sorted by path: fs before todo.
    try testing.expectEqualStrings("fs", loaded.servers[0].name);
    try testing.expectEqualStrings("todo", loaded.servers[1].name);
    try testing.expectEqualStrings("bmcp-todo.exe", loaded.servers[1].command);
}

test "loadPath reads a servers map file" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(iog.get(), .{ .sub_path = "mcp.json", .data =
        \\{"servers":{"fs":{"command":"bmcp-fs.exe"}}}
    });
    const dir = try iog.realpathAlloc(testing.allocator, tmp.dir, ".");
    defer testing.allocator.free(dir);

    var loaded = try loadPath(testing.allocator, dir);
    defer loaded.deinit();
    try testing.expectEqual(@as(usize, 1), loaded.servers.len);
    try testing.expectEqualStrings("fs", loaded.servers[0].name);
}

test "loadPath fails closed on a missing path" {
    try testing.expectError(error.NotFound, loadPath(testing.allocator, "no/such/path/here"));
}

test "loadPath fails closed on a broken file" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(iog.get(), .{ .sub_path = "mcp.json", .data = "{not json" });
    const dir = try iog.realpathAlloc(testing.allocator, tmp.dir, ".");
    defer testing.allocator.free(dir);

    try testing.expectError(error.SyntaxError, loadPath(testing.allocator, dir));
}

test "a directory without a server file does not cost the servers next to it" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    // Two servers with a mcp.json, and one directory that is not a server.
    try iog.makePath(tmp.dir, "ai_elements");
    try iog.makePath(tmp.dir, "arxiv");
    try iog.makePath(tmp.dir, "datetime");
    try tmp.dir.writeFile(iog.get(), .{ .sub_path = "ai_elements/mcp.json", .data =
        \\{"name":"ai_elements","command":"bmcp-ai.exe"}
    });
    try tmp.dir.writeFile(iog.get(), .{ .sub_path = "arxiv/mcp.json", .data =
        \\{"name":"arxiv","command":"bmcp-arxiv.exe"}
    });
    const dir = try iog.realpathAlloc(testing.allocator, tmp.dir, ".");
    defer testing.allocator.free(dir);

    var loaded = try loadPath(testing.allocator, dir);
    defer loaded.deinit();
    try testing.expectEqual(@as(usize, 2), loaded.servers.len);
    try testing.expectEqualStrings("ai_elements", loaded.servers[0].name);
    try testing.expectEqualStrings("arxiv", loaded.servers[1].name);
}

test "a file named directly that does not parse is still an error" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(iog.get(), .{ .sub_path = "mcp.json", .data = "{not json" });
    const dir = try iog.realpathAlloc(testing.allocator, tmp.dir, ".");
    defer testing.allocator.free(dir);
    const path = try std.fs.path.join(testing.allocator, &.{ dir, "mcp.json" });
    defer testing.allocator.free(path);

    try testing.expectError(error.SyntaxError, loadPath(testing.allocator, path));
    try testing.expectError(error.SyntaxError, loadFile(testing.allocator, path, null));
}

test "discover finds the user and the project locations" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    // A user location: <home>/.pi/agent/extensions/<name>/mcp.json
    try iog.makePath(tmp.dir, "home/.pi/agent/extensions/fs");
    try tmp.dir.writeFile(iog.get(), .{ .sub_path = "home/.pi/agent/extensions/fs/mcp.json", .data =
        \\{"name":"fs","command":"bmcp-fs.exe"}
    });
    // A project location: <project>/.pi/extensions/<name>/mcp.json
    try iog.makePath(tmp.dir, "project/.pi/extensions/todo");
    try tmp.dir.writeFile(iog.get(), .{ .sub_path = "project/.pi/extensions/todo/mcp.json", .data =
        \\{"name":"todo","command":"bmcp-todo.exe"}
    });
    const dir = try iog.realpathAlloc(testing.allocator, tmp.dir, ".");
    defer testing.allocator.free(dir);
    const home = try std.fs.path.join(testing.allocator, &.{ dir, "home" });
    defer testing.allocator.free(home);
    const project = try std.fs.path.join(testing.allocator, &.{ dir, "project" });
    defer testing.allocator.free(project);

    var found = try discover(testing.allocator, home, project);
    defer found.deinit();
    try testing.expectEqual(@as(usize, 2), found.servers.len);
    try testing.expectEqualStrings("fs", found.servers[0].name);
    try testing.expect(!found.servers[0].project_scoped);
    try testing.expectEqualStrings("todo", found.servers[1].name);
    try testing.expect(found.servers[1].project_scoped);
}

test "discover skips a location that is not there" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try iog.realpathAlloc(testing.allocator, tmp.dir, ".");
    defer testing.allocator.free(dir);
    const home = try std.fs.path.join(testing.allocator, &.{ dir, "nowhere" });
    defer testing.allocator.free(home);

    var found = try discover(testing.allocator, home, home);
    defer found.deinit();
    try testing.expectEqual(@as(usize, 0), found.servers.len);
}

test "selected profile MCP discovery isolates user roots preserves filters and gates projects" {
    const alloc = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try iog.makePath(tmp.dir, "home/.pi/agent/extensions/default");
    try iog.makePath(tmp.dir, "chosen/extensions/fs");
    try iog.makePath(tmp.dir, "chosen/extensions/disabled");
    try iog.makePath(tmp.dir, "project/.pi/extensions/project");
    try tmp.dir.writeFile(iog.get(), .{ .sub_path = "home/.pi/agent/extensions/default/mcp.json", .data =
        \\{"name":"wrong-profile","command":"must-not-start"}
    });
    try tmp.dir.writeFile(iog.get(), .{ .sub_path = "chosen/extensions/fs/mcp.json", .data =
        \\{"name":"bmcp-fs","command":"bmcp-fs.exe","tools":["read"],"exclude_tools":["write"],"tags":["selected"]}
    });
    try tmp.dir.writeFile(iog.get(), .{ .sub_path = "chosen/extensions/disabled/mcp.json", .data =
        \\{"name":"disabled","command":"must-not-start","disabled":true}
    });
    try tmp.dir.writeFile(iog.get(), .{ .sub_path = "project/.pi/extensions/project/mcp.json", .data =
        \\{"name":"project","command":"project-tool.exe"}
    });
    const root = try iog.realpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(root);
    const selected = try std.fs.path.join(alloc, &.{ root, "chosen" });
    defer alloc.free(selected);
    const project = try std.fs.path.join(alloc, &.{ root, "project" });
    defer alloc.free(project);
    var untrusted = try discoverProfile(alloc, selected, project, false);
    defer untrusted.deinit();
    var trusted = try discoverProfile(alloc, selected, project, true);
    defer trusted.deinit();
    try testing.expectEqual(@as(usize, 1), untrusted.servers.len);
    try testing.expectEqual(@as(usize, 2), trusted.servers.len);
    const srv = untrusted.servers[0];
    try testing.expect(srv.profile_extension);
    try testing.expect(!trusted.servers[1].profile_extension);
    const explicit_path = try std.fs.path.join(alloc, &.{ selected, "extensions", "fs", "mcp.json" });
    defer alloc.free(explicit_path);
    var explicit = try discoverProfileWithPaths(alloc, selected, project, true, &.{explicit_path});
    defer explicit.deinit();
    try testing.expect(!explicit.servers[0].profile_extension);
    const summary = try std.fmt.allocPrint(alloc, "{s}:{s}:{s}/{s}:{s}:{};{s}:{}", .{
        srv.name, srv.command, srv.tools[0], srv.exclude_tools[0], srv.tags[0], srv.project_scoped,
        trusted.servers[1].name, trusted.servers[1].project_scoped,
    });
    defer alloc.free(summary);
    try (@import("ohsnap"){}).snap(@src(),
        \\[]u8
        \\  "bmcp-fs:bmcp-fs.exe:read/write:selected:false;project:true"
    ).expectEqual(summary);
}

test "selected profile MCP discovery rejects duplicate identities atomically" {
    const alloc = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try iog.makePath(tmp.dir, "extensions/second");
    try tmp.dir.writeFile(iog.get(), .{ .sub_path = "mcp.json", .data =
        \\{"name":"same","command":"first.exe"}
    });
    const root = try iog.realpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(root);
    var prior = try discoverProfile(alloc, root, null, false);
    defer prior.deinit();
    try tmp.dir.writeFile(iog.get(), .{ .sub_path = "extensions/second/mcp.json", .data =
        \\{"name":"same","command":"second.exe"}
    });
    try testing.expectError(error.DuplicateServerName, discoverProfile(alloc, root, null, false));
    try testing.expectEqualStrings("first.exe", prior.servers[0].command);
}

test "selected profile MCP discovery propagates malformed selected documents" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(iog.get(), .{ .sub_path = "mcp.json", .data = "{bad" });
    const root = try iog.realpathAlloc(testing.allocator, tmp.dir, ".");
    defer testing.allocator.free(root);
    try testing.expectError(error.SyntaxError, discoverProfile(testing.allocator, root, null, false));
}

fn selectedDiscoveryAllocationCase(alloc: std.mem.Allocator, root: []const u8) !void {
    var found = try discoverProfile(alloc, root, null, false);
    defer found.deinit();
}

/// Counts the blocks the discovery body asks for.
///
/// Resizes and remaps are forwarded to the inner allocator, so the count shows
/// how many times the body had to ask for a new block instead of growing one
/// in place.
const DiscoveryBlockCounter = struct {
    inner: std.mem.Allocator,
    count: usize = 0,

    fn allocator(self: *DiscoveryBlockCounter) std.mem.Allocator {
        return .{ .ptr = self, .vtable = &.{ .alloc = alloc, .resize = resize, .remap = remap, .free = free } };
    }
    fn alloc(ctx: *anyopaque, len: usize, alignment: std.mem.Alignment, ret_addr: usize) ?[*]u8 {
        const self: *DiscoveryBlockCounter = @ptrCast(@alignCast(ctx));
        self.count += 1;
        return self.inner.rawAlloc(len, alignment, ret_addr);
    }
    fn resize(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ret_addr: usize) bool {
        const self: *DiscoveryBlockCounter = @ptrCast(@alignCast(ctx));
        return self.inner.rawResize(memory, alignment, new_len, ret_addr);
    }
    fn remap(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ret_addr: usize) ?[*]u8 {
        const self: *DiscoveryBlockCounter = @ptrCast(@alignCast(ctx));
        return self.inner.rawRemap(memory, alignment, new_len, ret_addr);
    }
    fn free(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, ret_addr: usize) void {
        const self: *DiscoveryBlockCounter = @ptrCast(@alignCast(ctx));
        self.inner.rawFree(memory, alignment, ret_addr);
    }
};

test "selected profile MCP discovery asks for the same number of blocks on every heap layout" {
    // The allocation-failure sweep above needs the discovery body to have a
    // fixed number of allocation points. A block that grows in place on one
    // heap layout and is copied to a new block on another changes that number,
    // and the sweep then reaches its nominated failure point on one run and not
    // on the next, which it reports as error.NondeterministicMemoryUsage. Count
    // the blocks the body asks for under several heap layouts; the count must
    // not move.
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try iog.makePath(tmp.dir, "extensions/extra");
    try tmp.dir.writeFile(iog.get(), .{ .sub_path = "mcp.json", .data =
        \\{"name":"first","command":"first.exe"}
    });
    try tmp.dir.writeFile(iog.get(), .{ .sub_path = "extensions/extra/mcp.json", .data =
        \\{"name":"second","command":"second.exe","platforms":["does-not-apply"]}
    });
    const root = try iog.realpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(root);
    var counts: [8]usize = undefined;
    for (&counts, 0..) |*count, layout| {
        var counter = DiscoveryBlockCounter{ .inner = alloc };
        // A block of another size before the body moves the heap around, so
        // the layouts differ in whether an in-place growth would fit.
        const pad = try alloc.alloc(u8, layout * 64 + 1);
        defer alloc.free(pad);
        var found = try discoverProfile(counter.allocator(), root, null, false);
        defer found.deinit();
        count.* = counter.count;
    }
    for (counts, 0..) |count, layout| {
        std.testing.expectEqual(counts[0], count) catch |err| {
            std.debug.print("heap layout {d} asked for {d} blocks, layout 0 asked for {d}\n", .{ layout, count, counts[0] });
            return err;
        };
    }
}

test "selected profile MCP discovery allocation failures release prepared sources" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try iog.makePath(tmp.dir, "extensions/extra");
    try tmp.dir.writeFile(iog.get(), .{ .sub_path = "mcp.json", .data =
        \\{"name":"first","command":"first.exe"}
    });
    try tmp.dir.writeFile(iog.get(), .{ .sub_path = "extensions/extra/mcp.json", .data =
        \\{"name":"second","command":"second.exe","platforms":["does-not-apply"]}
    });
    const root = try iog.realpathAlloc(testing.allocator, tmp.dir, ".");
    defer testing.allocator.free(root);
    try testing.checkAllAllocationFailures(testing.allocator, selectedDiscoveryAllocationCase, .{root});
}

test "PI_R1 F2 nonmissing child stat error frees once and preserves prior discovery" {
    const alloc = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try iog.writeFile(tmp.dir, "mcp.json", "{\"name\":\"prior\",\"command\":\"prior.exe\"}");
    const root = try iog.realpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(root);
    var prior = try discoverProfile(alloc, root, null, false);
    defer prior.deinit();
    try iog.makePath(tmp.dir, "extensions/denied child");
    try iog.writeFile(tmp.dir, "extensions/denied child/mcp.json", "{\"name\":\"candidate\",\"command\":\"candidate.exe\"}");
    const denied = try std.fs.path.join(alloc, &.{ root, "extensions", "denied child", "mcp.json" });
    defer alloc.free(denied);
    profile_review_denied_child = denied;
    defer profile_review_denied_child = null;
    try testing.expectError(error.ReadFailed, discoverProfile(alloc, root, null, false));
    const summary = try std.fmt.allocPrint(alloc, "{d}:{s}:{s}", .{ prior.servers.len, prior.servers[0].name, prior.servers[0].command });
    defer alloc.free(summary);
    try (@import("ohsnap"){}).snap(@src(),
        \\[]u8
        \\  "1:prior:prior.exe"
    ).expectEqual(summary);
}

test "PI140-P14-mcp-json-shape" {
    const alloc = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    // The user location pi writes: ~/.pi/agent/mcp.json
    try iog.makePath(tmp.dir, "home/.pi/agent");
    try tmp.dir.writeFile(iog.get(), .{ .sub_path = "home/.pi/agent/mcp.json", .data =
        \\{"mcpServers":{
        \\  "fs":{"command":"mcp-fs","args":[],"env":{}},
        \\  "docs":{"url":"https://example.com/mcp","exposure":"direct","toolExposure":{"read*":"hidden"}},
        \\  "broken":{"command":"mcp-broken","bogus":1}
        \\}}
    });
    // The project location: <cwd>/.pi/mcp.json
    try iog.makePath(tmp.dir, "project/.pi");
    try tmp.dir.writeFile(iog.get(), .{ .sub_path = "project/.pi/mcp.json", .data =
        \\{"mcpServers":{"proj":{"command":"mcp-proj"}}}
    });

    const home = try iog.realpathAlloc(alloc, tmp.dir, "home");
    defer alloc.free(home);
    const cwd = try iog.realpathAlloc(alloc, tmp.dir, "project");
    defer alloc.free(cwd);

    var found = try discover(alloc, home, cwd);
    defer found.deinit();

    // Pi's shape loads from the user location and from the project one.
    try testing.expectEqual(@as(usize, 3), found.servers.len);
    const fs = found.servers[0];
    try testing.expectEqualStrings("fs", fs.name);
    try testing.expectEqualStrings("mcp-fs", fs.command);
    try testing.expectEqual(@as(usize, 0), fs.args.len);
    try testing.expectEqual(@as(usize, 0), fs.env_values.len);
    const proj = found.servers[2];
    try testing.expectEqualStrings("proj", proj.name);
    try testing.expectEqualStrings("mcp-proj", proj.command);
    try testing.expect(proj.project_scoped);

    // The exposure and the tool exposures are read.
    const docs = found.servers[1];
    try testing.expectEqualStrings("docs", docs.name);
    try testing.expectEqual(config.Exposure.direct, docs.exposure);
    try testing.expectEqual(@as(usize, 1), docs.tool_exposures.len);
    try testing.expectEqualStrings("read*", docs.tool_exposures[0].pattern);
    try testing.expectEqual(config.Exposure.hidden, docs.tool_exposures[0].exposure);
    // A tool the pattern names has the tool's own exposure, the other
    // tools have the server's.
    try testing.expectEqual(config.Exposure.hidden, config.exposureFor(docs, "read_file"));
    try testing.expectEqual(config.Exposure.direct, config.exposureFor(docs, "write_file"));
    // Pi's default exposure is `codemode`.
    try testing.expectEqual(config.Exposure.codemode, fs.exposure);
    try testing.expectEqual(config.Exposure.codemode, config.exposureFor(fs, "read_file"));

    // An unknown field of a server is a named diagnostic, and the server
    // that has it is skipped.
    try testing.expectEqual(@as(usize, 1), found.diagnostics.len);
    const diag = found.diagnostics[0];
    try testing.expectEqual(config.DiagnosticKind.unknown_field, diag.kind);
    try testing.expectEqualStrings("broken", diag.server);
    try testing.expectEqualStrings("bogus", diag.field);
    var buf: [128]u8 = undefined;
    try testing.expectEqualStrings("server \"broken\": unknown field \"bogus\"", config.renderDiagnostic(diag, &buf));
}

test "PI140-P14-mcp-project-override" {
    const alloc = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    // The user location defines the server.
    try iog.writeFile(tmp.dir, "mcp.json",
        \\{"mcpServers":{"internal":{"command":"mcp-internal","exposure":"direct"}}}
    );
    // The project location switches it off, the way pi's project file does.
    try iog.makePath(tmp.dir, "project/.pi");
    try tmp.dir.writeFile(iog.get(), .{ .sub_path = "project/.pi/mcp.json", .data =
        \\{"mcpServers":{"internal":{"enabled":false}}}
    });

    const home = try iog.realpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(home);
    const cwd = try iog.realpathAlloc(alloc, tmp.dir, "project");
    defer alloc.free(cwd);

    var found = try discoverProfileWithPaths(alloc, home, cwd, true, &.{});
    defer found.deinit();

    // The override switches the global server off; it does not add one.
    try testing.expectEqual(@as(usize, 0), found.servers.len);
    try testing.expectEqual(@as(usize, 0), found.diagnostics.len);

    // An override that keeps the server on changes only what it names.
    try tmp.dir.writeFile(iog.get(), .{ .sub_path = "project/.pi/mcp.json", .data =
        \\{"mcpServers":{"internal":{"exposure":"hidden"}}}
    });
    var kept = try discoverProfileWithPaths(alloc, home, cwd, true, &.{});
    defer kept.deinit();
    try testing.expectEqual(@as(usize, 1), kept.servers.len);
    try testing.expectEqualStrings("internal", kept.servers[0].name);
    try testing.expectEqualStrings("mcp-internal", kept.servers[0].command);
    try testing.expectEqual(config.Exposure.hidden, kept.servers[0].exposure);
}
