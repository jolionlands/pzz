//! Mode-independent diagnostics. No I/O, colors, JS stack frames, or process exits here.
const std = @import("std");
const json = @import("value.zig");

pub const Mode = enum { print, json, tui, rpc };
pub const ExtError = struct { path: []const u8, event: []const u8, message: []const u8 };
pub const Sink = struct {
    ptr: ?*anyopaque = null,
    reportFn: *const fn (?*anyopaque, ExtError) anyerror!void = missing,
    fn missing(_: ?*anyopaque, _: ExtError) !void {
        return error.NoExtensionErrorSink;
    }
    pub fn report(self: Sink, e: ExtError) !void {
        try self.reportFn(self.ptr, e);
    }
};
pub const not_initialized = "Extension runtime not initialized. Action methods cannot be called during extension loading.";
pub const stale = "This extension ctx is stale after session replacement or reload. Do not use a captured pi or command ctx after ctx.newSession(), ctx.fork(), ctx.switchSession(), or ctx.reload(). For newSession, fork, and switchSession, move post-replacement work into withSession and use the ctx passed to withSession. For reload, do not use the old ctx after await ctx.reload().";
pub const role_mismatch = "message_end handlers must return a message with the same role";
pub const invalid_temperature = "PI_LAGUNA_TEMPERATURE must be a number between 0 and 2";

/// Print/JSON includes its stderr newline; TUI is one uncolored line; RPC is an object, not a line.
pub fn render(a: std.mem.Allocator, mode: Mode, e: ExtError) ![]u8 {
    return switch (mode) {
        .print, .json => std.fmt.allocPrint(a, "Extension error ({s}): {s}\n", .{ e.path, e.message }),
        .tui => std.fmt.allocPrint(a, "Extension \"{s}\" error: {s}", .{ e.path, e.message }),
        .rpc => blk: {
            var arena = std.heap.ArenaAllocator.init(a);
            defer arena.deinit();
            var obj: std.json.ObjectMap = .empty;
            const aa = arena.allocator();
            try obj.put(aa, "type", .{ .string = "extension_error" });
            try obj.put(aa, "extensionPath", .{ .string = e.path });
            try obj.put(aa, "event", .{ .string = e.event });
            try obj.put(aa, "error", .{ .string = e.message });
            break :blk json.stringify(a, .{ .object = obj });
        },
    };
}

pub const Phase = enum { startup, reload };
pub const LoadError = struct { path: []const u8, message: []const u8 };
pub const Report = struct {
    failures: []const LoadError,
    pub fn exitCode(self: Report, phase: Phase) u8 {
        return if (phase == .startup and self.failures.len != 0) 1 else 0;
    }
    pub fn render(self: Report, a: std.mem.Allocator, phase: Phase, app: []const u8) std.mem.Allocator.Error![]u8 {
        var out: std.Io.Writer.Allocating = .init(a);
        errdefer out.deinit();
        // Allocating's only WriteFailed cause is allocation failure, not external I/O.
        for (self.failures) |e| out.writer.print("Error: Failed to load extension \"{s}\": Failed to load extension: {s}\n", .{ e.path, e.message }) catch return error.OutOfMemory;
        if (phase == .startup and self.failures.len != 0) out.writer.print("Hint: Start without extensions using \"{s} -ne\".\n", .{app}) catch return error.OutOfMemory;
        return out.toOwnedSlice();
    }
};
