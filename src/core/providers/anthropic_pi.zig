//! Pi 1.4.0's Anthropic Messages request writer.
//!
//! Port of pi-ai 1.4.0 `pi-ai/dist/api/anthropic-messages.js`: `buildParams`,
//! `convertMessages`, `convertTools`, `getCacheControl` and `getBetaFeatures`.
//! The bytes are Pi's: same fields, same order, same values, so a Pi profile
//! and Pi 1.4.0 send the same request to the same endpoint.
//!
//! pz's own Anthropic writer (in `anthropic.zig`) is untouched: this one is
//! only used for a Pi-profile request, which says so on the request.
const std = @import("std");
const api = @import("api.zig");
const cs = @import("constrained_sampling.zig");
const text = @import("text.zig");
const transcript = @import("transcript.zig");
const hc = @import("http_client.zig");
const pj = @import("../pi_stream_json.zig");

const Allocator = std.mem.Allocator;
const Msg = api.Msg;
const Tool = api.Tool;

// ── Constants (pi-ai `anthropic-messages.js`) ─────────────────────────

pub const inline_tools_beta = "inline-tools-2026-09-15";
pub const fine_grained_tool_streaming_beta = "fine-grained-tool-streaming-2025-05-14";
pub const interleaved_thinking_beta = "interleaved-thinking-2025-05-14";
pub const server_side_fallback_beta = "server-side-fallback-2026-07-01";
pub const mid_conversation_output_config_beta = "mid-conversation-output-config-2026-07-01";
pub const thinking_binding_controls_beta = "thinking-binding-controls-2026-08-01";

/// pi-ai `DEFERRED_TOOL_PLACEHOLDER`: the stable tool that keeps Anthropic's
/// hidden scaffolding inside the cached prefix. It is never callable.
pub const deferred_placeholder_name = "__pi_deferred_placeholder__";
const deferred_placeholder_description = "Reserved placeholder. Never available. Never call this.";

/// pi-ai `claudeCodeIdentity`: the system prompt an OAuth (Claude
/// subscription) request must carry.
pub const claude_code_identity = "You are Claude Code, Anthropic's official CLI for Claude.";

/// pi-ai `claudeCodeVersion` (`anthropic-messages.js`): the version an OAuth
/// request claims in its `user-agent`.
pub const claude_code_version = "2.1.280";

/// The `user-agent` of an OAuth request: pi sends `claude-cli/<version>`.
pub const claude_code_user_agent = "claude-cli/" ++ claude_code_version;

/// pi-ai's default thinking budget when the request names none.
pub const default_thinking_budget: u32 = 1024;

// ── Model flags ───────────────────────────────────────────────────────

/// The model-level facts Pi's Anthropic writer reads: `model.reasoning`,
/// `model.thinkingLevelMap` and `model.compat` (pi-ai `getAnthropicCompat`).
///
/// pz does not model pi-ai's `compat` object field by field; this struct is
/// the resolved subset the writer reads.
pub const Model = api.PiModel;

/// Pi 1.4.0's built-in Anthropic catalog, as far as the writer reads it. The
/// flags come from the generated model metadata in Pi's bundle
/// (`pi-coding-agent/dist/bundle/chunks/`, the `anthropic` provider models).
const claude_models = [_]struct { name: []const u8, model: Model }{
    .{ .name = "claude-fable-5", .model = .{
        .reasoning = true,
        .thinking_off = false,
        .supports_mid_convo_system_messages = true,
        .supports_mid_convo_tool_changes = true,
        .force_adaptive_thinking = true,
        .max_tokens = 128_000,
    } },
    .{ .name = "claude-fable-5-1", .model = .{
        .reasoning = true,
        .thinking_off = false,
        .supports_mid_convo_system_messages = true,
        .supports_mid_convo_tool_changes = true,
        .supports_mid_convo_effort = true,
        .force_adaptive_thinking = true,
        .max_tokens = 128_000,
    } },
    .{ .name = "claude-haiku-4-5", .model = .{ .reasoning = true, .max_tokens = 64_000 } },
    .{ .name = "claude-haiku-4-5-20251001", .model = .{ .reasoning = true, .max_tokens = 64_000 } },
    .{ .name = "claude-haiku-5-5", .model = .{
        .reasoning = true,
        .supports_mid_convo_system_messages = true,
        .supports_mid_convo_tool_changes = true,
        .supports_mid_convo_effort = true,
        .force_adaptive_thinking = true,
        .supports_temperature = false,
        .max_tokens = 128_000,
    } },
    .{ .name = "claude-opus-4-5", .model = .{ .reasoning = true, .max_tokens = 64_000 } },
    .{ .name = "claude-opus-4-5-20251101", .model = .{ .reasoning = true, .max_tokens = 64_000 } },
    .{ .name = "claude-opus-4-6", .model = .{
        .reasoning = true,
        .force_adaptive_thinking = true,
        .max_tokens = 128_000,
    } },
    .{ .name = "claude-opus-4-7", .model = .{
        .reasoning = true,
        .force_adaptive_thinking = true,
        .max_tokens = 128_000,
    } },
    .{ .name = "claude-opus-4-8", .model = .{
        .reasoning = true,
        .supports_mid_convo_system_messages = true,
        .supports_mid_convo_tool_changes = true,
        .force_adaptive_thinking = true,
        .max_tokens = 128_000,
    } },
    .{ .name = "claude-opus-5", .model = .{
        .reasoning = true,
        .supports_mid_convo_system_messages = true,
        .supports_mid_convo_tool_changes = true,
        .supports_mid_convo_effort = true,
        .force_adaptive_thinking = true,
        .supports_temperature = false,
        .max_tokens = 128_000,
    } },
    .{ .name = "claude-opus-5-5", .model = .{
        .reasoning = true,
        .thinking_off = false,
        .supports_mid_convo_system_messages = true,
        .supports_mid_convo_tool_changes = true,
        .supports_mid_convo_effort = true,
        .force_adaptive_thinking = true,
        .supports_temperature = false,
        .max_tokens = 128_000,
    } },
    .{ .name = "claude-sonnet-4-5", .model = .{ .reasoning = true, .max_tokens = 64_000 } },
    .{ .name = "claude-sonnet-4-5-20250929", .model = .{ .reasoning = true, .max_tokens = 64_000 } },
    .{ .name = "claude-sonnet-4-6", .model = .{
        .reasoning = true,
        .force_adaptive_thinking = true,
        .max_tokens = 128_000,
    } },
    .{ .name = "claude-sonnet-5", .model = .{
        .reasoning = true,
        .supports_mid_convo_system_messages = true,
        .supports_mid_convo_tool_changes = true,
        .supports_mid_convo_effort = true,
        .force_adaptive_thinking = true,
        .supports_temperature = false,
        .max_tokens = 128_000,
    } },
    .{ .name = "claude-sonnet-5-5", .model = .{
        .reasoning = true,
        .thinking_off = false,
        .supports_mid_convo_system_messages = true,
        .supports_mid_convo_tool_changes = true,
        .supports_mid_convo_effort = true,
        .force_adaptive_thinking = true,
        .supports_temperature = false,
        .max_tokens = 128_000,
    } },
};

/// The flags of one Anthropic model. The longest matching id wins, so a dated
/// id (`claude-opus-5-20260101`) takes its base model's flags. An unknown
/// model gets the zero value: it does not think and takes no mid-conversation
/// changes.
pub fn modelFor(id: []const u8) Model {
    var best: ?Model = null;
    var best_len: usize = 0;
    for (claude_models) |entry| {
        if (id.len >= entry.name.len and
            std.mem.eql(u8, id[0..entry.name.len], entry.name) and
            entry.name.len > best_len)
        {
            best = entry.model;
            best_len = entry.name.len;
        }
    }
    return best orelse .{};
}

/// pi-ai `isOAuthToken`: a Claude subscription token is recognised by the
/// token itself, not by a flag on the credential.
pub fn isOAuthToken(key: []const u8) bool {
    return std.mem.indexOf(u8, key, "sk-ant-oat") != null;
}

// ── Request knobs ─────────────────────────────────────────────────────

/// pi-ai `cacheRetention`.
pub const Retention = enum { short, long, none };

/// The request knobs pi-ai's Anthropic writer reads beyond `providers.Opts`.
pub const Spec = struct {
    /// pi-ai `options.cacheRetention`: "short" (the default), "long" or
    /// "none".
    cache_retention: Retention = .short,
    /// pi-ai `options.thinkingDisplay`.
    thinking_display: []const u8 = "summarized",
    /// pi-ai `options.effort`: the effort an adaptive-thinking model takes.
    effort: ?[]const u8 = null,
};

/// pi-ai `getCacheControl`: the prompt-cache breakpoint of one request.
pub const CacheControl = struct {
    /// The one-hour retention of a long-retention request.
    ttl: ?[]const u8 = null,
};

/// What the writer decided about one request. The body and the beta header
/// read the same decision, so they never disagree.
pub const Shape = struct {
    /// The model's flags.
    model: Model,
    /// The tools change mid-conversation, through `tool_addition` blocks.
    native_tool_changes: bool,
    /// The request asks for thinking.
    thinking_enabled: bool,
    /// The transcript's tool set is not empty.
    has_tools: bool,
};

/// The request's shape: pi-ai's `nativeToolChanges` and `thinkingEnabled`.
pub fn shape(ar: Allocator, req: api.Request) !Shape {
    const model = req.pi_model orelse modelFor(req.model);
    const resolved = try resolve(ar, req, model);
    const current = try transcript.getCurrentTools(ar, resolved.msgs);
    return .{
        .model = model,
        .native_tool_changes = model.supports_mid_convo_system_messages and
            model.supports_mid_convo_tool_changes and resolved.initial_tools.len > 0,
        .thinking_enabled = req.opts.thinking != .off,
        .has_tools = current.len > 0,
    };
}

/// The transcript the writer reads, the way pi-ai resolves it.
const Resolved = struct {
    /// The resolved transcript.
    msgs: []const Msg,
    /// The leading system message, when the transcript has one.
    initial: ?Msg,
    /// The leading system message's text.
    initial_text: []const u8,
    /// The tools the leading system message declares.
    initial_tools: []const Tool,
};

fn resolve(ar: Allocator, req: api.Request, model: Model) !Resolved {
    const msgs = try normalize(ar, req);
    // pi-ai `resolveTranscript`: a model without mid-conversation system
    // messages folds every system message into the leading one.
    const resolved = if (model.supports_mid_convo_system_messages)
        msgs
    else
        (try transcript.collapseSystemMessages(ar, .{ .msgs = msgs })).msgs;
    const initial = transcript.getInitialSystemMessage(resolved);
    return .{
        .msgs = resolved,
        .initial = initial,
        .initial_text = if (initial) |m| try text.getSystemMessageText(ar, m) else "",
        .initial_tools = if (initial) |m| m.tools_added else &.{},
    };
}

fn cacheControl(model: Model, retention: Retention) ?CacheControl {
    if (retention == .none) return null;
    return .{
        .ttl = if (retention == .long and model.supports_long_cache_retention) "1h" else null,
    };
}

// ── Claude Code tool names (pi-ai `toClaudeCodeName`) ─────────────────

/// pi-ai `claudeCodeTools`: the tool names Claude Code uses, matched without
/// regard to case. An OAuth request renames its tools to these.
const claude_code_tools = [_][]const u8{
    "Read",           "Write",          "Edit",            "Bash",
    "Grep",           "Glob",           "AskUserQuestion", "EnterPlanMode",
    "ExitPlanMode",   "KillShell",      "NotebookEdit",    "Skill",
    "Task",           "TaskOutput",     "TodoWrite",       "WebFetch",
    "WebSearch",
};

fn toClaudeCodeName(name: []const u8) []const u8 {
    for (claude_code_tools) |cc| {
        if (std.ascii.eqlIgnoreCase(cc, name)) return cc;
    }
    return name;
}

// ── The transcript Pi sees ─────────────────────────────────────────────

const Role = enum { system, user, assistant, tool_result };

/// One content block of a Pi message.
const Block = union(enum) {
    text: []const u8,
    image: api.ImagePart,
    thinking: struct {
        text: []const u8,
        signature: []const u8 = "",
        redacted: bool = false,
    },
    tool_call: api.ToolCall,
};

/// A Pi message: the shape pi-ai's writer consumes.
const PiMsg = struct {
    role: Role,
    /// system: the message content.
    text: []const u8 = "",
    /// system: the prompt sections.
    sections: []const api.Section = &.{},
    /// system: the tools this message declares.
    tools_added: []const Tool = &.{},
    /// system: the tools this message withdraws.
    tools_removed: []const api.ToolRef = &.{},
    /// user / assistant: the content blocks.
    blocks: []const Block = &.{},
    /// assistant: the turn came from this model (pi-ai `isSameModel`).
    same_model: bool = false,
    /// assistant: the turn failed or was aborted (pi-ai `stopReason`).
    failed: bool = false,
    /// tool result: the call this answers.
    tool_call_id: []const u8 = "",
    tool_name: []const u8 = "",
    is_error: bool = false,
};

/// pi-ai `normalizeContext`: the leading system message declares the tools.
fn normalize(ar: Allocator, req: api.Request) ![]const Msg {
    if (req.msgs.len == 0) return req.msgs;
    if (req.msgs[0].role != .system) {
        // pi-ai `createInitialSystemMessage`: with no leading system message,
        // one is made for the tools.
        if (req.tools.len == 0) return req.msgs;
        const out = try ar.alloc(Msg, req.msgs.len + 1);
        out[0] = .{ .role = .system, .parts = &.{}, .tools_added = req.tools };
        @memcpy(out[1..], req.msgs);
        return out;
    }
    if (req.msgs[0].tools_added.len > 0 or req.tools.len == 0) return req.msgs;
    const out = try ar.alloc(Msg, req.msgs.len);
    @memcpy(out, req.msgs);
    out[0].tools_added = req.tools;
    return out;
}

fn toPiMessages(ar: Allocator, req: api.Request, msgs: []const Msg) ![]const PiMsg {
    const out = try ar.alloc(PiMsg, msgs.len);
    for (msgs, out) |msg, *dst| {
        dst.* = switch (msg.role) {
            .system => blk: {
                break :blk .{
                    .role = .system,
                    .text = try text.contentText(ar, msg.parts, "\n"),
                    .sections = msg.sections,
                    .tools_added = msg.tools_added,
                    .tools_removed = msg.tools_removed,
                };
            },
            .user => blk: {
                var blocks: std.ArrayList(Block) = .empty;
                for (msg.parts) |part| switch (part) {
                    .text => |t| try blocks.append(ar, .{ .text = t }),
                    .image => |img| try blocks.append(ar, .{ .image = img }),
                    else => {},
                };
                break :blk .{ .role = .user, .blocks = try blocks.toOwnedSlice(ar) };
            },
            .assistant => blk: {
                break :blk .{
                    .role = .assistant,
                    .blocks = try assistantBlocks(ar, msg),
                    .same_model = assistantIsSameModel(msg, req),
                    .failed = msg.failed,
                };
            },
            .tool => blk: {
                var blocks: std.ArrayList(Block) = .empty;
                var id: []const u8 = "";
                var name: []const u8 = "";
                var is_error = false;
                for (msg.parts) |part| switch (part) {
                    .text => |t| try blocks.append(ar, .{ .text = t }),
                    .image => |img| try blocks.append(ar, .{ .image = img }),
                    .tool_result => |tr| {
                        id = tr.id;
                        name = tr.id;
                        is_error = tr.is_err;
                        try blocks.append(ar, .{ .text = tr.output });
                        for (tr.images) |img| try blocks.append(ar, .{ .image = img });
                    },
                    else => {},
                };
                break :blk .{
                    .role = .tool_result,
                    .blocks = try blocks.toOwnedSlice(ar),
                    .tool_call_id = id,
                    .tool_name = name,
                    .is_error = is_error,
                };
            },
        };
    }
    return out;
}

/// pi-ai `isSameModel`: the turn came from the model the request goes to.
fn assistantIsSameModel(msg: Msg, req: api.Request) bool {
    if (msg.pi_assistant) |pa| {
        if (!std.mem.eql(u8, pa.model, req.model)) return false;
        if (req.provider) |provider| {
            if (!std.mem.eql(u8, pa.provider, provider)) return false;
        }
        return true;
    }
    // Without the Pi snapshot the turn cannot be attributed: it is treated
    // as this model's, which keeps a signed thinking block.
    return true;
}

/// The assistant turn's blocks. The Pi snapshot is the model-visible truth;
/// the legacy parts are the fallback.
fn assistantBlocks(ar: Allocator, msg: Msg) ![]const Block {
    var blocks: std.ArrayList(Block) = .empty;
    if (msg.pi_assistant) |pa| {
        for (pa.content) |content| switch (content) {
            .text => |t| try blocks.append(ar, .{ .text = t }),
            .thinking => |t| try blocks.append(ar, .{ .thinking = .{
                .text = t.text,
                .signature = t.signature orelse "",
                .redacted = t.redacted orelse false,
            } }),
            .tool_call => |tc| try blocks.append(ar, .{ .tool_call = tc.call }),
        };
        return blocks.toOwnedSlice(ar);
    }
    for (msg.thinking) |th| {
        if (th.foreign) continue;
        try blocks.append(ar, .{ .thinking = .{ .text = th.text, .signature = th.signature } });
    }
    for (msg.parts) |part| switch (part) {
        .text => |t| try blocks.append(ar, .{ .text = t }),
        .tool_call => |tc| try blocks.append(ar, .{ .tool_call = tc }),
        else => {},
    };
    return blocks.toOwnedSlice(ar);
}

// ── pi-ai `transformMessages` ──────────────────────────────────────────

/// pi-ai `normalizeToolCallId`: Anthropic wants `^[a-zA-Z0-9_-]+$`, at most 64.
fn normalizeToolCallId(ar: Allocator, id: []const u8) ![]const u8 {
    const n = @min(id.len, 64);
    const out = try ar.alloc(u8, n);
    for (id[0..n], 0..) |c, i| {
        out[i] = switch (c) {
            'a'...'z', 'A'...'Z', '0'...'9', '_', '-' => c,
            else => '_',
        };
    }
    return out;
}

/// pi-ai `transformMessages`: the thinking rules, the tool call ids, and the
/// synthetic result for a tool call nobody answered.
fn transformMessages(ar: Allocator, msgs: []const PiMsg) ![]const PiMsg {
    var out: std.ArrayList(PiMsg) = .empty;
    // A tool call nobody answered gets a synthetic result, so the request
    // never carries an unanswered call.
    var pending: std.ArrayList(Block) = .empty;
    var answered: std.StringHashMapUnmanaged(void) = .empty;

    for (msgs) |msg| {
        switch (msg.role) {
            .assistant => {
                try closePending(ar, &out, &pending, &answered);
                // A failed or aborted turn is not replayed.
                if (msg.failed) continue;
                var blocks: std.ArrayList(Block) = .empty;
                for (msg.blocks) |block| switch (block) {
                    .thinking => |t| {
                        // Another model's thinking is dropped: its signature
                        // is not valid here.
                        if (!msg.same_model) continue;
                        if (t.redacted or t.signature.len > 0) {
                            try blocks.append(ar, .{ .thinking = t });
                            continue;
                        }
                        if (std.mem.trim(u8, t.text, " \t\r\n").len == 0) continue;
                        try blocks.append(ar, .{ .thinking = t });
                    },
                    .tool_call => |tc| {
                        var copy = tc;
                        if (!msg.same_model) copy.id = try normalizeToolCallId(ar, tc.id);
                        try blocks.append(ar, .{ .tool_call = copy });
                    },
                    else => try blocks.append(ar, block),
                };
                try out.append(ar, .{
                    .role = .assistant,
                    .blocks = try blocks.toOwnedSlice(ar),
                    .same_model = msg.same_model,
                });
                pending.clearRetainingCapacity();
                for (blocks.items) |block| if (block == .tool_call) try pending.append(ar, block);
                answered.clearRetainingCapacity();
            },
            .tool_result => {
                try answered.put(ar, msg.tool_call_id, {});
                try out.append(ar, msg);
            },
            .user => {
                try closePending(ar, &out, &pending, &answered);
                try out.append(ar, msg);
            },
            .system => try out.append(ar, msg),
        }
    }
    try closePending(ar, &out, &pending, &answered);
    return out.toOwnedSlice(ar);
}

fn closePending(
    ar: Allocator,
    out: *std.ArrayList(PiMsg),
    pending: *std.ArrayList(Block),
    answered: *std.StringHashMapUnmanaged(void),
) !void {
    if (pending.items.len == 0) return;
    for (pending.items) |block| {
        const tc = block.tool_call;
        if (answered.contains(tc.id)) continue;
        try out.append(ar, .{
            .role = .tool_result,
            .blocks = &.{.{ .text = "No result provided" }},
            .tool_call_id = tc.id,
            .tool_name = tc.name,
            .is_error = true,
        });
    }
    pending.clearRetainingCapacity();
    answered.clearRetainingCapacity();
}

// ── The converted request ─────────────────────────────────────────────

const OutRole = enum { user, assistant, system };

const OutBlock = union(enum) {
    text: []const u8,
    image: api.ImagePart,
    tool_use: struct { id: []const u8, name: []const u8, input: []const u8 },
    tool_result: struct { id: []const u8, content: OutContent, is_error: bool },
    thinking: struct { text: []const u8, signature: []const u8 },
    redacted_thinking: []const u8,
    tool_removal: []const u8,
    tool_addition: Tool,
};

const OutContent = union(enum) {
    /// A plain string, the way pi-ai sends text-only content.
    text: []const u8,
    blocks: []const OutBlock,
};

const OutMsg = struct {
    role: OutRole,
    content: OutContent,
    /// The breakpoint rides on the last block of this message.
    cache_last: bool = false,
    /// pi-ai `output_config`: the effort this message carries.
    effort: ?[]const u8 = null,
};

/// pi-ai `convertMessages`.
fn convertMessages(
    ar: Allocator,
    msgs: []const PiMsg,
    model: Model,
    is_oauth: bool,
    cache: ?CacheControl,
    native_tool_changes: bool,
) ![]const OutMsg {
    var out: std.ArrayList(OutMsg) = .empty;
    // Later system messages wait for the next assistant message: Anthropic
    // rejects a system message between a tool call and its results.
    var pending: std.ArrayList(OutMsg) = .empty;

    var i: usize = 0;
    while (i < msgs.len) {
        const msg = msgs[i];
        switch (msg.role) {
            .system => {
                var blocks: std.ArrayList(OutBlock) = .empty;
                const update = try text.renderSystemMessageUpdate(ar, .{
                    .role = .system,
                    .parts = &.{.{ .text = msg.text }},
                    .sections = msg.sections,
                });
                if (update.len > 0) try blocks.append(ar, .{ .text = update });
                if (native_tool_changes) {
                    // A new definition under the same name replaces the old
                    // one, so it is not withdrawn first.
                    var redefined: std.StringHashMapUnmanaged(void) = .empty;
                    for (msg.tools_added) |t| try redefined.put(ar, t.name, {});
                    for (msg.tools_removed) |removed| {
                        if (redefined.contains(removed.name)) continue;
                        try blocks.append(ar, .{
                            .tool_removal = if (is_oauth) toClaudeCodeName(removed.name) else removed.name,
                        });
                    }
                    for (msg.tools_added) |t| try blocks.append(ar, .{ .tool_addition = t });
                }
                if (blocks.items.len > 0) {
                    try pending.append(ar, .{ .role = .system, .content = .{ .blocks = try blocks.toOwnedSlice(ar) } });
                }
                i += 1;
            },
            .user => {
                var blocks: std.ArrayList(OutBlock) = .empty;
                for (msg.blocks) |block| switch (block) {
                    .text => |t| {
                        if (std.mem.trim(u8, t, " \t\r\n").len == 0) continue;
                        try blocks.append(ar, .{ .text = t });
                    },
                    .image => |img| try blocks.append(ar, .{ .image = img }),
                    else => {},
                };
                if (blocks.items.len == 0) {
                    i += 1;
                    continue;
                }
                try out.append(ar, .{ .role = .user, .content = .{ .blocks = try blocks.toOwnedSlice(ar) } });
                i += 1;
            },
            .assistant => {
                try out.appendSlice(ar, pending.items);
                pending.clearRetainingCapacity();
                var blocks: std.ArrayList(OutBlock) = .empty;
                for (msg.blocks) |block| switch (block) {
                    .text => |t| {
                        if (std.mem.trim(u8, t, " \t\r\n").len == 0) continue;
                        try blocks.append(ar, .{ .text = t });
                    },
                    .thinking => |t| {
                        if (t.redacted) {
                            try blocks.append(ar, .{ .redacted_thinking = t.signature });
                            continue;
                        }
                        const has_signature = std.mem.trim(u8, t.signature, " \t\r\n").len > 0;
                        if (std.mem.trim(u8, t.text, " \t\r\n").len == 0 and !has_signature) continue;
                        if (!has_signature) {
                            if (model.allow_empty_signature) {
                                try blocks.append(ar, .{ .thinking = .{ .text = t.text, .signature = "" } });
                            } else {
                                try blocks.append(ar, .{ .text = t.text });
                            }
                            continue;
                        }
                        try blocks.append(ar, .{ .thinking = .{ .text = t.text, .signature = t.signature } });
                    },
                    .tool_call => |tc| {
                        try blocks.append(ar, .{ .tool_use = .{
                            .id = tc.id,
                            .name = if (is_oauth) toClaudeCodeName(tc.name) else tc.name,
                            .input = tc.args,
                        } });
                    },
                    .image => |img| try blocks.append(ar, .{ .image = img }),
                };
                if (blocks.items.len == 0) {
                    i += 1;
                    continue;
                }
                try out.append(ar, .{ .role = .assistant, .content = .{ .blocks = try blocks.toOwnedSlice(ar) } });
                i += 1;
            },
            .tool_result => {
                // The consecutive tool results of a turn travel together.
                var blocks: std.ArrayList(OutBlock) = .empty;
                while (i < msgs.len and msgs[i].role == .tool_result) {
                    const tr = msgs[i];
                    try blocks.append(ar, .{ .tool_result = .{
                        .id = tr.tool_call_id,
                        .content = try toolResultContent(ar, tr),
                        .is_error = tr.is_error,
                    } });
                    i += 1;
                }
                try out.append(ar, .{ .role = .user, .content = .{ .blocks = try blocks.toOwnedSlice(ar) } });
            },
        }
    }
    try out.appendSlice(ar, pending.items);

    // The last breakpoint may sit on a system message, and on a tool change.
    if (cache != null and out.items.len > 0) {
        const last = &out.items[out.items.len - 1];
        if (last.role == .user or last.role == .system) {
            switch (last.content) {
                .blocks => |blocks| {
                    if (blocks.len > 0 and blockTakesCache(blocks[blocks.len - 1])) {
                        last.cache_last = true;
                    }
                },
                .text => |t| {
                    last.content = .{ .blocks = &.{OutBlock{ .text = t }} };
                    last.cache_last = true;
                },
            }
        }
    }
    return out.toOwnedSlice(ar);
}

/// The blocks a prompt-cache breakpoint may sit on.
fn blockTakesCache(block: OutBlock) bool {
    return switch (block) {
        .text, .image, .tool_result, .tool_addition, .tool_removal => true,
        else => false,
    };
}

/// The tool result's content: a string when it holds no image, blocks when
/// it does.
fn toolResultContent(ar: Allocator, msg: PiMsg) !OutContent {
    var has_image = false;
    for (msg.blocks) |block| {
        if (block == .image) has_image = true;
    }
    if (!has_image) {
        var joined: std.ArrayList(u8) = .empty;
        var first = true;
        for (msg.blocks) |block| switch (block) {
            .text => |t| {
                if (!first) try joined.appendSlice(ar, "\n");
                first = false;
                try joined.appendSlice(ar, t);
            },
            else => {},
        };
        return .{ .text = try joined.toOwnedSlice(ar) };
    }
    var blocks: std.ArrayList(OutBlock) = .empty;
    for (msg.blocks) |block| switch (block) {
        .text => |t| try blocks.append(ar, .{ .text = t }),
        .image => |img| try blocks.append(ar, .{ .image = img }),
        else => {},
    };
    return .{ .blocks = try blocks.toOwnedSlice(ar) };
}

// ── The request body ──────────────────────────────────────────────────

/// The Pi-profile Anthropic request body: pi-ai 1.4.0's `buildParams`.
///
/// `is_oauth` is pi-ai's `isOAuthToken`: a Claude subscription token, which
/// carries the Claude Code identity and the Claude Code tool names.
pub fn buildBody(alloc: Allocator, req: api.Request, spec: Spec, is_oauth: bool) ![]u8 {
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    const ar = arena.allocator();

    const model = req.pi_model orelse modelFor(req.model);
    const cache = cacheControl(model, spec.cache_retention);

    // pi-ai's thinking knobs, read off pz's request options.
    const thinking_enabled = req.opts.thinking != .off;
    const effort: ?[]const u8 = switch (req.opts.thinking) {
        .off => null,
        .adaptive => spec.effort orelse "high",
        .budget => null,
    };

    const resolved = try resolve(ar, req, model);
    const initial_text = resolved.initial_text;
    const initial_tools = resolved.initial_tools;
    const conversation = if (resolved.initial != null) resolved.msgs[1..] else resolved.msgs;
    const native_tool_changes = model.supports_mid_convo_system_messages and model.supports_mid_convo_tool_changes and initial_tools.len > 0;
    const thinking_disabled = model.reasoning and !thinking_enabled and model.thinking_off;
    const effort_messages = model.supports_mid_convo_effort and !thinking_disabled;

    const pi_msgs = try toPiMessages(ar, req, conversation);
    const transformed = try transformMessages(ar, pi_msgs);
    const converted = try convertMessages(ar, transformed, model, is_oauth, cache, native_tool_changes);

    // pi-ai `insertThinkingLevelMessages`: the active effort rides in a
    // trailing system message.
    var messages = converted;
    if (effort_messages) {
        const with_effort = try ar.alloc(OutMsg, converted.len + 1);
        @memcpy(with_effort[0..converted.len], converted);
        with_effort[converted.len] = .{
            .role = .system,
            .content = .{ .blocks = &.{} },
            .effort = effort orelse "high",
        };
        messages = with_effort;
    }

    var out: std.Io.Writer.Allocating = .init(alloc);
    errdefer out.deinit();
    var js: std.json.Stringify = .{
        .writer = &out.writer,
        .options = .{},
    };

    try js.beginObject();

    try js.objectField("model");
    try js.write(req.model);

    try js.objectField("messages");
    try writeMessages(ar, &js, messages, cache, is_oauth, model.supports_eager_tool_input_streaming, model.supports_strict_tools);

    try js.objectField("max_tokens");
    try js.write(req.opts.max_out orelse model.max_tokens);

    try js.objectField("stream");
    try js.write(true);

    // pi-ai's `system`: the top-level prompt. An OAuth request carries the
    // Claude Code identity first.
    if (is_oauth) {
        try js.objectField("system");
        try js.beginArray();
        try writeSystemBlock(ar, &js, claude_code_identity, cache);
        if (initial_text.len > 0) try writeSystemBlock(ar, &js, initial_text, cache);
        try js.endArray();
    } else if (initial_text.len > 0) {
        try js.objectField("system");
        try js.beginArray();
        try writeSystemBlock(ar, &js, initial_text, cache);
        try js.endArray();
    }

    // pi-ai sends the temperature only when thinking is off.
    if (req.opts.temp) |temp| {
        if (!thinking_enabled and !model.supports_mid_convo_effort and model.supports_temperature) {
            try js.objectField("temperature");
            try js.write(temp);
        }
    }

    // pi-ai's `tools`: the request's tool list. With native tool changes the
    // list is fixed and the placeholder anchors it.
    const tool_cache: ?CacheControl = if (model.supports_cache_control_on_tools) cache else null;
    if (native_tool_changes) {
        try js.objectField("tools");
        try js.beginArray();
        for (initial_tools, 0..) |tool, index| {
            try writeTool(ar, &js, tool, is_oauth, model, if (index == initial_tools.len - 1) tool_cache else null, false);
        }
        try writeDeferredPlaceholder(&js);
        try js.endArray();
    } else {
        const current = try transcript.getCurrentTools(ar, resolved.msgs);
        if (current.len > 0) {
            try js.objectField("tools");
            try js.beginArray();
            for (current, 0..) |tool, index| {
                try writeTool(ar, &js, tool, is_oauth, model, if (index == current.len - 1) tool_cache else null, false);
            }
            try js.endArray();
        }
    }

    // pi-ai's `thinking` and `output_config`.
    if (thinking_disabled) {
        try js.objectField("thinking");
        try js.beginObject();
        try js.objectField("type");
        try js.write("disabled");
        try js.endObject();
    } else if (effort_messages) {
        try js.objectField("thinking");
        try js.beginObject();
        try js.objectField("type");
        try js.write("adaptive");
        try js.objectField("display");
        try js.write(spec.thinking_display);
        try js.objectField("block_binding");
        try js.beginObject();
        try js.objectField("prefix_mismatch_behavior");
        try js.write("drop_block");
        try js.endObject();
        try js.endObject();
        try js.objectField("output_config");
        try js.beginObject();
        try js.objectField("effort");
        try js.write("high");
        try js.endObject();
    } else if (model.reasoning and thinking_enabled) {
        try js.objectField("thinking");
        try js.beginObject();
        if (model.force_adaptive_thinking) {
            try js.objectField("type");
            try js.write("adaptive");
            try js.objectField("display");
            try js.write(spec.thinking_display);
            try js.endObject();
            if (effort) |value| {
                try js.objectField("output_config");
                try js.beginObject();
                try js.objectField("effort");
                try js.write(value);
                try js.endObject();
            }
        } else {
            try js.objectField("type");
            try js.write("enabled");
            try js.objectField("budget_tokens");
            try js.write(if (req.opts.thinking_budget > 0) req.opts.thinking_budget else default_thinking_budget);
            try js.objectField("display");
            try js.write(spec.thinking_display);
            try js.endObject();
        }
    }

    try js.endObject();

    return out.toOwnedSlice() catch return error.OutOfMemory;
}

fn writeSystemBlock(ar: Allocator, js: *std.json.Stringify, body: []const u8, cache: ?CacheControl) !void {
    try js.beginObject();
    try js.objectField("type");
    try js.write("text");
    try js.objectField("text");
    try hc.writeJsonLossy(ar, js, body);
    if (cache) |c| {
        try js.objectField("cache_control");
        try writeCacheControl(js, c);
    }
    try js.endObject();
}

fn writeCacheControl(js: *std.json.Stringify, cache: CacheControl) !void {
    try js.beginObject();
    try js.objectField("type");
    try js.write("ephemeral");
    if (cache.ttl) |ttl| {
        try js.objectField("ttl");
        try js.write(ttl);
    }
    try js.endObject();
}

fn writeMessages(
    ar: Allocator,
    js: *std.json.Stringify,
    msgs: []const OutMsg,
    cache: ?CacheControl,
    is_oauth: bool,
    eager: bool,
    strict_tools: bool,
) !void {
    try js.beginArray();
    for (msgs) |msg| {
        try js.beginObject();
        try js.objectField("role");
        try js.write(switch (msg.role) {
            .user => "user",
            .assistant => "assistant",
            .system => "system",
        });
        try js.objectField("content");
        switch (msg.content) {
            .text => |t| try hc.writeJsonLossy(ar, js, t),
            .blocks => |blocks| {
                try js.beginArray();
                for (blocks, 0..) |block, index| {
                    try writeBlock(ar, js, block, if (msg.cache_last and index == blocks.len - 1) cache else null, is_oauth, eager, strict_tools);
                }
                try js.endArray();
            },
        }
        if (msg.effort) |value| {
            try js.objectField("output_config");
            try js.beginObject();
            try js.objectField("effort");
            try js.write(value);
            try js.endObject();
        }
        try js.endObject();
    }
    try js.endArray();
}

fn writeBlock(
    ar: Allocator,
    js: *std.json.Stringify,
    block: OutBlock,
    cache: ?CacheControl,
    is_oauth: bool,
    eager: bool,
    strict_tools: bool,
) !void {
    try js.beginObject();
    switch (block) {
        .text => |t| {
            try js.objectField("type");
            try js.write("text");
            try js.objectField("text");
            try hc.writeJsonLossy(ar, js, t);
        },
        .image => |img| {
            try js.objectField("type");
            try js.write("image");
            try js.objectField("source");
            try js.beginObject();
            try js.objectField("type");
            try js.write("base64");
            try js.objectField("media_type");
            try js.write(img.mime_type);
            try js.objectField("data");
            try js.write(img.data);
            try js.endObject();
        },
        .tool_use => |tu| {
            try js.objectField("type");
            try js.write("tool_use");
            try js.objectField("id");
            try js.write(tu.id);
            try js.objectField("name");
            try hc.writeJsonLossy(ar, js, tu.name);
            try js.objectField("input");
            if (tu.input.len == 0 or std.mem.eql(u8, tu.input, "null")) {
                try js.beginObject();
                try js.endObject();
            } else {
                try js.beginWriteRaw();
                try js.writer.writeAll(tu.input);
                js.endWriteRaw();
            }
        },
        .tool_result => |tr| {
            try js.objectField("type");
            try js.write("tool_result");
            try js.objectField("tool_use_id");
            try js.write(tr.id);
            try js.objectField("content");
            switch (tr.content) {
                .text => |t| try hc.writeJsonLossy(ar, js, t),
                .blocks => |blocks| {
                    try js.beginArray();
                    for (blocks) |inner| try writeBlock(ar, js, inner, null, is_oauth, eager, strict_tools);
                    try js.endArray();
                },
            }
            try js.objectField("is_error");
            try js.write(tr.is_error);
        },
        .thinking => |t| {
            try js.objectField("type");
            try js.write("thinking");
            try js.objectField("thinking");
            try hc.writeJsonLossy(ar, js, t.text);
            try js.objectField("signature");
            try js.write(t.signature);
        },
        .redacted_thinking => |data| {
            try js.objectField("type");
            try js.write("redacted_thinking");
            try js.objectField("data");
            try js.write(data);
        },
        .tool_removal => |name| {
            try js.objectField("type");
            try js.write("tool_removal");
            try js.objectField("tool");
            try js.beginObject();
            try js.objectField("type");
            try js.write("tool_reference");
            try js.objectField("name");
            try hc.writeJsonLossy(ar, js, name);
            try js.endObject();
        },
        .tool_addition => |tool| {
            try js.objectField("type");
            try js.write("tool_addition");
            try js.objectField("tool");
            try js.beginObject();
            try js.objectField("type");
            try js.write("tool_definition");
            try js.objectField("definition");
            try writeToolDefinition(ar, js, tool, is_oauth, eager, null, strict_tools);
            try js.endObject();
        },
    }
    if (cache) |c| {
        try js.objectField("cache_control");
        try writeCacheControl(js, c);
    }
    try js.endObject();
}

/// pi-ai `convertTools` (`anthropic-messages.js:1298-1325`): one tool definition on the wire.
///
/// A tool that declares `constrainedSampling` and a model whose compat says
/// `supportsStrictTools` get two things: `strict: true` (only when the schema converted —
/// Anthropic rejects the whole request otherwise) and the strict `input_schema`, which is
/// `{...parameters, type, properties, required}` and so has the strict schema's own key
/// order and bytes.
fn writeTool(
    ar: Allocator,
    js: *std.json.Stringify,
    tool: Tool,
    is_oauth: bool,
    model: Model,
    cache: ?CacheControl,
    defer_loading: bool,
) !void {
    try js.beginObject();
    try js.objectField("name");
    try hc.writeJsonLossy(ar, js, if (is_oauth) toClaudeCodeName(tool.name) else tool.name);
    try js.objectField("description");
    try hc.writeJsonLossy(ar, js, tool.desc);
    if (model.supports_eager_tool_input_streaming) {
        try js.objectField("eager_input_streaming");
        try js.write(true);
    }
    const resolved = try cs.parameters(ar, tool.constrained_sampling, tool.schema, model.supports_strict_tools, cs.anthropicReject);
    if (resolved.strict) {
        try js.objectField("strict");
        try js.write(true);
    }
    if (resolved.strict) {
        try writeStrictInputSchema(js, resolved.parameters);
    } else {
        try writeInputSchema(ar, js, tool.schema);
    }
    if (cache) |c| {
        try js.objectField("cache_control");
        try writeCacheControl(js, c);
    }
    if (defer_loading) {
        try js.objectField("defer_loading");
        try js.write(true);
    }
    try js.endObject();
}

/// The same tool definition, nested in a `tool_definition` block.
fn writeToolDefinition(
    ar: Allocator,
    js: *std.json.Stringify,
    tool: Tool,
    is_oauth: bool,
    eager: bool,
    cache: ?CacheControl,
    strict_tools: bool,
) !void {
    try js.beginObject();
    try js.objectField("name");
    try hc.writeJsonLossy(ar, js, if (is_oauth) toClaudeCodeName(tool.name) else tool.name);
    try js.objectField("description");
    try hc.writeJsonLossy(ar, js, tool.desc);
    if (eager) {
        try js.objectField("eager_input_streaming");
        try js.write(true);
    }
    const resolved = try cs.parameters(ar, tool.constrained_sampling, tool.schema, strict_tools, cs.anthropicReject);
    if (resolved.strict) {
        try js.objectField("strict");
        try js.write(true);
    }
    if (resolved.strict) {
        try writeStrictInputSchema(js, resolved.parameters);
    } else {
        try writeInputSchema(ar, js, tool.schema);
    }
    if (cache) |c| {
        try js.objectField("cache_control");
        try writeCacheControl(js, c);
    }
    try js.endObject();
}

/// The `input_schema` of a tool the strict conversion accepted: pi's
/// `strict === true ? {...parameters, ...legacyInputSchema} : legacyInputSchema`, where the
/// spread's `type`, `properties` and `required` overwrite the same keys of the strict schema
/// in place — so the bytes are the strict schema's own.
fn writeStrictInputSchema(js: *std.json.Stringify, strict_schema: []const u8) !void {
    try js.objectField("input_schema");
    try js.beginWriteRaw();
    try js.writer.writeAll(strict_schema);
    js.endWriteRaw();
}

/// pi-ai's `input_schema`: the tool's schema, rebuilt the way pi-ai rebuilds
/// it — the object shape with the declared properties and requirements.
fn writeInputSchema(ar: Allocator, js: *std.json.Stringify, schema: []const u8) !void {
    var properties: []const u8 = "{}";
    var required: []const u8 = "[]";
    if (schema.len > 0) {
        if (pj.parseStrict(ar, schema, .{})) |parsed| {
            var doc = parsed;
            defer doc.deinit();
            if (doc.value == .object) {
                if (doc.value.object.get("properties")) |value| {
                    if (pj.stringify(ar, value, .{})) |raw| {
                        properties = raw;
                    } else |_| {}
                }
                if (doc.value.object.get("required")) |value| {
                    if (pj.stringify(ar, value, .{})) |raw| {
                        required = raw;
                    } else |_| {}
                }
            }
        } else |_| {}
    }
    try js.objectField("input_schema");
    try js.beginObject();
    try js.objectField("type");
    try js.write("object");
    try js.objectField("properties");
    try js.beginWriteRaw();
    try js.writer.writeAll(properties);
    js.endWriteRaw();
    try js.objectField("required");
    try js.beginWriteRaw();
    try js.writer.writeAll(required);
    js.endWriteRaw();
    try js.endObject();
}

/// pi-ai `DEFERRED_TOOL_PLACEHOLDER`.
fn writeDeferredPlaceholder(js: *std.json.Stringify) !void {
    try js.beginObject();
    try js.objectField("name");
    try js.write(deferred_placeholder_name);
    try js.objectField("description");
    try js.write(deferred_placeholder_description);
    try js.objectField("input_schema");
    try js.beginObject();
    try js.objectField("type");
    try js.write("object");
    try js.objectField("properties");
    try js.beginObject();
    try js.endObject();
    try js.objectField("required");
    try js.beginArray();
    try js.endArray();
    try js.endObject();
    try js.objectField("defer_loading");
    try js.write(true);
    try js.endObject();
}

// ── The beta header (pi-ai `getBetaFeatures`) ─────────────────────────

/// The beta features of one request, in Pi's order.
pub fn betaFeatures(
    ar: Allocator,
    s: Shape,
    is_oauth: bool,
) ![]const []const u8 {
    var list: std.ArrayList([]const u8) = .empty;
    if (is_oauth) {
        try list.append(ar, "claude-code-20250219");
        try list.append(ar, "oauth-2025-04-20");
    }
    // The fine-grained beta replaces the eager tool input streaming.
    if (!s.model.supports_eager_tool_input_streaming and s.has_tools) {
        try list.append(ar, fine_grained_tool_streaming_beta);
    }
    if (s.model.reasoning and s.thinking_enabled and !s.model.force_adaptive_thinking) {
        try list.append(ar, interleaved_thinking_beta);
    }
    if (s.model.supports_mid_convo_effort) {
        try list.append(ar, mid_conversation_output_config_beta);
        try list.append(ar, thinking_binding_controls_beta);
    }
    if (s.native_tool_changes) try list.append(ar, inline_tools_beta);
    return list.toOwnedSlice(ar);
}

/// The `anthropic-beta` header value: the beta features, comma separated.
pub fn betaHeader(ar: Allocator, features: []const []const u8) ![]const u8 {
    if (features.len == 0) return "";
    var out: std.ArrayList(u8) = .empty;
    for (features, 0..) |f, i| {
        if (i > 0) try out.appendSlice(ar, ",");
        try out.appendSlice(ar, f);
    }
    return out.toOwnedSlice(ar);
}

/// The `anthropic-beta` header value of one request: pi-ai's `getBetaFeatures`.
pub fn betaHeaderFor(ar: Allocator, req: api.Request, is_oauth: bool) ![]const u8 {
    const s = try shape(ar, req);
    const features = try betaFeatures(ar, s, is_oauth);
    return betaHeader(ar, features);
}
