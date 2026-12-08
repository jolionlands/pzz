//! CORE-A1: the registry a run with a selected Pi profile publishes (`PiMode` of
//! `builtin.zig`). The definitions are the ones of `pi_defs.zig`, byte for byte; the tool
//! order is Pi's; pz-only tools are not advertised.
const std = @import("std");
const tools = @import("../tools.zig");
const builtin_tools = @import("builtin.zig");
const loop = @import("../loop.zig");
const pi_tools = @import("pi_tools.zig");
const plugin = @import("plugin.zig");
/// Row P20: the `pi-subagents` package's tools and their definitions.
const subagents = @import("../subagents.zig");


const Allocator = std.mem.Allocator;

fn names(alloc: Allocator, reg: tools.Registry) ![][]const u8 {
    const out = try alloc.alloc([]const u8, reg.entries.len);
    for (reg.entries, out) |entry, *slot| slot.* = entry.name;
    return out;
}

fn expectNames(want: []const []const u8, reg: tools.Registry) !void {
    const got = try names(std.testing.allocator, reg);
    defer std.testing.allocator.free(got);
    try std.testing.expectEqual(want.len, got.len);
    for (want, got) |expected, actual| try std.testing.expectEqualStrings(expected, actual);
}

fn defOf(name: []const u8) pi_tools.defs.Def {
    for (pi_tools.defs.all) |def| if (std.mem.eql(u8, def.name, name)) return def;
    unreachable;
}

test "CA1R registry: Pi mode publishes Pi's four builtins with Pi's definitions" {
    const alloc = std.testing.allocator;
    var rt = builtin_tools.Runtime.init(.{ .alloc = alloc, .pi = .{ .order = &.{ "read", "bash", "edit", "write" } } });
    defer rt.deinit();
    const reg = rt.registry();
    try expectNames(&.{ "read", "bash", "edit", "write" }, reg);
    const request = try loop.buildReqTools(alloc, reg);
    defer {
        for (request) |tool| alloc.free(tool.schema);
        alloc.free(request);
    }
    for (request) |tool| {
        const def = defOf(tool.name);
        std.testing.expectEqualStrings(def.description, tool.desc) catch |err| {
            std.debug.print("description of {s}\n", .{tool.name});
            return err;
        };
        std.testing.expectEqualStrings(def.parameters, tool.schema) catch |err| {
            std.debug.print("parameters of {s}\n", .{tool.name});
            return err;
        };
    }
    for ([_][]const u8{ "read", "bash", "edit", "write" }) |name| try std.testing.expect(reg.byName(name).?.spec.pi_args);
}

test "CA1R registry: the order is Pi's, and a narrower mask still narrows it" {
    const alloc = std.testing.allocator;
    var swapped = builtin_tools.Runtime.init(.{ .alloc = alloc, .pi = .{ .order = &.{ "write", "read" } } });
    defer swapped.deinit();
    try expectNames(&.{ "write", "read" }, swapped.registry());

    var narrowed = builtin_tools.Runtime.init(.{ .alloc = alloc, .tool_mask = builtin_tools.mask_read, .pi = .{ .order = &.{ "read", "bash" } } });
    defer narrowed.deinit();
    try expectNames(&.{"read"}, narrowed.registry());
}

test "CA1R registry: Pi mode publishes Pi's builtins and drops pz-only names" {
    const alloc = std.testing.allocator;
    var rt = builtin_tools.Runtime.init(.{ .alloc = alloc, .pi = .{ .order = &.{ "read", "agent", "ask", "skill", "web", "apply_patch", "grep", "find", "ls", "powershell", "nope" } } });
    defer rt.deinit();
    // grep, find, ls and powershell are pi's own builtins (docs/settings.md: `read`, `bash`,
    // `powershell`, `edit`, `write`, `grep`, `find`, `ls`) and pz now has executors for them, so
    // they are published. agent/ask/skill/web/apply_patch/nope are pz-only or unknown: dropped.
    try expectNames(&.{ "read", "grep", "find", "ls", "powershell" }, rt.registry());
    var none = builtin_tools.Runtime.init(.{ .alloc = alloc, .pi = .{ .order = &.{} } });
    defer none.deinit();
    try expectNames(&.{}, none.registry());
}

test "CA1R registry: todo tools keep their native definitions and follow the order" {
    const alloc = std.testing.allocator;
    var native = builtin_tools.Runtime.init(.{ .alloc = alloc });
    defer native.deinit();
    const native_reg = native.registry();
    var rt = builtin_tools.Runtime.init(.{ .alloc = alloc, .pi = .{ .order = &.{ "read", "todo_write", "todo_read" } } });
    defer rt.deinit();
    const reg = rt.registry();
    try expectNames(&.{ "read", "todo_write", "todo_read" }, reg);
    for ([_][]const u8{ "todo_write", "todo_read" }) |name| {
        const want = native_reg.byName(name).?.spec;
        const got = reg.byName(name).?.spec;
        try std.testing.expectEqualStrings(want.desc, got.desc);
        try std.testing.expectEqualStrings(want.schema_json.?, got.schema_json.?);
    }
}

test "CA1R registry: web_fetch sits where the order puts it, and only when enabled" {
    const alloc = std.testing.allocator;
    var enabled = builtin_tools.Runtime.init(.{
        .alloc = alloc,
        .plugins = .{ .enabled = @splat(true) },
        .pi = .{ .order = &.{ "read", "web_fetch", "bash" } },
    });
    defer enabled.deinit();
    try expectNames(&.{ "read", "web_fetch", "bash" }, enabled.registry());
    var disabled = builtin_tools.Runtime.init(.{ .alloc = alloc, .pi = .{ .order = &.{ "read", "web_fetch", "bash" } } });
    defer disabled.deinit();
    try expectNames(&.{ "read", "bash" }, disabled.registry());
}

test "CA1F registry: every Pi builtin and enabled plugin is published in pi.order" {
    const alloc = std.testing.allocator;
    var order: [builtin_tools.pi_builtin_names.len + plugin.table.len][]const u8 = undefined;
    // Reverse both tables so table-order publication cannot accidentally pass.
    for (builtin_tools.pi_builtin_names, 0..) |_, i| order[i] = builtin_tools.pi_builtin_names[builtin_tools.pi_builtin_names.len - 1 - i];
    for (plugin.table, 0..) |_, i| order[builtin_tools.pi_builtin_names.len + i] = plugin.table[plugin.table.len - 1 - i].name;
    var rt = builtin_tools.Runtime.init(.{
        .alloc = alloc,
        .plugins = .{ .enabled = @splat(true) },
        .pi = .{ .order = &order, .interactive_ask = true },
    });
    defer rt.deinit();
    const got = try names(alloc, rt.registry());
    defer alloc.free(got);
    const expected_order = try std.mem.join(alloc, ",", &order);
    defer alloc.free(expected_order);
    const actual_order = try std.mem.join(alloc, ",", got);
    defer alloc.free(actual_order);
    const summary = try std.fmt.allocPrint(alloc, "complete={}; in_order={}", .{ got.len == order.len, std.mem.eql(u8, expected_order, actual_order) });
    defer alloc.free(summary);
    try (@import("ohsnap"){}).snap(@src(),
        \\[]u8
        \\  "complete=true; in_order=true"
    ).expectEqual(summary);
}

test "CA1F registry capacity: a fifteenth entry is refused, never silently dropped" {
    const Refuse = struct {
        fn run(_: *tools.Dispatch, _: tools.Call, _: *tools.Sink) anyerror!tools.Result {
            return error.TestUnexpectedResult;
        }
    };
    var dispatch: tools.Dispatch = .{ .vt = &.{ .run = Refuse.run } };
    // Distinct metadata-only tools simulate extension growth beyond the old 14-entry cap.
    // Use the actual production append guard without initializing unrelated shell executors.
    var name_bytes: [15][16]u8 = undefined;
    var entries: [15]tools.Entry = undefined;
    for (&entries, 0..) |*entry, i| entry.* = .{
        .name = try std.fmt.bufPrint(&name_bytes[i], "extension_{d}", .{i}),
        .kind = .plugin,
        .spec = .{
            .kind = .plugin,
            .desc = "capacity fixture",
            .params = &.{},
            .out = .{ .max_bytes = 0, .stream = false },
            .timeout_ms = 0,
            .destructive = false,
        },
        .dispatch = &dispatch,
    };
    var selected: [14]tools.Entry = undefined;
    var len: usize = 0;
    for (entries[0..14]) |entry| try builtin_tools.appendPiEntry(&selected, &len, entry);
    try std.testing.expectError(error.PiToolCapacityExceeded, builtin_tools.appendPiEntry(&selected, &len, entries[14]));
    var ordered = true;
    for (selected, entries[0..14]) |actual, expected| ordered = ordered and std.mem.eql(u8, actual.name, expected.name);
    // An already-invalid index must also be refused before indexing or incrementing.
    var invalid: usize = std.math.maxInt(usize);
    try std.testing.expectError(error.PiToolCapacityExceeded, builtin_tools.appendPiEntry(&selected, &invalid, entries[14]));
    const summary = try std.fmt.allocPrint(std.testing.allocator, "count={d}; prefix_unchanged={}; invalid_index_unchanged={}", .{ len, ordered, invalid == std.math.maxInt(usize) });
    defer std.testing.allocator.free(summary);
    try (@import("ohsnap"){}).snap(@src(),
        \\[]u8
        \\  "count=14; prefix_unchanged=true; invalid_index_unchanged=true"
    ).expectEqual(summary);
}

test "CA1R registry: without Pi mode the registry is pz's own, unchanged" {
    const alloc = std.testing.allocator;
    var rt = builtin_tools.Runtime.init(.{ .alloc = alloc });
    defer rt.deinit();
    const reg = rt.registry();
    try expectNames(&.{ "read", "write", "bash", "edit", "grep", "find", "ls", "agent", "ask", "skill", "web", "todo_read", "todo_write" }, reg);
    try std.testing.expect(!reg.byName("bash").?.spec.pi_args);
    try std.testing.expectEqualStrings("Run bash command", reg.byName("bash").?.spec.desc);
}

test "CA1R registry: --tools, --no-tools and --exclude-tools decide which MCP tools are published" {
    const all: builtin_tools.PiMode = .{ .order = &.{} };
    try std.testing.expect(builtin_tools.piAllows(all, "supervisor_submit"));
    const allow: builtin_tools.PiMode = .{ .order = &.{}, .allow = &.{ "read", "supervisor_submit" } };
    try std.testing.expect(builtin_tools.piAllows(allow, "supervisor_submit"));
    try std.testing.expect(!builtin_tools.piAllows(allow, "context_read"));
    const nothing: builtin_tools.PiMode = .{ .order = &.{}, .allow = &.{} };
    try std.testing.expect(!builtin_tools.piAllows(nothing, "supervisor_submit"));
    const excluded: builtin_tools.PiMode = .{ .order = &.{}, .exclude = &.{"context_read"} };
    try std.testing.expect(builtin_tools.piAllows(excluded, "supervisor_submit"));
    try std.testing.expect(!builtin_tools.piAllows(excluded, "context_read"));
}

test "CA1R registry: a GPT model does not swap edit and write for apply_patch in Pi mode" {
    const alloc = std.testing.allocator;
    var rt = builtin_tools.Runtime.init(.{ .alloc = alloc, .pi = .{ .order = &.{ "read", "bash", "edit", "write" } } });
    defer rt.deinit();
    rt.selectModel("gpt-5.1", "openai-responses");
    try expectNames(&.{ "read", "bash", "edit", "write" }, rt.registry());
    // The native surface keeps its swap for the same model.
    var native = builtin_tools.Runtime.init(.{ .alloc = alloc });
    defer native.deinit();
    native.selectModel("gpt-5.1", "openai-responses");
    try std.testing.expect(native.registry().byName("apply_patch") != null);
    try std.testing.expect(native.registry().byName("edit") == null);
}

const iog = @import("iog");
const pi_mode = @import("../../app/pi_mode.zig");
const pi_profile = @import("../../app/pi_profile.zig");
const plugin_enable = @import("../../app/plugin_enable.zig");
const apply_patch_def = @import("../ext/apply_patch_def.zig");

/// A profile file read from the temporary profile; absent is null.
fn readTemporary(_: *anyopaque, alloc: Allocator, path: []const u8, max: usize) pi_profile.ReadError!?[]u8 {
    const file = iog.openFileAbsolute(path, .{}) catch return null;
    defer iog.close(file);
    const bytes = iog.readFileAllocHandle(alloc, file, max + 1) catch return error.ReadFailed;
    if (bytes.len > max) {
        alloc.free(bytes);
        return error.TooLarge;
    }
    return bytes;
}

/// The tools a bare Pi-profile run publishes for `settings`: Pi's selection over a
/// prepared profile root, then pz's Pi registry.
fn piProfileNames(alloc: Allocator, root: []const u8, settings: []const u8) ![][]const u8 {
    var profile = try pi_profile.prepare(alloc, .{
        .profile_dir = root,
        .home_dir = root,
        .project_dir = root,
        .settings_json = settings,
    }, .{ .context = undefined, .readFn = readTemporary });
    defer profile.deinit();
    var resolved = try plugin_enable.resolve(alloc, &profile, plugin_enable.SysFs.fs(), .{});
    defer resolved.deinit();
    const extension = try pi_mode.extensionTools(alloc, &resolved);
    defer alloc.free(extension);
    var selected = try pi_mode.selectTools(alloc, null, .{}, extension);
    defer selected.deinit();
    var rt = builtin_tools.Runtime.init(.{
        .alloc = alloc,
        .tool_mask = builtin_tools.mask_all,
        .tool_ceiling = builtin_tools.mask_all,
        .pi = selected.mode,
    });
    defer rt.deinit();
    return names(alloc, rt.registry());
}

test "P22PI a Pi profile with pi-apply-patch publishes apply_patch; without the package it does not" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try iog.realpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(root);
    // The installed shape of the Pi profile inventory row P22: an npm package
    // whose `pi.extensions` names the extension that registers `apply_patch`.
    // Every byte is fake.
    try iog.makePath(tmp.dir, "npm/node_modules/pi-apply-patch/src");
    try tmp.dir.writeFile(iog.get(), .{ .sub_path = "npm/node_modules/pi-apply-patch/package.json", .data =
        \\{"name":"pi-apply-patch","version":"0.1.1","pi":{"extensions":["src/index.ts"]}}
    });
    try tmp.dir.writeFile(iog.get(), .{ .sub_path = "npm/node_modules/pi-apply-patch/src/index.ts", .data = "// fake extension source\n" });

    const installed = try piProfileNames(alloc, root, "{\"packages\":[{\"source\":\"npm:pi-apply-patch@0.1.1\"}]}");
    defer alloc.free(installed);
    // `desiredActiveTools` (`src/gate.ts:182-197`): at startup the extension's
    // gate swaps the managed tools — pz's default mode is `on`, so `edit` and
    // `write` leave the active set and `apply_patch` takes their place.
    try std.testing.expectEqual(@as(usize, 3), installed.len);
    try std.testing.expectEqualStrings("read", installed[0]);
    try std.testing.expectEqualStrings("bash", installed[1]);
    try std.testing.expectEqualStrings("apply_patch", installed[2]);

    const absent = try piProfileNames(alloc, root, "{\"packages\":[]}");
    defer alloc.free(absent);
    try std.testing.expectEqual(@as(usize, 4), absent.len);
    for (absent) |name| try std.testing.expect(!std.mem.eql(u8, name, "apply_patch"));
}

test "P20PI a Pi profile with pi-subagents publishes subagent and bg_wait; without the package it does not" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try iog.realpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(root);
    // The installed shape of the Pi profile inventory row P20: an npm
    // package whose `pi.extensions` names the extension that registers the
    // `subagent` and `bg_wait` tools. Every byte is fake.
    try iog.makePath(tmp.dir, "npm/node_modules/pi-subagents");
    try tmp.dir.writeFile(iog.get(), .{ .sub_path = "npm/node_modules/pi-subagents/package.json", .data =
        \\{"name":"pi-subagents","version":"0.73.1","pi":{"extensions":["./index.js"]}}
    });
    try tmp.dir.writeFile(iog.get(), .{ .sub_path = "npm/node_modules/pi-subagents/index.js", .data = "// fake extension source\n" });

    const Check = struct {
        fn run(allocator: Allocator, profile_root: []const u8, settings: []const u8, want: bool) !void {
            var profile = try pi_profile.prepare(allocator, .{
                .profile_dir = profile_root,
                .home_dir = profile_root,
                .project_dir = profile_root,
                .settings_json = settings,
            }, .{ .context = undefined, .readFn = readTemporary });
            defer profile.deinit();
            var resolved = try plugin_enable.resolve(allocator, &profile, plugin_enable.SysFs.fs(), .{});
            defer resolved.deinit();
            const extension = try pi_mode.extensionTools(allocator, &resolved);
            defer allocator.free(extension);
            var selected = try pi_mode.selectTools(allocator, null, .{}, extension);
            defer selected.deinit();
            var rt = builtin_tools.Runtime.init(.{
                .alloc = allocator,
                .tool_mask = builtin_tools.mask_all,
                .tool_ceiling = builtin_tools.mask_all,
                .plugins = resolved.set,
                .pi = selected.mode,
            });
            defer rt.deinit();
            const reg = rt.registry();
            const subagent = reg.byName("subagent");
            const bg_wait = reg.byName("bg_wait");
            if (!want) {
                try std.testing.expect(subagent == null);
                try std.testing.expect(bg_wait == null);
                return;
            }
            // The two tools are published with the definition pz declares for
            // them: the model sees the schema and the description.
            try std.testing.expect(subagent != null);
            try std.testing.expect(bg_wait != null);
            try std.testing.expectEqualStrings(subagents.subagent_description, subagent.?.spec.desc);
            try std.testing.expectEqualStrings(subagents.subagent_schema_json, subagent.?.spec.schema_json.?);
            try std.testing.expectEqualStrings(subagents.bg_wait_description, bg_wait.?.spec.desc);
            try std.testing.expectEqualStrings(subagents.bg_wait_schema_json, bg_wait.?.spec.schema_json.?);
        }
    };

    try Check.run(alloc, root, "{\"packages\":[{\"source\":\"npm:pi-subagents@0.73.1\"}]}", true);
    try Check.run(alloc, root, "{\"packages\":[]}", false);
}

test "P22PI the extension gate decides: auto follows the model, off removes the tool, Plan mode never has it" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try iog.realpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(root);
    try iog.makePath(tmp.dir, "npm/node_modules/pi-apply-patch/src");
    try tmp.dir.writeFile(iog.get(), .{ .sub_path = "npm/node_modules/pi-apply-patch/package.json", .data =
        \\{"name":"pi-apply-patch","version":"0.1.1","pi":{"extensions":["src/index.ts"]}}
    });
    try tmp.dir.writeFile(iog.get(), .{ .sub_path = "npm/node_modules/pi-apply-patch/src/index.ts", .data = "// fake extension source\n" });
    var profile = try pi_profile.prepare(alloc, .{
        .profile_dir = root,
        .home_dir = root,
        .project_dir = root,
        .settings_json = "{\"packages\":[{\"source\":\"npm:pi-apply-patch@0.1.1\"}]}",
    }, .{ .context = undefined, .readFn = readTemporary });
    defer profile.deinit();
    var resolved = try plugin_enable.resolve(alloc, &profile, plugin_enable.SysFs.fs(), .{});
    defer resolved.deinit();
    const extension = try pi_mode.extensionTools(alloc, &resolved);
    defer alloc.free(extension);

    // `auto` is the extension's own default: the model decides.
    var selected = try pi_mode.selectTools(alloc, null, .{ .patch_mode = .auto }, extension);
    defer selected.deinit();
    var rt = builtin_tools.Runtime.init(.{ .alloc = alloc, .pi = selected.mode });
    defer rt.deinit();
    try std.testing.expect(rt.registry().byName(apply_patch_def.name) == null);
    rt.selectModel("gpt-5.1", "openai-responses");
    const entry = (rt.registry().byName(apply_patch_def.name) orelse return error.TestUnexpectedResult).*;
    // The package's tool definition is what the model receives.
    try std.testing.expectEqualStrings(apply_patch_def.description, entry.spec.desc);
    try std.testing.expectEqualStrings(apply_patch_def.parameters, entry.spec.schema_json.?);
    // Plan mode keeps only the read tools (P24): no patch tool, for any model.
    const Publisher = struct {
        pub fn save(_: @This(), _: []const u8, _: bool) !void {}
    };
    try rt.plan.change(.enter, Publisher{});
    try std.testing.expect(rt.registry().byName(apply_patch_def.name) == null);
    try rt.plan.change(.normal, Publisher{});
    try std.testing.expect(rt.registry().byName(apply_patch_def.name) != null);
    // `off` removes the tool even for the model `auto` would activate it for.
    var off = try pi_mode.selectTools(alloc, null, .{ .patch_mode = .off }, extension);
    defer off.deinit();
    var off_rt = builtin_tools.Runtime.init(.{ .alloc = alloc, .pi = off.mode });
    defer off_rt.deinit();
    off_rt.selectModel("gpt-5.1", "openai-responses");
    try std.testing.expect(off_rt.registry().byName(apply_patch_def.name) == null);
}

test "P22PI the published apply_patch is the package's definition, in a native run too" {
    // `pi-apply-patch@0.1.1` `src/tool.ts:22-27` registers the tool with
    // `APPLY_PATCH_DESCRIPTION` (`src/prompt.ts:6`) and
    // `Type.Object({ input: Type.String({ description: "The entire contents of
    // the apply_patch command" }) })`. That text is the tool's contract with the
    // model, so it is what pz publishes outside a Pi profile as well.
    var rt = builtin_tools.Runtime.init(.{
        .alloc = std.testing.allocator,
        .tool_mask = builtin_tools.mask_all,
        .tool_ceiling = builtin_tools.mask_all,
        .pi = .{
            .order = &.{ "read", "bash", apply_patch_def.name },
            .apply_patch = true,
            .patch = .on,
        },
    });
    defer rt.deinit();
    const entry = (rt.registry().byName(apply_patch_def.name) orelse return error.TestUnexpectedResult).*;
    try std.testing.expectEqualStrings(apply_patch_def.description, entry.spec.desc);
    try std.testing.expectEqualStrings(apply_patch_def.parameters, entry.spec.schema_json.?);
    // `src/prompt.ts:6`.
    try std.testing.expect(std.mem.startsWith(
        u8,
        entry.spec.desc,
        "Use the `apply_patch` tool to edit files.\nYour patch language is a stripped-down, file-oriented diff format designed to be easy to parse and safe to apply.",
    ));
    // `src/tool.ts:23-25`: one required string field, with the package's description.
    try std.testing.expectEqualStrings(
        "{\"type\":\"object\",\"required\":[\"input\"],\"properties\":{\"input\":{\"type\":\"string\",\"description\":\"The entire contents of the apply_patch command\"}}}",
        entry.spec.schema_json.?,
    );
    // `src/tool.ts:28-31`: the snippet and the two guidelines travel with it.
    try std.testing.expectEqualStrings("apply_patch", apply_patch_def.label);
    try std.testing.expectEqualStrings(
        "Apply Codex-style structured patch edits to files (Add/Delete/Update + Move + @@ hunks)",
        apply_patch_def.snippet,
    );
    try std.testing.expectEqual(@as(usize, 2), apply_patch_def.guidelines.len);
}

test "P22PI the gate's model set is the package's: ^gpt, ^o\\d, and the Codex api" {
    // `src/gate.ts:40-43` `DEFAULT_GPT_ID_PATTERNS = [/^gpt/i, /^o\d/i]`;
    // `:157-169` `isGptModel`: `api === "openai-codex-responses"` wins, then the
    // id patterns. This is the set `mode: "auto"` follows.
    const Case = struct { id: []const u8, api: []const u8, gpt: bool };
    const cases = [_]Case{
        .{ .id = "gpt-5.1", .api = "openai-responses", .gpt = true },
        .{ .id = "GPT-4o", .api = "openai-responses", .gpt = true },
        .{ .id = "gpt-4.1-mini", .api = "openai-completions", .gpt = true },
        .{ .id = "o1", .api = "openai-responses", .gpt = true },
        .{ .id = "o3-mini", .api = "openai-responses", .gpt = true },
        .{ .id = "o4-mini", .api = "openai-responses", .gpt = true },
        .{ .id = "O1-PRO", .api = "openai-responses", .gpt = true },
        // An OpenAI-compatible router keeps its own id, so it keeps edit/write.
        .{ .id = "claude-sonnet-4", .api = "anthropic-messages", .gpt = false },
        .{ .id = "gemini-2.5-pro", .api = "google-generative-ai", .gpt = false },
        .{ .id = "glm-4.6", .api = "openai-completions", .gpt = false },
        .{ .id = "qwen3-coder", .api = "openai-completions", .gpt = false },
        .{ .id = "grok-4", .api = "openai-completions", .gpt = false },
        .{ .id = "olmo-3", .api = "openai-completions", .gpt = false },
        // The Codex subscription api is unambiguously GPT territory.
        .{ .id = "codex-mini-latest", .api = "openai-codex-responses", .gpt = true },
        .{ .id = "", .api = "openai-codex-responses", .gpt = true },
        .{ .id = "", .api = "openai-responses", .gpt = false },
    };
    for (cases) |case| {
        var rt = builtin_tools.Runtime.init(.{
            .alloc = std.testing.allocator,
            .tool_mask = builtin_tools.mask_all,
            .tool_ceiling = builtin_tools.mask_all,
            .pi = .{
                .order = &.{ "read", "bash", "edit", "write", apply_patch_def.name },
                .apply_patch = true,
                .patch = .auto,
            },
        });
        defer rt.deinit();
        rt.selectModel(case.id, case.api);
        const published = rt.registry().byName(apply_patch_def.name) != null;
        try std.testing.expectEqual(case.gpt, published);
    }
}

test "CA1R registry: Pi mode dispatches edit and write for a GPT model too" {
    const alloc = std.testing.allocator;
    const noop = @import("../testutil/noop_sink.zig");
    var rt = builtin_tools.Runtime.init(.{ .alloc = alloc, .pi = .{ .order = &.{ "read", "bash", "edit", "write" } } });
    defer rt.deinit();
    rt.selectModel("gpt-5.1", "openai-responses");
    const edits = [_]tools.Call.EditArgs.Replacement{.{ .oldText = "a", .newText = "b" }};
    const calls = [_]tools.Call{
        .{ .id = "e", .kind = .edit, .args = .{ .edit = .{ .path = "pi-registry-test-absent-file.txt", .edits = &edits } }, .src = .model, .at_ms = 0 },
        .{ .id = "w", .kind = .write, .args = .{ .write = .{ .path = "pi-registry-test-absent-dir/x/..", .content = "" } }, .src = .model, .at_ms = 0 },
    };
    for (calls) |call| {
        if (rt.dispatch.run(call, noop.sink())) |result| {
            rt.deinitResult(result);
        } else |err| {
            // Any failure of the tool itself is fine; a disabled tool is the bug.
            try std.testing.expect(err != error.ToolDisabled);
        }
    }
}
