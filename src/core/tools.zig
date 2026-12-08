//! Tool definitions, registry, and dispatch types.
const std = @import("std");
const runtime = @import("tools/runtime.zig");
pub const truncate = @import("tools/truncate.zig");
pub const shared = @import("tools/shared.zig");
pub const builtin = @import("tools/builtin.zig");
pub const read = @import("tools/read.zig");
pub const write = @import("tools/write.zig");
pub const bash = @import("tools/bash.zig");
pub const edit = @import("tools/edit.zig");
pub const grep = @import("tools/grep.zig");
pub const find = @import("tools/find.zig");
pub const ls = @import("tools/ls.zig");
pub const agent = @import("tools/agent.zig");
pub const skill = @import("tools/skill.zig");
pub const web = @import("tools/web.zig");
pub const contract_test = @import("tools/test.zig");
pub const plugin = @import("tools/plugin.zig");
/// The picture resize Pi applies before a picture enters a request.
pub const pi_image = @import("tools/pi_image.zig");
/// Pi 1.4.0's `constrainedSampling`: what a tool declares about strict JSON-schema sampling.
pub const PiSampling = @import("providers/constrained_sampling.zig").Sampling;
/// Pi 1.4.0's `tool_search` tool: the BM25 ranker over the deferred tools and
/// the tool definition.
pub const tool_search = @import("tools/tool_search.zig");

pub const Kind = enum {
    read,
    write,
    bash,
    edit,
    grep,
    find,
    ls,
    agent,
    web,
    ask,
    skill,
    todo_read,
    todo_write,
    apply_patch,
    /// A tool published by an MCP server. The call carries the server and
    /// tool names; the arguments are the server's own JSON.
    mcp,
    /// A native port of an installed Pi plugin tool (`tools/plugin.zig`). The
    /// call carries the exact tool name and the pi-ai-normalized arguments.
    plugin,
    /// Pi 1.4.0's `tool_search` (`extensions/tool-search/tool.js`): the search
    /// over the deferred tools. The call carries the query and the limit.
    tool_search,
    /// Pi 1.4.0's `codemode` (`extensions/codemode/tool.js`): a JavaScript
    /// script run in the QuickJS sandbox. The call carries Pi's `{code}`.
    codemode,
};

pub const Tool = struct {
    kind: Kind,
    desc: []const u8,
    params: []const Param,
    schema_json: ?[]const u8 = null,
    /// Pi 1.4.0's `AgentTool.outputSchema` (`pi-ai/dist/types.d.ts`): the declared shape of the
    /// `structuredContent` the tool returns, set from the tool's `Def` by
    /// `tools/pi_tools.zig` `publishDefinition` (Pi's `wrapToolDefinition` copies it the same way).
    /// Programmatic callers validate a result against it; the provider's tool declaration never
    /// carries it, so it is not part of `schema_json`. Null means the tool declares none.
    output_schema_json: ?[]const u8 = null,
    /// Plugin tools only: the schema was built with `Type.*`, so TypeBox
    /// `Value.Convert` is effective during argument validation.
    typebox: bool = true,
    /// Pi 1.4.0's `Tool.constrainedSampling`, set from the tool's `Def` by
    /// `tools/pi_tools.zig` `publishDefinition` (Pi's `wrapToolDefinition` copies it the
    /// same way). Only the Pi dialect writers read it: it decides whether the tool's
    /// schema is sent in the provider's strict form. Not part of `schema_json`.
    constrained_sampling: PiSampling = .none,
    /// Pi-profile runs only: the model's arguments have Pi's shape and go through Pi's argument
    /// preparation and validation (`bash` takes `{command, timeout}` instead of pz's `{cmd, cwd, env}`).
    pi_args: bool = false,
    out: OutSpec,
    timeout_ms: u32,
    destructive: bool,

    pub const Param = struct {
        name: []const u8,
        ty: Type,
        required: bool,
        desc: []const u8,
    };

    pub const Type = enum {
        string,
        int,
        bool,
    };

    pub const OutSpec = struct {
        max_bytes: u32,
        stream: bool,
    };
};

pub const Spec = Tool;

pub const CancelSrc = struct {
    vt: *const Vt,

    pub const Vt = struct {
        is_canceled: *const fn (self: *CancelSrc) bool,
    };

    pub fn isCanceled(self: *CancelSrc) bool {
        return self.vt.is_canceled(self);
    }

    pub fn jsonStringify(_: CancelSrc, jw: anytype) !void {
        try jw.write(null);
    }

    pub fn Bind(comptime T: type, comptime method: fn (*T) bool) type {
        return struct {
            pub const vt = Vt{
                .is_canceled = isCanceledFn,
            };
            fn isCanceledFn(cs: *CancelSrc) bool {
                const self: *T = @fieldParentPtr("cancel_src", cs);
                return method(self);
            }
        };
    }
};

/// A tool calling another tool from inside its own dispatch: codemode's `tools.<name>(args)` is the
/// one user today, and it is Pi's `ctx.executeTool(name, args, { signal })` seam
/// (`pi-coding-agent/dist/core/agent-session.js`, reached from `execute.js:455-481`).
///
/// The dispatcher is the loop's, never the registry's: a nested call takes exactly the path a
/// model's direct call takes — argument validation, Pi's path resolution, the Plan guard, the
/// policy registry, the approval hook where native pz asks for one, and the tool's own dispatch.
/// `Call.Context.nested` is where a handler finds it, and it is valid only for the synchronous
/// dispatch it was borrowed from (decision D-5a: the codemode VM runs on the loop thread).
pub const Nested = struct {
    vt: *const Vt,

    pub const Vt = struct {
        run: *const fn (self: *Nested, req: Request) anyerror!Outcome,
    };

    pub fn run(self: *Nested, req: Request) anyerror!Outcome {
        return self.vt.run(self, req);
    }

    pub fn Bind(comptime T: type, comptime run_fn: fn (*T, Request) anyerror!Outcome) type {
        return struct {
            pub const vt = Vt{
                .run = runFn,
            };
            fn runFn(n: *Nested, req: Request) anyerror!Outcome {
                const self: *T = @fieldParentPtr("nested", n);
                return run_fn(self, req);
            }
        };
    }

    /// One nested call. `args_json` is the argument object the script passed, as JSON text (`"{}"`
    /// when it passed nothing); `cancel` is the caller's own cancellation — a codemode script's
    /// cancel flag and deadline — which is combined with the run's.
    pub const Request = struct {
        name: []const u8,
        args_json: []const u8 = "{}",
        cancel: ?*CancelSrc = null,
    };

    /// What a nested call resolved to, every slice owned by `alloc`: the model-facing text of the
    /// result, whether the tool reports a failure in its fields (Pi's `AgentToolResult.isError`),
    /// and the structured content when the tool produced one (`Result.structured_json`).
    pub const Outcome = struct {
        alloc: std.mem.Allocator,
        text: []const u8 = "",
        is_error: bool = false,
        structured_json: ?[]const u8 = null,

        pub fn deinit(self: Outcome) void {
            self.alloc.free(self.text);
            if (self.structured_json) |json| self.alloc.free(json);
        }
    };
};

pub const Call = struct {
    /// Validated lossless Pi arguments, borrowed from the loop's Prepared until
    /// synchronous dispatch returns. Native callers leave null. A retaining
    /// handler must deep-copy; serialization belongs at its actual wire boundary.
    pi_args: ?std.json.Value = null,
    /// Pi read target selected before authority, including a missing original.
    /// Borrowed from the parse arena; never serialized or normalized again.
    read_target: ?ReadTarget = null,
    id: []const u8,
    kind: Kind,
    args: Args,
    src: Source,
    at_ms: i64,
    cancel: ?*CancelSrc = null,
    /// Borrowed immutable execution snapshot, valid throughout synchronous dispatch.
    context: ?Context = null,

    pub const ReadTarget = struct {
        abs: []const u8,
        /// Same frozen decision, in the spelling policy patterns consume.
        authority: []const u8,
    };

    /// Arguments as judged by security consumers, separate from public bytes.
    pub fn authorityArgs(self: Call) Args {
        var args = self.args;
        if (self.context) |ctx| if (ctx.pi != null and args == .read) {
            if (self.read_target) |target| args.read.path = target.authority;
        };
        return args;
    }

    /// Only the validated live carrier establishes this Pi-specific root case.
    /// Fixed dispatch fields are placeholders and must not replace the carrier.
    pub fn hasPiRootNaN(self: Call) bool {
        const value = self.pi_args orelse return false;
        return value == .float and std.math.isNan(value.float);
    }

    /// Keep the public pre-carrier Call shape. The live graph is execution-only;
    /// Pi-mode strings/numbers are projected only when an event is serialized.
    pub fn jsonStringify(self: Call, jw: *std.json.Stringify) std.json.Stringify.Error!void {
        return switch (self.args) {
            // Shell selection is internal dispatch state, not a public argument.
            .bash => |args| self.writeVisible(jw, .{ .bash = .{
                .cmd = args.cmd,
                .cwd = args.cwd,
                .env = args.env,
                .pi_timeout_s = args.pi_timeout_s,
            } }),
            else => self.writeVisible(jw, self.args),
        };
    }

    fn writeVisible(self: Call, jw: *std.json.Stringify, args: anytype) std.json.Stringify.Error!void {
        const visible = .{
            .id = self.id,
            .kind = self.kind,
            .args = args,
            .src = self.src,
            .at_ms = self.at_ms,
            .cancel = self.cancel,
            .context = self.context,
        };
        if (self.pi_args != null) return @import("tools/pi_args.zig").writeProjected(jw, visible);
        return jw.write(visible);
    }

    pub const Context = struct {
        cwd: []const u8,
        session_id: []const u8,
        /// Pi-profile runs only: what Pi's tool context carries (`ctx.model`, `ctx.thinkingLevel`,
        /// `ctx.sessionManager`). Null keeps the native tool behavior.
        pi: ?Pi = null,
        /// The other tools this handler may call (`tools.Nested`): filled by the loop's dispatch so a
        /// nested call goes through the same pipeline as a direct one. Null for a handler that runs
        /// no tools, and null for a `Call` a caller built outside the loop.
        nested: ?*const Nested = null,

        /// The wire shape a `Call` start event carries: `{cwd, session_id, pi}`. The nested
        /// dispatcher is execution-only, like `pi_args`, so it never reaches a session file. The
        /// fields go through the same projection a `Call` uses, so a lone surrogate still
        /// serializes as `\ud800` instead of a byte array.
        pub fn jsonStringify(self: Context, jw: anytype) !void {
            return @import("tools/pi_args.zig").writeProjected(jw, .{
                .cwd = self.cwd,
                .session_id = self.session_id,
                .pi = self.pi,
            });
        }

        pub const Pi = struct {
            /// `ctx.model.provider` and `ctx.model.id`: `PI_PROVIDER` and `PI_MODEL` of a bash child.
            provider: []const u8 = "",
            model: []const u8 = "",
            /// `ctx.thinkingLevel`: `PI_REASONING_LEVEL` (`off`, `minimal`, `low`, `medium`, `high`, `xhigh`).
            reasoning_level: []const u8 = "",
            /// `ctx.sessionManager.getSessionFile()`: `PI_SESSION_FILE`; null for a session that is not persisted.
            session_file: ?[]const u8 = null,
            /// `ctx.model.input` has `image`: a text-only model gets a note beside an image `read` returns.
            image_input: bool = true,
            /// `os.homedir()` for `~` in a path. Null leaves `~` alone.
            home: ?[]const u8 = null,
            /// Pi's managed bin dir (`<profile>/bin`), first on the PATH of a bash child; null puts none there.
            bin_dir: ?[]const u8 = null,
        };
    };

    pub const Source = enum {
        model,
        system,
        replay,
    };

    pub const Args = union(Kind) {
        read: ReadArgs,
        write: WriteArgs,
        bash: BashArgs,
        edit: EditArgs,
        grep: GrepArgs,
        find: FindArgs,
        ls: LsArgs,
        agent: AgentArgs,
        web: WebArgs,
        ask: AskArgs,
        skill: SkillArgs,
        todo_read: struct {},
        todo_write: TodoWriteArgs,
        apply_patch: PatchArgs,
        mcp: McpArgs,
        plugin: PluginArgs,
        tool_search: ToolSearchArgs,
        codemode: CodemodeArgs,
    };

    /// Arguments of a `codemode` call (`codemodeSchema`, `extensions/codemode/tool.js:36-40`):
    /// Pi's one `code` string, with the optional `// @options:` first line.
    pub const CodemodeArgs = struct {
        code: []const u8,
    };

    /// Arguments of a native plugin tool call. `name` is the exact public tool
    /// name; `args_json` is the argument object after pi-ai validation.
    pub const PluginArgs = struct {
        name: []const u8,
        args_json: []const u8 = "{}",
    };

    pub const TodoWriteArgs = struct {
        todos: []const TodoItem,
    };

    pub const PatchArgs = struct {
        input: []const u8,
    };

    pub const TodoItem = struct {
        content: []const u8,
        status: enum { pending, in_progress, completed },
    };

    /// Arguments of an MCP tool call. `server` and `tool` come from the
    /// namespaced tool name; `args_json` is the raw JSON the model sent,
    /// passed through to the server untouched.
    pub const McpArgs = struct {
        server: []const u8,
        tool: []const u8,
        args_json: []const u8 = "",
        /// True for the three MCP resource tools (`list_mcp_resources`,
        /// `list_mcp_resource_templates`, `read_mcp_resource`): `tool` is the
        /// resource tool's own name and `args_json` holds its `server`,
        /// `cursor` and `uri` arguments, which the resource handler reads.
        resource: bool = false,
    };

    /// Arguments of a `tool_search` call. Pi's schema: `query` is a string,
    /// `limit` an optional number.
    pub const ToolSearchArgs = struct {
        query: []const u8,
        limit: ?f64 = null,
    };

    /// Pi-profile runs: the loop resolves the path a file tool names (Pi's `resolveToCwd`) before the
    /// policy, the approval and the tool see it. `path` keeps that pre-fallback spelling; read_target
    /// alone freezes a read alias. These are the model's path (results) and Node's original absolute
    /// path (diagnostics), with the parent serialization shape unchanged.
    pub const PiPath = struct {
        shown: []const u8,
        abs: []const u8,
    };

    pub const ReadArgs = struct {
        path: []const u8,
        offset: ?f64 = null,
        limit: ?f64 = null,
        pi: ?PiPath = null,
    };

    pub const WriteArgs = struct {
        path: []const u8,
        content: []const u8,
        pi: ?PiPath = null,
    };

    pub const BashArgs = struct {
        cmd: []const u8,
        cwd: ?[]const u8 = null,
        env: []const Env = &.{},
        /// Pi's `timeout` (seconds), set only by the Pi argument parser. The name is not
        /// `timeout`, so a pz-shaped call cannot switch it on by accident.
        pi_timeout_s: ?f64 = null,
        /// Pi's `powershell` tool: the same `{command, timeout}` arguments run by PowerShell
        /// (set only by the Pi tool dispatch, never by a pz-shaped call).
        pi_powershell: bool = false,
    };

    pub const EditArgs = struct {
        path: []const u8,
        edits: []const Replacement,
        pi: ?PiPath = null,

        pub const Replacement = struct {
            oldText: []const u8,
            newText: []const u8,
        };
    };

    pub const GrepArgs = struct {
        pattern: []const u8,
        path: []const u8 = ".",
        ignore_case: bool = false,
        max_results: u32 = 200,
        /// Pi's `grep` arguments (`dist/core/tools/grep.js`), set only by the Pi argument parser.
        pi: ?PiPath = null,
        pi_glob: ?[]const u8 = null,
        pi_literal: bool = false,
        pi_context: ?f64 = null,
        pi_limit: ?f64 = null,
    };

    pub const FindArgs = struct {
        name: []const u8,
        path: []const u8 = ".",
        max_results: u32 = 200,
        /// Pi's `find` arguments (`name` carries the glob pattern), set only by the Pi argument parser.
        pi: ?PiPath = null,
        pi_limit: ?f64 = null,
    };

    pub const LsArgs = struct {
        path: []const u8 = ".",
        all: bool = false,
        /// Pi's `ls` arguments, set only by the Pi argument parser.
        pi: ?PiPath = null,
        pi_limit: ?f64 = null,
    };

    pub const AgentArgs = struct {
        agent_id: []const u8,
        prompt: []const u8,
    };

    pub const WebArgs = web.Request;

    pub const AskArgs = struct {
        questions: []const Question,

        pub const Question = struct {
            id: []const u8,
            header: []const u8 = "",
            question: []const u8,
            options: []const Option,
            allow_other: bool = true,
        };

        pub const Option = struct {
            label: []const u8,
            description: []const u8 = "",
        };
    };

    pub const SkillArgs = struct {
        name: []const u8,
        args: []const u8 = "",
    };

    pub const Env = struct {
        key: []const u8,
        val: []const u8,
    };
};

pub const Output = struct {
    call_id: []const u8,
    seq: u32,
    at_ms: i64,
    stream: Stream,
    chunk: []const u8,
    owned: bool = false,
    truncated: bool = false,
    /// Allocation to release when chunk is a shorter displayed prefix.
    backing: ?[]const u8 = null,

    pub fn deinit(self: Output, alloc: std.mem.Allocator) void {
        if (self.owned) alloc.free(self.backing orelse self.chunk);
    }

    pub fn jsonStringify(self: Output, jw: anytype) !void {
        try jw.write(.{ .call_id = self.call_id, .seq = self.seq, .at_ms = self.at_ms, .stream = self.stream, .chunk = self.chunk, .owned = self.owned, .truncated = self.truncated });
    }

    pub const Stream = enum {
        stdout,
        stderr,
        meta,
    };
};

pub const Result = struct {
    call_id: []const u8,
    started_at_ms: i64,
    ended_at_ms: i64,
    out: []const Output,
    out_owned: bool = false,
    out_streamed: bool = false,
    details_json: ?[]const u8 = null,
    details_owned: bool = false,
    /// Pi 1.4.0's `AgentToolResult.structuredContent`: the programmatic form of a result (`bash`,
    /// `read` declare an `outputSchema` in `Tool.output_schema_json`), distinct from `details` and
    /// never shown to the model. JSON text, owned when `structured_owned`. pz has no model-facing
    /// consumer yet; the tool-result plumbing lane reads it here to fill the session/tool-result
    /// `structuredContent` field, and validates it against the tool's `output_schema_json`.
    structured_json: ?[]const u8 = null,
    structured_owned: bool = false,
    /// Pi 1.4.0's `AgentToolResult.isError`: the tool ran and returned a result that reports a
    /// failure — a `bash` command with a non-zero exit is a result, not a thrown error. `final`
    /// stays pz's execution outcome; this is how the result reads to the model and the session.
    is_error: bool = false,
    /// Pi 1.4.0 `durationMs` of the execution (agent-loop.js:574-603); the loop fills it in.
    duration_ms: u64 = 0,
    /// Images the tool returns beside its text (Pi `read` of an image file). The data are base64.
    images: []const Image = &.{},
    /// The slice and both strings of every image belong to `allocator` (or the caller's).
    images_owned: bool = false,
    final: Final,
    /// Owner of out, owned chunks, and details. Null uses the caller's allocator.
    allocator: ?std.mem.Allocator = null,

    pub fn jsonStringify(self: Result, jw: anytype) !void {
        try jw.write(.{ .call_id = self.call_id, .started_at_ms = self.started_at_ms, .ended_at_ms = self.ended_at_ms, .out = self.out, .out_owned = self.out_owned, .out_streamed = self.out_streamed, .details_json = self.details_json, .details_owned = self.details_owned, .structured_json = self.structured_json, .structured_owned = self.structured_owned, .is_error = self.is_error, .final = self.final });
    }

    pub const Image = struct {
        mime_type: []const u8,
        data: []const u8,
    };

    pub const Final = union(Tag) {
        ok: Ok,
        failed: Failed,
        cancelled: Cancelled,
        timed_out: TimedOut,
    };

    pub const Tag = enum {
        ok,
        failed,
        cancelled,
        timed_out,
    };

    pub const Ok = struct {
        code: i32 = 0,
    };

    pub const Failed = struct {
        code: ?i32 = null,
        kind: ErrKind,
        msg: []const u8,
    };

    pub const Cancelled = struct {
        reason: CancelReason,
    };

    pub const TimedOut = struct {
        limit_ms: u32,
    };

    pub const CancelReason = enum {
        user,
        shutdown,
        superseded,
    };

    pub const ErrKind = enum {
        invalid_args,
        not_found,
        denied,
        io,
        exec,
        internal,
    };
};

pub const Event = union(enum) {
    start: Start,
    output: Output,
    /// Pi's `tool_execution_update` (`agent-session.js:963-972`; `agent-loop.js`'s
    /// `onUpdate(partialResult)`): a running tool published a partial result. `details_json` is
    /// `partialResult.details`, the same JSON the finished result carries — for `codemode` it is
    /// `{"calls":[…]}` (`execute.js:445-447`), which is what makes a script's call lines appear one
    /// by one. Borrowed for the duration of the push, like `output.chunk`.
    update: Update,
    finish: Result,

    pub const Start = struct {
        call: Call,
        at_ms: i64,
    };

    /// One `onUpdate` snapshot. Pi pairs it with the call (`toolCallId`) and the tool's name and
    /// arguments; pz's `Sink` already knows the call it is serving, so the id is all a consumer
    /// needs (the TUI finds the row by it).
    pub const Update = struct {
        call_id: []const u8,
        details_json: []const u8,
    };
};

const rt = runtime.bind(Kind, Spec, Call, Event, Result);

pub const Sink = rt.Sink;
pub const Dispatch = rt.Dispatch;
pub const Entry = rt.Entry;
pub const Exposure = @import("tools/registry.zig").Exposure;
/// The per-session set of tools `tool_search` activated.
pub const Activation = @import("tools/registry.zig").Activation;
pub const Registry = rt.Registry;
pub const RegistryErr = rt.Err;

test "CancelSrc forwards isCanceled" {
    const Impl = struct {
        cancel_src: CancelSrc = .{ .vt = &CancelSrc.Bind(@This(), @This().isCanceled).vt },
        canceled: bool = false,

        fn isCanceled(self: *@This()) bool {
            return self.canceled;
        }
    };

    var impl = Impl{
        .canceled = true,
    };

    try std.testing.expect(impl.cancel_src.isCanceled());
}

test "CancelSrc stringifies as null" {
    const Impl = struct {
        cancel_src: CancelSrc = .{ .vt = &CancelSrc.Bind(@This(), @This().isCanceled).vt },
        fn isCanceled(_: *@This()) bool {
            return false;
        }
    };

    const impl = Impl{};
    const json = try std.json.Stringify.valueAlloc(std.testing.allocator, impl.cancel_src, .{});
    defer std.testing.allocator.free(json);

    try std.testing.expectEqualStrings("null", json);
}
