//! P20: the reviewer's `watchdog_diff` tool (`src/watchdog/diff-tool.js`,
//! pi-subagents 0.73.1). It shows the working tree against the HEAD captured
//! when the reviewer launched, plus untracked paths, bounded to 24000 chars.

const std = @import("std");
const Allocator = std.mem.Allocator;
const prof = @import("subagent_profiles.zig");
const wd = @import("subagent_watchdog.zig");

pub const Error = Allocator.Error;

pub const tool_name = "watchdog_diff";
pub const max_chars: usize = 24_000;
pub const unavailable_baseline = "watchdog_diff unavailable: this cwd has no valid Git HEAD baseline. No diff can be shown; inspect files with independent read-only tools instead.";
const max_untracked: usize = 50;
const head_changed = "Reviewer-launch HEAD changed or is unavailable. Committed changes are unsupported; relaunch the reviewer or supply a diff artifact.";

pub const Baseline = struct { root: []const u8, ref: []const u8 };

/// Text for the model, or an error the tool call fails with.
pub const Result = union(enum) { text: []u8, failure: []u8 };

fn git(a: Allocator, root: []const u8, args: []const []const u8) Error!struct { ok: bool, stdout: []u8, stderr: []u8 } {
    var argv: std.ArrayListUnmanaged([]const u8) = .empty;
    defer argv.deinit(a);
    try argv.appendSlice(a, &.{ "git", "-C", root });
    try argv.appendSlice(a, args);
    const r = try prof.execCapture(a, argv.items, root, &.{}, 30_000);
    return .{ .ok = r.code != null and r.code.? == 0, .stdout = r.stdout, .stderr = r.stderr };
}

/// `captureWatchdogDiffBaseline` (`diff-tool.js:17-27`): HEAD at session start.
pub fn captureBaseline(a: Allocator, cwd: []const u8) Error!?Baseline {
    const top = try git(a, cwd, &.{ "rev-parse", "--show-toplevel" });
    if (!top.ok) return null;
    const head = try git(a, cwd, &.{ "rev-parse", "HEAD" });
    if (!head.ok) return null;
    const root = std.mem.trim(u8, top.stdout, " \t\r\n");
    const ref = std.mem.trim(u8, head.stdout, " \t\r\n");
    if (root.len == 0 or ref.len == 0) return null;
    return .{ .root = root, .ref = ref };
}

/// `validatePath` (`diff-tool.js:28-38`); the error text, or null when fine.
pub fn pathError(path: []const u8) ?[]const u8 {
    const t = std.mem.trim(u8, path, " \t\r\n");
    if (t.len == 0) return null;
    if (t[0] == '-') return "watchdog_diff path must not start with '-'.";
    if (t[0] == '/' or (t.len >= 2 and t[1] == ':') or t[0] == '\\') return "watchdog_diff path must be relative to the repo root.";
    var it = std.mem.tokenizeAny(u8, t, "/\\");
    while (it.next()) |seg| if (std.mem.eql(u8, seg, "..")) return "watchdog_diff path must not contain '..'.";
    return null;
}

/// `bound` (`diff-tool.js:39-45`).
pub fn bound(a: Allocator, text: []const u8) Error![]u8 {
    if (text.len <= max_chars) return a.dupe(u8, text);
    const marker = try std.fmt.allocPrint(a, "\n\n[... {d} characters omitted; call again with a narrower path ...]", .{text.len - max_chars});
    defer a.free(marker);
    const keep = if (max_chars > marker.len) max_chars - marker.len else 0;
    return std.fmt.allocPrint(a, "{s}{s}", .{ text[0..keep], marker });
}

/// `execute` of the tool (`diff-tool.js:62-90`).
pub fn run(a: Allocator, baseline: ?Baseline, path: ?[]const u8, stat: bool, working_tree_at_launch: bool) Error!Result {
    const b = baseline orelse return .{ .text = try a.dupe(u8, unavailable_baseline) };
    var filter: ?[]const u8 = null;
    if (path) |p| {
        if (pathError(p)) |m| return .{ .failure = try a.dupe(u8, m) };
        const t = std.mem.trim(u8, p, " \t\r\n");
        if (t.len > 0) filter = t;
    }
    var dargs: std.ArrayListUnmanaged([]const u8) = .empty;
    defer dargs.deinit(a);
    try dargs.appendSlice(a, &.{ "diff", "--no-color", "--no-ext-diff" });
    if (stat) try dargs.append(a, "--stat");
    try dargs.appendSlice(a, &.{ b.ref, "--" });
    if (filter) |f| try dargs.append(a, f);
    const diff = try git(a, b.root, dargs.items);
    if (!diff.ok) {
        const why = std.mem.trim(u8, diff.stderr, " \t\r\n");
        return .{ .failure = try std.fmt.allocPrint(a, "git diff failed: {s}", .{if (why.len == 0) "unknown error" else why}) };
    }
    var largs: std.ArrayListUnmanaged([]const u8) = .empty;
    defer largs.deinit(a);
    try largs.appendSlice(a, &.{ "ls-files", "--others", "--exclude-standard", "-z", "--" });
    if (filter) |f| try largs.append(a, f);
    const others = try git(a, b.root, largs.items);
    if (working_tree_at_launch) {
        const now = try git(a, b.root, &.{ "rev-parse", "HEAD" });
        if (!now.ok or !std.mem.eql(u8, std.mem.trim(u8, now.stdout, " \t\r\n"), b.ref))
            return .{ .text = try a.dupe(u8, head_changed) };
    }
    var untracked: std.ArrayListUnmanaged([]const u8) = .empty;
    defer untracked.deinit(a);
    if (others.ok) {
        var it = std.mem.splitScalar(u8, others.stdout, 0);
        while (it.next()) |f| if (f.len > 0) try untracked.append(a, f);
    }
    return .{ .text = try render(a, .{
        .diff = diff.stdout,
        .untracked = untracked.items,
        .ref = b.ref,
        .working_tree_at_launch = working_tree_at_launch,
    }) };
}

/// The reviewer's LSP pre-pass text: the LSP status line and the changed files
/// it covers, bounded like the diff tool. Only changed paths are named.
pub fn lspPrepass(a: Allocator, snap: wd.LspSnapshot, changed: []const []const u8) Error![]u8 {
    var out: std.ArrayListUnmanaged(u8) = .empty;
    defer out.deinit(a);
    try out.print(a, "LSP diagnostics: {s} · {s}", .{ if (snap.enabled) "on" else "off", snap.status });
    if (snap.enabled) try out.print(a, " · {d} diagnostics ({d} fresh)", .{ snap.diagnostic_count, snap.fresh_count });
    if (snap.message) |m| try out.print(a, "\n{s}", .{m});
    if (changed.len > 0) try out.appendSlice(a, "\nChanged files covered:");
    for (changed) |f| try out.print(a, "\n {s}", .{f});
    return bound(a, out.items);
}

pub const head_changed_text = head_changed;
pub const unavailable_baseline_text = unavailable_baseline;

pub const PathError = error{ PathStartsWithDash, PathAbsolute, PathParent };

/// `validatePath` as a typed error; null for a blank path, else the trimmed path.
pub fn validatePath(path: []const u8) PathError!?[]const u8 {
    const t = std.mem.trim(u8, path, " \t\r\n");
    if (t.len == 0) return null;
    if (t[0] == '-') return error.PathStartsWithDash;
    if (t[0] == '/' or (t.len >= 2 and t[1] == ':') or t[0] == '\\') return error.PathAbsolute;
    var it = std.mem.tokenizeAny(u8, t, "/\\");
    while (it.next()) |seg| if (std.mem.eql(u8, seg, "..")) return error.PathParent;
    return t;
}

pub const Rendered = struct {
    diff: []const u8,
    untracked: []const []const u8,
    ref: []const u8,
    working_tree_at_launch: bool,
};

/// Text of the tool result from the git outputs (`diff-tool.js:70-88`).
pub fn render(a: Allocator, r: Rendered) Error![]u8 {
    var out: std.ArrayListUnmanaged(u8) = .empty;
    defer out.deinit(a);
    try out.appendSlice(a, std.mem.trimEnd(u8, r.diff, " \t\r\n"));
    if (r.untracked.len > 0) {
        if (out.items.len > 0) try out.appendSlice(a, "\n\n");
        try out.appendSlice(a, "Untracked files (use read to inspect):");
        const shown = @min(r.untracked.len, max_untracked);
        for (r.untracked[0..shown]) |f| {
            try out.appendSlice(a, "\n ");
            try out.appendSlice(a, f);
        }
        if (r.untracked.len > shown) try out.print(a, "\n\n... {d} more untracked files", .{r.untracked.len - shown});
    }
    if (out.items.len == 0) {
        const short = r.ref[0..@min(r.ref.len, 12)];
        return if (r.working_tree_at_launch)
            std.fmt.allocPrint(a, "No working-tree changes against reviewer-launch HEAD {s}. Committed changes are not included.", .{short})
        else
            std.fmt.allocPrint(a, "No changes since baseline {s}.", .{short});
    }
    return bound(a, out.items);
}
