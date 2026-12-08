//! The `pdf` block of `web-search.json` (pdf-extract.ts config defaults) plus the
//! Datalab key and mode the package reads from the same file or the environment.
//! Strings belong to the arena the caller passes.
const std = @import("std");
const iog = @import("iog");
const plugin = @import("../plugin.zig");
const providers = @import("web_access_search.zig");

const Allocator = std.mem.Allocator;
const Value = std.json.Value;

pub const Provider = enum { auto, gemini, datalab, unpdf };

pub const Config = struct {
    enabled: bool = true,
    max_size_mb: f64 = 20,
    max_pages: u32 = 100,
    provider: Provider = .auto,
    datalab_mode: ?[]const u8 = null,
    timeout_ms: u64 = 120000,
    datalab_key: ?[]const u8 = null,
    gemini_key: ?[]const u8 = null,
    gemini_base_url: ?[]const u8 = null,
    cloudflare_key: ?[]const u8 = null,
    gemini_auth: ?[]const u8 = null,
    gemini_project: ?[]const u8 = null,
    gemini_location: ?[]const u8 = null,
};

pub const Loaded = union(enum) { ok: Config, failed: []const u8 };

/// `Failed to parse <path>: <msg>` for a malformed file; defaults when absent.
pub fn load(arena: Allocator, env: plugin.Env) Allocator.Error!Loaded {
    var loaded = try loadFile(arena, env);
    switch (loaded) {
        .failed => return loaded,
        .ok => |*config| if (config.datalab_mode == null) {
            // `normalizeDatalabMode(process.env.DATALAB_MODE)`: blank is the default,
            // anything else is lower-cased and must be a known mode.
            const raw = std.mem.trim(u8, env.get("DATALAB_MODE") orelse "", " \t\r\n");
            if (raw.len == 0) {
                config.datalab_mode = "balanced";
            } else {
                const lower = try std.ascii.allocLowerString(arena, raw);
                if (!validMode(lower)) return .{ .failed = try std.fmt.allocPrint(arena, "Failed to parse datalab mode: expected \"fast\", \"balanced\", or \"accurate\", got \"{s}\"", .{env.get("DATALAB_MODE").?}) };
                config.datalab_mode = lower;
            }
        },
    }
    return loaded;
}

fn validMode(text: []const u8) bool {
    return std.mem.eql(u8, text, "fast") or std.mem.eql(u8, text, "balanced") or std.mem.eql(u8, text, "accurate");
}

fn loadFile(arena: Allocator, env: plugin.Env) Allocator.Error!Loaded {
    var config: Config = .{};
    const path = try providers.configPath(arena, env);
    const file = iog.openFile(std.Io.Dir.cwd(), path, .{}) catch |err| switch (err) {
        error.FileNotFound => return .{ .ok = config },
        else => return .{ .failed = try std.fmt.allocPrint(arena, "Failed to parse {s}: {s}", .{ path, @errorName(err) }) },
    };
    defer iog.close(file);
    const text = iog.readFileAllocHandle(arena, file, 1 << 20) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return .{ .failed = try std.fmt.allocPrint(arena, "Failed to parse {s}: {s}", .{ path, @errorName(err) }) },
    };
    const parsed = std.json.parseFromSliceLeaky(Value, arena, text, .{}) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return .{ .failed = try std.fmt.allocPrint(arena, "Failed to parse {s}: {s}", .{ path, @errorName(err) }) },
    };
    if (parsed != .object) return .{ .ok = config };
    // The raw credential source (`!command`, `$NAME`, `$$literal` or the key itself).
    if (parsed.object.get("datalabApiKey")) |key| if (key == .string) {
        const source = std.mem.trim(u8, key.string, " \t\r\n");
        if (source.len != 0) config.datalab_key = source;
    };
    if (parsed.object.get("geminiApiKey")) |key| if (key == .string) {
        const source = std.mem.trim(u8, key.string, " \t\r\n");
        if (source.len != 0) config.gemini_key = source;
    };
    const fields = .{
        .{ "geminiBaseUrl", "gemini_base_url" },  .{ "cloudflareApiKey", "cloudflare_key" },
        .{ "geminiAuth", "gemini_auth" },         .{ "geminiProject", "gemini_project" },
        .{ "geminiLocation", "gemini_location" },
    };
    inline for (fields) |field| if (parsed.object.get(field[0])) |v| if (v == .string) {
        const value = std.mem.trim(u8, v.string, " \t\r\n");
        if (value.len != 0) @field(config, field[1]) = value;
    };
    const pdf = parsed.object.get("pdf") orelse return .{ .ok = config };
    if (pdf != .object) return .{ .ok = config };
    if (pdf.object.get("enabled")) |v| if (v == .bool) {
        config.enabled = v.bool;
    };
    // Only a finite number above zero replaces the 20 MB default, capped at 50.
    if (pdf.object.get("maxSizeMB")) |v| switch (v) {
        .integer => |i| if (i > 0) {
            config.max_size_mb = @min(50, @as(f64, @floatFromInt(i)));
        },
        .float => |f| if (std.math.isFinite(f) and f > 0) {
            config.max_size_mb = @min(50, f);
        },
        else => {},
    };
    if (pdf.object.get("maxPages")) |v| if (v == .integer and v.integer > 0) {
        config.max_pages = @intCast(@min(v.integer, std.math.maxInt(u32)));
    };
    if (pdf.object.get("maxPages")) |v| if (v == .float and std.math.isFinite(v.float) and v.float > 0) {
        config.max_pages = @intFromFloat(@max(1, @min(@floor(v.float), std.math.maxInt(u32))));
    };
    if (pdf.object.get("provider")) |v| if (v == .string) {
        config.provider = std.meta.stringToEnum(Provider, v.string) orelse .auto;
    };
    if (pdf.object.get("datalabMode")) |v| if (v == .string and validMode(v.string)) {
        config.datalab_mode = v.string;
    };
    if (pdf.object.get("datalabTimeoutMs")) |v| if (v == .integer and v.integer > 0) {
        config.timeout_ms = @intCast(@min(v.integer, 300000));
    };
    if (pdf.object.get("datalabTimeoutMs")) |v| if (v == .float and std.math.isFinite(v.float) and v.float > 0) {
        config.timeout_ms = @intFromFloat(@max(1, @min(@floor(v.float), 300000)));
    };
    return .{ .ok = config };
}
