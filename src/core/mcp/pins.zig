//! Per-tool integrity pins for MCP servers.
//!
//! A pin records what one tool looked like when the operator approved it.
//! The pinned value is the SHA-256 of the tool's name, its description and
//! its input schema, canonically serialised. A server that changes what a
//! tool says, or what it accepts, after that changes the pin, and the tool
//! is refused until it is approved again.
//!
//! This is the strongest defence pz has against a server that was hijacked
//! or that starts lying. An approval is a decision about one definition of
//! one tool, not a standing permission for whatever that tool becomes.
//!
//! The file is `<home>/.pz/mcp-pins.json`:
//!
//! ```json
//! {
//!   "version": 1,
//!   "pins": {
//!     "fs/fs_glob": "<64 lowercase hex chars>"
//!   }
//! }
//! ```
//!
//! The key is `<server>/<tool>`, the shape the wild pin store uses
//! (`mcp_pins.json`). The hash is pz's own, so the two stores are not
//! interchangeable; see `PARITY.md`, row MCPX-06.
//!
//! Fail closed: a file that cannot be read or parsed, a file with another
//! version, and a pin that does not match the tool in front of pz all mean
//! "this tool is not trusted". A missing pin is not a failure: the tool is
//! simply unpinned, and it still needs an approval before it may run.

const std = @import("std");
const iog = @import("iog");
const client = @import("client.zig");

/// Path of the pin file relative to the home directory.
pub const pin_rel_path = ".pz/mcp-pins.json";

/// Version written into the file. A file with another version is ignored.
pub const format_version: u32 = 1;

/// Longest pin file accepted, so a runaway file cannot exhaust memory.
pub const max_file_bytes: usize = 1024 * 1024;

/// Length of a pin hash in bytes.
pub const hash_len: usize = std.crypto.hash.sha2.Sha256.digest_length;

/// Separator between the server name and the tool name in a pin key.
pub const key_separator = "/";

/// One pinned tool.
pub const Pin = struct {
    /// Server name, as it appears in the MCP configuration.
    server: []const u8,
    /// Tool name, as the server published it.
    tool: []const u8,
    /// The hash of the tool's definition when it was pinned.
    hash: [hash_len]u8,
};

/// The pin store: the on-disk truth about what each tool looked like when
/// it was approved.
pub const Store = struct {
    alloc: std.mem.Allocator,
    /// Path the store was loaded from. Empty when there is no file.
    path: []const u8 = "",
    /// The pins, owned.
    pins: []Pin = &.{},
    /// Set when the file existed but could not be read or parsed. The store
    /// is then empty: nothing is pinned.
    load_error: ?anyerror = null,
    /// True when the in-memory state differs from the file.
    dirty: bool = false,

    pub fn deinit(self: *Store) void {
        for (self.pins) |p| {
            self.alloc.free(p.server);
            self.alloc.free(p.tool);
        }
        self.alloc.free(self.pins);
        self.pins = &.{};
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
        self.pins = parsePins(alloc, raw) catch |err| {
            self.load_error = err;
            return self;
        };
        return self;
    }

    /// The pin of one tool, if the store holds one.
    pub fn find(self: *const Store, server: []const u8, tool: []const u8) ?*const Pin {
        for (self.pins) |*p| {
            if (!std.mem.eql(u8, p.server, server)) continue;
            if (!std.mem.eql(u8, p.tool, tool)) continue;
            return p;
        }
        return null;
    }

    /// The pin of one tool, if the store holds one, as a mutable pointer.
    fn findMut(self: *Store, server: []const u8, tool: []const u8) ?*Pin {
        for (self.pins) |*p| {
            if (!std.mem.eql(u8, p.server, server)) continue;
            if (!std.mem.eql(u8, p.tool, tool)) continue;
            return p;
        }
        return null;
    }

    /// True when the store holds a pin for that tool and the pin is the one
    /// given. A tool with no pin is never pinned.
    pub fn matches(self: *const Store, server: []const u8, tool: []const u8, hash: [hash_len]u8) bool {
        const p = self.find(server, tool) orelse return false;
        return std.mem.eql(u8, &p.hash, &hash);
    }

    /// Record the pin of one tool, replacing an earlier one.
    pub fn set(self: *Store, server: []const u8, tool: []const u8, hash: [hash_len]u8) !void {
        if (server.len == 0 or tool.len == 0) return error.EmptyName;
        if (self.findMut(server, tool)) |p| {
            if (std.mem.eql(u8, &p.hash, &hash)) return;
            p.hash = hash;
            self.dirty = true;
            return;
        }
        const server_copy = try self.alloc.dupe(u8, server);
        errdefer self.alloc.free(server_copy);
        const tool_copy = try self.alloc.dupe(u8, tool);
        errdefer self.alloc.free(tool_copy);
        const grown = try self.alloc.realloc(self.pins, self.pins.len + 1);
        self.pins = grown;
        self.pins[self.pins.len - 1] = .{ .server = server_copy, .tool = tool_copy, .hash = hash };
        self.dirty = true;
    }

    /// Write the store back to `path`, creating the parent directory.
    pub fn save(self: *Store) !void {
        if (self.path.len == 0) return error.NoPinPath;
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
        try w.writeAll(",\"pins\":{");
        for (self.pins, 0..) |p, i| {
            if (i != 0) try w.writeAll(",");
            // The key is one string: `<server>/<tool>`.
            const key = try keyFor(self.alloc, p.server, p.tool);
            defer self.alloc.free(key);
            try writeJsonString(w, key);
            try w.writeAll(":\"");
            var hex: [hash_len * 2]u8 = undefined;
            _ = std.fmt.bufPrint(&hex, "{x}", .{&p.hash}) catch unreachable;
            try w.writeAll(&hex);
            try w.writeAll("\"");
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
};

// ── The pinned value ─────────────────────────────────────────────────────

/// The hash of one tool's definition: its name, its description and its
/// input schema, separated by NUL bytes.
///
/// The schema is serialised canonically, with its object keys sorted, so a
/// server that sends the same schema in a different order gets the same
/// pin. A schema that is not JSON is pinned as the text it is.
pub fn definitionHash(alloc: std.mem.Allocator, tool: client.Tool) ![hash_len]u8 {
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    const aa = arena.allocator();

    var aw: std.Io.Writer.Allocating = .init(aa);
    const w = &aw.writer;
    try w.writeAll(tool.name);
    try w.writeByte(0);
    try w.writeAll(tool.description);
    try w.writeByte(0);
    const schema = std.json.parseFromSliceLeaky(std.json.Value, aa, tool.input_schema, .{}) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => null,
    };
    if (schema) |s| {
        try writeCanonical(aa, w, s);
    } else {
        try w.writeAll(tool.input_schema);
    }
    const text = try aw.toOwnedSlice();
    var out: [hash_len]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(text, &out, .{});
    return out;
}

/// The hash of a definition, in the 64 lowercase hex characters the file
/// holds. Owned by the caller.
pub fn hashHex(alloc: std.mem.Allocator, hash: [hash_len]u8) ![]u8 {
    var hex: [hash_len * 2]u8 = undefined;
    _ = std.fmt.bufPrint(&hex, "{x}", .{&hash}) catch unreachable;
    return alloc.dupe(u8, &hex);
}

/// The key one tool is pinned under: `<server>/<tool>`.
pub fn keyFor(alloc: std.mem.Allocator, server: []const u8, tool: []const u8) ![]u8 {
    return std.fmt.allocPrint(alloc, "{s}{s}{s}", .{ server, key_separator, tool });
}

fn writeCanonical(alloc: std.mem.Allocator, w: *std.Io.Writer, v: std.json.Value) !void {
    switch (v) {
        .null => try w.writeAll("null"),
        .bool => |b| try w.writeAll(if (b) "true" else "false"),
        .integer => |i| try w.print("{d}", .{i}),
        .float => |f| try w.print("{d}", .{f}),
        .number_string => |s| try w.writeAll(s),
        .string => |s| try writeJsonString(w, s),
        .array => |arr| {
            try w.writeByte('[');
            for (arr.items, 0..) |item, i| {
                if (i != 0) try w.writeByte(',');
                try writeCanonical(alloc, w, item);
            }
            try w.writeByte(']');
        },
        .object => |obj| {
            // The keys are sorted, so a server that sends the same schema in
            // a different order gets the same pin.
            const keys = try alloc.alloc([]const u8, obj.count());
            defer alloc.free(keys);
            var n: usize = 0;
            for (obj.keys()) |k| {
                keys[n] = k;
                n += 1;
            }
            std.mem.sort([]const u8, keys, {}, lessThanStr);
            try w.writeByte('{');
            for (keys, 0..) |k, i| {
                if (i != 0) try w.writeByte(',');
                try writeJsonString(w, k);
                try w.writeByte(':');
                try writeCanonical(alloc, w, obj.get(k).?);
            }
            try w.writeByte('}');
        },
    }
}

fn lessThanStr(_: void, a: []const u8, b: []const u8) bool {
    return std.mem.lessThan(u8, a, b);
}

// ── Internals ────────────────────────────────────────────────────────────

fn parsePins(alloc: std.mem.Allocator, raw: []const u8) ![]Pin {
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
    const pins_v = root.object.get("pins") orelse return error.MissingPins;
    if (pins_v != .object) return error.ExpectedPinsObject;

    var out: std.ArrayList(Pin) = .empty;
    errdefer {
        for (out.items) |p| {
            alloc.free(p.server);
            alloc.free(p.tool);
        }
        out.deinit(alloc);
    }
    for (pins_v.object.keys(), pins_v.object.values()) |key, val| {
        if (key.len == 0) return error.EmptyPinKey;
        if (val != .string) return error.ExpectedPinHash;
        if (val.string.len != hash_len * 2) return error.ExpectedPinHash;
        const sep = std.mem.indexOf(u8, key, key_separator) orelse return error.MalformedPinKey;
        const server = key[0..sep];
        const tool = key[sep + key_separator.len..];
        if (server.len == 0 or tool.len == 0) return error.MalformedPinKey;
        var hash: [hash_len]u8 = undefined;
        _ = std.fmt.hexToBytes(&hash, val.string) catch return error.ExpectedPinHash;
        const server_copy = try alloc.dupe(u8, server);
        errdefer alloc.free(server_copy);
        const tool_copy = try alloc.dupe(u8, tool);
        errdefer alloc.free(tool_copy);
        try out.append(alloc, .{ .server = server_copy, .tool = tool_copy, .hash = hash });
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

fn toolOf(name: []const u8, description: []const u8, schema: []const u8) client.Tool {
    return .{
        .name = @constCast(name),
        .description = @constCast(description),
        .input_schema = @constCast(schema),
    };
}

test "mcp: the definition hash changes when the description changes" {
    const a = try definitionHash(testing.allocator, toolOf("echo", "one", "{}"));
    const b = try definitionHash(testing.allocator, toolOf("echo", "two", "{}"));
    try testing.expect(!std.mem.eql(u8, &a, &b));
}

test "mcp: the definition hash changes when the schema changes" {
    const a = try definitionHash(testing.allocator, toolOf("echo", "one", "{\"type\":\"object\"}"));
    const b = try definitionHash(testing.allocator, toolOf("echo", "one", "{\"type\":\"object\",\"required\":[\"x\"]}"));
    try testing.expect(!std.mem.eql(u8, &a, &b));
}

test "mcp: the definition hash does not change when the schema keys are reordered" {
    const a = try definitionHash(testing.allocator, toolOf("echo", "one", "{\"type\":\"object\",\"properties\":{\"a\":{\"type\":\"string\"},\"b\":{\"type\":\"int\"}}}"));
    const b = try definitionHash(testing.allocator, toolOf("echo", "one", "{\"properties\":{\"b\":{\"type\":\"int\"},\"a\":{\"type\":\"string\"}},\"type\":\"object\"}"));
    try testing.expect(std.mem.eql(u8, &a, &b));
}

test "mcp: the definition hash is stable for the same definition" {
    const a = try definitionHash(testing.allocator, toolOf("echo", "one", "{\"type\":\"object\"}"));
    const b = try definitionHash(testing.allocator, toolOf("echo", "one", "{\"type\":\"object\"}"));
    try testing.expect(std.mem.eql(u8, &a, &b));
}

test "mcp: an empty store pins nothing" {
    var store = Store{ .alloc = testing.allocator };
    defer store.deinit();
    const hash = try definitionHash(testing.allocator, toolOf("echo", "one", "{}"));
    try testing.expect(!store.matches("fs", "echo", hash));
    try testing.expect(store.find("fs", "echo") == null);
}

test "mcp: a pin is found by server and tool" {
    var store = Store{ .alloc = testing.allocator };
    defer store.deinit();
    const hash = try definitionHash(testing.allocator, toolOf("echo", "one", "{}"));
    try store.set("fs", "echo", hash);
    try testing.expect(store.matches("fs", "echo", hash));
    // Another tool of the same server is not pinned.
    try testing.expect(!store.matches("fs", "other", hash));
    // The same tool of another server is not pinned.
    try testing.expect(!store.matches("other", "echo", hash));
}

test "mcp: a changed definition does not match the pin" {
    var store = Store{ .alloc = testing.allocator };
    defer store.deinit();
    const before = try definitionHash(testing.allocator, toolOf("echo", "one", "{}"));
    const after = try definitionHash(testing.allocator, toolOf("echo", "one", "{\"type\":\"object\"}"));
    try store.set("fs", "echo", before);
    try testing.expect(store.matches("fs", "echo", before));
    try testing.expect(!store.matches("fs", "echo", after));
}

test "mcp: save and load round trip keeps the pins" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try iog.realpathAlloc(testing.allocator, tmp.dir, ".");
    defer testing.allocator.free(path);
    const file_path = try std.fs.path.join(testing.allocator, &.{ path, "mcp-pins.json" });
    defer testing.allocator.free(file_path);

    const hash = try definitionHash(testing.allocator, toolOf("echo", "one", "{}"));
    var store = Store{ .alloc = testing.allocator, .path = file_path };
    defer store.deinit();
    try store.set("fs", "echo", hash);
    try store.save();

    var loaded = Store.load(testing.allocator, file_path);
    defer loaded.deinit();
    try testing.expect(loaded.load_error == null);
    try testing.expect(loaded.matches("fs", "echo", hash));
}

test "mcp: a corrupt file yields an empty store" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try iog.realpathAlloc(testing.allocator, tmp.dir, ".");
    defer testing.allocator.free(path);
    const file_path = try std.fs.path.join(testing.allocator, &.{ path, "mcp-pins.json" });
    defer testing.allocator.free(file_path);
    try tmp.dir.writeFile(iog.get(), .{ .sub_path = "mcp-pins.json", .data = "{not json" });

    var store = Store.load(testing.allocator, file_path);
    defer store.deinit();
    try testing.expect(store.load_error != null);
    try testing.expectEqual(@as(usize, 0), store.pins.len);
}

test "mcp: a file with an unknown version pins nothing" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try iog.realpathAlloc(testing.allocator, tmp.dir, ".");
    defer testing.allocator.free(path);
    const file_path = try std.fs.path.join(testing.allocator, &.{ path, "mcp-pins.json" });
    defer testing.allocator.free(file_path);
    try tmp.dir.writeFile(iog.get(), .{ .sub_path = "mcp-pins.json", .data =
        \\{"version":99,"pins":{"fs/echo":"0000000000000000000000000000000000000000000000000000000000000000"}}
    });

    var store = Store.load(testing.allocator, file_path);
    defer store.deinit();
    try testing.expect(store.load_error != null);
    try testing.expectEqual(@as(usize, 0), store.pins.len);
}

test "mcp: the pin key is the server and the tool" {
    const key = try keyFor(testing.allocator, "fs", "fs_glob");
    defer testing.allocator.free(key);
    try testing.expectEqualStrings("fs/fs_glob", key);
}
