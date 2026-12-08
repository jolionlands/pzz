//! Rows P20, parts B and C (`P20-CMDS`, `P20-C`): the cost report of the
//! owner's `pi-subagents` 0.73.1 package's `/subagent-cost` command.
//!
//! The package collects the parent's and the children's token usage from the
//! session's own records and the run artifacts
//! (`src/slash/subagent-cost.js:132-276`, `collectSubagentCost`) and renders
//! them with `formatSubagentCostReport` (`:286-306`). Part B carried the
//! rendering and the arithmetic; part C carries the collection: the session
//! branch's assistant messages and compactions, the `subagent`/`bg_wait`
//! tool-result details and the slash results, the workflow receipts, the async
//! status files and the artifact metadata.
const std = @import("std");
const iog = @import("iog");
const paths = @import("subagent_paths.zig");

const Allocator = std.mem.Allocator;

/// One usage record (`emptyUsage`, `subagent-cost.js:10-12`). The numbers are
/// floats because they come from the package's `Number` fields.
pub const Usage = struct {
    input: f64 = 0,
    output: f64 = 0,
    cache_read: f64 = 0,
    cache_write: f64 = 0,
    cost: f64 = 0,
    turns: f64 = 0,

    pub fn add(self: *Usage, other: Usage) void {
        self.input += other.input;
        self.output += other.output;
        self.cache_read += other.cache_read;
        self.cache_write += other.cache_write;
        self.cost += other.cost;
        self.turns += other.turns;
    }

    /// `usageHasValue` (`subagent-cost.js:25-27`).
    pub fn hasValue(self: Usage) bool {
        return self.input != 0 or self.output != 0 or self.cache_read != 0 or
            self.cache_write != 0 or self.cost != 0 or self.turns != 0;
    }
};

/// One child row (`addChild`, `subagent-cost.js:139-158`).
pub const Child = struct {
    /// `Child <n> (<agent>)` in the package's report.
    label: []const u8,
    agent: ?[]const u8 = null,
    usage: Usage,
    session_file: ?[]const u8 = null,
};

/// The report `collectSubagentCost` returns (`subagent-cost.js:262`).
pub const Report = struct {
    parent: Usage = .{},
    children: std.ArrayListUnmanaged(Child) = .empty,
    child_total: Usage = .{},
    total: Usage = .{},
    unresolved_children: usize = 0,
};

/// One child of pz's own run (§6 R-06). The package reads a child from the
/// session's `subagent`/`bg_wait` tool-result details
/// (`subagent-cost.js:169-172`); a pz child runs with `--no-session`
/// (`child.zig:472`), so nothing writes one, and the run hands its jobs over
/// instead. One job is one child, with the package's identity `run:<id>`
/// (`:145`).
pub const RunChild = struct {
    /// The job's id: the `runId` the package's identity names.
    run_id: []const u8,
    /// The agent the child ran as.
    agent: []const u8,
    /// What the child's `usage` frames added up to (`Job.usageReport`).
    usage: Usage,
};

/// `formatTokens` (`src/shared/formatters.js:10-17`): `999`, `1.2k`, `12k`,
/// `1.5M`.
pub fn formatTokens(alloc: Allocator, n: f64) ![]u8 {
    if (!std.math.isFinite(n)) return alloc.dupe(u8, "0");
    if (n < 1000) return alloc.dupe(u8, try numberText(alloc, n));
    if (n < 10_000) return std.fmt.allocPrint(alloc, "{d:.1}k", .{n / 1000});
    if (n < 999_500) return std.fmt.allocPrint(alloc, "{d}k", .{@round(n / 1000)});
    // `Number((n / 1_000_000).toFixed(1))` prints `2` for 2.0 and `1.5` for 1.5.
    const text = try std.fmt.allocPrint(alloc, "{d:.1}", .{n / 1_000_000});
    defer alloc.free(text);
    const trimmed = if (std.mem.endsWith(u8, text, ".0")) text[0 .. text.len - 2] else text;
    return std.fmt.allocPrint(alloc, "{s}M", .{trimmed});
}

/// JS `String(n)`: an integral number prints without a fractional part.
fn numberText(alloc: Allocator, n: f64) ![]u8 {
    if (@abs(n) < 1e21 and @floor(n) == n) return std.fmt.allocPrint(alloc, "{d}", .{@as(i64, @intFromFloat(n))});
    return std.fmt.allocPrint(alloc, "{d}", .{n});
}

/// `formatCostUsage` (`subagent-cost.js:263-271`).
pub fn formatCostUsage(alloc: Allocator, label: []const u8, usage: Usage) ![]u8 {
    var extras: std.ArrayListUnmanaged(u8) = .empty;
    errdefer extras.deinit(alloc);
    if (usage.cache_read != 0) {
        const tokens = try formatTokens(alloc, usage.cache_read);
        defer alloc.free(tokens);
        try extras.print(alloc, "cache read {s}", .{tokens});
    }
    if (usage.cache_write != 0) {
        if (extras.items.len != 0) try extras.appendSlice(alloc, ", ");
        const tokens = try formatTokens(alloc, usage.cache_write);
        defer alloc.free(tokens);
        try extras.print(alloc, "cache write {s}", .{tokens});
    }
    if (usage.turns != 0) {
        if (extras.items.len != 0) try extras.appendSlice(alloc, ", ");
        try extras.print(alloc, "{d} turn{s}", .{ @as(i64, @intFromFloat(usage.turns)), if (usage.turns == 1) "" else "s" });
    }
    defer extras.deinit(alloc);
    const input = try formatTokens(alloc, usage.input);
    defer alloc.free(input);
    const output = try formatTokens(alloc, usage.output);
    defer alloc.free(output);
    if (extras.items.len == 0) {
        return std.fmt.allocPrint(alloc, "{s}: \u{2191}{s} \u{2193}{s} ${d:.4}", .{ label, input, output, usage.cost });
    }
    return std.fmt.allocPrint(alloc, "{s}: \u{2191}{s} \u{2193}{s} ${d:.4} ({s})", .{ label, input, output, usage.cost, extras.items });
}

/// The separating rule of the package's report (`subagent-cost.js:303`).
const rule = "────────────────────────────";

/// `formatSubagentCostReport` (`subagent-cost.js:290-306`).
pub fn format(alloc: Allocator, report: Report) ![]u8 {
    var out: std.ArrayListUnmanaged(u8) = .empty;
    errdefer out.deinit(alloc);
    try out.appendSlice(alloc, "Subagent cost\n\n");
    const parent = try formatCostUsage(alloc, "Parent", report.parent);
    defer alloc.free(parent);
    try out.appendSlice(alloc, parent);
    if (report.children.items.len == 0) {
        try out.appendSlice(alloc, "\nNo subagent child usage found in this session.");
    } else {
        for (report.children.items) |child| {
            const line = try formatCostUsage(alloc, child.label, child.usage);
            defer alloc.free(line);
            try out.append(alloc, '\n');
            try out.appendSlice(alloc, line);
            if (child.session_file) |file| try out.print(alloc, "\n  Session: {s}", .{file});
        }
    }
    if (report.unresolved_children > 0) try out.print(alloc, "\nAsync child usage unavailable: {d}.", .{report.unresolved_children});
    try out.print(alloc, "\n{s}", .{rule});
    const children = try formatCostUsage(alloc, "Children", report.child_total);
    defer alloc.free(children);
    const total = try formatCostUsage(alloc, "Total", report.total);
    defer alloc.free(total);
    try out.print(alloc, "\n{s}\n{s}", .{ children, total });
    return out.toOwnedSlice(alloc);
}

// ---------------------------------------------------------------------------
// The collection (`collectSubagentCost`, `subagent-cost.js:132-276`)
// ---------------------------------------------------------------------------

const Json = std.json.Value;

/// `SLASH_RESULT_TYPE` (`src/shared/types.js:SLASH_RESULT_TYPE`).
pub const slash_result_type = "subagent-slash-result";

/// What the collection reads.
pub const CollectInput = struct {
    /// `ctx.cwd` and `state.baseCwd`: the run's working directory.
    cwd: []const u8,
    /// `ctx.sessionManager.getSessionFile()`; null for an unpersisted session.
    session_file: ?[]const u8 = null,
    /// `state.artifactDirPreference` (`config.artifactDir`, default `session`).
    artifact_dir: paths.ArtifactDir = .session,
    /// `DIRS` of the package (`src/shared/types.js:103-116`).
    dirs: paths.Dirs,
    /// §6 R-06: the children of pz's own run, one per job, in the order the
    /// package would number them (completion order). A job that reported no
    /// usage is handed over too: `addChild` drops it, and the report then says
    /// no child usage was found.
    run_children: []const RunChild = &.{},
};

fn objectOf(value: ?Json) ?std.json.ObjectMap {
    const v = value orelse return null;
    return if (v == .object) v.object else null;
}

fn stringOf(value: ?Json) ?[]const u8 {
    const v = value orelse return null;
    return if (v == .string) v.string else null;
}

fn arrayOf(value: ?Json) ?[]const Json {
    const v = value orelse return null;
    return if (v == .array) v.array.items else null;
}

fn numberOf(value: ?Json) ?f64 {
    const v = value orelse return null;
    return switch (v) {
        .integer => |i| @floatFromInt(i),
        .float => |f| f,
        .number_string => |s| std.fmt.parseFloat(f64, s) catch null,
        else => null,
    };
}

/// `nonNegativeNumber` (`subagent-cost.js:24-26`).
fn nonNegativeNumber(value: ?Json) ?f64 {
    const n = numberOf(value) orelse return null;
    return if (std.math.isFinite(n) and n >= 0) n else null;
}

/// `Number.isSafeInteger`.
fn isSafeInteger(n: f64) bool {
    return std.math.isFinite(n) and @floor(n) == n and @abs(n) <= 9007199254740991;
}

/// `usageFromValue` (`subagent-cost.js:27-44`): a usage record read out of a
/// session entry, a tool-result detail or an artifact's metadata. The `cost`
/// may be a number or a record with a `total`; the turns come from the
/// override when there is one.
pub fn usageFromValue(value: ?Json, turns_override: ?f64) ?Usage {
    const record = objectOf(value) orelse return null;
    const cost_value: ?Json = if (record.get("cost")) |c| (if (c == .object) c.object.get("total") else c) else null;
    const turns_value: ?Json = if (turns_override) |t| Json{ .float = t } else record.get("turns");
    const usage: Usage = .{
        .input = nonNegativeNumber(record.get("input")) orelse 0,
        .output = nonNegativeNumber(record.get("output")) orelse 0,
        .cache_read = nonNegativeNumber(record.get("cacheRead")) orelse 0,
        .cache_write = nonNegativeNumber(record.get("cacheWrite")) orelse 0,
        .cost = nonNegativeNumber(cost_value) orelse 0,
        .turns = nonNegativeNumber(turns_value) orelse 0,
    };
    return if (isSafeInteger(usage.turns)) usage else null;
}

/// The artifact metadata of one run is read only when it is a regular file of
/// at most this many bytes (`MAX_USAGE_METADATA_BYTES`, `subagent-cost.js:57`).
const max_usage_metadata_bytes: usize = 2 * 1024 * 1024;

/// `/^[A-Za-z0-9._-]+$/` (`subagent-cost.js:103`).
fn safeRunId(value: []const u8) bool {
    if (value.len == 0) return false;
    for (value) |c| {
        if (!(std.ascii.isAlphanumeric(c) or c == '.' or c == '_' or c == '-')) return false;
    }
    return true;
}

const ReadState = enum { ok, missing, failed };

const FileRead = struct { state: ReadState, bytes: []u8 = &.{} };

fn readFile(a: std.mem.Allocator, path: []const u8, max: usize) FileRead {
    const file = iog.openFileAbsolute(path, .{ .mode = .read_only }) catch |err| {
        return .{ .state = if (err == error.FileNotFound) .missing else .failed };
    };
    defer iog.close(file);
    const bytes = iog.readFileAllocHandle(a, file, max) catch return .{ .state = .failed };
    return .{ .state = .ok, .bytes = bytes };
}

fn parseJson(a: std.mem.Allocator, bytes: []const u8) ?Json {
    const parsed = std.json.parseFromSlice(Json, a, bytes, .{}) catch return null;
    return parsed.value;
}

/// One child the arithmetic takes.
const AddChild = struct {
    agent: ?[]const u8 = null,
    run_id: ?[]const u8 = null,
    usage: ?Usage = null,
    session_file: ?[]const u8 = null,
    identity: ?[]const u8 = null,
};

const Collector = struct {
    a: std.mem.Allocator,
    input: CollectInput,
    report: Report = .{},
    seen: std.StringHashMapUnmanaged(void) = .empty,
    artifact_dirs: std.StringArrayHashMapUnmanaged(void) = .empty,

    /// `addChild` (`subagent-cost.js:142-160`).
    fn addChild(self: *Collector, in: AddChild) std.mem.Allocator.Error!bool {
        const usage = in.usage orelse return false;
        if (!usage.hasValue()) return false;
        const identity: ?[]const u8 = if (in.identity) |value| value else if (in.run_id != null and in.run_id.?.len != 0)
            try std.fmt.allocPrint(self.a, "run:{s}", .{in.run_id.?})
        else if (in.session_file != null and in.session_file.?.len != 0)
            try std.fmt.allocPrint(self.a, "session:{s}", .{in.session_file.?})
        else
            null;
        if (identity) |id| {
            if (self.seen.contains(id)) return true;
            try self.seen.put(self.a, id, {});
        }
        const label = try std.fmt.allocPrint(self.a, "Child {d} ({s})", .{ self.report.children.items.len + 1, in.agent orelse "unknown" });
        try self.report.children.append(self.a, .{ .label = label, .agent = in.agent, .usage = usage, .session_file = in.session_file });
        self.report.child_total.add(usage);
        return true;
    }

    /// `addArtifactsDir` (`subagent-cost.js:193-198`).
    fn addArtifactsDir(self: *Collector, cwd: ?[]const u8) std.mem.Allocator.Error!void {
        const dir = try paths.artifactsDir(self.a, self.input.dirs, self.input.session_file, cwd, self.input.artifact_dir);
        try self.artifact_dirs.put(self.a, dir, {});
    }

    /// `metadataUsage` (`subagent-cost.js:102-125`): the usage a run's artifact
    /// metadata records, searched in every artifacts directory and, in each, at
    /// every index the caller names.
    fn metadataUsage(self: *Collector, run_id: []const u8, agent: []const u8, indexes: []const ?usize) std.mem.Allocator.Error!?Usage {
        if (!safeRunId(run_id)) return null;
        const dirs_now = try self.a.dupe([]const u8, self.artifact_dirs.keys());
        for (dirs_now) |dir| {
            for (indexes) |index| {
                const name = try paths.metadataFileName(self.a, run_id, agent, index);
                const path = try std.fs.path.join(self.a, &.{ dir, name });
                const read = readFile(self.a, path, max_usage_metadata_bytes);
                if (read.state != .ok) continue;
                const root = objectOf(parseJson(self.a, read.bytes)) orelse continue;
                const meta_run = stringOf(root.get("runId")) orelse continue;
                const meta_agent = stringOf(root.get("agent")) orelse continue;
                if (!std.mem.eql(u8, meta_run, run_id) or !std.mem.eql(u8, meta_agent, agent)) continue;
                const usage = usageFromValue(root.get("usage"), null) orelse continue;
                if (usage.hasValue()) return usage;
            }
        }
        return null;
    }
};

/// `isSubagentDetails` (`subagent-cost.js:81-86`): the details of a `subagent`
/// result carry a `mode` and a `results` array.
fn subagentDetails(value: ?Json) ?std.json.ObjectMap {
    const details = objectOf(value) orelse return null;
    if (stringOf(details.get("mode")) == null) return null;
    if (arrayOf(details.get("results")) == null) return null;
    return details;
}

/// `detailsFromSessionEntry` (`subagent-cost.js:87-101`).
fn detailsFromEntry(entry: std.json.ObjectMap) ?std.json.ObjectMap {
    const kind = stringOf(entry.get("type")) orelse return null;
    if (std.mem.eql(u8, kind, "custom_message")) {
        const custom = stringOf(entry.get("customType")) orelse return null;
        if (!std.mem.eql(u8, custom, slash_result_type)) return null;
        // `resolveSlashMessageDetails` (`slash-live-state.js:229-241`).
        const message = objectOf(entry.get("details")) orelse return null;
        const request_id = stringOf(message.get("requestId")) orelse return null;
        if (request_id.len == 0) return null;
        const result = objectOf(message.get("result")) orelse return null;
        if (arrayOf(result.get("content")) == null) return null;
        const inner = objectOf(result.get("details")) orelse return null;
        if (arrayOf(inner.get("results")) == null) return null;
        return subagentDetails(result.get("details"));
    }
    if (!std.mem.eql(u8, kind, "message")) return null;
    const message = objectOf(entry.get("message")) orelse return null;
    const role = stringOf(message.get("role")) orelse return null;
    if (!std.mem.eql(u8, role, "toolResult")) return null;
    const tool = stringOf(message.get("toolName")) orelse return null;
    if (!std.mem.eql(u8, tool, "subagent") and !std.mem.eql(u8, tool, "bg_wait")) return null;
    return subagentDetails(message.get("details"));
}

/// The session's active branch, root first: the entries from the last entry up
/// its `parentId` chain (`SessionManager.getBranch`). The header, which has no
/// parent and is no entry, is not part of it.
fn loadBranch(a: std.mem.Allocator, session_file: []const u8) std.mem.Allocator.Error![]const std.json.ObjectMap {
    const read = readFile(a, session_file, 256 * 1024 * 1024);
    if (read.state != .ok) return &.{};
    var entries: std.ArrayListUnmanaged(std.json.ObjectMap) = .empty;
    var by_id: std.StringHashMapUnmanaged(usize) = .empty;
    var lines = std.mem.splitScalar(u8, read.bytes, '\n');
    while (lines.next()) |raw| {
        const line = std.mem.trim(u8, raw, " \t\r");
        if (line.len == 0) continue;
        const root = objectOf(parseJson(a, line)) orelse continue;
        const kind = stringOf(root.get("type")) orelse continue;
        if (std.mem.eql(u8, kind, "session")) continue;
        const id = stringOf(root.get("id")) orelse continue;
        if (id.len == 0) continue;
        try by_id.put(a, id, entries.items.len);
        try entries.append(a, root);
    }
    if (entries.items.len == 0) return &.{};
    var path: std.ArrayListUnmanaged(std.json.ObjectMap) = .empty;
    var current: ?usize = entries.items.len - 1;
    while (current) |index| {
        if (path.items.len > entries.items.len) break;
        try path.append(a, entries.items[index]);
        const parent = stringOf(entries.items[index].get("parentId")) orelse break;
        if (parent.len == 0) break;
        current = by_id.get(parent);
    }
    std.mem.reverse(std.json.ObjectMap, path.items);
    return path.toOwnedSlice(a);
}

/// `readStatus` (`src/shared/utils.js:122-185`) for the one file the cost
/// report reads: the run's `status.json`. A missing file is no status; a file
/// that cannot be read or parsed is an error the caller answers.
const StatusRead = union(enum) { none, ok: std.json.ObjectMap, failed };

fn readStatus(a: std.mem.Allocator, async_dir: []const u8, run_id: []const u8) std.mem.Allocator.Error!StatusRead {
    // A run id names one directory under the async root; one that names a path
    // is not a run (the package joins it unchecked; pz refuses it).
    if (!safeRunId(run_id) or run_id.len > 255) return .none;
    const path = try std.fs.path.join(a, &.{ async_dir, run_id, "status.json" });
    const read = readFile(a, path, 64 * 1024 * 1024);
    switch (read.state) {
        .missing => return .none,
        .failed => return .failed,
        .ok => {},
    }
    const root = objectOf(parseJson(a, read.bytes)) orelse return .failed;
    return .{ .ok = root };
}

/// `KEY_PATTERN` of the receipt (`workflow-receipt.js:12`).
fn validKey(key: []const u8) bool {
    if (key.len == 0 or key.len > 128) return false;
    if (!std.ascii.isAlphanumeric(key[0])) return false;
    for (key[1..]) |c| {
        if (!(std.ascii.isAlphanumeric(c) or c == '.' or c == '_' or c == '-')) return false;
    }
    return true;
}

/// One child a workflow receipt names.
const Ref = struct { run_id: []const u8, agent: ?[]const u8 };

const RefList = std.StringArrayHashMapUnmanaged(Ref);

fn addRef(list: *RefList, a: std.mem.Allocator, run_id: ?[]const u8, agent: ?[]const u8) std.mem.Allocator.Error!void {
    const rid = run_id orelse return;
    if (rid.len == 0) return;
    const named: ?[]const u8 = if (agent != null and agent.?.len != 0) agent else null;
    if (list.get(rid)) |existing| {
        if (existing.agent == null and named != null) try list.put(a, rid, .{ .run_id = rid, .agent = named });
        return;
    }
    try list.put(a, rid, .{ .run_id = rid, .agent = named });
}

/// The runs a workflow receipt (`workflow-receipt.json`) names, in the order
/// the package lists them (`subagent-cost.js:203-226`). The receipt is read
/// with the checks `readWorkflowReceipt` applies to the part the report uses
/// (`workflow-receipt.js:374-426`); null when the receipt is not one.
fn receiptRefs(a: std.mem.Allocator, async_dir: []const u8, workflow_run_id: []const u8) std.mem.Allocator.Error!?[]const Ref {
    if (!safeRunId(workflow_run_id)) return null;
    const path = try std.fs.path.join(a, &.{ async_dir, workflow_run_id, "workflow-receipt.json" });
    const read = readFile(a, path, 2 * 1024 * 1024);
    if (read.state != .ok) return null;
    const receipt = objectOf(parseJson(a, read.bytes)) orelse return null;
    const version = numberOf(receipt.get("version")) orelse return null;
    if (version != 1) return null;
    const id = stringOf(receipt.get("workflowRunId")) orelse return null;
    if (!std.mem.eql(u8, id, workflow_run_id)) return null;
    const state = stringOf(receipt.get("state")) orelse return null;
    if (!std.mem.eql(u8, state, "complete") and !std.mem.eql(u8, state, "failed") and
        !std.mem.eql(u8, state, "paused") and !std.mem.eql(u8, state, "stopped")) return null;
    const created = numberOf(receipt.get("createdAt")) orelse return null;
    if (!std.math.isFinite(created)) return null;
    const entries = objectOf(receipt.get("entries")) orelse return null;
    var entry_it = entries.iterator();
    while (entry_it.next()) |entry| {
        if (!validKey(entry.key_ptr.*)) return null;
        if (entry.value_ptr.* != .object) return null;
    }
    // `parseWorkflowChildSummary` (`workflow-child-summary.js:137-177`).
    var summary_children: []const Json = &.{};
    if (receipt.get("workflowChildren")) |summary_value| {
        const summary = objectOf(summary_value) orelse return null;
        const summary_version = numberOf(summary.get("version")) orelse return null;
        if (summary_version != 1) return null;
        const children = arrayOf(summary.get("children")) orelse return null;
        for (children) |child_value| {
            const child = objectOf(child_value) orelse return null;
            const child_id = stringOf(child.get("childId")) orelse return null;
            if (!validKey(child_id)) return null;
        }
        const summary_run = stringOf(summary.get("workflowRunId")) orelse return null;
        if (!std.mem.eql(u8, summary_run, workflow_run_id)) return null;
        summary_children = children;
    }

    var refs: RefList = .empty;
    entry_it = entries.iterator();
    while (entry_it.next()) |entry| {
        const key = entry.key_ptr.*;
        const value = entry.value_ptr.object;
        var summary_child: ?std.json.ObjectMap = null;
        for (summary_children) |child_value| {
            const child = child_value.object;
            if (stringOf(child.get("childId"))) |child_id| {
                if (std.mem.eql(u8, child_id, key)) summary_child = child;
            }
        }
        const agent: ?[]const u8 = stringOf(value.get("agent")) orelse if (summary_child) |child| stringOf(child.get("agent")) else null;
        var run_ids: []const Json = &.{};
        if (objectOf(value.get("continuation"))) |continuation| {
            if (arrayOf(continuation.get("runIds"))) |list| run_ids = list;
        }
        if (run_ids.len != 0) {
            for (run_ids) |run_value| try addRef(&refs, a, stringOf(run_value), agent);
            continue;
        }
        const latest = stringOf(value.get("latestRunId")) orelse "";
        if (latest.len != 0) {
            try addRef(&refs, a, latest, agent);
        } else if (summary_child) |child| {
            try addRef(&refs, a, stringOf(child.get("runId")), agent);
        }
    }
    for (summary_children) |child_value| {
        const child = child_value.object;
        const child_id = stringOf(child.get("childId")) orelse continue;
        if (entries.get(child_id) != null) continue;
        try addRef(&refs, a, stringOf(child.get("runId")), stringOf(child.get("agent")));
    }
    return try a.dupe(Ref, refs.values());
}

fn addResult(c: *Collector, result_value: Json) std.mem.Allocator.Error!void {
    const result = objectOf(result_value) orelse return;
    _ = try c.addChild(.{
        .agent = stringOf(result.get("agent")),
        .run_id = stringOf(result.get("runId")),
        .usage = usageFromValue(result.get("usage"), null),
        .session_file = stringOf(result.get("sessionFile")),
    });
}

/// `collectSubagentCost` (`subagent-cost.js:132-276`).
pub fn collect(a: std.mem.Allocator, input: CollectInput) std.mem.Allocator.Error!Report {
    var c: Collector = .{ .a = a, .input = input };
    var workflow_ids: std.StringArrayHashMapUnmanaged(void) = .empty;
    var async_ids: std.StringArrayHashMapUnmanaged(void) = .empty;
    var completed_ids: std.StringArrayHashMapUnmanaged(void) = .empty;
    var parent: Usage = .{};

    const branch: []const std.json.ObjectMap = if (input.session_file) |file| try loadBranch(a, file) else &.{};
    for (branch) |entry| {
        const kind = stringOf(entry.get("type")) orelse "";
        var parent_usage: ?Usage = null;
        if (std.mem.eql(u8, kind, "message")) {
            if (objectOf(entry.get("message"))) |message| {
                if (stringOf(message.get("role"))) |role| {
                    if (std.mem.eql(u8, role, "assistant")) parent_usage = usageFromValue(message.get("usage"), 1);
                }
            }
        }
        if (parent_usage == null and std.mem.eql(u8, kind, "compaction")) parent_usage = usageFromValue(entry.get("usage"), 0);
        if (parent_usage) |usage| parent.add(usage);

        const details = detailsFromEntry(entry) orelse continue;
        const results = arrayOf(details.get("results")).?;
        const mode = stringOf(details.get("mode")) orelse "";
        const detail_run = stringOf(details.get("runId")) orelse "";
        const async_id = stringOf(details.get("asyncId")) orelse "";
        if (std.mem.eql(u8, mode, "workflow") and detail_run.len != 0) {
            try workflow_ids.put(a, detail_run, {});
        } else if (async_id.len != 0 and results.len == 0) {
            try async_ids.put(a, async_id, {});
        }
        for (results) |result_value| try addResult(&c, result_value);
        for (arrayOf(details.get("completions")) orelse &.{}) |completion_value| {
            const completion = objectOf(completion_value) orelse continue;
            const completion_run = stringOf(completion.get("runId")) orelse "";
            if (stringOf(completion.get("mode"))) |completion_mode| {
                if (std.mem.eql(u8, completion_mode, "workflow") and completion_run.len != 0) try workflow_ids.put(a, completion_run, {});
            }
            if (completion_run.len != 0) try completed_ids.put(a, completion_run, {});
            for (arrayOf(completion.get("results")) orelse &.{}) |result_value| try addResult(&c, result_value);
        }
    }

    // §6 R-06: the run's own children. Nothing in the session names them, so
    // they arrive as jobs; each is one `addChild` with the package's identity
    // `run:<id>` (`subagent-cost.js:142-160`), and a job whose child reported
    // no counter is dropped there (`usageHasValue`, `:26`).
    for (input.run_children) |child| {
        const identity = try std.fmt.allocPrint(a, "run:{s}", .{child.run_id});
        _ = try c.addChild(.{
            .agent = child.agent,
            .run_id = child.run_id,
            .identity = identity,
            .usage = child.usage,
        });
    }

    try c.addArtifactsDir(input.cwd);

    for (workflow_ids.keys()) |workflow_id| {
        // Anything that goes wrong with one workflow leaves that workflow out
        // (the package logs it and moves on, `subagent-cost.js:239-242`).
        switch (try readStatus(a, input.dirs.async_dir, workflow_id)) {
            .failed => continue,
            .none => try c.addArtifactsDir(null),
            .ok => |status| try c.addArtifactsDir(stringOf(status.get("cwd"))),
        }
        const refs = (try receiptRefs(a, input.dirs.async_dir, workflow_id)) orelse continue;
        for (refs) |ref| {
            const identity = try std.fmt.allocPrint(a, "run:{s}", .{ref.run_id});
            if (c.seen.contains(identity)) continue;
            const agent = ref.agent orelse {
                c.report.unresolved_children += 1;
                continue;
            };
            const usage = try c.metadataUsage(ref.run_id, agent, &.{ 0, null });
            if (usage == null or !(try c.addChild(.{ .agent = agent, .run_id = ref.run_id, .usage = usage }))) {
                c.report.unresolved_children += 1;
            }
        }
    }

    for (async_ids.keys()) |async_id| {
        // A `bg_wait` completion already reported this run's results.
        if (completed_ids.contains(async_id)) continue;
        const status = switch (try readStatus(a, input.dirs.async_dir, async_id)) {
            .none, .failed => {
                c.report.unresolved_children += 1;
                continue;
            },
            .ok => |value| value,
        };
        const steps = arrayOf(status.get("steps")) orelse &.{};
        if (steps.len == 0) {
            c.report.unresolved_children += 1;
            continue;
        }
        try c.addArtifactsDir(stringOf(status.get("cwd")));
        for (steps, 0..) |step_value, index| {
            const step = objectOf(step_value) orelse {
                c.report.unresolved_children += 1;
                break;
            };
            const agent = stringOf(step.get("agent")) orelse {
                // `getArtifactPaths` throws on a step without an agent: the
                // package counts the run unresolved and stops reading it.
                c.report.unresolved_children += 1;
                break;
            };
            // The runner suffixes artifact names with the flat step index only
            // for multi-step runs.
            const flat: ?usize = if (steps.len > 1) index else null;
            const usage = if (flat) |i|
                try c.metadataUsage(async_id, agent, &.{i})
            else
                try c.metadataUsage(async_id, agent, &.{ null, 0 });
            const identity = if (flat) |i| try std.fmt.allocPrint(a, "run:{s}:{d}", .{ async_id, i }) else try std.fmt.allocPrint(a, "run:{s}", .{async_id});
            // Pending and running steps have not finalized their metadata yet.
            const step_status = stringOf(step.get("status")) orelse "";
            const settled = !std.mem.eql(u8, step_status, "pending") and !std.mem.eql(u8, step_status, "running");
            const added = try c.addChild(.{ .agent = agent, .run_id = async_id, .identity = identity, .usage = usage });
            if (!added and settled) c.report.unresolved_children += 1;
        }
    }

    c.report.parent = parent;
    c.report.total = parent;
    c.report.total.add(c.report.child_total);
    return c.report;
}

// ---------------------------------------------------------------------------
// The JSON the profile commands write
// ---------------------------------------------------------------------------

/// `JSON.stringify(value, null, 2)` (`profiles.js:16-19` writes a settings
/// file that way). std.json has no pretty printer, so this walks the value.
pub fn jsonStringify(alloc: Allocator, value: std.json.Value, indent: usize) ![]u8 {
    var out: std.ArrayListUnmanaged(u8) = .empty;
    errdefer out.deinit(alloc);
    try writeJson(alloc, &out, value, 0, indent);
    try out.append(alloc, '\n');
    return out.toOwnedSlice(alloc);
}

fn writeIndent(alloc: Allocator, out: *std.ArrayListUnmanaged(u8), depth: usize, indent: usize) !void {
    for (0..depth * indent) |_| try out.append(alloc, ' ');
}

fn writeJson(alloc: Allocator, out: *std.ArrayListUnmanaged(u8), value: std.json.Value, depth: usize, indent: usize) !void {
    switch (value) {
        .null => try out.appendSlice(alloc, "null"),
        .bool => |b| try out.appendSlice(alloc, if (b) "true" else "false"),
        .integer => |n| try out.print(alloc, "{d}", .{n}),
        .float => |n| {
            if (std.math.isFinite(n)) {
                // JSON has no Infinity; the package never writes one, and the
                // settings it writes are whole numbers.
                if (@floor(n) == n and @abs(n) < 1e15) {
                    try out.print(alloc, "{d}", .{@as(i64, @intFromFloat(n))});
                } else {
                    try out.print(alloc, "{d}", .{n});
                }
            } else try out.appendSlice(alloc, "0");
        },
        .number_string => |s| try out.appendSlice(alloc, s),
        .string => |s| {
            const escaped = try std.json.Stringify.valueAlloc(alloc, s, .{});
            defer alloc.free(escaped);
            try out.appendSlice(alloc, escaped);
        },
        .array => |items| {
            if (items.items.len == 0) {
                try out.appendSlice(alloc, "[]");
                return;
            }
            try out.appendSlice(alloc, "[\n");
            for (items.items, 0..) |item, index| {
                try writeIndent(alloc, out, depth + 1, indent);
                try writeJson(alloc, out, item, depth + 1, indent);
                if (index + 1 < items.items.len) try out.append(alloc, ',');
                try out.append(alloc, '\n');
            }
            try writeIndent(alloc, out, depth, indent);
            try out.append(alloc, ']');
        },
        .object => |map| {
            if (map.count() == 0) {
                try out.appendSlice(alloc, "{}");
                return;
            }
            try out.appendSlice(alloc, "{\n");
            var it = map.iterator();
            var index: usize = 0;
            while (it.next()) |entry| {
                try writeIndent(alloc, out, depth + 1, indent);
                const key = try std.json.Stringify.valueAlloc(alloc, entry.key_ptr.*, .{});
                defer alloc.free(key);
                try out.appendSlice(alloc, key);
                try out.appendSlice(alloc, ": ");
                try writeJson(alloc, out, entry.value_ptr.*, depth + 1, indent);
                index += 1;
                if (index < map.count()) try out.append(alloc, ',');
                try out.append(alloc, '\n');
            }
            try writeIndent(alloc, out, depth, indent);
            try out.append(alloc, '}');
        },
    }
}
