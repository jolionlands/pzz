//! Explicitly enabled, privacy-safe, caller-driven native activity capture.
//! Injected dependencies supply observations and delivery, never authorization.
const std = @import("std");
const queue = @import("activity_queue.zig");
const Allocator = std.mem.Allocator;

pub const Config = struct {
    schema_version: u32 = 0,
    enabled_sources: []const []const u8 = &.{},
    source_instance_id: []const u8 = "",
    spool_dir: []const u8 = "",
    /// Selected loader supplies these known excluded paths; Capture reads no Pi home.
    excluded_spools: []const []const u8 = &.{},
};
pub const Context = struct {
    source_instance_id: []const u8,
    client_session_id: []const u8,
    cwd: []const u8,
    turn_id: ?[]const u8 = null,
    tool_call_id: ?[]const u8 = null,
    client_request_id: ?[]const u8 = null,
    repo_id: ?[]const u8 = null,
    /// Local callback generation, never a wire field.
    generation: u64 = 0,

    pub fn dupe(context: Context, alloc: Allocator) !OwnedContext {
        var arena = std.heap.ArenaAllocator.init(alloc);
        errdefer arena.deinit();
        const a = arena.allocator();
        var owned = context;
        owned.source_instance_id = try a.dupe(u8, context.source_instance_id);
        owned.client_session_id = try a.dupe(u8, context.client_session_id);
        owned.cwd = try a.dupe(u8, context.cwd);
        inline for (.{ "turn_id", "tool_call_id", "client_request_id", "repo_id" }) |field| {
            if (@field(context, field)) |value| @field(owned, field) = try a.dupe(u8, value);
        }
        return .{ .arena = arena, .value = owned };
    }
};
pub const OwnedContext = struct {
    arena: std.heap.ArenaAllocator,
    value: Context,
    pub fn deinit(context: *OwnedContext) void {
        context.arena.deinit();
        context.* = undefined;
    }
};
pub const Skill = struct { id: []const u8, name: []const u8, path: ?[]const u8 = null, version: ?[]const u8 = null };
pub const Repository = struct { common_dir: []const u8, worktree_root: []const u8, branch: ?[]const u8 = null, head_oid: ?[]const u8 = null };
pub const Number = union(enum) { unknown: void, integer: i128, decimal: f64 };
pub const InputBasis = enum { cache_exclusive, cache_inclusive, unknown };
pub const UsageInput = struct {
    provider: []const u8,
    model: []const u8,
    input: Number,
    output: Number,
    cache_read: Number = .unknown,
    cache_write: Number = .unknown,
    reasoning: Number = .unknown,
    input_basis: InputBasis,
};
pub const Usage = struct {
    provider: []const u8,
    model: []const u8,
    input_tokens: ?u64,
    output_tokens: ?u64,
    cache_read_tokens: ?u64,
    cache_write_tokens: ?u64,
    reasoning_tokens: ?u64,
};
pub fn normalizeUsage(input: UsageInput) anyerror!?Usage {
    if (input.input_basis == .unknown) return null;
    var incoming = try usageNumber(input.input);
    var outgoing = try usageNumber(input.output);
    var read = try usageNumber(input.cache_read);
    var write = try usageNumber(input.cache_write);
    const reasoning = try usageNumber(input.reasoning);
    if (input.input_basis == .cache_exclusive) {
        if (incoming != null and read != null and write != null) {
            const sum = incoming.? + read.? + write.?;
            if (sum > 9007199254740991) return error.InvalidUsage;
            incoming = sum;
        } else incoming = null;
    }
    if ((incoming orelse 0) == 0 and (outgoing orelse 0) == 0 and (read orelse 0) == 0 and (write orelse 0) == 0) {
        incoming = null; outgoing = null; read = null; write = null;
    }
    if (!validText(input.provider, 128, false) or !validText(input.model, 192, false)) return error.InvalidUsage;
    return .{ .provider = input.provider, .model = input.model, .input_tokens = incoming, .output_tokens = outgoing, .cache_read_tokens = read, .cache_write_tokens = write, .reasoning_tokens = reasoning };
}
fn usageNumber(number: Number) !?u64 {
    return switch (number) {
        .unknown => null,
        .integer => |value| if (value >= 0 and value <= 9007199254740991) @intCast(value) else error.InvalidUsage,
        .decimal => |value| if (std.math.isFinite(value) and value >= 0 and value <= 9007199254740991 and @floor(value) == value) @intFromFloat(value) else error.InvalidUsage,
    };
}
pub const Event = union(enum) {
    session_start: struct { client_session_id: []const u8, cwd: []const u8 },
    input_started: struct { requested_skill: ?Skill = null },
    turn_start: void,
    skill_expanded: Skill,
    tool_completed: struct { context: Context, tool_name: []const u8, success: bool, loaded_skill: ?Skill = null, force_repository_observation: bool = false },
    assistant_usage: struct { context: Context, usage: UsageInput, relay_mirror: bool },
    settled: void,
    repository_completed: struct { context: Context, repository: ?Repository },
    acknowledged: struct { context: Context, repo_id: []const u8 },
    tick: void,
};
pub const Sink = struct { context: ?*anyopaque, enqueue: *const fn (?*anyopaque, []const u8) anyerror!void };
pub const RepoObserver = struct { context: ?*anyopaque, begin: *const fn (?*anyopaque, Context) anyerror!void };
pub const Driver = struct {
    context: ?*anyopaque,
    flush: *const fn (?*anyopaque) anyerror!void,
    drain: *const fn (?*anyopaque, u64) anyerror!void,
};
pub const Deps = struct { clock: queue.Clock, uuid: queue.Uuid, sink: Sink, observer: RepoObserver, driver: Driver };
pub const Failure = enum { invalid_config, repository_observation_unavailable, delivery_unavailable_events_retained, local_queue_unavailable };
pub const Status = struct {
    state: enum { disabled, enabled, unavailable } = .disabled,
    pending: usize = 0,
    dropped: usize = 0,
    last_error: ?Failure = null,
    forward_only: bool = true,
    client_reported: bool = true,
    relay_totals_separate: bool = true,
};
pub const Capture = struct {
    arena: std.heap.ArenaAllocator,
    alloc: Allocator,
    config: Config,
    deps: Deps,
    state: Status = .{},
    current: ?OwnedContext = null,
    generation: u64 = 0,
    pending_skills: std.ArrayListUnmanaged(OwnedSkill) = .empty,
    repo_signature: ?[]u8 = null,
    observing_generation: ?u64 = null,
    observing_forced: bool = false,
    repo_checked: ?u64 = null,
    next_flush: u64 = 0,
    driving: bool = false,
    closing: bool = false,
    drained: bool = false,

    const OwnedSkill = struct {
        arena: std.heap.ArenaAllocator,
        value: Skill,
        fn init(a: Allocator, skill: Skill) !OwnedSkill {
            var arena = std.heap.ArenaAllocator.init(a);
            errdefer arena.deinit();
            const own = arena.allocator();
            const value: Skill = .{ .id = try own.dupe(u8, skill.id), .name = try own.dupe(u8, skill.name), .path = if (skill.path) |p| try own.dupe(u8, p) else null, .version = if (skill.version) |v| try own.dupe(u8, v) else null };
            return .{ .arena = arena, .value = value };
        }
        fn deinit(skill: *OwnedSkill) void { skill.arena.deinit(); }
    };

    pub fn init(alloc: Allocator, config: Config, deps: Deps) anyerror!Capture {
        var enabled = false;
        for (config.enabled_sources) |source| if (std.mem.eql(u8, source, "pz")) { enabled = true; break; };
        if (enabled) {
            if (config.schema_version != 1 or !validUuid(config.source_instance_id) or !std.fs.path.isAbsolute(config.spool_dir) or !validText(config.spool_dir, 2048, false)) return error.InvalidConfig;
            for (config.excluded_spools) |excluded| if (queue.samePath(config.spool_dir, excluded)) return error.InvalidConfig;
        }
        var arena = std.heap.ArenaAllocator.init(alloc);
        errdefer arena.deinit();
        const a = arena.allocator();
        var owned = config;
        owned.source_instance_id = try a.dupe(u8, config.source_instance_id);
        owned.spool_dir = try a.dupe(u8, config.spool_dir);
        const sources = try a.alloc([]const u8, config.enabled_sources.len);
        for (sources, config.enabled_sources) |*out, source| out.* = try a.dupe(u8, source);
        owned.enabled_sources = sources;
        const excluded = try a.alloc([]const u8, config.excluded_spools.len);
        for (excluded, config.excluded_spools) |*out, source| out.* = try a.dupe(u8, source);
        owned.excluded_spools = excluded;
        return .{ .arena = arena, .alloc = alloc, .config = owned, .deps = deps, .state = .{ .state = if (enabled) .enabled else .disabled } };
    }
    /// Borrowed until the next state mutation. Async consumers use requestContext
    /// or Context.dupe before returning from an observer's begin callback.
    pub fn context(capture: *const Capture, tool_call_id: ?[]const u8, cwd: ?[]const u8) ?Context {
        if (capture.state.state == .disabled or capture.closing) return null;
        var value = (capture.current orelse return null).value;
        value.tool_call_id = tool_call_id;
        if (cwd) |path| {
            value.cwd = path;
            if (!std.mem.eql(u8, path, capture.current.?.value.cwd)) value.repo_id = null;
        }
        return value;
    }
    pub fn requestContext(capture: *const Capture, tool_call_id: ?[]const u8, cwd: ?[]const u8) anyerror!?OwnedContext {
        var value = capture.context(tool_call_id, cwd) orelse return null;
        try validContext(value);
        var id: [36]u8 = undefined;
        try capture.deps.uuid.next(capture.deps.uuid.context, &id);
        if (!validUuid(&id)) return error.InvalidUuid;
        value.client_request_id = &id;
        return try value.dupe(capture.alloc);
    }
    pub fn onEvent(capture: *Capture, event: Event) anyerror!void {
        if (capture.state.state == .disabled) return;
        if (capture.closing and event != .session_start) return;
        switch (event) {
            .session_start => |start| {
                if (!validText(start.client_session_id, 128, false) or !validText(start.cwd, 2048, false) or !std.fs.path.isAbsolute(start.cwd)) return error.InvalidContext;
                if (capture.generation == std.math.maxInt(u64)) return error.GenerationExhausted;
                const fresh: Context = .{ .source_instance_id = capture.config.source_instance_id, .client_session_id = start.client_session_id, .cwd = start.cwd, .generation = capture.generation + 1 };
                try capture.replaceContext(fresh);
                capture.generation += 1;
                capture.clearSkills();
                if (capture.repo_signature) |signature| capture.alloc.free(signature);
                capture.repo_signature = null;
                capture.observing_generation = null;
                capture.repo_checked = null;
                capture.closing = false; capture.drained = false;
                capture.next_flush = capture.now() +| 2000;
                try capture.emit("session_started", "pz.session_start", @as(struct {}, .{}), capture.current.?.value);
                try capture.observe(true);
            },
            .input_started => |input| {
                if (capture.current == null) return;
                try capture.newTurn();
                if (input.requested_skill) |skill| {
                    try validSkill(skill);
                    var owned = try OwnedSkill.init(capture.alloc, skill);
                    errdefer owned.deinit();
                    try capture.pending_skills.ensureUnusedCapacity(capture.alloc, 1);
                    try capture.emit("skill_requested", "pz.input", .{ .skill = skill }, capture.current.?.value);
                    if (capture.pending_skills.items.len == 32) { var oldest = capture.pending_skills.orderedRemove(0); oldest.deinit(); }
                    capture.pending_skills.appendAssumeCapacity(owned);
                }
            },
            .turn_start => if (capture.current != null and capture.current.?.value.turn_id == null) try capture.newTurn(),
            .skill_expanded => |skill| {
                try validSkill(skill);
                for (capture.pending_skills.items, 0..) |pending, n| {
                    if (!std.mem.eql(u8, pending.value.name, skill.name)) continue;
                    if (pending.value.path) |path| if (skill.path == null or !std.mem.eql(u8, path, skill.path.?)) continue;
                    if (capture.context(null, null)) |ctx| try capture.emit("skill_invoked", "pz.skill_expansion", .{ .skill = skill }, ctx);
                    var consumed = capture.pending_skills.orderedRemove(n); consumed.deinit();
                    break;
                }
            },
            .tool_completed => |tool| {
                if (!validText(tool.tool_name, 128, false)) return error.InvalidEvent;
                try capture.emit("tool_completed", "pz.tool_result", .{ .tool_name = tool.tool_name, .success = tool.success }, tool.context);
                if (tool.success and std.mem.eql(u8, tool.tool_name, "read")) if (tool.loaded_skill) |skill| {
                    try validSkill(skill);
                    if (skill.path) |path| if (std.ascii.eqlIgnoreCase(std.fs.path.basename(path), "SKILL.md")) try capture.emit("skill_file_loaded", "pz.tool_result", .{ .skill = skill }, tool.context);
                };
                if (capture.matches(tool.context)) try capture.observe(tool.force_repository_observation);
            },
            .assistant_usage => |message| if (try normalizeUsage(message.usage)) |normalized| try capture.emit("model_usage", "pz.message_end.client_normalized", .{ .usage = normalized, .relay_mirror = message.relay_mirror }, message.context),
            .settled => try capture.observe(true),
            .repository_completed => |completion| {
                try validContext(completion.context);
                const current = capture.matches(completion.context);
                const forced = current and capture.observing_generation == completion.context.generation and capture.observing_forced;
                if (current and capture.observing_generation == completion.context.generation) capture.observing_generation = null;
                if (completion.repository) |repo| {
                    try validRepository(repo);
                    const signature = try std.json.Stringify.valueAlloc(capture.alloc, repo, .{ .emit_null_optional_fields = false });
                    var retained = false;
                    defer if (!retained) capture.alloc.free(signature);
                    if (current and !forced) if (capture.repo_signature) |previous| if (std.mem.eql(u8, previous, signature)) return;
                    const observed = .{ .common_dir = repo.common_dir, .worktree_root = repo.worktree_root, .verification = "adapter_git", .branch = repo.branch, .head_oid = repo.head_oid };
                    try capture.emit("repo_observed", "pz.git", .{ .repo = observed }, completion.context);
                    if (repo.head_oid) |oid| try capture.emit("commit_observed", "pz.git", .{ .repo = observed, .commit = .{ .oid = oid, .verification = "adapter_git_commit" } }, completion.context);
                    if (current) {
                        if (capture.repo_signature) |previous| capture.alloc.free(previous);
                        capture.repo_signature = signature; retained = true;
                    }
                }
            },
            .acknowledged => |ack| {
                if (!capture.matches(ack.context)) return;
                if (!validText(ack.repo_id, 256, false)) return error.InvalidAcknowledgement;
                var fresh = capture.current.?.value;
                fresh.repo_id = ack.repo_id;
                try capture.replaceContext(fresh);
            },
            .tick => {
                if (capture.current == null or capture.driving) return;
                const instant = capture.now();
                if (instant < capture.next_flush) return;
                capture.next_flush = instant +| 2000;
                capture.driving = true;
                defer capture.driving = false;
                capture.deps.driver.flush(capture.deps.driver.context) catch |err| {
                    if (err == error.OutOfMemory) return err;
                    if (err != error.FlushBusy) capture.state.last_error = .delivery_unavailable_events_retained;
                };
            },
        }
    }
    pub fn endSession(capture: *Capture) anyerror!void {
        if (capture.state.state == .disabled or capture.current == null or capture.closing) return;
        try capture.emit("session_ended", "pz.session_shutdown", @as(struct {}, .{}), capture.current.?.value);
        capture.closing = true;
    }
    pub fn shutdown(capture: *Capture, deadline_ms: u64) anyerror!void {
        if (capture.state.state == .disabled or capture.current == null or capture.drained) return;
        try capture.endSession();
        const bound = @min(deadline_ms, capture.now() +| 250);
        capture.deps.driver.drain(capture.deps.driver.context, bound) catch |err| { capture.state.last_error = .local_queue_unavailable; return err; };
        capture.drained = true;
    }
    pub fn status(capture: *const Capture) Status {
        return capture.state;
    }
    pub fn deinit(capture: *Capture) void {
        if (capture.current) |*current| current.deinit();
        capture.clearSkills();
        capture.pending_skills.deinit(capture.alloc);
        if (capture.repo_signature) |signature| capture.alloc.free(signature);
        capture.arena.deinit();
        capture.* = undefined;
    }
    fn now(capture: *const Capture) u64 { return capture.deps.clock.monotonic_ms(capture.deps.clock.context); }
    fn replaceContext(capture: *Capture, value: Context) !void {
        const owned = try value.dupe(capture.alloc);
        if (capture.current) |*previous| previous.deinit();
        capture.current = owned;
    }
    fn newTurn(capture: *Capture) !void {
        var id: [36]u8 = undefined;
        try capture.deps.uuid.next(capture.deps.uuid.context, &id);
        if (!validUuid(&id)) return error.InvalidUuid;
        var fresh = capture.current.?.value;
        fresh.turn_id = &id;
        try capture.replaceContext(fresh);
    }
    fn clearSkills(capture: *Capture) void {
        for (capture.pending_skills.items) |*skill| skill.deinit();
        capture.pending_skills.clearRetainingCapacity();
    }
    fn matches(capture: *const Capture, value: Context) bool {
        const current = (capture.current orelse return false).value;
        return value.generation == current.generation and std.mem.eql(u8, value.source_instance_id, current.source_instance_id) and std.mem.eql(u8, value.client_session_id, current.client_session_id) and std.mem.eql(u8, value.cwd, current.cwd);
    }
    fn observe(capture: *Capture, force: bool) !void {
        const current = capture.context(null, null) orelse return;
        if (capture.observing_generation != null) return;
        const instant = capture.now();
        if (!force) if (capture.repo_checked) |checked| if (instant -| checked < 3000) return;
        capture.observing_generation = current.generation;
        capture.observing_forced = force;
        capture.repo_checked = instant;
        capture.deps.observer.begin(capture.deps.observer.context, current) catch |err| {
            capture.observing_generation = null;
            capture.state.last_error = .repository_observation_unavailable;
            if (err == error.OutOfMemory) return err;
        };
    }
    fn emit(capture: *Capture, kind: []const u8, method: []const u8, fields: anytype, identity: Context) !void {
        try validContext(identity);
        if (!std.mem.eql(u8, identity.source_instance_id, capture.config.source_instance_id)) return error.InvalidContext;
        var temporary = std.heap.ArenaAllocator.init(capture.alloc);
        defer temporary.deinit();
        const a = temporary.allocator();
        var id: [36]u8 = undefined;
        try capture.deps.uuid.next(capture.deps.uuid.context, &id);
        if (!validUuid(&id)) return error.InvalidUuid;
        const base = try std.json.Stringify.valueAlloc(a, .{ .source_kind = "pz", .source_instance_id = identity.source_instance_id, .client_session_id = identity.client_session_id, .cwd = identity.cwd, .turn_id = identity.turn_id, .tool_call_id = identity.tool_call_id, .event_id = @as([]const u8, &id), .occurred_at_ms = capture.deps.clock.wall_ms(capture.deps.clock.context), .capture_method = method, .event_kind = kind }, .{ .emit_null_optional_fields = false });
        const parsed = try std.json.parseFromSlice(std.json.Value, a, base, .{ .allocate = .alloc_always });
        var value = parsed.value;
        const extra_json = try std.json.Stringify.valueAlloc(a, fields, .{ .emit_null_optional_fields = false });
        const extra = try std.json.parseFromSlice(std.json.Value, a, extra_json, .{ .allocate = .alloc_always });
        if (extra.value != .object) return error.InvalidEvent;
        var iter = extra.value.object.iterator();
        while (iter.next()) |field| try value.object.put(a, field.key_ptr.*, field.value_ptr.*);
        if (identity.client_request_id) |request| {
            var correlation: std.json.Value = .{ .object = .empty };
            try correlation.object.put(a, "client_request_id", .{ .string = request });
            try value.object.put(a, "correlation", correlation);
        }
        const raw = try std.json.Stringify.valueAlloc(a, value, .{});
        if (raw.len > 8192) return error.EventTooLarge;
        capture.deps.sink.enqueue(capture.deps.sink.context, raw) catch |err| { capture.state.last_error = .local_queue_unavailable; return err; };
    }
};

fn validText(value: []const u8, limit: usize, empty: bool) bool {
    if ((!empty and value.len == 0) or value.len > limit or !std.unicode.utf8ValidateSlice(value)) return false;
    for (value) |c| if (c < 32 or c == 127) return false;
    return true;
}
fn validUuid(value: []const u8) bool {
    if (value.len != 36) return false;
    for (value, 0..) |c, n| {
        if (n == 8 or n == 13 or n == 18 or n == 23) { if (c != '-') return false; }
        else if (!std.ascii.isHex(c)) return false;
    }
    return true;
}
fn validContext(value: Context) !void {
    if (!validUuid(value.source_instance_id) or !validText(value.client_session_id, 128, false) or !validText(value.cwd, 2048, false) or !std.fs.path.isAbsolute(value.cwd)) return error.InvalidContext;
    inline for (.{ "turn_id", "tool_call_id", "client_request_id" }) |field| if (@field(value, field)) |text| if (!validText(text, 128, false)) return error.InvalidContext;
}
fn validSkill(skill: Skill) !void {
    if (!validText(skill.id, 128, false) or !validText(skill.name, 128, false)) return error.InvalidSkill;
    if (skill.path) |path| if (!validText(path, 2048, false)) return error.InvalidSkill;
    if (skill.version) |version| if (!validText(version, 128, false)) return error.InvalidSkill;
}
fn validRepository(repo: Repository) !void {
    if (!validText(repo.common_dir, 2048, false) or !validText(repo.worktree_root, 2048, false) or !std.fs.path.isAbsolute(repo.common_dir) or !std.fs.path.isAbsolute(repo.worktree_root)) return error.InvalidRepository;
    if (repo.branch) |branch| if (!validText(branch, 192, false)) return error.InvalidRepository;
    if (repo.head_oid) |oid| {
        if (oid.len != 40 and oid.len != 64) return error.InvalidRepository;
        for (oid) |c| if (!std.ascii.isHex(c)) return error.InvalidRepository;
    }
}

const testing = std.testing;
const ts = queue.test_support;
const Fake = struct {
    clock_fake: ts.Fake = .{},
    events: std.ArrayListUnmanaged([]u8) = .empty,
    observed: std.ArrayListUnmanaged(OwnedContext) = .empty,
    flushes: usize = 0,
    drains: usize = 0,
    deadline: u64 = 0,
    unavailable: bool = false,
    busy: bool = false,
    fn self(context: ?*anyopaque) *Fake {
        return @ptrCast(@alignCast(context.?));
    }
    fn enqueue(context: ?*anyopaque, raw: []const u8) !void {
        const owned = try testing.allocator.dupe(u8, raw);
        errdefer testing.allocator.free(owned);
        try self(context).events.append(testing.allocator, owned);
    }
    fn observe(context: ?*anyopaque, original: Context) !void {
        var owned = try original.dupe(testing.allocator);
        errdefer owned.deinit();
        try self(context).observed.append(testing.allocator, owned);
    }
    fn flush(context: ?*anyopaque) !void {
        const fake = self(context);
        if (fake.busy) return error.FlushBusy;
        fake.flushes += 1;
        if (fake.unavailable) return error.DeliveryUnavailable;
    }
    fn drain(context: ?*anyopaque, deadline: u64) !void {
        const fake = self(context);
        fake.drains += 1;
        fake.deadline = deadline;
        if (fake.busy) return error.DrainTimeout;
    }
    fn deps(fake: *Fake) Deps {
        const q = fake.clock_fake.deps();
        return .{ .clock = q.clock, .uuid = q.uuid, .sink = .{ .context = fake, .enqueue = enqueue }, .observer = .{ .context = fake, .begin = observe }, .driver = .{ .context = fake, .flush = flush, .drain = drain } };
    }
    fn deinit(fake: *Fake) void {
        for (fake.events.items) |raw| testing.allocator.free(raw);
        fake.events.deinit(testing.allocator);
        for (fake.observed.items) |*context| context.deinit();
        fake.observed.deinit(testing.allocator);
        fake.clock_fake.deinit();
    }
    fn kinds(fake: *Fake) ![]u8 {
        var names: std.ArrayListUnmanaged([]const u8) = .empty;
        defer names.deinit(testing.allocator);
        defer for (names.items) |name| testing.allocator.free(name);
        for (fake.events.items) |raw| {
            var parsed = try std.json.parseFromSlice(std.json.Value, testing.allocator, raw, .{});
            defer parsed.deinit();
            const name = try testing.allocator.dupe(u8, parsed.value.object.get("event_kind").?.string);
            names.append(testing.allocator, name) catch |err| {
                testing.allocator.free(name);
                return err;
            };
        }
        return std.mem.join(testing.allocator, ",", names.items);
    }
};
fn testConfig(fixture: *ts.Fixture) Config {
    return .{ .schema_version = 1, .enabled_sources = &.{"pz"}, .source_instance_id = ts.instance, .spool_dir = fixture.path };
}
fn usage(basis: InputBasis) UsageInput {
    return .{ .provider = "hub", .model = "synthetic", .input = .{ .integer = 100 }, .output = .{ .integer = 3 }, .cache_read = .{ .integer = 20 }, .cache_write = .{ .integer = 5 }, .input_basis = basis };
}
fn expectInvalidConfig(input: Config, deps: Deps) !void {
    if (Capture.init(testing.allocator, input, deps)) |value| {
        var capture = value;
        capture.deinit();
        return error.ExpectedInvalidNativeConfig;
    } else |err| try testing.expect(err == error.InvalidConfig);
}

test "MW04L native opt in and privacy" {
    var fixture = try ts.Fixture.init("capture-optin");
    defer fixture.deinit();
    var fake: Fake = .{};
    defer fake.deinit();
    var disabled = try Capture.init(testing.allocator, .{}, fake.deps());
    defer disabled.deinit();
    try disabled.onEvent(.{ .session_start = .{ .client_session_id = "session-a", .cwd = fixture.path } });
    try disabled.onEvent(.{ .input_started = .{} });
    try disabled.onEvent(.tick);
    try disabled.shutdown(fake.clock_fake.now + 250);
    const disabled_summary = try std.fmt.allocPrint(testing.allocator, "events={d},observer={d},uuid={d},clock={d},flush={d},drain={d},state={s}", .{ fake.events.items.len, fake.observed.items.len, fake.clock_fake.serial, fake.clock_fake.clock_calls, fake.flushes, fake.drains, @tagName(disabled.status().state) });
    defer testing.allocator.free(disabled_summary);
    try (@import("ohsnap"){}).snap(@src(),
        \\[]u8
        \\  "events=0,observer=0,uuid=0,clock=0,flush=0,drain=0,state=disabled"
    ).expectEqual(disabled_summary);
    var capture = try Capture.init(testing.allocator, testConfig(&fixture), fake.deps());
    defer capture.deinit();
    try capture.onEvent(.{ .session_start = .{ .client_session_id = "session-a", .cwd = "C:/synthetic/a" } });
    try testing.expect(capture.status().state == .enabled);
    try testing.expectEqual(@as(usize, 1), fake.events.items.len);
    try (@import("ohsnap"){}).snap(@src(),
        \\[]u8
        \\  "{"source_kind":"pz","source_instance_id":"11111111-1111-4111-8111-111111111111","client_session_id":"session-a","cwd":"C:/synthetic/a","event_id":"00000000-0000-4000-8000-000000000001","occurred_at_ms":1000,"capture_method":"pz.session_start","event_kind":"session_started"}"
    ).expectEqual(fake.events.items[0]);
    var invalid = testConfig(&fixture);
    invalid.schema_version = 2;
    try expectInvalidConfig(invalid, fake.deps());
    invalid = testConfig(&fixture);
    invalid.source_instance_id = "not-a-uuid";
    try expectInvalidConfig(invalid, fake.deps());
    invalid = testConfig(&fixture);
    invalid.spool_dir = "relative";
    try expectInvalidConfig(invalid, fake.deps());
    invalid = testConfig(&fixture);
    invalid.excluded_spools = &.{fixture.path};
    try expectInvalidConfig(invalid, fake.deps());
    var pi_only = testConfig(&fixture);
    pi_only.enabled_sources = &.{"pi"};
    var pi = try Capture.init(testing.allocator, pi_only, fake.deps());
    defer pi.deinit();
    try testing.expect(pi.status().state == .disabled);
    var parsed = try std.json.parseFromSlice(std.json.Value, testing.allocator, fake.events.items[0], .{});
    defer parsed.deinit();
    try testing.expectEqualStrings("pz", parsed.value.object.get("source_kind").?.string);
    try testing.expectEqualStrings("pz.session_start", parsed.value.object.get("capture_method").?.string);
    for ([_][]const u8{ "prompt", "content", "source", "token", "credentials", "tool_arguments", "tool_result", "generation", "repo_id" }) |forbidden| try testing.expect(parsed.value.object.get(forbidden) == null);
    const state = capture.status();
    const notice = try std.fmt.allocPrint(testing.allocator, "{s};pending={d};dropped={d};forward={};client={};relay_separate={}", .{ @tagName(state.state), state.pending, state.dropped, state.forward_only, state.client_reported, state.relay_totals_separate });
    defer testing.allocator.free(notice);
    try testing.expect(std.mem.indexOf(u8, notice, fixture.path) == null);
    try testing.expect(std.mem.indexOf(u8, notice, ts.instance) == null);
    try (@import("ohsnap"){}).snap(@src(),
        \\[]u8
        \\  "enabled;pending=0;dropped=0;forward=true;client=true;relay_separate=true"
    ).expectEqual(notice);
}

test "MW04L lifecycle prompt correlation" {
    var fixture = try ts.Fixture.init("capture-lifecycle");
    defer fixture.deinit();
    var fake: Fake = .{};
    defer fake.deinit();
    var capture = try Capture.init(testing.allocator, testConfig(&fixture), fake.deps());
    defer capture.deinit();
    try capture.onEvent(.{ .session_start = .{ .client_session_id = "session-a", .cwd = "C:/synthetic/a" } });
    try testing.expectEqual(@as(usize, 1), fake.events.items.len);
    const skill: Skill = .{ .id = "skill-synthetic", .name = "synthetic", .path = "C:/synthetic/skills/synthetic/SKILL.md" };
    try capture.onEvent(.{ .input_started = .{ .requested_skill = skill } });
    const original = capture.context(null, null) orelse return error.MissingPromptContext;
    const turn = try testing.allocator.dupe(u8, original.turn_id orelse return error.MissingTurnId);
    defer testing.allocator.free(turn);
    try capture.onEvent(.turn_start);
    try capture.onEvent(.{ .skill_expanded = .{ .id = "wrong", .name = "wrong", .path = skill.path } });
    try capture.onEvent(.{ .skill_expanded = skill });
    try capture.onEvent(.{ .skill_expanded = skill });
    try capture.onEvent(.{ .tool_completed = .{ .context = original, .tool_name = "read", .success = false, .loaded_skill = skill } });
    try capture.onEvent(.{ .tool_completed = .{ .context = original, .tool_name = "write", .success = true, .loaded_skill = skill } });
    try capture.onEvent(.{ .tool_completed = .{ .context = original, .tool_name = "read", .success = true, .loaded_skill = .{ .id = "not-skill", .name = "synthetic", .path = "C:/synthetic/readme.md" } } });
    try capture.onEvent(.{ .tool_completed = .{ .context = original, .tool_name = "read", .success = true, .loaded_skill = skill } });
    try capture.onEvent(.turn_start);
    try capture.onEvent(.{ .assistant_usage = .{ .context = original, .usage = usage(.cache_exclusive), .relay_mirror = true } });
    const after = capture.context(null, null) orelse return error.MissingPromptContext;
    try testing.expectEqualStrings(turn, after.turn_id.?);
    try capture.onEvent(.settled);
    try capture.shutdown(fake.clock_fake.now + 250);
    const kinds = try fake.kinds();
    defer testing.allocator.free(kinds);
    try (@import("ohsnap"){}).snap(@src(),
        \\[]u8
        \\  "session_started,skill_requested,skill_invoked,tool_completed,tool_completed,tool_completed,tool_completed,skill_file_loaded,model_usage,session_ended"
    ).expectEqual(kinds);
    for (fake.events.items[1 .. fake.events.items.len - 1]) |raw| {
        var parsed = try std.json.parseFromSlice(std.json.Value, testing.allocator, raw, .{});
        defer parsed.deinit();
        try testing.expectEqualStrings(turn, parsed.value.object.get("turn_id").?.string);
    }
    try capture.onEvent(.{ .session_start = .{ .client_session_id = "session-b", .cwd = "C:/synthetic/b" } });
    try capture.onEvent(.turn_start);
    const fallback = capture.context(null, null) orelse return error.MissingFallbackContext;
    const fallback_id = try testing.allocator.dupe(u8, fallback.turn_id.?);
    defer testing.allocator.free(fallback_id);
    try capture.onEvent(.turn_start);
    try testing.expectEqualStrings(fallback_id, capture.context(null, null).?.turn_id.?);
    try capture.onEvent(.{ .input_started = .{} });
    try testing.expect(!std.mem.eql(u8, fallback_id, capture.context(null, null).?.turn_id.?));
}

test "MW04L normalized cache inclusive usage" {
    var fixture = try ts.Fixture.init("capture-usage");
    defer fixture.deinit();
    const exclusive = try normalizeUsage(usage(.cache_exclusive));
    try testing.expect(exclusive != null);
    const summary = try std.fmt.allocPrint(testing.allocator, "in={?d},out={?d},read={?d},write={?d},reason={?d}", .{ exclusive.?.input_tokens, exclusive.?.output_tokens, exclusive.?.cache_read_tokens, exclusive.?.cache_write_tokens, exclusive.?.reasoning_tokens });
    defer testing.allocator.free(summary);
    try (@import("ohsnap"){}).snap(@src(),
        \\[]u8
        \\  "in=125,out=3,read=20,write=5,reason=null"
    ).expectEqual(summary);
    var inclusive = usage(.cache_inclusive);
    inclusive.input = .{ .integer = 125 };
    try testing.expect((try normalizeUsage(inclusive)).?.input_tokens == 125);
    var zero = usage(.cache_exclusive);
    zero.input = .{ .integer = 0 };
    zero.output = .{ .integer = 0 };
    zero.cache_read = .{ .integer = 0 };
    zero.cache_write = .{ .integer = 0 };
    const unknown = (try normalizeUsage(zero)).?;
    try testing.expect(unknown.input_tokens == null and unknown.output_tokens == null and unknown.cache_read_tokens == null and unknown.cache_write_tokens == null);
    try testing.expect((try normalizeUsage(usage(.unknown))) == null);
    for ([_]Number{ .{ .integer = -1 }, .{ .integer = 9007199254740992 }, .{ .decimal = 1.5 }, .{ .decimal = std.math.inf(f64) } }) |number| {
        var invalid = usage(.cache_exclusive);
        invalid.input = number;
        try testing.expectError(error.InvalidUsage, normalizeUsage(invalid));
    }
    var overflow = usage(.cache_exclusive);
    overflow.input = .{ .integer = 9007199254740991 };
    try testing.expectError(error.InvalidUsage, normalizeUsage(overflow));
    var reason = usage(.cache_inclusive);
    reason.reasoning = .{ .integer = 2 };
    try testing.expect((try normalizeUsage(reason)).?.reasoning_tokens == 2);
}

const OwnershipContext = struct { serial: usize = 0 };
fn ownedAllocationCase(a: Allocator, context: *OwnershipContext) !void {
    context.serial += 1;
    var label: [48]u8 = undefined;
    var fixture = try ts.Fixture.init(try std.fmt.bufPrint(&label, "capture-oom-{d}", .{context.serial}));
    defer fixture.deinit();
    var fake: Fake = .{};
    defer fake.deinit();
    var capture = try Capture.init(a, testConfig(&fixture), fake.deps());
    defer capture.deinit();
    try capture.onEvent(.{ .session_start = .{ .client_session_id = "session-a", .cwd = "C:/synthetic/a" } });
    try capture.onEvent(.{ .input_started = .{} });
    var owned = (try capture.requestContext("model-tool-a", null)) orelse return error.MissingOwnedContext;
    defer owned.deinit();
    try testing.expectEqualStrings("session-a", owned.value.client_session_id);
}

test "MW04L request and late acknowledgement ownership" {
    var fixture = try ts.Fixture.init("capture-ownership");
    defer fixture.deinit();
    var fake: Fake = .{};
    defer fake.deinit();
    var capture = try Capture.init(testing.allocator, testConfig(&fixture), fake.deps());
    defer capture.deinit();
    const session = try testing.allocator.dupe(u8, "session-a");
    defer testing.allocator.free(session);
    const cwd = try testing.allocator.dupe(u8, "C:/synthetic/a");
    defer testing.allocator.free(cwd);
    try capture.onEvent(.{ .session_start = .{ .client_session_id = session, .cwd = cwd } });
    try capture.onEvent(.{ .input_started = .{} });
    const maybe = try capture.requestContext("model-tool-a", null);
    try testing.expect(maybe != null);
    var old = maybe.?;
    defer old.deinit();
    @memset(session, 'x');
    @memset(cwd, 'x');
    try capture.onEvent(.{ .session_start = .{ .client_session_id = "session-b", .cwd = "C:/synthetic/b" } });
    try capture.onEvent(.{ .input_started = .{} });
    try capture.onEvent(.{ .assistant_usage = .{ .context = old.value, .usage = usage(.cache_exclusive), .relay_mirror = true } });
    try capture.onEvent(.{ .tool_completed = .{ .context = old.value, .tool_name = "read", .success = true } });
    const repo: Repository = .{ .common_dir = "C:/synthetic/a/.git", .worktree_root = "C:/synthetic/a", .head_oid = "1111111111111111111111111111111111111111" };
    try capture.onEvent(.{ .repository_completed = .{ .context = old.value, .repository = repo } });
    const repo_id = try testing.allocator.dupe(u8, "repo-a");
    defer testing.allocator.free(repo_id);
    try capture.onEvent(.{ .acknowledged = .{ .context = old.value, .repo_id = repo_id } });
    @memset(repo_id, 'x');
    const current = capture.context(null, null) orelse return error.MissingCurrentContext;
    try testing.expectEqualStrings("session-b", current.client_session_id);
    try testing.expect(current.repo_id == null);
    try testing.expect(!std.mem.eql(u8, old.value.client_request_id.?, old.value.tool_call_id.?));
    var saw_old: usize = 0;
    for (fake.events.items) |raw| {
        var parsed = try std.json.parseFromSlice(std.json.Value, testing.allocator, raw, .{});
        defer parsed.deinit();
        const value = parsed.value.object;
        const kind = value.get("event_kind").?.string;
        if (std.mem.eql(u8, kind, "model_usage") or std.mem.eql(u8, kind, "tool_completed") or std.mem.eql(u8, kind, "repo_observed") or std.mem.eql(u8, kind, "commit_observed")) {
            saw_old += 1;
            try testing.expectEqualStrings("session-a", value.get("client_session_id").?.string);
            try testing.expectEqualStrings("C:/synthetic/a", value.get("cwd").?.string);
            try testing.expectEqualStrings(old.value.turn_id.?, value.get("turn_id").?.string);
            try testing.expectEqualStrings("model-tool-a", value.get("tool_call_id").?.string);
            try testing.expectEqualStrings(old.value.client_request_id.?, value.get("correlation").?.object.get("client_request_id").?.string);
            try testing.expect(value.get("generation") == null);
        }
    }
    try testing.expectEqual(@as(usize, 4), saw_old);
    try capture.onEvent(.{ .session_start = .{ .client_session_id = "session-a", .cwd = "C:/synthetic/a" } });
    const generation = capture.context(null, null).?.generation;
    try testing.expect(generation != old.value.generation);
    try capture.onEvent(.{ .acknowledged = .{ .context = old.value, .repo_id = "repo-stale" } });
    try testing.expect(capture.context(null, null).?.repo_id == null);
    var fresh = (try capture.requestContext(null, null)).?;
    defer fresh.deinit();
    const valid_repo_id = try testing.allocator.dupe(u8, "repo-current");
    try capture.onEvent(.{ .acknowledged = .{ .context = fresh.value, .repo_id = valid_repo_id } });
    testing.allocator.free(valid_repo_id);
    try testing.expectEqualStrings("repo-current", capture.context(null, null).?.repo_id.?);
    var oom: OwnershipContext = .{};
    try testing.checkAllAllocationFailures(testing.allocator, ownedAllocationCase, .{&oom});
}

test "MW04L local shutdown and unavailable delivery" {
    var fixture = try ts.Fixture.init("capture-shutdown");
    defer fixture.deinit();
    var fake: Fake = .{ .unavailable = true };
    defer fake.deinit();
    var capture = try Capture.init(testing.allocator, testConfig(&fixture), fake.deps());
    defer capture.deinit();
    try capture.onEvent(.{ .session_start = .{ .client_session_id = "session-a", .cwd = "C:/synthetic/a" } });
    fake.clock_fake.now = 2999;
    try capture.onEvent(.tick);
    try testing.expectEqual(@as(usize, 0), fake.flushes);
    fake.clock_fake.now = 3000;
    try capture.onEvent(.tick);
    try testing.expectEqual(@as(usize, 1), fake.flushes);
    try testing.expect(capture.status().last_error == .delivery_unavailable_events_retained);
    const initial_observer = fake.observed.items.len;
    const original = fake.observed.items[0].value;
    const repo: Repository = .{ .common_dir = "C:/synthetic/a/.git", .worktree_root = "C:/synthetic/a" };
    try capture.onEvent(.{ .repository_completed = .{ .context = original, .repository = repo } });
    try capture.onEvent(.{ .input_started = .{} });
    const ctx = capture.context(null, null).?;
    try capture.onEvent(.{ .tool_completed = .{ .context = ctx, .tool_name = "read", .success = true } });
    try testing.expectEqual(initial_observer, fake.observed.items.len);
    fake.clock_fake.now = 4000;
    try capture.onEvent(.{ .tool_completed = .{ .context = ctx, .tool_name = "read", .success = true } });
    try testing.expectEqual(initial_observer + 1, fake.observed.items.len);
    try capture.onEvent(.settled);
    try testing.expectEqual(initial_observer + 1, fake.observed.items.len);
    try capture.onEvent(.{ .repository_completed = .{ .context = ctx, .repository = repo } });
    const before_dedup = fake.events.items.len;
    fake.clock_fake.now = 7000;
    try capture.onEvent(.{ .tool_completed = .{ .context = ctx, .tool_name = "read", .success = true } });
    try capture.onEvent(.{ .repository_completed = .{ .context = ctx, .repository = repo } });
    try testing.expectEqual(before_dedup + 1, fake.events.items.len);
    fake.busy = true;
    try capture.onEvent(.tick);
    const flushes = fake.flushes;
    const now = fake.clock_fake.now;
    try testing.expectError(error.DrainTimeout, capture.shutdown(now + 5000));
    try testing.expectEqual(now + 250, fake.deadline);
    fake.busy = false;
    try capture.shutdown(now + 250);
    const count = fake.events.items.len;
    try capture.shutdown(now + 250);
    fake.clock_fake.now += 10000;
    try capture.onEvent(.tick);
    try capture.onEvent(.{ .repository_completed = .{ .context = ctx, .repository = repo } });
    try testing.expectEqual(count, fake.events.items.len);
    try testing.expectEqual(flushes, fake.flushes);
    const kinds = try fake.kinds();
    defer testing.allocator.free(kinds);
    try testing.expect(std.mem.endsWith(u8, kinds, "session_ended"));
}

test "MW04CL occurrence timestamps use wall time" {
    var fixture = try ts.Fixture.init("clock-capture-wall");
    defer fixture.deinit();
    var fake: Fake = .{};
    defer fake.deinit();
    var domain: ts.DomainClock = .{ .monotonic = 731, .wall = 1800000000000 };
    var deps = fake.deps();
    deps.clock = domain.value();
    var capture = try Capture.init(testing.allocator, testConfig(&fixture), deps);
    defer capture.deinit();
    try capture.onEvent(.{ .session_start = .{ .client_session_id = "session-clock", .cwd = "C:/synthetic/a" } });
    const ctx = capture.context(null, null).?;
    domain.wall = 1799999990000;
    try capture.onEvent(.{ .tool_completed = .{ .context = ctx, .tool_name = "read", .success = true } });
    domain.wall = 1800000010000;
    try capture.onEvent(.{ .tool_completed = .{ .context = ctx, .tool_name = "read", .success = true } });
    try testing.expectEqual(@as(usize, 3), fake.events.items.len);
    var timestamps: [3]i64 = undefined;
    for (fake.events.items, 0..) |raw, index| {
        var parsed = try std.json.parseFromSlice(std.json.Value, testing.allocator, raw, .{});
        defer parsed.deinit();
        timestamps[index] = parsed.value.object.get("occurred_at_ms").?.integer;
    }
    const sequence = try std.fmt.allocPrint(testing.allocator, "{d},{d},{d}", .{ timestamps[0], timestamps[1], timestamps[2] });
    defer testing.allocator.free(sequence);
    try (@import("ohsnap"){}).snap(@src(),
        \\[]u8
        \\  "1800000000000,1799999990000,1800000010000"
    ).expectEqual(sequence);
    try testing.expectEqual(@as(u64, 731), domain.monotonic);
}

test "MW04CL scheduling ignores wall jumps" {
    var fixture = try ts.Fixture.init("clock-capture-schedule");
    defer fixture.deinit();
    var fake: Fake = .{};
    defer fake.deinit();
    var domain: ts.DomainClock = .{ .monotonic = 5000, .wall = 1800000000000 };
    var deps = fake.deps();
    deps.clock = domain.value();
    var capture = try Capture.init(testing.allocator, testConfig(&fixture), deps);
    defer capture.deinit();
    try capture.onEvent(.{ .session_start = .{ .client_session_id = "session-clock", .cwd = "C:/synthetic/a" } });
    try testing.expectEqual(@as(usize, 1), fake.observed.items.len);
    try capture.onEvent(.{ .repository_completed = .{ .context = fake.observed.items[0].value, .repository = null } });
    const ctx = capture.context(null, null).?;
    domain.monotonic = 6999;
    domain.wall = 1800000020000;
    try capture.onEvent(.tick);
    try testing.expectEqual(@as(usize, 0), fake.flushes);
    try capture.onEvent(.{ .tool_completed = .{ .context = ctx, .tool_name = "read", .success = true } });
    try testing.expectEqual(@as(usize, 1), fake.observed.items.len);
    domain.monotonic = 7000;
    domain.wall = 1799999000000;
    try capture.onEvent(.tick);
    try testing.expectEqual(@as(usize, 1), fake.flushes);
    domain.monotonic = 7999;
    domain.wall = 1800001000000;
    try capture.onEvent(.{ .tool_completed = .{ .context = ctx, .tool_name = "read", .success = true } });
    try testing.expectEqual(@as(usize, 1), fake.observed.items.len);
    domain.monotonic = 8000;
    domain.wall = 1799998000000;
    try capture.onEvent(.{ .tool_completed = .{ .context = ctx, .tool_name = "read", .success = true } });
    try testing.expectEqual(@as(usize, 2), fake.observed.items.len);
    try capture.onEvent(.settled);
    try testing.expectEqual(@as(usize, 2), fake.observed.items.len);
    try capture.onEvent(.{ .repository_completed = .{ .context = fake.observed.items[1].value, .repository = null } });
    domain.monotonic = 8999;
    domain.wall = 1800003000000;
    try capture.onEvent(.tick);
    try testing.expectEqual(@as(usize, 1), fake.flushes);
    domain.monotonic = 9000;
    domain.wall = 1799997000000;
    try capture.onEvent(.tick);
    try testing.expectEqual(@as(usize, 2), fake.flushes);
    try capture.shutdown(domain.monotonic + 5000);
    try testing.expectEqual(@as(usize, 1), fake.drains);
    try testing.expectEqual(@as(u64, 9250), fake.deadline);
    const sequence = try std.fmt.allocPrint(testing.allocator, "flush={d},observer={d},drain={d},deadline={d}", .{ fake.flushes, fake.observed.items.len, fake.drains, fake.deadline });
    defer testing.allocator.free(sequence);
    try (@import("ohsnap"){}).snap(@src(),
        \\[]u8
        \\  "flush=2,observer=2,drain=1,deadline=9250"
    ).expectEqual(sequence);
}
