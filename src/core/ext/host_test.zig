//! X0a component contracts. Runtime/provider wiring is deliberately tested in X0b.
const std = @import("std");
const oh: @import("ohsnap") = .{};
const kinds = @import("kinds.zig");
const api = @import("api.zig");
const host = @import("host.zig");
const inst = @import("inst.zig");
const load = @import("load.zig");
const err = @import("err.zig");
const value = @import("value.zig");
const io = @import("io.zig");
const iog = @import("iog");

const a = std.testing.allocator;
const Counter = struct { calls: u32 = 0 };
fn count(st: *Counter, _: *api.BeforeRequest, _: *api.Ctx) !api.Result {
    st.calls += 1;
    return .keep;
}
fn initCount(pi: *api.Api) !void {
    try pi.on(.before_provider_request, Counter, try pi.state(Counter), count);
}
const ext: load.Ext = .{ .id = "test", .pins = &.{}, .init = initCount };
fn loaded(e: *const load.Ext, path: []const u8) load.Loaded {
    return .{ .ext = e, .resource_path = path, .display_path = path };
}

test "EH1 full policy table rejects every unwired registration" {
    for (std.enums.values(kinds.Kind)) |kind| {
        if (kind == .before_provider_request) {
            try kinds.check(kind);
        } else try std.testing.expectError(error.UnwiredEvent, kinds.check(kind));
    }
    try std.testing.expectEqual(kinds.Throw.block_with_message, kinds.policy.get(.tool_call).on_throw);
    try std.testing.expectEqual(kinds.Fold.first_block, kinds.policy.get(.tool_call).fold);
}

const Discovery = struct {
    h: *host.Host,
    mode: enum { load, register } = .load,
    start: std.Io.Event = .unset,
    done: std.Io.Event = .unset,
    failure: ?anyerror = null,
    fn observe(raw: *anyopaque) void {
        const self: *@This() = @ptrCast(@alignCast(raw));
        self.start.set(iog.get());
        self.done.waitUncancelable(iog.get());
    }
    fn loadConcurrent(self: *@This()) void {
        self.start.waitUncancelable(iog.get());
        // Publish through the actual load/on operation before the ordered scan.
        self.publish() catch |e| {
            self.failure = e;
            self.done.set(iog.get());
            return;
        };
        self.done.set(iog.get());
    }
    fn publish(self: *@This()) !void {
        switch (self.mode) {
            .load => { _ = try self.h.load(&.{loaded(&ext, "concurrent.ts")}); },
            .register => {
                var pi: api.Api = .{ .instance = self.h.insts.items[0] };
                try initCount(&pi);
            },
        }
    }
};
fn discovery(mode: enum { has, dispatch, rewrite }) !void {
    var h = host.Host.init(a, .{});
    defer h.deinit();
    var probe: Discovery = .{ .h = &h };
    const loader = try std.Thread.spawn(.{}, Discovery.loadConcurrent, .{&probe});
    defer loader.join();
    probe.start.set(iog.get());
    probe.done.waitUncancelable(iog.get());
    switch (mode) {
        .has => try std.testing.expect(h.has(.before_provider_request)),
        .dispatch => { var payload: value.Value = .null; try h.beforeRequest(a, &payload, null); },
        .rewrite => {
            var arena = std.heap.ArenaAllocator.init(a);
            defer arena.deinit();
            _ = try h.rewrite(arena.allocator(), "null", null);
        },
    }
    if (probe.failure) |e| return e;
    try std.testing.expect(h.has(.before_provider_request));
    try std.testing.expect(!h.has(.tool_call));
    const state: *Counter = @ptrCast(@alignCast(h.insts.items[0].handlers.get(.before_provider_request).items[0].state));
    try std.testing.expectEqual(@as(u32, if (mode == .has) 0 else 1), state.calls);
}
// Retained R6 identifiers: these check completed-publication ordering and the
// original dispatch outcomes. The bounded R8 child separately gates the actual
// scan against append, growth/swap, retirement, and allocator reentry.
test "EHIO R6 discovery has serializes actual concurrent loading" { try discovery(.has); }
test "EHIO R6 discovery dispatch serializes actual concurrent loading" { try discovery(.dispatch); }
test "EHIO R6 discovery rewrite serializes actual concurrent loading" { try discovery(.rewrite); }

fn initEmpty(_: *api.Api) !void {}

test "EHIO R7 bound first registration becomes discoverable and dispatches" {
    const empty: load.Ext = .{ .id = "empty", .pins = &.{}, .init = initEmpty };
    var h = host.Host.init(a, .{});
    defer h.deinit();
    _ = try h.load(&.{loaded(&empty, "empty.ts")});
    try std.testing.expect(!h.has(.before_provider_request));
    var pi: api.Api = .{ .instance = h.insts.items[0] };
    const state = try pi.state(Counter);
    try pi.on(.before_provider_request, Counter, state, count);
    try std.testing.expect(h.has(.before_provider_request));
    var payload: value.Value = .null;
    try h.beforeRequest(a, &payload, null);
    try std.testing.expectEqual(@as(u32, 1), state.calls);
}

test "EHIO R7 concurrent bound registration publishes to paused discovery" {
    const empty: load.Ext = .{ .id = "empty", .pins = &.{}, .init = initEmpty };
    var h = host.Host.init(a, .{});
    defer h.deinit();
    _ = try h.load(&.{loaded(&empty, "empty.ts")});
    try std.testing.expect(!h.has(.before_provider_request));
    var probe: Discovery = .{ .h = &h, .mode = .register };
    const hooks: host.TestHooks = .{ .context = &probe, .discovery = Discovery.observe };
    h.opts.test_hooks = &hooks;
    const writer = try std.Thread.spawn(.{}, Discovery.loadConcurrent, .{&probe});
    defer writer.join();
    try std.testing.expect(h.has(.before_provider_request));
    if (probe.failure) |e| return e;
    h.opts.test_hooks = null;
    var payload: value.Value = .null;
    try h.beforeRequest(a, &payload, null);
    const state: *Counter = @ptrCast(@alignCast(h.insts.items[0].handlers.get(.before_provider_request).items[0].state));
    try std.testing.expectEqual(@as(u32, 1), state.calls);
}

test "EHIO R7 failed registration never publishes presence" {
    var failing = std.testing.FailingAllocator.init(a, .{ .fail_index = 0 });
    var instance: inst.Instance = .{ .arena = .init(failing.allocator()), .display_path = "bound.ts", .phase = .bound };
    defer instance.arena.deinit();
    var state: Counter = .{};
    var pi: api.Api = .{ .instance = &instance };
    try std.testing.expectError(error.OutOfMemory, pi.on(.before_provider_request, Counter, &state, count));
    try std.testing.expect(!instance.present.getPtr(.before_provider_request).load(.acquire));
    // An unwired first registration also stays absent, without allocating.
    const handler: inst.Handler = .{ .state = &state, .call = struct {
        fn call(_: *anyopaque, _: *api.BeforeRequest, _: *api.Ctx) !api.Result { return .keep; }
    }.call };
    try std.testing.expectError(error.UnwiredEvent, instance.on(.tool_call, handler));
    try std.testing.expect(!instance.present.getPtr(.tool_call).load(.acquire));
    failing.fail_index = std.math.maxInt(usize);
    try pi.on(.before_provider_request, Counter, &state, count);
    try std.testing.expect(instance.present.getPtr(.before_provider_request).load(.acquire));
}

test "EHIO R7 foreign thread dispatch still fails before calling a handler" {
    var h = host.Host.init(a, .{});
    defer h.deinit();
    _ = try h.load(&.{loaded(&ext, "owned.ts")});
    const Worker = struct {
        h: *host.Host,
        result: anyerror!void = error.NotRun,
        fn run(self: *@This()) void {
            var payload: value.Value = .null;
            self.result = self.h.beforeRequest(a, &payload, null);
        }
    };
    var worker: Worker = .{ .h = &h };
    const thread = try std.Thread.spawn(.{}, Worker.run, .{&worker});
    thread.join();
    try std.testing.expectError(error.ExtWrongThread, worker.result);
    const state: *Counter = @ptrCast(@alignCast(h.insts.items[0].handlers.get(.before_provider_request).items[0].state));
    try std.testing.expectEqual(@as(u32, 0), state.calls);
}

test "EHIO R4 foreign invalidate refuses during a yielded captured registration" {
    const Probe = struct {
        var active: ?*@This() = null;
        h: *host.Host,
        pi: ?api.Api = null,
        entered: std.Io.Event = .unset,
        release: std.Io.Event = .unset,
        outcome: anyerror!void = error.NotRun,
        registration: anyerror!void = error.NotRun,
        ran: bool = false,
        later: usize = 0,
        fn init(pi: *api.Api) !void {
            const self = active.?;
            self.pi = pi.*;
            try pi.on(.before_provider_request, @This(), self, call);
        }
        fn foreign(self: *@This()) void {
            self.entered.set(iog.get());
            self.release.waitUncancelable(iog.get());
            self.outcome = self.h.invalidate();
        }
        fn get(raw: ?*anyopaque, _: std.mem.Allocator, _: []const u8) !?[]u8 {
            const self: *@This() = @ptrCast(@alignCast(raw.?));
            const thread = try std.Thread.spawn(.{}, foreign, .{self});
            self.entered.waitUncancelable(iog.get());
            // Park.begin has released execution ownership. Hold this backend
            // open until the foreign invalidate has returned, without sleeps.
            self.release.set(iog.get());
            thread.join();
            self.registration = self.pi.?.on(.before_provider_request, @This(), self, added);
            return null;
        }
        fn call(self: *@This(), _: *api.BeforeRequest, cx: *api.Ctx) !api.Result {
            if (!self.ran) {
                self.ran = true;
                _ = try cx.ports.getenv(cx.alloc, "test");
            }
            return .keep;
        }
        fn added(self: *@This(), _: *api.BeforeRequest, _: *api.Ctx) !api.Result { self.later += 1; return .keep; }
    };
    var h = host.Host.init(a, .{});
    defer h.deinit();
    var probe: Probe = .{ .h = &h };
    Probe.active = &probe;
    defer Probe.active = null;
    h.opts.ports.env = .{ .context = &probe, .get_fn = Probe.get };
    const extension: load.Ext = .{ .id = "foreign-invalidate", .pins = &.{}, .init = Probe.init };
    _ = try h.load(&.{loaded(&extension, "foreign.ts")});
    var payload: value.Value = .null;
    const dispatch = h.beforeRequest(a, &payload, null);
    try std.testing.expectError(error.ExtWrongThread, probe.outcome);
    try probe.registration;
    try dispatch;
    try h.beforeRequest(a, &payload, null);
    try std.testing.expectEqual(@as(usize, 2), probe.later);
}

test "EH4 tool_call stays unavailable until its model-visible throw path exists" {
    var h = host.Host.init(a, .{});
    defer h.deinit();
    _ = try h.load(&.{loaded(&ext, "counter.ts")});
    try std.testing.expectError(error.UnwiredEvent, h.insts.items[0].checkRegistration(.tool_call));
    try std.testing.expect(!h.has(.tool_call));
}

test "EH5 empty host returns original bytes without parsing or allocating" {
    var fail = std.testing.FailingAllocator.init(a, .{ .fail_index = 0 });
    var h = host.Host.init(fail.allocator(), .{});
    defer h.deinit();
    const original = "not even JSON";
    const got = try h.rewrite(fail.allocator(), original, null);
    try std.testing.expect(got.ptr == original.ptr);
    try std.testing.expectEqual(@as(usize, 0), fail.alloc_index);
}

fn badInit(pi: *api.Api) !void {
    try initCount(pi);
    return pi.fail("factory exploded");
}

test "EH9 failed factory discards registrations with startup and reload dispositions" {
    const bad: load.Ext = .{ .id = "bad", .pins = &.{}, .init = badInit };
    var h = host.Host.init(a, .{});
    defer h.deinit();
    const report = try h.load(&.{loaded(&bad, "$WORKTREE/bad.ts")});
    try std.testing.expectEqual(@as(usize, 0), h.insts.items.len);
    try std.testing.expect(!h.has(.before_provider_request));
    try std.testing.expectEqual(@as(u8, 1), report.exitCode(.startup));
    try std.testing.expectEqual(@as(u8, 0), report.exitCode(.reload));
    const text = try report.render(a, .startup, "pz");
    defer a.free(text);
    try oh.snap(@src(),
        \\[]u8
        \\  "Error: Failed to load extension "$WORKTREE/bad.ts": Failed to load extension: factory exploded
        \\Hint: Start without extensions using "pz -ne".
        \\"
    ).expectEqual(text);
}

fn actionInit(pi: *api.Api) !void {
    try pi.action();
}

test "EH10 load-time actions fail with Pi text" {
    const bad: load.Ext = .{ .id = "action", .pins = &.{}, .init = actionInit };
    var h = host.Host.init(a, .{});
    defer h.deinit();
    const report = try h.load(&.{loaded(&bad, "action.ts")});
    try std.testing.expectEqualStrings(err.not_initialized, report.failures[0].message);
}

test "EH34 no profile resolution allocates nothing and never runs a factory" {
    var fail = std.testing.FailingAllocator.init(a, .{ .fail_index = 0 });
    const resolved = try load.resolve(fail.allocator(), &.{ext}, &.{}, .{ .pi_profile = false });
    try std.testing.expectEqual(@as(usize, 0), resolved.loaded.len);
    try std.testing.expectEqual(@as(usize, 0), fail.alloc_index);
}

fn oomHost(alloc: std.mem.Allocator) !void {
    var h = host.Host.init(alloc, .{});
    defer h.deinit();
    _ = h.load(&.{loaded(&ext, "a.ts"), loaded(&ext, "b.ts")}) catch |e| {
        // Failed instance creation/registration/append publishes nothing; an
        // earlier successful append survives a later allocation failure.
        try std.testing.expectEqual(h.insts.items.len != 0, h.has(.before_provider_request));
        return e;
    };
    try std.testing.expect(h.has(.before_provider_request));
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    const body = try h.rewrite(arena.allocator(), "{\"a\":1}", null);
    _ = try value.parse(arena.allocator(), body);
}

test "EH35 load and dispatch allocation failures propagate without leaks" {
    try std.testing.checkAllAllocationFailures(a, oomHost, .{});
}

const Capture = struct {
    count: usize = 0,
    fn report(raw: ?*anyopaque, _: err.ExtError) !void {
        const self: *Capture = @ptrCast(@alignCast(raw.?));
        self.count += 1;
    }
};
fn reassign(_: *Counter, ev: *api.BeforeRequest, _: *api.Ctx) !api.Result {
    ev.payload.* = .null;
    return .keep;
}
fn initReassign(pi: *api.Api) !void {
    try pi.on(.before_provider_request, Counter, try pi.state(Counter), reassign);
}
fn throwReassign(_: *Counter, ev: *api.BeforeRequest, cx: *api.Ctx) !api.Result {
    ev.payload.* = .{ .bool = false };
    return cx.fail("only nested mutations survive");
}
fn initThrowReassign(pi: *api.Api) !void {
    try pi.on(.before_provider_request, Counter, try pi.state(Counter), throwReassign);
}

test "EH3 event payload rebinding is ignored on undefined return and throw" {
    const entries = [_]load.Ext{
        .{ .id = "reassign", .pins = &.{}, .init = initReassign },
        .{ .id = "throw-reassign", .pins = &.{}, .init = initThrowReassign },
    };
    var capture: Capture = .{};
    var h = host.Host.init(a, .{ .sink = .{ .ptr = &capture, .reportFn = Capture.report } });
    defer h.deinit();
    _ = try h.load(&.{loaded(&entries[0], "rebind.ts"), loaded(&entries[1], "throw.ts")});
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const got = try h.rewrite(arena.allocator(), "{\"kept\":true}", null);
    try oh.snap(@src(), "{\"kept\":true}").diff(got, true);
    try std.testing.expectEqual(@as(usize, 1), capture.count);
}

test "EH3 print JSON TUI and RPC pure error renderers preserve text and escaping" {
    const e: err.ExtError = .{ .path = "path\\\"a.ts", .event = "before_provider_request", .message = "bad\nvalue" };
    const cases = [_]struct { mode: err.Mode, expected: []const u8 }{
        .{ .mode = .print, .expected = "Extension error (path\\\"a.ts): bad\nvalue\n" },
        .{ .mode = .json, .expected = "Extension error (path\\\"a.ts): bad\nvalue\n" },
        .{ .mode = .tui, .expected = "Extension \"path\\\"a.ts\" error: bad\nvalue" },
        .{ .mode = .rpc, .expected = "{\"type\":\"extension_error\",\"extensionPath\":\"path\\\\\\\"a.ts\",\"event\":\"before_provider_request\",\"error\":\"bad\\nvalue\"}" },
    };
    for (cases) |c| {
        const rendered = try err.render(a, c.mode, e);
        defer a.free(rendered);
        try oh.snap(@src(), c.expected).diff(rendered, true);
    }
}

test "EH3 a handler throw cannot be silently discarded without an error sink" {
    const entry: load.Ext = .{ .id = "throw-reassign", .pins = &.{}, .init = initThrowReassign };
    var h = host.Host.init(a, .{});
    defer h.deinit();
    _ = try h.load(&.{loaded(&entry, "throw.ts")});
    var payload: value.Value = .null;
    try std.testing.expectError(error.NoExtensionErrorSink, h.beforeRequest(a, &payload, null));
}

const empty_sha = "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855";
const file_ext: load.Ext = .{ .id = "file", .pins = &.{.{ .file = .{ .name = "file.ts", .sha256 = empty_sha } }}, .init = initCount };
const pkg_ext: load.Ext = .{ .id = "pkg", .pins = &.{.{ .pkg = .{ .name = "@test/pkg", .version = "1.0.0", .files = &.{.{ .name = "index.ts", .sha256 = empty_sha }, .{ .name = "other.ts", .sha256 = empty_sha }} } }}, .init = initCount };
const pkg_files: []const load.File = &.{.{ .name = "other.ts", .bytes = "" }, .{ .name = "index.ts", .bytes = "" }};

test "EH11 CLI first dedup pins pending and no-extensions preserve explicit entries" {
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const ca = arena.allocator();
    const table = [_]load.Ext{ file_ext, pkg_ext };
    const resources = [_]load.Resource{
        .{ .resource_path = "file", .display_path = "settings-file", .content = .{ .file = .{ .name = "file.ts", .bytes = "" } } },
        .{ .source = .cli, .resource_path = "pkg", .display_path = "cli-pkg", .content = .{ .pkg = .{ .name = "@test/pkg", .version = "1.0.0", .files = pkg_files } } },
        .{ .resource_path = "pkg", .display_path = "settings-pkg", .content = .{ .pkg = .{ .name = "@test/pkg", .version = "1.0.0", .files = pkg_files } } },
        .{ .resource_path = "changed", .display_path = "changed-file", .content = .{ .file = .{ .name = "file.ts", .bytes = "changed" } } },
        .{ .resource_path = "unknown", .display_path = "unknown", .content = .{ .file = .{ .name = "unknown.ts", .bytes = "" } } },
    };
    const resolved = try load.resolve(ca, &table, &resources, .{ .pi_profile = true });
    try oh.snap(@src(), "cli-pkg settings-file pin_mismatch unknown_extension").diff(try std.fmt.allocPrint(ca, "{s} {s} {s} {s}", .{ resolved.loaded[0].display_path, resolved.loaded[1].display_path, @tagName(resolved.pending[0].reason), @tagName(resolved.pending[1].reason) }), true);
    try std.testing.expectEqual(@as(usize, 2), resolved.loaded.len);
    try std.testing.expectEqual(@as(usize, 2), resolved.pending.len);
    const explicit = try load.resolve(ca, &table, &resources, .{ .pi_profile = true, .no_extensions = true });
    try std.testing.expectEqual(@as(usize, 1), explicit.loaded.len);
    try std.testing.expectEqualStrings("cli-pkg", explicit.loaded[0].display_path);
}

const YieldProbe = struct {
    h: *host.Host,
    calls: usize = 0,
    replace: bool = false,
    fn append(raw: ?*anyopaque, ca: std.mem.Allocator, _: []const u8, _: []const u8) !?[]u8 {
        const self: *YieldProbe = @ptrCast(@alignCast(raw.?));
        self.calls += 1;
        if (self.replace) {
            try self.h.invalidate();
        } else if (self.calls < 17) {
            var payload: value.Value = .null;
            try self.h.beforeRequest(ca, &payload, null);
        }
        return null;
    }
};
fn onTrace(_: *Counter, _: *api.BeforeRequest, cx: *api.Ctx) !api.Result {
    try cx.appendTrace("ignored", "line\n");
    return .keep;
}
fn initTrace(pi: *api.Api) !void {
    try pi.on(.before_provider_request, Counter, try pi.state(Counter), onTrace);
}
const trace_ext: load.Ext = .{ .id = "trace", .pins = &.{}, .init = initTrace };

test "EH6 yielded reentrant dispatch still bounds the active call stack at 16" {
    var capture: Capture = .{};
    var h = host.Host.init(a, .{ .sink = .{ .ptr = &capture, .reportFn = Capture.report } });
    defer h.deinit();
    var probe: YieldProbe = .{ .h = &h };
    h.opts.ports.trace = .{ .ptr = &probe, .appendFn = YieldProbe.append };
    _ = try h.load(&.{loaded(&trace_ext, "trace.ts")});
    var payload: value.Value = .null;
    try h.beforeRequest(a, &payload, null);
    try std.testing.expectEqual(@as(usize, 16), probe.calls);
    try std.testing.expectEqual(@as(usize, 1), capture.count);
    try std.testing.expectEqual(@as(u16, 0), h.inflight);
}

test "EH17 yielded trace detects invalidation and reports stale once without committing" {
    var capture: Capture = .{};
    var h = host.Host.init(a, .{ .sink = .{ .ptr = &capture, .reportFn = Capture.report } });
    defer h.deinit();
    var probe: YieldProbe = .{ .h = &h, .replace = true };
    h.opts.ports.trace = .{ .ptr = &probe, .appendFn = YieldProbe.append };
    _ = try h.load(&.{loaded(&trace_ext, "trace.ts")});
    var payload: value.Value = .{ .bool = true };
    try std.testing.expectError(error.Stale, h.beforeRequest(a, &payload, null));
    try std.testing.expectEqual(@as(usize, 1), probe.calls);
    try std.testing.expectEqual(@as(usize, 1), capture.count);
    try std.testing.expectEqual(true, payload.bool);
    try std.testing.expectEqual(@as(u16, 0), h.inflight);
}

const IoProbe = struct {
    h: *host.Host,
    mode: enum { nested, stale, failure_stale, plain } = .nested,
    calls: usize = 0,
    borrowed: [8]u8 = "snapshot".*,
    fn get(raw: ?*anyopaque, alloc: std.mem.Allocator, _: []const u8) !?[]u8 {
        const self: *IoProbe = @ptrCast(@alignCast(raw.?));
        try std.testing.expectEqual(@as(u8, 0), self.h.depth);
        self.calls += 1;
        const owned = try alloc.dupe(u8, &self.borrowed);
        errdefer alloc.free(owned);
        if (self.mode == .nested and self.calls == 1) {
            var payload: value.Value = .null;
            try self.h.beforeRequest(alloc, &payload, null);
        } else if (self.mode == .nested) {
            @memcpy(&self.borrowed, "mutated!");
        } else if (self.mode == .stale or self.mode == .failure_stale) {
            try self.h.invalidate();
            if (self.mode == .failure_stale) return error.FileNotFound;
        }
        return owned;
    }
};
fn onEnv(_: *Counter, _: *api.BeforeRequest, cx: *api.Ctx) !api.Result {
    const text = (try cx.ports.getenv(cx.alloc, "VALUE")) orelse return error.MissingFixtureValue;
    defer cx.alloc.free(text);
    try std.testing.expectEqualStrings("snapshot", text);
    return .keep;
}
fn initEnv(pi: *api.Api) !void {
    try pi.on(.before_provider_request, Counter, try pi.state(Counter), onEnv);
}
const env_ext: load.Ext = .{ .id = "env", .pins = &.{}, .init = initEnv };

const R5Probe = struct {
    h: *host.Host,
    mode: enum { replace, keep, trace_stale, trace_other, yielded } = .replace,
    ports: ?io.Ports = null,
    later: usize = 0,
    reports: usize = 0,
    observed_generation: u64 = 0,
    message: [1024]u8 = undefined,
    message_len: usize = 0,
    fn get(raw: ?*anyopaque, _: std.mem.Allocator, _: []const u8) !?[]u8 {
        const self: *@This() = @ptrCast(@alignCast(raw.?));
        if (self.mode == .yielded) {
            // The loop thread is inside its backend callback, while another
            // thread owns the exec lock. No generation/slot state may be read.
            const Holder = struct {
                probe: *R5Probe,
                ready: std.Io.Event = .unset,
                release: std.Io.Event = .unset,
                fn run(s: *@This()) void {
                    s.probe.h.mu.lockUncancelable(iog.get());
                    defer s.probe.h.mu.unlock(iog.get());
                    s.ready.set(iog.get());
                    s.release.waitUncancelable(iog.get());
                    s.probe.h.gen += 1;
                }
            };
            var holder: Holder = .{ .probe = self };
            const thread = try std.Thread.spawn(.{}, Holder.run, .{&holder});
            holder.ready.waitUncancelable(iog.get());
            const lease = self.ports.?.yield.?;
            self.observed_generation = lease.generation_fn(lease.context);
            holder.release.set(iog.get());
            thread.join();
        } else try self.h.invalidate();
        return null;
    }
    fn trace(_: ?*anyopaque, ca: std.mem.Allocator, _: []const u8, _: []const u8) !?[]u8 {
        return try ca.dupe(u8, "earlier caught Trace failure");
    }
    fn report(raw: ?*anyopaque, failure: err.ExtError) !void {
        const self: *@This() = @ptrCast(@alignCast(raw.?));
        if (failure.message.len > self.message.len) return error.TestMessageTooLong;
        @memcpy(self.message[0..failure.message.len], failure.message);
        self.message_len = failure.message.len;
        self.reports += 1;
    }
    fn first(_: *Counter, _: *api.BeforeRequest, cx: *api.Ctx) !api.Result {
        const self: *R5Probe = @ptrCast(@alignCast(cx.ports.env.context.?));
        self.ports = cx.ports;
        if (self.mode == .trace_stale or self.mode == .trace_other) {
            cx.appendTrace("ignored", "line") catch |e| {
                if (e != error.ExtensionFailed) return e;
            };
            if (self.mode == .trace_other) return error.LaterOperationFailed;
            _ = try cx.ports.getenv(cx.alloc, "replace");
            return .keep;
        }
        const result = cx.ports.getenv(cx.alloc, "replace");
        if (result) |text| {
            if (text) |owned| cx.alloc.free(owned);
        } else |e| if (e != error.Stale) return e;
        return if (self.mode == .keep or self.mode == .yielded) .keep else .{ .replace = .{ .bool = false } };
    }
    fn next(_: *Counter, _: *api.BeforeRequest, cx: *api.Ctx) !api.Result {
        const self: *R5Probe = @ptrCast(@alignCast(cx.ports.env.context.?));
        self.later += 1;
        return .keep;
    }
    fn init(pi: *api.Api) !void {
        const state = try pi.state(Counter);
        try pi.on(.before_provider_request, Counter, state, first);
        try pi.on(.before_provider_request, Counter, state, next);
    }
};
fn r5Host(mode: @FieldType(R5Probe, "mode")) !void {
    var h = host.Host.init(a, .{});
    defer h.deinit();
    var probe: R5Probe = .{ .h = &h, .mode = mode };
    h.opts = .{
        .sink = .{ .ptr = &probe, .reportFn = R5Probe.report },
        .ports = .{ .env = .{ .context = &probe, .get_fn = R5Probe.get }, .trace = .{ .appendFn = R5Probe.trace } },
    };
    const extension: load.Ext = .{ .id = "r5", .pins = &.{}, .init = R5Probe.init };
    _ = try h.load(&.{loaded(&extension, "r5.ts")});
    var payload: value.Value = .{ .bool = true };
    const result = h.beforeRequest(a, &payload, null);
    if (mode == .yielded) try std.testing.expectEqual(@as(u64, 0), probe.observed_generation);
    if (mode == .trace_other) {
        try result;
        try std.testing.expectEqualStrings("LaterOperationFailed", probe.message[0..probe.message_len]);
    } else {
        try std.testing.expectError(error.Stale, result);
        try std.testing.expect(payload.bool);
        try std.testing.expectEqual(@as(usize, 0), probe.later);
        try std.testing.expectEqualStrings(err.stale, probe.message[0..probe.message_len]);
    }
    try std.testing.expectEqual(@as(usize, 1), probe.reports);
    try std.testing.expectEqual(@as(u16, 0), h.inflight);
    try std.testing.expectEqual(@as(u8, 0), h.depth);
}
test "EHIO R5 generation callback refuses yielded ownership while foreign thread holds lock" { try r5Host(.yielded); }
test "EHIO R5 caught Stale cannot commit replacement or invoke later handlers" { try r5Host(.replace); }
test "EHIO R5 caught Stale keep cannot invoke later handlers" { try r5Host(.keep); }
test "EHIO R5 caught Trace diagnostic cannot override later Stale" { try r5Host(.trace_stale); }
test "EHIO R5 caught Trace diagnostic cannot override another error" { try r5Host(.trace_other); }

test "EHIO R5 captured action gate expires after return replacement and slot reuse" {
    const extension: load.Ext = .{ .id = "saved", .pins = &.{}, .init = initSaved };
    var h = host.Host.init(a, .{});
    defer h.deinit();
    _ = try h.load(&.{loaded(&extension, "saved.ts")});
    var payload: value.Value = .null;
    try h.beforeRequest(a, &payload, null);
    const state: *SavedPorts = @ptrCast(@alignCast(h.insts.items[0].handlers.get(.before_provider_request).items[0].state));
    const saved = state.ports.?;
    try std.testing.expectError(error.Stale, saved.action());
    try h.beforeRequest(a, &payload, null);
    try std.testing.expectError(error.Stale, saved.action());
    try h.invalidate();
    try std.testing.expectError(error.Stale, state.ports.?.action());
}

const CapturedApi = struct {
    var active: ?*@This() = null;
    h: *host.Host,
    saved: ?api.Api = null,
    ran: bool = false,
    caught: ?anyerror = null,
    registration: ?anyerror = null,
    later: u32 = 0,
    fn init(pi: *api.Api) !void {
        const self = active.?;
        self.saved = pi.*;
        try pi.on(.before_provider_request, @This(), self, first);
    }
    fn invalidate(raw: ?*anyopaque, _: std.mem.Allocator, _: []const u8) !?[]u8 {
        const self: *@This() = @ptrCast(@alignCast(raw.?));
        try self.h.invalidate();
        return null;
    }
    fn first(self: *@This(), _: *api.BeforeRequest, cx: *api.Ctx) !api.Result {
        if (self.ran) return .keep;
        self.ran = true;
        _ = cx.ports.getenv(cx.alloc, "invalidate") catch |e| blk: {
            self.caught = e;
            break :blk null;
        };
        self.saved.?.on(.before_provider_request, @This(), self, next) catch |e| { self.registration = e; };
        return .keep;
    }
    fn next(self: *@This(), _: *api.BeforeRequest, _: *api.Ctx) !api.Result {
        self.later += 1;
        return .keep;
    }
};

test "EHIO triage captured factory Api refuses every method after invalidation" {
    var h = host.Host.init(a, .{});
    defer h.deinit();
    var probe: CapturedApi = .{ .h = &h };
    CapturedApi.active = &probe;
    defer CapturedApi.active = null;
    const extension: load.Ext = .{ .id = "captured", .pins = &.{}, .init = CapturedApi.init };
    _ = try h.load(&.{loaded(&extension, "captured.ts")});
    // A captured, bound factory API is supported until invalidation.
    try std.testing.expectError(error.UnsupportedExtensionAction, probe.saved.?.action());
    _ = try probe.saved.?.state(Counter);
    try h.invalidate();
    try std.testing.expectError(error.Stale, probe.saved.?.state(Counter));
    try std.testing.expectError(error.Stale, probe.saved.?.on(.before_provider_request, CapturedApi, &probe, CapturedApi.next));
    try std.testing.expectError(error.Stale, probe.saved.?.action());
    try std.testing.expectEqual(@as(anyerror, error.Stale), @as(anyerror, probe.saved.?.fail("stale failure")));
}

test "EHIO triage caught yielded Stale cannot register through captured factory Api" {
    var capture: Capture = .{};
    var h = host.Host.init(a, .{ .sink = .{ .ptr = &capture, .reportFn = Capture.report } });
    defer h.deinit();
    var probe: CapturedApi = .{ .h = &h };
    CapturedApi.active = &probe;
    defer CapturedApi.active = null;
    h.opts.ports.env = .{ .context = &probe, .get_fn = CapturedApi.invalidate };
    const extension: load.Ext = .{ .id = "captured", .pins = &.{}, .init = CapturedApi.init };
    _ = try h.load(&.{loaded(&extension, "captured.ts")});
    var payload: value.Value = .null;
    try std.testing.expectError(error.Stale, h.beforeRequest(a, &payload, null));
    // Even though the handler caught Stale, it must not affect a later dispatch.
    try h.beforeRequest(a, &payload, null);
    const summary = try std.fmt.allocPrint(a, "caught={s};registration={s};later={d}", .{
        if (probe.caught) |e| @errorName(e) else "none",
        if (probe.registration) |e| @errorName(e) else "none", probe.later,
    });
    defer a.free(summary);
    try oh.snap(@src(),
        \\[]u8
        \\  "caught=Stale;registration=Stale;later=0"
    ).expectEqual(summary);
}

const AllocInvalidate = struct {
    var active: ?*@This() = null;
    h: *host.Host,
    saved: ?api.Api = null,
    armed: bool = false,
    fired: bool = false,
    failure: ?anyerror = null,
    calls: usize = 0,
    fn init(pi: *api.Api) !void { active.?.saved = pi.*; }
    fn call(self: *@This(), _: *api.BeforeRequest, _: *api.Ctx) !api.Result { self.calls += 1; return .keep; }
    fn allocator(self: *@This()) std.mem.Allocator {
        return .{ .ptr = self, .vtable = &.{ .alloc = allocate, .resize = resize, .remap = remap, .free = free } };
    }
    fn allocate(raw: *anyopaque, n: usize, alignment: std.mem.Alignment, ra: usize) ?[*]u8 {
        const self: *@This() = @ptrCast(@alignCast(raw));
        if (self.armed and !self.fired) {
            self.fired = true;
            self.h.invalidate() catch |e| { self.failure = e; return null; };
        }
        return a.rawAlloc(n, alignment, ra);
    }
    fn resize(raw: *anyopaque, bytes: []u8, alignment: std.mem.Alignment, n: usize, ra: usize) bool {
        const self: *@This() = @ptrCast(@alignCast(raw));
        return if (self.armed) false else a.rawResize(bytes, alignment, n, ra);
    }
    fn remap(raw: *anyopaque, bytes: []u8, alignment: std.mem.Alignment, n: usize, ra: usize) ?[*]u8 {
        const self: *@This() = @ptrCast(@alignCast(raw));
        return if (self.armed) null else a.rawRemap(bytes, alignment, n, ra);
    }
    fn free(_: *anyopaque, bytes: []u8, alignment: std.mem.Alignment, ra: usize) void { a.rawFree(bytes, alignment, ra); }
};

test "EHIO R3 registration revalidates after allocator invalidation" {
    var h = host.Host.init(a, .{});
    var probe: AllocInvalidate = .{ .h = &h };
    h.alloc = probe.allocator();
    defer h.deinit();
    AllocInvalidate.active = &probe;
    defer AllocInvalidate.active = null;
    const extension: load.Ext = .{ .id = "reentry", .pins = &.{}, .init = AllocInvalidate.init };
    _ = try h.load(&.{loaded(&extension, "reentry.ts")});
    probe.armed = true;
    var previous: usize = 0;
    var failure: ?anyerror = null;
    for (0..32) |_| {
        probe.saved.?.on(.before_provider_request, AllocInvalidate, &probe, AllocInvalidate.call) catch |e| { failure = e; };
        if (probe.fired) break;
        if (failure) |e| return e;
        previous += 1;
    }
    try std.testing.expect(probe.fired);
    if (probe.failure) |e| return e;
    var payload: value.Value = .null;
    try h.beforeRequest(a, &payload, null);
    const summary = try std.fmt.allocPrint(a, "registration={s};new-calls={d}", .{ if (failure) |e| @errorName(e) else "none", probe.calls - previous });
    defer a.free(summary);
    try oh.snap(@src(),
        \\[]u8
        \\  "registration=Stale;new-calls=0"
    ).expectEqual(summary);
}

test "EHIO R3 state revalidates after allocator invalidation" {
    var h = host.Host.init(a, .{});
    var probe: AllocInvalidate = .{ .h = &h };
    h.alloc = probe.allocator();
    defer h.deinit();
    AllocInvalidate.active = &probe;
    defer AllocInvalidate.active = null;
    const extension: load.Ext = .{ .id = "reentry", .pins = &.{}, .init = AllocInvalidate.init };
    _ = try h.load(&.{loaded(&extension, "reentry.ts")});
    probe.armed = true;
    const Large = struct { bytes: [8192]u8 = @splat(0) };
    try std.testing.expectError(error.Stale, probe.saved.?.state(Large));
    try std.testing.expect(probe.fired);
    if (probe.failure) |e| return e;
}

test "EHIO R3 unpublished factory and failed publication borrow boundaries" {
    const Probe = struct {
        var active: ?*@This() = null;
        h: *host.Host,
        backing: *std.testing.FailingAllocator,
        fail_publish: bool,
        saved: ?api.Api = null,
        calls: usize = 0,
        fn init(pi: *api.Api) !void {
            const self = active.?;
            self.saved = pi.*;
            if (self.fail_publish) {
                self.backing.fail_index = self.backing.alloc_index;
                return;
            }
            try self.h.invalidate();
            try pi.on(.before_provider_request, @This(), self, call);
        }
        fn call(self: *@This(), _: *api.BeforeRequest, _: *api.Ctx) !api.Result { self.calls += 1; return .keep; }
    };
    for ([_]bool{ false, true }) |fail_publish| {
        var backing = std.testing.FailingAllocator.init(a, .{});
        var h = host.Host.init(backing.allocator(), .{});
        defer h.deinit();
        var probe: Probe = .{ .h = &h, .backing = &backing, .fail_publish = fail_publish };
        Probe.active = &probe;
        defer Probe.active = null;
        const extension: load.Ext = .{ .id = "borrow", .pins = &.{}, .init = Probe.init };
        const outcome = h.load(&.{loaded(&extension, "borrow.ts")});
        if (fail_publish) {
            try std.testing.expectError(error.OutOfMemory, outcome);
            // Publication destroyed the instance. Drop, never dereference,
            // the escaped Api; absence and allocator balance remain observable.
            probe.saved = null;
            try std.testing.expect(!h.has(.before_provider_request));
            try std.testing.expectEqual(backing.allocated_bytes, backing.freed_bytes);
        } else {
            _ = try outcome;
            try std.testing.expectError(error.UnsupportedExtensionAction, probe.saved.?.action());
            var payload: value.Value = .null;
            try h.beforeRequest(a, &payload, null);
            try std.testing.expectEqual(@as(usize, 1), probe.calls);
            try h.invalidate();
            try std.testing.expectError(error.Stale, probe.saved.?.action());
        }
    }
}

const SavedPorts = struct { ports: ?io.Ports = null };
fn savePorts(st: *SavedPorts, _: *api.BeforeRequest, cx: *api.Ctx) !api.Result {
    // The same slot is active again, but its old token must remain expired.
    if (st.ports) |previous| try std.testing.expectError(error.Stale, previous.getenv(cx.alloc, "irrelevant"));
    st.ports = cx.ports;
    return .keep;
}
fn initSaved(pi: *api.Api) !void { try pi.on(.before_provider_request, SavedPorts, try pi.state(SavedPorts), savePorts); }
test "EHIO R4 captured ports expire after callback and survive slot reuse safely" {
    const extension: load.Ext = .{ .id = "saved", .pins = &.{}, .init = initSaved };
    var h = host.Host.init(a, .{});
    defer h.deinit();
    _ = try h.load(&.{loaded(&extension, "saved.ts")});
    var payload: value.Value = .null;
    try h.beforeRequest(a, &payload, null);
    const state: *SavedPorts = @ptrCast(@alignCast(h.insts.items[0].handlers.get(.before_provider_request).items[0].state));
    const saved = state.ports.?;
    try std.testing.expectError(error.Stale, saved.getenv(a, "irrelevant"));
    try h.beforeRequest(a, &payload, null);
    try h.invalidate();
    try h.beforeRequest(a, &payload, null);
    try std.testing.expectError(error.Stale, saved.getenv(a, "irrelevant"));
    try std.testing.expectError(error.Stale, state.ports.?.getenv(a, "irrelevant"));
    try std.testing.expectEqual(@as(u8, 0), h.depth);
    try std.testing.expectEqual(@as(u16, 0), h.inflight);
}

test "EHIO R4 host frees owned trace diagnostics after synchronous reporting" {
    const Failure = struct {
        fn append(_: ?*anyopaque, ca: std.mem.Allocator, _: []const u8, _: []const u8) !?[]u8 {
            return try ca.dupe(u8, "owned trace failure");
        }
    };
    var capture: Capture = .{};
    var h = host.Host.init(a, .{ .sink = .{ .ptr = &capture, .reportFn = Capture.report }, .ports = .{ .trace = .{ .appendFn = Failure.append } } });
    defer h.deinit();
    _ = try h.load(&.{loaded(&trace_ext, "trace.ts")});
    var payload: value.Value = .null;
    try h.beforeRequest(a, &payload, null);
    try std.testing.expectEqual(@as(usize, 1), capture.count);
}

test "EHIO R4 diagnostic alias remains valid when a handler rethrows it" {
    var cx: api.Ctx = .{ .alloc = a, .model = null, .ports = .{} };
    defer cx.clearFailure();
    cx.owned_failure = try a.dupe(u8, "owned failure rethrown");
    cx.failure = cx.owned_failure;
    try std.testing.expectEqual(error.ExtensionFailed, cx.fail(cx.failure.?));
    // The diagnostic remains owned until reporting/clearFailure, so reading
    // the aliased failure is valid rather than depending on freed bytes.
    try std.testing.expect(cx.owned_failure != null);
    try std.testing.expectEqualStrings("owned failure rethrown", cx.failure.?);
}

test "EHIO host binds one lease and owns Env return across nested dispatch" {
    var capture: Capture = .{};
    var h = host.Host.init(a, .{ .sink = .{ .ptr = &capture, .reportFn = Capture.report } });
    defer h.deinit();
    var probe: IoProbe = .{ .h = &h };
    h.opts.ports.env = .{ .context = &probe, .get_fn = IoProbe.get };
    _ = try h.load(&.{loaded(&env_ext, "env.ts")});
    var payload: value.Value = .null;
    try h.beforeRequest(a, &payload, null);
    try std.testing.expectEqual(@as(usize, 2), probe.calls);
    try std.testing.expectEqualStrings("mutated!", &probe.borrowed);
    try std.testing.expectEqual(@as(usize, 0), capture.count);
    try std.testing.expectEqual(@as(u8, 0), h.depth);
    try std.testing.expectEqual(@as(u16, 0), h.inflight);
    probe.borrowed = "snapshot".*;
    probe.mode = .plain;
    try h.beforeRequest(a, &payload, null);
    try std.testing.expectEqual(@as(usize, 3), probe.calls);
}

test "EHIO host Env return and I/O error both prefer stale then restore ownership" {
    var capture: Capture = .{};
    var h = host.Host.init(a, .{ .sink = .{ .ptr = &capture, .reportFn = Capture.report } });
    defer h.deinit();
    var probe: IoProbe = .{ .h = &h, .mode = .stale };
    h.opts.ports.env = .{ .context = &probe, .get_fn = IoProbe.get };
    _ = try h.load(&.{loaded(&env_ext, "env.ts")});
    var payload: value.Value = .{ .bool = true };
    for ([_]@TypeOf(probe.mode){ .stale, .failure_stale }) |mode| {
        probe.mode = mode;
        try std.testing.expectError(error.Stale, h.beforeRequest(a, &payload, null));
        try std.testing.expectEqual(@as(u8, 0), h.depth);
        try std.testing.expectEqual(@as(u16, 0), h.inflight);
        try std.testing.expect(payload.bool);
    }
    try std.testing.expectEqual(@as(usize, 2), capture.count);
    probe.mode = .plain;
    try h.beforeRequest(a, &payload, null);
    try std.testing.expectEqual(@as(usize, 3), probe.calls);
}

test "EH17 real trace append preserves existing bytes and reports missing parent text" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const ca = arena.allocator();
    const dir = try iog.realpathAlloc(ca, tmp.dir, ".");
    const path = try std.fs.path.join(ca, &.{ dir, "laguna.jsonl" });
    const trace: io.Trace = .{};
    try std.testing.expect((try trace.append(ca, path, "first\n")) == null);
    try std.testing.expect((try trace.append(ca, path, "second\n")) == null);
    const bytes = try tmp.dir.readFileAlloc(iog.get(), "laguna.jsonl", ca, .limited(4096));
    try oh.snap(@src(), "first\nsecond\n").diff(bytes, true);
    // Preserve bytes that predate the first trace open as well as prior appends.
    try tmp.dir.writeFile(iog.get(), .{ .sub_path = "existing.jsonl", .data = "existing\n" });
    const existing = try std.fs.path.join(ca, &.{ dir, "existing.jsonl" });
    try std.testing.expect((try trace.append(ca, existing, "next\n")) == null);
    const preserved = try tmp.dir.readFileAlloc(iog.get(), "existing.jsonl", ca, .limited(4096));
    try oh.snap(@src(), "existing\nnext\n").diff(preserved, true);
    const missing = try std.fs.path.join(ca, &.{ dir, "missing", "trace.jsonl" });
    const message = (try trace.append(ca, missing, "x\n")) orelse return error.TestUnexpectedResult;
    try oh.snap(@src(), try std.fmt.allocPrint(ca, "ENOENT: no such file or directory, open '{s}'", .{missing})).diff(message, true);
}

test "EH9 fresh hosts invoke factories with isolated session state" {
    var first = host.Host.init(a, .{});
    defer first.deinit();
    var second = host.Host.init(a, .{});
    defer second.deinit();
    _ = try first.load(&.{loaded(&ext, "counter.ts")});
    _ = try second.load(&.{loaded(&ext, "counter.ts")});
    var payload: value.Value = .null;
    try first.beforeRequest(a, &payload, null);
    try first.beforeRequest(a, &payload, null);
    try second.beforeRequest(a, &payload, null);
    const st1: *Counter = @ptrCast(@alignCast(first.insts.items[0].handlers.get(.before_provider_request).items[0].state));
    const st2: *Counter = @ptrCast(@alignCast(second.insts.items[0].handlers.get(.before_provider_request).items[0].state));
    const text = try std.fmt.allocPrint(a, "first={d} second={d}", .{ st1.calls, st2.calls });
    defer a.free(text);
    try oh.snap(@src(), "first=2 second=1").diff(text, true);
}

fn oomDiagnostics(alloc: std.mem.Allocator) !void {
    const bad: load.Ext = .{ .id = "bad", .pins = &.{}, .init = badInit };
    var h = host.Host.init(alloc, .{});
    defer h.deinit();
    const report = try h.load(&.{loaded(&bad, "bad.ts"), loaded(&ext, "good.ts")});
    const startup = try report.render(alloc, .startup, "pz");
    defer alloc.free(startup);
    for (std.enums.values(err.Mode)) |mode| {
        const text = try err.render(alloc, mode, .{ .path = "bad.ts", .event = "before_provider_request", .message = "failure" });
        alloc.free(text);
    }
}
fn oomResolve(alloc: std.mem.Allocator) !void {
    const resources = [_]load.Resource{
        .{ .resource_path = "file", .display_path = "file", .content = .{ .file = .{ .name = "file.ts", .bytes = "" } } },
        .{ .source = .cli, .resource_path = "pkg", .display_path = "pkg", .content = .{ .pkg = .{ .name = "@test/pkg", .version = "1.0.0", .files = pkg_files } } },
        .{ .resource_path = "changed", .display_path = "changed", .content = .{ .file = .{ .name = "file.ts", .bytes = "changed" } } },
    };
    const result = try load.resolve(alloc, &.{ file_ext, pkg_ext }, &resources, .{ .pi_profile = true });
    defer alloc.free(result.loaded);
    defer alloc.free(result.pending);
    try std.testing.expectEqual(@as(usize, 2), result.loaded.len);
    try std.testing.expectEqual(@as(usize, 1), result.pending.len);
}

test "EH35 factory failure diagnostics sinks and resource resolution OOM propagate" {
    try std.testing.checkAllAllocationFailures(a, oomDiagnostics, .{});
    // SafeAllocator shrinking remaps depend on bucket fill. Force the fallback
    // allocate/copy path so each failure index sees the same allocations; keep
    // checkAllAllocationFailures' induced-error and byte-balance checks intact.
    var stable = std.testing.FailingAllocator.init(a, .{ .resize_fail_index = 0 });
    try std.testing.checkAllAllocationFailures(stable.allocator(), oomResolve, .{});
    try std.testing.expectEqual(stable.allocated_bytes, stable.freed_bytes);
}

test "EH11 package version hash and complete source set are required" {
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const sets = [_]struct { version: []const u8 = "1.0.0", files: []const load.File }{
        .{ .version = "1.0.1", .files = pkg_files },
        .{ .files = &.{.{ .name = "index.ts", .bytes = "" }} },
        .{ .files = &.{.{ .name = "index.ts", .bytes = "changed" }, .{ .name = "other.ts", .bytes = "" }} },
        .{ .files = &.{.{ .name = "index.ts", .bytes = "" }, .{ .name = "other.ts", .bytes = "" }, .{ .name = "extra.ts", .bytes = "" }} },
    };
    for (sets) |set| {
        const resolved = try load.resolve(arena.allocator(), &.{pkg_ext}, &.{.{ .resource_path = "pkg", .display_path = "pkg", .content = .{ .pkg = .{ .name = "@test/pkg", .version = set.version, .files = set.files } } }}, .{ .pi_profile = true });
        try std.testing.expectEqual(@as(usize, 0), resolved.loaded.len);
        try std.testing.expectEqual(@as(usize, 1), resolved.pending.len);
        try std.testing.expectEqual(.pin_mismatch, resolved.pending[0].reason);
    }
}
