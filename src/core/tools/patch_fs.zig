//! Guarded real filesystem for apply_patch. Windows is the supported mutation
//! target; other platforms fail closed until equivalent handle guarantees exist.
const builtin = @import("builtin");
const std = @import("std");
const iog = @import("iog");
const tools = @import("../tools.zig");
const policy_mod = @import("../policy.zig");
const patch = @import("apply_patch.zig");
const guard = @import("path_guard.zig");
const win = if (builtin.os.tag == .windows) @import("path_guard_win.zig") else struct {};

pub const Adapter = struct {
    alloc: std.mem.Allocator,
    policy: ?*const policy_mod.Resolved,
    cancel: ?*tools.CancelSrc,
    root: ?std.Io.Dir,
    root_path: []u8,
    cleanup_failure: ?CleanupFailure = null,

    const path_capacity = 4 * 4096;

    /// Fixed storage is owned by Adapter: cleanup errors remain reportable even
    /// when allocation failure caused the operation to abort.
    pub const CleanupFailure = struct {
        cause: anyerror,
        cleanup_error: anyerror,
        path_buf: [path_capacity]u8,
        path_len: usize,

        pub fn path(self: *const CleanupFailure) []const u8 {
            return self.path_buf[0..self.path_len];
        }
    };

    pub const Options = struct {
        alloc: std.mem.Allocator,
        policy: ?*const policy_mod.Resolved = null,
        cancel: ?*tools.CancelSrc = null,
    };

    pub fn init(opts: Options) !Adapter {
        if (builtin.os.tag != .windows) return .{
            .alloc = opts.alloc,
            .policy = opts.policy,
            .cancel = opts.cancel,
            .root = null,
            .root_path = try opts.alloc.dupe(u8, ""),
        };
        const root = try win.pinCwd();
        errdefer root.close(iog.get());
        const path = try win.pathAlloc(opts.alloc, root.handle);
        return .{ .alloc = opts.alloc, .policy = opts.policy, .cancel = opts.cancel, .root = root, .root_path = path };
    }

    pub fn deinit(self: *Adapter) void {
        if (self.root) |root| root.close(iog.get());
        self.alloc.free(self.root_path);
        self.* = undefined;
    }

    pub fn validate(self: *Adapter, path: []const u8, _: patch.Action) !void {
        if (builtin.os.tag != .windows) return error.UnsupportedPlatform;
        var prepared = try self.prepare(path, true);
        defer prepared.deinit();
    }

    pub fn samePath(self: *Adapter, source: []const u8, destination: []const u8) !bool {
        if (builtin.os.tag != .windows) return error.UnsupportedPlatform;
        var from = try self.prepare(source, false);
        defer from.deinit();
        var to = try self.prepare(destination, false);
        defer to.deinit();
        const a = try from.walk.canonicalAlloc();
        defer self.alloc.free(a);
        const b = try to.walk.canonicalAlloc();
        defer self.alloc.free(b);
        const folded_a = try win.foldPathAlloc(self.alloc, a);
        defer self.alloc.free(folded_a);
        const folded_b = try win.foldPathAlloc(self.alloc, b);
        defer self.alloc.free(folded_b);
        return std.mem.eql(u8, folded_a, folded_b);
    }

    pub fn read(self: *Adapter, alloc: std.mem.Allocator, path: []const u8) ![]u8 {
        if (builtin.os.tag != .windows) return error.UnsupportedPlatform;
        var prepared = try self.prepare(path, true);
        defer prepared.deinit();
        const file = try prepared.walk.readFile();
        defer file.close(iog.get());
        try prepared.walk.recheck();
        try win.checkFile(self.root.?.handle, file);
        const text = try iog.readFileAllocHandle(alloc, file, std.math.maxInt(usize));
        errdefer alloc.free(text);
        try self.checkCancelled();
        return text;
    }

    pub fn create(self: *Adapter, path: []const u8, text: []const u8) !void {
        if (builtin.os.tag != .windows) return error.UnsupportedPlatform;
        return self.write(path, text, false);
    }

    pub fn replace(self: *Adapter, path: []const u8, text: []const u8) !void {
        if (builtin.os.tag != .windows) return error.UnsupportedPlatform;
        return self.write(path, text, true);
    }

    pub fn remove(self: *Adapter, path: []const u8) !void {
        if (builtin.os.tag != .windows) return error.UnsupportedPlatform;
        self.cleanup_failure = null;
        var prepared = try self.prepare(path, true);
        defer prepared.deinit();
        const file = try prepared.walk.deleteFile();
        defer file.close(iog.get());
        const absolute = try win.pathAlloc(self.alloc, file.handle);
        defer self.alloc.free(absolute);
        try self.checkPolicy(absolute);
        try guard.afterOpen(.{ .handle = prepared.walk.parent() }, prepared.rel);
        try prepared.walk.recheck();
        try win.checkFile(self.root.?.handle, file);
        try self.checkCancelled();
        try win.unlinkHandle(file.handle);
        // Close is infallible at this boundary. Never turn a successful unlink
        // into a failed call because of later diagnostics or cancellation.
    }

    pub fn checkCancelled(self: *Adapter) !void {
        if (self.cancel) |cancel| if (cancel.isCanceled()) return error.Cancelled;
    }

    const Prepared = if (builtin.os.tag == .windows) struct {
        alloc: std.mem.Allocator,
        rel: []u8,
        walk: win.PinnedPath,

        fn deinit(self: *@This()) void {
            self.walk.deinit();
            self.alloc.free(self.rel);
            self.* = undefined;
        }
    } else struct {};

    fn prepare(self: *Adapter, path: []const u8, authorize: bool) !Prepared {
        if (builtin.os.tag != .windows) return error.UnsupportedPlatform;
        try self.checkCancelled();
        const rel = try win.normalizeAlloc(self.alloc, self.root_path, path);
        errdefer self.alloc.free(rel);
        // Reserve enough fixed diagnostic space for a temporary sibling too.
        if (rel.len + 80 > path_capacity) return error.NameTooLong;
        var walk = try win.PinnedPath.init(self.alloc, self.root.?.handle, rel);
        errdefer walk.deinit();
        try walk.recheck();
        const absolute = try walk.canonicalAlloc();
        defer self.alloc.free(absolute);
        if (authorize) try self.checkPolicy(absolute);
        try self.checkCancelled();
        return .{ .alloc = self.alloc, .rel = rel, .walk = walk };
    }

    fn checkCurrentPolicy(self: *Adapter, prepared: *const Prepared) !void {
        const absolute = try prepared.walk.canonicalAlloc();
        defer self.alloc.free(absolute);
        try self.checkPolicy(absolute);
    }

    fn checkPolicy(self: *Adapter, absolute: []const u8) !void {
        const resolved = self.policy orelse return;
        if (!resolved.has_files) return;
        const relative = try win.relativeAlloc(self.alloc, self.root_path, absolute);
        defer self.alloc.free(relative);
        const rel = try win.foldPathAlloc(self.alloc, relative);
        defer self.alloc.free(rel);
        const abs = try win.foldPathAlloc(self.alloc, absolute);
        defer self.alloc.free(abs);
        // Protected paths precede every user rule, including case aliases.
        for (policy_mod.protected) |pattern| {
            const folded = try win.foldPathAlloc(self.alloc, pattern);
            defer self.alloc.free(folded);
            if (policy_mod.matchPath(folded, rel) or policy_mod.matchPath(folded, abs)) return error.PolicyDenied;
        }
        // Preserve the policy engine's first-match order. One rule is compared
        // to both canonical aliases before considering the next rule.
        for (resolved.doc.rules) |rule| {
            if (rule.tool) |tool| if (!std.mem.eql(u8, tool, "apply_patch")) continue;
            if (rule.kind) |kind| if (!std.mem.eql(u8, kind, "apply_patch")) continue;
            const folded = try win.foldPathAlloc(self.alloc, rule.pattern);
            defer self.alloc.free(folded);
            const alias = if (policy_mod.matchPath(folded, rel)) rel else if (policy_mod.matchPath(folded, abs)) abs else continue;
            const normalized: policy_mod.Rule = .{ .pattern = folded, .effect = rule.effect, .tool = rule.tool, .kind = rule.kind };
            if (policy_mod.evaluateKind(&.{normalized}, alias, "apply_patch", "apply_patch") == .allow) return;
            return error.PolicyDenied;
        }
        return error.PolicyDenied;
    }

    fn write(self: *Adapter, path: []const u8, text: []const u8, replace_existing: bool) !void {
        self.cleanup_failure = null;
        var prepared = try self.prepare(path, true);
        defer prepared.deinit();
        var old: ?std.Io.File = if (replace_existing) try prepared.walk.openLeaf(win.read_control) else null;
        defer if (old) |file| file.close(iog.get());
        var protection: ?win.FileProtection = if (old) |file| try win.FileProtection.capture(file.handle) else null;
        defer if (protection) |*value| value.deinit();
        var nonce: [16]u8 = undefined;
        try iog.get().randomSecure(&nonce);
        const hex = std.fmt.bytesToHex(nonce, .lower);
        var name_buf: [64]u8 = undefined;
        const stage_name = try std.fmt.bufPrint(&name_buf, ".pz-patch-{s}.tmp", .{hex});
        const parent_rel = std.fs.path.dirname(prepared.rel) orelse "";
        const stage_rel = if (parent_rel.len == 0) try self.alloc.dupe(u8, stage_name) else try std.fmt.allocPrint(self.alloc, "{s}/{s}", .{ parent_rel, stage_name });
        defer self.alloc.free(stage_rel);
        var staged: ?std.Io.File = null;
        self.writePrepared(&prepared, text, replace_existing, stage_name, &old, if (protection) |*value| value else null, &staged) catch |err| {
            return self.rollback(&prepared, staged, stage_rel, err);
        };
        // Publication succeeded. Only infallible handle closes and memory
        // release follow, so the engine can report this completed effect.
        staged.?.close(iog.get());
    }

    fn writePrepared(self: *Adapter, prepared: *Prepared, text: []const u8, replace_existing: bool, stage_name: []const u8, old: *?std.Io.File, protection: ?*const win.FileProtection, staged: *?std.Io.File) !void {
        while (!prepared.walk.complete()) {
            try prepared.walk.recheck();
            try self.checkCurrentPolicy(prepared);
            try self.checkCancelled();
            try prepared.walk.extend();
        }
        try prepared.walk.recheck();
        try self.checkCurrentPolicy(prepared);
        try self.checkCancelled();
        staged.* = try prepared.walk.stage(stage_name);
        try win.checkFile(self.root.?.handle, staged.*.?);
        // The stage denies all sharing from creation. Restore and verify the
        // target's protection before writing any replacement content to it.
        if (protection) |value| try value.apply(staged.*.?);
        var offset: usize = 0;
        while (offset < text.len) {
            try self.checkCancelled();
            const end = @min(text.len, offset + 64 * 1024);
            try staged.*.?.writeStreamingAll(iog.get(), text[offset..end]);
            offset = end;
        }
        try staged.*.?.sync(iog.get());
        try prepared.walk.recheck();
        try self.checkCurrentPolicy(prepared);
        if (old.*) |file| {
            file.close(iog.get());
            old.* = null;
            const latest = try prepared.walk.openLeaf(win.read_control);
            defer latest.close(iog.get());
            try protection.?.verify(latest.handle);
        }
        // The security promise is confinement to this pinned parent namespace.
        // Closing only the leaf permits atomic replacement on Windows. A final
        // instant concurrent same-name edit can conflict; rename replaces that
        // entry itself and never follows a raced link to its outside target.
        try guard.afterOpen(.{ .handle = prepared.walk.parent() }, prepared.rel);
        try self.checkCancelled();
        try prepared.walk.publish(staged.*.?, replace_existing);
    }

    fn rollback(self: *Adapter, prepared: *Prepared, staged: ?std.Io.File, stage_rel: []const u8, cause: anyerror) anyerror {
        if (staged) |file| {
            win.unlinkHandle(file.handle) catch |err| self.recordCleanup(stage_rel, cause, err);
            file.close(iog.get());
        }
        if (prepared.walk.rollback()) |failure| self.recordCleanup(prepared.walk.parentPrefix(failure.index), cause, failure.err);
        return if (self.cleanup_failure != null) error.IncompleteCleanup else cause;
    }

    fn recordCleanup(self: *Adapter, path: []const u8, cause: anyerror, cleanup_error: anyerror) void {
        if (self.cleanup_failure != null) return;
        std.debug.assert(path.len <= path_capacity);
        self.cleanup_failure = .{ .cause = cause, .cleanup_error = cleanup_error, .path_buf = undefined, .path_len = path.len };
        @memcpy(self.cleanup_failure.?.path_buf[0..path.len], path);
    }
};

fn expectContents(dir: std.Io.Dir, path: []const u8, text: []const u8) !void {
    const got = try dir.readFileAlloc(iog.get(), path, std.testing.allocator, .limited(1024));
    defer std.testing.allocator.free(got);
    try std.testing.expectEqualStrings(text, got);
}

test "patch_fs publishes complete files exclusively and replaces atomically" {
    if (builtin.os.tag != .windows) return error.SkipZigTest;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var cwd = try guard.CwdGuard.enter(tmp.dir);
    defer cwd.deinit();
    var fs = try Adapter.init(.{ .alloc = std.testing.allocator });
    defer fs.deinit();

    try fs.create("new/deep/file.txt", "created\n");
    const got = try fs.read(std.testing.allocator, "./new/deep/file.txt");
    defer std.testing.allocator.free(got);
    try std.testing.expectEqualStrings("created\n", got);
    try fs.replace("new/deep/file.txt", "replacement\n");
    try expectContents(tmp.dir, "new/deep/file.txt", "replacement\n");
    try fs.remove("new/deep/file.txt");
    try std.testing.expectError(error.FileNotFound, tmp.dir.openFile(iog.get(), "new/deep/file.txt", .{}));
}

test "patch_fs refuses an existing add destination and preserves its bytes" {
    if (builtin.os.tag != .windows) return error.SkipZigTest;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(iog.get(), .{ .sub_path = "kept.txt", .data = "keep\n" });
    var cwd = try guard.CwdGuard.enter(tmp.dir);
    defer cwd.deinit();
    var fs = try Adapter.init(.{ .alloc = std.testing.allocator });
    defer fs.deinit();

    try std.testing.expectError(error.PathAlreadyExists, fs.create("kept.txt", "overwrite\n"));
    try expectContents(tmp.dir, "kept.txt", "keep\n");
}

test "patch_fs rejects traversal devices alternate streams and ambiguous names before effects" {
    if (builtin.os.tag != .windows) return error.SkipZigTest;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var cwd = try guard.CwdGuard.enter(tmp.dir);
    defer cwd.deinit();
    var fs = try Adapter.init(.{ .alloc = std.testing.allocator });
    defer fs.deinit();

    for ([_][]const u8{ "../outside.txt", "sub/../../outside.txt", "..\\outside.txt", "C:stream", "file.txt:stream", "NUL", "file. ", "file.", "\\rooted", "\\\\server\\share\\file" }) |path| {
        try std.testing.expectError(error.AccessDenied, fs.validate(path, .create));
        try std.testing.expectError(error.AccessDenied, fs.create(path, "no\n"));
    }
}

test "patch_fs preflights a denied late destination before creating any parents" {
    if (builtin.os.tag != .windows) return error.SkipZigTest;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var cwd = try guard.CwdGuard.enter(tmp.dir);
    defer cwd.deinit();
    const resolved: policy_mod.Resolved = .{
        .doc = .{ .rules = &.{
            .{ .pattern = "**blocked/**", .effect = .deny, .tool = "apply_patch", .kind = "apply_patch" },
            .{ .pattern = "**", .effect = .allow },
        } },
        .hash_hex = @splat('0'),
        .has_files = true,
        .locked = false,
    };
    var fs = try Adapter.init(.{ .alloc = std.testing.allocator, .policy = &resolved });
    defer fs.deinit();
    var diagnostic = patch.Diagnostic.init(std.testing.allocator);
    defer diagnostic.deinit();
    var parsed = try patch.parse(std.testing.allocator, "*** Begin Patch\n*** Add File: first/deep/one.txt\n+first\n*** Add File: blocked/two.txt\n+second\n*** End Patch", &diagnostic);
    defer parsed.deinit();

    try std.testing.expectError(error.PolicyDenied, patch.execute(&fs, std.testing.allocator, &parsed, &diagnostic));
    try std.testing.expectError(error.FileNotFound, tmp.dir.openDir(iog.get(), "first", .{}));
    try std.testing.expectError(error.FileNotFound, tmp.dir.openDir(iog.get(), "blocked", .{}));
}

test "patch_fs preaborted cancellation precedes directory and file creation" {
    if (builtin.os.tag != .windows) return error.SkipZigTest;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var cwd = try guard.CwdGuard.enter(tmp.dir);
    defer cwd.deinit();
    const Cancel = struct {
        cancel_src: tools.CancelSrc = .{ .vt = &tools.CancelSrc.Bind(@This(), @This().isCanceled).vt },
        fn isCanceled(_: *@This()) bool {
            return true;
        }
    };
    var cancel: Cancel = .{};
    var fs = try Adapter.init(.{ .alloc = std.testing.allocator, .cancel = &cancel.cancel_src });
    defer fs.deinit();

    try std.testing.expectError(error.Cancelled, fs.create("cancelled/deep/file.txt", "no\n"));
    try std.testing.expectError(error.FileNotFound, tmp.dir.openDir(iog.get(), "cancelled", .{}));
}

test "patch_fs unsupported platforms refuse mutation before mkdir" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var cwd = try guard.CwdGuard.enter(tmp.dir);
    defer cwd.deinit();
    var fs = try Adapter.init(.{ .alloc = std.testing.allocator });
    defer fs.deinit();

    try std.testing.expectError(error.UnsupportedPlatform, fs.create("unsupported/file.txt", "no\n"));
    try std.testing.expectError(error.UnsupportedPlatform, fs.replace("missing.txt", "no\n"));
    try std.testing.expectError(error.UnsupportedPlatform, fs.remove("missing.txt"));
    try std.testing.expectError(error.FileNotFound, tmp.dir.openDir(iog.get(), "unsupported", .{}));
}

test "patch_fs normalized relative absolute and Unicode case aliases share policy" {
    if (builtin.os.tag != .windows) return error.SkipZigTest;
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(iog.get(), .{ .sub_path = "\u{00e4}Secret.txt", .data = "keep\n" });
    var cwd = try guard.CwdGuard.enter(tmp.dir);
    defer cwd.deinit();
    const root = try iog.realpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(root);
    const absolute = try std.fmt.allocPrint(alloc, "{s}\\\u{00c4}SECRET.TXT", .{root});
    defer alloc.free(absolute);
    const resolved: policy_mod.Resolved = .{
        .doc = .{ .rules = &.{
            .{ .pattern = "\u{00c4}Secret.txt", .effect = .deny },
            .{ .pattern = "**", .effect = .allow },
        } },
        .hash_hex = @splat('0'),
        .has_files = true,
        .locked = false,
    };
    var fs = try Adapter.init(.{ .alloc = alloc, .policy = &resolved });
    defer fs.deinit();
    try std.testing.expect(try fs.samePath("./\u{00e4}secret.txt", absolute));
    for ([_][]const u8{ "./\u{00e4}secret.txt", ".\\\u{00c4}SECRET.TXT", absolute }) |path| {
        try std.testing.expectError(error.PolicyDenied, fs.validate(path, .write));
        try std.testing.expectError(error.PolicyDenied, fs.replace(path, "no\n"));
    }
    try expectContents(tmp.dir, "\u{00e4}Secret.txt", "keep\n");
}

test "patch_fs absolute deny and ordered relative allow use the same path namespace" {
    if (builtin.os.tag != .windows) return error.SkipZigTest;
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var cwd = try guard.CwdGuard.enter(tmp.dir);
    defer cwd.deinit();
    const root = try iog.realpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(root);
    const absolute = try std.fmt.allocPrint(alloc, "{s}/denied.txt", .{root});
    defer alloc.free(absolute);
    var rules = [_]policy_mod.Rule{
        .{ .pattern = absolute, .effect = .deny },
        .{ .pattern = "**", .effect = .allow },
    };
    var resolved: policy_mod.Resolved = .{ .doc = .{ .rules = &rules }, .hash_hex = @splat('0'), .has_files = true, .locked = false };
    var fs = try Adapter.init(.{ .alloc = alloc, .policy = &resolved });
    defer fs.deinit();
    try std.testing.expectError(error.PolicyDenied, fs.create("./denied.txt", "no\n"));
    rules = .{ .{ .pattern = "allowed.txt", .effect = .allow }, .{ .pattern = "**", .effect = .deny } };
    try fs.create("allowed.txt", "yes\n");
    try expectContents(tmp.dir, "allowed.txt", "yes\n");
}

test "patch_fs junction and hardlink paths are refused for all mutations" {
    if (builtin.os.tag != .windows) return error.SkipZigTest;
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(iog.get(), "outside");
    try tmp.dir.createDirPath(iog.get(), "jail");
    try tmp.dir.writeFile(iog.get(), .{ .sub_path = "outside/target.txt", .data = "outside\n" });
    const outside = try iog.realpathAlloc(alloc, tmp.dir, "outside");
    defer alloc.free(outside);
    try win.makeJunction(alloc, tmp.dir, "jail/junction", outside);
    try win.makeHardLink(alloc, tmp.dir, "outside/target.txt", "jail/hard.txt");
    const jail = try tmp.dir.openDir(iog.get(), "jail", .{});
    defer jail.close(iog.get());
    var cwd = try guard.CwdGuard.enter(jail);
    defer cwd.deinit();
    var fs = try Adapter.init(.{ .alloc = alloc });
    defer fs.deinit();
    for ([_]patch.Action{ .read, .write, .delete, .create }) |action| {
        try std.testing.expectError(error.SymLinkLoop, fs.validate("junction/target.txt", action));
        try std.testing.expectError(error.AccessDenied, fs.validate("hard.txt", action));
    }
    try std.testing.expectError(error.SymLinkLoop, fs.create("junction/new/child.txt", "no\n"));
    try std.testing.expectError(error.SymLinkLoop, fs.replace("junction/target.txt", "no\n"));
    try std.testing.expectError(error.SymLinkLoop, fs.remove("junction/target.txt"));
    try std.testing.expectError(error.AccessDenied, fs.replace("hard.txt", "no\n"));
    try std.testing.expectError(error.AccessDenied, fs.remove("hard.txt"));
    try expectContents(tmp.dir, "outside/target.txt", "outside\n");
    try std.testing.expectError(error.FileNotFound, tmp.dir.openDir(iog.get(), "outside/new", .{}));
}

test "patch_fs symbolic links are refused without modifying their targets" {
    if (builtin.os.tag != .windows) return error.SkipZigTest;
    const symlink = @import("../testutil/symlink.zig");
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(iog.get(), .{ .sub_path = "outside.txt", .data = "outside\n" });
    try symlink.createFile(tmp.dir, "outside.txt", "link.txt");
    var cwd = try guard.CwdGuard.enter(tmp.dir);
    defer cwd.deinit();
    var fs = try Adapter.init(.{ .alloc = std.testing.allocator });
    defer fs.deinit();
    try std.testing.expectError(error.SymLinkLoop, fs.read(std.testing.allocator, "link.txt"));
    try std.testing.expectError(error.SymLinkLoop, fs.replace("link.txt", "no\n"));
    try std.testing.expectError(error.SymLinkLoop, fs.remove("link.txt"));
    try expectContents(tmp.dir, "outside.txt", "outside\n");
}

test "patch_fs staged failure preserves an old file and removes every temporary entry" {
    if (builtin.os.tag != .windows) return error.SkipZigTest;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try tmp.dir.writeFile(iog.get(), .{ .sub_path = "old.txt", .data = "old\n" });
    var cwd = try guard.CwdGuard.enter(tmp.dir);
    defer cwd.deinit();
    const Hook = struct {
        race_hook: guard.RaceHook = .{ .vt = &guard.RaceHook.Bind(@This(), run).vt },
        fn run(_: *@This(), _: std.Io.Dir, _: []const u8) !void {
            return error.SimulatedPublicationFailure;
        }
    };
    var hook: Hook = .{};
    var installed = guard.installRaceHook(&hook.race_hook);
    defer installed.deinit();
    var fs = try Adapter.init(.{ .alloc = std.testing.allocator });
    defer fs.deinit();
    try std.testing.expectError(error.SimulatedPublicationFailure, fs.replace("old.txt", "new\n"));
    try expectContents(tmp.dir, "old.txt", "old\n");
    var it = tmp.dir.iterate();
    var count: usize = 0;
    while (try it.next(iog.get())) |entry| {
        count += 1;
        try std.testing.expectEqualStrings("old.txt", entry.name);
    }
    try std.testing.expectEqual(@as(usize, 1), count);
}

test "patch_fs retains every ancestor pin while a parent swap is attempted" {
    if (builtin.os.tag != .windows) return error.SkipZigTest;
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(iog.get(), "parent/deep");
    try tmp.dir.createDirPath(iog.get(), "outside/deep");
    try tmp.dir.writeFile(iog.get(), .{ .sub_path = "parent/deep/file.txt", .data = "inside\n" });
    try tmp.dir.writeFile(iog.get(), .{ .sub_path = "outside/deep/file.txt", .data = "outside\n" });
    const outside = try iog.realpathAlloc(alloc, tmp.dir, "outside");
    defer alloc.free(outside);
    var cwd = try guard.CwdGuard.enter(tmp.dir);
    defer cwd.deinit();
    const Hook = struct {
        race_hook: guard.RaceHook = .{ .vt = &guard.RaceHook.Bind(@This(), run).vt },
        dir: std.Io.Dir,
        outside: []const u8,
        attempted: bool = false,
        moved: bool = false,
        fn run(self: *@This(), _: std.Io.Dir, _: []const u8) !void {
            self.attempted = true;
            self.dir.rename("parent", self.dir, "moved", iog.get()) catch |err| switch (err) {
                error.AccessDenied, error.FileBusy => return,
                else => return err,
            };
            self.moved = true;
            try win.makeJunction(std.testing.allocator, self.dir, "parent", self.outside);
        }
    };
    var hook: Hook = .{ .dir = tmp.dir, .outside = outside };
    var installed = guard.installRaceHook(&hook.race_hook);
    defer installed.deinit();
    var fs = try Adapter.init(.{ .alloc = alloc });
    defer fs.deinit();
    try fs.replace("parent/deep/file.txt", "new\n");
    try std.testing.expect(hook.attempted);
    try std.testing.expect(!hook.moved);
    try expectContents(tmp.dir, "parent/deep/file.txt", "new\n");
    try expectContents(tmp.dir, "outside/deep/file.txt", "outside\n");
}

test "patch_fs a same-name hardlink race replaces the entry and leaves outside bytes intact" {
    if (builtin.os.tag != .windows) return error.SkipZigTest;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(iog.get(), .{ .sub_path = "file.txt", .data = "inside\n" });
    try tmp.dir.writeFile(iog.get(), .{ .sub_path = "outside.txt", .data = "outside\n" });
    var cwd = try guard.CwdGuard.enter(tmp.dir);
    defer cwd.deinit();
    const Hook = struct {
        race_hook: guard.RaceHook = .{ .vt = &guard.RaceHook.Bind(@This(), run).vt },
        dir: std.Io.Dir,
        fn run(self: *@This(), _: std.Io.Dir, _: []const u8) !void {
            try self.dir.deleteFile(iog.get(), "file.txt");
            try win.makeHardLink(std.testing.allocator, self.dir, "outside.txt", "file.txt");
        }
    };
    var hook: Hook = .{ .dir = tmp.dir };
    var installed = guard.installRaceHook(&hook.race_hook);
    defer installed.deinit();
    var fs = try Adapter.init(.{ .alloc = std.testing.allocator });
    defer fs.deinit();
    try fs.replace("file.txt", "new\n");
    try expectContents(tmp.dir, "file.txt", "new\n");
    try expectContents(tmp.dir, "outside.txt", "outside\n");
}

test "patch_fs cancellation during staging removes temporary files and newly created parents" {
    if (builtin.os.tag != .windows) return error.SkipZigTest;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var cwd = try guard.CwdGuard.enter(tmp.dir);
    defer cwd.deinit();
    const Cancel = struct {
        cancel_src: tools.CancelSrc = .{ .vt = &tools.CancelSrc.Bind(@This(), isCanceled).vt },
        cancelled: bool = false,
        fn isCanceled(self: *@This()) bool {
            return self.cancelled;
        }
    };
    const Hook = struct {
        race_hook: guard.RaceHook = .{ .vt = &guard.RaceHook.Bind(@This(), run).vt },
        cancel: *Cancel,
        fn run(self: *@This(), _: std.Io.Dir, _: []const u8) !void {
            self.cancel.cancelled = true;
        }
    };
    var cancel: Cancel = .{};
    var hook: Hook = .{ .cancel = &cancel };
    var installed = guard.installRaceHook(&hook.race_hook);
    defer installed.deinit();
    var fs = try Adapter.init(.{ .alloc = std.testing.allocator, .cancel = &cancel.cancel_src });
    defer fs.deinit();
    try std.testing.expectError(error.Cancelled, fs.create("cancelled/deep/file.txt", "new\n"));
    try std.testing.expectError(error.FileNotFound, tmp.dir.openDir(iog.get(), "cancelled", .{}));
}

test "patch_fs exclusive staging prevents concurrent reads and writes" {
    if (builtin.os.tag != .windows) return error.SkipZigTest;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var cwd = try guard.CwdGuard.enter(tmp.dir);
    defer cwd.deinit();
    const Hook = struct {
        race_hook: guard.RaceHook = .{ .vt = &guard.RaceHook.Bind(@This(), run).vt },
        checked: bool = false,
        fn run(self: *@This(), parent: std.Io.Dir, _: []const u8) !void {
            const listing = try parent.openDir(iog.get(), ".", .{ .iterate = true });
            defer listing.close(iog.get());
            var it = listing.iterate();
            while (try it.next(iog.get())) |entry| {
                if (!std.mem.startsWith(u8, entry.name, ".pz-patch-")) continue;
                if (parent.openFile(iog.get(), entry.name, .{ .mode = .read_write })) |unexpected| {
                    unexpected.close(iog.get());
                    return error.StageWasShared;
                } else |err| try std.testing.expectEqual(error.FileBusy, err);
                self.checked = true;
            }
        }
    };
    var hook: Hook = .{};
    var installed = guard.installRaceHook(&hook.race_hook);
    defer installed.deinit();
    var fs = try Adapter.init(.{ .alloc = std.testing.allocator });
    defer fs.deinit();
    try fs.create("file.txt", "private replacement\n");
    try std.testing.expect(hook.checked);
    try expectContents(tmp.dir, "file.txt", "private replacement\n");
}

test "patch_fs replacement refuses alternate streams instead of dropping metadata" {
    if (builtin.os.tag != .windows) return error.SkipZigTest;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(iog.get(), .{ .sub_path = "file.txt", .data = "keep\n" });
    try tmp.dir.writeFile(iog.get(), .{ .sub_path = "file.txt:private", .data = "stream\n" });
    var cwd = try guard.CwdGuard.enter(tmp.dir);
    defer cwd.deinit();
    var fs = try Adapter.init(.{ .alloc = std.testing.allocator });
    defer fs.deinit();
    try std.testing.expectError(error.UnsupportedFileProtection, fs.replace("file.txt", "new\n"));
    try expectContents(tmp.dir, "file.txt", "keep\n");
    try expectContents(tmp.dir, "file.txt:private", "stream\n");
}

test "patch_fs replacement refuses extended attributes instead of dropping metadata" {
    if (builtin.os.tag != .windows) return error.SkipZigTest;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(iog.get(), .{ .sub_path = "file.txt", .data = "keep\n" });
    var cwd = try guard.CwdGuard.enter(tmp.dir);
    defer cwd.deinit();
    try ProtectionFixture.setEa(std.testing.allocator, "file.txt");
    const size = try ProtectionFixture.eaSize(std.testing.allocator, "file.txt");
    try std.testing.expect(size > 0);
    var fs = try Adapter.init(.{ .alloc = std.testing.allocator });
    defer fs.deinit();
    try std.testing.expectError(error.UnsupportedFileProtection, fs.replace("file.txt", "new\n"));
    try expectContents(tmp.dir, "file.txt", "keep\n");
    try std.testing.expectEqual(size, try ProtectionFixture.eaSize(std.testing.allocator, "file.txt"));
}

test "patch_fs retains the initialized root after process cwd changes" {
    if (builtin.os.tag != .windows) return error.SkipZigTest;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(iog.get(), "jail");
    const jail = try tmp.dir.openDir(iog.get(), "jail", .{});
    defer jail.close(iog.get());
    var cwd = try guard.CwdGuard.enter(jail);
    var fs = Adapter.init(.{ .alloc = std.testing.allocator }) catch |err| {
        cwd.deinit();
        return err;
    };
    defer fs.deinit();
    cwd.deinit();
    try fs.create("root-bound.txt", "inside\n");
    try expectContents(tmp.dir, "jail/root-bound.txt", "inside\n");
}

test "patch_fs replacement preserves a distinct protected DACL and safe attributes" {
    if (builtin.os.tag != .windows) return error.SkipZigTest;
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(iog.get(), .{ .sub_path = "private.txt", .data = "old\n" });
    var cwd = try guard.CwdGuard.enter(tmp.dir);
    defer cwd.deinit();
    try ProtectionFixture.set(alloc, "private.txt", "D:P(A;;FA;;;OW)", 0x22);
    var before = try ProtectionFixture.capture(alloc, "private.txt");
    defer before.deinit();
    var fs = try Adapter.init(.{ .alloc = alloc });
    defer fs.deinit();
    try fs.replace("private.txt", "new\n");
    var after = try ProtectionFixture.capture(alloc, "private.txt");
    defer after.deinit();
    const summary = try std.fmt.allocPrint(alloc, "dacl_equal={} protected={} hidden={} owner_equal={}", .{
        std.mem.eql(u8, before.acl(), after.acl()), after.protected_dacl,
        (after.info.dwFileAttributes & 2) != 0,     before.sameOwner(&after),
    });
    defer alloc.free(summary);
    try (@import("ohsnap"){}).snap(@src(),
        \\[]u8
        \\  "dacl_equal=true protected=true hidden=true owner_equal=true"
    ).expectEqual(summary);
    try expectContents(tmp.dir, "private.txt", "new\n");
}

test "patch_fs read-only replacement is refused before publication" {
    if (builtin.os.tag != .windows) return error.SkipZigTest;
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(iog.get(), .{ .sub_path = "readonly.txt", .data = "keep\n" });
    var cwd = try guard.CwdGuard.enter(tmp.dir);
    defer cwd.deinit();
    try ProtectionFixture.attributes(alloc, "readonly.txt", 0x21);
    defer ProtectionFixture.attributes(alloc, "readonly.txt", 0x20) catch @panic("readonly fixture cleanup failed");
    var fs = try Adapter.init(.{ .alloc = alloc });
    defer fs.deinit();
    try std.testing.expectError(error.AccessDenied, fs.replace("readonly.txt", "no\n"));
    try expectContents(tmp.dir, "readonly.txt", "keep\n");
}

test "patch_fs incomplete directory cleanup exposes its surviving path without allocation" {
    if (builtin.os.tag != .windows) return error.SkipZigTest;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var cwd = try guard.CwdGuard.enter(tmp.dir);
    defer cwd.deinit();
    const Hook = struct {
        race_hook: guard.RaceHook = .{ .vt = &guard.RaceHook.Bind(@This(), run).vt },
        fn run(_: *@This(), parent: std.Io.Dir, _: []const u8) !void {
            try parent.writeFile(iog.get(), .{ .sub_path = "intruder.txt", .data = "other actor\n" });
            return error.SimulatedPublicationFailure;
        }
    };
    var hook: Hook = .{};
    var installed = guard.installRaceHook(&hook.race_hook);
    defer installed.deinit();
    var fs = try Adapter.init(.{ .alloc = std.testing.allocator });
    defer fs.deinit();
    try std.testing.expectError(error.IncompleteCleanup, fs.create("new/deep/file.txt", "new\n"));
    const failure = &fs.cleanup_failure.?;
    const summary = try std.fmt.allocPrint(std.testing.allocator, "path={s} cause={s} cleanup={s}", .{ failure.path(), @errorName(failure.cause), @errorName(failure.cleanup_error) });
    defer std.testing.allocator.free(summary);
    try (@import("ohsnap"){}).snap(@src(),
        \\[]u8
        \\  "path=new/deep cause=SimulatedPublicationFailure cleanup=DirNotEmpty"
    ).expectEqual(summary);
    try std.testing.expectError(error.FileNotFound, tmp.dir.openFile(iog.get(), "new/deep/file.txt", .{}));
    try expectContents(tmp.dir, "new/deep/intruder.txt", "other actor\n");
}

test "patch_fs allocation failures retain ownership and roll back unpublished parents" {
    if (builtin.os.tag != .windows) return error.SkipZigTest;
    try std.testing.checkAllAllocationFailures(std.testing.allocator, struct {
        fn run(alloc: std.mem.Allocator) !void {
            var tmp = std.testing.tmpDir(.{ .iterate = true });
            defer tmp.cleanup();
            var cwd = try guard.CwdGuard.enter(tmp.dir);
            defer cwd.deinit();
            var fs = try Adapter.init(.{ .alloc = alloc });
            defer fs.deinit();
            fs.create("new/deep/file.txt", "new\n") catch |err| {
                try std.testing.expectError(error.FileNotFound, tmp.dir.openDir(iog.get(), "new", .{}));
                try std.testing.expect(fs.cleanup_failure == null);
                return err;
            };
            try expectContents(tmp.dir, "new/deep/file.txt", "new\n");
        }
    }.run, .{});
}

const ProtectionFixture = struct {
    const windows = std.os.windows;
    extern "advapi32" fn ConvertStringSecurityDescriptorToSecurityDescriptorW(text: [*:0]const u16, revision: u32, descriptor: *?*anyopaque, size: ?*u32) callconv(.winapi) c_int;
    extern "advapi32" fn GetSecurityDescriptorDacl(descriptor: *anyopaque, present: *c_int, dacl: *?*anyopaque, defaulted: *c_int) callconv(.winapi) c_int;
    extern "advapi32" fn SetSecurityInfo(h: windows.HANDLE, kind: u32, flags: u32, owner: ?*anyopaque, group: ?*anyopaque, dacl: ?*anyopaque, sacl: ?*anyopaque) callconv(.winapi) u32;
    extern "kernel32" fn LocalFree(memory: ?*anyopaque) callconv(.winapi) ?*anyopaque;
    extern "ntdll" fn NtSetEaFile(h: windows.HANDLE, iosb: *windows.IO_STATUS_BLOCK, data: *const anyopaque, len: u32) callconv(.winapi) windows.NTSTATUS;

    fn setEa(alloc: std.mem.Allocator, path: []const u8) !void {
        const root = try win.pinCwd();
        defer root.close(iog.get());
        var pinned = try win.PinnedPath.init(alloc, root.handle, path);
        defer pinned.deinit();
        const file = try pinned.openLeaf(0x18);
        defer file.close(iog.get());
        var data: [20]u8 align(4) = @splat(0);
        data[5] = 7;
        std.mem.writeInt(u16, data[6..8], 4, .little);
        @memcpy(data[8..15], "pz.test");
        @memcpy(data[16..20], "keep");
        var iosb: windows.IO_STATUS_BLOCK = undefined;
        if (NtSetEaFile(file.handle, &iosb, &data, data.len) != .SUCCESS) return error.FixtureEaFailed;
    }

    fn eaSize(alloc: std.mem.Allocator, path: []const u8) !u32 {
        const root = try win.pinCwd();
        defer root.close(iog.get());
        var pinned = try win.PinnedPath.init(alloc, root.handle, path);
        defer pinned.deinit();
        const file = try pinned.openLeaf(0x8);
        defer file.close(iog.get());
        var info: extern struct { size: u32 } = undefined;
        var iosb: windows.IO_STATUS_BLOCK = undefined;
        if (windows.ntdll.NtQueryInformationFile(file.handle, &iosb, &info, @sizeOf(@TypeOf(info)), .Ea) != .SUCCESS) return error.FixtureEaFailed;
        return info.size;
    }

    fn capture(alloc: std.mem.Allocator, path: []const u8) !win.FileProtection {
        const root = try win.pinCwd();
        defer root.close(iog.get());
        var pinned = try win.PinnedPath.init(alloc, root.handle, path);
        defer pinned.deinit();
        const file = try pinned.openLeaf(win.read_control);
        defer file.close(iog.get());
        return win.FileProtection.capture(file.handle);
    }

    fn set(alloc: std.mem.Allocator, path: []const u8, sddl: []const u8, attrs: u32) !void {
        const root = try win.pinCwd();
        defer root.close(iog.get());
        var pinned = try win.PinnedPath.init(alloc, root.handle, path);
        defer pinned.deinit();
        // SetSecurityInfo's protected-DACL path also reads its descriptor.
        // Native fixture probes verify WRITE_DAC alone fails with ERROR_ACCESS_DENIED.
        const file = try pinned.openLeaf(0x0004_0000 | win.read_control);
        defer file.close(iog.get());
        const text = try std.unicode.utf8ToUtf16LeAllocZ(alloc, sddl);
        defer alloc.free(text);
        var descriptor: ?*anyopaque = null;
        if (ConvertStringSecurityDescriptorToSecurityDescriptorW(text.ptr, 1, &descriptor, null) == 0) return error.FixtureSecurityFailed;
        defer _ = LocalFree(descriptor);
        var present: c_int = 0;
        var dacl: ?*anyopaque = null;
        var defaulted: c_int = 0;
        if (GetSecurityDescriptorDacl(descriptor.?, &present, &dacl, &defaulted) == 0 or present == 0) return error.FixtureSecurityFailed;
        if (SetSecurityInfo(file.handle, 1, 0x8000_0004, null, null, dacl, null) != 0) return error.FixtureSecurityFailed;
        try attributes(alloc, path, attrs);
    }

    fn attributes(alloc: std.mem.Allocator, path: []const u8, attrs: u32) !void {
        const root = try win.pinCwd();
        defer root.close(iog.get());
        var pinned = try win.PinnedPath.init(alloc, root.handle, path);
        defer pinned.deinit();
        const file = try pinned.openLeaf(0x100);
        defer file.close(iog.get());
        var basic = std.mem.zeroes(windows.FILE.BASIC_INFORMATION);
        basic.FileAttributes = @bitCast(attrs);
        var iosb: windows.IO_STATUS_BLOCK = undefined;
        if (windows.ntdll.NtSetInformationFile(file.handle, &iosb, &basic, @sizeOf(@TypeOf(basic)), .Basic) != .SUCCESS) return error.FixtureAttributesFailed;
    }
};
