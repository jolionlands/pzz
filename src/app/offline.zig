//! Offline mode (`--offline`, `PI_OFFLINE`, `PZ_OFFLINE`): no network except the
//! model endpoint. The runtime asks this file what to refuse. Bash is not on the
//! list: a shell command can open a connection of its own, and offline mode does
//! not contain it. The help text says so.
const std = @import("std");
const core = @import("../core.zig");

/// A command or built-in tool that offline mode turns off.
pub const Off = enum { upgrade, login, share, web };

/// The line that explains a refusal, without a trailing newline.
pub fn refusal(what: Off) []const u8 {
    return switch (what) {
        .upgrade => "offline: /upgrade is off; it downloads a release",
        .login => "offline: /login is off; sign-in contacts the auth server",
        .share => "offline: /share is off; it uploads the transcript as a gist",
        .web => "offline: the web tool is off; it opens its own connection",
    };
}

/// The builtin tool mask a run may use. Offline, only the web tool is removed
/// from it; plugin tools that open connections are removed separately, in
/// `plugin_enable.zig`.
pub fn toolMask(mask: u16, offline: bool) u16 {
    return if (offline) mask & ~core.tools.builtin.mask_web else mask;
}

test "offline removes the web tool and keeps the others" {
    const tools = core.tools.builtin;
    const offline_mask = toolMask(tools.mask_all, true);
    try std.testing.expectEqual(@as(u16, 0), offline_mask & tools.mask_web);
    try std.testing.expect((offline_mask & tools.mask_bash) != 0);
    try std.testing.expect((offline_mask & tools.mask_read) != 0);
    try std.testing.expectEqual(tools.mask_all, toolMask(tools.mask_all, false));
}
