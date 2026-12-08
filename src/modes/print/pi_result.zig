//! Pi text print mode retains only the final assistant message (print-mode.js:110-125).
const std = @import("std");
const providers = @import("../../core/providers.zig");
const errors = @import("errors.zig");

pub const Result = struct {
    alloc: std.mem.Allocator,
    text: std.ArrayList(u8) = .empty,
    error_text: ?[]u8 = null,
    reason: ?providers.StopReason = null,

    pub fn init(alloc: std.mem.Allocator) Result { return .{ .alloc = alloc }; }
    pub fn deinit(self: *Result) void {
        self.text.deinit(self.alloc);
        if (self.error_text) |text| self.alloc.free(text);
    }
    pub fn push(self: *Result, ev: providers.Event) !void {
        switch (ev) {
            .text => |text| {
                if (text.len == 0) return;
                if (self.reason != null) self.reset(); // a new assistant message/retry
                if (text.len > 32 * 1024 * 1024 - self.text.items.len) return error.TooLarge;
                try self.text.appendSlice(self.alloc, text);
            },
            .err => |text| {
                if (text.len > 1024 * 1024) return error.TooLarge;
                const owned = try self.alloc.dupe(u8, text);
                if (self.error_text) |old| self.alloc.free(old);
                self.error_text = owned;
            },
            .stop => |stop| {
                if (stop.reason == .tool) self.reset();
                self.reason = stop.reason;
            },
            else => {},
        }
    }
    /// Pi removed the failed or truncated response from agent state; print mode reads state.
    pub fn drop(self: *Result) void {
        self.reset();
    }
    fn reset(self: *Result) void {
        self.text.clearRetainingCapacity();
        if (self.error_text) |text| self.alloc.free(text);
        self.error_text = null;
        self.reason = null;
    }
    pub fn finish(self: *Result, out: *std.Io.Writer) !void {
        // Pi v1.4.0 `modes/print-mode.js:119-128` writes the text of the last assistant message
        // first and checks the stop reason afterwards, so a truncated response prints what it did
        // produce and then the warning. A response Pi removed from agent state (error, abort,
        // overflow) has nothing to print.
        if (!self.truncated()) if (self.failure() != null) return;
        if (self.text.items.len != 0) {
            try out.writeAll(self.text.items);
            try out.writeByte('\n');
        }
    }

    /// The last assistant message stopped at the model's output token limit (`max_out` is pz's
    /// name for Pi's `stopReason === "length"`).
    pub fn truncated(self: *const Result) bool {
        const reason = self.reason orelse return false;
        return reason == .max_out;
    }
    pub fn failure(self: Result) ?errors.Exit {
        const reason = self.reason orelse return null;
        var exit = errors.mapProfileResult(.{ .stop = reason }, true) orelse return null;
        if (self.error_text) |text| if (text.len != 0) { exit.msg = text; };
        return exit;
    }
};

test "c05b Pi print withholds partial error abort text and uses raw error or fallback" {
    const a = std.testing.allocator;
    for ([_]providers.StopReason{ .err, .canceled }) |reason| {
        var result = Result.init(a);
        defer result.deinit();
        try result.push(.{ .text = "partial" });
        try result.push(.{ .err = "raw error" });
        try result.push(.{ .stop = .{ .reason = reason } });
        var out: std.Io.Writer.Allocating = .init(a);
        defer out.deinit();
        try result.finish(&out.writer);
        try std.testing.expectEqualStrings("", out.written());
        const exit = result.failure() orelse return error.TestUnexpectedResult;
        try std.testing.expectEqual(@as(u8, 1), exit.code);
        try std.testing.expectEqualStrings("raw error", exit.msg);
        try result.push(.{ .err = "" });
        try std.testing.expectEqualStrings(if (reason == .err) "Request error" else "Request aborted", result.failure().?.msg);
    }
}

test "pi 1.4.0 print: truncated text is printed, then the run exits 1 with the token-limit warning" {
    // Pi v1.4.0 `dist/modes/print-mode.js:119-128`: the content of the last assistant message is
    // written first, and a `length` stop then prints
    // "Response was truncated: the model reached its output token limit." and sets exitCode = 1.
    // Tool-turn prose is not the last message, so it is still discarded.
    const a = std.testing.allocator;
    var result = Result.init(a);
    defer result.deinit();
    try result.push(.{ .text = "intermediate tool prose" });
    try result.push(.{ .stop = .{ .reason = .tool } });
    try result.push(.{ .text = "final " });
    try result.push(.{ .text = "partial" });
    try result.push(.{ .stop = .{ .reason = .max_out } });
    try std.testing.expect(result.truncated());
    var out: std.Io.Writer.Allocating = .init(a);
    defer out.deinit();
    try result.finish(&out.writer);
    try std.testing.expectEqualStrings("final partial\n", out.written());
    const exit = result.failure() orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(u8, 1), exit.code);
    try std.testing.expectEqualStrings("Response was truncated: the model reached its output token limit.", exit.msg);
}

test "c06 Pi print shows nothing for a response Pi removed from agent state (overflow with nothing to compact)" {
    const a = std.testing.allocator;
    var result = Result.init(a);
    defer result.deinit();
    try result.push(.{ .err = "400: {\"message\":\"context_length_exceeded\"}" });
    try result.push(.{ .stop = .{ .reason = .err } });
    try std.testing.expect(result.failure() != null);
    result.drop();
    var out: std.Io.Writer.Allocating = .init(a);
    defer out.deinit();
    try result.finish(&out.writer);
    try std.testing.expectEqualStrings("", out.written());
    try std.testing.expect(result.failure() == null);
}
