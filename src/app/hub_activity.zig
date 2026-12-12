//! Row P09: the Hub activity capture and the two commands the owner's
//! `provider-hub.ts` registers.
//!
//! The captured inventory (the Pi profile inventory, row P09) records the
//! extension's registrations: the twenty `hub_*` tools, the commands
//! `hub-activity-status` and `hub-refresh`, and the eight events
//! `session_start`, `session_shutdown`, `turn_start`, `agent_settled`, `input`,
//! `before_agent_start`, `tool_result` and `message_end`.
//!
//! The inventory records the two command *names* and nothing else about them:
//! no description, no output text, and no rule that turns the capture on. The
//! texts below, the directory the events are staged in and the enablement rule
//! are pz's own.
//!
//! The capture itself is pz's own too: `core/hub/activity.zig` holds the
//! event model and `core/hub/activity_queue.zig` the durable spool, and both
//! were written for this row and never reached a run.
//!
//! What is pz's own, in one place:
//!
//!   * the capture is on when the profile loads the extension *and* the run
//!     has a spool to stage the events in;
//!   * the spool is a directory pz owns beside the session directory;
//!   * the repository the capture observes is the `.git` directory at the
//!     run's working directory;
//!   * the token counts pz reports are cache-inclusive, the way the
//!     OpenAI-compatible dialects the Hub provider speaks report them;
//!   * the two commands' texts.
//!
//! The queue is a Windows-only filesystem in pz (`activity_queue.Queue.init`
//! refuses any other host), so a run on another host has the commands and
//! reports that the capture has no spool.
const std = @import("std");
const iog = @import("iog");
const builtin = @import("builtin");
const activity = @import("../core/hub/activity.zig");
const queue = @import("../core/hub/activity_queue.zig");
const uuid7 = @import("../core/uuid7.zig");
const session = @import("../core/session.zig");

/// The two command names the extension registers (the Pi profile inventory,
/// row P09). The inventory records the names only.
pub const status_command = "hub-activity-status";
pub const refresh_command = "hub-refresh";

/// The descriptions pz shows for the two commands in the picker and in
/// `/help`. The inventory records no description for either command, so these
/// texts are pz's own.
pub const status_description = "Show the Hub activity capture: its state, the pending and the dropped events";
pub const refresh_description = "Refresh the Hub model catalog from the hub (and publish the buffered activity events)";

/// Why a run has no capture.
pub const Reason = enum {
    /// The profile does not load the extension, so the run has no capture.
    not_published,
    /// The run has no directory to stage the events in.
    no_spool,
    /// The spool filesystem is not the one the queue supports.
    unsupported_filesystem,
    /// The spool directory could not be opened.
    spool_unavailable,

    pub fn text(self: Reason) []const u8 {
        return switch (self) {
            .not_published => "the profile does not load provider-hub.ts",
            .no_spool => "the run has no activity spool directory",
            .unsupported_filesystem => "the activity spool needs the Windows filesystem",
            .spool_unavailable => "the activity spool directory could not be opened",
        };
    }
};

/// The spool the capture stages its events in.
///
/// The queue of `core/hub/activity_queue.zig` is the real one. The recorder
/// holds the interface, so a caller can hand in a spool of its own: the queue
/// needs the Windows-only filesystem it was written for, and the recorder's
/// own behaviour does not.
pub const Spool = struct {
    context: ?*anyopaque = null,
    /// One event joins the spool's buffer.
    enqueue: *const fn (?*anyopaque, []const u8) anyerror!void,
    /// The spool publishes what it holds.
    pump: *const fn (?*anyopaque) anyerror!void,
    /// The spool delivers what it holds.
    flush: *const fn (?*anyopaque) anyerror!void,
    /// The spool drains its buffer before the deadline.
    drain: *const fn (?*anyopaque, u64) anyerror!void,
    /// The spool's state.
    status: *const fn (?*anyopaque) Status,

    pub const Status = struct {
        buffered: usize = 0,
        pending: usize = 0,
        dropped: usize = 0,
        last_error: ?[]const u8 = null,
    };
};

/// The run's capture: the capture itself, the spool it stages the events in,
/// and the events the run feeds it.
///
/// The recorder is the only place that knows how the eight recorded events map
/// onto the capture's own event model, so the run wires one function per
/// recorded event and the mapping stays in one file.
///
/// The recorder's address is part of its own wiring (the capture and the spool
/// call back into it), so it lives where the run keeps it: the caller owns the
/// storage and `init` fills it.
pub const Recorder = struct {
    alloc: std.mem.Allocator,
    /// The capture, when the run has one.
    capture: ?activity.Capture = null,
    /// The queue the run's spool is, when the run built one.
    queue: ?queue.Queue = null,
    /// The spool the capture stages its events in, when the run has one.
    spool: ?Spool = null,
    /// Why the run has no capture, when it has none.
    reason: Reason = .not_published,
    /// The events the capture refused. The capture keeps its own reason for a
    /// delivery failure; this counts the ones it answered with an error.
    failures: usize = 0,
    /// The name of each tool call the session events carry, by call id, so the
    /// `tool_result` event can name the tool it belongs to.
    calls: std.StringHashMapUnmanaged([]u8) = .empty,

    pub const Options = struct {
        /// The run publishes the extension's tools, so it has a capture.
        enabled: bool = false,
        /// The directory the events are staged in. Null leaves the run without
        /// a spool of its own.
        spool_dir: ?[]const u8 = null,
        /// The spool the events are staged in. Null builds the run's own from
        /// `spool_dir`.
        spool: ?Spool = null,
        /// The run's session id, and the directory it runs in.
        session_id: []const u8 = "",
        cwd: []const u8 = "",
    };

    pub fn init(self: *Recorder, alloc: std.mem.Allocator, options: Options) !void {
        self.* = .{ .alloc = alloc };
        errdefer self.deinit();
        if (!options.enabled) {
            self.reason = .not_published;
            return;
        }
        const spool_dir = options.spool_dir orelse {
            self.reason = .no_spool;
            return;
        };
        var spool = options.spool;
        if (spool == null) {
            if (builtin.os.tag != .windows) {
                // The queue's filesystem is a Windows-only one. The run has no
                // spool here, and the queue's own file operations are not part
                // of this build.
                self.reason = .unsupported_filesystem;
                return;
            }
            self.queue = queue.Queue.init(alloc, .{ .spool_dir = options.spool_dir.? }, .{
                .clock = .{ .context = null, .monotonic_ms = monotonicMs, .wall_ms = wallMs },
                .uuid = .{ .context = null, .next = nextUuid },
                .delivery = .{ .context = self, .send = deliver },
            }) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                error.UnsupportedActivityFilesystem => {
                    self.reason = .unsupported_filesystem;
                    return;
                },
                else => {
                    self.reason = .spool_unavailable;
                    return;
                },
            };
            spool = .{ .context = self, .enqueue = queueEnqueue, .pump = queuePump, .flush = queueFlush, .drain = queueDrain, .status = queueStatus };
        }
        self.spool = spool;
        var instance: [36]u8 = undefined;
        uuid7.uuidv7Into(&instance, iog.unixMilli());
        const config: activity.Config = .{
            .schema_version = 1,
            .enabled_sources = &.{"pz"},
            .source_instance_id = &instance,
            .spool_dir = spool_dir,
        };
        self.capture = try activity.Capture.init(alloc, config, .{
            .clock = .{ .context = null, .monotonic_ms = monotonicMs, .wall_ms = wallMs },
            .uuid = .{ .context = null, .next = nextUuid },
            .sink = .{ .context = spool.?.context, .enqueue = spool.?.enqueue },
            .observer = .{ .context = self, .begin = observe },
            .driver = .{ .context = spool.?.context, .flush = spool.?.flush, .drain = spool.?.drain },
        });
        // The run's session is the capture's first event.
        self.sessionStart(options.session_id, options.cwd);
    }

    /// Frees every call the recorder keeps, key and name: it owns both.
    fn clearCalls(self: *Recorder) void {
        var it = self.calls.iterator();
        while (it.next()) |entry| {
            self.alloc.free(entry.key_ptr.*);
            self.alloc.free(entry.value_ptr.*);
        }
        self.calls.clearRetainingCapacity();
    }

    pub fn deinit(self: *Recorder) void {
        if (self.capture) |*capture| capture.deinit();
        if (self.queue) |*value| value.deinit();
        self.clearCalls();
        self.calls.deinit(self.alloc);
        self.* = undefined;
    }

    /// Whether the run has a capture.
    pub fn enabled(self: *const Recorder) bool {
        return self.capture != null;
    }

    // ── The eight recorded events ──────────────────────────────────────────

    /// `session_start`: the run's session begins.
    pub fn sessionStart(self: *Recorder, session_id: []const u8, cwd: []const u8) void {
        const capture = if (self.capture) |*value| value else return;
        self.deliverToCapture(capture, .{ .session_start = .{ .client_session_id = session_id, .cwd = cwd } });
    }

    /// Move the live TUI's capture to a different session in this project.
    pub fn selectSession(self: *Recorder, sid: []const u8) void {
        const capture = if (self.capture) |*value| value else return;
        const previous = capture.context(null, null) orelse return;
        if (std.mem.eql(u8, previous.client_session_id, sid)) return;

        // The shared spool stays open across a session switch.
        capture.endSession() catch {
            self.failures += 1;
        };
        self.clearCalls();
        self.sessionStart(sid, previous.cwd);
    }

    /// `input`: the user sent a message.
    pub fn input(self: *Recorder) void {
        const capture = if (self.capture) |*value| value else return;
        self.deliverToCapture(capture, .{ .input_started = .{} });
    }

    /// `before_agent_start`: the run is about to ask the model.
    pub fn beforeAgentStart(self: *Recorder) void {
        const capture = if (self.capture) |*value| value else return;
        self.deliverToCapture(capture, .{ .turn_start = {} });
    }

    /// `turn_start`: the turn begins.
    pub fn turnStart(self: *Recorder) void {
        const capture = if (self.capture) |*value| value else return;
        self.deliverToCapture(capture, .{ .turn_start = {} });
    }

    /// `tool_result`: a tool call finished.
    pub fn toolResult(self: *Recorder, tool_name: []const u8, success: bool) void {
        const capture = if (self.capture) |*value| value else return;
        const context = capture.context(null, null) orelse return;
        self.deliverToCapture(capture, .{ .tool_completed = .{
            .context = context,
            .tool_name = tool_name,
            .success = success,
        } });
    }

    /// `message_end`: the assistant's message ended.
    ///
    /// The usage is what the run knows about the reply: the provider and the
    /// model, and the token counts. A run that knows no usage records the
    /// message end without one.
    pub fn messageEnd(self: *Recorder, usage: ?activity.UsageInput) void {
        const capture = if (self.capture) |*value| value else return;
        const context = capture.context(null, null) orelse return;
        const usage_input = usage orelse return;
        self.deliverToCapture(capture, .{ .assistant_usage = .{
            .context = context,
            .usage = usage_input,
            .relay_mirror = false,
        } });
    }

    /// `agent_settled`: the run is over.
    pub fn agentSettled(self: *Recorder) void {
        const capture = if (self.capture) |*value| value else return;
        self.deliverToCapture(capture, .{ .settled = {} });
    }

    /// `session_shutdown`: the session ends.
    pub fn sessionShutdown(self: *Recorder, deadline_ms: u64) void {
        const capture = if (self.capture) |*value| value else return;
        capture.shutdown(deadline_ms) catch {
            self.failures += 1;
        };
    }

    /// The session events the run records: the user's message, the assistant's
    /// message, the tool calls and their results, the usage and the stop.
    ///
    /// The tool name a result belongs to is the name of the call it answers,
    /// so the recorder keeps the names the session events carry.
    ///
    /// The mapping onto the eight recorded events is pz's own:
    ///
    ///   * the prompt entry is the `input` event, and the run's turn begins
    ///     with it, so it is also the `before_agent_start` and the `turn_start`
    ///     event;
    ///   * a tool call is the start of the next turn, so it is the
    ///     `turn_start` event as well;
    ///   * the tool result is the `tool_result` event;
    ///   * the usage entry is the `message_end` event: the assistant's message
    ///     ended and the run knows what it cost;
    ///   * the stop entry is the `agent_settled` event: the agent stopped.
    pub fn onSessionEvent(self: *Recorder, event: session.Event) void {
        switch (event.data) {
            .prompt => {
                self.input();
                if (!event.steering_prompt) self.beforeAgentStart();
                self.turnStart();
            },
            .tool_call => |call| {
                // The key is the recorder's own copy: the event's memory belongs to the store and is
                // freed once it has published. (Under the old arena allocator the borrowed key stayed
                // valid by accident; with real frees it dangled and the next lookup crashed.)
                const owned = self.alloc.dupe(u8, call.name) catch {
                    self.failures += 1;
                    return;
                };
                const key = self.alloc.dupe(u8, call.id) catch {
                    self.alloc.free(owned);
                    self.failures += 1;
                    return;
                };
                if (self.calls.fetchRemove(call.id)) |old| {
                    self.alloc.free(old.key);
                    self.alloc.free(old.value);
                }
                self.calls.put(self.alloc, key, owned) catch {
                    self.alloc.free(key);
                    self.alloc.free(owned);
                    self.failures += 1;
                };
                self.turnStart();
            },
            .tool_result => |result| {
                const entry = self.calls.fetchRemove(result.id) orelse return;
                defer self.alloc.free(entry.key);
                defer self.alloc.free(entry.value);
                self.toolResult(entry.value, !result.is_err);
            },
            .usage => |usage| {
                const state = event.state orelse return;
                self.messageEnd(.{
                    .provider = state.provider,
                    .model = state.model,
                    .input = .{ .integer = @intCast(usage.in_tok) },
                    .output = .{ .integer = @intCast(usage.out_tok) },
                    .cache_read = .{ .integer = @intCast(usage.cache_read) },
                    .cache_write = .{ .integer = @intCast(usage.cache_write) },
                    .reasoning = .unknown,
                    .input_basis = .cache_inclusive,
                });
            },
            .stop => self.agentSettled(),
            else => {},
        }
    }

    // ── The two commands ───────────────────────────────────────────────────

    /// The text `/hub-activity-status` prints.
    pub fn statusText(self: *const Recorder, alloc: std.mem.Allocator) ![]u8 {
        if (self.capture == null) {
            return std.fmt.allocPrint(alloc, "Hub activity capture: unavailable ({s})\n", .{self.reason.text()});
        }
        const state = self.capture.?.status();
        const spool = if (self.spool) |spool| spool.status(spool.context) else null;
        var out: std.Io.Writer.Allocating = .init(alloc);
        errdefer out.deinit();
        try out.writer.print("Hub activity capture: {s}\n", .{@tagName(state.state)});
        try out.writer.print("capture: pending={d} dropped={d} last_error={s}\n", .{
            state.pending,
            state.dropped,
            failureText(state.last_error),
        });
        if (spool) |status| {
            try out.writer.print("spool: buffered={d} pending={d} dropped={d} last_error={s}\n", .{
                status.buffered,
                status.pending,
                status.dropped,
                status.last_error orelse "none",
            });
        } else {
            try out.writer.writeAll("spool: none\n");
        }
        if (self.failures != 0) {
            try out.writer.print("refused: {d}\n", .{self.failures});
        }
        return out.toOwnedSlice();
    }

    /// The text `/hub-refresh` prints.
    ///
    /// The refresh publishes the events the capture buffered into the spool,
    /// where the reader of the spool picks them up. The delivery of what the
    /// spool holds is the relay's own work: pz has no relay endpoint, so the
    /// refresh stages and reports.
    pub fn refreshText(self: *const Recorder, alloc: std.mem.Allocator) ![]u8 {
        const spool = self.spool orelse {
            return std.fmt.allocPrint(alloc, "Hub activity refresh: no spool ({s})\n", .{self.reason.text()});
        };
        const before = spool.status(spool.context).buffered;
        spool.pump(spool.context) catch |err| {
            return std.fmt.allocPrint(alloc, "Hub activity refresh: failed ({s})\n", .{@errorName(err)});
        };
        const after = spool.status(spool.context);
        return std.fmt.allocPrint(alloc, "Hub activity refresh: published {d} event(s), {d} pending in the spool\n", .{
            before - after.buffered,
            after.pending,
        });
    }

    // ── Internals ──────────────────────────────────────────────────────────

    fn deliverToCapture(self: *Recorder, capture: *activity.Capture, event: activity.Event) void {
        capture.onEvent(event) catch {
            self.failures += 1;
        };
    }

    fn failureText(failure: ?activity.Failure) []const u8 {
        const value = failure orelse return "none";
        return @tagName(value);
    }
};

// ── The dependencies the capture and the spool read ─────────────────────────

fn monotonicMs(context: ?*anyopaque) u64 {
    _ = context;
    return @intCast(@divTrunc(std.Io.Clock.now(.awake, iog.get()).nanoseconds, std.time.ns_per_ms));
}

fn wallMs(context: ?*anyopaque) u64 {
    _ = context;
    return @intCast(iog.unixMilli());
}

fn nextUuid(context: ?*anyopaque, out: *[36]u8) !void {
    _ = context;
    uuid7.uuidv7Into(out, iog.unixMilli());
}

/// The spool's delivery: pz has no relay endpoint, so nothing leaves the
/// process; the events stay in the spool for the reader of the spool.
fn deliver(context: ?*anyopaque, alloc: std.mem.Allocator, request: []const u8) anyerror![]u8 {
    _ = context;
    _ = request;
    return alloc.dupe(u8, "{\"results\":[]}");
}

/// The queue-backed spool. The queue's file operations are the Windows-only
/// ones it was written for; on another host the run has no queue at all.
fn queueEnqueue(context: ?*anyopaque, raw: []const u8) anyerror!void {
    const self: *Recorder = @ptrCast(@alignCast(context.?));
    const value = if (self.queue) |*queue_value| queue_value else return error.LocalQueueUnavailable;
    try value.enqueue(raw);
}

fn queuePump(context: ?*anyopaque) anyerror!void {
    if (builtin.os.tag != .windows) return;
    const self: *Recorder = @ptrCast(@alignCast(context.?));
    const value = if (self.queue) |*queue_value| queue_value else return error.LocalQueueUnavailable;
    try value.pump();
}

fn queueFlush(context: ?*anyopaque) anyerror!void {
    if (builtin.os.tag != .windows) return;
    const self: *Recorder = @ptrCast(@alignCast(context.?));
    const value = if (self.queue) |*queue_value| queue_value else return error.LocalQueueUnavailable;
    try value.flush();
}

fn queueDrain(context: ?*anyopaque, deadline_ms: u64) anyerror!void {
    if (builtin.os.tag != .windows) return;
    const self: *Recorder = @ptrCast(@alignCast(context.?));
    const value = if (self.queue) |*queue_value| queue_value else return error.LocalQueueUnavailable;
    try value.drain(deadline_ms);
}

fn queueStatus(context: ?*anyopaque) Spool.Status {
    const self: *Recorder = @ptrCast(@alignCast(context.?));
    const value = if (self.queue) |*queue_value| queue_value else return .{};
    const state = value.status();
    return .{
        .buffered = state.buffered,
        .pending = state.pending,
        .dropped = state.dropped,
        .last_error = if (state.last_error) |failure| @tagName(failure) else null,
    };
}

/// The capture's repository observation: the `.git` directory at the run's
/// working directory, with the branch and the commit it points at.
///
/// pz's own: the capture asks for a repository and pz answers with the one it
/// can see. A working directory that is not a repository answers with none.
fn observe(context: ?*anyopaque, capture_context: activity.Context) anyerror!void {
    const self: *Recorder = @ptrCast(@alignCast(context.?));
    var arena = std.heap.ArenaAllocator.init(self.alloc);
    defer arena.deinit();
    const repository = repositoryAt(arena.allocator(), capture_context.cwd) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
    };
    const capture = if (self.capture) |*value| value else return;
    capture.onEvent(.{ .repository_completed = .{ .context = capture_context, .repository = repository } }) catch {};
}

/// The repository at `cwd`, or null when there is none. Every string it
/// returns belongs to `alloc`.
fn repositoryAt(alloc: std.mem.Allocator, cwd: []const u8) !?activity.Repository {
    if (cwd.len == 0) return null;
    const git_dir = try std.fs.path.join(alloc, &.{ cwd, ".git" });
    var dir = std.Io.Dir.openDirAbsolute(iog.get(), git_dir, .{}) catch return null;
    defer dir.close(iog.get());
    const stat = (std.Io.File{ .handle = dir.handle, .flags = .{ .nonblocking = false } }).stat(iog.get()) catch return null;
    if (stat.kind != .directory) return null;
    var repository: activity.Repository = .{ .common_dir = git_dir, .worktree_root = cwd };
    const head = dir.readFileAlloc(iog.get(), "HEAD", alloc, .limited(4096)) catch return repository;
    const text = std.mem.trim(u8, head, " \t\r\n");
    if (std.mem.startsWith(u8, text, "ref: ")) {
        const ref = text["ref: ".len..];
        const slash = std.mem.lastIndexOfScalar(u8, ref, '/') orelse return repository;
        repository.branch = try alloc.dupe(u8, ref[slash + 1 ..]);
        const oid = dir.readFileAlloc(iog.get(), ref, alloc, .limited(128)) catch return repository;
        const value = std.mem.trim(u8, oid, " \t\r\n");
        if (value.len == 40 or value.len == 64) repository.head_oid = try alloc.dupe(u8, value);
    } else if (text.len == 40 or text.len == 64) {
        repository.head_oid = try alloc.dupe(u8, text);
    }
    return repository;
}

// ── The run's own publication ───────────────────────────────────────────────

/// Whether the run publishes the extension's two commands.
///
/// The commands exist while the profile loads `provider-hub.ts`, exactly as
/// the extension's commands exist in Pi. The picker and `/help` ask this, and
/// the slash dispatcher refuses the two names while it is false.
var published_state: bool = false;

/// The run's recorder, while the run has one.
var current_recorder: ?*Recorder = null;

pub fn setPublished(on: bool) void {
    published_state = on;
}

pub fn published() bool {
    return published_state;
}

/// The run's recorder, for the slash dispatcher.
pub fn publish(recorder: ?*Recorder) void {
    current_recorder = recorder;
}

pub fn current() ?*Recorder {
    return current_recorder;
}

/// Whether `name` is one of the two commands the extension registers.
pub fn isCommand(name: []const u8) bool {
    return std.mem.eql(u8, name, status_command) or std.mem.eql(u8, name, refresh_command);
}
