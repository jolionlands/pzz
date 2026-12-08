//! The pinned ripgrep and fd the Slice C tests run for real.
//!
//! Both binaries are TEST-ONLY: production looks in `<profile>/bin` and the PATH
//! and never at `C:/tmp/pzwf/tools/pinned-x64`. A test host either carries the
//! exact pinned pair (`pi_search_reference_win32.json` pins each one's sha256) or
//! it cannot run these tests at all, so a missing binary is an environment gap,
//! not a pz defect: the test skips and one line on stderr names the path that was
//! looked for. A binary that is present but wrong is still a failure - that is
//! the caller's hash comparison.
const std = @import("std");
const iog = @import("iog");

const Allocator = std.mem.Allocator;

/// Where the pinned pair lives when `PZ_PI_TOOLS_PINNED` is unset.
pub const default_dir = "C:/tmp/pzwf/tools/pinned-x64";

/// The directory holding the pinned pair: `PZ_PI_TOOLS_PINNED` when set,
/// `default_dir` otherwise. Owned by the caller's allocator.
pub fn dir(a: Allocator) ![]u8 {
    var env = try iog.environMap(a);
    defer env.deinit();
    if (env.get("PZ_PI_TOOLS_PINNED")) |configured| return try a.dupe(u8, configured);
    return try a.dupe(u8, default_dir);
}

/// `<dir>/<name>.exe`: the file the pinned tests spawn. Owned by the caller's
/// allocator.
pub fn path(a: Allocator, pinned_dir: []const u8, name: []const u8) ![]u8 {
    return std.fmt.allocPrint(a, "{s}/{s}.exe", .{ pinned_dir, name });
}

/// `path(a, pinned_dir, name)` after proving the file is there.
///
/// A host that does not have the pinned binary cannot run the test: one line
/// names the path and the test skips. Only "not there" skips - `FileNotFound`,
/// or a directory carrying the binary's name instead of the binary. Any other
/// error (a file that exists but cannot be read) is returned, so it fails the
/// test as the broken environment it is.
pub fn require(a: Allocator, pinned_dir: []const u8, name: []const u8) ![]u8 {
    const file_path = try path(a, pinned_dir, name);
    const stat = iog.statFile(iog.cwd(), file_path) catch |err| switch (err) {
        error.FileNotFound => {
            std.debug.print("pinned {s} missing at {s}; skipping\n", .{ name, file_path });
            return error.SkipZigTest;
        },
        else => return err,
    };
    if (stat.kind == .directory) {
        std.debug.print("pinned {s} missing at {s}: a directory is not the binary; skipping\n", .{ name, file_path });
        return error.SkipZigTest;
    }
    return file_path;
}
