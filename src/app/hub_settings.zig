//! Exact saved-settings intent. The operation owner must serialize access and
//! retire before completion, cancellation, session/route changes or any reload
//! (including same-address/same-fields replacement), then destroy after callbacks
//! have been restored/joined. This pure module establishes no product authority.
const std = @import("std");
const hub = @import("../core/providers/hub.zig");
const mw01 = @import("../core/tools/hub_tool.zig");
const Allocator = std.mem.Allocator;
const Value = std.json.Value;

pub const Intent = opaque {};
pub const Route = struct {
    profile_dir: ?[]const u8,
    context_path: []const u8,
    prepared: ?*const hub.Prepared,
    dispatch_connection: ?*const hub.Connection,
};
pub const Context = struct { sid: []const u8, cwd: []const u8, route: Route };
pub const Error = error{
    OutOfMemory, InvalidArguments, InvalidSchema, InvalidContext, MissingRoute,
    RouteMismatch, IntentMismatch, IntentUsed, IntentRetired,
};

const max_bytes: usize = 1024 * 1024;
const max_values: usize = 65_536;
const parse_options: std.json.ParseOptions = .{
    .allocate = .alloc_always,
    .parse_numbers = false,
    .duplicate_field_behavior = .@"error",
    .max_value_len = max_bytes,
};

const Identity = struct {
    base_url: []const u8,
    mcp_url: []const u8,
    origin: []const u8,
    mcp_origin: []const u8,
    credential: hub.Credential,
    reject_redirects: bool,

    fn view(connection: *const hub.Connection) Identity {
        return .{
            .base_url = connection.base_url,
            .mcp_url = connection.mcp_url,
            .origin = connection.origin,
            .mcp_origin = connection.mcp_origin,
            .credential = connection.credential,
            .reject_redirects = connection.reject_redirects,
        };
    }

    fn copy(a: Allocator, connection: *const hub.Connection) Allocator.Error!Identity {
        return .{
            .base_url = try a.dupe(u8, connection.base_url),
            .mcp_url = try a.dupe(u8, connection.mcp_url),
            .origin = try a.dupe(u8, connection.origin),
            .mcp_origin = try a.dupe(u8, connection.mcp_origin),
            .credential = switch (connection.credential) {
                .file => |ref| .{ .file = try a.dupe(u8, ref) },
                .environment => |ref| .{ .environment = try a.dupe(u8, ref) },
                .automatic_local => |ref| .{ .automatic_local = try a.dupe(u8, ref) },
                .literal => |ref| .{ .literal = try a.dupe(u8, ref) },
            },
            .reject_redirects = connection.reject_redirects,
        };
    }

    fn eql(left: Identity, right: Identity) bool {
        return std.mem.eql(u8, left.base_url, right.base_url) and
            std.mem.eql(u8, left.mcp_url, right.mcp_url) and
            std.mem.eql(u8, left.origin, right.origin) and
            std.mem.eql(u8, left.mcp_origin, right.mcp_origin) and
            credentialEqual(left.credential, right.credential) and
            left.reject_redirects == right.reject_redirects;
    }
};

const RouteSnapshot = struct {
    profile_dir: ?[]const u8,
    context_path: []const u8,
    identity: Identity,
};

const Storage = struct {
    parent: Allocator,
    arena: std.heap.ArenaAllocator,
    json: []const u8,
    args: Value,
    sid: []const u8,
    cwd: []const u8,
    route: RouteSnapshot,
    state: enum { ready, used, retired },
};

pub fn prepare(alloc: Allocator, request_json: []const u8, native: Context) Error!*Intent {
    try validContext(native);
    const connection = try actualConnection(native.route);
    if (request_json.len > max_bytes or !std.unicode.utf8ValidateSlice(request_json))
        return error.InvalidArguments;

    // Initialize the arena at its final heap address before taking an allocator.
    // No arena or owner value is copied or transferred after this point.
    const owner = try alloc.create(Storage);
    errdefer alloc.destroy(owner);
    owner.parent = alloc;
    owner.arena = std.heap.ArenaAllocator.init(alloc);
    errdefer owner.arena.deinit();

    // Reject decoded duplicate keys before MW01's map parser could collapse them.
    // This temporary parse owner never becomes part of the returned operation.
    {
        const parsed = std.json.parseFromSlice(Value, alloc, request_json, parse_options) catch |err|
            return parseError(err);
        defer parsed.deinit();
        try boundedValue(parsed.value);
    }
    var validated = mw01.prepare(alloc, "supervisor_configure", request_json, .{
        .cwd = native.cwd,
        .session_id = native.sid,
        .tool_call_id = "",
    }, connection.timeout_ms) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.InvalidArguments => return error.InvalidArguments,
        error.InvalidSchema, error.UnknownTool => return error.InvalidSchema,
    };
    defer validated.deinit();

    const a = owner.arena.allocator();
    owner.json = try a.dupe(u8, validated.args_json);
    owner.args = std.json.parseFromSliceLeaky(Value, a, owner.json, parse_options) catch |err|
        return parseError(err);
    try boundedValue(owner.args);
    owner.sid = try a.dupe(u8, native.sid);
    owner.cwd = try a.dupe(u8, native.cwd);
    owner.route = .{
        .profile_dir = if (native.route.profile_dir) |path| try a.dupe(u8, path) else null,
        .context_path = try a.dupe(u8, native.route.context_path),
        .identity = try Identity.copy(a, connection),
    };
    owner.state = .ready;
    return @ptrCast(owner);
}

pub fn request(intent: *const Intent) []const u8 {
    const owner: *const Storage = @ptrCast(@alignCast(intent));
    return owner.json;
}

pub fn consume(intent: *Intent, remote: []const u8, current: Context, args: Value) Error!void {
    const owner = storage(intent);
    switch (owner.state) {
        .used => return error.IntentUsed,
        .retired => return error.IntentRetired,
        .ready => {},
    }
    if (!std.mem.eql(u8, remote, "supervisor_configure")) return error.IntentMismatch;
    try validContext(current);
    const connection = try actualConnection(current.route);
    if (!optionalTextEqual(owner.route.profile_dir, current.route.profile_dir) or
        !std.mem.eql(u8, owner.route.context_path, current.route.context_path) or
        !owner.route.identity.eql(Identity.view(connection))) return error.RouteMismatch;
    if (!std.mem.eql(u8, owner.sid, current.sid) or !std.mem.eql(u8, owner.cwd, current.cwd))
        return error.IntentMismatch;
    if (!try boundedEqual(owner.args, args)) return error.IntentMismatch;
    // Burn before returning to second validation, entropy, policy or Manager.
    owner.state = .used;
}

pub fn retire(intent: *Intent) void {
    storage(intent).state = .retired;
}

pub fn destroy(intent: *Intent) void {
    const owner = storage(intent);
    const parent = owner.parent;
    owner.arena.deinit();
    parent.destroy(owner);
}

fn storage(intent: *Intent) *Storage {
    return @ptrCast(@alignCast(intent));
}

fn parseError(err: anyerror) Error {
    return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        else => error.InvalidArguments,
    };
}

fn validContext(native: Context) Error!void {
    if (!validText(native.sid) or !validPath(native.cwd) or !validPath(native.route.context_path))
        return error.InvalidContext;
    if (native.route.profile_dir) |path| if (!validPath(path)) return error.InvalidContext;
}

fn validText(text: []const u8) bool {
    if (text.len == 0 or !std.unicode.utf8ValidateSlice(text)) return false;
    for (text) |byte| if (byte < 0x20 or byte == 0x7f) return false;
    return true;
}

fn validPath(path: []const u8) bool {
    if (!validText(path)) return false;
    // Windows' isAbsolute also accepts a merely rooted path whose drive depends
    // on process state. Native context must supply an unambiguous absolute path.
    if (@import("builtin").os.tag == .windows) return switch (std.fs.path.getWin32PathType(u8, path)) {
        .drive_absolute, .unc_absolute, .local_device, .root_local_device => true,
        .relative, .rooted, .drive_relative => false,
    };
    return std.fs.path.isAbsolute(path);
}

fn actualConnection(route: Route) Error!*const hub.Connection {
    const selected = route.prepared orelse return error.MissingRoute;
    const dispatch = route.dispatch_connection orelse return error.MissingRoute;
    if (!selected.connection.reject_redirects or !dispatch.reject_redirects or
        !Identity.view(&selected.connection).eql(Identity.view(dispatch))) return error.RouteMismatch;
    return &selected.connection;
}

fn optionalTextEqual(left: ?[]const u8, right: ?[]const u8) bool {
    if (left) |text| return if (right) |other| std.mem.eql(u8, text, other) else false;
    return right == null;
}

fn credentialEqual(left: hub.Credential, right: hub.Credential) bool {
    return switch (left) {
        .file => |ref| switch (right) {
            .file => |other| std.mem.eql(u8, ref, other),
            else => false,
        },
        .environment => |ref| switch (right) {
            .environment => |other| std.mem.eql(u8, ref, other),
            else => false,
        },
        .automatic_local => |ref| switch (right) {
            .automatic_local => |other| std.mem.eql(u8, ref, other),
            else => false,
        },
        .literal => |ref| switch (right) {
            .literal => |other| std.mem.eql(u8, ref, other),
            else => false,
        },
    };
}

const Budget = struct {
    values: usize = 0,
    bytes: usize = 0,

    fn visit(self: *Budget, value: Value, depth: usize) Error!void {
        self.values = std.math.add(usize, self.values, 1) catch return error.InvalidArguments;
        if (self.values > max_values) return error.InvalidArguments;
        switch (value) {
            .object => |obj| {
                if (depth >= 32 or obj.count() > max_values - self.values) return error.InvalidArguments;
                var it = obj.iterator();
                while (it.next()) |entry| {
                    try self.charge(entry.key_ptr.*.len);
                    if (!std.unicode.utf8ValidateSlice(entry.key_ptr.*)) return error.InvalidArguments;
                    try self.visit(entry.value_ptr.*, depth + 1);
                }
            },
            .array => |array| {
                if (depth >= 32 or array.items.len > max_values - self.values) return error.InvalidArguments;
                for (array.items) |item| try self.visit(item, depth + 1);
            },
            .string => |text| {
                try self.charge(text.len);
                if (!std.unicode.utf8ValidateSlice(text)) return error.InvalidArguments;
            },
            .number_string => |token| try self.charge(token.len),
            .integer, .float => return error.InvalidArguments,
            .null, .bool => {},
        }
    }

    fn charge(self: *Budget, count: usize) Error!void {
        self.bytes = std.math.add(usize, self.bytes, count) catch return error.InvalidArguments;
        if (self.bytes > max_bytes) return error.InvalidArguments;
    }
};

fn boundedValue(value: Value) Error!void {
    var budget: Budget = .{};
    try budget.visit(value, 0);
}

fn boundedEqual(left: Value, right: Value) Error!bool {
    // Validate both complete traversals before any early equality mismatch. Each
    // side has its own finite budget; no candidate can hide behind a root mismatch.
    try boundedValue(left);
    try boundedValue(right);
    return equalValues(left, right);
}

// Only called after both trees passed bounds/type validation. Recursion is then
// limited to 32 containers, including for hostile cyclic Value constructions.
fn equalValues(left: Value, right: Value) bool {
    if (std.meta.activeTag(left) != std.meta.activeTag(right)) return false;
    return switch (left) {
        .object => |obj| blk: {
            if (obj.count() != right.object.count()) break :blk false;
            var it = obj.iterator();
            while (it.next()) |entry| {
                const other = right.object.get(entry.key_ptr.*) orelse break :blk false;
                if (!equalValues(entry.value_ptr.*, other)) break :blk false;
            }
            break :blk true;
        },
        .array => |array| blk: {
            if (array.items.len != right.array.items.len) break :blk false;
            for (array.items, right.array.items) |item, other|
                if (!equalValues(item, other)) break :blk false;
            break :blk true;
        },
        .string => |text| std.mem.eql(u8, text, right.string),
        .number_string => |token| std.mem.eql(u8, token, right.number_string),
        .bool => |boolean| boolean == right.bool,
        .null => true,
        .integer, .float => false,
    };
}

const testing = std.testing;
const oh = @import("ohsnap"){};
const revision = "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef";
const legacy = "{\"config\":{\"worker_pool\":[],\"max_retries\":0,\"privacy_mode\":\"standard\"},\"revision\":\"" ++ revision ++ "\"}";
const v2 = "{\"config\":{\"schema_version\":2,\"defaults\":{\"max_parallel\":1,\"worker_pool\":[\"first\",\"second\"]},\"default_tier\":null,\"tiers\":[],\"rules\":[]},\"revision\":\"" ++ revision ++ "\"}";

fn fixturePrepared() !hub.Prepared {
    return hub.prepare(testing.allocator, .{
        .connection = .{ .credential = .{ .environment = "MW03S_SYNTHETIC_REFERENCE" } },
        .catalog_json = "{\"providers\":[{\"name\":\"lane\",\"models\":[\"model\"]}]}",
        .selected_model = "model",
    });
}

fn fixtureContext(prepared: *const hub.Prepared, dispatch: *const hub.Connection) Context {
    return .{
        .sid = "native-session",
        .cwd = syn_work,
        .route = .{
            .profile_dir = syn_profile,
            .context_path = syn_context,
            .prepared = prepared,
            .dispatch_connection = dispatch,
        },
    };
}

fn parse(raw: []const u8) !std.json.Parsed(Value) {
    return std.json.parseFromSlice(Value, testing.allocator, raw, .{
        .allocate = .alloc_always,
        .parse_numbers = false,
        .duplicate_field_behavior = .@"error",
        .max_value_len = 1024 * 1024,
    });
}

// Real MW01 preparation proves positive fixtures are schema-valid before they
// reach the unavailable intent seam. It also destroys the temporary owner first.
fn validatedIntent(a: Allocator, raw: []const u8, native: Context) !*Intent {
    {
        var call = try mw01.prepare(testing.allocator, "supervisor_configure", raw, .{
            .cwd = native.cwd, .session_id = native.sid, .tool_call_id = "",
        }, native.route.prepared.?.connection.timeout_ms);
        defer call.deinit();
    }
    return prepare(a, raw, native);
}

fn configured(config: []const u8) ![]u8 {
    return std.fmt.allocPrint(testing.allocator, "{{\"config\":{s},\"revision\":\"{s}\"}}", .{ config, revision });
}

// Test fixtures need a path that is absolute on the host running the suite: Windows wants a
// drive, POSIX wants a root. These stay comptime-known so `.*` still yields an owned array.
const win_host = @import("builtin").os.tag == .windows;
const syn_work = if (win_host) "C:/synthetic/work" else "/synthetic/work";
const syn_profile = if (win_host) "C:/synthetic/profile" else "/synthetic/profile";
const syn_profile_upper = if (win_host) "C:/synthetic/Profile" else "/synthetic/Profile";
const syn_other = if (win_host) "C:/synthetic/other" else "/synthetic/other";
const syn_context = if (win_host) "C:/synthetic/profile/hub.json" else "/synthetic/profile/hub.json";
const syn_context_other = if (win_host) "C:/synthetic/profile/other.json" else "/synthetic/profile/other.json";

test "MW03S exact validated request owns v2 caller buffers" {
    // Borrowing input or flattening v2 silently changes the authorized payload.
    var prepared = try fixturePrepared();
    defer prepared.deinit();
    const dispatch = prepared.connection;
    var sid = "native-session".*;
    var cwd = syn_work.*;
    var profile = syn_profile.*;
    var context_path = syn_context.*;
    var source = v2.*;
    var native = fixtureContext(&prepared, &dispatch);
    native.sid = &sid;
    native.cwd = &cwd;
    native.route.profile_dir = &profile;
    native.route.context_path = &context_path;
    const intent = try validatedIntent(testing.allocator, &source, native);
    defer destroy(intent);
    @memset(&source, 'x');
    @memset(&sid, 'x');
    @memset(&cwd, 'x');
    @memset(&profile, 'x');
    @memset(&context_path, 'x');
    try oh.snap(@src(),
        \\[]const u8
        \\  "{"config":{"schema_version":2,"defaults":{"max_parallel":1,"worker_pool":["first","second"]},"default_tier":null,"tiers":[],"rules":[]},"revision":"0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef"}"
    ).expectEqual(request(intent));
    var args = try parse(v2);
    defer args.deinit();
    try consume(intent, "supervisor_configure", fixtureContext(&prepared, &dispatch), args.value);
}

test "MW03S exact validated request preserves legacy and survives source destruction" {
    // Keeping Prepared/parse arenas or route pointers creates dangling bindings.
    var current = try fixturePrepared();
    defer current.deinit();
    const dispatch = current.connection;
    const intent = blk: {
        var source = try fixturePrepared();
        defer source.deinit();
        const source_dispatch = source.connection;
        const raw = try testing.allocator.dupe(u8, legacy);
        defer testing.allocator.free(raw);
        break :blk try validatedIntent(testing.allocator, raw, fixtureContext(&source, &source_dispatch));
    };
    defer destroy(intent);
    try oh.snap(@src(),
        \\[]const u8
        \\  "{"config":{"worker_pool":[],"max_retries":0,"privacy_mode":"standard"},"revision":"0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef"}"
    ).expectEqual(request(intent));
    var args = try parse(legacy);
    defer args.deinit();
    try consume(intent, "supervisor_configure", fixtureContext(&current, &dispatch), args.value);
}

test "MW03S mismatches do not consume the exact request" {
    // Authorization cannot replace changed model arguments with captured data.
    var prepared = try fixturePrepared();
    defer prepared.deinit();
    const dispatch = prepared.connection;
    const native = fixtureContext(&prepared, &dispatch);
    const intent = try validatedIntent(testing.allocator, legacy, native);
    defer destroy(intent);
    for ([_][]const u8{
        "{\"config\":{\"max_retries\":1},\"revision\":\"" ++ revision ++ "\"}",
        "{\"config\":{\"worker_pool\":[],\"max_retries\":0,\"privacy_mode\":\"standard\"},\"revision\":\"1123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef\"}",
        "{\"config\":{\"worker_pool\":[],\"max_retries\":0,\"privacy_mode\":\"standard\"}}",
        "{\"config\":{\"worker_pool\":[],\"max_retries\":0,\"privacy_mode\":\"standard\"},\"revision\":\"" ++ revision ++ "\",\"grant\":true}",
    }) |raw| {
        var changed = try parse(raw);
        defer changed.deinit();
        try testing.expectError(error.IntentMismatch, consume(intent, "supervisor_configure", native, changed.value));
    }
    var exact = try parse(legacy);
    defer exact.deinit();
    for ([_][]const u8{ "supervisor_resolve", "hub_supervisor_configure", "" }) |remote|
        try testing.expectError(error.IntentMismatch, consume(intent, remote, native, exact.value));
    var changed = native;
    changed.sid = "other-session";
    try testing.expectError(error.IntentMismatch, consume(intent, "supervisor_configure", changed, exact.value));
    changed = native;
    changed.cwd = syn_other;
    try testing.expectError(error.IntentMismatch, consume(intent, "supervisor_configure", changed, exact.value));
    var reordered = try parse("{\"revision\":\"" ++ revision ++ "\",\"config\":{\"privacy_mode\":\"standard\",\"max_retries\":0,\"worker_pool\":[]}}");
    defer reordered.deinit();
    try consume(intent, "supervisor_configure", native, reordered.value);
    try testing.expectError(error.IntentUsed, consume(intent, "supervisor_configure", native, exact.value));
}

test "MW03S strict raw JSON rejects duplicates at every depth" {
    // Default JSON map parsing can collapse duplicate or escaped-equivalent keys.
    var prepared = try fixturePrepared();
    defer prepared.deinit();
    const dispatch = prepared.connection;
    const native = fixtureContext(&prepared, &dispatch);
    for ([_][]const u8{
        "{\"config\":{},\"config\":{},\"revision\":\"" ++ revision ++ "\"}",
        "{\"config\":{},\"revision\":\"" ++ revision ++ "\",\"revision\":\"" ++ revision ++ "\"}",
        "{\"config\":{},\"confi\\u0067\":{},\"revision\":\"" ++ revision ++ "\"}",
        "{\"config\":{},\"revision\":\"" ++ revision ++ "\",\"revisio\\u006e\":\"" ++ revision ++ "\"}",
        "{\"config\":{\"schema_version\":2,\"defaults\":{\"max_parallel\":1,\"max_paralle\\u006c\":2}},\"revision\":\"" ++ revision ++ "\"}",
        "{\"config\":{\"worker_pool\":[{\"model\":\"a\",\"model\":\"b\"}]},\"revision\":\"" ++ revision ++ "\"}",
        "{\"config\":{\"schema_version\":2,\"rules\":[{\"id\":\"a\",\"name\":\"A\",\"tier\":\"t\",\"match\":{\"tags\":[\"x\"],\"tags\":[\"y\"]}}]},\"revision\":\"" ++ revision ++ "\"}",
    }) |raw| try testing.expectError(error.InvalidArguments, prepare(testing.allocator, raw, native));
}

test "MW03S strict raw JSON retains MW01 schema and UTF8 validation" {
    // Extra envelope authority, invalid revisions and invalid numeric ranges deny.
    var prepared = try fixturePrepared();
    defer prepared.deinit();
    const dispatch = prepared.connection;
    const native = fixtureContext(&prepared, &dispatch);
    for ([_][]const u8{
        "{", "[]", "null", "{\"config\":{},\"revision\":\"short\"}",
        "{\"config\":{},\"revision\":\"gggggggggggggggggggggggggggggggggggggggggggggggggggggggggggggggg\"}",
        "{\"config\":{},\"revision\":1}",
        "{\"config\":{},\"revision\":\"" ++ revision ++ "\",\"authority\":true}",
        "{\"config\":[],\"revision\":\"" ++ revision ++ "\"}",
        "{\"config\":{\"schema_version\":3},\"revision\":\"" ++ revision ++ "\"}",
        "{\"config\":{\"max_parallel\":0},\"revision\":\"" ++ revision ++ "\"}",
        "{\"config\":{\"schema_version\":2,\"defaults\":{\"max_parallel\":17}},\"revision\":\"" ++ revision ++ "\"}",
        "{\"config\":{\"objective\":\"\xff\"},\"revision\":\"" ++ revision ++ "\"}",
    }) |raw| try testing.expectError(error.InvalidArguments, prepare(testing.allocator, raw, native));
    // Boundary values must reach real behavior, rather than fail fixture setup.
    const valid = try configured("{\"schema_version\":2,\"defaults\":{\"max_parallel\":16,\"max_retries\":0}}");
    defer testing.allocator.free(valid);
    const intent = try validatedIntent(testing.allocator, valid, native);
    defer destroy(intent);
}

fn largePolicy() ![]u8 {
    var raw: std.ArrayList(u8) = .empty;
    errdefer raw.deinit(testing.allocator);
    try raw.appendSlice(testing.allocator, "{\"config\":{\"schema_version\":2,\"tiers\":[");
    for (0..32) |i| {
        if (i != 0) try raw.append(testing.allocator, ',');
        const tier = try std.fmt.allocPrint(testing.allocator, "{{\"id\":\"t{d}\",\"name\":\"Tier\",\"settings\":{{", .{i});
        defer testing.allocator.free(tier);
        try raw.appendSlice(testing.allocator, tier);
        for ([_][]const u8{ "worker_pool", "review_pool" }, 0..) |pool, j| {
            if (j != 0) try raw.append(testing.allocator, ',');
            const field = try std.fmt.allocPrint(testing.allocator, "\"{s}\":[", .{pool});
            defer testing.allocator.free(field);
            try raw.appendSlice(testing.allocator, field);
            for (0..16) |k| {
                if (k != 0) try raw.append(testing.allocator, ',');
                try raw.append(testing.allocator, '"');
                try raw.appendNTimes(testing.allocator, 'm', 512);
                try raw.append(testing.allocator, '"');
            }
            try raw.append(testing.allocator, ']');
        }
        try raw.appendSlice(testing.allocator, "}}");
    }
    try raw.appendSlice(testing.allocator, "]},\"revision\":\"" ++ revision ++ "\"}");
    return raw.toOwnedSlice(testing.allocator);
}

test "MW03S strict raw JSON bounds input and serialized config separately" {
    // Raw whitespace does not count as serialized config, and schema-valid
    // individual pools can still exceed MW01's combined 512 KiB policy bound.
    var prepared = try fixturePrepared();
    defer prepared.deinit();
    const dispatch = prepared.connection;
    const native = fixtureContext(&prepared, &dispatch);
    const policy = try largePolicy();
    defer testing.allocator.free(policy);
    try testing.expect(policy.len > 512 * 1024 and policy.len < 1024 * 1024);
    try testing.expectError(error.InvalidArguments, prepare(testing.allocator, policy, native));
    // Shorten individually valid pool strings to the exact serialized boundary.
    var parsed_policy = try parse(policy);
    defer parsed_policy.deinit();
    const config = parsed_policy.value.object.get("config").?;
    const full_config = try std.json.Stringify.valueAlloc(testing.allocator, config, .{});
    defer testing.allocator.free(full_config);
    var excess = full_config.len - 512 * 1024;
    const last_settings = config.object.get("tiers").?.array.items[31].object.get("settings").?;
    for ([_][]const u8{ "worker_pool", "review_pool" }) |pool| {
        for (last_settings.object.get(pool).?.array.items) |*entry| {
            const reduction = @min(excess, entry.string.len - 1);
            entry.string = entry.string[0 .. entry.string.len - reduction];
            excess -= reduction;
        }
    }
    try testing.expectEqual(@as(usize, 0), excess);
    const boundary_config = try std.json.Stringify.valueAlloc(testing.allocator, config, .{});
    defer testing.allocator.free(boundary_config);
    try testing.expectEqual(@as(usize, 512 * 1024), boundary_config.len);
    const boundary_request = try configured(boundary_config);
    defer testing.allocator.free(boundary_request);
    const boundary_intent = try validatedIntent(testing.allocator, boundary_request, native);
    defer destroy(boundary_intent);
    const raw = try testing.allocator.alloc(u8, 1024 * 1024 + 1);
    defer testing.allocator.free(raw);
    @memset(raw, ' ');
    @memcpy(raw[0..legacy.len], legacy);
    try testing.expectError(error.InvalidArguments, prepare(testing.allocator, raw, native));
    const intent = try validatedIntent(testing.allocator, raw[0 .. 1024 * 1024], native);
    defer destroy(intent);
    var args = try parse(legacy);
    defer args.deinit();
    try consume(intent, "supervisor_configure", native, args.value);
}

test "MW03S native context rejects invalid structural paths and sessions" {
    // An absent profile is explicit; malformed native strings cannot be grants.
    var prepared = try fixturePrepared();
    defer prepared.deinit();
    const dispatch = prepared.connection;
    const native = fixtureContext(&prepared, &dispatch);
    for ([_][]const u8{ "", "bad\x00sid", "bad\x1fsid", "bad\xffsid" }) |sid| {
        var changed = native;
        changed.sid = sid;
        try testing.expectError(error.InvalidContext, prepare(testing.allocator, legacy, changed));
    }
    for ([_][]const u8{ "", "relative/path", "C:/bad\x00path", "C:/bad\x1fpath", "C:/bad\xffpath" }) |path| {
        var changed = native;
        changed.cwd = path;
        try testing.expectError(error.InvalidContext, prepare(testing.allocator, legacy, changed));
        changed = native;
        changed.route.context_path = path;
        try testing.expectError(error.InvalidContext, prepare(testing.allocator, legacy, changed));
        changed = native;
        changed.route.profile_dir = path;
        try testing.expectError(error.InvalidContext, prepare(testing.allocator, legacy, changed));
    }
    var default_native = native;
    default_native.route.profile_dir = null;
    const intent = try validatedIntent(testing.allocator, legacy, default_native);
    defer destroy(intent);
    var args = try parse(legacy);
    defer args.deinit();
    try testing.expectError(error.RouteMismatch, consume(intent, "supervisor_configure", native, args.value));
    var invalid_current = default_native;
    invalid_current.cwd = "relative";
    try testing.expectError(error.InvalidContext, consume(intent, "supervisor_configure", invalid_current, args.value));
    try consume(intent, "supervisor_configure", default_native, args.value);
}

const RouteField = enum { base_url, mcp_url, origin, mcp_origin, credential_tag, credential_reference, reject_redirects };
fn alterConnection(connection: *hub.Connection, field: RouteField) void {
    switch (field) {
        .base_url => connection.base_url = "http://127.0.0.1:8380/v1",
        .mcp_url => connection.mcp_url = "http://127.0.0.1:8380/mcp",
        .origin => connection.origin = "http://127.0.0.1:8380",
        .mcp_origin => connection.mcp_origin = "http://127.0.0.1:8380",
        .credential_tag => connection.credential = .{ .file = "MW03S_SYNTHETIC_REFERENCE" },
        .credential_reference => connection.credential = .{ .environment = "mw03s_synthetic_reference" },
        .reject_redirects => connection.reject_redirects = false,
    }
}

test "MW03S current route binds every selected and independent dispatch field" {
    // Comparing selected state to itself misses a stale reserved HTTP connection.
    var prepared = try fixturePrepared();
    defer prepared.deinit();
    const dispatch = prepared.connection;
    const native = fixtureContext(&prepared, &dispatch);
    var args = try parse(legacy);
    defer args.deinit();
    inline for (@typeInfo(RouteField).@"enum".field_names) |name| {
        const field: RouteField = @field(RouteField, name);
        var changed_dispatch = dispatch;
        alterConnection(&changed_dispatch, field);
        var changed = native;
        changed.route.dispatch_connection = &changed_dispatch;
        try testing.expectError(error.RouteMismatch, prepare(testing.allocator, legacy, changed));
        const intent = try validatedIntent(testing.allocator, legacy, native);
        defer destroy(intent);
        try testing.expectError(error.RouteMismatch, consume(intent, "supervisor_configure", changed, args.value));
        // Distinct selected preparation and matching dispatch still cannot change
        // the destination captured from the original route.
        var selected = try fixturePrepared();
        defer selected.deinit();
        alterConnection(&selected.connection, field);
        changed.route.prepared = &selected;
        try testing.expectError(error.RouteMismatch, consume(intent, "supervisor_configure", changed, args.value));
        try consume(intent, "supervisor_configure", native, args.value);
    }
}

test "MW03S current route requires both actual sources and exact profile context" {
    // Missing actual current state must never fall back to captured data.
    var prepared = try fixturePrepared();
    defer prepared.deinit();
    var dispatch = prepared.connection;
    const native = fixtureContext(&prepared, &dispatch);
    const intent = try validatedIntent(testing.allocator, legacy, native);
    defer destroy(intent);
    var args = try parse(legacy);
    defer args.deinit();
    var changed = native;
    changed.route.prepared = null;
    try testing.expectError(error.MissingRoute, prepare(testing.allocator, legacy, changed));
    try testing.expectError(error.MissingRoute, consume(intent, "supervisor_configure", changed, args.value));
    changed = native;
    changed.route.dispatch_connection = null;
    try testing.expectError(error.MissingRoute, prepare(testing.allocator, legacy, changed));
    try testing.expectError(error.MissingRoute, consume(intent, "supervisor_configure", changed, args.value));
    changed = native;
    changed.route.profile_dir = null;
    try testing.expectError(error.RouteMismatch, consume(intent, "supervisor_configure", changed, args.value));
    changed = native;
    changed.route.profile_dir = syn_profile_upper;
    try testing.expectError(error.RouteMismatch, consume(intent, "supervisor_configure", changed, args.value));
    changed = native;
    changed.route.context_path = syn_context_other;
    try testing.expectError(error.RouteMismatch, consume(intent, "supervisor_configure", changed, args.value));
    // These attribution/model-refresh fields are intentionally outside target identity.
    dispatch.refresh_url = "http://127.0.0.1:8280/other";
    dispatch.refresh_timeout_ms = 1;
    dispatch.timeout_ms = 1;
    dispatch.headers = &.{.{ .name = "X-Synthetic", .value = "changed" }};
    try consume(intent, "supervisor_configure", native, args.value);
}

test "MW03S one shared owner aliases cannot replay and retirement is permanent" {
    // A copied ready bit would allow one use per alias or rearm after retirement.
    var prepared = try fixturePrepared();
    defer prepared.deinit();
    const dispatch = prepared.connection;
    const native = fixtureContext(&prepared, &dispatch);
    var args = try parse(legacy);
    defer args.deinit();
    const intent = try validatedIntent(testing.allocator, legacy, native);
    defer destroy(intent);
    const alias = intent;
    try testing.expectError(error.IntentMismatch, consume(alias, "supervisor_config", native, args.value));
    try consume(intent, "supervisor_configure", native, args.value);
    try testing.expectError(error.IntentUsed, consume(alias, "supervisor_configure", native, args.value));
    retire(alias);
    retire(intent);
    try testing.expectError(error.IntentRetired, consume(intent, "supervisor_configure", native, args.value));
    const unused = try validatedIntent(testing.allocator, legacy, native);
    defer destroy(unused);
    const unused_alias = unused;
    retire(unused);
    retire(unused_alias);
    try testing.expectError(error.IntentRetired, consume(unused_alias, "supervisor_configure", native, args.value));
    // Retiring is not freeing: task data stays readable until callback join/destroy.
    try oh.snap(@src(),
        \\[]const u8
        \\  "{"config":{"worker_pool":[],"max_retries":0,"privacy_mode":"standard"},"revision":"0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef"}"
    ).expectEqual(request(unused));
}

test "MW03S bounded exact numbers never round or coerce numeric tokens" {
    // These comparator inputs do not assert configure accepts unbounded numbers.
    const cases = [_]struct { left: []const u8, right: []const u8, equal: bool }{
        .{ .left = "9007199254740992", .right = "9007199254740993", .equal = false },
        .{ .left = "9007199254740993", .right = "9007199254740993", .equal = true },
        .{ .left = "1e999999", .right = "1e999999", .equal = true },
        .{ .left = "1e999999", .right = "2e999999", .equal = false },
        .{ .left = "-0", .right = "0", .equal = false },
        .{ .left = "1", .right = "1.0", .equal = false },
        .{ .left = "1.0", .right = "1e0", .equal = false },
        .{ .left = "1e-999999", .right = "0", .equal = false },
    };
    for (cases) |row| {
        var left = try parse(row.left);
        defer left.deinit();
        var right = try parse(row.right);
        defer right.deinit();
        try testing.expectEqual(row.equal, try boundedEqual(left.value, right.value));
    }
    for ([_]Value{ .{ .integer = 1 }, .{ .float = 1.0 } }) |value| {
        try testing.expectError(error.InvalidArguments, boundedEqual(.{ .number_string = "1" }, value));
        try testing.expectError(error.InvalidArguments, boundedEqual(value, .{ .number_string = "1" }));
    }
}

test "MW03S bounded structural equality preserves decoded strings arrays and types" {
    // Object order may change, array order and scalar types cannot change.
    const rows = [_]struct { left: []const u8, right: []const u8, equal: bool }{
        .{ .left = "{\"a\":[true,null,\"a\"],\"b\":{\"x\":1}}", .right = "{\"b\":{\"x\":1},\"a\":[true,null,\"\\u0061\"]}", .equal = true },
        .{ .left = "[\"a\",\"b\"]", .right = "[\"b\",\"a\"]", .equal = false },
        .{ .left = "{\"a\":null}", .right = "{}", .equal = false },
        .{ .left = "false", .right = "null", .equal = false },
        .{ .left = "\"1\"", .right = "1", .equal = false },
        .{ .left = "{\"a\":1}", .right = "{\"b\":1}", .equal = false },
        .{ .left = "{\"a\":false}", .right = "{\"a\":true}", .equal = false },
    };
    for (rows) |row| {
        var left = try parse(row.left);
        defer left.deinit();
        var right = try parse(row.right);
        defer right.deinit();
        try testing.expectEqual(row.equal, try boundedEqual(left.value, right.value));
    }
}

fn nestedValue(a: Allocator, containers: usize) !Value {
    var value: Value = .null;
    for (0..containers) |_| {
        const items = try a.alloc(Value, 1);
        items[0] = value;
        value = .{ .array = std.json.Array.fromOwnedSlice(a, items) };
    }
    return value;
}
fn nullArray(a: Allocator, count: usize) !Value {
    const items = try a.alloc(Value, count);
    @memset(items, .null);
    return .{ .array = std.json.Array.fromOwnedSlice(a, items) };
}

test "MW03S bounded traversal enforces both sides and exact operation budgets" {
    // A mismatch at the root cannot hide hostile nested input on either side.
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const at_depth = try nestedValue(a, 32);
    const over_depth = try nestedValue(a, 33);
    const at_values = try nullArray(a, 65535); // root plus children = 65,536
    const over_values = try nullArray(a, 65536);
    const bytes = try a.alloc(u8, 1024 * 1024 + 1);
    @memset(bytes, '1');
    const at_bytes: Value = .{ .string = bytes[0 .. 1024 * 1024] };
    const over_bytes: Value = .{ .string = bytes };
    for ([_]Value{ at_depth, at_values, at_bytes }) |value|
        try testing.expect(try boundedEqual(value, value));
    for ([_]Value{ over_depth, over_values, over_bytes }) |value| {
        try testing.expectError(error.InvalidArguments, boundedEqual(value, .null));
        try testing.expectError(error.InvalidArguments, boundedEqual(.null, value));
    }
    // Aggregate decoded key+string+number bytes, rather than per-leaf limits.
    var obj: std.json.ObjectMap = .empty;
    try obj.put(a, "k", .{ .string = bytes[0 .. 1024 * 1024 - 1] });
    const at_key_bytes: Value = .{ .object = obj };
    try testing.expect(try boundedEqual(at_key_bytes, at_key_bytes));
    try obj.put(a, "k", .{ .string = bytes[0 .. 1024 * 1024] });
    const over_key_bytes: Value = .{ .object = obj };
    try testing.expectError(error.InvalidArguments, boundedEqual(over_key_bytes, over_key_bytes));
    const pair = try a.alloc(Value, 2);
    pair[0] = .{ .string = bytes[0 .. 512 * 1024] };
    pair[1] = .{ .number_string = bytes[0 .. 512 * 1024 + 1] };
    const aggregate: Value = .{ .array = std.json.Array.fromOwnedSlice(a, pair) };
    try testing.expectError(error.InvalidArguments, boundedEqual(aggregate, aggregate));
}

test "MW03S consume rejects hostile values without burning valid numeric request" {
    // Reject integer/float candidates; token representation is the Handler contract.
    var prepared = try fixturePrepared();
    defer prepared.deinit();
    const dispatch = prepared.connection;
    const native = fixtureContext(&prepared, &dispatch);
    const raw = try configured("{\"schema_version\":2,\"defaults\":{\"max_parallel\":1,\"worker_pool\":[\"first\",\"second\"]}}");
    defer testing.allocator.free(raw);
    const intent = try validatedIntent(testing.allocator, raw, native);
    defer destroy(intent);
    for ([_][]const u8{
        "{\"schema_version\":2,\"defaults\":{\"max_parallel\":1.0,\"worker_pool\":[\"first\",\"second\"]}}",
        "{\"schema_version\":2,\"defaults\":{\"max_parallel\":1e0,\"worker_pool\":[\"first\",\"second\"]}}",
        "{\"schema_version\":2,\"defaults\":{\"max_parallel\":1,\"worker_pool\":[\"second\",\"first\"]}}",
    }) |config| {
        const changed_raw = try configured(config);
        defer testing.allocator.free(changed_raw);
        var changed = try parse(changed_raw);
        defer changed.deinit();
        try testing.expectError(error.IntentMismatch, consume(intent, "supervisor_configure", native, changed.value));
    }
    var exact = try parse(raw);
    defer exact.deinit();
    const defaults = exact.value.object.get("config").?.object.get("defaults").?;
    const number = defaults.object.getPtr("max_parallel").?;
    number.* = .{ .integer = 1 };
    try testing.expectError(error.InvalidArguments, consume(intent, "supervisor_configure", native, exact.value));
    number.* = .{ .float = 1.0 };
    try testing.expectError(error.InvalidArguments, consume(intent, "supervisor_configure", native, exact.value));
    number.* = .{ .number_string = "1" };
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const too_long = try arena.allocator().alloc(u8, 1024 * 1024 + 1);
    @memset(too_long, 'a');
    const hostile = [_]Value{
        try nestedValue(arena.allocator(), 33),
        try nullArray(arena.allocator(), 65536),
        .{ .string = too_long },
    };
    for (hostile) |value|
        try testing.expectError(error.InvalidArguments, consume(intent, "supervisor_configure", native, value));
    try consume(intent, "supervisor_configure", native, exact.value);
}

fn allocationCase(a: Allocator, native: Context) !void {
    const intent = try prepare(a, v2, native);
    defer destroy(intent);
    var args = try parse(v2);
    defer args.deinit();
    try consume(intent, "supervisor_configure", native, args.value);
    retire(intent);
}

test "MW03S allocation rollback releases every partial owner" {
    // Sweep storage/strict parse/MW01/copies/final parse, catching leaks and
    // double frees. Consume/retire are exercised under the same failing allocator.
    var prepared = try fixturePrepared();
    defer prepared.deinit();
    const dispatch = prepared.connection;
    const native = fixtureContext(&prepared, &dispatch);
    try testing.checkAllAllocationFailures(testing.allocator, allocationCase, .{native});
}

test "MW03S failed separate allocation preserves existing owner and caller state" {
    // A new failed prepare cannot poison an already captured operation.
    var prepared = try fixturePrepared();
    defer prepared.deinit();
    const dispatch = prepared.connection;
    const native = fixtureContext(&prepared, &dispatch);
    var source = legacy.*;
    const intent = try validatedIntent(testing.allocator, &source, native);
    defer destroy(intent);
    var failing = testing.FailingAllocator.init(testing.allocator, .{ .fail_index = 0 });
    try testing.expectError(error.OutOfMemory, prepare(failing.allocator(), &source, native));
    try oh.snap(@src(),
        \\[]u8
        \\  "{"config":{"worker_pool":[],"max_retries":0,"privacy_mode":"standard"},"revision":"0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef"}"
    ).expectEqual(@as([]u8, &source));
    var args = try parse(legacy);
    defer args.deinit();
    try consume(intent, "supervisor_configure", native, args.value);
}

test "MW03S consume and retire allocate nothing after preparation" {
    // Burning/retiring the shared owner cannot fail due to another allocation.
    var prepared = try fixturePrepared();
    defer prepared.deinit();
    const dispatch = prepared.connection;
    const native = fixtureContext(&prepared, &dispatch);
    var failing = testing.FailingAllocator.init(testing.allocator, .{});
    const intent = try validatedIntent(failing.allocator(), legacy, native);
    defer destroy(intent);
    var args = try parse(legacy);
    defer args.deinit();
    const allocations = failing.alloc_index;
    const resizes = failing.resize_index;
    failing.fail_index = allocations;
    failing.resize_fail_index = resizes;
    try consume(intent, "supervisor_configure", native, args.value);
    retire(intent);
    try testing.expectEqual(allocations, failing.alloc_index);
    try testing.expectEqual(resizes, failing.resize_index);
    try testing.expect(!failing.has_induced_failure);
    try testing.expectError(error.IntentRetired, consume(intent, "supervisor_configure", native, args.value));
}
