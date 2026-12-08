//! Pi package-manager.js:1801-1923, skills only. Preparation supplies a deferred plan;
//! filesystem discovery precedes manifest eligibility, user membership and ownership.
const std = @import("std");
const builtin = @import("builtin");
const iog = @import("iog");
const paths = @import("pi_context.zig");
const skills = @import("pi_skills.zig");
const Allocator = std.mem.Allocator;
const flavor = paths.native_flavor;

pub const Error = PatternError || error{ OutOfMemory, InvalidPath, PackageSkillLimit, PackageSkillUnreadable };
pub const PatternError = error{UnsupportedPackageSkillPattern};
pub const Limits = struct { entries: usize = 16_384, depth: usize = 64 };
pub const Plan = struct {
    root: []const u8,
    /// Absolute discovery paths, in manifest order (or the convention directory).
    sources: []const []const u8,
    manifest_overrides: []const skills.ExactOverride,
    /// Null means unfiltered; an empty slice disables all eligible files.
    selection: ?[]const []const u8,
};
pub const Resolved = struct {
    arena: std.heap.ArenaAllocator,
    sources: []const skills.Source,
    pub fn deinit(self: *Resolved) void {
        self.arena.deinit();
    }
};

/// Supported subset: literal discovery; exact +/-; canonical, case-sensitive plain
/// includes with file/basename and SKILL.md parent aliases. No minimatch approximation.
/// Glob/exclusion/escape syntax and noncanonical plain includes are named refusals.
/// Exact +/- operands are NOT glob patterns and retain their original spelling.
pub fn validatePattern(value: []const u8, discovery: bool) PatternError!void {
    if (value.len == 0) return error.UnsupportedPackageSkillPattern;
    switch (value[0]) {
        '!' => return error.UnsupportedPackageSkillPattern,
        '+', '-' => return,
        else => {},
    }
    if (std.mem.indexOfAny(u8, value, "*?[]{}()|") != null) return error.UnsupportedPackageSkillPattern;
    // pathAt normalizes backslashes for Windows-shaped profile references. A POSIX
    // manifest literal must not silently select the corresponding slash path instead.
    if (flavor == .posix and std.mem.indexOfScalar(u8, value, '\\') != null) return error.UnsupportedPackageSkillPattern;
    if (discovery) return;
    if (value[0] == '#') return error.UnsupportedPackageSkillPattern;
    // minimatch has additional slash/dot normalization. Refuse it rather than
    // silently treating these as literal nonmatches in the supported subset.
    var parts = std.mem.splitAny(u8, value, if (flavor == .win32) "/\\" else "/");
    var first = true;
    while (parts.next()) |part| {
        if ((!first and part.len == 0) or std.mem.eql(u8, part, ".")) return error.UnsupportedPackageSkillPattern;
        first = false;
    }
}

fn plainEqual(pattern: []const u8, candidate: []const u8) bool {
    if (pattern.len != candidate.len) return false;
    for (pattern, candidate) |p, c| {
        if ((if (flavor == .win32 and p == '\\') @as(u8, '/') else p) !=
            (if (flavor == .win32 and c == '\\') @as(u8, '/') else c)) return false;
    }
    return true;
}

const Selection = struct {
    includes: std.ArrayList([]const u8) = .empty,
    overrides: std.ArrayList(skills.ExactOverride) = .empty,

    fn parse(a: Allocator, patterns: []const []const u8) Allocator.Error!Selection {
        var result: Selection = .{};
        for (patterns) |pattern| switch (pattern[0]) {
            '+', '-' => try result.overrides.append(a, .{ .path = pattern[1..], .include = pattern[0] == '+' }),
            else => try result.includes.append(a, pattern),
        };
        return result;
    }
    fn enabled(self: Selection, a: Allocator, file: []const u8, root: []const u8) Allocator.Error!bool {
        var included = self.includes.items.len == 0;
        if (!included) {
            const rel = try std.fs.path.relativeAlloc(a, root, null, root, file);
            defer a.free(rel);
            const name = paths.basename(flavor, file);
            const parent = paths.dirname(flavor, file);
            const parent_rel = if (std.mem.eql(u8, name, "SKILL.md")) try std.fs.path.relativeAlloc(a, root, null, root, parent) else null;
            defer if (parent_rel) |p| a.free(p);
            for (self.includes.items) |pattern| {
                if (plainEqual(pattern, rel) or plainEqual(pattern, file) or plainEqual(pattern, name) or
                    (if (parent_rel) |p| plainEqual(pattern, p) or plainEqual(pattern, parent) or plainEqual(pattern, paths.basename(flavor, parent)) else false))
                {
                    included = true;
                    break;
                }
            }
        }
        return skills.applyExactOverrides(a, file, .{ .base_dir = root, .patterns = self.overrides.items }, included);
    }
};

/// One directory entry of a walk, with symbolic links resolved.
const Entry = struct {
    name: []const u8,
    kind: std.Io.File.Kind,

    /// Byte order, the order libuv's `uv_fs_scandir` gives Pi's `readdirSync` on
    /// POSIX. Windows lists in NTFS order on both sides.
    fn less(_: void, x: Entry, y: Entry) bool {
        return std.mem.lessThan(u8, x.name, y.name);
    }
};
const Discovery = struct {
    a: Allocator,
    limits: Limits,
    remaining: usize,
    files: std.ArrayList([]const u8) = .empty,

    fn take(self: *Discovery) Error!void {
        if (self.remaining == 0) return error.PackageSkillLimit;
        self.remaining -= 1;
    }
    fn collect(self: *Discovery, path: []const u8) Error!void {
        try self.take();
        const stat = std.Io.Dir.cwd().statFile(iog.get(), path, .{}) catch |err| switch (err) {
            error.FileNotFound, error.NotDir => return, // An absent discovery input is not a resource.
            else => return error.PackageSkillUnreadable,
        };
        switch (stat.kind) {
            .file => try self.files.append(self.a, path),
            .directory => try self.walk(path, 0),
            else => {},
        }
    }
    fn walk(self: *Discovery, dir_path: []const u8, depth: usize) Error!void {
        if (depth >= self.limits.depth) return error.PackageSkillLimit;
        var dir = std.Io.Dir.cwd().openDir(iog.get(), dir_path, .{ .iterate = true }) catch return error.PackageSkillUnreadable;
        defer dir.close(iog.get());
        var entries: std.ArrayList(Entry) = .empty;
        var it = dir.iterate();
        while ((it.next(iog.get()) catch return error.PackageSkillUnreadable)) |entry| {
            try self.take();
            var kind = entry.kind;
            if (kind == .sym_link or kind == .unknown) {
                const stat = dir.statFile(iog.get(), entry.name, .{}) catch |err| switch (err) {
                    error.FileNotFound, error.NotDir => continue, // Broken links are absent inputs.
                    else => return error.PackageSkillUnreadable,
                };
                kind = stat.kind;
            }
            try entries.append(self.a, .{ .name = try self.a.dupe(u8, entry.name), .kind = kind });
        }
        // Pi walks with `readdirSync` (`collectSkillEntries`,
        // `core/package-manager.js:215`) and keeps the order it returns, with no
        // later sort of the discovered files; libuv's `uv_fs_scandir` sorts
        // names with `strcmp` on POSIX, so off Windows that order is byte order.
        // Windows lists in NTFS order on both sides and is left alone.
        if (builtin.os.tag != .windows) std.mem.sort(Entry, entries.items, {}, Entry.less);
        for (entries.items) |entry| {
            if (entry.kind != .file or !std.mem.eql(u8, entry.name, "SKILL.md")) continue;
            try self.files.append(self.a, try paths.join(self.a, flavor, dir_path, entry.name));
            return;
        }
        for (entries.items) |entry| {
            if (entry.name.len == 0 or entry.name[0] == '.' or std.mem.eql(u8, entry.name, "node_modules")) continue;
            const path = try paths.join(self.a, flavor, dir_path, entry.name);
            switch (entry.kind) {
                .file => if (depth == 0 and std.mem.endsWith(u8, entry.name, ".md")) {
                    try self.files.append(self.a, path);
                },
                .directory => try self.walk(path, std.math.add(usize, depth, 1) catch return error.PackageSkillLimit),
                else => {},
            }
        }
    }
};

/// Owned, bounded discovery for one resource path, also used to reserve local aliases
/// against disabled package files. No front matter is loaded during resource resolution.
pub fn discover(backing: Allocator, path: []const u8, limits: Limits) Error!Resolved {
    return resolve(backing, .{ .root = path, .sources = &.{path}, .manifest_overrides = &.{}, .selection = null }, limits);
}

pub fn resolve(backing: Allocator, plan: Plan, limits: Limits) Error!Resolved {
    if (plan.sources.len > 4096 or plan.manifest_overrides.len > 4096) return error.PackageSkillLimit;
    if (plan.selection) |patterns| {
        if (patterns.len > 4096) return error.PackageSkillLimit;
        for (patterns) |pattern| try validatePattern(pattern, false);
    }
    var arena = std.heap.ArenaAllocator.init(backing);
    errdefer arena.deinit();
    const a = arena.allocator();
    const root = try paths.normalize(a, flavor, plan.root);
    var discovery: Discovery = .{ .a = a, .limits = limits, .remaining = limits.entries };
    for (plan.sources) |raw| try discovery.collect(try paths.normalize(a, flavor, raw));
    var out: std.ArrayList(skills.Source) = .empty;
    var seen: std.StringHashMapUnmanaged(void) = .empty;
    const selection = try Selection.parse(a, plan.selection orelse &.{});
    // Manifest eligibility removes ownership; user filtering only changes membership.
    // Traverse allFiles in manifest order, never in the selection's pattern order.
    for (discovery.files.items) |file| {
        if (!try skills.applyExactOverrides(a, file, .{ .base_dir = root, .patterns = plan.manifest_overrides }, true)) continue;
        const existing = try seen.getOrPut(a, file);
        if (existing.found_existing) continue;
        const enabled = if (plan.selection) |patterns| patterns.len != 0 and try selection.enabled(a, file, root) else true;
        try out.append(a, .{ .path = file, .enabled = enabled, .resource_order = .package });
    }
    return .{ .arena = arena, .sources = try out.toOwnedSlice(a) };
}

test "pi_package_skills listing follows Pi's readdir order" {
    // Pi collects package skills with `collectResourceFiles` ->
    // `collectSkillEntries` (`core/package-manager.js:464,215`), which walks each
    // directory with `readdirSync` and keeps the order it returns; nothing sorts
    // the result afterwards (`resolved.sort` at :2124 orders by resource rank
    // only). `readdirSync` goes through libuv's `uv_fs_scandir`, which sorts
    // names with `strcmp` on POSIX; Windows lists in NTFS order on both sides.
    // The files are created in reverse name order so a raw `Dir.iterate()`
    // listing (an ext4 hash order here) cannot pass by accident.
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const created = [_][]const u8{ "l", "k", "j", "i", "h", "g", "f", "e", "d", "c", "b", "a" };
    var name_buf: [16]u8 = undefined;
    for (created) |name| {
        try tmp.dir.writeFile(iog.get(), .{
            .sub_path = try std.fmt.bufPrint(&name_buf, "{s}.md", .{name}),
            .data = "Body\n",
        });
    }
    const root = try iog.realpathAlloc(a, tmp.dir, ".");
    defer a.free(root);

    var resolved = try discover(a, root, .{});
    defer resolved.deinit();

    try std.testing.expectEqual(@as(usize, created.len), resolved.sources.len);
    const expected = [_][]const u8{
        "a.md", "b.md", "c.md", "d.md", "e.md", "f.md",
        "g.md", "h.md", "i.md", "j.md", "k.md", "l.md",
    };
    for (resolved.sources, expected) |source, name| {
        try std.testing.expectEqualStrings(name, paths.basename(flavor, source.path));
    }
}
