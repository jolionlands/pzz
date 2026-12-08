//! Pure preparation of an explicitly selected native activity document.
//! Selection and document bytes are supplied by the caller; no discovery or I/O.
const std = @import("std");
const activity = @import("../core/hub/activity.zig");
const Allocator = std.mem.Allocator;

pub const Input = struct {
    path: ?[]const u8 = null,
    bytes: ?[]const u8 = null,
    excluded_configs: []const []const u8 = &.{},
    excluded_spools: []const []const u8 = &.{},
};

/// Pure trusted path selection; carries no document or native access capability.
pub const Selection = struct {
    path: ?[]const u8 = null,
    excluded_configs: []const []const u8 = &.{},
    excluded_spools: []const []const u8 = &.{},
};

pub fn validateSelection(allocator: Allocator, selection: Selection) Error!void {
    try checkSelectionPaths(selection);
    const path = selection.path orelse return;
    const selected_path = try foldPath(allocator, path);
    defer allocator.free(selected_path);
    for (selection.excluded_configs) |excluded| {
        const excluded_path = try foldPath(allocator, excluded);
        defer allocator.free(excluded_path);
        if (std.mem.eql(u8, selected_path, excluded_path)) return error.ExcludedConfig;
    }
}

fn checkSelectionPaths(selection: Selection) Error!void {
    if (selection.path) |path| try checkPath(path);
    for (selection.excluded_configs) |path| try checkPath(path);
    for (selection.excluded_spools) |path| try checkPath(path);
}

pub const Loaded = struct {
    arena: std.heap.ArenaAllocator,
    path: ?[]const u8,
    config: activity.Config,
    excluded_configs: []const []const u8,

    pub fn deinit(self: *Loaded) void {
        self.arena.deinit();
        self.* = undefined;
    }
};

pub const Error = error{
    OutOfMemory,
    InvalidSelection,
    MissingDocument,
    DocumentTooLarge,
    InvalidDocument,
    UnsupportedSchema,
    InvalidSources,
    InvalidMetadata,
    InvalidPath,
    ExcludedConfig,
    SpoolOverlap,
};

pub const document_limit = 64 * 1024;
const path_limit = 2048;

/// Prepares only the passed document and trusted selection metadata. Lexical
/// separation is not proof of handle identity, reparse safety, or private ACLs.
pub fn prepare(allocator: Allocator, input: Input) Error!Loaded {
    if (input.path == null and input.bytes != null) return error.InvalidSelection;
    const selection: Selection = .{ .path = input.path, .excluded_configs = input.excluded_configs, .excluded_spools = input.excluded_spools };
    try checkSelectionPaths(selection);

    var scratch = std.heap.ArenaAllocator.init(allocator);
    defer scratch.deinit();
    const temporary = scratch.allocator();
    var config: activity.Config = .{};
    if (input.path) |path| {
        const bytes = input.bytes orelse return error.MissingDocument;
        config = try parseConfig(temporary, bytes);
        try validateSelection(temporary, selection);
        const selected_path = try foldPath(temporary, path);
        // Disabled documents may supply a spool; its exclusions still apply.
        if (config.spool_dir.len != 0) {
            const spool_path = try foldPath(temporary, config.spool_dir);
            if (atOrBelow(spool_path, selected_path)) return error.SpoolOverlap;
            for (input.excluded_spools) |excluded| {
                const excluded_path = try foldPath(temporary, excluded);
                if (atOrBelow(spool_path, excluded_path) or atOrBelow(excluded_path, spool_path))
                    return error.SpoolOverlap;
            }
        }
    }

    var arena = std.heap.ArenaAllocator.init(allocator);
    errdefer arena.deinit();
    const owned = arena.allocator();
    config.enabled_sources = try copyPaths(owned, config.enabled_sources);
    config.source_instance_id = try owned.dupe(u8, config.source_instance_id);
    config.spool_dir = try owned.dupe(u8, config.spool_dir);
    config.excluded_spools = try copyPaths(owned, input.excluded_spools);
    const path = if (input.path) |value| try owned.dupe(u8, value) else null;
    const excluded_configs = try copyPaths(owned, input.excluded_configs);
    return .{ .arena = arena, .path = path, .config = config, .excluded_configs = excluded_configs };
}

const Field = enum { schema_version, enabled_sources, source_instance_id, spool_dir };
const fields = std.StaticStringMap(Field).initComptime(.{
    .{ "schema_version", .schema_version },
    .{ "enabled_sources", .enabled_sources },
    .{ "source_instance_id", .source_instance_id },
    .{ "spool_dir", .spool_dir },
});

fn parseConfig(allocator: Allocator, bytes: []const u8) Error!activity.Config {
    if (bytes.len > document_limit) return error.DocumentTooLarge;
    if (!std.unicode.utf8ValidateSlice(bytes)) return error.InvalidDocument;
    const document = std.json.parseFromSliceLeaky(std.json.Value, allocator, bytes, .{
        .allocate = .alloc_always,
        .duplicate_field_behavior = .@"error",
    }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.InvalidDocument,
    };
    if (document != .object) return error.InvalidDocument;
    // Check every key and JSON token kind before reading any typed value. This
    // forbids std.json's otherwise permissive integer/string conversion.
    for (document.object.keys(), document.object.values()) |key, value| {
        switch (fields.get(key) orelse return error.InvalidDocument) {
            .schema_version => if (value != .integer) return error.InvalidDocument,
            .enabled_sources => {
                if (value != .array) return error.InvalidDocument;
                for (value.array.items) |source| if (source != .string) return error.InvalidDocument;
            },
            .source_instance_id, .spool_dir => if (value != .string) return error.InvalidDocument,
        }
    }
    const version = document.object.get("schema_version") orelse return error.InvalidDocument;
    const sources = document.object.get("enabled_sources") orelse return error.InvalidDocument;
    if (version.integer != 1) return error.UnsupportedSchema;
    if (sources.array.items.len > 1) return error.InvalidSources;
    const enabled = sources.array.items.len == 1;
    if (enabled and !std.mem.eql(u8, sources.array.items[0].string, "pz")) return error.InvalidSources;

    const id = document.object.get("source_instance_id");
    const spool = document.object.get("spool_dir");
    if (enabled and (id == null or spool == null)) return error.InvalidMetadata;
    if (id) |value| if (!validUuid(value.string)) return error.InvalidMetadata;
    if (spool) |value| try checkPath(value.string);
    return .{
        .schema_version = 1,
        .enabled_sources = if (enabled) &.{"pz"} else &.{},
        .source_instance_id = if (id) |value| value.string else "",
        .spool_dir = if (spool) |value| value.string else "",
    };
}

fn validUuid(id: []const u8) bool {
    if (id.len != 36) return false;
    for (id, 0..) |byte, index| {
        switch (index) {
            8, 13, 18, 23 => if (byte != '-') return false,
            else => if (!std.ascii.isHex(byte)) return false,
        }
    }
    return true;
}

fn copyPaths(allocator: Allocator, paths: []const []const u8) Allocator.Error![]const []const u8 {
    const result = try allocator.alloc([]const u8, paths.len);
    // Caller supplies an arena; any partial copy is reclaimed with that owner.
    for (result, paths) |*out, path| out.* = try allocator.dupe(u8, path);
    return result;
}

fn separator(byte: u8) bool {
    return byte == '/' or byte == '\\';
}

const devices = std.StaticStringMap(void).initComptime(.{
    .{ "CON", {} }, .{ "PRN", {} }, .{ "AUX", {} }, .{ "NUL", {} },
    .{ "CONIN$", {} }, .{ "CONOUT$", {} },
    .{ "COM1", {} }, .{ "COM2", {} }, .{ "COM3", {} },
    .{ "COM4", {} }, .{ "COM5", {} }, .{ "COM6", {} },
    .{ "COM7", {} }, .{ "COM8", {} }, .{ "COM9", {} },
    .{ "LPT1", {} }, .{ "LPT2", {} }, .{ "LPT3", {} },
    .{ "LPT4", {} }, .{ "LPT5", {} }, .{ "LPT6", {} },
    .{ "LPT7", {} }, .{ "LPT8", {} }, .{ "LPT9", {} },
    .{ "COM¹", {} }, .{ "COM²", {} }, .{ "COM³", {} },
    .{ "LPT¹", {} }, .{ "LPT²", {} }, .{ "LPT³", {} },
});

fn checkPath(path: []const u8) Error!void {
    if (path.len < 4 or path.len > path_limit or !std.unicode.utf8ValidateSlice(path)) return error.InvalidPath;
    if (!std.ascii.isAlphabetic(path[0]) or path[1] != ':' or !separator(path[2])) return error.InvalidPath;
    for (path) |byte| if (byte < 32 or byte == 127) return error.InvalidPath;
    var start: usize = 3;
    var index: usize = 3;
    while (index <= path.len) : (index += 1) {
        if (index < path.len and !separator(path[index])) {
            switch (path[index]) {
                ':', '<', '>', '"', '|', '?', '*' => return error.InvalidPath,
                else => {},
            }
            continue;
        }
        if (index == start) return error.InvalidPath;
        const component = path[start..index];
        // This also rejects dot/dotdot, trailing separators, and ambiguous DOS
        // spelling. Never silently collapse components or normalize the input.
        if (component[component.len - 1] == '.' or component[component.len - 1] == ' ') return error.InvalidPath;
        const dot = std.mem.indexOfScalar(u8, component, '.') orelse component.len;
        const stem = std.mem.trimEnd(u8, component[0..dot], " ");
        if (stem.len <= 7) {
            var upper: [7]u8 = undefined;
            for (stem, 0..) |byte, offset| upper[offset] = std.ascii.toUpper(byte);
            if (devices.has(upper[0..stem.len])) return error.InvalidPath;
        }
        start = index + 1;
    }
}

/// Windows invariant case folding in memory only, matching the existing native
/// path guard. This does not open a path or discover a canonical file identity.
fn foldPath(allocator: Allocator, path: []const u8) Error![]const u8 {
    const wide = std.unicode.utf8ToUtf16LeAlloc(allocator, path) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.InvalidPath,
    };
    defer allocator.free(wide);
    for (wide) |*unit| unit.* = if (unit.* == '\\') '/' else std.os.windows.toUpperWtf16(unit.*);
    return std.unicode.utf16LeToUtf8Alloc(allocator, wide) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.InvalidPath,
    };
}

// Both inputs have been lexically checked and folded. A boundary is required;
// e.g. C:/spool2 is not below C:/spool.
fn atOrBelow(ancestor: []const u8, descendant: []const u8) bool {
    if (!std.mem.startsWith(u8, descendant, ancestor)) return false;
    return descendant.len == ancestor.len or separator(descendant[ancestor.len]);
}

const testing = std.testing;
const selected = "C:/Native/activity.json";
const instance = "01234567-89Ab-cDef-0123-456789AbCdEf";
const enabled_doc =
    \\{"schema_version":1,"enabled_sources":["pz"],"source_instance_id":"01234567-89Ab-cDef-0123-456789AbCdEf","spool_dir":"C:/Native/spool"}
;
const disabled_doc =
    \\{"schema_version":1,"enabled_sources":[]}
;

fn reject(expected: anyerror, input: Input) !void {
    if (prepare(testing.allocator, input)) |value| {
        var owned = value;
        defer owned.deinit();
        return error.TestUnexpectedResult;
    } else |err| try testing.expectEqual(expected, @as(anyerror, err));
}

fn rejectDoc(expected: anyerror, bytes: []const u8) !void {
    try reject(expected, .{ .path = selected, .bytes = bytes });
}

fn spoolDocument(allocator: Allocator, spool: []const u8) ![]u8 {
    return std.json.Stringify.valueAlloc(allocator, .{
        .schema_version = @as(u32, 1),
        .enabled_sources = [_][]const u8{"pz"},
        .source_instance_id = instance,
        .spool_dir = spool,
    }, .{});
}

fn snapshot(allocator: Allocator, loaded: *const Loaded) ![]u8 {
    const sources = try std.mem.join(allocator, ",", loaded.config.enabled_sources);
    defer allocator.free(sources);
    const configs = try std.mem.join(allocator, ",", loaded.excluded_configs);
    defer allocator.free(configs);
    const spools = try std.mem.join(allocator, ",", loaded.config.excluded_spools);
    defer allocator.free(spools);
    return std.fmt.allocPrint(allocator, "path={s}|version={d}|sources={s}|instance={s}|spool={s}|configs={s}|excluded={s}", .{
        loaded.path orelse "<none>", loaded.config.schema_version, sources,
        loaded.config.source_instance_id, loaded.config.spool_dir, configs, spools,
    });
}

test "MW04C absent selection stays disabled and unsolicited bytes are rejected" {
    var loaded = try prepare(testing.allocator, .{});
    defer loaded.deinit();
    const got = try snapshot(testing.allocator, &loaded);
    defer testing.allocator.free(got);
    try (@import("ohsnap"){}).snap(@src(),
        \\[]u8
        \\  "path=<none>|version=0|sources=|instance=|spool=|configs=|excluded="
    ).expectEqual(got);
    try reject(error.InvalidSelection, .{ .bytes = enabled_doc });
    try reject(error.InvalidSelection, .{ .bytes = "" });
}

test "MW04C native pz opt-in produces exact owned config" {
    var loaded = block: {
        var inputs = std.heap.ArenaAllocator.init(testing.allocator);
        defer inputs.deinit();
        const a = inputs.allocator();
        const path = try a.dupe(u8, "c:/Nätive/ACTIVITY.json");
        const bytes = try spoolDocument(a, "C:/Nätive/SpOoL");
        const configs = try a.alloc([]const u8, 2);
        const config_a = try a.dupe(u8, "D:/Pi/settings.json");
        const config_b = try a.dupe(u8, "D:/Pi/project.json");
        configs[0] = config_a;
        configs[1] = config_b;
        const spools = try a.alloc([]const u8, 2);
        const spool_a = try a.dupe(u8, "E:/Pi/Spool");
        const spool_b = try a.dupe(u8, "F:/Other/Spool");
        spools[0] = spool_a;
        spools[1] = spool_b;
        const owned = try prepare(testing.allocator, .{
            .path = path, .bytes = bytes,
            .excluded_configs = configs, .excluded_spools = spools,
        });
        @memset(path, 'x');
        @memset(bytes, 'x');
        @memset(config_a, 'x');
        @memset(config_b, 'x');
        @memset(spool_a, 'x');
        @memset(spool_b, 'x');
        @memset(configs, "changed");
        @memset(spools, "changed");
        break :block owned;
    };
    defer loaded.deinit();
    const got = try snapshot(testing.allocator, &loaded);
    defer testing.allocator.free(got);
    try (@import("ohsnap"){}).snap(@src(),
        \\[]u8
        \\  "path=c:/Nätive/ACTIVITY.json|version=1|sources=pz|instance=01234567-89Ab-cDef-0123-456789AbCdEf|spool=C:/Nätive/SpOoL|configs=D:/Pi/settings.json,D:/Pi/project.json|excluded=E:/Pi/Spool,F:/Other/Spool"
    ).expectEqual(got);
}

test "MW04C disabled documents remain strict" {
    var loaded = try prepare(testing.allocator, .{ .path = selected, .bytes = disabled_doc });
    defer loaded.deinit();
    const got = try snapshot(testing.allocator, &loaded);
    defer testing.allocator.free(got);
    try (@import("ohsnap"){}).snap(@src(),
        \\[]u8
        \\  "path=C:/Native/activity.json|version=1|sources=|instance=|spool=|configs=|excluded="
    ).expectEqual(got);
    for ([_][]const u8{
        "{\"schema_version\":1,\"enabled_sources\":[],\"source_instance_id\":\"\"}",
        "{\"schema_version\":1,\"enabled_sources\":[],\"source_instance_id\":\"not-a-uuid\"}",
    }) |doc| try rejectDoc(error.InvalidMetadata, doc);
    try rejectDoc(error.InvalidPath, "{\"schema_version\":1,\"enabled_sources\":[],\"spool_dir\":\"relative\"}");
    try rejectDoc(error.InvalidDocument, "{\"schema_version\":1,\"enabled_sources\":[],\"spool_dir\":null}");
    const valid = "{\"schema_version\":1,\"enabled_sources\":[],\"source_instance_id\":\"" ++ instance ++ "\",\"spool_dir\":\"C:/Disabled/spool\"}";
    var optional = try prepare(testing.allocator, .{ .path = selected, .bytes = valid });
    defer optional.deinit();
    const optional_got = try snapshot(testing.allocator, &optional);
    defer testing.allocator.free(optional_got);
    try (@import("ohsnap"){}).snap(@src(),
        \\[]u8
        \\  "path=C:/Native/activity.json|version=1|sources=|instance=01234567-89Ab-cDef-0123-456789AbCdEf|spool=C:/Disabled/spool|configs=|excluded="
    ).expectEqual(optional_got);
}

test "MW04C rejects schema and source widening" {
    for ([_][]const u8{
        "{}", "[]", "null", "true", "1",
        "{\"enabled_sources\":[]}",
        "{\"schema_version\":\"1\",\"enabled_sources\":[]}",
        "{\"schema_version\":1.0,\"enabled_sources\":[]}",
        "{\"schema_version\":1e0,\"enabled_sources\":[]}",
        "{\"schema_version\":null,\"enabled_sources\":[]}",
        "{\"schema_version\":true,\"enabled_sources\":[]}",
        "{\"schema_version\":1}",
        "{\"schema_version\":1,\"enabled_sources\":null}",
        "{\"schema_version\":1,\"enabled_sources\":\"pz\"}",
        "{\"schema_version\":1,\"enabled_sources\":{}}",
        "{\"schema_version\":1,\"enabled_sources\":[null]}",
        "{\"schema_version\":1,\"enabled_sources\":[1]}",
        "{\"schema_version\":1,\"enabled_sources\":[[]]}",
        "{\"schema_version\":1,\"enabled_sources\":[],\"extra\":false}",
        "{\"schema_version\":1,\"schema_version\":1,\"enabled_sources\":[]}",
        "{\"schema_version\":1,\"enabled_sources\":[],\"enabled_sources\":[]}",
        "{\"schema_version\":1,\"enabled_sources\":[],\"source_instance_id\":\"" ++ instance ++ "\",\"source_instance_id\":\"" ++ instance ++ "\"}",
        "{\"schema_version\":1,\"enabled_sources\":[],\"spool_dir\":\"C:/spool\",\"spool_dir\":\"C:/spool\"}",
        "{\"schema_version\":1,\"enabled_sources\":[],\"source_instance_id\":null}",
        "{\"schema_version\":1,\"enabled_sources\":[],\"source_instance_id\":42}",
        "{\"schema_version\":1,\"enabled_sources\":[],\"spool_dir\":false}",
        "{\"schema_version\":1,\"enabled_sources\":[],\"excluded_spools\":[]}",
        "{\"schema_version\":1,\"enabled_sources\":[],\"excluded_configs\":[]}",
    }) |doc| try rejectDoc(error.InvalidDocument, doc);
    for ([_][]const u8{
        "{\"schema_version\":0,\"enabled_sources\":[]}",
        "{\"schema_version\":2,\"enabled_sources\":[]}",
        "{\"schema_version\":-1,\"enabled_sources\":[]}",
        "{\"schema_version\":4294967296,\"enabled_sources\":[]}",
    }) |doc| try rejectDoc(error.UnsupportedSchema, doc);
    for ([_][]const u8{
        "[\"pi\"]", "[\"codex\"]", "[\"claude\"]", "[\"unknown\"]",
        "[\"PZ\"]", "[\"pz\",\"pi\"]", "[\"pz\",\"pz\"]", "[\"\"]",
    }) |sources| {
        const doc = try std.fmt.allocPrint(testing.allocator, "{{\"schema_version\":1,\"enabled_sources\":{s}}}", .{sources});
        defer testing.allocator.free(doc);
        try rejectDoc(error.InvalidSources, doc);
    }
}

test "MW04C rejects missing or malformed installation metadata" {
    for ([_][]const u8{
        "{\"schema_version\":1,\"enabled_sources\":[\"pz\"]}",
        "{\"schema_version\":1,\"enabled_sources\":[\"pz\"],\"source_instance_id\":\"" ++ instance ++ "\"}",
        "{\"schema_version\":1,\"enabled_sources\":[\"pz\"],\"spool_dir\":\"C:/Native/spool\"}",
    }) |doc| try rejectDoc(error.InvalidMetadata, doc);
    for ([_][]const u8{
        "", "01234567-89ab-cdef-0123-456789abcde", "01234567-89ab-cdef-0123-456789abcdef0",
        "0123456789ab-cdef-0123-456789abcdef", "g1234567-89ab-cdef-0123-456789abcdef",
        "01234567_89ab-cdef-0123-456789abcdef", "01234567-89ab-cdef-0123-456789abcdeé",
    }) |id| {
        const doc = try std.json.Stringify.valueAlloc(testing.allocator, .{
            .schema_version = @as(u32, 1), .enabled_sources = [_][]const u8{"pz"},
            .source_instance_id = id, .spool_dir = "C:/Native/spool",
        }, .{});
        defer testing.allocator.free(doc);
        try rejectDoc(error.InvalidMetadata, doc);
    }
    for ([_][]const u8{
        "", "relative", "C:relative", "/root/spool", "C:/", "C:\\",
        "//server/share/spool", "\\\\server\\share\\spool", "\\\\?\\C:\\spool", "\\\\.\\pipe\\spool",
        "C:/a/./spool", "C:/a/../spool", "C:/a//spool", "C:/a\\\\spool",
        "C:/spool/", "C:/spool\\", "C:/spool.", "C:/spool ", "C:/bad./spool", "C:/bad /spool",
        "C:/spool:stream", "C:/a:b/spool", "C:/CON/spool", "C:/nul.json", "C:/AUX/spool",
        "C:/prn/spool", "C:/COM1.txt/spool", "C:/lpt9/spool", "C:/bad\n/spool", "C:/bad\x7f/spool",
        "C:/bad\x00/spool", "C:/bad\xff/spool", "C:/bad?/spool", "C:/bad*/spool", "C:/bad|/spool",
        "C:/bad</spool", "C:/bad>/spool", "C:/bad\"/spool",
    }) |path| {
        try reject(error.InvalidPath, .{ .path = path, .bytes = disabled_doc });
        try reject(error.InvalidPath, .{ .path = selected, .bytes = disabled_doc, .excluded_configs = &.{path} });
        try reject(error.InvalidPath, .{ .path = selected, .bytes = disabled_doc, .excluded_spools = &.{path} });
        if (std.unicode.utf8ValidateSlice(path)) {
            const doc = try spoolDocument(testing.allocator, path);
            defer testing.allocator.free(doc);
            try rejectDoc(error.InvalidPath, doc);
        }
    }
    var long_path: [2049]u8 = undefined;
    @memset(&long_path, 'a');
    @memcpy(long_path[0..3], "C:/");
    try reject(error.InvalidPath, .{ .path = &long_path, .bytes = disabled_doc });
    const long_doc = try spoolDocument(testing.allocator, &long_path);
    defer testing.allocator.free(long_doc);
    try rejectDoc(error.InvalidPath, long_doc);
    try reject(error.InvalidPath, .{ .path = selected, .bytes = disabled_doc, .excluded_configs = &.{&long_path} });
    try reject(error.InvalidPath, .{ .path = selected, .bytes = disabled_doc, .excluded_spools = &.{&long_path} });
    var boundary = try prepare(testing.allocator, .{ .path = long_path[0..2048], .bytes = disabled_doc });
    defer boundary.deinit();
    try testing.expectEqual(@as(usize, 2048), boundary.path.?.len);
    const allowed_doc = try spoolDocument(testing.allocator, "c:\\COM10\\spool");
    defer testing.allocator.free(allowed_doc);
    var allowed = try prepare(testing.allocator, .{ .path = selected, .bytes = allowed_doc });
    defer allowed.deinit();
    const allowed_got = try snapshot(testing.allocator, &allowed);
    defer testing.allocator.free(allowed_got);
    try (@import("ohsnap"){}).snap(@src(),
        \\[]u8
        \\  "path=C:/Native/activity.json|version=1|sources=pz|instance=01234567-89Ab-cDef-0123-456789AbCdEf|spool=c:\COM10\spool|configs=|excluded="
    ).expectEqual(allowed_got);
}

test "MW04C separates native spool and config from excluded paths" {
    for ([_][]const u8{ selected, "c:/native/ACTIVITY.JSON", "c:\\NATIVE\\activity.json" }) |path|
        try reject(error.ExcludedConfig, .{ .path = selected, .bytes = enabled_doc, .excluded_configs = &.{path} });
    for ([_][]const u8{
        "C:/Native/spool", "c:\\native\\SPOOL", "C:/Native", "C:/Native/spool/child",
    }) |path| try reject(error.SpoolOverlap, .{ .path = selected, .bytes = enabled_doc, .excluded_spools = &.{path} });
    for ([_][]const u8{ "C:/Native", "c:\\NATIVE", "C:/Native/activity.json" }) |spool| {
        const doc = try spoolDocument(testing.allocator, spool);
        defer testing.allocator.free(doc);
        try rejectDoc(error.SpoolOverlap, doc);
    }
    var allowed = try prepare(testing.allocator, .{
        .path = selected, .bytes = enabled_doc,
        .excluded_configs = &.{ "C:/Native/activity.json.backup", "C:/Else/activity.json" },
        .excluded_spools = &.{ "C:/Native/spool2", "C:/Native/spoo", "C:/Native/sibling", "D:/Native/spool" },
    });
    defer allowed.deinit();
    const got = try snapshot(testing.allocator, &allowed);
    defer testing.allocator.free(got);
    try (@import("ohsnap"){}).snap(@src(),
        \\[]u8
        \\  "path=C:/Native/activity.json|version=1|sources=pz|instance=01234567-89Ab-cDef-0123-456789AbCdEf|spool=C:/Native/spool|configs=C:/Native/activity.json.backup,C:/Else/activity.json|excluded=C:/Native/spool2,C:/Native/spoo,C:/Native/sibling,D:/Native/spool"
    ).expectEqual(got);
}

test "MW04C malformed and bounded document errors are explicit" {
    try reject(error.MissingDocument, .{ .path = selected });
    for ([_][]const u8{
        "", "{", "{\"schema_version\":1,}", disabled_doc ++ "false",
        "{\"schema_version\":1,\"enabled_sources\":[],\"spool_dir\":\"C:/bad\xff\"}",
        "{\"schema_version\":1,\"enabled_sources\":[],\"spool_dir\":\"\\ud800\"}",
    }) |doc| try rejectDoc(error.InvalidDocument, doc);
    const bytes = try testing.allocator.alloc(u8, 64 * 1024 + 1);
    defer testing.allocator.free(bytes);
    @memset(bytes, ' ');
    @memcpy(bytes[0..disabled_doc.len], disabled_doc);
    var boundary = try prepare(testing.allocator, .{ .path = selected, .bytes = bytes[0 .. 64 * 1024] });
    defer boundary.deinit();
    try testing.expectEqual(@as(usize, 0), boundary.config.enabled_sources.len);
    try rejectDoc(error.DocumentTooLarge, bytes);
}

test "MW04C allocation failures publish no borrowed or partial owner" {
    const path = try testing.allocator.dupe(u8, selected);
    defer testing.allocator.free(path);
    const bytes = try testing.allocator.dupe(u8, enabled_doc);
    defer testing.allocator.free(bytes);
    const config = try testing.allocator.dupe(u8, "D:/Pi/settings.json");
    defer testing.allocator.free(config);
    const spool = try testing.allocator.dupe(u8, "E:/Pi/spool");
    defer testing.allocator.free(spool);
    const input: Input = .{ .path = path, .bytes = bytes, .excluded_configs = &.{config}, .excluded_spools = &.{spool} };
    var succeeded = false;
    var failures: usize = 0;
    for (0..512) |index| {
        var failing = testing.FailingAllocator.init(testing.allocator, .{ .fail_index = index, .resize_fail_index = index });
        if (prepare(failing.allocator(), input)) |value| {
            var loaded = value;
            loaded.deinit();
            succeeded = true;
        } else |err| {
            try testing.expectEqual(failing.allocated_bytes, failing.freed_bytes);
            if (err != error.OutOfMemory) return err;
            failures += 1;
        }
        try testing.expectEqual(failing.allocated_bytes, failing.freed_bytes);
        if (succeeded) break;
    }
    try testing.expectEqual(true, succeeded);
    try testing.expectEqual(true, failures > 0);
    const unchanged = try std.fmt.allocPrint(testing.allocator, "{s}|{s}|{s}|{s}", .{ path, bytes, config, spool });
    defer testing.allocator.free(unchanged);
    try (@import("ohsnap"){}).snap(@src(),
        \\[]u8
        \\  "C:/Native/activity.json|{"schema_version":1,"enabled_sources":["pz"],"source_instance_id":"01234567-89Ab-cDef-0123-456789AbCdEf","spool_dir":"C:/Native/spool"}|D:/Pi/settings.json|E:/Pi/spool"
    ).expectEqual(unchanged);
}

// MW04D2 frozen test/helper suffix begins here.
// Break caught: native loading accepting syntax that pure prepare rejects, or
// native access preceding selected-config lexical exclusion validation.
test "MW04D2 pure selection validation shares syntax and lexical exclusions" {
    try validateSelection(testing.allocator, .{});
    try validateSelection(testing.allocator, .{ .path = selected, .excluded_configs = &.{"D:/Pi/settings.json"}, .excluded_spools = &.{"E:/Pi/spool"} });
    const invalid = [_][]const u8{
        "C:relative", "/rooted", "\\\\server\\share\\file", "\\\\?\\C:\\file", "\\\\.\\C:\\file",
        "C:/a/../b", "C:/a/./b", "C:/a//b", "C:/a/b/", "C:/a:stream", "C:/NUL.txt", "C:/a.", "C:/a ",
    };
    for (invalid) |path| {
        try testing.expectError(error.InvalidPath, validateSelection(testing.allocator, .{ .path = path }));
        try testing.expectError(error.InvalidPath, validateSelection(testing.allocator, .{ .excluded_configs = &.{path} }));
        try testing.expectError(error.InvalidPath, validateSelection(testing.allocator, .{ .excluded_spools = &.{path} }));
    }
    try testing.expectError(error.ExcludedConfig, validateSelection(testing.allocator, .{ .path = selected, .excluded_configs = &.{"c:\\native\\ACTIVITY.json"} }));
    try validateSelection(testing.allocator, .{ .path = selected, .excluded_configs = &.{"C:/Native/activity.json2"} });
    var reached_success = false;
    for (0..64) |index| {
        var failing = testing.FailingAllocator.init(testing.allocator, .{ .fail_index = index });
        if (validateSelection(failing.allocator(), .{ .path = selected, .excluded_configs = &.{"D:/Pi/config.json"} })) |_| {
            reached_success = true;
            try testing.expect(!failing.has_induced_failure);
        } else |err| try testing.expectEqual(error.OutOfMemory, @as(anyerror, err));
        try testing.expectEqual(failing.allocated_bytes, failing.freed_bytes);
        if (reached_success) break;
    }
    try testing.expect(reached_success);
}
