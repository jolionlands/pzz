//! Core engine: agent loop, providers, tools, session, policy.
pub const names = @import("core/names.zig");
pub const session = @import("core/session.zig");
pub const jstext = @import("core/jstext.zig");
// D-5: the codemode engine (vendored quickjs-ng). CM-1 lands the binding.
pub const codemode = @import("core/codemode/mod.zig");
pub const tools = @import("core/tools.zig");
/// CM-9: the session half of a `codemode` run (Pi's `readCodemodeStore`/`appendEntry`).
pub const codemode_session = @import("core/tools/codemode_session.zig");
pub const providers = @import("core/providers.zig");
pub const loop = @import("core/loop.zig");
/// PZZ-13: the permission modes of a run (ask, accept edits, full).
pub const permission = @import("core/permission.zig");
pub const plan = @import("core/plan.zig");
pub const plan_control = @import("core/plan_control.zig");
pub const context = @import("core/context.zig");
pub const policy = @import("core/policy.zig");
pub const shell = @import("core/shell.zig");
pub const lru = @import("core/lru.zig");
pub const fs_secure = @import("core/fs_secure.zig");
pub const uuid7 = @import("core/uuid7.zig");
pub const mcp = struct {
    pub const auth_store = @import("core/mcp/auth_store.zig");
    pub const oauth = @import("core/mcp/oauth.zig");
    pub const capabilities = @import("core/mcp/capabilities.zig");
    pub const client = @import("core/mcp/client.zig");
    pub const config = @import("core/mcp/config.zig");
    pub const http_client = @import("core/mcp/http_client.zig");
    pub const jsonrpc = @import("core/mcp/jsonrpc.zig");
    pub const loader = @import("core/mcp/loader.zig");
    pub const manager = @import("core/mcp/manager.zig");
    pub const naming = @import("core/mcp/naming.zig");
    pub const pins = @import("core/mcp/pins.zig");
    pub const resources = @import("core/mcp/resources.zig");
    pub const section = @import("core/mcp/section.zig");
    pub const snippet = @import("core/mcp/snippet.zig");
    pub const tool_cache = @import("core/mcp/tool_cache.zig");
    pub const trust = @import("core/mcp/trust.zig");
};
pub const audit = @import("core/audit.zig");
pub const audit_integrity = @import("core/audit_integrity.zig");
pub const syslog = @import("core/syslog.zig");
pub const signing = @import("core/signing.zig");
pub const agent = @import("core/agent.zig");
/// Row P20: the `pi-subagents` package's `subagent` and `bg_wait` tools and
/// the run model behind them.
pub const subagents = @import("core/subagents.zig");
pub const agent_stat = @import("core/agent_stat.zig");
pub const workflow = @import("core/workflow.zig");
pub const goal = @import("core/goal.zig");
pub const model_tags = @import("core/model_tags.zig");
pub const watcher = @import("core/watcher.zig");
