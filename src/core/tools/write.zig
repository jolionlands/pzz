//! Pi create-or-overwrite tool with pinned native filesystem access.
const std = @import("std");
const iog = @import("iog");
const path_guard = @import("path_guard.zig");
const tools = @import("../tools.zig");
const shared = @import("shared.zig");
const read = @import("read.zig");
const pi_exec = @import("pi_exec.zig");
const noop = @import("../testutil/noop_sink.zig");
pub const Err = error{ KindMismatch, InvalidArgs, NotFound, Denied, TooLarge, Io, OutOfMemory, Cancelled, UnsupportedFileUrlAuthority };
pub const Opts = struct { alloc: std.mem.Allocator, max_bytes: usize = 64 * 1024, now_ms: i64 = 0 };
pub const Handler = struct {
    alloc: std.mem.Allocator,
    now_ms: i64,
    max_bytes: usize,
    pub fn init(opts: Opts) Handler { return .{ .alloc = opts.alloc, .now_ms = opts.now_ms, .max_bytes = opts.max_bytes }; }
    pub fn run(self: Handler, call: tools.Call, sink: *tools.Sink) Err!tools.Result {
        return self.runInternal(call, sink) catch |e| switch (e) {
            error.Cancelled => if (call.context != null and call.context.?.pi != null) read.abortedResult(self.alloc, call, self.now_ms, self.max_bytes) else error.Cancelled,
            else => |other| other,
        };
    }
    fn runInternal(self: Handler, call: tools.Call, _: *tools.Sink) Err!tools.Result {
        if (call.kind != .write or std.meta.activeTag(call.args) != .write) return error.KindMismatch;
        const args = call.args.write;
        // A Pi profile run resolves the path as Pi's `write` does and words what Node would report.
        const pi = if (call.context) |context| context.pi else null;
        if (pi != null and call.hasPiRootNaN()) return read.failedResult(self.alloc, call, self.now_ms, self.max_bytes, .invalid_args, try self.alloc.dupe(u8, "Cannot read properties of undefined (reading 'replace')"));
        var target: ?pi_exec.Target = null;
        defer if (target) |t| t.deinit(self.alloc);
        if (pi) |p| {
            target = pi_exec.targetOf(self.alloc, args.path, if (args.pi) |resolved| resolved.abs else null, call.context.?.cwd, p.home) catch |e| switch (e) {
                error.OutOfMemory => return error.OutOfMemory,
                error.NoCwd => return error.Io,
                error.UnsupportedFileUrlAuthority => return error.UnsupportedFileUrlAuthority,
            };
        } else if (args.path.len == 0) return error.InvalidArgs;
        if (target) |t| if (std.mem.indexOfScalar(u8, t.abs, 0) != null) return read.failedResult(self.alloc, call, self.now_ms, self.max_bytes, .invalid_args, try pi_exec.nulError(self.alloc, "path", t.abs));
        if (call.cancel) |cancel| if (cancel.isCanceled()) return error.Cancelled;
        // The working directory itself: Node's open fails.
        if (target) |t| if (t.is_root) return try read.failedResult(self.alloc, call, self.now_ms, self.max_bytes, .io, try pi_exec.nodeError(self.alloc, "EISDIR", "open", t.abs));
        // Encode before any truncate/create: a conversion/OOM failure cannot
        // publish raw WTF-8 or leave a partially prepared write behind.
        const host_path = if (target) |t| try pi_exec.hostPath(self.alloc, t.abs) else null;
        defer if (host_path) |p| self.alloc.free(p);
        const content = if (pi != null) try pi_exec.hostText(self.alloc, args.content) else null;
        defer if (content) |text| self.alloc.free(text);
        // Allocate the complete response before truncating the target.
        const message = try std.fmt.allocPrint(self.alloc, "Successfully wrote to {s}", .{if (args.pi) |resolved| resolved.shown else args.path});
        errdefer self.alloc.free(message);
        const chunk = message[0..read.cappedLength(message, self.max_bytes)];
        var res = try shared.buildResult(self.alloc, call.id, self.now_ms, chunk, std.math.maxInt(usize), chunk.len);
        errdefer self.alloc.free(res.out);
        @constCast(res.out)[0].backing = message;
        @constCast(res.out)[0].truncated = chunk.len < message.len;
        var op = path_guard.createFileOpParentsMode(self.alloc, host_path orelse args.path, .{ .truncate = true }, call.cancel, pi == null) catch |e| switch (e) {
            error.Cancelled => return error.Cancelled,
            else => {
                const any: anyerror = e;
                if (target != null and pi_exec.is_windows and (any == error.NotDir or any == error.FileNotFound)) {
                    if (try pi_exec.fileAncestor(self.alloc, host_path.?)) |ancestor| {
                        defer self.alloc.free(ancestor);
                        // Node: `EEXIST: file already exists, mkdir '<the file>'`. The failure is built before the
                        // answer this call prepared is released, so an allocation error leaves one owner.
                        const failure = try read.failedResult(self.alloc, call, self.now_ms, self.max_bytes, .io, try pi_exec.nodeError(self.alloc, "EEXIST", "mkdir", ancestor));
                        shared.deinitResult(self.alloc, res);
                        return failure;
                    }
                }
                if (target != null and any == error.IsDir) {
                    // Node: `EISDIR: illegal operation on a directory, open '<path>'`.
                    const failure = try read.failedResult(self.alloc, call, self.now_ms, self.max_bytes, .io, try pi_exec.nodeError(self.alloc, "EISDIR", "open", host_path.?));
                    shared.deinitResult(self.alloc, res);
                    return failure;
                }
                return shared.mapFsErr(e);
            },
        };
        defer op.deinit();
        op.beforeWrite() catch |e| return if (e == error.Cancelled) error.Cancelled else shared.mapFsErr(e);
        op.file.writePositionalAll(iog.get(), content orelse args.content, 0) catch |e| return shared.mapFsErr(e);
        if (call.cancel) |cancel| if (cancel.isCanceled()) {
            if (pi != null) return error.Cancelled;
            res.final = .{ .cancelled = .{ .reason = .user } };
        };
        return res;
    }
    pub fn deinitResult(self: Handler, res: tools.Result) void { shared.deinitResult(self.alloc, res); }
};

test "write handler denies replaced target before truncation" {
    if (@import("builtin").os.tag == .windows or @import("builtin").os.tag == .wasi) return error.SkipZigTest;

    const HookCtx = struct {
        race_hook: path_guard.RaceHook = .{ .vt = &Bind.vt },
        fn run(_: *@This(), dir: std.Io.Dir, path: []const u8) !void {
            try dir.rename(path, dir, "gone.txt", iog.get());
            try dir.rename("swap.txt", dir, path, iog.get());
        }
        const Bind = path_guard.RaceHook.Bind(@This(), run);
    };

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var cwd = try path_guard.CwdGuard.enter(tmp.dir);
    defer cwd.deinit();

    try tmp.dir.writeFile(iog.get(), .{ .sub_path = "victim.txt", .data = "keep\n" });
    try tmp.dir.writeFile(iog.get(), .{ .sub_path = "swap.txt", .data = "swap\n" });

    const sink = noop.sink();

    var hook_ctx = HookCtx{};
    var hook = path_guard.installRaceHook(&hook_ctx.race_hook);
    defer hook.deinit();

    const handler = Handler.init(.{ .alloc = std.testing.allocator });
    try std.testing.expectError(error.Denied, handler.run(.{
        .id = "w-race",
        .kind = .write,
        .args = .{
            .write = .{
                .path = "victim.txt",
                .content = "overwrite\n",
            },
        },
        .src = .model,
        .at_ms = 0,
    }, sink));

    const kept = try tmp.dir.readFileAlloc(iog.get(), "victim.txt", std.testing.allocator, .limited(64));
    defer std.testing.allocator.free(kept);
    try std.testing.expectEqualStrings("swap\n", kept);
}


test "TC01 R1 Windows pinned target blocks replacement before handler truncation" {
    if (@import("builtin").os.tag != .windows) return error.SkipZigTest;
    const Hook = struct {
        race_hook: path_guard.RaceHook = .{ .vt = &Bind.vt },
        called: bool = false,
        original_blocked: bool = false,
        replacement_blocked: bool = false,
        fn run(self: *@This(), dir: std.Io.Dir, path: []const u8) !void {
            self.called = true;
            const moved = dir.rename(path, dir, "moved.txt", iog.get());
            self.original_blocked = std.meta.isError(moved);
            if (!self.original_blocked) return error.PinnedOriginalMoved;
            const replaced = dir.rename("replacement.txt", dir, path, iog.get());
            self.replacement_blocked = std.meta.isError(replaced);
            if (!self.replacement_blocked) return error.PinnedOriginalReplaced;
            return error.AccessDenied;
        }
        const Bind = path_guard.RaceHook.Bind(@This(), run);
    };
    const oh = @import("ohsnap"){};
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var cwd = try path_guard.CwdGuard.enter(tmp.dir);
    defer cwd.deinit();
    try tmp.dir.writeFile(iog.get(), .{ .sub_path = "victim.txt", .data = "original" });
    try tmp.dir.writeFile(iog.get(), .{ .sub_path = "replacement.txt", .data = "replacement" });
    var hook = Hook{};
    var guard = path_guard.installRaceHook(&hook.race_hook);
    defer guard.deinit();
    const handler = Handler.init(.{ .alloc = std.testing.allocator });
    const outcome = if (handler.run(.{
        .id = "pinned-write", .kind = .write,
        .args = .{ .write = .{ .path = "victim.txt", .content = "overwrite" } },
        .src = .model, .at_ms = 0,
    }, noop.sink())) |result| blk: {
        handler.deinitResult(result);
        break :blk "ok";
    } else |err| @errorName(err);
    const original = try tmp.dir.readFileAlloc(iog.get(), "victim.txt", std.testing.allocator, .limited(64));
    defer std.testing.allocator.free(original);
    const replacement = try tmp.dir.readFileAlloc(iog.get(), "replacement.txt", std.testing.allocator, .limited(64));
    defer std.testing.allocator.free(replacement);
    const snap = try std.fmt.allocPrint(std.testing.allocator, "outcome={s}\nhook={}\noriginal_blocked={}\nreplacement_blocked={}\noriginal={s}\nreplacement={s}", .{
        outcome, hook.called, hook.original_blocked, hook.replacement_blocked, original, replacement,
    });
    defer std.testing.allocator.free(snap);
    try oh.snap(@src(),
        \\[]u8
        \\  "outcome=Denied
        \\hook=true
        \\original_blocked=true
        \\replacement_blocked=true
        \\original=original
        \\replacement=replacement"
    ).expectEqual(snap);
    // Releasing the checked handle restores renaming, proving the attempts above
    // were blocked by its pin rather than a read-only fixture or ACL restriction.
    try tmp.dir.rename("victim.txt", tmp.dir, "moved.txt", iog.get());
    try tmp.dir.rename("replacement.txt", tmp.dir, "victim.txt", iog.get());
    const moved = try tmp.dir.readFileAlloc(iog.get(), "moved.txt", std.testing.allocator, .limited(64));
    defer std.testing.allocator.free(moved);
    const installed = try tmp.dir.readFileAlloc(iog.get(), "victim.txt", std.testing.allocator, .limited(64));
    defer std.testing.allocator.free(installed);
    try std.testing.expectEqualStrings("original", moved);
    try std.testing.expectEqualStrings("replacement", installed);
}
