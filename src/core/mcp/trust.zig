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
//!   },
//!   "projects": {
//!     "/work/site": {
//!       "db": { "identity_hash": "<64 lowercase hex chars>", "tools": ["query"] }
//!     }
//!   }
//! }
//! ```
//!
//! `servers` holds the approvals that count everywhere (`pz mcp approve`).
//! `projects` holds the ones given for one project, by its root directory
//! ("Allow always in this project"); the key is missing until there is one.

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
    /// The project the approval was given for. Null counts everywhere.
    project: ?[]const u8 = null,

    fn free(self: Entry, alloc: std.mem.Allocator) void {
        alloc.free(self.name);
        for (self.tools) |t| alloc.free(t);
        alloc.free(self.tools);
        if (self.project) |path| alloc.free(path);
    }
};

/// The approval store: the on-disk truth about which MCP tools may run.
pub const Store = struct {
    alloc: std.mem.Allocator,
    /// Path the store was loaded from. Empty when there is no file.
    path: []const u8 = "",
    /// The root directory of the run's project, borrowed. Its own approvals
    /// count next to the ones that count everywhere.
    project: ?[]const u8 = null,
    /// Entries, owned.
    entries: []Entry = &.{},
    /// Set when the file existed but could not be read or parsed. The store
    /// is then empty: nothing is approved.
    load_error: ?anyerror = null,
    /// True when the in-memory state differs from the file.
    dirty: bool = false,

    pub fn deinit(self: *Store) void {
        for (self.entries) |entry| entry.free(self.alloc);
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

    /// True when `tool` of the server identified by `rec` is approved, for
    /// every project or for the run's own.
    pub fn isApproved(self: *const Store, rec: config.TrustRecord, tool: []const u8) bool {
        if (self.approvedFor(null, rec, tool)) return true;
        return self.project != null and self.approvedFor(self.project, rec, tool);
    }

    fn approvedFor(self: *const Store, project: ?[]const u8, rec: config.TrustRecord, tool: []const u8) bool {
        const entry = self.find(project, rec) orelse return false;
        for (entry.tools) |t| {
            if (std.mem.eql(u8, t, tool)) return true;
        }
        return false;
    }

    /// Approve `tool` of the server identified by `rec` for every project, in
    /// memory. Call `save` to make it durable.
    pub fn approve(self: *Store, rec: config.TrustRecord, tool: []const u8) !void {
        return self.approveFor(null, rec, tool);
    }

    /// Approve `tool` for the run's own project (for every project when the
    /// store was given none), in memory.
    pub fn approveHere(self: *Store, rec: config.TrustRecord, tool: []const u8) !void {
        return self.approveFor(self.project, rec, tool);
    }

    fn approveFor(self: *Store, project: ?[]const u8, rec: config.TrustRecord, tool: []const u8) !void {
        if (tool.len == 0) return error.EmptyToolName;
        if (self.find(project, rec)) |entry| {
            for (entry.tools) |t| {
                if (std.mem.eql(u8, t, tool)) return;
            }
            const copy = try self.alloc.dupe(u8, tool);
            errdefer self.alloc.free(copy);
            const grown = try self.alloc.realloc(entry.tools, entry.tools.len + 1);
            grown[grown.len - 1] = copy;
            entry.tools = grown;
            self.dirty = true;
            return;
        }
        const name = try self.alloc.dupe(u8, rec.name);
        errdefer self.alloc.free(name);
        const tools = try self.alloc.alloc([]const u8, 1);
        errdefer self.alloc.free(tools);
        tools[0] = try self.alloc.dupe(u8, tool);
        errdefer self.alloc.free(tools[0]);
        const owner = if (project) |path| try self.alloc.dupe(u8, path) else null;
        errdefer if (owner) |path| self.alloc.free(path);
        const grown = try self.alloc.realloc(self.entries, self.entries.len + 1);
        grown[grown.len - 1] = .{
            .name = name,
            .identity_hash = rec.identity_hash,
            .tools = tools,
            .project = owner,
        };
        self.entries = grown;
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
        try self.writeServers(w, null);
        try w.writeAll("}");
        var projects: usize = 0;
        for (self.entries, 0..) |entry, i| {
            const project = entry.project orelse continue;
            // The first entry of a project writes all of them.
            for (self.entries[0..i]) |earlier| {
                if (sameProject(earlier.project, project)) break;
            } else {
                try w.writeAll(if (projects == 0) ",\"projects\":{" else ",");
                projects += 1;
                try writeJsonString(w, project);
                try w.writeAll(":{");
                try self.writeServers(w, project);
                try w.writeAll("}");
            }
        }
        if (projects != 0) try w.writeAll("}");
        try w.writeAll("}");
        return aw.toOwnedSlice();
    }

    /// The servers of one project, or of `servers`, as the members of a JSON
    /// object.
    fn writeServers(self: *const Store, w: *std.Io.Writer, project: ?[]const u8) !void {
        var written: usize = 0;
        for (self.entries) |entry| {
            if (!sameProject(entry.project, project)) continue;
            if (written != 0) try w.writeAll(",");
            written += 1;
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

    fn find(self: *const Store, project: ?[]const u8, rec: config.TrustRecord) ?*Entry {
        for (self.entries) |*entry| {
            if (!sameProject(entry.project, project)) continue;
            if (!std.mem.eql(u8, entry.name, rec.name)) continue;
            if (!std.mem.eql(u8, &entry.identity_hash, &rec.identity_hash)) continue;
            return entry;
        }
        return null;
    }
};

// ── Internals ────────────────────────────────────────────────────────────

fn sameProject(a: ?[]const u8, b: ?[]const u8) bool {
    const left = a orelse return b == null;
    return std.mem.eql(u8, left, b orelse return false);
}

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
        for (out.items) |entry| entry.free(alloc);
        out.deinit(alloc);
    }
    try parseServers(alloc, &out, servers_v, null);
    if (root.object.get("projects")) |projects_v| {
        if (projects_v != .object) return error.ExpectedProjectsObject;
        for (projects_v.object.keys(), projects_v.object.values()) |project, val| {
            if (project.len == 0) return error.EmptyProject;
            if (val != .object) return error.ExpectedServersObject;
            try parseServers(alloc, &out, val, project);
        }
    }
    return out.toOwnedSlice(alloc);
}

fn parseServers(alloc: std.mem.Allocator, out: *std.ArrayList(Entry), servers_v: std.json.Value, project: ?[]const u8) !void {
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
        var copied: usize = 0;
        errdefer {
            for (tools[0..copied]) |t| alloc.free(t);
            alloc.free(tools);
        }
        for (tools_v.array.items) |item| {
            if (item != .string) return error.ExpectedToolName;
            if (item.string.len == 0) return error.ExpectedToolName;
            tools[copied] = try alloc.dupe(u8, item.string);
            copied += 1;
        }
        const owner = if (project) |path| try alloc.dupe(u8, path) else null;
        errdefer if (owner) |path| alloc.free(path);
        try out.append(alloc, .{
            .name = name_copy,
            .identity_hash = hash,
            .tools = tools,
            .project = owner,
        });
    }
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

test "MCP-ASK an approval for one project counts there and nowhere else" {
    const alloc = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try iog.realpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(root);
    const path = try std.fs.path.join(alloc, &.{ root, "mcp-trust.json" });
    defer alloc.free(path);
    const db = recFor("db", "cmd");
    const fs = recFor("fs", "cmd");
    {
        var store = Store{ .alloc = alloc, .path = path, .project = "/work/a" };
        defer store.deinit();
        try store.approveHere(db, "query");
        try store.approve(fs, "stat");
        try store.approveHere(fs, "write");
        try store.approveHere(db, "query"); // once is enough
        store.project = "/work/b \"quoted\"";
        try store.approveHere(db, "drop");
        try store.save();
        const raw = try store.encode();
        defer alloc.free(raw);
        const hash = std.fmt.bytesToHex(db.identity_hash, .lower);
        const want = try std.fmt.allocPrint(alloc, "{{\"version\":1,\"servers\":{{\"fs\":{{\"identity_hash\":\"{s}\",\"tools\":[\"stat\"]}}}}," ++
            "\"projects\":{{\"/work/a\":{{\"db\":{{\"identity_hash\":\"{s}\",\"tools\":[\"query\"]}},\"fs\":{{\"identity_hash\":\"{s}\",\"tools\":[\"write\"]}}}}," ++
            "\"/work/b \\\"quoted\\\"\":{{\"db\":{{\"identity_hash\":\"{s}\",\"tools\":[\"drop\"]}}}}}}}}", .{ hash, hash, hash, hash });
        defer alloc.free(want);
        try testing.expectEqualStrings(want, raw);
    }
    var store = Store.load(alloc, path);
    defer store.deinit();
    try testing.expect(store.load_error == null);
    const Case = struct { project: ?[]const u8, query: bool, drop: bool, stat: bool, write: bool };
    for ([_]Case{
        .{ .project = "/work/a", .query = true, .drop = false, .stat = true, .write = true },
        .{ .project = "/work/b \"quoted\"", .query = false, .drop = true, .stat = true, .write = false },
        .{ .project = "/work", .query = false, .drop = false, .stat = true, .write = false },
        .{ .project = null, .query = false, .drop = false, .stat = true, .write = false },
    }) |case| {
        store.project = case.project;
        try testing.expectEqual(case.query, store.isApproved(db, "query"));
        try testing.expectEqual(case.drop, store.isApproved(db, "drop"));
        try testing.expectEqual(case.stat, store.isApproved(fs, "stat"));
        try testing.expectEqual(case.write, store.isApproved(fs, "write"));
        // A server whose command moved has lost the project's approval too.
        try testing.expect(!store.isApproved(recFor("db", "other"), "query"));
    }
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
