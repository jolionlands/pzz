//! Owned account status for the root-owned /google-account wrapper.
const std = @import("std");
const plugin = @import("../plugin.zig");
const browser = @import("web_access_browser_session.zig");
const gemini = @import("web_access_gemini_web.zig");
const args = @import("../pi_args.zig");
const Allocator = std.mem.Allocator;
pub const Status = struct {
    cookie_result: browser.Result,
    email: ?[]u8 = null,
    /// The allocator must be the allocator passed to inspect through Ctx.
    pub fn deinit(self: *Status, alloc: Allocator) void {
        if (self.email) |email| alloc.free(email);
        self.cookie_result.deinit();
        self.* = undefined;
    }
    /// Both output buffers are independent of this status and its cookie arena.
    pub fn outcome(self: *const Status, alloc: Allocator, config_path: []const u8) anyerror!plugin.Outcome {
        return self.outcomeInner(alloc, config_path) catch |err| switch (err) {
            error.WriteFailed => return error.OutOfMemory,
            else => return err,
        };
    }
    fn outcomeInner(self: *const Status, alloc: Allocator, config_path: []const u8) !plugin.Outcome {
        var arena = std.heap.ArenaAllocator.init(alloc);
        defer arena.deinit();
        const memory = arena.allocator();
        var text: std.Io.Writer.Allocating = .init(memory);
        var details: std.Io.Writer.Allocating = .init(memory);
        switch (self.cookie_result.status) {
            .disabled => {
                try text.writer.print("Gemini Web browser cookie access is disabled. Set allowBrowserCookies: true in {s} to enable it.", .{config_path});
                try details.writer.writeAll("{\"available\":false,\"cookieAccessAllowed\":false}");
            },
            .available => {
                if (self.email) |email| try text.writer.print("Active Google account: {s}", .{email}) else try text.writer.writeAll("Gemini Web is available, but the active Google account could not be determined.");
                try details.writer.writeAll("{\"available\":true,\"email\":");
                if (self.email) |email| try args.writeJsonString(&details.writer, email) else try details.writer.writeAll("null");
                try details.writer.writeByte('}');
            },
            .unavailable, .invalid_config => {
                if (self.cookie_result.diagnostic) |diagnostic| {
                    if (self.cookie_result.status == .invalid_config) {
                        try text.writer.writeAll(diagnostic.message);
                    } else {
                        try text.writer.print("Gemini Web is unavailable: {s}", .{diagnostic.message});
                        if (diagnostic.attempts.len != 0) {
                            try text.writer.writeAll(" Attempted browser profiles: ");
                            for (diagnostic.attempts, 0..) |attempt, index| {
                                if (index != 0) try text.writer.writeAll(", ");
                                try text.writer.print("{s}/{s} ({s})", .{ attempt.browser, attempt.profile, attempt.status });
                            }
                            try text.writer.writeByte('.');
                        }
                    }
                } else {
                    try text.writer.writeAll("Gemini Web is unavailable. Sign into gemini.google.com in a supported Chromium-based browser.");
                }
                try details.writer.writeAll("{\"available\":false,\"cookieAccessAllowed\":true");
                if (self.cookie_result.diagnostic) |diagnostic| {
                    try details.writer.writeAll(",\"diagnostic\":");
                    try args.writeJsonString(&details.writer, diagnostic.message);
                    try details.writer.writeAll(",\"cookieDiagnostic\":{\"message\":");
                    try args.writeJsonString(&details.writer, diagnostic.message);
                    try details.writer.writeAll(",\"attempts\":[");
                    for (diagnostic.attempts, 0..) |attempt, index| {
                        if (index != 0) try details.writer.writeByte(',');
                        try details.writer.writeAll("{\"browser\":");
                        try args.writeJsonString(&details.writer, attempt.browser);
                        try details.writer.writeAll(",\"profile\":");
                        try args.writeJsonString(&details.writer, attempt.profile);
                        try details.writer.writeAll(",\"status\":");
                        try args.writeJsonString(&details.writer, attempt.status);
                        try details.writer.writeByte('}');
                    }
                    try details.writer.writeAll("]}");
                }
                try details.writer.writeByte('}');
            },
        }
        const owned_text = try alloc.dupe(u8, text.written());
        errdefer alloc.free(owned_text);
        const owned_details = try alloc.dupe(u8, details.written());
        return .{ .text = owned_text, .details_json = owned_details, .is_err = self.cookie_result.status == .invalid_config };
    }
};
pub fn inspect(ctx: *const plugin.Ctx, settings: ?*const std.json.Value) anyerror!Status {
    var state = try browser.readGoogle(ctx, settings);
    errdefer state.deinit();
    const email = if (state.status == .available) try gemini.activeEmail(ctx, state.cookies) else null;
    return .{ .cookie_result = state, .email = email };
}
