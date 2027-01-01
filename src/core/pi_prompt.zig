//! The system prompt of runs with a selected Pi profile: the structure, the
//! tools, the rules and the project context are those of Pi 1.4.0. Three
//! sections are pz's own, because Pi's would tell the model about things that
//! are not there: who it is (`preamble`), where pz is documented (`docs`), and
//! the list of skills, which is one line per skill.
//!
//! * `buildState`/`buildJoined`: `dist/core/system-prompt.js` `buildSystemPromptState`
//! * `diffSections`: `dist/core/system-prompt.js` `diffSystemPromptSections`
//! * `normalizeSnippet`, `uniqueGuidelines`, `assemble`: `dist/core/agent-session.js`
//!   `_normalizePromptSnippet`, `_normalizePromptGuidelines` and `_rebuildSystemPrompt`
//!
//! `pi_prompt_test.zig` replays the oracle cases of `pi_prompt_reference_140.json` byte for
//! byte in the sections that are Pi's, and the section diffs of `pi_prompt_diff_140.json`. The JavaScript string rules the
//! port depends on are kept explicit: a falsy (empty) custom or append prompt is absent,
//! `trim` and `\s` use the ECMAScript white space set (`jstext.space`), and project
//! instruction paths and contents are not escaped.
const std = @import("std");
const jstext = @import("jstext.zig");

const Allocator = std.mem.Allocator;

pub const Skill = struct {
    name: []const u8,
    description: []const u8,
    /// The native path of the SKILL.md.
    file_path: []const u8,
    disable_model_invocation: bool = false,
};

pub const ContextFile = struct { path: []const u8, content: []const u8 };

/// A tool's one-line prompt snippet. An empty text counts as absent, as `""` does in Pi.
pub const Snippet = struct { name: []const u8, text: []const u8 };

/// Pi's active tools when the caller names none.
pub const default_tools = [_][]const u8{ "read", "bash", "edit", "write" };

pub const Options = struct {
    /// Printed with every backslash turned into a slash, as Pi does.
    cwd: []const u8,
    /// `SYSTEM.md` or `--system-prompt`. Empty text is absent: the template is used.
    custom_prompt: ?[]const u8 = null,
    /// Appended after the template or the custom prompt. Empty text is absent.
    append_system_prompt: ?[]const u8 = null,
    /// Active tool names in order. Null means `default_tools`.
    selected_tools: ?[]const []const u8 = null,
    /// A tool is listed under "Available tools" only when it has a snippet here.
    tool_snippets: []const Snippet = &.{},
    prompt_guidelines: []const []const u8 = &.{},
    context_files: []const ContextFile = &.{},
    skills: []const Skill = &.{},
};

const skills_head =
    \\
    \\
    \\The following skills provide specialized instructions for specific tasks.
    \\
;

const skills_read_line = "Use the read tool to load a skill's file when the task matches its description.\n";
const skills_bash_line = "Use bash to load a skill's file when the task matches its description.\n";

const skills_indirect_line = "Load a skill's file when the task matches its description.\n";

const skills_rule =
    \\Each group below names a folder. The file of a skill is `<folder>/<name>/SKILL.md`, unless its line names another file in brackets.
    \\When a skill file references a relative path, resolve it against the skill directory (parent of SKILL.md / dirname of the path) and use that absolute path in tool commands.
    \\
    \\<available_skills>
;

/// Where a description in the list ends. The skill's own file has all of it.
const skill_text_cap = 200;

fn nonEmpty(text: ?[]const u8) ?[]const u8 {
    const value = text orelse return null;
    return if (value.len == 0) null else value;
}

fn contains(list: []const []const u8, name: []const u8) bool {
    for (list) |item| if (std.mem.eql(u8, item, name)) return true;
    return false;
}

fn snippetFor(snippets: []const Snippet, name: []const u8) ?[]const u8 {
    for (snippets) |snippet| {
        if (std.mem.eql(u8, snippet.name, name)) return if (snippet.text.len == 0) null else snippet.text;
    }
    return null;
}

/// `["read", "bash"].find((tool) => tools.includes(tool))`.
fn skillReader(tools: []const []const u8) ?[]const u8 {
    if (contains(tools, "read")) return "read";
    if (contains(tools, "bash")) return "bash";
    return null;
}

/// One line of text: runs of white space become one space, and `<` cannot open
/// or close a section of the prompt.
fn appendLine(alloc: Allocator, out: *std.ArrayList(u8), text: []const u8, cap: usize) Allocator.Error!void {
    const start = out.items.len;
    var it = std.mem.tokenizeAny(u8, text, " \t\r\n");
    while (it.next()) |word| {
        const used = out.items.len - start;
        if (used != 0 and used + 1 + word.len > cap) return out.appendSlice(alloc, " \u{2026}");
        if (used != 0) try out.append(alloc, ' ');
        for (word) |byte| {
            if (byte == '<') try out.appendSlice(alloc, "&lt;") else try out.append(alloc, byte);
        }
    }
}

/// `path` cut at its last separator, `/` or `\`: the folder and the rest.
fn cutPath(path: []const u8) struct { []const u8, []const u8 } {
    const at = std.mem.lastIndexOfAny(u8, path, "/\\") orelse return .{ "", path };
    return .{ path[0..at], path[at + 1 ..] };
}

/// The skills the model may load, one line each, under the folder they are in.
/// A new folder starts a new group, so the order of the list is the order of
/// precedence. Nothing when no skill is for the model.
fn appendSkills(alloc: Allocator, out: *std.ArrayList(u8), skills: []const Skill, reader: []const u8) Allocator.Error!void {
    var visible: usize = 0;
    for (skills) |skill| {
        if (!skill.disable_model_invocation) visible += 1;
    }
    if (visible == 0) return;
    try out.appendSlice(alloc, skills_head);
    // 1.4.0 skills.js: read / bash / indirect (a hidden reader names no tool).
    try out.appendSlice(alloc, if (std.mem.eql(u8, reader, "read")) skills_read_line else if (std.mem.eql(u8, reader, "indirect")) skills_indirect_line else skills_bash_line);
    try out.appendSlice(alloc, skills_rule);
    var group: ?[]const u8 = null;
    for (skills) |skill| {
        if (skill.disable_model_invocation) continue;
        const parent, const file = cutPath(skill.file_path);
        const above, const dir = cutPath(parent);
        const own = std.mem.eql(u8, file, "SKILL.md");
        const folder = if (own) above else parent;
        if (group == null or !std.mem.eql(u8, group.?, folder)) {
            try out.print(alloc, "\nIn {s}:", .{folder});
            group = folder;
        }
        try out.appendSlice(alloc, "\n- ");
        try appendLine(alloc, out, skill.name, skill_text_cap);
        if (!own) {
            try out.print(alloc, " ({s})", .{file});
        } else if (!std.mem.eql(u8, dir, skill.name)) try out.print(alloc, " ({s}/SKILL.md)", .{dir});
        try out.appendSlice(alloc, ": ");
        try appendLine(alloc, out, skill.description, skill_text_cap);
    }
    try out.appendSlice(alloc, "\n</available_skills>");
}

// ---------------------------------------------------------------------------
// Pi 1.4.0 structured prompt (`system-prompt.js` buildSystemPromptSections/State).
// `build` above stays the 0.85.1 flat text for existing callers; these are the 1.4.0 path.
// ---------------------------------------------------------------------------

/// One tool's `toolGuidelines` entry.
pub const ToolGuidelines = struct { name: []const u8, guidelines: []const []const u8 };

/// An extension-provided `sections` entry. Empty content is skipped, as in Pi.
pub const CustomSection = struct { name: []const u8, content: []const u8 };

/// Input of `buildSystemPromptState`; the fields not named here are `Options`'.
pub const Input14 = struct {
    base: Options,
    hidden_tools: []const []const u8 = &.{},
    tool_guidelines: []const ToolGuidelines = &.{},
    sections: []const CustomSection = &.{},
    /// `forceSystemPrompt !== undefined`: opaque content, no sections (empty is still forced).
    force_system_prompt: ?[]const u8 = null,
};

pub const Section = struct { name: []const u8, text: []const u8 };

pub const BuildError = error{InvalidSectionName} || Allocator.Error;

/// `{content, sections}` of a Pi 1.4.0 system message. `sections` is empty when forced.
pub const State = struct {
    arena: std.heap.ArenaAllocator,
    content: []const u8,
    sections: []const Section,

    pub fn deinit(self: *State) void {
        self.arena.deinit();
    }

    pub fn get(self: *const State, name: []const u8) ?[]const u8 {
        for (self.sections) |s| if (std.mem.eql(u8, s.name, name)) return s.text;
        return null;
    }

    /// `getSystemMessageText`: content then section values, empty parts dropped, `\n\n` joined.
    pub fn text(self: *const State, alloc: Allocator) Allocator.Error![]u8 {
        var out: std.ArrayList(u8) = .empty;
        errdefer out.deinit(alloc);
        var first = true;
        if (self.content.len > 0) {
            try out.appendSlice(alloc, self.content);
            first = false;
        }
        for (self.sections) |s| {
            if (s.text.len == 0) continue;
            if (!first) try out.appendSlice(alloc, "\n\n");
            try out.appendSlice(alloc, s.text);
            first = false;
        }
        return out.toOwnedSlice(alloc);
    }
};

/// `/^[a-z][a-z0-9_-]*$/`.
fn validSectionName(name: []const u8) bool {
    if (name.len == 0 or name[0] < 'a' or name[0] > 'z') return false;
    for (name[1..]) |c| {
        const ok = (c >= 'a' and c <= 'z') or (c >= '0' and c <= '9') or c == '_' or c == '-';
        if (!ok) return false;
    }
    return true;
}

fn addRule(a: Allocator, list: *std.ArrayList([]const u8), rule: []const u8) Allocator.Error!void {
    const trimmed = jstext.trim(rule);
    if (trimmed.len == 0 or contains(list.items, trimmed)) return;
    try list.append(a, trimmed);
}

/// `buildRules`: file-op rule, per-tool guidelines in declared order, prompt guidelines, then
/// the two fixed rules; trimmed, deduped, rendered `- rule`.
fn buildRules(a: Allocator, declared: []const []const u8, tool_guidelines: []const ToolGuidelines, prompt_guidelines: []const []const u8) Allocator.Error![]u8 {
    var rules: std.ArrayList([]const u8) = .empty;
    const has_bash = contains(declared, "bash");
    const has_ps = contains(declared, "powershell");
    if ((has_bash or has_ps) and !contains(declared, "grep") and !contains(declared, "find") and !contains(declared, "ls")) {
        if (has_bash and has_ps) {
            try addRule(a, &rules, "Use bash or PowerShell for file operations like listing, searching, and finding files");
        } else if (has_ps) {
            try addRule(a, &rules, "Use PowerShell for file operations like listing, searching, and finding files");
        } else {
            try addRule(a, &rules, "Use bash for file operations like ls, rg, find");
        }
    }
    for (declared) |name| {
        for (tool_guidelines) |entry| {
            if (!std.mem.eql(u8, entry.name, name)) continue;
            for (entry.guidelines) |rule| try addRule(a, &rules, rule);
            break;
        }
    }
    for (prompt_guidelines) |rule| try addRule(a, &rules, rule);
    try addRule(a, &rules, "Be concise in your responses");
    try addRule(a, &rules, "Show file paths clearly when working with files");
    var out: std.ArrayList(u8) = .empty;
    for (rules.items, 0..) |rule, i| {
        if (i > 0) try out.append(a, '\n');
        try out.appendSlice(a, "- ");
        try out.appendSlice(a, rule);
    }
    return out.items;
}

/// `renderProjectContext`: the header, then one unescaped `<project_instructions>` per file.
fn renderProjectContext(a: Allocator, files: []const ContextFile) Allocator.Error![]u8 {
    var out: std.ArrayList(u8) = .empty;
    try out.appendSlice(a, "Project-specific instructions and guidelines:");
    for (files) |file| {
        try out.appendSlice(a, "\n\n<project_instructions path=\"");
        try out.appendSlice(a, file.path);
        try out.appendSlice(a, "\">\n");
        try out.appendSlice(a, file.content);
        try out.appendSlice(a, "\n</project_instructions>");
    }
    return out.items;
}

/// Who the model works for. pz runs Pi profiles, but it is not Pi: a model that
/// believes it is offers what Pi's packages could do.
pub const preamble = "You are an expert coding assistant operating inside pz, a coding agent for the terminal. You help users by reading files, executing commands, editing code, and writing new files.";

/// Where pz is described. Pi's own documentation is not: it teaches extensions
/// and commands that pz does not run.
pub const docs_text =
    \\pz reads the profile, skills and sessions of Pi, but it is not Pi: Pi's documentation does not describe it, and Pi's extensions do not run in it.
    \\What you can do here is what your tools say. When the user asks about pz itself: `/help` lists its commands, and its documentation is at https://github.com/jolionlands/pzz (docs/tui.md, docs/settings.md, CHANGELOG.md).
;

const Pending = struct { name: []const u8, text: []const u8 };

fn putPending(a: Allocator, list: *std.ArrayList(Pending), name: []const u8, text: []const u8) Allocator.Error!void {
    // A JS object keeps the first insertion position and the last value.
    for (list.items) |*item| if (std.mem.eql(u8, item.name, name)) {
        item.text = text;
        return;
    };
    try list.append(a, .{ .name = name, .text = text });
}

/// `buildSystemPromptState`. `InvalidSectionName` is Pi's `Invalid system prompt section name`.
pub fn buildState(alloc: Allocator, in: Input14) BuildError!State {
    var arena = std.heap.ArenaAllocator.init(alloc);
    errdefer arena.deinit();
    const a = arena.allocator();
    if (in.force_system_prompt) |forced| {
        const content = try a.dupe(u8, forced);
        return .{ .arena = arena, .content = content, .sections = &.{} };
    }
    const o = in.base;
    for (in.sections) |s| {
        if (!validSectionName(s.name) or std.mem.eql(u8, s.name, "preamble")) return error.InvalidSectionName;
    }
    const selected: []const []const u8 = o.selected_tools orelse &default_tools;
    var declared_list: std.ArrayList([]const u8) = .empty;
    for (selected) |name| if (!contains(in.hidden_tools, name)) try declared_list.append(a, name);
    const declared = declared_list.items;

    var pending: std.ArrayList(Pending) = .empty;
    if (nonEmpty(o.custom_prompt)) |custom| {
        try putPending(a, &pending, "preamble", custom);
    } else {
        try putPending(a, &pending, "preamble", preamble);
        var tools: std.ArrayList(u8) = .empty;
        var listed: usize = 0;
        for (declared) |name| {
            const snippet = snippetFor(o.tool_snippets, name) orelse continue;
            if (listed > 0) try tools.append(a, '\n');
            try tools.appendSlice(a, "- ");
            try tools.appendSlice(a, name);
            try tools.appendSlice(a, ": ");
            try tools.appendSlice(a, snippet);
            listed += 1;
        }
        if (listed == 0) try tools.appendSlice(a, "(none)");
        try tools.appendSlice(a, "\n\nIn addition to the tools above, you may have access to other custom tools depending on the project.");
        try putPending(a, &pending, "tools", tools.items);
        try putPending(a, &pending, "rules", try buildRules(a, declared, in.tool_guidelines, o.prompt_guidelines));
        try putPending(a, &pending, "docs", docs_text);
    }
    if (nonEmpty(o.append_system_prompt)) |extra| try putPending(a, &pending, "addendum", extra);
    if (o.context_files.len > 0) try putPending(a, &pending, "project_context", try renderProjectContext(a, o.context_files));

    const reader: ?[]const u8 = skillReader(declared) orelse
        (if (contains(selected, "read") or contains(selected, "bash")) "indirect" else null);
    if (reader) |tool| {
        if (o.skills.len > 0) {
            var buf: std.ArrayList(u8) = .empty;
            try appendSkills(a, &buf, o.skills, tool);
            // `formatSkillsForPrompt(...).trim()`: drops the leading blank line; empty means omitted.
            const trimmed = jstext.trim(buf.items);
            if (trimmed.len > 0) try putPending(a, &pending, "skills", trimmed);
        }
    }
    const cwd = try a.dupe(u8, o.cwd);
    for (cwd) |*c| if (c.* == '\\') {
        c.* = '/';
    };
    try putPending(a, &pending, "cwd", cwd);
    for (in.sections) |s| if (s.content.len > 0) try putPending(a, &pending, s.name, s.content);

    const out = try a.alloc(Section, pending.items.len);
    for (pending.items, out) |item, *slot| {
        if (std.mem.eql(u8, item.name, "preamble")) {
            slot.* = .{ .name = item.name, .text = item.text };
        } else {
            slot.* = .{ .name = item.name, .text = try std.fmt.allocPrint(a, "<{s}>\n{s}\n</{s}>", .{ item.name, item.text, item.name }) };
        }
    }
    return .{ .arena = arena, .content = "", .sections = out };
}

/// One entry of a section patch: `text` is null when the section was removed, as in Pi.
pub const SectionPatch = struct {
    name: []const u8,
    text: ?[]const u8,
};

/// `diffSystemPromptSections`: the patch that turns the sections the model has (`previous`)
/// into the sections it should have (`current`).
///
/// A section of `current` whose text differs from the one `previous` has - or that
/// `previous` does not have at all - is named with its new text; a section of `previous`
/// that `current` no longer has is named without a text, which is Pi's `null`. The
/// sections the two states agree on are not named. The patch is empty when nothing
/// changed: Pi returns `undefined` there.
///
/// The names and texts borrow from the two states; only the returned slice is owned by the
/// caller.
pub fn diffSections(alloc: Allocator, previous: State, current: State) Allocator.Error![]SectionPatch {
    var out: std.ArrayList(SectionPatch) = .empty;
    errdefer out.deinit(alloc);
    // The changed and the new sections first, in the order of `current`.
    for (current.sections) |section| {
        if (previous.get(section.name)) |old| {
            if (std.mem.eql(u8, old, section.text)) continue;
        }
        try out.append(alloc, .{ .name = section.name, .text = section.text });
    }
    // Then the sections that are gone, in the order of `previous`.
    for (previous.sections) |section| {
        if (current.get(section.name) == null) {
            try out.append(alloc, .{ .name = section.name, .text = null });
        }
    }
    return out.toOwnedSlice(alloc);
}

/// `buildSystemPrompt`: the joined text of `buildState`. Owned by the caller.
pub fn buildJoined(alloc: Allocator, in: Input14) BuildError![]u8 {
    var state = try buildState(alloc, in);
    defer state.deinit();
    return state.text(alloc);
}

/// `_normalizePromptSnippet`: one line, runs of white space collapsed to one space,
/// trimmed; null when nothing is left.
pub fn normalizeSnippet(alloc: Allocator, text: []const u8) Allocator.Error!?[]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(alloc);
    var pending_space = false;
    var at: usize = 0;
    while (at < text.len) {
        const width = scalarWidth(text[at..]);
        // An invalid byte is one unit of non-space, as Node's U+FFFD is.
        const space = if (width == 1) text[at] < 0x80 and jstext.space(text[at]) else isSpaceScalar(text[at..][0..width]);
        if (space) {
            pending_space = true;
        } else {
            if (pending_space and out.items.len > 0) try out.append(alloc, ' ');
            pending_space = false;
            try out.appendSlice(alloc, text[at..][0..width]);
        }
        at += width;
    }
    if (out.items.len == 0) {
        out.deinit(alloc);
        return null;
    }
    return try out.toOwnedSlice(alloc);
}

/// The byte width of the UTF-8 scalar at the start of `text`; 1 for an invalid byte.
fn scalarWidth(text: []const u8) usize {
    const width = std.unicode.utf8ByteSequenceLength(text[0]) catch return 1;
    if (width > text.len) return 1;
    _ = std.unicode.utf8Decode(text[0..width]) catch return 1;
    return width;
}

fn isSpaceScalar(bytes: []const u8) bool {
    const cp = std.unicode.utf8Decode(bytes) catch return false;
    return jstext.space(cp);
}

/// `_normalizePromptGuidelines`: trimmed, non-empty, unique in first-seen order. The
/// returned slices borrow from `list`; the outer slice is owned by the caller.
pub fn uniqueGuidelines(alloc: Allocator, list: []const []const u8) Allocator.Error![][]const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    errdefer out.deinit(alloc);
    for (list) |guideline| {
        const trimmed = jstext.trim(guideline);
        if (trimmed.len == 0 or contains(out.items, trimmed)) continue;
        try out.append(alloc, trimmed);
    }
    return out.toOwnedSlice(alloc);
}

/// One registered tool as `_rebuildSystemPrompt` sees it.
pub const ToolDef = struct {
    name: []const u8,
    prompt_snippet: ?[]const u8 = null,
    prompt_guidelines: ?[]const []const u8 = null,
};

/// The tool-dependent inputs of `buildSystemPromptState` for one active tool set.
pub const Assembled = struct {
    arena: std.heap.ArenaAllocator,
    selected_tools: []const []const u8,
    tool_snippets: []const Snippet,
    /// `_toolPromptGuidelines`: only tools with at least one normalized guideline.
    tool_guidelines: []const ToolGuidelines,

    pub fn deinit(self: *Assembled) void {
        self.arena.deinit();
    }

    /// `base` with the tool-dependent fields filled in.
    pub fn input(self: *const Assembled, base: Options) Input14 {
        var options = base;
        options.selected_tools = self.selected_tools;
        options.tool_snippets = self.tool_snippets;
        return .{ .base = options, .tool_guidelines = self.tool_guidelines };
    }
};

/// `_rebuildSystemPrompt` up to `buildSystemPrompt`: tools the registry does not know are
/// dropped; each remaining tool contributes its normalized snippet (when not empty) and its
/// own unique guidelines (`_toolPromptSnippets` / `_toolPromptGuidelines`).
pub fn assemble(alloc: Allocator, defs: []const ToolDef, active: []const []const u8) Allocator.Error!Assembled {
    var arena = std.heap.ArenaAllocator.init(alloc);
    errdefer arena.deinit();
    const a = arena.allocator();
    var selected: std.ArrayList([]const u8) = .empty;
    var snippets: std.ArrayList(Snippet) = .empty;
    var guidelines: std.ArrayList(ToolGuidelines) = .empty;
    for (active) |name| {
        const def = for (defs) |candidate| {
            if (std.mem.eql(u8, candidate.name, name)) break candidate;
        } else continue;
        const owned_name = try a.dupe(u8, name);
        try selected.append(a, owned_name);
        if (def.prompt_snippet) |raw| {
            if (try normalizeSnippet(a, raw)) |text| try snippets.append(a, .{ .name = owned_name, .text = text });
        }
        if (def.prompt_guidelines) |raw| {
            const unique = try uniqueGuidelines(a, raw);
            // Detach the text from the definitions, so a later registry refresh cannot dangle.
            for (unique) |*rule| rule.* = try a.dupe(u8, rule.*);
            if (unique.len > 0) try guidelines.append(a, .{ .name = owned_name, .guidelines = unique });
        }
    }
    const selected_slice = try selected.toOwnedSlice(a);
    const snippet_slice = try snippets.toOwnedSlice(a);
    const guideline_slice = try guidelines.toOwnedSlice(a);
    return .{
        .arena = arena,
        .selected_tools = selected_slice,
        .tool_snippets = snippet_slice,
        .tool_guidelines = guideline_slice,
    };
}
