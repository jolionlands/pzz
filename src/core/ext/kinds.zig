//! Pi 0.85.1 runner policies. Wiring is an explicit capability, not a promise.
const std = @import("std");

pub const Kind = enum {
    session_start, session_shutdown, session_before_switch, session_before_fork,
    session_before_compact, session_compact, session_compact_failed, session_before_tree,
    session_tree, session_info_changed, resources_discover, input, before_agent_start,
    agent_start, agent_end, agent_settled, turn_start, turn_end, message_start,
    message_update, message_end, tool_execution_start, tool_execution_update,
    tool_execution_end, tool_call, tool_result, context, before_provider_headers,
    before_provider_request, after_provider_response, model_select, thinking_level_select,
    user_bash, ui_prompt_start, ui_prompt_end, project_trust,
};
pub const Wait = enum { barrier, detached, microtask };
pub const Fold = enum { none, cancel_last, chain_replace, chain_patch, accumulate, first_wins, first_block, collect, input_chain, prompt_chain, trust_first };
pub const Throw = enum { report, block_with_message, collect };
pub const Policy = struct {
    wait: Wait = .barrier,
    fold: Fold = .none,
    on_throw: Throw = .report,
    thread: enum { loop } = .loop,
    wired: bool = false,
};

// EnumArray.init requires every row: adding a Kind cannot accidentally inherit a policy.
pub const policy: std.EnumArray(Kind, Policy) = .init(.{
    .session_start = .{},
    .session_shutdown = .{},
    .session_before_switch = .{ .fold = .cancel_last },
    .session_before_fork = .{ .fold = .cancel_last },
    .session_before_compact = .{ .fold = .cancel_last },
    .session_compact = .{},
    .session_compact_failed = .{},
    .session_before_tree = .{ .fold = .cancel_last },
    .session_tree = .{},
    .session_info_changed = .{ .wait = .detached },
    .resources_discover = .{ .fold = .accumulate },
    .input = .{ .fold = .input_chain },
    .before_agent_start = .{ .fold = .prompt_chain },
    .agent_start = .{},
    .agent_end = .{},
    .agent_settled = .{},
    .turn_start = .{},
    .turn_end = .{},
    .message_start = .{},
    .message_update = .{},
    .message_end = .{ .fold = .chain_replace },
    .tool_execution_start = .{},
    .tool_execution_update = .{},
    .tool_execution_end = .{},
    .tool_call = .{ .fold = .first_block, .on_throw = .block_with_message },
    .tool_result = .{ .fold = .chain_patch },
    .context = .{ .fold = .chain_replace },
    .before_provider_headers = .{ .fold = .chain_patch },
    .before_provider_request = .{ .fold = .chain_replace, .wired = true },
    .after_provider_response = .{},
    .model_select = .{},
    .thinking_level_select = .{ .wait = .detached },
    .user_bash = .{ .fold = .first_wins },
    .ui_prompt_start = .{ .wait = .microtask },
    .ui_prompt_end = .{ .wait = .microtask },
    .project_trust = .{ .fold = .trust_first, .on_throw = .collect },
});

pub fn check(kind: Kind) error{UnwiredEvent}!void {
    if (!policy.get(kind).wired) return error.UnwiredEvent;
}

pub fn require(comptime kind: Kind) void {
    if (!policy.get(kind).wired) @compileError("Extension event is not wired: " ++ @tagName(kind));
}
