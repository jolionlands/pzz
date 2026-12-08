//! Pure pi-apply-patch 0.1.1 gate. No host, filesystem, or native-mode integration.
//! The caller supplies a bounded read outcome; I3 owns the fixed-home file read/events.
const std = @import("std");
const Allocator = std.mem.Allocator;
const Utf8Decoder = @import("../tools/pi_exec.zig").Utf8Decoder;
pub const Error = error{ OutOfMemory, UnsupportedApplyPatchPatterns, InputLimit, InvalidUtf8 };
pub const Mode = enum { auto, on, off };
pub const Patterns = enum { defaults, custom };
pub const Diagnostic = enum {
    none, missing, unreadable, invalid_json, invalid_type, invalid_mode,
    invalid_patterns, empty_patterns, custom_patterns, byte_limit, depth_limit, invalid_utf8,
};
pub const Config = struct {
    mode: Mode = .on, // Owner ruling T8, not the installed loader's `auto` fallback.
    patterns: Patterns = .defaults,
    diagnostic: Diagnostic = .none,
};
pub const Source = union(enum) { missing, unreadable, bytes: []const u8 };
pub const Model = struct { id: []const u8 = "", api: []const u8 = "" };
pub const Pattern = struct { source: []const u8, flags: []const u8 };
pub const default_patterns = [_]Pattern{
    .{ .source = "^gpt", .flags = "i" },
    .{ .source = "^o\\d", .flags = "i" },
};
pub const veto_reason = "apply_patch is the active file-editing tool for this GPT model. Use apply_patch with a *** Begin Patch / *** End Patch payload instead of edit or write.";
pub const Veto = struct { block: bool = true, reason: []const u8 = veto_reason };
pub const max_config_bytes: usize = 1024 * 1024;
pub const max_depth: usize = 64;
pub const max_tools: usize = 1024;
pub const max_name_bytes: usize = 4096;

/// Config has no borrowed or allocated fields. OOM never publishes a cache entry.
pub const Cache = struct {
    config: ?Config = null,
    pub fn load(self: *@This(), a: Allocator, input: Source) Error!Config {
        if (self.config) |cfg| return cfg;
        const cfg = try loadDefault(a, input, .on);
        self.config = cfg;
        return cfg;
    }
    pub fn reset(self: *@This()) void { self.config = null; }
};

pub fn load(a: Allocator, input: Source) Error!Config { return loadDefault(a, input, .on); }
pub fn parse(a: Allocator, bytes: []const u8) Error!Config { return load(a, .{ .bytes = bytes }); }

/// `fallback` is explicit: the oracle uses installed `auto`, pz's entrypoints use T8 `on`.
/// All bad-input fallbacks retain a non-model-visible diagnostic; only OOM propagates.
/// Custom string patterns are classified, NOT compiled, ignored, or treated as defaults.
pub fn loadDefault(a: Allocator, input: Source, fallback: Mode) Error!Config {
    const bytes = switch (input) {
        .missing => return defaults(fallback, .missing),
        .unreadable => return defaults(fallback, .unreadable),
        .bytes => |data| data,
    };
    if (bytes.len > max_config_bytes) return defaults(fallback, .byte_limit);
    const valid_utf8 = std.unicode.utf8ValidateSlice(bytes);
    var decoded: std.ArrayList(u8) = .empty;
    defer decoded.deinit(a);
    const text = if (valid_utf8) bytes else blk: {
        // Node's readFileSync('utf8') replaces bad byte sequences without stripping BOM.
        // Reuse the pure decoder; never let an ignored field erase an explicit mode.
        const capacity = std.math.mul(usize, bytes.len, 3) catch return error.InputLimit;
        try decoded.ensureTotalCapacityPrecise(a, capacity);
        var decoder: Utf8Decoder = .{};
        try decoder.feed(a, &decoded, bytes);
        try decoder.finish(a, &decoded);
        if (decoded.items.len > max_config_bytes) return defaults(fallback, .byte_limit);
        break :blk decoded.items;
    };
    if (std.mem.startsWith(u8, text, "\xEF\xBB\xBF")) return defaults(fallback, .invalid_json);
    if (tooDeep(text)) return defaults(fallback, .depth_limit);
    const parsed = std.json.parseFromSlice(std.json.Value, a, text, .{
        .allocate = .alloc_always,
        .duplicate_field_behavior = .use_last, // JSON.parse: the last decoded key wins.
        .max_value_len = max_config_bytes,
    }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return defaults(fallback, .invalid_json),
    };
    defer parsed.deinit();
    if (parsed.value != .object) return defaults(fallback, .invalid_type);
    var cfg = defaults(fallback, if (valid_utf8) .none else .invalid_utf8);
    if (parsed.value.object.get("mode")) |value| {
        const modes = std.StaticStringMap(Mode).initComptime(.{
            .{ "auto", .auto }, .{ "on", .on }, .{ "off", .off },
        });
        const mode = if (value == .string) modes.get(value.string) else null;
        if (mode) |m| cfg.mode = m else cfg.diagnostic = .invalid_mode;
    }
    if (parsed.value.object.get("gptIdPatterns")) |value| {
        if (value != .array) {
            cfg.diagnostic = .invalid_patterns;
        } else {
            cfg.diagnostic = .empty_patterns;
            for (value.array.items) |entry| {
                if (entry != .string) continue;
                // I1/D-8: even malformed-only lists require ECMAScript syntax decisions.
                // Refuse by name when consulted instead of inventing partial regex semantics.
                cfg.patterns = .custom;
                cfg.diagnostic = .custom_patterns;
                break;
            }
        }
    }
    return cfg;
}
fn defaults(mode: Mode, diagnostic: Diagnostic) Config { return .{ .mode = mode, .diagnostic = diagnostic }; }

// Iterative lexical depth preflight: braces in strings and escaped quotes do not count.
// The JSON parser checks syntax after this bounded scan; it never sees excessive nesting.
fn tooDeep(bytes: []const u8) bool {
    var depth: usize = 0;
    var quoted = false;
    var escaped = false;
    for (bytes) |c| {
        if (quoted) {
            if (escaped) { escaped = false; continue; }
            switch (c) { '\\' => escaped = true, '"' => quoted = false, else => {} }
        } else switch (c) {
            '"' => quoted = true,
            '{', '[' => { if (depth == max_depth) return true; depth += 1; },
            '}', ']' => { if (depth > 0) depth -= 1; },
            else => {},
        }
    }
    return false;
}

pub fn requireSupported(cfg: Config) Error!void {
    if (cfg.patterns == .custom) return error.UnsupportedApplyPatchPatterns;
}
pub fn isGpt(cfg: Config, model: ?Model) Error!bool {
    const m = model orelse return false;
    try validName(m.id);
    try validName(m.api);
    if (std.mem.eql(u8, m.api, "openai-codex-responses")) return true;
    if (m.id.len == 0) return false;
    try requireSupported(cfg);
    // Non-Unicode /i folds no non-ASCII code unit to g/p/t/o. JS \d is ASCII.
    if (m.id.len >= 3 and std.ascii.eqlIgnoreCase(m.id[0..3], "gpt")) return true;
    return m.id.len >= 2 and std.ascii.toLower(m.id[0]) == 'o' and std.ascii.isDigit(m.id[1]);
}
pub fn blocks(cfg: Config, model: ?Model) Error!bool {
    return switch (cfg.mode) { .off => false, .on => true, .auto => isGpt(cfg, model) };
}
const Managed = enum { edit, write, patch };
const managed = std.StaticStringMap(Managed).initComptime(.{
    .{ "edit", .edit }, .{ "write", .write }, .{ "apply_patch", .patch },
});
const enabled: []const []const u8 = &.{ "apply_patch", "edit", "write" };
const disabled: []const []const u8 = &.{ "edit", "write" };

/// Exact keep ++ desired, with JS sorted-and-NUL-joined comparison (not order equality).
/// Returned array is owned by `a`; names borrow `current` or static storage. No input mutation.
pub fn desired(a: Allocator, cfg: Config, model: ?Model, current: []const []const u8) Error!?[]const []const u8 {
    try validNames(current);
    const add = if (try blocks(cfg, model)) enabled else disabled;
    var keep: usize = 0;
    for (current) |name| { if (!managed.has(name)) keep += 1; }
    const len = std.math.add(usize, keep, add.len) catch return error.InputLimit;
    if (len > max_tools) return error.InputLimit;
    const next = try a.alloc([]const u8, len);
    errdefer a.free(next);
    var index: usize = 0;
    for (current) |name| {
        if (managed.has(name)) continue;
        next[index] = name;
        index += 1;
    }
    @memcpy(next[index..], add);
    try validNames(next);
    if (try sameSorted(a, current, next)) { a.free(next); return null; }
    return next;
}
fn validName(name: []const u8) Error!void {
    if (name.len > max_name_bytes) return error.InputLimit;
    if (!std.unicode.utf8ValidateSlice(name)) return error.InvalidUtf8;
}
fn validNames(names: []const []const u8) Error!void {
    if (names.len > max_tools) return error.InputLimit;
    var bytes: usize = 0;
    for (names) |name| {
        try validName(name);
        bytes = std.math.add(usize, bytes, name.len) catch return error.InputLimit;
        bytes = std.math.add(usize, bytes, 1) catch return error.InputLimit;
        if (bytes > max_config_bytes) return error.InputLimit;
    }
}
fn sameSorted(a: Allocator, left: []const []const u8, right: []const []const u8) Error!bool {
    const l = try a.dupe([]const u8, left);
    defer a.free(l);
    const r = try a.dupe([]const u8, right);
    defer a.free(r);
    std.mem.sort([]const u8, l, {}, lessUtf16);
    std.mem.sort([]const u8, r, {}, lessUtf16);
    const lj = try std.mem.join(a, "\x00", l);
    defer a.free(lj);
    const rj = try std.mem.join(a, "\x00", r);
    defer a.free(rj);
    return std.mem.eql(u8, lj, rj);
}
// JavaScript's default sort compares UTF-16 units, not Unicode scalars or UTF-8 bytes.
const Units = struct {
    it: std.unicode.Utf8Iterator,
    pending: ?u16 = null,
    fn init(text: []const u8) Units { return .{ .it = std.unicode.Utf8View.initUnchecked(text).iterator() }; }
    fn next(self: *Units) ?u16 {
        if (self.pending) |unit| { self.pending = null; return unit; }
        const cp = self.it.nextCodepoint() orelse return null;
        if (cp <= 0xFFFF) return @intCast(cp);
        const rest: u32 = @as(u32, cp) - 0x10000;
        self.pending = @intCast(0xDC00 + (rest & 0x3FF));
        return @intCast(0xD800 + (rest >> 10));
    }
};
fn lessUtf16(_: void, left: []const u8, right: []const u8) bool {
    var l = Units.init(left);
    var r = Units.init(right);
    while (true) {
        const lu = l.next();
        const ru = r.next();
        if (lu == null) return ru != null;
        if (ru == null) return false;
        if (lu.? != ru.?) return lu.? < ru.?;
    }
}

pub fn veto(cfg: Config, model: ?Model, tool_name: []const u8) Error!?Veto {
    if (!try blocks(cfg, model)) return null;
    const tool = managed.get(tool_name) orelse return null;
    return switch (tool) { .edit, .write => .{}, .patch => null };
}
