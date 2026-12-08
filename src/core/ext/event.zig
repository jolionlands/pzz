//! Provider-independent event data: X0b adapts pi_wire.Fields at the request boundary.
const std = @import("std");
const io = @import("io.zig");
pub const Value = std.json.Value;
pub const Model = struct { provider: []const u8, id: []const u8 };
pub const BeforeRequest = struct { payload: *Value };
/// `keep` is JS undefined. Even false, null, zero and an empty object replace the payload.
pub const Result = union(enum) { keep, replace: Value };
pub const Ctx = struct {
    alloc: std.mem.Allocator,
    model: ?Model,
    ports: io.Ports,
    failure: ?[]const u8 = null,
    owned_failure: ?[]u8 = null,

    // Diagnostic slices are borrowed by the synchronous sink. A sink that
    // retains a diagnostic must copy it before returning.
    pub fn clearFailure(self: *Ctx) void {
        if (self.owned_failure) |message| self.alloc.free(message);
        self.owned_failure = null;
        self.failure = null;
    }

    pub fn fail(self: *Ctx, message: []const u8) error{ExtensionFailed} {
        // A handler may rethrow failure itself. Retain any owned diagnostic
        // until reporting ends, including when message aliases that storage.
        self.failure = message;
        return error.ExtensionFailed;
    }
    pub fn appendTrace(self: *Ctx, path: []const u8, line: []const u8) !void {
        if (try self.ports.appendTrace(self.alloc, path, line)) |message| {
            self.clearFailure();
            self.owned_failure = message;
            self.failure = message;
            return error.ExtensionFailed;
        }
    }
};

pub fn Ev(comptime k: @import("kinds.zig").Kind) type {
    @import("kinds.zig").require(k);
    return BeforeRequest;
}
pub fn Res(comptime k: @import("kinds.zig").Kind) type {
    @import("kinds.zig").require(k);
    return Result;
}
