//! Run-owned model metadata and authentication facade for native plugin tools.
//! Metadata snapshots stay valid until deinit, including former current models.
//! The backend resolves into a temporary arena; the facade copies every result
//! into the caller's allocator before retiring that arena.
const std = @import("std");
const models_json = @import("../core/providers/models_json.zig");
const model_access = @import("../core/tools/model_access.zig");
const model_tags = @import("../core/model_tags.zig");
pub const ModelInfo = model_access.ModelInfo;
pub const Auth = model_access.Auth;
pub const Backend = struct {
    context: ?*anyopaque = null,
    resolve_fn: *const fn (?*anyopaque, std.mem.Allocator, ModelInfo) anyerror!Auth = missing,
    fn missing(_: ?*anyopaque, _: std.mem.Allocator, _: ModelInfo) !Auth {
        return .{ .ok = false, .error_text = "Model authentication is unavailable" };
    }
};
pub const Adapter = struct {
    alloc: std.mem.Allocator,
    arena: *std.heap.ArenaAllocator,
    access: model_access.Access = .{},
    backend: Backend,
    current_model: ?ModelInfo = null,
    lock: *const model_tags.Lock = &model_tags.process,
    pub fn init(alloc: std.mem.Allocator, registry: *const models_json.Registry, builtins: []const ModelInfo, backend: Backend) !Adapter {
        const arena = try alloc.create(std.heap.ArenaAllocator);
        errdefer alloc.destroy(arena);
        arena.* = .init(alloc);
        errdefer arena.deinit();
        const ar = arena.allocator();
        var rows: std.ArrayList(ModelInfo) = .empty;
        for (builtins) |model| try rows.append(ar, try metadata(ar, registry, model));
        // Registry.models is the credential-filtered picker list. Config keeps
        // every declared/native-extension model, including uncredentialed rows.
        if (registry.config) |config| for (config.providers) |provider| {
            for (provider.models) |model| {
                var found = false;
                for (rows.items) |row| if (same(row, provider.name, model.id)) {
                    found = true;
                    break;
                };
                if (found) continue;
                try rows.append(ar, try metadata(ar, registry, .{
                    .provider = provider.name,
                    .id = model.id,
                    .api = model.api_name orelse provider.api_name orelse "",
                    .base_url = model.base_url orelse provider.base_url,
                }));
            }
        };
        return .{ .alloc = alloc, .arena = arena, .backend = backend, .access = .{
            .models = try rows.toOwnedSlice(ar),
            .current_fn = current,
            .auth_fn = authenticate,
        } };
    }
    pub fn deinit(self: *Adapter) void {
        self.access = .{};
        self.arena.deinit();
        self.alloc.destroy(self.arena);
        self.* = undefined;
    }
    /// Call after the Adapter reaches its final address. The Access borrows it.
    pub fn api(self: *Adapter) *const model_access.Access {
        self.access.context = self;
        return &self.access;
    }
    pub fn setCurrent(self: *Adapter, info: ?ModelInfo) !void {
        // Publish only after every allocation succeeds; prior borrowed snapshots
        // remain in the run arena after a successful model switch.
        const next = if (info) |model| try copyModel(self.arena.allocator(), model) else null;
        self.current_model = next;
    }
    fn current(raw: ?*anyopaque) ?ModelInfo {
        const self: *Adapter = @ptrCast(@alignCast(raw.?));
        return self.current_model;
    }
    fn authenticate(raw: ?*anyopaque, alloc: std.mem.Allocator, requested: ModelInfo) !Auth {
        const self: *Adapter = @ptrCast(@alignCast(raw.?));
        // Use registry-owned facts, never caller-supplied headers or endpoints.
        const model = self.access.find(requested.provider, requested.id) orelse current_model: {
            if (self.current_model) |selected| if (same(selected, requested.provider, requested.id)) break :current_model selected;
            return error.UnknownModel;
        };
        var scratch = std.heap.ArenaAllocator.init(self.alloc);
        defer scratch.deinit();
        // A tool that calls a model on its own gets no key for it.
        if (try self.lock.blocks(scratch.allocator(), model.provider, model.id) != null) return error.PrivateSession;
        const resolved = try self.backend.resolve_fn(self.backend.context, scratch.allocator(), model);
        return copyAuth(alloc, resolved);
    }
};
fn same(model: ModelInfo, provider: []const u8, id: []const u8) bool {
    return std.mem.eql(u8, model.provider, provider) and std.mem.eql(u8, model.id, id);
}
/// Resolve metadata without authentication or commands. The caller owns it in
/// the supplied arena; unknown current native ids may use a native base record.
pub fn metadata(ar: std.mem.Allocator, registry: *const models_json.Registry, base: ModelInfo) !ModelInfo {
    var model = base;
    if (registry.providerEntry(base.provider)) |provider| {
        model.base_url = provider.base_url orelse model.base_url;
        if (models_json.findProviderModel(provider, base.id)) |defined| {
            model.api = if (defined.api) |api| api.dialectId() else defined.api_name orelse model.api;
            if (defined.api == null and defined.api_name == null) model.api = if (provider.api) |api| api.dialectId() else provider.api_name orelse model.api;
            model.base_url = defined.base_url orelse model.base_url;
            const merged = try models_json.mergeHeaders(ar, provider.headers, defined.headers);
            model.headers = try copyHeaders(ar, merged);
        } else model.headers = try copyHeaders(ar, provider.headers);
    }
    return copyModel(ar, model);
}
fn copyHeaders(ar: std.mem.Allocator, source: anytype) ![]const model_access.Header {
    const out = try ar.alloc(model_access.Header, source.len);
    for (source, out) |h, *dest| dest.* = .{ .name = try ar.dupe(u8, h.name), .value = try ar.dupe(u8, h.value) };
    return out;
}
fn copyModel(ar: std.mem.Allocator, source: ModelInfo) !ModelInfo {
    return .{
        .provider = try ar.dupe(u8, source.provider),
        .id = try ar.dupe(u8, source.id),
        .api = try ar.dupe(u8, source.api),
        .base_url = if (source.base_url) |url| try ar.dupe(u8, url) else null,
        .headers = try copyHeaders(ar, source.headers),
    };
}
/// For callers using a general allocator rather than a result arena.
pub fn freeAuth(alloc: std.mem.Allocator, auth: Auth) void {
    if (auth.api_key) |value| models_json.freeResolvedKey(alloc, @constCast(value));
    if (auth.base_url) |value| alloc.free(value);
    if (auth.error_text) |value| alloc.free(value);
    for (auth.headers) |h| {
        alloc.free(h.name);
        models_json.freeResolvedKey(alloc, @constCast(h.value));
    }
    alloc.free(auth.headers);
}
fn copyAuth(alloc: std.mem.Allocator, source: Auth) !Auth {
    var out: Auth = .{ .ok = source.ok };
    errdefer freeAuth(alloc, out);
    if (source.api_key) |value| out.api_key = try alloc.dupe(u8, value);
    if (source.base_url) |value| out.base_url = try alloc.dupe(u8, value);
    if (source.error_text) |value| out.error_text = try alloc.dupe(u8, value);
    const headers = try alloc.alloc(model_access.Header, source.headers.len);
    for (headers) |*h| h.* = .{ .name = "", .value = "" };
    out.headers = headers;
    for (source.headers, headers) |h, *dest| {
        dest.name = try alloc.dupe(u8, h.name);
        dest.value = try alloc.dupe(u8, h.value);
    }
    return out;
}

const a = std.testing.allocator;
const config_bytes =
    \\{"providers":{"openai":{"baseUrl":"http://provider.test/v1","api":"openai-responses","apiKey":"public-config-key","headers":{"X-Provider":"provider","X-Shared":"provider"},"models":[{"id":"selected","api":"openai-completions","baseUrl":"http://model.test/v2","headers":{"X-Shared":"model"}}]},"locked":{"baseUrl":"http://locked.test/v1","api":"anthropic-messages","models":[{"id":"selected"}]}}}
;
const builtin_rows = [_]ModelInfo{.{ .provider = "openai", .id = "selected", .api = "openai-responses", .base_url = "https://api.openai.test/v1" }};
fn fixture(backend: Backend) !Adapter {
    const config = try models_json.parse(a, config_bytes);
    var registry = try models_json.buildRegistryOpts(a, .{}, config, null, .{ .configured_only = true });
    defer registry.deinit();
    return Adapter.init(a, &registry, &builtin_rows, backend);
}
fn header(headers: []const model_access.Header, name: []const u8) ?[]const u8 {
    for (headers) |h| if (std.ascii.eqlIgnoreCase(h.name, name)) return h.value;
    return null;
}
test "MODEL-ACCESS catalog is unfiltered exact and owns metadata beyond registry cleanup" {
    var adapter = try fixture(.{});
    defer adapter.deinit();
    const api = adapter.api();
    try std.testing.expectEqual(@as(usize, 2), api.getAll().len);
    const selected = api.find("openai", "selected") orelse return error.MissingConfiguredModel;
    const locked = api.find("locked", "selected") orelse return error.MissingUnauthenticatedModel;
    try std.testing.expect(api.find("OpenAI", "selected") == null);
    try std.testing.expect(api.find("openai", "SELECTED") == null);
    const summary = try std.fmt.allocPrint(a, "{s};{s};{s};{s};{s}", .{ selected.api, selected.base_url.?, header(selected.headers, "x-provider").?, header(selected.headers, "X-Shared").?, locked.api });
    defer a.free(summary);
    const oh = @import("ohsnap"){};
    try oh.snap(@src(),
        \\[]u8
        \\  "openai-completions;http://model.test/v2;provider;model;anthropic-messages"
    ).expectEqual(summary);
}
test "MODEL-ACCESS current snapshot survives source mutation and model switches" {
    var adapter = try fixture(.{});
    defer adapter.deinit();
    var bytes = [_]u8{ 't', 'e', 'm', 'p' };
    try adapter.setCurrent(.{ .provider = "outside", .id = &bytes, .api = "openai-responses", .base_url = "http://current.test/v1" });
    const previous = adapter.api().current() orelse return error.CurrentModelUnavailable;
    bytes[0] = 'X';
    try adapter.setCurrent(adapter.api().find("locked", "selected"));
    const current = adapter.api().current() orelse return error.CurrentModelUnavailable;
    const summary = try std.fmt.allocPrint(a, "{s}/{s};{s}/{s};{s}", .{ previous.provider, previous.id, current.provider, current.id, previous.base_url.? });
    defer a.free(summary);
    const oh = @import("ohsnap"){};
    try oh.snap(@src(),
        \\[]u8
        \\  "outside/temp;locked/selected;http://current.test/v1"
    ).expectEqual(summary);
    try adapter.setCurrent(null);
    try std.testing.expect(adapter.api().current() == null);
}
const AuthFixture = struct {
    failure: ?anyerror = null,
    calls: usize = 0,
    include_key: bool = false,
    fn resolve(raw: ?*anyopaque, arena: std.mem.Allocator, model: ModelInfo) !Auth {
        const self: *@This() = @ptrCast(@alignCast(raw.?));
        self.calls += 1;
        if (self.failure) |err| return err;
        try std.testing.expectEqualStrings("openai-completions", model.api);
        const headers = try arena.alloc(model_access.Header, 1);
        headers[0] = .{ .name = try arena.dupe(u8, "Authorization"), .value = try arena.dupe(u8, "Bearer public-header-only") };
        return .{ .ok = true, .api_key = if (self.include_key) try arena.dupe(u8, "public-owned-key") else null, .headers = headers, .base_url = try arena.dupe(u8, "http://auth.test/v3"), .error_text = if (self.include_key) try arena.dupe(u8, "public-owned-detail") else null };
    }
};
test "TAGS a private session gives a tool no key for a model without the tag" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var scratch = std.heap.ArenaAllocator.init(a);
    defer scratch.deinit();
    const iog = @import("iog");
    var lock: model_tags.Lock = .{ .agent_dir = try iog.realpathAlloc(scratch.allocator(), tmp.dir, ".") };
    lock.set(true);
    var backend: AuthFixture = .{};
    var adapter = try fixture(.{ .context = &backend, .resolve_fn = AuthFixture.resolve });
    defer adapter.deinit();
    adapter.lock = &lock;
    const model = builtin_rows[0];
    try std.testing.expectError(error.PrivateSession, adapter.api().getApiKeyAndHeaders(scratch.allocator(), model));
    try std.testing.expectEqual(@as(usize, 0), backend.calls);
    const text = try std.fmt.allocPrint(scratch.allocator(), "{{\"tags\":{{\"private\":[\"{s}/{s}\"]}}}}", .{ model.provider, model.id });
    try tmp.dir.writeFile(iog.get(), .{ .sub_path = model_tags.file_name, .data = text });
    try std.testing.expect((try adapter.api().getApiKeyAndHeaders(scratch.allocator(), model)).ok);
}

test "MODEL-ACCESS header-only auth and every returned string outlive resolver cleanup" {
    var backend: AuthFixture = .{};
    var adapter = try fixture(.{ .context = &backend, .resolve_fn = AuthFixture.resolve });
    defer adapter.deinit();
    var result_arena = std.heap.ArenaAllocator.init(a);
    defer result_arena.deinit();
    const model = builtin_rows[0];
    const auth = try adapter.api().getApiKeyAndHeaders(result_arena.allocator(), model);
    try std.testing.expect(auth.ok);
    try std.testing.expect(auth.api_key == null);
    try std.testing.expectEqual(@as(usize, 1), backend.calls);
    const summary = try std.fmt.allocPrint(a, "{s};{s}", .{ header(auth.headers, "Authorization").?, auth.base_url.? });
    defer a.free(summary);
    const oh = @import("ohsnap"){};
    try oh.snap(@src(),
        \\[]u8
        \\  "Bearer public-header-only;http://auth.test/v3"
    ).expectEqual(summary);
}
test "MODEL-ACCESS does not convert cancellation refresh IO or OOM into missing auth" {
    var backend: AuthFixture = .{};
    var adapter = try fixture(.{ .context = &backend, .resolve_fn = AuthFixture.resolve });
    defer adapter.deinit();
    for ([_]anyerror{ error.Canceled, error.PiOAuthRefreshFailed, error.AccessDenied, error.OutOfMemory }) |err| {
        backend.failure = err;
        try std.testing.expectError(err, adapter.api().getApiKeyAndHeaders(a, builtin_rows[0]));
    }
}

fn allocationExercise(alloc: std.mem.Allocator) !void {
    const config = try models_json.parse(a, config_bytes);
    var registry = try models_json.buildRegistry(a, .{}, config, null);
    defer registry.deinit();
    var backend: AuthFixture = .{ .include_key = true };
    var adapter = try Adapter.init(alloc, &registry, &builtin_rows, .{ .context = &backend, .resolve_fn = AuthFixture.resolve });
    defer adapter.deinit();
    try adapter.setCurrent(adapter.api().find("openai", "selected"));
    const auth = try adapter.api().getApiKeyAndHeaders(alloc, builtin_rows[0]);
    defer freeAuth(alloc, auth);
    try std.testing.expectEqualStrings("public-owned-key", auth.api_key.?);
    try std.testing.expectEqualStrings("public-owned-detail", auth.error_text.?);
}
test "MODEL-ACCESS allocation failures roll back catalog current scratch and caller auth ownership" {
    try std.testing.checkAllAllocationFailures(a, allocationExercise, .{});
}
test "MODEL-ACCESS caller metadata cannot replace registered auth endpoints or model API" {
    var backend: AuthFixture = .{};
    var adapter = try fixture(.{ .context = &backend, .resolve_fn = AuthFixture.resolve });
    defer adapter.deinit();
    try std.testing.expectError(error.UnknownModel, adapter.api().getApiKeyAndHeaders(a, .{ .provider = "unknown", .id = "selected", .api = "openai-responses" }));
    try std.testing.expectEqual(@as(usize, 0), backend.calls);
    var result = std.heap.ArenaAllocator.init(a);
    defer result.deinit();
    const auth = try adapter.api().getApiKeyAndHeaders(result.allocator(), .{ .provider = "openai", .id = "selected", .api = "invented", .base_url = "http://caller.invalid" });
    try std.testing.expect(auth.ok);
    try std.testing.expectEqual(@as(usize, 1), backend.calls);
}
