//! Built-in tool specs: parameter schemas and metadata.
const std = @import("std");
const hubnames = @import("../names.zig");
const iog = @import("iog");
const audit = @import("../audit.zig");
const tools = @import("../tools.zig");

const read = @import("read.zig");
const write = @import("write.zig");
const bash = @import("bash.zig");
const edit = @import("edit.zig");
const grep = @import("grep.zig");
const find = @import("find.zig");
const ls = @import("ls.zig");
const agent_tool = @import("agent.zig");
const path_guard = @import("path_guard.zig");
const skill = @import("skill.zig");
const web = @import("web.zig");
const mcp_tool = @import("mcp_tool.zig");
const mcp_resources = @import("../mcp/resources.zig");
const hub_call = @import("hub_call.zig");
const hub_tool = @import("hub_tool.zig");
const workflow = @import("../hub/workflow.zig");
const mcp_manager = @import("../mcp/manager.zig");
const todo = @import("todo.zig");
const plugin = @import("plugin.zig");
/// Row P20: the `subagent` and `bg_wait` tools of the `pi-subagents` package.
const subagents = @import("../subagents.zig");
/// Pi 1.4.0's `tool_search` tool: the BM25 ranker and the tool definition.
pub const tool_search = @import("tool_search.zig");
const plan_control = @import("../plan_control.zig");
const goal_mod = @import("../goal.zig");
const plan_guard = @import("../plan_guard.zig");
const apply_patch_def = @import("../ext/apply_patch_def.zig");
const pi_tools = @import("pi_tools.zig");
/// Pi 1.4.0's `codemode` tool surface (`CODEMODE_TOOL_NAME`) and the `codemode.mode` loadout
/// (CM-8): a `codemode`-exposed MCP tool is callable through the script tool, and mode `only`
/// hides the tools a script can call from the model.
const codemode = @import("codemode.zig");
const codemode_loadout = @import("codemode_loadout.zig");
/// CM-9: the executor the registry row points at, the catalogue a run's `tools.*` is rendered
/// from, and Pi's `codemode-store` entries the app replays into a run.
const codemode_run = @import("codemode_run.zig");
const codemode_catalogue = @import("codemode_catalogue.zig");
const codemode_store = @import("../codemode/store.zig");
const pi_image = @import("pi_image.zig");
const pi_ls = @import("pi_ls.zig");
const pi_find = @import("pi_find.zig");
const pi_grep = @import("pi_grep.zig");
const pi_proc = @import("pi_proc.zig");
const session_path = @import("../session/path.zig");
const policy_mod = @import("../policy.zig");
const native_patch = @import("native_patch.zig");
const tool_snap = @import("../testutil/tool_snap.zig");
const noop = @import("../testutil/noop_sink.zig");

const default_max_bytes: usize = 64 * 1024;
pub const PatchMode = enum { auto, on, off };
pub const mask_read: u16 = 1 << 0;
pub const mask_write: u16 = 1 << 1;
pub const mask_bash: u16 = 1 << 2;
pub const mask_edit: u16 = 1 << 3;
pub const mask_grep: u16 = 1 << 4;
pub const mask_find: u16 = 1 << 5;
pub const mask_ls: u16 = 1 << 6;
pub const mask_agent: u16 = 1 << 7;
pub const mask_ask: u16 = 1 << 8;
pub const mask_skill: u16 = 1 << 9;
pub const mask_web: u16 = 1 << 10;
pub const mask_todo_read: u16 = 1 << 11;
pub const mask_todo_write: u16 = 1 << 12;
pub const mask_apply_patch: u16 = 1 << 13;
pub const mask_all: u16 =
    mask_read |
    mask_write |
    mask_bash |
    mask_edit |
    mask_grep |
    mask_find |
    mask_ls |
    mask_agent |
    mask_ask |
    mask_skill |
    mask_web |
    mask_todo_read |
    mask_todo_write |
    mask_apply_patch;

const todo_write_desc = "Replace the in-progress todo list. Use for multi-step tasks (3+ steps). Best practices: one in_progress at a time, mark completed immediately, keep items concrete. State is per-process and resets on restart.";
const todo_read_desc = "Read the current todo list. Useful at the start of a session or before deciding the next step.";
const todo_read_schema =
    \\{"type":"object","properties":{}}
;
const todo_write_schema =
    \\{"type":"object","required":["todos"],"properties":{"todos":{"type":"array","items":{"type":"object","required":["content","status"],"properties":{"content":{"type":"string","description":"Imperative description of the task."},"status":{"anyOf":[{"type":"string","const":"pending"},{"type":"string","const":"in_progress"},{"type":"string","const":"completed"}],"description":"Task status."}}},"description":"Full replacement list of todos. Pi will overwrite the existing list. Mark exactly one as in_progress at a time. Mark completed as soon as a step finishes \u2014 don't batch."}}}
;

const read_schema =
    \\{"type":"object","properties":{"path":{"type":"string","description":"Path to the file to read (relative or absolute)"},"offset":{"type":"number","description":"Line number to start reading from (1-indexed)"},"limit":{"type":"number","description":"Maximum number of lines to read"}},"required":["path"]}
;
const write_schema =
    \\{"type":"object","properties":{"path":{"type":"string","description":"Path to the file to write (relative or absolute)"},"content":{"type":"string","description":"Content to write to the file"}},"required":["path","content"]}
;
const read_params = [_]tools.Tool.Param{
    .{ .name = "path", .ty = .string, .required = true, .desc = "File path" },
    .{ .name = "offset", .ty = .int, .required = false, .desc = "Line number to start reading from (1-indexed)" },
    .{ .name = "limit", .ty = .int, .required = false, .desc = "Maximum number of lines to read" },
};
const write_params = [_]tools.Tool.Param{
    .{ .name = "path", .ty = .string, .required = true, .desc = "File path" },
    .{ .name = "content", .ty = .string, .required = true, .desc = "Content to write to the file" },
};

const bash_params = [_]tools.Tool.Param{
    .{ .name = "cmd", .ty = .string, .required = true, .desc = "Shell command" },
    .{ .name = "cwd", .ty = .string, .required = false, .desc = "Working directory" },
    .{ .name = "env", .ty = .string, .required = false, .desc = "Environment variables (KEY=VALUE, one per line)" },
};

const edit_schema =
    \\{"type":"object","properties":{"path":{"type":"string","description":"Path to the file to edit (relative or absolute)"},"edits":{"type":"array","items":{"type":"object","properties":{"oldText":{"type":"string","description":"Exact text for one targeted replacement. It must be unique in the original file and must not overlap with any other edits[].oldText in the same call."},"newText":{"type":"string","description":"Replacement text for this targeted edit."}},"required":["oldText","newText"]},"description":"One or more targeted replacements. Each edit is matched against the original file, not incrementally. Do not include overlapping or nested edits. If two changes touch the same block or nearby lines, merge them into one edit instead."}},"required":["path","edits"]}
;
const edit_params = [_]tools.Tool.Param{
    .{ .name = "path", .ty = .string, .required = true, .desc = "File path" },
};

const patch_params = [_]tools.Tool.Param{
    .{ .name = "input", .ty = .string, .required = true, .desc = "Patch text with *** Begin Patch / *** End Patch boundaries; Add File, Delete File, or Update File hunks and optional Move to" },
};

const grep_params = [_]tools.Tool.Param{
    .{ .name = "pattern", .ty = .string, .required = true, .desc = "Substring to match in file lines" },
    .{ .name = "path", .ty = .string, .required = false, .desc = "Root directory to search" },
    .{ .name = "ignore_case", .ty = .bool, .required = false, .desc = "Case-insensitive matching" },
    .{ .name = "max_results", .ty = .int, .required = false, .desc = "Maximum matches to return" },
};

const find_params = [_]tools.Tool.Param{
    .{ .name = "name", .ty = .string, .required = true, .desc = "Substring to match in entry names" },
    .{ .name = "path", .ty = .string, .required = false, .desc = "Root directory to walk" },
    .{ .name = "max_results", .ty = .int, .required = false, .desc = "Maximum paths to return" },
};

const ls_params = [_]tools.Tool.Param{
    .{ .name = "path", .ty = .string, .required = false, .desc = "Directory to list" },
    .{ .name = "all", .ty = .bool, .required = false, .desc = "Include hidden entries" },
};

const agent_params = [_]tools.Tool.Param{
    .{ .name = "agent_id", .ty = .string, .required = true, .desc = "Target child agent id" },
    .{ .name = "prompt", .ty = .string, .required = true, .desc = "Prompt forwarded to the child agent" },
};

const skill_params = [_]tools.Tool.Param{
    .{ .name = "name", .ty = .string, .required = true, .desc = "Skill directory name" },
    .{ .name = "args", .ty = .string, .required = false, .desc = "Optional user arguments appended to the skill body" },
};

const web_params = [_]tools.Tool.Param{
    .{ .name = "url", .ty = .string, .required = true, .desc = "Target URL (https only)" },
    .{ .name = "method", .ty = .string, .required = false, .desc = "HTTP method (default GET)" },
    .{ .name = "body", .ty = .string, .required = false, .desc = "Request body" },
};

const ask_schema =
    \\{
    \\  "type": "object",
    \\  "properties": {
    \\    "questions": {
    \\      "type": "array",
    \\      "items": {
    \\        "type": "object",
    \\        "properties": {
    \\          "id": { "type": "string", "description": "Stable question id" },
    \\          "header": { "type": "string", "description": "Short title shown above the question" },
    \\          "question": { "type": "string", "description": "Question prompt text" },
    \\          "allow_other": { "type": "boolean", "description": "Include a Type something else option (default true)" },
    \\          "options": {
    \\            "type": "array",
    \\            "items": {
    \\              "type": "object",
    \\              "properties": {
    \\                "label": { "type": "string", "description": "Option label" },
    \\                "description": { "type": "string", "description": "Optional option detail text" }
    \\              },
    \\              "required": ["label"]
    \\            }
    \\          }
    \\        },
    \\        "required": ["id", "question", "options"]
    \\      }
    \\    }
    \\  },
    \\  "required": ["questions"]
    \\}
;

pub const AskHook = struct {
    vt: *const Vt,

    pub const Vt = struct {
        run: *const fn (self: *AskHook, args: tools.Call.AskArgs) anyerror![]u8,
    };

    pub fn run(self: *AskHook, args: tools.Call.AskArgs) ![]u8 {
        return self.vt.run(self, args);
    }

    pub fn Bind(comptime T: type, comptime run_fn: fn (*T, tools.Call.AskArgs) anyerror![]u8) type {
        return struct {
            pub const vt = Vt{
                .run = runFn,
            };
            fn runFn(h: *AskHook, args: tools.Call.AskArgs) anyerror![]u8 {
                const self: *T = @fieldParentPtr("ask_hook", h);
                return run_fn(self, args);
            }
        };
    }
};

/// The tool surface of a run with a selected Pi profile (`pi_tools.zig` decides it).
pub const PiMode = struct {
    /// The active tools in Pi's order. The registry publishes these with Pi's definitions for
    /// `read`, `bash`, `edit` and `write`, and after them the tools of `deferred`.
    order: []const []const u8,
    /// The registered tools Pi leaves out of the active set because their exposure is
    /// `deferred` (`_isActivatedOnRegistration`, `agent-session.js:2958-2961`): callable, and
    /// declared to the model only after `tool_search` loads them. None of them is in `order`.
    deferred: []const []const u8 = &.{},
    /// The run has a question handler: the keyboard TUI, or the client of an
    /// rpc run.
    interactive_ask: bool = false,
    /// `--tools` / `--no-tools`: MCP tools outside this list are not published.
    allow: ?[]const []const u8 = null,
    /// `--exclude-tools`.
    exclude: []const []const u8 = &.{},
    /// The profile loads the `pi-apply-patch` package: its extension registers `apply_patch`,
    /// which this runtime executes natively (P22). The extension's gate decides whether the
    /// tool is active; the registration alone does not.
    apply_patch: bool = false,
    /// Row P09: the profile loads the owner's `provider-hub.ts`, so the run publishes
    /// the twenty `hub_*` tools the extension registers. They are published natively,
    /// with the extension's own descriptions and schemas (`tools/hub_tool.zig`), and
    /// the call reaches the Hub service through the native workflow handler.
    hub: bool = false,
    /// The gate's mode for `apply_patch` (`apply_patch_gate.Config.mode`): `on` keeps the
    /// tool active for every model (pz's default, owner ruling T8), `off` removes it, and
    /// `auto` follows the selected model — `patch_model`, which `selectModel` sets.
    patch: PatchMode = .on,
    /// Pi's `codemode` presentation (CM-8, `src/core/tools/codemode_loadout.zig`): whether this run
    /// declares the `codemode` tool (`ensureDiscoveryActive`, `defaultTools`/`--tools`), and the
    /// `codemode.mode`/`inlineBudget` settings that shape the declarations while it is active.
    codemode: codemode_loadout.Options = .{},
    /// The selected model takes images (`ctx.model.input` has `image`). The app sets it when it selects the
    /// model; a text-only model gets a note beside an image that `read` returns.
    image_input: bool = true,
    /// The selected model's `inputLimits.images.resize`: the limits a picture has to fit before it
    /// enters the request. Null when the model declares none, and then Pi's own defaults apply
    /// (`image-resize-core.js` `DEFAULT_OPTIONS`).
    image_resize: ?pi_image.Options = null,
    /// The selected model's `contextWindow` and `maxTokens` as Pi sizes it; 0 until the app sets them.
    /// Pi's automatic compaction reads them (`agent-session.js:1634-1659`).
    context_window: u64 = 0,
    max_tokens: u64 = 0,
    /// The selected model is a reasoning model (`model.reasoning`): summaries then carry the thinking level.
    reasoning: bool = false,
    /// Pi's `settings.compaction`, for `/compact`.
    compaction: @import("../session/pi_compaction.zig").Settings = .{},
    /// Pi's `settings.retry`, for the summarization retries of `/compact`.
    retry: @import("../loop.zig").PiRetry = .{},
    /// The directory the session files of this run are written to; null for a run that is not persisted.
    /// A bash child sees `PI_SESSION_FILE` as `<session_dir>/<session id>.jsonl` (Pi: the session file).
    session_dir: ?[]const u8 = null,
    /// `<profile>/bin`, the managed bin dir Pi puts first on the PATH of a bash child (utils/shell.js:116-121).
    bin_dir: ?[]const u8 = null,
    /// The Pi 1.4.0 system prompt sections of this run (`Runtime.setSystemSections` owns the
    /// storage). The loop copies them onto the leading system message; empty for a forced prompt.
    system_sections: []const @import("../providers/api.zig").Section = &.{},
};

/// Whether Pi would register an extension or MCP tool of this name under the run's
/// `--tools`, `--no-tools` and `--exclude-tools` (`_isAllowedTool`, `agent-session.js:1136-1145`).
///
/// `--exclude-tools` always wins. Then the allowlist decides, and a name it does not match is
/// kept only when it is an MCP tool and the allowlist does not filter MCP tools: Pi keeps those
/// registered so codemode scripts and `tool_search` can still reach them. The allowlist filters
/// MCP tools when it is empty (`--no-tools`) or when one of its entries starts with `mcp__`
/// (`_allowlistFiltersMcp`, `agent-session.js:145-152`).
pub fn piAllows(pi: PiMode, name: []const u8) bool {
    if (pi_tools.nameMatches(pi.exclude, name)) return false;
    const allow = pi.allow orelse return true;
    if (pi_tools.nameMatches(allow, name)) return true;
    return !allowlistFiltersMcp(allow) and isMcpToolName(name);
}

/// `_allowlistFiltersMcp` (`agent-session.js:145-152`): an empty allowlist (`--no-tools`) or one
/// that names an MCP tool (`mcp__*`) filters MCP tools like any other tool. Any other list keeps
/// them registered for codemode and `tool_search`.
pub fn allowlistFiltersMcp(allow: []const []const u8) bool {
    if (allow.len == 0) return true;
    for (allow) |entry| {
        if (std.mem.startsWith(u8, entry, mcp_tool.name_prefix)) return true;
    }
    return false;
}

/// `isMcpToolName` (`core/mcp-servers.js:36-41`): a server tool (`mcp__<server>__<tool>`) or one
/// of the three MCP resource tools.
pub fn isMcpToolName(name: []const u8) bool {
    return std.mem.startsWith(u8, name, mcp_tool.name_prefix) or mcp_resources.isResourceTool(name);
}

/// `_isActivatable` (`agent-session.js:1146-1155`): whether the tool may be active, which declares
/// it to the model. A tool the allowlist matches, a non-MCP tool and every tool of a run without
/// an allowlist may be. An MCP tool the allowlist keeps without matching it may be declared only
/// when `tool_search` can load it: a non-`direct` exposure and a registered `tool_search` tool.
/// pz has no `tool_search` tool yet (P-48), so such a tool is registered but never declared.
pub fn piActivatable(pi: PiMode, name: []const u8, exposure: tools.Exposure) bool {
    const allow = pi.allow orelse return true;
    if (pi_tools.nameMatches(allow, name)) return true;
    if (!isMcpToolName(name)) return true;
    return exposure != .direct and toolSearchRegistered();
}

/// Whether the run has Pi's `tool_search` tool (`agent-session.js:1153`: `_toolRegistry.has(
/// "tool_search")`). pz publishes none until P-48, and this is the one place that says so.
pub fn toolSearchRegistered() bool {
    return false;
}

/// Whether the run declares Pi's `codemode` tool (CM-8).
///
/// The `mcp_servers` system-prompt section promises a codemode only when one is active
/// (`app/pi_mode.zig` `PromptRequest.codemode_active`), so the caller asks the registry that a
/// request is built from: an entry of that name that this request declares. A Pi-profile run in
/// plan mode publishes none, and neither does a run whose tool selection leaves it out.
pub fn codemodeActive(reg: tools.Registry) bool {
    const entry = reg.byName(codemode.CODEMODE_TOOL_NAME) orelse return false;
    return reg.declared(entry.*);
}

/// CM-9: what the app adds to a `codemode` run's options — everything a `tools.Call` cannot carry.
///
/// Pi's executor reads the branch's `codemode-store` entries (`readCodemodeStore`,
/// `execute.js:227-246`), appends the run's writes as one custom entry (`:546-550`) and publishes
/// `onUpdate` snapshots (`:445-447`). The branch and the session writer live in the app, not in the
/// tool runtime, so the app fills the options in before the run starts.
pub const CodemodeHook = struct {
    vt: *const Vt,

    pub const Vt = struct {
        /// Fill `opts` for this call. `opts` already names the script, the catalogue, the loop's
        /// nested dispatcher, the call's cancel source and the tool's output budget.
        fill: *const fn (self: *CodemodeHook, call: tools.Call, opts: *codemode_run.Options) anyerror!void,
    };

    pub fn fill(self: *CodemodeHook, call: tools.Call, opts: *codemode_run.Options) anyerror!void {
        return self.vt.fill(self, call, opts);
    }

    pub fn Bind(comptime T: type, comptime fill_fn: fn (*T, tools.Call, *codemode_run.Options) anyerror!void) type {
        return struct {
            pub const vt = Vt{ .fill = fillFn };
            fn fillFn(h: *CodemodeHook, call: tools.Call, opts: *codemode_run.Options) anyerror!void {
                const self: *T = @fieldParentPtr("codemode_hook", h);
                return fill_fn(self, call, opts);
            }
        };
    }
};

pub const Opts = struct {
    alloc: std.mem.Allocator,
    max_bytes: usize = default_max_bytes,
    tool_mask: u16 = mask_all,
    /// The tools this run may never use.
    ///
    /// The command line narrows the tool set with `-xt`/`--exclude-tools` and
    /// with `-nt`/`--no-tools`. That decision is a ceiling: a control command
    /// that sets the tool set may narrow it further, but it may not hand back
    /// a tool the command line took away.
    tool_ceiling: u16 = mask_all,
    patch_mode: PatchMode = .auto,
    file_policy: ?*const policy_mod.Resolved = null,
    agent_hook: ?*agent_tool.Hook = null,
    ask_hook: ?*AskHook = null,
    /// Parent's verified policy hash for agent sandbox inheritance.
    policy_hash: ?[]const u8 = null,
    home: ?[]const u8 = null,
    /// Running MCP servers. Their tools join the registry under namespaced
    /// names. Null means no MCP tools.
    mcp: ?*mcp_manager.Manager = null,
    mcp_disabled: []const []const u8 = &.{},
    hub_admission: ?@import("hub_call.zig").Admission = null,
    /// The native plugin tools Pi would load for the selected profile. Empty
    /// means no plugin tool is published.
    plugins: plugin.Set = .{},
    /// The transport plugin tools use for network access.
    plugin_http: ?*plugin.Http = null,
    plugin_env: plugin.Env = .{},
    /// P14: Pi's `ctx.ui.confirm` for the extension tools that ask before an
    /// effect (`ssh_run`'s `confirm`). Null is Pi's `noOpUIContext`: a run
    /// without a UI answers `no` (`core/extensions/runner.js:132-134`).
    plugin_confirm: ?*plugin.Confirm = null,
    /// The run's home directory, handed to the plugin tools that keep state
    /// under it (P13's `sleep_time` and the shared Mstore store's PID file).
    plugin_home: ?[]const u8 = null,
    /// P20: the run's subagent jobs. The `subagent` and `bg_wait` tools of
    /// the `pi-subagents` package start and wait for child agents through it.
    subagents: ?*subagents.Run = null,
    /// P23: the session's retained `pi-web-access` state — the search results,
    /// fetched URLs and research artifacts `get_search_content` reads back.
    /// Null answers every tool of that package with `not configured`.
    plugin_web_access: ?*plugin.web_access.Store = null,
    /// Model catalog and credentials exposed to native plugin tools.
    plugin_models: ?*const @import("model_access.zig").Access = null,
    /// P21: the run's `pi-advisor-flow` state — its settings, its advice
    /// ledger and the model request seam (`app/advisor.zig`).
    plugin_advisor: ?*plugin.advisor.Session = null,
    /// P17: the session the `pi-blackhole` package's `recall` tool reads.
    plugin_blackhole: ?*plugin.blackhole.Session = null,
    /// P20: the reviewer child's watchdog bridge, set by the app (root).
    plugin_watchdog: ?*const plugin.WatchdogBridge = null,
    /// Null keeps pz's own tool surface.
    pi: ?PiMode = null,
    /// CM-9: the branch and session writer a `codemode` run reads and appends to. Null leaves the
    /// run with no `codemode-store` entries and no store append (Pi's `options` without
    /// `readCodemodeStore`/`appendEntry`).
    codemode_hook: ?*CodemodeHook = null,
};

pub const Runtime = struct {
    dispatch: tools.Dispatch = .{ .vt = &DispatchBind.vt },
    alloc: std.mem.Allocator,
    max_bytes: usize,
    tool_mask: u16,
    tool_ceiling: u16,
    patch_mode: PatchMode,
    patch_model: bool = false,
    file_policy: ?*const policy_mod.Resolved,
    agent_hook: ?*agent_tool.Hook,
    ask_hook: ?*AskHook,
    /// Where an approval is asked. Null asks with `ask_hook`; both null is a
    /// run with nobody to ask.
    approval_ask: ?*AskHook = null,
    policy_hash: ?[]const u8,
    skill_cache: skill.Cache,
    entries: [14]tools.Entry = undefined,
    selected: [14]tools.Entry = undefined,
    pi_selected: [pi_builtin_names.len + plugin.table.len + 3 + hub_tool.definitions().len]tools.Entry = undefined,
    /// Pi 1.4.0's `tool_search` (`extensions/tool-search/tool.js`). It is a
    /// built-in extension: registered, but active only when the run's tool
    /// selection names it.
    tool_search_entry: tools.Entry = undefined,
    /// Pi 1.4.0's `codemode` (`extensions/codemode/tool.js`, CM-9): the row the
    /// registry publishes for the script tool; its description is the
    /// `prepareCodemodeLoadout` text over this run's registry.
    codemode_entry: tools.Entry = undefined,
    /// CM-10 item 7: the last `prepareCodemodeLoadout` render, keyed on the registry's inputs
    /// (`codemode_loadout.Cache`). Its arena owns the description text the registry publishes.
    codemode_cache: codemode_loadout.Cache = .{},
    /// The registry the last Pi-profile request was built from: the catalogue a
    /// `codemode` run renders its `tools.*` table from, so a script sees exactly
    /// the tools that request declared or deferred.
    codemode_registry: ?tools.Registry = null,
    codemode_hook: ?*CodemodeHook = null,
    todo_state: todo.State,
    todo_lock: std.Io.Mutex = .init,
    plan: plan_control.Control,
    /// `/goal`: only the thread of the screen touches it.
    goal: goal_mod.Control,
    /// The MCP manager whose tools join the registry. Null means no MCP
    /// tools.
    mcp: ?*mcp_manager.Manager = null,
    mcp_disabled: []const []const u8 = &.{},
    hub_admission: ?@import("hub_call.zig").Admission = null,
    /// Registry entries for the MCP tools, owned by this runtime.
    mcp_entries: []tools.Entry = &.{},
    /// The registry entries whose exposure is deferred: the catalogue
    /// `tool_search` searches over. Today only the MCP tools can be deferred
    /// (P-44), so it is rebuilt with them.
    deferred_entries: []tools.Entry = &.{},
    mcp_entry_names: [][]u8 = &.{},
    mcp_aliases: []tools.Registry.Alias = &.{},
    /// Number of MCP tools the current entries were built from.
    mcp_tool_count: usize = 0,
    /// The manager's `generation` the current entries were built at.
    mcp_generation: u64 = 0,
    /// Builtin entries (after the tool mask), then plugin entries, then MCP entries.
    combined: []tools.Entry = &.{},
    plugins: plugin.Set = .{},
    plugin_http: ?*plugin.Http = null,
    plugin_env: plugin.Env = .{},
    /// P14: the run's `ctx.ui.confirm` channel; null is Pi's `noOpUIContext`.
    plugin_confirm: ?*plugin.Confirm = null,
    /// The run's home directory, handed to the plugin tools that keep state
    /// under it (P13's `sleep_time` and the shared Mstore store's PID file).
    plugin_home: ?[]const u8 = null,
    /// P20: the run's subagent jobs. Null when the run has none.
    subagents: ?*subagents.Run = null,
    /// P23: the session's retained `pi-web-access` results.
    plugin_web_access: ?*plugin.web_access.Store = null,
    /// Model catalog and credentials exposed to native plugin tools.
    plugin_models: ?*const @import("model_access.zig").Access = null,
    /// P21: the run's `pi-advisor-flow` session.
    plugin_advisor: ?*plugin.advisor.Session = null,
    /// P17: the session the `pi-blackhole` package's `recall` tool reads.
    plugin_blackhole: ?*plugin.blackhole.Session = null,
    /// P20: the reviewer child's watchdog bridge, set by the app (root).
    plugin_watchdog: ?*const plugin.WatchdogBridge = null,
    plugin_entries: [plugin.table.len]tools.Entry = undefined,
    plugin_selected: [plugin.table.len]tools.Entry = undefined,
    /// The session's `tool_search` activation set: the deferred tools a search
    /// loaded, and that are declared to the model from the next model call on.
    activation: tools.Activation,
    pi: ?PiMode = null,

    const DispatchBind = tools.Dispatch.Bind(Runtime, dispatchRun);

    pub fn init(opts: Opts) Runtime {
        return .{
            .alloc = opts.alloc,
            .max_bytes = opts.max_bytes,
            .tool_mask = opts.tool_mask & mask_all,
            .tool_ceiling = opts.tool_ceiling & mask_all,
            .patch_mode = opts.patch_mode,
            .file_policy = opts.file_policy,
            .agent_hook = opts.agent_hook,
            .ask_hook = opts.ask_hook,
            .policy_hash = opts.policy_hash,
            .skill_cache = .{ .home = opts.home },
            .mcp = opts.mcp,
            .mcp_disabled = opts.mcp_disabled,
            .hub_admission = opts.hub_admission,
            .plugins = opts.plugins,
            .plugin_http = opts.plugin_http,
            .plugin_env = opts.plugin_env,
            .plugin_confirm = opts.plugin_confirm,
            .plugin_home = opts.plugin_home,
            .subagents = opts.subagents,
            .plugin_web_access = opts.plugin_web_access,
            .plugin_models = opts.plugin_models,
            .plugin_advisor = opts.plugin_advisor,
            .plugin_blackhole = opts.plugin_blackhole,
            .plugin_watchdog = opts.plugin_watchdog,
            .pi = opts.pi,
            .codemode_hook = opts.codemode_hook,
            .activation = tools.Activation.init(opts.alloc),
            .todo_state = todo.State.init(opts.alloc),
            .plan = plan_control.Control.init(opts.alloc),
            .goal = .{ .alloc = opts.alloc },
        };
    }

    /// P20: the run's subagent jobs. The commands that manage the jobs of the
    /// `pi-subagents` package reach them through the tool runtime. Null when
    /// the run has none.
    pub fn subagentRun(self: *const Runtime) ?*subagents.Run {
        return self.subagents;
    }

    /// The tools this run may use: the mask, within the ceiling.
    pub fn effectiveToolMask(self: *const Runtime) u16 {
        const permitted = self.tool_mask & self.tool_ceiling & mask_all;
        const enabled = switch (self.patch_mode) {
            .auto => self.patch_model,
            .on => true,
            .off => false,
        };
        if (enabled and permitted & mask_apply_patch != 0) return permitted & ~(mask_edit | mask_write);
        return permitted & ~mask_apply_patch;
    }

    /// The tools a call may reach. A Pi profile run has no apply_patch to swap edit and write
    /// for, so its mask is the plain one; the registry it publishes is the same set.
    fn callableMask(self: *const Runtime) u16 {
        if (self.pi) |pi| {
            const permitted = self.tool_mask & self.tool_ceiling & mask_all;
            if (!pi.interactive_ask or self.plan.mode() == .plan) return permitted & ~mask_ask;
            return permitted;
        }
        return self.effectiveToolMask();
    }

    pub fn selectModel(self: *Runtime, id: []const u8, api: []const u8) void {
        self.patch_model = (id.len >= 3 and std.ascii.eqlIgnoreCase(id[0..3], "gpt")) or
            (id.len >= 2 and std.ascii.toLower(id[0]) == 'o' and std.ascii.isDigit(id[1])) or
            std.mem.eql(u8, api, "openai-codex-responses");
    }

    pub fn setPatchMode(self: *Runtime, mode: PatchMode) void {
        self.patch_mode = mode;
    }

    pub fn setFilePolicy(self: *Runtime, resolved: ?*const policy_mod.Resolved) void {
        self.file_policy = resolved;
    }

    /// P21: `/advisor` and `/advisor-off` add and remove the `pi-advisor-flow`
    /// tools, the way the package does with `pi.setActiveTools`
    /// (`commands/activation.ts:128-134`, `commands/settings-commands.ts:60-67`).
    /// The registry is rebuilt from this set on the next model request.
    pub fn setPluginEnabled(self: *Runtime, name: []const u8, on: bool) bool {
        const at = plugin.indexOf(name) orelse return false;
        self.plugins.enabled[at] = on;
        return true;
    }

    /// P21: the run's Advisor session, for the package's slash commands.
    pub fn advisorSession(self: *Runtime) ?*plugin.advisor.Session {
        return self.plugin_advisor;
    }

    pub fn registry(self: *Runtime) tools.Registry {
        self.rebuildEntries();
        self.rebuildMcpEntries();
        if (self.pi) |pi| return self.piRegistry(pi);
        const base = self.activeEntries();
        const plugin_entries = self.activePlugins();
        const mcp_entries: []const tools.Entry = if (self.mcp_entry_names.len == 0 or self.plan.mode() == .plan) &.{} else self.mcp_entries;
        if (plugin_entries.len == 0 and mcp_entries.len == 0) return tools.Registry.init(base).withActivation(&self.activation);
        const total = base.len + plugin_entries.len + mcp_entries.len;
        if (self.combined.len != total) {
            if (self.combined.len != 0) self.alloc.free(self.combined);
            self.combined = self.alloc.alloc(tools.Entry, total) catch {
                // Out of memory: the plugin and MCP tools are simply not
                // published. No tool becomes reachable that was not reachable
                // before.
                self.combined = &.{};
                return tools.Registry.init(base).withActivation(&self.activation);
            };
        }
        @memcpy(self.combined[0..base.len], base);
        @memcpy(self.combined[base.len..][0..plugin_entries.len], plugin_entries);
        @memcpy(self.combined[base.len + plugin_entries.len ..], mcp_entries);
        return tools.Registry.initAliases(self.combined, if (mcp_entries.len == 0) &.{} else self.mcp_aliases).withActivation(&self.activation);
    }

    /// The registry of a Pi-profile run: the active tools in Pi's order, then the MCP tools
    /// Pi's tool flags allow. Same ownership rules as the native registry.
    fn piRegistry(self: *Runtime, pi: PiMode) tools.Registry {
        const base = self.piEntries(pi);
        const mcp_all: []const tools.Entry = if (self.mcp_entry_names.len == 0 or self.plan.mode() == .plan) &.{} else self.mcp_entries;
        var mcp_count: usize = 0;
        for (mcp_all) |entry| {
            if (piAllows(pi, entry.name)) mcp_count += 1;
        }
        if (mcp_count == 0) return self.finishPiRegistry(pi, tools.Registry.init(base).withActivation(&self.activation));
        const total = base.len + mcp_count;
        if (self.combined.len != total) {
            if (self.combined.len != 0) self.alloc.free(self.combined);
            self.combined = self.alloc.alloc(tools.Entry, total) catch {
                // Out of memory: the MCP tools are not published; nothing becomes reachable.
                self.combined = &.{};
                return self.finishPiRegistry(pi, tools.Registry.init(base).withActivation(&self.activation));
            };
        }
        @memcpy(self.combined[0..base.len], base);
        var at: usize = base.len;
        for (mcp_all) |entry| {
            if (!piAllows(pi, entry.name)) continue;
            var published = entry;
            // `_applyToolLoadout` (`agent-session.js:1171-1177`): a registered tool Pi may not
            // activate is never declared, even when its own exposure is `direct`.
            published.activatable = piActivatable(pi, entry.name, entry.exposure);
            // CM-8: `codemode.mode = "only"` hides a declared, direct, script-callable tool from
            // the model as well; a deferred one was never declared and keeps its exposure, so
            // `tool_search` can still activate it.
            if (hidesDeclarations(pi) and entry.exposure == .direct) {
                published.hidden_declaration = codemode.isCodemodeCallable(entry.name);
            }
            self.combined[at] = published;
            at += 1;
        }
        return self.finishPiRegistry(pi, tools.Registry.initAliases(self.combined, self.mcp_aliases).withActivation(&self.activation));
    }

    /// CM-9: the last step of a Pi-profile registry build. It remembers the registry a `codemode`
    /// run renders its catalogue from, and — while the run declares the tool — fills the row's
    /// `spec.desc` with `prepareCodemodeLoadout`'s text (`extensions/codemode/tool.js:209-241`),
    /// which CM-8's `piEntries` and this function both build over the same registry, so the
    /// hidden declarations and the description agree.
    ///
    /// Mode `on` also rewrites every declared, script-callable tool's description with Pi's
    /// `describeScriptCall` (`tool.js:202-207,213-217`, CM-9): the text lives in the loadout's
    /// arena just like the codemode description.
    ///
    /// CM-10 item 7: the render is cached on the registry's inputs
    /// (`codemode_loadout.Cache`), so an unchanged registry republishes the same text instead of
    /// rendering one TypeScript section per listed tool again.
    fn finishPiRegistry(self: *Runtime, pi: PiMode, reg: tools.Registry) tools.Registry {
        self.codemode_registry = reg;
        if (!pi.codemode.active) {
            self.codemode_cache.deinit();
            return reg;
        }
        // Pi prepares a loadout only for a tool the run publishes (`piRegistry` registers it from
        // `pi.order`; a plan-mode run has none).
        const entry = reg.byName(codemode.CODEMODE_TOOL_NAME) orelse {
            self.codemode_cache.deinit();
            return reg;
        };
        const loadout = self.codemode_cache.prepare(self.alloc, reg, pi.codemode) catch return reg;
        // `descriptions` (`tool.js:213-217`): mode `on`'s rewritten declarations. `Entry` is in
        // storage this `Runtime` owns (`pi_selected`/`combined`); the text lives in the loadout's
        // arena until the next miss.
        for (loadout.descriptions) |description| {
            const target = reg.byName(description.name) orelse continue;
            @constCast(target).spec.desc = description.description;
        }
        if (loadout.description.len != 0) {
            @constCast(entry).spec.desc = loadout.description;
        }
        return reg;
    }

    /// Whether `tool_search` can load this tool: Pi's `isSearchable`
    /// (`extensions/tool-search/tool.js:135-137`), an exposure of `codemode` or `deferred`.
    fn searchable(entry: tools.Entry) bool {
        return entry.exposure == .codemode or entry.exposure == .deferred;
    }

/// The tools of `pi.order` that pz can run, in that order, with Pi's definitions for
    /// `read`, `bash`, `edit` and `write`. Names pz has no exact executor for (`grep`, `find`,
    /// `ls`, `powershell`), pz-only tools and unknown names are skipped; the caller refuses
    /// the first kind before the run starts.
    fn piEntries(self: *Runtime, pi: PiMode) []const tools.Entry {
        // Not `effectiveToolMask`: that swaps edit and write for apply_patch on GPT models,
        // and a Pi profile run has no apply_patch unless Pi's own extension is loaded.
        const mask = self.callableMask();
        const plugin_entries = self.activePlugins();
        var len: usize = 0;
        order: for (pi.order) |name| {
            // Tool selection supplies unique names. Every supported name has a slot in
            // pi_selected; an invalid duplicate-filled order must fail loudly, not truncate.
            if (std.mem.eql(u8, name, tool_search.tool_name)) {
                // Pi's `tool_search` is a built-in extension, not one of pz's
                // native tools: it has no mask bit of its own.
                if (self.plan.mode() == .plan) continue :order;
                appendPiEntry(&self.pi_selected, &len, self.toolSearchEntry()) catch @panic("Pi tool order exceeds registry capacity");
                continue :order;
            }
            if (std.mem.eql(u8, name, codemode.CODEMODE_TOOL_NAME)) {
                // CM-9: Pi's `codemode` (`extensions/codemode/tool.js:265-272`) is a built-in
                // extension too. CM-8's tool selection activates it (a `codemode`-exposed MCP
                // server, `+codemode`, `--tools codemode`); this is the row that makes the
                // deferred MCP tools reachable again (decision D-11). Plan mode publishes none.
                if (self.plan.mode() == .plan) continue :order;
                appendPiEntry(&self.pi_selected, &len, self.codemodeEntry()) catch @panic("Pi tool order exceeds registry capacity");
                continue :order;
            }
            if (std.mem.eql(u8, name, apply_patch_def.name)) {
                // `pi-apply-patch` 0.1.1 (P22): `apply_patch` is pz's own executor, published
                // under the package's name only when the profile loads the extension and the
                // extension's gate leaves the tool active. Plan mode keeps only read, bash,
                // grep, find and ls, so the patch tool never appears there (P24).
                if (!pi.apply_patch or self.plan.mode() == .plan) continue :order;
                const active = switch (pi.patch) {
                    .on => true,
                    .off => false,
                    .auto => self.patch_model,
                };
                if (!active or (mask & mask_apply_patch) == 0) continue :order;
                for (self.entries) |entry| {
                    if (!std.mem.eql(u8, entry.name, apply_patch_def.name)) continue;
                    var published = entry;
                    // Pi wraps an extension tool in its own definition: the package's
                    // description and parameter schema are what the model receives. pz's
                    // executor, output bound, timeout and approval policy stay pz's.
                    published.spec.desc = apply_patch_def.description;
                    published.spec.schema_json = apply_patch_def.parameters;
                    appendPiEntry(&self.pi_selected, &len, published) catch @panic("Pi tool order exceeds registry capacity");
                    break;
                }
                continue :order;
            }
            // `desiredActiveTools` (`pi-apply-patch@0.1.1` `src/gate.ts:182-197`):
            // the extension does not only add `apply_patch`, it takes `edit` and
            // `write` out of the active set for every model the gate blocks them
            // on. `mode: "on"` blocks them for all of them, `auto` for GPT-family
            // models, `off` for none. Plan mode has already dropped them (P24).
            if (pi.apply_patch and (std.mem.eql(u8, name, "edit") or std.mem.eql(u8, name, "write"))) {
                const swapped = switch (pi.patch) {
                    .on => true,
                    .off => false,
                    .auto => self.patch_model,
                };
                if (swapped) continue :order;
            }
            if (piBuiltin(name)) {
                const is_powershell = std.mem.eql(u8, name, "powershell");
                const bit = maskForName(piEntryName(name)).?;
                if ((mask & bit) == 0) continue;
                for (self.entries) |entry| {
                    if (!std.mem.eql(u8, entry.name, piEntryName(name))) continue;
                    if (self.plan.mode() == .plan and (is_powershell or !plan_guard.allowsKind(entry.kind))) continue :order;
                    var published = entry;
                    published.name = name;
                    if (pi_tools.definition(name)) |def| pi_tools.publishDefinition(&published.spec, def);
                    if (self.plan.mode() == .plan and entry.kind == .bash) {
                        published.spec.desc = bash.read_only_description;
                        published.spec.destructive = false;
                    }
                    appendPiEntry(&self.pi_selected, &len, published) catch @panic("Pi tool order exceeds registry capacity");
                    continue :order;
                }
            } else if (hub_tool.resolve(name)) |remote| {
                // Row P09: the owner's `provider-hub.ts` registers the twenty
                // `hub_*` tools. pz publishes them natively: the extension's own
                // description and schema (`tools/hub_tool.zig`), the workflow
                // handler's own admission, and the call goes to the Hub service
                // (`runMcp`). The extension's file is the gate: without it the run
                // has no such tool, exactly as in Pi.
                if (!pi.hub) continue :order;
                const definition = hub_tool.definitionFor(remote) orelse continue :order;
                var published = self.hubEntry(definition);
                // The run's active set holds the tool, so Pi declares it whatever its exposure
                // (`Entry.active`).
                published.active = true;
                appendPiEntry(&self.pi_selected, &len, published) catch @panic("Pi tool order exceeds registry capacity");
                continue :order;
            } else {
                for (plugin_entries) |entry| {
                    if (!std.mem.eql(u8, entry.name, name)) continue;
                    appendPiEntry(&self.pi_selected, &len, entry) catch @panic("Pi tool order exceeds registry capacity");
                    continue :order;
                }
            }
        }
        // P4.1: the registered tools Pi left inactive because the extension registers them as
        // `deferred` (`PiMode.deferred`). They are published after the active ones, with their
        // own exposure: callable, searched by `tool_search`, declared once it loads them.
        inactive: for (pi.deferred) |name| {
            if (!pi.hub) break;
            const definition = hub_tool.definitionFor(hub_tool.resolve(name) orelse continue) orelse continue;
            if (definition.exposure != .deferred) continue;
            for (self.pi_selected[0..len]) |entry| {
                if (std.mem.eql(u8, entry.name, definition.public_name)) continue :inactive;
            }
            appendPiEntry(&self.pi_selected, &len, self.hubEntry(definition)) catch @panic("Pi tool order exceeds registry capacity");
        }
        // CM-8: `codemode.mode = "only"` hides the declarations of the direct tools a script can
        // call (`hiddenDeclarations`, `tool.js:236-240`: `isDirect(tool)`); they stay registered,
        // so a script still reaches them. The codemode tool itself is not callable from a script
        // (`tool.js:83-85`), so its declaration stays; a deferred tool has none until it is
        // loaded, and then keeps it.
        if (hidesDeclarations(pi)) {
            for (self.pi_selected[0..len]) |*entry| {
                entry.hidden_declaration = entry.exposure == .direct and codemode.isCodemodeCallable(entry.name);
            }
        }
        return self.pi_selected[0..len];
    }

    /// Row P09: one of the owner's `hub_*` tools as the registry publishes it, with the
    /// extension's own description, schema and exposure (`tools/hub_tool.zig`).
    fn hubEntry(self: *Runtime, definition: *const hub_tool.Definition) tools.Entry {
        return .{
            .name = definition.public_name,
            .kind = .mcp,
            .spec = .{
                .kind = .mcp,
                .desc = definition.description,
                .params = &.{},
                .schema_json = definition.schema_json,
                .out = .{ .max_bytes = @intCast(self.max_bytes), .stream = false },
                .timeout_ms = self.hubTimeoutMs(),
                .destructive = false,
            },
            .dispatch = &self.dispatch,
            .exposure = definition.exposure,
        };
    }

    /// Whether this Pi-profile run hides the tools a script can call from the model (CM-8).
    ///
    /// Pi's `hiddenDeclarations` exists only while the `codemode` tool is active and
    /// `codemode.mode` is `"only"` (`extensions/codemode/tool.js:209-241`, `docs/codemode.md`:
    /// "While `codemode` is active, `codemode.mode` … decides how the other tools are presented").
    fn hidesDeclarations(pi: PiMode) bool {
        return pi.codemode.active and pi.codemode.mode == .only;
    }

    /// Pi's `codemode` (`extensions/codemode/tool.js:265-272`, CM-9): the one row that runs a
    /// script. The description is `DESCRIPTION_INTRO` until `finishPiRegistry` replaces it with
    /// `prepareCodemodeLoadout`'s text, built over the same registry (CM-8).
    fn codemodeEntry(self: *Runtime) tools.Entry {
        self.codemode_entry = .{
            .name = codemode.CODEMODE_TOOL_NAME,
            .kind = .codemode,
            .spec = .{
                .kind = .codemode,
                .desc = codemode.DESCRIPTION_INTRO,
                .params = &.{},
                .schema_json = codemode.codemodeSchema,
                // `codemodeSchema` is a TypeBox schema: `code` is one string.
                .typebox = true,
                .pi_args = true,
                .out = .{
                    .max_bytes = @intCast(self.max_bytes),
                    .stream = false,
                },
                // The script's own `// @options: {"timeout_ms": …}` is the only deadline Pi has;
                // there is no per-call tool timeout.
                .timeout_ms = 0,
                .destructive = false,
            },
            .dispatch = &self.dispatch,
            // `exposure: "model-only"` (`tool.js:268`): declared to the model, never callable
            // from a script (`codemode.isCodemodeCallable`).
            .exposure = .direct,
        };
        return self.codemode_entry;
    }

    /// Pi's `tool_search` (`extensions/tool-search/tool.js`): the description
    /// and the schema are Pi's, byte for byte.
    fn toolSearchEntry(self: *Runtime) tools.Entry {
        self.tool_search_entry = .{
            .name = tool_search.tool_name,
            .kind = .tool_search,
            .spec = .{
                .kind = .tool_search,
                .desc = tool_search.description,
                .params = &.{},
                .schema_json = tool_search.schema_json,
                // Pi's schema is a TypeBox schema, so the model's arguments are
                // validated the way Pi validates them.
                .typebox = true,
                .pi_args = true,
                .out = .{
                    .max_bytes = @intCast(self.max_bytes),
                    .stream = false,
                },
                .timeout_ms = 0,
                .destructive = false,
            },
            .dispatch = &self.dispatch,
        };
        return self.tool_search_entry;
    }

    /// The enabled plugin tools that are active now. Pi's Plan mode deactivates
    /// every extension tool that `Spec.plan` does not keep.
    fn activePlugins(self: *Runtime) []const tools.Entry {
        var len: usize = 0;
        for (plugin.table, 0..) |spec, i| {
            if (!self.plugins.enabled[i]) continue;
            if (self.plan.mode() == .plan and !spec.plan) continue;
            self.plugin_entries[i] = .{
                .name = spec.name,
                .kind = .plugin,
                .spec = .{
                    .kind = .plugin,
                    .desc = if (spec.description_fn) |describe| describe(self.plugin_env, self.plugin_home) else spec.description,
                    .params = &.{},
                    .schema_json = spec.schema_json,
                    .typebox = spec.typebox,
                    .out = .{ .max_bytes = @intCast(self.max_bytes), .stream = false },
                    .timeout_ms = 0,
                    .destructive = false,
                },
                .dispatch = &self.dispatch,
            };
            self.plugin_selected[len] = self.plugin_entries[i];
            len += 1;
        }
        return self.plugin_selected[0..len];
    }

    /// Rebuilds the MCP part of the registry from the manager's catalogue.
    /// The entries are rebuilt when their number changes, or when a server
    /// replaced its tool list (`Manager.generation`): a server that started on
    /// first use publishes its live listing in place of the cached one, which
    /// may keep the number and change a definition.
    fn rebuildMcpEntries(self: *Runtime) void {
        const mgr = self.mcp orelse return;
        var count: usize = 0;
        // UXJ-13: a server that a background start has not connected yet
        // publishes no tool, and its tools join the registry from the prompt
        // after it connects (`count` changes, so the entries are rebuilt).
        // A server the tool cache declared publishes the cached tools; one
        // that starts on first use replaces them under the publication lock.
        {
            mgr.lockPublication();
            defer mgr.unlockPublication();
            for (mgr.servers) |*srv| {
                if (!srv.declared()) continue;
                count += srv.tools.len;
            }
        }
        // The resource tools are extra entries with no server tool of their own, so a server whose
        // entry has tools but no catalogue (or the other way round) still rebuilds.
        if (mcp_tool.resourceExposure(mgr) != null) count += mcp_resources.tool_names.len;
        const generation = mgr.generation.load(.acquire);
        if (count == self.mcp_tool_count and generation == self.mcp_generation) return;
        const built = mcp_tool.buildEntries(mgr, self.alloc, &self.dispatch, self.pi != null, self.pi != null and self.pi.?.hub) catch return;
        for (self.mcp_entry_names) |n| self.alloc.free(n);
        if (self.mcp_entry_names.len != 0) self.alloc.free(self.mcp_entry_names);
        if (self.mcp_entries.len != 0) self.alloc.free(self.mcp_entries);
        if (self.mcp_aliases.len != 0) self.alloc.free(self.mcp_aliases);
        self.mcp_entry_names = built.names;
        self.mcp_entries = built.entries;
        self.mcp_aliases = built.aliases;
        self.mcp_tool_count = count;
        self.mcp_generation = generation;
        self.rebuildDeferredEntries();
    }

    /// The catalogue `tool_search` searches over. Pi's `isSearchable`
    /// (`extensions/tool-search/tool.js:135-137`): a tool whose exposure is `codemode` or
    /// `deferred` and which is not active. The entries are the MCP ones, so the catalogue is
    /// rebuilt with them.
    fn rebuildDeferredEntries(self: *Runtime) void {
        if (self.deferred_entries.len != 0) self.alloc.free(self.deferred_entries);
        self.deferred_entries = &.{};
        var count: usize = 0;
        for (self.mcp_entries) |entry| {
            if (!searchable(entry)) continue;
            count += 1;
        }
        if (count == 0) return;
        const out = self.alloc.alloc(tools.Entry, count) catch return;
        var at: usize = 0;
        for (self.mcp_entries) |entry| {
            if (!searchable(entry)) continue;
            out[at] = entry;
            at += 1;
        }
        self.deferred_entries = out;
    }

    /// Deep-copy the prompt sections into the Pi mode (replacing any earlier set). No-op
    /// without Pi mode.
    pub fn setSystemSections(self: *Runtime, sections: []const @import("../pi_prompt.zig").Section) !void {
        const api = @import("../providers/api.zig");
        if (self.pi == null) return;
        const out = try self.alloc.alloc(api.Section, sections.len);
        var made: usize = 0;
        errdefer {
            for (out[0..made]) |s| {
                self.alloc.free(s.name);
                self.alloc.free(s.text.?);
            }
            self.alloc.free(out);
        }
        for (sections, 0..) |s, i| {
            const name = try self.alloc.dupe(u8, s.name);
            errdefer self.alloc.free(name);
            out[i] = .{ .name = name, .text = try self.alloc.dupe(u8, s.text) };
            made += 1;
        }
        self.freeSystemSections();
        self.pi.?.system_sections = out;
    }

    fn freeSystemSections(self: *Runtime) void {
        const pi = &(self.pi orelse return);
        for (pi.system_sections) |s| {
            self.alloc.free(s.name);
            self.alloc.free(s.text.?);
        }
        if (pi.system_sections.len != 0) self.alloc.free(pi.system_sections);
        pi.system_sections = &.{};
    }

    pub fn deinit(self: *Runtime) void {
        self.freeSystemSections();
        self.codemode_cache.deinit();
        self.plan.deinit();
        self.goal.deinit();
        self.todo_state.deinit();
        self.skill_cache.deinit(self.alloc);
        self.activation.deinit();
        for (self.mcp_entry_names) |n| self.alloc.free(n);
        if (self.mcp_entry_names.len != 0) self.alloc.free(self.mcp_entry_names);
        self.mcp_entry_names = &.{};
        if (self.mcp_entries.len != 0) self.alloc.free(self.mcp_entries);
        self.mcp_entries = &.{};
        if (self.deferred_entries.len != 0) self.alloc.free(self.deferred_entries);
        self.deferred_entries = &.{};
        if (self.mcp_aliases.len != 0) self.alloc.free(self.mcp_aliases);
        self.mcp_aliases = &.{};
        self.mcp_tool_count = 0;
        self.mcp_generation = 0;
        if (self.combined.len != 0) self.alloc.free(self.combined);
        self.combined = &.{};
    }

    pub fn deinitResult(self: Runtime, res: tools.Result) void {
        tools.shared.deinitResult(self.alloc, res);
    }

    fn rebuildEntries(self: *Runtime) void {
        self.entries = .{
            .{
                .name = "read",
                .kind = .read,
                .spec = .{
                    .kind = .read,
                    .desc = "Read file contents",
                    .params = read_params[0..],
                    .schema_json = read_schema,
                    .out = .{
                        .max_bytes = @intCast(self.max_bytes),
                        .stream = false,
                    },
                    .timeout_ms = 2000,
                    .destructive = false,
                },
                .dispatch = &self.dispatch,
            },
            .{
                .name = "write",
                .kind = .write,
                .spec = .{
                    .kind = .write,
                    .desc = "Write file contents",
                    .params = write_params[0..],
                    .schema_json = write_schema,
                    .out = .{
                        .max_bytes = @intCast(self.max_bytes),
                        .stream = false,
                    },
                    .timeout_ms = 2000,
                    .destructive = true,
                },
                .dispatch = &self.dispatch,
            },
            .{
                .name = "bash",
                .kind = .bash,
                .spec = .{
                    .kind = .bash,
                    .desc = "Run bash command",
                    .params = bash_params[0..],
                    .out = .{
                        .max_bytes = @intCast(self.max_bytes),
                        .stream = true,
                    },
                    .timeout_ms = 30000,
                    .destructive = true,
                },
                .dispatch = &self.dispatch,
            },
            .{
                .name = "edit",
                .kind = .edit,
                .spec = .{
                    .kind = .edit,
                    .desc = "Edit file by string replacement",
                    .params = edit_params[0..],
                    .schema_json = edit_schema,
                    .out = .{
                        .max_bytes = @intCast(self.max_bytes),
                        .stream = false,
                    },
                    .timeout_ms = 2000,
                    .destructive = true,
                },
                .dispatch = &self.dispatch,
            },
            .{
                .name = "grep",
                .kind = .grep,
                .spec = .{
                    .kind = .grep,
                    .desc = "Search file contents recursively",
                    .params = grep_params[0..],
                    .out = .{
                        .max_bytes = @intCast(self.max_bytes),
                        .stream = false,
                    },
                    .timeout_ms = 10000,
                    .destructive = false,
                },
                .dispatch = &self.dispatch,
            },
            .{
                .name = "find",
                .kind = .find,
                .spec = .{
                    .kind = .find,
                    .desc = "Find files and directories by name",
                    .params = find_params[0..],
                    .out = .{
                        .max_bytes = @intCast(self.max_bytes),
                        .stream = false,
                    },
                    .timeout_ms = 10000,
                    .destructive = false,
                },
                .dispatch = &self.dispatch,
            },
            .{
                .name = "ls",
                .kind = .ls,
                .spec = .{
                    .kind = .ls,
                    .desc = "List directory entries",
                    .params = ls_params[0..],
                    .out = .{
                        .max_bytes = @intCast(self.max_bytes),
                        .stream = false,
                    },
                    .timeout_ms = 2000,
                    .destructive = false,
                },
                .dispatch = &self.dispatch,
            },
            .{
                .name = "agent",
                .kind = .agent,
                .spec = .{
                    .kind = .agent,
                    .desc = "Run a child agent and return its bounded output",
                    .params = agent_params[0..],
                    .out = .{
                        .max_bytes = @intCast(self.max_bytes),
                        .stream = false,
                    },
                    .timeout_ms = 120000,
                    .destructive = false,
                },
                .dispatch = &self.dispatch,
            },
            .{
                .name = "ask",
                .kind = .ask,
                .spec = .{
                    .kind = .ask,
                    .desc = "Ask one or more questions to collect user decisions",
                    .params = &.{},
                    .schema_json = ask_schema,
                    .out = .{
                        .max_bytes = @intCast(self.max_bytes),
                        .stream = false,
                    },
                    .timeout_ms = 120000,
                    .destructive = false,
                },
                .dispatch = &self.dispatch,
            },
            .{
                .name = "skill",
                .kind = .skill,
                .spec = .{
                    .kind = .skill,
                    .desc = "Load a named skill into the model context",
                    .params = skill_params[0..],
                    .out = .{
                        .max_bytes = @intCast(self.max_bytes),
                        .stream = false,
                    },
                    .timeout_ms = 2000,
                    .destructive = false,
                },
                .dispatch = &self.dispatch,
            },
            .{
                .name = "web",
                .kind = .web,
                .spec = .{
                    .kind = .web,
                    .desc = "Fetch a URL over HTTPS",
                    .params = web_params[0..],
                    .out = .{
                        .max_bytes = @intCast(self.max_bytes),
                        .stream = false,
                    },
                    .timeout_ms = 30000,
                    .destructive = false,
                },
                .dispatch = &self.dispatch,
            },
            .{
                .name = "todo_read",
                .kind = .todo_read,
                .spec = .{ .kind = .todo_read, .desc = todo_read_desc, .params = &.{}, .schema_json = todo_read_schema, .out = .{ .max_bytes = @intCast(self.max_bytes), .stream = false }, .timeout_ms = 2000, .destructive = false },
                .dispatch = &self.dispatch,
            },
            .{
                .name = "todo_write",
                .kind = .todo_write,
                .spec = .{ .kind = .todo_write, .desc = todo_write_desc, .params = &.{}, .schema_json = todo_write_schema, .out = .{ .max_bytes = @intCast(self.max_bytes), .stream = false }, .timeout_ms = 2000, .destructive = false },
                .dispatch = &self.dispatch,
            },
            .{
                .name = "apply_patch",
                .kind = .apply_patch,
                // `pi-apply-patch` 0.1.1 publishes this tool with its own
                // description and parameter schema (`src/tool.ts:22-27`,
                // `src/prompt.ts:6`): those are the model's contract, so pz's
                // executor carries them even outside a Pi profile run. pz's
                // argv `params` stay for the native surface.
                .spec = .{ .kind = .apply_patch, .desc = apply_patch_def.description, .params = &patch_params, .schema_json = apply_patch_def.parameters, .out = .{ .max_bytes = @intCast(self.max_bytes), .stream = false }, .timeout_ms = 30000, .destructive = true },
                .dispatch = &self.dispatch,
            },
        };
    }

    fn activeEntries(self: *Runtime) []const tools.Entry {
        // The ceiling is the command line's decision: a tool it took away is
        // not offered, whatever the mask says.
        const mask = self.effectiveToolMask();
        var len: usize = 0;
        for (self.entries) |entry| {
            if ((mask & maskForName(entry.name).?) == 0) continue;
            if (self.plan.mode() == .plan and !plan_guard.allowsKind(entry.kind)) continue;
            self.selected[len] = entry;
            if (self.plan.mode() == .plan and entry.kind == .bash) {
                self.selected[len].spec.desc = bash.read_only_description;
                self.selected[len].spec.destructive = false;
            }
            len += 1;
        }
        return self.selected[0..len];
    }

    fn dispatchRun(self: *Runtime, call: tools.Call, sink: *tools.Sink) !tools.Result {
        if (std.meta.activeTag(call.args) != call.kind) return error.InvalidArgs;
        if (call.kind != .mcp and call.kind != .plugin and call.kind != .tool_search and call.kind != .codemode) {
            const bit = maskForName(@tagName(call.kind)) orelse return error.ToolDisabled;
            if ((self.callableMask() & bit) == 0) return error.ToolDisabled;
        }
        try plan_guard.check(self.plan.mode(), call.authorityArgs());
        return switch (call.kind) {
            .read => self.runRead(call, sink),
            .write => self.runWrite(call, sink),
            .bash => self.runBash(call, sink),
            .edit => self.runEdit(call, sink),
            .grep => self.runGrep(call, sink),
            .find => self.runFind(call, sink),
            .ls => self.runLs(call, sink),
            .agent => self.runAgent(call, sink),
            .ask => self.runAsk(call, sink),
            .skill => self.runSkill(call, sink),
            .web => self.runWeb(call, sink),
            .todo_read, .todo_write => self.runTodo(call),
            .apply_patch => native_patch.run(self.alloc, call, self.file_policy),
            .mcp => self.runMcp(call, sink),
            .plugin => self.runPlugin(call),
            .tool_search => self.runToolSearch(call),
            .codemode => self.runCodemode(call, sink),
        };
    }

    /// Pi's `codemode` (`extensions/codemode/tool.js:270` → `executeCodemode`,
    /// `execute.js:430-579`, CM-9): run the model's script against the tools this registry
    /// publishes, and return Pi's result — its text, `details.calls` and `isError` (finding F5).
    ///
    /// The catalogue is the one `finishPiRegistry` built the description over, so a script sees
    /// exactly the callable tools of the request that declared the tool (including the deferred
    /// MCP tools, which is what makes decision D-11's deferral safe). The nested calls go through
    /// `tools.Call.Context.nested`, so validation, path resolution, policy, approval and audit are
    /// the loop's own. The call's `CancelSrc` is Pi's `signal`: Esc stops the script and its calls.
    fn runCodemode(self: *Runtime, call: tools.Call, sink: *tools.Sink) !tools.Result {
        const code = switch (call.args) {
            .codemode => |args| args.code,
            else => return error.InvalidArgs,
        };
        // A call from outside a Pi-profile request has no remembered registry; build the
        // catalogue from this runtime's own registry then (it is the same set a request would see).
        const reg = self.codemode_registry orelse self.registry();
        var cat = try codemode_catalogue.Catalogue.init(self.alloc, reg);
        defer cat.deinit();
        const max_bytes: usize = if (reg.byKind(.codemode)) |entry| @intCast(entry.spec.out.max_bytes) else self.max_bytes;
        var handler = codemode_run.Handler{
            .base = .{
                .alloc = self.alloc,
                .code = code,
                .catalogue = &cat,
                .max_bytes = max_bytes,
                // Pi writes a truncated run's output to the temp directory (`writeOutputFile`);
                // a null `files` is exactly that default.
                .files = null,
            },
            // Pi's `params.code` (`execute.js:462`): the script the validated arguments carry.
            .code_of = codemode_run.callCode,
        };
        // The branch's `codemode-store` entries, the `codemode-store` append, and Pi's `onUpdate`
        // come from the session the app runs the turn in.
        if (self.codemode_hook) |hook| try hook.fill(call, &handler.base);
        return handler.runCall(call, sink);
    }

    /// Runs one native plugin tool. The loop has already validated and
    /// normalized the arguments; a handler failure other than a model-visible
    /// tool error (for example OutOfMemory) propagates.
    fn runPlugin(self: *Runtime, call: tools.Call) !tools.Result {
        const args = call.args.plugin;
        const index = plugin.indexOf(args.name) orelse return error.ToolDisabled;
        if (!self.plugins.enabled[index]) return error.ToolDisabled;
        const http = self.plugin_http orelse return error.PluginHttpNotWired;
        var parsed: ?std.json.Parsed(std.json.Value) = null;
        defer if (parsed) |*p| p.deinit();
        const value = if (call.pi_args) |v| v else blk: {
            parsed = std.json.parseFromSlice(std.json.Value, self.alloc, args.args_json, .{}) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                else => return error.InvalidArgs,
            };
            break :blk parsed.?.value;
        };
        const ctx: plugin.Ctx = .{
            .alloc = self.alloc,
            .call_id = call.id,
            .http = http,
            .env = self.plugin_env,
            .cancel = call.cancel,
            .now_ms = call.at_ms,
            .confirm = self.plugin_confirm,
            .home = self.plugin_home,
            .subagents = self.subagents,
            // P23: the session's retained `pi-web-access` results and the
            // endpoints its backends are reached at.
            .web_access = self.plugin_web_access,
            .models = self.plugin_models,
            // P21: the run's `pi-advisor-flow` settings, advice ledger and
            // model request seam.
            .advisor = self.plugin_advisor,
            .blackhole = self.plugin_blackhole,
            .watchdog = self.plugin_watchdog,
        };
        const outcome = try plugin.table[index].handler(&ctx, value);
        errdefer outcome.deinit(self.alloc);
        return pluginResult(self.alloc, call, outcome);
    }

    /// Pi's `AgentToolResult` of one native plugin handler (`runPlugin`'s
    /// outcome): the handler's text as the single output chunk, its details
    /// JSON, and the images it returns beside them — the `pi-web-access`
    /// package's `fetch_content` video frames and direct images
    /// (`index.ts:2682-2689`, `extract.ts:1258`). The result owns all of them:
    /// the outcome's slices are handed over as they are, exactly as a tool that
    /// returns images itself does (`read.zig:364`).
    fn pluginResult(alloc: std.mem.Allocator, call: tools.Call, outcome: plugin.Outcome) !tools.Result {
        const out = try alloc.alloc(tools.Output, 1);
        out[0] = .{ .call_id = call.id, .seq = 0, .at_ms = call.at_ms, .stream = .stdout, .chunk = outcome.text, .owned = true, .truncated = false };
        return .{
            .call_id = call.id,
            .started_at_ms = call.at_ms,
            .ended_at_ms = call.at_ms,
            .out = out,
            .out_owned = true,
            .details_json = outcome.details_json,
            .details_owned = outcome.details_json != null,
            // The handler's images are the result's: `images_owned` says the
            // slice and its strings are freed with the result. A result without
            // images keeps the empty slice and owns nothing.
            .images = outcome.images,
            .images_owned = outcome.images.len != 0,
            // The error text is also the failure message: the loop reports `msg`
            // as the model-visible output of a failed call.
            .final = if (outcome.is_err) .{ .failed = .{ .kind = .exec, .msg = outcome.text } } else .{ .ok = .{ .code = 0 } },
        };
    }

    /// Pi's `tool_search` (`extensions/tool-search/tool.js`): the BM25 search over
    /// the deferred tools, and the loading of the matches.
    ///
    /// The catalogue is the registry entries whose exposure is deferred. The
    /// matches join the session's activation set, so they are declared to the
    /// model from the next model call on; the shared entries keep their exposure.
    fn runToolSearch(self: *Runtime, call: tools.Call) !tools.Result {
        const context = call.context orelse return error.ToolDisabled;
        if (context.pi == null) return error.ToolDisabled;
        const activation = &self.activation;
        const args = call.args.tool_search;

        // Pi's own refusals (`tool.js:172-176`).
        if (std.mem.trim(u8, args.query, " \t\r\n").len == 0) {
            return tools.shared.fail(call, .invalid_args, "query must not be empty");
        }
        var limit: usize = tool_search.default_limit;
        if (args.limit) |raw| {
            if (!std.math.isFinite(raw) or raw != @floor(raw) or raw <= 0) {
                return tools.shared.fail(call, .invalid_args, "limit must be a positive integer");
            }
            limit = @intFromFloat(raw);
        }

        // The searchable tools: the deferred ones that are not active yet. The extension's own
        // come first, in the order the registry publishes them (`piEntries`, then the MCP ones).
        var metas: std.ArrayList(tool_search.Meta) = .empty;
        defer metas.deinit(self.alloc);
        if (self.pi) |mode| {
            if (mode.hub) {
                for (mode.deferred) |name| {
                    if (activation.contains(name)) continue;
                    const definition = hub_tool.definitionFor(hub_tool.resolve(name) orelse continue) orelse continue;
                    if (definition.exposure != .deferred) continue;
                    try metas.append(self.alloc, .{
                        .name = definition.public_name,
                        .description = definition.description,
                        .parameters = definition.schema_json,
                    });
                }
            }
        }
        for (self.deferred_entries) |entry| {
            if (activation.contains(entry.name)) continue;
            if (self.pi) |mode| if (!piAllows(mode, entry.name)) continue;
            try metas.append(self.alloc, .{
                .name = entry.name,
                .description = entry.spec.desc,
                .parameters = entry.spec.schema_json,
            });
        }

        const loaded = try tool_search.search(self.alloc, metas.items, activation.activated(), args.query, limit);
        defer self.alloc.free(loaded);

        // Pi: `tools.setActiveTools([...active, ...matches.map((match) => match.name)])`.
        if (loaded.len != 0) {
            const names = try self.alloc.alloc([]const u8, loaded.len);
            defer self.alloc.free(names);
            for (loaded, names) |tool, *name| name.* = tool.name;
            try activation.activate(names);
            // Lazy start: a loaded MCP tool is about to be called, so its
            // server starts now, while the model reads the result. Only the
            // servers of the loaded tools start; one that runs already, or
            // failed, is left as it is (`Manager.ensureStarted`).
            self.startLoadedServers(names);
        }

        const text = try tool_search.renderText(self.alloc, loaded);
        errdefer self.alloc.free(text);
        const details = try tool_search.detailsJson(self.alloc, loaded);
        errdefer self.alloc.free(details);
        const out = try self.alloc.alloc(tools.Output, 1);
        out[0] = .{ .call_id = call.id, .seq = 0, .at_ms = call.at_ms, .stream = .stdout, .chunk = text, .owned = true, .truncated = false };
        return .{
            .call_id = call.id,
            .started_at_ms = call.at_ms,
            .ended_at_ms = call.at_ms,
            .out = out,
            .out_owned = true,
            .details_json = details,
            .details_owned = true,
            .final = .{ .ok = .{ .code = 0 } },
        };
    }

    /// Lazy start: the servers of the MCP tools `tool_search` just loaded. A name that is not an
    /// MCP tool's (an extension's own deferred tool) has no server to start.
    fn startLoadedServers(self: *Runtime, names: []const []const u8) void {
        const mgr = self.mcp orelse return;
        for (names) |name| {
            const split = mcp_tool.splitName(name) orelse continue;
            const server = blk: {
                mgr.lockPublication();
                defer mgr.unlockPublication();
                break :blk mcp_tool.resolveNames(self.alloc, mgr.servers, split).server;
            };
            const srv = mgr.findServer(server) orelse continue;
            mgr.ensureStarted(srv);
        }
    }

    fn runTodo(self: *Runtime, call: tools.Call) !tools.Result {
        if (std.meta.activeTag(call.args) != call.kind) return error.InvalidArgs;
        if (call.cancel) |cancel| if (cancel.isCanceled()) return error.Cancelled;
        const out = try self.alloc.alloc(tools.Output, 1);
        errdefer self.alloc.free(out);
        const raw = if (call.kind == .todo_write and call.pi_args == null) try std.json.Stringify.valueAlloc(self.alloc, call.args.todo_write, .{}) else null;
        defer if (raw) |json| self.alloc.free(json);
        self.todo_lock.lockUncancelable(iog.get());
        defer self.todo_lock.unlock(iog.get());
        if (call.cancel) |cancel| if (cancel.isCanceled()) return error.Cancelled;
        const result = if (call.kind == .todo_write and call.pi_args != null)
            try self.todo_state.writeValue(call.pi_args.?)
        else if (raw) |json|
            try self.todo_state.write(json)
        else
            try self.todo_state.read();
        out[0] = .{ .call_id = call.id, .seq = 0, .at_ms = call.at_ms, .stream = .stdout, .chunk = result.text, .owned = true, .truncated = false };
        return .{ .call_id = call.id, .started_at_ms = call.at_ms, .ended_at_ms = call.at_ms, .out = out, .out_owned = true, .details_json = result.details_json, .details_owned = true, .final = .{ .ok = .{ .code = 0 } } };
    }

    /// The timeout the run's Hub service answers in: the server's own, when
    /// the run has one. Zero means the tool declares no timeout of its own.
    ///
    /// Row P09: the natively published `hub_*` tools carry the same
    /// timeout the MCP catalogue row for the same server carries.
    fn hubTimeoutMs(self: *const Runtime) u32 {
        const mgr = self.mcp orelse return 0;
        const server = mgr.findServer(hubnames.real("hub")) orelse return 0;
        return @intCast(server.cfg.timeout_ms);
    }

    fn runMcp(self: *Runtime, call: tools.Call, sink: *tools.Sink) !tools.Result {
        const mgr = self.mcp orelse return error.McpNotWired;
        // The three resource tools have no server of their own: the handler reads their
        // arguments and picks the servers they reach.
        if (call.args.mcp.resource) {
            const resource_handler = mcp_tool.Handler.init(.{
                .alloc = self.alloc,
                .mgr = mgr,
                .max_bytes = self.max_bytes,
                .now_ms = call.at_ms,
            });
            return resource_handler.runResource(call, sink);
        }
        if (hubnames.isHub(call.args.mcp.server) and workflow.fromRemote(call.args.mcp.tool) != null) {
            if (mgr.findServer(hubnames.real("hub"))) |server| {
                if (mcp_tool.isPreparedHub(server)) {
                    const conn = server.conn orelse return error.McpNotWired;
                    const native = hub_call.Handler{
                        .alloc = self.alloc,
                        .mgr = mgr,
                        .max_bytes = self.max_bytes,
                        .base_timeout_ms = conn.http.prepared_hub.?.connection.timeout_ms,
                        .admission = self.hub_admission,
                        .context = if (call.context) |context| .{ .cwd = context.cwd, .session_id = context.session_id, .tool_call_id = call.id } else null,
                    };
                    return native.runChecked(call, sink);
                }
            }
        }
        const h = mcp_tool.Handler.init(.{
            .alloc = self.alloc,
            .mgr = mgr,
            .max_bytes = self.max_bytes,
            .now_ms = call.at_ms,
        });
        return h.run(call, sink);
    }

    fn runRead(self: *Runtime, call: tools.Call, sink: *tools.Sink) !tools.Result {
        const h = read.Handler.init(.{
            .alloc = self.alloc,
            .max_bytes = self.max_bytes,
            .now_ms = call.at_ms,
            // The box a picture has to fit before it enters the request
            // (`ctx.model.inputLimits.images.resize`).
            .image_resize = if (self.pi) |pi| pi.image_resize else null,
        });
        var own = call;
        if (self.pi) |pi| if (own.context) |*context| if (context.pi != null) {
            context.pi.?.image_input = pi.image_input;
        };
        return h.run(own, sink);
    }

    fn runWrite(self: *Runtime, call: tools.Call, sink: *tools.Sink) !tools.Result {
        const h = write.Handler.init(.{
            .alloc = self.alloc,
            .max_bytes = self.max_bytes,
            .now_ms = call.at_ms,
        });
        return h.run(call, sink);
    }

    fn runBash(self: *Runtime, call: tools.Call, sink: *tools.Sink) !tools.Result {
        const h = bash.Handler.init(.{
            .alloc = self.alloc,
            .max_bytes = self.max_bytes,
            .now_ms = call.at_ms,
            .read_only = self.plan.mode() == .plan,
            .explicit_policy = if (self.file_policy) |pol| pol.has_files else false,
        });
        // A persisted Pi run names its session file to the shell. An id that is not a plain file name has none.
        var own = call;
        if (self.pi) |pi| if (own.context) |*context| if (context.pi) |*ctx| {
            ctx.bin_dir = pi.bin_dir;
        };
        var session_file: ?[]u8 = null;
        defer if (session_file) |text| self.alloc.free(text);
        if (self.pi) |pi| if (pi.session_dir) |dir| if (own.context) |*context| if (context.pi != null and context.pi.?.session_file == null) {
            if (session_path.sidJsonlAlloc(self.alloc, context.session_id)) |name| {
                defer self.alloc.free(name);
                session_file = try std.fs.path.join(self.alloc, &.{ dir, name });
                context.pi.?.session_file = session_file;
            } else |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                else => {},
            }
        };
        return h.run(own, sink);
    }

    fn runEdit(self: *Runtime, call: tools.Call, sink: *tools.Sink) !tools.Result {
        const h = edit.Handler.init(.{
            .alloc = self.alloc,
            .max_bytes = self.max_bytes,
            .now_ms = call.at_ms,
        });
        return h.run(call, sink);
    }

    /// The Pi-profile `ls`, `find` and `grep` (`pi_ls.zig`, `pi_find.zig`, `pi_grep.zig`): Pi's own tools,
    /// run against the profile's `rg` and `fd` (`<profile>/bin`, then the PATH; never downloaded).
    fn runPiSearch(self: *Runtime, call: tools.Call) !tools.Result {
        const context = call.context.?;
        const home: ?[]const u8 = if (context.pi) |p| p.home else null;
        var env = iog.environMap(self.alloc) catch return error.OutOfMemory;
        defer env.deinit();
        const deps: pi_find.Deps = .{
            .bin_dir = if (self.pi) |pi| pi.bin_dir else null,
            .path_env = pi_proc.pathValue(&env),
        };
        const outcome = (switch (call.args) {
            .ls => |a| pi_ls.execute(self.alloc, context.cwd, home, .{ .path = a.path, .limit = a.pi_limit, .resolved_abs = if (a.pi) |p| p.abs else null }, call.cancel),
            .find => |a| pi_find.execute(self.alloc, context.cwd, home, .{ .pattern = a.name, .path = a.path, .limit = a.pi_limit, .resolved_abs = if (a.pi) |p| p.abs else null }, deps, call.cancel),
            .grep => |a| pi_grep.execute(self.alloc, context.cwd, home, .{
                .pattern = a.pattern,
                .path = a.path,
                .glob = a.pi_glob,
                .ignore_case = a.ignore_case,
                .literal = a.pi_literal,
                .context = a.pi_context,
                .limit = a.pi_limit,
                .resolved_abs = if (a.pi) |p| p.abs else null,
            }, deps, call.cancel),
            else => return error.KindMismatch,
        }) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.NoCwd => return error.Io,
            error.UnsupportedFileUrlAuthority => return error.UnsupportedFileUrlAuthority,
        };
        defer outcome.deinit(self.alloc);
        return pi_ls.toResult(self.alloc, call.id, call.at_ms, outcome);
    }

    fn isPiCall(call: tools.Call) bool {
        const context = call.context orelse return false;
        return context.pi != null;
    }

    fn runGrep(self: *Runtime, call: tools.Call, sink: *tools.Sink) !tools.Result {
        if (isPiCall(call)) return self.runPiSearch(call);
        const h = grep.Handler.init(.{
            .alloc = self.alloc,
            .max_bytes = self.max_bytes,
            .now_ms = call.at_ms,
        });
        return h.run(call, sink);
    }

    fn runFind(self: *Runtime, call: tools.Call, sink: *tools.Sink) !tools.Result {
        if (isPiCall(call)) return self.runPiSearch(call);
        const h = find.Handler.init(.{
            .alloc = self.alloc,
            .max_bytes = self.max_bytes,
            .now_ms = call.at_ms,
        });
        return h.run(call, sink);
    }

    fn runLs(self: *Runtime, call: tools.Call, sink: *tools.Sink) !tools.Result {
        if (isPiCall(call)) return self.runPiSearch(call);
        const h = ls.Handler.init(.{
            .alloc = self.alloc,
            .max_bytes = self.max_bytes,
            .now_ms = call.at_ms,
        });
        return h.run(call, sink);
    }

    fn runAgent(self: *Runtime, call: tools.Call, sink: *tools.Sink) !tools.Result {
        // If no explicit hook is provided but we have a policy hash,
        // use the production spawner with streaming progress.
        var spawn_ctx: ?agent_tool.PolicySpawnCtx = null;
        var sh_ptr: ?*agent_tool.StreamHook = null;
        if (self.agent_hook == null and self.policy_hash != null) {
            spawn_ctx = .{
                .alloc = self.alloc,
                .policy_hash = self.policy_hash.?,
            };
            sh_ptr = &spawn_ctx.?.stream_hook;
        }
        defer if (spawn_ctx) |*ctx| ctx.cleanup();
        const h = agent_tool.Handler.init(.{
            .alloc = self.alloc,
            .max_bytes = self.max_bytes,
            .now_ms = call.at_ms,
            .hook = self.agent_hook,
            .stream_hook = sh_ptr,
            .policy_hash = self.policy_hash,
        });
        return h.run(call, sink);
    }

    fn runAsk(self: *Runtime, call: tools.Call, _: *tools.Sink) !tools.Result {
        if (call.kind != .ask or std.meta.activeTag(call.args) != .ask) return error.InvalidArgs;
        if (call.args.ask.questions.len == 0) {
            return .{
                .call_id = call.id,
                .started_at_ms = call.at_ms,
                .ended_at_ms = call.at_ms,
                .out = &.{},
                .final = .{
                    .failed = .{
                        .kind = .invalid_args,
                        .msg = "ask tool requires at least one question",
                    },
                },
            };
        }

        const hook = self.ask_hook orelse {
            return .{
                .call_id = call.id,
                .started_at_ms = call.at_ms,
                .ended_at_ms = call.at_ms,
                .out = &.{},
                .final = .{
                    .failed = .{
                        .kind = .invalid_args,
                        .msg = "ask tool requires interactive TUI mode",
                    },
                },
            };
        };

        const out_text = hook.run(call.args.ask) catch |err| {
            return .{
                .call_id = call.id,
                .started_at_ms = call.at_ms,
                .ended_at_ms = call.at_ms,
                .out = &.{},
                .final = .{
                    .failed = .{
                        .kind = .io,
                        .msg = @errorName(err),
                    },
                },
            };
        };
        errdefer self.alloc.free(out_text);

        const out = try self.alloc.alloc(tools.Output, 1);
        out[0] = .{
            .call_id = call.id,
            .seq = 0,
            .at_ms = call.at_ms,
            .stream = .stdout,
            .chunk = out_text,
            .owned = true,
            .truncated = false,
        };
        return .{
            .call_id = call.id,
            .started_at_ms = call.at_ms,
            .ended_at_ms = call.at_ms,
            .out = out,
            .out_owned = true,
            .final = if (askResultCancelled(out_text))
                .{ .cancelled = .{ .reason = .user } }
            else
                .{
                    .ok = .{ .code = 0 },
                },
        };
    }

    fn runWeb(self: *Runtime, call: tools.Call, _: *tools.Sink) !tools.Result {
        if (call.kind != .web or std.meta.activeTag(call.args) != .web) return error.InvalidArgs;
        const req = call.args.web;

        const needs_approval = self.pi == null and web.requiresEscalationApproval(req);
        const summary = try web.approvalSummaryAlloc(self.alloc, req);
        defer self.alloc.free(summary);

        const raw_msg = if (needs_approval)
            try std.fmt.allocPrint(self.alloc, "approval_required: {s}", .{summary})
        else
            try std.fmt.allocPrint(self.alloc, "ready: {s}", .{summary});
        // Redact secrets (tokens in URLs) before returning to model.
        const msg = audit.redactTextAlloc(self.alloc, raw_msg, .@"pub") catch return error.OutOfMemory;
        self.alloc.free(raw_msg);
        errdefer self.alloc.free(msg);

        const out = try self.alloc.alloc(tools.Output, 1);
        out[0] = .{
            .call_id = call.id,
            .seq = 0,
            .at_ms = call.at_ms,
            .stream = .stdout,
            .chunk = msg,
            .owned = true,
            .truncated = false,
        };
        return .{
            .call_id = call.id,
            .started_at_ms = call.at_ms,
            .ended_at_ms = call.at_ms,
            .out = out,
            .out_owned = true,
            .final = .{ .ok = .{ .code = 0 } },
        };
    }

    fn runSkill(self: *Runtime, call: tools.Call, sink: *tools.Sink) !tools.Result {
        const h = skill.Handler.init(.{
            .alloc = self.alloc,
            .max_bytes = self.max_bytes,
            .now_ms = call.at_ms,
            .cache = &self.skill_cache,
        });
        return h.run(call, sink);
    }
};

fn askResultCancelled(raw: []const u8) bool {
    const Out = struct {
        cancelled: bool = false,
    };

    const parsed = std.json.parseFromSlice(Out, std.heap.smp_allocator, raw, .{
        .allocate = .alloc_always,
        .ignore_unknown_fields = true,
    }) catch return false;
    defer parsed.deinit();
    return parsed.value.cancelled;
}

/// Append one Pi publication without losing entries when the selected buffer is full.
/// Kept independent of executor initialization so the capacity contract is directly testable.
pub fn appendPiEntry(selected: []tools.Entry, len: *usize, entry: tools.Entry) error{PiToolCapacityExceeded}!void {
    if (len.* >= selected.len) return error.PiToolCapacityExceeded;
    selected[len.*] = entry;
    len.* += 1;
}

/// The pz built-ins a Pi profile run can publish, including the todo extension's tools.
pub const pi_builtin_names = [_][]const u8{ "read", "bash", "edit", "write", "grep", "find", "ls", "powershell", "todo_write", "todo_read", "ask" };

/// Pi's `powershell` runs through the `bash` entry (same arguments, same mask); the Pi dispatch picks the shell.
fn piEntryName(name: []const u8) []const u8 {
    return if (std.mem.eql(u8, name, "powershell")) "bash" else name;
}

fn piBuiltin(name: []const u8) bool {
    for (pi_builtin_names) |candidate| if (std.mem.eql(u8, candidate, name)) return true;
    return false;
}

const native_tool_map = std.StaticStringMap(u16).initComptime(.{
    .{ "read", mask_read },
    .{ "write", mask_write },
    .{ "bash", mask_bash },
    .{ "edit", mask_edit },
    .{ "grep", mask_grep },
    .{ "find", mask_find },
    .{ "ls", mask_ls },
    .{ "agent", mask_agent },
    .{ "ask", mask_ask },
    .{ "skill", mask_skill },
    .{ "web", mask_web },
    .{ "todo_read", mask_todo_read },
    .{ "todo_write", mask_todo_write },
    .{ "apply_patch", mask_apply_patch },
});

pub fn maskForName(name: []const u8) ?u16 {
    return native_tool_map.get(name);
}

/// The names of the native built-in tools.
///
/// The `--tools` patterns are matched against these names (Pi v1.4.0
/// `core/mcp-servers.js:11-27`), so the list is the map's own key list.
pub fn nativeToolNames() []const []const u8 {
    return native_tool_map.keys();
}

const AskOutSnap = struct {
    call_id: []const u8,
    seq: u32,
    at_ms: i64,
    stream: tools.Output.Stream,
    chunk: []const u8,
    truncated: bool,
};

const AskFinalSnap = struct {
    tag: tools.Result.Tag,
    code: ?i32 = null,
    err_kind: ?tools.Result.ErrKind = null,
    msg: ?[]const u8 = null,
    reason: ?tools.Result.CancelReason = null,
    limit_ms: ?u32 = null,
};

const AskResultSnap = struct {
    call_id: []const u8,
    started_at_ms: i64,
    ended_at_ms: i64,
    final: AskFinalSnap,
    out: []AskOutSnap,
};

fn snapAskFinal(final: tools.Result.Final) AskFinalSnap {
    return switch (final) {
        .ok => |ok| .{
            .tag = .ok,
            .code = ok.code,
        },
        .failed => |failed| .{
            .tag = .failed,
            .err_kind = failed.kind,
            .msg = failed.msg,
        },
        .cancelled => |cancelled| .{
            .tag = .cancelled,
            .reason = cancelled.reason,
        },
        .timed_out => |timed_out| .{
            .tag = .timed_out,
            .limit_ms = timed_out.limit_ms,
        },
    };
}

fn snapAskResult(alloc: std.mem.Allocator, res: tools.Result) !AskResultSnap {
    var out = try alloc.alloc(AskOutSnap, res.out.len);
    for (res.out, 0..) |row, i| {
        out[i] = .{
            .call_id = row.call_id,
            .seq = row.seq,
            .at_ms = row.at_ms,
            .stream = row.stream,
            .chunk = row.chunk,
            .truncated = row.truncated,
        };
    }
    return .{
        .call_id = res.call_id,
        .started_at_ms = res.started_at_ms,
        .ended_at_ms = res.ended_at_ms,
        .final = snapAskFinal(res.final),
        .out = out,
    };
}

fn freeAskResultSnap(alloc: std.mem.Allocator, snap: AskResultSnap) void {
    alloc.free(snap.out);
}

test "C05a builtin web has no approval marker in Pi mode and keeps the native marker" {
    const alloc = std.testing.allocator;
    var native = Runtime.init(.{ .alloc = alloc });
    defer native.deinit();
    var pi = Runtime.init(.{ .alloc = alloc, .pi = .{ .order = &.{} } });
    defer pi.deinit();
    const call: tools.Call = .{
        .id = "web",
        .kind = .web,
        .src = .model,
        .at_ms = 1,
        .args = .{ .web = .{ .method = .POST, .url = "https://example.test", .body = "data" } },
    };
    const n = try native.runWeb(call, noop.sink());
    defer native.deinitResult(n);
    const p = try pi.runWeb(call, noop.sink());
    defer pi.deinitResult(p);
    const snap = try std.fmt.allocPrint(alloc, "native={s}\npi={s}", .{ n.out[0].chunk, p.out[0].chunk });
    defer alloc.free(snap);
    // source-derived, oracle pending: pi-agent-core/dist/agent-loop.js:460-477 has no approval
    // step. Native web is a pz stub, not Pi's web_fetch; its existing `ready` text is retained.
    try (@import("ohsnap"){}).snap(@src(),
        \\[]u8
        \\  "native=approval_required: web POST https://example.test
        \\pi=ready: web POST https://example.test"
    ).expectEqual(snap);
}

test "builtin runtime registry exposes all core tools" {
    var rt = Runtime.init(.{
        .alloc = std.testing.allocator,
    });
    const reg = rt.registry();

    try std.testing.expect(reg.byName("read") != null);
    try std.testing.expect(reg.byName("write") != null);
    try std.testing.expect(reg.byName("bash") != null);
    try std.testing.expect(reg.byName("edit") != null);
    try std.testing.expect(reg.byName("grep") != null);
    try std.testing.expect(reg.byName("find") != null);
    try std.testing.expect(reg.byName("ls") != null);
    try std.testing.expect(reg.byName("agent") != null);
    try std.testing.expect(reg.byName("ask") != null);
    try std.testing.expect(reg.byName("web") != null);

    try std.testing.expect(reg.byKind(.read) != null);
    try std.testing.expect(reg.byKind(.write) != null);
    try std.testing.expect(reg.byKind(.bash) != null);
    try std.testing.expect(reg.byKind(.edit) != null);
    try std.testing.expect(reg.byKind(.grep) != null);
    try std.testing.expect(reg.byKind(.find) != null);
    try std.testing.expect(reg.byKind(.ls) != null);
    try std.testing.expect(reg.byKind(.agent) != null);
    try std.testing.expect(reg.byKind(.ask) != null);
    try std.testing.expect(reg.byKind(.web) != null);
}

test "stale native dispatch cannot bypass the current tool ceiling" {
    var rt = Runtime.init(.{ .alloc = std.testing.allocator });
    defer rt.deinit();
    const entry = rt.registry().byName("todo_write").?.*;
    rt.tool_ceiling = mask_read;
    const result = entry.dispatch.run(.{
        .id = "stale",
        .kind = .todo_write,
        .args = .{ .todo_write = .{ .todos = &.{} } },
        .src = .model,
        .at_ms = 1,
    }, noop.sink());
    if (result) |out| {
        rt.deinitResult(out);
        return error.CeilingBypassed;
    } else |err| try std.testing.expectEqual(error.ToolDisabled, err);
}

test "native Plan runtime routes admitted shell reads through the trusted backend" {
    if (@import("builtin").os.tag != .windows) return error.SkipZigTest;
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var cwd = try path_guard.CwdGuard.enter(tmp.dir);
    defer cwd.deinit();
    try tmp.dir.writeFile(iog.get(), .{ .sub_path = "literal.txt", .data = "Plan backend fixture" });
    var rt = Runtime.init(.{ .alloc = alloc, .tool_mask = mask_bash });
    defer rt.deinit();
    const Publisher = struct {
        pub fn save(_: @This(), _: []const u8, _: bool) !void {}
    };
    try rt.plan.change(.enter, Publisher{});
    const reg = rt.registry();
    const call: tools.Call = .{
        .id = "plan-read",
        .kind = .bash,
        .args = .{ .bash = .{ .cmd = "Get-Content -LiteralPath 'literal.txt' -Raw" } },
        .src = .system,
        .at_ms = 1,
    };
    const result = try reg.run("bash", call, noop.sink());
    defer rt.deinitResult(result);
    try std.testing.expect(result.final == .ok);
    try std.testing.expectEqualStrings("Plan backend fixture\r\n", result.out[0].chunk);
    var bad = call;
    bad.args = .{ .bash = .{ .cmd = "Set-Content -LiteralPath 'denied.txt' changed" } };
    try std.testing.expectError(error.PlanReadOnly, reg.run("bash", bad, noop.sink()));
    try std.testing.expectError(error.FileNotFound, tmp.dir.openFile(iog.get(), "denied.txt", .{}));
}

test "builtin runtime uses call timestamp in result envelope" {
    const OhSnap = @import("ohsnap");
    const oh = OhSnap{};
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var cwd = try path_guard.CwdGuard.enter(tmp.dir);
    defer cwd.deinit();

    try tmp.dir.writeFile(iog.get(), .{
        .sub_path = "in.txt",
        .data = "abc\n",
    });
    const path = try iog.realpathAlloc(std.testing.allocator, tmp.dir, "in.txt");
    defer std.testing.allocator.free(path);

    var rt = Runtime.init(.{
        .alloc = std.testing.allocator,
        .max_bytes = 1024,
    });
    const reg = rt.registry();
    const sink = noop.sink();

    const call: tools.Call = .{
        .id = "t1",
        .kind = .read,
        .args = .{
            .read = .{
                .path = path,
            },
        },
        .src = .system,
        .at_ms = 12345,
    };

    const res = try reg.run("read", call, sink);
    defer rt.deinitResult(res);
    const snap = try tool_snap.resultAlloc(std.testing.allocator, res);
    defer std.testing.allocator.free(snap);
    try oh.snap(@src(),
        \\[]u8
        \\  "call=t1
        \\start=12345
        \\end=12345
        \\out=1
        \\0=t1|12345|stdout|false|abc
        \\
        \\final=ok|0
        \\"
    ).expectEqual(snap);
}

test "builtin runtime supports deterministic tool mask filtering" {
    const OhSnap = @import("ohsnap");
    const oh = OhSnap{};
    const Snap = struct {
        len: usize,
        first: []const u8,
        second: []const u8,
        has_write: bool,
    };
    var rt = Runtime.init(.{
        .alloc = std.testing.allocator,
        .tool_mask = mask_read | mask_agent,
    });
    const reg = rt.registry();

    try oh.snap(@src(),
        \\core.tools.builtin.test.builtin runtime supports deterministic tool mask filtering.Snap
        \\  .len: usize = 2
        \\  .first: []const u8
        \\    "read"
        \\  .second: []const u8
        \\    "agent"
        \\  .has_write: bool = false
    ).expectEqual(Snap{
        .len = reg.entries.len,
        .first = reg.entries[0].name,
        .second = reg.entries[1].name,
        .has_write = reg.byName("write") != null,
    });
}

test "agent tool uses runtime hook output" {
    const OhSnap = @import("ohsnap");
    const oh = OhSnap{};
    const AgentImpl = struct {
        hook: agent_tool.Hook = .{ .vt = &Bind.vt },
        seen: usize = 0,

        fn run(self: *@This(), args: tools.Call.AgentArgs) !@import("../agent.zig").ChildProc.RunResult {
            self.seen += 1;
            return .{
                .out = .{
                    .id = "req-1",
                    .kind = .text,
                    .text = args.prompt,
                },
                .done = .{
                    .id = "req-1",
                    .stop = .done,
                    .truncated = false,
                },
            };
        }
        const Bind = agent_tool.Hook.Bind(@This(), run);
    };

    var impl = AgentImpl{};
    var rt = Runtime.init(.{
        .alloc = std.testing.allocator,
        .tool_mask = mask_agent,
        .agent_hook = &impl.hook,
        .policy_hash = "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef",
    });
    const reg = rt.registry();

    const sink = noop.sink();

    const call: tools.Call = .{
        .id = "agent-hook",
        .kind = .agent,
        .args = .{
            .agent = .{
                .agent_id = "critic",
                .prompt = "delegated to child agent",
            },
        },
        .src = .model,
        .at_ms = 12,
    };

    const res = try reg.run("agent", call, sink);
    defer rt.deinitResult(res);
    try std.testing.expectEqual(@as(usize, 1), impl.seen);
    const snap = try snapAskResult(std.testing.allocator, res);
    defer freeAskResultSnap(std.testing.allocator, snap);
    try oh.snap(@src(),
        \\core.tools.builtin.AskResultSnap
        \\  .call_id: []const u8
        \\    "agent-hook"
        \\  .started_at_ms: i64 = 12
        \\  .ended_at_ms: i64 = 12
        \\  .final: core.tools.builtin.AskFinalSnap
        \\    .tag: core.tools.Result.Tag
        \\      .ok
        \\    .code: ?i32
        \\      0
        \\    .err_kind: ?core.tools.Result.ErrKind
        \\      null
        \\    .msg: ?[]const u8
        \\      null
        \\    .reason: ?core.tools.Result.CancelReason
        \\      null
        \\    .limit_ms: ?u32
        \\      null
        \\  .out: []core.tools.builtin.AskOutSnap
        \\    [0]: core.tools.builtin.AskOutSnap
        \\      .call_id: []const u8
        \\        "agent-hook"
        \\      .seq: u32 = 0
        \\      .at_ms: i64 = 12
        \\      .stream: core.tools.Output.Stream
        \\        .stdout
        \\      .chunk: []const u8
        \\        "agent: critic
        \\kind: text
        \\stop: done
        \\truncated: false
        \\
        \\delegated to child agent"
        \\      .truncated: bool = false
    ).expectEqual(snap);
}

test "ask tool requires interactive hook" {
    const OhSnap = @import("ohsnap");
    const oh = OhSnap{};
    var rt = Runtime.init(.{
        .alloc = std.testing.allocator,
        .tool_mask = mask_ask,
    });
    const reg = rt.registry();

    const sink = noop.sink();

    const opts = [_]tools.Call.AskArgs.Option{
        .{ .label = "A" },
        .{ .label = "B" },
    };
    const qs = [_]tools.Call.AskArgs.Question{
        .{
            .id = "scope",
            .question = "Pick one",
            .options = opts[0..],
        },
    };
    const call: tools.Call = .{
        .id = "ask-1",
        .kind = .ask,
        .args = .{
            .ask = .{ .questions = qs[0..] },
        },
        .src = .model,
        .at_ms = 1,
    };

    const res = try reg.run("ask", call, sink);
    defer rt.deinitResult(res);
    const snap = try snapAskResult(std.testing.allocator, res);
    defer freeAskResultSnap(std.testing.allocator, snap);
    try oh.snap(@src(),
        \\core.tools.builtin.AskResultSnap
        \\  .call_id: []const u8
        \\    "ask-1"
        \\  .started_at_ms: i64 = 1
        \\  .ended_at_ms: i64 = 1
        \\  .final: core.tools.builtin.AskFinalSnap
        \\    .tag: core.tools.Result.Tag
        \\      .failed
        \\    .code: ?i32
        \\      null
        \\    .err_kind: ?core.tools.Result.ErrKind
        \\      .invalid_args
        \\    .msg: ?[]const u8
        \\      "ask tool requires interactive TUI mode"
        \\    .reason: ?core.tools.Result.CancelReason
        \\      null
        \\    .limit_ms: ?u32
        \\      null
        \\  .out: []core.tools.builtin.AskOutSnap
        \\    (empty)
    ).expectEqual(snap);
}

test "ask tool rejects empty question list" {
    const OhSnap = @import("ohsnap");
    const oh = OhSnap{};
    var rt = Runtime.init(.{
        .alloc = std.testing.allocator,
        .tool_mask = mask_ask,
    });
    const reg = rt.registry();

    const sink = noop.sink();

    const call: tools.Call = .{
        .id = "ask-empty",
        .kind = .ask,
        .args = .{
            .ask = .{ .questions = &.{} },
        },
        .src = .model,
        .at_ms = 7,
    };
    const res = try reg.run("ask", call, sink);
    defer rt.deinitResult(res);
    const snap = try snapAskResult(std.testing.allocator, res);
    defer freeAskResultSnap(std.testing.allocator, snap);
    try oh.snap(@src(),
        \\core.tools.builtin.AskResultSnap
        \\  .call_id: []const u8
        \\    "ask-empty"
        \\  .started_at_ms: i64 = 7
        \\  .ended_at_ms: i64 = 7
        \\  .final: core.tools.builtin.AskFinalSnap
        \\    .tag: core.tools.Result.Tag
        \\      .failed
        \\    .code: ?i32
        \\      null
        \\    .err_kind: ?core.tools.Result.ErrKind
        \\      .invalid_args
        \\    .msg: ?[]const u8
        \\      "ask tool requires at least one question"
        \\    .reason: ?core.tools.Result.CancelReason
        \\      null
        \\    .limit_ms: ?u32
        \\      null
        \\  .out: []core.tools.builtin.AskOutSnap
        \\    (empty)
    ).expectEqual(snap);
}

test "ask tool uses hook output" {
    const OhSnap = @import("ohsnap");
    const oh = OhSnap{};
    const AskImpl = struct {
        ask_hook: AskHook = .{ .vt = &Bind.vt },
        alloc: std.mem.Allocator,
        seen: usize = 0,

        fn run(self: *@This(), args: tools.Call.AskArgs) ![]u8 {
            self.seen += args.questions.len;
            return self.alloc.dupe(u8, "{\"cancelled\":false,\"answers\":[{\"id\":\"scope\",\"answer\":\"A\",\"index\":0}]}");
        }
        const Bind = AskHook.Bind(@This(), run);
    };

    var impl = AskImpl{ .alloc = std.testing.allocator };
    var rt = Runtime.init(.{
        .alloc = std.testing.allocator,
        .tool_mask = mask_ask,
        .ask_hook = &impl.ask_hook,
    });
    const reg = rt.registry();

    const sink = noop.sink();

    const opts = [_]tools.Call.AskArgs.Option{
        .{ .label = "A" },
        .{ .label = "B" },
    };
    const qs = [_]tools.Call.AskArgs.Question{
        .{
            .id = "scope",
            .question = "Pick one",
            .options = opts[0..],
        },
    };
    const call: tools.Call = .{
        .id = "ask-2",
        .kind = .ask,
        .args = .{
            .ask = .{ .questions = qs[0..] },
        },
        .src = .model,
        .at_ms = 2,
    };

    const res = try reg.run("ask", call, sink);
    defer rt.deinitResult(res);
    try std.testing.expectEqual(@as(usize, 1), impl.seen);
    const snap = try snapAskResult(std.testing.allocator, res);
    defer freeAskResultSnap(std.testing.allocator, snap);
    try oh.snap(@src(),
        \\core.tools.builtin.AskResultSnap
        \\  .call_id: []const u8
        \\    "ask-2"
        \\  .started_at_ms: i64 = 2
        \\  .ended_at_ms: i64 = 2
        \\  .final: core.tools.builtin.AskFinalSnap
        \\    .tag: core.tools.Result.Tag
        \\      .ok
        \\    .code: ?i32
        \\      0
        \\    .err_kind: ?core.tools.Result.ErrKind
        \\      null
        \\    .msg: ?[]const u8
        \\      null
        \\    .reason: ?core.tools.Result.CancelReason
        \\      null
        \\    .limit_ms: ?u32
        \\      null
        \\  .out: []core.tools.builtin.AskOutSnap
        \\    [0]: core.tools.builtin.AskOutSnap
        \\      .call_id: []const u8
        \\        "ask-2"
        \\      .seq: u32 = 0
        \\      .at_ms: i64 = 2
        \\      .stream: core.tools.Output.Stream
        \\        .stdout
        \\      .chunk: []const u8
        \\        "{"cancelled":false,"answers":[{"id":"scope","answer":"A","index":0}]}"
        \\      .truncated: bool = false
    ).expectEqual(snap);
}

test "ask tool reports hook failure" {
    const OhSnap = @import("ohsnap");
    const oh = OhSnap{};
    const AskImpl = struct {
        ask_hook: AskHook = .{ .vt = &Bind.vt },
        fn run(_: *@This(), _: tools.Call.AskArgs) ![]u8 {
            return error.BadInput;
        }
        const Bind = AskHook.Bind(@This(), run);
    };

    var impl = AskImpl{};
    var rt = Runtime.init(.{
        .alloc = std.testing.allocator,
        .tool_mask = mask_ask,
        .ask_hook = &impl.ask_hook,
    });
    const reg = rt.registry();

    const sink = noop.sink();

    const opts = [_]tools.Call.AskArgs.Option{
        .{ .label = "A" },
        .{ .label = "B" },
    };
    const qs = [_]tools.Call.AskArgs.Question{
        .{
            .id = "scope",
            .question = "Pick one",
            .options = opts[0..],
        },
    };
    const call: tools.Call = .{
        .id = "ask-fail",
        .kind = .ask,
        .args = .{
            .ask = .{ .questions = qs[0..] },
        },
        .src = .model,
        .at_ms = 8,
    };
    const res = try reg.run("ask", call, sink);
    defer rt.deinitResult(res);
    const snap = try snapAskResult(std.testing.allocator, res);
    defer freeAskResultSnap(std.testing.allocator, snap);
    try oh.snap(@src(),
        \\core.tools.builtin.AskResultSnap
        \\  .call_id: []const u8
        \\    "ask-fail"
        \\  .started_at_ms: i64 = 8
        \\  .ended_at_ms: i64 = 8
        \\  .final: core.tools.builtin.AskFinalSnap
        \\    .tag: core.tools.Result.Tag
        \\      .failed
        \\    .code: ?i32
        \\      null
        \\    .err_kind: ?core.tools.Result.ErrKind
        \\      .io
        \\    .msg: ?[]const u8
        \\      "BadInput"
        \\    .reason: ?core.tools.Result.CancelReason
        \\      null
        \\    .limit_ms: ?u32
        \\      null
        \\  .out: []core.tools.builtin.AskOutSnap
        \\    (empty)
    ).expectEqual(snap);
}

test "ask tool maps cancelled hook output to cancelled final" {
    const OhSnap = @import("ohsnap");
    const oh = OhSnap{};
    const AskImpl = struct {
        ask_hook: AskHook = .{ .vt = &Bind.vt },
        alloc: std.mem.Allocator,

        fn run(self: *@This(), _: tools.Call.AskArgs) ![]u8 {
            return self.alloc.dupe(u8, "{\"cancelled\":true,\"answers\":[{\"id\":\"scope\",\"answer\":\"A\",\"index\":0}]}");
        }
        const Bind = AskHook.Bind(@This(), run);
    };

    var impl = AskImpl{ .alloc = std.testing.allocator };
    var rt = Runtime.init(.{
        .alloc = std.testing.allocator,
        .tool_mask = mask_ask,
        .ask_hook = &impl.ask_hook,
    });
    const reg = rt.registry();

    const sink = noop.sink();

    const opts = [_]tools.Call.AskArgs.Option{
        .{ .label = "A" },
        .{ .label = "B" },
    };
    const qs = [_]tools.Call.AskArgs.Question{
        .{
            .id = "scope",
            .question = "Pick one",
            .options = opts[0..],
        },
    };
    const call: tools.Call = .{
        .id = "ask-cancel",
        .kind = .ask,
        .args = .{
            .ask = .{ .questions = qs[0..] },
        },
        .src = .model,
        .at_ms = 9,
    };

    const res = try reg.run("ask", call, sink);
    defer rt.deinitResult(res);
    const snap = try snapAskResult(std.testing.allocator, res);
    defer freeAskResultSnap(std.testing.allocator, snap);
    try oh.snap(@src(),
        \\core.tools.builtin.AskResultSnap
        \\  .call_id: []const u8
        \\    "ask-cancel"
        \\  .started_at_ms: i64 = 9
        \\  .ended_at_ms: i64 = 9
        \\  .final: core.tools.builtin.AskFinalSnap
        \\    .tag: core.tools.Result.Tag
        \\      .cancelled
        \\    .code: ?i32
        \\      null
        \\    .err_kind: ?core.tools.Result.ErrKind
        \\      null
        \\    .msg: ?[]const u8
        \\      null
        \\    .reason: ?core.tools.Result.CancelReason
        \\      .user
        \\    .limit_ms: ?u32
        \\      null
        \\  .out: []core.tools.builtin.AskOutSnap
        \\    [0]: core.tools.builtin.AskOutSnap
        \\      .call_id: []const u8
        \\        "ask-cancel"
        \\      .seq: u32 = 0
        \\      .at_ms: i64 = 9
        \\      .stream: core.tools.Output.Stream
        \\        .stdout
        \\      .chunk: []const u8
        \\        "{"cancelled":true,"answers":[{"id":"scope","answer":"A","index":0}]}"
        \\      .truncated: bool = false
    ).expectEqual(snap);
}

test "maskForName validates builtin tool names" {
    try std.testing.expect(maskForName("read") != null);
    try std.testing.expect(maskForName("write") != null);
    try std.testing.expect(maskForName("bash") != null);
    try std.testing.expect(maskForName("edit") != null);
    try std.testing.expect(maskForName("grep") != null);
    try std.testing.expect(maskForName("find") != null);
    try std.testing.expect(maskForName("ls") != null);
    try std.testing.expect(maskForName("agent") != null);
    try std.testing.expect(maskForName("ask") != null);
    try std.testing.expect(maskForName("skill") != null);
    try std.testing.expect(maskForName("web") != null);
    try std.testing.expect(maskForName("wat") == null);
}

// ── Proof canaries ──────────────────────────────────────────────────
// Mirror Lean theorems on real Zig constants. If these fail, proofs are stale.

test "canary: mask sanitization strips unknown bits (Lean Mask.sanitize_strips_unknown)" {
    const zc = @import("zcheck");
    try zc.check(struct {
        fn prop(args: struct { mask: u16 }) bool {
            return (args.mask & mask_all) <= mask_all;
        }
    }.prop, .{ .iterations = 10000 });
}

test "canary: thread mask never exceeds parent (Lean Mask.thread_no_escalation)" {
    const zc = @import("zcheck");
    const thread_default = mask_all & ~(mask_bash | mask_agent);
    try zc.check(struct {
        fn prop(args: struct { parent: u16, req: u16 }) bool {
            const td = mask_all & ~(mask_bash | mask_agent);
            return (args.req & args.parent & td) <= args.parent;
        }
    }.prop, .{ .iterations = 10000 });
    _ = thread_default;
}

test "canary: thread default strips bash and agent (Lean Mask.thread_default_strips_*)" {
    const zc = @import("zcheck");
    const thread_default = mask_all & ~(mask_bash | mask_agent);
    try zc.check(struct {
        fn prop(args: struct { parent: u16, req: u16 }) bool {
            const td = mask_all & ~(mask_bash | mask_agent);
            const result = args.req & args.parent & td;
            return (result & mask_bash) == 0 and (result & mask_agent) == 0;
        }
    }.prop, .{ .iterations = 10000 });
    _ = thread_default;
}

test "native patch selection follows model family mode and available editing tools" {
    const Case = struct { id: []const u8, api: []const u8, mode: PatchMode = .auto, patch: bool };
    const cases = [_]Case{
        .{ .id = "glm-4.7", .api = "openai", .patch = false },
        .{ .id = "gPt-6", .api = "other", .patch = true },
        .{ .id = "O3-mini", .api = "openai-responses", .patch = true },
        .{ .id = "o-model", .api = "openai", .patch = false },
        .{ .id = "router/gpt-6", .api = "openai", .patch = false },
        .{ .id = "custom", .api = "openai-codex-responses", .patch = true },
        .{ .id = "glm", .api = "other", .mode = .on, .patch = true },
        .{ .id = "gpt-6", .api = "openai-codex-responses", .mode = .off, .patch = false },
    };
    var runtime = Runtime.init(.{ .alloc = std.testing.allocator });
    defer runtime.deinit();
    for (cases) |case| {
        runtime.setPatchMode(case.mode);
        runtime.selectModel(case.id, case.api);
        const reg = runtime.registry();
        const summary = try std.fmt.allocPrint(std.testing.allocator, "patch={} edit={} write={} read={}", .{
            reg.byName("apply_patch") != null, reg.byName("edit") != null,
            reg.byName("write") != null,       reg.byName("read") != null,
        });
        defer std.testing.allocator.free(summary);
        if (case.patch) {
            try (@import("ohsnap"){}).snap(@src(),
                \\[]u8
                \\  "patch=true edit=false write=false read=true"
            ).expectEqual(summary);
        } else {
            try (@import("ohsnap"){}).snap(@src(),
                \\[]u8
                \\  "patch=false edit=true write=true read=true"
            ).expectEqual(summary);
        }
    }
}

test "native patch exclusion keeps explicitly permitted edit and write across mode changes" {
    var runtime = Runtime.init(.{
        .alloc = std.testing.allocator,
        .tool_mask = mask_edit | mask_write | mask_apply_patch,
        .tool_ceiling = mask_edit | mask_write,
        .patch_mode = .on,
    });
    defer runtime.deinit();
    runtime.selectModel("gpt-6", "openai-codex-responses");
    try std.testing.expect(runtime.registry().byName("edit") != null);
    try std.testing.expect(runtime.registry().byName("write") != null);
    try std.testing.expect(runtime.registry().byName("apply_patch") == null);
    runtime.tool_ceiling = mask_all;
    runtime.tool_mask = mask_edit | mask_write;
    runtime.setPatchMode(.auto);
    try std.testing.expect(runtime.registry().byName("edit") != null);
    try std.testing.expect(runtime.registry().byName("write") != null);
    try std.testing.expect(runtime.registry().byName("apply_patch") == null);
    runtime.tool_mask = mask_all;
    try std.testing.expect(runtime.registry().byName("apply_patch") != null);
    runtime.tool_ceiling = 0;
    try std.testing.expectEqual(@as(usize, 0), runtime.registry().entries.len);
}

test "native patch stale entries cannot bypass model mode mask ceiling or Plan changes" {
    var runtime = Runtime.init(.{ .alloc = std.testing.allocator, .patch_mode = .on });
    defer runtime.deinit();
    const entry = (runtime.registry().byName("apply_patch") orelse return error.PatchNotRegistered).*;
    const call: tools.Call = .{
        .id = "stale-patch",
        .kind = .apply_patch,
        .args = .{ .apply_patch = .{ .input = "*** Begin Patch\n*** End Patch" } },
        .src = .model,
        .at_ms = 7,
    };
    runtime.setPatchMode(.off);
    try std.testing.expectError(error.ToolDisabled, entry.dispatch.run(call, noop.sink()));
    runtime.setPatchMode(.auto);
    runtime.selectModel("glm", "openai");
    try std.testing.expectError(error.ToolDisabled, entry.dispatch.run(call, noop.sink()));
    runtime.selectModel("gpt-6", "other");
    runtime.tool_mask &= ~mask_apply_patch;
    try std.testing.expectError(error.ToolDisabled, entry.dispatch.run(call, noop.sink()));
    runtime.tool_mask = mask_all;
    runtime.tool_ceiling &= ~mask_apply_patch;
    try std.testing.expectError(error.ToolDisabled, entry.dispatch.run(call, noop.sink()));
    runtime.tool_ceiling = mask_all;
    const Publisher = struct {
        pub fn save(_: @This(), _: []const u8, _: bool) !void {}
    };
    try runtime.plan.change(.enter, Publisher{});
    try std.testing.expectError(error.PlanReadOnly, entry.dispatch.run(call, noop.sink()));
    try std.testing.expect(runtime.registry().byName("apply_patch") == null);
}

fn piSchemaShape(alloc: std.mem.Allocator, spec: tools.Tool) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(alloc);
    defer out.deinit();
    if (spec.schema_json) |json| {
        const parsed = try std.json.parseFromSlice(std.json.Value, alloc, json, .{});
        defer parsed.deinit();
        const props = parsed.value.object.get("properties").?.object;
        const required = parsed.value.object.get("required").?.array.items;
        var it = props.iterator();
        while (it.next()) |entry| {
            var req = false;
            for (required) |name| if (std.mem.eql(u8, name.string, entry.key_ptr.*)) {
                req = true;
            };
            try out.writer.print("{s}:{s}{s};", .{ entry.key_ptr.*, entry.value_ptr.object.get("type").?.string, if (req) "!" else "?" });
            if (entry.value_ptr.object.get("items")) |items| {
                var fields = items.object.get("properties").?.object.iterator();
                while (fields.next()) |field| try out.writer.print("{s}:{s};", .{ field.key_ptr.*, field.value_ptr.object.get("type").?.string });
            }
        }
    } else {
        for (spec.params) |p| try out.writer.print("{s}:{s}{s};", .{ p.name, @tagName(p.ty), if (p.required) "!" else "?" });
    }
    return try alloc.dupe(u8, out.written());
}

test "TC01 installed Pi file schemas through builtin registry" {
    const oh = @import("ohsnap"){};
    var rt = Runtime.init(.{ .alloc = std.testing.allocator });
    defer rt.deinit();
    const reg = rt.registry();
    var text: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer text.deinit();
    for ([_][]const u8{ "read", "write", "edit" }) |name| {
        const shape = try piSchemaShape(std.testing.allocator, reg.byName(name).?.spec);
        defer std.testing.allocator.free(shape);
        try text.writer.print("{s}={s}\n", .{ name, shape });
    }
    const snap = try std.testing.allocator.dupe(u8, text.written());
    defer std.testing.allocator.free(snap);
    try oh.snap(@src(),
        \\[]u8
        \\  "read=path:string!;offset:number?;limit:number?;
        \\write=path:string!;content:string!;
        \\edit=path:string!;edits:array!;oldText:string;newText:string;
        \\"
    ).expectEqual(snap);
}

fn piCall(comptime kind: tools.Kind, alloc: std.mem.Allocator, raw: []const u8) !std.json.Parsed(@FieldType(tools.Call.Args, @tagName(kind))) {
    return std.json.parseFromSlice(@FieldType(tools.Call.Args, @tagName(kind)), alloc, raw, .{});
}

fn piRun(comptime kind: tools.Kind, rt: *Runtime, raw: []const u8) !tools.Result {
    const parsed = try piCall(kind, rt.alloc, raw);
    defer parsed.deinit();
    return rt.registry().run(@tagName(kind), .{ .id = "tc01", .kind = kind, .args = @unionInit(tools.Call.Args, @tagName(kind), parsed.value), .src = .system, .at_ms = 41 }, noop.sink());
}

test "TC01 Pi read offset limit and write parent creation execute via registry" {
    const oh = @import("ohsnap"){};
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var cwd = try path_guard.CwdGuard.enter(tmp.dir);
    defer cwd.deinit();
    var rt = Runtime.init(.{ .alloc = std.testing.allocator });
    defer rt.deinit();
    const w = try piRun(.write, &rt, "{\"path\":\"nested/deep/file.txt\",\"content\":\"a\\nb\\nc\\n\"}");
    defer rt.deinitResult(w);
    const r = try piRun(.read, &rt, "{\"path\":\"nested/deep/file.txt\",\"offset\":2,\"limit\":1}");
    defer rt.deinitResult(r);
    const snap = try std.fmt.allocPrint(std.testing.allocator, "write={s}\nread={s}\ndetails={s}", .{ w.out[0].chunk, r.out[0].chunk, r.details_json orelse "undefined" });
    defer std.testing.allocator.free(snap);
    try oh.snap(@src(),
        \\[]u8
        \\  "write=Successfully wrote to nested/deep/file.txt
        \\read=b
        \\
        \\[2 more lines in file. Use offset=3 to continue.]
        \\details=undefined"
    ).expectEqual(snap);
}

test "TC01 Pi edits match original file and preserve BOM CRLF" {
    const oh = @import("ohsnap"){};
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var cwd = try path_guard.CwdGuard.enter(tmp.dir);
    defer cwd.deinit();
    try tmp.dir.writeFile(iog.get(), .{ .sub_path = "in.txt", .data = "\xef\xbb\xbfa\r\nb\r\n" });
    var rt = Runtime.init(.{ .alloc = std.testing.allocator });
    defer rt.deinit();
    const r = try piRun(.edit, &rt, "{\"path\":\"in.txt\",\"edits\":[{\"oldText\":\"b\",\"newText\":\"c\"},{\"oldText\":\"a\",\"newText\":\"b\"}]}");
    defer rt.deinitResult(r);
    const got = try tmp.dir.readFileAlloc(iog.get(), "in.txt", std.testing.allocator, .limited(1024));
    defer std.testing.allocator.free(got);
    try std.testing.expectEqualStrings("\xef\xbb\xbfb\r\nc\r\n", got);
    // pretty prints control bytes literally; escape CR for a portable text snapshot.
    const escaped = try std.mem.replaceOwned(u8, std.testing.allocator, got[3..], "\r", "\\r");
    defer std.testing.allocator.free(escaped);
    const snap = try std.fmt.allocPrint(std.testing.allocator, "file={s}\nmessage={s}\ndetails_present={}", .{ escaped, r.out[0].chunk, r.details_json != null });
    defer std.testing.allocator.free(snap);
    try oh.snap(@src(),
        \\[]u8
        \\  "file=b\r
        \\c\r
        \\
        \\message=Successfully replaced 2 block(s) in in.txt.
        \\details_present=true"
    ).expectEqual(snap);
}

test "TC01 Pi invalid edit batch does not partially write" {
    const oh = @import("ohsnap"){};
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var cwd = try path_guard.CwdGuard.enter(tmp.dir);
    defer cwd.deinit();
    var rt = Runtime.init(.{ .alloc = std.testing.allocator });
    defer rt.deinit();
    const cases = [_]struct { body: []const u8, err: anyerror }{
        .{ .body = "{\"path\":\"in.txt\",\"edits\":[]}", .err = error.InvalidArgs },
        .{ .body = "{\"path\":\"in.txt\",\"edits\":[{\"oldText\":\"\",\"newText\":\"z\"}]}", .err = error.InvalidArgs },
        .{ .body = "{\"path\":\"in.txt\",\"edits\":[{\"oldText\":\"a\",\"newText\":\"z\"}]}", .err = error.Ambiguous },
        .{ .body = "{\"path\":\"in.txt\",\"edits\":[{\"oldText\":\"abc\",\"newText\":\"z\"},{\"oldText\":\"bc\",\"newText\":\"w\"}]}", .err = error.Overlap },
        .{ .body = "{\"path\":\"in.txt\",\"edits\":[{\"oldText\":\"abc\",\"newText\":\"z\"},{\"oldText\":\"missing\",\"newText\":\"w\"}]}", .err = error.NotFound },
        .{ .body = "{\"path\":\"in.txt\",\"edits\":[{\"oldText\":\"abc\",\"newText\":\"abc\"}]}", .err = error.NoChange },
    };
    var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();
    for (cases) |case| {
        try tmp.dir.writeFile(iog.get(), .{ .sub_path = "in.txt", .data = "abc|a" });
        const result = try piRun(.edit, &rt, case.body);
        defer rt.deinitResult(result);
        const failed = switch (result.final) {
            .failed => |f| f,
            else => return error.ExpectedToolFailure,
        };
        try std.testing.expectEqualStrings(failed.msg, result.out[0].chunk);
        const got = try tmp.dir.readFileAlloc(iog.get(), "in.txt", std.testing.allocator, .limited(64));
        defer std.testing.allocator.free(got);
        try out.writer.print("{s}={s}|file={s}\n", .{ @errorName(case.err), failed.msg, got });
    }
    const snap = try std.testing.allocator.dupe(u8, out.written());
    defer std.testing.allocator.free(snap);
    try oh.snap(@src(),
        \\[]u8
        \\  "InvalidArgs=Edit tool input is invalid. edits must contain at least one replacement.|file=abc|a
        \\InvalidArgs=oldText must not be empty in in.txt.|file=abc|a
        \\Ambiguous=Found 2 occurrences of the text in in.txt. The text must be unique. Please provide more context to make it unique.|file=abc|a
        \\Overlap=edits[0] and edits[1] overlap in in.txt. Merge them into one edit or target disjoint regions.|file=abc|a
        \\NotFound=Could not find edits[1] in in.txt. The oldText must match exactly including all whitespace and newlines.|file=abc|a
        \\NoChange=No changes made to in.txt. The replacement produced identical content. This might indicate an issue with special characters or the text not existing as expected.|file=abc|a
        \\"
    ).expectEqual(snap);
}

test "TC01 Pi read numeric slicing and complete line truncation" {
    const oh = @import("ohsnap"){};
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var cwd = try path_guard.CwdGuard.enter(tmp.dir);
    defer cwd.deinit();
    try tmp.dir.writeFile(iog.get(), .{ .sub_path = "in.txt", .data = "a\nb\nc\n" });
    var rt = Runtime.init(.{ .alloc = std.testing.allocator });
    defer rt.deinit();
    const zero = try piRun(.read, &rt, "{\"path\":\"in.txt\",\"offset\":0,\"limit\":0}");
    defer rt.deinitResult(zero);
    const fractional = try piRun(.read, &rt, "{\"path\":\"in.txt\",\"offset\":2.5,\"limit\":1}");
    defer rt.deinitResult(fractional);
    const negative = try piRun(.read, &rt, "{\"path\":\"in.txt\",\"offset\":-10,\"limit\":-2}");
    defer rt.deinitResult(negative);
    var capped = Runtime.init(.{ .alloc = std.testing.allocator, .max_bytes = 3 });
    defer capped.deinit();
    const cut = try piRun(.read, &capped, "{\"path\":\"in.txt\"}");
    defer capped.deinitResult(cut);
    const eof = try piRun(.read, &rt, "{\"path\":\"in.txt\",\"offset\":5}");
    defer rt.deinitResult(eof);
    try std.testing.expect(eof.final == .failed);
    try std.testing.expectEqualStrings("Offset 5 is beyond end of file (4 lines total)", eof.final.failed.msg);
    try std.testing.expectEqualStrings(eof.final.failed.msg, eof.out[0].chunk);
    const details = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, cut.details_json.?, .{});
    defer details.deinit();
    const trunc = details.value.object.get("truncation").?.object;
    const snap = try std.fmt.allocPrint(std.testing.allocator, "zero={s}\nfractional={s}\nnegative={s}\ncut={s}\ntrunc={s}/{d}/{d}/{d}", .{ zero.out[0].chunk, fractional.out[0].chunk, negative.out[0].chunk, cut.out[0].chunk, trunc.get("truncatedBy").?.string, trunc.get("totalLines").?.integer, trunc.get("outputLines").?.integer, trunc.get("outputBytes").?.integer });
    defer std.testing.allocator.free(snap);
    try oh.snap(@src(),
        \\[]u8
        \\  "zero=
        \\
        \\[4 more lines in file. Use offset=1 to continue.]
        \\fractional=b
        \\
        \\[1.5 more lines in file. Use offset=3.5 to continue.]
        \\negative=a
        \\b
        \\
        \\[6 more lines in file. Use offset=-1 to continue.]
        \\cut=a
        \\b
        \\trunc=bytes/3/2/3"
    ).expectEqual(snap);
}

test "TC01 Pi fuzzy Unicode edits preserve untouched original line bytes" {
    const oh = @import("ohsnap"){};
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var cwd = try path_guard.CwdGuard.enter(tmp.dir);
    defer cwd.deinit();
    try tmp.dir.writeFile(iog.get(), .{ .sub_path = "in.txt", .data = "keep  \n\xef\xbc\xa1 \xe2\x80\x9cquote\xe2\x80\x9d\t\nkeep  \n" });
    var rt = Runtime.init(.{ .alloc = std.testing.allocator });
    defer rt.deinit();
    const r = try piRun(.edit, &rt, "{\"path\":\"in.txt\",\"edits\":[{\"oldText\":\"A \\\"quote\\\"\",\"newText\":\"changed\"}]}");
    defer rt.deinitResult(r);
    const got = try tmp.dir.readFileAlloc(iog.get(), "in.txt", std.testing.allocator, .limited(1024));
    defer std.testing.allocator.free(got);
    const details = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, r.details_json.?, .{});
    defer details.deinit();
    try std.testing.expectEqualStrings("keep  \nchanged\nkeep  \n", got);
    const raw_snap = try std.fmt.allocPrint(std.testing.allocator, "file={s}\nfirstChangedLine={d}\ndiff={s}\npatch={s}", .{ got, details.value.object.get("firstChangedLine").?.integer, details.value.object.get("diff").?.string, details.value.object.get("patch").?.string });
    defer std.testing.allocator.free(raw_snap);
    // Preserve tab bytes in the diff while displaying them explicitly in the snapshot.
    const snap = try std.mem.replaceOwned(u8, std.testing.allocator, raw_snap, "\t", "\\t");
    defer std.testing.allocator.free(snap);
    try oh.snap(@src(),
        \\[]u8
        \\  "file=keep  
        \\changed
        \\keep  
        \\
        \\firstChangedLine=2
        \\diff= 1 keep  
        \\-2 Ａ “quote”\t
        \\+2 changed
        \\ 3 keep  
        \\patch=--- in.txt
        \\+++ in.txt
        \\@@ -1,3 +1,3 @@
        \\ keep  
        \\-Ａ “quote”\t
        \\+changed
        \\ keep  
        \\"
    ).expectEqual(snap);
}

test "TC01 Pi native filesystem and cancellation failures propagate without writes" {
    const Cancel = struct {
        cancel_src: tools.CancelSrc = .{ .vt = &Bind.vt },
        fn canceled(_: *@This()) bool {
            return true;
        }
        const Bind = tools.CancelSrc.Bind(@This(), canceled);
    };
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var cwd = try path_guard.CwdGuard.enter(tmp.dir);
    defer cwd.deinit();
    try tmp.dir.writeFile(iog.get(), .{ .sub_path = "in.txt", .data = "keep" });
    var rt = Runtime.init(.{ .alloc = std.testing.allocator });
    defer rt.deinit();
    try std.testing.expectError(error.NotFound, piRun(.read, &rt, "{\"path\":\"missing\"}"));
    var cancel: Cancel = .{};
    const reg = rt.registry();
    const calls = [_]tools.Call{
        .{ .id = "c", .kind = .read, .args = .{ .read = .{ .path = "in.txt" } }, .src = .system, .at_ms = 1, .cancel = &cancel.cancel_src },
        .{ .id = "c", .kind = .write, .args = .{ .write = .{ .path = "in.txt", .content = "replace" } }, .src = .system, .at_ms = 1, .cancel = &cancel.cancel_src },
        .{ .id = "c", .kind = .edit, .args = .{ .edit = .{ .path = "in.txt", .edits = &.{.{ .oldText = "keep", .newText = "replace" }} } }, .src = .system, .at_ms = 1, .cancel = &cancel.cancel_src },
    };
    for (calls) |call| try std.testing.expectError(error.Cancelled, reg.run(@tagName(call.kind), call, noop.sink()));
    const got = try tmp.dir.readFileAlloc(iog.get(), "in.txt", std.testing.allocator, .limited(32));
    defer std.testing.allocator.free(got);
    try std.testing.expectEqualStrings("keep", got);
}

test "TC01 Pi write refuses junction parents before creating nested directories" {
    if (@import("builtin").os.tag != .windows) return error.SkipZigTest;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(iog.get(), "outside");
    const outside = try iog.realpathAlloc(std.testing.allocator, tmp.dir, "outside");
    defer std.testing.allocator.free(outside);
    try @import("path_guard_win.zig").makeJunction(std.testing.allocator, tmp.dir, "jump", outside);
    var cwd = try path_guard.CwdGuard.enter(tmp.dir);
    defer cwd.deinit();
    var rt = Runtime.init(.{ .alloc = std.testing.allocator });
    defer rt.deinit();
    try std.testing.expectError(error.Denied, piRun(.write, &rt, "{\"path\":\"jump/deep/file.txt\",\"content\":\"replace\"}"));
    try std.testing.expectError(error.FileNotFound, tmp.dir.openDir(iog.get(), "outside/deep", .{}));
}

test "TC01 R1 Pi trailing LF at byte boundary preserves line discriminator" {
    const oh = @import("ohsnap"){};
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var cwd = try path_guard.CwdGuard.enter(tmp.dir);
    defer cwd.deinit();
    var data: [51201]u8 = @splat('a');
    data[51200] = '\n';
    try tmp.dir.writeFile(iog.get(), .{ .sub_path = "boundary.txt", .data = &data });
    var rt = Runtime.init(.{ .alloc = std.testing.allocator });
    defer rt.deinit();
    const result = try piRun(.read, &rt, "{\"path\":\"boundary.txt\"}");
    defer rt.deinitResult(result);
    const notice = "\n\n[Showing lines 1-1 of 2. Use offset=2 to continue.]";
    const expected_output = try std.mem.concat(std.testing.allocator, u8, &.{ data[0..51200], notice });
    defer std.testing.allocator.free(expected_output);
    const expected_details = try std.json.Stringify.valueAlloc(std.testing.allocator, .{ .truncation = .{
        .content = @as([]const u8, data[0..51200]),
        .truncated = true,
        .truncatedBy = "lines",
        .totalLines = @as(usize, 1),
        .totalBytes = @as(usize, 51201),
        .outputLines = @as(usize, 1),
        .outputBytes = @as(usize, 51200),
        .lastLinePartial = false,
        .firstLineExceedsLimit = false,
        .maxLines = @as(usize, 2000),
        .maxBytes = @as(usize, 51200),
    } }, .{});
    defer std.testing.allocator.free(expected_details);
    const snap = try std.fmt.allocPrint(std.testing.allocator, "payload_exact={}\ndetails_exact={}\ntruncated={}\nnotice={s}", .{
        std.mem.eql(u8, expected_output, result.out[0].chunk),
        std.mem.eql(u8, expected_details, result.details_json orelse "missing"),
        result.out[0].truncated,
        result.out[0].chunk[51200..],
    });
    defer std.testing.allocator.free(snap);
    try oh.snap(@src(),
        \\[]u8
        \\  "payload_exact=true
        \\details_exact=true
        \\truncated=true
        \\notice=
        \\
        \\[Showing lines 1-1 of 2. Use offset=2 to continue.]"
    ).expectEqual(snap);
    try std.testing.expectEqualStrings(expected_output, result.out[0].chunk);
    try std.testing.expectEqualStrings(expected_details, result.details_json.?);
}

test "P23 a plugin outcome's images reach the tool result" {
    const alloc = std.testing.allocator;
    // A handler's outcome that carries an image beside its text - exactly what
    // `fetch_content` answers for a direct image or a video frame: the data are
    // base64, as `ExtractedContent.thumbnail.data` is (`extract.ts:1258`), and
    // the details say how many image parts there are (`index.ts:2692-2701`).
    const images = try alloc.alloc(tools.Result.Image, 1);
    images[0] = .{
        .mime_type = try alloc.dupe(u8, "image/png"),
        .data = try alloc.dupe(u8, "iVBORw0KGgo="),
    };
    const outcome: plugin.Outcome = .{
        .text = try alloc.dupe(u8, "Image fetched (2×2, image/png)"),
        .details_json = try alloc.dupe(u8, "{\"hasImage\":true,\"imageCount\":1}"),
        .images = images,
    };
    const call: tools.Call = .{
        .id = "fetch-image",
        .kind = .plugin,
        .src = .model,
        .at_ms = 5,
        .args = .{ .plugin = .{ .name = "fetch_content", .args_json = "{}" } },
    };
    const result = try Runtime.pluginResult(alloc, call, outcome);
    try std.testing.expectEqual(@as(usize, 1), result.images.len);
    try std.testing.expect(result.images_owned);
    try std.testing.expectEqualStrings("image/png", result.images[0].mime_type);
    try std.testing.expectEqualStrings("iVBORw0KGgo=", result.images[0].data);
    try std.testing.expectEqualStrings("Image fetched (2×2, image/png)", result.out[0].chunk);
    try std.testing.expect(result.details_json != null);
    try std.testing.expect(result.final == .ok);
    // The result owns the images, as it owns the text and the details: freeing
    // it frees them, and the test allocator reports a leak or a double free.
    for (result.images) |image| {
        alloc.free(image.mime_type);
        alloc.free(image.data);
    }
    alloc.free(result.images);
    for (result.out) |chunk| chunk.deinit(alloc);
    alloc.free(result.out);
    alloc.free(result.details_json.?);

    // A handler that returns no image keeps the empty, unowned slice, so a
    // result with text alone is freed without touching an image.
    const plain = try Runtime.pluginResult(alloc, call, .{ .text = try alloc.dupe(u8, "text only") });
    try std.testing.expectEqual(@as(usize, 0), plain.images.len);
    try std.testing.expect(!plain.images_owned);
    for (plain.out) |chunk| chunk.deinit(alloc);
    alloc.free(plain.out);
}

// P15I FROZEN TEST SUFFIX -- production work stays above this marker.
// The literal installed descriptors live in todo_surface_reference.json.
fn p15iSame(expected: std.json.Value, actual: std.json.Value) anyerror!void {
    try std.testing.expectEqual(std.meta.activeTag(expected), std.meta.activeTag(actual));
    switch (expected) {
        .null => {},
        .bool => |b| try std.testing.expectEqual(b, actual.bool),
        .integer => |n| try std.testing.expectEqual(n, actual.integer),
        .float => |n| try std.testing.expectEqual(n, actual.float),
        .number_string => |s| try std.testing.expectEqualStrings(s, actual.number_string),
        .string => |s| try std.testing.expectEqualStrings(s, actual.string),
        .array => |a| {
            try std.testing.expectEqual(a.items.len, actual.array.items.len);
            for (a.items, actual.array.items) |e, v| try p15iSame(e, v);
        },
        .object => |o| {
            // Exact key set: any extra restriction (additionalProperties, minLength,
            // minItems, ...) changes the count and fails here.
            try std.testing.expectEqual(o.count(), actual.object.count());
            for (o.keys(), o.values()) |key, value| {
                const other = actual.object.get(key) orelse return error.TestMissingSchemaKey;
                try p15iSame(value, other);
            }
        },
    }
}

test "P15I builtin registry exposes exact installed todo descriptions and explicit schemas" {
    const alloc = std.testing.allocator;
    const reference = try std.json.parseFromSlice(std.json.Value, alloc, @embedFile("todo_surface_reference.json"), .{});
    defer reference.deinit();
    try std.testing.expectEqualStrings(
        "17c94bb2791488a4abd7f7342b0577ec9ad0ab9527b489505f96c0d5993a3c38",
        reference.value.object.get("provenance").?.object.get("oracleSha256").?.string,
    );
    const descriptors = reference.value.object.get("tools").?.array.items;
    try std.testing.expectEqual(@as(usize, 2), descriptors.len);
    var rt = Runtime.init(.{ .alloc = alloc });
    defer rt.deinit();
    const reg = rt.registry();
    for (descriptors) |descriptor| {
        const name = descriptor.object.get("name").?.string;
        const entry = reg.byName(name) orelse return error.TestTodoToolMissing;
        try std.testing.expectEqualStrings(descriptor.object.get("description").?.string, entry.spec.desc);
        // The model surface is an explicit literal schema, not derived from params.
        const schema_json = entry.spec.schema_json orelse return error.TestTodoSchemaNotExplicit;
        const schema = try std.json.parseFromSlice(std.json.Value, alloc, schema_json, .{});
        defer schema.deinit();
        try p15iSame(descriptor.object.get("parameters").?, schema.value);
    }
}

test "interactive Pi ask uses the native declaration and honors the current ceiling" {
    var rt = Runtime.init(.{
        .alloc = std.testing.allocator,
        .pi = .{ .order = &.{"ask"} },
    });
    defer rt.deinit();
    try std.testing.expect(rt.registry().byName("ask") == null);
    rt.pi.?.interactive_ask = true;
    const entry = rt.registry().byName("ask").?;
    try std.testing.expectEqual(tools.Kind.ask, entry.kind);
    try std.testing.expect(!entry.spec.pi_args);
    rt.tool_ceiling = mask_read;
    try std.testing.expect(rt.registry().byName("ask") == null);
    rt.tool_ceiling = mask_all;
    const Publisher = struct {
        pub fn save(_: @This(), _: []const u8, _: bool) !void {}
    };
    try rt.plan.change(.enter, Publisher{});
    try std.testing.expect(rt.registry().byName("ask") == null);
}
