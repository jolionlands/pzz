//! One factory invocation and arena per extension per session.
const std = @import("std");
const kinds = @import("kinds.zig");
const event = @import("event.zig");

pub const Handler = struct {
    state: *anyopaque,
    call: *const fn (*anyopaque, *event.BeforeRequest, *event.Ctx) anyerror!event.Result,
};
pub const Instance = struct {
    arena: std.heap.ArenaAllocator,
    display_path: []const u8,
    handlers: std.EnumArray(kinds.Kind, std.ArrayList(Handler)) = .initFill(.empty),
    // Discovery can run without the handler's execution lock. Publish only
    // successful appends, including registrations made after factory binding.
    present: std.EnumArray(kinds.Kind, std.atomic.Value(bool)) = .initFill(.init(false)),
    phase: enum { loading, bound, disposed } = .loading,
    invalidated: bool = false,
    failure: ?[]const u8 = null,

    pub fn create(a: std.mem.Allocator, path: []const u8) !*Instance {
        const self = try a.create(Instance);
        errdefer a.destroy(self);
        self.* = .{ .arena = .init(a), .display_path = undefined };
        errdefer self.arena.deinit();
        self.display_path = try self.arena.allocator().dupe(u8, path);
        return self;
    }
    pub fn destroy(self: *Instance, a: std.mem.Allocator) void {
        self.phase = .disposed;
        self.arena.deinit();
        a.destroy(self);
    }
    pub fn checkActive(self: *const Instance) error{Stale}!void {
        if (self.invalidated or self.phase == .disposed) return error.Stale;
    }
    pub fn checkRegistration(self: *const Instance, k: kinds.Kind) !void {
        try self.checkActive();
        try kinds.check(k);
        if (self.handlers.get(k).items.len >= 32) return error.ExtHandlerLimit;
    }
    pub fn on(self: *Instance, k: kinds.Kind, h: Handler) !void {
        try self.checkRegistration(k);
        self.handlers.getPtr(k).ensureUnusedCapacity(self.arena.allocator(), 1) catch |e| {
            try self.checkActive();
            return e;
        };
        // Backing allocation can synchronously invalidate this published
        // instance. Commit no handler or presence until that callback returns.
        try self.checkRegistration(k);
        self.handlers.getPtr(k).appendAssumeCapacity(h);
        self.present.getPtr(k).store(true, .release);
    }
};
