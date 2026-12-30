//! CORE-A1 replay of the Pi 1.4.0 system prompt oracle (`tools/pi_prompt_oracle.mjs`).
//!
//! `pi_prompt_reference_140.json` holds the exact `buildSystemPromptState` output of the
//! unmodified 1.4.0 `dist/core/system-prompt.js`.
const std = @import("std");
const prompt = @import("pi_prompt.zig");

const Allocator = std.mem.Allocator;
const Value = std.json.Value;
const Object = std.json.ObjectMap;

const tools_reference = @embedFile("tools/pi_tools_reference.json");
fn str(obj: Object, key: []const u8) ?[]const u8 {
    const value = obj.get(key) orelse return null;
    return switch (value) {
        .string => |s| s,
        else => null,
    };
}

fn strings(a: Allocator, value: Value) ![]const []const u8 {
    const out = try a.alloc([]const u8, value.array.items.len);
    for (value.array.items, out) |item, *slot| slot.* = item.string;
    return out;
}

fn optionsFrom(a: Allocator, input: Object) !prompt.Options {
    var o: prompt.Options = .{ .cwd = str(input, "cwd").? };
    o.custom_prompt = str(input, "customPrompt");
    o.append_system_prompt = str(input, "appendSystemPrompt");
    if (input.get("selectedTools")) |value| o.selected_tools = try strings(a, value);
    if (input.get("toolSnippets")) |value| {
        var list: std.ArrayList(prompt.Snippet) = .empty;
        var it = value.object.iterator();
        while (it.next()) |entry| try list.append(a, .{ .name = entry.key_ptr.*, .text = entry.value_ptr.*.string });
        o.tool_snippets = try list.toOwnedSlice(a);
    }
    if (input.get("promptGuidelines")) |value| o.prompt_guidelines = try strings(a, value);
    if (input.get("contextFiles")) |value| {
        const files = try a.alloc(prompt.ContextFile, value.array.items.len);
        for (value.array.items, files) |item, *slot| slot.* = .{ .path = str(item.object, "path").?, .content = str(item.object, "content").? };
        o.context_files = files;
    }
    if (input.get("skills")) |value| {
        const skills = try a.alloc(prompt.Skill, value.array.items.len);
        for (value.array.items, skills) |item, *slot| {
            slot.* = .{
                .name = str(item.object, "name").?,
                .description = str(item.object, "description").?,
                .file_path = str(item.object, "filePath").?,
                .disable_model_invocation = if (item.object.get("disableModelInvocation")) |flag| flag.bool else false,
            };
        }
        o.skills = skills;
    }
    return o;
}

test "CA1P normalization: one-line snippets follow agent-session _normalizePromptSnippet" {
    const alloc = std.testing.allocator;
    const Row = struct { input: []const u8, want: ?[]const u8 };
    const rows = [_]Row{
        .{ .input = "  Manage the\n todo list\r\n  ", .want = "Manage the todo list" },
        .{ .input = "Read file contents", .want = "Read file contents" },
        .{ .input = "tab\tsep  and\r\n\r\nlines", .want = "tab sep and lines" },
        .{ .input = "a\u{00a0}b\u{2028}c\u{3000}d", .want = "a b c d" },
        .{ .input = "\u{feff}edge\u{feff}", .want = "edge" },
        .{ .input = "nel\u{0085}stays", .want = "nel\u{0085}stays" },
        .{ .input = "", .want = null },
        .{ .input = " \n\t\r ", .want = null },
    };
    for (rows) |row| {
        const got = try prompt.normalizeSnippet(alloc, row.input);
        defer if (got) |g| alloc.free(g);
        if (row.want) |want| {
            try std.testing.expect(got != null);
            try std.testing.expectEqualStrings(want, got.?);
        } else {
            try std.testing.expect(got == null);
        }
    }
}

test "CA1P normalization: guidelines are trimmed, non-empty and unique in first-seen order" {
    const alloc = std.testing.allocator;
    const got = try prompt.uniqueGuidelines(alloc, &.{ "  a ", "", "a", "b\n", " \t ", "a", "c" });
    defer alloc.free(got);
    try std.testing.expectEqual(@as(usize, 3), got.len);
    try std.testing.expectEqualStrings("a", got[0]);
    try std.testing.expectEqualStrings("b", got[1]);
    try std.testing.expectEqualStrings("c", got[2]);
}

/// The extension-style definitions of system_prompt_oracle.mjs.
const todo_write_guidelines = [_][]const u8{ "Use todo_write for multi-step work.", "  Use todo_write for multi-step work.  ", "", "Keep one item in progress." };
const web_fetch_guidelines = [_][]const u8{"Use read to examine files instead of cat or sed."};

fn oracleDefs(a: Allocator) ![]prompt.ToolDef {
    const parsed = try std.json.parseFromSliceLeaky(Value, a, tools_reference, .{});
    const rows = parsed.object.get("tools").?.array.items;
    var defs: std.ArrayList(prompt.ToolDef) = .empty;
    for (rows) |row| {
        const guidelines: ?[]const []const u8 = switch (row.object.get("promptGuidelines").?) {
            .array => |list| blk: {
                const out = try a.alloc([]const u8, list.items.len);
                for (list.items, out) |item, *slot| slot.* = item.string;
                break :blk out;
            },
            else => null,
        };
        try defs.append(a, .{ .name = str(row.object, "name").?, .prompt_snippet = str(row.object, "promptSnippet"), .prompt_guidelines = guidelines });
    }
    try defs.append(a, .{ .name = "todo_write", .prompt_snippet = "  Manage the\n todo list\r\n  ", .prompt_guidelines = &todo_write_guidelines });
    try defs.append(a, .{ .name = "web_fetch", .prompt_snippet = null, .prompt_guidelines = &web_fetch_guidelines });
    try defs.append(a, .{ .name = "silent" });
    return defs.toOwnedSlice(a);
}

test "CA1P assembly: active tools give the snippets and guidelines of agent-session _rebuildSystemPrompt" {
    const alloc = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    const a = arena.allocator();
    const defs = try oracleDefs(a);
    var assembled = try prompt.assemble(alloc, defs, &.{ "read", "bash", "todo_write", "web_fetch", "silent" });
    defer assembled.deinit();
    // Snippets: only tools with a non-empty normalized snippet.
    try std.testing.expectEqual(@as(usize, 3), assembled.tool_snippets.len);
    try std.testing.expectEqualStrings("todo_write", assembled.tool_snippets[2].name);
    try std.testing.expectEqualStrings("Manage the todo list", assembled.tool_snippets[2].text);
    // Guidelines: per tool, trimmed and unique; tools without any are absent.
    for (assembled.tool_guidelines) |entry| try std.testing.expect(!std.mem.eql(u8, entry.name, "silent"));
    var todo: ?prompt.ToolGuidelines = null;
    for (assembled.tool_guidelines) |entry| if (std.mem.eql(u8, entry.name, "todo_write")) {
        todo = entry;
    };
    try std.testing.expectEqual(@as(usize, 2), todo.?.guidelines.len);
    try std.testing.expectEqualStrings("Use todo_write for multi-step work.", todo.?.guidelines[0]);
    try std.testing.expectEqualStrings("Keep one item in progress.", todo.?.guidelines[1]);
    // The request text carries them: the rules section lists them once, in tool order.
    var state = try prompt.buildState(alloc, assembled.input(.{ .cwd = "/w" }));
    defer state.deinit();
    const rules = state.get("rules").?;
    try std.testing.expect(std.mem.indexOf(u8, rules, "- Use todo_write for multi-step work.\n- Keep one item in progress.") != null);
    try std.testing.expect(std.mem.indexOf(u8, state.get("tools").?, "- todo_write: Manage the todo list") != null);
    try std.testing.expect(std.mem.indexOf(u8, state.get("tools").?, "silent") == null);
}

test "CA1P assembly: tools the registry does not know are not selected" {
    const alloc = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    const defs = try oracleDefs(arena.allocator());
    var assembled = try prompt.assemble(alloc, defs, &.{ "read", "nope", "silent" });
    defer assembled.deinit();
    try std.testing.expectEqual(@as(usize, 2), assembled.selected_tools.len);
    try std.testing.expectEqualStrings("read", assembled.selected_tools[0]);
    try std.testing.expectEqualStrings("silent", assembled.selected_tools[1]);
    try std.testing.expectEqual(@as(usize, 1), assembled.tool_snippets.len);
    try std.testing.expectEqualStrings("Read file contents", assembled.tool_snippets[0].text);
    try std.testing.expect(assembled.tool_guidelines.len >= 1);
}

fn caseNamed(root: Object, name: []const u8) Object {
    for (root.get("cases").?.array.items) |case| {
        if (std.mem.eql(u8, str(case.object, "name").?, name)) return case.object;
    }
    unreachable;
}

test "CA1P semantics: empty custom and append text are absent, like JavaScript falsy strings" {
    const alloc = std.testing.allocator;
    var parsed = try std.json.parseFromSlice(Value, alloc, reference_140, .{});
    defer parsed.deinit();
    const root = parsed.value.object;
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    var in = try input14(arena.allocator(), caseNamed(root, "default_tools").get("input").?.object);
    in.base.custom_prompt = "";
    in.base.append_system_prompt = "";
    const got = try prompt.buildJoined(alloc, in);
    defer alloc.free(got);
    const plain = try prompt.buildJoined(alloc, try input14(arena.allocator(), caseNamed(root, "default_tools").get("input").?.object));
    defer alloc.free(plain);
    try std.testing.expectEqualStrings(plain, got);
}

/// A section whose text is pz's and not Pi's, whatever Pi printed there.
fn own(name: []const u8, pi_text: []const u8) bool {
    if (std.mem.eql(u8, name, "docs") or std.mem.eql(u8, name, "skills")) return true;
    return std.mem.eql(u8, name, "preamble") and std.mem.startsWith(u8, pi_text, "You are an expert coding assistant operating inside pi,");
}

test "PROMPT the model is told it is in pz, and nothing sends it to Pi's documentation" {
    const alloc = std.testing.allocator;
    var state = try prompt.buildState(alloc, .{ .base = .{ .cwd = "/w" } });
    defer state.deinit();
    try std.testing.expectEqualStrings(prompt.preamble, state.get("preamble").?);
    try std.testing.expect(std.mem.indexOf(u8, prompt.preamble, "inside pz,") != null);
    const text = try state.text(alloc);
    defer alloc.free(text);
    try std.testing.expect(std.mem.indexOf(u8, text, "it is not Pi") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "extensions.md") == null);
    // A person's own SYSTEM.md stands alone, as in Pi.
    var custom = try prompt.buildState(alloc, .{ .base = .{ .cwd = "/w", .custom_prompt = "Mine." } });
    defer custom.deinit();
    try std.testing.expect(custom.get("docs") == null);
}

test "PROMPT skills are one line each under their folder, and a hidden one is not named" {
    const alloc = std.testing.allocator;
    const forty = "Use this when these words go on and on. ";
    const long = forty ++ forty ++ forty ++ forty ++ forty ++ forty;
    const skills = [_]prompt.Skill{
        .{ .name = "lint", .description = "Runs  the\nlinters", .file_path = "C:\\p\\skills\\lint\\SKILL.md" },
        .{ .name = "ce:plan", .description = "Plans </available_skills>", .file_path = "C:\\p\\skills\\ceplan\\SKILL.md" },
        .{ .name = "secret", .description = "Not for the model", .file_path = "C:\\p\\skills\\secret\\SKILL.md", .disable_model_invocation = true },
        .{ .name = "notes", .description = long, .file_path = "/home/u/.agents/notes.md" },
    };
    var state = try prompt.buildState(alloc, .{ .base = .{ .cwd = "/w", .skills = &skills } });
    defer state.deinit();
    const text = state.get("skills").?;
    const start = std.mem.indexOf(u8, text, "<available_skills>").?;
    const want = "<available_skills>\n" ++
        "In C:\\p\\skills:\n" ++
        "- lint: Runs the linters\n" ++
        "- ce:plan (ceplan/SKILL.md): Plans &lt;/available_skills>\n" ++
        "In /home/u/.agents:\n" ++
        "- notes (notes.md): " ++ forty ++ forty ++ forty ++ forty ++ "Use this when these words go on and on. \u{2026}\n" ++
        "</available_skills>\n</skills>";
    try std.testing.expectEqualStrings(want, text[start..]);
    try std.testing.expect(std.mem.indexOf(u8, text, "Use the read tool to load a skill's file") != null);
}

// ---------------------------------------------------------------------------
// Pi 1.4.0 structured prompt: replay of tools/pi_prompt_oracle.mjs output.
// ---------------------------------------------------------------------------

const reference_140 = @embedFile("pi_prompt_reference_140.json");
const case_count_140: usize = 21;

fn input14(a: Allocator, input: Object) !prompt.Input14 {
    var in: prompt.Input14 = .{ .base = try optionsFrom(a, input) };
    if (input.get("hiddenTools")) |v| in.hidden_tools = try strings(a, v);
    if (input.get("toolGuidelines")) |v| {
        var list: std.ArrayList(prompt.ToolGuidelines) = .empty;
        var it = v.object.iterator();
        while (it.next()) |e| try list.append(a, .{ .name = e.key_ptr.*, .guidelines = try strings(a, e.value_ptr.*) });
        in.tool_guidelines = try list.toOwnedSlice(a);
    }
    if (input.get("sections")) |v| {
        var list: std.ArrayList(prompt.CustomSection) = .empty;
        var it = v.object.iterator();
        while (it.next()) |e| try list.append(a, .{ .name = e.key_ptr.*, .content = e.value_ptr.*.string });
        in.sections = try list.toOwnedSlice(a);
    }
    in.force_system_prompt = str(input, "forceSystemPrompt");
    return in;
}

test "CA1P140 replay: the sections pz takes from Pi 1.4.0 match its oracle byte for byte" {
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(reference_140, &digest, .{});
    const hex = std.fmt.bytesToHex(digest, .lower);
    try std.testing.expectEqualStrings("61a248ab5f44f056f298c212a73122cd37dc22516f2a35f529e0cb72840fa09d", &hex);
    const alloc = std.testing.allocator;
    var parsed = try std.json.parseFromSlice(Value, alloc, reference_140, .{});
    defer parsed.deinit();
    const cases = parsed.value.object.get("cases").?.array.items;
    try std.testing.expectEqual(case_count_140, cases.len);
    for (cases) |case| {
        errdefer std.debug.print("1.4.0 case: {s}\n", .{str(case.object, "name").?});
        var arena = std.heap.ArenaAllocator.init(alloc);
        defer arena.deinit();
        const in = try input14(arena.allocator(), case.object.get("input").?.object);
        var state = try prompt.buildState(alloc, in);
        defer state.deinit();
        const keys = case.object.get("keys").?.array.items;
        try std.testing.expectEqual(keys.len, state.sections.len);
        const want = case.object.get("sections").?.object;
        for (keys, state.sections) |key, got| {
            try std.testing.expectEqualStrings(key.string, got.name);
            const pi_text = want.get(key.string).?.string;
            if (!own(got.name, pi_text)) try std.testing.expectEqualStrings(pi_text, got.text);
        }
    }
}

test "CA1P140 replay: forced prompt is content only and invalid section names are refused" {
    const alloc = std.testing.allocator;
    var parsed = try std.json.parseFromSlice(Value, alloc, reference_140, .{});
    defer parsed.deinit();
    const root = parsed.value.object;
    const forced = root.get("forced").?.object;
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    var state = try prompt.buildState(alloc, try input14(arena.allocator(), forced.get("input").?.object));
    defer state.deinit();
    try std.testing.expectEqual(@as(usize, 0), state.sections.len);
    try std.testing.expectEqualStrings(forced.get("state").?.object.get("content").?.string, state.content);
    const text = try state.text(alloc);
    defer alloc.free(text);
    try std.testing.expectEqualStrings(str(forced, "text").?, text);
    const invalid = root.get("invalid").?.array.items;
    try std.testing.expectEqual(@as(usize, 6), invalid.len);
    for (invalid) |row| {
        const sections = [_]prompt.CustomSection{.{ .name = str(row.object, "name").?, .content = "x" }};
        try std.testing.expectError(error.InvalidSectionName, prompt.buildState(alloc, .{ .base = .{ .cwd = "/w" }, .sections = &sections }));
    }
}

// ---------------------------------------------------------------------------
// Pi 1.4.0 section diff (`system-prompt.js` diffSystemPromptSections).
// ---------------------------------------------------------------------------

const diff_reference_140 = @embedFile("pi_prompt_diff_140.json");

/// The state of a model that has no system message yet: it has no sections at all.
fn emptyState(alloc: Allocator) !prompt.State {
    var arena = std.heap.ArenaAllocator.init(alloc);
    errdefer arena.deinit();
    return .{ .arena = arena, .content = "", .sections = &.{} };
}

test "PI140-P11-section-diff: changed sections are named, unchanged ones are not, removals are marked" {
    const alloc = std.testing.allocator;
    const snippets = [_]prompt.Snippet{
        .{ .name = "read", .text = "Read file contents" },
        .{ .name = "bash", .text = "Execute bash commands (ls, grep, find, etc.)" },
        .{ .name = "grep", .text = "Search file contents" },
    };

    // What the model has: two tools and the project context.
    var previous = try prompt.buildState(alloc, .{ .base = .{
        .cwd = "/w",
        .selected_tools = &.{ "read", "bash" },
        .tool_snippets = &snippets,
        .context_files = &.{.{ .path = "/w/AGENTS.md", .content = "be nice" }},
    } });
    defer previous.deinit();

    // What it should have: a third tool, and no project context any more.
    var current = try prompt.buildState(alloc, .{ .base = .{
        .cwd = "/w",
        .selected_tools = &.{ "read", "bash", "grep" },
        .tool_snippets = &snippets,
    } });
    defer current.deinit();

    const patch = try prompt.diffSections(alloc, previous, current);
    defer alloc.free(patch);

    // The sections that changed are named, with the text the model should have.
    try std.testing.expectEqual(@as(usize, 3), patch.len);
    try std.testing.expectEqualStrings("tools", patch[0].name);
    try std.testing.expectEqualStrings(current.get("tools").?, patch[0].text.?);
    try std.testing.expectEqualStrings("rules", patch[1].name);
    try std.testing.expectEqualStrings(current.get("rules").?, patch[1].text.?);

    // The section that is gone is named as removed: it has no text.
    try std.testing.expectEqualStrings("project_context", patch[2].name);
    try std.testing.expect(patch[2].text == null);

    // The sections the two states agree on are not named at all.
    for (patch) |entry| {
        try std.testing.expect(!std.mem.eql(u8, entry.name, "preamble"));
        try std.testing.expect(!std.mem.eql(u8, entry.name, "docs"));
        try std.testing.expect(!std.mem.eql(u8, entry.name, "cwd"));
    }

    // Two states that agree need no patch at all.
    const same = try prompt.diffSections(alloc, current, current);
    defer alloc.free(same);
    try std.testing.expectEqual(@as(usize, 0), same.len);
}

test "PI140-P11-section-diff-oracle: the patch matches the 1.4.0 diffSystemPromptSections" {
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(diff_reference_140, &digest, .{});
    try std.testing.expectEqualStrings("28d22166e639bfd6df843d45fa058a6c6ef918477cf0b9832c9ba20f28655cd2", &std.fmt.bytesToHex(digest, .lower));
    const alloc = std.testing.allocator;
    var parsed = try std.json.parseFromSlice(Value, alloc, diff_reference_140, .{});
    defer parsed.deinit();
    const cases = parsed.value.object.get("cases").?.array.items;
    try std.testing.expectEqual(@as(usize, 10), cases.len);
    for (cases) |case| {
        errdefer std.debug.print("1.4.0 diff case: {s}\n", .{str(case.object, "name").?});
        var arena = std.heap.ArenaAllocator.init(alloc);
        defer arena.deinit();
        var previous = if (case.object.get("previous")) |value| switch (value) {
            .null => try emptyState(alloc),
            .object => |object| try prompt.buildState(alloc, try input14(arena.allocator(), object)),
            else => unreachable,
        } else unreachable;
        defer previous.deinit();
        var current = try prompt.buildState(alloc, try input14(arena.allocator(), case.object.get("current").?.object));
        defer current.deinit();

        const patch = try prompt.diffSections(alloc, previous, current);
        defer alloc.free(patch);

        const want = case.object.get("patch").?;
        const keys = case.object.get("keys").?.array.items;
        try std.testing.expectEqual(keys.len, patch.len);
        if (want == .null) {
            // Pi returns undefined when the two states agree: there is no patch.
            try std.testing.expectEqual(@as(usize, 0), patch.len);
            continue;
        }
        for (keys, patch) |key, entry| {
            try std.testing.expectEqualStrings(key.string, entry.name);
            switch (want.object.get(key.string).?) {
                .null => try std.testing.expect(entry.text == null),
                .string => |text| if (!own(entry.name, text)) try std.testing.expectEqualStrings(text, entry.text.?),
                else => unreachable,
            }
        }
    }
}

test "CA1P140 allocation: buildState frees everything on every failure point" {
    const alloc = std.testing.allocator;
    var parsed = try std.json.parseFromSlice(Value, alloc, reference_140, .{});
    defer parsed.deinit();
    const cases = parsed.value.object.get("cases").?.array.items;
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    const in = try input14(arena.allocator(), cases[cases.len - 1].object.get("input").?.object);
    var fail: usize = 0;
    while (fail < 400) : (fail += 1) {
        var failing = std.testing.FailingAllocator.init(alloc, .{ .fail_index = fail });
        if (prompt.buildJoined(failing.allocator(), in)) |text| {
            failing.allocator().free(text);
            break;
        } else |err| try std.testing.expectEqual(error.OutOfMemory, err);
    }
    try std.testing.expect(fail > 0 and fail < 400);
}
