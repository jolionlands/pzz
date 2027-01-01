//! The resource commands of a run: the prompt templates and the skills.
//!
//! A prompt template is a `/name` command; a skill is a `/skill:<name>`
//! command. Both are expanded into the text the model receives, the way pi
//! expands them.
//!
//! The templates come from the user prompt directory (`~/.pz/prompts`), the
//! project prompt directory (`.pz/prompts`), the `resources` block of the
//! settings and the paths named with `--prompt-template`. The skills come
//! from the skill directories and the paths named with `--skill`.
const std = @import("std");
const iog = @import("iog");
const prompt_template = @import("prompt_template.zig");
const core_skill = @import("../core/skill.zig");
const file_args = @import("file_args.zig");
const pi_profile = @import("pi_profile.zig");
/// Row P25: the owner's `pi-simplify` 0.2.3 `/simplify`, native.
const simplify_cmd = @import("simplify_cmd.zig");
/// Row P21: the owner's `pi-advisor-flow` 0.8.3 commands, native.
const advisor_cmd = @import("advisor.zig");

/// The slash commands the TUI answers itself.
///
/// The map lives here so that the resource commands know which names are
/// already taken: a prompt template must not shadow a built-in command.
pub const SlashCmd = enum { help, quit, exit, session, model, provider, tools, mcp, bg, upgrade, new, @"resume", tree, sessions, fork, clone, import, trust, llama, compact, undo, @"export", settings, hotkeys, voice, login, logout, clear, cost, copy, name, reload, share, bug, changelog, scoped_models, thinking, plan, plan_status, goal, private, worktree, worktree_create, worktree_destroy, worktree_list, subagents, run, subagent_cost, subagents_doctor, subagents_inspect_rpc, subagents_guide, subagents_refine, subagents_fleet, subagents_detach, subagents_stop, subagents_steer, prompt_workflow, workflows, subagents_models, subagents_profiles, subagents_load_profile, subagents_refresh_provider_models, subagents_generate_profiles, subagents_check_profile, subagents_watchdog, hub_activity_status, hub_refresh, preset, websearch, curator, google_account, search };

pub const slash_cmd_map = std.StaticStringMap(SlashCmd).initComptime(.{
    .{ "help", .help },
    .{ "quit", .quit },
    .{ "exit", .exit },
    .{ "session", .session },
    .{ "model", .model },
    .{ "provider", .provider },
    .{ "tools", .tools },
    .{ "mcp", .mcp },
    .{ "bg", .bg },
    .{ "upgrade", .upgrade },
    .{ "new", .new },
    .{ "resume", .@"resume" },
    .{ "tree", .tree },
    .{ "sessions", .sessions },
    .{ "fork", .fork },
    .{ "clone", .clone },
    .{ "import", .import },
    .{ "trust", .trust },
    .{ "llama", .llama },
    .{ "compact", .compact },
    .{ "undo", .undo },
    .{ "export", .@"export" },
    .{ "settings", .settings },
    .{ "hotkeys", .hotkeys },
    .{ "voice", .voice },
    .{ "login", .login },
    .{ "logout", .logout },
    .{ "clear", .clear },
    .{ "cost", .cost },
    .{ "copy", .copy },
    .{ "name", .name },
    .{ "reload", .reload },
    .{ "share", .share },
    .{ "bug", .bug },
    .{ "changelog", .changelog },
    .{ "scoped-models", .scoped_models },
    .{ "thinking", .thinking },
    // P18: the `/preset` command of the owner's `pi-spark` package. The
    // package registers it at `session_start` and only when the profile's
    // `spark.json` defines a preset (`src/features/presets/index.ts:16-24`).
    .{ "preset", .preset },
    .{ "plan", .plan },
    .{ "goal", .goal },
    .{ "private", .private },
    .{ "plan:status", .plan_status },
    // P27: the four commands of the owner's `pi-worktree` 1.3.3 package, by
    // the names the inventory captured. The runtime publishes them for a run
    // that would have loaded the package (`core/worktree.zig`).
    .{ "worktree", .worktree },
    .{ "worktree-create", .worktree_create },
    .{ "worktree-destroy", .worktree_destroy },
    .{ "worktree-list", .worktree_list },
    // P20 part B: the nineteen commands of the owner's `pi-subagents` 0.73.1
    // package. The runtime publishes them for a run that would have loaded the
    // package (`app/subagents_cmds.zig`, `plugin_enable.zig` `subagents`).
    .{ "subagents", .subagents },
    .{ "run", .run },
    .{ "subagent-cost", .subagent_cost },
    .{ "subagents-doctor", .subagents_doctor },
    .{ "subagents-inspect-rpc", .subagents_inspect_rpc },
    .{ "subagents-guide", .subagents_guide },
    .{ "subagents-refine", .subagents_refine },
    .{ "subagents-fleet", .subagents_fleet },
    .{ "subagents-detach", .subagents_detach },
    .{ "subagents-stop", .subagents_stop },
    .{ "subagents-steer", .subagents_steer },
    .{ "prompt-workflow", .prompt_workflow },
    .{ "workflows", .workflows },
    .{ "subagents-models", .subagents_models },
    .{ "subagents-profiles", .subagents_profiles },
    .{ "subagents-load-profile", .subagents_load_profile },
    .{ "subagents-refresh-provider-models", .subagents_refresh_provider_models },
    .{ "subagents-generate-profiles", .subagents_generate_profiles },
    .{ "subagents-check-profile", .subagents_check_profile },
    .{ "subagents-watchdog", .subagents_watchdog },
    // P09: the two commands the owner's `provider-hub.ts` registers, by
    // the names the captured inventory records (row P09). The run publishes
    // them while the profile loads the extension.
    .{ "hub-activity-status", .hub_activity_status },
    .{ "hub-refresh", .hub_refresh },
    // P23 part B: the four commands of the owner's `pi-web-access` 0.33.0
    // package. The runtime publishes them for a run whose profile loads the
    // package (`app/web_access_cmds.zig`, `plugin_enable.zig` `web`).
    .{ "websearch", .websearch },
    .{ "curator", .curator },
    .{ "google-account", .google_account },
    .{ "search", .search },
});

/// The prompt templates and the skills of a run.
pub const ResourceCommands = struct {
    /// The templates the run found on its own: the user and the project
    /// prompt directories, and the paths of the settings.
    discovered: []prompt_template.Template = &.{},
    /// The problems the discovery met. Pi lists them under `[Prompt conflicts]`
    /// at startup and keeps the templates that did load.
    template_diagnostics: []prompt_template.Diagnostic = &.{},
    /// The templates the user named with `--prompt-template`. They belong to
    /// the run, so they are not freed here.
    named: []const prompt_template.Template = &.{},
    /// The skills of the run.
    skills: []core_skill.SkillInfo = &.{},
    /// `enableSkillCommands`: register the skills as `/skill:<name>` commands.
    skill_commands: bool = true,
    /// Pi keeps registration metadata but reads the skill file on every invocation.
    /// Native resources intentionally retain discovery-time body caching.
    reread_skills: bool = false,

    pub fn deinit(self: *ResourceCommands, alloc: std.mem.Allocator) void {
        prompt_template.freeTemplates(alloc, self.discovered);
        prompt_template.freeDiagnostics(alloc, self.template_diagnostics);
        core_skill.freeSkills(alloc, self.skills);
        self.* = undefined;
    }
};

/// What a run needs to find its resources.
pub const DiscoverOpts = struct {
    /// Explicit selection also isolates a profile with zero resources.
    selected_profile: bool = false,
    selected_resources: []const pi_profile.Resource = &.{},
    /// A prepared Pi profile uses exactly the prompt's resource resolver and YAML loader.
    /// selected_resources alone remains the ordinary/native resource adapter.
    profile: ?*const pi_profile.Profile = null,
    /// Defaults to the process cwd, as in runtime prompt preparation.
    cwd: ?[]const u8 = null,
    /// The home directory, for the user resource directories.
    home: ?[]const u8 = null,
    /// Raw process HOME for Pi personal skills (HOME || homedir()).
    /// Keep distinct from the OS home used by package/tool tilde resolution.
    raw_home: ?[]const u8 = null,
    /// The per-run project trust decision. A project that is not trusted
    /// contributes no resource of its own.
    project_trusted: ?bool = null,
    /// `--no-prompt-templates`.
    no_prompt_templates: bool = false,
    /// `--no-skills`.
    no_skills: bool = false,
    /// `--skill <path>` entries.
    skill_paths: []const []const u8 = &.{},
    /// The skill paths of the `resources` block of the settings. They are
    /// scanned together with the `--skill` entries.
    settings_skill_paths: []const []const u8 = &.{},
    /// The prompt template paths of the `resources` block of the settings.
    prompt_paths: []const []const u8 = &.{},
    /// The templates the user named with `--prompt-template`. They belong to
    /// the run, so they are not freed here.
    named_templates: []const prompt_template.Template = &.{},
    /// `enableSkillCommands`.
    enable_skill_commands: bool = true,
};

/// The prompt templates and the skills of this run.
pub fn discover(alloc: std.mem.Allocator, opts: DiscoverOpts) !ResourceCommands {
    var out = ResourceCommands{ .reread_skills = opts.profile != null };
    errdefer out.deinit(alloc);
    // Explicit selection replaces automatic user discovery even when the
    // profile is empty. Native configured paths and project trust stay explicit.
    const home = if (opts.selected_profile) null else opts.home;

    if (!opts.no_prompt_templates) {
        const profile_paths = try selectedPaths(alloc, opts.selected_resources, .prompts, opts.prompt_paths);
        defer alloc.free(profile_paths);
        const loaded = try prompt_template.discover(
            alloc,
            home,
            opts.project_trusted orelse false,
            profile_paths,
            // A Pi profile run follows Pi 1.4.0: a template file that does not
            // load is a warning. Native mode refuses it, as it always did.
            if (opts.profile != null) .warn else .fail,
        );
        // The templates and the diagnostics are one result: a broken template
        // is a warning the listing can print, never a failed run.
        out.discovered = loaded.templates;
        out.template_diagnostics = loaded.diagnostics;
        out.named = opts.named_templates;
    }

    if (opts.profile) |profile| {
        out.skills = try profileSkills(alloc, profile, opts);
    } else if (!opts.no_skills) {
        // Deferred package descriptors are provenance, not native discovery paths.
        // A caller must provide the prepared profile, never rescan those broad roots.
        for (opts.selected_resources) |resource| {
            if (resource.skill_package != null) return error.InvalidPreparation;
        }
        const profile_paths = try selectedPaths(alloc, opts.selected_resources, .skills, &.{});
        defer alloc.free(profile_paths);
        const profile_skills = try expandSkillPaths(alloc, profile_paths);
        defer freeSkillPaths(alloc, profile_skills);
        // The `--skill` entries and the skill paths of the settings are
        // scanned together.
        var skill_paths = opts.skill_paths;
        var merged: ?[][]const u8 = null;
        defer if (merged) |m| alloc.free(m);
        if (opts.settings_skill_paths.len > 0) {
            const all = try alloc.alloc([]const u8, opts.skill_paths.len + opts.settings_skill_paths.len);
            @memcpy(all[0..opts.settings_skill_paths.len], opts.settings_skill_paths);
            @memcpy(all[opts.settings_skill_paths.len..], opts.skill_paths);
            merged = all;
            skill_paths = all;
        }
        // A `--skill` entry may name a directory of skills: pi walks it and
        // loads every skill it holds, not only the first one.
        const expanded = try expandSkillPaths(alloc, skill_paths);
        defer freeSkillPaths(alloc, expanded);

        out.skills = try core_skill.discoverAndReadWith(alloc, home, .{
            .no_discovery = opts.no_skills,
            .extra_paths = expanded,
            .profile_paths = profile_skills,
            .project_trusted = opts.project_trusted orelse false,
        });
    }

    out.skill_commands = opts.enable_skill_commands;
    return out;
}

fn selectedPaths(alloc: std.mem.Allocator, selected: []const pi_profile.Resource, kind: pi_profile.Kind, extra: []const []const u8) ![][]const u8 {
    var paths: std.ArrayList([]const u8) = .empty;
    errdefer paths.deinit(alloc);
    // Prompt lookup keeps the first identity. Native configured paths must
    // therefore precede the selected baseline; skill paths have no extras.
    try paths.appendSlice(alloc, extra);
    for (selected) |resource| {
        if (resource.kind == kind) try paths.append(alloc, resource.path);
    }
    return paths.toOwnedSlice(alloc);
}

/// Both consumers resolve file ownership before final precedence/name collisions.
/// Do not reconstruct a second accumulator or reparse metadata with the native loader.
fn profileSkills(alloc: std.mem.Allocator, profile: *const pi_profile.Profile, opts: DiscoverOpts) ![]core_skill.SkillInfo {
    const mode = @import("pi_mode.zig");
    var scratch = std.heap.ArenaAllocator.init(alloc);
    defer scratch.deinit();
    const a = scratch.allocator();
    // Pi walks the supplied cwd's lexical ancestry, including a junction's
    // parent, rather than the ancestry of the junction target.
    const cwd = opts.cwd orelse try iog.cwdAlloc(a);
    const env: mode.EnvValues = .{ .home = opts.raw_home };
    const sources = try mode.skillSources(a, .{ .env = env.env() }, .{
        .cwd = cwd, .home = opts.home orelse profile.home_dir, .profile = profile,
        .trusted = opts.project_trusted orelse false, .no_skills = opts.no_skills,
        .no_context_files = true, .skill_paths = opts.skill_paths, .active_tools = &.{},
    });
    var loaded = try @import("../core/pi_skills.zig").load(a, sources);
    defer loaded.deinit();
    const out = try alloc.alloc(core_skill.SkillInfo, loaded.skills.len);
    for (out) |*slot| slot.* = .{
        .meta = .{ .name = "", .description = "", .body = "" },
        .dir_name = "", .path = "", .source = .global,
    };
    errdefer core_skill.freeSkills(alloc, out);
    for (loaded.skills, out) |skill, *slot| {
        slot.meta.name = try alloc.dupe(u8, skill.name);
        slot.meta.description = try alloc.dupe(u8, skill.description);
        slot.meta.body = try alloc.dupe(u8, skill.body);
        slot.meta.disable_model_invocation = skill.disable_model_invocation;
        slot.pi_origin = skill.origin;
        // Native tools use dir_name as their cache key. Pi has only the resolved name,
        // never an extra parent-directory alias that could shadow a different command.
        slot.dir_name = try alloc.dupe(u8, skill.name);
        slot.path = try alloc.dupe(u8, skill.file_path);
    }
    return out;
}

/// The template a `/name` command names.
///
/// Explicit CLI templates come first, then native discovery and the selected
/// baseline. A name the TUI
/// answers itself is never a template: a built-in command is never shadowed.
pub fn templateReserved(name: []const u8) bool {
    if (slash_cmd_map.get(name) != null) return true;
    // P25: a Pi-profile run that loads `pi-simplify` answers `/simplify`
    // itself, so a prompt template of that name does not shadow it, the way a
    // built-in command is never shadowed. Every other run keeps the template:
    // there, the package's command does not exist.
    if (simplify_cmd.isCommand(name) and simplify_cmd.enabled()) return true;
    // P21: the same rule for the five `pi-advisor-flow` commands.
    if (advisor_cmd.isCommand(name) and advisor_cmd.enabled()) return true;
    return false;
}

pub fn findTemplate(res: *const ResourceCommands, name: []const u8) ?*const prompt_template.Template {
    if (templateReserved(name)) return null;
    if (prompt_template.findByName(res.named, name)) |t| return t;
    if (prompt_template.findByName(res.discovered, name)) |t| return t;
    return null;
}

/// The text a resource command sends to the model.
///
/// A `/name` command is a prompt template; a `/skill:<name>` command is a
/// skill. Null when the line is not one of them, so the caller carries on
/// with the line as it is.
pub fn expandResourceCommand(
    alloc: std.mem.Allocator,
    line: []const u8,
    res: *const ResourceCommands,
) !?[]u8 {
    const result = try expandResourceCommandReported(alloc, line, res);
    // Callers without a diagnostic channel must see the failure, never silently use
    // stale text. The interactive path consumes both the diagnostic and original text.
    if (result.failure) |failure| {
        if (result.text) |text| alloc.free(text);
        return failure.cause;
    }
    return result.text;
}

pub const SkillExpansionError = struct {
    extension_path: []const u8,
    event: []const u8 = "skill_expansion",
    cause: anyerror,
};

pub const Expansion = struct {
    /// Owned. On failure this is the original command, so slash dispatch cannot eat it.
    text: ?[]u8 = null,
    /// Path is borrowed from the registration. Emit before sending text to the model.
    failure: ?SkillExpansionError = null,
};

pub fn writeExpansionError(out: *std.Io.Writer, failure: SkillExpansionError) !void {
    try out.print("Error ({s}, {s}): {s}\n", .{ failure.event, failure.extension_path, @errorName(failure.cause) });
}

/// Pi agent-session.js:993-1005: reread + stripFrontmatter, emit skill_expansion on
/// read/parse failure, then submit the original text. Only OutOfMemory propagates.
pub fn expandResourceCommandReported(
    alloc: std.mem.Allocator,
    line: []const u8,
    res: *const ResourceCommands,
) !Expansion {
    return expandResourceCommandLimited(alloc, line, res, std.math.maxInt(usize));
}

pub fn expandResourceCommandLimited(
    alloc: std.mem.Allocator,
    line: []const u8,
    res: *const ResourceCommands,
    max_prompt: usize,
) !Expansion {
    if (line.len == 0 or line[0] != '/') return .{};
    const body = std.mem.trim(u8, line[1..], " \t");
    if (body.len == 0) return .{};

    const sp = std.mem.indexOfAny(u8, body, " \t");
    const cmd = if (sp) |i| body[0..i] else body;
    const arg = if (sp) |i| std.mem.trim(u8, body[i + 1 ..], " \t") else "";

    // `/skill:<name>` is a skill. The switch that turns the skills into
    // commands is the `enableSkillCommands` key of the settings.
    if (std.mem.startsWith(u8, cmd, "skill:")) {
        const name = cmd["skill:".len..];
        if (name.len == 0 or !res.skill_commands) return .{};
        const skill = core_skill.findByName(res.skills, name) orelse return .{};
        if (!core_skill.userInvocable(skill.meta)) return .{};
        if (res.reread_skills) {
            const expanded = freshSkillCommandText(alloc, skill.*, arg) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                else => return .{
                    .text = try alloc.dupe(u8, line),
                    .failure = .{ .extension_path = skill.path, .cause = err },
                },
            };
            return .{ .text = expanded };
        }
        return .{ .text = try skillCommandText(alloc, skill.*, arg) };
    }

    // P25: the owner's `pi-simplify` 0.2.3 `/simplify`. It is not a resource
    // file: the command builds its prompt from the run's changed files
    // (`simplify_cmd.zig`, `src/simplify-command.ts:30-48`). When there is
    // nothing to review it declines, and the slash dispatcher reports the
    // package's own notice. A run that would not have loaded the package has no
    // such command, so the line goes on as a template or a prompt.
    if (simplify_cmd.isCommand(cmd) and simplify_cmd.enabled()) {
        if (try simplify_cmd.promptFor(alloc, .{}, arg)) |text| return .{ .text = text };
        return .{};
    }

    // P21: the owner's `pi-advisor-flow` 0.8.3 commands answer themselves. A
    // run that would not have loaded the package has none of them, so the line
    // goes on as a template or a prompt.
    if (advisor_cmd.isCommand(cmd) and advisor_cmd.enabled()) return .{};

    // `/name` is a prompt template.
    const t = findTemplate(res, cmd) orelse return .{};
    const args = try prompt_template.parseCommandArgs(alloc, arg);
    defer prompt_template.freeCommandArgs(alloc, args);
    return .{ .text = try prompt_template.renderLimited(alloc, t.body, args, max_prompt) };
}

fn freshSkillCommandText(alloc: std.mem.Allocator, skill: core_skill.SkillInfo, args_text: []const u8) ![]u8 {
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    const a = arena.allocator();
    const file = try iog.openFileAbsolute(skill.path, .{ .mode = .read_only });
    defer iog.close(file);
    // The shared Pi discovery bound also applies on reread; refusal is reported, not
    // a truncated invocation or a fallback to the cached body.
    const bytes = try iog.readFileAllocHandle(a, file, 4 * 1024 * 1024);
    const text = try @import("../core/pi_context.zig").decodeLossy(a, bytes);
    const parsed = try @import("../core/pi_yaml.zig").parse(a, text);
    var current = skill;
    current.meta.body = @import("../core/jstext.zig").trim(parsed.body);
    return skillCommandText(alloc, current, args_text);
}

/// The text a `/skill:<name>` command sends to the model.
///
/// The skill body is wrapped the way pi wraps it, so the model can tell which
/// skill it is reading, and the arguments of the command follow it.
pub fn skillCommandText(alloc: std.mem.Allocator, skill: core_skill.SkillInfo, args_text: []const u8) ![]u8 {
    const name = core_skill.nameOf(skill);
    const base = if (skill.path.len > 0) dirNameOf(skill.path) else skill.dir_name;
    const body = std.mem.trim(u8, skill.meta.body, " \t\r\n");

    var out: std.ArrayListUnmanaged(u8) = .empty;
    errdefer out.deinit(alloc);
    try out.print(alloc, "<skill name=\"{s}\" location=\"{s}\">\n", .{ name, skill.path });
    try out.print(alloc, "References are relative to {s}.\n\n", .{base});
    try out.appendSlice(alloc, body);
    try out.appendSlice(alloc, "\n</skill>");
    if (args_text.len > 0) {
        try out.appendSlice(alloc, "\n\n");
        try out.appendSlice(alloc, args_text);
    }
    return try out.toOwnedSlice(alloc);
}

/// The directory part of a path.
fn dirNameOf(path: []const u8) []const u8 {
    if (std.mem.lastIndexOfScalar(u8, path, '/')) |sep| return path[0..sep];
    if (std.mem.lastIndexOfScalar(u8, path, '\\')) |sep| return path[0..sep];
    return ".";
}

// -- tests ------------------------------------------------------------------

const testing = std.testing;

test "resources: a --skill directory is walked the way pi walks it" {
    const alloc = testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    // Two skills in one directory.
    try tmp.dir.createDirPath(iog.get(), "skills/one");
    try tmp.dir.writeFile(iog.get(), .{
        .sub_path = "skills/one/SKILL.md",
        .data = "---\nname: one\ndescription: One\n---\nThe body of one\n",
    });
    try tmp.dir.createDirPath(iog.get(), "skills/two");
    try tmp.dir.writeFile(iog.get(), .{
        .sub_path = "skills/two/SKILL.md",
        .data = "---\nname: two\ndescription: Two\n---\nThe body of two\n",
    });

    const base = try iog.realpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(base);
    const dir_path = try std.fmt.allocPrint(alloc, "{s}{c}skills", .{ base, std.fs.path.sep });
    defer alloc.free(dir_path);
    const skill_paths = [_][]const u8{dir_path};

    var cmds = try discover(alloc, .{
        .home = base,
        .project_trusted = false,
        .skill_paths = &skill_paths,
    });
    defer cmds.deinit(alloc);

    // pi loads every skill of the directory, not only the first one.
    try testing.expectEqual(@as(usize, 2), cmds.skills.len);
    try testing.expectEqualStrings("one", cmds.skills[0].meta.name);
    try testing.expectEqualStrings("two", cmds.skills[1].meta.name);
}

test "resources: a --skill file is still one skill" {
    const alloc = testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.createDirPath(iog.get(), "skills");
    try tmp.dir.writeFile(iog.get(), .{
        .sub_path = "skills/one.md",
        .data = "---\nname: one\ndescription: One\n---\nThe body of one\n",
    });

    const base = try iog.realpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(base);
    const file_path = try std.fmt.allocPrint(alloc, "{s}{c}skills{c}one.md", .{
        base,
        std.fs.path.sep,
        std.fs.path.sep,
    });
    defer alloc.free(file_path);
    const skill_paths = [_][]const u8{file_path};

    var cmds = try discover(alloc, .{
        .home = base,
        .project_trusted = false,
        .skill_paths = &skill_paths,
    });
    defer cmds.deinit(alloc);

    try testing.expectEqual(@as(usize, 1), cmds.skills.len);
    try testing.expectEqualStrings("one", cmds.skills[0].meta.name);
}

fn testSelectedResource(kind: pi_profile.Kind, path: []const u8) pi_profile.Resource {
    return .{ .kind = kind, .path = path, .root = path, .relative = "", .origin = .profile, .source_path = path, .source_id = path };
}

test "selected profile resources load skills prompts and retain native skill precedence" {
    const alloc = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try iog.makePath(tmp.dir, "selected/skills/one");
    try iog.makePath(tmp.dir, "selected/skills/same");
    try iog.makePath(tmp.dir, "selected/prompts");
    try iog.makePath(tmp.dir, ".pz/skills/same");
    try tmp.dir.writeFile(iog.get(), .{ .sub_path = "selected/skills/one/SKILL.md", .data = "---\nname: one\ndescription: Selected\n---\nSelected body\n" });
    try tmp.dir.writeFile(iog.get(), .{ .sub_path = "selected/skills/same/SKILL.md", .data = "---\nname: same\ndescription: Selected duplicate\n---\nProfile body\n" });
    try tmp.dir.writeFile(iog.get(), .{ .sub_path = ".pz/skills/same/SKILL.md", .data = "---\nname: same\ndescription: Native\n---\nNative body\n" });
    try tmp.dir.writeFile(iog.get(), .{ .sub_path = "selected/prompts/profile-prompt.md", .data = "Selected $1\n" });
    const root = try iog.realpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(root);
    const skills = try std.fs.path.join(alloc, &.{ root, "selected", "skills" });
    defer alloc.free(skills);
    const prompts = try std.fs.path.join(alloc, &.{ root, "selected", "prompts" });
    defer alloc.free(prompts);
    const native = try std.fs.path.join(alloc, &.{ root, ".pz", "skills", "same" });
    defer alloc.free(native);
    const selected = [_]pi_profile.Resource{ testSelectedResource(.skills, skills), testSelectedResource(.prompts, prompts) };
    var found = try discover(alloc, .{ .selected_profile = true, .home = root, .project_trusted = false, .selected_resources = &selected, .settings_skill_paths = &.{native} });
    defer found.deinit(alloc);
    try testing.expectEqual(@as(usize, 2), found.skills.len);
    const one = core_skill.findByName(found.skills, "one") orelse return error.TestUnexpectedResult;
    const same = core_skill.findByName(found.skills, "same") orelse return error.TestUnexpectedResult;
    const text = (try expandResourceCommand(alloc, "/profile-prompt value", &found)) orelse return error.TestUnexpectedResult;
    defer alloc.free(text);
    const summary = try std.fmt.allocPrint(alloc, "{s};{s};{s}", .{ std.mem.trim(u8, one.meta.body, "\r\n"), std.mem.trim(u8, same.meta.body, "\r\n"), std.mem.trim(u8, text, "\r\n") });
    defer alloc.free(summary);
    try (@import("ohsnap"){}).snap(@src(),
        \\[]u8
        \\  "Selected body;Native body;Selected value"
    ).expectEqual(summary);
}

/// The skill paths of the `--skill` entries: a directory is walked the way pi
/// walks it, and a file is one skill.
fn expandSkillPaths(alloc: std.mem.Allocator, paths: []const []const u8) ![][]const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    errdefer {
        for (out.items) |p| alloc.free(p);
        out.deinit(alloc);
    }
    for (paths) |path| {
        const found = try file_args.resourcePaths(alloc, path, "SKILL.md");
        defer alloc.free(found);
        var transferred: usize = 0;
        errdefer for (found[transferred..]) |f| alloc.free(f);
        for (found) |f| {
            try out.append(alloc, f);
            transferred += 1;
        }
    }
    return out.toOwnedSlice(alloc);
}

fn freeSkillPaths(alloc: std.mem.Allocator, paths: []const []const u8) void {
    for (paths) |p| alloc.free(p);
    alloc.free(paths);
}

fn skillPathAllocationCase(alloc: std.mem.Allocator, path: []const u8) !void {
    const paths = try expandSkillPaths(alloc, &.{path});
    defer freeSkillPaths(alloc, paths);
    try testing.expectEqual(@as(usize, 2), paths.len);
}

test "selected skill resource expansion releases every allocation failure" {
    const alloc = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try iog.makePath(tmp.dir, "skills/one");
    try iog.makePath(tmp.dir, "skills/two");
    try tmp.dir.writeFile(iog.get(), .{ .sub_path = "skills/one/SKILL.md", .data = "one" });
    try tmp.dir.writeFile(iog.get(), .{ .sub_path = "skills/two/SKILL.md", .data = "two" });
    const root = try iog.realpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(root);
    const path = try std.fs.path.join(alloc, &.{ root, "skills" });
    defer alloc.free(path);
    try testing.checkAllAllocationFailures(alloc, skillPathAllocationCase, .{path});
}

fn profileReviewSelectedSkillFault(comptime stage: @FieldType(@TypeOf(file_args.profile_review_fault.?), "stage")) !void {
    const alloc = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try iog.makePath(tmp.dir, "existing selected skills/child");
    try iog.writeFile(tmp.dir, "existing selected skills/child/SKILL.md", "---\nname: denied\ndescription: Denied\n---\nMust not disappear\n");
    const root = try iog.realpathAlloc(alloc, tmp.dir, "existing selected skills");
    defer alloc.free(root);
    const selected = [_]pi_profile.Resource{testSelectedResource(.skills, root)};
    file_args.profile_review_fault = .{ .path = root, .stage = stage };
    defer file_args.profile_review_fault = null;
    if (discover(alloc, .{ .selected_resources = &selected, .project_trusted = false, .no_prompt_templates = true })) |value| {
        var unexpected = value;
        unexpected.deinit(alloc);
        return error.TestUnexpectedResult;
    } else |err| try testing.expectEqual(error.AccessDenied, err);
}

test "PI_R1 F5 selected skill directory open failure propagates" {
    try profileReviewSelectedSkillFault(.open);
}

test "PI_R1 F5 selected skill marker stat failure propagates" {
    try profileReviewSelectedSkillFault(.stat);
}

test "PI_R1 F5 ordinary missing selected skill remains empty" {
    const alloc = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try iog.realpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(root);
    const missing = try std.fs.path.join(alloc, &.{ root, "absent skills" });
    defer alloc.free(missing);
    const selected = [_]pi_profile.Resource{testSelectedResource(.skills, missing)};
    var found = try discover(alloc, .{ .selected_resources = &selected, .project_trusted = false, .no_prompt_templates = true });
    defer found.deinit(alloc);
    try testing.expectEqual(@as(usize, 0), found.skills.len);
}

fn profileReviewPrecedenceCase(comptime kind: enum { prompt, skill }) !void {
    const alloc = testing.allocator;
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try iog.makePath(tmp.dir, ".git");
    var cwd = try @import("../core/tools/path_guard.zig").CwdGuard.enter(tmp.dir);
    defer cwd.deinit();
    const root = try iog.realpathAlloc(a, tmp.dir, ".");
    const labels = [_][]const u8{ "selected", "native-global", "native-project", "cli", "cli-duplicate" };
    var paths: [labels.len][]const u8 = undefined;
    for (labels, 0..) |label, i| {
        // Native skill replacement uses the directory identity, not frontmatter.
        const directory = if (kind == .prompt) label else try std.fs.path.join(a, &.{ label, "same" });
        try iog.makePath(tmp.dir, directory);
        const relative = try std.fs.path.join(a, &.{ directory, if (kind == .prompt) "same.md" else "SKILL.md" });
        const text = if (kind == .prompt)
            try std.fmt.allocPrint(a, "{s}\n", .{label})
        else
            try std.fmt.allocPrint(a, "---\nname: same\ndescription: Same identity\n---\n{s}\n", .{label});
        try iog.writeFile(tmp.dir, relative, text);
        paths[i] = try std.fs.path.join(a, &.{ root, if (kind == .prompt) relative else directory });
    }
    const selected = [_]pi_profile.Resource{testSelectedResource(if (kind == .prompt) .prompts else .skills, paths[0])};
    var named_loaded: prompt_template.Loaded = if (kind == .prompt) try prompt_template.loadPaths(alloc, &.{ paths[3], paths[4] }, .warn) else .{};
    defer named_loaded.deinit(alloc);
    const named = named_loaded.templates;
    var summary: std.ArrayList(u8) = .empty;
    defer summary.deinit(alloc);
    for (0..4) |scope| {
        // Config's project list replaces the native global list. CLI paths remain separate.
        const settings: []const []const u8 = if (scope == 0) &[_][]const u8{} else if (scope == 1) &[_][]const u8{paths[1]} else &[_][]const u8{paths[2]};
        var found = try discover(alloc, .{
            .selected_resources = &selected,
            .project_trusted = scope >= 2,
            .no_skills = kind == .prompt,
            .no_prompt_templates = kind == .skill,
            .prompt_paths = if (kind == .prompt) settings else &.{},
            .settings_skill_paths = if (kind == .skill) settings else &.{},
            .skill_paths = if (kind == .skill and scope == 3) &.{ paths[3], paths[4] } else &.{},
            .named_templates = if (kind == .prompt and scope == 3) named else &.{},
        });
        defer found.deinit(alloc);
        const body = if (kind == .prompt)
            (findTemplate(&found, "same") orelse return error.TestUnexpectedResult).body
        else
            (core_skill.findByName(found.skills, "same") orelse return error.TestUnexpectedResult).meta.body;
        if (scope > 0) try summary.append(alloc, '|');
        try summary.appendSlice(alloc, std.mem.trim(u8, body, "\r\n"));
        if (kind == .skill) try testing.expectEqual(@as(usize, 1), found.skills.len);
    }
    if (kind == .prompt) {
        try (@import("ohsnap"){}).snap(@src(),
            \\[]u8
            \\  "selected|native-global|native-project|cli"
        ).expectEqual(summary.items);
    } else {
        try (@import("ohsnap"){}).snap(@src(),
            \\[]u8
            \\  "selected|native-global|native-project|cli-duplicate"
        ).expectEqual(summary.items);
    }
}

test "PI_R1 F7 prompt selected native project CLI precedence and duplicate decision" {
    try profileReviewPrecedenceCase(.prompt);
}

test "PI_R1 F7 skill selected native project CLI precedence and duplicate decision" {
    try profileReviewPrecedenceCase(.skill);
}

test "PI_R1 isolation selected empty resources suppress implicit home and preserve configured approved project" {
    const alloc = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    for ([_][]const u8{ "home/.pz/prompts", "home/.pz/skills/home-only", "home/.agents/skills/shared-only", "project/.git", "project/.pz/prompts", "project/.pz/skills/project-only", "configured" }) |path| try iog.makePath(tmp.dir, path);
    try iog.writeFile(tmp.dir, "home/.pz/prompts/home-only.md", "Implicit home\n");
    try iog.writeFile(tmp.dir, "home/.pz/skills/home-only/SKILL.md", "---\nname: home-only\ndescription: Implicit home\n---\nHome\n");
    try iog.writeFile(tmp.dir, "home/.agents/skills/shared-only/SKILL.md", "---\nname: shared-only\ndescription: Implicit shared home\n---\nShared\n");
    try iog.writeFile(tmp.dir, "project/.pz/prompts/project-only.md", "Approved project\n");
    try iog.writeFile(tmp.dir, "project/.pz/skills/project-only/SKILL.md", "---\nname: project-only\ndescription: Approved project\n---\nProject\n");
    try iog.writeFile(tmp.dir, "configured/configured.md", "Explicit native config\n");
    try iog.writeFile(tmp.dir, "configured/SKILL.md", "---\nname: configured\ndescription: Explicit native config\n---\nConfigured\n");
    const home = try iog.realpathAlloc(alloc, tmp.dir, "home");
    defer alloc.free(home);
    const configured = try iog.realpathAlloc(alloc, tmp.dir, "configured");
    defer alloc.free(configured);
    const prompt = try iog.realpathAlloc(alloc, tmp.dir, "configured/configured.md");
    defer alloc.free(prompt);
    var project = try tmp.dir.openDir(iog.get(), "project", .{});
    defer project.close(iog.get());
    var cwd = try @import("../core/tools/path_guard.zig").CwdGuard.enter(project);
    defer cwd.deinit();
    var empty = try discover(alloc, .{ .selected_profile = true, .home = home, .project_trusted = false });
    defer empty.deinit(alloc);
    var explicit = try discover(alloc, .{ .selected_profile = true, .home = home, .project_trusted = true, .prompt_paths = &.{prompt}, .settings_skill_paths = &.{configured} });
    defer explicit.deinit(alloc);
    const summary = try std.fmt.allocPrint(alloc, "{d}/{d}|{d}/{d}|{}/{}/{}/{}", .{ empty.discovered.len, empty.skills.len, explicit.discovered.len, explicit.skills.len, findTemplate(&explicit, "configured") != null, findTemplate(&explicit, "project-only") != null, core_skill.findByName(explicit.skills, "configured") != null, core_skill.findByName(explicit.skills, "project-only") != null });
    defer alloc.free(summary);
    try (@import("ohsnap"){}).snap(@src(),
        \\[]u8
        \\  "0/0|2/2|true/true/true/true"
    ).expectEqual(summary);
}

test "PI_R1 F7 package empty resource filters remain empty at consumption" {
    const alloc = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try iog.makePath(tmp.dir, "selected/npm/node_modules/empty-pkg");
    try iog.writeFile(tmp.dir, "selected/settings.json", "{\"packages\":[{\"source\":\"npm:empty-pkg\",\"extensions\":[],\"skills\":[],\"prompts\":[],\"themes\":[]}]}");
    try iog.writeFile(tmp.dir, "selected/npm/node_modules/empty-pkg/package.json", "{\"name\":\"empty-pkg\",\"version\":\"1.0.0\",\"pi\":{\"extensions\":[\"extension.ts\"],\"skills\":[\"skills\"],\"prompts\":[\"bad.md\"],\"themes\":[\"bad.json\"]}}");
    try iog.writeFile(tmp.dir, "selected/npm/node_modules/empty-pkg/bad.md", "\xff");
    try iog.writeFile(tmp.dir, "selected/npm/node_modules/empty-pkg/bad.json", "{invalid");
    const root = try iog.realpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(root);
    const selected = try std.fs.path.join(alloc, &.{ root, "selected" });
    defer alloc.free(selected);
    var profile = try @import("profile_startup.zig").load(alloc, tmp.dir, selected, root);
    defer profile.deinit();
    var found = try discover(alloc, .{ .selected_resources = profile.resources, .profile = &profile, .project_trusted = false });
    defer found.deinit(alloc);
    var package_resources: usize = 0;
    for (profile.resources) |resource| {
        if (resource.origin == .package_filter or resource.origin == .package_manifest) package_resources += 1;
    }
    const summary = try std.fmt.allocPrint(alloc, "{d}/{d}/{d}/{d}/{d}", .{ profile.packages.len, package_resources, found.discovered.len, found.skills.len, profile.packages[0].filters.themes.?.len });
    defer alloc.free(summary);
    try (@import("ohsnap"){}).snap(@src(),
        \\[]u8
        \\  "1/1/0/0/0"
    ).expectEqual(summary);
    // The one package resource is a deferred inventory plan, not an enabled root.
    try testing.expect(profile.resources[0].skill_package != null);
}
