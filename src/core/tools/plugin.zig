//! Native plugin tool host.
//!
//! Installed Pi plugins register tools from JavaScript. PZ ports each one to
//! Zig and publishes it under its exact public name, with the exact schema and
//! description, only when Pi would have loaded the extension that registers it.
//! A plugin is a `Spec` in `table`. The tool loop validates the model's raw
//! arguments with the native pi-ai port (`check`) before anything is dispatched,
//! and the handler then sees the normalized argument JSON.
//!
//! The host owns no I/O. Network access goes through the injected `Http`
//! transport and the environment through `Env`, so every handler is testable
//! without a socket.
const std = @import("std");
const tools = @import("../tools.zig");
const pi_args = @import("pi_args.zig");
const pi_proc = @import("pi_proc.zig");
const todo_input = @import("todo_input.zig");

const Allocator = std.mem.Allocator;
const Value = std.json.Value;

pub const web_fetch = @import("plugins/web_fetch.zig");
pub const ssh_run = @import("ssh_run.zig");
/// Row P13: the owner's `sleep_time.ts` extension tool, native.
pub const mstore = @import("plugins/mstore.zig");
/// Row P05: the owner's `memory.ts` extension tool, native.
pub const memory = @import("plugins/memory.zig");
/// Row P20: the `pi-subagents` package's `subagent` and `bg_wait` tools.
pub const subagents = @import("../subagents.zig");
pub const subagents_watchdog = @import("../subagents_watchdog.zig");
/// Row P23: the owner's `pi-web-access` package — its four tools, the search
/// backends they call, and the session's retained results.
pub const web_access = @import("plugins/web_access.zig");
pub const workflow = @import("../workflow.zig");
/// Row P21: the owner's `pi-advisor-flow` 0.8.3 package — `ask_advisor`,
/// `record_advisor_outcome`, the Advisor request and its recorded outcomes.
pub const advisor = @import("plugins/advisor.zig");
/// Row P17: the owner's `pi-blackhole` 0.5.3 package — its `recall` tool and
/// the observational-memory ledger it reads.
pub const blackhole = @import("plugins/blackhole.zig");

/// What a handler returns. All slices belong to `Ctx.alloc`.
pub const Outcome = struct {
    text: []u8,
    details_json: ?[]u8 = null,
    is_err: bool = false,
    /// P23: the images a handler returns beside its text - the `pi-web-access`
    /// package's `fetch_content` video frames and direct images
    /// (`extract.ts:1248-1259`, `index.ts:2682-2689`). The data are base64,
    /// exactly as `tools.Result.Image` carries them, and the slice and both
    /// strings of every image belong to `Ctx.alloc`: the tool loop's result
    /// takes them over, and `deinit` frees the ones no result took.
    images: []tools.Result.Image = &.{},

    pub fn deinit(self: Outcome, alloc: Allocator) void {
        alloc.free(self.text);
        if (self.details_json) |json| alloc.free(json);
        for (self.images) |image| {
            alloc.free(image.mime_type);
            alloc.free(image.data);
        }
        alloc.free(self.images);
    }
};

/// Environment lookup. The value is borrowed and valid until the next lookup
/// on the calling thread: on Windows it lives in one thread-local buffer that
/// the next read overwrites. A value that must outlive the statement - or that
/// can be long, such as a `PATH` - is read through `getOwned`.
pub const Env = struct {
    pub const SnapshotError = error{ OutOfMemory, SnapshotUnavailable };
    context: ?*const anyopaque = null,
    get_fn: *const fn (context: ?*const anyopaque, name: []const u8) ?[]const u8 = none,
    /// The same read, copied into the caller's allocator. A provider that can
    /// see a long value (a Windows `PATH` of several kilobytes) must fill this
    /// in: the borrowed read copies into one buffer, which a long value does
    /// not fit and a second read overwrites. Null falls back to an owned copy
    /// of `get`, which is right for every provider whose values are short.
    get_owned_fn: ?*const fn (context: ?*const anyopaque, alloc: Allocator, name: []const u8) error{OutOfMemory}!?[]u8 = null,

    /// A complete owned environment, with native key comparison semantics.
    snapshot_fn: ?*const fn (?*const anyopaque, Allocator) SnapshotError!std.process.Environ.Map = null,

    pub fn snapshot(self: Env, alloc: Allocator) SnapshotError!std.process.Environ.Map {
        const take = self.snapshot_fn orelse return error.SnapshotUnavailable;
        return take(self.context, alloc);
    }

    fn none(_: ?*const anyopaque, _: []const u8) ?[]const u8 {
        return null;
    }

    pub fn get(self: Env, name: []const u8) ?[]const u8 {
        return self.get_fn(self.context, name);
    }

    /// The value of `name`, owned by the caller: it is not overwritten by the
    /// next read, and it is not lost when it is longer than the borrowed
    /// read's buffer. Null when the variable is unset.
    pub fn getOwned(self: Env, alloc: Allocator, name: []const u8) error{OutOfMemory}!?[]u8 {
        if (self.get_owned_fn) |read| return read(self.context, alloc, name);
        const value = self.get_fn(self.context, name) orelse return null;
        return try alloc.dupe(u8, value);
    }
};

/// A test double for the environment a run hands its tools, with the semantics
/// of the Windows read the production `Env` is built on: every borrowed value
/// is copied into one buffer, so a second read overwrites the first, and a
/// value longer than the buffer reads as unset. `getOwned` is exact: it copies
/// the whole value.
///
/// POSIX hands out the process's own environment memory, so only a double like
/// this one makes the Windows behaviour reproducible in a Linux test (`ENV-WIN`
/// in `mstore.zig`, `memory_test.zig`, `ssh_run.zig` and `web_access_cmds.zig`).
pub const WindowsEnv = struct {
    pub const Entry = struct { key: []const u8, value: []const u8 };

    /// The bytes every borrowed read is copied into: the same kilobyte
    /// `env.zig`'s `Scratch` copies into on Windows.
    pub const borrowed_buffer_len = 1024;

    entries: []const Entry = &.{},
    buffer: [borrowed_buffer_len]u8 = undefined,

    pub fn env(self: *WindowsEnv) Env {
        return .{ .context = self, .get_fn = get, .get_owned_fn = getOwned, .snapshot_fn = snapshot };
    }

    fn find(self: *const WindowsEnv, name: []const u8) ?[]const u8 {
        for (self.entries) |entry| {
            if (std.ascii.eqlIgnoreCase(entry.key, name)) return entry.value;
        }
        return null;
    }

    fn get(context: ?*const anyopaque, name: []const u8) ?[]const u8 {
        const self: *WindowsEnv = @ptrCast(@alignCast(@constCast(context orelse return null)));
        const value = self.find(name) orelse return null;
        if (value.len > self.buffer.len) return null;
        @memcpy(self.buffer[0..value.len], value);
        return self.buffer[0..value.len];
    }

    fn getOwned(context: ?*const anyopaque, alloc: Allocator, name: []const u8) error{OutOfMemory}!?[]u8 {
        const self: *const WindowsEnv = @ptrCast(@alignCast(context orelse return null));
        const value = self.find(name) orelse return null;
        return try alloc.dupe(u8, value);
    }

    fn snapshot(context: ?*const anyopaque, alloc: Allocator) Env.SnapshotError!std.process.Environ.Map {
        const self: *const WindowsEnv = @ptrCast(@alignCast(context orelse return error.SnapshotUnavailable));
        var map = std.process.Environ.Map.init(alloc);
        errdefer map.deinit();
        for (self.entries) |entry| try map.put(entry.key, entry.value);
        return map;
    }
};

/// The injected HTTP transport: a bounded request with redirects followed.
pub const Http = struct {
    vt: *const Vt,

    pub const Header = struct { name: []const u8, value: []const u8 };
    /// Owned final response metadata. Duplicate values are coalesced.
    pub const ResponseHeader = struct { name: []u8, value: []u8 };
    pub const max_response_headers: usize = 128;
    pub const max_response_header_bytes: usize = 8192;

    pub const Request = struct {
        /// WHATWG href without the fragment.
        url: []const u8,
        headers: []const Header,
        /// P23: the search backends of the `pi-web-access` package select their own request method.
        method: Method = .get,
        /// Optional request body; null sends a bodiless request.
        body: ?[]const u8 = null,
        max_redirects: u8,
        /// Maximum decoded bytes retained; the transport probes past the cap
        /// to distinguish truncation from exact-cap EOF.
        max_body: usize,
        /// Total request deadline; null retains the transport's default timers.
        timeout_ms: ?u64 = null,
        /// Null uses Client.connect_ms. Zero disables only the connect bound.
        connect_timeout_ms: ?u64 = null,
        /// Zero preserves the existing parser/default128-field/8KiB retention
        /// bounds. Explicit N bounds wire headers and derived owned metadata.
        max_header_bytes: usize = 0,
        /// Manual returns 3xx/Location without another request; error refuses it.
        redirect: Redirect = .follow,
        /// Null keeps ambient proxies; empty is a scoped direct decision.
        /// A nonempty value must be an explicit HTTP(S) proxy URL.
        proxy: ?[]const u8 = null,
        /// SSRF DNS-preflight trust only, never a proxy transport enable flag.
        trust_env_proxy: bool = false,
        /// Borrowed policy and lookup inputs live until this synchronous fetch joins.
        remote_policy: ?RemotePolicy = null,
        /// Runs on the final headers before any body allocation or read.
        head_policy: ?HeadPolicy = null,
    };

    pub const Method = enum { get, post, put, delete, head };
    pub const Redirect = enum { follow, manual, @"error" };
    pub const DomainPolicy = struct {
        allow: []const []const u8 = &.{},
        deny: []const []const u8 = &.{},
    };
    pub const Lookup = struct {
        context: ?*anyopaque = null,
        /// Return an allocator-owned address array. The request URL remains the
        /// port authority; transport ignores/replaces callback address ports.
        /// OOM/cancellation/lookup errors propagate, never an empty success.
        resolve_fn: *const fn (?*anyopaque, Allocator, []const u8, ?*tools.CancelSrc) anyerror![]std.Io.net.IpAddress,
    };
    pub const RemotePolicy = struct {
        allow_ranges: []const []const u8 = &.{},
        domain_policy: DomainPolicy = .{},
        /// Initial configured endpoint only; different-origin redirects lose it.
        allow_loopback: bool = false,
        lookup: ?Lookup = null,
    };

    /// Borrowed final headers, valid only for the duration of HeadPolicy.check.
    pub const Head = struct {
        status: u16,
        status_text: []const u8,
        content_type: ?[]const u8,
        content_length: ?u64,
    };
    pub const BodyAction = enum { read, skip };
    pub const HeadPolicy = struct {
        context: ?*anyopaque = null,
        check: *const fn (?*anyopaque, Head) BodyAction,
        /// Optional decoded-byte cap selected from the final response headers.
        /// It can lower Request.max_body, and can never raise that ceiling.
        body_limit: ?*const fn (?*anyopaque, Head) usize = null,
    };
    pub const BodyState = enum { complete, truncated, skipped };
    pub const FailureReason = enum { network, aborted, timeout };

    pub const Response = struct {
        /// Final URL after redirects; null when the transport has none.
        final_url: ?[]u8,
        status: u16,
        status_text: ?[]u8 = null,
        /// Declared wire length, before transparent decompression.
        content_length: ?u64 = null,
        body_state: BodyState = .complete,
        /// Owned names and values, valid until Reply.deinit.
        headers: []ResponseHeader = &.{},
        /// The joined Content-Type header value; null when absent.
        content_type: ?[]u8,
        /// At most `Request.max_body` bytes.
        body: []u8,

        /// Borrowed coalesced value; field names are case-insensitive.
        pub fn header(self: Response, name: []const u8) ?[]const u8 {
            for (self.headers) |entry| if (std.ascii.eqlIgnoreCase(entry.name, name)) return entry.value;
            return null;
        }
    };

    pub const Phase = enum { fetch, body };

    /// A network failure with the message Node's fetch would have raised.
    pub const Failure = struct { phase: Phase, message: []u8, reason: FailureReason = .network };

    pub const Reply = union(enum) {
        response: Response,
        failed: Failure,

        pub fn deinit(self: Reply, alloc: Allocator) void {
            switch (self) {
                .response => |r| {
                    if (r.final_url) |url| alloc.free(url);
                    if (r.content_type) |ct| alloc.free(ct);
                    if (r.status_text) |text| alloc.free(text);
                    for (r.headers) |entry| {
                        alloc.free(entry.name);
                        alloc.free(entry.value);
                    }
                    alloc.free(r.headers);
                    alloc.free(r.body);
                },
                .failed => |f| alloc.free(f.message),
            }
        }
    };

    pub const Vt = struct {
        fetch: *const fn (self: *Http, alloc: Allocator, req: Request, cancel: ?*tools.CancelSrc) error{OutOfMemory}!Reply,
    };

    pub fn fetch(self: *Http, alloc: Allocator, req: Request, cancel: ?*tools.CancelSrc) error{OutOfMemory}!Reply {
        return self.vt.fetch(self, alloc, req, cancel);
    }

    pub fn Bind(comptime T: type, comptime method: fn (*T, Allocator, Request, ?*tools.CancelSrc) error{OutOfMemory}!Reply) type {
        return struct {
            pub const vt = Vt{ .fetch = fetchFn };
            fn fetchFn(http: *Http, alloc: Allocator, req: Request, cancel: ?*tools.CancelSrc) error{OutOfMemory}!Reply {
                const self: *T = @fieldParentPtr("http", http);
                return method(self, alloc, req, cancel);
            }
        };
    }
};

/// Pi's `ctx.ui.confirm(title, message)` for a native port of an extension tool
/// (P14's `ssh_run` is the tool that asks). Pi's extension UI hands the
/// extension a boolean: `true` runs the effect, `false` does not.
///
/// Pi's no-UI context is part of the rule, not an accident of pz: in `-p` and
/// `--mode json` a run has no UI, `ExtensionRunner.hasUI()` is false
/// (`core/extensions/runner.js:404-405`, the context is `noOpUIContext`), and
/// `noOpUIContext.confirm` is `async () => false` (`:132-134`). An extension
/// that asks there is answered "no". `Ctx.askConfirm` is the same answer.
pub const Confirm = struct {
    vt: *const Vt,

    /// The two arguments of Pi's `ctx.ui.confirm(title, message)`, borrowed
    /// for the length of the call. `message` is what the extension wants the
    /// user to see before the effect happens.
    pub const Request = struct {
        title: []const u8,
        message: []const u8,
        /// The call that asks, and what ends the wait. `Ctx.askConfirm` sets both.
        call_id: []const u8 = "",
        cancel: ?*tools.CancelSrc = null,
    };

    /// Pi's `confirm` resolves to a boolean: `yes` is `true`, `no` is `false`.
    pub const Answer = enum { yes, no };

    pub const Vt = struct {
        ask: *const fn (self: *Confirm, req: Request) anyerror!Answer,
    };

    pub fn ask(self: *Confirm, req: Request) !Answer {
        return self.vt.ask(self, req);
    }

    pub fn Bind(comptime T: type, comptime ask_fn: fn (*T, Request) anyerror!Answer) type {
        return struct {
            pub const vt = Vt{ .ask = askFn };
            fn askFn(c: *Confirm, req: Request) anyerror!Answer {
                const self: *T = @fieldParentPtr("confirm", c);
                return ask_fn(self, req);
            }
        };
    }
};

pub const Ctx = struct {
    alloc: Allocator,
    /// The id of the tool call this runs for. Empty outside a model's call.
    call_id: []const u8 = "",
    /// The transport of a tool that opens connections. Null for a tool that does
    /// not (`ssh_run` runs a program, it fetches no URL).
    http: ?*Http = null,
    env: Env = .{},
    cancel: ?*tools.CancelSrc = null,
    now_ms: i64 = 0,
    /// P14: how a tool asks the user before an effect it may not take on its
    /// own. Null is Pi's `noOpUIContext` — a run without a UI — and
    /// `askConfirm` answers `no`, exactly as `noOpUIContext.confirm` does.
    confirm: ?*Confirm = null,
    /// The run's home directory (Node's `os.homedir()`). P13's `sleep_time`
    /// keeps the shared Mstore store's PID file next to Pi's agent directory
    /// under it, so the tool owns the same file the extension owns. Null when
    /// the run has no home directory.
    home: ?[]const u8 = null,
    /// P20: the run's subagent jobs. The `subagent` and `bg_wait` tools of the
    /// `pi-subagents` package start and wait for child agents through it.
    /// Null when the run has no subagent registry.
    subagents: ?*subagents.Run = null,
    /// How a tool that runs a program (`ssh_run`) reaches the system. The real
    /// run is `pi_proc.std_runner`, which polls `cancel` and kills the child;
    /// a test hands in a canned or capturing runner instead.
    proc: pi_proc.Runner = pi_proc.std_runner,
    /// P23: the session's retained `pi-web-access` state — the search results,
    /// fetched URLs and research artifacts that `get_search_content` and
    /// `source_check` read back — and the endpoints the package's backends are
    /// reached at. One per run; the handlers answer `not configured` without it.
    web_access: ?*web_access.Store = null,
    /// The run-owned model catalog and auth resolver; borrowed for the call.
    models: ?*const @import("model_access.zig").Access = null,
    /// P21: the run's `pi-advisor-flow` state — its settings, the advice it has
    /// issued, and the model request seam that reaches the run's provider
    /// stack. Null answers the package's tools with `not configured`.
    advisor: ?*advisor.Session = null,
    /// P17: the session the `recall` tool of the `pi-blackhole` package reads
    /// — its session file's bytes, its cwd and its `recallResponseMaxChars`.
    /// Null for a run without a session (the tool answers the package's
    /// `No session file available.`).
    blackhole: ?*blackhole.Session = null,
    /// P20: the reviewer child's watchdog seam (`watchdog_diff`,
    /// `watchdog_warn`). Null answers the tools with `not configured`.
    watchdog: ?*const WatchdogBridge = null,

    pub fn canceled(self: *const Ctx) bool {
        return if (self.cancel) |source| source.isCanceled() else false;
    }

    /// Pi's `await ctx.ui.confirm(title, message)`, as an answer: the run's UI
    /// when it has one, and `no` when it does not — `noOpUIContext.confirm` is
    /// `async () => false` (`core/extensions/runner.js:132-134`), which is the
    /// branch a `-p` or `--mode json` extension sees.
    pub fn askConfirm(self: *const Ctx, req: Confirm.Request) !Confirm.Answer {
        const source = self.confirm orelse return .no;
        var full = req;
        full.call_id = self.call_id;
        full.cancel = self.cancel;
        return source.ask(full);
    }
};

pub const Handler = *const fn (ctx: *const Ctx, args: Value) anyerror!Outcome;

/// The validated `watchdog_warn` arguments (`review.js` WatchdogWarnParams).
pub const WatchdogWarn = struct {
    severity: []const u8,
    importance: []const u8,
    summary: []const u8,
    evidence: []const u8,
    recommended_action: []const u8,
    category: ?[]const u8 = null,
};

/// How the reviewer's two tools reach the app's per-child watchdog state.
/// Core owns no watchdog state: the app supplies `context` and the callbacks
/// (diff baseline, findings, delivery). Outcomes are owned by `alloc`.
pub const WatchdogBridge = struct {
    context: ?*anyopaque = null,
    diff_fn: *const fn (context: ?*anyopaque, alloc: Allocator, path: ?[]const u8, stat: bool) anyerror!Outcome,
    warn_fn: *const fn (context: ?*anyopaque, alloc: Allocator, warn: WatchdogWarn) anyerror!Outcome,
    /// `watchdog_ask`: one question with its evidence; null when the review may not ask.
    ask_fn: ?*const fn (context: ?*anyopaque, alloc: Allocator, question: []const u8, evidence: []const u8) anyerror!Outcome = null,
};

pub const Spec = struct {
    /// The exact public tool name.
    name: []const u8,
    label: []const u8,
    description: []const u8,
    /// A description the extension chooses when it is loaded (P05's
    /// `memory.ts` freezes `SHARED_MEMORY` at import time and publishes one of
    /// two texts). The run is the load: the function sees the environment and
    /// home the profile loads under. Null publishes `description` unchanged.
    description_fn: ?*const fn (env: Env, home: ?[]const u8) []const u8 = null,
    /// The one-line snippet Pi puts in its tool section for this tool.
    /// P23: the `pi-web-access` package registers one per tool; pz records it
    /// but does not render it yet.
    prompt_snippet: []const u8 = "",
    /// Pi's `promptGuidelines` for the tool: the extra rules its prompt's tool
    /// section carries. P21: the `pi-advisor-flow` package registers one for
    /// `ask_advisor` (`register-ask-advisor.ts:316-318`); pz records it, and
    /// the Pi-profile prompt path renders extension guidelines from the
    /// extension host only, so a native plugin tool's list is not injected yet.
    prompt_guidelines: []const []const u8 = &.{},
    /// The exact parameter schema JSON Pi sends to providers.
    schema_json: []const u8,
    /// The Pi extension that registers this tool.
    ext: Ext,
    /// Whether Pi keeps the tool active in Plan mode.
    plan: bool,
    /// The tool opens network connections: `--offline` removes it.
    network: bool,
    /// The schema was built with `Type.*`, so `Value.Convert` is effective.
    typebox: bool = true,
    /// Registered for a child's own toolset, not for ordinary autoload: the
    /// package-enable pass skips it (`isInternal`); an explicit
    /// `setPluginEnabled` still publishes it.
    internal: bool = false,
    /// Whether a call only reads what the run already has. The permission modes
    /// (`core/permission.zig`) ask before every other one, so a tool that
    /// leaves this out is asked about. `list` is a tool whose
    /// `{"action":"list"}` only reads and whose other calls act.
    reads: enum { no, list, yes } = .no,
    handler: Handler,

    pub const Ext = union(enum) {
        /// A direct extension file: its basename and the sha256 (lowercase hex)
        /// of the source this port was last reviewed against. The basename is
        /// what enables the port; a file with other bytes, or one that cannot
        /// be read, is listed as drift (`app/plugin_enable.zig`, `matchFile`).
        file: struct { name: []const u8, sha256_hex: []const u8 },
        /// A direct extension file the inventory never captured the bytes of:
        /// it records the extension's name and its tool's schema only (P14's
        /// `ssh_run.ts`). Any file with that basename is taken for it.
        unpinned: struct { name: []const u8 },
        /// An npm package whose `pi.extensions` registers the tool.
        package: []const u8,
        /// An npm package whose `pi.extensions` registers the tool, where pz
        /// ports the tool alone: the package's extension resource stays
        /// pending, because the rest of what the package registers (P20's
        /// nineteen commands) is not ported yet.
        package_tool: []const u8,
    };
};

/// Every native plugin tool. The index is the tool's bit in `Set`.
pub const table = [_]Spec{
    web_fetch.spec,
    ssh_run.spec,
    // P05: the owner's `memory.ts` extension tool, native. Pi loads it before
    // `sleep_time.ts` (extension files load in name order), and the row list
    // keeps that order.
    memory.spec,
    // P13: the owner's `sleep_time.ts` extension tool, in the inventory's
    // registration order (the Pi profile inventory, row P13).
    mstore.spec,
    subagents.subagent_spec,
    subagents.bg_wait_spec,
    workflow.spec,
    subagents_watchdog.diff_spec,
    subagents_watchdog.warn_spec,
    subagents_watchdog.ask_spec,
    // P23: the owner's `pi-web-access` 0.33.0 package, in the inventory's
    // registration order (the Pi profile inventory, row P23).
    web_access.search,
    web_access.source_check,
    web_access.fetch_content,
    web_access.get_search_content,
    // P21: the owner's `pi-advisor-flow` 0.8.3 package, in its registration
    // order (`tools/registration.ts:39-42`).
    advisor.ask_advisor,
    advisor.record_advisor_outcome,
    // P17: the owner's `pi-blackhole` 0.5.3 package, whose extension registers
    // `recall` (`src/tools/recall.ts:414`).
    blackhole.recall,
};

pub const Set = struct {
    enabled: [table.len]bool = @splat(false),

    pub fn any(self: Set) bool {
        for (self.enabled) |on| if (on) return true;
        return false;
    }
};

pub fn indexOf(name: []const u8) ?usize {
    for (table, 0..) |spec, i| if (std.mem.eql(u8, spec.name, name)) return i;
    return null;
}

/// Whether this call of a plugin tool only reads (`Spec.reads`). A name that is
/// not in the table, or arguments that do not parse, are not a read.
pub fn readsOnly(name: []const u8, args_json: []const u8) bool {
    const at = indexOf(name) orelse return false;
    return switch (table[at].reads) {
        .no => false,
        .yes => true,
        .list => blk: {
            var buf: [1024]u8 = undefined;
            var fixed = std.heap.FixedBufferAllocator.init(&buf);
            // The handler lists for an `action` without a `task`.
            const Shape = struct { action: []const u8, task: ?Value = null };
            const args = std.json.parseFromSliceLeaky(Shape, fixed.allocator(), args_json, .{ .ignore_unknown_fields = true }) catch break :blk false;
            break :blk args.task == null and std.mem.eql(u8, args.action, "list");
        },
    };
}

pub fn matchesFile(spec: Spec, basename: []const u8, sha256_hex: []const u8) bool {
    return switch (spec.ext) {
        .file => |file| std.mem.eql(u8, file.name, basename) and std.ascii.eqlIgnoreCase(file.sha256_hex, sha256_hex),
        .unpinned => |file| std.mem.eql(u8, file.name, basename),
        .package, .package_tool => false,
    };
}

pub fn matchesPackage(spec: Spec, package_name: []const u8) bool {
    return switch (spec.ext) {
        .file, .unpinned => false,
        .package => |name| std.mem.eql(u8, name, package_name),
        .package_tool => false,
    };
}

/// The package whose extension registers this tool, when the tool is a
/// package's tool. P20's two tools are the tools of `pi-subagents`: the
/// package's extension resource stays pending, because pz ports the tools
/// and not the package's commands.
pub fn matchesPackageTool(spec: Spec, package_name: []const u8) bool {
    return switch (spec.ext) {
        .file, .unpinned, .package => false,
        .package_tool => |name| std.mem.eql(u8, name, package_name),
    };
}

pub const CheckError = error{ OutOfMemory, InvalidRawJson, InputLimit, InvalidValue, OutputLimit, UnsupportedSchema, UnsupportedValue };

/// The result of validating one call's raw arguments. Both slices are owned.
pub const Checked = union(enum) {
    /// The complete pi-ai validation message.
    invalid: []u8,
    /// The normalized arguments as JSON.
    valid: []u8,

    pub fn deinit(self: Checked, alloc: Allocator) void {
        switch (self) {
            inline else => |bytes| alloc.free(bytes),
        }
    }
};

const raw_storage_limit = 1024 * 1024;

/// pi-ai `validateToolArguments` over the model's raw argument text.
/// OutOfMemory is returned as is; every other error is an explicit native limit.
pub fn check(alloc: Allocator, name: []const u8, schema_json: []const u8, typebox: bool, raw: []const u8) CheckError!Checked {
    try todo_input.preflight(raw);
    const args = std.json.parseFromSlice(Value, alloc, raw, .{
        .allocate = .alloc_always,
        .parse_numbers = false,
        .duplicate_field_behavior = .use_last,
        .max_value_len = raw_storage_limit,
    }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.InvalidRawJson,
    };
    defer args.deinit();
    const schema = std.json.parseFromSlice(Value, alloc, schema_json, .{
        .parse_numbers = false,
        .duplicate_field_behavior = .use_last,
    }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.UnsupportedSchema,
    };
    defer schema.deinit();
    var prepared = try pi_args.prepareWith(alloc, name, schema.value, typebox, .extended, args.value);
    defer prepared.deinit();
    switch (prepared.outcome) {
        .invalid => |message| return .{ .invalid = try alloc.dupe(u8, message) },
        .valid => |value| return .{ .valid = try std.json.Stringify.valueAlloc(alloc, value, .{}) },
    }
}

/// Live arguments arrive as binary64/WTF-8 values, never a stringify projection.
/// The returned Prepared owns its clone and stays alive through handler execution.
pub fn checkLive(alloc: Allocator, name: []const u8, schema_json: []const u8, typebox: bool, args: Value) CheckError!pi_args.Prepared {
    const pj = @import("../pi_stream_json.zig");
    if (schema_json.len > raw_storage_limit) return error.InputLimit;
    var schema = pj.parseStrict(alloc, schema_json, .{}) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.LimitExceeded => return error.InputLimit,
        else => return error.UnsupportedSchema,
    };
    defer schema.deinit();
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    return pi_args.prepareLiveWith(alloc, name, try pi_args.schemaFromPi(arena.allocator(), schema.value), typebox, .extended, args);
}

// ---------------------------------------------------------------------------
// Tests: host contracts that do not need a handler or a socket.
// ---------------------------------------------------------------------------

test "P16 plugin table is addressed by exact public name" {
    try std.testing.expectEqual(@as(?usize, 0), indexOf("web_fetch"));
    try std.testing.expectEqual(@as(?usize, null), indexOf("mcp__web__web_fetch"));
    try std.testing.expectEqual(@as(?usize, null), indexOf("web"));
    for (table) |spec| {
        try std.testing.expect(std.mem.indexOf(u8, spec.name, "__") == null);
        try std.testing.expect(spec.schema_json.len > 2);
    }
}

test "P16 extension identity: a direct file matches by name and pinned hash, a package by name" {
    const file = table[0];
    const pinned = file.ext.file.sha256_hex;
    try std.testing.expect(matchesFile(file, "web.ts", pinned));
    var upper: [64]u8 = undefined;
    try std.testing.expect(matchesFile(file, "web.ts", std.ascii.upperString(&upper, pinned)));
    const zeros: [64]u8 = @splat('0');
    try std.testing.expect(!matchesFile(file, "web.ts", &zeros));
    try std.testing.expect(!matchesFile(file, "web2.ts", pinned));
    try std.testing.expect(!matchesPackage(file, "web.ts"));
    const pkg: Spec = .{
        .name = "x",
        .label = "X",
        .description = "d",
        .schema_json = "{}",
        .ext = .{ .package = "pi-web-access" },
        .plan = false,
        .network = false,
        .handler = file.handler,
    };
    try std.testing.expect(matchesPackage(pkg, "pi-web-access"));
    try std.testing.expect(!matchesPackage(pkg, "pi-web-access2"));
    try std.testing.expect(!matchesFile(pkg, "pi-web-access", pinned));
}

test "P16 check returns the exact pi-ai message or the normalized JSON, and OOM propagates" {
    const alloc = std.testing.allocator;
    const schema = table[0].schema_json;
    var bad = try check(alloc, "web_fetch", schema, true, "{}");
    defer bad.deinit(alloc);
    try std.testing.expect(bad == .invalid);
    try std.testing.expect(std.mem.startsWith(u8, bad.invalid, "Validation failed for tool \"web_fetch\":"));
    var good = try check(alloc, "web_fetch", schema, true, "{\"url\":\"http://a/\",\"max_bytes\":\"12\",\"as\":\"auto\"}");
    defer good.deinit(alloc);
    try std.testing.expect(good == .valid);
    const parsed = try std.json.parseFromSlice(Value, alloc, good.valid, .{});
    defer parsed.deinit();
    try std.testing.expectEqual(@as(f64, 12), switch (parsed.value.object.get("max_bytes").?) {
        .float => |f| f,
        .integer => |i| @as(f64, @floatFromInt(i)),
        else => return error.TestUnexpectedResult,
    });
    try std.testing.expectError(error.InvalidRawJson, check(alloc, "web_fetch", schema, true, "not json"));
    var failing = std.testing.FailingAllocator.init(alloc, .{ .fail_index = 0 });
    try std.testing.expectError(error.OutOfMemory, check(failing.allocator(), "web_fetch", schema, true, "{\"url\":\"http://a/\"}"));
}

test "P14-SSH ssh_run is a native plugin tool, matched by its extension's name" {
    const at = indexOf("ssh_run") orelse return error.TestUnexpectedResult;
    const ssh = table[at];
    try std.testing.expectEqualStrings("ssh_run", ssh.name);
    try std.testing.expectEqualStrings(ssh_run.schema_json, ssh.schema_json);
    try std.testing.expectEqualStrings(ssh_run.description, ssh.description);
    // The inventory never captured `ssh_run.ts` itself, so the file matches by
    // its basename alone (`unpinned`); other names and packages never match.
    try std.testing.expectEqualStrings("ssh_run.ts", ssh.ext.unpinned.name);
    const any_hash: [64]u8 = @splat('0');
    try std.testing.expect(matchesFile(ssh, "ssh_run.ts", &any_hash));
    try std.testing.expect(!matchesFile(ssh, "ssh_run2.ts", &any_hash));
    try std.testing.expect(!matchesFile(ssh, "web.ts", &any_hash));
    try std.testing.expect(!matchesPackage(ssh, "pi-ssh"));
    // A pinned spec still refuses another file of the same name.
    try std.testing.expect(!matchesFile(table[0], "web.ts", &any_hash));
    // `unpinned` is a name-only identity: no hash can change the answer.
    try std.testing.expect(matchesFile(ssh, "ssh_run.ts", ""));
}
