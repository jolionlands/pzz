//! The tool catalogue cache of the MCP servers that start on first use.
//!
//! With `mcpStart: "lazy"` (the default, `docs/settings.md`) a server that runs a process is not
//! started at launch. Its tools are declared from what it listed the last time it ran, and the
//! server starts on the first call of one of them, or when `tool_search` loads one. This file is
//! that record: one entry per server, keyed by the server's configuration identity.
//!
//! The file is `<home>/.pz/mcp-tool-cache.json`, beside the pin file. It is pz's own state: a Pi
//! profile is never written.
//!
//! ```json
//! {
//!   "version": 2,
//!   "servers": {
//!     "<server>": {
//!       "identity": "<64 hex: identity()>",
//!       "resources": false,
//!       "instructions": "<the initialize reply's instructions>" or null,
//!       "tools": [
//!         {"name": "…", "description": "…", "inputSchema": "<compact JSON text>", "hash": "<64 hex>"}
//!       ],
//!       "hash": "<64 hex: entryHash()>"
//!     }
//!   }
//! }
//! ```
//!
//! An entry is what the server answered to `tools/list`, before any filter: the definition's
//! `tools`/`excludeTools`, the pins and the session's switches are applied to it exactly as they
//! are applied to a live listing. `inputSchema` is kept as the text the client produced, so the
//! request declares the same bytes whether the tools came from the cache or from the server.
//!
//! The cache is a recording, not a source of truth:
//! - an entry made for another configuration of the server (`identity`) is not used;
//! - an entry whose tool hashes or own hash (`entryHash`: the resources flag, the instructions,
//!   the tools) do not match its fields is not used. The hashes find damage, not a deliberate
//!   edit: whoever can write the file can write the hashes too;
//! - the manager does not use an entry with a tool whose hash is not that tool's pin, and the
//!   cache never pins: a pin is only ever taken from a live listing.
//!
//! The file is trusted like `settings.json` and the pins beside it: whoever can write `~/.pz`
//! can already make pz start any command. Until a server starts, its unpinned tools, the tools of
//! a preapproved server and its instructions are declared to the model as the file has them.
//! Calls always go to the live server, and its listing replaces the cached one when it starts.
//!
//! An entry that is not used is not an error. Its server starts at launch, as every server did
//! before lazy start, and the live listing writes the entry again. The reason is kept
//! (`Miss`) so `/mcp` can say why a server started.
const std = @import("std");
const iog = @import("iog");
const client = @import("client.zig");
const config = @import("config.zig");
const pins = @import("pins.zig");
const fs_secure = @import("../fs_secure.zig");

const Allocator = std.mem.Allocator;
const Sha256 = std.crypto.hash.sha2.Sha256;

/// Path of the cache file relative to the home directory.
pub const rel_path = ".pz/mcp-tool-cache.json";

/// Version written into the file. A file with another version is not read: its servers start at
/// launch once and the file is written again. Version 2 added the entry hash.
pub const format_version: u32 = 2;

/// Longest cache file read, so a runaway file cannot exhaust memory.
pub const max_file_bytes: usize = 8 * 1024 * 1024;

/// Length of an identity and of a tool hash, in bytes.
pub const hash_len: usize = Sha256.digest_length;

/// Why the cache could not declare a server's tools. The server then starts at launch.
pub const Miss = enum {
    /// pz has nowhere to keep the cache: the run has no home directory.
    no_cache,
    /// The cache file exists and could not be read or parsed.
    unreadable,
    /// The cache has no entry for the server.
    no_entry,
    /// The entry was made for another configuration of the server.
    changed,
    /// A tool of the entry does not match its own hash: the file was edited.
    edited,
    /// A tool of the entry does not match its pin. The manager decides this one.
    pin_mismatch,

    /// A short name for the reason, for a line that groups servers by it.
    pub fn label(self: Miss) []const u8 {
        return switch (self) {
            .no_cache => "no home directory",
            .unreadable => "cache file unreadable",
            .no_entry => "not cached yet",
            .changed => "configuration changed",
            .edited => "cache entry edited",
            .pin_mismatch => "a cached tool does not match its pin",
        };
    }

    /// The words `/mcp` uses for the reason.
    pub fn text(self: Miss) []const u8 {
        return switch (self) {
            .no_cache => "there is no home directory to keep the tool cache in",
            .unreadable => "the tool cache file could not be read",
            .no_entry => "the tool cache has no entry for it yet",
            .changed => "its configuration changed since its tools were cached",
            .edited => "its tool cache entry was edited",
            .pin_mismatch => "a cached tool does not match its pin",
        };
    }
};

/// One server's entry.
pub const Entry = struct {
    identity: [hash_len]u8,
    /// Whether the server advertised the `resources` capability.
    resources: bool = false,
    /// The `instructions` of the server's `initialize` reply. Owned.
    instructions: ?[]u8 = null,
    /// The listing, in the server's order. Owned; every `snippet` is empty.
    tools: []client.Tool = &.{},
    /// A tool's stored hash did not match its fields. The entry holds no tools and is not used.
    edited: bool = false,
    /// Written in this session: `save` writes it over the file's entry of the same name.
    fresh: bool = false,

    fn deinit(self: *Entry, alloc: Allocator) void {
        if (self.instructions) |text_| alloc.free(text_);
        client.freeTools(alloc, self.tools);
        self.* = undefined;
    }
};

/// What `find` answers for one server.
pub const Found = union(enum) {
    hit: *const Entry,
    miss: Miss,
};

/// The cache, loaded from its file.
pub const Store = struct {
    alloc: Allocator,
    /// The file. Borrowed from the caller, who keeps it for the store's life.
    path: []const u8,
    /// Server name (owned) to entry.
    map: std.StringArrayHashMapUnmanaged(Entry) = .empty,
    /// The file existed and could not be read or parsed. A missing file is not an error: it is
    /// an empty cache.
    load_error: ?anyerror = null,
    /// An entry was written in this session and the file does not have it yet.
    dirty: bool = false,
    /// Moves on every `put`, so a caller can tell whether an entry was put since it last looked
    /// (a write that failed is tried again only then).
    puts: u64 = 0,

    pub fn deinit(self: *Store) void {
        var it = self.map.iterator();
        while (it.next()) |kv| {
            self.alloc.free(kv.key_ptr.*);
            kv.value_ptr.deinit(self.alloc);
        }
        self.map.deinit(self.alloc);
        self.* = undefined;
    }

    /// Loads the cache from `path`. A file that cannot be read or parsed leaves the store empty
    /// and records the reason in `load_error`; only running out of memory is an error.
    pub fn load(alloc: Allocator, path: []const u8) Allocator.Error!Store {
        var self = Store{ .alloc = alloc, .path = path };
        errdefer self.deinit();
        const file = iog.openFileAbsolute(path, .{}) catch |err| switch (err) {
            error.FileNotFound => return self,
            else => {
                self.load_error = err;
                return self;
            },
        };
        defer iog.close(file);
        const raw = iog.readFileAllocHandle(alloc, file, max_file_bytes) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => {
                self.load_error = err;
                return self;
            },
        };
        defer alloc.free(raw);
        self.parse(raw) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => {
                // A file that does not parse is no cache at all: nothing of it is used.
                var it = self.map.iterator();
                while (it.next()) |kv| {
                    self.alloc.free(kv.key_ptr.*);
                    kv.value_ptr.deinit(self.alloc);
                }
                self.map.clearRetainingCapacity();
                self.load_error = err;
            },
        };
        return self;
    }

    /// The entry of `name`, when it was made for `identity` and its tools match their hashes.
    pub fn find(self: *const Store, name: []const u8, identity_: [hash_len]u8) Found {
        if (self.load_error != null) return .{ .miss = .unreadable };
        const entry = self.map.getPtr(name) orelse return .{ .miss = .no_entry };
        if (entry.edited) return .{ .miss = .edited };
        if (!std.mem.eql(u8, &entry.identity, &identity_)) return .{ .miss = .changed };
        return .{ .hit = entry };
    }

    /// Records what a server listed. The tools and the text are copied; the caller keeps its own.
    pub fn put(
        self: *Store,
        name: []const u8,
        identity_: [hash_len]u8,
        tools: []const client.Tool,
        instructions: ?[]const u8,
        resources: bool,
    ) Allocator.Error!void {
        var entry: Entry = .{ .identity = identity_, .resources = resources, .fresh = true };
        entry.tools = try copyTools(self.alloc, tools);
        errdefer client.freeTools(self.alloc, entry.tools);
        if (instructions) |text_| entry.instructions = try self.alloc.dupe(u8, text_);
        errdefer if (entry.instructions) |text_| self.alloc.free(text_);
        const key = try self.alloc.dupe(u8, name);
        errdefer self.alloc.free(key);
        const gop = try self.map.getOrPut(self.alloc, key);
        if (gop.found_existing) {
            self.alloc.free(key);
            gop.value_ptr.deinit(self.alloc);
        }
        gop.value_ptr.* = entry;
        self.dirty = true;
        self.puts +%= 1;
    }

    /// Writes the entries of this session to the file. Another pz may have written the file since
    /// this one read it, so the file is read again: its entries stay, except the ones this
    /// session wrote, which replace theirs. The file is replaced in one rename, so a reader never
    /// sees half of it.
    pub fn save(self: *Store) !void {
        if (self.path.len == 0) return error.NoCachePath;
        var disk = try Store.load(self.alloc, self.path);
        defer disk.deinit();
        const payload = try self.encodeMerged(&disk);
        defer self.alloc.free(payload);
        try writeAtomic(self.alloc, self.path, payload);
        var it = self.map.iterator();
        while (it.next()) |kv| kv.value_ptr.fresh = false;
        self.dirty = false;
    }

    /// Copies of the entries this session wrote, in a store of their own, for a `save` that runs
    /// without the lock the caller holds over this one. From here on they count as written;
    /// `giveBack` undoes that when the save fails.
    pub fn takeFresh(self: *Store) Allocator.Error!Store {
        var out: Store = .{ .alloc = self.alloc, .path = self.path };
        errdefer out.deinit();
        var it = self.map.iterator();
        while (it.next()) |kv| {
            const entry = kv.value_ptr;
            if (!entry.fresh) continue;
            try out.put(kv.key_ptr.*, entry.identity, entry.tools, entry.instructions, entry.resources);
        }
        it = self.map.iterator();
        while (it.next()) |kv| kv.value_ptr.fresh = false;
        self.dirty = false;
        return out;
    }

    /// A save of `taken` (`takeFresh`) failed: its entries are this session's to write again.
    pub fn giveBack(self: *Store, taken: *const Store) void {
        var it = taken.map.iterator();
        while (it.next()) |kv| {
            if (self.map.getPtr(kv.key_ptr.*)) |entry| entry.fresh = true;
        }
        self.dirty = true;
    }

    /// The file's text: the entries of `disk` this session did not write, then this session's.
    fn encodeMerged(self: *const Store, disk: *const Store) ![]u8 {
        var aw: std.Io.Writer.Allocating = .init(self.alloc);
        defer aw.deinit();
        var js: std.json.Stringify = .{ .writer = &aw.writer, .options = .{} };
        try js.beginObject();
        try js.objectField("version");
        try js.write(format_version);
        try js.objectField("servers");
        try js.beginObject();
        var disk_it = disk.map.iterator();
        while (disk_it.next()) |kv| {
            if (kv.value_ptr.edited) continue;
            if (self.map.getPtr(kv.key_ptr.*)) |mine| if (mine.fresh) continue;
            try writeEntry(self.alloc, &js, kv.key_ptr.*, kv.value_ptr);
        }
        var it = self.map.iterator();
        while (it.next()) |kv| {
            if (!kv.value_ptr.fresh) continue;
            try writeEntry(self.alloc, &js, kv.key_ptr.*, kv.value_ptr);
        }
        try js.endObject();
        try js.endObject();
        return aw.toOwnedSlice();
    }

    fn parse(self: *Store, raw: []const u8) !void {
        var arena = std.heap.ArenaAllocator.init(self.alloc);
        defer arena.deinit();
        const a = arena.allocator();
        const root = try std.json.parseFromSliceLeaky(std.json.Value, a, raw, .{});
        if (root != .object) return error.ExpectedRootObject;
        const version = root.object.get("version") orelse return error.MissingVersion;
        if (version != .integer or version.integer != format_version) return error.BadVersion;
        const servers = root.object.get("servers") orelse return error.MissingServers;
        if (servers != .object) return error.BadServers;
        var it = servers.object.iterator();
        while (it.next()) |kv| {
            var entry = try parseEntry(self.alloc, kv.value_ptr.*);
            errdefer entry.deinit(self.alloc);
            const key = try self.alloc.dupe(u8, kv.key_ptr.*);
            errdefer self.alloc.free(key);
            const gop = try self.map.getOrPut(self.alloc, key);
            // JSON object keys are unique once parsed: std.json keeps the last duplicate.
            if (gop.found_existing) return error.DuplicateServer;
            gop.value_ptr.* = entry;
        }
    }
};

/// One entry of the file. An entry whose fields are not the shape `writeEntry` writes is a
/// broken file (an error); an entry whose tools do not match their hashes is an edited one, kept
/// as `edited` so the server's start says why.
fn parseEntry(alloc: Allocator, value: std.json.Value) !Entry {
    if (value != .object) return error.BadEntry;
    const obj = value.object;
    var entry: Entry = .{ .identity = try hexField(obj, "identity") };
    errdefer entry.deinit(alloc);
    const resources = obj.get("resources") orelse return error.BadEntry;
    if (resources != .bool) return error.BadEntry;
    entry.resources = resources.bool;
    const instructions = obj.get("instructions") orelse return error.BadEntry;
    switch (instructions) {
        .null => {},
        .string => |s| entry.instructions = try alloc.dupe(u8, s),
        else => return error.BadEntry,
    }
    const stored_entry = try hexField(obj, "hash");
    const list = obj.get("tools") orelse return error.BadEntry;
    if (list != .array) return error.BadEntry;
    const tool_hashes = try alloc.alloc([hash_len]u8, list.array.items.len);
    defer alloc.free(tool_hashes);
    const tools = try alloc.alloc(client.Tool, list.array.items.len);
    var filled: usize = 0;
    errdefer {
        for (tools[0..filled]) |tool| client.freeToolFields(alloc, tool);
        alloc.free(tools);
    }
    var edited = false;
    for (list.array.items, tool_hashes) |item, *hash| {
        if (item != .object) return error.BadEntry;
        const name = try stringField(item.object, "name");
        const description = try stringField(item.object, "description");
        const schema = try stringField(item.object, "inputSchema");
        const stored = try hexField(item.object, "hash");
        // Hashed from the parsed text, before anything is copied: the step that can fail comes
        // before the copies, and a tool is stored only whole.
        hash.* = try toolHash(alloc, .{ .name = @constCast(name), .description = @constCast(description), .input_schema = @constCast(schema) });
        if (!std.mem.eql(u8, hash, &stored)) edited = true;
        const name_copy = try alloc.dupe(u8, name);
        errdefer alloc.free(name_copy);
        const description_copy = try alloc.dupe(u8, description);
        errdefer alloc.free(description_copy);
        const schema_copy = try alloc.dupe(u8, schema);
        tools[filled] = .{ .name = name_copy, .description = description_copy, .input_schema = schema_copy };
        filled += 1;
    }
    // The entry's own hash covers what the tools' hashes do not: the instructions, which reach
    // the system prompt before the server runs, and the resources flag.
    const entry_hash = entryHash(entry.resources, entry.instructions, tool_hashes);
    if (!std.mem.eql(u8, &entry_hash, &stored_entry)) edited = true;
    if (edited) {
        // Nothing of an edited entry is used, so nothing of it is kept.
        for (tools) |tool| client.freeToolFields(alloc, tool);
        alloc.free(tools);
        filled = 0;
        entry.tools = &.{};
        entry.edited = true;
        return entry;
    }
    entry.tools = tools;
    return entry;
}

fn stringField(obj: std.json.ObjectMap, key: []const u8) ![]const u8 {
    const v = obj.get(key) orelse return error.BadEntry;
    if (v != .string) return error.BadEntry;
    return v.string;
}

fn hexField(obj: std.json.ObjectMap, key: []const u8) ![hash_len]u8 {
    const text_ = try stringField(obj, key);
    if (text_.len != hash_len * 2) return error.BadEntry;
    var out: [hash_len]u8 = undefined;
    _ = std.fmt.hexToBytes(&out, text_) catch return error.BadEntry;
    return out;
}

fn writeEntry(alloc: Allocator, js: *std.json.Stringify, name: []const u8, entry: *const Entry) !void {
    try js.objectField(name);
    try js.beginObject();
    try js.objectField("identity");
    const id_hex = std.fmt.bytesToHex(entry.identity, .lower);
    try js.write(@as([]const u8, &id_hex));
    try js.objectField("resources");
    try js.write(entry.resources);
    try js.objectField("instructions");
    try js.write(entry.instructions);
    // The hashes are of the fields as they are written, so a reader can check them.
    const tool_hashes = try alloc.alloc([hash_len]u8, entry.tools.len);
    defer alloc.free(tool_hashes);
    for (entry.tools, tool_hashes) |tool, *hash| hash.* = try toolHash(alloc, tool);
    try js.objectField("tools");
    try js.beginArray();
    for (entry.tools, tool_hashes) |tool, hash| {
        try js.beginObject();
        try js.objectField("name");
        try js.write(tool.name);
        try js.objectField("description");
        try js.write(tool.description);
        try js.objectField("inputSchema");
        try js.write(tool.input_schema);
        try js.objectField("hash");
        const hash_hex = std.fmt.bytesToHex(hash, .lower);
        try js.write(@as([]const u8, &hash_hex));
        try js.endObject();
    }
    try js.endArray();
    try js.objectField("hash");
    const entry_hex = std.fmt.bytesToHex(entryHash(entry.resources, entry.instructions, tool_hashes), .lower);
    try js.write(@as([]const u8, &entry_hex));
    try js.endObject();
}

/// `pins.definitionHash`, whose writer reports a failed allocation as `WriteFailed`. Here it is
/// what it is, `OutOfMemory`, so a load that runs out of memory says so instead of calling the
/// file unreadable.
fn toolHash(alloc: Allocator, tool: client.Tool) ![hash_len]u8 {
    return pins.definitionHash(alloc, tool) catch |err| switch (err) {
        error.WriteFailed => error.OutOfMemory,
        else => |e| e,
    };
}

/// The hash an entry carries beside its tools' own: of its `resources` flag, its instructions
/// and its tools' hashes, in order. An entry whose hash a reader computes differently is not
/// used. It finds damage (a cut, a flipped flag, a lost tool), not a deliberate edit: whoever
/// can write the file can write the hash too (see the file comment).
pub fn entryHash(resources: bool, instructions: ?[]const u8, tool_hashes: []const [hash_len]u8) [hash_len]u8 {
    var h = Sha256.init(.{});
    h.update("pz mcp tool cache entry\x00");
    h.update(&.{@intFromBool(resources)});
    if (instructions) |text_| {
        h.update(&.{1});
        field(&h, text_);
    } else h.update(&.{0});
    count(&h, tool_hashes.len);
    for (tool_hashes) |hash| h.update(&hash);
    var out: [hash_len]u8 = undefined;
    h.final(&out);
    return out;
}

/// Copies a listing: the name, the description and the schema of every tool. The snippets are
/// the manager's to make, so the copies have none.
pub fn copyTools(alloc: Allocator, tools: []const client.Tool) Allocator.Error![]client.Tool {
    const out = try alloc.alloc(client.Tool, tools.len);
    var filled: usize = 0;
    errdefer {
        for (out[0..filled]) |tool| client.freeToolFields(alloc, tool);
        alloc.free(out);
    }
    for (tools) |tool| {
        const name = try alloc.dupe(u8, tool.name);
        errdefer alloc.free(name);
        const description = try alloc.dupe(u8, tool.description);
        errdefer alloc.free(description);
        const schema = try alloc.dupe(u8, tool.input_schema);
        out[filled] = .{ .name = name, .description = description, .input_schema = schema };
        filled += 1;
    }
    return out;
}

/// The configuration identity of a server: what decides which tools it lists. An entry made for
/// another identity is not used.
///
/// It covers the transport (the endpoint, or the command, its arguments, its directory and its
/// environment as the definition writes it) and the executable pz runs for it (the shared host's
/// copy too). For an executable named by an absolute path the file's size and modification time
/// are part of it, so an updated binary is listed again before its tools are declared. A file
/// that cannot be read for that goes in as its error, which no earlier entry has.
///
/// The filters (`tools`, `excludeTools`), the exposure and the approvals are not part of it: they
/// are applied to the listing after it is read, from the cache as from the server.
pub fn identity(cfg: config.ServerConfig) [hash_len]u8 {
    var h = Sha256.init(.{});
    field(&h, "pz-mcp-tool-cache-identity-v1");
    field(&h, cfg.name);
    field(&h, cfg.url orelse "");
    field(&h, cfg.url_base orelse "");
    field(&h, cfg.url_env orelse "");
    field(&h, cfg.command);
    count(&h, cfg.args.len);
    for (cfg.args) |arg| field(&h, arg);
    field(&h, cfg.cwd orelse "");
    count(&h, cfg.env_names.len);
    for (cfg.env_names) |name| field(&h, name);
    count(&h, cfg.env_values.len);
    for (cfg.env_values) |env| {
        field(&h, env.name);
        field(&h, env.value);
    }
    field(&h, cfg.shared_executable orelse "");
    fileIdentity(&h, cfg.command);
    if (cfg.shared_executable) |path| fileIdentity(&h, path);
    var out: [hash_len]u8 = undefined;
    h.final(&out);
    return out;
}

fn field(h: *Sha256, bytes: []const u8) void {
    count(h, bytes.len);
    h.update(bytes);
}

fn count(h: *Sha256, n: usize) void {
    const len: u64 = n;
    h.update(std.mem.asBytes(&len));
}

fn fileIdentity(h: *Sha256, path: []const u8) void {
    if (!std.fs.path.isAbsolute(path)) return field(h, "relative");
    const stat = std.Io.Dir.cwd().statFile(iog.get(), path, .{}) catch |err| return field(h, @errorName(err));
    field(h, "file");
    count(h, stat.size);
    const mtime: i128 = stat.mtime.nanoseconds;
    h.update(std.mem.asBytes(&mtime));
}

/// Writes `payload` to `path` through a temporary file and one rename, the way pz writes its other
/// state (`docs/settings.md`): the file is created owner-only and never through a link
/// (`fs_secure.createConfined`). The temporary name is this write's own, so two pz processes that
/// save at once cannot remove each other's temporary file; the last rename wins.
fn writeAtomic(alloc: Allocator, path: []const u8, payload: []const u8) !void {
    const dir_path = std.fs.path.dirname(path) orelse return error.NoCacheDirectory;
    const leaf = std.fs.path.basename(path);
    iog.makeDirAbsolute(dir_path) catch |err| switch (err) {
        error.PathAlreadyExists => {},
        else => return err,
    };
    var dir = try std.Io.Dir.openDirAbsolute(iog.get(), dir_path, .{});
    defer dir.close(iog.get());
    var nonce: [8]u8 = undefined;
    iog.randomBytes(&nonce);
    const nonce_hex = std.fmt.bytesToHex(nonce, .lower);
    const tmp = try std.fmt.allocPrint(alloc, ".{s}.{s}.tmp", .{ leaf, @as([]const u8, &nonce_hex) });
    defer alloc.free(tmp);
    var file = try fs_secure.createConfined(dir, tmp, .{ .exclusive = true });
    var open = true;
    errdefer {
        if (open) file.close(iog.get());
        // The error being returned is the one the caller reports; a temporary file that cannot be
        // removed as well is named here, since it cannot be returned too.
        dir.deleteFile(iog.get(), tmp) catch |cleanup| std.log.warn("mcp: cannot remove {s}: {s}", .{ tmp, @errorName(cleanup) });
    }
    try file.writeStreamingAll(iog.get(), payload);
    try file.sync(iog.get());
    file.close(iog.get());
    open = false;
    try dir.rename(tmp, dir, leaf, iog.get());
}
