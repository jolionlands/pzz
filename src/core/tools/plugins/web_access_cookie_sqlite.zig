//! Read-only SQLite queries for copied public browser-cookie databases.
//! Native system SQLite replaces node:sqlite; the pin's CLI/Python backends remain explicit.
const std = @import("std");
const builtin = @import("builtin");
const plugin = @import("../plugin.zig");
const Allocator = std.mem.Allocator;
pub const Failure = enum { unavailable, query };
pub const Reply = union(enum) { rows: std.json.Array, failed: Failure };

const Database = opaque {};
const Statement = opaque {};
const Api = struct {
    library: Library,
    open_v2: *const fn ([*:0]const u8, *?*Database, c_int, ?[*:0]const u8) callconv(.c) c_int,
    close_v2: *const fn (*Database) callconv(.c) c_int,
    prepare_v2: *const fn (*Database, [*:0]const u8, c_int, *?*Statement, ?*?[*:0]const u8) callconv(.c) c_int,
    finalize: *const fn (*Statement) callconv(.c) c_int,
    step: *const fn (*Statement) callconv(.c) c_int,
    column_count: *const fn (*Statement) callconv(.c) c_int,
    column_type: *const fn (*Statement, c_int) callconv(.c) c_int,
    column_name: *const fn (*Statement, c_int) callconv(.c) ?[*:0]const u8,
    column_text: *const fn (*Statement, c_int) callconv(.c) ?[*]const u8,
    column_bytes: *const fn (*Statement, c_int) callconv(.c) c_int,
    column_int64: *const fn (*Statement, c_int) callconv(.c) i64,
    column_double: *const fn (*Statement, c_int) callconv(.c) f64,

    fn load() !?Api {
        var library = try Library.open() orelse return null;
        errdefer library.close();
        var result: Api = undefined;
        result.library = library;
        inline for (@typeInfo(Api).@"struct".field_names, @typeInfo(Api).@"struct".field_types) |name, Field| {
            if (comptime !std.mem.eql(u8, name, "library")) {
                @field(result, name) = library.lookup(Field, "sqlite3_" ++ name) orelse {
                    library.close();
                    return null;
                };
            }
        }
        return result;
    }
};

const Library = struct {
    posix: if (builtin.os.tag == .windows) void else std.DynLib = undefined,
    windows: ?*anyopaque = null,
    extern "kernel32" fn LoadLibraryExW([*:0]const u16, ?*anyopaque, u32) callconv(.winapi) ?*anyopaque;
    // FARPROC is a function pointer. ARM64 code addresses have stricter
    // alignment than a pointer to opaque data.
    extern "kernel32" fn GetProcAddress(*anyopaque, [*:0]const u8) callconv(.winapi) ?*const fn () callconv(.winapi) isize;
    extern "kernel32" fn FreeLibrary(*anyopaque) callconv(.winapi) i32;

    fn open() !?Library {
        if (builtin.os.tag == .windows) {
            // System32 only: never load a browser- or working-directory supplied DLL.
            const handle = LoadLibraryExW(std.unicode.utf8ToUtf16LeStringLiteral("winsqlite3.dll"), null, 0x800) orelse return null;
            return .{ .windows = handle };
        }
        const name = if (builtin.os.tag == .macos) "/usr/lib/libsqlite3.dylib" else "libsqlite3.so.0";
        const library = std.DynLib.open(name) catch |err| switch (err) {
            error.OutOfMemory => return err,
            else => return null, // An unavailable native backend is followed by the pin's explicit process backends.
        };
        return .{ .posix = library };
    }
    fn lookup(self: *Library, comptime T: type, comptime name: [:0]const u8) ?T {
        if (builtin.os.tag == .windows) return @ptrCast(GetProcAddress(self.windows.?, name) orelse return null);
        return self.posix.lookup(T, name);
    }
    fn close(self: *Library) void {
        if (builtin.os.tag == .windows) {
            _ = FreeLibrary(self.windows.?);
        } else self.posix.close();
    }
};

test "Windows system SQLite resolves and calls the native query functions" {
    if (builtin.os.tag != .windows) return error.SkipZigTest;
    var system_library = try Library.open() orelse return error.SkipZigTest;
    defer system_library.close();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const result = try native(arena.allocator(), ":memory:", "SELECT 42 AS answer");
    try std.testing.expect(result == .rows);
    try std.testing.expectEqual(@as(usize, 1), result.rows.items.len);
    const value = result.rows.items[0].object.get("answer") orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(i64, 42), value.integer);
}

fn native(alloc: Allocator, path: []const u8, sql: []const u8) !Reply {
    var api = try Api.load() orelse return .{ .failed = .unavailable };
    defer api.library.close();
    const path_z = try alloc.dupeSentinel(u8, path, 0);
    const sql_z = try alloc.dupeSentinel(u8, sql, 0);
    var database: ?*Database = null;
    const opened = api.open_v2(path_z, &database, 0x1, null); // SQLITE_OPEN_READONLY
    defer if (database) |db| {
        _ = api.close_v2(db);
    };
    if (opened == 7) return error.OutOfMemory;
    if (opened != 0) return .{ .failed = .query };
    var statement: ?*Statement = null;
    const prepared = api.prepare_v2(database.?, sql_z, -1, &statement, null);
    defer if (statement) |stmt| {
        _ = api.finalize(stmt);
    };
    if (prepared == 7) return error.OutOfMemory;
    if (prepared != 0 or statement == null) return .{ .failed = .query };
    var rows = std.json.Array.init(alloc);
    while (true) {
        const step = api.step(statement.?);
        if (step == 101) break; // SQLITE_DONE
        if (step == 7) return error.OutOfMemory;
        if (step != 100) return .{ .failed = .query }; // SQLITE_ROW
        var row: std.json.ObjectMap = .empty;
        const count = api.column_count(statement.?);
        for (0..@intCast(count)) |index| {
            const col: c_int = @intCast(index);
            const name = api.column_name(statement.?, col) orelse return .{ .failed = .query };
            const value: std.json.Value = switch (api.column_type(statement.?, col)) {
                1 => .{ .integer = api.column_int64(statement.?, col) },
                2 => .{ .float = api.column_double(statement.?, col) },
                3 => blk: {
                    const text = api.column_text(statement.?, col) orelse break :blk .null;
                    const len = api.column_bytes(statement.?, col);
                    if (len < 0) return .{ .failed = .query };
                    break :blk .{ .string = try @import("web_access_utf8.zig").decode(alloc, text[0..@intCast(len)], false) };
                },
                // Node SQLite returns a Uint8Array for BLOB, never a cookie string.
                else => .null,
            };
            try row.put(alloc, try alloc.dupe(u8, std.mem.span(name)), value);
        }
        try rows.append(.{ .object = row });
    }
    return .{ .rows = rows };
}

/// All returned nodes are allocated in the caller's request arena.
pub fn query(ctx: *const plugin.Ctx, alloc: Allocator, path: []const u8, sql: []const u8) !Reply {
    if (ctx.canceled()) return error.Aborted;
    var query_failed = false;
    if (!std.mem.eql(u8, ctx.env.get("PI_WEB_ACCESS_DISABLE_NODE_SQLITE") orelse "", "1")) {
        const result = try native(alloc, path, sql);
        switch (result) {
            .rows => return result,
            .failed => |failure| query_failed = failure == .query,
        }
    }
    const python = "import json,sqlite3,sys\ntry:\n c=sqlite3.connect('file:'+sys.argv[1]+'?mode=ro',uri=True)\n c.row_factory=sqlite3.Row\n print(json.dumps([dict(r) for r in c.execute(sys.argv[2]).fetchall()]))\nexcept Exception:\n sys.exit(1)";
    const commands = [_][]const []const u8{
        &.{ "sqlite3", "-readonly", "-json", path, sql },
        &.{ "python3", "-c", python, path, sql },
    };
    for (commands) |argv| {
        var environment = try ctx.env.snapshot(alloc);
        defer environment.deinit();
        const ran = ctx.proc.request(alloc, .{ .argv = argv, .env_map = &environment, .timeout_ms = 5000, .stdout_limit = 1024 * 1024, .stderr_limit = 1024 * 1024, .cancel = ctx.cancel }) catch |err| switch (err) {
            error.OutOfMemory, error.Aborted, error.Canceled, error.RequestUnsupported => return err,
            error.FileNotFound => continue,
            else => {
                query_failed = true;
                continue;
            },
        };
        defer ran.deinit(alloc);
        if (ran.code != 0) {
            query_failed = true;
            continue;
        }
        const parsed = std.json.parseFromSlice(std.json.Value, alloc, if (ran.stdout.len == 0) "[]" else ran.stdout, .{ .allocate = .alloc_always }) catch |err| switch (err) {
            error.OutOfMemory, error.ValueTooLong => return err,
            else => {
                query_failed = true;
                continue;
            },
        };
        // Nodes already belong to the caller arena; the returned tree must remain alive.
        if (parsed.value == .array) return .{ .rows = parsed.value.array };
        query_failed = true;
    }
    return .{ .failed = if (query_failed) .query else .unavailable };
}
