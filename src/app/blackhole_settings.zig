//! The settings of the owner's `pi-blackhole` 0.5.3 overlay (row P17, part D):
//! what `/blackhole settings` edits and how it reads and writes the config files.
//!
//! The package builds its settings with pi-base's `ConfigManager`
//! (`src/pi-base/blackhole-settings.ts:31-514`, `src/pi-base/config-manager.ts`):
//!
//!   * a layered config: the defaults, the global file
//!     (`<agent dir>/pi-blackhole/pi-blackhole-config.json`), the project file
//!     (`<cwd>/.pi/pi-blackhole-config.json`), the `PI_BLACKHOLE_*` environment
//!     (`config-manager.ts:429-598`, `src/core/config-env.ts`);
//!   * `validate` (`blackhole-settings.ts:364-511`): the threshold knobs are
//!     scrubbed, numbers clamped, the dropper thresholds and the pool target
//!     put back in range;
//!   * a diff-based `save` (`config-manager.ts:686-761`): only the keys that
//!     differ from the file are written, the keys the package does not know
//!     are kept, a threshold set back to 0 leaves the file, and the result is
//!     `JSON.stringify(data, null, 2)` and a newline;
//!   * `resetScope` (known keys removed, unknown keys kept, the file deleted
//!     when nothing is left) and `deleteScope`;
//!   * `inspect` (`:601-683`): which layer each key comes from.
//!
//! The field list is generated from the package's own `fields()`
//! (`blackhole_settings_fields.zig`); the layering, the validation and the
//! file operations are replayed against the package's own `ConfigManager`
//! (`blackhole_settings_oracle.json`).
const std = @import("std");
const iog = @import("iog");
const table = @import("blackhole_settings_fields.zig");

const Allocator = std.mem.Allocator;
const Value = std.json.Value;
const ObjectMap = std.json.ObjectMap;

pub const Field = table.Field;
pub const Kind = table.Kind;
pub const fields = table.fields;
pub const defaults_keys = table.defaults_keys;
// This is an editable override even though the package has no default for it.
pub const idle_key = "providerIdleTimeoutMs";
const writable_keys = table.defaults_keys ++ [_][]const u8{idle_key};
pub const env_vars = table.env_vars;
pub const config_dir = "pi-blackhole";
pub const config_file = "pi-blackhole-config.json";

pub const Scope = enum {
    global,
    project,
    session,

    pub fn label(self: Scope) []const u8 {
        return switch (self) {
            .global => "Global",
            .project => "Project Local",
            .session => "Session",
        };
    }
};

/// `ConfigLayer` (`config-manager.ts:105`), in the package's precedence order
/// from lowest to highest.
pub const Layer = enum {
    defaults,
    global,
    project,
    env,
    session,

    /// `SCOPE_LABELS` (`config-flow.ts:57-63`).
    pub fn label(self: Layer) []const u8 {
        return switch (self) {
            .defaults => "default",
            .global => "Global",
            .project => "Project Local",
            .env => "env",
            .session => "Session",
        };
    }
};

/// The live session layer, persisted independently of model text.
pub const Session = struct {
    context: *anyopaque,
    available_fn: *const fn (*anyopaque) bool,
    read_fn: *const fn (*anyopaque, Allocator) anyerror!ObjectMap,
    save_fn: *const fn (*anyopaque, ObjectMap) anyerror!void,

    pub fn available(self: Session) bool { return self.available_fn(self.context); }
    pub fn read(self: Session, arena: Allocator) !ObjectMap { return self.read_fn(self.context, arena); }
    pub fn save(self: Session, config: ObjectMap) !void { return self.save_fn(self.context, config); }
};

/// Where the two config files live.
pub const Paths = struct {
    /// `<agent dir>/pi-blackhole`.
    global_dir: []const u8,
    /// `<cwd>/.pi`; null without a cwd.
    project_dir: ?[]const u8 = null,
    session: ?Session = null,

    pub fn dirOf(self: Paths, scope: Scope) ?[]const u8 {
        return switch (scope) {
            .global => self.global_dir,
            .project => self.project_dir,
            .session => null,
        };
    }
};

/// The process environment, as the package reads it with `process.env`.
pub const Env = struct {
    map: ?*const std.process.Environ.Map = null,

    pub fn get(self: Env, name: []const u8) ?[]const u8 {
        const map = self.map orelse return null;
        return map.get(name);
    }
};

// ---------------------------------------------------------------------------
// JSON values, the way JavaScript reads them.
// ---------------------------------------------------------------------------

/// `typeof v === "number"` and the number.
pub fn numberOf(v: ?Value) ?f64 {
    const value = v orelse return null;
    return switch (value) {
        .integer => |n| @floatFromInt(n),
        .float => |f| f,
        else => null,
    };
}

fn isInteger(n: f64) bool {
    return std.math.isFinite(n) and @floor(n) == n;
}

fn isPlainObject(v: ?Value) bool {
    return if (v) |value| value == .object else false;
}

/// `Value` of a number: an integral one prints without a fraction.
pub fn numberValue(n: f64) Value {
    if (isInteger(n) and @abs(n) < 9.0e15) return .{ .integer = @intFromFloat(n) };
    return .{ .float = n };
}

/// `deepEqual` (`src/pi-base/config.ts:352-420`).
pub fn deepEqual(a: ?Value, b: ?Value) bool {
    if (a == null or b == null) return a == null and b == null;
    const x = a.?;
    const y = b.?;
    if (numberOf(x)) |nx| {
        if (numberOf(y)) |ny| return nx == ny;
        return false;
    }
    if (std.meta.activeTag(x) != std.meta.activeTag(y)) return false;
    return switch (x) {
        .null => true,
        .bool => |v| v == y.bool,
        .string => |v| std.mem.eql(u8, v, y.string),
        .number_string => |v| std.mem.eql(u8, v, y.number_string),
        .array => |v| blk: {
            if (v.items.len != y.array.items.len) break :blk false;
            for (v.items, y.array.items) |p, q| if (!deepEqual(p, q)) break :blk false;
            break :blk true;
        },
        .object => |v| blk: {
            if (v.count() != y.object.count()) break :blk false;
            var it = v.iterator();
            while (it.next()) |entry| {
                const other = y.object.get(entry.key_ptr.*) orelse break :blk false;
                if (!deepEqual(entry.value_ptr.*, other)) break :blk false;
            }
            break :blk true;
        },
        else => false,
    };
}

const protected_keys = [_][]const u8{ "__proto__", "constructor", "prototype" };

fn isProtected(key: []const u8) bool {
    for (protected_keys) |p| if (std.mem.eql(u8, p, key)) return true;
    return false;
}

pub fn cloneObject(arena: Allocator, src: ObjectMap) Allocator.Error!ObjectMap {
    var out: ObjectMap = .empty;
    var it = src.iterator();
    while (it.next()) |entry| try out.put(arena, entry.key_ptr.*, entry.value_ptr.*);
    return out;
}

/// `deepMerge` (`src/pi-base/config.ts:200-232`): `null` overrides, plain objects
/// merge, everything else replaces.
pub fn deepMerge(arena: Allocator, base: ObjectMap, over: ObjectMap) Allocator.Error!ObjectMap {
    var result = try cloneObject(arena, base);
    var it = over.iterator();
    while (it.next()) |entry| {
        const key = entry.key_ptr.*;
        if (isProtected(key)) continue;
        const value = entry.value_ptr.*;
        if (value == .null) {
            try result.put(arena, key, .{ .null = {} });
            continue;
        }
        if (result.get(key)) |existing| {
            if (existing == .object and value == .object) {
                try result.put(arena, key, .{ .object = try deepMerge(arena, existing.object, value.object) });
                continue;
            }
        }
        try result.put(arena, key, value);
    }
    return result;
}

// ---------------------------------------------------------------------------
// The files.
// ---------------------------------------------------------------------------

fn filePath(arena: Allocator, dir: []const u8) Allocator.Error![]const u8 {
    return std.fs.path.join(arena, &.{ dir, config_file });
}

/// Why a settings file that exists could not be used. Only a missing file is
/// absence; every other unreadable or malformed file is a failure, so a save
/// or reset built on "no file" can never silently discard its contents.
pub const ReadError = error{ ConfigUnreadable, ConfigMalformed } || Allocator.Error;

/// `readConfig` (`config.ts:96-133`), strict: the file's object, or null only
/// when the file is absent. An unreadable file is `ConfigUnreadable`, an
/// empty, non-JSON or non-object file is `ConfigMalformed`.
pub fn readConfig(arena: Allocator, dir: []const u8) ReadError!?ObjectMap {
    const path = try filePath(arena, dir);
    if (@import("builtin").is_test and test_fault == .read) return error.ConfigUnreadable;
    const file = iog.openFileAbsolute(path, .{}) catch |err| switch (err) {
        error.FileNotFound => return null,
        else => return error.ConfigUnreadable,
    };
    defer iog.close(file);
    const raw = iog.readFileAllocHandle(arena, file, 8 * 1024 * 1024) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.ConfigUnreadable,
    };
    const trimmed = std.mem.trim(u8, raw, " \t\r\n\x0b\x0c");
    if (trimmed.len == 0) return error.ConfigMalformed;
    const parsed = std.json.parseFromSliceLeaky(Value, arena, trimmed, .{}) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.ConfigMalformed,
    };
    if (parsed != .object) return error.ConfigMalformed;
    return parsed.object;
}

pub fn fileExists(arena: Allocator, dir: []const u8) bool {
    const path = filePath(arena, dir) catch return false;
    return iog.pathExistsAbsolute(path);
}

fn makeDirs(path: []const u8) void {
    // `mkdirSync(dir, { recursive: true })` (`config.ts:152-170`): every prefix is
    // attempted and failures are ignored. `createDirAbsolute` asserts that its
    // argument is absolute, so prefixes that are not absolute are skipped instead
    // of handed to it: on Windows the first cuts of `C:\Users\me\.pi` are the drive
    // `C:` (and `\\` of a UNC root), which are rooted but not absolute, and pz
    // would panic where Node merely creates nothing. On POSIX every prefix of an
    // absolute path is absolute, so the Linux behaviour is unchanged.
    var i: usize = 1;
    while (i <= path.len) : (i += 1) {
        if (i != path.len and path[i] != '/' and path[i] != '\\') continue;
        const prefix = path[0..i];
        if (!std.fs.path.isAbsolute(prefix)) continue;
        iog.makeDirAbsolute(prefix) catch {};
    }
}

/// `JSON.stringify(data, null, 2)`: pretty JSON with two spaces; numbers that
/// hold an integer print as one.
pub fn stringify(arena: Allocator, data: ObjectMap) Allocator.Error![]u8 {
    const normalized = try normalizeNumbers(arena, .{ .object = data });
    return std.json.Stringify.valueAlloc(arena, normalized, .{ .whitespace = .indent_2 });
}

fn normalizeNumbers(arena: Allocator, v: Value) Allocator.Error!Value {
    switch (v) {
        .float => |f| return numberValue(f),
        .array => |a| {
            var out: std.json.Array = .init(arena);
            for (a.items) |item| try out.append(try normalizeNumbers(arena, item));
            return .{ .array = out };
        },
        .object => |o| {
            var out: ObjectMap = .empty;
            var it = o.iterator();
            while (it.next()) |entry| try out.put(arena, entry.key_ptr.*, try normalizeNumbers(arena, entry.value_ptr.*));
            return .{ .object = out };
        },
        else => return v,
    }
}

pub const WriteError = error{ConfigWriteFailed} || Allocator.Error;

pub fn problem(err: anyerror) ?[]const u8 {
    return switch (err) {
        error.ConfigUnreadable => "Cannot read " ++ config_file ++ ". Check access and size.",
        error.ConfigMalformed => "Invalid " ++ config_file ++ ". Fix the JSON object before saving.",
        error.ConfigWriteFailed => "Cannot save " ++ config_file ++ ". Check write permissions and space.",
        error.ConfigDeleteFailed => "Cannot delete " ++ config_file ++ ". Check directory permissions.",
        else => null,
    };
}

// Keep fault injection local to the test thread.
pub threadlocal var test_fault: enum { none, read, before_replace, delete } = .none;

fn replaceConfig(path: []const u8, text: []const u8) !void {
    const io = iog.get();
    var dir = try iog.cwd().openDir(io, path, .{});
    defer dir.close(io);
    const permissions: std.Io.File.Permissions = if (dir.openFile(io, config_file, .{
        .mode = .read_write,
        .follow_symlinks = false,
    })) |file| blk: {
        defer iog.close(file);
        break :blk (try file.stat(io)).permissions;
    } else |err| switch (err) {
        error.FileNotFound => .default_file,
        else => return err,
    };
    var replacement = try dir.createFileAtomic(io, config_file, .{ .replace = true, .permissions = permissions });
    defer replacement.deinit(io);
    try iog.fileWriteAll(replacement.file, text);
    try iog.fileWriteAll(replacement.file, "\n");
    try replacement.file.sync(io);
    if (@import("builtin").is_test and test_fault == .before_replace) return error.Interrupted;
    try replacement.replace(io);
}

pub fn writeConfig(arena: Allocator, dir: []const u8, data: ObjectMap) WriteError!void {
    const text = try stringify(arena, data);
    makeDirs(dir);
    replaceConfig(dir, text) catch return error.ConfigWriteFailed;
}

pub fn deleteConfig(arena: Allocator, dir: []const u8) !void {
    const path = try filePath(arena, dir);
    if (@import("builtin").is_test and test_fault == .delete) return error.ConfigDeleteFailed;
    iog.deleteFileAbsolute(path) catch |err| switch (err) {
        error.FileNotFound => return,
        else => return error.ConfigDeleteFailed,
    };
}

// ---------------------------------------------------------------------------
// The defaults.
// ---------------------------------------------------------------------------

/// `DEFAULTS` (`src/core/unified-config.ts:257-306`), without the optional
/// thresholds that are undefined.
pub fn defaults(arena: Allocator) Allocator.Error!ObjectMap {
    const parsed = std.json.parseFromSliceLeaky(Value, arena, table.defaults_json, .{}) catch return error.OutOfMemory;
    return parsed.object;
}

pub fn isKnownKey(key: []const u8) bool {
    return std.mem.eql(u8, key, idle_key) or hasDefault(key);
}

fn hasDefault(key: []const u8) bool {
    for (table.defaults_keys) |known| if (std.mem.eql(u8, known, key)) return true;
    return false;
}

pub fn fieldOf(key: []const u8) ?*const Field {
    for (&fields) |*field| if (std.mem.eql(u8, field.key, key)) return field;
    return null;
}

// ---------------------------------------------------------------------------
// Validation (`blackhole-settings.ts:364-511`, `unified-config.ts:330-503`).
// ---------------------------------------------------------------------------

const legacy_scaffold_compact_after_tokens: f64 = 81_000;

fn isFixedTokenThreshold(v: ?Value) bool {
    const n = numberOf(v) orelse return false;
    return isInteger(n) and n > 0;
}

fn isWindowRatio(v: ?Value) bool {
    const n = numberOf(v) orelse return false;
    return std.math.isFinite(n) and n > 0 and n <= 1;
}

/// `parsePresetDefinitions` (`unified-config.ts:429-476`): invalid presets are
/// dropped, the anchors sorted by window with the last of a window kept.
fn parsePresetDefinitions(arena: Allocator, v: ?Value) Allocator.Error!?ObjectMap {
    const value = v orelse return null;
    if (value != .object) return null;
    var out: ObjectMap = .empty;
    var it = value.object.iterator();
    while (it.next()) |entry| {
        const name = entry.key_ptr.*;
        if (name.len == 0) continue;
        const body = entry.value_ptr.*;
        if (body != .array) continue;
        const Anchor = struct { window: f64, ratio: f64 };
        var anchors: std.ArrayList(Anchor) = .empty;
        for (body.array.items) |a| {
            if (a != .object) continue;
            const window = numberOf(a.object.get("window")) orelse continue;
            if (!(isInteger(window) and window > 0)) continue;
            const ratio = numberOf(a.object.get("ratio")) orelse continue;
            if (!(std.math.isFinite(ratio) and ratio > 0 and ratio <= 1)) continue;
            try anchors.append(arena, .{ .window = window, .ratio = ratio });
        }
        if (anchors.items.len == 0) continue;
        std.sort.block(Anchor, anchors.items, {}, struct {
            fn less(_: void, x: Anchor, y: Anchor) bool {
                return x.window < y.window;
            }
        }.less);
        var deduped: std.json.Array = .init(arena);
        var last_window: ?f64 = null;
        var kept: std.ArrayList(Anchor) = .empty;
        for (anchors.items) |anchor| {
            if (last_window != null and last_window.? == anchor.window) {
                kept.items[kept.items.len - 1] = anchor;
            } else {
                try kept.append(arena, anchor);
            }
            last_window = anchor.window;
        }
        for (kept.items) |anchor| {
            var obj: ObjectMap = .empty;
            try obj.put(arena, "window", numberValue(anchor.window));
            try obj.put(arena, "ratio", numberValue(anchor.ratio));
            try deduped.append(.{ .object = obj });
        }
        try out.put(arena, name, .{ .array = deduped });
    }
    if (out.count() == 0) return null;
    return out;
}

/// `nonNegativeInt` (`src/core/unified-config.ts:520-530`) accepts a finite
/// nonnegative integer. Zero disables the limit.
/// A value that cannot reach the worker must not mask a lower layer.
/// Use the same bound in the loader, source display and runtime parser.
pub fn idleMillis(value: ?Value) ?u64 {
    const v = value orelse return null;
    return switch (v) {
        .integer => |i| if (i >= 0) @intCast(i) else null,
        .float => |f| if (std.math.isFinite(f) and f >= 0 and @floor(f) == f and
            f < 18446744073709551616.0)
            @intFromFloat(f)
        else
            null,
        else => null,
    };
}

fn provides(layer: ObjectMap, key: []const u8) bool {
    if (std.mem.eql(u8, key, idle_key)) return idleMillis(layer.get(key)) != null;
    return layer.contains(key);
}

fn mergeLayer(arena: Allocator, base: ObjectMap, layer: ObjectMap) Allocator.Error!ObjectMap {
    if (!layer.contains(idle_key) or provides(layer, idle_key)) return deepMerge(arena, base, layer);
    var clean = try cloneObject(arena, layer);
    _ = clean.orderedRemove(idle_key);
    return deepMerge(arena, base, clean);
}

/// `normalizeThresholdKnobs` (`unified-config.ts:478-503`).
fn normalizeThresholdKnobs(arena: Allocator, rec: *ObjectMap) Allocator.Error!void {
    const tokens = rec.get("compactAfterTokens");
    if (!isFixedTokenThreshold(tokens) or numberOf(tokens).? == legacy_scaffold_compact_after_tokens) _ = rec.orderedRemove("compactAfterTokens");
    if (!isWindowRatio(rec.get("compactAfterRatio"))) _ = rec.orderedRemove("compactAfterRatio");
    if (!isFixedTokenThreshold(rec.get("compactReserveTokens"))) _ = rec.orderedRemove("compactReserveTokens");
    const preset = rec.get("compactAfterPreset");
    if (preset == null or preset.? != .string or preset.?.string.len == 0) _ = rec.orderedRemove("compactAfterPreset");
    if (try parsePresetDefinitions(arena, rec.get("compactAfterPresets"))) |presets| {
        try rec.put(arena, "compactAfterPresets", .{ .object = presets });
    } else {
        _ = rec.orderedRemove("compactAfterPresets");
    }
    if (!provides(rec.*, idle_key)) _ = rec.orderedRemove(idle_key);
}

fn lowerTrim(arena: Allocator, raw: []const u8) Allocator.Error![]u8 {
    return std.ascii.allocLowerString(arena, std.mem.trim(u8, raw, " \t\r\n\x0b\x0c"));
}

fn isTruthyWord(word: []const u8) bool {
    for ([_][]const u8{ "1", "true", "yes", "on" }) |w| if (std.mem.eql(u8, w, word)) return true;
    return false;
}

fn isFalsyWord(word: []const u8) bool {
    for ([_][]const u8{ "0", "false", "no", "off" }) |w| if (std.mem.eql(u8, w, word)) return true;
    return false;
}

/// `validate` of `blackhole-settings.ts:364-511`. The legacy-key migration at the
/// top of the package's function runs only when neither `compaction` nor
/// `compactionEngine` is present, which a merged config never lacks.
pub fn validate(arena: Allocator, raw: ObjectMap, env: Env) Allocator.Error!ObjectMap {
    var parsed = try cloneObject(arena, raw);

    // The legacy passive environment variables (highest priority).
    const passive = env.get("PI_BLACKHOLE_PASSIVE") orelse env.get("PI_VCC_OM_PASSIVE") orelse env.get("PI_OBSERVATIONAL_MEMORY_PASSIVE");
    if (passive) |text| {
        const word = try lowerTrim(arena, text);
        if (isTruthyWord(word)) {
            try parsed.put(arena, "compaction", .{ .string = "off" });
            try parsed.put(arena, "memory", .{ .bool = false });
        } else if (isFalsyWord(word)) {
            if (raw.get("passive")) |p| {
                if (p == .bool and p.bool) {
                    _ = parsed.orderedRemove("compaction");
                    _ = parsed.orderedRemove("memory");
                }
            }
        }
    }

    try normalizeThresholdKnobs(arena, &parsed);

    // `{ ...DEFAULTS, ...parsed }`.
    const base = try defaults(arena);
    var merged = try cloneObject(arena, base);
    var it = parsed.iterator();
    while (it.next()) |entry| try merged.put(arena, entry.key_ptr.*, entry.value_ptr.*);

    const required = [_][]const u8{
        "observeAfterTokens",         "reflectAfterTokens",       "retainedToolOutputMaxTokens",
        "observationsPoolMaxTokens",  "reflectionsPoolMaxTokens", "observationsPoolTargetTokens",
        "reflectorInputMaxTokens",    "dropperInputMaxTokens",    "observerChunkMaxTokens",
        "observerPreambleMaxTokens",  "agentMaxTurns",
    };
    for (required) |key| {
        const min_value: f64 = if (std.mem.eql(u8, key, "observerPreambleMaxTokens") or std.mem.eql(u8, key, "reflectionsPoolMaxTokens")) 0 else 1;
        const needs_integer = std.mem.eql(u8, key, "retainedToolOutputMaxTokens") or std.mem.eql(u8, key, "reflectionsPoolMaxTokens");
        const n = numberOf(merged.get(key));
        const bad = n == null or !std.math.isFinite(n.?) or (needs_integer and !isInteger(n.?)) or n.? < min_value;
        if (bad) try merged.put(arena, key, base.get(key) orelse .{ .null = {} });
    }
    for ([_][]const u8{ "dropperPressureThreshold", "dropperPoolFullnessThreshold" }) |key| {
        const n = numberOf(merged.get(key));
        if (n == null or !std.math.isFinite(n.?) or n.? <= 0 or n.? > 1) try merged.put(arena, key, base.get(key) orelse .{ .null = {} });
    }
    const target = numberOf(merged.get("observationsPoolTargetTokens"));
    const max = numberOf(merged.get("observationsPoolMaxTokens")).?;
    if (target == null or target.? >= max) try merged.put(arena, "observationsPoolTargetTokens", numberValue(@floor(max / 2)));
    return merged;
}

// ---------------------------------------------------------------------------
// The environment layer (`src/core/config-env.ts`).
// ---------------------------------------------------------------------------

const Parse = enum {
    boolean,
    positive_int,
    float,
    ratio,
    non_negative_int,
    nonempty_string,
    string_list,
    enum_compaction,
    enum_engine,
    enum_summary,
    enum_midrun,
    /// `compactAfterTokens` / `compactReserveTokens`: `Number(raw)` a positive integer.
    positive_number_int,
};

/// How the package reads the variable of a key: by the type of its default
/// (`applyEnvOverrides`, `config-env.ts:29-70`) or by a parser of its own.
fn parseKind(key: []const u8) Parse {
    const eql = std.mem.eql;
    if (eql(u8, key, "compactAfterTokens") or eql(u8, key, "compactReserveTokens")) return .positive_number_int;
    if (eql(u8, key, "compactAfterRatio") or eql(u8, key, "dropperPressureThreshold") or eql(u8, key, "dropperPoolFullnessThreshold")) return .ratio;
    if (eql(u8, key, "compactAfterPreset")) return .nonempty_string;
    if (eql(u8, key, "reflectionsPoolMaxTokens") or eql(u8, key, idle_key)) return .non_negative_int;
    if (eql(u8, key, "skipForProviders")) return .string_list;
    if (eql(u8, key, "compaction")) return .enum_compaction;
    if (eql(u8, key, "compactionEngine")) return .enum_engine;
    if (eql(u8, key, "compactionSummaryMode")) return .enum_summary;
    if (eql(u8, key, "midRunCompaction")) return .enum_midrun;
    for ([_][]const u8{ "memory", "debug", "debugLog", "sessionFallback", "fullFoldAlways" }) |b| if (eql(u8, key, b)) return .boolean;
    if (eql(u8, key, "observerPreambleMaxTokens")) return .float;
    return .positive_int;
}

/// `Number(raw)` for a decimal, hexadecimal, octal or binary literal.
pub fn jsNumber(raw: []const u8) ?f64 {
    const s = std.mem.trim(u8, raw, " \t\r\n\x0b\x0c");
    if (s.len == 0) return 0;
    if (std.mem.indexOfScalar(u8, s, '_') != null) return null;
    if (s.len > 2 and s[0] == '0') {
        const base: ?u8 = switch (s[1]) {
            'x', 'X' => 16,
            'o', 'O' => 8,
            'b', 'B' => 2,
            else => null,
        };
        if (base) |b| {
            const n = std.fmt.parseInt(u64, s[2..], b) catch return null;
            return @floatFromInt(n);
        }
    }
    if (std.mem.eql(u8, s, "Infinity") or std.mem.eql(u8, s, "+Infinity")) return std.math.inf(f64);
    if (std.mem.eql(u8, s, "-Infinity")) return -std.math.inf(f64);
    for (s) |c| {
        if (!((c >= '0' and c <= '9') or c == '.' or c == 'e' or c == 'E' or c == '+' or c == '-')) return null;
    }
    return std.fmt.parseFloat(f64, s) catch null;
}

/// `Number.parseFloat(raw)`: the longest numeric prefix.
fn jsParseFloat(raw: []const u8) ?f64 {
    const s = std.mem.trimStart(u8, raw, " \t\r\n\x0b\x0c");
    var i: usize = 0;
    if (i < s.len and (s[i] == '+' or s[i] == '-')) i += 1;
    const digits_start = i;
    while (i < s.len and s[i] >= '0' and s[i] <= '9') i += 1;
    var any = i > digits_start;
    if (i < s.len and s[i] == '.') {
        i += 1;
        const frac_start = i;
        while (i < s.len and s[i] >= '0' and s[i] <= '9') i += 1;
        any = any or i > frac_start;
    }
    if (!any) return null;
    if (i < s.len and (s[i] == 'e' or s[i] == 'E')) {
        var j = i + 1;
        if (j < s.len and (s[j] == '+' or s[j] == '-')) j += 1;
        const exp_start = j;
        while (j < s.len and s[j] >= '0' and s[j] <= '9') j += 1;
        if (j > exp_start) i = j;
    }
    return std.fmt.parseFloat(f64, s[0..i]) catch null;
}

/// `Number.parseInt(raw, 10)`.
fn jsParseInt(raw: []const u8) ?f64 {
    const s = std.mem.trimStart(u8, raw, " \t\r\n\x0b\x0c");
    var i: usize = 0;
    if (i < s.len and (s[i] == '+' or s[i] == '-')) i += 1;
    const start = i;
    while (i < s.len and s[i] >= '0' and s[i] <= '9') i += 1;
    if (i == start) return null;
    return std.fmt.parseFloat(f64, s[0..i]) catch null;
}

/// The value one variable gives a key, when it parses (`parse(raw) !== undefined`).
fn envValue(arena: Allocator, kind: Parse, raw_in: []const u8) Allocator.Error!?Value {
    const raw = std.mem.trim(u8, raw_in, " \t\r\n\x0b\x0c");
    if (raw.len == 0) return null;
    switch (kind) {
        .boolean => {
            const word = try lowerTrim(arena, raw);
            if (isTruthyWord(word)) return .{ .bool = true };
            if (isFalsyWord(word)) return .{ .bool = false };
            return null;
        },
        .positive_int => {
            const n = jsParseInt(raw) orelse return null;
            return if (n > 0) numberValue(n) else null;
        },
        .float => {
            const n = jsParseFloat(raw) orelse return null;
            return if (std.math.isFinite(n)) numberValue(n) else null;
        },
        .positive_number_int => {
            const n = jsNumber(raw) orelse return null;
            return if (isInteger(n) and n > 0) numberValue(n) else null;
        },
        .non_negative_int => {
            const n = jsNumber(raw) orelse return null;
            return if (isInteger(n) and n >= 0) numberValue(n) else null;
        },
        .ratio => {
            const n = jsParseFloat(raw) orelse return null;
            return if (std.math.isFinite(n) and n > 0 and n <= 1) numberValue(n) else null;
        },
        .nonempty_string => return .{ .string = try arena.dupe(u8, raw) },
        .string_list => {
            var list: std.json.Array = .init(arena);
            var it = std.mem.splitScalar(u8, raw, ',');
            while (it.next()) |part| {
                const t = std.mem.trim(u8, part, " \t\r\n\x0b\x0c");
                if (t.len > 0) try list.append(.{ .string = try arena.dupe(u8, t) });
            }
            return .{ .array = list };
        },
        .enum_compaction, .enum_engine, .enum_summary, .enum_midrun => {
            const word = try lowerTrim(arena, raw);
            const options: []const []const u8 = switch (kind) {
                .enum_compaction => &.{ "auto", "manual", "off" },
                .enum_engine => &.{ "blackhole", "pi-default" },
                .enum_summary => &.{ "default", "append" },
                else => &.{ "resume", "pause", "off" },
            };
            for (options) |option| if (std.mem.eql(u8, option, word)) return .{ .string = option };
            return null;
        },
    }
}

/// `applyEnvOverrides` (`config-env.ts:29-70`): a variable that is set and
/// parses gives its key a new value. The string forms (a boolean, a positive
/// integer) write the key even when the variable is unset, with the key's
/// value or its default.
pub fn applyEnvOverrides(arena: Allocator, config: ObjectMap, env: Env) Allocator.Error!ObjectMap {
    var result = try cloneObject(arena, config);
    const base = try defaults(arena);
    for (table.env_vars) |pair| {
        const key = pair[0];
        const kind = parseKind(key);
        const raw = env.get(pair[1]);
        const is_string_form = kind == .boolean or kind == .positive_int;
        if (is_string_form) {
            // `result[key] ?? default`: a null counts as absent.
            var current = result.get(key);
            if (current == null or current.? == .null) current = base.get(key);
            if (raw) |text| {
                if (try envValue(arena, kind, text)) |value| {
                    try result.put(arena, key, value);
                    continue;
                }
            }
            if (current) |c| try result.put(arena, key, c);
            continue;
        }
        const text = raw orelse continue;
        if (try envValue(arena, kind, text)) |value| {
            if (std.mem.eql(u8, key, idle_key) and idleMillis(value) == null) continue;
            try result.put(arena, key, value);
        }
    }
    return result;
}

/// Which keys a set variable reaches: `_envKeyIsActive` (`config-manager.ts:700-747`).
fn inspectedEnvValue(arena: Allocator, key: []const u8, var_name: []const u8, env: Env) Allocator.Error!?Value {
    const raw = env.get(var_name) orelse return null;
    return envValue(arena, parseKind(key), raw);
}

// ---------------------------------------------------------------------------
// The layers.
// ---------------------------------------------------------------------------

/// `layerValues(scope)` (`config-manager.ts:339-418`): the config up to and
/// including a layer, with the live session taking precedence over env.
pub fn layerValues(arena: Allocator, paths: Paths, env: Env, scope: Layer) anyerror!ObjectMap {
    return readLayer(arena, paths, env, scope, false);
}

/// Use the current scope's optional value while editing. Materializing a
/// lower layer here would pin it on the next unrelated Save.
pub fn editValues(arena: Allocator, paths: Paths, env: Env, scope: Layer) anyerror!ObjectMap {
    return readLayer(arena, paths, env, scope, true);
}

fn readLayer(arena: Allocator, paths: Paths, env: Env, scope: Layer, editing: bool) anyerror!ObjectMap {
    var result = try defaults(arena);
    if (scope == .defaults) return validate(arena, result, env);
    if (try readConfig(arena, paths.global_dir)) |global| result = try mergeLayer(arena, result, global);
    if (scope == .global) return validate(arena, result, env);
    if (editing and scope == .project) _ = result.orderedRemove(idle_key);
    if (paths.project_dir) |dir| {
        if (try readConfig(arena, dir)) |project| result = try mergeLayer(arena, result, project);
    }
    if (scope == .project) return validate(arena, result, env);
    result = try applyEnvOverrides(arena, result, env);
    if (editing and scope == .session) _ = result.orderedRemove(idle_key);
    if (scope == .session) if (paths.session) |session| {
        result = try mergeLayer(arena, result, try session.read(arena));
    };
    return validate(arena, result, env);
}

/// A warning of a loaded value (`ConfigLoadWarning`, `config-manager.ts:89-96`).
pub const Warning = struct {
    key: []const u8,
    message: []const u8,
};

pub const Loaded = struct {
    config: ObjectMap,
    warnings: []const Warning,

    /// Apply the selected session layer after environment overrides.
    pub fn applySession(self: *Loaded, arena: Allocator, layer: ObjectMap, env: Env) Allocator.Error!void {
        self.config = try validate(arena, try mergeLayer(arena, self.config, layer), env);
    }
};

/// `loadWithWarnings` (`config-manager.ts:438-475`): the effective config.
pub fn loadWithWarnings(arena: Allocator, paths: Paths, env: Env) anyerror!Loaded {
    var loaded = try defaults(arena);
    var warnings: std.ArrayList(Warning) = .empty;
    // Let sessions open while identifying the broken scope. Mutations and
    // inspection still require a successful read.
    for ([_]?[]const u8{ paths.global_dir, paths.project_dir }, [_][]const u8{ "global", "project" }) |maybe_dir, scope| {
        const dir = maybe_dir orelse continue;
        const layer = readConfig(arena, dir) catch |err| {
            const message = problem(err) orelse return err;
            try warnings.append(arena, .{ .key = scope, .message = try std.fmt.allocPrint(arena, "{s}: {s}", .{ scope, message }) });
            continue;
        };
        if (layer) |values| loaded = try mergeLayer(arena, loaded, values);
    }
    const config = try validate(arena, loaded, env);
    for (&fields) |*field| {
        const value = fieldValue(config, field);
        if (validateFieldValue(arena, field, config, value)) |warning| {
            try warnings.append(arena, .{
                .key = field.key,
                .message = try std.fmt.allocPrint(arena, "\"{s}\": {s}", .{ field.label, warning }),
            });
        }
    }
    var result = Loaded{ .config = try applyEnvOverrides(arena, config, env), .warnings = warnings.items };
    if (paths.session) |session| try result.applySession(arena, try session.read(arena), env);
    return result;
}

/// The value a field shows (`value:` of `fields(cfg)`): the optional thresholds
/// show 0 when unset, the session fallback shows on.
pub fn fieldValue(cfg: ObjectMap, field: *const Field) ?Value {
    const raw = cfg.get(field.key);
    if (std.mem.eql(u8, field.key, "compactAfterTokens") or std.mem.eql(u8, field.key, "compactAfterRatio") or
        std.mem.eql(u8, field.key, "compactReserveTokens"))
    {
        if (raw == null or raw.? == .null) return .{ .integer = 0 };
        return raw;
    }
    if (std.mem.eql(u8, field.key, "sessionFallback") and (raw == null or raw.? == .null)) return .{ .bool = true };
    if (std.mem.eql(u8, field.key, "compactAfterPreset") and (raw == null or raw.? == .null)) return .{ .string = "default" };
    return raw;
}

/// The options of an enum field: the compaction presets are the built-in one
/// and the user's own (`effectivePresets`, `model-budget.ts:42-46`).
pub fn optionsOf(arena: Allocator, field: *const Field, cfg: ObjectMap) Allocator.Error![]const []const u8 {
    if (!std.mem.eql(u8, field.key, "compactAfterPreset")) return field.options;
    var names: std.ArrayList([]const u8) = .empty;
    try names.append(arena, "default");
    if (cfg.get("compactAfterPresets")) |presets| {
        if (presets == .object) {
            var it = presets.object.iterator();
            while (it.next()) |entry| {
                if (std.mem.eql(u8, entry.key_ptr.*, "default")) continue;
                try names.append(arena, entry.key_ptr.*);
            }
        }
    }
    return names.items;
}

/// The label of an option (`optionLabels`).
pub fn optionLabel(arena: Allocator, field: *const Field, option: []const u8) Allocator.Error![]const u8 {
    if (std.mem.eql(u8, field.key, "compactAfterPreset")) {
        if (std.mem.eql(u8, option, "default")) return field.option_labels[0];
        return std.fmt.allocPrint(arena, "{s} (custom preset)", .{option});
    }
    for (field.options, field.option_labels) |o, label| if (std.mem.eql(u8, o, option)) return label;
    return option;
}

/// `validateFieldValue` (`src/pi-base/settings/validate-field.ts:23-100`).
pub fn validateFieldValue(arena: Allocator, field: *const Field, cfg: ObjectMap, value: ?Value) ?[]const u8 {
    const v = value orelse return null;
    if (v == .null) return null;
    switch (field.kind) {
        .choice => {
            if (v != .string) return std.fmt.allocPrint(arena, "Must be a string, got {s}", .{typeofName(v)}) catch null;
            const options = optionsOf(arena, field, cfg) catch return null;
            for (options) |o| if (std.mem.eql(u8, o, v.string)) return null;
            const joined = std.mem.join(arena, ", ", options) catch return null;
            return std.fmt.allocPrint(arena, "Must be one of: {s}", .{joined}) catch null;
        },
        .toggle => {
            if (v != .bool) return std.fmt.allocPrint(arena, "Must be a boolean, got {s}", .{typeofName(v)}) catch null;
            return null;
        },
        .number => {
            const n = numberOf(v) orelse return std.fmt.allocPrint(arena, "Must be a finite number, got {s}", .{typeofName(v)}) catch null;
            if (!std.math.isFinite(n)) return "Must be a finite number";
            const idle = std.mem.eql(u8, field.key, idle_key);
            if ((idle or field.integer) and !isInteger(n)) return "Must be an integer";
            if (field.min) |min| if (n < min) return std.fmt.allocPrint(arena, "Must be at least {s}", .{jsNum(arena, min)}) catch null;
            if (field.max) |max| if (n > max) return std.fmt.allocPrint(arena, "Must be at most {s}", .{jsNum(arena, max)}) catch null;
            // Arrow keys step by a second. A typed timeout can be any whole millisecond.
            if (idle) return null;
            if (field.step) |step| if (step > 0) {
                const min = field.min orelse 0;
                const rem = @mod(n - min, step);
                if (rem > 1e-9 and step - rem > 1e-9) return std.fmt.allocPrint(arena, "Must be aligned to step {s}", .{jsNum(arena, step)}) catch null;
            };
            return null;
        },
    }
}

fn typeofName(v: Value) []const u8 {
    return switch (v) {
        .null => "object",
        .bool => "boolean",
        .integer, .float, .number_string => "number",
        .string => "string",
        .array, .object => "object",
    };
}

/// How JavaScript prints a number in a message.
pub fn jsNum(arena: Allocator, n: f64) []const u8 {
    if (isInteger(n) and @abs(n) < 1e15) return std.fmt.allocPrint(arena, "{d}", .{@as(i64, @intFromFloat(n))}) catch "";
    return std.fmt.allocPrint(arena, "{d}", .{n}) catch "";
}

// ---------------------------------------------------------------------------
// inspect.
// ---------------------------------------------------------------------------

pub const Inspection = struct {
    /// The winning layer of every key some layer sets.
    winners: std.StringArrayHashMapUnmanaged(Layer),
    global: ?ObjectMap,
    project: ?ObjectMap,
    env_keys: []const []const u8,
    idle_source: ?Layer = null,

    /// Package inspection reports where a key was set, including an invalid
    /// value in a file. The UI labels the layer actually used by the worker.
    pub fn effectiveWinner(self: *const Inspection, key: []const u8) ?Layer {
        return if (std.mem.eql(u8, key, idle_key)) self.idle_source else self.winner(key);
    }

    pub fn winner(self: *const Inspection, key: []const u8) ?Layer {
        return self.winners.get(key);
    }
};

/// `inspect` (`config-manager.ts:601-683`).
pub fn inspect(arena: Allocator, paths: Paths, env: Env) anyerror!Inspection {
    const global = try readConfig(arena, paths.global_dir);
    const project = if (paths.project_dir) |dir| try readConfig(arena, dir) else null;
    var env_keys: std.ArrayList([]const u8) = .empty;
    var idle_env = false;
    for (table.env_vars) |pair| {
        const value = try inspectedEnvValue(arena, pair[0], pair[1], env) orelse continue;
        try env_keys.append(arena, pair[0]);
        if (std.mem.eql(u8, pair[0], idle_key)) idle_env = idleMillis(value) != null;
    }
    var winners: std.StringArrayHashMapUnmanaged(Layer) = .empty;
    const session = if (paths.session) |value| try value.read(arena) else ObjectMap.empty;
    const precedence = [_]Layer{ .session, .env, .project, .global, .defaults };
    // The keys of every layer, in the order the layers list them.
    var keys: std.StringArrayHashMapUnmanaged(void) = .empty;
    // `{ ...DEFAULTS }` keeps the keys whose default is undefined.
    for (table.defaults_keys) |k| try keys.put(arena, k, {});
    if (global) |g| for (g.keys()) |k| try keys.put(arena, k, {});
    if (project) |p| for (p.keys()) |k| try keys.put(arena, k, {});
    for (env_keys.items) |k| try keys.put(arena, k, {});
    for (session.keys()) |k| try keys.put(arena, k, {});
    for (keys.keys()) |key| {
        for (precedence) |layer| {
            const present = switch (layer) {
                .env => blk: {
                    for (env_keys.items) |k| if (std.mem.eql(u8, k, key)) break :blk true;
                    break :blk false;
                },
                .project => project != null and project.?.contains(key),
                .global => global != null and global.?.contains(key),
                .defaults => hasDefault(key),
                .session => session.contains(key),
            };
            if (present) {
                try winners.put(arena, key, layer);
                break;
            }
        }
    }
    const idle_source: ?Layer = if (provides(session, idle_key))
        .session
    else if (idle_env)
        .env
    else if (project != null and provides(project.?, idle_key))
        .project
    else if (global != null and provides(global.?, idle_key))
        .global
    else
        null;
    return .{ .winners = winners, .global = global, .project = project, .env_keys = env_keys.items, .idle_source = idle_source };
}

// ---------------------------------------------------------------------------
// save, reset, delete.
// ---------------------------------------------------------------------------

pub const SaveResult = struct {
    path: []const u8,
    created: bool,
    changed: bool,
};

/// `ConfigManager.save` (`config-manager.ts:686-761`) for a file scope: the keys
/// that differ from the file are written, the file's unknown keys are kept.
pub fn save(arena: Allocator, paths: Paths, scope: Scope, config: ObjectMap) anyerror!SaveResult {
    if (scope == .session) {
        const session = paths.session orelse return error.SessionNotAvailable;
        try session.save(config);
        return .{ .path = "", .created = false, .changed = true };
    }
    const dir = paths.dirOf(scope) orelse return error.ConfigWriteFailed;
    const target = try filePath(arena, dir);
    const created = !iog.pathExistsAbsolute(target);
    const existing = (try readConfig(arena, dir)) orelse ObjectMap.empty;

    var diff: ObjectMap = .empty;
    var removed: std.StringArrayHashMapUnmanaged(void) = .empty;
    var has_diff = false;
    for (writable_keys) |key| {
        const modal = config.get(key);
        const file_value = existing.get(key);
        if (deepEqual(modal, file_value)) continue;
        if (fieldOf(key)) |field| {
            if (validateFieldValue(arena, field, config, modal) != null) continue;
        }
        if (modal) |value| {
            try diff.put(arena, key, value);
        } else {
            try removed.put(arena, key, {});
        }
        has_diff = true;
    }
    var it = existing.iterator();
    while (it.next()) |entry| {
        if (!isKnownKey(entry.key_ptr.*)) has_diff = true;
    }
    if (!has_diff) return .{ .path = target, .created = created, .changed = false };

    // `{ ...existing, ...diff }`, with an undefined value left out.
    var merged: ObjectMap = .empty;
    var existing_it = existing.iterator();
    while (existing_it.next()) |entry| {
        if (removed.contains(entry.key_ptr.*)) continue;
        try merged.put(arena, entry.key_ptr.*, diff.get(entry.key_ptr.*) orelse entry.value_ptr.*);
    }
    var diff_it = diff.iterator();
    while (diff_it.next()) |entry| {
        if (!merged.contains(entry.key_ptr.*)) try merged.put(arena, entry.key_ptr.*, entry.value_ptr.*);
    }
    try writeConfig(arena, dir, merged);
    return .{ .path = target, .created = created, .changed = true };
}

/// `resetScope` (`config-manager.ts:1009-1047`): the known keys leave the file,
/// the unknown ones stay; a file left empty is deleted.
pub fn resetScope(arena: Allocator, paths: Paths, scope: Scope) anyerror!void {
    if (scope == .session) {
        const session = paths.session orelse return error.SessionNotAvailable;
        return session.save(.empty);
    }
    const dir = paths.dirOf(scope) orelse return error.ConfigWriteFailed;
    var unknown: ObjectMap = .empty;
    if (try readConfig(arena, dir)) |existing| {
        var it = existing.iterator();
        while (it.next()) |entry| {
            if (!isKnownKey(entry.key_ptr.*)) try unknown.put(arena, entry.key_ptr.*, entry.value_ptr.*);
        }
    }
    if (unknown.count() > 0) {
        try writeConfig(arena, dir, unknown);
    } else {
        try deleteConfig(arena, dir);
    }
}

/// `deleteScope` (`config-manager.ts:1049-1066`).
pub fn deleteScope(arena: Allocator, paths: Paths, scope: Scope) anyerror!void {
    if (scope == .session) {
        const session = paths.session orelse return error.SessionNotAvailable;
        return session.save(.empty);
    }
    const dir = paths.dirOf(scope) orelse return error.ConfigWriteFailed;
    try deleteConfig(arena, dir);
}
