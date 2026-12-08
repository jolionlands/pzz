//! Native tool boundary for the reviewed patch engine and guarded filesystem.
const std = @import("std");
const tools = @import("../tools.zig");
const policy = @import("../policy.zig");
const engine = @import("apply_patch.zig");
const filesystem = @import("patch_fs.zig");

const forwarding_prefix = "Tool event forwarding failed. Filesystem result follows:\n";
// The reviewed engine bounds its diagnostics by 3 * input + 4096. Reserve a
// full cleanup path (Adapter's fixed 16 KiB field), framing/error codes, and
// a forwarding prefix as well. Every multiplication/addition is checked.
const cleanup_reserve = 4 * 4096 + 1024;

pub fn reportCapacity(input_bytes: usize) !usize {
    return std.math.add(usize, try std.math.add(usize, try std.math.mul(usize, input_bytes, 3), 4096), cleanup_reserve + forwarding_prefix.len);
}

/// Preapproval authorization only. This function must never mutate the filesystem.
pub fn validate(alloc: std.mem.Allocator, input: []const u8, file_policy: ?*const policy.Resolved, cancel: ?*tools.CancelSrc) !void {
    var diagnostic = engine.Diagnostic.init(alloc);
    defer diagnostic.deinit();
    var parsed = try engine.parse(alloc, input, &diagnostic);
    defer parsed.deinit();
    var fs = try filesystem.Adapter.init(.{ .alloc = alloc, .policy = file_policy, .cancel = cancel });
    defer fs.deinit();
    try fs.checkCancelled();
    if (parsed.ops.len == 0) return error.ApplyFailed;
    // Mirror the reviewed engine's complete authorization pass. Do not call
    // create/replace/remove here: approval must precede every effect, including
    // directory creation. Dispatch repeats the engine's full preflight and its
    // effect-boundary checks; this earlier pass does not grant lasting access.
    for (parsed.ops) |op| {
        switch (op.kind) {
            .add => try fs.validate(op.path, .create),
            .delete => try fs.validate(op.path, .delete),
            .update => {
                try fs.validate(op.path, .read);
                if (op.moved_to) |destination| {
                    if (try fs.samePath(op.path, destination)) {
                        try fs.validate(op.path, .write);
                        try fs.validate(destination, .write);
                    } else {
                        try fs.validate(op.path, .delete);
                        try fs.validate(destination, .create);
                    }
                } else try fs.validate(op.path, .write);
            },
        }
    }
    try fs.checkCancelled();
}

pub fn run(alloc: std.mem.Allocator, call: tools.Call, file_policy: ?*const policy.Resolved) !tools.Result {
    if (call.kind != .apply_patch or std.meta.activeTag(call.args) != .apply_patch) return error.InvalidArgs;
    const input = call.args.apply_patch.input;
    const out = try alloc.alloc(tools.Output, 1);
    errdefer alloc.free(out);
    var diagnostic = engine.Diagnostic.init(alloc);
    diagnostic.buffer = try alloc.alloc(u8, try reportCapacity(input.len));
    defer diagnostic.deinit();

    var parsed = engine.parse(alloc, input, &diagnostic) catch |err| {
        return failure(alloc, call, out, &diagnostic, err, null, null, .invalid_args);
    };
    defer parsed.deinit();
    // Keep the same metadata even when execute fails after completed effects.
    const failure_details = try alloc.dupe(u8, parsed.details_json);
    errdefer alloc.free(failure_details);
    var fs = filesystem.Adapter.init(.{ .alloc = alloc, .policy = file_policy, .cancel = call.cancel }) catch |err| {
        return failure(alloc, call, out, &diagnostic, err, null, failure_details, errorKind(err));
    };
    defer fs.deinit();
    var applied = engine.execute(&fs, alloc, &parsed, &diagnostic) catch |err| {
        return failure(alloc, call, out, &diagnostic, err, fs.cleanup_failure, failure_details, errorKind(err));
    };
    defer applied.deinit();
    alloc.free(failure_details);
    // successText contains operation paths and fixed markers; its length is
    // bounded by input bytes plus three bytes per operation and fixed framing.
    const buffer = diagnostic.buffer.?;
    std.debug.assert(applied.text.len <= buffer.len - forwarding_prefix.len);
    @memcpy(buffer[0..applied.text.len], applied.text);
    const details = applied.details_json;
    applied.details_json = &.{};
    return finish(alloc, call, out, &diagnostic, applied.text.len, details, .{ .ok = .{ .code = 0 } });
}

fn errorKind(err: anyerror) tools.Result.ErrKind {
    return switch (err) {
        error.PolicyDenied, error.AccessDenied => .denied,
        error.InvalidPatch, error.InvalidArgs => .invalid_args,
        else => .io,
    };
}

fn failure(alloc: std.mem.Allocator, call: tools.Call, out: []tools.Output, diagnostic: *engine.Diagnostic, err: anyerror, cleanup: ?filesystem.Adapter.CleanupFailure, details: ?[]const u8, kind: tools.Result.ErrKind) tools.Result {
    const buffer = diagnostic.buffer.?;
    var used: usize = if (diagnostic.message) |message| message.len else 0;
    if (used == 0) {
        const name = @errorName(err);
        @memcpy(buffer[0..name.len], name);
        used = name.len;
    }
    if (cleanup) |incomplete| {
        const spare = buffer[used .. buffer.len - forwarding_prefix.len];
        const extra = std.fmt.bufPrint(spare, "\nIncomplete cleanup: path={s} cause={s} cleanup={s}. Filesystem effects remain at this path.\n", .{ incomplete.path(), @errorName(incomplete.cause), @errorName(incomplete.cleanup_error) }) catch
            // Error names are not length-bounded by anyerror. Numeric identities
            // keep both exact error identities and the entire surviving path if
            // an unusually long name would consume the reserved cleanup space.
            (std.fmt.bufPrint(spare, "\nIncomplete cleanup: path={s} cause=#{d} cleanup=#{d}. Filesystem effects remain at this path.\n", .{ incomplete.path(), @intFromError(incomplete.cause), @intFromError(incomplete.cleanup_error) }) catch unreachable);
        used += extra.len;
    }
    const final: tools.Result.Final = if (err == error.Cancelled)
        .{ .cancelled = .{ .reason = .user } }
    else
        .{ .failed = .{ .kind = kind, .msg = buffer[0..used] } };
    return finish(alloc, call, out, diagnostic, used, details, final);
}

fn finish(alloc: std.mem.Allocator, call: tools.Call, out: []tools.Output, diagnostic: *engine.Diagnostic, used: usize, details: ?[]const u8, final: tools.Result.Final) tools.Result {
    const buffer = diagnostic.buffer.?;
    out[0] = .{ .call_id = call.id, .seq = 0, .at_ms = call.at_ms, .stream = .stdout, .chunk = buffer[0..used], .backing = buffer, .owned = true };
    diagnostic.buffer = null;
    diagnostic.message = null;
    return .{ .call_id = call.id, .started_at_ms = call.at_ms, .ended_at_ms = call.at_ms, .out = out, .out_owned = true, .allocator = alloc, .details_json = details, .details_owned = details != null, .final = final };
}

/// No allocation: the native boundary reserved this prefix before file effects.
/// False identifies a foreign result that does not have the native ownership
/// contract; callers must still retain its original effect text.
pub fn markForwardingFailure(result: *tools.Result) bool {
    if (!result.out_owned or result.out.len != 1 or !result.out[0].owned) return false;
    const backing = result.out[0].backing orelse return false;
    const original = result.out[0].chunk;
    if (original.ptr != backing.ptr or backing.len - original.len < forwarding_prefix.len) return false;
    const buffer = @constCast(backing);
    std.mem.copyBackwards(u8, buffer[forwarding_prefix.len..][0..original.len], original);
    @memcpy(buffer[0..forwarding_prefix.len], forwarding_prefix);
    const displayed = buffer[0 .. forwarding_prefix.len + original.len];
    @constCast(result.out)[0].chunk = displayed;
    result.final = .{ .failed = .{ .kind = .internal, .msg = displayed } };
    return true;
}

const iog = @import("iog");
const guard = @import("path_guard.zig");

test "native patch dispatch executes guarded engine and returns exact owned details" {
    if (@import("builtin").os.tag != .windows) return error.SkipZigTest;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var cwd = try guard.CwdGuard.enter(tmp.dir);
    defer cwd.deinit();
    const call: tools.Call = .{
        .id = "patch-1",
        .kind = .apply_patch,
        .src = .model,
        .at_ms = 123,
        .args = .{ .apply_patch = .{ .input = "*** Begin Patch\n*** Add File: new/file.txt\n+one\n*** End Patch" } },
    };
    const result = try run(std.testing.allocator, call, null);
    defer tools.shared.deinitResult(std.testing.allocator, result);
    try std.testing.expectEqual(tools.Result.Tag.ok, std.meta.activeTag(result.final));
    try std.testing.expectEqualStrings("Success. Updated the following files:\nA new/file.txt\n", result.out[0].chunk);
    try std.testing.expectEqualStrings("{\"v\":1,\"parsed\":{\"ops\":[{\"type\":\"add\",\"path\":\"new/file.txt\"}],\"deletedPaths\":[]}}", result.details_json orelse return error.MissingDetails);
    const bytes = try tmp.dir.readFileAlloc(iog.get(), "new/file.txt", std.testing.allocator, .limited(100));
    defer std.testing.allocator.free(bytes);
    try std.testing.expectEqualStrings("one\n", bytes);
}

test "native patch failure keeps completed effects and exact cause after adapter teardown" {
    if (@import("builtin").os.tag != .windows) return error.SkipZigTest;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(iog.get(), .{ .sub_path = "existing.txt", .data = "keep\n" });
    var cwd = try guard.CwdGuard.enter(tmp.dir);
    defer cwd.deinit();
    const result = try run(std.testing.allocator, .{
        .id = "partial",
        .kind = .apply_patch,
        .src = .model,
        .at_ms = 1,
        .args = .{ .apply_patch = .{ .input = "*** Begin Patch\n*** Add File: first.txt\n+first\n*** Add File: existing.txt\n+no\n*** End Patch" } },
    }, null);
    defer tools.shared.deinitResult(std.testing.allocator, result);
    try std.testing.expectEqual(tools.Result.Tag.failed, std.meta.activeTag(result.final));
    try std.testing.expect(std.mem.indexOf(u8, result.final.failed.msg, "PathAlreadyExists") != null);
    try std.testing.expect(std.mem.indexOf(u8, result.final.failed.msg, "A first.txt") != null);
    try std.testing.expectEqualStrings(result.final.failed.msg, result.out[0].chunk);
    const first = try tmp.dir.readFileAlloc(iog.get(), "first.txt", std.testing.allocator, .limited(100));
    defer std.testing.allocator.free(first);
    try std.testing.expectEqualStrings("first\n", first);
}

test "native patch copies incomplete cleanup before adapter teardown and preserves it on forwarding failure" {
    if (@import("builtin").os.tag != .windows) return error.SkipZigTest;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var cwd = try guard.CwdGuard.enter(tmp.dir);
    defer cwd.deinit();
    const Hook = struct {
        race_hook: guard.RaceHook = .{ .vt = &guard.RaceHook.Bind(@This(), inject).vt },
        fn inject(_: *@This(), parent: std.Io.Dir, _: []const u8) !void {
            try parent.writeFile(iog.get(), .{ .sub_path = "intruder.txt", .data = "other actor\n" });
            return error.SimulatedPublicationFailure;
        }
    };
    var hook: Hook = .{};
    var installed = guard.installRaceHook(&hook.race_hook);
    defer installed.deinit();
    var result = try run(std.testing.allocator, .{ .id = "cleanup", .kind = .apply_patch, .src = .model, .at_ms = 1, .args = .{ .apply_patch = .{ .input = "*** Begin Patch\n*** Add File: new/deep/file.txt\n+new\n*** End Patch" } } }, null);
    defer tools.shared.deinitResult(std.testing.allocator, result);
    try std.testing.expect(markForwardingFailure(&result));
    for ([_][]const u8{ forwarding_prefix, "IncompleteCleanup", "path=new/deep", "cause=SimulatedPublicationFailure", "cleanup=DirNotEmpty", "Filesystem effects remain" }) |part| try std.testing.expect(std.mem.indexOf(u8, result.out[0].chunk, part) != null);
    try std.testing.expectEqualStrings(result.out[0].chunk, result.final.failed.msg);
    const bytes = try tmp.dir.readFileAlloc(iog.get(), "new/deep/intruder.txt", std.testing.allocator, .limited(100));
    defer std.testing.allocator.free(bytes);
    try std.testing.expectEqualStrings("other actor\n", bytes);
}

test "native patch allocation failure after publication returns owned completed effects without allocating" {
    if (@import("builtin").os.tag != .windows) return error.SkipZigTest;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var cwd = try guard.CwdGuard.enter(tmp.dir);
    defer cwd.deinit();
    var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{});
    const Hook = struct {
        race_hook: guard.RaceHook = .{ .vt = &guard.RaceHook.Bind(@This(), inject).vt },
        failing: *std.testing.FailingAllocator,
        calls: usize = 0,
        fn inject(self: *@This(), _: std.Io.Dir, _: []const u8) !void {
            self.calls += 1;
            if (self.calls == 1) {
                self.failing.fail_index = self.failing.alloc_index;
                self.failing.resize_fail_index = self.failing.resize_index;
            }
        }
    };
    var hook: Hook = .{ .failing = &failing };
    var installed = guard.installRaceHook(&hook.race_hook);
    defer installed.deinit();
    var result = try run(failing.allocator(), .{ .id = "oom", .kind = .apply_patch, .src = .model, .at_ms = 1, .args = .{ .apply_patch = .{ .input = "*** Begin Patch\n*** Add File: first.txt\n+first\n*** Add File: second.txt\n+second\n*** End Patch" } } }, null);
    try std.testing.expect(failing.has_induced_failure);
    try std.testing.expectEqual(tools.Result.Tag.failed, std.meta.activeTag(result.final));
    try std.testing.expect(markForwardingFailure(&result));
    for ([_][]const u8{ forwarding_prefix, "OutOfMemory", "A first.txt" }) |part| try std.testing.expect(std.mem.indexOf(u8, result.out[0].chunk, part) != null);
    // The fallback argument deliberately differs from the payload allocator.
    tools.shared.deinitResult(std.testing.allocator, result);
    try std.testing.expectEqual(failing.allocated_bytes, failing.freed_bytes);
    const bytes = try tmp.dir.readFileAlloc(iog.get(), "first.txt", std.testing.allocator, .limited(100));
    defer std.testing.allocator.free(bytes);
    try std.testing.expectEqualStrings("first\n", bytes);
    try std.testing.expectError(error.FileNotFound, tmp.dir.openFile(iog.get(), "second.txt", .{}));
}

test "native patch cancellation after first published file keeps completed effects and details" {
    if (@import("builtin").os.tag != .windows) return error.SkipZigTest;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var cwd = try guard.CwdGuard.enter(tmp.dir);
    defer cwd.deinit();
    const Cancel = struct {
        cancel_src: tools.CancelSrc = .{ .vt = &tools.CancelSrc.Bind(@This(), cancelled).vt },
        value: bool = false,
        fn cancelled(self: *@This()) bool {
            return self.value;
        }
    };
    const Hook = struct {
        race_hook: guard.RaceHook = .{ .vt = &guard.RaceHook.Bind(@This(), inject).vt },
        cancel: *Cancel,
        calls: usize = 0,
        fn inject(self: *@This(), _: std.Io.Dir, _: []const u8) !void {
            self.calls += 1;
            if (self.calls == 2) self.cancel.value = true;
        }
    };
    var cancel: Cancel = .{};
    var hook: Hook = .{ .cancel = &cancel };
    var installed = guard.installRaceHook(&hook.race_hook);
    defer installed.deinit();
    const result = try run(std.testing.allocator, .{ .id = "cancel", .kind = .apply_patch, .src = .model, .at_ms = 1, .cancel = &cancel.cancel_src, .args = .{ .apply_patch = .{ .input = "*** Begin Patch\n*** Add File: first.txt\n+first\n*** Add File: second.txt\n+second\n*** End Patch" } } }, null);
    defer tools.shared.deinitResult(std.testing.allocator, result);
    try std.testing.expectEqual(tools.Result.Tag.cancelled, std.meta.activeTag(result.final));
    try std.testing.expect(std.mem.indexOf(u8, result.out[0].chunk, "A first.txt") != null);
    try std.testing.expect(std.mem.indexOf(u8, result.out[0].chunk, "Cancelled") != null);
    try std.testing.expect(result.details_json != null);
    try std.testing.expectError(error.FileNotFound, tmp.dir.openFile(iog.get(), "second.txt", .{}));
}

test "native patch diagnostic bounds use checked arithmetic and serialize only public displayed data" {
    try std.testing.expectError(error.Overflow, reportCapacity(std.math.maxInt(usize)));
    const alloc = std.testing.allocator;
    const result = try run(alloc, .{ .id = "invalid", .kind = .apply_patch, .src = .model, .at_ms = 1, .args = .{ .apply_patch = .{ .input = "not a patch" } } }, null);
    defer tools.shared.deinitResult(alloc, result);
    const json = try std.json.Stringify.valueAlloc(alloc, result, .{});
    defer alloc.free(json);
    try std.testing.expect(std.mem.indexOf(u8, json, "\"allocator\"") == null);
    try std.testing.expect(std.mem.indexOf(u8, json, "\"backing\"") == null);
    try std.testing.expect(std.mem.indexOf(u8, json, "The first line") != null);
    try std.testing.expect(json.len < 1500);
}

test "native patch validates a later denied move destination before creating earlier parents" {
    if (@import("builtin").os.tag != .windows) return error.SkipZigTest;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(iog.get(), .{ .sub_path = "source.txt", .data = "old\n" });
    var cwd = try guard.CwdGuard.enter(tmp.dir);
    defer cwd.deinit();
    const resolved: policy.Resolved = .{ .doc = .{ .rules = &.{ .{ .pattern = "denied/**", .effect = .deny }, .{ .pattern = "**", .effect = .allow } } }, .hash_hex = @splat('0'), .has_files = true, .locked = false };
    const result = try run(std.testing.allocator, .{ .id = "preflight", .kind = .apply_patch, .src = .model, .at_ms = 1, .args = .{ .apply_patch = .{ .input = "*** Begin Patch\n*** Add File: early/deep/file.txt\n+new\n*** Update File: source.txt\n*** Move to: denied/moved.txt\n@@\n-old\n+new\n*** End Patch" } } }, &resolved);
    defer tools.shared.deinitResult(std.testing.allocator, result);
    try std.testing.expectEqual(tools.Result.ErrKind.denied, result.final.failed.kind);
    try std.testing.expect(std.mem.indexOf(u8, result.out[0].chunk, "PolicyDenied") != null);
    try std.testing.expectError(error.FileNotFound, tmp.dir.openDir(iog.get(), "early", .{}));
    try std.testing.expectError(error.FileNotFound, tmp.dir.openDir(iog.get(), "denied", .{}));
    const bytes = try tmp.dir.readFileAlloc(iog.get(), "source.txt", std.testing.allocator, .limited(100));
    defer std.testing.allocator.free(bytes);
    try std.testing.expectEqualStrings("old\n", bytes);
}

test "native patch preapproval validates allowed new parents and same-path moves without mutation" {
    if (@import("builtin").os.tag != .windows) return error.SkipZigTest;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(iog.get(), .{ .sub_path = "source.txt", .data = "old\n" });
    var cwd = try guard.CwdGuard.enter(tmp.dir);
    defer cwd.deinit();
    const resolved: policy.Resolved = .{ .doc = .{ .rules = &.{.{ .pattern = "**", .effect = .allow }} }, .hash_hex = @splat('0'), .has_files = true, .locked = false };
    try validate(std.testing.allocator, "*** Begin Patch\n*** Add File: new/deep/new.txt\n+new\n*** Update File: ./source.txt\n*** Move to: source.txt\n@@\n-old\n+updated\n*** End Patch", &resolved, null);
    try std.testing.expectError(error.FileNotFound, tmp.dir.openDir(iog.get(), "new", .{}));
    const bytes = try tmp.dir.readFileAlloc(iog.get(), "source.txt", std.testing.allocator, .limited(100));
    defer std.testing.allocator.free(bytes);
    try std.testing.expectEqualStrings("old\n", bytes);
}

test "native patch preapproval rejects later move destination and preserves all earlier paths" {
    if (@import("builtin").os.tag != .windows) return error.SkipZigTest;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(iog.get(), .{ .sub_path = "source.txt", .data = "old\n" });
    var cwd = try guard.CwdGuard.enter(tmp.dir);
    defer cwd.deinit();
    const resolved: policy.Resolved = .{ .doc = .{ .rules = &.{ .{ .pattern = "denied/**", .effect = .deny }, .{ .pattern = "**", .effect = .allow } } }, .hash_hex = @splat('0'), .has_files = true, .locked = false };
    try std.testing.expectError(error.PolicyDenied, validate(std.testing.allocator, "*** Begin Patch\n*** Add File: early/deep/new.txt\n+new\n*** Update File: source.txt\n*** Move to: denied/moved.txt\n@@\n-old\n+new\n*** End Patch", &resolved, null));
    try std.testing.expectError(error.FileNotFound, tmp.dir.openDir(iog.get(), "early", .{}));
    try std.testing.expectError(error.FileNotFound, tmp.dir.openDir(iog.get(), "denied", .{}));
}

test "native patch preapproval rejects invalid DSL and same-call cancellation before effects" {
    const alloc = std.testing.allocator;
    try std.testing.expectError(error.InvalidPatch, validate(alloc, "not a patch", null, null));
    if (@import("builtin").os.tag != .windows) return error.SkipZigTest;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var cwd = try guard.CwdGuard.enter(tmp.dir);
    defer cwd.deinit();
    const Cancel = struct {
        cancel_src: tools.CancelSrc = .{ .vt = &tools.CancelSrc.Bind(@This(), cancelled).vt },
        fn cancelled(_: *@This()) bool {
            return true;
        }
    };
    var cancel: Cancel = .{};
    try std.testing.expectError(error.Cancelled, validate(alloc, "*** Begin Patch\n*** Add File: cancelled/new.txt\n+new\n*** End Patch", null, &cancel.cancel_src));
    try std.testing.expectError(error.FileNotFound, tmp.dir.openDir(iog.get(), "cancelled", .{}));
}
