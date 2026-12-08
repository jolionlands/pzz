//! The exact gh API routes and rendered sections from github-api.ts.
const std = @import("std");
const plugin = @import("../plugin.zig");
const github = @import("web_access_github.zig");
const uni = @import("web_access_unicode.zig");
const jstext = @import("../../jstext.zig");
const Allocator = std.mem.Allocator;
pub const Error = error{ OutOfMemory, RequestUnsupported };
const mib = 1024 * 1024;

fn run(ctx: *const plugin.Ctx, a: Allocator, argv: []const []const u8, timeout: u64, limit: usize) Error!?[]const u8 {
    if (ctx.canceled()) return null;
    const result = ctx.proc.request(a, .{ .argv = argv, .timeout_ms = timeout, .stdout_limit = limit, .stderr_limit = limit, .cancel = ctx.cancel }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.RequestUnsupported => return error.RequestUnsupported,
        else => return null, // A failed gh command is an unavailable API route in the pin.
    };
    defer result.deinit(a);
    if (result.code != 0 or ctx.canceled()) return null;
    return try uni.jsDecodeUtf8(a, result.stdout);
}

pub fn available(ctx: *const plugin.Ctx, a: Allocator, cache: *github.Cache) Error!bool {
    if (cache.gh_available) |value| return value;
    const ok = (try run(ctx, a, &.{ "gh", "--version" }, 5000, mib)) != null;
    if (!ctx.canceled()) cache.gh_available = ok;
    return ok;
}

fn route(ctx: *const plugin.Ctx, a: Allocator, cache: *github.Cache, path: []const u8, jq: []const u8, timeout: u64, limit: usize) Error!?[]const u8 {
    if (!try available(ctx, a, cache)) return null;
    return run(ctx, a, &.{ "gh", "api", path, "--jq", jq }, timeout, limit);
}
fn trimmed(a: Allocator, s: []const u8) Allocator.Error![]const u8 {
    _ = a;
    return jstext.trim(s);
}
pub fn repoSize(ctx: *const plugin.Ctx, a: Allocator, info: github.Info, cache: *github.Cache) Error!?f64 {
    const path = try std.fmt.allocPrint(a, "repos/{s}/{s}", .{ info.owner, info.repo });
    const stdout = try route(ctx, a, cache, path, ".size", 10_000, mib) orelse return null;
    const text = try trimmed(a, stdout);
    return jstext.parseInt10(text);
}
fn defaultBranch(ctx: *const plugin.Ctx, a: Allocator, info: github.Info, cache: *github.Cache) Error!?[]const u8 {
    const path = try std.fmt.allocPrint(a, "repos/{s}/{s}", .{ info.owner, info.repo });
    const raw = try route(ctx, a, cache, path, ".default_branch", 10_000, mib) orelse return null;
    const text = try trimmed(a, raw);
    return if (text.len == 0) null else text;
}
fn tree(ctx: *const plugin.Ctx, a: Allocator, info: github.Info, cache: *github.Cache, ref: []const u8) Error!?[]const u8 {
    const path = try std.fmt.allocPrint(a, "repos/{s}/{s}/git/trees/{s}?recursive=1", .{ info.owner, info.repo, ref });
    const raw = try route(ctx, a, cache, path, ".tree[].path", 15_000, 5 * mib) orelse return null;
    var lines = std.mem.splitScalar(u8, try trimmed(a, raw), '\n');
    var paths: std.ArrayList([]const u8) = .empty;
    var total: usize = 0;
    while (lines.next()) |line| if (line.len != 0) {
        total += 1;
        if (paths.items.len < 200) try paths.append(a, line);
    };
    if (total == 0) return null;
    const joined = try std.mem.join(a, "\n", paths.items);
    return if (total > 200) try std.fmt.allocPrint(a, "{s}\n... ({d} total entries)", .{ joined, total }) else joined;
}

/// Buffer.from(s, "base64") accepts whitespace, URL alphabet and ignored bytes.
pub fn decodeBase64(a: Allocator, text: []const u8) Allocator.Error![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(a);
    var buffer: u32 = 0;
    var bits: u5 = 0;
    for (text) |c| {
        if (c == '=') break;
        const value: u32 = if (c >= 'A' and c <= 'Z') c - 'A' else if (c >= 'a' and c <= 'z') c - 'a' + 26 else if (c >= '0' and c <= '9') c - '0' + 52 else if (c == '+' or c == '-') 62 else if (c == '/' or c == '_') 63 else continue;
        buffer = (buffer << 6) | value;
        bits += 6;
        if (bits >= 8) {
            bits -= 8;
            try out.append(a, @truncate(buffer >> bits));
        }
        buffer &= (@as(u32, 1) << bits) - 1;
    }
    return out.toOwnedSlice(a);
}
fn decoded(ctx: *const plugin.Ctx, a: Allocator, info: github.Info, cache: *github.Cache, ref: []const u8, file_path: ?[]const u8) Error!?[]const u8 {
    const path = if (file_path) |p| try std.fmt.allocPrint(a, "repos/{s}/{s}/contents/{s}?ref={s}", .{ info.owner, info.repo, p, ref }) else try std.fmt.allocPrint(a, "repos/{s}/{s}/readme?ref={s}", .{ info.owner, info.repo, ref });
    const raw = try route(ctx, a, cache, path, ".content", 10_000, if (file_path != null) 2 * mib else mib) orelse return null;
    const bytes = try decodeBase64(a, raw);
    return try uni.jsDecodeUtf8(a, bytes);
}

pub fn fetch(ctx: *const plugin.Ctx, a: Allocator, info: github.Info, cache: *github.Cache, note: ?[]const u8) Error!?github.Extracted {
    const ref = info.ref orelse (try defaultBranch(ctx, a, info, cache) orelse return null);
    var lines: std.ArrayList([]const u8) = .empty;
    if (note) |n| {
        try lines.append(a, n);
        try lines.append(a, "");
    }
    if (info.kind == .blob and info.path.len != 0) {
        const body = try decoded(ctx, a, info, cache, ref, info.path) orelse return null;
        if (body.len == 0) return null;
        try lines.append(a, try std.fmt.allocPrint(a, "## {s}", .{info.path}));
        const clipped = try uni.jsSlice(a, body, 100_000);
        try lines.append(a, clipped.text);
        if (clipped.truncated) try lines.append(a, "\n[File truncated at 100K chars]");
    } else {
        const tree_text = try tree(ctx, a, info, cache, ref);
        const readme_raw = try decoded(ctx, a, info, cache, ref, null);
        if (tree_text == null and (readme_raw == null or readme_raw.?.len == 0)) return null;
        if (tree_text) |t| {
            try lines.append(a, "## Structure");
            try lines.append(a, t);
            try lines.append(a, "");
        }
        if (readme_raw) |r| if (r.len != 0) {
            const clipped = try uni.jsSlice(a, r, 8192);
            try lines.append(a, "## README.md");
            try lines.append(a, if (clipped.truncated) try std.fmt.allocPrint(a, "{s}\n\n[README truncated at 8K chars]", .{clipped.text}) else clipped.text);
            try lines.append(a, "");
        };
        try lines.append(a, "This is an API-only view. Clone the repo or use `read`/`bash` for deeper exploration.");
    }
    return .{ .title = try github.title(a, info), .content = try std.mem.join(a, "\n", lines.items) };
}
