//! The package store: the resource packages pz installs, lists, removes and
//! updates.
//!
//! pz is pure Zig. There is no npm client, no git and no shell, so a package
//! is one of two things:
//!
//!   - a **local directory** that holds skills, prompt templates and themes.
//!     It is recorded in the settings without being copied, the way pi records
//!     a local path.
//!   - an **https archive** that pz fetches over HTTP and unpacks itself with
//!     its own tar reader. The archive is a tar, optionally gzip-compressed.
//!
//! A `npm:` or a `git:` source is refused with a clear message: pz has
//! neither an npm client nor git, and a package that needs one is not
//! portable. That refusal is a limitation, not a silent success.
//!
//! Nothing inside a package is ever executed. A package contributes
//! *resources* - skills, prompt templates and themes - and pz only reads
//! them.
//!
//! The record lives in the `resources` block of the settings file, the block
//! pi calls `Resources`:
//!
//!   { "resources": { "packages": ["./my-skills"] } }
//!
//! The reader here is deliberately tolerant: a settings file with no
//! `resources` block, a pi settings file whose `packages` sit at the top
//! level, and keys pz does not know are all read without an abort. pz's own
//! settings loader is strict; that is `config.zig`'s business.
//!
//! Every network path honours `--offline` and carries a deadline. A fetch
//! that fails, times out or does not unpack leaves the store unchanged: a
//! package is either installed whole or not at all.
const std = @import("std");
const iog = @import("iog");
const builtin = @import("builtin");
const app_tls = @import("tls.zig");
const envz = @import("../env.zig");
const Args = @import("args.zig");
const tui_term = @import("../modes/tui/term.zig");
const tui_input = @import("../modes/tui/input.zig");
const tui_editor = @import("../modes/tui/editor.zig");

// ── Errors ───────────────────────────────────────────────────────────────

/// Everything the package commands can refuse with.
pub const Error = error{
    /// The source is a `npm:` or a `git:` source. pz has neither client.
    UnsupportedSource,
    /// The source names a path that is not there.
    SourceNotFound,
    /// The source names a path that is not a directory.
    NotADirectory,
    /// The source is not installed in this scope.
    NotInstalled,
    /// The network is off and the command needs it.
    OfflineRefused,
    /// The fetch failed.
    FetchFailed,
    /// The server answered with a status that is not 200.
    HttpStatus,
    /// The fetch did not finish inside the deadline.
    Timeout,
    /// The archive is not a tar pz can read.
    ArchiveInvalid,
    /// The archive holds a path that would escape the store.
    UnsafeArchivePath,
    /// The archive is bigger than pz will unpack.
    ArchiveTooLarge,
    /// The settings file is not a JSON object.
    SettingsNotAnObject,
    /// The command needs a source and none was given.
    MissingSource,
    /// The settings file does not parse.
    SettingsUnreadable,
};

// ── Scope ─────────────────────────────────────────────────────────────────

/// Where a package record lives. The user scope is the home settings file,
/// the project scope is the settings file next to the working directory.
pub const Scope = enum {
    user,
    project,

    pub fn label(self: Scope) []const u8 {
        return switch (self) {
            .user => "User packages:",
            .project => "Project packages:",
        };
    }
};

// ── Source kinds ──────────────────────────────────────────────────────────

/// What kind of thing a source string names.
pub const Kind = enum {
    /// A directory on disk.
    local,
    /// An https archive pz fetches and unpacks.
    http,
    /// An npm package. pz has no npm client.
    npm,
    /// A git repository. pz has no git.
    git,
};

pub const Source = struct {
    raw: []const u8,
    kind: Kind,

    /// Classify a source string the way pi does: a scheme prefix wins over
    /// everything else, and anything without one is a path.
    pub fn classify(raw: []const u8) Kind {
        if (startsWithFold(raw, "npm:")) return .npm;
        if (startsWithFold(raw, "git:")) return .git;
        if (startsWithFold(raw, "https://")) return .http;
        if (startsWithFold(raw, "http://")) return .http;
        return .local;
    }

    /// The name the package gets in the store: the last path segment, with
    /// the npm scope kept (`@foo/bar` stays `@foo-bar`).
    pub fn slugAlloc(self: Source, alloc: std.mem.Allocator) ![]u8 {
        var name = self.raw;
        if (self.kind == .http) {
            const uri = std.Uri.parse(self.raw) catch return error.UnsupportedSource;
            const path = uri.path.raw;
            name = std.fs.path.basename(path);
            if (name.len == 0) name = "package";
            // A tarball is `foo-1.2.3.tgz`; the store wants `foo-1.2.3`.
            if (std.mem.endsWith(u8, name, ".tar")) {
                name = name[0 .. name.len - 4];
            } else if (std.mem.endsWith(u8, name, ".tgz")) {
                name = name[0 .. name.len - 4];
            } else if (std.mem.endsWith(u8, name, ".tar.gz")) {
                name = name[0 .. name.len - 7];
            }
        } else if (self.kind == .npm) {
            name = self.raw["npm:".len..];
        } else if (self.kind == .git) {
            name = self.raw["git:".len..];
        } else {
            name = std.fs.path.basename(self.raw);
        }
        var out = std.ArrayList(u8).empty;
        defer out.deinit(alloc);
        for (name) |ch| {
            switch (ch) {
                '@', '/', '\\', ':', ' ' => try out.append(alloc, '-'),
                else => try out.append(alloc, ch),
            }
        }
        if (out.items.len == 0) try out.appendSlice(alloc, "package");
        return out.toOwnedSlice(alloc);
    }
};

fn startsWithFold(haystack: []const u8, needle: []const u8) bool {
    if (haystack.len < needle.len) return false;
    return std.ascii.eqlIgnoreCase(haystack[0..needle.len], needle);
}

// ── Records ───────────────────────────────────────────────────────────────

/// One installed package, the way `pz list` shows it.
pub const Record = struct {
    /// The source string, exactly as it was installed.
    source: []const u8,
    /// Where the package lives. Null when the package is configured but not
    /// installed on this machine.
    installed_path: ?[]const u8,
    /// The package carries an include or exclude filter.
    filtered: bool,
    scope: Scope,

    pub fn deinit(self: *Record, alloc: std.mem.Allocator) void {
        alloc.free(self.source);
        if (self.installed_path) |p| alloc.free(p);
        self.* = undefined;
    }
};

pub fn freeRecords(alloc: std.mem.Allocator, records: []Record) void {
    for (records) |*r| r.deinit(alloc);
    alloc.free(records);
}

// ── Manifest ──────────────────────────────────────────────────────────────

/// The store's own record of what it installed. The settings file keeps the
/// portable list of sources; the manifest keeps the details.
pub const ManifestEntry = struct {
    source: []const u8,
    installed_path: ?[]const u8,
    filtered: bool,
};

pub const Manifest = struct {
    entries: []ManifestEntry = &.{},

    pub fn deinit(self: *Manifest, alloc: std.mem.Allocator) void {
        for (self.entries) |e| {
            alloc.free(e.source);
            if (e.installed_path) |p| alloc.free(p);
        }
        alloc.free(self.entries);
        self.entries = &.{};
    }

    pub fn find(self: *const Manifest, source: []const u8) ?ManifestEntry {
        for (self.entries) |e| {
            if (std.mem.eql(u8, e.source, source)) return e;
        }
        return null;
    }
};

// ── Environment ───────────────────────────────────────────────────────────

/// Where pz looks for the settings and the store.
pub const Env = struct {
    /// The home directory. Null means there is no user scope.
    home: ?[]const u8 = null,
    /// The working directory. Null means the process working directory.
    cwd: ?[]const u8 = null,
};

/// The settings file of a scope: `<home>/.pz/settings.json` or
/// `<cwd>/.pz/settings.json`.
pub fn settingsPathAlloc(alloc: std.mem.Allocator, scope: Scope, env: Env) !?[]u8 {
    return switch (scope) {
        .user => blk: {
            const home = env.home orelse break :blk null;
            break :blk try std.fs.path.join(alloc, &.{ home, ".pz", "settings.json" });
        },
        .project => blk: {
            const cwd = try cwdAlloc(alloc, env);
            defer alloc.free(cwd);
            break :blk try std.fs.path.join(alloc, &.{ cwd, ".pz", "settings.json" });
        },
    };
}

/// The store of a scope: the directory that sits next to the settings file.
pub fn storeRootAlloc(alloc: std.mem.Allocator, scope: Scope, env: Env) !?[]u8 {
    return switch (scope) {
        .user => blk: {
            const home = env.home orelse break :blk null;
            break :blk try std.fs.path.join(alloc, &.{ home, ".pz", "packages" });
        },
        .project => blk: {
            const cwd = try cwdAlloc(alloc, env);
            defer alloc.free(cwd);
            break :blk try std.fs.path.join(alloc, &.{ cwd, ".pz", "packages" });
        },
    };
}

fn cwdAlloc(alloc: std.mem.Allocator, env: Env) ![]u8 {
    if (env.cwd) |c| return alloc.dupe(u8, c);
    return iog.realpathAlloc(alloc, iog.cwd(), ".");
}

/// The manifest file of a scope.
pub fn manifestPathAlloc(alloc: std.mem.Allocator, scope: Scope, env: Env) !?[]u8 {
    const root = try storeRootAlloc(alloc, scope, env);
    defer if (root) |r| alloc.free(r);
    const r = root orelse return null;
    return try std.fs.path.join(alloc, &.{ r, "packages.json" });
}

/// An empty JSON object map.
fn newObjectMap(alloc: std.mem.Allocator) !std.json.ObjectMap {
    return try std.json.ObjectMap.init(alloc, &.{}, &.{});
}

// ── Settings: reading ─────────────────────────────────────────────────────

/// Read the package sources of a settings file.
///
/// A file that is not there is an empty list. A file that does not parse is
/// an error: pz does not guess what a broken settings file meant.
pub fn readPackageSources(alloc: std.mem.Allocator, settings_path: []const u8) ![][]const u8 {
    var out = std.ArrayList([]const u8).empty;
    errdefer {
        for (out.items) |s| alloc.free(s);
        out.deinit(alloc);
    }
    const data = readFileMaybe(alloc, settings_path) catch |err| switch (err) {
        error.FileNotFound => return out.toOwnedSlice(alloc),
        else => return err,
    };
    defer alloc.free(data);

    var parsed = std.json.parseFromSlice(std.json.Value, alloc, data, .{}) catch {
        return error.SettingsUnreadable;
    };
    defer parsed.deinit();

    try collectPackageSources(alloc, &parsed.value, &out);
    return out.toOwnedSlice(alloc);
}

fn collectPackageSources(
    alloc: std.mem.Allocator,
    root: *const std.json.Value,
    out: *std.ArrayList([]const u8),
) !void {
    switch (root.*) {
        .object => |obj| {
            // pi puts `packages` at the top level; pz puts them in the
            // `resources` block. Both are read.
            if (obj.get("packages")) |v| try appendStringArray(alloc, v, out);
            if (obj.get("resources")) |res| {
                switch (res) {
                    .object => |robj| {
                        if (robj.get("packages")) |v| try appendStringArray(alloc, v, out);
                    },
                    else => {},
                }
            }
        },
        else => {},
    }
}

fn appendStringArray(
    alloc: std.mem.Allocator,
    value: std.json.Value,
    out: *std.ArrayList([]const u8),
) !void {
    switch (value) {
        .array => |arr| {
            for (arr.items) |item| {
                switch (item) {
                    .string => |s| {
                        // The same source twice is one package.
                        var seen = false;
                        for (out.items) |existing| {
                            if (std.mem.eql(u8, existing, s)) {
                                seen = true;
                                break;
                            }
                        }
                        if (seen) continue;
                        try out.append(alloc, try alloc.dupe(u8, s));
                    },
                    // A package entry that is not a string is not a package.
                    else => {},
                }
            }
        },
        else => {},
    }
}

/// A settings file, read and parsed.
///
/// The bytes the file was parsed from are kept alive next to the tree: the
/// strings inside a parsed value point into them, and a settings file that
/// is read, changed and written back must not leave a dangling string
/// behind.
const SettingsTree = struct {
    data: []u8,
    parsed: std.json.Parsed(std.json.Value),

    fn deinit(self: *SettingsTree, alloc: std.mem.Allocator) void {
        self.parsed.deinit();
        alloc.free(self.data);
    }

    /// The allocator the tree lives in. Anything pz adds to the tree comes
    /// from here, so it is freed with the tree.
    fn treeAllocator(self: *SettingsTree) std.mem.Allocator {
        return self.parsed.arena.allocator();
    }

    /// The tree as an object. A settings file that is not an object is an
    /// error: writing over it would throw away what is in it.
    fn object(self: *SettingsTree) !*std.json.ObjectMap {
        switch (self.parsed.value) {
            .object => |*obj| return obj,
            else => return error.SettingsNotAnObject,
        }
    }
};

/// Read a settings file. A file that is not there is an empty object.
fn readSettingsTree(alloc: std.mem.Allocator, settings_path: []const u8) !SettingsTree {
    const data = readFileMaybe(alloc, settings_path) catch |err| switch (err) {
        error.FileNotFound => try alloc.alloc(u8, 0),
        else => return err,
    };
    errdefer alloc.free(data);
    if (data.len == 0) {
        const arena = try alloc.create(std.heap.ArenaAllocator);
        arena.* = std.heap.ArenaAllocator.init(alloc);
        return .{
            .data = data,
            .parsed = .{
                .arena = arena,
                .value = .{ .object = try newObjectMap(arena.allocator()) },
            },
        };
    }
    const parsed = std.json.parseFromSlice(std.json.Value, alloc, data, .{}) catch {
        return error.SettingsUnreadable;
    };
    return .{ .data = data, .parsed = parsed };
}

// ── Settings: writing ─────────────────────────────────────────────────────

/// Write the package sources of a settings file.
///
/// The file keeps every key it had; only the `resources.packages` list is
/// replaced. The write is atomic: a temporary file next to it is renamed
/// over the old one, so a failure leaves the old file whole.
pub fn writePackageSources(
    alloc: std.mem.Allocator,
    settings_path: []const u8,
    sources: []const []const u8,
) !void {
    var tree = try readSettingsTree(alloc, settings_path);
    defer tree.deinit(alloc);
    const root = try tree.object();

    const tree_alloc = tree.treeAllocator();
    const resources = try resourcesObject(tree_alloc, root);
    var arr = std.json.Array.init(tree_alloc);
    for (sources) |s| {
        try arr.append(.{ .string = s });
    }
    try resources.put(tree_alloc, "packages", .{ .array = arr });

    try writeSettingsObject(alloc, settings_path, root);
}

/// The resource paths of a kind (`skills`, `prompts`, `themes`) in a settings
/// file.
pub fn readResourcePaths(
    alloc: std.mem.Allocator,
    settings_path: []const u8,
    kind: []const u8,
) ![][]const u8 {
    var out = std.ArrayList([]const u8).empty;
    errdefer {
        for (out.items) |s| alloc.free(s);
        out.deinit(alloc);
    }
    const data = readFileMaybe(alloc, settings_path) catch |err| switch (err) {
        error.FileNotFound => return out.toOwnedSlice(alloc),
        else => return err,
    };
    defer alloc.free(data);
    var parsed = std.json.parseFromSlice(std.json.Value, alloc, data, .{}) catch {
        return error.SettingsUnreadable;
    };
    defer parsed.deinit();
    switch (parsed.value) {
        .object => |obj| {
            if (obj.get("resources")) |res| {
                switch (res) {
                    .object => |robj| {
                        if (robj.get(kind)) |v| try appendStringArray(alloc, v, &out);
                    },
                    else => {},
                }
            }
        },
        else => {},
    }
    return out.toOwnedSlice(alloc);
}

/// Replace the package-managed part of a resource path list.
///
/// The paths the user wrote by hand stay; the paths that belong to an
/// installed package are replaced by the ones that are on.
pub fn writeResourcePaths(
    alloc: std.mem.Allocator,
    settings_path: []const u8,
    kind: []const u8,
    managed: []const []const u8,
    enabled: []const []const u8,
) !void {
    var tree = try readSettingsTree(alloc, settings_path);
    defer tree.deinit(alloc);
    const root = try tree.object();

    const existing = try readResourcePaths(alloc, settings_path, kind);
    defer freeStrings(alloc, existing);

    const tree_alloc = tree.treeAllocator();
    const resources = try resourcesObject(tree_alloc, root);
    var arr = std.json.Array.init(tree_alloc);
    for (existing) |p| {
        if (isManaged(managed, p)) continue;
        try arr.append(.{ .string = p });
    }
    for (enabled) |p| {
        try arr.append(.{ .string = p });
    }
    try resources.put(tree_alloc, kind, .{ .array = arr });

    try writeSettingsObject(alloc, settings_path, root);
}

fn isManaged(managed: []const []const u8, path: []const u8) bool {
    for (managed) |m| {
        if (std.mem.eql(u8, m, path)) return true;
    }
    return false;
}

fn freeStrings(alloc: std.mem.Allocator, list: []const []const u8) void {
    for (list) |s| alloc.free(s);
    alloc.free(list);
}

fn resourcesObject(alloc: std.mem.Allocator, root: *std.json.ObjectMap) !*std.json.ObjectMap {
    if (root.getPtr("resources")) |res| {
        switch (res.*) {
            .object => {},
            else => {
                res.* = .{ .object = try newObjectMap(alloc) };
            },
        }
        return &res.object;
    }
    try root.put(alloc, "resources", .{ .object = try newObjectMap(alloc) });
    return &root.getPtr("resources").?.object;
}

fn writeSettingsObject(
    alloc: std.mem.Allocator,
    settings_path: []const u8,
    root: *const std.json.ObjectMap,
) !void {
    const value: std.json.Value = .{ .object = root.* };
    const text = std.json.Stringify.valueAlloc(alloc, value, .{ .whitespace = .indent_2 }) catch {
        return error.OutOfMemory;
    };
    defer alloc.free(text);
    try writeFileAtomic(settings_path, text);
}

/// Set a list of strings in the `resources` block of a settings file.
fn setResourceList(
    alloc: std.mem.Allocator,
    root: *std.json.ObjectMap,
    key: []const u8,
    values: []const []const u8,
) !void {
    const res = try resourcesObject(alloc, root);
    var arr = std.json.Array.init(alloc);
    for (values) |v| try arr.append(.{ .string = v });
    try res.put(alloc, key, .{ .array = arr });
}

/// Add paths to a list in the `resources` block. A path that is already
/// there is not added twice.
fn addResourceList(
    alloc: std.mem.Allocator,
    root: *std.json.ObjectMap,
    key: []const u8,
    values: []const []const u8,
) !void {
    const res = try resourcesObject(alloc, root);
    var arr = std.json.Array.init(alloc);
    if (res.get(key)) |v| {
        switch (v) {
            .array => |a| {
                for (a.items) |item| {
                    switch (item) {
                        .string => |s| try arr.append(.{ .string = s }),
                        else => {},
                    }
                }
            },
            else => {},
        }
    }
    for (values) |v| {
        var seen = false;
        for (arr.items) |item| {
            switch (item) {
                .string => |s| {
                    if (std.mem.eql(u8, s, v)) seen = true;
                },
                else => {},
            }
        }
        if (!seen) try arr.append(.{ .string = v });
    }
    try res.put(alloc, key, .{ .array = arr });
}

/// Take paths off a list in the `resources` block.
fn removeResourceList(
    alloc: std.mem.Allocator,
    root: *std.json.ObjectMap,
    key: []const u8,
    values: []const []const u8,
) !void {
    const res = try resourcesObject(alloc, root);
    var arr = std.json.Array.init(alloc);
    if (res.get(key)) |v| {
        switch (v) {
            .array => |a| {
                for (a.items) |item| {
                    switch (item) {
                        .string => |s| {
                            var drop = false;
                            for (values) |value| {
                                if (std.mem.eql(u8, s, value)) drop = true;
                            }
                            if (!drop) try arr.append(.{ .string = s });
                        },
                        else => {},
                    }
                }
            },
            else => {},
        }
    }
    try res.put(alloc, key, .{ .array = arr });
}

// ── Files ─────────────────────────────────────────────────────────────────

fn readFileMaybe(alloc: std.mem.Allocator, path: []const u8) ![]u8 {
    var file = std.Io.Dir.openFileAbsolute(iog.get(), path, .{}) catch |err| switch (err) {
        error.FileNotFound, error.NotDir => return error.FileNotFound,
        else => return err,
    };
    defer file.close(iog.get());
    return iog.readFileAllocHandle(alloc, file, max_settings_bytes);
}

/// The biggest settings file pz reads.
const max_settings_bytes: usize = 16 * 1024 * 1024;

/// Create a directory and every parent it needs.
fn makeDirPath(absolute_path: []const u8) !void {
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    if (absolute_path.len >= buf.len) return error.NameTooLong;
    @memcpy(buf[0..absolute_path.len], absolute_path);

    // A Windows path may carry the extended-length prefix `\\?\`. The prefix
    // is not a directory of its own, so the walk starts after it.
    var start: usize = 0;
    var prefix_len: usize = 0;
    if (absolute_path.len >= 4 and
        (std.mem.startsWith(u8, absolute_path, "\\\\?\\") or std.mem.startsWith(u8, absolute_path, "//?/")))
    {
        start = 4;
        prefix_len = 4;
    }

    // The parents are made from the deepest one up, so every level exists
    // by the time the last one is made.
    var end: usize = absolute_path.len;
    while (end > start + 1) {
        var i = end;
        while (i > start) : (i -= 1) {
            const ch = buf[i - 1];
            if (ch == '/' or ch == '\\') break;
        }
        if (i <= start) break;
        const dir_path = buf[0 .. i - 1];
        if (dir_path.len <= prefix_len) break;
        // A drive root ("C:") is not a directory that can be made, and
        // nothing that is not absolute can be made either.
        if (dir_path.len == 2 and dir_path[1] == ':') break;
        if (!std.fs.path.isAbsolute(dir_path)) break;
        try createDirLenient(dir_path);
        end = i - 1;
    }
    try createDirLenient(absolute_path);
}

/// Create one directory. A directory that is already there is not an error.
fn createDirLenient(absolute_path: []const u8) !void {
    std.Io.Dir.createDirAbsolute(iog.get(), absolute_path, .default_dir) catch |err| switch (err) {
        error.PathAlreadyExists => {},
        else => return err,
    };
}

/// Delete a directory tree by absolute path. A tree that is not there is
/// not an error: the caller wanted it gone.
fn deleteTree(absolute_path: []const u8) void {
    const dir_path = std.fs.path.dirname(absolute_path) orelse return;
    const base = std.fs.path.basename(absolute_path);
    var dir = std.Io.Dir.openDirAbsolute(iog.get(), dir_path, .{}) catch return;
    defer dir.close(iog.get());
    dir.deleteTree(iog.get(), base) catch {};
}

/// Write a file through a temporary name, so a reader never sees half a
/// file and a failure leaves the old one whole.
fn writeFileAtomic(path: []const u8, data: []const u8) !void {
    const dir_path = std.fs.path.dirname(path) orelse ".";
    const base = std.fs.path.basename(path);
    try makeDirPath(dir_path);
    var dir = try std.Io.Dir.openDirAbsolute(iog.get(), dir_path, .{});
    defer dir.close(iog.get());
    const tmp = try std.fmt.allocPrint(std.heap.page_allocator, "{s}.pz-tmp", .{base});
    defer std.heap.page_allocator.free(tmp);
    dir.writeFile(iog.get(), .{ .sub_path = tmp, .data = data }) catch |err| switch (err) {
        error.FileNotFound => {
            try dir.createDirPath(iog.get(), ".");
            try dir.writeFile(iog.get(), .{ .sub_path = tmp, .data = data });
        },
        else => return err,
    };
    try dir.rename(tmp, dir, base, iog.get());
}

// ── Manifest I/O ──────────────────────────────────────────────────────────

pub fn readManifest(alloc: std.mem.Allocator, manifest_path: []const u8) !Manifest {
    const data = readFileMaybe(alloc, manifest_path) catch |err| switch (err) {
        error.FileNotFound => return .{ .entries = &.{} },
        else => return err,
    };
    defer alloc.free(data);
    var parsed = std.json.parseFromSlice(std.json.Value, alloc, data, .{}) catch {
        return error.SettingsUnreadable;
    };
    defer parsed.deinit();

    var entries = std.ArrayList(ManifestEntry).empty;
    errdefer {
        for (entries.items) |e| {
            alloc.free(e.source);
            if (e.installed_path) |p| alloc.free(p);
        }
        entries.deinit(alloc);
    }
    switch (parsed.value) {
        .object => |obj| {
            if (obj.get("packages")) |v| {
                switch (v) {
                    .array => |arr| {
                        for (arr.items) |item| {
                            switch (item) {
                                .object => |o| {
                                    const src = switch (o.get("source") orelse std.json.Value{ .string = "" }) {
                                        .string => |s| s,
                                        else => continue,
                                    };
                                    var installed: ?[]const u8 = null;
                                    if (o.get("installedPath")) |ip| {
                                        switch (ip) {
                                            .string => |s| installed = try alloc.dupe(u8, s),
                                            else => {},
                                        }
                                    }
                                    var filtered = false;
                                    if (o.get("filtered")) |f| {
                                        switch (f) {
                                            .bool => |b| filtered = b,
                                            else => {},
                                        }
                                    }
                                    try entries.append(alloc, .{
                                        .source = try alloc.dupe(u8, src),
                                        .installed_path = installed,
                                        .filtered = filtered,
                                    });
                                },
                                else => {},
                            }
                        }
                    },
                    else => {},
                }
            }
        },
        else => {},
    }
    return .{ .entries = try entries.toOwnedSlice(alloc) };
}

pub fn writeManifest(alloc: std.mem.Allocator, manifest_path: []const u8, manifest: Manifest) !void {
    // The tree is built in an arena of its own: it is only ever written
    // out, and the arena takes it away again.
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    const a = arena.allocator();
    var arr = std.json.Array.init(a);
    for (manifest.entries) |e| {
        var obj = try newObjectMap(a);
        try obj.put(a, "source", .{ .string = e.source });
        if (e.installed_path) |p| try obj.put(a, "installedPath", .{ .string = p });
        if (e.filtered) try obj.put(a, "filtered", .{ .bool = true });
        try arr.append(.{ .object = obj });
    }
    var root = try newObjectMap(a);
    try root.put(a, "packages", .{ .array = arr });
    const value: std.json.Value = .{ .object = root };
    const text = std.json.Stringify.valueAlloc(alloc, value, .{ .whitespace = .indent_2 }) catch {
        return error.OutOfMemory;
    };
    defer alloc.free(text);
    try writeFileAtomic(manifest_path, text);
}


// ── The commands ──────────────────────────────────────────────────────────

/// The usage of a package command, in pi's wording.
pub fn usageText(alloc: std.mem.Allocator, cmd: Args.PackageCmd) ![]u8 {
    return switch (cmd) {
        .install => try std.fmt.allocPrint(alloc,
            \\Usage:
            \\  pz install <source> [-l] [--approve|--no-approve]
            \\
            \\Install a package and add it to the settings.
            \\
            \\Options:
            \\  -l, --local       Install project-locally (.pz/settings.json)
            \\  -a, --approve     Trust project-local files for this command
            \\  -na, --no-approve Ignore project-local files for this command
            \\
            \\Examples:
            \\  pz install ./my-skills
            \\  pz install https://example.com/pkg.tar
            \\
            \\A package is a directory of skills, prompt templates and themes.
            \\pz never runs anything from a package. A npm: or a git: source is
            \\refused: pz has neither an npm client nor git.
            \\
        , .{}),
        .remove => try std.fmt.allocPrint(alloc,
            \\Usage:
            \\  pz remove <source> [-l] [--approve|--no-approve]
            \\
            \\Remove a package and its source from the settings.
            \\Alias: pz uninstall <source> [-l]
            \\
            \\Options:
            \\  -l, --local       Remove from project settings (.pz/settings.json)
            \\  -a, --approve     Trust project-local files for this command
            \\  -na, --no-approve Ignore project-local files for this command
            \\
        , .{}),
        .update => try std.fmt.allocPrint(alloc,
            \\Usage:
            \\  pz update [source|self|pi] [--self|--extensions|--models|--all] [--extension <source>] [--approve|--no-approve] [--force]
            \\
            \\Update pz, installed packages, or the model catalogs.
            \\
            \\Options:
            \\  --self                  Update pz only (default when no target is given)
            \\  --extensions            Update installed packages only
            \\  --models                Refresh the model catalogs only
            \\  --all                   Update pz and the installed packages
            \\  --extension <source>    Update one package only
            \\  -a, --approve           Trust project-local files for this command
            \\  -na, --no-approve       Ignore project-local files for this command
            \\  --force                 Force the update
            \\
            \\Short forms:
            \\  pz update                Update pz only
            \\  pz update --all          Update pz and every package
            \\  pz update --models       Refresh the model catalogs only
            \\  pz update <source>       Update one package
            \\  pz update pi             Update pz only (self works as an alias)
            \\
        , .{}),
        .list => try std.fmt.allocPrint(alloc,
            \\Usage:
            \\  pz list [--approve|--no-approve]
            \\
            \\List installed packages from the user and the project settings.
            \\
            \\Options:
            \\  -a, --approve      Trust project-local files for this command
            \\  -na, --no-approve  Ignore project-local files for this command
            \\
        , .{}),
        .config => try std.fmt.allocPrint(alloc,
            \\Usage:
            \\  pz config [-l] [--approve|--no-approve]
            \\
            \\Open the resource configuration screen to enable or disable the
            \\resources the installed packages contribute.
            \\Without -l, the global settings are edited (~/.pz/settings.json).
            \\
            \\Options:
            \\  -l, --local       Edit the project settings (.pz/settings.json)
            \\  -a, --approve     Trust project-local files for this command
            \\  -na, --no-approve Ignore project-local files for this command
            \\
            \\This is not the --config flag: --config names a config file.
            \\
        , .{}),
    };
}

/// The reason a package command failed, in a sentence the user can act on.
pub fn failureText(alloc: std.mem.Allocator, err: anyerror) ![]u8 {
    const msg = switch (err) {
        error.UnsupportedSource => "error: pz cannot install a npm: or a git: source; it has no npm client and no git. Use a local directory or an https archive.\n",
        error.SourceNotFound => "error: the source is not there.\n",
        error.NotADirectory => "error: the source is not a directory.\n",
        error.NotInstalled => "error: no matching package found.\n",
        error.MissingSource => "error: missing source.\n",
        error.OfflineRefused => "error: offline: the package commands are off; they fetch over the network.\n",
        error.FetchFailed => "error: the package could not be fetched.\n",
        error.HttpStatus => "error: the server did not answer with the package.\n",
        error.Timeout => "error: the package fetch timed out.\n",
        error.ArchiveInvalid => "error: the archive is not a tar pz can read.\n",
        error.UnsafeArchivePath => "error: the archive holds a path that would escape the store.\n",
        error.ArchiveTooLarge => "error: the archive is bigger than pz will unpack.\n",
        error.SettingsNotAnObject => "error: the settings file is not a JSON object.\n",
        error.SettingsUnreadable => "error: the settings file does not parse.\n",
        else => "error: the package command failed.\n",
    };
    return try alloc.dupe(u8, msg);
}

/// Run a package command and return the text it prints.
pub fn runCommand(
    alloc: std.mem.Allocator,
    env: Env,
    cmd: Args.PackageCmd,
    opts: Args.PackageOpts,
    offline: bool,
) ![]u8 {
    const scope: Scope = if (opts.local) .project else .user;
    switch (cmd) {
        .install => {
            const source = opts.source orelse return error.MissingSource;
            const result = try install(alloc, env, .{
                .source = source,
                .scope = scope,
                .offline = offline,
            });
            return try std.fmt.allocPrint(alloc, "Installed {s}\n", .{result.source});
        },
        .remove => {
            const source = opts.source orelse return error.MissingSource;
            const removed = try remove(alloc, env, .{ .source = source, .scope = scope });
            if (!removed) return error.NotInstalled;
            return try std.fmt.allocPrint(alloc, "Removed {s}\n", .{source});
        },
        .list => {
            const records = try listRecords(alloc, env);
            defer freeRecords(alloc, records);
            return try listText(alloc, records);
        },
        .config => {
            try runConfigScreen(alloc, env, scope);
            return try alloc.dupe(u8, "");
        },
        .update => {
            // The self update is a `Command`, so it is the caller that runs
            // it. A package update is the whole of what is left here.
            const result = try updatePackages(alloc, env, .{
                .source = opts.source,
                .scope = scope,
                .offline = offline,
            });
            return try std.fmt.allocPrint(alloc, "Updated {d} package(s)\n", .{result.updated});
        },
    }
}

/// The resource paths of one kind, as a list of strings.
const ResourcePaths = struct {
    skills: [][]const u8 = &.{},
    prompts: [][]const u8 = &.{},
    themes: [][]const u8 = &.{},

    fn deinit(self: *ResourcePaths, alloc: std.mem.Allocator) void {
        freeStrings(alloc, self.skills);
        freeStrings(alloc, self.prompts);
        freeStrings(alloc, self.themes);
        self.* = undefined;
    }
};

/// The resource paths a package contributes.
///
/// A package is a directory of resources: a `skills` directory whose
/// subdirectories are skills, a `prompts` directory of prompt templates and
/// a `themes` directory of themes. A package that holds none of them
/// contributes none.
fn packageResourcePaths(alloc: std.mem.Allocator, package_path: []const u8) !ResourcePaths {
    var skills = std.ArrayList([]const u8).empty;
    errdefer {
        for (skills.items) |p| alloc.free(p);
        skills.deinit(alloc);
    }
    var prompts = std.ArrayList([]const u8).empty;
    errdefer {
        for (prompts.items) |p| alloc.free(p);
        prompts.deinit(alloc);
    }
    var themes = std.ArrayList([]const u8).empty;
    errdefer {
        for (themes.items) |p| alloc.free(p);
        themes.deinit(alloc);
    }

    const kinds = [_]ResourceKind{ .skill, .prompt, .theme };
    for (kinds) |kind| {
        const dir_path = try std.fs.path.join(alloc, &.{ package_path, kind.label() });
        defer alloc.free(dir_path);
        var dir = std.Io.Dir.openDirAbsolute(iog.get(), dir_path, .{ .iterate = true }) catch continue;
        defer dir.close(iog.get());

        var it = dir.iterate();
        while (it.next(iog.get()) catch null) |entry| {
            // A skill is a directory; a prompt template and a theme are a
            // file.
            if (kind == .skill) {
                if (entry.kind != .directory) continue;
            } else if (entry.kind != .file) continue;
            const full = try std.fs.path.join(alloc, &.{ dir_path, entry.name });
            switch (kind) {
                .skill => try skills.append(alloc, full),
                .prompt => try prompts.append(alloc, full),
                .theme => try themes.append(alloc, full),
            }
        }
    }

    return .{
        .skills = try skills.toOwnedSlice(alloc),
        .prompts = try prompts.toOwnedSlice(alloc),
        .themes = try themes.toOwnedSlice(alloc),
    };
}

/// The skill paths the installed packages contribute.
///
/// A path is contributed when the settings list it: the configuration
/// screen is what takes a path off that list, and a path that is not on the
/// list is not loaded.
pub fn enabledSkillPaths(alloc: std.mem.Allocator, home: ?[]const u8) ![][]const u8 {
    const env = Env{ .home = home };
    const resources = try packageResources(alloc, env);
    defer freeResources(alloc, resources);
    if (resources.len == 0) return try alloc.alloc([]const u8, 0);

    var out = std.ArrayList([]const u8).empty;
    errdefer {
        for (out.items) |p| alloc.free(p);
        out.deinit(alloc);
    }
    for (resources) |r| {
        if (r.kind != .skill) continue;
        if (!try skillPathIsOn(alloc, env, r.path)) continue;
        try out.append(alloc, try alloc.dupe(u8, r.path));
    }
    return out.toOwnedSlice(alloc);
}

fn skillPathIsOn(alloc: std.mem.Allocator, env: Env, path: []const u8) !bool {
    for ([_]Scope{ .user, .project }) |scope| {
        const settings_path = (try settingsPathAlloc(alloc, scope, env)) orelse continue;
        defer alloc.free(settings_path);
        const paths = try readResourcePaths(alloc, settings_path, "skills");
        defer freeStrings(alloc, paths);
        for (paths) |p| {
            if (std.mem.eql(u8, p, path)) return true;
        }
    }
    return false;
}

/// Free a list of strings this file owns.
pub fn freePaths(alloc: std.mem.Allocator, paths: []const []const u8) void {
    freeStrings(alloc, paths);
}

// ── Listing ───────────────────────────────────────────────────────────────

/// Every installed package: the user scope first, then the project scope.
pub fn listRecords(alloc: std.mem.Allocator, env: Env) ![]Record {
    var out = std.ArrayList(Record).empty;
    errdefer {
        for (out.items) |*r| r.deinit(alloc);
        out.deinit(alloc);
    }
    for ([_]Scope{ .user, .project }) |scope| {
        const settings_path = (try settingsPathAlloc(alloc, scope, env)) orelse continue;
        defer alloc.free(settings_path);
        const manifest_path = (try manifestPathAlloc(alloc, scope, env)) orelse continue;
        defer alloc.free(manifest_path);

        const sources = try readPackageSources(alloc, settings_path);
        defer freeStrings(alloc, sources);
        if (sources.len == 0) continue;

        var manifest = try readManifest(alloc, manifest_path);
        defer manifest.deinit(alloc);

        for (sources) |src| {
            var record = Record{
                .source = try alloc.dupe(u8, src),
                .installed_path = null,
                .filtered = false,
                .scope = scope,
            };
            errdefer record.deinit(alloc);
            if (manifest.find(src)) |entry| {
                if (entry.installed_path) |p| record.installed_path = try alloc.dupe(u8, p);
                record.filtered = entry.filtered;
            } else {
                // A package that is configured but was never installed on this
                // machine has no path. That is not an error: the settings file
                // may name a package another machine has.
                if (try deriveInstalledPath(alloc, scope, env, src)) |p| {
                    record.installed_path = p;
                }
            }
            try out.append(alloc, record);
        }
    }
    return out.toOwnedSlice(alloc);
}

/// Where a source lives, when the manifest does not say.
fn deriveInstalledPath(
    alloc: std.mem.Allocator,
    scope: Scope,
    env: Env,
    source: []const u8,
) !?[]u8 {
    const src = Source{ .raw = source, .kind = Source.classify(source) };
    switch (src.kind) {
        .local => {
            const abs = resolveLocalPath(alloc, source) catch return null;
            defer alloc.free(abs);
            return try alloc.dupe(u8, abs);
        },
        .http => {
            const root = (try storeRootAlloc(alloc, scope, env)) orelse return null;
            defer alloc.free(root);
            const slug = try src.slugAlloc(alloc);
            defer alloc.free(slug);
            return try std.fs.path.join(alloc, &.{ root, slug });
        },
        else => return null,
    }
}

/// The `pz list` text, in pi's shape: a group per scope, the source indented
/// by two spaces, the installed path by four.
pub fn listText(alloc: std.mem.Allocator, records: []const Record) ![]u8 {
    if (records.len == 0) return try alloc.dupe(u8, "No packages installed.\n");
    var out: std.Io.Writer.Allocating = .init(alloc);
    errdefer out.deinit();
    const w = &out.writer;

    var wrote_group = false;
    for ([_]Scope{ .user, .project }) |scope| {
        var wrote_any = false;
        for (records) |r| {
            if (r.scope != scope) continue;
            if (!wrote_any) {
                if (wrote_group) try w.writeByte('\n');
                try w.writeAll(scope.label());
                try w.writeByte('\n');
                wrote_group = true;
                wrote_any = true;
            }
            if (r.filtered) {
                try w.print("  {s} (filtered)\n", .{r.source});
            } else {
                try w.print("  {s}\n", .{r.source});
            }
            if (r.installed_path) |p| try w.print("    {s}\n", .{p});
        }
    }
    return out.toOwnedSlice();
}

// ── Installing ────────────────────────────────────────────────────────────

pub const InstallOptions = struct {
    source: []const u8,
    scope: Scope = .user,
    offline: bool = false,
};

pub const InstallResult = struct {
    source: []const u8,
    installed_path: []const u8,
    scope: Scope,
};

/// Install a package and record it in the settings of the scope.
///
/// A package that cannot be fetched, unpacked or recorded leaves the store
/// exactly as it was.
pub fn install(
    alloc: std.mem.Allocator,
    env: Env,
    opts: InstallOptions,
) !InstallResult {
    const src = Source{ .raw = opts.source, .kind = Source.classify(opts.source) };
    switch (src.kind) {
        .npm, .git => return error.UnsupportedSource,
        .local, .http => {},
    }

    const settings_path = (try settingsPathAlloc(alloc, opts.scope, env)) orelse {
        return error.SourceNotFound;
    };
    defer alloc.free(settings_path);
    const manifest_path = (try manifestPathAlloc(alloc, opts.scope, env)) orelse {
        return error.SourceNotFound;
    };
    defer alloc.free(manifest_path);

    var installed_path: []const u8 = undefined;
    var fetched = false;
    switch (src.kind) {
        .local => {
            const abs = try resolveLocalPath(alloc, opts.source);
            defer alloc.free(abs);
            // A package is a directory of resources. A path that is not
            // there, or that is a file, is refused.
            var dir = std.Io.Dir.openDirAbsolute(iog.get(), abs, .{}) catch |err| switch (err) {
                error.FileNotFound, error.NotDir => return error.SourceNotFound,
                else => return err,
            };
            dir.close(iog.get());
            installed_path = try alloc.dupe(u8, abs);
        },
        .http => {
            if (opts.offline) return error.OfflineRefused;
            const root = (try storeRootAlloc(alloc, opts.scope, env)) orelse {
                return error.SourceNotFound;
            };
            defer alloc.free(root);
            installed_path = try fetchAndUnpack(alloc, src, root);
            fetched = true;
        },
        else => unreachable,
    }
    defer if (fetched) alloc.free(installed_path);

    // The manifest is written first: it is the store's own record. The
    // settings write is the portable record, and a failure there undoes the
    // manifest so the two never disagree.
    var manifest = try readManifest(alloc, manifest_path);
    defer manifest.deinit(alloc);
    const old_manifest = manifest;

    var entries = std.ArrayList(ManifestEntry).empty;
    defer {
        for (entries.items) |e| {
            alloc.free(e.source);
            if (e.installed_path) |p| alloc.free(p);
        }
        entries.deinit(alloc);
    }
    for (old_manifest.entries) |e| {
        try entries.append(alloc, .{
            .source = try alloc.dupe(u8, e.source),
            .installed_path = if (e.installed_path) |p| try alloc.dupe(u8, p) else null,
            .filtered = e.filtered,
        });
    }
    // The source is recorded once: a second install replaces the first.
    var replaced = false;
    for (entries.items) |*e| {
        if (std.mem.eql(u8, e.source, opts.source)) {
            alloc.free(e.source);
            if (e.installed_path) |p| alloc.free(p);
            e.source = try alloc.dupe(u8, opts.source);
            e.installed_path = try alloc.dupe(u8, installed_path);
            replaced = true;
            break;
        }
    }
    if (!replaced) {
        try entries.append(alloc, .{
            .source = try alloc.dupe(u8, opts.source),
            .installed_path = try alloc.dupe(u8, installed_path),
            .filtered = false,
        });
    }
    var new_manifest = Manifest{ .entries = try entries.toOwnedSlice(alloc) };
    defer new_manifest.deinit(alloc);
    try writeManifest(alloc, manifest_path, new_manifest);

    const sources = try readPackageSources(alloc, settings_path);
    defer freeStrings(alloc, sources);
    var list = std.ArrayList([]const u8).empty;
    defer {
        for (list.items) |s| alloc.free(s);
        list.deinit(alloc);
    }
    var found = false;
    for (sources) |s| {
        // The source stays on the list: installing it again refreshes it,
        // it does not take it away.
        if (std.mem.eql(u8, s, opts.source)) found = true;
        try list.append(alloc, try alloc.dupe(u8, s));
    }
    if (!found) try list.append(alloc, try alloc.dupe(u8, opts.source));

    // The settings record: the source, and the resources the package
    // contributes. The resources are switched on, so they are listed; the
    // configuration screen is what takes a path off that list.
    var resource_paths = try packageResourcePaths(alloc, installed_path);
    defer resource_paths.deinit(alloc);

    var settings_tree = try readSettingsTree(alloc, settings_path);
    defer settings_tree.deinit(alloc);
    const settings_root = try settings_tree.object();
    const tree_alloc = settings_tree.treeAllocator();
    try setResourceList(tree_alloc, settings_root, "packages", list.items);
    try addResourceList(tree_alloc, settings_root, "skills", resource_paths.skills);
    try addResourceList(tree_alloc, settings_root, "prompts", resource_paths.prompts);
    try addResourceList(tree_alloc, settings_root, "themes", resource_paths.themes);
    writeSettingsObject(alloc, settings_path, settings_root) catch |err| {
        // The settings write failed: put the manifest back the way it was.
        writeManifest(alloc, manifest_path, old_manifest) catch {};
        return err;
    };

    return .{
        .source = opts.source,
        .installed_path = installed_path,
        .scope = opts.scope,
    };
}

/// Resolve a local source to an absolute path. A relative path resolves
/// against the working directory.
pub fn resolveLocalPath(alloc: std.mem.Allocator, source: []const u8) ![]u8 {
    var owned: ?[]u8 = null;
    defer if (owned) |o| alloc.free(o);
    var path = source;
    if (!std.fs.path.isAbsolute(path)) {
        const cwd = try cwdAlloc(alloc, .{ .cwd = null });
        defer alloc.free(cwd);
        owned = try std.fs.path.join(alloc, &.{ cwd, source });
        path = owned.?;
    }
    var buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const n = std.Io.Dir.realPathFileAbsolute(iog.get(), path, &buf) catch |err| switch (err) {
        // A path that is not there is left as it is: the caller checks it.
        error.FileNotFound => return alloc.dupe(u8, path),
        else => return err,
    };
    return alloc.dupe(u8, buf[0..n]);
}

// ── Removing ──────────────────────────────────────────────────────────────

pub const RemoveOptions = struct {
    source: []const u8,
    scope: Scope = .user,
};

/// Remove a package from the settings of the scope and delete what the store
/// holds for it. Returns false when the source was not installed.
pub fn remove(alloc: std.mem.Allocator, env: Env, opts: RemoveOptions) !bool {
    const settings_path = (try settingsPathAlloc(alloc, opts.scope, env)) orelse return false;
    defer alloc.free(settings_path);
    const manifest_path = (try manifestPathAlloc(alloc, opts.scope, env)) orelse return false;
    defer alloc.free(manifest_path);

    const sources = try readPackageSources(alloc, settings_path);
    defer freeStrings(alloc, sources);

    var list = std.ArrayList([]const u8).empty;
    defer {
        for (list.items) |s| alloc.free(s);
        list.deinit(alloc);
    }
    var found = false;
    for (sources) |s| {
        if (std.mem.eql(u8, s, opts.source)) {
            found = true;
            continue;
        }
        try list.append(alloc, try alloc.dupe(u8, s));
    }
    if (!found) return false;

    var manifest = try readManifest(alloc, manifest_path);
    defer manifest.deinit(alloc);

    // The path the store holds for the package, if it is one pz unpacked.
    var stored: ?[]const u8 = null;
    if (manifest.find(opts.source)) |entry| {
        if (entry.installed_path) |p| stored = p;
    }

    var entries = std.ArrayList(ManifestEntry).empty;
    defer {
        for (entries.items) |e| {
            alloc.free(e.source);
            if (e.installed_path) |p| alloc.free(p);
        }
        entries.deinit(alloc);
    }
    for (manifest.entries) |e| {
        if (std.mem.eql(u8, e.source, opts.source)) continue;
        try entries.append(alloc, .{
            .source = try alloc.dupe(u8, e.source),
            .installed_path = if (e.installed_path) |p| try alloc.dupe(u8, p) else null,
            .filtered = e.filtered,
        });
    }
    var new_manifest = Manifest{ .entries = try entries.toOwnedSlice(alloc) };
    defer new_manifest.deinit(alloc);

    // The resources the package contributed go with it.
    var settings_tree = try readSettingsTree(alloc, settings_path);
    defer settings_tree.deinit(alloc);
    const settings_root = try settings_tree.object();
    const tree_alloc = settings_tree.treeAllocator();
    try setResourceList(tree_alloc, settings_root, "packages", list.items);
    if (stored) |path| {
        var resource_paths = try packageResourcePaths(alloc, path);
        defer resource_paths.deinit(alloc);
        try removeResourceList(tree_alloc, settings_root, "skills", resource_paths.skills);
        try removeResourceList(tree_alloc, settings_root, "prompts", resource_paths.prompts);
        try removeResourceList(tree_alloc, settings_root, "themes", resource_paths.themes);
    }
    try writeSettingsObject(alloc, settings_path, settings_root);
    try writeManifest(alloc, manifest_path, new_manifest);

    // A package pz unpacked lives in the store and goes with it. A local
    // directory belongs to the user and stays.
    if (stored) |path| {
        const root = (try storeRootAlloc(alloc, opts.scope, env)) orelse return true;
        defer alloc.free(root);
        if (isUnder(root, path)) {
            deleteTree(path);
        }
    }
    return true;
}

/// True when `path` is inside `root`.
fn isUnder(root: []const u8, path: []const u8) bool {
    if (!std.mem.startsWith(u8, path, root)) return false;
    if (path.len == root.len) return true;
    const sep = root[root.len - 1];
    return path[root.len] == sep or sep == '/' or sep == '\\';
}

// ── Updating ──────────────────────────────────────────────────────────────

pub const UpdateOptions = struct {
    /// The package to update. Null updates every installed package.
    source: ?[]const u8 = null,
    scope: Scope = .user,
    offline: bool = false,
};

pub const UpdateResult = struct {
    updated: usize = 0,
    failed: usize = 0,
};

/// Update the installed packages: a local package is re-resolved, a fetched
/// package is fetched again.
pub fn updatePackages(
    alloc: std.mem.Allocator,
    env: Env,
    opts: UpdateOptions,
) !UpdateResult {
    if (opts.offline) return error.OfflineRefused;
    const settings_path = (try settingsPathAlloc(alloc, opts.scope, env)) orelse {
        return .{};
    };
    defer alloc.free(settings_path);
    const sources = try readPackageSources(alloc, settings_path);
    defer freeStrings(alloc, sources);

    var result = UpdateResult{};
    for (sources) |src| {
        if (opts.source) |want| {
            if (!std.mem.eql(u8, src, want)) continue;
        }
        _ = install(alloc, env, .{ .source = src, .scope = opts.scope, .offline = false }) catch {
            result.failed += 1;
            continue;
        };
        result.updated += 1;
    }
    return result;
}

// ── The model catalog ─────────────────────────────────────────────────────

/// Where the model catalog comes from when nothing else is configured.
pub const default_catalog_url = "https://api.github.com/repos/jolionlands/pzz/releases/latest";
/// The asset of the release that holds the catalog.
pub const catalog_asset_name = "models-catalog.json";
/// The file the refreshed catalog is written to.
pub const catalog_file_name = "models-store.json";
/// How long a catalog fetch may take.
pub const catalog_timeout_ms: u64 = 15_000;

/// The catalog of models, as it is written to disk.
pub const Catalog = struct {
    models: []CatalogModel = &.{},

    pub const CatalogModel = struct {
        provider: []const u8,
        id: []const u8,
    };

    pub fn deinit(self: *Catalog, alloc: std.mem.Allocator) void {
        for (self.models) |m| {
            alloc.free(m.provider);
            alloc.free(m.id);
        }
        alloc.free(self.models);
        self.models = &.{};
    }
};

pub fn catalogPathAlloc(alloc: std.mem.Allocator, env: Env) !?[]u8 {
    const home = env.home orelse return null;
    return try std.fs.path.join(alloc, &.{ home, ".pz", catalog_file_name });
}

/// Refresh the model catalog from the network.
///
/// The catalog source is the `PZ_MODEL_CATALOG_URL` environment variable
/// when it is set, and the pz release feed otherwise. The refresh is a
/// network operation: offline it is refused, and it carries a deadline.
pub fn refreshModelCatalog(alloc: std.mem.Allocator, env: Env, offline: bool) !Catalog {
    if (offline) return error.OfflineRefused;
    const path = (try catalogPathAlloc(alloc, env)) orelse return error.SourceNotFound;
    defer alloc.free(path);

    const maybe_url = catalogUrl(alloc);
    defer if (maybe_url) |u| alloc.free(u);
    const url = maybe_url orelse default_catalog_url;

    const body = try httpGet(alloc, url, "application/json", 4 * 1024 * 1024, catalog_timeout_ms);
    defer alloc.free(body);

    const text = if (std.mem.indexOf(u8, url, "releases/latest") != null)
        try catalogFromRelease(alloc, body)
    else
        try alloc.dupe(u8, body);
    defer alloc.free(text);

    const catalog = try parseCatalog(alloc, text);
    // The old catalog stays whole when the new one cannot be written.
    try writeFileAtomic(path, try catalogJson(alloc, catalog));
    return catalog;
}

fn catalogUrl(alloc: std.mem.Allocator) ?[]u8 {
    const raw = envz.getOwned(alloc, "PZ_MODEL_CATALOG_URL") catch return null;
    const value = raw orelse return null;
    if (value.len == 0) {
        alloc.free(value);
        return null;
    }
    return value;
}

/// The release feed names the catalog as an asset; the asset is fetched.
fn catalogFromRelease(alloc: std.mem.Allocator, body: []const u8) ![]u8 {
    var parsed = std.json.parseFromSlice(std.json.Value, alloc, body, .{}) catch {
        return error.ArchiveInvalid;
    };
    defer parsed.deinit();
    switch (parsed.value) {
        .object => |obj| {
            if (obj.get("assets")) |v| {
                switch (v) {
                    .array => |arr| {
                        for (arr.items) |item| {
                            switch (item) {
                                .object => |o| {
                                    const name = switch (o.get("name") orelse std.json.Value{ .string = "" }) {
                                        .string => |s| s,
                                        else => continue,
                                    };
                                    if (!std.mem.eql(u8, name, catalog_asset_name)) continue;
                                    const url = switch (o.get("browser_download_url") orelse std.json.Value{ .string = "" }) {
                                        .string => |s| s,
                                        else => continue,
                                    };
                                    const asset = try httpGet(alloc, url, "application/json", 4 * 1024 * 1024, catalog_timeout_ms);
                                    return asset;
                                },
                                else => {},
                            }
                        }
                    },
                    else => {},
                }
            }
        },
        else => {},
    }
    return error.FetchFailed;
}

fn parseCatalog(alloc: std.mem.Allocator, text: []const u8) !Catalog {
    var parsed = std.json.parseFromSlice(std.json.Value, alloc, text, .{}) catch {
        return error.ArchiveInvalid;
    };
    defer parsed.deinit();
    var models = std.ArrayList(Catalog.CatalogModel).empty;
    errdefer {
        for (models.items) |m| {
            alloc.free(m.provider);
            alloc.free(m.id);
        }
        models.deinit(alloc);
    }
    switch (parsed.value) {
        .object => |obj| {
            if (obj.get("models")) |v| {
                switch (v) {
                    .array => |arr| {
                        for (arr.items) |item| {
                            switch (item) {
                                .object => |o| {
                                    const id = switch (o.get("id") orelse std.json.Value{ .string = "" }) {
                                        .string => |s| s,
                                        else => continue,
                                    };
                                    const provider = switch (o.get("provider") orelse std.json.Value{ .string = "" }) {
                                        .string => |s| s,
                                        else => "",
                                    };
                                    try models.append(alloc, .{
                                        .provider = try alloc.dupe(u8, provider),
                                        .id = try alloc.dupe(u8, id),
                                    });
                                },
                                else => {},
                            }
                        }
                    },
                    else => {},
                }
            }
        },
        else => return error.ArchiveInvalid,
    }
    return .{ .models = try models.toOwnedSlice(alloc) };
}

fn catalogJson(alloc: std.mem.Allocator, catalog: Catalog) ![]u8 {
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    const a = arena.allocator();
    var arr = std.json.Array.init(a);
    for (catalog.models) |m| {
        var obj = try newObjectMap(a);
        try obj.put(a, "provider", .{ .string = m.provider });
        try obj.put(a, "id", .{ .string = m.id });
        try arr.append(.{ .object = obj });
    }
    var root = try newObjectMap(a);
    try root.put(a, "models", .{ .array = arr });
    const value: std.json.Value = .{ .object = root };
    return std.json.Stringify.valueAlloc(alloc, value, .{ .whitespace = .indent_2 }) catch {
        return error.OutOfMemory;
    };
}

// ── Fetching ──────────────────────────────────────────────────────────────

/// How big an archive may be.
pub const archive_limit: usize = 64 * 1024 * 1024;
/// How long a package fetch may take.
pub const fetch_timeout_ms: u64 = 30_000;

/// The result of a fetch, shared between the worker thread and the caller.
const FetchState = struct {
    done: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    err: ?anyerror = null,
    body: []const u8 = &.{},
    arena: ?*std.heap.ArenaAllocator = null,
};

fn fetchWorker(state: *FetchState, url: []const u8, accept: []const u8, limit: usize) void {
    const arena_ptr = std.heap.page_allocator.create(std.heap.ArenaAllocator) catch {
        state.err = error.OutOfMemory;
        state.done.store(true, .release);
        return;
    };
    arena_ptr.* = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    state.arena = arena_ptr;
    const body = httpGetInto(arena_ptr.allocator(), url, accept, limit) catch |err| {
        state.err = err;
        state.done.store(true, .release);
        return;
    };
    state.body = body;
    state.done.store(true, .release);
}

/// Fetch a URL over HTTP with a deadline.
///
/// The request runs on its own thread so a server that never answers cannot
/// hold the command forever. When the deadline passes the command gives up;
/// the thread finishes on its own and cleans up after itself.
pub fn httpGet(
    alloc: std.mem.Allocator,
    url: []const u8,
    accept: []const u8,
    limit: usize,
    timeout_ms: u64,
) ![]u8 {
    const state = std.heap.page_allocator.create(FetchState) catch return error.OutOfMemory;
    // The state is deliberately never freed: a thread that is still running
    // after a timeout writes into it.
    const thread = std.Thread.spawn(.{}, fetchWorker, .{ state, url, accept, limit }) catch {
        return error.FetchFailed;
    };

    var waited: u64 = 0;
    while (!state.done.load(.acquire)) {
        if (waited >= timeout_ms) {
            thread.detach();
            return error.Timeout;
        }
        iog.sleepNs(5 * std.time.ns_per_ms) catch {};
        waited += 5;
    }
    thread.join();

    if (state.err) |err| return err;
    const out = try alloc.dupe(u8, state.body);
    if (state.arena) |ar| {
        ar.deinit();
        std.heap.page_allocator.destroy(ar);
    }
    return out;
}

fn httpGetInto(
    alloc: std.mem.Allocator,
    url: []const u8,
    accept: []const u8,
    limit: usize,
) ![]u8 {
    const safe_url = try redactUrl(alloc, url);
    defer alloc.free(safe_url);

    var http = try app_tls.initRuntimeClient(alloc, null);
    defer http.deinit();
    var proxy_arena = std.heap.ArenaAllocator.init(alloc);
    defer proxy_arena.deinit();
    var env_map = try iog.environMap(proxy_arena.allocator());
    try http.initDefaultProxies(proxy_arena.allocator(), &env_map);

    const uri = try std.Uri.parse(safe_url);
    const headers = [_]std.http.Header{
        .{ .name = "User-Agent", .value = "pz" },
        .{ .name = "Accept", .value = accept },
    };
    var req = try http.request(.GET, uri, .{
        .extra_headers = &headers,
        .keep_alive = false,
        .redirect_behavior = @enumFromInt(3),
    });
    defer req.deinit();

    try req.sendBodiless();
    var redir_buf: [4096]u8 = undefined;
    var resp = try req.receiveHead(&redir_buf);
    if (resp.head.status != .ok) return error.HttpStatus;

    var transfer_buf: [16384]u8 = undefined;
    var decomp: std.http.Decompress = undefined;
    var decomp_buf: [std.compress.flate.max_window_len]u8 = undefined;
    const reader = resp.readerDecompressing(&transfer_buf, &decomp, &decomp_buf);
    return reader.allocRemaining(alloc, .limited(limit));
}

/// A URL with a credential in it must never reach a log or an error message.
/// The userinfo part of the URL is replaced with `***`.
pub fn redactUrl(alloc: std.mem.Allocator, url: []const u8) ![]u8 {
    const scheme_end = std.mem.indexOf(u8, url, "://") orelse return alloc.dupe(u8, url);
    const after = scheme_end + 3;
    const rest = url[after..];
    const authority_end = std.mem.indexOfAny(u8, rest, "/?#") orelse rest.len;
    const authority = rest[0..authority_end];
    const at = std.mem.lastIndexOfScalar(u8, authority, '@') orelse return alloc.dupe(u8, url);
    return try std.fmt.allocPrint(alloc, "{s}://***@{s}", .{ url[0..scheme_end], rest[at + 1 ..] });
}

// ── Unpacking ─────────────────────────────────────────────────────────────

/// Fetch an archive and unpack it into the store.
///
/// The archive is unpacked into a temporary directory that is renamed into
/// place only when the whole archive unpacked cleanly. A failure leaves the
/// store unchanged.
fn fetchAndUnpack(alloc: std.mem.Allocator, src: Source, store_root: []const u8) ![]u8 {
    const body = try httpGet(alloc, src.raw, "application/octet-stream", archive_limit, fetch_timeout_ms);
    defer alloc.free(body);

    const slug = try src.slugAlloc(alloc);
    defer alloc.free(slug);

    try makeDirPath(store_root);
    const staging = try std.fmt.allocPrint(alloc, "{s}{c}.staging", .{ store_root, std.fs.path.sep });
    defer alloc.free(staging);
    deleteTree(staging);
    try makeDirPath(staging);
    errdefer deleteTree(staging);

    try unpackTar(alloc, body, staging);

    const final_path = try std.fs.path.join(alloc, &.{ store_root, slug });
    defer alloc.free(final_path);
    // The old package of the same name goes first: the rename needs a free
    // name on Windows.
    deleteTree(final_path);
    try std.Io.Dir.renameAbsolute(staging, final_path, iog.get());
    return final_path;
}

/// Unpack a tar archive into a directory.
///
/// A path that would leave the directory is refused: an archive is data, and
/// data does not get to write outside the store.
pub fn unpackTar(alloc: std.mem.Allocator, body: []const u8, dest: []const u8) !void {
    const data = if (isGzip(body)) try gunzipAlloc(alloc, body, archive_limit) else try alloc.dupe(u8, body);
    defer alloc.free(data);

    var offset: usize = 0;
    var long_name: ?[]const u8 = null;
    var written: usize = 0;
    var entries: usize = 0;

    while (offset + 512 <= data.len) {
        const header = data[offset..][0..512];
        offset += 512;
        if (isZeroBlock(header)) break;

        const size = octalField(header[124..136]) catch return error.ArchiveInvalid;
        const typeflag = header[156];
        const name = long_name orelse blk: {
            const prefix = trimNul(header[345..500]);
            const base = trimNul(header[0..100]);
            if (prefix.len == 0) break :blk base;
            break :blk try std.fmt.allocPrint(alloc, "{s}/{s}", .{ prefix, base });
        };
        long_name = null;

        const body_len = std.math.cast(usize, size) orelse return error.ArchiveInvalid;
        if (offset + body_len > data.len) return error.ArchiveInvalid;

        switch (typeflag) {
            'L' => {
                // A GNU long name: the name of the next entry.
                const raw = data[offset..][0..body_len];
                long_name = try alloc.dupe(u8, trimNul(raw));
                offset += bodyLen(body_len);
                continue;
            },
            'x', 'g' => {
                // A pax header: skipped, the path it carries is not used.
                offset += bodyLen(body_len);
                continue;
            },
            else => {},
        }

        const content = data[offset..][0..body_len];
        offset += bodyLen(body_len);

        const rel = try safeRelativePath(alloc, name);
        defer alloc.free(rel);
        const target = try std.fs.path.join(alloc, &.{ dest, rel });
        defer alloc.free(target);

        switch (typeflag) {
            '5' => {
                try makeDirPath(target);
            },
            '0', 0, '7' => {
                if (std.fs.path.dirname(target)) |parent| {
                    try makeDirPath(parent);
                }
                try writeFileAtomic(target, content);
                written += content.len;
                if (written > archive_limit) return error.ArchiveTooLarge;
            },
            else => {
                // Links, devices and the rest are not resources. They are
                // skipped, not unpacked: pz never makes a link in the store.
            },
        }
        entries += 1;
        if (entries > 100_000) return error.ArchiveTooLarge;
    }
}

fn bodyLen(n: usize) usize {
    // A tar block is 512 bytes; the body is padded to one.
    const padded = (n + 511) / 512 * 512;
    return padded;
}

fn isZeroBlock(header: []const u8) bool {
    for (header) |b| {
        if (b != 0) return false;
    }
    return true;
}

fn trimNul(field: []const u8) []const u8 {
    const end = std.mem.indexOfScalar(u8, field, 0) orelse field.len;
    return field[0..end];
}

fn octalField(field: []const u8) !u64 {
    const text = trimNul(field);
    if (text.len == 0) return 0;
    var value: u64 = 0;
    for (text) |c| {
        if (c < '0' or c > '7') return error.ArchiveInvalid;
        value = value * 8 + (c - '0');
        if (value > std.math.maxInt(u32)) return error.ArchiveTooLarge;
    }
    return value;
}

/// A relative path that stays inside the store.
fn safeRelativePath(alloc: std.mem.Allocator, name: []const u8) ![]const u8 {
    if (name.len == 0) return error.ArchiveInvalid;
    if (std.fs.path.isAbsolute(name)) return error.UnsafeArchivePath;
    var out = std.ArrayList(u8).empty;
    errdefer out.deinit(alloc);
    const separator: u8 = if (std.mem.indexOf(u8, name, "\\") != null) '\\' else '/';
    // A backslash is a separator on Windows and a legal character
    // elsewhere; treating it as one keeps the store safe on both.
    var parts = std.mem.splitScalar(u8, name, separator);
    var first = true;
    while (parts.next()) |part| {
        if (part.len == 0) continue;
        if (std.mem.eql(u8, part, "..")) return error.UnsafeArchivePath;
        if (!first) try out.append(alloc, '/');
        try out.appendSlice(alloc, part);
        first = false;
    }
    if (out.items.len == 0) return error.ArchiveInvalid;
    return out.toOwnedSlice(alloc);
}

fn isGzip(body: []const u8) bool {
    return body.len >= 2 and body[0] == 0x1f and body[1] == 0x8b;
}

fn gunzipAlloc(alloc: std.mem.Allocator, body: []const u8, limit: usize) ![]u8 {
    var reader = std.Io.Reader.fixed(body);
    var window: [std.compress.flate.max_window_len]u8 = undefined;
    var decomp = std.compress.flate.Decompress.init(&reader, .gzip, &window);
    return decomp.reader.allocRemaining(alloc, .limited(limit));
}

// ── Resources ─────────────────────────────────────────────────────────────

/// The kinds of resource a package can contribute.
pub const ResourceKind = enum {
    skill,
    prompt,
    theme,

    pub fn label(self: ResourceKind) []const u8 {
        return switch (self) {
            .skill => "skills",
            .prompt => "prompts",
            .theme => "themes",
        };
    }
};

/// One resource of an installed package.
pub const Resource = struct {
    kind: ResourceKind,
    /// The absolute path of the resource.
    path: []const u8,
    /// The package the resource came from.
    package: []const u8,
    /// The name shown in the configuration screen.
    name: []const u8,

    pub fn deinit(self: *Resource, alloc: std.mem.Allocator) void {
        alloc.free(self.path);
        alloc.free(self.package);
        alloc.free(self.name);
        self.* = undefined;
    }
};

pub fn freeResources(alloc: std.mem.Allocator, resources: []Resource) void {
    for (resources) |*r| r.deinit(alloc);
    alloc.free(resources);
}

/// The resources the installed packages contribute.
///
/// A package contributes the skills, the prompt templates and the themes it
/// holds. Nothing is read from a package and nothing in it is run.
pub fn packageResources(alloc: std.mem.Allocator, env: Env) ![]Resource {
    const records = try listRecords(alloc, env);
    defer freeRecords(alloc, records);

    var out = std.ArrayList(Resource).empty;
    errdefer {
        for (out.items) |*r| r.deinit(alloc);
        out.deinit(alloc);
    }
    for (records) |record| {
        const installed = record.installed_path orelse continue;
        const src = Source{ .raw = record.source, .kind = Source.classify(record.source) };
        if (src.kind != .local and src.kind != .http) continue;
        try collectPackageResources(alloc, &out, installed, record.source);
    }
    return out.toOwnedSlice(alloc);
}

fn collectPackageResources(
    alloc: std.mem.Allocator,
    out: *std.ArrayList(Resource),
    package_path: []const u8,
    package_name: []const u8,
) !void {
    const kinds = [_]ResourceKind{ .skill, .prompt, .theme };
    for (kinds) |kind| {
        const dir_path = try std.fs.path.join(alloc, &.{ package_path, kind.label() });
        defer alloc.free(dir_path);
        var dir = std.Io.Dir.openDirAbsolute(iog.get(), dir_path, .{ .iterate = true }) catch continue;
        defer dir.close(iog.get());

        var it = dir.iterate();
        while (it.next(iog.get()) catch null) |entry| {
            if (entry.kind == .directory and kind == .skill) {
                const full = try std.fs.path.join(alloc, &.{ dir_path, entry.name });
                try out.append(alloc, .{
                    .kind = kind,
                    .path = full,
                    .package = try alloc.dupe(u8, package_name),
                    .name = try alloc.dupe(u8, entry.name),
                });
            } else if (entry.kind == .file and kind != .skill) {
                const full = try std.fs.path.join(alloc, &.{ dir_path, entry.name });
                try out.append(alloc, .{
                    .kind = kind,
                    .path = full,
                    .package = try alloc.dupe(u8, package_name),
                    .name = try alloc.dupe(u8, entry.name),
                });
            }
        }
    }
}

// ── The configuration screen ──────────────────────────────────────────────

/// The state of the resource configuration screen.
pub const ConfigState = struct {
    scope: Scope = .user,
    resources: []Resource = &.{},
    enabled: []bool = &.{},
    sel: usize = 0,

    pub fn deinit(self: *ConfigState, alloc: std.mem.Allocator) void {
        freeResources(alloc, self.resources);
        alloc.free(self.enabled);
        self.* = undefined;
    }

    pub fn toggle(self: *ConfigState) void {
        if (self.sel < self.enabled.len) self.enabled[self.sel] = !self.enabled[self.sel];
    }

    pub fn up(self: *ConfigState) void {
        if (self.resources.len == 0) return;
        if (self.sel > 0) self.sel -= 1 else self.sel = self.resources.len - 1;
    }

    pub fn down(self: *ConfigState) void {
        if (self.resources.len == 0) return;
        if (self.sel + 1 < self.resources.len) self.sel += 1 else self.sel = 0;
    }
};

/// Build the state of the configuration screen for a scope.
pub fn buildConfigState(alloc: std.mem.Allocator, env: Env, scope: Scope) !ConfigState {
    const all = try packageResources(alloc, env);
    defer freeResources(alloc, all);

    var resources = std.ArrayList(Resource).empty;
    errdefer {
        for (resources.items) |*r| r.deinit(alloc);
        resources.deinit(alloc);
    }
    var enabled = std.ArrayList(bool).empty;
    errdefer enabled.deinit(alloc);

    const settings_path = try settingsPathAlloc(alloc, scope, env);
    defer if (settings_path) |p| alloc.free(p);

    for (all) |r| {
        var on = true;
        if (settings_path) |path| {
            const paths = try readResourcePaths(alloc, path, r.kind.label());
            defer freeStrings(alloc, paths);
            on = false;
            for (paths) |p| {
                if (std.mem.eql(u8, p, r.path)) {
                    on = true;
                    break;
                }
            }
        }
        try resources.append(alloc, .{
            .kind = r.kind,
            .path = try alloc.dupe(u8, r.path),
            .package = try alloc.dupe(u8, r.package),
            .name = try alloc.dupe(u8, r.name),
        });
        try enabled.append(alloc, on);
    }

    return .{
        .scope = scope,
        .resources = try resources.toOwnedSlice(alloc),
        .enabled = try enabled.toOwnedSlice(alloc),
    };
}

/// The text of the configuration screen. The keys are in the last line.
pub fn renderConfig(alloc: std.mem.Allocator, state: *const ConfigState) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(alloc);
    errdefer out.deinit();
    const w = &out.writer;

    try w.print("pz config - {s} scope\n", .{@tagName(state.scope)});
    if (state.resources.len == 0) {
        try w.writeAll("  no package resources\n");
    }
    for (state.resources, 0..) |r, i| {
        const mark = if (i < state.enabled.len and state.enabled[i]) "x" else " ";
        const cursor = if (i == state.sel) ">" else " ";
        try w.print("{s} [{s}] {s}: {s}  ({s})\n", .{ cursor, mark, r.kind.label(), r.name, r.package });
    }
    try w.writeAll("up/down move  space toggles  tab switches scope  enter saves  q quits\n");
    return out.toOwnedSlice();
}

/// Write the state of the screen back to the settings of the scope.
pub fn saveConfigState(alloc: std.mem.Allocator, env: Env, state: *const ConfigState) !void {
    const settings_path = (try settingsPathAlloc(alloc, state.scope, env)) orelse return;
    defer alloc.free(settings_path);

    for ([_]ResourceKind{ .skill, .prompt, .theme }) |kind| {
        var managed = std.ArrayList([]const u8).empty;
        defer managed.deinit(alloc);
        var on = std.ArrayList([]const u8).empty;
        defer on.deinit(alloc);
        for (state.resources, 0..) |r, i| {
            if (r.kind != kind) continue;
            try managed.append(alloc, r.path);
            if (i < state.enabled.len and state.enabled[i]) try on.append(alloc, r.path);
        }
        try writeResourcePaths(alloc, settings_path, kind.label(), managed.items, on.items);
    }
}

/// Run the configuration screen.
///
/// The screen is a plain list with a cursor: the keys are read from the
/// terminal in raw mode and the screen is drawn again after every key.
pub fn runConfigScreen(alloc: std.mem.Allocator, env: Env, scope: Scope) !void {
    var state = try buildConfigState(alloc, env, scope);
    defer state.deinit(alloc);

    const fd = stdinFd();
    const raw = tui_term.enableRaw(fd);
    defer if (raw) tui_term.restore(fd);

    var reader = tui_input.Reader.init(fd);
    defer reader.deinit();
    try drawConfigScreen(alloc, &state);
    while (true) {
        const ev = reader.next();
        switch (ev) {
            .key => |key| {
                var quit = false;
                switch (key) {
                    .up => state.up(),
                    .down => state.down(),
                    .char => |c| {
                        if (c == ' ') {
                            state.toggle();
                        } else if (c == 'q' or c == 'Q') {
                            quit = true;
                        } else if (c == 3) {
                            quit = true;
                        }
                    },
                    .enter => {
                        try saveConfigState(alloc, env, &state);
                        quit = true;
                    },
                    .esc => quit = true,
                    .ctrl_c => quit = true,
                    else => {},
                }
                if (quit) return;
                // The screen is drawn again only when a key asked for it: a
                // terminal that sends anything else must not make the
                // screen flicker.
                try drawConfigScreen(alloc, &state);
            },
            .err => return,
            else => {},
        }
    }
}

/// Draw the configuration screen. The clear and the text go out together,
/// so a reader never sees an empty screen between them.
fn drawConfigScreen(alloc: std.mem.Allocator, state: *const ConfigState) !void {
    const text = try renderConfig(alloc, state);
    defer alloc.free(text);
    var out = std.ArrayList(u8).empty;
    defer out.deinit(alloc);
    try out.appendSlice(alloc, "\x1b[2J\x1b[H");
    try out.appendSlice(alloc, text);
    try iog.stdoutWrite(out.items);
}

fn stdinFd() std.posix.fd_t {
    return iog.stdin().handle;
}

// ── Tests ─────────────────────────────────────────────────────────────────

/// The absolute path of a temporary directory.
fn testRootAlloc(tmp: std.testing.TmpDir) ![]u8 {
    return iog.realpathAlloc(std.testing.allocator, tmp.dir, ".");
}

/// A home directory laid out the way pz lays out a real one.
fn testHomeAlloc(tmp: std.testing.TmpDir) ![]u8 {
    try tmp.dir.createDirPath(std.testing.io, "home");
    const root = try testRootAlloc(tmp);
    defer std.testing.allocator.free(root);
    return std.fs.path.join(std.testing.allocator, &.{ root, "home" });
}

/// A package directory: one skill, one prompt template.
fn testPackageAlloc(tmp: std.testing.TmpDir) ![]u8 {
    try tmp.dir.createDirPath(std.testing.io, "pkg/skills/demo");
    try tmp.dir.writeFile(std.testing.io, .{
        .sub_path = "pkg/skills/demo/SKILL.md",
        .data = "---\nname: demo\ndescription: a demo skill\n---\n\nbody\n",
    });
    try tmp.dir.createDirPath(std.testing.io, "pkg/prompts");
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "pkg/prompts/greet.md", .data = "hello\n" });
    const root = try testRootAlloc(tmp);
    defer std.testing.allocator.free(root);
    return std.fs.path.join(std.testing.allocator, &.{ root, "pkg" });
}

/// One ustar header block.
fn tarHeader(name: []const u8, size: usize, typeflag: u8) [512]u8 {
    var header: [512]u8 = @splat(0);
    @memcpy(header[0..name.len], name);
    var size_field: [12]u8 = @splat('0');
    size_field[11] = 0;
    var value = size;
    var i: usize = 11;
    while (i > 0) {
        i -= 1;
        size_field[i] = @intCast('0' + (value & 7));
        value >>= 3;
    }
    @memcpy(header[124..136], &size_field);
    header[156] = typeflag;
    @memcpy(header[257..263], "ustar\x00");
    @memcpy(header[148..156], "        ");
    return header;
}

/// A tar archive with one file in it.
fn tarWithFile(alloc: std.mem.Allocator, name: []const u8, body: []const u8) ![]u8 {
    var out = std.ArrayList(u8).empty;
    errdefer out.deinit(alloc);
    const header = tarHeader(name, body.len, '0');
    try out.appendSlice(alloc, &header);
    try out.appendSlice(alloc, body);
    try out.appendNTimes(alloc, 0, (512 - (body.len % 512)) % 512);
    // The end of the archive: two zero blocks.
    try out.appendNTimes(alloc, 0, 1024);
    return out.toOwnedSlice(alloc);
}

test "a local package installs, lists and removes" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const home = try testHomeAlloc(tmp);
    defer std.testing.allocator.free(home);
    const pkg = try testPackageAlloc(tmp);
    defer std.testing.allocator.free(pkg);

    const env = Env{ .home = home };
    const result = try install(std.testing.allocator, env, .{ .source = pkg });
    defer std.testing.allocator.free(result.installed_path);
    try std.testing.expectEqualStrings(pkg, result.installed_path);

    // The settings record: the source sits in the `resources` block.
    const settings_path = (try settingsPathAlloc(std.testing.allocator, .user, env)).?;
    defer std.testing.allocator.free(settings_path);
    const sources = try readPackageSources(std.testing.allocator, settings_path);
    defer freeStrings(std.testing.allocator, sources);
    try std.testing.expectEqual(@as(usize, 1), sources.len);
    try std.testing.expectEqualStrings(pkg, sources[0]);

    // The resources the package contributes are listed as well.
    const skills = try readResourcePaths(std.testing.allocator, settings_path, "skills");
    defer freeStrings(std.testing.allocator, skills);
    try std.testing.expectEqual(@as(usize, 1), skills.len);
    const prompts = try readResourcePaths(std.testing.allocator, settings_path, "prompts");
    defer freeStrings(std.testing.allocator, prompts);
    try std.testing.expectEqual(@as(usize, 1), prompts.len);

    // The list is scope-grouped and the installed path is indented.
    const records = try listRecords(std.testing.allocator, env);
    defer freeRecords(std.testing.allocator, records);
    try std.testing.expectEqual(@as(usize, 1), records.len);
    const text = try listText(std.testing.allocator, records);
    defer std.testing.allocator.free(text);
    try std.testing.expect(std.mem.indexOf(u8, text, "User packages:") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, pkg) != null);

    var needle = std.ArrayList(u8).empty;
    defer needle.deinit(std.testing.allocator);
    try needle.appendSlice(std.testing.allocator, "    ");
    try needle.appendSlice(std.testing.allocator, pkg);
    try std.testing.expect(std.mem.indexOf(u8, text, needle.items) != null);

    // Installing the same package again refreshes it; it does not
    // take it off the list.
    const again = try install(std.testing.allocator, env, .{ .source = pkg });
    defer std.testing.allocator.free(again.installed_path);
    const twice = try readPackageSources(std.testing.allocator, settings_path);
    defer freeStrings(std.testing.allocator, twice);
    try std.testing.expectEqual(@as(usize, 1), twice.len);

    // Remove takes the package and its resources off the settings.
    try std.testing.expect(try remove(std.testing.allocator, env, .{ .source = pkg }));
    const after = try readPackageSources(std.testing.allocator, settings_path);
    defer freeStrings(std.testing.allocator, after);
    try std.testing.expectEqual(@as(usize, 0), after.len);
    const after_skills = try readResourcePaths(std.testing.allocator, settings_path, "skills");
    defer freeStrings(std.testing.allocator, after_skills);
    try std.testing.expectEqual(@as(usize, 0), after_skills.len);
}

test "the list is empty when nothing is installed" {
    const text = try listText(std.testing.allocator, &.{});
    defer std.testing.allocator.free(text);
    try std.testing.expectEqualStrings("No packages installed.\n", text);
}

test "the list marks a filtered package" {
    const records = [_]Record{.{
        .source = "npm:@foo/bar",
        .installed_path = "/tmp/foo",
        .filtered = true,
        .scope = .user,
    }};
    const text = try listText(std.testing.allocator, &records);
    defer std.testing.allocator.free(text);
    try std.testing.expect(std.mem.indexOf(u8, text, "npm:@foo/bar (filtered)") != null);
}

test "the list groups the user and the project packages" {
    const records = [_]Record{
        .{ .source = "./user-pkg", .installed_path = null, .filtered = false, .scope = .user },
        .{ .source = "./project-pkg", .installed_path = null, .filtered = false, .scope = .project },
    };
    const text = try listText(std.testing.allocator, &records);
    defer std.testing.allocator.free(text);
    try std.testing.expect(std.mem.indexOf(u8, text, "User packages:") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "Project packages:") != null);
    // The project group comes after the user group.
    const user_at = std.mem.indexOf(u8, text, "User packages:").?;
    const project_at = std.mem.indexOf(u8, text, "Project packages:").?;
    try std.testing.expect(user_at < project_at);
}

test "a npm source is refused" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try testHomeAlloc(tmp);
    defer std.testing.allocator.free(home);
    try std.testing.expectError(
        error.UnsupportedSource,
        install(std.testing.allocator, .{ .home = home }, .{ .source = "npm:@foo/bar" }),
    );
}

test "a git source is refused" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try testHomeAlloc(tmp);
    defer std.testing.allocator.free(home);
    try std.testing.expectError(
        error.UnsupportedSource,
        install(std.testing.allocator, .{ .home = home }, .{ .source = "git:github.com/user/repo" }),
    );
}

test "an offline install of an https source is refused" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try testHomeAlloc(tmp);
    defer std.testing.allocator.free(home);
    try std.testing.expectError(
        error.OfflineRefused,
        install(std.testing.allocator, .{ .home = home }, .{
            .source = "https://example.com/pkg.tar",
            .offline = true,
        }),
    );
}

test "a source that is not there is refused" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try testHomeAlloc(tmp);
    defer std.testing.allocator.free(home);
    try std.testing.expectError(
        error.SourceNotFound,
        install(std.testing.allocator, .{ .home = home }, .{ .source = "./not-here" }),
    );
}

test "the settings reader reads a pi settings file" {
    // A pi settings file has its packages at the top level and keys pz does
    // not know. The package reader reads it without an abort.
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(std.testing.io, "home/.pz");
    try tmp.dir.writeFile(std.testing.io, .{
        .sub_path = "home/.pz/settings.json",
        .data = "{\"theme\":\"dark\",\"packages\":[\"npm:@foo/bar\"],\"compaction\":{\"enabled\":true}}",
    });
    const home = try testHomeAlloc(tmp);
    defer std.testing.allocator.free(home);
    const path = try std.fs.path.join(std.testing.allocator, &.{ home, ".pz", "settings.json" });
    defer std.testing.allocator.free(path);

    const sources = try readPackageSources(std.testing.allocator, path);
    defer freeStrings(std.testing.allocator, sources);
    try std.testing.expectEqual(@as(usize, 1), sources.len);
    try std.testing.expectEqualStrings("npm:@foo/bar", sources[0]);
}

test "the settings reader tolerates a settings file with no resources block" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(std.testing.io, "home/.pz");
    try tmp.dir.writeFile(std.testing.io, .{
        .sub_path = "home/.pz/settings.json",
        .data = "{\"theme\":\"dark\"}",
    });
    const home = try testHomeAlloc(tmp);
    defer std.testing.allocator.free(home);
    const path = try std.fs.path.join(std.testing.allocator, &.{ home, ".pz", "settings.json" });
    defer std.testing.allocator.free(path);

    const sources = try readPackageSources(std.testing.allocator, path);
    defer freeStrings(std.testing.allocator, sources);
    try std.testing.expectEqual(@as(usize, 0), sources.len);
}

test "a tar archive unpacks into the store" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(std.testing.io, "dest");
    const root = try testRootAlloc(tmp);
    defer std.testing.allocator.free(root);
    const dest = try std.fs.path.join(std.testing.allocator, &.{ root, "dest" });
    defer std.testing.allocator.free(dest);

    const tar = try tarWithFile(std.testing.allocator, "skills/demo/SKILL.md", "hello\n");
    defer std.testing.allocator.free(tar);
    try unpackTar(std.testing.allocator, tar, dest);

    const file = try std.fs.path.join(std.testing.allocator, &.{ dest, "skills", "demo", "SKILL.md" });
    defer std.testing.allocator.free(file);
    const data = try std.Io.Dir.openFileAbsolute(std.testing.io, file, .{});
    defer data.close(std.testing.io);
    const buf = try iog.readFileAllocHandle(std.testing.allocator, data, 1024);
    defer std.testing.allocator.free(buf);
    try std.testing.expectEqualStrings("hello\n", buf);
}

test "an archive path that escapes the store is refused" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(std.testing.io, "dest");
    const root = try testRootAlloc(tmp);
    defer std.testing.allocator.free(root);
    const dest = try std.fs.path.join(std.testing.allocator, &.{ root, "dest" });
    defer std.testing.allocator.free(dest);

    const tar = try tarWithFile(std.testing.allocator, "../escape.txt", "x");
    defer std.testing.allocator.free(tar);
    try std.testing.expectError(error.UnsafeArchivePath, unpackTar(std.testing.allocator, tar, dest));
}

test "a url with a credential in it is never printed" {
    const redacted = try redactUrl(std.testing.allocator, "https://user:secret@example.com/pkg.tar");
    defer std.testing.allocator.free(redacted);
    try std.testing.expect(std.mem.indexOf(u8, redacted, "secret") == null);
    try std.testing.expect(std.mem.indexOf(u8, redacted, "example.com/pkg.tar") != null);
}

test "the configuration screen shows the package resources" {
    // The mock terminal layer: the screen is drawn into a virtual screen
    // and the resource is on it.
    const vscreen = @import("../modes/tui/vscreen.zig");

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try testHomeAlloc(tmp);
    defer std.testing.allocator.free(home);
    const pkg = try testPackageAlloc(tmp);
    defer std.testing.allocator.free(pkg);

    const env = Env{ .home = home };
    const result = try install(std.testing.allocator, env, .{ .source = pkg });
    defer std.testing.allocator.free(result.installed_path);

    var state = try buildConfigState(std.testing.allocator, env, .user);
    defer state.deinit(std.testing.allocator);
    try std.testing.expect(state.resources.len >= 1);
    // The resource of the package is on: the install listed it.
    try std.testing.expect(state.enabled[0]);

    const text = try renderConfig(std.testing.allocator, &state);
    defer std.testing.allocator.free(text);

    var vs = try vscreen.VScreen.init(std.testing.allocator, 100, 24);
    defer vs.deinit();
    vs.feed(text);

    var found = false;
    var r: usize = 0;
    while (r < 24) : (r += 1) {
        const row = try vs.rowText(std.testing.allocator, r);
        defer std.testing.allocator.free(row);
        if (std.mem.indexOf(u8, row, "demo") != null) {
            found = true;
            break;
        }
    }
    try std.testing.expect(found);
}

test "the configuration screen switches a resource off" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try testHomeAlloc(tmp);
    defer std.testing.allocator.free(home);
    const pkg = try testPackageAlloc(tmp);
    defer std.testing.allocator.free(pkg);

    const env = Env{ .home = home };
    const result = try install(std.testing.allocator, env, .{ .source = pkg });
    defer std.testing.allocator.free(result.installed_path);

    var state = try buildConfigState(std.testing.allocator, env, .user);
    defer state.deinit(std.testing.allocator);
    try std.testing.expect(state.resources.len >= 1);
    try std.testing.expect(state.enabled[0]);

    state.toggle();
    try std.testing.expect(!state.enabled[0]);
    try saveConfigState(std.testing.allocator, env, &state);

    // The path is off the settings list now, so the runtime does not load
    // it.
    const settings_path = (try settingsPathAlloc(std.testing.allocator, .user, env)).?;
    defer std.testing.allocator.free(settings_path);
    const skills = try readResourcePaths(std.testing.allocator, settings_path, "skills");
    defer freeStrings(std.testing.allocator, skills);
    try std.testing.expectEqual(@as(usize, 0), skills.len);

    // And the package store offers no skill path either.
    const paths = try enabledSkillPaths(std.testing.allocator, home);
    defer freePaths(std.testing.allocator, paths);
    try std.testing.expectEqual(@as(usize, 0), paths.len);
}

test "the runtime loads the skills a package contributes" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try testHomeAlloc(tmp);
    defer std.testing.allocator.free(home);
    const pkg = try testPackageAlloc(tmp);
    defer std.testing.allocator.free(pkg);

    const env = Env{ .home = home };
    const result = try install(std.testing.allocator, env, .{ .source = pkg });
    defer std.testing.allocator.free(result.installed_path);

    const paths = try enabledSkillPaths(std.testing.allocator, home);
    defer freePaths(std.testing.allocator, paths);
    try std.testing.expectEqual(@as(usize, 1), paths.len);
}

