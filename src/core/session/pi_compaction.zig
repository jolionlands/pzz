//! Pi compaction semantics (Pi-profile only; native compaction is `compact.zig`).
//!
//! Source of truth: pi-coding-agent dist/core/compaction/{compaction,utils}.js, dist/core/messages.js,
//! dist/core/session-manager.js and AgentSession._checkCompaction in dist/core/agent-session.js.
//! Pinned by `tools/compaction_oracle/compaction.mjs` and its recorded reference
//! (`compaction_reference.json`, embedded by `pi_compaction_test.zig`) for the 0.85.1 rows, and by
//! `tools/pi140_compaction_oracle/compaction_140_oracle.mjs` and its recorded reference
//! (`compaction_140_reference.json`) for the 1.4.0 rows.
//!
//! Everything here is pure over parsed session entries. Lengths are JS `String.length`, so UTF-16
//! code units of the WTF-8 text. Token counts are binary64 like Pi's numbers.
const std = @import("std");
const Allocator = std.mem.Allocator;
const pi = @import("pi_format.zig");
const jstext = @import("../jstext.zig");
const pi_errors = @import("../pi_errors.zig");
const Value = std.json.Value;
const Object = std.json.ObjectMap;
const Bytes = std.ArrayListUnmanaged(u8);

// ---------------------------------------------------------------------------
// settings and constants
// ---------------------------------------------------------------------------

/// `DEFAULT_COMPACTION_SETTINGS` (compaction.js). The settings manager fills missing keys with these.
pub const Settings = struct {
    enabled: bool = true,
    reserve_tokens: u64 = 16384,
    keep_recent_tokens: u64 = 20000,
};

/// messages.js COMPACTION_SUMMARY_PREFIX / SUFFIX: the user-role text a compaction becomes in context.
pub const compaction_summary_prefix = "The conversation history before this point was compacted into the following summary:\n\n<summary>\n";
pub const compaction_summary_suffix = "\n</summary>";
/// BRANCH_SUMMARY_PREFIX / SUFFIX. Note the suffix has no leading newline in Pi.
pub const branch_summary_prefix = "The following is a summary of a branch that this conversation came back from:\n\n<summary>\n";
pub const branch_summary_suffix = "</summary>";

/// utils.js SUMMARIZATION_SYSTEM_PROMPT. It is the only system prompt of a summarization request.
pub const summarization_system_prompt =
    \\You are a context summarization assistant. Your task is to read a conversation between a user and an AI assistant, then produce a structured summary following the exact format specified.
    \\
    \\Do NOT continue the conversation. Do NOT respond to any questions in the conversation. ONLY output the structured summary.
;

/// compaction.js SUMMARIZATION_PROMPT.
pub const summarization_prompt =
    \\The messages above are a conversation to summarize. Create a structured context checkpoint summary that another LLM will use to continue the work.
    \\
    \\Use this EXACT format:
    \\
    \\## Goal
    \\[What is the user trying to accomplish? Can be multiple items if the session covers different tasks.]
    \\
    \\## Constraints & Preferences
    \\- [Any constraints, preferences, or requirements mentioned by user]
    \\- [Or "(none)" if none were mentioned]
    \\
    \\## Progress
    \\### Done
    \\- [x] [Completed tasks/changes]
    \\
    \\### In Progress
    \\- [ ] [Current work]
    \\
    \\### Blocked
    \\- [Issues preventing progress, if any]
    \\
    \\## Key Decisions
    \\- **[Decision]**: [Brief rationale]
    \\
    \\## Next Steps
    \\1. [Ordered list of what should happen next]
    \\
    \\## Critical Context
    \\- [Any data, examples, or references needed to continue]
    \\- [Or "(none)" if not applicable]
    \\
    \\Keep each section concise. Preserve exact file paths, function names, and error messages.
;

/// compaction.js UPDATE_SUMMARIZATION_PROMPT (the update prompt incl. UPDATE_SUMMARIZATION_INSTRUCTIONS).
pub const update_summarization_prompt =
    \\The messages above are NEW conversation messages to incorporate into the existing summary provided in <previous-summary> tags.
    \\
    \\Update the existing structured summary with new information. RULES:
    \\- PRESERVE all existing information from the previous summary
    \\- ADD new progress, decisions, and context from the new messages
    \\- UPDATE the Progress section: move items from "In Progress" to "Done" when completed
    \\- UPDATE "Next Steps" based on what was accomplished
    \\- PRESERVE exact file paths, function names, and error messages
    \\- If something is no longer relevant, you may remove it
    \\
    \\Use this EXACT format:
    \\
    \\## Goal
    \\[Preserve existing goals, add new ones if the task expanded]
    \\
    \\## Constraints & Preferences
    \\- [Preserve existing, add new ones discovered]
    \\
    \\## Progress
    \\### Done
    \\- [x] [Include previously done items AND newly completed items]
    \\
    \\### In Progress
    \\- [ ] [Current work - update based on progress]
    \\
    \\### Blocked
    \\- [Current blockers - remove if resolved]
    \\
    \\## Key Decisions
    \\- **[Decision]**: [Brief rationale] (preserve all previous, add new)
    \\
    \\## Next Steps
    \\1. [Update based on current state]
    \\
    \\## Critical Context
    \\- [Preserve important context, add new if needed]
    \\
    \\Keep each section concise. Preserve exact file paths, function names, and error messages.
;

/// compaction.js TURN_PREFIX_SUMMARIZATION_PROMPT (pi 1.4.0).
pub const turn_prefix_summarization_prompt =
    \\The messages above are earlier context from an ongoing conversation. Later messages are stored separately and do not need to be reconstructed.
    \\
    \\Create a concise checkpoint of the user's request and the progress shown above. This checkpoint will be placed before the later messages so the conversation can continue with the necessary context.
    \\
    \\## Original Request
    \\[What did the user ask for?]
    \\
    \\## Progress So Far
    \\- [Key decisions and work completed in these messages]
    \\
    \\## Context Needed to Continue
    \\- [Information from these messages needed to understand the later work]
    \\
    \\Only summarize information explicitly present above. Do not infer or recreate later messages.
;

/// utils.js TOOL_RESULT_MAX_CHARS.
pub const tool_result_max_chars: usize = 2000;
/// compaction.js ESTIMATED_IMAGE_CHARS.
pub const estimated_image_chars: u64 = 4800;

pub const Error = error{
    /// A session entry or message does not have the shape Pi's code dereferences (it would throw).
    MalformedMessage,
    OutOfMemory,
};

// ---------------------------------------------------------------------------
// JS string and JSON.stringify helpers
// ---------------------------------------------------------------------------

/// `String.length` of a WTF-8 string: UTF-16 code units.
pub fn utf16Len(text: []const u8) usize {
    var n: usize = 0;
    for (text) |b| {
        if (b >= 0xF0) {
            n += 2;
        } else if (b < 0x80 or b >= 0xC0) {
            n += 1;
        }
    }
    return n;
}

fn isIndexKey(key: []const u8) ?u32 {
    if (key.len == 0 or key.len > 10) return null;
    if (key.len > 1 and key[0] == '0') return null;
    var n: u64 = 0;
    for (key) |c| {
        if (c < '0' or c > '9') return null;
        n = n * 10 + (c - '0');
    }
    if (n >= std.math.maxInt(u32)) return null;
    return @intCast(n);
}

fn writeJsString(alloc: Allocator, out: *Bytes, s: []const u8) !void {
    try out.append(alloc, '"');
    var i: usize = 0;
    while (i < s.len) : (i += 1) {
        const c = s[i];
        switch (c) {
            '"' => try out.appendSlice(alloc, "\\\""),
            '\\' => try out.appendSlice(alloc, "\\\\"),
            0x08 => try out.appendSlice(alloc, "\\b"),
            0x0C => try out.appendSlice(alloc, "\\f"),
            '\n' => try out.appendSlice(alloc, "\\n"),
            '\r' => try out.appendSlice(alloc, "\\r"),
            '\t' => try out.appendSlice(alloc, "\\t"),
            0x00...0x07, 0x0B, 0x0E...0x1F => {
                var buf: [6]u8 = undefined;
                _ = std.fmt.bufPrint(&buf, "\\u{x:0>4}", .{c}) catch unreachable;
                try out.appendSlice(alloc, &buf);
            },
            // A lone surrogate is a 3-byte WTF-8 sequence ED A0..BF xx. JSON.stringify writes it as \udXXX.
            0xED => {
                if (i + 2 < s.len and s[i + 1] >= 0xA0 and s[i + 1] <= 0xBF) {
                    const unit: u16 = 0xD000 | (@as(u16, s[i + 1] & 0x3F) << 6) | @as(u16, s[i + 2] & 0x3F);
                    var buf: [6]u8 = undefined;
                    _ = std.fmt.bufPrint(&buf, "\\u{x:0>4}", .{unit}) catch unreachable;
                    try out.appendSlice(alloc, &buf);
                    i += 2;
                } else try out.append(alloc, c);
            },
            else => try out.append(alloc, c),
        }
    }
    try out.append(alloc, '"');
}

fn writeJsNumber(alloc: Allocator, out: *Bytes, n: f64) !void {
    if (!std.math.isFinite(n)) return out.appendSlice(alloc, "null");
    var buf: [64]u8 = undefined;
    const text = jstext.numberText(&buf, n) catch return error.MalformedMessage;
    try out.appendSlice(alloc, text);
}

const max_stringify_depth: usize = 512;

const WriteError = error{ OutOfMemory, MalformedMessage };

fn writeJsValue(alloc: Allocator, out: *Bytes, v: Value, depth: usize) WriteError!void {
    if (depth > max_stringify_depth) return error.MalformedMessage;
    switch (v) {
        .null => try out.appendSlice(alloc, "null"),
        .bool => |b| try out.appendSlice(alloc, if (b) "true" else "false"),
        .integer => |n| try writeJsNumber(alloc, out, @floatFromInt(n)),
        .float => |n| try writeJsNumber(alloc, out, n),
        .number_string => |s| try writeJsNumber(alloc, out, std.fmt.parseFloat(f64, s) catch return error.MalformedMessage),
        .string => |s| try writeJsString(alloc, out, s),
        .array => |a| {
            try out.append(alloc, '[');
            for (a.items, 0..) |item, i| {
                if (i != 0) try out.append(alloc, ',');
                try writeJsValue(alloc, out, item, depth + 1);
            }
            try out.append(alloc, ']');
        },
        .object => |o| try writeJsObject(alloc, out, o, depth),
    }
}

fn lessIndex(keys: []const []const u8, a: usize, b: usize) bool {
    return isIndexKey(keys[a]).? < isIndexKey(keys[b]).?;
}

/// Own-property order of a JS object: array-index keys ascending, then the rest in insertion order.
fn writeJsObject(alloc: Allocator, out: *Bytes, o: Object, depth: usize) WriteError!void {
    const keys = o.keys();
    const values = o.values();
    var order: std.ArrayListUnmanaged(usize) = .empty;
    defer order.deinit(alloc);
    for (keys, 0..) |key, i| if (isIndexKey(key) != null) try order.append(alloc, i);
    std.mem.sort(usize, order.items, keys, lessIndex);
    for (keys, 0..) |key, i| if (isIndexKey(key) == null) try order.append(alloc, i);
    try out.append(alloc, '{');
    for (order.items, 0..) |i, n| {
        if (n != 0) try out.append(alloc, ',');
        try writeJsString(alloc, out, keys[i]);
        try out.append(alloc, ':');
        try writeJsValue(alloc, out, values[i], depth + 1);
    }
    try out.append(alloc, '}');
}

/// `JSON.stringify(value)` for a parsed value. Caller frees.
pub fn jsonStringify(alloc: Allocator, v: Value) ![]u8 {
    var out: Bytes = .empty;
    errdefer out.deinit(alloc);
    try writeJsValue(alloc, &out, v, 0);
    return out.toOwnedSlice(alloc);
}

// ---------------------------------------------------------------------------
// context messages
// ---------------------------------------------------------------------------

/// Message content: a plain string or an array of blocks.
pub const Content = union(enum) {
    string: []const u8,
    blocks: []const Value,

    fn of(v: Value) Error!Content {
        return switch (v) {
            .string => |s| .{ .string = s },
            .array => |a| .{ .blocks = a.items },
            else => error.MalformedMessage,
        };
    }
};

/// A Pi `AgentMessage` as `sessionEntryToContextMessages` projects it. Borrows the entry's storage.
pub const Message = union(enum) {
    user: Content,
    assistant: Object,
    tool_result: Content,
    bash: Object,
    custom: Content,
    branch_summary: []const u8,
    compaction_summary: []const u8,
    /// A message role Pi does not know: no tokens, never a cut point.
    other,

    pub fn role(self: Message) []const u8 {
        return switch (self) {
            .user => "user",
            .assistant => "assistant",
            .tool_result => "toolResult",
            .bash => "bashExecution",
            .custom => "custom",
            .branch_summary => "branchSummary",
            .compaction_summary => "compactionSummary",
            .other => "other",
        };
    }
};

const empty_content: Content = .{ .blocks = &.{} };

/// `message.content == null` becomes `[]` for user, assistant and toolResult messages.
fn contentOrEmpty(obj: Object) Error!Content {
    const v = obj.get("content") orelse return empty_content;
    if (v == .null) return empty_content;
    return Content.of(v);
}

fn objectString(obj: Object, key: []const u8) ?[]const u8 {
    const v = obj.get(key) orelse return null;
    return if (v == .string) v.string else null;
}

/// `sessionEntryToContextMessages(entry)[0]`: the message the entry contributes to the model context.
pub fn entryMessage(entry: *const pi.Entry) Error!?Message {
    switch (entry.kind) {
        .message => {
            const msg = entry.messageObject() orelse return error.MalformedMessage;
            const role = objectString(msg, "role") orelse return error.MalformedMessage;
            if (std.mem.eql(u8, role, "user")) return .{ .user = try contentOrEmpty(msg) };
            if (std.mem.eql(u8, role, "toolResult")) return .{ .tool_result = try contentOrEmpty(msg) };
            if (std.mem.eql(u8, role, "assistant")) return .{ .assistant = msg };
            if (std.mem.eql(u8, role, "bashExecution")) return .{ .bash = msg };
            if (std.mem.eql(u8, role, "custom")) {
                const c = msg.get("content") orelse return error.MalformedMessage;
                return .{ .custom = try Content.of(c) };
            }
            if (std.mem.eql(u8, role, "branchSummary")) return .{ .branch_summary = objectString(msg, "summary") orelse return error.MalformedMessage };
            if (std.mem.eql(u8, role, "compactionSummary")) return .{ .compaction_summary = objectString(msg, "summary") orelse return error.MalformedMessage };
            return .other;
        },
        .custom_message => {
            const c = entry.field("content") orelse return .{ .custom = empty_content };
            return .{ .custom = if (c == .null) empty_content else try Content.of(c) };
        },
        // `entry.summary` must be truthy: an empty summary adds no message.
        .branch_summary => {
            const s = entry.stringField("summary") orelse return null;
            return if (s.len == 0) null else .{ .branch_summary = s };
        },
        .compaction => return .{ .compaction_summary = entry.compactionSummary() orelse return error.MalformedMessage },
        else => return null,
    }
}

fn contentChars(content: Content) Error!u64 {
    switch (content) {
        .string => |s| return utf16Len(s),
        .blocks => |blocks| {
            var chars: u64 = 0;
            for (blocks) |block| {
                if (block != .object) continue;
                const kind = objectString(block.object, "type") orelse continue;
                if (std.mem.eql(u8, kind, "text")) {
                    if (block.object.get("text")) |t| switch (t) {
                        .string => |s| chars += utf16Len(s),
                        .null => {},
                        else => return error.MalformedMessage,
                    };
                } else if (std.mem.eql(u8, kind, "image")) chars += estimated_image_chars;
            }
            return chars;
        },
    }
}

fn requireString(obj: Object, key: []const u8) Error![]const u8 {
    return objectString(obj, key) orelse error.MalformedMessage;
}

/// Count the current system prompt, sections and serialized tool definitions.
pub fn estimateSystemTokens(alloc: Allocator, system: Object) !u64 {
    var chars = try contentChars(try contentOrEmpty(system));
    if (system.get("sections")) |value| if (value == .object) {
        for (value.object.values()) |section| {
            if (section == .string) chars += utf16Len(section.string);
        }
    };
    if (system.get("toolsAdded")) |tools| if (tools == .array) {
        const raw = try jsonStringify(alloc, tools);
        defer alloc.free(raw);
        chars += utf16Len(raw);
    };
    return (chars + 3) / 4;
}

/// `estimateTokens(message)`: ceil(chars / 4), chars counted in UTF-16 units. Needs no allocation
/// except the stringified tool-call arguments, so it takes an allocator.
pub fn estimateTokens(alloc: Allocator, message: Message) Error!u64 {
    const chars: u64 = switch (message) {
        .user, .tool_result, .custom => |c| try contentChars(c),
        .assistant => |a| blk: {
            const content = a.get("content") orelse return error.MalformedMessage;
            if (content != .array) return error.MalformedMessage;
            var n: u64 = 0;
            for (content.array.items) |block| {
                if (block != .object) return error.MalformedMessage;
                const kind = requireString(block.object, "type") catch continue;
                if (std.mem.eql(u8, kind, "text")) {
                    n += utf16Len(try requireString(block.object, "text"));
                } else if (std.mem.eql(u8, kind, "thinking")) {
                    n += utf16Len(try requireString(block.object, "thinking"));
                } else if (std.mem.eql(u8, kind, "toolCall")) {
                    n += utf16Len(try requireString(block.object, "name"));
                    const args = block.object.get("arguments") orelse return error.MalformedMessage;
                    const text = try jsonStringify(alloc, args);
                    defer alloc.free(text);
                    n += utf16Len(text);
                }
            }
            break :blk n;
        },
        .bash => |b| utf16Len(try requireString(b, "command")) + utf16Len(try requireString(b, "output")),
        .branch_summary, .compaction_summary => |s| utf16Len(s),
        .other => 0,
    };
    return (chars + 3) / 4;
}

// ---------------------------------------------------------------------------
// token accounting and the trigger
// ---------------------------------------------------------------------------

fn numberOf(v: ?Value) ?f64 {
    const val = v orelse return null;
    return switch (val) {
        .integer => |n| @floatFromInt(n),
        .float => |f| f,
        .number_string => |s| std.fmt.parseFloat(f64, s) catch null,
        else => null,
    };
}

/// `calculateContextTokens(usage)`: `usage.totalTokens || input + output + cacheRead + cacheWrite`.
/// A missing counter makes the sum NaN, as in JS.
pub fn calculateContextTokens(usage: Object) f64 {
    const total = numberOf(usage.get("totalTokens"));
    if (total) |t| if (t != 0 and !std.math.isNan(t)) return t;
    const nan = std.math.nan(f64);
    const input = numberOf(usage.get("input")) orelse nan;
    const output = numberOf(usage.get("output")) orelse nan;
    const cache_read = numberOf(usage.get("cacheRead")) orelse nan;
    const cache_write = numberOf(usage.get("cacheWrite")) orelse nan;
    return input + output + cache_read + cache_write;
}

/// `getAssistantUsage`: the usage of a valid assistant message (not aborted/error, nonzero).
pub fn assistantUsage(message: Message) ?Object {
    const a = switch (message) {
        .assistant => |a| a,
        else => return null,
    };
    if (objectString(a, "stopReason")) |stop| {
        if (std.mem.eql(u8, stop, "aborted") or std.mem.eql(u8, stop, "error")) return null;
    }
    const u = a.get("usage") orelse return null;
    if (u != .object) return null;
    return if (calculateContextTokens(u.object) > 0) u.object else null;
}

pub const Estimate = struct {
    tokens: f64,
    usage_tokens: f64,
    trailing_tokens: f64,
    /// Index into the message list of the usage anchor, or null without one.
    last_usage_index: ?usize,
};

/// `estimateContextTokens(messages)`: the last valid usage plus an estimate of what follows it.
pub fn estimateContextTokens(alloc: Allocator, messages: []const Message) Error!Estimate {
    var anchor: ?usize = null;
    var i = messages.len;
    while (i > 0) {
        i -= 1;
        if (assistantUsage(messages[i]) != null) {
            anchor = i;
            break;
        }
    }
    if (anchor) |a| {
        const usage_tokens = calculateContextTokens(assistantUsage(messages[a]).?);
        var trailing: u64 = 0;
        for (messages[a + 1 ..]) |m| trailing += try estimateTokens(alloc, m);
        const trailing_f: f64 = @floatFromInt(trailing);
        return .{ .tokens = usage_tokens + trailing_f, .usage_tokens = usage_tokens, .trailing_tokens = trailing_f, .last_usage_index = a };
    }
    var est: u64 = 0;
    for (messages) |m| est += try estimateTokens(alloc, m);
    const est_f: f64 = @floatFromInt(est);
    return .{ .tokens = est_f, .usage_tokens = 0, .trailing_tokens = est_f, .last_usage_index = null };
}

/// `shouldCompact(contextTokens, contextWindow, settings)`.
pub fn shouldCompact(context_tokens: f64, context_window: f64, settings: Settings) bool {
    if (!settings.enabled) return false;
    return context_tokens > context_window - @as(f64, @floatFromInt(settings.reserve_tokens));
}

// ---------------------------------------------------------------------------
// auto-compaction decision (AgentSession._checkCompaction)
// ---------------------------------------------------------------------------

/// What `_checkCompaction` does after an assistant response. The loop owns the side effects.
pub const Decision = union(enum) {
    /// Nothing to do.
    none,
    /// `_runAutoCompaction("overflow", will_retry)`. When `will_retry`, the caller first drops the failed
    /// assistant message from its context and sets the one-shot overflow-recovery flag.
    run_overflow: struct { will_retry: bool },
    /// `_runAutoCompaction("threshold", false)`.
    run_threshold,
    /// The one-shot recovery was already used: emit compaction_end with this error text, no retry.
    overflow_recovery_failed: struct { text: []const u8 },
};

pub const overflow_recovery_failed_text = "Context overflow recovery failed after one compact-and-retry attempt. Try reducing context or switching to a larger-context model.";
pub const truncated_recovery_failed_text = "Truncated response recovery failed after one compact-and-retry attempt.";

/// Facts about the assistant message being checked and the session state `_checkCompaction` reads.
pub const Checked = struct {
    /// stopReason: "stop", "length", "toolUse", "error", "aborted".
    stop_reason: []const u8,
    /// `errorMessage` ("" when absent).
    error_text: []const u8 = "",
    /// provider and model of the response equal the session's current model.
    same_model: bool,
    /// The message is not newer than the latest compaction entry (stale usage or error).
    from_before_compaction: bool,
    /// usage.input / cacheRead / output.
    input: u64 = 0,
    cache_read: u64 = 0,
    output: u64 = 0,
    /// `usage ? calculateContextTokens(usage) : 0`.
    direct_context_tokens: f64 = 0,
    /// `estimateContextTokens(agent.state.messages)`, used for the error and zero-usage path.
    estimate: Estimate,
    /// The message at `estimate.last_usage_index` is not newer than the latest compaction entry.
    anchor_from_before_compaction: bool = false,
    /// A compaction entry exists on the branch.
    has_compaction: bool = false,
    /// `skipAbortedCheck` argument (default true).
    skip_aborted_check: bool = true,
    /// `_overflowRecoveryAttempted`.
    recovery_attempted: bool,
    /// `model.contextWindow ?? 0`.
    context_window: u64,
    /// `model.maxTokens ?? 0`.
    model_max_tokens: u64,
};

/// `AgentSession._checkCompaction` without its side effects. The classifiers are `pi_errors.zig`.
pub fn checkCompaction(settings: Settings, c: Checked) Decision {
    if (!settings.enabled) return .none;
    if (c.skip_aborted_check and std.mem.eql(u8, c.stop_reason, "aborted")) return .none;
    if (c.from_before_compaction) return .none;
    const overflow = c.same_model and pi_errors.isContextOverflow(c.stop_reason, c.error_text, c.input, c.cache_read, c.output, c.context_window);
    const length = c.same_model and pi_errors.isRecoverableLength(c.stop_reason, c.output, c.model_max_tokens);
    if (overflow or length) {
        const will_retry = !std.mem.eql(u8, c.stop_reason, "stop");
        if (!will_retry) return .{ .run_overflow = .{ .will_retry = false } };
        if (c.recovery_attempted) return .{ .overflow_recovery_failed = .{ .text = if (overflow) overflow_recovery_failed_text else truncated_recovery_failed_text } };
        return .{ .run_overflow = .{ .will_retry = true } };
    }
    var tokens: f64 = undefined;
    if (std.mem.eql(u8, c.stop_reason, "error") or c.direct_context_tokens == 0) {
        if (c.estimate.last_usage_index != null and c.has_compaction and c.anchor_from_before_compaction) return .none;
        tokens = c.estimate.tokens;
    } else tokens = c.direct_context_tokens;
    return if (shouldCompact(tokens, @floatFromInt(c.context_window), settings)) .run_threshold else .none;
}

// ---------------------------------------------------------------------------
// cut point
// ---------------------------------------------------------------------------

fn isCutPoint(m: Message) bool {
    return switch (m) {
        .user, .assistant, .bash, .custom, .branch_summary, .compaction_summary => true,
        .tool_result, .other => false,
    };
}

fn isTurnStartMessage(m: Message) bool {
    return switch (m) {
        .user, .bash, .custom, .branch_summary, .compaction_summary => true,
        .assistant, .tool_result, .other => false,
    };
}

fn isTurnStartEntry(entry: *const pi.Entry) Error!bool {
    if (entry.kind == .compaction) return false;
    const m = (try entryMessage(entry)) orelse return false;
    return isTurnStartMessage(m);
}

pub const CutPoint = struct {
    first_kept_entry_index: usize,
    /// Entry index of the user-like message that starts the cut turn; null (Pi: -1) when none.
    turn_start_index: ?usize,
    is_split_turn: bool,
    /// Pi 1.4.0 `exceededBudget`: the backward walk reached keepRecentTokens.
    exceeded_budget: bool = false,
};

/// One entry of Pi's session projection: the source entry and the message it contributes
/// (`messages: []` in Pi when omitted by a `context_edit`, a non-first compaction, or invisible).
pub const ProjectedEntry = struct {
    entry: pi.Entry,
    message: ?Message,
};

/// Build the projection of a root-to-leaf path (`buildSessionProjection`): context entries, the
/// latest `context_edit` per target applied, omitted entries kept with no message. `arena` owns
/// the edited copies; the result slice is allocated from it too.
pub fn project(arena: Allocator, path: []const pi.Entry) ![]ProjectedEntry {
    const ctx = try contextEntries(arena, path);
    const edited = try pi.applyContextEditsKeepOmitted(arena, ctx);
    const out = try arena.alloc(ProjectedEntry, edited.len);
    for (edited, 0..) |*e, i| {
        const dead = (e.kind == .compaction and i > 0) or pi.isOmittedByEdit(ctx, e);
        out[i] = .{ .entry = e.*, .message = if (dead) null else try entryMessage(e) };
    }
    return out;
}

fn projTokens(alloc: Allocator, e: *const ProjectedEntry) Error!u64 {
    return if (e.message) |m| try estimateTokens(alloc, m) else 0;
}

fn isProjectedTurnStart(e: *const ProjectedEntry) bool {
    if (e.entry.kind == .compaction) return false;
    return if (e.message) |m| isTurnStartMessage(m) else false;
}

/// `findProjectedCutPoint(entries, startIndex, endIndex, keepRecentTokens)` (compaction.js 1.4.0).
pub fn findProjectedCutPoint(alloc: Allocator, entries: []const ProjectedEntry, start_index: usize, end_index: usize, keep_recent_tokens: u64) Error!CutPoint {
    var cut_points: std.ArrayListUnmanaged(usize) = .empty;
    defer cut_points.deinit(alloc);
    for (start_index..end_index) |i| {
        if (entries[i].entry.kind == .compaction) continue;
        if (entries[i].message) |m| if (isCutPoint(m)) try cut_points.append(alloc, i);
    }
    if (cut_points.items.len == 0) return .{ .first_kept_entry_index = start_index, .turn_start_index = null, .is_split_turn = false };

    var accumulated: u64 = 0;
    var exceeded = false;
    var cut_index = cut_points.items[0];
    var i = end_index;
    while (i > start_index) {
        i -= 1;
        const tokens = try projTokens(alloc, &entries[i]);
        if (tokens == 0) continue;
        accumulated += tokens;
        if (accumulated >= keep_recent_tokens) {
            exceeded = true;
            cut_index = cut_points.items[cut_points.items.len - 1];
            for (cut_points.items) |c| {
                if (c >= i) {
                    cut_index = c;
                    break;
                }
            }
            break;
        }
    }

    // Recovery-omission suffix: a closed suffix holding an omitted assistant attempt.
    if (exceeded) {
        const suffix = entries[@min(cut_index + 1, end_index)..end_index];
        var has_omitted_assistant = false;
        var all_closed = true;
        var has_external_replacement = false;
        for (suffix) |*s| {
            const visible = s.entry.kind != .context_edit and (try entryMessage(&s.entry)) != null;
            const omitted = visible and s.message == null;
            if (omitted and s.entry.kind == .message and std.mem.eql(u8, s.entry.messageRole() orelse "", "assistant")) has_omitted_assistant = true;
            if (s.entry.kind == .compaction or (visible and !omitted)) all_closed = false;
            if (s.entry.kind == .context_edit) {
                const repl = s.entry.field("replacement") orelse .null;
                if (repl != .null) {
                    const target = s.entry.stringField("targetId") orelse "";
                    var target_omitted = false;
                    for (suffix) |*t| {
                        const tv = t.entry.kind != .context_edit and (try entryMessage(&t.entry)) != null;
                        if (tv and t.message == null) if (t.entry.id()) |tid| if (std.mem.eql(u8, tid, target)) {
                            target_omitted = true;
                        };
                    }
                    if (!target_omitted) has_external_replacement = true;
                }
            }
        }
        if (!has_external_replacement and has_omitted_assistant and all_closed) cut_index += 1;
    }
    while (cut_index > start_index) {
        const prev = &entries[cut_index - 1];
        if (prev.entry.kind == .compaction or prev.message != null) break;
        cut_index -= 1;
    }
    // `cut_index` may equal end_index after the advance; Pi then reads entries[cutIndex] (undefined
    // -> throws). Clamp to the last entry instead.
    if (cut_index >= end_index) cut_index = end_index - 1;
    const starts_turn = isProjectedTurnStart(&entries[cut_index]);
    var turn_start: ?usize = null;
    if (!starts_turn) {
        var k = cut_index + 1;
        while (k > start_index) {
            k -= 1;
            if (isProjectedTurnStart(&entries[k])) {
                turn_start = k;
                break;
            }
        }
    }
    return .{ .first_kept_entry_index = cut_index, .turn_start_index = turn_start, .is_split_turn = !starts_turn and turn_start != null, .exceeded_budget = exceeded };
}

fn findTurnStartIndex(entries: []const pi.Entry, entry_index: usize, start_index: usize) Error!?usize {
    var i = entry_index + 1;
    while (i > start_index) {
        i -= 1;
        if (try isTurnStartEntry(&entries[i])) return i;
    }
    return null;
}

/// `findCutPoint(entries, startIndex, endIndex, keepRecentTokens)`.
pub fn findCutPoint(alloc: Allocator, entries: []const pi.Entry, start_index: usize, end_index: usize, keep_recent_tokens: u64) Error!CutPoint {
    var cut_points: std.ArrayListUnmanaged(usize) = .empty;
    defer cut_points.deinit(alloc);
    for (start_index..end_index) |i| {
        if (entries[i].kind == .compaction) continue;
        const m = (try entryMessage(&entries[i])) orelse continue;
        if (isCutPoint(m)) try cut_points.append(alloc, i);
    }
    if (cut_points.items.len == 0) return .{ .first_kept_entry_index = start_index, .turn_start_index = null, .is_split_turn = false };

    var accumulated: u64 = 0;
    var cut_index = cut_points.items[0];
    var exceeded = false;
    var i = end_index;
    while (i > start_index) {
        i -= 1;
        const m = (try entryMessage(&entries[i])) orelse continue;
        const tokens = try estimateTokens(alloc, m);
        if (tokens == 0) continue;
        accumulated += tokens;
        if (accumulated >= keep_recent_tokens) {
            exceeded = true;
            for (cut_points.items) |c| {
                if (c >= i) {
                    cut_index = c;
                    break;
                }
            }
            break;
        }
    }
    // Include adjacent Pi metadata, but never select private audit records.
    var scan_index = cut_index;
    while (scan_index > start_index) {
        const prev = &entries[scan_index - 1];
        if (prev.kind == .compaction or (try entryMessage(prev)) != null) break;
        scan_index -= 1;
        if (prev.kind == .custom and std.mem.eql(u8, prev.customType() orelse "", "pz.events")) continue;
        cut_index = scan_index;
    }
    const starts_turn = try isTurnStartEntry(&entries[cut_index]);
    const turn_start: ?usize = if (starts_turn) null else try findTurnStartIndex(entries, cut_index, start_index);
    return .{ .first_kept_entry_index = cut_index, .turn_start_index = turn_start, .is_split_turn = !starts_turn and turn_start != null, .exceeded_budget = exceeded };
}

// ---------------------------------------------------------------------------
// session path and context
// ---------------------------------------------------------------------------

/// `sessionManager.getBranch()`: the entries from the root to the last entry, by parent links.
/// Caller frees the slice (the entries are borrowed from the session).
pub fn branchEntries(alloc: Allocator, session: *const pi.Session) ![]pi.Entry {
    var index: std.StringHashMapUnmanaged(usize) = .empty;
    defer index.deinit(alloc);
    for (session.entries.items, 0..) |*e, i| {
        if (e.id()) |id| try index.put(alloc, id, i);
    }
    var path: std.ArrayListUnmanaged(pi.Entry) = .empty;
    errdefer path.deinit(alloc);
    if (session.entries.items.len == 0) return path.toOwnedSlice(alloc);
    var current: ?usize = session.entries.items.len - 1;
    while (current) |i| {
        if (path.items.len >= session.entries.items.len) return error.CyclicParentGraph;
        try path.append(alloc, session.entries.items[i]);
        const parent = session.entries.items[i].parentId() orelse break;
        current = index.get(parent);
    }
    std.mem.reverse(pi.Entry, path.items);
    return path.toOwnedSlice(alloc);
}

/// `buildContextEntries` over a root-to-leaf path: the last compaction, the entries from its
/// firstKeptEntryId up to it, then everything after it. Caller frees the slice.
pub fn contextEntries(alloc: Allocator, path: []const pi.Entry) ![]pi.Entry {
    var out: std.ArrayListUnmanaged(pi.Entry) = .empty;
    errdefer out.deinit(alloc);
    var comp: ?usize = null;
    for (path, 0..) |e, i| if (e.kind == .compaction) {
        comp = i;
    };
    const ci = comp orelse {
        try out.appendSlice(alloc, path);
        return out.toOwnedSlice(alloc);
    };
    try out.append(alloc, path[ci]);
    const kept = path[ci].compactionFirstKeptEntryId();
    var found = false;
    for (path[0..ci]) |e| {
        if (!found) {
            if (kept) |k| if (e.id()) |id| if (std.mem.eql(u8, id, k)) {
                found = true;
            };
        }
        if (found) try out.append(alloc, e);
    }
    try out.appendSlice(alloc, path[ci + 1 ..]);
    return out.toOwnedSlice(alloc);
}

/// The context messages of a list of entries. Caller frees.
pub fn contextMessages(alloc: Allocator, entries: []const pi.Entry) ![]Message {
    var out: std.ArrayListUnmanaged(Message) = .empty;
    errdefer out.deinit(alloc);
    for (entries) |*e| if (try entryMessage(e)) |m| try out.append(alloc, m);
    return out.toOwnedSlice(alloc);
}

// ---------------------------------------------------------------------------
// file operations
// ---------------------------------------------------------------------------

/// `FileOperations`. The paths are borrowed from the session entries.
pub const FileOps = struct {
    read: std.StringArrayHashMapUnmanaged(void) = .empty,
    written: std.StringArrayHashMapUnmanaged(void) = .empty,
    edited: std.StringArrayHashMapUnmanaged(void) = .empty,

    pub fn deinit(self: *FileOps, alloc: Allocator) void {
        self.read.deinit(alloc);
        self.written.deinit(alloc);
        self.edited.deinit(alloc);
    }
};

/// `extractFileOpsFromMessage`: read/write/edit tool calls with a non-empty string `path`.
pub fn extractFileOps(alloc: Allocator, message: Message, ops: *FileOps) !void {
    const a = switch (message) {
        .assistant => |a| a,
        else => return,
    };
    const content = a.get("content") orelse return;
    if (content != .array) return;
    for (content.array.items) |block| {
        if (block != .object) continue;
        const kind = objectString(block.object, "type") orelse continue;
        if (!std.mem.eql(u8, kind, "toolCall")) continue;
        const name = block.object.get("name") orelse continue;
        const args = block.object.get("arguments") orelse continue;
        if (name != .string or args != .object) continue;
        const path = objectString(args.object, "path") orelse continue;
        if (path.len == 0) continue;
        if (std.mem.eql(u8, name.string, "read")) {
            try ops.read.put(alloc, path, {});
        } else if (std.mem.eql(u8, name.string, "write")) {
            try ops.written.put(alloc, path, {});
        } else if (std.mem.eql(u8, name.string, "edit")) {
            try ops.edited.put(alloc, path, {});
        }
    }
}

/// `computeFileLists`: read-only files and modified files, each sorted by UTF-16 code unit order.
pub const FileLists = struct {
    read_files: [][]const u8,
    modified_files: [][]const u8,

    pub fn deinit(self: FileLists, alloc: Allocator) void {
        alloc.free(self.read_files);
        alloc.free(self.modified_files);
    }
};

/// Iterates the UTF-16 code units of a WTF-8 string.
const Utf16Iter = struct {
    s: []const u8,
    i: usize = 0,
    low: ?u16 = null,

    fn next(self: *Utf16Iter) ?u16 {
        if (self.low) |l| {
            self.low = null;
            return l;
        }
        if (self.i >= self.s.len) return null;
        const b = self.s[self.i];
        var cp: u32 = undefined;
        var n: usize = undefined;
        if (b < 0x80) {
            cp = b;
            n = 1;
        } else if (b < 0xE0) {
            cp = b & 0x1F;
            n = 2;
        } else if (b < 0xF0) {
            cp = b & 0x0F;
            n = 3;
        } else {
            cp = b & 0x07;
            n = 4;
        }
        var k: usize = 1;
        while (k < n and self.i + k < self.s.len) : (k += 1) cp = (cp << 6) | (self.s[self.i + k] & 0x3F);
        self.i += n;
        if (cp >= 0x10000) {
            const v = cp - 0x10000;
            self.low = @intCast(0xDC00 | (v & 0x3FF));
            return @intCast(0xD800 | (v >> 10));
        }
        return @intCast(cp);
    }
};

/// JS default `Array.prototype.sort` order: UTF-16 code units, not code points.
pub fn lessUtf16(_: void, a: []const u8, b: []const u8) bool {
    var ia: Utf16Iter = .{ .s = a };
    var ib: Utf16Iter = .{ .s = b };
    while (true) {
        const ua = ia.next();
        const ub = ib.next();
        if (ua == null) return ub != null;
        if (ub == null) return false;
        if (ua.? != ub.?) return ua.? < ub.?;
    }
}

pub fn computeFileLists(alloc: Allocator, ops: *const FileOps) !FileLists {
    var modified: std.StringArrayHashMapUnmanaged(void) = .empty;
    defer modified.deinit(alloc);
    for (ops.edited.keys()) |k| try modified.put(alloc, k, {});
    for (ops.written.keys()) |k| try modified.put(alloc, k, {});
    var read: std.ArrayListUnmanaged([]const u8) = .empty;
    errdefer read.deinit(alloc);
    for (ops.read.keys()) |k| if (!modified.contains(k)) try read.append(alloc, k);
    std.mem.sort([]const u8, read.items, {}, lessUtf16);
    const mod = try alloc.dupe([]const u8, modified.keys());
    errdefer alloc.free(mod);
    std.mem.sort([]const u8, mod, {}, lessUtf16);
    return .{ .read_files = try read.toOwnedSlice(alloc), .modified_files = mod };
}

/// `formatFileOperations(readFiles, modifiedFiles)`: the XML-tag footer appended to a summary.
pub fn formatFileOperations(alloc: Allocator, read_files: []const []const u8, modified_files: []const []const u8) ![]u8 {
    var out: Bytes = .empty;
    errdefer out.deinit(alloc);
    var sections: usize = 0;
    inline for (.{ .{ read_files, "read-files" }, .{ modified_files, "modified-files" } }) |pair| {
        if (pair[0].len > 0) {
            try out.appendSlice(alloc, "\n\n");
            try out.appendSlice(alloc, "<" ++ pair[1] ++ ">\n");
            for (pair[0], 0..) |f, i| {
                if (i != 0) try out.append(alloc, '\n');
                try out.appendSlice(alloc, f);
            }
            try out.appendSlice(alloc, "\n</" ++ pair[1] ++ ">");
            sections += 1;
        }
    }
    return out.toOwnedSlice(alloc);
}

// ---------------------------------------------------------------------------
// serialization of the conversation for the summarizer
// ---------------------------------------------------------------------------

fn appendContentText(alloc: Allocator, out: *Bytes, content: Content, separator: []const u8) !void {
    switch (content) {
        .string => |s| try out.appendSlice(alloc, s),
        .blocks => |blocks| {
            var first = true;
            for (blocks) |block| {
                if (block != .object) continue;
                const kind = objectString(block.object, "type") orelse continue;
                if (!std.mem.eql(u8, kind, "text")) continue;
                if (!first) try out.appendSlice(alloc, separator);
                first = false;
                if (block.object.get("text")) |t| switch (t) {
                    .string => |s| try out.appendSlice(alloc, s),
                    .null => {},
                    else => return error.MalformedMessage,
                };
            }
        },
    }
}

fn contentTextAlloc(alloc: Allocator, content: Content, separator: []const u8) ![]u8 {
    var out: Bytes = .empty;
    errdefer out.deinit(alloc);
    try appendContentText(alloc, &out, content, separator);
    return out.toOwnedSlice(alloc);
}

/// `bashExecutionToText`.
fn bashText(alloc: Allocator, b: Object) ![]u8 {
    return shellText(
        alloc,
        try requireString(b, "command"),
        objectString(b, "output") orelse "",
        if (b.get("cancelled")) |v| v == .bool and v.bool else false,
        if (b.get("exitCode")) |code| numberOf(code) else null,
        if (b.get("truncated")) |v| v == .bool and v.bool else false,
        objectString(b, "fullOutputPath"),
    );
}

pub fn shellText(alloc: Allocator, command: []const u8, output: []const u8, cancelled: bool, exit_code: ?f64, truncated: bool, path: ?[]const u8) ![]u8 {
    var out: Bytes = .empty;
    errdefer out.deinit(alloc);
    try out.appendSlice(alloc, "Ran `");
    try out.appendSlice(alloc, command);
    try out.appendSlice(alloc, "`\n");
    if (output.len > 0) {
        try out.appendSlice(alloc, "```\n");
        try out.appendSlice(alloc, output);
        try out.appendSlice(alloc, "\n```");
    } else try out.appendSlice(alloc, "(no output)");
    if (cancelled) {
        try out.appendSlice(alloc, "\n\n(command cancelled)");
    } else if (exit_code) |value| {
        if (value != 0) {
            try out.appendSlice(alloc, "\n\nCommand exited with code ");
            var buf: [64]u8 = undefined;
            try out.appendSlice(alloc, jstext.numberText(&buf, value) catch return error.MalformedMessage);
        }
    }
    if (truncated) if (path) |p| if (p.len > 0) {
        try out.appendSlice(alloc, "\n\n[Output truncated. Full output: ");
        try out.appendSlice(alloc, p);
        try out.appendSlice(alloc, "]");
    };
    return out.toOwnedSlice(alloc);
}

fn appendPart(alloc: Allocator, out: *Bytes, wrote: *bool, text: []const u8) !void {
    if (wrote.*) try out.appendSlice(alloc, "\n\n");
    wrote.* = true;
    try out.appendSlice(alloc, text);
}

/// `serializeConversation(convertToLlm(messages))`. Caller frees.
pub fn serializeConversation(alloc: Allocator, messages: []const Message) ![]u8 {
    var out: Bytes = .empty;
    errdefer out.deinit(alloc);
    var wrote = false;
    for (messages) |m| switch (m) {
        .user, .custom => |content| {
            const text = try contentTextAlloc(alloc, content, "");
            defer alloc.free(text);
            if (text.len == 0) continue;
            try appendPart(alloc, &out, &wrote, "[User]: ");
            try out.appendSlice(alloc, text);
        },
        .bash => |b| {
            if (pi.excludesBashContext(b)) continue;
            const text = try bashText(alloc, b);
            defer alloc.free(text);
            try appendPart(alloc, &out, &wrote, "[User]: ");
            try out.appendSlice(alloc, text);
        },
        .branch_summary => |s| {
            try appendPart(alloc, &out, &wrote, "[User]: " ++ branch_summary_prefix);
            try out.appendSlice(alloc, s);
            try out.appendSlice(alloc, branch_summary_suffix);
        },
        .compaction_summary => |s| {
            try appendPart(alloc, &out, &wrote, "[User]: " ++ compaction_summary_prefix);
            try out.appendSlice(alloc, s);
            try out.appendSlice(alloc, compaction_summary_suffix);
        },
        .tool_result => |content| {
            const text = try contentTextAlloc(alloc, content, "");
            defer alloc.free(text);
            if (text.len == 0) continue;
            try appendPart(alloc, &out, &wrote, "[Tool result]: ");
            const units = utf16Len(text);
            if (units <= tool_result_max_chars) {
                try out.appendSlice(alloc, text);
            } else {
                const head = try jstext.utf16Prefix(alloc, text, tool_result_max_chars);
                defer alloc.free(head);
                try out.appendSlice(alloc, head);
                var buf: [64]u8 = undefined;
                const tail = std.fmt.bufPrint(&buf, "\n\n[... {d} more characters truncated]", .{units - tool_result_max_chars}) catch unreachable;
                try out.appendSlice(alloc, tail);
            }
        },
        .assistant => |a| try serializeAssistant(alloc, &out, &wrote, a),
        .other => {},
    };
    return out.toOwnedSlice(alloc);
}

/// `serializeConversation`'s assistant arm.
///
/// Pi 1.4.0 omits the thinking blocks: "Thinking is omitted. Providers return summaries of the
/// real reasoning, and replayed thinking is often not part of the model's live context: for
/// example, a block that does not match its request is dropped. Including it can make the
/// summarization request larger than the context it summarizes. Visible text, tool calls, and
/// tool results record what happened."
fn serializeAssistant(alloc: Allocator, out: *Bytes, wrote: *bool, a: Object) !void {
    const content = a.get("content") orelse return error.MalformedMessage;
    if (content != .array) return error.MalformedMessage;
    var text: Bytes = .empty;
    defer text.deinit(alloc);
    var has_text = false;
    var calls: Bytes = .empty;
    defer calls.deinit(alloc);
    var has_calls = false;
    for (content.array.items) |block| {
        if (block != .object) return error.MalformedMessage;
        const kind = objectString(block.object, "type") orelse continue;
        if (std.mem.eql(u8, kind, "text")) {
            if (has_text) try text.append(alloc, '\n');
            has_text = true;
            if (block.object.get("text")) |t| switch (t) {
                .string => |s| try text.appendSlice(alloc, s),
                .null => {},
                else => return error.MalformedMessage,
            };
        } else if (std.mem.eql(u8, kind, "toolCall")) {
            if (has_calls) try calls.appendSlice(alloc, "; ");
            has_calls = true;
            try calls.appendSlice(alloc, try requireString(block.object, "name"));
            try calls.append(alloc, '(');
            const args = block.object.get("arguments") orelse return error.MalformedMessage;
            if (args != .object) return error.MalformedMessage;
            try appendArgs(alloc, &calls, args.object);
            try calls.append(alloc, ')');
        }
    }
    if (has_text) {
        try appendPart(alloc, out, wrote, "[Assistant]: ");
        try out.appendSlice(alloc, text.items);
    }
    if (has_calls) {
        try appendPart(alloc, out, wrote, "[Assistant tool calls]: ");
        try out.appendSlice(alloc, calls.items);
    }
}

/// `Object.entries(args).map(([k, v]) => `${k}=${JSON.stringify(v)}`).join(", ")`.
fn appendArgs(alloc: Allocator, out: *Bytes, args: Object) !void {
    const keys = args.keys();
    const values = args.values();
    var order: std.ArrayListUnmanaged(usize) = .empty;
    defer order.deinit(alloc);
    for (keys, 0..) |key, i| if (isIndexKey(key) != null) try order.append(alloc, i);
    std.mem.sort(usize, order.items, keys, lessIndex);
    for (keys, 0..) |key, i| if (isIndexKey(key) == null) try order.append(alloc, i);
    for (order.items, 0..) |i, n| {
        if (n != 0) try out.appendSlice(alloc, ", ");
        try out.appendSlice(alloc, keys[i]);
        try out.append(alloc, '=');
        // JSON.stringify(undefined) never occurs: parsed JSON has no undefined.
        try writeJsValue(alloc, out, values[i], 0);
    }
}

// ---------------------------------------------------------------------------
// the summarization request
// ---------------------------------------------------------------------------

/// The user message of the history summary request:
/// `<conversation>\n…\n</conversation>\n\n` [+ `<previous-summary>\n…\n</previous-summary>\n\n`] + prompt
/// [+ `\n\nAdditional focus: …`]. The prompt is the update prompt when a previous summary exists.
pub fn historyPrompt(alloc: Allocator, messages: []const Message, previous_summary_raw: ?[]const u8, custom_instructions: ?[]const u8) ![]u8 {
    // `previousSummary ? UPDATE : INITIAL`: an empty summary is falsy in JS.
    const previous_summary: ?[]const u8 = if (previous_summary_raw) |p| (if (p.len > 0) p else null) else null;
    const conversation = try serializeConversation(alloc, messages);
    defer alloc.free(conversation);
    var out: Bytes = .empty;
    errdefer out.deinit(alloc);
    try out.appendSlice(alloc, "<conversation>\n");
    try out.appendSlice(alloc, conversation);
    try out.appendSlice(alloc, "\n</conversation>\n\n");
    if (previous_summary) |p| {
        try out.appendSlice(alloc, "<previous-summary>\n");
        try out.appendSlice(alloc, p);
        try out.appendSlice(alloc, "\n</previous-summary>\n\n");
    }
    try out.appendSlice(alloc, if (previous_summary != null) update_summarization_prompt else summarization_prompt);
    // JS truthiness: an empty string adds nothing.
    if (custom_instructions) |c| if (c.len > 0) {
        try out.appendSlice(alloc, "\n\nAdditional focus: ");
        try out.appendSlice(alloc, c);
    };
    return out.toOwnedSlice(alloc);
}

/// The user message of the turn-prefix summary request (pi 1.4.0):
/// `# Conversation\n…\n\n# Instructions\n…` [+ `\n\nAdditional focus: …`].
pub fn turnPrefixPrompt(alloc: Allocator, messages: []const Message, custom_instructions: ?[]const u8) ![]u8 {
    const conversation = try serializeConversation(alloc, messages);
    defer alloc.free(conversation);
    var out: Bytes = .empty;
    errdefer out.deinit(alloc);
    try out.appendSlice(alloc, "# Conversation\n");
    try out.appendSlice(alloc, conversation);
    try out.appendSlice(alloc, "\n\n# Instructions\n");
    try out.appendSlice(alloc, turn_prefix_summarization_prompt);
    // JS truthiness: an empty string adds nothing.
    if (custom_instructions) |c| if (c.len > 0) {
        try out.appendSlice(alloc, "\n\nAdditional focus: ");
        try out.appendSlice(alloc, c);
    };
    return out.toOwnedSlice(alloc);
}

/// The output limit of a summary request.
///
/// Pi 1.4.0: the request carries no cap of its own. `generateSummaryWithUsage`'s `_reserveTokens`
/// is documented as unused ("summaries use the model's output limit", pi issue #9512), so
/// `reserveTokens` does not bound the summary any more: the model's own output limit is the cap.
///
/// Null when the model's limit is unknown: the wire then takes it from the model definition.
pub fn summaryMaxTokens(model_max_tokens: u64) ?u32 {
    if (model_max_tokens == 0) return null;
    return @intCast(@min(model_max_tokens, std.math.maxInt(u32)));
}

/// `createSummarizationOptions`: `reasoning` is the thinking level only for a reasoning model whose level
/// is set and not "off".
pub fn summaryReasoning(model_reasoning: bool, level: ?[]const u8) ?[]const u8 {
    const l = level orelse return null;
    if (!model_reasoning or l.len == 0 or std.mem.eql(u8, l, "off")) return null;
    return l;
}

// ---------------------------------------------------------------------------
// preparation
// ---------------------------------------------------------------------------

/// `CompactionPreparation`. Messages and paths borrow the session entries.
pub const Preparation = struct {
    first_kept_entry_id: []const u8,
    messages_to_summarize: []Message,
    turn_prefix_messages: []Message,
    is_split_turn: bool,
    tokens_before: f64,
    previous_summary: ?[]const u8,
    file_ops: FileOps,
    settings: Settings,
    /// Owns edited entry copies the messages borrow (projected preparations only).
    projection_arena: ?*std.heap.ArenaAllocator = null,

    pub fn deinit(self: *Preparation, alloc: Allocator) void {
        if (self.projection_arena) |a| {
            const child = a.child_allocator;
            a.deinit();
            child.destroy(a);
        }
        alloc.free(self.messages_to_summarize);
        alloc.free(self.turn_prefix_messages);
        self.file_ops.deinit(alloc);
    }
};

/// Why `prepare` returned nothing.
pub const NotPrepared = enum { already_compacted, nothing_to_compact };

pub fn whyNotPrepared(path: []const pi.Entry) NotPrepared {
    if (path.len > 0 and path[path.len - 1].kind == .compaction) return .already_compacted;
    return .nothing_to_compact;
}

fn addDetailsFiles(alloc: Allocator, prev: *const pi.Entry, ops: *FileOps) !void {
    // `!prevCompaction.fromHook && prevCompaction.details`
    if (prev.field("fromHook")) |h| switch (h) {
        .bool => |b| if (b) return,
        .null => {},
        else => return,
    };
    const details = prev.field("details") orelse return;
    if (details != .object) return;
    if (details.object.get("readFiles")) |v| if (v == .array) for (v.array.items) |f| {
        if (f != .string) return error.MalformedMessage;
        try ops.read.put(alloc, f.string, {});
    };
    if (details.object.get("modifiedFiles")) |v| if (v == .array) for (v.array.items) |f| {
        if (f != .string) return error.MalformedMessage;
        try ops.edited.put(alloc, f.string, {});
    };
}

fn messagesBetween(alloc: Allocator, entries: []const pi.Entry, from: usize, to: usize) ![]Message {
    var out: std.ArrayListUnmanaged(Message) = .empty;
    errdefer out.deinit(alloc);
    for (entries[from..to]) |*e| {
        if (e.kind == .compaction) continue;
        if (try entryMessage(e)) |m| try out.append(alloc, m);
    }
    return out.toOwnedSlice(alloc);
}

pub const Boundary = struct {
    /// Index of the latest compaction entry on the path.
    prev_compaction: ?usize,
    /// First entry index prepareCompaction considers: the previous compaction's firstKeptEntryId, else just after it.
    start: usize,
};

pub fn boundary(path: []const pi.Entry) Boundary {
    var prev: ?usize = null;
    var i = path.len;
    while (i > 0) {
        i -= 1;
        if (path[i].kind == .compaction) {
            prev = i;
            break;
        }
    }
    const p = prev orelse return .{ .prev_compaction = null, .start = 0 };
    if (path[p].compactionFirstKeptEntryId()) |k| for (path, 0..) |e, idx| {
        if (e.id()) |id| if (std.mem.eql(u8, id, k)) return .{ .prev_compaction = p, .start = idx };
    };
    return .{ .prev_compaction = p, .start = p + 1 };
}

/// `prepareCompaction(pathEntries, settings)`. Null when the branch ends in a compaction, when the first
/// kept entry has no id (needs migration), or when there is nothing to summarize.
pub fn prepare(alloc: Allocator, path: []const pi.Entry, settings: Settings) !?Preparation {
    if (path.len == 0 or path[path.len - 1].kind == .compaction) return null;
    for (path) |e| if (e.kind == .context_edit) return prepareProjected(alloc, path, settings);
    const bounds = boundary(path);
    const prev = bounds.prev_compaction;
    const previous_summary: ?[]const u8 = if (prev) |p| path[p].compactionSummary() else null;
    const boundary_start = bounds.start;
    const boundary_end = path.len;

    const ctx = try contextEntries(alloc, path);
    defer alloc.free(ctx);
    const ctx_messages = try contextMessages(alloc, ctx);
    defer alloc.free(ctx_messages);
    const tokens_before = (try estimateContextTokens(alloc, ctx_messages)).tokens;

    const cut = try findCutPoint(alloc, path, boundary_start, boundary_end, settings.keep_recent_tokens);
    const first_kept = path[cut.first_kept_entry_index].id() orelse return null;
    const history_end = if (cut.is_split_turn) cut.turn_start_index.? else cut.first_kept_entry_index;

    const to_summarize = try messagesBetween(alloc, path, boundary_start, history_end);
    errdefer alloc.free(to_summarize);
    const prefix: []Message = if (cut.is_split_turn)
        try messagesBetween(alloc, path, cut.turn_start_index.?, cut.first_kept_entry_index)
    else
        try alloc.alloc(Message, 0);
    errdefer alloc.free(prefix);
    if (to_summarize.len == 0 and prefix.len == 0) {
        alloc.free(to_summarize);
        alloc.free(prefix);
        return null;
    }

    var ops: FileOps = .{};
    errdefer ops.deinit(alloc);
    if (prev) |p| try addDetailsFiles(alloc, &path[p], &ops);
    for (to_summarize) |m| try extractFileOps(alloc, m, &ops);
    if (cut.is_split_turn) for (prefix) |m| try extractFileOps(alloc, m, &ops);

    return .{
        .first_kept_entry_id = first_kept,
        .messages_to_summarize = to_summarize,
        .turn_prefix_messages = prefix,
        .is_split_turn = cut.is_split_turn,
        .tokens_before = tokens_before,
        .previous_summary = previous_summary,
        .file_ops = ops,
        .settings = settings,
    };
}

fn projectedMessages(alloc: Allocator, proj: []const ProjectedEntry, from: usize, to: usize) ![]Message {
    var out: std.ArrayListUnmanaged(Message) = .empty;
    errdefer out.deinit(alloc);
    for (proj[from..to]) |*e| {
        if (e.entry.kind == .compaction) continue;
        if (e.message) |m| try out.append(alloc, m);
    }
    return out.toOwnedSlice(alloc);
}

/// Pi 1.4.0 `prepareCompaction` over `buildSessionProjection`. Used when the path holds a
/// `context_edit` (design decision: edit-free paths keep the pz raw-path route, which is
/// equivalent there and also understands pz's retainedTail).
/// The projection arena (edited entry copies the messages borrow) is owned by the Preparation.
fn prepareProjected(alloc: Allocator, path: []const pi.Entry, settings: Settings) !?Preparation {
    const arena = try alloc.create(std.heap.ArenaAllocator);
    arena.* = std.heap.ArenaAllocator.init(alloc);
    var handed_over = false;
    defer if (!handed_over) {
        arena.deinit();
        alloc.destroy(arena);
    };
    const a = arena.allocator();
    const proj = try project(a, path);
    var prev_idx: ?usize = null;
    for (proj, 0..) |e, i| if (e.entry.kind == .compaction and e.message != null) {
        prev_idx = i;
        break;
    };
    const boundary_start: usize = if (prev_idx) |p| p + 1 else 0;
    const previous_summary: ?[]const u8 = if (prev_idx) |p| proj[p].entry.compactionSummary() else null;
    var msgs: std.ArrayListUnmanaged(Message) = .empty;
    for (proj) |e| if (e.message) |m| try msgs.append(a, m);
    const tokens_before = (try estimateContextTokens(a, msgs.items)).tokens;

    const cut = try findProjectedCutPoint(a, proj, boundary_start, proj.len, settings.keep_recent_tokens);
    if (cut.first_kept_entry_index >= proj.len) return null;
    const first_kept = proj[cut.first_kept_entry_index].entry.id() orelse return null;
    const history_end = if (cut.is_split_turn) cut.turn_start_index.? else cut.first_kept_entry_index;
    const to_summarize = try projectedMessages(alloc, proj, boundary_start, history_end);
    errdefer alloc.free(to_summarize);
    const prefix: []Message = if (cut.is_split_turn)
        try projectedMessages(alloc, proj, cut.turn_start_index.?, cut.first_kept_entry_index)
    else
        try alloc.alloc(Message, 0);
    errdefer alloc.free(prefix);
    if (to_summarize.len == 0 and prefix.len == 0) {
        alloc.free(to_summarize);
        alloc.free(prefix);
        return null;
    }
    var ops: FileOps = .{};
    errdefer ops.deinit(alloc);
    if (prev_idx) |p| try addDetailsFiles(alloc, &proj[p].entry, &ops);
    for (to_summarize) |m| try extractFileOps(alloc, m, &ops);
    for (prefix) |m| try extractFileOps(alloc, m, &ops);
    handed_over = true;
    return .{
        .projection_arena = arena,
        .first_kept_entry_id = first_kept,
        .messages_to_summarize = to_summarize,
        .turn_prefix_messages = prefix,
        .is_split_turn = cut.is_split_turn,
        .tokens_before = tokens_before,
        .previous_summary = previous_summary,
        .file_ops = ops,
        .settings = settings,
    };
}

/// The two summary requests `compact()` makes for a preparation, and how their answers merge.
pub const Plan = struct {
    /// History request user text; null when only the turn prefix is summarized ("No prior history.").
    history: ?[]u8,
    /// Turn-prefix request user text; non-null exactly for a split turn with prefix messages.
    turn_prefix: ?[]u8,

    pub fn deinit(self: Plan, alloc: Allocator) void {
        if (self.history) |h| alloc.free(h);
        if (self.turn_prefix) |t| alloc.free(t);
    }
};

pub const no_prior_history = "No prior history.";
pub const turn_context_separator = "\n\n---\n\n**Turn Context (split turn):**\n\n";

pub fn plan(alloc: Allocator, prep: *const Preparation, custom_instructions: ?[]const u8) !Plan {
    if (prep.is_split_turn and prep.turn_prefix_messages.len > 0) {
        const history: ?[]u8 = if (prep.messages_to_summarize.len > 0)
            try historyPrompt(alloc, prep.messages_to_summarize, prep.previous_summary, custom_instructions)
        else
            null;
        errdefer if (history) |h| alloc.free(h);
        return .{ .history = history, .turn_prefix = try turnPrefixPrompt(alloc, prep.turn_prefix_messages, custom_instructions) };
    }
    return .{ .history = try historyPrompt(alloc, prep.messages_to_summarize, prep.previous_summary, custom_instructions), .turn_prefix = null };
}

/// Merge the answers: `history\n\n---\n\n**Turn Context (split turn):**\n\nprefix` for a split turn, else the
/// history text, then the file-operations footer. Caller frees.
pub fn mergeSummary(alloc: Allocator, history_text: ?[]const u8, turn_prefix_text: ?[]const u8, lists: FileLists) ![]u8 {
    var out: Bytes = .empty;
    errdefer out.deinit(alloc);
    if (turn_prefix_text) |t| {
        try out.appendSlice(alloc, history_text orelse no_prior_history);
        try out.appendSlice(alloc, turn_context_separator);
        try out.appendSlice(alloc, t);
    } else try out.appendSlice(alloc, history_text orelse return error.MalformedMessage);
    const footer = try formatFileOperations(alloc, lists.read_files, lists.modified_files);
    defer alloc.free(footer);
    try out.appendSlice(alloc, footer);
    return out.toOwnedSlice(alloc);
}

/// The text the compaction summary becomes in the next request: prefix, summary, suffix.
pub fn compactionSummaryText(alloc: Allocator, summary: []const u8) ![]u8 {
    return std.fmt.allocPrint(alloc, "{s}{s}{s}", .{ compaction_summary_prefix, summary, compaction_summary_suffix });
}

/// The text a branch summary becomes in context.
pub fn branchSummaryText(alloc: Allocator, summary: []const u8) ![]u8 {
    return std.fmt.allocPrint(alloc, "{s}{s}{s}", .{ branch_summary_prefix, summary, branch_summary_suffix });
}

/// `estimateMessagesTokens` of AgentSession: the sum of `estimateTokens` over context messages.
pub fn estimateMessagesTokens(alloc: Allocator, messages: []const Message) Error!u64 {
    var total: u64 = 0;
    for (messages) |m| total += try estimateTokens(alloc, m);
    return total;
}

// ---------------------------------------------------------------------------
// summary failures
// ---------------------------------------------------------------------------

pub const history_label = "Summarization";
pub const turn_prefix_label = "Turn prefix summarization";
pub const history_tool_call_failure = "Summarization attempted to call a tool";
pub const turn_prefix_tool_call_failure = "Turn prefix summarization attempted to call a tool";

/// The `stopReason` of a summarization response.
pub const FailureStop = enum { stop, length, tool_use, error_stop, aborted };

/// `getSummarizationFailure(response, label)`: the error text when a response must not become a
/// checkpoint. An aborted response is not a failure here (the caller checks its signal). Caller frees.
pub fn summarizationFailure(alloc: Allocator, label: []const u8, stop: FailureStop, error_message: []const u8) !?[]u8 {
    switch (stop) {
        .error_stop => return try std.fmt.allocPrint(alloc, "{s} failed: {s}", .{ label, if (error_message.len > 0) error_message else "Unknown error" }),
        .length => return try std.fmt.allocPrint(alloc, "{s} failed: generation hit the token cap and the summary is incomplete", .{label}),
        .stop, .tool_use, .aborted => return null,
    }
}

// ---------------------------------------------------------------------------
// cancel texts
// ---------------------------------------------------------------------------

/// A manual `/compact` the user aborted: `compact()` throws `Compaction cancelled`
/// (agent-session.js:2265, `:2295`) and the interactive mode shows it as `Error: Compaction cancelled`
/// (interactive-mode.js:2957, `:3755-3759`).
pub const compaction_cancelled = "Compaction cancelled";
/// An aborted automatic compaction: `showStatus("Auto-compaction cancelled")`
/// (interactive-mode.js:2960).
pub const auto_compaction_cancelled = "Auto-compaction cancelled";
/// An aborted tree-navigation summary: `navigateTree` returns `{aborted: true}` and the interactive
/// mode shows it as `showStatus("Branch summarization cancelled")`
/// (branch-summarization.js:230-245, interactive-mode.js:4675).
pub const branch_summarization_cancelled = "Branch summarization cancelled";

/// The summarization a cancel interrupted.
pub const Cancelled = enum { compaction, auto_compaction, branch_summarization };

/// Pi's text for an aborted summarization. An abort is never the generic `Aborted.` (audit D.4).
pub fn cancelText(what: Cancelled) []const u8 {
    return switch (what) {
        .compaction => compaction_cancelled,
        .auto_compaction => auto_compaction_cancelled,
        .branch_summarization => branch_summarization_cancelled,
    };
}

// ---------------------------------------------------------------------------
// writing the result
// ---------------------------------------------------------------------------

/// The usage of a summarization response as pi-ai's openai-completions provider writes it:
/// `{input, output, cacheRead, cacheWrite, reasoning, totalTokens, cost}`. pz providers do not report
/// reasoning tokens (written as 0, the provider's default) and carry no model cost table, so `cost` is the
/// zeros pi-ai writes for a model whose cost is 0 (models.json models default to 0).
pub const Usage = struct {
    input: u64,
    output: u64,
    cache_read: u64,
    cache_write: u64,
    total: u64,
};

/// compaction.js `combineUsage` for two usages that both carry `reasoning` and no `cacheWrite1h`.
pub fn combineUsage(first: Usage, second: Usage) Usage {
    return .{
        .input = first.input + second.input,
        .output = first.output + second.output,
        .cache_read = first.cache_read + second.cache_read,
        .cache_write = first.cache_write + second.cache_write,
        .total = first.total + second.total,
    };
}

/// The usage of a summary response as pi-ai's providers write it:
/// `{input, output, cacheRead, cacheWrite, reasoning, totalTokens, cost}`. Shared by the
/// compaction entry's `usage` and the `usage` ledger row (pi 1.4.0 `appendUsage`).
pub fn usageValue(arena: Allocator, u: Usage) !Value {
    var obj: Object = .{};
    inline for (.{
        .{ "input", u.input },
        .{ "output", u.output },
        .{ "cacheRead", u.cache_read },
        .{ "cacheWrite", u.cache_write },
        .{ "reasoning", @as(u64, 0) },
        .{ "totalTokens", u.total },
    }) |pair| try obj.put(arena, pair[0], .{ .integer = std.math.cast(i64, pair[1]) orelse return error.MalformedMessage });
    var cost: Object = .{};
    inline for (.{ "input", "output", "cacheRead", "cacheWrite", "total" }) |key| try cost.put(arena, key, .{ .integer = 0 });
    try obj.put(arena, "cost", .{ .object = cost });
    return .{ .object = obj };
}

/// `sessionManager.appendCompaction(summary, firstKeptEntryId, tokensBefore, details, false)`: append a
/// compaction entry (child of the last entry) with `details: {readFiles, modifiedFiles}` and
/// `fromHook: false`, as Pi writes it. `first_kept_entry_id` is null for a retain-none compaction,
/// which stores its own id (Pi 1.4.0 `firstKeptEntryId ?? id`), and the entry carries the
/// `systemMessage` Pi snapshots at the boundary. All strings are copied into the session's arena.
pub fn appendCompaction(
    session: *pi.Session,
    id: []const u8,
    timestamp: []const u8,
    summary: []const u8,
    first_kept_entry_id: ?[]const u8,
    tokens_before: f64,
    lists: FileLists,
    usage: ?Usage,
) !void {
    const arena = session.allocator();
    const parent: ?[]const u8 = if (session.entries.items.len == 0) null else session.entries.items[session.entries.items.len - 1].id();
    var entry = try pi.newCompaction(
        arena,
        try arena.dupe(u8, id),
        if (parent) |p| try arena.dupe(u8, p) else null,
        try arena.dupe(u8, timestamp),
        try arena.dupe(u8, summary),
        if (first_kept_entry_id) |kept| try arena.dupe(u8, kept) else try arena.dupe(u8, id),
        null,
    );
    // `getCurrentSystemMessage(this.buildSessionProjection().messages)`: the prompt and tool
    // state the compaction boundary checkpointed. It is read before this entry is appended,
    // so it describes the context the summary replaces.
    const system_message = try currentSystemMessage(arena, session);
    const whole = @floor(tokens_before) == tokens_before and @abs(tokens_before) < 9.0e15;
    try entry.obj.put(arena, "tokensBefore", if (whole) .{ .integer = @intFromFloat(tokens_before) } else .{ .float = tokens_before });
    var details: Object = .{};
    inline for (.{ .{ "readFiles", lists.read_files }, .{ "modifiedFiles", lists.modified_files } }) |pair| {
        var arr: std.json.Array = .init(arena);
        for (pair[1]) |f| try arr.append(.{ .string = try arena.dupe(u8, f) });
        try details.put(arena, pair[0], .{ .array = arr });
    }
    try entry.obj.put(arena, "details", .{ .object = details });
    // Pi's key order: details, usage, fromHook, then the spread systemMessage.
    if (usage) |u| try entry.obj.put(arena, "usage", try usageValue(arena, u));
    try entry.obj.put(arena, "fromHook", .{ .bool = false });
    if (system_message) |message| try pi.putSystemMessage(arena, &entry.obj, timestamp, message);
    try pi.appendEntry(session, entry);
}

/// Pi 1.4.0 `getCurrentSystemMessage` (pi-ai `utils/transcript.js`) over the session's
/// model context, `buildSessionProjection().messages`: every system message replayed into
/// one. Later `content` is appended to the base prompt, `sections` are patched by name (a
/// null value removes one) and tool removals precede additions by name. Tools keep their
/// position. A retained compaction contributes the prompt it checkpointed. Null when the
/// context holds no system message, which is when Pi writes no `systemMessage` at all.
pub fn currentSystemMessage(arena: Allocator, session: *const pi.Session) !?Object {
    const entries = try pi.buildContextEntries(arena, session, null);
    defer arena.free(entries);
    const projection = try pi.applyContextEdits(arena, entries);
    defer arena.free(projection);

    var content: Bytes = .empty;
    var sections: std.StringArrayHashMapUnmanaged(Value) = .empty;
    var tools: std.StringArrayHashMapUnmanaged(Value) = .empty;
    var found = false;
    for (projection) |*entry| switch (entry.kind) {
        // `sessionEntryToContextMessages`: `entry.systemMessage` leads the summary.
        .compaction => if (entry.field("systemMessage")) |value| {
            if (value == .object) {
                found = true;
                try absorbSystemMessage(arena, value.object, &content, &sections, &tools);
            }
        },
        .message => {
            const message = entry.messageObject() orelse continue;
            if (!std.mem.eql(u8, objectString(message, "role") orelse "", "system")) continue;
            found = true;
            try absorbSystemMessage(arena, message, &content, &sections, &tools);
        },
        else => {},
    };
    if (!found) return null;
    var out: Object = .{};
    try out.put(arena, "role", .{ .string = "system" });
    try out.put(arena, "content", .{ .string = try content.toOwnedSlice(arena) });
    if (sections.count() > 0) {
        var map: Object = .{};
        for (sections.keys(), sections.values()) |name, section| try map.put(arena, name, section);
        try out.put(arena, "sections", .{ .object = map });
    }
    if (tools.count() > 0) {
        var list: std.json.Array = .init(arena);
        for (tools.values()) |tool| try list.append(tool);
        try out.put(arena, "toolsAdded", .{ .array = list });
    }
    return out;
}

/// Fold one system message into the replayed prompt state.
fn absorbSystemMessage(
    arena: Allocator,
    message: Object,
    content: *Bytes,
    sections: *std.StringArrayHashMapUnmanaged(Value),
    tools: *std.StringArrayHashMapUnmanaged(Value),
) !void {
    const text = try contentTextAlloc(arena, try contentOrEmpty(message), "\n");
    defer arena.free(text);
    if (text.len > 0) {
        if (content.items.len > 0) try content.appendSlice(arena, "\n\n");
        try content.appendSlice(arena, text);
    }
    if (message.get("sections")) |value| {
        if (value == .object) for (value.object.keys(), value.object.values()) |name, section| {
            if (section == .null) {
                _ = sections.orderedRemove(name);
            } else try sections.put(arena, name, section);
        };
    }
    if (message.get("toolsRemoved")) |value| {
        if (value == .array) for (value.array.items) |tool| {
            if (tool != .object) continue;
            const name = objectString(tool.object, "name") orelse continue;
            _ = tools.orderedRemove(name);
        };
    }
    if (message.get("toolsAdded")) |value| {
        if (value == .array) for (value.array.items) |tool| {
            if (tool != .object) continue;
            const name = objectString(tool.object, "name") orelse continue;
            try tools.put(arena, name, tool);
        };
    }
}
