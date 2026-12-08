//! Row P20 (`P20-SUBAGENTS`): the owner's `pi-subagents` 0.73.1 tools
//! `subagent` and `bg_wait`, native, and the run model behind them.
//!
//! The two tools are the ones the package's extension registers:
//! `subagent` in `src/extension/index.js:745` and `bg_wait` in
//! `src/runs/background/wait-tool.js:33`. Their names, parameter schemas,
//! descriptions, prompt snippets and result texts are the package's own;
//! the run model behind them is pz's.
//!
//! The package's schema has a field for every feature of the package: the
//! workflows, the missions, the watchdog, the schedules, the lanes and the
//! management actions. pz's native tool runs one child agent, so every field
//! it does not act on is named in the error the tool answers with. The
//! fields it does act on are the ones of the one-child path:
//!
//! * `agent` names the agent the child plays (pz's role: the profile file
//!   `.pz/agents/<agent>.md` is its system prompt).
//! * `task` is the task the child works on.
//! * `model` names the model the child runs on.
//! * `async` runs the child in the background: the call returns a job id at
//!   once and `bg_wait` collects the answer later.
//! * `timeoutMs` is how long the run may take.
//!
//! The run model:
//!
//! * `subagent` starts a child pz agent over pz's child-agent RPC
//!   (`core/agent.zig`). In the foreground the call waits for the child's
//!   final answer; in the background it returns a job id and the child keeps
//!   running.
//! * `bg_wait` waits for a background job, with a timeout.
//! * A running job can be steered (a message is handed to the child) and
//!   stopped (the child is asked to stop, then killed).
//! * Every child is cleaned up: when the tool call is cancelled, when the job
//!   is stopped, and when the run ends (`Run.deinit`). On Windows the child
//!   tree is owned by a job object with `KILL_ON_JOB_CLOSE`, so the cleanup
//!   kills the tree and not just the direct child.
//!
//! The child these tools start is pz's own child-agent mode (`pz --child
//! <agent_id> <policy_hash> <fd>`, `app/child.zig`).
const std = @import("std");
const iog = @import("iog");
const rpc = @import("agent.zig");
const plugin = @import("tools/plugin.zig");
const tools = @import("tools.zig");
const fs_secure = @import("fs_secure.zig");

const Allocator = std.mem.Allocator;
const budget = @import("subagent_budget.zig");
const Value = std.json.Value;

/// The exact public tool names the package's extension registers.
pub const subagent_name = "subagent";
pub const bg_wait_name = "bg_wait";

/// The npm package whose extension registers the two tools.
pub const package_name = "pi-subagents";

/// The description of the `subagent` tool.
///
/// The package's own text (`src/extension/tool-description.js`): the
/// execution guidance and the safety guidance, one after the other. The
/// package builds it from `EXECUTION_GUIDANCE` and `SUBAGENT_SAFETY_GUIDANCE`
/// (`DEFAULT_SUBAGENT_TOOL_DESCRIPTION`).
pub const subagent_description =
    \\Delegate one child with {agent,task?}; otherwise choose exactly one of {workflowScript,args?}, {workflowScriptPath,args?} or {workflow,args}. agent/task exclude workflow inputs; task excludes action. agent may target management actions. action is management/control; validate accepts either script without launching. workflowScriptPath loads from request cwd before sandbox execution.
    \\Scripts: JavaScript statement bodies with explicit return, top-level await, plain helpers/Promise chains; nested async function/arrow/method helpers are rejected. Await runs.run('key',{agent,task}) before .output; await runs.all([{key,agent,task},...]) for an ordered array, not a key map. Observe every stored run promise with direct await, Promise.race or Promise.all. Await/return runs.steer(key,message,options?) for a prior key, never raw run ids; queued/delivered/missed/failed receipts are not compliance proof.
    \\Before advanced orchestration (runs.lanes, rolling fanout, mission state, handoffs), read {action:"guide",topic:"workflows"} or the pi-subagents skill. Raw-script sandboxes add deeply frozen args; all sandboxes provide runs, emit, console, JavaScript and enabled mission state, with no filesystem/shell/Pi tools/host globals. External CLI agents support native options only when their runner declares them; read guide tool-reference before passing model, structured output, acceptance/agentContract, tool budget, fast, fork context or skills/tools.
    \\Model override: first call {action:"models"}; copy exact provider/id, not agent names. Thinking uses model suffix, not watchdog-only thinking.
    \\Named resources: {workflow:'review',args:{task:'...'}} or {workflow:'run-ci',args:{command:'npm test'}}. Raw scripts also accept bounded plain-data args; raw-script args persist as evidence, so never include secrets. worktree:true requires clean source; baseRef defaults to HEAD at allocation or a supported named ref, never full 40/64-character commit IDs or revision expressions.
    \\
    \\SAFETY-CRITICAL SUBAGENT GUIDANCE:
    \\• Direct parent execution is the default. Invoke subagents only when delegation is authorized by the operator's current request or applicable user/project instructions; task size, complexity, risk, tool-call count, or recipe fit do not independently authorize delegation.
    \\• First call {action:"list",capabilities:true}: executable, non-disabled agents only; external-cli requires runner.available === true. Passive PATH/PATHEXT/X_OK is not authentication/version/launch proof; preflight is authoritative.
    \\• Workflow, child launch, prompt runtime, extension load or child tooling failure is a lane infrastructure blocker. Stop; report exact failure, run/status and repo/cwd/worktree/branch/ref; verify clean worktree or capture partial diff before same-protocol retry or asking the owner. Never silently switch to interactive_shell, pi -ne, Codex/Claude/Cursor CLI or foreground/external mode: governed-workflow fallback requires explicit owner approval, not Pi core's generic pi -ne hint. Explicit foreground/CLI requests and work outside that protocol remain valid.
    \\• Omit action for execution. For an authorized delegated multi-step/parallel workflow: exactly one top-level subagent workflow call with async:true; children launch only inside it.
    \\• Async follows asyncByDefault (normally true); async:false only to block the parent, not for final reviews/gates. Consume results at dependency barriers. Native async completion wakes this session: return control, no sleep/poll or bg_wait merely for a wake. bg_wait is for provider/detached work without native notification needing a same-turn result.
    \\• Ordinary child subagents are not orchestrators; only configured fanout within depth/session limits. For an authorized delegated workflow, keep one writer per cwd/worktree and isolate concurrent writers. Use fresh-context read-only reviewers when independent review was requested, then parent synthesis/fixes. Oracle/advisor unknowns use supervisor dialogue; one-shot only when requested.
    \\• Bind durable output on runs.run/runs.all, not task filename prose; return actual outputReference/outputPathMapping/artifactPaths, evidence and residual risks.
    \\• children.list is workflow-only, not an exhaustive list of direct native children: resume only resumable rows. When an intended child's exact run id is known, inspect it with {action:"status",id}; if status identifies the candidate, attempt {action:"resume",id,message}. Resume authoritatively checks eligibility, may reject it, and otherwise detaches a follow-up/challenge with the stored agent/model/tool contract. Use a labeled same-role fallback only when no known candidate exists or resume rejects eligibility. Scripts await runs.run(newKey,{resume:runId,task}); continue from latest returned runId. Each distinct resume pass needs a new stable key; same-key reuse requires identical launch parameters.
    \\• Named resources own authority; raw workflowScript/workflowScriptPath cannot use runs.host. Granted commands/relative outputs use workflow cwd, never per-step cwd.
    \\• Inspect asyncId/asyncDir (status.json, events.jsonl, logs) with status/debug.run; control with interrupt/stop/resume/steer. Read {action:"guide",topic:"tool-reference"} for controls/evidence gates.
;

/// The snippet the package's `subagent` tool adds to the system prompt
/// (`SUBAGENT_TOOL_PROMPT_SNIPPET`).
pub const subagent_prompt_snippet =
    "For operator-requested delegation, use subagents; compose multi-child work in one workflow call.";

/// The guidelines the package's `subagent` tool adds to the system prompt
/// (`SUBAGENT_TOOL_PROMPT_GUIDELINES`).
pub const subagent_prompt_guidelines = [_][]const u8{
    "Do not invoke subagents unless the operator requested delegation directly or through applicable instructions.",
};

/// The description of the `bg_wait` tool.
///
/// The package's own text (`src/runs/background/wait-tool.js`): what the
/// tool waits for, the four ways to call it and what it never does.
pub const bg_wait_description =
    \\Wait for background, provider, or detached work that has no native completion notification, then return.
    \\
    \\Ordinary async subagent runs already notify this session natively when they complete or need attention. In an interactive chat, return control instead of calling this merely to wait. Use this tool for provider jobs, remembered detached foreground runs, or other background work without a native notification path. Headless runs auto-drain current-session subagent work at agent_end; use this tool only when the current turn must receive non-notifying background work results.
    \\
    \\• { } — return when the first initially active async run or registered provider item finishes, or when a subagent needs attention.
    \\• { all: true } — wait for every async run, provider item, and remembered detached foreground descendant that was active when the call began.
    \\• { id: "..." } — wait for one async or remembered detached foreground subagent run (id or prefix). Named async runs that already finished return their terminal result references.
    \\• { id: "...", nonBlocking: true } — resolve the prefix once, persist an exact-run wake subscription, and return immediately. Use this for detached work without native completion delivery; the originating interactive session wakes on completion, failure, attention, reconciliation failure, or timeout.
    \\• { stopOnAttention: false } — for blocking waits only, keep waiting through idle or long-thinking attention; supervisor/contact requests still stop the wait.
    \\• { timeoutMs: 600000 } — stop waiting after N ms; active work keeps running. Omitted values use waitTool.defaultTimeoutMs, then 30 minutes. Window expiry returns a non-error window_elapsed result with active work identities.
    \\
    \\Non-blocking subscriptions are visible in subagent status and differ from disabling waitTool: waitTool.enabled=false returns immediately without registering any future wake. Provider jobs are session-scoped and identified exactly, so replacing one job with another cannot hide a completion. Provider extensions must be explicitly loaded in this process. In a child agent, keep `bg_wait` in the child tool allowlist and load each provider through the agent's extensions or subagentOnlyExtensions; this tool never loads providers or grants tools itself.
;

/// The parameter schema of `subagent`.
///
/// The package's own schema (`src/extension/schemas.js`,
/// `SubagentParamProperties`): every field of the package's tool, with the
/// descriptions the package keeps (the ones of the top-level parameters).
pub const subagent_schema_json =
    \\{"type":"object","properties":{
    \\"agent":{"description":"One-child agent or management target.","type":"string"},
    \\"task":{"description":"One-child task; requires agent.","type":"string"},
    \\"extensionBindings":{"type":"object","maxProperties":16,"additionalProperties":true,"description":"Child-only plain JSON; package.name/1; depth 16, 256 props, 16 KiB."},
    \\"action":{"minLength":1,"description":"Management/control only; omit for execution. validate accepts either script input. Discover actions with guide topic tool-reference.","type":"string"},
    \\"capabilities":{"description":"list: compact capability rows/details without system prompts.","type":"boolean"},
    \\"name":{"description":"schedule.create name.","type":"string"},
    \\"id":{"description":"Run id/prefix for status/control.","type":"string"},
    \\"runId":{"description":"Target run ID; prefer id.","type":"string"},
    \\"dir":{"description":"Async directory for status/control.","type":"string"},
    \\"handoffPath":{"description":"Existing manifest for worktree/lane actions.","type":"string"},
    \\"repo":{"description":"worktree.cleanup repo; default cwd.","type":"string"},
    \\"planId":{"description":"Reserved; cleanup is plan-only.","type":"string"},
    \\"laneId":{"minLength":1,"maxLength":128,"description":"Exact manifest run id for lane actions.","type":"string"},
    \\"merge":{"type":"object","additionalProperties":true,"description":"lane.recordMerge evidence; read guide tool-reference."},
    \\"supersession":{"type":"object","additionalProperties":true,"description":"lane.recordSupersession evidence; read guide tool-reference."},
    \\"index":{"minimum":0,"description":"Zero-based child/transcript index.","type":"integer"},
    \\"childId":{"minLength":1,"maxLength":256,"description":"Child-scoped stop identity.","type":"string"},
    \\"view":{"enum":["fleet","transcript"],"description":"status view: fleet overview or transcript tail with id/dir and optional index.","type":"string"},
    \\"lines":{"minimum":1,"maximum":500,"description":"Transcript tail lines; default 80.","type":"integer"},
    \\"topic":{"type":"string"},
    \\"message":{"description":"resume/steer guidance or project.open prompt.","type":"string"},
    \\"mode":{"enum":["steer","follow_up","auto","plan","apply"],"description":"steer delivery mode; worktree.cleanup supports plan only, no apply/removal.","type":"string"},
    \\"steeringRecovery":{"description":"steer: pause/revive after missed acknowledgment; default true in direct steer mode, forced false by extension RPC for exact ownership.","type":"boolean"},
    \\"additional":{"minimum":1,"description":"grant-spawn-budget: root interactive parent + native user confirmation only; total grants capped at original configured cap.","type":"integer"},
    \\"scope":{"enum":["session","user","project"],"description":"watchdog.configure scope; default session, persistent only if explicit.","type":"string"},
    \\"target":{"enum":["main","children","child"],"description":"Watchdog target.","type":"string"},
    \\"focus":{"description":"Focus inspector.open/project.open pane.","type":"boolean"},
    \\"thinking":{"anyOf":[{"type":"string"},{"type":"boolean"}],"description":"watchdog.configure only: off/minimal/low/medium/high/xhigh/max, inherit, false=off; true invalid. Dispatch ignores this; use model suffix."},
    \\"at":{"description":"schedule.create: delay (+10m) or zoned ISO timestamp.","type":"string"},
    \\"every":{"description":"schedule.create interval, e.g. 30m/6h/2d/2w.","type":"string"},
    \\"sessionOnly":{"type":"boolean"},
    \\"quiet":{"type":"boolean"},
    \\"on":{"anyOf":[{"type":"string"},{"type":"integer"}],"description":"Reserved calendar selector."},
    \\"timezone":{"type":"string"},
    \\"overlap":{"enum":["skip"],"type":"string"},
    \\"catchUp":{"enum":["none","latest"],"description":"Missed schedule occurrences; default latest.","type":"string"},
    \\"missionId":{"type":"string"},
    \\"mission":{"anyOf":[{"type":"object","additionalProperties":true},{"type":"boolean"}],"description":"false disables; true invalid. Object: exactly one non-empty title or summary; objective/labels optional; goal only true, requires budget.tokens."},
    \\"missionUpdate":{"type":"object","additionalProperties":true,"description":"Mission patch; read guide missions."},
    \\"missionStatus":{"type":"string"},
    \\"missionScope":{"description":"project (default) or global pointer index.","type":"string"},
    \\"runMode":{"description":"Attached run mode.","type":"string"},
    \\"runStatus":{"description":"Attached run status.","type":"string"},
    \\"summary":{"description":"Mission close summary.","type":"string"},
    \\"config":{"anyOf":[{"type":"object","additionalProperties":true},{"type":"string"}],"description":"create/update agent config; object or JSON string."},
    \\"workflow":{"minLength":1,"description":"Extension-owned workflow resource.","type":"string"},
    \\"args":{"type":"object","maxProperties":16,"additionalProperties":true,"description":"Bounded plain-JSON args for named, inline, or file-backed workflows; raw-script args are exposed deeply frozen and persisted, so do not include secrets."},
    \\"workflowScript":{"minLength":1,"description":"Inline JavaScript statement body; raw/unknown provenance, no runs.host. Use explicit return and top-level await; see tool guidance/guide workflows.","type":"string"},
    \\"workflowScriptPath":{"minLength":1,"description":"Raw script file; host reads from request cwd before sandbox. Mutually exclusive with workflowScript and workflow.","type":"string"},
    \\"globalConcurrencyLimit":{"minimum":1,"type":"integer"},
    \\"maxSubagentSpawnsPerRun":{"minimum":1,"type":"integer"},
    \\"preflight":{"type":"object","properties":{"version":{"type":"integer","minimum":1,"maximum":1},"coverage":{"type":"string","enum":["complete","partial"]},"lanes":{"type":"array","items":{"type":"object","properties":{"key":{"type":"string","minLength":1,"maxLength":128},"mode":{"type":"string","enum":["mutation","review","scout","gate"]},"decision":{"type":"string","maxLength":256},"claims":{"type":"array","items":{"type":"string","maxLength":256},"maxItems":16},"expectedOutput":{"type":"string","maxLength":256},"independence":{"type":"string","maxLength":256}},"required":["key"],"additionalProperties":false}}},"required":["version","lanes"],"additionalProperties":false,"description":"workflowScript/workflowScriptPath only; display-only hints; coverage warns."},
    \\"chatProgress":{"enum":["auto","off","live-card"],"description":"auto: live card only for watched foreground in same Git repository. live-card requires same-repo async:false; async: omit or auto/off.","type":"string"},
    \\"isolation":{"enum":["none","worktree"],"description":"Shared cwd or managed git worktrees.","type":"string"},
    \\"worktree":{"description":"Isolate each workflow child in a managed git worktree; child worktree:false overrides default.","type":"boolean"},
    \\"baseRef":{"type":"string"},
    \\"lane":{"type":"object","properties":{"version":{"type":"integer","minimum":1,"maximum":1},"key":{"type":"string","minLength":1,"maxLength":128,"pattern":"^[A-Za-z0-9][A-Za-z0-9._-]{0,127}$"},"mode":{"type":"string","enum":["mutation","review","scout","gate"]},"sourceRef":{"type":"string","minLength":1,"maxLength":128},"claims":{"type":"array","items":{"type":"string","minLength":1,"maxLength":160},"maxItems":20},"outputPaths":{"type":"array","items":{"type":"string","minLength":1,"maxLength":256},"maxItems":10}},"required":["version","key"],"additionalProperties":false},
    \\"context":{"enum":["fresh","fork","profile"],"description":"fresh/fork overrides every child; profile requires agent's declared defaultContext, ignoring config. Omitted: defaultSubagentContext wins over each agent defaultContext; implicit fork needs persisted parent + leaf, else fresh. forkContext may prune forks before spawn.","type":"string"},
    \\"async":{"description":"Background; default asyncByDefault. false only to block parent.","type":"boolean"},
    \\"timeoutMs":{"minimum":1,"description":"Foreground and single async runs use config timeoutMs, else 30m; async composites have no default parent deadline. Alias maxRuntimeMs; must agree.","type":"integer"},
    \\"maxRuntimeMs":{"minimum":1,"description":"Alias timeoutMs (same defaults).","type":"integer"},
    \\"checkpointBeforeDeadlineMs":{"minimum":1,"maximum":2147483647,"description":"Async single-agent runs only: the runner requests that the child checkpoint and stop this many ms before the run deadline (best-effort; the deadline kill still applies).","type":"integer"},
    \\"toolTimeoutMs":{"minimum":1,"description":"Per-tool deadline (ms); fast builtins default 5m.","type":"integer"},
    \\"toolBudget":{"type":"object","properties":{"soft":{"type":"integer","minimum":1},"hard":{"type":"integer","minimum":1},"block":{"anyOf":[{"type":"array","minItems":1,"items":{"type":"string","minLength":1}},{"type":"string","enum":["*"]}]}},"required":["hard"],"additionalProperties":false,"description":"soft <= hard; after hard block read/grep/find/ls or '*' for all."},
    \\"usageBudget":{"type":"object","properties":{"tokens":{"type":"object","properties":{"soft":{"type":"number","exclusiveMinimum":0},"hard":{"type":"number","exclusiveMinimum":0}},"required":["hard"],"additionalProperties":false},"costUsd":{"type":"object","properties":{"soft":{"type":"number","exclusiveMinimum":0},"hard":{"type":"number","exclusiveMinimum":0}},"required":["hard"],"additionalProperties":false}},"minProperties":1,"additionalProperties":false,"description":"tokens or costUsd; soft <= hard. Root-only reported usage; blocks launches. Running children are not stopped."},
    \\"agentScope":{"description":"user/project/both (default); project wins collisions.","type":"string"},
    \\"cwd":{"description":"Execution/project-pane directory.","type":"string"},
    \\"machine":{"minLength":1,"maxLength":128,"description":"Herdr saved machine id or label; runs an external CLI agent there. cwd then means the directory on that machine.","type":"string"},
    \\"artifacts":{"description":"Debug artifacts; default true.","type":"boolean"},
    \\"includeProgress":{"description":"Full result progress; default false.","type":"boolean"},
    \\"share":{"description":"Upload session to GitHub Gist; default false.","type":"boolean"},
    \\"sessionDir":{"description":"Session log directory; default temp, independent of share.","type":"string"},
    \\"control":{"type":"object","properties":{"enabled":{"type":"boolean"},"needsAttentionAfterMs":{"type":"integer","minimum":1},"activeNoticeAfterMs":{"type":"integer","minimum":1},"activeNoticeAfterTurns":{"type":"integer","minimum":1},"activeNoticeAfterTokens":{"type":"integer","minimum":1},"failedToolAttemptsBeforeAttention":{"type":"integer","minimum":1},"notifyOn":{"type":"array","items":{"type":"string","enum":["active_long_running","needs_attention"]}},"notifyChannels":{"type":"array","items":{"type":"string","enum":["event","async","intercom"]}}}},
    \\"output":{"anyOf":[{"type":"string"},{"type":"boolean"}],"description":"Child output path or false; relative workflow paths use managed artifact routing. Bind durable output here, not task prose; return outputReference/outputPathMapping/artifactPaths."},
    \\"outputMode":{"enum":["inline","file-only"],"description":"Default inline; file-only requires output path.","type":"string"},
    \\"skill":{"anyOf":[{"type":"array","items":{"type":"string"}},{"type":"boolean"},{"type":"string"}],"description":"Skills: names/CSV/array; false disables, true uses default."},
    \\"model":{"description":"Child model provider/id; bare id only if unique. Suffix :off/minimal/low/medium/high/xhigh/max overrides agent thinking default.","type":"string"},
    \\"fast":{"description":"Native OpenAI-Codex priority tier; default false, may cost more/quota.","type":"boolean"},
    \\"outputSchema":{"anyOf":[{"type":"object","additionalProperties":true},{"type":"boolean"}],"description":"Structured output schema override; false disables an agent default."},
    \\"agentContract":{"type":"object","properties":{"version":{"type":"integer","minimum":1,"maximum":1}},"required":["version"],"additionalProperties":false,"description":"Compatibility behavior. Omit for the default behavior."},
    \\"acceptance":{"anyOf":[{"type":"string","enum":["auto","attested","checked"]},{"type":"string","enum":["reviewed"],"deprecated":true},{"type":"string","pattern":"^\\s*\\{"},{"type":"boolean"},{"type":"object","additionalProperties":true}],"description":"Evidence policy; omit for read-only/review. false disables; true invalid. Prefer object; see guide tool-reference for levels, evidence and review.required."},
    \\"gate":{"anyOf":[{"type":"string","minLength":1},{"type":"object","properties":{"command":{"type":"string","minLength":1},"output":{"type":"string","enum":["json"]},"schema":{"type":"object"},"timeoutMs":{"type":"integer","minimum":1}},"required":["command"],"additionalProperties":false}],"description":"Host gate command run after the child finishes: a string, or { command, output: \"json\", schema?, timeoutMs? } whose passing stdout becomes structuredOutput (not with outputSchema). Cannot be combined with acceptance; an explicit acceptance of false is treated as omitted."}
    \\}}
;

/// The parameter schema of `bg_wait`.
///
/// The package's own schema (`src/extension/schemas.js`,
/// `SubagentWaitParamsSchema`).
pub const bg_wait_schema_json =
    \\{"type":"object","properties":{
    \\"id":{"description":"Async run or remembered detached foreground run id/prefix to wait for one specific run. Ordinary async subagent runs already notify this session natively; use bg_wait for provider, detached, or other background work without native notification, or when same-turn blocking results are truly needed. Omit to wait across every active async run started in this session only when a same-turn wait is truly needed.","type":"string"},
    \\"nonBlocking":{"description":"When true, resolve id to one exact run, persist a wake subscription, and return immediately. Use this only for provider, detached, or other background work without a native completion notification; ordinary async subagent runs already notify this session natively and do not need a subscription. The originating session is woken on completion, failure, attention, reconciliation failure, or timeout. Requires id and cannot be combined with all.","type":"boolean"},
    \\"all":{"description":"Wait for ALL active runs to finish. Ordinary async subagent runs already notify this session natively; use all only when a same-turn result from tracked background work is truly needed. Default false: return when the first tracked run or provider item finishes or needs attention. Ignored when id targets a single run.","type":"boolean"},
    \\"timeoutMs":{"minimum":1,"description":"Give up waiting after this many milliseconds (the runs keep going regardless). Ordinary async subagent runs already notify this session natively; use a wait timeout only when same-turn results are truly needed for provider, detached, or other background work without native notification. Defaults to config waitTool.defaultTimeoutMs, then 1800000 (30 minutes). Window expiry is a non-error active-work result.","type":"integer"},
    \\"stopOnAttention":{"description":"For a blocking wait that is truly needed, stop when a run needs attention by default. Set false to keep waiting through idle or long-thinking attention; supervisor/contact requests still stop the wait.","type":"boolean"}
    \\}}
;

/// How long `bg_wait` waits when the caller names no timeout (ms). The
/// package's default: thirty minutes.
pub const default_wait_timeout_ms: i64 = 30 * 60_000;

/// The longest timeout `bg_wait` accepts (ms). A longer wait is a tool call
/// that outlives the turn that made it.
pub const max_wait_timeout_ms: i64 = 30 * 60_000;

/// How long a `subagent` run may take when the caller names no timeout (ms).
/// The package's default for a foreground run: thirty minutes.
pub const default_run_timeout_ms: i64 = 30 * 60_000;

/// The longest timeout a `subagent` run may take (ms).
pub const max_run_timeout_ms: i64 = 30 * 60_000;

// ---------------------------------------------------------------------------
// Arguments
// ---------------------------------------------------------------------------

/// The validated arguments of one `subagent` call.
pub const SubagentArgs = struct {
    /// The agent the child plays: the profile it works in.
    agent: []const u8,
    /// The task the child works on.
    task: []const u8,
    /// The model the child runs on. Null when the caller named none.
    model: ?[]const u8 = null,
    /// The package's `async`: the child runs in the background.
    background: bool = false,
    /// How long the run may take (ms).
    timeout_ms: i64 = default_run_timeout_ms,
    /// The file the child's output is written to and read back from: the
    /// package's `output` (`single-output.js:88-111`). Null when the caller
    /// named none.
    output_path: ?[]const u8 = null,
    /// The package's `outputMode` (`single-output.js:1-3`): `inline` shows the
    /// child's answer and the saved file's reference, `file_only` shows the
    /// reference alone.
    output_mode: OutputMode = .inline_answer,
    /// The package's `toolBudget`: sent to the child in the RPC run (hard,
    /// soft); the child counts and blocks.
    tool_budget: ?budget.ToolBudget = null,
    /// The package's `usageBudget`: root-only; gates NEW launches.
    usage_budget: ?budget.UsageBudget = null,
    /// The package's `checkpointBeforeDeadlineMs`.
    checkpoint_ms: ?i64 = null,

    /// The agent id the child runs under: the profile it plays.
    pub fn agentId(self: SubagentArgs) []const u8 {
        return self.agent;
    }
};

/// The package's `outputMode` (`single-output.js:242-247`, `:397-419`).
/// The package's strings are `inline` and `file-only`; `inline` is a Zig
/// keyword, so the field is spelled `inline_answer`.
pub const OutputMode = enum { inline_answer, file_only };

/// The validated arguments of one `bg_wait` call.
pub const BgWaitArgs = struct {
    /// The job id the wait is for. Null waits for every background job.
    id: ?[]const u8 = null,
    /// Wait for every background job of the run.
    all: bool = false,
    /// How long to wait (ms).
    timeout_ms: i64 = default_wait_timeout_ms,
};

pub const ArgsError = error{InvalidArgs};

/// The fields of the package's `subagent` schema that pz's native tool acts
/// on. Every other field of the schema is named in the error the tool
/// answers with.
pub const supported_subagent_fields = [_][]const u8{ "agent", "task", "model", "async", "timeoutMs", "maxRuntimeMs", "toolBudget", "usageBudget", "checkpointBeforeDeadlineMs" };

/// The fields of the package's `bg_wait` schema that pz's native tool acts
/// on.
pub const supported_bg_wait_fields = [_][]const u8{ "id", "all", "timeoutMs" };

/// The arguments of a `subagent` call. The handler refuses a shape the
/// schema does not allow, so a caller that skips validation cannot smuggle
/// one in.
pub fn parseSubagentArgs(args: Value) ArgsError!SubagentArgs {
    if (args != .object) return error.InvalidArgs;
    const agent = args.object.get("agent") orelse return error.InvalidArgs;
    if (agent != .string) return error.InvalidArgs;
    if (agent.string.len == 0) return error.InvalidArgs;
    const task = args.object.get("task") orelse return error.InvalidArgs;
    if (task != .string) return error.InvalidArgs;
    if (task.string.len == 0) return error.InvalidArgs;
    var out: SubagentArgs = .{ .agent = agent.string, .task = task.string };
    if (try optString(args.object, "model")) |model| {
        if (model.len == 0) return error.InvalidArgs;
        out.model = model;
    }
    if (try optBool(args.object, "async")) |background| out.background = background;
    const timeout = try optNumber(args.object, "timeoutMs");
    const alias = try optNumber(args.object, "maxRuntimeMs");
    if (timeout != null and alias != null and timeout.? != alias.?) return error.InvalidArgs;
    const named = timeout orelse alias;
    if (named) |value| {
        if (!std.math.isFinite(value) or value < 1) return error.InvalidArgs;
        const ms: i64 = @intFromFloat(@floor(value));
        if (ms > max_run_timeout_ms) return error.InvalidArgs;
        out.timeout_ms = ms;
    }
    return out;
}

/// The arguments of a `bg_wait` call.
pub fn parseBgWaitArgs(args: Value) ArgsError!BgWaitArgs {
    if (args != .object) return error.InvalidArgs;
    var out: BgWaitArgs = .{};
    if (try optString(args.object, "id")) |id| {
        if (id.len == 0) return error.InvalidArgs;
        out.id = id;
    }
    if (try optBool(args.object, "all")) |all| out.all = all;
    if (try optNumber(args.object, "timeoutMs")) |timeout| {
        if (!std.math.isFinite(timeout) or timeout < 1) return error.InvalidArgs;
        const ms: i64 = @intFromFloat(@floor(timeout));
        if (ms > max_wait_timeout_ms) return error.InvalidArgs;
        out.timeout_ms = ms;
    }
    return out;
}

/// The first field of the call that pz's native tool does not act on, or
/// null when every field is one it acts on.
pub fn unsupportedSubagentField(args: Value) ?[]const u8 {
    if (args != .object) return null;
    var it = args.object.iterator();
    while (it.next()) |entry| {
        if (!isSupported(supported_subagent_fields[0..], entry.key_ptr.*)) return entry.key_ptr.*;
    }
    return null;
}

/// The first field of the call that pz's native `bg_wait` does not act on,
/// or null.
pub fn unsupportedBgWaitField(args: Value) ?[]const u8 {
    if (args != .object) return null;
    var it = args.object.iterator();
    while (it.next()) |entry| {
        if (!isSupported(supported_bg_wait_fields[0..], entry.key_ptr.*)) return entry.key_ptr.*;
    }
    return null;
}

fn isSupported(fields: []const []const u8, name: []const u8) bool {
    for (fields) |field| {
        if (std.mem.eql(u8, field, name)) return true;
    }
    return false;
}

fn optString(obj: std.json.ObjectMap, key: []const u8) ArgsError!?[]const u8 {
    const value = obj.get(key) orelse return null;
    return switch (value) {
        .null => null,
        .string => |text| text,
        else => error.InvalidArgs,
    };
}

fn optBool(obj: std.json.ObjectMap, key: []const u8) ArgsError!?bool {
    const value = obj.get(key) orelse return null;
    return switch (value) {
        .null => null,
        .bool => |flag| flag,
        else => error.InvalidArgs,
    };
}

fn optNumber(obj: std.json.ObjectMap, key: []const u8) ArgsError!?f64 {
    const value = obj.get(key) orelse return null;
    return switch (value) {
        .null => null,
        .integer => |number| @floatFromInt(number),
        .float => |number| number,
        else => error.InvalidArgs,
    };
}

// ---------------------------------------------------------------------------
// The run model
// ---------------------------------------------------------------------------

/// How a child agent is started. The real run starts pz's own child-agent
/// mode; a test hands in pz's child-agent harness, so the whole run model
/// can be exercised without a provider and without a network.
pub const Spawner = struct {
    context: ?*const anyopaque = null,
    spawn_fn: *const fn (context: ?*const anyopaque, alloc: Allocator, agent_id: []const u8, policy_hash: []const u8) anyerror!rpc.ChildProc,

    pub fn spawn(self: Spawner, alloc: Allocator, agent_id: []const u8, policy_hash: []const u8) !rpc.ChildProc {
        return self.spawn_fn(self.context, alloc, agent_id, policy_hash);
    }

    /// The production spawner: pz's own binary in its child-agent mode.
    pub const real: Spawner = .{ .spawn_fn = realSpawn };

    fn realSpawn(_: ?*const anyopaque, alloc: Allocator, agent_id: []const u8, policy_hash: []const u8) !rpc.ChildProc {
        return rpc.ChildProc.spawnAgent(alloc, agent_id, policy_hash);
    }
};

/// Whether the run's policy allows a child agent with this id.
pub const Gate = struct {
    context: ?*const anyopaque = null,
    allows_fn: *const fn (context: ?*const anyopaque, agent_id: []const u8) bool,

    pub fn allows(self: Gate, agent_id: []const u8) bool {
        return self.allows_fn(self.context, agent_id);
    }
};

/// Whether a NEW launch is refused for the root's reported usage
/// (`subagent_budget.launchBlock`; `subagent-executor.js:5488`, `:5804`).
/// Running children are never touched. `message_fn` returns the refusal text
/// (caller frees) or null when the launch may go ahead.
pub const LaunchGate = struct {
    context: ?*const anyopaque = null,
    message_fn: *const fn (context: ?*const anyopaque, alloc: Allocator) anyerror!?[]u8,

    pub fn message(self: LaunchGate, alloc: Allocator) !?[]u8 {
        return self.message_fn(self.context, alloc);
    }
};

/// The root's reported provider usage (`input`, `output`, `cache_*`,
/// `cost_micro_usd`), read when a launch is checked.
pub const UsageReader = struct {
    context: ?*anyopaque = null,
    read_fn: *const fn (context: ?*anyopaque) anyerror!rpc.Usage,

    pub fn read(self: UsageReader) !rpc.Usage {
        return self.read_fn(self.context);
    }
};

/// The state of a job.
pub const JobState = enum(u8) {
    running,
    done,
    err,
    canceled,

    pub fn terminal(self: JobState) bool {
        return self != .running;
    }

    pub fn name(self: JobState) []const u8 {
        return @tagName(self);
    }

    /// The word the package's `bg_wait` summary uses for this state
    /// (`summarizeTerminalRuns`: "1 complete", "1 failed").
    pub fn summaryWord(self: JobState) []const u8 {
        return switch (self) {
            .done => "complete",
            .err => "failed",
            .canceled => "canceled",
            .running => "running",
        };
    }
};

/// The usage one job reported, in the shape the package's cost report reads a
/// child result (`usageFromValue`, `subagent-cost.js:27-44`): the counters, the
/// cost and the turns. §6 R-06.
pub const JobUsage = struct {
    input: u64 = 0,
    output: u64 = 0,
    cache_read: u64 = 0,
    cache_write: u64 = 0,
    cost_micro_usd: u64 = 0,
    turns: u64 = 0,

    /// `usageHasValue` (`subagent-cost.js:25-27`).
    pub fn hasValue(self: JobUsage) bool {
        return self.input != 0 or self.output != 0 or self.cache_read != 0 or
            self.cache_write != 0 or self.cost_micro_usd != 0 or self.turns != 0;
    }
};

/// One child agent: its task, what it said and how it ended.
pub const Job = struct {
    /// The id the tool hands out: `subagent-1`, `subagent-2`, ...
    id: []u8,
    /// The agent id the child runs under.
    agent_id: []u8,
    /// The model the child runs on, when the caller named one.
    model: ?[]u8 = null,
    /// The task the child works on.
    prompt: []u8,
    /// The request id on the RPC channel.
    request_id: []u8,
    /// How long the run may take (ms).
    timeout_ms: i64 = default_run_timeout_ms,
    /// What the child's responses cost so far, guarded by `output_mu`.
    usage: rpc.Usage = .{},
    /// How many usage frames the child reported: one per assistant message,
    /// which is the `turns` a Pi child result carries for the cost report
    /// (`usageFromValue(msg.usage, 1)`, `subagent-cost.js:52-55`). Guarded by
    /// `output_mu`, like `usage`.
    usage_frames: u64 = 0,
    /// The file the child's output is written to and read back from (P20,
    /// the package's `output`). Null when the caller named none.
    output_path: ?[]u8 = null,
    /// The package's `outputMode` for this job.
    output_mode: OutputMode = .inline_answer,
    /// How the output file looked before the child ran
    /// (`captureSingleOutputSnapshot`, `single-output.js:290-304`).
    output_snapshot: OutputSnapshot = .{},
    /// The file the answer was saved to, when it was (`resolveSingleOutput`,
    /// `single-output.js:341-372`).
    saved_output_path: ?[]u8 = null,
    /// The package's reference line for the saved file
    /// (`formatSavedOutputReference`, `single-output.js:228-242`).
    output_reference: ?[]u8 = null,
    /// Why the answer could not be saved, in the package's words
    /// (`finalizeSingleOutput`, `single-output.js:397-419`).
    output_error: ?[]u8 = null,
    /// Whether the job runs in the background (a `bg_wait` target).
    background: bool = false,
    /// §6 R-07: this child's own watchdog, when the run has one. Created by
    /// the two launch points, freed with the job.
    child_watchdog: ?*anyopaque = null,
    /// P20-A (`/subagents-detach`): set once the user took the run out of the
    /// foreground. A detached run is a background run from then on.
    detached: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    /// P20-A: the cancel source of the foreground tool call, until the run is
    /// detached. The worker reads it under `fg_mu`, and a detach clears it
    /// under the same lock, so a worker never reads a source whose tool call
    /// has returned.
    fg_cancel: ?*tools.CancelSrc = null,
    fg_mu: std.Io.Mutex = .init,
    /// The job's state. The worker thread publishes the terminal state with a
    /// release store; a reader acquires it before it reads the result.
    state: std.atomic.Value(u8) = std.atomic.Value(u8).init(@backingInt(JobState.running)),
    /// The child's final answer. Written before the state becomes terminal.
    result: ?[]u8 = null,
    /// Why the job failed, when it failed.
    err_msg: ?[]u8 = null,
    /// Everything the child wrote, in order.
    output: std.ArrayListUnmanaged(u8) = .empty,
    /// The lock of `output`: the worker writes it, a reader copies it.
    output_mu: std.Io.Mutex = .init,
    /// Limits sent to the child in its RPC run (`toolBudget`,
    /// `checkpointBeforeDeadlineMs`).
    tool_budget: ?budget.ToolBudget = null,
    /// The job's own copy of `tool_budget.block.names`.
    owned_block: ?[]const []const u8 = null,
    checkpoint_ms: ?i64 = null,
    started_ms: i64 = 0,
    ended_ms: ?i64 = null,
    /// Set when the job is asked to stop; the worker sees it between reads.
    stop_requested: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    /// The messages waiting for the child.
    steer_mu: std.Io.Mutex = .init,
    steer_queue: std.ArrayListUnmanaged([]u8) = .empty,
    /// The worker thread of a background job. Null for a foreground job: it
    /// ran in the calling thread.
    thread: ?std.Thread = null,

    pub fn getState(self: *const Job) JobState {
        return @fromBackingInt(@intCast(self.state.load(.acquire)));
    }

    /// True for a job a `bg_wait` may wait for: one that started in the
    /// background, or a foreground run that was detached.
    pub fn isBackground(self: *const Job) bool {
        return self.background or self.detached.load(.acquire);
    }

    /// True while the run is a foreground run that still works: the targets
    /// of `/subagents-detach` (`selectForegroundDetachControl`,
    /// `slash-commands.js:192-205`).
    pub fn isLiveForeground(self: *const Job) bool {
        return !self.isBackground() and !self.getState().terminal();
    }

    /// Records what the child wrote. The worker thread owns the writer.
    fn appendOutput(self: *Job, alloc: Allocator, text: []const u8) void {
        self.output_mu.lockUncancelable(iog.get());
        defer self.output_mu.unlock(iog.get());
        self.output.appendSlice(alloc, text) catch {};
    }

    /// Adds the usage the child reported (`usage` frames); live while it runs.
    pub fn addUsage(self: *Job, u: rpc.Usage) void {
        self.output_mu.lockUncancelable(iog.get());
        defer self.output_mu.unlock(iog.get());
        self.usage.add(u);
        self.usage_frames +|= 1;
    }

    /// The usage the child reported so far.
    pub fn usageSnapshot(self: *Job) rpc.Usage {
        self.output_mu.lockUncancelable(iog.get());
        defer self.output_mu.unlock(iog.get());
        return self.usage;
    }

    /// What a child of this run reported, in the shape `pi-subagents` 0.73.1's
    /// cost report reads a child result (`usageFromValue`,
    /// `subagent-cost.js:27-44`): the counters, the cost and the turns. §6 R-06:
    /// `/subagent-cost` reads pz's own children from here, because a pz child
    /// runs with `--no-session` and so leaves no session entry to collect.
    pub fn usageReport(self: *Job) JobUsage {
        self.output_mu.lockUncancelable(iog.get());
        defer self.output_mu.unlock(iog.get());
        return .{
            .input = self.usage.input,
            .output = self.usage.output,
            .cache_read = self.usage.cache_read,
            .cache_write = self.usage.cache_write,
            .cost_micro_usd = self.usage.cost_micro_usd,
            .turns = self.usage_frames,
        };
    }

    /// A copy of everything the child wrote so far.
    pub fn outputCopy(self: *Job, alloc: Allocator) ![]u8 {
        self.output_mu.lock(iog.get()) catch return error.LockFailed;
        defer self.output_mu.unlock(iog.get());
        return alloc.dupe(u8, self.output.items);
    }

    fn deinit(self: *Job, alloc: Allocator) void {
        alloc.free(self.id);
        alloc.free(self.agent_id);
        if (self.model) |model| alloc.free(model);
        alloc.free(self.prompt);
        alloc.free(self.request_id);
        if (self.output_path) |path| alloc.free(path);
        if (self.saved_output_path) |path| alloc.free(path);
        if (self.output_reference) |message| alloc.free(message);
        if (self.output_error) |message| alloc.free(message);
        if (self.result) |result| alloc.free(result);
        if (self.err_msg) |message| alloc.free(message);
        if (self.owned_block) |own| {
            for (own) |n| if (n.len != 0) alloc.free(n);
            alloc.free(own);
        }
        self.output.deinit(alloc);
        for (self.steer_queue.items) |text| alloc.free(text);
        self.steer_queue.deinit(alloc);
    }

    fn finishErr(self: *Job, alloc: Allocator, err: anyerror) void {
        self.err_msg = std.fmt.allocPrint(alloc, "{s}", .{@errorName(err)}) catch null;
        self.publish(.err);
    }

    /// Publishes the terminal state. Everything the job holds is written
    /// before this, so a reader that sees the state sees the result.
    fn publish(self: *Job, state: JobState) void {
        self.ended_ms = iog.unixMilli();
        self.state.store(@backingInt(state), .release);
    }
};

/// The verdict of the package's watchdog launch rules on one launch
/// (`rules.js:52-64`): `block` refuses it with the package's line, a warning
/// lets it start and says why.
pub const RuleVerdict = struct {
    /// True for `rules?.action === "block"` (`rules.js:60`).
    blocked: bool,
    /// The package's text: `Launch blocked by subagents.watchdog.rules: …` for
    /// a block, the warning with its evidence and recommended action
    /// (`ruleViolationWarning`, `warning-format.js`) for a warn. Owned by the
    /// run's allocator.
    text: []u8,
};

/// The launch rules a run checks (§6 R-15). The package applies them to every
/// launch (`rules.js:55-64`), so they sit in `Run`, which both the `subagent`
/// tool and `/run` build their children through, rather than in one caller.
pub const LaunchRules = struct {
    context: ?*anyopaque = null,
    /// `evaluateLaunchRule` over the run's settings: null lets the launch go on.
    /// The text of a verdict is allocated with the allocator it is given.
    check_fn: *const fn (context: ?*anyopaque, alloc: Allocator, agent: []const u8, model: ?[]const u8) anyerror!?RuleVerdict,
    /// Frees `context` when the run ends.
    deinit_fn: ?*const fn (alloc: Allocator, context: ?*anyopaque) void = null,
};

/// The per-child watchdog a run carries (§6 R-07). `pi-subagents` 0.73.1
/// registers one child runtime per launched child (`register-child.js:74-123`)
/// and folds its `subagent.watchdog.status` events into the child's stream
/// (`child-status.js`). `src/app/` owns that runtime
/// (`subagent_watchdog.zig` `ChildWatchdog`), so this file names no `app` type:
/// the run carries the seam, the way `LaunchRules` carries the launch rules.
pub const ChildWatchdog = struct {
    context: ?*anyopaque = null,
    /// Builds the child's runtime before the child starts
    /// (`register-child.js:74-82`, `session_start`). Null means the settings
    /// give this child no watchdog (`resolveChildWatchdogConfig`,
    /// `child-status.js:6-30`).
    start_fn: *const fn (context: ?*anyopaque, alloc: Allocator, job: *Job) anyerror!?*anyopaque,
    /// The child's boundary: the parent hands over what the child wrote and the
    /// runtime reviews it (`register-child.js:104-114`, `agent_end`).
    boundary_fn: *const fn (context: ?*anyopaque, handle: *anyopaque, feed: []const u8) void,
    /// `session_shutdown` (`register-child.js:119-123`): the child is gone, so
    /// its runtime takes no further findings.
    stop_fn: *const fn (context: ?*anyopaque, handle: *anyopaque) void,
    /// Frees one child's runtime with the job that owned it.
    destroy_fn: *const fn (context: ?*anyopaque, alloc: Allocator, handle: *anyopaque) void,
    /// Frees the seam itself when the run ends.
    deinit_fn: ?*const fn (context: ?*anyopaque) void = null,
};

/// The outcome of a wait.
pub const WaitResult = struct {    job: *Job,
    state: JobState,
    /// True when the job was still running when the time was up.
    timed_out: bool,
};

/// The outcome of a foreground run.
pub const ForegroundResult = struct {
    /// The child's final answer, owned by the run's allocator.
    text: []u8,
    /// Everything the child wrote, owned by the run's allocator.
    output: []u8,
    state: JobState,
    /// Why the run failed, when it failed.
    err_msg: ?[]u8 = null,
    /// The file the answer was saved to, owned by the run's allocator.
    saved_output_path: ?[]u8 = null,
    /// The package's reference line for the saved file, owned by the run's
    /// allocator.
    output_reference: ?[]u8 = null,
    /// Why the answer could not be saved, owned by the run's allocator.
    output_error: ?[]u8 = null,
    /// The output mode the run was asked for.
    output_mode: OutputMode = .inline_answer,
    /// P20-A: the run was detached (`/subagents-detach`) before the child
    /// answered. The child keeps working as a background job: `text` and
    /// `output` are empty, `job_id` names the job to wait for.
    detached: bool = false,
    /// The id of the job, borrowed from the run.
    job_id: []const u8 = "",
};

/// The jobs of one run: the subagent tools of row P20.
pub const Run = struct {
    alloc: Allocator,
    spawner: Spawner,
    policy_hash: []const u8,
    /// Whether the run's policy allows a child agent. Null allows every one.
    gate: ?Gate = null,
    /// The root's usage-budget refusal of a new launch. Null never refuses.
    launch_gate: ?LaunchGate = null,
    /// §6 R-15: the package's watchdog launch rules (`rules.js`), checked in
    /// `newJob` — the path `runForeground` and `spawnBackground` share — so the
    /// `subagent` tool obeys them as `/run` does. Null applies no rules.
    rules: ?LaunchRules = null,
    /// The rules' verdict on the last launch attempt, kept until
    /// `takeRuleVerdict` reads it: that is how a block's text and a warning
    /// reach the answer. Owned by the run's allocator.
    pending_rule: ?RuleVerdict = null,
    /// §6 R-07: the package's per-child watchdog (`register-child.js`), built
    /// for every launched child. Null leaves children unwatched.
    child_watchdog: ?ChildWatchdog = null,
    /// What the root's own provider calls have used so far; the `usageBudget`
    /// of a call is checked against this plus the children's usage. Null
    /// counts the children alone.
    usage_reader: ?UsageReader = null,
    /// The jobs of this run, in the order they started.
    mu: std.Io.Mutex = .init,
    jobs: std.ArrayListUnmanaged(*Job) = .empty,
    next_id: u64 = 1,
    /// How many children this run started: the package's spawn ledger
    /// (`state.subagentSpawns.count`, `spawn-budget.js:7-24`).
    spawn_count: u64 = 0,
    /// The most children the run may start
    /// (`maxSubagentSpawnsPerSession`, `spawn-budget.js:60-66`). Null is no
    /// limit.
    max_spawns: ?u64 = null,
    /// The most background children that may run at once
    /// (`maxActiveAsyncRunsPerSession`, `active-async-capacity.js`). Null is no
    /// limit.
    max_active_async: ?u64 = null,

    pub fn init(alloc: Allocator, spawner: Spawner, policy_hash: []const u8) Run {
        return .{
            .alloc = alloc,
            .spawner = spawner,
            .policy_hash = policy_hash,
        };
    }

    /// Stops every running job, joins the worker threads and frees the jobs.
    /// Every child of the run is dead when this returns.
    pub fn deinit(self: *Run) void {
        for (self.jobs.items) |job| job.stop_requested.store(true, .release);
        for (self.jobs.items) |job| {
            if (job.thread) |thread| {
                thread.join();
                job.thread = null;
            }
        }
        for (self.jobs.items) |job| {
            if (self.child_watchdog) |seam| {
                if (job.child_watchdog) |handle| {
                    seam.stop_fn(seam.context, handle);
                    seam.destroy_fn(seam.context, self.alloc, handle);
                    job.child_watchdog = null;
                }
            }
            job.deinit(self.alloc);
            self.alloc.destroy(job);
        }
        self.jobs.deinit(self.alloc);
        if (self.child_watchdog) |seam| if (seam.deinit_fn) |release| release(seam.context);
        self.child_watchdog = null;
        if (self.pending_rule) |verdict| self.alloc.free(verdict.text);
        if (self.rules) |rules| if (rules.deinit_fn) |release| release(self.alloc, rules.context);
        self.* = undefined;
    }

    /// The rules' verdict on the run's last launch attempt, which the caller
    /// takes and frees (`takeRuleVerdict().?.text`): the block's text, or the
    /// warning a `warn` action carries (`rules.js:55-64`).
    pub fn takeRuleVerdict(self: *Run) ?RuleVerdict {
        self.mu.lockUncancelable(iog.get());
        defer self.mu.unlock(iog.get());
        const verdict = self.pending_rule;
        self.pending_rule = null;
        return verdict;
    }

    /// `applyWatchdogLaunchRules` (`rules.js:52-64`) before a child starts: a
    /// `block` refuses the launch, a `warn` lets it go on and leaves its text
    /// for the caller. The lookup frees any verdict nobody read, so a long run
    /// keeps none.
    fn checkRules(self: *Run, args: SubagentArgs) anyerror!void {
        const rules = self.rules orelse return;
        self.dropRuleVerdict();
        const verdict = (rules.check_fn(rules.context, self.alloc, args.agentId(), args.model) catch return) orelse return;
        self.mu.lock(iog.get()) catch {
            self.alloc.free(verdict.text);
            return error.LockFailed;
        };
        self.pending_rule = verdict;
        self.mu.unlock(iog.get());
        if (verdict.blocked) return error.LaunchRuleBlocked;
    }

    fn dropRuleVerdict(self: *Run) void {
        self.mu.lockUncancelable(iog.get());
        const previous = self.pending_rule;
        self.pending_rule = null;
        self.mu.unlock(iog.get());
        if (previous) |verdict| self.alloc.free(verdict.text);
    }

    /// The jobs of this run, oldest first. The slices are borrowed.
    pub fn jobList(self: *Run) []const *Job {
        return self.jobs.items;
    }

    /// §6 R-07: builds the child's watchdog before the child starts
    /// (`register-child.js:74-82`). A null handle leaves the child unwatched,
    /// which is how the settings say a child has no watchdog
    /// (`resolveChildWatchdogConfig`, `child-status.js:6-30`).
    fn startChildWatchdog(self: *Run, job: *Job) void {
        const seam = self.child_watchdog orelse return;
        job.child_watchdog = seam.start_fn(seam.context, self.alloc, job) catch null;
    }

    /// §6 R-07: the child's boundary, before the job publishes its terminal
    /// state. The package's child reviews its own `agent_end` delta
    /// (`register-child.js:104-114`); pz's child reports what it wrote over the
    /// RPC, so that text is the feed.
    fn boundaryChildWatchdog(self: *Run, job: *Job) void {
        const seam = self.child_watchdog orelse return;
        const handle = job.child_watchdog orelse return;
        const feed = job.outputCopy(self.alloc) catch {
            seam.boundary_fn(seam.context, handle, "");
            return;
        };
        defer self.alloc.free(feed);
        seam.boundary_fn(seam.context, handle, feed);
    }

    /// A copy of the job list, taken under the run's lock: the jobs of a
    /// run grow while the tool calls run, so a reader on another thread (a
    /// slash command) takes this instead of `jobList`. The caller frees the
    /// slice with `alloc`; the jobs stay the run's.
    pub fn snapshotJobs(self: *Run, alloc: Allocator) Allocator.Error![]*Job {
        self.mu.lockUncancelable(iog.get());
        defer self.mu.unlock(iog.get());
        return alloc.dupe(*Job, self.jobs.items);
    }

    /// The job with this id, or null.
    pub fn findJob(self: *Run, job_id: []const u8) ?*Job {
        self.mu.lockUncancelable(iog.get());
        defer self.mu.unlock(iog.get());
        for (self.jobs.items) |job| {
            if (std.mem.eql(u8, job.id, job_id)) return job;
        }
        return null;
    }

    /// Runs the child in the calling thread and waits for its answer.
    ///
    /// `cancel` is the tool call's cancel source: when it is cancelled the
    /// child is stopped and killed before this returns.
    pub fn runForeground(self: *Run, args: SubagentArgs, cancel: ?*tools.CancelSrc) !ForegroundResult {
        const job = try self.newJob(args, false);
        // §6 R-07: the child's own watchdog, from the settings as they are at
        // its launch (`register-child.js:74-82`).
        self.startChildWatchdog(job);
        // P20-A: the child is driven by a worker thread, and this thread waits
        // for it, so that `/subagents-detach` can hand the run over to the
        // background while the tool call returns. The worker reads the tool
        // call's cancel source until the run is detached.
        job.fg_cancel = cancel;
        const ctx = try self.alloc.create(WorkerCtx);
        ctx.* = .{ .run = self, .job = job };
        const worker = std.Thread.spawn(.{}, workerMain, .{ctx}) catch |err| {
            self.alloc.destroy(ctx);
            job.finishErr(self.alloc, err);
            return err;
        };
        job.thread = worker;
        while (!job.detached.load(.acquire) and !job.getState().terminal()) iog.sleepNs(wait_poll_ns) catch {};
        if (job.detached.load(.acquire)) {
            // The worker keeps the child; the run joins it when it ends.
            return .{
                .text = try self.alloc.dupe(u8, ""),
                .output = try self.alloc.dupe(u8, ""),
                .state = .running,
                .detached = true,
                .job_id = job.id,
            };
        }
        worker.join();
        job.thread = null;
        const state = job.getState();
        const text = self.alloc.dupe(u8, job.result orelse "") catch return error.OutOfMemory;
        errdefer self.alloc.free(text);
        const output = job.outputCopy(self.alloc) catch return error.OutOfMemory;
        errdefer self.alloc.free(output);
        var err_msg: ?[]u8 = null;
        if (job.err_msg) |message| {
            err_msg = self.alloc.dupe(u8, message) catch return error.OutOfMemory;
        }
        var saved_path: ?[]u8 = null;
        if (job.saved_output_path) |path| saved_path = self.alloc.dupe(u8, path) catch return error.OutOfMemory;
        errdefer if (saved_path) |path| self.alloc.free(path);
        var reference: ?[]u8 = null;
        if (job.output_reference) |message| reference = self.alloc.dupe(u8, message) catch return error.OutOfMemory;
        errdefer if (reference) |message| self.alloc.free(message);
        var save_error: ?[]u8 = null;
        if (job.output_error) |message| save_error = self.alloc.dupe(u8, message) catch return error.OutOfMemory;
        return .{
            .text = text,
            .output = output,
            .state = state,
            .err_msg = err_msg,
            .saved_output_path = saved_path,
            .output_reference = reference,
            .output_error = save_error,
            .output_mode = job.output_mode,
        };
    }

    /// Starts the child in the background and returns the job id. The id is
    /// borrowed from the job; the caller copies it when it needs to keep it.
    pub fn spawnBackground(self: *Run, args: SubagentArgs) ![]const u8 {
        const job = try self.newJob(args, true);
        // §6 R-07: a background child gets the same watchdog as a foreground
        // one.
        self.startChildWatchdog(job);
        const ctx = try self.alloc.create(WorkerCtx);
        errdefer self.alloc.destroy(ctx);
        ctx.* = .{ .run = self, .job = job };
        job.thread = try std.Thread.spawn(.{}, workerMain, .{ctx});
        return job.id;
    }

    /// Waits for a background job, up to `timeout_ms`.
    pub fn wait(self: *Run, job_id: []const u8, timeout_ms: i64) !WaitResult {
        const job = self.findJob(job_id) orelse return error.UnknownJob;
        if (!job.isBackground()) return error.NotBackground;
        const deadline = iog.unixMilli() + timeout_ms;
        while (true) {
            const state = job.getState();
            if (state.terminal()) return .{ .job = job, .state = state, .timed_out = false };
            if (iog.unixMilli() >= deadline) return .{ .job = job, .state = state, .timed_out = true };
            iog.sleepNs(wait_poll_ns) catch {};
        }
    }

    /// Waits for every background job of the run, up to `timeout_ms`.
    ///
    /// The outcome is the list of the jobs that were waited for, the ones
    /// that finished and the ones that are still running.
    pub fn waitAll(self: *Run, timeout_ms: i64) !WaitAllResult {
        const started = iog.unixMilli();
        const deadline = started + timeout_ms;
        var waited: std.ArrayListUnmanaged(*Job) = .empty;
        errdefer waited.deinit(self.alloc);
        for (self.jobList()) |job| {
            if (!job.isBackground()) continue;
            try waited.append(self.alloc, job);
        }
        while (true) {
            var running = false;
            for (waited.items) |job| {
                if (!job.getState().terminal()) running = true;
            }
            if (!running) break;
            if (iog.unixMilli() >= deadline) break;
            iog.sleepNs(wait_poll_ns) catch {};
        }
        var finished: usize = 0;
        for (waited.items) |job| {
            if (job.getState().terminal()) finished += 1;
        }
        return .{
            .jobs = waited.items,
            .finished = finished,
            .elapsed_ms = iog.unixMilli() - started,
            .timed_out = finished < waited.items.len,
        };
    }

    /// Hands a message to a running job's child. The child takes the message
    /// into account and keeps working.
    pub fn steer(self: *Run, job_id: []const u8, text: []const u8) !void {
        if (text.len == 0) return error.InvalidArgs;
        const job = self.findJob(job_id) orelse return error.UnknownJob;
        if (job.getState() != .running) return error.NotRunning;
        const copy = try self.alloc.dupe(u8, text);
        errdefer self.alloc.free(copy);
        job.steer_mu.lock(iog.get()) catch return error.LockFailed;
        defer job.steer_mu.unlock(iog.get());
        try job.steer_queue.append(self.alloc, copy);
    }

    /// P20-A, `/subagents-detach`: takes a running foreground run out of the
    /// foreground without terminating its child. The tool call that waits
    /// for it returns the detach receipt, and the job is a background job
    /// (a `bg_wait` target) from then on. Returns false when the run cannot
    /// be detached: it is unknown, it already ended or was detached, it
    /// started in the background, or its tool call was cancelled
    /// (`detachForeground`, `execution.js:491-535`).
    pub fn detach(self: *Run, job_id: []const u8) bool {
        const job = self.findJob(job_id) orelse return false;
        job.fg_mu.lockUncancelable(iog.get());
        defer job.fg_mu.unlock(iog.get());
        if (!job.isLiveForeground()) return false;
        if (job.fg_cancel) |source| {
            if (source.isCanceled()) return false;
        }
        job.fg_cancel = null;
        job.detached.store(true, .release);
        return true;
    }

    /// Asks a running job's child to stop. The worker ends the run and the
    /// child is killed.
    pub fn stop(self: *Run, job_id: []const u8) !void {
        const job = self.findJob(job_id) orelse return error.UnknownJob;
        job.stop_requested.store(true, .release);
    }

    /// How many children this run started (`getSpawnBudgetSnapshot`'s `used`,
    /// `spawn-budget.js:25-40`).
    pub fn spawnCount(self: *Run) u64 {
        self.mu.lockUncancelable(iog.get());
        defer self.mu.unlock(iog.get());
        return self.spawn_count;
    }

    /// The background children running now: the slots the package's
    /// `getActiveAsyncCapacitySnapshot` counts as `used`.
    pub fn activeAsync(self: *Run) u64 {
        self.mu.lockUncancelable(iog.get());
        defer self.mu.unlock(iog.get());
        return self.activeAsyncLocked();
    }

    fn activeAsyncLocked(self: *Run) u64 {
        var used: u64 = 0;
        for (self.jobs.items) |job| {
            if (job.background and !job.getState().terminal()) used += 1;
        }
        return used;
    }

    /// The refusal text for `ub` against the parent's reported usage and
    /// every child's so far (completed and live); null lets a launch go on.
    /// Needs `mu` held.
    fn usageBlockLocked(self: *Run, alloc: Allocator, ub: budget.UsageBudget) !?[]u8 {
        var total: rpc.Usage = .{};
        if (self.usage_reader) |reader| total.add(try reader.read());
        for (self.jobs.items) |job| total.add(job.usageSnapshot());
        return budget.launchBlock(alloc, ub, .{
            .input_tokens = total.input,
            .output_tokens = total.output,
            .cost_usd = @as(f64, @floatFromInt(total.cost_micro_usd)) / 1_000_000.0,
        });
    }

    /// The usage-budget refusal text of a call, for the tool's answer.
    pub fn usageBlock(self: *Run, alloc: Allocator, ub: budget.UsageBudget) !?[]u8 {
        self.mu.lock(iog.get()) catch return error.LockFailed;
        defer self.mu.unlock(iog.get());
        return self.usageBlockLocked(alloc, ub);
    }

    fn newJob(self: *Run, args: SubagentArgs, background: bool) !*Job {
        // §6 R-15: the package checks its launch rules before the child starts
        // (`rules.js:55-64`), so the block leaves no job behind.
        try self.checkRules(args);
        if (self.gate) |gate| {
            if (!gate.allows(args.agentId())) return error.PolicyDenied;
        }
        if (self.launch_gate) |lg| {
            if (lg.message(self.alloc) catch return error.OutOfMemory) |text| {
                self.alloc.free(text);
                return error.UsageBudgetExhausted;
            }
        }
        // The id and the job list are the run's: one lock for both, so two
        // jobs never share an id.
        self.mu.lock(iog.get()) catch return error.LockFailed;
        defer self.mu.unlock(iog.get());
        // The call's own `usageBudget` gates this NEW launch against the
        // root's reported usage plus every child's; running jobs are kept.
        if (args.usage_budget) |ub| {
            if (try self.usageBlockLocked(self.alloc, ub)) |text| {
                self.alloc.free(text);
                return error.UsageBudgetExhausted;
            }
        }
        // The session's spawn budget (`preflightSpawnBudget`,
        // `spawn-budget.js:60-70`) and its active async capacity
        // (`ActiveAsyncCapacityError`, `active-async-capacity.js:20-25`).
        if (self.max_spawns) |max| {
            if (self.spawn_count >= max) return error.SpawnLimit;
        }
        if (background) {
            if (self.max_active_async) |max| {
                if (self.activeAsyncLocked() >= max) return error.AsyncCapacity;
            }
        }
        const job = try self.alloc.create(Job);
        errdefer self.alloc.destroy(job);
        job.* = .{
            .id = "",
            .agent_id = "",
            .prompt = "",
            .request_id = "",
            .timeout_ms = args.timeout_ms,
            .tool_budget = args.tool_budget,
            .checkpoint_ms = args.checkpoint_ms,
            .background = background,
            .started_ms = iog.unixMilli(),
        };
        // From here the job owns its slices: a failure frees them.
        errdefer job.deinit(self.alloc);
        job.id = try std.fmt.allocPrint(self.alloc, "subagent-{d}", .{self.next_id});
        self.next_id += 1;
        // `block.names` lives in the call's scratch arena, which ends with the
        // call: the job keeps its own copy (freed in `Job.deinit`).
        if (args.tool_budget) |tb| switch (tb.block) {
            .names => |names| {
                const own = try self.alloc.alloc([]const u8, names.len);
                job.owned_block = own;
                for (own) |*slot| slot.* = "";
                for (names, 0..) |n, i| own[i] = try self.alloc.dupe(u8, n);
                job.tool_budget.?.block = .{ .names = own };
            },
            .all => {},
        };
        job.agent_id = try self.alloc.dupe(u8, args.agentId());
        job.prompt = try self.alloc.dupe(u8, args.task);
        job.request_id = try self.alloc.dupe(u8, "subagent-0");
        if (args.model) |model| job.model = try self.alloc.dupe(u8, model);
        if (args.output_path) |path| {
            job.output_path = try self.alloc.dupe(u8, path);
            job.output_mode = args.output_mode;
            job.output_snapshot = captureOutputSnapshot(path);
        }
        try self.jobs.append(self.alloc, job);
        self.spawn_count += 1;
        return job;
    }
};

/// The package's refusal of a launch past the session's spawn limit
/// (`preflightSpawnBudget`, `spawn-budget.js:62-67`).
pub fn spawnLimitText(alloc: Allocator, used: u64, limit: u64, requested: u64) ![]u8 {
    const remaining = if (limit > used) limit - used else 0;
    return std.fmt.allocPrint(alloc, "Subagent spawn limit reached for this session ({d}/{d} used, {d} requested). {d} remaining; the declared run cannot fit, so no children were started. Grant budget explicitly from the root interactive session or start a new session.", .{ used, limit, requested, remaining });
}

/// The package's refusal of a background launch past the session's active
/// async capacity (`ActiveAsyncCapacityError`, `active-async-capacity.js:20-25`).
pub fn asyncCapacityText(alloc: Allocator, used: u64, limit: u64) ![]u8 {
    return std.fmt.allocPrint(alloc, "Active async run capacity exhausted: {d}/{d} used.", .{ used, limit });
}

/// The outcome of a wait for every background job of a run.
pub const WaitAllResult = struct {
    /// The jobs that were waited for. The slice is borrowed.
    jobs: []const *Job,
    /// How many of them finished.
    finished: usize,
    /// How long the wait took (ms).
    elapsed_ms: i64,
    /// True when the time was up before every job finished.
    timed_out: bool,
};

/// How often a wait checks whether the job is done (ns).
const wait_poll_ns: u64 = 5 * std.time.ns_per_ms;

// ---------------------------------------------------------------------------
// The output contract (`single-output.js`)
// ---------------------------------------------------------------------------

/// How the output file looked before the child ran
/// (`captureSingleOutputSnapshot`, `single-output.js:290-304`).
pub const OutputSnapshot = struct {
    exists: bool = false,
    size: u64 = 0,
    mtime_ns: i128 = 0,
};

/// `captureSingleOutputSnapshot` (`single-output.js:290-304`): the size and
/// modification time of the output file, or `exists = false` when there is no
/// file yet.
pub fn captureOutputSnapshot(path: []const u8) OutputSnapshot {
    const stat = std.Io.Dir.cwd().statFile(iog.get(), path, .{}) catch return .{};
    return .{ .exists = true, .size = stat.size, .mtime_ns = stat.mtime.nanoseconds };
}

/// `inspectSingleOutputChange` (`single-output.js:306-325`): whether the file
/// is new or changed since the snapshot.
fn outputChangedSince(snapshot: OutputSnapshot, path: []const u8) bool {
    const now = captureOutputSnapshot(path);
    if (!now.exists) return false;
    if (!snapshot.exists) return true;
    return now.size != snapshot.size or now.mtime_ns != snapshot.mtime_ns;
}

/// `countLines` (`single-output.js:205-212`): the newline sequences of the
/// text, plus one — unless the text ends with `\r\n`, which is one line.
fn countLines(text: []const u8) usize {
    var lines: usize = 0;
    var index: usize = 0;
    while (index < text.len) {
        if (text[index] == '\r') {
            lines += 1;
            index += if (index + 1 < text.len and text[index + 1] == '\n') 2 else 1;
            continue;
        }
        if (text[index] == '\n') {
            lines += 1;
            index += 1;
            continue;
        }
        index += 1;
    }
    if (std.mem.endsWith(u8, text, "\r\n")) return lines;
    return lines + 1;
}

/// `formatByteSize` (`single-output.js:214-226`): `512 B`, `1.5 KB`.
fn formatByteSize(a: Allocator, bytes: usize) ![]u8 {
    if (bytes < 1024) return std.fmt.allocPrint(a, "{d} B", .{bytes});
    const units = [_][]const u8{ "KB", "MB", "GB", "TB" };
    var value: f64 = @floatFromInt(bytes);
    value /= 1024;
    var unit: usize = 0;
    while (value >= 1024 and unit + 1 < units.len) : (unit += 1) value /= 1024;
    return std.fmt.allocPrint(a, "{d:.1} {s}", .{ value, units[unit] });
}

/// `formatSavedOutputReference` (`single-output.js:228-242`): the message a run
/// shows for a file it saved, in the package's words.
pub fn savedOutputReference(a: Allocator, path: []const u8, full_output: []const u8) ![]u8 {
    const bytes = try formatByteSize(a, full_output.len);
    defer a.free(bytes);
    const lines = countLines(full_output);
    return std.fmt.allocPrint(a, "Output saved to: {s} ({s}, {d} {s}). Read this file if needed.", .{
        path,
        bytes,
        lines,
        if (lines == 1) "line" else "lines",
    });
}

/// `finalizeSingleOutput` (`single-output.js:397-419`): what a run shows.
///
/// A saved file's reference follows the child's answer unless the answer
/// already carries it; a `file-only` run shows the reference alone; a failed
/// save names the file and the error under the answer.
pub fn finalizeOutput(
    a: Allocator,
    answer: []const u8,
    output_path: ?[]const u8,
    output_mode: OutputMode,
    saved_path: ?[]const u8,
    reference: ?[]const u8,
    save_error: ?[]const u8,
) ![]u8 {
    if (saved_path != null) {
        if (reference) |message| {
            if (output_mode == .file_only) return a.dupe(u8, message);
            if (std.mem.indexOf(u8, answer, message) != null) return a.dupe(u8, answer);
            return std.fmt.allocPrint(a, "{s}\n\n{s}", .{ answer, message });
        }
    }
    const path = output_path orelse return a.dupe(u8, answer);
    const reason = save_error orelse return a.dupe(u8, answer);
    return std.fmt.allocPrint(a, "{s}\n\nOutput file error: {s}\n{s}", .{ answer, path, reason });
}

/// `resolveSingleOutput` (`single-output.js:341-372`), for a finished child:
/// a file the child wrote is read back as the run's output, and otherwise the
/// child's answer is written to the path. Records the file and the reference
/// the display uses, or why the answer could not be saved.
fn applyOutput(alloc: Allocator, job: *Job, answer: []const u8) void {
    const path = job.output_path orelse return;
    var full: []const u8 = answer;
    var owned: ?[]u8 = null;
    defer if (owned) |bytes| alloc.free(bytes);
    if (outputChangedSince(job.output_snapshot, path)) {
        const bytes = iog.openFileAbsolute(path, .{ .mode = .read_only }) catch |err| {
            job.output_error = std.fmt.allocPrint(alloc, "Failed to read changed output file: {s}", .{@errorName(err)}) catch null;
            return;
        };
        defer iog.close(bytes);
        owned = iog.readFileAllocHandle(alloc, bytes, 64 * 1024 * 1024) catch |err| {
            job.output_error = std.fmt.allocPrint(alloc, "Failed to read changed output file: {s}", .{@errorName(err)}) catch null;
            return;
        };
        full = owned.?;
    } else {
        // The parent saves the answer itself: the directory first, the way the
        // package's `persistSingleOutput` does (`single-output.js:327-340`).
        if (std.fs.path.dirname(path)) |dir| {
            fs_secure.ensureDirPath(dir) catch |err| {
                job.output_error = std.fmt.allocPrint(alloc, "{s}", .{@errorName(err)}) catch null;
                return;
            };
        }
        const file = iog.createFileAbsolute(path, .{ .truncate = true }) catch |err| {
            job.output_error = std.fmt.allocPrint(alloc, "{s}", .{@errorName(err)}) catch null;
            return;
        };
        iog.fileWriteAll(file, full) catch |err| {
            iog.close(file);
            job.output_error = std.fmt.allocPrint(alloc, "{s}", .{@errorName(err)}) catch null;
            return;
        };
        iog.close(file);
    }
    job.saved_output_path = alloc.dupe(u8, path) catch return;
    job.output_reference = savedOutputReference(alloc, path, full) catch null;
}

/// What the controlled run asks while the child works.
const Control = struct {
    run: *Run,
    job: *Job,
    /// The message the run is sending to the child right now. It is owned
    /// until the next one replaces it.
    pending: ?[]u8 = null,
    control: rpc.RunControl = .{ .vt = &Bind.vt },

    const Bind = rpc.RunControl.Bind(Control, isCanceled, takeSteer);

    fn isCanceled(self: *Control) bool {
        if (self.job.stop_requested.load(.acquire)) return true;
        // The foreground tool call's cancel source, until the run is detached
        // (`Run.detach` clears it under the same lock).
        self.job.fg_mu.lockUncancelable(iog.get());
        defer self.job.fg_mu.unlock(iog.get());
        if (self.job.fg_cancel) |source| return source.isCanceled();
        return false;
    }

    fn takeSteer(self: *Control) ?[]const u8 {
        self.job.steer_mu.lockUncancelable(iog.get());
        defer self.job.steer_mu.unlock(iog.get());
        if (self.job.steer_queue.items.len == 0) return null;
        if (self.pending) |text| {
            self.run.alloc.free(text);
            self.pending = null;
        }
        const text = self.job.steer_queue.orderedRemove(0);
        self.pending = text;
        return text;
    }

    fn deinit(self: *Control) void {
        if (self.pending) |text| {
            self.run.alloc.free(text);
            self.pending = null;
        }
    }
};

/// The worker of a job: a background job, or the foreground run whose tool
/// call waits for it.
const WorkerCtx = struct {
    run: *Run,
    job: *Job,
};

fn workerMain(ctx: *WorkerCtx) void {
    defer ctx.run.alloc.destroy(ctx);
    var control = Control{ .run = ctx.run, .job = ctx.job };
    drive(ctx.run, ctx.job, &control);
}

/// What the child did, before it is copied out of the child's arena.
const Outcome = struct {
    state: JobState,
    /// The child's answer, borrowed from the child.
    text: []const u8 = "",
    /// The child's error, borrowed from the child.
    code: []const u8 = "",
    message: []const u8 = "",
};

/// Runs the child to completion and records what it said in the job.
///
/// The child is killed when this returns: `ChildProc.deinit` closes the pipes,
/// kills the process group (on Windows the job object kills the tree) and
/// waits for it. That is the cleanup on cancel, on stop and on exit.
fn drive(run: *Run, job: *Job, control: *Control) void {
    defer control.deinit();
    var child = run.spawner.spawn(run.alloc, job.agent_id, run.policy_hash) catch |err| {
        job.finishErr(run.alloc, err);
        return;
    };

    // The answer is copied out of the child's arena, the child is killed, and
    // only then does the job publish its terminal state: a waiter that sees
    // the state knows that the child is gone.
    var outcome: Outcome = .{ .state = .err, .message = "the child agent failed" };
    defer {
        var text: ?[]u8 = null;
        var message: ?[]u8 = null;
        switch (outcome.state) {
            .done => text = run.alloc.dupe(u8, outcome.text) catch null,
            .canceled => {},
            else => message = std.fmt.allocPrint(run.alloc, "{s}: {s}", .{ outcome.code, outcome.message }) catch null,
        }
        child.deinit();
        // §6 R-07: the child is gone, so its own watchdog gets the boundary
        // (`register-child.js:104-114`) before the job publishes its state.
        run.boundaryChildWatchdog(job);
        if (text) |answer| {
            job.result = answer;
            // The package's output contract runs on a child that finished
            // (`execution.js:1471-1494`): the file the child wrote is read
            // back, or the answer is saved, and the display gets the
            // reference.
            applyOutput(run.alloc, job, answer);
            job.publish(.done);
        } else if (message) |why| {
            job.err_msg = why;
            job.publish(.err);
        } else {
            job.publish(outcome.state);
        }
    }

    _ = child.connect() catch |err| {
        outcome = .{ .state = .err, .message = @errorName(err) };
        return;
    };

    var sink = ProgressSink{ .job = job, .alloc = run.alloc };
    var ps = rpc.ProgressStream.init(&child.stub, job.agent_id, &sink.cb);

    const res = child.runReqControlled(
        .{
            .id = job.request_id,
            .prompt = job.prompt,
            .profile = job.agent_id,
            .model = job.model,
            .tool_budget_hard = if (job.tool_budget) |b| b.hard else null,
            .tool_budget_soft = if (job.tool_budget) |b| b.soft else null,
            .tool_budget_block = if (job.tool_budget) |b| b.block else null,
            .deadline_ms = job.timeout_ms,
            .checkpoint_ms = job.checkpoint_ms,
        },
        job.timeout_ms,
        &ps,
        &control.control,
    ) catch |err| {
        outcome = .{ .state = .err, .message = @errorName(err) };
        return;
    };

    if (res.err) |rpc_err| {
        outcome = .{ .state = .err, .code = rpc_err.code, .message = rpc_err.message };
        return;
    }
    const done = res.done orelse {
        outcome = .{ .state = .err, .message = "the child agent sent no terminal frame" };
        return;
    };
    switch (done.stop) {
        .done => outcome = .{ .state = .done, .text = if (res.out) |out| out.text else "" },
        .canceled => outcome = .{ .state = .canceled },
        .err => outcome = .{ .state = .err, .message = "the child agent stopped with an error" },
    }
}

/// Records what the child writes while it works.
const ProgressSink = struct {
    job: *Job,
    alloc: Allocator,
    cb: rpc.ProgressCb = .{ .vt = &Bind.vt },

    const Bind = rpc.ProgressCb.Bind(ProgressSink, push);

    fn push(self: *ProgressSink, ev: rpc.ProgressEvent) void {
        switch (ev) {
            .out => |out| self.job.appendOutput(self.alloc, out.text),
            .usage => |u| self.job.addUsage(u),
            else => {},
        }
    }
};

// ---------------------------------------------------------------------------
// The result texts
// ---------------------------------------------------------------------------

/// The text of a duration, the way the package's `formatDuration` writes it:
/// `250ms`, `1.2s`, `3m4s`.
pub fn formatDuration(alloc: Allocator, ms: i64) ![]u8 {
    if (ms < 1000) return std.fmt.allocPrint(alloc, "{d}ms", .{ms});
    if (ms < 60_000) return std.fmt.allocPrint(alloc, "{d:.1}s", .{@as(f64, @floatFromInt(ms)) / 1000.0});
    return std.fmt.allocPrint(alloc, "{d}m{d}s", .{ @divTrunc(ms, 60_000), @divTrunc(@rem(ms, 60_000), 1000) });
}

/// The text of a failed child, in the package's shape: the error, and what
/// the child wrote below it (`formatFailedSingleRunOutput`).
pub fn failedRunText(alloc: Allocator, message: []const u8, output: []const u8) ![]u8 {
    const trimmed = std.mem.trim(u8, output, " \t\r\n");
    if (trimmed.len == 0) return alloc.dupe(u8, message);
    if (std.mem.eql(u8, trimmed, std.mem.trim(u8, message, " \t\r\n"))) return alloc.dupe(u8, message);
    return std.fmt.allocPrint(alloc, "{s}\n\nOutput:\n{s}", .{ message, trimmed });
}

/// The text of a successful child: the answer of the child, or the package's
/// `(no output)` when the child said nothing.
pub fn answerText(alloc: Allocator, text: []const u8) ![]u8 {
    if (text.len == 0) return alloc.dupe(u8, "(no output)");
    return alloc.dupe(u8, text);
}

/// `input.warn?.(violation)` (`rules.js:62`): a warning rule lets the launch go
/// on, and the answer opens with the warning so the model sees what the rule
/// said. `text` is owned by `alloc` and is freed here; the answer is the
/// caller's.
fn ruleWarnedText(alloc: Allocator, run: *Run, text: []u8) ![]u8 {
    errdefer alloc.free(text);
    const verdict = run.takeRuleVerdict() orelse return text;
    defer run.alloc.free(verdict.text);
    if (verdict.blocked) return text;
    const joined = try std.fmt.allocPrint(alloc, "{s}\n{s}", .{ verdict.text, text });
    alloc.free(text);
    return joined;
}

/// The summary of the jobs that finished, the way the package's
/// `summarizeTerminalRuns` writes it: `1 complete`, `1 failed`.
pub fn terminalSummary(alloc: Allocator, jobs: []const *Job) ![]u8 {
    var complete: usize = 0;
    var failed: usize = 0;
    var canceled: usize = 0;
    for (jobs) |job| {
        switch (job.getState()) {
            .done => complete += 1,
            .err => failed += 1,
            .canceled => canceled += 1,
            .running => {},
        }
    }
    var out: std.ArrayListUnmanaged(u8) = .empty;
    errdefer out.deinit(alloc);
    if (complete > 0) try out.print(alloc, "{d} complete", .{complete});
    if (failed > 0) {
        if (out.items.len > 0) try out.appendSlice(alloc, ", ");
        try out.print(alloc, "{d} failed", .{failed});
    }
    if (canceled > 0) {
        if (out.items.len > 0) try out.appendSlice(alloc, ", ");
        try out.print(alloc, "{d} canceled", .{canceled});
    }
    return out.toOwnedSlice(alloc);
}

// ---------------------------------------------------------------------------
// The tool handlers
// ---------------------------------------------------------------------------

/// Validates `toolBudget`, `usageBudget` and `checkpointBeforeDeadlineMs`
/// with the package's rules and stores them in `parsed`. Returns the
/// package's error text (owned by `out`) when one is invalid.
fn applyLimitFields(scratch: Allocator, out: Allocator, args: Value, parsed: *SubagentArgs) !?[]u8 {
    const obj = args.object;
    if (obj.get("toolBudget")) |v| {
        if (v != .null) {
            const r = try budget.validateTool(scratch, v, "toolBudget", 1);
            if (r.err) |m| return try std.fmt.allocPrint(out, "subagent: {s}", .{m});
            parsed.tool_budget = r.budget;
        }
    }
    if (obj.get("usageBudget")) |v| {
        if (v != .null) {
            const r = try budget.validateUsage(scratch, v, "usageBudget");
            if (r.err) |m| return try std.fmt.allocPrint(out, "subagent: {s}", .{m});
            parsed.usage_budget = r.budget;
        }
    }
    if (obj.get("checkpointBeforeDeadlineMs")) |v| {
        if (v != .null) {
            const ms: i64 = switch (v) {
                .integer => |i| i,
                .float => |f| if (std.math.isFinite(f) and @floor(f) == f and @abs(f) < 1e15) @as(i64, @intFromFloat(f)) else 0,
                else => 0,
            };
            if (ms < 1) return try out.dupe(u8, "subagent: checkpointBeforeDeadlineMs must be a positive integer.");
            parsed.checkpoint_ms = ms;
        }
    }
    return null;
}

/// The `subagent` tool: start a child pz agent.
pub fn executeSubagent(ctx: *const plugin.Ctx, args: Value) anyerror!plugin.Outcome {
    const run = ctx.subagents orelse return error.SubagentsUnavailable;
    if (unsupportedSubagentField(args)) |field| {
        return .{
            .text = try std.fmt.allocPrint(ctx.alloc, "subagent: `{s}` is not supported by pz's native subagent tool, which runs one child agent with no workflow, mission or management action.", .{field}),
            .is_err = true,
        };
    }
    var parsed = parseSubagentArgs(args) catch {
        return .{
            .text = try ctx.alloc.dupe(u8, "subagent: `agent` and `task` are required, and `model`, `async` and `timeoutMs` are the other fields pz acts on."),
            .is_err = true,
        };
    };
    var limits_arena = std.heap.ArenaAllocator.init(ctx.alloc);
    defer limits_arena.deinit();
    if (try applyLimitFields(limits_arena.allocator(), ctx.alloc, args, &parsed)) |refusal| {
        return .{ .text = refusal, .is_err = true };
    }
    if (parsed.background) {
        const job_id = run.spawnBackground(parsed) catch |err| {
            return .{ .text = try launchFailureText(ctx.alloc, run, err, "did not start", parsed.usage_budget), .is_err = true };
        };
        return .{ .text = try ruleWarnedText(ctx.alloc, run, try asyncStartedText(ctx.alloc, parsed.agent, job_id)) };
    }
    const outcome = run.runForeground(parsed, ctx.cancel) catch |err| {
        return .{ .text = try launchFailureText(ctx.alloc, run, err, "did not run", parsed.usage_budget), .is_err = true };
    };
    defer run.alloc.free(outcome.text);
    defer run.alloc.free(outcome.output);
    if (outcome.detached) return .{ .text = try detachedText(ctx.alloc, parsed.agent, outcome.job_id) };
    defer if (outcome.err_msg) |message| run.alloc.free(message);
    defer if (outcome.saved_output_path) |path| run.alloc.free(path);
    defer if (outcome.output_reference) |message| run.alloc.free(message);
    defer if (outcome.output_error) |message| run.alloc.free(message);
    switch (outcome.state) {
        .done => return .{ .text = try ruleWarnedText(ctx.alloc, run, try answerText(ctx.alloc, outcome.text)) },
        .canceled => return .{
            .text = try ctx.alloc.dupe(u8, "subagent: the child agent was stopped before it answered."),
            .is_err = true,
        },
        else => {
            return .{
                .text = try failedRunText(ctx.alloc, outcome.err_msg orelse "the child agent failed", outcome.output),
                .is_err = true,
            };
        },
    }
}

/// Why a child did not start: the package's own refusal for a launch the rules
/// block (§6 R-15), a launch past the session's spawn limit or active async
/// capacity, else the error's name.
fn launchFailureText(alloc: Allocator, run: *Run, err: anyerror, what: []const u8, ub: ?budget.UsageBudget) ![]u8 {
    switch (err) {
        // `rules.js:60`: the block's own line, built where the rules live.
        error.LaunchRuleBlocked => {
            if (run.takeRuleVerdict()) |verdict| {
                defer run.alloc.free(verdict.text);
                return alloc.dupe(u8, verdict.text);
            }
            return alloc.dupe(u8, "Launch blocked by subagents.watchdog.rules.");
        },
        error.SpawnLimit => return spawnLimitText(alloc, run.spawnCount(), run.max_spawns orelse 0, 1),
        error.UsageBudgetExhausted => {
            if (ub) |b| if (try run.usageBlock(alloc, b)) |text| return text;
            if (run.launch_gate) |lg| if (try lg.message(alloc)) |text| return text;
            return alloc.dupe(u8, "Usage budget exhausted.");
        },
        error.AsyncCapacity => return asyncCapacityText(alloc, run.activeAsync(), run.max_active_async orelse 0),
        else => return std.fmt.allocPrint(alloc, "subagent: the child agent {s} ({s}).", .{ what, @errorName(err) }),
    }
}

/// The receipt of a run the user detached: the package's text for a detach
/// at the user's request (`subagent-executor.js:3833`). The package names
/// `bg_wait({ nonBlocking: true })` and the `status` action for the way back;
/// pz carries neither, so the receipt names `bg_wait`, which waits for the
/// job.
pub fn detachedText(alloc: Allocator, agent: []const u8, job_id: []const u8) ![]u8 {
    return std.fmt.allocPrint(alloc, "Detached at user request: {s}. The child continues independently. Wait for it with bg_wait({{ id: \"{s}\" }}) to recover the result; do not resume or launch a replacement while it remains detached.", .{ agent, job_id });
}

/// The text of a run that started in the background: the package's
/// `formatAsyncStartedMessage`, with the headline of its one-child async
/// path (`Async: <agent> [<id>]`).
///
/// The guidance is the package's non-interactive one: pz has no native
/// completion notification for a background job, so `bg_wait` is the way to
/// collect the answer.
pub fn asyncStartedText(alloc: Allocator, agent: []const u8, job_id: []const u8) ![]u8 {
    return std.fmt.allocPrint(
        alloc,
        "Async: {s} [{s}]\n" ++
            "\n" ++
            "The async run is detached. Do not run sleep timers or polling loops just to wait for it.\n" ++
            "This is a non-interactive run: Pi auto-drains current-session subagent work at agent_end so detached children are not abandoned. Use bg_wait only when this turn must receive provider, detached, or other background-work results that have no native completion notification.\n" ++
            "Use subagent({{ action: \"status\", id: \"...\" }}) when you need a one-shot status/result or to inspect a blocked/stale run; do not poll in a loop.",
        .{ agent, job_id },
    );
}

/// The `bg_wait` tool: wait for a background job.
pub fn executeBgWait(ctx: *const plugin.Ctx, args: Value) anyerror!plugin.Outcome {
    const run = ctx.subagents orelse return error.SubagentsUnavailable;
    if (unsupportedBgWaitField(args)) |field| {
        return .{
            .text = try std.fmt.allocPrint(ctx.alloc, "bg_wait: `{s}` is not supported by pz's native bg_wait, which waits for the background jobs of this run.", .{field}),
            .is_err = true,
        };
    }
    const parsed = parseBgWaitArgs(args) catch {
        return .{
            .text = try ctx.alloc.dupe(u8, "bg_wait: `id`, `all` and `timeoutMs` are the fields pz acts on."),
            .is_err = true,
        };
    };
    if (parsed.id) |id| {
        const waited = run.wait(id, parsed.timeout_ms) catch |err| {
            return .{
                .text = try std.fmt.allocPrint(ctx.alloc, "bg_wait: {s} is not a job of this run ({s}).", .{ id, @errorName(err) }),
                .is_err = true,
            };
        };
        if (waited.timed_out) {
            return .{
                .text = try std.fmt.allocPrint(ctx.alloc, "Wait window elapsed after {d}ms with 1 async run(s) and 0 provider item(s) still active: {s}. The work keeps going; call bg_wait again or inspect subagent status.", .{ parsed.timeout_ms, id }),
            };
        }
        return .{ .text = try bgWaitJobText(ctx.alloc, waited.job) };
    }
    const all = run.waitAll(parsed.timeout_ms) catch |err| {
        return .{
            .text = try std.fmt.allocPrint(ctx.alloc, "bg_wait: the background work of this run could not be waited for ({s}).", .{@errorName(err)}),
            .is_err = true,
        };
    };
    if (all.timed_out) {
        var ids: std.ArrayListUnmanaged(u8) = .empty;
        defer ids.deinit(ctx.alloc);
        for (all.jobs) |job| {
            if (job.getState().terminal()) continue;
            if (ids.items.len > 0) try ids.appendSlice(ctx.alloc, ", ");
            try ids.appendSlice(ctx.alloc, job.id);
        }
        return .{
            .text = try std.fmt.allocPrint(ctx.alloc, "Wait window elapsed after {d}ms with {d} async run(s) and 0 provider item(s) still active: {s}. The work keeps going; call bg_wait again or inspect subagent status.", .{ parsed.timeout_ms, all.jobs.len - all.finished, ids.items }),
        };
    }
    return .{ .text = try bgWaitAllText(ctx.alloc, all) };
}

/// The text of a wait for one job: the package's shape, with the job's own
/// answer.
fn bgWaitJobText(alloc: Allocator, job: *Job) ![]u8 {
    const elapsed = try formatDuration(alloc, @intCast(@max(0, (job.ended_ms orelse iog.unixMilli()) - job.started_ms)));
    defer alloc.free(elapsed);
    const summary = try terminalSummary(alloc, &.{job});
    defer alloc.free(summary);
    return std.fmt.allocPrint(alloc, "Waited {s} for run \"{s}\"; {s}. Outcome: {s}. Completion/control events have been observed; inspect status if a notification is not visible yet.", .{
        elapsed,
        job.id,
        if (job.getState() == .err) "attention required" else "done",
        summary,
    });
}

/// The text of a wait for every background job of the run.
fn bgWaitAllText(alloc: Allocator, all: WaitAllResult) ![]u8 {
    const elapsed = try formatDuration(alloc, @intCast(@max(0, all.elapsed_ms)));
    defer alloc.free(elapsed);
    const summary = try terminalSummary(alloc, all.jobs);
    defer alloc.free(summary);
    var outcome: []u8 = "";
    if (summary.len > 0) {
        outcome = try std.fmt.allocPrint(alloc, " Outcome: {s}.", .{summary});
    }
    defer alloc.free(outcome);
    return std.fmt.allocPrint(alloc, "Waited {s} for {d} async run(s); done.{s} Completion/control events have been observed; inspect status if a notification is not visible yet.", .{
        elapsed,
        all.jobs.len,
        outcome,
    });
}

/// The `subagent` tool of row P20.
pub const subagent_spec: plugin.Spec = .{
    .name = subagent_name,
    .label = "Subagent",
    .description = subagent_description,
    .schema_json = subagent_schema_json,
    .ext = .{ .package_tool = package_name },
    // Pi's Plan mode calls `setActiveTools(["read","bash","grep","find","ls"])`,
    // which deactivates every extension tool.
    .plan = false,
    // The child agent talks to a provider: `--offline` removes the tool.
    .network = true,
    .handler = executeSubagent,
};

/// The `bg_wait` tool of row P20.
pub const bg_wait_spec: plugin.Spec = .{
    .name = bg_wait_name,
    .label = "Background Wait",
    .description = bg_wait_description,
    .schema_json = bg_wait_schema_json,
    .ext = .{ .package_tool = package_name },
    .plan = false,
    // Waiting for a job opens no connection.
    .network = false,
    .handler = executeBgWait,
};
