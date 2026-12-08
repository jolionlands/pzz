//! WezTerm pane numbers are scoped to a mux. Publish only a socket fingerprint
//! and pane number; the executable and socket always come from our environment.
const std = @import("std");
const builtin = @import("builtin");
const iog = @import("iog");
const env = @import("../env.zig");

pub const Target = struct {
    mux: [64]u8,
    pane: u32,
};

const Context = struct {
    socket: []const u8,
    pane: []const u8,
    gui: []const u8,

    fn current() ?Context {
        if (builtin.os.tag != .windows) return null;
        if (!std.ascii.eqlIgnoreCase(env.getenv("TERM_PROGRAM") orelse "", "WezTerm")) return null;
        // Nested muxes and SSH can inherit the outer terminal's variables.
        inline for (.{ "TMUX", "TMUX_PANE", "STY", "ZELLIJ", "ZELLIJ_SESSION_NAME", "SSH_TTY", "SSH_CONNECTION" }) |name| {
            if (env.getenv(name)) |value| if (value.len != 0) return null;
        }
        return .{
            .socket = env.getenv("WEZTERM_UNIX_SOCKET") orelse return null,
            .pane = env.getenv("WEZTERM_PANE") orelse return null,
            .gui = env.getenv("WEZTERM_EXECUTABLE") orelse return null,
        };
    }

    fn target(ctx: Context) ?Target {
        if (!localAbsolute(ctx.socket) or !localAbsolute(ctx.gui)) return null;
        // The launcher recorded by a CLI-spawned tab is the console binary.
        const name = std.fs.path.basenameWindows(ctx.gui);
        if (!std.ascii.eqlIgnoreCase(name, "wezterm-gui.exe") and !std.ascii.eqlIgnoreCase(name, "wezterm.exe")) return null;
        if (ctx.pane.len == 0) return null;
        for (ctx.pane) |ch| if (!std.ascii.isDigit(ch)) return null;
        const id = std.fmt.parseInt(u32, ctx.pane, 10) catch return null;
        var digest: [32]u8 = undefined;
        std.crypto.hash.sha2.Sha256.hash(ctx.socket, &digest, .{});
        return .{ .pane = id, .mux = std.fmt.bytesToHex(digest, .lower) };
    }

    fn matches(ctx: Context, owner: Target) bool {
        const local = ctx.target() orelse return false;
        // A different live session may share our pane through a shell job.
        // Selecting it would leave the user at the command center.
        return local.pane != owner.pane and std.mem.eql(u8, &local.mux, &owner.mux);
    }
};

fn localAbsolute(path: []const u8) bool {
    return std.fs.path.getWin32PathType(u8, path) == .drive_absolute;
}

pub fn capture() ?Target {
    return (Context.current() orelse return null).target();
}

extern "kernel32" fn WaitForSingleObject(std.os.windows.HANDLE, u32) callconv(.winapi) u32;

pub fn activate(alloc: std.mem.Allocator, owner: Target) bool {
    if (builtin.os.tag != .windows) return false;
    const ctx = Context.current() orelse return false;
    if (!ctx.matches(owner)) return false;
    const dir = std.fs.path.dirnameWindows(ctx.gui) orelse return false;
    const exe = std.fs.path.join(alloc, &.{ dir, "wezterm.exe" }) catch return false;
    defer alloc.free(exe);
    var buf: [10]u8 = undefined;
    const id = std.fmt.bufPrint(&buf, "{d}", .{owner.pane}) catch return false;
    const io = iog.get();
    var child = std.process.spawn(io, .{
        .argv = &.{ exe, "cli", "--no-auto-start", "activate-pane", "--pane-id", id },
        .stdin = .ignore,
        .stdout = .ignore,
        .stderr = .ignore,
        .create_no_window = true,
    }) catch return false;
    defer child.kill(io);
    if (WaitForSingleObject(child.id.?, 1000) != 0) return false;
    const term = child.wait(io) catch return false;
    return term.success();
}

test "WezTerm pane identification rejects other muxes, malformed IDs and unqualified hosts" {
    const ctx: Context = .{ .socket = "C:/user/socket0", .pane = "0", .gui = "C:/Program Files/WezTerm/wezterm-gui.exe" };
    var owner = ctx.target().?;
    try std.testing.expectEqual(@as(u32, 0), owner.pane);
    try std.testing.expect(!ctx.matches(owner));
    owner.pane = 82;
    try std.testing.expect(ctx.matches(owner));
    var other = ctx;
    other.gui = "C:/Program Files/WezTerm/wezterm.exe";
    try std.testing.expect(other.matches(owner));
    other.socket = "C:/user/socket1";
    try std.testing.expect(!other.matches(owner));
    inline for (.{ "", "-1", "+3", "42 ", "0xff", "4294967296" }) |bad| {
        other = ctx;
        other.pane = bad;
        try std.testing.expect(other.target() == null);
    }
    inline for (.{ "wezterm-gui.exe", "\\wezterm-gui.exe", "D:wezterm-gui.exe", "D:/some/other.exe", "\\\\host\\share\\wezterm-gui.exe" }) |bad| {
        other = ctx;
        other.gui = bad;
        try std.testing.expect(other.target() == null);
    }
    other = ctx;
    other.socket = "relative-socket";
    try std.testing.expect(other.target() == null);
}
