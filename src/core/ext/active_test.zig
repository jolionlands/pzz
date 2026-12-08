//! X1a session-layer replay. Inputs are loader observations (already published by
//! X1b) plus scenario options/steps; NEVER the session's final registry or prompt.
//! Every expected session value below is read from the immutable accepted r4 JSON.
const std = @import("std");
const oh: @import("ohsnap") = .{};
const active = @import("active.zig");
const tools = @import("tools.zig");
const pi_prompt = @import("../pi_prompt.zig");
const pi_tools = @import("../tools/pi_tools.zig");
const A = std.mem.Allocator;
const V = std.json.Value;
const a = std.testing.allocator;
const reference = @embedFile("x1_registry_reference.json");

// NOT covered: all eight loader rows require real Api/Instance/loader/runner
// publication (X1b), not feeding already-published registrations to Active.
// Conflict diagnostics additionally require X1c. Session rows cover ONLY their
// registry/names/metadata/prompt/transition observations: NOT pre-bind probes,
// Api.registerTool routing, agent.state publication or factory execution on reload.
// X1c request publication, >7 capacity removal, prompt cache invalidation and EH15
// session storage are not exercised by this pure component root.
const not_covered = [_]struct { id: []const u8, reason: []const u8 }{
    .{ .id = "loader-extensions-in-load-order", .reason = "X1b Instance publication in extension load order" },
    .{ .id = "loader-within-extension-same-name", .reason = "X1b Api.registerTool replacement within one Instance" },
    .{ .id = "loader-across-extension-same-name", .reason = "X1b runner first-owner deduplication across Instances" },
    .{ .id = "loader-prebind-actions-throw", .reason = "X1b pre-bind action dispatch" },
    .{ .id = "loader-postbind-actions-reach-the-session-service", .reason = "X1b post-bind action dispatch" },
    .{ .id = "loader-factory-failure-discards-the-extension", .reason = "X1b factory rollback" },
    .{ .id = "loader-conflict-diagnostics-between-extensions", .reason = "X1c conflict diagnostics" },
    .{ .id = "loader-prototype-like-tool-names", .reason = "X1b Api.registerTool/Instance maps; session registry names ARE tested" },
};

// Declared LIMITS, not reference gaps: the accepted r4 reference has no row that
// can settle these, so pz asserts nothing about them and makes no parity claim.
// A limit is recorded here instead of being silently decided in code.
const deferred = [_]struct { id: []const u8, reason: []const u8 }{
    // reload() keeps the current names and adds "every extension tool"
    // (agent-session.js:2240+ includeAllExtensionTools: true). SDK custom tools
    // land in the same registry (session-sdk-custom-tool), but no accepted row
    // reloads while an SDK tool is inactive, so whether Pi reactivates it is
    // INDETERMINATE: pz does not claim either answer.
    .{ .id = "reload-reactivates-an-inactive-sdk-tool", .reason = "indeterminate: no accepted row reloads with an inactive SDK tool" },
};

fn get(obj: V, key: []const u8) !V {
    if (obj != .object) return error.ExpectedObject;
    return obj.object.get(key) orelse error.MissingReferenceField;
}
fn text(obj: V, key: []const u8) ![]const u8 {
    const v = try get(obj, key);
    if (v != .string) return error.ExpectedString;
    return v.string;
}
fn optText(obj: V, key: []const u8) ?[]const u8 {
    const v = obj.object.get(key) orelse return null;
    return if (v == .string) v.string else null;
}
fn strings(alloc: A, list: V) ![]const []const u8 {
    const out = try alloc.alloc([]const u8, list.array.items.len);
    for (out, list.array.items) |*slot, value| slot.* = value.string;
    return out;
}
fn json(alloc: A, v: anytype) ![]const u8 {
    return std.json.Stringify.valueAlloc(alloc, v, .{ .emit_null_optional_fields = false });
}
fn equal(alloc: A, expected: anytype, got: anytype) !void {
    try oh.snap(@src(), try json(alloc, expected)).diff(try json(alloc, got), true);
}
fn find(root: V, id: []const u8) !V {
    for ((try get(root, "cases")).array.items) |row| {
        if (std.mem.eql(u8, try text(row, "id"), id)) return row;
    }
    return error.MissingReferenceCase;
}
fn regOf(alloc: A, value: V, source: tools.SourceInfo) !tools.RegEntry {
    const guidelines = value.object.get("promptGuidelines");
    return .{
        .definition = .{
            .name = try text(value, "name"),
            .description = try text(value, "description"),
            .parameters = try json(alloc, try get(value, "parameters")),
            .prompt_snippet = optText(value, "promptSnippet"),
            .prompt_guidelines = if (guidelines) |g| (if (g == .null) null else try strings(alloc, g)) else null,
        },
        .source_info = source,
    };
}
fn localSource(alloc: A, id: []const u8, file: []const u8) !tools.SourceInfo {
    const dir = try std.fmt.allocPrint(alloc, "<cases>\\{s}\\ext", .{id});
    return .{ .path = try std.fmt.allocPrint(alloc, "{s}\\{s}", .{ dir, file }), .source = "local", .baseDir = dir };
}
fn contains(reg: []const tools.RegEntry, name: []const u8) bool {
    for (reg) |entry| if (std.mem.eql(u8, entry.definition.name, name)) return true;
    return false;
}
fn extensionInputs(alloc: A, root: V, row: V) !std.ArrayList(tools.RegEntry) {
    var result: std.ArrayList(tools.RegEntry) = .empty;
    const id = try text(row, "id");
    for ((try get(row, "fixtures")).array.items) |file| {
        const source = try localSource(alloc, id, file.string);
        // C has no loader-only row. This is its INPUT from fixtures/ext-c.js,
        // not an expected session value (nor copied from all_tools).
        if (std.mem.eql(u8, file.string, "ext-c.js")) {
            try result.append(alloc, .{ .definition = .{
                .name = "read", .description = "Read a file, registered by ext-c",
                .parameters = "{\"type\":\"object\",\"properties\":{\"path\":{\"type\":\"string\"}}}",
                .prompt_snippet = "Read a file (ext-c)",
            }, .source_info = source });
            continue;
        }
        var published: ?V = null;
        for ((try get(root, "cases")).array.items) |input_row| {
            if (!std.mem.eql(u8, try text(input_row, "layer"), "loader")) continue;
            const loader = try get(try get(input_row, "observed"), "loader");
            for ((try get(loader, "registrations")).array.items) |registration| {
                if (std.mem.endsWith(u8, try text(registration, "path"), file.string)) {
                    published = try get(registration, "tools");
                    break;
                }
            }
            if (published != null) break;
        }
        for ((published orelse return error.MissingFixtureInput).array.items) |input| {
            // Prerequisite supplied by X1b's runner, NOT an Active rule:
            // first owner across Instances. Active receives the flattened list.
            if (!contains(result.items, try text(input, "name")))
                try result.append(alloc, try regOf(alloc, input, source));
        }
    }
    const opts = try get(row, "session_options");
    if (opts.object.get("customTools")) |custom| {
        for (custom.array.items) |input| {
            const source: tools.SourceInfo = .{
                .path = try std.fmt.allocPrint(alloc, "<sdk:{s}>", .{try text(input, "name")}), .source = "sdk",
            };
            try result.append(alloc, try regOf(alloc, input, source));
        }
    }
    return result;
}
fn selection(alloc: A, row: V) !pi_tools.Selection {
    const opts = try get(row, "session_options");
    return .{
        .tools = if (opts.object.get("tools")) |v| try strings(alloc, v) else null,
        .exclude = if (opts.object.get("excludeTools")) |v| try strings(alloc, v) else &.{},
        .no_tools = if (optText(opts, "noTools")) |v| std.mem.eql(u8, v, "all") else false,
    };
}
/// The body of a Pi 1.4.0 `<name>` section (tags and the fixed tools trailer removed).
fn body(state: *const pi_prompt.State, name: []const u8) ![]const u8 {
    const sec = state.get(name) orelse return error.MissingPromptSection;
    const open = std.mem.indexOfScalar(u8, sec, '\n') orelse return error.MissingPromptSection;
    var inner = sec[open + 1 ..];
    inner = inner[0 .. std.mem.lastIndexOfScalar(u8, inner, '\n') orelse return error.MissingPromptEnd];
    if (std.mem.eql(u8, name, "tools")) {
        const end = std.mem.indexOf(u8, inner, "\n\nIn addition to the tools above") orelse return error.MissingPromptEnd;
        inner = inner[0..end];
    }
    return inner;
}
fn guidelineCount(assembled: *const pi_prompt.Assembled) usize {
    var n: usize = 0;
    for (assembled.tool_guidelines) |entry| n += entry.guidelines.len;
    return n;
}
fn buildState(alloc: A, assembled: *const pi_prompt.Assembled, base: pi_prompt.Options) !pi_prompt.State {
    return pi_prompt.buildState(alloc, assembled.input(base));
}
fn checkSession(alloc: A, state: *const active.Active, expected: V) !void {
    try equal(alloc, try get(expected, "active_names"), state.names);
    // This checks the expected names, NOT publication into a real Agent.
    try equal(alloc, try get(expected, "agent_state_tool_names"), state.names);
    const names = try alloc.alloc([]const u8, state.reg.len);
    for (state.reg, names) |entry, *name| name.* = entry.definition.name;
    try equal(alloc, try get(expected, "tool_registry_names"), names);
    try equal(alloc, try get(expected, "tool_definition_names"), names);
    const Info = struct { name: []const u8, description: []const u8, parameters: V, promptGuidelines: ?[]const []const u8, sourceInfo: tools.SourceInfo };
    const infos = try state.all(alloc);
    defer alloc.free(infos);
    const values = try alloc.alloc(Info, infos.len);
    for (infos, values) |info, *slot| slot.* = .{
        .name = info.name, .description = info.description,
        .parameters = try std.json.parseFromSliceLeaky(V, alloc, info.parameters, .{}),
        .promptGuidelines = info.promptGuidelines, .sourceInfo = info.sourceInfo,
    };
    try equal(alloc, try get(expected, "all_tools"), values);
    // No project context (Pi's noContextFiles capture). Dummy docs only delimit
    // Guidelines, just as Pi's own docs block does; those paths are not compared.
    var active_prompt = try state.prompt(alloc);
    defer active_prompt.deinit();
    const built = try buildState(alloc, &active_prompt, .{ .cwd = "fixture", .context_files = &.{} });
    try equal(alloc, try get(expected, "prompt_tool_block"), try body(&built, "tools"));
    try equal(alloc, try get(expected, "prompt_guidelines_block"), try body(&built, "rules"));
    try std.testing.expect(built.get("project_context") == null);
    const defs = try alloc.alloc(pi_prompt.ToolDef, state.reg.len);
    for (state.reg, defs) |entry, *slot| slot.* = entry.promptDef();
    var registry_prompt = try pi_prompt.assemble(alloc, defs, names);
    defer registry_prompt.deinit();
    var snippets: std.json.ObjectMap = .empty;
    for (registry_prompt.tool_snippets) |snippet| try snippets.put(alloc, snippet.name, .{ .string = snippet.text });
    var guidelines: std.json.ObjectMap = .empty;
    // assemble's guideline output is flattened; assemble each definition so maps
    // retain per-tool boundaries, still without reimplementing normalization.
    for (defs) |def| {
        var one = try pi_prompt.assemble(alloc, &.{def}, &.{def.name});
        defer one.deinit();
        if (one.tool_guidelines.len == 0) continue;
        const parsed = try std.json.parseFromSliceLeaky(V, alloc, try json(alloc, one.tool_guidelines[0].guidelines), .{});
        // Copy the borrowed guideline values before deinit of the assembly.
        try guidelines.put(alloc, def.name, parsed);
    }
    try equal(alloc, try get(expected, "prompt_snippets"), V{ .object = snippets });
    try equal(alloc, try get(expected, "prompt_guidelines"), V{ .object = guidelines });
}
fn replay(id: []const u8) !void {
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const alloc = arena.allocator();
    const root = try std.json.parseFromSliceLeaky(V, alloc, reference, .{});
    const row = try find(root, id);
    var entries = try extensionInputs(alloc, root, row);
    var state = try active.Active.seed(a, try selection(alloc, row), entries.items);
    defer state.deinit();
    const observed = try get(row, "observed");
    const steps = (try get(row, "steps")).array.items;
    const results = (try get(observed, "steps")).array.items;
    try std.testing.expectEqual(steps.len, results.len);
    const Op = enum { set_active_tools, refresh_registry, late_register, reload };
    const ops = std.StaticStringMap(Op).initComptime(.{
        .{ "set_active_tools", .set_active_tools }, .{ "refresh_registry", .refresh_registry },
        .{ "late_register", .late_register }, .{ "reload", .reload },
    });
    for (steps, results) |step, result| {
        switch (ops.get(try text(step, "op")) orelse return error.UnknownReferenceOperation) {
            .set_active_tools => try state.setDirect(try strings(alloc, try get(try get(step, "args"), "names"))),
            .refresh_registry => try state.refresh(entries.items),
            .reload => try state.reload(entries.items),
            .late_register => {
                const args = try get(step, "args");
                const file = try std.fmt.allocPrint(alloc, "{s}.js", .{try text(args, "extension")});
                const replacement = try regOf(alloc, args, try localSource(alloc, id, file));
                // X1b publication is an INPUT here, not exercised Api behavior.
                var replaced = false;
                for (entries.items) |*entry| {
                    if (std.mem.eql(u8, entry.definition.name, replacement.definition.name)) {
                        entry.* = replacement;
                        replaced = true;
                        break;
                    }
                }
                if (!replaced) try entries.append(alloc, replacement);
                try state.refresh(entries.items);
            },
        }
        try std.testing.expect((try get(result, "ok")).bool);
        try equal(alloc, try get(try get(result, "result"), "active_names"), state.names);
    }
    try checkSession(alloc, &state, try get(observed, "session"));
}

fn fixture(alloc: A) !V {
    return std.json.parseFromSliceLeaky(V, alloc, reference, .{});
}

// The separately requested deduplicating set is intentionally NOT Pi's direct
// setter. Compare it with r4's refresh result, the real deduplication boundary.
test "X1a active set deduplicates first wins and owns caller inputs" {
    var inputs = std.heap.ArenaAllocator.init(a);
    defer inputs.deinit();
    const alloc = inputs.allocator();
    const root = try fixture(alloc);
    const row = try find(root, "session-direct-set-then-refresh-deduplicates");
    const entries = try extensionInputs(alloc, root, row);
    var state = try active.Active.seed(a, .{}, entries.items);
    defer state.deinit();
    const first = (try get(row, "steps")).array.items[0];
    try state.set(try strings(alloc, try get(try get(first, "args"), "names")));
    try equal(alloc, try get(try get(try get(row, "observed"), "session"), "active_names"), state.names);
    try std.testing.expectEqual(@as(u64, 1), state.gen);
    // Caller memory must not remain in registry strings or selection filters.
    try std.testing.expect(entries.items[0].definition.name.ptr != state.reg[8].definition.name.ptr);
    try std.testing.expect(entries.items[0].source_info.path.ptr != state.reg[8].source_info.path.ptr);
}

test "X1a active registry replaces in place with later input and keeps extension load order" {
    const early: tools.RegEntry = .{ .definition = .{ .name = "second", .description = "early", .parameters = "{}" }, .source_info = .{ .path = "first.ts", .source = "local" } };
    const other: tools.RegEntry = .{ .definition = .{ .name = "first", .description = "other", .parameters = "{}" }, .source_info = .{ .path = "second.ts", .source = "local" } };
    var late = early;
    late.definition.description = "late";
    late.source_info.path = "third.ts";
    var state = try active.Active.seed(a, .{}, &.{ early, other, late });
    defer state.deinit();
    try std.testing.expectEqual(@as(usize, 10), state.reg.len);
    try std.testing.expectEqualStrings(early.definition.name, state.reg[8].definition.name);
    try std.testing.expectEqualStrings(other.definition.name, state.reg[9].definition.name);
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    try equal(arena.allocator(), late.info(), state.reg[8].info());
}

test "X1a active allow exclude filters survive caller reuse and refresh re-enables allow-list" {
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const alloc = arena.allocator();
    const root = try fixture(alloc);
    for ([_][]const u8{ "session-allowed-tools-list", "session-excluded-builtin-tool", "session-excluded-extension-tool" }) |id| {
        const row = try find(root, id);
        const entries = try extensionInputs(alloc, root, row);
        var sel = try selection(alloc, row);
        const allow = if (sel.tools) |names| try alloc.dupe([]const u8, names) else null;
        const exclude = try alloc.dupe([]const u8, sel.exclude);
        sel.tools = allow;
        sel.exclude = exclude;
        var state = try active.Active.seed(a, sel, entries.items);
        defer state.deinit();
        if (allow) |names| {
            for (names) |*name| name.* = "caller-reused";
            try state.setDirect(&.{});
        }
        for (exclude) |*name| name.* = "caller-reused";
        try state.refresh(entries.items);
        try checkSession(alloc, &state, try get(try get(row, "observed"), "session"));
    }
}

test "X1a active replacement does not re-enable an inactive name but a new name activates" {
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const alloc = arena.allocator();
    const root = try fixture(alloc);
    const row = try find(root, "session-late-register-same-name-replaces-the-definition");
    var entries = try extensionInputs(alloc, root, row);
    var state = try active.Active.seed(a, .{}, entries.items);
    defer state.deinit();
    const chosen: []const []const u8 = &.{"read"};
    try state.setDirect(chosen);
    const step = (try get(row, "steps")).array.items[0];
    const args = try get(step, "args");
    const replacement = try regOf(alloc, args, try localSource(alloc, try text(row, "id"), "ext-b.js"));
    for (entries.items) |*entry| {
        if (std.mem.eql(u8, entry.definition.name, replacement.definition.name)) entry.* = replacement;
    }
    try state.refresh(entries.items);
    try equal(alloc, chosen, state.names);
    const add_row = try find(root, "session-late-register-adds-a-tool");
    const add_args = try get((try get(add_row, "steps")).array.items[0], "args");
    const added = try regOf(alloc, add_args, replacement.source_info);
    try entries.append(alloc, added);
    try state.refresh(entries.items);
    try equal(alloc, &[_][]const u8{ chosen[0], added.definition.name }, state.names);
}

test "X1a active assembled prompt remains valid after registry teardown" {
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const alloc = arena.allocator();
    const root = try fixture(alloc);
    const row = try find(root, "session-default-startup-active-set");
    const entries = try extensionInputs(alloc, root, row);
    var state = try active.Active.seed(a, .{}, entries.items);
    var live = true;
    defer if (live) state.deinit();
    var assembled = try state.prompt(a);
    defer assembled.deinit();
    state.deinit();
    live = false;
    const built = try buildState(alloc, &assembled, .{ .cwd = "fixture" });
    const expected = try get(try get(row, "observed"), "session");
    try equal(alloc, try get(expected, "prompt_tool_block"), try body(&built, "tools"));
    try equal(alloc, try get(expected, "prompt_guidelines_block"), try body(&built, "rules"));
}

// pz ROBUSTNESS CONTROL ONLY: these expected native-function strings are
// authored, not captured from an actual-Pi oracle row and NOT a parity claim.
// The accepted r4 prototype row supplies explicit snippets; it does not prove
// these absent/whitespace-snippet cases. Keep that distinction in test reports.
test "X1a active robustness inherited Object prototype strings are not oracle parity" {
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const alloc = arena.allocator();
    const names = [_][]const u8{
        "__proto__", "constructor", "__defineGetter__", "__defineSetter__",
        "hasOwnProperty", "__lookupGetter__", "__lookupSetter__", "isPrototypeOf",
        "propertyIsEnumerable", "toString", "valueOf", "toLocaleString", "ordinary",
    };
    var entries: [names.len]tools.RegEntry = undefined;
    for (names, &entries) |name, *entry| entry.* = .{
        .definition = .{ .name = name, .description = "prototype probe", .parameters = "{}" },
        .source_info = .{ .path = "prototype.ts", .source = "local" },
    };
    entries[4].definition.prompt_snippet = " \n\t ";
    var state = try active.Active.seed(a, .{ .no_builtin_tools = true }, &entries);
    defer state.deinit();
    var assembled = try state.prompt(a);
    defer assembled.deinit();
    const base: pi_prompt.Options = .{ .cwd = "fixture" };
    const built = try buildState(alloc, &assembled, base);
    try oh.snap(@src(),
        \\- __proto__: [object Object]
        \\- constructor: function Object() { [native code] }
        \\- __defineGetter__: function __defineGetter__() { [native code] }
        \\- __defineSetter__: function __defineSetter__() { [native code] }
        \\- hasOwnProperty: function hasOwnProperty() { [native code] }
        \\- __lookupGetter__: function __lookupGetter__() { [native code] }
        \\- __lookupSetter__: function __lookupSetter__() { [native code] }
        \\- isPrototypeOf: function isPrototypeOf() { [native code] }
        \\- propertyIsEnumerable: function propertyIsEnumerable() { [native code] }
        \\- toString: function toString() { [native code] }
        \\- valueOf: function valueOf() { [native code] }
        \\- toLocaleString: function toLocaleString() { [native code] }
    ).diff(try body(&built, "tools"), true);
    // A nonempty own snippet shadows an inherited function, but assigning a
    // string to __proto__ is still ignored by JavaScript's inherited setter.
    entries[0].definition.prompt_snippet = "own proto";
    entries[1].definition.prompt_snippet = " own\nconstructor ";
    entries[9].definition.prompt_snippet = " own\ttoString ";
    try state.refresh(&entries);
    try state.setDirect(&.{ "constructor", "toString", "__proto__" });
    var replaced = try state.prompt(a);
    defer replaced.deinit();
    const rebuilt = try buildState(alloc, &replaced, base);
    try oh.snap(@src(),
        \\- constructor: own constructor
        \\- toString: own toString
        \\- __proto__: [object Object]
    ).diff(try body(&rebuilt, "tools"), true);
    try std.testing.expectEqualStrings(" own\nconstructor ", state.reg[9].definition.prompt_snippet.?);
}

test "X1a active oversized inputs return named errors without changing state" {
    const large = try a.alloc(u8, tools.max_text_bytes + 1);
    defer a.free(large);
    @memset(large, 'x');
    var state = try active.Active.seed(a, .{}, &.{});
    defer state.deinit();
    const names = state.names;
    const reg = state.reg;
    try std.testing.expectError(error.InputTooLarge, state.set(&.{large}));
    try std.testing.expectError(error.InputTooLarge, state.setDirect(&.{large}));
    const bad: tools.RegEntry = .{ .definition = .{ .name = "bad", .description = large, .parameters = "{}" }, .source_info = .{ .path = "bad.ts", .source = "local" } };
    try std.testing.expectError(error.InputTooLarge, state.refresh(&.{bad}));
    try std.testing.expectError(error.InputTooLarge, state.reload(&.{bad}));
    const too_many = try a.alloc([]const u8, tools.max_names + 1);
    defer a.free(too_many);
    @memset(too_many, "");
    try std.testing.expectError(error.InputTooLarge, state.setDirect(too_many));
    try std.testing.expectError(error.InputTooLarge, active.Active.seed(a, .{ .tools = too_many }, &.{}));
    try std.testing.expectEqual(@as(u64, 0), state.gen);
    try std.testing.expect(names.ptr == state.names.ptr);
    try std.testing.expect(reg.ptr == state.reg.ptr);
}

fn expectSeedLimit(sel: pi_tools.Selection, entries: []const tools.RegEntry) !void {
    return expectSeedLimitUsing(a, sel, entries);
}
fn expectSeedLimitUsing(alloc: A, sel: pi_tools.Selection, entries: []const tools.RegEntry) !void {
    if (active.Active.seed(alloc, sel, entries)) |value| {
        var unexpected = value;
        unexpected.deinit();
        return error.ExpectedInputTooLarge;
    } else |err| try std.testing.expectEqual(error.InputTooLarge, err);
}

// pz resource controls, NOT authored Pi parity expectations. The host brief's
// INV-8 proposes 256 registered tools and 64-byte names. The installed catalog
// includes nine MMX tools (p06-p04-p01-brief.md:171-183) and two todo tools
// (plugins/extensions/todo.ts:66,120); Pi itself contributes eight builtins.
test "X1a active work bound accepts 256 tools and refuses excess before inherited scans" {
    const budget = 256;
    const extension_count = budget - pi_tools.defs.all.len;
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const alloc = arena.allocator();
    var entries: [extension_count + 1]tools.RegEntry = undefined;
    for (&entries, 0..) |*entry, i| entry.* = .{
        .definition = .{
            .name = try std.fmt.allocPrint(alloc, "bounded-{d}", .{i}),
            .description = "bounded definition", .parameters = "{}", .prompt_snippet = "bounded snippet",
        },
        .source_info = .{ .path = "bounded.ts", .source = "local" },
    };
    var state = try active.Active.seed(a, .{}, entries[0..extension_count]);
    defer state.deinit();
    var names: [budget + 1][]const u8 = undefined;
    for (state.reg, names[0..budget]) |entry, *name| name.* = entry.definition.name;
    names[budget] = names[0];
    try state.setDirect(names[0..budget]);
    var assembled = try state.prompt(a);
    defer assembled.deinit();
    const built = try pi_prompt.buildJoined(alloc, assembled.input(.{ .cwd = "fixture" }));
    try std.testing.expect(built.len > 0);
    try equal(alloc, .{ .registry = budget, .active = budget, .prompt = budget }, .{
        .registry = state.reg.len, .active = state.names.len, .prompt = assembled.selected_tools.len,
    });
    try expectSeedLimit(.{}, &entries);
    try expectSeedLimit(.{ .tools = &names }, &.{});
    try expectSeedLimit(.{ .default_tools = &names }, &.{});
    try std.testing.expectError(error.InputTooLarge, state.set(&names));
    try std.testing.expectError(error.InputTooLarge, state.setDirect(&names));
    try std.testing.expectError(error.InputTooLarge, state.refresh(&entries));
    try std.testing.expectError(error.InputTooLarge, state.reload(&entries));
    // Filter membership at the same bound is exercised by seed and refresh.
    var filtered = try active.Active.seed(a, .{ .tools = names[0..budget] }, entries[0..extension_count]);
    defer filtered.deinit();
    try filtered.refresh(entries[0..extension_count]);
    try equal(alloc, names[0..budget], filtered.names);
    var long_name: [65]u8 = undefined;
    @memset(&long_name, 'n');
    var named = entries[0];
    named.definition.name = long_name[0..64];
    var at_name_bound = try active.Active.seed(a, .{}, &.{named});
    defer at_name_bound.deinit();
    named.definition.name = &long_name;
    try expectSeedLimit(.{}, &.{named});
}

test "X1a active work bound caps aggregate prompt guidelines including repeated active names" {
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const alloc = arena.allocator();
    var guidelines: [256][]const u8 = undefined;
    for (&guidelines, 0..) |*guide, i| guide.* = try std.fmt.allocPrint(alloc, "bounded guideline {d}", .{i});
    const entry: tools.RegEntry = .{
        .definition = .{ .name = "bounded", .description = "bounded", .parameters = "{}", .prompt_guidelines = &guidelines },
        .source_info = .{ .path = "bounded.ts", .source = "local" },
    };
    var state = try active.Active.seed(a, .{ .no_builtin_tools = true }, &.{entry});
    defer state.deinit();
    var assembled = try state.prompt(a);
    defer assembled.deinit();
    try std.testing.expectEqual(@as(usize, 256), guidelineCount(&assembled));
    const built = try pi_prompt.buildJoined(alloc, assembled.input(.{ .cwd = "fixture" }));
    try std.testing.expect(built.len > 0);
    try state.setDirect(&.{ "bounded", "bounded" });
    if (state.prompt(a)) |value| {
        var unexpected = value;
        unexpected.deinit();
        return error.ExpectedInputTooLarge;
    } else |err| try std.testing.expectEqual(error.InputTooLarge, err);
}

// Authored resource controls. Input storage is shared and small; no GiB-scale
// allocation or timing/load assertion is needed to reproduce either finding.
test "X1a active registry guideline bytes are bounded before cloning final winners" {
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const alloc = arena.allocator();
    var raw: [4096]u8 = undefined;
    @memset(&raw, 'g');
    const guides = [_][]const u8{ &raw, &raw, &raw, &raw };
    var entries: [17]tools.RegEntry = undefined;
    var names: [17][]const u8 = undefined;
    for (&entries, &names, 0..) |*entry, *name, i| {
        name.* = try std.fmt.allocPrint(alloc, "registry-bytes-{d}", .{i});
        entry.* = .{
            .definition = .{ .name = name.*, .description = "bytes", .parameters = "{}", .prompt_guidelines = &guides },
            .source_info = .{ .path = "bytes.ts", .source = "local" },
        };
    }
    entries[16].definition.prompt_guidelines = &.{"g"};
    const sel: pi_tools.Selection = .{ .tools = &names };
    var state = try active.Active.seed(a, sel, entries[0..16]);
    defer state.deinit();
    var bytes: usize = 0;
    for (state.reg) |entry| for (entry.definition.prompt_guidelines.?) |guide| { bytes += guide.len; };
    try equal(alloc, .{ .registry = @as(usize, 16), .bytes = @as(usize, 262_144) }, .{ .registry = state.reg.len, .bytes = bytes });
    // At most 32 KiB of bookkeeping is available: no 256-KiB payload copy can
    // complete before the one-byte-over budget is detected.
    var space: [32 * 1024]u8 = undefined;
    var bounded = std.heap.FixedBufferAllocator.init(&space);
    try expectSeedLimitUsing(bounded.allocator(), sel, &entries);
    try state.setDirect(&.{});
    const old_reg = state.reg;
    const old_names = state.names;
    const old_gen = state.gen;
    try std.testing.expectError(error.InputTooLarge, state.refresh(&entries));
    try std.testing.expectError(error.InputTooLarge, state.reload(&entries));
    try std.testing.expect(state.reg.ptr == old_reg.ptr and state.names.ptr == old_names.ptr);
    try std.testing.expectEqual(old_gen, state.gen);
    // Only retained winners count, and filtered tools contribute no bytes.
    entries[16].definition.name = names[0];
    var replaced = try active.Active.seed(a, sel, &entries);
    defer replaced.deinit();
    try std.testing.expectEqual(@as(usize, 16), replaced.reg.len);
    entries[16].definition.name = names[16];
    var filtered = try active.Active.seed(a, .{ .tools = &names, .exclude = &.{names[16]} }, &entries);
    defer filtered.deinit();
    try std.testing.expectEqual(@as(usize, 16), filtered.reg.len);
}

/// Every text byte one clone copies: the explicit expectation for the
/// per-definition and registry-wide payload budgets.
fn rawPayloadBytes(entry: tools.RegEntry) usize {
    const def = entry.definition;
    var bytes = def.name.len + def.description.len + def.parameters.len;
    if (def.prompt_snippet) |snippet| bytes += snippet.len;
    if (def.prompt_guidelines) |guides| for (guides) |guide| {
        bytes += guide.len;
    };
    const src = entry.source_info;
    bytes += src.path.len + src.source.len + src.scope.len + src.origin.len;
    if (src.baseDir) |dir| bytes += dir.len;
    return bytes;
}

// Authored resource control, not a Pi limit and not a reference row: the whole
// registry's cloned payload is bounded BEFORE the first clone. Bounding
// guidelines alone still let 256 keys clone multi-MiB descriptions and schemas,
// and the superseded-definition bookkeeping test shows clones are not cheap.
test "X1a active registry payload bytes are bounded across the registry before cloning" {
    const per_definition = tools.max_definition_bytes;
    const registry_bytes = tools.max_registry_bytes;
    try std.testing.expectEqual(@as(usize, 0), registry_bytes % per_definition);
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const alloc = arena.allocator();
    // Builtins are registry keys too, so their payload is part of the aggregate
    // the extensions have to fit inside.
    var probe = try active.Active.seed(a, .{}, &.{});
    defer probe.deinit();
    var builtin_bytes: usize = 0;
    for (probe.reg) |entry| builtin_bytes += rawPayloadBytes(entry);
    // The last extension definition carries their share, so it needs a positive
    // remainder and a payload inside its own budget.
    try std.testing.expect(builtin_bytes > 0 and builtin_bytes < per_definition);
    const at_limit = registry_bytes / per_definition;
    var filler: [per_definition]u8 = undefined;
    @memset(&filler, 'p');
    var entries: [at_limit + 1]tools.RegEntry = undefined;
    for (entries[0..at_limit], 0..) |*entry, i| {
        entry.* = .{
            .definition = .{
                .name = try std.fmt.allocPrint(alloc, "payload-{d}", .{i}),
                .description = "", .parameters = "{}",
            },
            .source_info = .{ .path = "payload.ts", .source = "local" },
        };
        const target = if (i + 1 == at_limit) per_definition - builtin_bytes else per_definition;
        entry.definition.description = filler[0 .. target - rawPayloadBytes(entry.*)];
    }
    // One further definition, legal on its own, tips the registry over.
    entries[at_limit] = .{
        .definition = .{ .name = "payload-extra", .description = "payload-extra", .parameters = "{}" },
        .source_info = .{ .path = "payload.ts", .source = "local" },
    };
    for (entries) |entry| try std.testing.expect(rawPayloadBytes(entry) <= per_definition);
    var state = try active.Active.seed(a, .{}, entries[0..at_limit]);
    defer state.deinit();
    var bytes: usize = 0;
    for (state.reg) |entry| bytes += rawPayloadBytes(entry);
    try equal(alloc, .{ .registry = pi_tools.defs.all.len + at_limit, .bytes = registry_bytes }, .{
        .registry = state.reg.len, .bytes = bytes,
    });
    // Refused, and the refusal needs bookkeeping only: the 4 MiB this registry
    // would copy cannot fit in 256 KiB, so a check that cloned first would fail
    // with OutOfMemory here instead of the budget's InputTooLarge.
    var space: [256 * 1024]u8 = undefined;
    try std.testing.expect(space.len < registry_bytes / 8);
    var bounded = std.heap.FixedBufferAllocator.init(&space);
    try expectSeedLimitUsing(bounded.allocator(), .{}, &entries);
    const old_reg = state.reg;
    const old_names = state.names;
    const old_gen = state.gen;
    try std.testing.expectError(error.InputTooLarge, state.refresh(&entries));
    try std.testing.expectError(error.InputTooLarge, state.reload(&entries));
    try std.testing.expect(state.reg.ptr == old_reg.ptr and state.names.ptr == old_names.ptr);
    try std.testing.expectEqual(old_gen, state.gen);
}

// The 256 bound is the REGISTRY's budget, so it counts what survives filtering
// and winner selection, never the raw flattened input list. Applying it to the
// raw list with the eight builtin slots reserved refused both registries below,
// each of which Pi publishes in full.
test "X1a active registry bound counts filtered and replaced results not raw entries" {
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const alloc = arena.allocator();
    const builtins = pi_tools.defs.all.len;
    const raw = tools.max_names - builtins + 1; // one over max_names - builtins
    var entries: [raw]tools.RegEntry = undefined;
    var names: [raw][]const u8 = undefined;
    for (&entries, &names, 0..) |*entry, *name, i| {
        name.* = try std.fmt.allocPrint(alloc, "many-{d}", .{i});
        entry.* = .{
            .definition = .{ .name = name.*, .description = "many", .parameters = "{}" },
            .source_info = .{ .path = "many.ts", .source = "local" },
        };
    }
    // An allow-list naming only the extensions filters every builtin out: 249
    // registry keys, all 249 active.
    var allowed = try active.Active.seed(a, .{ .tools = &names }, &entries);
    defer allowed.deinit();
    try equal(alloc, .{ .registry = raw, .active = raw }, .{ .registry = allowed.reg.len, .active = allowed.names.len });
    // One builtin replacement plus 248 new names is exactly the 256-key budget,
    // and the replacement keeps the builtin's registry position.
    entries[0].definition.name = "read";
    var replaced = try active.Active.seed(a, .{}, &entries);
    defer replaced.deinit();
    try equal(alloc, .{ .registry = tools.max_names, .replaced_in_place = true }, .{
        .registry = replaced.reg.len,
        .replaced_in_place = std.mem.eql(u8, "read", replaced.reg[0].definition.name) and
            std.mem.eql(u8, "local", replaced.reg[0].source_info.source),
    });
    // The raw input work bound is separate and larger: duplicate registrations
    // collapse to one key, so the registry budget cannot be the only limit on the
    // list a refresh flattens.
    const registrations = tools.max_registrations;
    try std.testing.expect(registrations > tools.max_names);
    const duplicates = try alloc.alloc(tools.RegEntry, registrations);
    @memset(duplicates, entries[1]);
    var collapsed = try active.Active.seed(a, .{}, duplicates);
    defer collapsed.deinit();
    try std.testing.expectEqual(builtins + 1, collapsed.reg.len);
    const too_many_raw = try alloc.alloc(tools.RegEntry, registrations + 1);
    @memset(too_many_raw, entries[1]);
    try expectSeedLimit(.{}, too_many_raw);
}

test "X1a active guideline comparison byte budget precedes prompt allocation and counts repeats" {
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const alloc = arena.allocator();
    var raw: [128][513]u8 = undefined;
    var guides: [128][]const u8 = undefined;
    for (&raw, &guides, 0..) |*line, *guide, i| {
        @memset(line, 'g');
        // Distinct strings with a long common prefix, not pointer-equal copies.
        line[510] = 'a' + @as(u8, @intCast(i / 16));
        line[511] = 'a' + @as(u8, @intCast(i % 16));
        guide.* = line[0..512];
    }
    var entries: [8]tools.RegEntry = undefined;
    for (&entries, 0..) |*entry, i| entry.* = .{
        .definition = .{
            .name = try std.fmt.allocPrint(alloc, "comparison-{d}", .{i}), .description = "bytes", .parameters = "{}",
            .prompt_guidelines = guides[i * 16 ..][0..16],
        },
        .source_info = .{ .path = "bytes.ts", .source = "local" },
    };
    var state = try active.Active.seed(a, .{ .no_builtin_tools = true }, &entries);
    defer state.deinit();
    // 128 guidelines * 65,536 raw bytes = the 8-MiB comparison budget.
    var assembled = try state.prompt(a);
    defer assembled.deinit();
    try std.testing.expectEqual(@as(usize, 128), guidelineCount(&assembled));
    const built = try pi_prompt.buildJoined(alloc, assembled.input(.{ .cwd = "fixture" }));
    try std.testing.expect(built.len > 0);
    guides[0] = &raw[0]; // one extra byte, still below all cloning budgets
    try state.refresh(&entries);
    var denied = std.testing.FailingAllocator.init(a, .{ .fail_index = 0 });
    try std.testing.expectError(error.InputTooLarge, state.prompt(denied.allocator()));
    try std.testing.expectEqual(@as(usize, 0), denied.allocated_bytes);
    var repeated: [16][]const u8 = undefined;
    for (&repeated, 0..) |*name, i| name.* = entries[i % entries.len].definition.name;
    try state.setDirect(&repeated);
    try std.testing.expectError(error.InputTooLarge, state.prompt(denied.allocator()));
    try std.testing.expectEqual(@as(usize, 0), denied.allocated_bytes);
}

const Retention = struct { bytes: usize, entries: usize };
fn registryRetention(entries: []const tools.RegEntry, arena_backed: bool) !Retention {
    var tracked = std.testing.FailingAllocator.init(a, .{ .resize_fail_index = 0 });
    const result: Retention = blk: {
        var arena = std.heap.ArenaAllocator.init(tracked.allocator());
        defer arena.deinit();
        var state = try active.Active.seed(if (arena_backed) arena.allocator() else tracked.allocator(), .{}, entries);
        defer state.deinit();
        break :blk .{ .bytes = tracked.allocated_bytes - tracked.freed_bytes, .entries = state.reg.len };
    };
    try std.testing.expectEqual(tracked.allocated_bytes, tracked.freed_bytes);
    return result;
}

test "X1a active replacement retention depends on final registry not overwritten definitions" {
    var description: [8192]u8 = undefined;
    @memset(&description, 'x');
    const entry: tools.RegEntry = .{
        .definition = .{
            .name = "same", .description = &description, .parameters = "{}",
            .prompt_snippet = "same snippet", .prompt_guidelines = &.{"same guideline"},
        },
        .source_info = .{ .path = "same.ts", .source = "local", .baseDir = "extensions" },
    };
    const single = try registryRetention(&.{entry}, false);
    var replacements: [8]tools.RegEntry = undefined;
    @memset(&replacements, entry);
    const repeated = try registryRetention(&replacements, false);
    const arena_single = try registryRetention(&.{entry}, true);
    const arena_repeated = try registryRetention(&replacements, true);
    // Allow one 4-KiB bookkeeping page, not eight retained 8-KiB descriptions.
    // An arena-backed caller makes no-op frees visible: avoid cloning the
    // superseded definitions at all, rather than relying only on free().
    const actual = try json(a, .{
        .registry = repeated.entries, .same_final_registry = single.entries == repeated.entries and arena_single.entries == arena_repeated.entries,
        .heap_retention_bounded = repeated.bytes <= single.bytes + 4096,
        .arena_retention_bounded = arena_repeated.bytes <= arena_single.bytes + 4096,
    });
    defer a.free(actual);
    try oh.snap(@src(),
        \\{"registry":9,"same_final_registry":true,"heap_retention_bounded":true,"arena_retention_bounded":true}
    ).diff(actual, true);
}

fn oomTransitions(alloc: A) !void {
    const ext: tools.RegEntry = .{ .definition = .{
        .name = "ext", .description = "extension", .parameters = "{}",
        .prompt_snippet = "  snippet\n text  ", .prompt_guidelines = &.{ " guideline ", "guideline", "" },
    }, .source_info = .{ .path = "ext.ts", .source = "local", .baseDir = "extensions" } };
    // Include an inherited name with an own snippet to exercise the prompt's
    // temporary normalization allocation, including its OOM cleanup.
    var proto = ext;
    proto.definition.name = "constructor";
    const entries = [_]tools.RegEntry{ ext, proto };
    var state = try active.Active.seed(alloc, .{ .exclude = &.{"grep"} }, &entries);
    defer state.deinit();
    const Op = enum { set, direct, refresh, reload };
    for (std.enums.values(Op)) |op| {
        const before_reg = state.reg;
        const before_names = state.names;
        const before_gen = state.gen;
        const result = switch (op) {
            .set => state.set(&.{ "ext", "read", "ext" }),
            .direct => state.setDirect(&.{ "read", "read" }),
            // Passing our own registry tests aliasing: copy before retiring it.
            .refresh => state.refresh(state.reg),
            .reload => state.reload(&entries),
        };
        result catch |err| {
            try std.testing.expect(state.reg.ptr == before_reg.ptr);
            try std.testing.expect(state.names.ptr == before_names.ptr);
            try std.testing.expectEqual(before_gen, state.gen);
            return err;
        };
        try std.testing.expectEqual(before_gen + 1, state.gen);
    }
    const infos = try state.all(alloc);
    defer alloc.free(infos);
    var assembled = try state.prompt(alloc);
    defer assembled.deinit();
    const built = try pi_prompt.buildJoined(alloc, assembled.input(.{ .cwd = "fixture" }));
    defer alloc.free(built);
}

test "X1a active seed set refresh reload all and prompt allocation failures are atomic" {
    var stable = std.testing.FailingAllocator.init(a, .{ .resize_fail_index = 0 });
    try std.testing.checkAllAllocationFailures(stable.allocator(), oomTransitions, .{});
    try std.testing.expectEqual(stable.allocated_bytes, stable.freed_bytes);
}

test "X1a active generation overflow rejects every mutation atomically" {
    var state = try active.Active.seed(a, .{}, &.{});
    defer state.deinit();
    state.gen = std.math.maxInt(u64);
    const names = state.names;
    try std.testing.expectError(error.GenerationOverflow, state.set(&.{}));
    try std.testing.expectError(error.GenerationOverflow, state.setDirect(&.{}));
    try std.testing.expectError(error.GenerationOverflow, state.refresh(&.{}));
    try std.testing.expectError(error.GenerationOverflow, state.reload(&.{}));
    try std.testing.expectEqual(std.math.maxInt(u64), state.gen);
    try std.testing.expect(state.names.ptr == names.ptr);
}

test "X1a active reference pins and explicit coverage partition" {
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(reference, &digest, .{});
    try std.testing.expectEqualStrings("7f8cdd079487c05f8bfcf318c517c036242d598bd93d95806343198be11fd8ef", &std.fmt.bytesToHex(digest, .lower));
    var parsed = try std.json.parseFromSlice(V, a, reference, .{});
    defer parsed.deinit();
    const rows = (try get(parsed.value, "cases")).array.items;
    try std.testing.expectEqual(@as(i64, 28), (try get(parsed.value, "caseCount")).integer);
    try std.testing.expectEqual(@as(usize, 28), rows.len);
    var session_count: usize = 0;
    for (rows) |row| {
        if (std.mem.eql(u8, try text(row, "layer"), "session")) {
            session_count += 1;
            continue;
        }
        var found = false;
        for (not_covered) |excluded| {
            if (std.mem.eql(u8, try text(row, "id"), excluded.id)) {
                try std.testing.expect(excluded.reason.len > 0);
                found = true;
            }
        }
        try std.testing.expect(found);
    }
    try std.testing.expectEqual(@as(usize, 20), session_count);
    try std.testing.expectEqual(@as(usize, 8), not_covered.len);
}

test "X1a active declared limits are recorded and are not reference rows" {
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const alloc = arena.allocator();
    const root = try fixture(alloc);
    try std.testing.expectEqual(@as(usize, 1), deferred.len);
    for (deferred) |limit| {
        try std.testing.expect(limit.reason.len > 0);
        // A limit is indeterminate precisely because no accepted case pins it.
        try std.testing.expectError(error.MissingReferenceCase, find(root, limit.id));
    }
}

test "X1a active session-default-startup-active-set" { try replay("session-default-startup-active-set"); }
test "X1a active session-direct-set-unknown-name-only" { try replay("session-direct-set-unknown-name-only"); }
test "X1a active session-direct-set-order-preserved" { try replay("session-direct-set-order-preserved"); }
test "X1a active session-direct-set-duplicates-preserved" { try replay("session-direct-set-duplicates-preserved"); }
test "X1a active session-direct-set-empty-list" { try replay("session-direct-set-empty-list"); }
test "X1a active session-direct-set-mixed-known-and-unknown" { try replay("session-direct-set-mixed-known-and-unknown"); }
test "X1a active session-direct-set-then-refresh-deduplicates" { try replay("session-direct-set-then-refresh-deduplicates"); }
test "X1a active session-late-register-adds-a-tool" { try replay("session-late-register-adds-a-tool"); }
test "X1a active session-late-register-same-name-replaces-the-definition" { try replay("session-late-register-same-name-replaces-the-definition"); }
test "X1a active session-allowed-tools-list" { try replay("session-allowed-tools-list"); }
test "X1a active session-allowed-tools-empty" { try replay("session-allowed-tools-empty"); }
test "X1a active session-no-tools-all" { try replay("session-no-tools-all"); }
test "X1a active session-excluded-builtin-tool" { try replay("session-excluded-builtin-tool"); }
test "X1a active session-excluded-extension-tool" { try replay("session-excluded-extension-tool"); }
test "X1a active session-sdk-custom-tool" { try replay("session-sdk-custom-tool"); }
test "X1a active session-sdk-custom-tool-shadows-a-builtin" { try replay("session-sdk-custom-tool-shadows-a-builtin"); }
test "X1a active session-extension-shadows-a-builtin" { try replay("session-extension-shadows-a-builtin"); }
test "X1a active session-prompt-block-after-a-direct-set" { try replay("session-prompt-block-after-a-direct-set"); }
test "X1a active session-reload-keeps-the-active-set" { try replay("session-reload-keeps-the-active-set"); }
test "X1a active session-prototype-like-tool-names" { try replay("session-prototype-like-tool-names"); }
