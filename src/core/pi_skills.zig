//! Pi 0.85.1 skill loading for the system prompt: `dist/core/skills.js` `loadSkills` and
//! `loadSkillFromFile`, over the entries `dist/core/package-manager.js` `collectSkillEntries`
//! finds in a skills directory.
//!
//! A source is a skills directory or one markdown file. A directory is walked in the order the
//! file system lists it (NTFS lists by name, ignoring case, like Node's `readdirSync`): a
//! `SKILL.md` ends the search of its directory; otherwise entries starting with `.` and
//! `node_modules` are skipped, subdirectories are searched, and a loose `.md` file is a skill
//! when it sits at the root of a `pi` walk, or below the root of an `agents` walk. A file is a
//! skill when its front matter has a non-blank string `description`; the name is the front
//! matter's `name` when that is a non-empty string, else the name of the file's directory.
//! The first skill of a name wins; the others are reported.
//!
//! Not modelled: `.gitignore`, `.ignore` and `.fdignore` rules inside skill directories, and
//! the real-path de-duplication of Pi (a skill reached twice through links is listed twice).
const std = @import("std");
const builtin = @import("builtin");
const iog = @import("iog");
const jstext = @import("jstext.zig");
const pi_context = @import("pi_context.zig");
const pi_yaml = @import("pi_yaml.zig");

const Allocator = std.mem.Allocator;
/// Only an allocation failure escapes the loader. A skill file the pz YAML subset cannot read
/// is reported through `warnings` and skipped, the way Pi skips one unusable skill instead of
/// losing the run. `OutOfMemory` stays fatal: after it the arena is unusable and Pi's own JS
/// runtime dies too.
pub const Error = error{OutOfMemory};

pub const Mode = enum { pi, agents };

pub const Origin = enum { user, project, temporary, package };

pub const Skill = struct {
    origin: Origin = .temporary,
    name: []const u8,
    description: []const u8,
    /// The native path of the markdown file, as Pi prints it in `<location>`.
    file_path: []const u8,
    /// Pi's `disable-model-invocation === true`: the skill stays out of the prompt.
    disable_model_invocation: bool,
    /// The normalized, frontmatter-free invocation text from the same Pi YAML parse.
    body: []const u8 = "",
};

pub const ExactOverride = struct { path: []const u8, include: bool };
pub const Overrides = struct { base_dir: []const u8, patterns: []const ExactOverride };

/// Insertion into Pi's resource accumulator precedes its final precedence sort. A package
/// keeps ownership of an identical file even when a local source sorts ahead of it later.
pub const ResourceOrder = enum { package, settings, auto };
pub const Source = struct {
    origin: Origin = .temporary,
    path: []const u8,
    mode: Mode = .pi,
    /// Disabled package roots still reserve the accumulator identity of every file.
    enabled: bool = true,
    overrides: ?Overrides = null,
    /// Null is an explicit path (--skill), merged after enabled resource paths.
    resource_order: ?ResourceOrder = null,
};

/// normalizeExactPattern/toPosixPath: remove ONE ./ or .\\ prefix; do not resolve,
/// case-fold, trim trailing separators or match just the basename. POSIX backslashes
/// remain literal, just as Pi's toPosixPath only replaces the platform's path.sep.
fn exactEqual(pattern: []const u8, candidate: []const u8) bool {
    const normalized = if (std.mem.startsWith(u8, pattern, "./") or std.mem.startsWith(u8, pattern, ".\\")) pattern[2..] else pattern;
    if (normalized.len != candidate.len) return false;
    for (normalized, candidate) |lhs, rhs| {
        const left = if (flavor == .win32 and lhs == '\\') '/' else lhs;
        const right = if (flavor == .win32 and rhs == '\\') '/' else rhs;
        if (left != right) return false;
    }
    return true;
}

/// The exact stages of package-manager.js:496-534, after any precomputed glob exclusion.
/// Profile preparation refuses ! patterns; this function deliberately has no glob engine.
/// Paths/base_dir are absolute, normalized native paths, as supplied by skillSources.
pub fn applyExactOverrides(a: Allocator, file_path: []const u8, overrides: Overrides, initially_enabled: bool) Allocator.Error!bool {
    if (overrides.patterns.len == 0) return initially_enabled;
    const relative = try std.fs.path.relativeAlloc(a, overrides.base_dir, null, overrides.base_dir, file_path);
    defer a.free(relative);
    const is_skill = std.mem.eql(u8, pi_context.basename(flavor, file_path), "SKILL.md");
    const parent = pi_context.dirname(flavor, file_path);
    const parent_relative = if (is_skill) try std.fs.path.relativeAlloc(a, overrides.base_dir, null, overrides.base_dir, parent) else null;
    defer if (parent_relative) |text| a.free(text);
    var enabled = initially_enabled;
    for (overrides.patterns) |pattern| {
        const matched = exactEqual(pattern.path, relative) or exactEqual(pattern.path, file_path) or
            (if (parent_relative) |text| exactEqual(pattern.path, text) or exactEqual(pattern.path, parent) else false);
        if (!matched) continue;
        if (!pattern.include) return false; // - wins even over a later +.
        enabled = true;
    }
    return enabled;
}

pub const Warning = struct { path: []const u8, message: []const u8 };

pub const Loaded = struct {
    arena: std.heap.ArenaAllocator,
    skills: []const Skill,
    warnings: []const Warning,

    pub fn deinit(self: *Loaded) void {
        self.arena.deinit();
    }
};

/// Pi reads any size; an explicit bound keeps a stray huge file out of memory.
const max_skill_bytes: usize = 4 * 1024 * 1024;

const flavor = pi_context.native_flavor;

fn warn(a: Allocator, warnings: *std.ArrayList(Warning), path: []const u8, message: []const u8) Allocator.Error!void {
    try warnings.append(a, .{ .path = path, .message = message });
}

fn kindOf(path: []const u8) pi_context.PathKind {
    const fs = pi_context.SysFs.fs();
    return fs.kind_fn(fs.context, path);
}

const DirEntry = struct {
    name: []const u8,
    is_dir: bool,
    is_file: bool,

    fn less(_: void, x: DirEntry, y: DirEntry) bool {
        return std.mem.lessThan(u8, x.name, y.name);
    }
};

/// The entries of a directory in listing order, symbolic links resolved. Null when it cannot
/// be opened (Pi ignores that).
fn listDir(a: Allocator, dir_path: []const u8) Allocator.Error!?[]DirEntry {
    var dir = std.Io.Dir.cwd().openDir(iog.get(), dir_path, .{ .iterate = true }) catch return null;
    defer dir.close(iog.get());
    var out: std.ArrayList(DirEntry) = .empty;
    var it = dir.iterate();
    while (true) {
        const entry = (it.next(iog.get()) catch return null) orelse break;
        var is_dir = entry.kind == .directory;
        var is_file = entry.kind == .file;
        if (entry.kind == .sym_link or entry.kind == .unknown) {
            const stat = dir.statFile(iog.get(), entry.name, .{}) catch continue; // a broken link
            is_dir = stat.kind == .directory;
            is_file = stat.kind == .file;
        }
        try out.append(a, .{ .name = try a.dupe(u8, entry.name), .is_dir = is_dir, .is_file = is_file });
    }
    // libuv's scandir sorts names with strcmp on POSIX; Windows lists in NTFS order on both sides.
    if (builtin.os.tag != .windows) std.mem.sort(DirEntry, out.items, {}, DirEntry.less);
    return try out.toOwnedSlice(a);
}

/// `collectSkillEntries`: the markdown files of one skills tree that Pi loads as skills.
fn walk(a: Allocator, dir_path: []const u8, mode: Mode, root: []const u8, out: *std.ArrayList([]const u8)) Allocator.Error!void {
    const entries = (try listDir(a, dir_path)) orelse return;
    for (entries) |entry| {
        if (!std.mem.eql(u8, entry.name, "SKILL.md") or !entry.is_file) continue;
        try out.append(a, try pi_context.join(a, flavor, dir_path, entry.name));
        return;
    }
    const at_root = std.mem.eql(u8, dir_path, root);
    for (entries) |entry| {
        if (entry.name.len > 0 and entry.name[0] == '.') continue;
        if (std.mem.eql(u8, entry.name, "node_modules")) continue;
        const full = try pi_context.join(a, flavor, dir_path, entry.name);
        const wanted = switch (mode) {
            .pi => at_root,
            .agents => !at_root,
        };
        if (entry.is_file and std.mem.endsWith(u8, entry.name, ".md") and wanted) {
            try out.append(a, full);
            continue;
        }
        if (!entry.is_dir) continue;
        try walk(a, full, mode, root, out);
    }
}

/// `loadSkillFromFile`. A SKILL.md that cannot be used is reported and skipped; a loose file is
/// skipped silently.
fn loadFile(a: Allocator, path: []const u8, warnings: *std.ArrayList(Warning)) Error!?Skill {
    const declared = std.mem.eql(u8, pi_context.basename(flavor, path), "SKILL.md");
    const fs = pi_context.SysFs.fs();
    const bytes = fs.read_fn(fs.context, a, path, max_skill_bytes) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.TooLarge => {
            try warn(a, warnings, path, "skill file is larger than 4 MiB");
            return null;
        },
        error.Unreadable => {
            try warn(a, warnings, path, "failed to read skill file");
            return null;
        },
    };
    const text = try pi_context.decodeLossy(a, bytes);
    const parsed = pi_yaml.parse(a, text) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.UnsupportedSkillYaml => {
            if (declared) try warn(a, warnings, path, "unsupported front matter YAML form");
            return null;
        },
        error.SkillYamlLimitExceeded => {
            if (declared) try warn(a, warnings, path, "front matter exceeds pz YAML limits");
            return null;
        },
        error.InvalidYaml => {
            if (declared) try warn(a, warnings, path, "failed to parse skill front matter as YAML");
            return null;
        },
    };
    const fields = parsed.fields;
    const description: ?[]const u8 = switch (fields.description) {
        .string => |value| if (jstext.trim(value).len > 0) value else null,
        else => null,
    };
    const found = description orelse {
        if (declared) try warn(a, warnings, path, "description is required");
        return null;
    };
    const named: ?[]const u8 = switch (fields.name) {
        .string => |value| if (value.len > 0) value else null,
        else => null,
    };
    const dir_name = pi_context.basename(flavor, pi_context.dirname(flavor, path));
    return .{
        .name = named orelse dir_name,
        .description = found,
        .file_path = path,
        .body = parsed.body,
        .disable_model_invocation = switch (fields.disable_model_invocation) {
            .boolean => |value| value,
            else => false,
        },
    };
}

const Candidate = struct {
    path: []const u8,
    enabled: bool,
    resource_order: ?ResourceOrder,
    source_index: usize,
    entry_index: usize,

    fn replaces(next: Candidate, previous: Candidate) bool {
        if (next.resource_order) |order| {
            const earlier = previous.resource_order orelse return false;
            return @intFromEnum(order) < @intFromEnum(earlier);
        }
        // --skill is merged after filtering disabled resource paths, not into the resource
        // accumulator. It can load a disabled file, but not duplicate an enabled one.
        return !previous.enabled;
    }

    fn less(_: void, lhs: Candidate, rhs: Candidate) bool {
        if (lhs.source_index != rhs.source_index) return lhs.source_index < rhs.source_index;
        return lhs.entry_index < rhs.entry_index;
    }
};

/// `loadSkills` over `sources`, in final precedence order. Preserve the accumulator's
/// first-insertion ownership of identical files before applying first-name-wins. Paths
/// are made native (`C:/x` becomes `C:\x` on Windows), as Pi prints them.
pub fn load(backing: Allocator, sources: []const Source) Error!Loaded {
    var arena = std.heap.ArenaAllocator.init(backing);
    errdefer arena.deinit();
    const a = arena.allocator();
    var skills: std.ArrayList(Skill) = .empty;
    var warnings: std.ArrayList(Warning) = .empty;
    var candidates: std.ArrayList(Candidate) = .empty;
    var seen: std.StringHashMapUnmanaged(usize) = .empty;
    for (sources, 0..) |source, source_index| {
        const path = pi_context.normalize(a, flavor, source.path) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.InvalidPath => {
                try warn(a, &warnings, source.path, "skill path is not absolute");
                continue;
            },
        };
        var entries: std.ArrayList([]const u8) = .empty;
        switch (kindOf(path)) {
            .none => {
                try warn(a, &warnings, path, "skill path does not exist");
                continue;
            },
            .dir => try walk(a, path, source.mode, path, &entries),
            .file => {
                if (!std.mem.endsWith(u8, path, ".md")) {
                    try warn(a, &warnings, path, "skill path is not a markdown file");
                    continue;
                }
                try entries.append(a, path);
            },
            .other => {
                try warn(a, &warnings, path, "skill path is not a markdown file");
                continue;
            },
        }
        for (entries.items, 0..) |entry, entry_index| {
            const candidate: Candidate = .{
                .path = entry,
                .enabled = if (source.overrides) |overrides| try applyExactOverrides(a, entry, overrides, source.enabled) else source.enabled,
                .resource_order = source.resource_order,
                .source_index = source_index,
                .entry_index = entry_index,
            };
            if (seen.get(entry)) |index| {
                if (candidate.replaces(candidates.items[index])) candidates.items[index] = candidate;
            } else {
                try seen.put(a, entry, candidates.items.len);
                try candidates.append(a, candidate);
            }
        }
    }
    std.mem.sort(Candidate, candidates.items, {}, Candidate.less);
    for (candidates.items) |candidate| {
        if (!candidate.enabled) continue;
        var skill = (try loadFile(a, candidate.path, &warnings)) orelse continue;
        skill.origin = sources[candidate.source_index].origin;
        var clash = false;
        for (skills.items) |earlier| {
            if (std.mem.eql(u8, earlier.name, skill.name)) clash = true;
        }
        if (clash) {
            const message = try std.fmt.allocPrint(a, "name \"{s}\" collision", .{skill.name});
            try warn(a, &warnings, skill.file_path, message);
            continue;
        }
        try skills.append(a, skill);
    }
    const skill_slice = try skills.toOwnedSlice(a);
    const warning_slice = try warnings.toOwnedSlice(a);
    return .{ .arena = arena, .skills = skill_slice, .warnings = warning_slice };
}
