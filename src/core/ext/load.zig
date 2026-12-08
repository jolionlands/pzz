//! Native ports beside (not replacing) plugin.Set until X1. Input is the filtered Pi resource walk.
const std = @import("std");
const api = @import("api.zig");
pub const FilePin = struct { name: []const u8, sha256: []const u8 };
pub const Pin = union(enum) {
    file: FilePin,
    pkg: struct { name: []const u8, version: []const u8, files: []const FilePin },
};
pub const Ext = struct { id: []const u8, pins: []const Pin, init: *const fn (*api.Api) anyerror!void };
pub const Loaded = struct { ext: *const Ext, resource_path: []const u8, display_path: []const u8 };
pub const all: []const Ext = &.{@import("ports/laguna.zig").ext};
pub const File = struct { name: []const u8, bytes: []const u8 };
pub const Resource = struct {
    source: enum { cli, settings } = .settings,
    resource_path: []const u8,
    display_path: []const u8,
    content: union(enum) {
        file: File,
        pkg: struct { name: []const u8, version: []const u8, files: []const File },
    },
};
pub const Flags = struct {
    pi_profile: bool,
    no_extensions: bool = false,
    // Tool selection is intentionally absent. It cannot unload hooks/commands.
};
pub const Pending = struct { resource_path: []const u8, reason: enum { unknown_extension, pin_mismatch } };
pub const Resolved = struct { loaded: []const Loaded = &.{}, pending: []const Pending = &.{} };
pub const max_extensions = 64;
const max_files = 4096;
const max_file_bytes = 16 * 1024 * 1024;

fn hashMatches(pin: FilePin, file: File) bool {
    if (!std.mem.eql(u8, pin.name, file.name)) return false;
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(file.bytes, &digest, .{});
    const hex = std.fmt.bytesToHex(digest, .lower);
    return std.mem.eql(u8, pin.sha256, &hex);
}
fn identity(pin: Pin, r: Resource) bool {
    return switch (pin) {
        .file => |p| r.content == .file and std.mem.eql(u8, p.name, r.content.file.name),
        .pkg => |p| r.content == .pkg and std.mem.eql(u8, p.name, r.content.pkg.name),
    };
}
fn matches(pin: Pin, r: Resource) bool {
    return switch (pin) {
        .file => |p| r.content == .file and hashMatches(p, r.content.file),
        .pkg => |p| blk: {
            if (r.content != .pkg) break :blk false;
            const pkg = r.content.pkg;
            if (!std.mem.eql(u8, p.name, pkg.name) or !std.mem.eql(u8, p.version, pkg.version) or p.files.len == 0 or p.files.len != pkg.files.len) break :blk false;
            for (p.files, 0..) |f, i| {
                // A duplicate cannot stand in for a missing source file.
                for (p.files[0..i]) |prior| if (std.mem.eql(u8, prior.name, f.name)) break :blk false;
                var found = false;
                for (pkg.files) |candidate| if (hashMatches(f, candidate)) {
                    found = true;
                    break;
                };
                if (!found) break :blk false;
            }
            break :blk true;
        },
    };
}
fn checkResource(r: Resource) !void {
    if (r.resource_path.len > 32768 or r.display_path.len > 32768) return error.ExtPathTooLong;
    switch (r.content) {
        .file => |f| if (f.bytes.len > max_file_bytes) return error.ExtFileTooLarge,
        .pkg => |pkg| {
            if (pkg.files.len > max_files) return error.ExtFileLimit;
            for (pkg.files, 0..) |f, i| {
                if (f.bytes.len > max_file_bytes) return error.ExtFileTooLarge;
                for (pkg.files[0..i]) |prior| if (std.mem.eql(u8, prior.name, f.name)) return error.ExtDuplicateFile;
            }
        },
    }
}

/// CLI first, then settings/package order, de-duplicated by resolved path (Pi mergePaths).
/// Caller supplies an arena; strings are borrowed from that same profile snapshot.
pub fn resolve(a: std.mem.Allocator, table: []const Ext, resources: []const Resource, flags: Flags) !Resolved {
    if (!flags.pi_profile) return .{};
    if (resources.len > max_extensions) return error.ExtExtensionLimit;
    var enabled: std.ArrayList(Loaded) = .empty;
    var pending: std.ArrayList(Pending) = .empty;
    var seen = std.StringHashMap(void).init(a);
    defer seen.deinit();
    errdefer enabled.deinit(a);
    errdefer pending.deinit(a);
    for ([_]@TypeOf(resources[0].source){ .cli, .settings }) |source| {
        if (source == .settings and flags.no_extensions) continue;
        for (resources) |r| {
            if (r.source != source) continue;
            try checkResource(r);
            const entry = try seen.getOrPut(r.resource_path);
            if (entry.found_existing) continue;
            var known = false;
            var selected: ?*const Ext = null;
            for (table) |*e| {
                for (e.pins) |pin| {
                    known = known or identity(pin, r);
                    if (matches(pin, r)) {
                        selected = e;
                        break;
                    }
                }
                if (selected != null) break;
            }
            if (selected) |e| {
                try enabled.append(a, .{ .ext = e, .resource_path = r.resource_path, .display_path = r.display_path });
            } else try pending.append(a, .{ .resource_path = r.resource_path, .reason = if (known) .pin_mismatch else .unknown_extension });
        }
    }
    const loaded = try enabled.toOwnedSlice(a);
    errdefer a.free(loaded);
    return .{ .loaded = loaded, .pending = try pending.toOwnedSlice(a) };
}
