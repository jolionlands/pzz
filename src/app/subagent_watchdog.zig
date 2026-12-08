//! Row P20, part C (`P20-C`): the main watchdog of the owner's `pi-subagents`
//! 0.73.1 package, and its `/subagents-watchdog` command
//! (`src/watchdog/register-main.js`, `runtime.js`, `review.js`).
//!
//! The watchdog is a second model that reviews what the agent just did and
//! pushes findings back. This file carries the review runtime (the state
//! machine `MainWatchdogRuntime`, `runtime.js:38-862`), the emission guard
//! (`emission-guard.js`), the git-backed change signature the boundary review
//! is gated on (`change-signature.js`), the review itself (a read-only run of
//! the model, `review.js`), and the command's texts (`register-main.js`).
//!
//! The runtime is synchronous: the review is a call that returns, with its own
//! deadline, where the package races a promise against a timer. The seams the
//! package's tests inject (`review`, `displayWarning`, `displayUserWarning`,
//! `repoChangeSignature`) are the `Hooks` here.
const std = @import("std");
const builtin = @import("builtin");
const iog = @import("iog");
const paths = @import("subagent_paths.zig");
const prof = @import("subagent_profiles.zig");
const S = @import("subagent_watchdog_settings.zig");
const pi_exec = @import("../core/tools/pi_exec.zig");
const core = @import("../core.zig");
const plugin = @import("../core/tools/plugin.zig");
const jstext = @import("../core/jstext.zig");
const cli = @import("cli.zig");
const config = @import("config.zig");
const runtime = @import("runtime.zig");
const diff_tool = @import("subagent_watchdog_diff.zig");
const lsp_client = @import("subagent_watchdog_lsp.zig");
const pi_format = @import("../core/session/pi_format.zig");

const Allocator = std.mem.Allocator;
const Json = std.json.Value;

pub const Error = Allocator.Error;

/// `MAX_REVIEW_INPUT_CHARS`, `REVIEW_INPUT_HEAD_CHARS` and the separator between
/// deltas (`runtime.js:12-14`).
pub const max_review_input_chars: usize = 24_000;
const review_head_chars: usize = 6_000;
const delta_separator = "\n\n---\n\n";

/// `boundWatchdogReviewText` (`runtime.js:15-23`): over-long text keeps its head
/// and its tail.
pub fn boundText(a: Allocator, text: []const u8, cap: usize) Error![]u8 {
    if (text.len <= cap) return a.dupe(u8, text);
    const head = @min(review_head_chars, cap / 4);
    const marker = try std.fmt.allocPrint(a, "\n\n[... about {d} characters omitted ...]\n\n", .{text.len - cap});
    const tail_len = cap -| head -| marker.len;
    return std.fmt.allocPrint(a, "{s}{s}{s}", .{ text[0..head], marker, text[text.len - tail_len ..] });
}

// ---------------------------------------------------------------------------
// The emission guard (`emission-guard.js`)
// ---------------------------------------------------------------------------

const content_free = [_][]const u8{ "stop", "done", "complete", "completed", "no issue", "no issues", "no concern", "no concerns", "nothing to add", "lgtm", "looks good", "looks good to me", "all good", "ok", "okay", "none", "n a" };

/// `normalizeWatchdogEmissionText` (`emission-guard.js:21-28`): lower case,
/// apostrophes dropped, every run of non-letters and non-digits one space.
pub fn normalizeEmission(a: Allocator, text: []const u8) Error![]u8 {
    var out: std.ArrayListUnmanaged(u8) = .empty;
    var pending_space = false;
    var view = std.unicode.Utf8View.initUnchecked(text);
    var it = view.iterator();
    while (it.nextCodepoint()) |cp| {
        if (cp == '\'' or cp == '`' or cp == 0x2019) continue;
        const keep = cp >= 0x80 or std.ascii.isAlphanumeric(@intCast(cp));
        if (!keep) {
            pending_space = true;
            continue;
        }
        if (pending_space and out.items.len != 0) try out.append(a, ' ');
        pending_space = false;
        if (cp < 0x80) {
            try out.append(a, std.ascii.toLower(@intCast(cp)));
        } else {
            var buf: [4]u8 = undefined;
            const n = std.unicode.utf8Encode(cp, &buf) catch continue;
            try out.appendSlice(a, buf[0..n]);
        }
    }
    return out.toOwnedSlice(a);
}

fn isContentFree(a: Allocator, text: []const u8) Error!bool {
    const n = try normalizeEmission(a, text);
    if (n.len == 0) return true;
    for (content_free) |phrase| {
        if (std.mem.eql(u8, n, phrase)) return true;
    }
    return false;
}

pub const Decision = struct {
    accepted: bool,
    identity: ?[]const u8 = null,
    reason: []const u8 = "",
};

pub const Guard = struct {
    max_warnings: ?u64 = null,
    accepted_count: u64 = 0,
    /// underlying identity -> the severity accepted for it
    seen: std.StringArrayHashMapUnmanaged(S.Severity) = .empty,
    update_identity: ?[]const u8 = null,
    update_severity: ?S.Severity = null,

    pub fn startModelUpdate(self: *Guard) void {
        self.update_identity = null;
        self.update_severity = null;
    }

    pub fn reset(self: *Guard) void {
        self.accepted_count = 0;
        self.seen.clearRetainingCapacity();
        self.startModelUpdate();
    }

    /// `evaluate` (`emission-guard.js:62-91`). `allow_repeat_of` is one
    /// already-accepted identity that may repeat.
    pub fn evaluate(self: *Guard, a: Allocator, w: S.Warning, allow_repeat_of: ?[]const u8) Error!Decision {
        if (try isContentFree(a, w.summary) or try isContentFree(a, w.evidence) or try isContentFree(a, w.recommended_action)) {
            return .{ .accepted = false, .reason = "content-free" };
        }
        const underlying = try std.fmt.allocPrint(a, "{s}\n{s}", .{ try normalizeEmission(a, w.summary), try normalizeEmission(a, w.evidence) });
        const identity = try std.fmt.allocPrint(a, "{s}\n{s}", .{ @tagName(w.severity), underlying });
        const prior = self.seen.get(underlying);
        const escalation = prior != null and prior.? == .concern and w.severity == .blocker;
        if (self.update_identity) |update| {
            const update_escalation = std.mem.eql(u8, update, underlying) and self.update_severity != null and self.update_severity.? == .concern and w.severity == .blocker;
            if (!update_escalation) return .{ .accepted = false, .reason = "update-budget", .identity = identity };
        }
        const repeat = prior != null and allow_repeat_of != null and std.mem.eql(u8, allow_repeat_of.?, identity);
        if (prior != null and !escalation and !repeat) return .{ .accepted = false, .reason = "duplicate", .identity = identity };
        if (self.max_warnings) |max| {
            if (self.accepted_count >= max and !escalation and !repeat) return .{ .accepted = false, .reason = "max-warnings", .identity = identity };
        }
        try self.seen.put(a, underlying, w.severity);
        if (prior == null) self.accepted_count += 1;
        self.update_identity = underlying;
        self.update_severity = w.severity;
        return .{ .accepted = true, .identity = identity };
    }
};

// ---------------------------------------------------------------------------
// The change signature (`change-signature.js`)
// ---------------------------------------------------------------------------

pub const ChangeSignature = struct {
    root: []const u8,
    key: []const u8,
    changed_paths: []const []const u8,
};

/// `ignoredRelPath` (`change-signature.js:67-72`).
fn ignoredPath(rel: []const u8) bool {
    const normalized = if (std.mem.startsWith(u8, rel, "./")) rel[2..] else rel;
    if (std.mem.eql(u8, normalized, ".pi/subagents") or std.mem.eql(u8, normalized, "tmp") or std.mem.eql(u8, normalized, "node_modules")) return true;
    if (std.mem.startsWith(u8, normalized, ".pi/subagents/") or std.mem.startsWith(u8, normalized, "tmp/") or std.mem.startsWith(u8, normalized, "node_modules/")) return true;
    var it = std.mem.splitScalar(u8, normalized, '/');
    while (it.next()) |segment| {
        if (std.mem.eql(u8, segment, ".git") or std.mem.eql(u8, segment, "node_modules")) return true;
    }
    return false;
}

fn gitOutput(a: Allocator, root: []const u8, args: []const []const u8) Error!?[]u8 {
    var argv: std.ArrayListUnmanaged([]const u8) = .empty;
    try argv.appendSlice(a, &.{ "git", "-C", root });
    try argv.appendSlice(a, args);
    const result = try prof.execCapture(a, argv.items, root, &.{}, 30_000);
    if (result.code == null or result.code.? != 0) return null;
    return result.stdout;
}

fn lessString(_: void, left: []const u8, right: []const u8) bool {
    return std.mem.order(u8, left, right) == .lt;
}

/// The repo the cwd lives in, the paths that differ from `HEAD` (tracked,
/// staged or untracked) outside the ignored places, and a digest of their
/// contents: two reviews of one state share a key, and any edit changes it.
/// Null outside a git repository.
pub fn gitChangeSignature(a: Allocator, cwd: []const u8) Error!?ChangeSignature {
    const top = (try gitOutput(a, cwd, &.{ "rev-parse", "--show-toplevel" })) orelse return null;
    const root = std.mem.trim(u8, top, " \t\r\n");
    if (root.len == 0) return null;
    const status = (try gitOutput(a, root, &.{ "status", "--porcelain=v1", "-z", "--untracked-files=all" })) orelse return null;
    var paths_list: std.ArrayListUnmanaged([]const u8) = .empty;
    var parts = std.mem.splitScalar(u8, status, 0);
    while (parts.next()) |entry| {
        if (entry.len < 4) continue;
        const code = entry[0..2];
        const rel = entry[3..];
        // A rename or a copy carries its origin as the next field.
        if (code[0] == 'R' or code[0] == 'C') _ = parts.next();
        if (ignoredPath(rel)) continue;
        try paths_list.append(a, rel);
    }
    std.mem.sort([]const u8, paths_list.items, {}, lessString);
    var hasher = std.crypto.hash.sha2.Sha256.init(.{});
    var budget: usize = 64 * 1024 * 1024;
    for (paths_list.items) |rel| {
        hasher.update(rel);
        hasher.update("\x00");
        const full = try std.fs.path.join(a, &.{ root, rel });
        const file = iog.openFileAbsolute(full, .{ .mode = .read_only }) catch {
            hasher.update("deleted\x00");
            continue;
        };
        defer iog.close(file);
        const bytes = iog.readFileAllocHandle(a, file, @min(budget, 64 * 1024 * 1024)) catch {
            hasher.update("unreadable\x00");
            continue;
        };
        budget -|= bytes.len;
        hasher.update(bytes);
        hasher.update("\x00");
    }
    var digest: [32]u8 = undefined;
    hasher.final(&digest);
    const key = try std.fmt.allocPrint(a, "{x}", .{&digest});
    return .{ .root = root, .key = key, .changed_paths = try paths_list.toOwnedSlice(a) };
}

// ---------------------------------------------------------------------------
// The turn delta (`turn-delta.js`)
// ---------------------------------------------------------------------------

fn appendValue(a: Allocator, out: *std.ArrayListUnmanaged(u8), value: Json, indent: []const u8) Error!void {
    switch (value) {
        .string => |s| try out.appendSlice(a, s),
        .null => try out.appendSlice(a, "null"),
        .bool => |b| try out.appendSlice(a, if (b) "true" else "false"),
        .integer => |i| try out.print(a, "{d}", .{i}),
        .float => |f| try out.print(a, "{d}", .{f}),
        .number_string => |s| try out.appendSlice(a, s),
        .array => |items| {
            for (items.items, 0..) |item, i| {
                if (i != 0) try out.append(a, '\n');
                try out.print(a, "{s}- ", .{indent});
                const deeper = try std.fmt.allocPrint(a, "{s}  ", .{indent});
                try appendValue(a, out, item, deeper);
            }
        },
        .object => |map| {
            var it = map.iterator();
            var first = true;
            while (it.next()) |entry| {
                if (!first) try out.append(a, '\n');
                first = false;
                const item = entry.value_ptr.*;
                if (item == .string and std.mem.indexOfScalar(u8, item.string, '\n') != null) {
                    try out.print(a, "{s}{s}:\n{s}", .{ indent, entry.key_ptr.*, item.string });
                } else {
                    try out.print(a, "{s}{s}: ", .{ indent, entry.key_ptr.* });
                    const deeper = try std.fmt.allocPrint(a, "{s}  ", .{indent});
                    try appendValue(a, out, item, deeper);
                }
            }
        },
    }
}

/// `textFromContent` (`turn-delta.js:2-28`).
fn contentText(a: Allocator, content: ?Json) Error![]u8 {
    var out: std.ArrayListUnmanaged(u8) = .empty;
    const value = content orelse return out.toOwnedSlice(a);
    switch (value) {
        .string => |s| try out.appendSlice(a, s),
        .array => |items| {
            var first = true;
            for (items.items) |block| {
                var piece: []const u8 = "";
                if (block == .string) piece = block.string else if (block == .object) {
                    const kind = if (block.object.get("type")) |t| (if (t == .string) t.string else "") else "";
                    if (std.mem.eql(u8, kind, "text")) {
                        if (block.object.get("text")) |t| if (t == .string) {
                            piece = t.string;
                        };
                    } else if (std.mem.eql(u8, kind, "thinking")) {
                        if (block.object.get("thinking")) |t| if (t == .string) {
                            piece = try std.fmt.allocPrint(a, "Thinking:\n{s}", .{t.string});
                        };
                    } else if (std.mem.eql(u8, kind, "toolCall")) {
                        const name = if (block.object.get("name")) |n| (if (n == .string) n.string else "") else "";
                        const args = block.object.get("input") orelse block.object.get("args") orelse block.object.get("arguments");
                        piece = try formatToolCall(a, name, args);
                    } else if (block.object.get("content")) |c| {
                        if (c == .string) piece = c.string;
                    }
                }
                if (piece.len == 0) continue;
                if (!first) try out.append(a, '\n');
                first = false;
                try out.appendSlice(a, piece);
            }
        },
        .null => {},
        else => try appendValue(a, &out, value, ""),
    }
    return out.toOwnedSlice(a);
}

fn redactEditWrite(a: Allocator, value: Json) Error!Json {
    if (value == .array) {
        var arr = std.json.Array.init(a);
        for (value.array.items) |item| try arr.append(try redactEditWrite(a, item));
        return .{ .array = arr };
    }
    if (value != .object) return value;
    var out: std.json.ObjectMap = .empty;
    var it = value.object.iterator();
    while (it.next()) |entry| {
        const key = entry.key_ptr.*;
        const item = entry.value_ptr.*;
        if (item == .string and (std.mem.eql(u8, key, "oldText") or std.mem.eql(u8, key, "newText") or std.mem.eql(u8, key, "content"))) {
            try out.put(a, key, .{ .string = try std.fmt.allocPrint(a, "[omitted {d} chars; use tool result diff]", .{item.string.len}) });
        } else try out.put(a, key, try redactEditWrite(a, item));
    }
    return .{ .object = out };
}

/// `formatToolCall` (`turn-delta.js:62-70`).
fn formatToolCall(a: Allocator, name: []const u8, input: ?Json) Error![]u8 {
    const tool = if (name.len != 0) name else "tool";
    var args: std.ArrayListUnmanaged(u8) = .empty;
    const value = input orelse Json{ .object = .empty };
    const shown = if (std.mem.eql(u8, tool, "edit") or std.mem.eql(u8, tool, "write")) try redactEditWrite(a, value) else value;
    try appendValue(a, &args, shown, "");
    return std.fmt.allocPrint(a, "Tool call: {s}\nArguments:\n{s}", .{ tool, args.items });
}

/// `formatWatchdogReviewMessage` (`turn-delta.js:105-127`) for the messages a
/// `turn_end` carries; null for a message that adds nothing.
pub fn formatMessage(a: Allocator, message: Json) Error!?[]u8 {
    if (message != .object) return null;
    const role = if (message.object.get("role")) |r| (if (r == .string) r.string else "") else "";
    if (std.mem.eql(u8, role, "custom")) {
        if (message.object.get("customType")) |c| if (c == .string and std.mem.eql(u8, c.string, "subagent_watchdog_warning")) return null;
    }
    if (std.mem.eql(u8, role, "assistant")) {
        const text = try contentText(a, message.object.get("content"));
        var out: std.ArrayListUnmanaged(u8) = .empty;
        if (text.len != 0) try out.print(a, "Assistant:\n{s}", .{text}) else try out.appendSlice(a, "Assistant: (no text)");
        if (message.object.get("stopReason")) |s| if (s == .string and std.mem.eql(u8, s.string, "stop")) try out.appendSlice(a, "\nAssistant stop: stop");
        return try out.toOwnedSlice(a);
    }
    if (std.mem.eql(u8, role, "toolResult") or std.mem.eql(u8, role, "tool")) {
        const name = if (message.object.get("toolName")) |n| (if (n == .string) n.string else "tool") else "tool";
        const failed = if (message.object.get("isError")) |e| (e == .bool and e.bool) else false;
        var out: std.ArrayListUnmanaged(u8) = .empty;
        try out.print(a, "Tool result: {s}", .{name});
        if (failed) try out.appendSlice(a, "\nError: tool reported an error");
        var diff: ?[]const u8 = null;
        if (!failed) {
            if (message.object.get("details")) |d| if (d == .object) {
                if (d.object.get("diff")) |x| if (x == .string) {
                    diff = x.string;
                };
            };
        }
        if (diff) |text| {
            try out.print(a, "\nDiff:\n{s}", .{text});
        } else {
            const body = try contentText(a, message.object.get("content"));
            if (body.len != 0) try out.print(a, "\n{s}\n{s}", .{ if (failed) "Output:" else "Result:", body });
        }
        return try out.toOwnedSlice(a);
    }
    if (std.mem.eql(u8, role, "user")) {
        const text = try contentText(a, message.object.get("content"));
        if (text.len == 0) return null;
        return try std.fmt.allocPrint(a, "User:\n{s}", .{text});
    }
    return null;
}

/// `formatWatchdogTurnDelta` (`turn-delta.js:128-150`) for one `turn_end`.
pub fn formatTurnDelta(a: Allocator, include_prompt: bool, user_prompt: ?[]const u8, event: Json) Error![]u8 {
    var sections: std.ArrayListUnmanaged([]const u8) = .empty;
    if (include_prompt) {
        if (user_prompt) |prompt| {
            if (std.mem.trim(u8, prompt, " \t\r\n").len != 0) try sections.append(a, try std.fmt.allocPrint(a, "User prompt:\n{s}", .{prompt}));
        }
    }
    if (event == .object) {
        if (event.object.get("message")) |m| if (try formatMessage(a, m)) |text| try sections.append(a, text);
        if (event.object.get("toolResults")) |results| if (results == .array) {
            for (results.array.items) |r| if (try formatMessage(a, r)) |text| try sections.append(a, text);
        };
    }
    return std.mem.join(a, delta_separator, sections.items);
}

/// `messageIndicatesRepoEdit` (`change-signature.js:216-232`): a tool result of
/// `edit`, `write` or `apply_patch`, or a `bash` call that is not a read.
pub fn eventIndicatesRepoEdit(event: Json) bool {
    if (event != .object) return false;
    const results = event.object.get("toolResults") orelse return false;
    if (results != .array) return false;
    for (results.array.items) |r| {
        if (r != .object) continue;
        const name = if (r.object.get("toolName")) |n| (if (n == .string) n.string else "") else "";
        if (std.mem.eql(u8, name, "edit") or std.mem.eql(u8, name, "write") or std.mem.eql(u8, name, "apply_patch")) return true;
    }
    return false;
}

// ---------------------------------------------------------------------------
// The runtime
// ---------------------------------------------------------------------------

pub const Status = enum {
    idle,
    queued,
    reviewing,
    waiting_at_agent_end,
    stale,
    failed,

    pub fn label(self: Status) []const u8 {
        return switch (self) {
            .idle => "idle",
            .queued => "queued",
            .reviewing => "reviewing",
            .waiting_at_agent_end => "waiting at agent end",
            .stale => "stale",
            .failed => "failed",
        };
    }
};

pub const Clarification = struct { question: []const u8, evidence: []const u8 };

/// What a review hands back (`WatchdogReviewResult`, `review.js`).
pub const ReviewOutput = struct {
    stop_reason: ?[]const u8 = null,
    error_message: ?[]const u8 = null,
    clarification: ?Clarification = null,
};

pub const ReviewResult = union(enum) {
    done: ReviewOutput,
    /// The review ran past its deadline.
    timeout,
    /// The review failed before it answered (the message is the package's).
    failed: []const u8,
};

pub const ReviewRequest = struct {
    delta: []const u8,
    epoch: u64,
    review_id: u64,
    has_scope: bool,
    allow_clarification: bool,
    timeout_ms: u64,
};

pub const DeliverAs = enum { default, steer, follow_up };
pub const Delivery = struct {
    kind: enum { warning, clarification } = .warning,
    deliver_as: DeliverAs = .default,
    /// Omitted differs from false while streaming (Pi agent-session.js:1856).
    trigger_turn: ?bool = null,
    /// §6 R-07: where the finding came from. A child's own watchdog records the
    /// child as its source (`childWarningDetails`, `register-child.js:32-39`),
    /// which is what the parent's delivery uses to mark the message.
    origin: Origin = .main,

    pub const Origin = enum { main, child };
};

/// The seams of the runtime. A null display seam drops the message.
pub const Hooks = struct {
    context: ?*anyopaque = null,
    review: *const fn (context: ?*anyopaque, rt: *Runtime, req: ReviewRequest) ReviewResult,
    review_description: []const u8 = "real model review",
    display_warning: ?*const fn (context: ?*anyopaque, w: S.Warning, how: Delivery) void = null,
    display_user_warning: ?*const fn (context: ?*anyopaque, w: S.Warning) void = null,
    display_clarification: ?*const fn (context: ?*anyopaque, text: []const u8) void = null,
    change_signature: ?*const fn (context: ?*anyopaque, a: Allocator, cwd: []const u8) ?ChangeSignature = null,
    collect_lsp: ?*const fn (context: ?*anyopaque, a: Allocator, root: []const u8, changed_paths: []const []const u8) LspSnapshot = null,
};

pub const LspSnapshot = struct {
    enabled: bool,
    status: []const u8,
    provider: ?[]const u8 = null,
    diagnostic_count: usize = 0,
    fresh_count: usize = 0,
    message: ?[]const u8 = null,
};

pub const Snapshot = struct {
    status: Status,
    enabled: bool,
    config: S.Config,
    config_ok: bool,
    errors: []const S.ConfigError,
    sources: []const S.SourceInfo,
    buffered_deltas: usize,
    session_override: ?bool,
    session_model: ?SessionModel,
    last_warning: ?S.Warning,
    last_error: ?[]const u8,
    failed_reviews: u64,
    stale_reviews: u64,
    review_description: []const u8,
    boundary_repeats: u64,
    stalemate: bool,
    changed_paths: []const []const u8,
    lsp: LspSnapshot,
};

pub const SessionModel = struct {
    model: ?[]const u8 = null,
    thinking: ?S.Thinking = null,
};

pub const Runtime = struct {
    arena: std.heap.ArenaAllocator,
    /// What the settings resolve to. It is rebuilt on every event, as the
    /// package re-reads its settings on every event, so it is reset each time
    /// instead of growing with the session.
    config_arena: std.heap.ArenaAllocator,
    agent_dir: []const u8,
    cwd: []const u8,
    hooks: Hooks,
    config: S.Resolved,
    session_enabled: ?bool = null,
    session_model: ?SessionModel = null,
    status: Status = .idle,
    pending: std.ArrayListUnmanaged([]const u8) = .empty,
    pending_chars: usize = 0,
    guard: Guard = .{},
    epoch: u64 = 0,
    review_counter: u64 = 0,
    active_review: ?u64 = null,
    active_warning: ?S.Warning = null,
    /// How the accepted warning is to be delivered (`Delivery` of its tool call).
    active_delivery: Delivery = .{},
    reviewing: bool = false,
    waiting_at_agent_end: bool = false,
    disposed: bool = false,
    include_prompt_in_next: bool = false,
    user_prompt: ?[]const u8 = null,
    last_warning: ?S.Warning = null,
    last_error: ?[]const u8 = null,
    last_review_input_digest: ?[32]u8 = null,
    turn_start_signature: ?ChangeSignature = null,
    last_reviewed_key: ?[]const u8 = null,
    changed_paths: []const []const u8 = &.{},
    observed_edit: bool = false,
    tool_results_this_run: u64 = 0,
    last_boundary_identity: ?[]const u8 = null,
    boundary_repeats: u64 = 0,
    stalemate: bool = false,
    failed_reviews: u64 = 0,
    stale_reviews: u64 = 0,
    asked_this_prompt: bool = false,
    scope_prompts: std.ArrayListUnmanaged(struct { prompt: []const u8, at: []const u8 }) = .empty,
    lsp_snapshot: ?LspSnapshot = null,

    /// `new MainWatchdogRuntime(options)` (`runtime.js:95-112`).
    pub fn init(parent: Allocator, agent_dir: []const u8, cwd: []const u8, hooks: Hooks) Error!*Runtime {
        const self = try parent.create(Runtime);
        errdefer parent.destroy(self);
        self.* = .{ .arena = std.heap.ArenaAllocator.init(parent), .config_arena = std.heap.ArenaAllocator.init(parent), .agent_dir = "", .cwd = "", .hooks = hooks, .config = undefined };
        errdefer self.config_arena.deinit();
        const a = self.arena.allocator();
        self.agent_dir = try a.dupe(u8, agent_dir);
        self.cwd = try a.dupe(u8, cwd);
        self.config = try S.resolve(self.config_arena.allocator(), self.agent_dir, self.cwd, null);
        self.guard.max_warnings = self.config.config.max_warnings;
        self.turn_start_signature = self.currentSignature(self.cwd);
        if (self.turn_start_signature) |sig| self.last_reviewed_key = sig.key;
        return self;
    }

    pub fn deinit(self: *Runtime) void {
        const parent = self.arena.child_allocator;
        self.config_arena.deinit();
        self.arena.deinit();
        parent.destroy(self);
    }

    fn alloc(self: *Runtime) Allocator {
        return self.arena.allocator();
    }

    /// `isEnabled` (`runtime.js:454-456`).
    pub fn isEnabled(self: *const Runtime) bool {
        return self.config.ok and self.config.config.main.enabled;
    }

    /// `refreshConfig` (`runtime.js:121-149`): the session's override is a patch
    /// over the settings files.
    pub fn refreshConfig(self: *Runtime, cwd: []const u8) Error!void {
        const a = self.alloc();
        if (!std.mem.eql(u8, self.cwd, cwd)) self.cwd = try a.dupe(u8, cwd);
        const was_enabled = self.isEnabled();
        // The settings of the last refresh go; nothing keeps a slice of them.
        _ = self.config_arena.reset(.retain_capacity);
        const ca = self.config_arena.allocator();
        var session: ?std.json.ObjectMap = null;
        if (self.session_enabled != null or self.session_model != null) {
            var root: std.json.ObjectMap = .empty;
            var main: std.json.ObjectMap = .empty;
            if (self.session_enabled) |enabled| {
                try root.put(ca, "enabled", .{ .bool = enabled });
                try main.put(ca, "enabled", .{ .bool = enabled });
            }
            if (self.session_model) |m| {
                if (m.model) |model| try main.put(ca, "model", .{ .string = model });
                if (m.thinking) |t| switch (t) {
                    .unset => {},
                    .off => try main.put(ca, "thinking", .{ .bool = false }),
                    .level => |l| try main.put(ca, "thinking", .{ .string = l }),
                };
            }
            try root.put(ca, "main", .{ .object = main });
            session = root;
        }
        self.config = try S.resolve(ca, self.agent_dir, self.cwd, session);
        if (self.config.config.max_warnings != self.guard.max_warnings) {
            self.guard = .{ .max_warnings = self.config.config.max_warnings };
        }
        if (was_enabled and !self.isEnabled()) self.invalidateActive();
    }

    pub fn setSessionEnabled(self: *Runtime, enabled: bool, cwd: []const u8) Error!Snapshot {
        self.session_enabled = enabled;
        self.reset(.{});
        try self.refreshConfig(cwd);
        return self.snapshot(null);
    }

    /// `setSessionModel` (`runtime.js:156-169`): `.keep` leaves a field,
    /// `.remove` clears it.
    pub fn setSessionModel(self: *Runtime, model: S.Change, thinking: S.Change, cwd: []const u8) Error!Snapshot {
        var next = self.session_model orelse SessionModel{};
        switch (model) {
            .keep => {},
            .remove => next.model = null,
            .set => |m| next.model = try self.alloc().dupe(u8, m),
            .set_off => {},
        }
        switch (thinking) {
            .keep => {},
            .remove => next.thinking = null,
            .set => |t| next.thinking = .{ .level = try self.alloc().dupe(u8, t) },
            .set_off => next.thinking = .off,
        }
        self.session_model = if (next.model == null and next.thinking == null) null else next;
        self.reset(.{});
        try self.refreshConfig(cwd);
        return self.snapshot(null);
    }

    pub fn clearSessionModel(self: *Runtime, cwd: []const u8) Error!Snapshot {
        self.session_model = null;
        self.reset(.{});
        try self.refreshConfig(cwd);
        return self.snapshot(null);
    }

    pub const ResetOptions = struct {
        clear_review_input_signature: bool = false,
        clear_scope: bool = false,
        reset_change_signature: bool = false,
        clear_lsp: bool = false,
    };

    /// `reset` (`runtime.js:184-216`).
    pub fn reset(self: *Runtime, options: ResetOptions) void {
        self.epoch += 1;
        self.status = .idle;
        self.pending.clearRetainingCapacity();
        self.pending_chars = 0;
        self.reviewing = false;
        self.waiting_at_agent_end = false;
        self.active_review = null;
        self.active_warning = null;
        self.include_prompt_in_next = false;
        self.user_prompt = null;
        self.last_error = null;
        self.changed_paths = &.{};
        self.observed_edit = false;
        self.tool_results_this_run = 0;
        if (options.clear_lsp) self.lsp_snapshot = null;
        if (options.clear_scope) self.scope_prompts.clearRetainingCapacity();
        if (options.clear_review_input_signature) self.last_review_input_digest = null;
        if (options.reset_change_signature) self.resetBaseline(true);
        self.guard.reset();
    }

    pub fn dispose(self: *Runtime) void {
        self.disposed = true;
        self.epoch += 1;
        self.status = .idle;
        self.pending.clearRetainingCapacity();
        self.reviewing = false;
        self.waiting_at_agent_end = false;
        self.active_review = null;
        self.last_review_input_digest = null;
        self.lsp_snapshot = null;
        self.scope_prompts.clearRetainingCapacity();
    }

    fn invalidateActive(self: *Runtime) void {
        self.epoch += 1;
        self.status = .idle;
        self.pending.clearRetainingCapacity();
        self.pending_chars = 0;
        self.reviewing = false;
        self.waiting_at_agent_end = false;
        self.active_review = null;
        self.active_warning = null;
    }

    /// `bindSession` (`runtime.js:113-120`).
    pub fn bindSession(self: *Runtime, cwd: []const u8) Error!void {
        self.session_enabled = null;
        self.session_model = null;
        try self.refreshConfig(cwd);
        self.reset(.{ .clear_review_input_signature = true, .reset_change_signature = true, .clear_lsp = true, .clear_scope = true });
        self.resetBoundaryRepeats();
    }

    fn currentSignature(self: *Runtime, cwd: []const u8) ?ChangeSignature {
        if (!self.isEnabled()) return null;
        const hook = self.hooks.change_signature orelse return null;
        return hook(self.hooks.context, self.alloc(), cwd);
    }

    fn resetBaseline(self: *Runtime, reviewed: bool) void {
        self.turn_start_signature = self.currentSignature(self.cwd);
        if (reviewed) {
            self.last_reviewed_key = if (self.turn_start_signature) |sig| sig.key else null;
        } else if (self.last_reviewed_key == null) {
            if (self.turn_start_signature) |sig| self.last_reviewed_key = sig.key;
        }
        self.changed_paths = if (self.turn_start_signature) |sig| sig.changed_paths else &.{};
        self.observed_edit = false;
    }

    fn resetBoundaryRepeats(self: *Runtime) void {
        self.last_boundary_identity = null;
        self.boundary_repeats = 0;
        self.stalemate = false;
    }

    /// `handleBeforeAgentStart` (`runtime.js:239-257`).
    pub fn beforeAgentStart(self: *Runtime, prompt: ?[]const u8, cwd: []const u8) Error!void {
        if (self.disposed) return;
        self.reset(.{});
        self.asked_this_prompt = false;
        self.resetBoundaryRepeats();
        try self.refreshConfig(cwd);
        self.user_prompt = if (prompt) |p| try self.alloc().dupe(u8, p) else null;
        if (self.user_prompt) |p| {
            if (std.mem.trim(u8, p, " \t\r\n").len != 0) {
                self.include_prompt_in_next = true;
                try self.addScopePrompt(p);
            }
        }
        self.resetBaseline(false);
    }

    /// `WatchdogScopeArtifact.addPrompt` (`scope.js`): the last eight prompts,
    /// two thousand characters each, sixteen thousand in all.
    fn addScopePrompt(self: *Runtime, prompt: []const u8) Error!void {
        const a = self.alloc();
        const text = std.mem.trim(u8, prompt, " \t\r\n");
        if (text.len == 0) return;
        const cut = if (text.len > 2000) text[0..2000] else text;
        const at = pi_format.isoFromUnixMs(iog.unixMilli());
        try self.scope_prompts.append(a, .{ .prompt = try a.dupe(u8, cut), .at = try a.dupe(u8, &at) });
        while (self.scope_prompts.items.len > 8) _ = self.scope_prompts.orderedRemove(0);
        var total: usize = 0;
        for (self.scope_prompts.items) |entry| total += entry.prompt.len;
        while (self.scope_prompts.items.len > 1 and total > 16_000) {
            total -= self.scope_prompts.items[0].prompt.len;
            _ = self.scope_prompts.orderedRemove(0);
        }
    }

    fn scopeBlock(self: *Runtime) Error![]const u8 {
        if (!self.config.config.scope_enabled or self.scope_prompts.items.len == 0) return "";
        const a = self.alloc();
        var out: std.ArrayListUnmanaged(u8) = .empty;
        try out.appendSlice(a, "Current scope:\nThe following real user prompts are the current scope record, newest last. Side questions are additive, not scope drift or cancellation of older objectives; only explicit changes supersede requirements. Use watchdog_warn for evidence-backed reminders of forgotten authorized work, not dependencies still pending or explicit holds. The orchestrator owns task tracking. Flag unauthorized work as category 'scope-drift'.");
        for (self.scope_prompts.items, 0..) |entry, index| {
            try out.print(a, "\n\nScope prompt {d} ({s}):\n{s}", .{ index + 1, entry.at, entry.prompt });
        }
        return out.toOwnedSlice(a);
    }

    fn appendBounded(self: *Runtime, delta: []const u8) Error!void {
        const a = self.alloc();
        const entry = std.mem.trim(u8, delta, " \t\r\n");
        if (entry.len == 0) return;
        const bounded = if (entry.len > max_review_input_chars) try boundText(a, entry, max_review_input_chars) else try a.dupe(u8, entry);
        try self.pending.append(a, bounded);
        self.pending_chars += bounded.len;
        while (self.pending.items.len > 1 and self.pending_chars + (self.pending.items.len - 1) * delta_separator.len > max_review_input_chars) {
            const removed = self.pending.orderedRemove(0);
            self.pending_chars -= removed.len;
        }
    }

    /// `handleTurnEnd` (`runtime.js:258-285`): the turn's messages join the delta.
    pub fn turnEnd(self: *Runtime, event: Json, cwd: []const u8) Error!void {
        if (self.disposed) return;
        try self.refreshConfig(cwd);
        if (!self.isEnabled()) return;
        if (eventIndicatesRepoEdit(event)) self.observed_edit = true;
        var scratch = std.heap.ArenaAllocator.init(self.arena.child_allocator);
        defer scratch.deinit();
        const delta = try formatTurnDelta(scratch.allocator(), self.include_prompt_in_next, self.user_prompt, event);
        self.include_prompt_in_next = false;
        if (std.mem.trim(u8, delta, " \t\r\n").len == 0) return;
        try self.appendBounded(delta);
        if (!self.reviewing and !self.waiting_at_agent_end) self.status = .queued;
    }

    /// `handleToolResult` (`runtime.js:293-311`): the cadence review.
    pub fn toolResult(self: *Runtime, cwd: []const u8) Error!void {
        if (self.disposed) return;
        try self.refreshConfig(cwd);
        if (!self.isEnabled()) return;
        const every = self.config.config.cadence_every orelse return;
        self.tool_results_this_run += 1;
        if (self.tool_results_this_run % every != 0) return;
        if (self.reviewing or self.waiting_at_agent_end) return;
        const delta = try self.buildInput(null, "");
        if (std.mem.trim(u8, delta, " \t\r\n").len == 0) return;
        const outcome = try self.reviewDelta(delta, self.config.config.agent_end_timeout_ms, .{ .correction = true });
        if (outcome == .timeout) {
            self.stale_reviews += 1;
            self.status = .stale;
            self.markLastStale();
        } else if (self.status == .reviewing) {
            self.status = if (self.pending.items.len != 0) .queued else .idle;
        }
    }

    /// `buildReviewInput` (`runtime.js:790-809`).
    fn buildInput(self: *Runtime, sig: ?ChangeSignature, lsp_block: []const u8) Error![]const u8 {
        const a = self.alloc();
        const input = try std.mem.join(a, delta_separator, self.pending.items);
        const scope = try self.scopeBlock();
        var changes: []const u8 = "";
        if (sig) |s| {
            if (s.changed_paths.len != 0) {
                var out: std.ArrayListUnmanaged(u8) = .empty;
                try out.appendSlice(a, "Changed repo paths:");
                for (s.changed_paths[0..@min(s.changed_paths.len, 200)]) |p| try out.print(a, "\n- {s}", .{p});
                changes = try out.toOwnedSlice(a);
            }
        }
        var pieces: std.ArrayListUnmanaged([]const u8) = .empty;
        for ([_][]const u8{ scope, changes, lsp_block }) |piece| if (piece.len != 0) try pieces.append(a, piece);
        if (pieces.items.len == 0) return boundText(a, input, max_review_input_chars);
        const max_context = max_review_input_chars / 2;
        const max_piece = @max(1000, max_context / pieces.items.len);
        var bounded: std.ArrayListUnmanaged([]const u8) = .empty;
        for (pieces.items) |piece| {
            try bounded.append(a, if (piece.len > max_piece) try std.fmt.allocPrint(a, "{s}\n- ...", .{piece[0 .. max_piece - 6]}) else piece);
        }
        const context = try std.mem.join(a, delta_separator, bounded.items);
        const separator: usize = if (input.len != 0) delta_separator.len else 0;
        const budget = max_review_input_chars -| context.len -| separator;
        const body = if (budget == 0) "" else try boundText(a, input, budget);
        var parts: std.ArrayListUnmanaged([]const u8) = .empty;
        if (context.len != 0) try parts.append(a, context);
        if (body.len != 0) try parts.append(a, body);
        return std.mem.join(a, delta_separator, parts.items);
    }

    fn markLastStale(self: *Runtime) void {
        if (self.last_warning) |*w| {
            if (w.state != null and std.mem.eql(u8, w.state.?, "displayed")) return;
            w.stale = true;
            w.state = "stale";
        }
    }

    fn fail(self: *Runtime, message: []const u8) void {
        self.failed_reviews += 1;
        self.last_error = self.alloc().dupe(u8, message) catch message;
        self.status = .failed;
        self.pending.clearRetainingCapacity();
        self.pending_chars = 0;
    }

    fn warningMeetsThreshold(self: *Runtime, w: S.Warning) bool {
        return self.config.config.severity_threshold == .concern or w.severity == .blocker;
    }

    fn repeatableIdentity(self: *Runtime) ?[]const u8 {
        return if (self.waiting_at_agent_end and !self.stalemate) self.last_boundary_identity else null;
    }

    fn routeWarning(self: *Runtime, w: S.Warning, how: Delivery) void {
        if (w.importance == .high) {
            if (self.hooks.display_warning) |hook| hook(self.hooks.context, w, how);
        } else if (self.hooks.display_user_warning) |hook| hook(self.hooks.context, w);
    }

    /// `acceptWarning` (`runtime.js:478-492`): the review's `watchdog_warn`.
    pub fn acceptWarning(self: *Runtime, epoch: u64, review_id: u64, w: S.Warning) Error!bool {
        return self.acceptWarningHow(epoch, review_id, w, .{});
    }

    /// `acceptWarning` with the delivery the reviewer's tool call asked for.
    pub fn acceptWarningHow(self: *Runtime, epoch: u64, review_id: u64, w: S.Warning, how: Delivery) Error!bool {
        if (self.disposed or self.epoch != epoch or self.active_review == null or self.active_review.? != review_id) return false;
        if (!self.isEnabled() or !self.warningMeetsThreshold(w)) return false;
        const decision = try self.guard.evaluate(self.alloc(), w, self.repeatableIdentity());
        if (!decision.accepted) return false;
        var details = w;
        details.state = "candidate";
        details.identity = decision.identity;
        self.last_warning = details;
        self.active_warning = details;
        self.active_delivery = how;
        return true;
    }

    /// `displayBoundaryWarning` (`runtime.js:493-507`), for the LSP findings.
    pub fn displayBoundaryWarning(self: *Runtime, w: S.Warning) Error!bool {
        if (!self.isEnabled() or !self.warningMeetsThreshold(w)) return false;
        const decision = try self.guard.evaluate(self.alloc(), w, self.repeatableIdentity());
        if (!decision.accepted) return false;
        var details = w;
        details.state = "displayed";
        details.identity = decision.identity;
        self.deliverBoundary(details, .{});
        return true;
    }

    /// `deliverBoundaryWarning` (`runtime.js:649-664`): the same finding from
    /// consecutive boundaries is a stalemate, shown held.
    fn deliverBoundary(self: *Runtime, details: S.Warning, how: Delivery) void {
        const identity = details.identity orelse "";
        if (self.last_boundary_identity != null and std.mem.eql(u8, self.last_boundary_identity.?, identity)) {
            self.boundary_repeats += 1;
        } else {
            self.last_boundary_identity = identity;
            self.boundary_repeats = 1;
        }
        const stalemate = self.boundary_repeats >= self.config.config.stalemate_repeats;
        var delivered = details;
        if (stalemate) {
            delivered.state = "stalemate";
            delivered.stalemate_repeats = self.boundary_repeats;
        }
        self.stalemate = stalemate;
        self.last_warning = delivered;
        var delivery = how;
        if (stalemate) delivery.trigger_turn = false;
        self.routeWarning(delivered, delivery);
    }

    /// `displayAcceptedReviewWarning` (`runtime.js:632-646`).
    fn displayAccepted(self: *Runtime, correction: bool) void {
        const accepted = self.active_warning orelse return;
        var details = accepted;
        details.state = "displayed";
        if (correction) {
            self.last_warning = details;
            self.routeWarning(details, .{ .deliver_as = .steer });
            return;
        }
        self.deliverBoundary(details, self.active_delivery);
    }

    /// `displayRecordedWarning` (`runtime.js:409-413`): the `test` command.
    pub fn displayRecorded(self: *Runtime, w: S.Warning) void {
        var details = w;
        details.state = "displayed";
        self.last_warning = details;
        self.routeWarning(details, .{});
    }

    pub const Outcome = union(enum) { stale, timeout, completed, clarification: Clarification };

    const ReviewOptions = struct { correction: bool = false, allow_clarification: bool = false };

    /// `reviewDelta` (`runtime.js:556-631`).
    fn reviewDelta(self: *Runtime, delta: []const u8, timeout_ms: u64, options: ReviewOptions) Error!Outcome {
        if (self.reviewing or self.disposed) return .stale;
        self.reviewing = true;
        const epoch = self.epoch;
        self.review_counter += 1;
        const id = self.review_counter;
        self.active_review = id;
        self.active_warning = null;
        self.status = .reviewing;
        const allow = options.allow_clarification and self.hooks.display_clarification != null and
            self.config.config.clarification and !self.asked_this_prompt and !self.stalemate;
        defer {
            if (self.epoch == epoch and self.active_review != null and self.active_review.? == id) {
                self.reviewing = false;
                self.active_review = null;
                self.active_warning = null;
            }
        }
        const result = self.hooks.review(self.hooks.context, self, .{
            .delta = delta,
            .epoch = epoch,
            .review_id = id,
            .has_scope = (try self.scopeBlock()).len != 0,
            .allow_clarification = allow,
            .timeout_ms = timeout_ms,
        });
        const out = switch (result) {
            .timeout => return .timeout,
            .failed => |message| {
                if (self.epoch == epoch and self.active_review != null and self.active_review.? == id) {
                    self.fail(try std.fmt.allocPrint(self.alloc(), "Watchdog review failed: {s}", .{message}));
                    return .completed;
                }
                return .stale;
            },
            .done => |value| value,
        };
        if (self.epoch != epoch or self.active_review == null or self.active_review.? != id) return .stale;
        if (allow and self.config.config.clarification) {
            if (out.clarification) |c| {
                const stop_ok = out.stop_reason == null or std.mem.eql(u8, out.stop_reason.?, "stop");
                if (stop_ok and self.active_warning == null) {
                    const question = jstext.trim(c.question);
                    const evidence = jstext.trim(c.evidence);
                    if (question.len != 0 and evidence.len != 0) {
                        self.asked_this_prompt = true;
                        return .{ .clarification = .{ .question = try boundText(self.alloc(), question, 1000), .evidence = try boundText(self.alloc(), evidence, 2000) } };
                    }
                }
            }
        }
        if (out.stop_reason) |reason| {
            if (!std.mem.eql(u8, reason, "stop")) {
                const detail = if (out.error_message) |m| (if (jstext.trim(m).len != 0) try std.fmt.allocPrint(self.alloc(), " {s}", .{try boundText(self.alloc(), jstext.trim(m), 600)}) else "") else "";
                self.fail(try std.fmt.allocPrint(self.alloc(), "Watchdog review ended with stop reason '{s}'.{s}", .{ reason, detail }));
                return .completed;
            }
        }
        self.displayAccepted(options.correction);
        return .completed;
    }

    /// `resolveReviewChangeSignature` (`runtime.js:686-700`).
    fn reviewSignature(self: *Runtime, current: ?ChangeSignature) Error!?ChangeSignature {
        if (current) |sig| {
            self.changed_paths = sig.changed_paths;
            if (self.turn_start_signature) |start| if (std.mem.eql(u8, sig.key, start.key)) return null;
            if (sig.changed_paths.len == 0) return null;
            return sig;
        }
        if (!self.observed_edit) return null;
        const key = try std.fmt.allocPrint(self.alloc(), "observed-edit:{d}:{d}:{d}", .{ self.epoch, self.review_counter, self.pending_chars });
        return .{ .root = self.cwd, .key = key, .changed_paths = &.{} };
    }

    /// `handleAgentEnd` (`runtime.js:312-400`): the boundary review, gated on the
    /// repo having changed since the last review.
    pub fn agentEnd(self: *Runtime, cwd: []const u8) Error!void {
        if (self.disposed) return;
        try self.refreshConfig(cwd);
        if (!self.isEnabled()) return;
        const signature = try self.reviewSignature(self.currentSignature(cwd));
        const known = signature != null and self.last_reviewed_key != null and std.mem.eql(u8, signature.?.key, self.last_reviewed_key.?);
        if (known or signature == null) {
            self.pending.clearRetainingCapacity();
            self.pending_chars = 0;
            if (known or self.status == .queued) self.status = .idle;
            return;
        }
        self.waiting_at_agent_end = true;
        const epoch = self.epoch;
        self.guard.startModelUpdate();
        self.lsp_snapshot = self.lspSnapshotFor(signature);
        const delta = try self.buildInput(signature, "");
        self.pending.clearRetainingCapacity();
        self.pending_chars = 0;
        if (std.mem.trim(u8, delta, " \t\r\n").len == 0) {
            self.waiting_at_agent_end = false;
            if (self.status == .queued) self.status = .idle;
            return;
        }
        const digest = digestOf(delta);
        const outcome = try self.reviewDelta(delta, self.config.config.agent_end_timeout_ms, .{ .allow_clarification = true });
        if (self.epoch != epoch or !self.waiting_at_agent_end) return;
        self.waiting_at_agent_end = false;
        switch (outcome) {
            .timeout => {
                self.stale_reviews += 1;
                self.invalidateActive();
                self.status = .stale;
                self.markLastStale();
            },
            .completed, .clarification => {
                if (self.status != .failed and self.status != .stale) {
                    self.last_review_input_digest = digest;
                    if (signature) |sig| self.last_reviewed_key = sig.key;
                    self.changed_paths = if (signature) |sig| sig.changed_paths else &.{};
                    self.status = .idle;
                    if (outcome == .clarification) {
                        if (self.hooks.display_clarification) |hook| {
                            const c = outcome.clarification;
                            const text = try std.fmt.allocPrint(self.alloc(), "Main watchdog clarification:\n{s}\nEvidence: {s}\nConsider this missing context as you continue the task. This is not approval, permission, or a warning. The reviewer has yielded; no reply or follow-up review is required.", .{ c.question, c.evidence });
                            hook(self.hooks.context, text);
                        }
                    }
                }
            },
            .stale => {},
        }
    }

    /// The LSP pre-pass (`collectLspDiagnostics`, `runtime.js:701-756`): calls
    /// `hooks.collect_lsp` when installed, else runs pz's built-in AST/JSON
    /// diagnostic pass over changed `.zig`/`.json` files and falls back to
    /// `unavailable` when no changed file is covered.
    fn lspSnapshotFor(self: *Runtime, signature: ?ChangeSignature) LspSnapshot {
        const cfg = self.config.config;
        if (!cfg.lsp_enabled) return .{ .enabled = false, .status = "disabled" };
        const sig = signature orelse return .{ .enabled = true, .status = "skipped" };
        if (sig.changed_paths.len == 0) return .{ .enabled = true, .status = "skipped" };
        if (self.hooks.collect_lsp) |hook| {
            return hook(self.hooks.context, self.alloc(), sig.root, sig.changed_paths);
        }
        if (lsp_client.collect(self.alloc(), sig.root, sig.changed_paths, cfg.lsp_timeout_ms)) |snap| {
            return snap;
        }
        return collectBuiltinDiagnostics(self.alloc(), sig.root, sig.changed_paths);
    }

    /// Built-in zero-dependency syntax diagnostic pass for changed `.zig` and
    /// `.json` files under `root`. Falls back to `unavailable` if no changed
    /// file could be checked.
    pub fn collectBuiltinDiagnostics(a: Allocator, root: []const u8, changed_paths: []const []const u8) LspSnapshot {
        const max_file_bytes: usize = 4 * 1024 * 1024;
        const max_lines: usize = 20;
        var checked: usize = 0;
        var diag_count: usize = 0;
        var lines_shown: usize = 0;
        var buf: std.ArrayListUnmanaged(u8) = .empty;

        for (changed_paths) |rel| {
            const is_zig = std.ascii.endsWithIgnoreCase(rel, ".zig");
            const is_json = std.ascii.endsWithIgnoreCase(rel, ".json");
            if (!is_zig and !is_json) continue;
            const full = if (std.fs.path.isAbsolute(rel))
                rel
            else
                std.fs.path.join(a, &.{ root, rel }) catch continue;
            const file = iog.openFileAbsolute(full, .{ .mode = .read_only }) catch continue;
            defer iog.close(file);
            const bytes = iog.readFileAllocHandle(a, file, max_file_bytes) catch continue;
            checked += 1;

            if (is_zig) {
                const src_z = a.allocSentinel(u8, bytes.len, 0) catch continue;
                @memcpy(src_z, bytes);
                var tree = std.zig.Ast.parse(a, src_z, .{}) catch continue;
                defer tree.deinit(a);
                for (tree.errors) |err| {
                    diag_count += 1;
                    if (lines_shown < max_lines) {
                        const loc = tree.tokenLocation(0, err.token);
                        if (buf.items.len != 0) buf.append(a, '\n') catch {};
                        buf.print(a, "{s}:{d}:{d}: {s}", .{ rel, loc.line + 1, loc.column + 1, @tagName(err.tag) }) catch {};
                        lines_shown += 1;
                    }
                }
            } else if (is_json) {
                var parsed = std.json.parseFromSlice(std.json.Value, a, bytes, .{}) catch |err| {
                    diag_count += 1;
                    if (lines_shown < max_lines) {
                        if (buf.items.len != 0) buf.append(a, '\n') catch {};
                        buf.print(a, "{s}: invalid JSON ({s})", .{ rel, @errorName(err) }) catch {};
                        lines_shown += 1;
                    }
                    continue;
                };
                parsed.deinit();
            }
        }

        if (checked == 0) {
            return .{ .enabled = true, .status = "unavailable", .message = "no language server provider is available in pz" };
        }
        if (diag_count > lines_shown) {
            buf.print(a, "\n... {d} more diagnostics", .{diag_count - lines_shown}) catch {};
        }
        return .{
            .enabled = true,
            .status = "ready",
            .provider = "pz-builtin-ast",
            .diagnostic_count = diag_count,
            .fresh_count = diag_count,
            .message = if (buf.items.len != 0) buf.items else null,
        };
    }

    /// `getSnapshot` (`runtime.js:414-441`).
    pub fn snapshot(self: *Runtime, cwd: ?[]const u8) Snapshot {
        if (cwd) |dir| self.refreshConfig(dir) catch {};
        const enabled_lsp = self.isEnabled() and self.config.config.lsp_enabled;
        return .{
            .status = self.status,
            .enabled = self.isEnabled(),
            .config = self.config.config,
            .config_ok = self.config.ok,
            .errors = self.config.errors,
            .sources = self.config.sources,
            .buffered_deltas = self.pending.items.len,
            .session_override = self.session_enabled,
            .session_model = self.session_model,
            .last_warning = self.last_warning,
            .last_error = self.last_error,
            .failed_reviews = self.failed_reviews,
            .stale_reviews = self.stale_reviews,
            .review_description = self.hooks.review_description,
            .boundary_repeats = self.boundary_repeats,
            .stalemate = self.stalemate,
            .changed_paths = self.changed_paths,
            .lsp = self.lsp_snapshot orelse LspSnapshot{ .enabled = enabled_lsp, .status = if (enabled_lsp) "skipped" else "disabled" },
        };
    }
};

fn digestOf(text: []const u8) [32]u8 {
    var out: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(text, &out, .{});
    return out;
}

// ---------------------------------------------------------------------------
// The review (`review.js`)
// ---------------------------------------------------------------------------

/// Borrowed only while the owning run's configuration guard is installed.
pub const ReviewSignal = struct {
    cancel: ?*core.loop.CancelSrc = null,
    abort_slot: ?*core.providers.AbortSlot = null,
};

/// What the review needs of the run.
pub const ReviewEnv = struct {
    models: S.ModelCtx = .{},
    thinking_level: ?[]const u8 = null,
    probe: prof.ProbeSpec = .{},
    env: paths.Env = .{},
    /// The owning run's request signal (review.js:298-310).
    cancel: ?*core.loop.CancelSrc = null,
    abort_slot: ?*core.providers.AbortSlot = null,
};

/// `buildWatchdogSystemPrompt` (`review.js:158-176`). The reviewer is an
/// embedded run that reports through the `watchdog_warn` tool.
pub fn systemPrompt(a: Allocator, cwd: []const u8, has_scope: bool, guidance: []const u8) Error![]u8 {
    var out: std.ArrayListUnmanaged(u8) = .empty;
    try out.appendSlice(a, "You are the main-session subagent watchdog for Pi.\n");
    try out.appendSlice(a, "Review only the supplied parent turn delta. Inspect repository files only when needed to verify a concrete concern.\n");
    if (has_scope) try out.appendSlice(a, "Use the Current scope record alongside supplied activity evidence; an unrelated user question does not cancel older authorized work.\n");
    try out.appendSlice(a, "You are read-only. You may use read, grep, find, and ls. Do not edit files, run shell commands, spawn agents, or mutate state.\n");
    try out.appendSlice(a, "Report each warning by calling the `watchdog_warn` tool (severity concern|blocker, importance low|medium|high, summary, evidence, recommended_action, category). Warnings in your final answer text are ignored. Call `watchdog_diff` to see the working tree against the HEAD captured when you launched.\n");
    try out.appendSlice(a, "Emit only actionable concerns or blockers: missed user constraints, correctness risks, test gaps that matter, unsafe changes, stale facts, loop risks, or scope drift.\n");
    try out.appendSlice(a, "Do not emit nits, style preferences, unsupported guesses, informational notes, praise, or summaries.\n");
    try out.appendSlice(a, "If the turn is clean, report no warning and end normally.\n");
    try out.appendSlice(a, "Use severity='blocker' only when the issue should stop acceptance until addressed; otherwise use severity='concern'.");
    if (guidance.len != 0) try out.print(a, "\n\nStanding instructions from WATCHDOG.md (project first, then user):\n{s}", .{guidance});
    try out.print(a, "\n\n<cwd>\n{s}\n</cwd>", .{cwd});
    return out.toOwnedSlice(a);
}

/// `loadWatchdogGuidance` (`guidance.js`): `WATCHDOG.md` of the project's
/// `.pi` directory, then of the agent directory, read fresh, capped.
pub fn loadGuidance(a: Allocator, agent_dir: []const u8, cwd: []const u8, enabled: bool) Error![]u8 {
    if (!enabled) return a.dupe(u8, "");
    var parts: std.ArrayListUnmanaged([]const u8) = .empty;
    const files = [_][]const u8{ try std.fs.path.join(a, &.{ cwd, ".pi", "WATCHDOG.md" }), try std.fs.path.join(a, &.{ agent_dir, "WATCHDOG.md" }) };
    for (files) |path| {
        const file = iog.openFileAbsolute(path, .{ .mode = .read_only }) catch continue;
        defer iog.close(file);
        const bytes = iog.readFileAllocHandle(a, file, 1024 * 1024) catch continue;
        const text = std.mem.trim(u8, bytes, " \t\r\n");
        if (text.len != 0) try parts.append(a, text);
    }
    const joined = try std.mem.join(a, "\n\n", parts.items);
    return if (joined.len > 8000) joined[0..8000] else joined;
}

/// `buildReviewPrompt` (`review.js:177-187`).
fn reviewPrompt(a: Allocator, req: ReviewRequest, model: []const u8, thinking: []const u8, lsp: ?LspSnapshot, changed: []const []const u8) Error![]u8 {
    const prepass = if (lsp) |snap| try diff_tool.lspPrepass(a, snap, changed) else "";
    const lsp_block = if (prepass.len != 0) try std.fmt.allocPrint(a, "\n\n<lsp_prepass>\n{s}\n</lsp_prepass>", .{prepass}) else "";
    const ask_line: []const u8 = if (req.allow_clarification) " When missing orchestrator context prevents a concrete judgment, you may call `watchdog_ask` once; it ends the review." else "";
    return std.fmt.allocPrint(a, "Review this parent-session turn delta for subagent-watchdog-worthy issues.\n\nReview id: {d}; epoch: {d}; review model: {s}; thinking: {s}.\n\nReport each qualifying concern or blocker by calling `watchdog_warn`. Report nothing when clean.{s}{s}\n\n<turn_delta>\n\n{s}\n\n</turn_delta>", .{ req.review_id, req.epoch, model, thinking, ask_line, lsp_block, req.delta });
}

pub const Selection = struct { model: []const u8, thinking: []const u8 };

/// `resolveWatchdogReviewModel` (`review.js:93-130`): the configured model, or
/// the session's own.
pub fn reviewModel(a: Allocator, env: ReviewEnv, cfg: S.Config) Error!S.Result(Selection) {
    if (cfg.main.model) |configured| {
        const resolved = switch (try S.resolveModelInput(a, env.models, configured)) {
            .ok => |r| r,
            .err => return .{ .err = try std.fmt.allocPrint(a, "Configured watchdog model '{s}' did not match exactly one authenticated available model. Use provider/model or configure credentials for the intended provider.", .{configured}) },
        };
        const thinking: []const u8 = resolved.thinking orelse switch (cfg.main.thinking) {
            .level => |l| l,
            else => "off",
        };
        return .{ .ok = .{ .model = resolved.model, .thinking = thinking } };
    }
    const current = env.models.current orelse return .{ .err = "Main watchdog review cannot run because the current Pi session model is unavailable and subagents.watchdog.main.model is not configured." };
    const thinking: []const u8 = switch (cfg.main.thinking) {
        .level => |l| l,
        .off => "off",
        .unset => env.thinking_level orelse "off",
    };
    return .{ .ok = .{ .model = try std.fmt.allocPrint(a, "{s}/{s}", .{ current.provider, current.id }), .thinking = thinking } };
}

/// One review's side of the reviewer's tools: the diff baseline captured at
/// launch, the runtime the warnings go to and the child's findings.
const ReviewBridge = struct {
    rt: *Runtime,
    req: ReviewRequest,
    baseline: ?diff_tool.Baseline,
    child: ChildRuntime,
    mu: std.Io.Mutex = .init,
    deadline_ms: i64,
    timed_out: bool = false,
    /// The review may use `watchdog_ask` (main clarification is on, eligible boundary).
    allow_ask: bool = false,
    /// The question the reviewer yielded with; the review ends after it.
    asked: ?Clarification = null,
    terminal: ReviewOutput = .{ .stop_reason = "stop" },

    fn askTool(ctx: ?*anyopaque, alloc: Allocator, question: []const u8, evidence: []const u8) anyerror!plugin.Outcome {
        const self: *ReviewBridge = @ptrCast(@alignCast(ctx.?));
        try self.mu.lock(iog.get());
        defer self.mu.unlock(iog.get());
        if (!self.allow_ask or self.asked != null or self.rt.active_warning != null) return outcome(alloc, "watchdog_ask is not available in this review.", true);
        const q = jstext.trim(question);
        const e = jstext.trim(evidence);
        if (q.len == 0 or e.len == 0) return outcome(alloc, "watchdog_ask needs a question and evidence.", true);
        self.asked = .{ .question = try boundText(self.rt.alloc(), q, 1000), .evidence = try boundText(self.rt.alloc(), e, 2000) };
        return outcome(alloc, "Question recorded. The review ends here; do not reply.", false);
    }

    fn outcome(alloc: Allocator, text: []const u8, is_err: bool) Allocator.Error!plugin.Outcome {
        return .{ .text = try alloc.dupe(u8, text), .is_err = is_err };
    }

    fn beforeTool(ctx: ?*anyopaque, _: []const u8, _: core.tools.Call) anyerror!?[]const u8 {
        const self: *ReviewBridge = @ptrCast(@alignCast(ctx.?));
        self.mu.lockUncancelable(iog.get());
        defer self.mu.unlock(iog.get());
        if (self.asked != null) return error.WatchdogReviewYielded;
        return null;
    }

    fn diffTool(ctx: ?*anyopaque, alloc: Allocator, path: ?[]const u8, stat: bool) anyerror!plugin.Outcome {
        const self: *ReviewBridge = @ptrCast(@alignCast(ctx.?));
        const result = try diff_tool.run(alloc, self.baseline, path, stat, true);
        return switch (result) {
            .text => |t| .{ .text = t },
            .failure => |t| .{ .text = t, .is_err = true },
        };
    }

    fn warnTool(ctx: ?*anyopaque, alloc: Allocator, warn: plugin.WatchdogWarn) anyerror!plugin.Outcome {
        const self: *ReviewBridge = @ptrCast(@alignCast(ctx.?));
        try self.mu.lock(iog.get());
        defer self.mu.unlock(iog.get());
        if (self.asked != null) return outcome(alloc, "The review yielded for clarification.", true);
        const sev = std.mem.trim(u8, warn.severity, " \t\r\n");
        if (!std.mem.eql(u8, sev, "blocker") and !std.mem.eql(u8, sev, "concern")) return outcome(alloc, "watchdog_warn severity must be concern or blocker.", true);
        var seen: ?Delivery = null;
        const w = warnFromTool(self.rt.alloc(), .{
            .category = warn.category orelse "other",
            .evidence = warn.evidence,
            .recommended_action = warn.recommended_action,
            .summary = warn.summary,
            .importance = warn.importance,
            .blocker = std.mem.eql(u8, sev, "blocker"),
        }, &seen) catch |err| switch (err) {
            error.InvalidWarning => return outcome(alloc, "watchdog_warn arguments are invalid.", true),
            else => |e| return e,
        };
        var recorded = w;
        recorded.source = "main";
        recorded.severity = if (std.mem.eql(u8, sev, "blocker")) .blocker else .concern;
        const accepted = try self.rt.acceptWarningHow(self.req.epoch, self.req.review_id, recorded, seen orelse .{});
        if (!accepted) return outcome(alloc, "Watchdog warning was not accepted (duplicate, below threshold or stale review).", false);
        self.child.recordFinding(.{ .category = recorded.category, .evidence = recorded.evidence }) catch |err| switch (err) {
            error.Stopped => {},
            else => |e| return e,
        };
        return outcome(alloc, "Watchdog warning accepted.", false);
    }

    fn finish(ctx: ?*anyopaque, turn: *const core.loop.CompletedTurn) anyerror!?core.loop.TurnDecision {
        const self: *ReviewBridge = @ptrCast(@alignCast(ctx.?));
        // Terminal bookkeeping must survive cancellation of the finished turn.
        self.mu.lockUncancelable(iog.get());
        defer self.mu.unlock(iog.get());
        // review.js:312-317 inspects the final assistant, not successful
        // completion of agent.prompt(). Keep the error text beyond the hook.
        self.terminal = .{
            .stop_reason = switch (turn.stop_reason) {
                .err => "error",
                .canceled => "aborted",
                .max_out => "length",
                .done, .tool => "stop",
            },
            .error_message = if (turn.error_message.len != 0) try self.rt.alloc().dupe(u8, turn.error_message) else null,
        };
        return null;
    }

    fn prepare(ctx: ?*anyopaque, _: *const core.loop.PrepareRequest) anyerror!?core.loop.RequestUpdate {
        const self: *ReviewBridge = @ptrCast(@alignCast(ctx.?));
        self.mu.lockUncancelable(iog.get());
        defer self.mu.unlock(iog.get());
        if (self.asked != null) return error.WatchdogReviewYielded;
        if (iog.unixMilli() >= self.deadline_ms) {
            self.timed_out = true;
            return error.WatchdogReviewTimeout;
        }
        return null;
    }
};

/// Replaces `name` of the parsed environment the way the probe's overlay does.
///
/// The overlay is the child process environment of a probe (`prof.ProbeSpec`);
/// the embedded review runs in this process, so every variable the parsed
/// environment carries has to be replaced here too. `USERPROFILE` matters most on
/// Windows: `pi_agent_dir.homeDir` reads Node's home there, so a review whose
/// overlay names only `HOME` would resolve Pi's agent directory against the
/// real user profile, start native, and refuse the reviewer's `--tools` list.
fn applyEnvOverlay(alloc: Allocator, env: *config.Env, overlay: []const paths.EnvVar) Allocator.Error!void {
    for (overlay) |entry| {
        const field: *?[]const u8 = if (std.mem.eql(u8, entry.name, "HOME"))
            &env.home
        else if (std.mem.eql(u8, entry.name, "USERPROFILE"))
            &env.userprofile
        else if (std.mem.eql(u8, entry.name, "APPDATA"))
            &env.appdata
        else if (std.mem.eql(u8, entry.name, "PI_CODING_AGENT_DIR"))
            &env.pi_coding_agent_dir
        else if (std.mem.eql(u8, entry.name, "PI_PACKAGE_DIR"))
            &env.pi_package_dir
        else if (std.mem.eql(u8, entry.name, "PZ_NATIVE"))
            &env.pz_native
        else
            continue;
        const fresh: ?[]const u8 = if (entry.value) |v| try alloc.dupe(u8, v) else null;
        if (field.*) |old| alloc.free(old);
        field.* = fresh;
        if (std.mem.eql(u8, entry.name, "HOME")) {
            if (env.raw_home) |old| alloc.free(old);
            env.raw_home = if (entry.value) |v| try alloc.dupe(u8, v) else null;
        }
    }
}

var temp_counter: std.atomic.Value(u32) = std.atomic.Value(u32).init(0);

/// Writes `bytes` to a new file of the temp directory; null when that fails.
fn writeTempFile(a: Allocator, bytes: []const u8) ?[]u8 {
    const tmp = pi_exec.tempDir(a) catch return null;
    const n = temp_counter.fetchAdd(1, .monotonic);
    const path = std.fmt.allocPrint(a, "{s}{c}pi-subagents-watchdog-{d}-{d}.md", .{ tmp, std.fs.path.sep, iog.unixMilli(), n }) catch return null;
    const file = iog.createFileAbsolute(path, .{ .truncate = true }) catch return null;
    defer iog.close(file);
    iog.fileWriteAll(file, bytes) catch return null;
    return path;
}

/// The review through the run's own binary in print mode, read-only
/// (`runWatchdogAttempt`, `review.js:210-300`).
pub fn childReview(env: ReviewEnv, rt: *Runtime, req: ReviewRequest) ReviewResult {
    const a = rt.alloc();
    const selection = switch (reviewModel(a, env, rt.config.config) catch return .{ .failed = "out of memory" }) {
        .ok => |s| s,
        .err => |m| return .{ .failed = m },
    };
    const guidance = loadGuidance(a, rt.agent_dir, rt.cwd, rt.config.config.guidance_watchdog_md) catch return .{ .failed = "out of memory loading watchdog guidance" };
    const system = systemPrompt(a, rt.cwd, req.has_scope, guidance) catch return .{ .failed = "out of memory" };
    const prompt = reviewPrompt(a, req, selection.model, selection.thinking, rt.lsp_snapshot, rt.changed_paths) catch return .{ .failed = "out of memory" };
    // review.js:301-302 does not start a provider request after its signal ended.
    if (env.cancel) |cancel| if (cancel.isCanceled()) return .{ .done = .{ .stop_reason = "aborted" } };
    // The system prompt goes in a file: `--system-prompt` reads its value as a
    // path first, and a prompt of this length is no path.
    const prompt_path = writeTempFile(a, system) orelse return .{ .failed = "The watchdog's system prompt could not be written." };
    defer std.Io.Dir.deleteFileAbsolute(iog.get(), prompt_path) catch |e| std.log.warn("watchdog prompt file {s} not removed: {s}", .{ prompt_path, @errorName(e) });
    // The reviewer is an embedded run of this process: the read-only built-ins
    // plus the internal watchdog tools, no session or package extensions.
    const tool_names = if (req.allow_clarification) "read,grep,find,ls,watchdog_diff,watchdog_warn,watchdog_ask" else "read,grep,find,ls,watchdog_diff,watchdog_warn";
    const argv = [_][]const u8{ "--mode", "json", "--prompt", prompt, "--model", selection.model, "--thinking", selection.thinking, "--tools", tool_names, "--no-session", "--no-skills", "--no-extensions", "--no-context-files", "--system-prompt", prompt_path };
    var penv = config.Env.fromProcess(a) catch return .{ .failed = "out of memory" };
    defer penv.deinit(a);
    applyEnvOverlay(a, &penv, env.probe.env) catch return .{ .failed = "out of memory" };
    var cmd = cli.parse(a, iog.cwd(), &argv, penv) catch |err| return .{ .failed = std.fmt.allocPrint(a, "The watchdog review command line was refused: {s}", .{@errorName(err)}) catch "out of memory" };
    defer cmd.deinit(a);
    const run_cmd = switch (cmd) {
        .run => |r| r,
        else => return .{ .failed = "The watchdog review command line did not name a run." },
    };
    const baseline = diff_tool.captureBaseline(a, rt.cwd) catch return .{ .failed = "out of memory" };
    var bridge = ReviewBridge{
        .rt = rt,
        .req = req,
        .baseline = baseline,
        .child = ChildRuntime.init(a, .{ .run_id = "watchdog-review", .agent = "watchdog" }),
        .deadline_ms = iog.unixMilli() + @as(i64, @intCast(@min(req.timeout_ms, std.math.maxInt(i32)))),
    };
    defer bridge.child.deinit();
    bridge.allow_ask = req.allow_clarification;
    const wd_bridge = plugin.WatchdogBridge{ .context = &bridge, .diff_fn = ReviewBridge.diffTool, .warn_fn = ReviewBridge.warnTool, .ask_fn = if (req.allow_clarification) ReviewBridge.askTool else null };
    var sink: std.Io.Writer.Allocating = .init(a);
    defer sink.deinit();
    const names = reviewerToolNames();
    const names_ask = [_][]const u8{ "read", "grep", "find", "ls", "watchdog_diff", "watchdog_warn", "watchdog_ask" };
    const sid = runtime.execWithRunHooks(a, run_cmd, null, &sink.writer, .{
        .context = &bridge,
        .cancel = env.cancel,
        .abort_slot = env.abort_slot,
        .watchdog = &wd_bridge,
        .before_tool = ReviewBridge.beforeTool,
        .tool_execution_sequential = true,
        .plugins = if (req.allow_clarification) names_ask[4..] else names[4..],
        .agent = .{ .context = &bridge, .prepare_request = ReviewBridge.prepare, .finish_turn = ReviewBridge.finish },
    }) catch |err| {
        if (bridge.timed_out) return .timeout;
        // review.js:309-310 gives an actual request abort precedence over a question.
        if (err == error.Canceled) {
            if (env.cancel) |cancel| if (cancel.isCanceled()) return .{ .done = .{ .stop_reason = "aborted" } };
        }
        if (bridge.asked) |q| return .{ .done = .{ .clarification = q } };
        return .{ .done = .{ .stop_reason = "error", .error_message = @errorName(err) } };
    };
    a.free(sid);
    if (bridge.terminal.stop_reason) |reason| {
        if (std.mem.eql(u8, reason, "aborted")) return .{ .done = bridge.terminal };
    }
    // A question asked in the reviewer's last turn ends the review the same way.
    if (bridge.asked) |q| return .{ .done = .{ .clarification = q } };
    return .{ .done = bridge.terminal };
}

// ---------------------------------------------------------------------------
// The command (`register-main.js:197-533`)
// ---------------------------------------------------------------------------

// ---------------------------------------------------------------------------
// The per-child runtime, `watchdog_warn`, the reviewer toolset
// (`child-status.js`, `register-child.js`, `review.js`)
// ---------------------------------------------------------------------------

pub const ChildStatus = enum { idle, reviewing_or_warned, stopped };

pub const ChildIdentity = struct { run_id: []const u8, agent: []const u8 };

pub const Finding = struct { category: []const u8, evidence: []const u8 };

/// One child's watchdog state: its findings (`CHILD_WATCHDOG_WARNING_LIMIT` of
/// them are kept) and whether its watchdog was stopped with the child.
pub const ChildRuntime = struct {
    pub const warning_limit: usize = 20;
    gpa: Allocator,
    id: ChildIdentity,
    mu: std.Io.Mutex = .init,
    list: std.ArrayListUnmanaged(Finding) = .empty,
    stopped: bool = false,

    pub fn init(gpa: Allocator, id: ChildIdentity) ChildRuntime {
        return .{ .gpa = gpa, .id = id };
    }

    pub fn deinit(self: *ChildRuntime) void {
        for (self.list.items) |f| self.freeFinding(f);
        self.list.deinit(self.gpa);
    }

    fn freeFinding(self: *ChildRuntime, f: Finding) void {
        self.gpa.free(f.category);
        self.gpa.free(f.evidence);
    }

    pub const Snapshot = struct {
        status: ChildStatus,
        findings: []Finding,

        pub fn deinit(self: *@This(), a: Allocator) void {
            for (self.findings) |f| {
                a.free(f.category);
                a.free(f.evidence);
            }
            a.free(self.findings);
            self.* = undefined;
        }
    };

    fn statusLocked(self: *const ChildRuntime) ChildStatus {
        if (self.stopped) return .stopped;
        return if (self.list.items.len == 0) .idle else .reviewing_or_warned;
    }

    pub fn status(self: *ChildRuntime) error{LockFailed}!ChildStatus {
        self.mu.lock(iog.get()) catch return error.LockFailed;
        defer self.mu.unlock(iog.get());
        return self.statusLocked();
    }

    /// Deep copies status and every finding under one lock. No slice borrowed
    /// from the mutable runtime escapes; the caller owns the returned snapshot.
    pub fn snapshot(self: *ChildRuntime, a: Allocator) (Allocator.Error || error{LockFailed})!ChildRuntime.Snapshot {
        self.mu.lock(iog.get()) catch return error.LockFailed;
        defer self.mu.unlock(iog.get());
        const findings = try a.alloc(Finding, self.list.items.len);
        errdefer a.free(findings);
        var copied: usize = 0;
        errdefer for (findings[0..copied]) |f| {
            a.free(f.category);
            a.free(f.evidence);
        };
        for (self.list.items, 0..) |f, i| {
            const category = try a.dupe(u8, f.category);
            errdefer a.free(category);
            const evidence = try a.dupe(u8, f.evidence);
            findings[i] = .{ .category = category, .evidence = evidence };
            copied += 1;
        }
        return .{ .status = self.statusLocked(), .findings = findings };
    }

    /// Stops the runtime; later findings are refused with error.Stopped.
    pub fn stop(self: *ChildRuntime) error{LockFailed}!void {
        self.mu.lock(iog.get()) catch return error.LockFailed;
        defer self.mu.unlock(iog.get());
        self.stopped = true;
    }

    pub fn recordFinding(self: *ChildRuntime, f: Finding) (Allocator.Error || error{ Stopped, LockFailed })!void {
        self.mu.lock(iog.get()) catch return error.LockFailed;
        defer self.mu.unlock(iog.get());
        if (self.stopped) return error.Stopped;
        const category = try self.gpa.dupe(u8, f.category);
        errdefer self.gpa.free(category);
        const evidence = try self.gpa.dupe(u8, f.evidence);
        errdefer self.gpa.free(evidence);
        if (self.list.items.len >= warning_limit) self.freeFinding(self.list.orderedRemove(0));
        try self.list.append(self.gpa, .{ .category = category, .evidence = evidence });
    }
};

pub const warning_categories = [_][]const u8{ "correctness", "missed-constraint", "test-gap", "unsafe-change", "scope-drift", "stale-fact", "loop-risk", "other" };

/// §6 R-07: one launched child's watchdog. The package registers a child
/// runtime per child (`registerChildWatchdog`, `register-child.js:41-123`): a
/// runtime configured for the child (`childResolvedConfig`, `:10-30`), the
/// child's own finding list (`ChildRuntime`, `child-status.js:2`) and the
/// boundary review its feed gets at the child's `agent_end` (`:104-114`).
pub const ChildWatchdog = struct {
    gpa: Allocator,
    /// The child's runtime: its own settings (`childResolvedConfig`) and its
    /// own review (`reviewChangesOnly: true`, `register-child.js:56`).
    rt: *Runtime,
    /// The child's findings, `CHILD_WATCHDOG_WARNING_LIMIT` of them
    /// (`child-status.js:2`).
    child: ChildRuntime,
    /// The repo the child works in: its change signature is the review trigger.
    cwd: []const u8,

    /// Builds the child's runtime. `hooks.context` is the caller's: the
    /// runtime's callbacks reach it, and its `review` is what reviews the
    /// child (`createMainWatchdogReview`, `register-child.js:52-55`).
    pub fn init(parent: Allocator, agent_dir: []const u8, cwd: []const u8, id: ChildIdentity, hooks: Hooks) Error!*ChildWatchdog {
        const self = try parent.create(ChildWatchdog);
        errdefer parent.destroy(self);
        const rt = try Runtime.init(parent, agent_dir, cwd, hooks);
        errdefer rt.deinit();
        self.* = .{
            .gpa = parent,
            .rt = rt,
            .child = ChildRuntime.init(parent, id),
            .cwd = try rt.alloc().dupe(u8, cwd),
        };
        return self;
    }

    pub fn deinit(self: *ChildWatchdog) void {
        const gpa = self.gpa;
        self.child.deinit();
        self.rt.deinit();
        gpa.destroy(self);
    }

    /// The child's boundary (`handleAgentEnd` for a child,
    /// `register-child.js:104-114`): the feed the parent collected is the
    /// child's turn delta, the review is gated on the repo having changed
    /// since the child's launch (`reviewChangesOnly`), and clarification is
    /// allowed (`allow_clarification`, `runtime.js:556-631`). A child that
    /// stops before the repo changed leaves the runtime `idle`.
    pub fn startForChild(self: *ChildWatchdog, feed: []const u8) Error!void {
        const rt = self.rt;
        if (rt.disposed or !rt.isEnabled()) return;
        // `handleTurnEnd` (`runtime.js:258-285`): what the child wrote is the
        // delta the review reads.
        try rt.appendBounded(feed);
        const signature = try rt.reviewSignature(rt.currentSignature(rt.cwd));
        if (signature == null) {
            rt.pending.clearRetainingCapacity();
            rt.pending_chars = 0;
            if (rt.status == .queued) rt.status = .idle;
            return;
        }
        rt.waiting_at_agent_end = true;
        rt.guard.startModelUpdate();
        rt.lsp_snapshot = rt.lspSnapshotFor(signature);
        const delta = try rt.buildInput(signature, "");
        rt.pending.clearRetainingCapacity();
        rt.pending_chars = 0;
        if (std.mem.trim(u8, delta, " \t\r\n").len == 0) {
            rt.waiting_at_agent_end = false;
            return;
        }
        const outcome = try rt.reviewDelta(delta, rt.config.config.agent_end_timeout_ms, .{ .allow_clarification = true });
        rt.waiting_at_agent_end = false;
        switch (outcome) {
            .timeout => {
                rt.stale_reviews += 1;
                rt.invalidateActive();
                rt.status = .stale;
                rt.markLastStale();
            },
            .completed, .clarification => {
                if (rt.status != .failed and rt.status != .stale) rt.status = .idle;
                if (outcome == .clarification) {
                    if (rt.hooks.display_clarification) |hook| {
                        const c = outcome.clarification;
                        const text = try std.fmt.allocPrint(rt.alloc(), "Child watchdog clarification:\n{s}\nEvidence: {s}\nThe child's own review stopped with this question; treat it as missing context from the child, not as approval or a warning. The child has finished, so no reply is required.", .{ c.question, c.evidence });
                        hook(rt.hooks.context, text);
                    }
                }
            },
            .stale => {},
        }
    }
};

pub const WarnArgs = struct {
    category: []const u8,
    evidence: []const u8,
    recommended_action: []const u8,
    summary: ?[]const u8 = null,
    importance: []const u8 = "medium",
    blocker: bool = false,
    deliver_as: DeliverAs = .default,
    trigger_turn: ?bool = null,
};

/// `watchdog_warn` of the reviewer: validates the call, reports the delivery
/// mode the caller must use in `seen`, and returns an owned warning (free it
/// with `settings.freeWarning`).
pub fn warnFromTool(a: Allocator, args: WarnArgs, seen: *?Delivery) (Allocator.Error || error{InvalidWarning})!S.Warning {
    var known = false;
    for (warning_categories) |c| known = known or std.mem.eql(u8, c, args.category);
    if (!known) return error.InvalidWarning;
    const evidence = jstext.trim(args.evidence);
    const action = jstext.trim(args.recommended_action);
    if (evidence.len == 0 or action.len == 0) return error.InvalidWarning;
    const importance: S.Importance = if (std.mem.eql(u8, args.importance, "high")) .high else if (std.mem.eql(u8, args.importance, "medium")) .medium else if (std.mem.eql(u8, args.importance, "low")) .low else return error.InvalidWarning;
    const summary_raw = jstext.trim(args.summary orelse args.category);
    if (summary_raw.len == 0) return error.InvalidWarning;
    const category = try a.dupe(u8, args.category);
    errdefer a.free(category);
    const summary = try a.dupe(u8, summary_raw);
    errdefer a.free(summary);
    const ev = try a.dupe(u8, evidence);
    errdefer a.free(ev);
    const act = try a.dupe(u8, action);
    seen.* = .{ .deliver_as = args.deliver_as, .trigger_turn = args.trigger_turn };
    return .{
        .severity = if (args.blocker) .blocker else .concern,
        .importance = importance,
        .category = category,
        .source = "child",
        .summary = summary,
        .evidence = ev,
        .recommended_action = act,
    };
}

/// The tools a reviewer gets: read-only, plus the diff and warn tools.
pub fn reviewerToolNames() []const []const u8 {
    return &.{ "read", "grep", "find", "ls", "watchdog_diff", "watchdog_warn" };
}

pub const Reply = struct { text: []u8, is_error: bool = false };

pub const usage_text = "Usage: /subagents-watchdog [status|on|off|session on|session off|recommend-model|model recommended|model <provider/model[:thinking]>|model inherit|thinking off|minimal|low|medium|high|xhigh|max|thinking inherit|session model recommended|check|test concern|blocker low|medium|high <text>]";

fn boolLabel(value: bool) []const u8 {
    return if (value) "on" else "off";
}

fn sessionModelLine(a: Allocator, env: ReviewEnv) Error![]u8 {
    if (env.models.current) |cur| return std.fmt.allocPrint(a, "current session ({s}/{s})", .{ cur.provider, cur.id });
    return a.dupe(u8, "current session (not configured)");
}

fn mainThinkingLine(a: Allocator, snap: Snapshot, env: ReviewEnv) Error![]const u8 {
    const main = snap.config.main;
    if (main.model) |model| {
        const split = prof.splitThinkingSuffix(model);
        if (split.suffix.len != 0) return split.suffix[1..];
        if (main.thinking == .level) return main.thinking.level;
        return "off (default for explicit watchdog model)";
    }
    switch (main.thinking) {
        .off => return "off",
        .level => |l| return l,
        .unset => {},
    }
    if (env.thinking_level) |level| return std.fmt.allocPrint(a, "current session ({s})", .{level});
    return "current session";
}

fn thinkingWord(t: S.Thinking) []const u8 {
    return switch (t) {
        .unset => "current child session",
        .off => "off",
        .level => |l| l,
    };
}

fn childrenLine(a: Allocator, snap: Snapshot) Error![]u8 {
    const children = snap.config.children;
    const model = if (children.model) |m| prof.splitThinkingSuffix(m).base else "current child session";
    var out: std.ArrayListUnmanaged(u8) = .empty;
    try out.print(a, "Children: {s} · model {s} · thinking {s}", .{ boolLabel(snap.config.enabled and children.enabled), model, thinkingWord(children.thinking) });
    if (children.overrides.len != 0) {
        try out.appendSlice(a, " · overrides ");
        for (children.overrides, 0..) |item, i| {
            if (i != 0) try out.appendSlice(a, "; ");
            try out.appendSlice(a, item.agent);
            if (item.enabled) |e| try out.print(a, " {s}", .{boolLabel(e)});
            if (item.model) |m| try out.print(a, " {s}", .{prof.splitThinkingSuffix(m).base});
            if (item.thinking != .unset) try out.print(a, " thinking {s}", .{if (item.thinking == .off) "off" else item.thinking.level});
        }
    }
    return out.toOwnedSlice(a);
}

fn recommendationLine(a: Allocator, snap: Snapshot, env: ReviewEnv) Error![]u8 {
    return switch (try S.recommend(a, env.models, snap.config.main)) {
        .ok => |r| S.formatRecommendation(a, r),
        .err => |m| std.fmt.allocPrint(a, "Watchdog recommendation unavailable ({s})", .{m}),
    };
}

fn lspLine(a: Allocator, snap: Snapshot) Error![]u8 {
    const lsp = snap.lsp;
    var out: std.ArrayListUnmanaged(u8) = .empty;
    try out.print(a, "LSP diagnostics: {s} · {s}", .{ boolLabel(lsp.enabled), lsp.status });
    if (lsp.provider) |p| try out.print(a, " · {s}", .{p});
    if (lsp.diagnostic_count > 0 or lsp.fresh_count > 0) try out.print(a, " · {d} new/{d} total", .{ lsp.fresh_count, lsp.diagnostic_count });
    if (lsp.message) |m| try out.print(a, " · {s}", .{m});
    return out.toOwnedSlice(a);
}

/// `buildWatchdogStatus` (`register-main.js:278-317`).
pub fn buildStatus(a: Allocator, snap: Snapshot, env: ReviewEnv) Error![]u8 {
    var out: std.ArrayListUnmanaged(u8) = .empty;
    const c = snap.config;
    try out.appendSlice(a, "Subagent watchdog");
    try out.print(a, "\nMain: {s}{s}", .{ boolLabel(snap.enabled), if (!c.enabled and snap.session_override == null) " (default off)" else "" });
    try out.print(a, "\nRuntime: {s}", .{snap.status.label()});
    if (snap.buffered_deltas > 0) try out.print(a, " · buffered deltas {d}", .{snap.buffered_deltas});
    try out.print(a, "\nReview trigger: {s}", .{if (c.clarification) "repo edits + bounded main orchestration activity" else "repo edits only"});
    try out.print(a, "\nMain clarification: {s}", .{boolLabel(c.clarification)});
    try out.print(a, "\nScope context: {s}", .{boolLabel(c.scope_enabled)});
    if (c.cadence_every) |n| try out.print(a, "\nCadence: every {d} tools + boundary", .{n}) else try out.appendSlice(a, "\nCadence: boundary only");
    try out.print(a, "\n{s}", .{try lspLine(a, snap)});
    try out.print(a, "\nSession override: {s}", .{if (snap.session_override) |v| boolLabel(v) else "none"});
    if (c.main.model) |model| {
        try out.print(a, "\nMain model: {s} ({s})", .{ prof.splitThinkingSuffix(model).base, if (snap.session_model != null and snap.session_model.?.model != null) "session override" else "configured" });
    } else try out.print(a, "\nMain model: {s}", .{try sessionModelLine(a, env)});
    try out.print(a, "\nMain thinking: {s}", .{try mainThinkingLine(a, snap, env)});
    try out.print(a, "\n{s}", .{try childrenLine(a, snap)});
    try out.print(a, "\n{s}", .{try recommendationLine(a, snap, env)});
    try out.print(a, "\nAgent-end timeout: {d}ms", .{c.agent_end_timeout_ms});
    try out.print(a, "\nStalemate: {d}/{d}{s}", .{ snap.boundary_repeats, c.stalemate_repeats, if (snap.stalemate) " · stopped" else "" });
    if (c.rules) |rules| {
        try out.print(a, "\nRules: {d} role models · {s}", .{ rules.role_models.len, if (rules.block) "block" else "warn" });
    } else try out.appendSlice(a, "\nRules: none");
    try out.print(a, "\nReview model call: {s}", .{snap.review_description});
    if (snap.failed_reviews > 0) try out.print(a, "\nFailed reviews: {d}", .{snap.failed_reviews});
    if (snap.stale_reviews > 0) try out.print(a, "\nStale reviews: {d}", .{snap.stale_reviews});
    if (snap.changed_paths.len != 0) {
        try out.appendSlice(a, "\nChanged paths: ");
        const shown = @min(snap.changed_paths.len, 8);
        for (snap.changed_paths[0..shown], 0..) |p, i| {
            if (i != 0) try out.appendSlice(a, ", ");
            try out.appendSlice(a, p);
        }
        if (snap.changed_paths.len > 8) try out.print(a, ", +{d} more", .{snap.changed_paths.len - 8});
    }
    if (snap.last_warning) |w| try out.print(a, "\nLast warning: {s} · {s} · {s}", .{ @tagName(w.severity), w.state orelse "candidate", w.summary });
    if (snap.last_error) |e| try out.print(a, "\nLast error: {s}", .{e});
    if (!snap.config_ok) {
        try out.appendSlice(a, "\n\nConfig errors:");
        for (snap.errors) |err| try out.print(a, "\n- {s}", .{err.message});
        try out.appendSlice(a, "\nWatchdog is disabled until the config is fixed.");
    } else try out.appendSlice(a, "\n\nConfig: ok");
    try out.appendSlice(a, "\nSources:");
    for (snap.sources) |source| {
        try out.print(a, "\n- {s}", .{source.scope});
        if (source.path) |p| try out.print(a, " {s}", .{p});
        try out.print(a, ": {s}", .{if (source.exists) "found" else "not found"});
    }
    try out.appendSlice(a, "\n\nModel commands:\n- /subagents-watchdog recommend-model\n- /subagents-watchdog model recommended (saves to user settings, not project settings)\n- /subagents-watchdog model <provider/model[:thinking]>\n- /subagents-watchdog model inherit\n- /subagents-watchdog session model recommended\nAgent action: subagent({ action: \"watchdog.configure\", model: \"recommended\", scope: \"session\" })");
    return out.toOwnedSlice(a);
}

fn plain(a: Allocator, value: []const u8) Error!Reply {
    return .{ .text = try a.dupe(u8, value) };
}

fn errorReply(a: Allocator, value: []const u8) Error!Reply {
    return .{ .text = try a.dupe(u8, value), .is_error = true };
}

/// What `model <value>` and `session model <value>` resolve to
/// (`resolveModelCommandValue`, `register-main.js:336-356`).
const ModelValue = struct {
    model: ?[]const u8,
    thinking: ?S.Thinking,
    description: []const u8,
};

fn modelCommandValue(a: Allocator, rt: *Runtime, env: ReviewEnv, raw: []const u8) Error!S.Result(ModelValue) {
    const value = std.mem.trim(u8, raw, " \t\r\n");
    if (value.len == 0) return .{ .err = "Expected a model, 'recommended', or 'inherit'." };
    if (std.mem.eql(u8, value, "inherit")) return .{ .ok = .{ .model = null, .thinking = null, .description = "current session model and thinking" } };
    if (std.mem.eql(u8, value, "recommended")) {
        const snap = rt.snapshot(rt.cwd);
        return switch (try S.recommend(a, env.models, snap.config.main)) {
            .ok => |r| .{ .ok = .{ .model = r.model, .thinking = .{ .level = r.thinking }, .description = try std.fmt.allocPrint(a, "{s}:{s} ({s})", .{ r.model, r.thinking, r.label }) } },
            .err => |m| .{ .err = m },
        };
    }
    return switch (try S.resolveModelInput(a, env.models, value)) {
        .ok => |r| .{ .ok = .{
            .model = r.model,
            .thinking = if (r.thinking) |t| S.Thinking{ .level = t } else null,
            .description = try std.fmt.allocPrint(a, "{s}{s}{s}", .{ r.model, if (r.thinking != null) ":" else "", r.thinking orelse "" }),
        } },
        .err => |m| .{ .err = m },
    };
}

fn changeOf(t: ?S.Thinking) S.Change {
    const thinking = t orelse return .remove;
    return switch (thinking) {
        .unset => .remove,
        .off => .set_off,
        .level => |l| .{ .set = l },
    };
}

/// `handleWatchdogCommand` (`register-main.js:404-533`).
pub fn handleCommand(a: Allocator, rt: *Runtime, env: ReviewEnv, args: []const u8) Error!Reply {
    const input = std.mem.trim(u8, args, " \t\r\n");
    const cwd = rt.cwd;
    if (input.len == 0 or std.mem.eql(u8, input, "status")) {
        return plain(a, try buildStatus(a, rt.snapshot(cwd), env));
    }
    if (std.mem.eql(u8, input, "recommend-model")) {
        const snap = rt.snapshot(cwd);
        switch (try S.recommend(a, env.models, snap.config.main)) {
            .err => |m| return plain(a, try std.fmt.allocPrint(a, "Subagent watchdog recommended model\n\n{s}", .{m})),
            .ok => |r| {
                const head = if (r.configured) try S.formatRecommendation(a, r) else try std.fmt.allocPrint(a, "Recommended: {s}:{s}", .{ r.model, r.thinking });
                return plain(a, try std.fmt.allocPrint(a, "Subagent watchdog recommended model\nCurrent session: {s}\n{s}\nReason: {s}\n\nApply for this session:\n/subagents-watchdog session model recommended\n\nSave as your user default (affects other projects without overrides; does not change project settings):\n/subagents-watchdog model recommended", .{ try sessionModelLine(a, env), head, r.reason }));
            },
        }
    }
    if (std.mem.eql(u8, input, "check")) {
        const snap = rt.snapshot(cwd);
        if (!snap.config_ok) {
            var out: std.ArrayListUnmanaged(u8) = .empty;
            try out.appendSlice(a, "Subagent watchdog config check\n\nConfig errors:");
            for (snap.errors) |err| try out.print(a, "\n- {s}", .{err.message});
            return plain(a, out.items);
        }
        var out: std.ArrayListUnmanaged(u8) = .empty;
        try out.appendSlice(a, "Subagent watchdog config check\n\nConfig: ok");
        if (snap.config.main.model) |model| {
            switch (try S.resolveModelInput(a, env.models, model)) {
                .ok => |r| try out.print(a, "\nMain model: {s} auth ok", .{r.model}),
                .err => |m| return plain(a, try std.fmt.allocPrint(a, "Subagent watchdog config check\n\n{s}", .{m})),
            }
        } else try out.print(a, "\nMain model: {s}", .{try sessionModelLine(a, env)});
        try out.print(a, "\nMain thinking: {s}", .{try mainThinkingLine(a, snap, env)});
        try out.print(a, "\n{s}", .{try lspLine(a, snap)});
        try out.print(a, "\n{s}", .{try recommendationLine(a, snap, env)});
        return plain(a, out.items);
    }
    if (std.mem.eql(u8, input, "on") or std.mem.eql(u8, input, "off")) {
        const enabled = std.mem.eql(u8, input, "on");
        const written = try S.writeUserEnabled(a, rt.agent_dir, enabled);
        switch (written) {
            .err => |m| return plain(a, try std.fmt.allocPrint(a, "Subagent watchdog\n\nCould not update {s}: {s}", .{ try S.userSettingsPath(a, rt.agent_dir), m })),
            .ok => |path| {
                try rt.refreshConfig(cwd);
                const snap = rt.snapshot(null);
                return plain(a, try std.fmt.allocPrint(a, "Subagent watchdog {s} saved to user settings.\nUpdated: {s}\nMain now: {s}{s}", .{
                    boolLabel(enabled),
                    path,
                    boolLabel(snap.enabled),
                    if (snap.session_override) |v| try std.fmt.allocPrint(a, " (session override {s})", .{boolLabel(v)}) else "",
                }));
            },
        }
    }
    if (std.mem.eql(u8, input, "session on") or std.mem.eql(u8, input, "session off")) {
        const enabled = std.mem.endsWith(u8, input, "on");
        const snap = try rt.setSessionEnabled(enabled, cwd);
        return plain(a, try std.fmt.allocPrint(a, "Subagent watchdog session override: {s}.\nNo settings files were changed.\n\n{s}", .{ boolLabel(enabled), try buildStatus(a, snap, env) }));
    }
    if (std.mem.startsWith(u8, input, "session model ")) {
        const value = switch (try modelCommandValue(a, rt, env, input["session model ".len..])) {
            .err => |m| return plain(a, try std.fmt.allocPrint(a, "Subagent watchdog session model\n\n{s}", .{m})),
            .ok => |v| v,
        };
        const snap = if (value.model == null) try rt.clearSessionModel(cwd) else try rt.setSessionModel(.{ .set = value.model.? }, if (value.thinking) |t| changeOf(t) else .remove, cwd);
        return plain(a, try std.fmt.allocPrint(a, "Subagent watchdog session model: {s}.\nNo settings files were changed.\n\n{s}", .{ value.description, try buildStatus(a, snap, env) }));
    }
    if (std.mem.startsWith(u8, input, "model ")) {
        const value = switch (try modelCommandValue(a, rt, env, input["model ".len..])) {
            .err => |m| return plain(a, try std.fmt.allocPrint(a, "Subagent watchdog model\n\n{s}\nNo settings files were changed.", .{m})),
            .ok => |v| v,
        };
        const model_change: S.Change = if (value.model) |m| .{ .set = m } else .remove;
        const written = try S.writeUserModel(a, rt.agent_dir, model_change, if (value.model == null) S.Change.remove else changeOf(value.thinking));
        switch (written) {
            .err => |m| return plain(a, try std.fmt.allocPrint(a, "Subagent watchdog model\n\n{s}\nNo settings files were changed.", .{m})),
            .ok => |path| {
                try rt.refreshConfig(cwd);
                const snap = rt.snapshot(null);
                return plain(a, try std.fmt.allocPrint(a, "Subagent watchdog model saved to user settings: {s}. Project and session overrides still take precedence.\nUpdated: {s}\nMain now: {s}\n{s}\n\n{s}", .{
                    value.description,
                    path,
                    boolLabel(snap.enabled),
                    if (value.model == null) "The watchdog now inherits the current session model and thinking." else "Run /subagents-watchdog on if the watchdog is still off.",
                    try buildStatus(a, snap, env),
                }));
            },
        }
    }
    if (std.mem.startsWith(u8, input, "thinking ")) {
        const raw = input["thinking ".len..];
        const value = std.mem.trim(u8, raw, " \t\r\n");
        var thinking: ?S.Thinking = null;
        if (!std.mem.eql(u8, value, "inherit")) {
            switch (try S.parseThinkingInput(a, value, "/subagents-watchdog thinking")) {
                .err => |m| return plain(a, try std.fmt.allocPrint(a, "Subagent watchdog thinking\n\n{s}\nNo settings files were changed.", .{m})),
                .ok => |t| thinking = if (t == .unset) null else t,
            }
        }
        const written = try S.writeUserModel(a, rt.agent_dir, .keep, changeOf(thinking));
        switch (written) {
            .err => |m| return plain(a, try std.fmt.allocPrint(a, "Subagent watchdog thinking\n\n{s}\nNo settings files were changed.", .{m})),
            .ok => |path| {
                try rt.refreshConfig(cwd);
                const shown: []const u8 = if (thinking) |t| t.label() else "inherit";
                return plain(a, try std.fmt.allocPrint(a, "Subagent watchdog thinking saved: {s}.\nUpdated: {s}\n\n{s}", .{ shown, path, try buildStatus(a, rt.snapshot(null), env) }));
            },
        }
    }
    if (try parseTest(input)) |t| {
        const warning = S.Warning{
            .severity = t.severity,
            .importance = t.importance,
            .category = "other",
            .source = "main",
            .summary = t.text,
            .evidence = try std.fmt.allocPrint(a, "Manual /subagents-watchdog test {s} message from the main session.", .{@tagName(t.severity)}),
            .recommended_action = if (t.severity == .blocker) "Verify the renderer and transcript delivery." else "Verify the renderer and transcript delivery; decide manually whether any action is needed.",
        };
        rt.displayRecorded(warning);
        var shown = warning;
        shown.state = "displayed";
        return plain(a, try S.warningRenderText(a, shown));
    }
    return errorReply(a, usage_text);
}

const TestCommand = struct { severity: S.Severity, importance: S.Importance, text: []const u8 };

/// `parseTestCommand` (`register-main.js:319-324`).
fn parseTest(input: []const u8) Error!?TestCommand {
    if (!std.mem.startsWith(u8, input, "test")) return null;
    var rest = input["test".len..];
    if (rest.len == 0 or !std.ascii.isWhitespace(rest[0])) return null;
    rest = std.mem.trimStart(u8, rest, " \t\r\n");
    var severity: S.Severity = undefined;
    if (std.mem.startsWith(u8, rest, "concern")) {
        severity = .concern;
        rest = rest["concern".len..];
    } else if (std.mem.startsWith(u8, rest, "blocker")) {
        severity = .blocker;
        rest = rest["blocker".len..];
    } else return null;
    if (rest.len == 0 or !std.ascii.isWhitespace(rest[0])) return null;
    rest = std.mem.trimStart(u8, rest, " \t\r\n");
    var importance: S.Importance = undefined;
    inline for (.{ "low", "medium", "high" }) |level| {
        if (std.mem.startsWith(u8, rest, level) and rest.len > level.len and std.ascii.isWhitespace(rest[level.len])) {
            importance = @field(S.Importance, level);
            rest = std.mem.trimStart(u8, rest[level.len..], " \t\r\n");
            const body = std.mem.trim(u8, rest, " \t\r\n");
            if (body.len == 0) return null;
            return .{ .severity = severity, .importance = importance, .text = body };
        }
    }
    return null;
}
