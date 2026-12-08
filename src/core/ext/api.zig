//! The deliberately small X0 factory API; no tool or session actions are advertised.
const inst = @import("inst.zig");
const kinds = @import("kinds.zig");
const errors = @import("err.zig");
const event = @import("event.zig");
pub const Ctx = event.Ctx;
pub const BeforeRequest = event.BeforeRequest;
pub const Result = event.Result;
pub const Model = event.Model;
pub const Ev = event.Ev;
pub const Res = event.Res;

/// Borrowed from one instance. Factory failure OR failed publication destroys
/// it and ends the borrow before Host.load returns; escaped copies must not be
/// used after either failure. Successfully published copies live until
/// Host.deinit; invalidation makes every method Stale while storage stays live.
/// Api mutation and Host.invalidate are owning-thread only, including yielded
/// backends. Host.invalidate refuses foreign threads with ExtWrongThread; its
/// active flag cannot race the registration commit. Allocation callbacks may
/// invalidate synchronously, so allocating methods revalidate on return.
/// An in-progress factory is not published: Host.invalidate expires only the
/// already-published instances, not that factory (see Host.load).
pub const Api = struct {
    instance: *inst.Instance,

    /// Defaults are initialized, state is arena-owned, and no state survives a fresh factory.
    pub fn state(self: *Api, comptime T: type) !*T {
        try self.instance.checkActive();
        const a = self.instance.arena.allocator();
        const ptr = a.create(T) catch |e| {
            try self.instance.checkActive();
            return e;
        };
        errdefer a.destroy(ptr);
        try self.instance.checkActive();
        ptr.* = .{};
        return ptr;
    }
    pub fn on(self: *Api, comptime kind: kinds.Kind, comptime T: type, st: *T, comptime handler: fn (*T, *Ev(kind), *Ctx) anyerror!Res(kind)) !void {
        comptime kinds.require(kind);
        const Wrap = struct {
            fn call(raw: *anyopaque, ev: *BeforeRequest, ctx: *Ctx) anyerror!Result {
                return handler(@ptrCast(@alignCast(raw)), ev, ctx);
            }
        };
        try self.instance.on(kind, .{ .state = st, .call = Wrap.call });
    }
    pub fn fail(self: *Api, message: []const u8) error{ Stale, ExtensionFailed } {
        self.instance.checkActive() catch |e| return e;
        self.instance.failure = message;
        return error.ExtensionFailed;
    }
    /// Central guard for future Actions. Kept explicit for E02/EH10, not a fake action API.
    pub fn action(self: *Api) !void {
        try self.instance.checkActive();
        return switch (self.instance.phase) {
            .loading => self.fail(errors.not_initialized),
            .bound => error.UnsupportedExtensionAction,
            .disposed => error.Stale,
        };
    }
};
