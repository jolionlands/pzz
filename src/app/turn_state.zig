//! Turn state a machine protocol run owns, moved out of `runRpc`
//! (`src/app/runtime.zig`) so a second protocol mode can build the same pieces
//! in the same order instead of copying `runRpc`'s prelude.
//!
//! `--mode rpc` and the future ACP agent mode both drive turns from a pipe
//! instead of from a terminal: the approval bind and the approval location the
//! turn's tool policy reads are built once per run, before the turn context,
//! and released after it. They lived in `runRpc`; they live here now, with no
//! change to how or when they are built and freed.
//!
//! Only these two pieces are here so far. The rest of the turn state (the
//! command cache, the turn context, the stdin reader and the turn worker) is
//! still in `runRpc` and moves in later steps.
const std = @import("std");
const core = @import("../core.zig");
const iog = @import("iog");

/// The approval bind of the run: the projects the policy trusts for this working
/// directory. The caller releases it with `core.policy.ApprovalBind.deinit`.
pub fn loadApprovalBindAlloc(alloc: std.mem.Allocator, home: ?[]const u8) !core.policy.ApprovalBind {
    var rp_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const rp_len = try iog.cwd().realPath(iog.get(), &rp_buf);
    const cwd = try alloc.dupe(u8, rp_buf[0..rp_len]);
    defer alloc.free(cwd);
    return core.policy.loadApprovalBind(alloc, cwd, home);
}

/// Release the `CmdCache.Loc` `runtime.getApprovalLocAlloc` returned.
pub fn freeApprovalLoc(alloc: std.mem.Allocator, loc: core.loop.CmdCache.Loc) void {
    switch (loc) {
        .cwd => |cwd| alloc.free(cwd),
        .repo_root => |root| alloc.free(root),
    }
}
