//! Symlink creation for tests that need a link on disk.
//!
//! Windows creates a symbolic link through `CreateSymbolicLink`, which fails
//! unless the caller holds SeCreateSymbolicLinkPrivilege or Developer Mode is
//! enabled: `ERROR_ACCESS_DENIED` (Zig's `error.AccessDenied`) or
//! `ERROR_PRIVILEGE_NOT_HELD` (Zig's `error.PermissionDenied`). A host that
//! cannot create a symlink cannot exercise the refusal the test is about, so
//! the test skips there instead of failing. Every other error - and the same
//! errors on every other OS, where they are a real failure - is returned
//! unchanged.
const std = @import("std");
const builtin = @import("builtin");
const iog = @import("iog");

/// `dir.symLink`, or `error.SkipZigTest` on a Windows host that may not create
/// symlinks.
pub fn create(dir: std.Io.Dir, target_path: []const u8, sym_link_path: []const u8, flags: std.Io.Dir.SymLinkFlags) !void {
    dir.symLink(iog.get(), target_path, sym_link_path, flags) catch |err| switch (err) {
        error.AccessDenied, error.PermissionDenied => {
            // No SeCreateSymbolicLinkPrivilege and no Developer Mode: the host
            // cannot make the link the test needs. On any other OS the error is
            // a genuine one and the test must report it.
            if (builtin.os.tag == .windows) return error.SkipZigTest;
            return err;
        },
        else => return err,
    };
}

/// `create` for a link to a file.
pub fn createFile(dir: std.Io.Dir, target_path: []const u8, sym_link_path: []const u8) !void {
    return create(dir, target_path, sym_link_path, .{});
}

/// `create` for a link to a directory.
pub fn createDir(dir: std.Io.Dir, target_path: []const u8, sym_link_path: []const u8) !void {
    return create(dir, target_path, sym_link_path, .{ .is_directory = true });
}
