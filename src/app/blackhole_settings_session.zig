const std = @import("std");
const iog = @import("iog");
const core = @import("../core.zig");
const st = @import("blackhole_settings.zig");
const pi = core.session.pi_format;
const Value = std.json.Value;
const Allocator = std.mem.Allocator;

pub const entry_type = "session-config-pi-blackhole";

/// One run's session scope. Identity follows the live session ID; an unsaved
/// session keeps its config until its first real entry can carry it.
pub const Source = struct {
    alloc: Allocator,
    store: *core.session.SessionStore,
    dir_path: []const u8,
    sid: *[]u8,
    enabled: bool = true,
    mu: std.Io.Mutex = .init,
    identity: ?[]u8 = null,
    pending: ?[]u8 = null,

    pub fn deinit(self: *Source) void {
        if (self.identity) |id| self.alloc.free(id);
        if (self.pending) |raw| self.alloc.free(raw);
        self.identity = null;
        self.pending = null;
    }

    fn sync(self: *Source) !void {
        if (self.identity) |id| if (std.mem.eql(u8, id, self.sid.*)) return;
        const id = try self.alloc.dupe(u8, self.sid.*);
        if (self.identity) |old| self.alloc.free(old);
        if (self.pending) |old| self.alloc.free(old);
        self.identity = id;
        self.pending = null;
    }

    fn available(self: *const Source) bool {
        return self.enabled and self.dir_path.len != 0 and self.sid.*.len != 0;
    }

    fn document(self: *Source) !?pi.Session {
        var dir = try iog.cwd().openDir(iog.get(), self.dir_path, .{});
        defer dir.close(iog.get());
        return core.session.document.load(self.alloc, dir, self.sid.*) catch |err| switch (err) {
            error.FileNotFound => null,
            else => return err,
        };
    }

    pub fn leaf(doc: *const pi.Session) ?[]const u8 {
        return core.session.document.leaf(doc);
    }

    fn flush(self: *Source, doc: *const pi.Session) !bool {
        const raw = self.pending orelse return false;
        const target = leaf(doc) orelse return false;
        var parsed = try std.json.parseFromSlice(Value, self.alloc, raw, .{});
        defer parsed.deinit();
        const data = try std.json.Stringify.valueAlloc(self.alloc, .{
            .leafId = target, .config = parsed.value,
        }, .{});
        defer self.alloc.free(data);
        const custom = [_]core.session.Event.Custom{.{ .custom_type = entry_type, .data_json = data }};
        try self.store.append(self.sid.*, .{ .at_ms = iog.unixMilli(), .custom = &custom });
        self.alloc.free(raw);
        self.pending = null;
        return true;
    }

    pub fn save(self: *Source, config: std.json.ObjectMap) !void {
        self.mu.lockUncancelable(iog.get());
        defer self.mu.unlock(iog.get());
        if (!self.available()) return error.SessionNotAvailable;
        try self.sync();
        const raw = try std.json.Stringify.valueAlloc(self.alloc, Value{ .object = config }, .{});
        if (self.pending) |old| self.alloc.free(old);
        self.pending = raw;
        if (try self.document()) |loaded| {
            var doc = loaded;
            defer doc.deinit();
            _ = try self.flush(&doc);
        }
    }

    pub fn read(self: *Source, arena: Allocator) !std.json.ObjectMap {
        self.mu.lockUncancelable(iog.get());
        defer self.mu.unlock(iog.get());
        if (!self.available()) return .empty;
        try self.sync();
        var loaded = try self.document();
        defer if (loaded) |*doc| doc.deinit();
        if (loaded) |*doc| {
            if (try self.flush(doc)) {
                doc.deinit();
                loaded = null;
                loaded = try self.document();
            }
        }
        if (self.pending) |raw| {
            const parsed = try std.json.parseFromSliceLeaky(Value, arena, raw, .{ .allocate = .alloc_always });
            if (parsed != .object) return error.InvalidSessionConfig;
            return parsed.object;
        }
        const doc = if (loaded) |*value| value else return .empty;
        var chain: std.ArrayList([]const u8) = .empty;
        defer chain.deinit(arena);
        var id = leaf(doc);
        while (id) |current| {
            if (chain.items.len > doc.entries.items.len) return error.InvalidSessionConfigChain;
            try chain.append(arena, current);
            const entry = doc.findEntry(current) orelse break;
            id = entry.parentId();
        }
        var config: std.json.ObjectMap = .empty;
        for (chain.items) |ancestor| {
            var latest: ?std.json.ObjectMap = null;
            for (doc.entries.items) |entry| {
                if (!std.mem.eql(u8, entry.customType() orelse "", entry_type)) continue;
                const data = entry.field("data") orelse return error.InvalidSessionConfig;
                if (data != .object) return error.InvalidSessionConfig;
                const target = data.object.get("leafId") orelse return error.InvalidSessionConfig;
                if (target != .string) return error.InvalidSessionConfig;
                if (!std.mem.eql(u8, target.string, ancestor)) continue;
                const value = data.object.get("config") orelse return error.InvalidSessionConfig;
                if (value != .object) return error.InvalidSessionConfig;
                latest = value.object;
            }
            if (latest) |values| {
                config = values;
                break;
            }
        }
        const raw = try std.json.Stringify.valueAlloc(arena, Value{ .object = config }, .{});
        defer arena.free(raw);
        const owned = try std.json.parseFromSliceLeaky(Value, arena, raw, .{ .allocate = .alloc_always });
        return owned.object;
    }

    pub fn session(self: *Source) st.Session {
        return .{ .context = self, .available_fn = availableFn, .read_fn = readFn, .save_fn = saveFn };
    }

    fn cast(raw: *anyopaque) *Source {
        return @ptrCast(@alignCast(raw));
    }

    fn availableFn(raw: *anyopaque) bool {
        return cast(raw).available();
    }

    fn readFn(raw: *anyopaque, arena: Allocator) anyerror!std.json.ObjectMap {
        return cast(raw).read(arena);
    }

    fn saveFn(raw: *anyopaque, config: std.json.ObjectMap) anyerror!void {
        return cast(raw).save(config);
    }
};
