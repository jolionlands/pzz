//! Pi-exact admission preflight for the 20 public `hub_*` tools (P09).
//!
//! The installed Pi (pi-coding-agent 0.85.1, `integrations/pi/provider-hub.ts` and
//! `workflow-tools.ts`) runs, in this order, before anything reaches the daemon:
//!   1. pi-ai `validateToolArguments` against the registered TypeBox / JSON schema, which also
//!      coerces ("5" -> 5, 1 -> true, null optionals dropped); a failure becomes the tool result.
//!   2. the `execute` pre-checks (`Supply session_id or batch_id, not both`, `Supply session_id or
//!      batch_id`, `Supply tasks or manifest_path, not both`, the three `context_read` reference
//!      checks); a thrown Error becomes the same kind of tool result (text = the message).
//!   3. `client.call` with the validated, coerced arguments (cwd defaulting is applied by the
//!      caller's `hub_tool.prepare`, which uses the same five tools as Pi).
//! `check` mirrors 1 and 2 and returns either the exact failure text or the JSON arguments to
//! forward. It performs no I/O and never touches authority, policy or the wire.
//!
//! Known divergence: arguments that are not parseable JSON are `error.InvalidArguments` (Pi's
//! provider layer repairs partial JSON before the tool sees it; that layer is not ported here).
//! Whitespace-only arguments are `{}`, as in pi-ai `parseStreamingJson`.
const std = @import("std");
const hubnames = @import("../names.zig");
const pi_args = @import("pi_args.zig");
const workflow = @import("../hub/workflow.zig");

const Allocator = std.mem.Allocator;
const Value = std.json.Value;

const schemas_text = @embedFile("hub_pi_schemas.json");

pub const Error = Allocator.Error || error{ InvalidArguments, UnknownTool, InvalidSchema };

pub const Result = union(enum) {
    /// Validated, coerced arguments as compact JSON (JS key order, JS number text).
    args: []const u8,
    /// Exact tool-result text for a validation or pre-check failure.
    message: []const u8,
};

pub const Checked = struct {
    arena: std.heap.ArenaAllocator,
    result: Result,

    pub fn deinit(self: *Checked) void {
        self.arena.deinit();
        self.* = undefined;
    }
};

/// Validate `raw` arguments for the workflow tool `remote` (the wire name, e.g. `subagent_spawn`).
pub fn check(alloc: Allocator, remote: []const u8, raw: []const u8) Error!Checked {
    const name = workflow.fromRemote(remote) orelse return error.UnknownTool;
    var arena = std.heap.ArenaAllocator.init(alloc);
    errdefer arena.deinit();
    const a = arena.allocator();
    if (!std.unicode.utf8ValidateSlice(raw)) return error.InvalidArguments;
    const text = if (std.mem.trim(u8, raw, " \t\r\n").len == 0) "{}" else raw;
    const args = std.json.parseFromSliceLeaky(Value, a, text, .{
        .allocate = .alloc_always,
        .parse_numbers = false,
        .duplicate_field_behavior = .use_last,
    }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.InvalidArguments,
    };
    const all = std.json.parseFromSliceLeaky(Value, a, schemas_text, .{ .allocate = .alloc_always }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.InvalidSchema,
    };
    const entry = (if (all == .object) all.object.get(workflow.remoteName(name)) else null) orelse return error.InvalidSchema;
    const typebox = (entry.object.get("typebox") orelse return error.InvalidSchema).bool;
    const schema = entry.object.get("schema") orelse return error.InvalidSchema;
    const tool = try std.fmt.allocPrint(a, "{s}{s}", .{ hubnames.real("hub_"), workflow.remoteName(name) });
    var prepared = pi_args.prepareWith(alloc, tool, schema, typebox, .extended, args) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.UnsupportedSchema => return error.InvalidSchema,
        error.InvalidValue, error.InputLimit, error.OutputLimit, error.UnsupportedValue => return error.InvalidArguments,
    };
    defer prepared.deinit();
    switch (prepared.outcome) {
        .invalid => |message| {
            // Allocate before the arena is copied into the result: later allocations would be lost.
            const owned = try a.dupe(u8, message);
            return .{ .arena = arena, .result = .{ .message = owned } };
        },
        .valid => |value| {
            if (preCheck(name, value)) |message| return .{ .arena = arena, .result = .{ .message = message } };
            var out: std.Io.Writer.Allocating = .init(a);
            pi_args.writeJson(&out.writer, value) catch |err| switch (err) {
                error.WriteFailed => return error.OutOfMemory,
                else => return error.InvalidArguments,
            };
            return .{ .arena = arena, .result = .{ .args = out.written() } };
        },
    }
}

/// JS truthiness of an argument as validated by the schemas (strings, booleans, numbers).
fn truthy(value: ?Value) bool {
    const v = value orelse return false;
    return switch (v) {
        .null => false,
        .bool => |b| b,
        .string => |s| s.len != 0,
        .float => |f| f != 0 and !std.math.isNan(f),
        .integer => |i| i != 0,
        .number_string => true,
        .array, .object => true,
    };
}

/// The `execute` bodies of provider-hub.ts and workflow-tools.ts, minus the cwd default and the call.
fn preCheck(name: workflow.Name, value: Value) ?[]const u8 {
    const o = value.object;
    switch (name) {
        .subagent_spawn, .subagent_batch, .subagent_status, .subagent_results, .subagent_send, .subagent_cancel, .subagent_wait, .subagent_stats => {
            if (truthy(o.get("session_id")) and truthy(o.get("batch_id"))) return "Supply session_id or batch_id, not both";
            if ((name == .subagent_cancel or name == .subagent_wait) and !truthy(o.get("session_id")) and !truthy(o.get("batch_id")))
                return "Supply session_id or batch_id";
        },
        .supervisor_submit => if (o.contains("tasks") and o.contains("manifest_path")) return "Supply tasks or manifest_path, not both",
        .context_read => {
            const typ = o.get("type") orelse return null;
            if (typ != .string) return null;
            if ((std.mem.eql(u8, typ.string, "file") or std.mem.eql(u8, typ.string, "artifact")) and !truthy(o.get("path")))
                return "File/artifact references require path";
            if (std.mem.eql(u8, typ.string, "url") and !truthy(o.get("url"))) return "URL references require url";
            if (std.mem.eql(u8, typ.string, "memory") and !truthy(o.get("query")))
                return "Memory references require a semantic query; id is provenance only";
        },
        else => {},
    }
    return null;
}

// =============================================================================================
// Tests. Expected values come only from the recorded oracle corpus (hub_pi_reference.json,
// copy of artifacts/pi-parity-20261021/p09-admission-oracle-r1/corpus.json) or literal constants.
// =============================================================================================

const testing = std.testing;
const ref_text = @embedFile("hub_pi_reference.json");
const pinned_sha256 = "479c2ac210fa938659fcf0bbfdfabb73b08d901d8e7bcda55bdc61a0f599a007";
const pinned_cases: usize = 6710;
const pinned_valid: usize = 3089;
const pinned_invalid: usize = 3621;

test "P09 oracle corpus fixture is pinned by sha256" {
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(ref_text, &digest, .{});
    const hex = std.fmt.bytesToHex(digest, .lower);
    try testing.expectEqualStrings(pinned_sha256, &hex);
}

fn str(v: Value, key: []const u8) []const u8 {
    return v.object.get(key).?.string;
}

fn snapshotInto(out: *std.Io.Writer.Allocating, v: Value) !void {
    const w = &out.writer;
    switch (v) {
        .null => try w.writeAll("n"),
        .bool => |b| try w.writeAll(if (b) "t" else "f"),
        .float => |f| try w.print("#{x:0>16}", .{@as(u64, @bitCast(f))}),
        .string => try pi_args.writeJson(w, v),
        .array => |arr| {
            try w.writeAll("[");
            for (arr.items, 0..) |item, i| {
                if (i != 0) try w.writeAll(",");
                try snapshotInto(out, item);
            }
            try w.writeAll("]");
        },
        .object => |m| {
            try w.writeAll("{");
            for (m.keys(), m.values(), 0..) |k, item, i| {
                if (i != 0) try w.writeAll(",");
                try pi_args.writeJson(w, .{ .string = k });
                try w.writeAll(":");
                try snapshotInto(out, item);
            }
            try w.writeAll("}");
        },
        .integer, .number_string => return error.InvalidValue,
    }
}

const Sch = struct { remote: []const u8, typebox: bool, schema: std.json.Parsed(Value) };

const Corpus = struct {
    parsed: std.json.Parsed(Value),
    schemas: std.StringHashMap(Sch),

    fn init(alloc: Allocator) !Corpus {
        var parsed = try std.json.parseFromSlice(Value, alloc, ref_text, .{});
        errdefer parsed.deinit();
        var schemas = std.StringHashMap(Sch).init(alloc);
        errdefer {
            var it = schemas.valueIterator();
            while (it.next()) |s| s.schema.deinit();
            schemas.deinit();
        }
        for (parsed.value.object.get("schemas").?.array.items) |s| {
            const kinded = try std.json.parseFromSlice(Value, alloc, str(s, "kinded"), .{ .parse_numbers = false, .duplicate_field_behavior = .use_last });
            errdefer kinded.deinit();
            try schemas.put(str(s, "id"), .{ .remote = str(s, "remote"), .typebox = s.object.get("typebox").?.bool, .schema = kinded });
        }
        return .{ .parsed = parsed, .schemas = schemas };
    }

    fn deinit(self: *Corpus) void {
        var it = self.schemas.valueIterator();
        while (it.next()) |s| s.schema.deinit();
        self.schemas.deinit();
        self.parsed.deinit();
    }
};

fn clip(text: []const u8) []const u8 {
    return text[0..@min(text.len, 240)];
}

test "P09 pi_args extended keywords replay every recorded validateToolArguments outcome" {
    const alloc = testing.allocator;
    var corpus = try Corpus.init(alloc);
    defer corpus.deinit();
    var failures: usize = 0;
    var valid_seen: usize = 0;
    var invalid_seen: usize = 0;
    const cases = corpus.parsed.value.object.get("cases").?.array.items;
    for (cases, 0..) |case, index| {
        const schema = corpus.schemas.get(str(case, "s")).?;
        var input = try std.json.parseFromSlice(Value, alloc, str(case, "in"), .{ .parse_numbers = false, .duplicate_field_behavior = .use_last });
        defer input.deinit();
        var prepared = pi_args.prepareWith(alloc, str(case, "s"), schema.schema.value, schema.typebox, .extended, input.value) catch |err| {
            failures += 1;
            if (failures <= 30) std.debug.print("case {d} {s} {s}: error {s}\n", .{ index, str(case, "s"), clip(str(case, "in")), @errorName(err) });
            continue;
        };
        defer prepared.deinit();
        const expect_ok = case.object.get("ok").?.bool;
        switch (prepared.outcome) {
            .valid => |v| {
                valid_seen += 1;
                var snap: std.Io.Writer.Allocating = .init(alloc);
                defer snap.deinit();
                try snapshotInto(&snap, v);
                if (!expect_ok or !std.mem.eql(u8, snap.written(), str(case, "snap"))) {
                    failures += 1;
                    if (failures <= 30) std.debug.print("case {d} {s} {s}\n  expected {s}\n  actual   {s}\n", .{ index, str(case, "s"), clip(str(case, "in")), if (expect_ok) clip(str(case, "snap")) else clip(str(case, "err")), clip(snap.written()) });
                }
            },
            .invalid => |message| {
                invalid_seen += 1;
                if (expect_ok or !std.mem.eql(u8, message, str(case, "err"))) {
                    failures += 1;
                    if (failures <= 30) std.debug.print("case {d} {s} {s}\n  expected {s}\n  actual   {s}\n", .{ index, str(case, "s"), clip(str(case, "in")), if (expect_ok) clip(str(case, "snap")) else clip(str(case, "err")), clip(message) });
                }
            },
        }
    }
    std.debug.print("P09 replay: cases={d} valid={d} invalid={d} failures={d}\n", .{ cases.len, valid_seen, invalid_seen, failures });
    try testing.expectEqual(@as(usize, 0), failures);
    try testing.expectEqual(pinned_cases, cases.len);
    try testing.expectEqual(pinned_valid, valid_seen);
    try testing.expectEqual(pinned_invalid, invalid_seen);
    try testing.expectEqual(@as(usize, 0), @as(usize, @intCast(corpus.parsed.value.object.get("counts").?.object.get("thrown").?.integer)));
}

test "P09 embedded validation schemas are byte-identical to the oracle kinded schemas" {
    const alloc = testing.allocator;
    var corpus = try Corpus.init(alloc);
    defer corpus.deinit();
    var embedded = try std.json.parseFromSlice(Value, alloc, schemas_text, .{});
    defer embedded.deinit();
    try testing.expectEqual(@as(usize, 20), embedded.value.object.count());
    var it = corpus.schemas.valueIterator();
    var seen: usize = 0;
    while (it.next()) |s| {
        const entry = embedded.value.object.get(s.remote) orelse return error.TestMissingSchema;
        try testing.expectEqual(s.typebox, entry.object.get("typebox").?.bool);
        var plain = try std.json.parseFromSlice(Value, alloc, str(try findSchema(corpus.parsed.value, s.remote), "kinded"), .{});
        defer plain.deinit();
        const want = try std.json.Stringify.valueAlloc(alloc, plain.value, .{});
        defer alloc.free(want);
        const have = try std.json.Stringify.valueAlloc(alloc, entry.object.get("schema").?, .{});
        defer alloc.free(have);
        try testing.expectEqualStrings(want, have);
        seen += 1;
    }
    try testing.expectEqual(@as(usize, 20), seen);
}

fn findSchema(corpus: Value, remote: []const u8) !Value {
    for (corpus.object.get("schemas").?.array.items) |s| if (std.mem.eql(u8, str(s, "remote"), remote)) return s;
    return error.TestMissingSchema;
}

fn expectMessage(remote: []const u8, raw: []const u8, want: []const u8) !void {
    var checked = try check(testing.allocator, remote, raw);
    defer checked.deinit();
    switch (checked.result) {
        .message => |m| try testing.expectEqualStrings(want, m),
        .args => |a| {
            std.debug.print("expected message, got args {s}\n", .{a});
            return error.TestExpectedMessage;
        },
    }
}

fn expectArgs(remote: []const u8, raw: []const u8, want: []const u8) !void {
    var checked = try check(testing.allocator, remote, raw);
    defer checked.deinit();
    switch (checked.result) {
        .args => |a| try testing.expectEqualStrings(want, a),
        .message => |m| {
            std.debug.print("expected args, got message {s}\n", .{m});
            return error.TestExpectedArgs;
        },
    }
}

test "P09 execute pre-checks use the exact installed texts after validation" {
    // The pre-check texts are the installed Error strings. They are reachable only when validation
    // passes: subagent_cancel/wait reject both ids (and none) through oneOf first, like Pi.
    try expectMessage("subagent_status", "{\"session_id\":\"s\",\"batch_id\":\"b\"}", "Supply session_id or batch_id, not both");
    try expectMessage("subagent_results", "{\"session_id\":\"s\",\"batch_id\":\"b\",\"limit\":\"5\"}", "Supply session_id or batch_id, not both");
    try expectMessage("supervisor_submit", "{\"tasks\":[\"a\"],\"manifest_path\":\"m\"}", "Supply tasks or manifest_path, not both");
    try expectMessage("context_read", "{\"type\":\"file\"}", "File/artifact references require path");
    try expectMessage("context_read", "{\"type\":\"artifact\"}", "File/artifact references require path");
    try expectMessage("context_read", "{\"type\":\"url\"}", "URL references require url");
    try expectMessage("context_read", "{\"type\":\"memory\",\"id\":\"i\"}", "Memory references require a semantic query; id is provenance only");
    try expectMessage("context_read", "{\"type\":\"url\",\"path\":\"p\"}", "URL references require url");
    // Both ids / no id on cancel and wait are schema failures (oneOf), with Pi's diagnostic.
    try expectMessage("subagent_cancel", "{\"session_id\":\"s\",\"batch_id\":\"b\"}",
        "Validation failed for tool \"hub_subagent_cancel\":\n  - root: must match exactly one schema in oneOf\n\nReceived arguments:\n{\n  \"session_id\": \"s\",\n  \"batch_id\": \"b\"\n}");
    try expectMessage("subagent_wait", "{}",
        "Validation failed for tool \"hub_subagent_wait\":\n  - session_id: must have required properties session_id\n  - batch_id: must have required properties batch_id\n  - root: must match exactly one schema in oneOf\n\nReceived arguments:\n{}");
}

test "P09 validated arguments are coerced, nulls dropped, and forwarded in JS key order" {
    try expectArgs("subagent_spawn", "{\"task\":\"x\",\"max_turns\":\"5\",\"wait\":\"true\",\"wait_timeout_s\":\"10\",\"cwd\":null}",
        "{\"task\":\"x\",\"max_turns\":5,\"wait\":true,\"wait_timeout_s\":10}");
    try expectArgs("subagent_cancel", "{\"session_id\":null,\"batch_id\":\"b\"}", "{\"batch_id\":\"b\"}");
    try expectArgs("model_limits", "{\"context_tokens\":\"32000\"}", "{\"context_tokens\":32000}");
    try expectArgs("supervisor_list", "  ", "{}");
    try expectArgs("subagent_stats", "{}", "{}");
    try expectArgs("subagent_spawn", "{\"task\":\"x\",\"task\":\"y\"}", "{\"task\":\"y\"}");
}

test "P09 unusable arguments and unknown tools are explicit errors" {
    try testing.expectError(error.InvalidArguments, check(testing.allocator, "subagent_spawn", "{\"task\":"));
    try testing.expectError(error.InvalidArguments, check(testing.allocator, "subagent_spawn", "\xff"));
    try testing.expectError(error.UnknownTool, check(testing.allocator, "echo", "{}"));
    var checked = try check(testing.allocator, "supervisor_status", "[1]");
    defer checked.deinit();
    try testing.expect(checked.result == .message);
}

test "P09 check does not leak under allocation failure" {
    try testing.checkAllAllocationFailures(testing.allocator, struct {
        fn run(alloc: Allocator) !void {
            var checked = check(alloc, "subagent_batch", "{\"tasks\":[\"a\",{\"task\":\"b\",\"max_tokens\":\"7\"}],\"wait\":\"true\"}") catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                else => return err,
            };
            checked.deinit();
        }
    }.run, .{});
}
