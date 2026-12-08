//! Persistent per-tool approval for MCP servers.
//!
//! One file, `<home>/.pz/mcp-trust.json`, records which tools of which server
//! a human has approved. A server is identified by its name plus the SHA-256
//! of its identity string (see `config.TrustRecord`): its command for a
//! stdio server, its URL for an HTTP server. A server whose identity string
//! changes loses every approval it had.
//!
//! Fail closed: a missing file, a file that cannot be read or parsed, a
//! server that is not listed, and a server whose command hash moved all mean
//! "nothing approved". There is no wildcard and no "approve the whole
//! server" shortcut: approval is per tool.
//!
//! The wild store, the one the other tools on this machine keep, has a
//! different shape: `{"version": 1, "rules": [{"tool":
//! "mcp:<server>/<tool>", "target": "", "decision": "allow_always"}]}`.
//! pz does not read that file as its own: a file in that shape is refused
//! with `error.ForeignApprovalFormat` and approves nothing. The decisions
//! in it can be imported with `importForeignRules`, which re-binds every
//! imported rule to the identity the server has now, so a server that moved
//! loses the imported approval as well.
//!
//! The file is written with the same shape it is read from:
//!
//! ```json
//! {
//!   "version": 1,
//!   "servers": {
//!     "fs": {
//!       "identity_hash": "<64 lowercase hex chars>",
//!       "tools": ["fs_glob", "fs_stat"]
//!     }
//!   }
//! }
//! ```

const std = @import("std");
const iog = @import("iog");
const config = @import("config.zig");
const naming = @import("naming.zig");

/// Path of the trust file relative to the home directory.
pub const trust_rel_path = ".pz/mcp-trust.json";

/// Version written into the file. A file with another version is ignored.
pub const format_version: u32 = 1;

/// Longest trust file accepted, so a runaway file cannot exhaust memory.
pub const max_file_bytes: usize = 1024 * 1024;

/// What an import of a foreign approval store did.
pub const ImportResult = struct {
    /// The rules that were imported.
    imported: usize = 0,
    /// The rules that named a server pz does not know.
    unknown: usize = 0,
    /// The rules that were not an importable MCP rule.
    skipped: usize = 0,
};

/// One server's approved tools.
pub const Entry = struct {
    /// Server name, as it appears in the MCP configuration.
    name: []const u8,
    /// SHA-256 of the server's command string.
    identity_hash: [config.identity_hash_len]u8,
    /// Approved tool names on that server.
    tools: [][]const u8,
};

/// The approval store: the on-disk truth about which MCP tools may run.
pub const Store = struct {
    alloc: std.mem.Allocator,
    /// Path the store was loaded from. Empty when there is no file.
    path: []const u8 = "",
    /// Entries, owned.
    entries: []Entry = &.{},
    /// Set when the file existed but could not be read or parsed. The store
    /// is then empty: nothing is approved.
    load_error: ?anyerror = null,
    /// True when the in-memory state differs from the file.
    dirty: bool = false,

    pub fn deinit(self: *Store) void {
        for (self.entries) |entry| {
            self.alloc.free(entry.name);
            for (entry.tools) |t| self.alloc.free(t);
            self.alloc.free(entry.tools);
        }
        self.alloc.free(self.entries);
        self.entries = &.{};
    }

    /// Load the store from `path`. Never fails: a store that cannot be read
    /// is empty and records the reason in `load_error`.
    pub fn load(alloc: std.mem.Allocator, path: []const u8) Store {
        var self = Store{ .alloc = alloc, .path = path };
        const file = iog.openFileAbsolute(path, .{}) catch |err| {
            self.load_error = err;
            return self;
        };
        defer iog.close(file);
        const raw = iog.readFileAllocHandle(alloc, file, max_file_bytes) catch |err| {
            self.load_error = err;
            return self;
        };
        defer alloc.free(raw);
        self.entries = parseEntries(alloc, raw) catch |err| {
            self.load_error = err;
            return self;
        };
        return self;
    }

    /// True when `tool` of the server identified by `rec` is approved.
    pub fn isApproved(self: *const Store, rec: config.TrustRecord, tool: []const u8) bool {
        const entry = self.find(rec) orelse return false;
        for (entry.tools) |t| {
            if (std.mem.eql(u8, t, tool)) return true;
        }
        return false;
    }

    /// Approve `tool` of the server identified by `rec`, in memory. Call
    /// `save` to make it durable.
    pub fn approve(self: *Store, rec: config.TrustRecord, tool: []const u8) !void {
        if (tool.len == 0) return error.EmptyToolName;
        if (self.find(rec)) |entry| {
            for (entry.tools) |t| {
                if (std.mem.eql(u8, t, tool)) return;
            }
            const grown = try self.alloc.realloc(entry.tools, entry.tools.len + 1);
            entry.tools = grown;
            entry.tools[entry.tools.len - 1] = try self.alloc.dupe(u8, tool);
            self.dirty = true;
            return;
        }
        const grown = try self.alloc.realloc(self.entries, self.entries.len + 1);
        self.entries = grown;
        const name = try self.alloc.dupe(u8, rec.name);
        errdefer self.alloc.free(name);
        const tools = try self.alloc.alloc([]const u8, 1);
        errdefer self.alloc.free(tools);
        tools[0] = try self.alloc.dupe(u8, tool);
        self.entries[self.entries.len - 1] = .{
            .name = name,
            .identity_hash = rec.identity_hash,
            .tools = tools,
        };
        self.dirty = true;
    }

    /// Imports the MCP rules of a foreign approval store.
    ///
    /// The foreign store is the wild one: `{"version": 1, "rules":
    /// [{"tool": "mcp:<server>/<tool>", "target": "", "decision":
    /// "allow_always"}]}`. pz does not use that format. It reads it only to
    /// pick up the decisions the operator already made, and it re-binds
    /// every imported decision to the identity the server has now: a server
    /// whose command or endpoint changes loses the imported approval,
    /// exactly as it loses a pz-made one.
    ///
    /// Only a rule that names an MCP tool, that says `allow_always` and
    /// that carries no target is imported. A rule with a target is narrowed
    /// to one argument, and pz's store has no such axis for an MCP tool.
    ///
    /// The store is not written back: the caller decides when to `save`.
    pub fn importForeignRules(
        self: *Store,
        alloc: std.mem.Allocator,
        path: []const u8,
        servers: []const config.ServerConfig,
    ) !ImportResult {
        const file = iog.openFileAbsolute(path, .{}) catch |err| switch (err) {
            error.FileNotFound, error.NotDir => return error.ForeignStoreNotFound,
            else => return error.ForeignStoreUnreadable,
        };
        defer iog.close(file);
        const raw = iog.readFileAllocHandle(alloc, file, max_file_bytes) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return error.ForeignStoreUnreadable,
        };
        defer alloc.free(raw);

        const parsed = try std.json.parseFromSlice(std.json.Value, alloc, raw, .{
            .allocate = .alloc_always,
        });
        defer parsed.deinit();
        const root = parsed.value;
        if (root != .object) return error.ForeignStoreUnreadable;
        const rules_v = root.object.get("rules") orelse return error.ForeignStoreUnreadable;
        if (rules_v != .array) return error.ForeignStoreUnreadable;

        var result = ImportResult{};
        for (rules_v.array.items) |item| {
            if (item != .object) {
                result.skipped += 1;
                continue;
            }
            const tool_v = item.object.get("tool") orelse {
                result.skipped += 1;
                continue;
            };
            if (tool_v != .string) {
                result.skipped += 1;
                continue;
            }
            const decision_v = item.object.get("decision") orelse {
                result.skipped += 1;
                continue;
            };
            if (decision_v != .string or !std.mem.eql(u8, decision_v.string, "allow_always")) {
                result.skipped += 1;
                continue;
            }
            // A rule with a target is narrowed to one argument. pz's store
            // has no such axis for an MCP tool, so such a rule is not
            // imported.
            if (item.object.get("target")) |target| {
                if (target != .string or target.string.len != 0) {
                    result.skipped += 1;
                    continue;
                }
            }
            const split = naming.splitWildRuleKey(tool_v.string) orelse {
                result.skipped += 1;
                continue;
            };
            // The rule must name a server pz knows, and it is re-bound to
            // the identity that server has now.
            var bound = false;
            for (servers) |srv| {
                if (!std.mem.eql(u8, srv.name, split.server)) continue;
                try self.approve(config.trustRecord(srv), split.tool);
                result.imported += 1;
                bound = true;
                break;
            }
            if (!bound) result.unknown += 1;
        }
        return result;
    }

    /// Write the store back to `path`, creating the parent directory.
    pub fn save(self: *Store) !void {
        if (self.path.len == 0) return error.NoTrustPath;
        const payload = try self.encode();
        defer self.alloc.free(payload);
        try self.writeTo(self.path, payload);
        self.dirty = false;
    }

    /// The store as a JSON document. Owned by the caller.
    pub fn encode(self: *const Store) ![]u8 {
        var aw: std.Io.Writer.Allocating = .init(self.alloc);
        defer aw.deinit();
        const w = &aw.writer;
        try w.writeAll("{\"version\":");
        try w.print("{d}", .{format_version});
        try w.writeAll(",\"servers\":{");
        for (self.entries, 0..) |entry, i| {
            if (i != 0) try w.writeAll(",");
            try writeJsonString(w, entry.name);
            try w.writeAll(":{\"identity_hash\":\"");
            var hex: [config.identity_hash_len * 2]u8 = undefined;
            _ = std.fmt.bufPrint(&hex, "{x}", .{&entry.identity_hash}) catch unreachable;
            try w.writeAll(&hex);
            try w.writeAll("\",\"tools\":[");
            for (entry.tools, 0..) |tool, j| {
                if (j != 0) try w.writeAll(",");
                try writeJsonString(w, tool);
            }
            try w.writeAll("]}");
        }
        try w.writeAll("}}");
        return aw.toOwnedSlice();
    }

    fn writeTo(_: *Store, path: []const u8, payload: []const u8) !void {
        if (std.fs.path.dirname(path)) |dir| {
            iog.makeDirAbsolute(dir) catch |err| switch (err) {
                error.PathAlreadyExists => {},
                else => return err,
            };
        }
        const file = try iog.createFileAbsolute(path, .{});
        defer iog.close(file);
        try iog.fileWriteAll(file, payload);
    }

    fn find(self: *const Store, rec: config.TrustRecord) ?*Entry {
        for (self.entries) |*entry| {
            if (!std.mem.eql(u8, entry.name, rec.name)) continue;
            if (!std.mem.eql(u8, &entry.identity_hash, &rec.identity_hash)) continue;
            return entry;
        }
        return null;
    }
};

// ── Internals ────────────────────────────────────────────────────────────

fn parseEntries(alloc: std.mem.Allocator, raw: []const u8) ![]Entry {
    const parsed = try std.json.parseFromSlice(std.json.Value, alloc, raw, .{
        .allocate = .alloc_always,
    });
    defer parsed.deinit();
    const root = parsed.value;
    if (root != .object) return error.ExpectedRootObject;
    const version_v = root.object.get("version") orelse return error.MissingVersion;
    const version: u32 = switch (version_v) {
        .integer => |i| if (i < 0) return error.BadVersion else @intCast(i),
        else => return error.BadVersion,
    };
    if (version != format_version) return error.BadVersion;
    // The wild store has the same version number and a different shape:
    // `{"version": 1, "rules": [...]}`. pz does not read it as one, and it
    // says so instead of failing with a missing key.
    if (root.object.get("rules") != null) return error.ForeignApprovalFormat;
    const servers_v = root.object.get("servers") orelse return error.MissingServers;
    if (servers_v != .object) return error.ExpectedServersObject;

    // Everything the store keeps is copied out of the parse arena: the
    // arena dies with `parsed`, and the store outlives it.
    var out: std.ArrayList(Entry) = .empty;
    errdefer {
        for (out.items) |entry| {
            alloc.free(entry.name);
            for (entry.tools) |t| alloc.free(t);
            alloc.free(entry.tools);
        }
        out.deinit(alloc);
    }
    for (servers_v.object.keys(), servers_v.object.values()) |name, val| {
        if (name.len == 0) return error.EmptyServerName;
        if (val != .object) return error.ExpectedServerObject;
        const hash_v = val.object.get("identity_hash") orelse return error.MissingIdentityHash;
        if (hash_v != .string) return error.ExpectedIdentityHash;
        if (hash_v.string.len != config.identity_hash_len * 2) return error.ExpectedIdentityHash;
        var hash: [config.identity_hash_len]u8 = undefined;
        _ = std.fmt.hexToBytes(&hash, hash_v.string) catch return error.ExpectedIdentityHash;
        const tools_v = val.object.get("tools") orelse return error.MissingTools;
        if (tools_v != .array) return error.ExpectedToolsArray;

        const name_copy = try alloc.dupe(u8, name);
        errdefer alloc.free(name_copy);
        const tools = try alloc.alloc([]const u8, tools_v.array.items.len);
        errdefer {
            for (tools) |t| alloc.free(t);
            alloc.free(tools);
        }
        for (tools_v.array.items, 0..) |item, i| {
            if (item != .string) return error.ExpectedToolName;
            if (item.string.len == 0) return error.ExpectedToolName;
            tools[i] = try alloc.dupe(u8, item.string);
        }
        try out.append(alloc, .{
            .name = name_copy,
            .identity_hash = hash,
            .tools = tools,
        });
    }
    return out.toOwnedSlice(alloc);
}

fn writeJsonString(w: *std.Io.Writer, s: []const u8) !void {
    try w.writeByte('"');
    for (s) |c| {
        switch (c) {
            '"' => try w.writeAll("\\\""),
            '\\' => try w.writeAll("\\\\"),
            '\n' => try w.writeAll("\\n"),
            '\r' => try w.writeAll("\\r"),
            '\t' => try w.writeAll("\\t"),
            0x00...0x08, 0x0b, 0x0c, 0x0e...0x1f => {
                try w.print("\\u{x:0>4}", .{c});
            },
            else => try w.writeByte(c),
        }
    }
    try w.writeByte('"');
}

// ── Tests ────────────────────────────────────────────────────────────────

const testing = std.testing;

fn recFor(name: []const u8, command: []const u8) config.TrustRecord {
    return config.trustRecord(.{ .name = name, .command = command });
}

test "an empty store approves nothing" {
    var store = Store{ .alloc = testing.allocator };
    defer store.deinit();
    try testing.expect(!store.isApproved(recFor("fs", "cmd"), "fs_glob"));
}

test "approve then isApproved matches name command hash and tool" {
    var store = Store{ .alloc = testing.allocator };
    defer store.deinit();
    const rec = recFor("fs", "cmd");
    try store.approve(rec, "fs_glob");
    try testing.expect(store.isApproved(rec, "fs_glob"));
    try testing.expect(!store.isApproved(rec, "fs_stat"));
    // Another tool on the same server is not covered.
    try testing.expect(!store.isApproved(recFor("fs", "cmd"), "other"));
    // The same tool on a server with a different command is not covered.
    try testing.expect(!store.isApproved(recFor("fs", "other-cmd"), "fs_glob"));
    // The same command under another name is not covered.
    try testing.expect(!store.isApproved(recFor("fs2", "cmd"), "fs_glob"));
}

test "approve is idempotent" {
    var store = Store{ .alloc = testing.allocator };
    defer store.deinit();
    const rec = recFor("fs", "cmd");
    try store.approve(rec, "fs_glob");
    try store.approve(rec, "fs_glob");
    try testing.expectEqual(@as(usize, 1), store.entries.len);
    try testing.expectEqual(@as(usize, 1), store.entries[0].tools.len);
}

test "save and load round trip keeps approvals" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try iog.realpathAlloc(testing.allocator, tmp.dir, ".");
    defer testing.allocator.free(path);
    const file_path = try std.fs.path.join(testing.allocator, &.{ path, "mcp-trust.json" });
    defer testing.allocator.free(file_path);

    var store = Store{ .alloc = testing.allocator, .path = file_path };
    defer store.deinit();
    try store.approve(recFor("fs", "cmd"), "fs_glob");
    try store.approve(recFor("fs", "cmd"), "fs_stat");
    try store.save();

    var loaded = Store.load(testing.allocator, file_path);
    defer loaded.deinit();
    try testing.expect(loaded.load_error == null);
    const rec = recFor("fs", "cmd");
    try testing.expect(loaded.isApproved(rec, "fs_glob"));
    try testing.expect(loaded.isApproved(rec, "fs_stat"));
    try testing.expect(!loaded.isApproved(rec, "fs_write"));
}

test "a missing file yields an empty store" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try iog.realpathAlloc(testing.allocator, tmp.dir, ".");
    defer testing.allocator.free(path);
    const file_path = try std.fs.path.join(testing.allocator, &.{ path, "nope.json" });
    defer testing.allocator.free(file_path);

    var store = Store.load(testing.allocator, file_path);
    defer store.deinit();
    try testing.expect(store.load_error != null);
    try testing.expectEqual(@as(usize, 0), store.entries.len);
    try testing.expect(!store.isApproved(recFor("fs", "cmd"), "fs_glob"));
}

test "a corrupt file yields an empty store" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try iog.realpathAlloc(testing.allocator, tmp.dir, ".");
    defer testing.allocator.free(path);
    const file_path = try std.fs.path.join(testing.allocator, &.{ path, "mcp-trust.json" });
    defer testing.allocator.free(file_path);
    try tmp.dir.writeFile(iog.get(), .{ .sub_path = "mcp-trust.json", .data = "{not json" });

    var store = Store.load(testing.allocator, file_path);
    defer store.deinit();
    try testing.expect(store.load_error != null);
    try testing.expectEqual(@as(usize, 0), store.entries.len);
    try testing.expect(!store.isApproved(recFor("fs", "cmd"), "fs_glob"));
}

test "a file with an unknown version approves nothing" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try iog.realpathAlloc(testing.allocator, tmp.dir, ".");
    defer testing.allocator.free(path);
    const file_path = try std.fs.path.join(testing.allocator, &.{ path, "mcp-trust.json" });
    defer testing.allocator.free(file_path);
    try tmp.dir.writeFile(iog.get(), .{ .sub_path = "mcp-trust.json", .data =
        \\{"version":99,"servers":{"fs":{"identity_hash":"0000000000000000000000000000000000000000000000000000000000000000","tools":["fs_glob"]}}}
    });

    var store = Store.load(testing.allocator, file_path);
    defer store.deinit();
    try testing.expect(store.load_error != null);
    try testing.expect(!store.isApproved(recFor("fs", "cmd"), "fs_glob"));
}
