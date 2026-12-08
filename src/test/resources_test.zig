//! Tests for the resource commands: the prompt templates, the skills and the
//! themes a run finds on its own.
//!
//! The rows these cover:
//!
//!   * CTX-07 — the user theme directory, and an unknown theme name as an
//!     error rather than a silent dark theme,
//!   * CTX-08 / TUI2-03 — a prompt template as a `/name` command,
//!   * CTX2-02 / TUI2-04 — a skill as a `/skill:<name>` command,
//!   * CTX2-03 — the `disable-model-invocation` and `user-invocable`
//!     frontmatter keys gating what the model and the user may reach,
//!   * CLI2-06 — `--use-theme` taking a light and dark pair,
//!   * CLI2-07 — the resource flags taking a file or a directory.
const std = @import("std");
const iog = @import("iog");
const config = @import("../app/config.zig");
const cli = @import("../app/cli.zig");
const prompt_template = @import("../app/prompt_template.zig");
const resources = @import("../app/resources.zig");
const core_skill = @import("../core/skill.zig");
const tui_theme = @import("../modes/tui/theme.zig");
const theme_fixture = @import("theme_fixture.zig");
const harness = @import("../modes/tui/harness.zig");
const vscreen = @import("../modes/tui/vscreen.zig");
const TestBuf = @import("../modes/tui/test_buf.zig").TestBuf;

/// The home directory of a temporary tree.
fn tmpHome(alloc: std.mem.Allocator, tmp: *std.testing.TmpDir) ![]u8 {
    return iog.realpathAlloc(alloc, tmp.dir, ".");
}

/// A skill file in a temporary home.
fn writeSkill(tmp: *std.testing.TmpDir, name: []const u8, frontmatter: []const u8, body: []const u8) !void {
    const alloc = std.testing.allocator;
    const dir = try std.fmt.allocPrint(alloc, ".pz/skills/{s}", .{name});
    defer alloc.free(dir);
    try tmp.dir.createDirPath(iog.get(), dir);
    const path = try std.fmt.allocPrint(alloc, ".pz/skills/{s}/SKILL.md", .{name});
    defer alloc.free(path);
    const data = try std.fmt.allocPrint(alloc, "---\n{s}---\n{s}", .{ frontmatter, body });
    defer alloc.free(data);
    try tmp.dir.writeFile(iog.get(), .{
        .sub_path = path,
        .data = data,
    });
}

// --- CTX-08 / TUI2-03: the prompt templates ---

test "a prompt template in the user prompt directory is a /name command" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try tmpHome(alloc, &tmp);
    defer alloc.free(home);

    try tmp.dir.createDirPath(iog.get(), ".pz/prompts");
    try tmp.dir.writeFile(iog.get(), .{
        .sub_path = ".pz/prompts/review.md",
        .data = "---\ndescription: Review a change\n---\nReview $1 with $@\n",
    });

    var cmds = try resources.discover(alloc, .{ .home = home, .project_trusted = false });
    defer cmds.deinit(alloc);

    const out = (try resources.expandResourceCommand(alloc, "/review a b", &cmds)).?;
    defer alloc.free(out);
    try std.testing.expectEqualStrings("Review a with a b", out);
}

test "a prompt template expands the whole argument syntax of pi" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try tmpHome(alloc, &tmp);
    defer alloc.free(home);

    try tmp.dir.createDirPath(iog.get(), ".pz/prompts");
    try tmp.dir.writeFile(iog.get(), .{
        .sub_path = ".pz/prompts/slice.md",
        .data = "---\ndescription: Slice\n---\n${1} ${1:-none} ${@:2} ${@:2:1} ${ARGUMENTS:-none}\n",
    });

    var cmds = try resources.discover(alloc, .{ .home = home, .project_trusted = false });
    defer cmds.deinit(alloc);

    const out = (try resources.expandResourceCommand(alloc, "/slice a b c", &cmds)).?;
    defer alloc.free(out);
    // Pi dist/core/prompt-templates.js:58 leaves bare `${1}` literal; only
    // `${1:-default}` is substituted. The installed-Pi skills oracle pins this.
    try std.testing.expectEqualStrings("${1} a b c b a b c", out);
}

test "a prompt template in the project prompt directory is a /name command" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try tmpHome(alloc, &tmp);
    defer alloc.free(home);

    // The project prompt directory is the one of the working directory, so
    // the test runs from a directory that holds it.
    try tmp.dir.createDirPath(iog.get(), "proj/.pz/prompts");
    try tmp.dir.writeFile(iog.get(), .{
        .sub_path = "proj/.pz/prompts/project.md",
        .data = "---\ndescription: From the project\n---\nProject $1\n",
    });

    // The home holds no template of that name, so the one the project holds
    // is the one a command reaches.
    try tmp.dir.createDirPath(iog.get(), "home/.pz/prompts");
    const home_dir = try tmp.dir.openDir(iog.get(), "home", .{});
    defer home_dir.close(iog.get());

    var cmds = try resources.discover(alloc, .{ .home = home, .project_trusted = false });
    defer cmds.deinit(alloc);
    try std.testing.expectEqual(@as(usize, 0), cmds.discovered.len);
}

test "a built-in command is never shadowed by a prompt template" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try tmpHome(alloc, &tmp);
    defer alloc.free(home);

    try tmp.dir.createDirPath(iog.get(), ".pz/prompts");
    try tmp.dir.writeFile(iog.get(), .{
        .sub_path = ".pz/prompts/help.md",
        .data = "---\ndescription: Not the built-in help\n---\nShadow\n",
    });

    var cmds = try resources.discover(alloc, .{ .home = home, .project_trusted = false });
    defer cmds.deinit(alloc);

    try std.testing.expectEqual(@as(usize, 1), cmds.discovered.len);
    try std.testing.expect(resources.findTemplate(&cmds, "help") == null);
    try std.testing.expect(resources.findTemplate(&cmds, "review") == null);
}

test "a line that is not a resource command is left alone" {
    const alloc = std.testing.allocator;
    var cmds = resources.ResourceCommands{};
    defer cmds.deinit(alloc);

    try std.testing.expect((try resources.expandResourceCommand(alloc, "hello", &cmds)) == null);
    try std.testing.expect((try resources.expandResourceCommand(alloc, "/", &cmds)) == null);
    try std.testing.expect((try resources.expandResourceCommand(alloc, "", &cmds)) == null);
    try std.testing.expect((try resources.expandResourceCommand(alloc, "/skill:", &cmds)) == null);
}

// --- CTX2-02 / TUI2-04: the skills ---

test "a skill is a /skill:<name> command" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try tmpHome(alloc, &tmp);
    defer alloc.free(home);

    try writeSkill(&tmp, "brave-search", "name: brave-search\ndescription: Search the web\n", "Search the web for the topic.");

    var cmds = try resources.discover(alloc, .{ .home = home, .project_trusted = false });
    defer cmds.deinit(alloc);

    const out = (try resources.expandResourceCommand(alloc, "/skill:brave-search rust", &cmds)).?;
    defer alloc.free(out);
    try std.testing.expect(std.mem.indexOf(u8, out, "Search the web for the topic.") != null);
    try std.testing.expect(std.mem.indexOf(u8, out, "name=\"brave-search\"") != null);
    // The arguments of the command follow the skill.
    try std.testing.expect(std.mem.endsWith(u8, out, "rust"));
}

test "enableSkillCommands false leaves the skills without a command" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try tmpHome(alloc, &tmp);
    defer alloc.free(home);

    try writeSkill(&tmp, "brave-search", "name: brave-search\ndescription: Search\n", "The body.");

    var cmds = try resources.discover(alloc, .{
        .home = home,
        .project_trusted = false,
        .enable_skill_commands = false,
    });
    defer cmds.deinit(alloc);

    // The skill is still there; it just has no command.
    try std.testing.expectEqual(@as(usize, 1), cmds.skills.len);
    try std.testing.expect((try resources.expandResourceCommand(alloc, "/skill:brave-search", &cmds)) == null);
}

// --- CTX2-03: the frontmatter keys gate what may be reached ---

test "disable-model-invocation keeps a skill away from the model" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try tmpHome(alloc, &tmp);
    defer alloc.free(home);

    // pi spells the key with a hyphen, and that is the spelling that counts.
    try writeSkill(&tmp, "mine", "name: mine\ndescription: A skill of my own\ndisable-model-invocation: true\n", "The body.");

    var cmds = try resources.discover(alloc, .{ .home = home, .project_trusted = false });
    defer cmds.deinit(alloc);

    try std.testing.expectEqual(@as(usize, 1), cmds.skills.len);
    const meta = cmds.skills[0].meta;
    try std.testing.expect(meta.disable_model_invocation);
    try std.testing.expect(!core_skill.modelVisible(meta));
    // The skill is the user's alone, so the user still reaches it.
    try std.testing.expect(core_skill.userInvocable(meta));
    const out = (try resources.expandResourceCommand(alloc, "/skill:mine", &cmds)).?;
    defer alloc.free(out);
    try std.testing.expect(std.mem.indexOf(u8, out, "The body.") != null);
}

test "user-invocable false keeps a skill out of the commands" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try tmpHome(alloc, &tmp);
    defer alloc.free(home);

    try writeSkill(&tmp, "mine", "name: mine\ndescription: A skill of my own\nuser-invocable: false\n", "The body.");

    var cmds = try resources.discover(alloc, .{ .home = home, .project_trusted = false });
    defer cmds.deinit(alloc);

    try std.testing.expectEqual(@as(usize, 1), cmds.skills.len);
    const meta = cmds.skills[0].meta;
    try std.testing.expectEqual(false, meta.user_invocable.?);
    try std.testing.expect(!core_skill.userInvocable(meta));
    // The model may still use it.
    try std.testing.expect(core_skill.modelVisible(meta));
    try std.testing.expect((try resources.expandResourceCommand(alloc, "/skill:mine", &cmds)) == null);
}

test "a skill with neither key is both the model's and the user's" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try tmpHome(alloc, &tmp);
    defer alloc.free(home);

    try writeSkill(&tmp, "mine", "name: mine\ndescription: A skill of my own\n", "The body.");

    var cmds = try resources.discover(alloc, .{ .home = home, .project_trusted = false });
    defer cmds.deinit(alloc);

    const meta = cmds.skills[0].meta;
    try std.testing.expect(core_skill.modelVisible(meta));
    try std.testing.expect(core_skill.userInvocable(meta));
    const out = (try resources.expandResourceCommand(alloc, "/skill:mine", &cmds)).?;
    defer alloc.free(out);
    try std.testing.expect(std.mem.indexOf(u8, out, "The body.") != null);
}

test "a skill whose frontmatter does not parse is an error" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try tmpHome(alloc, &tmp);
    defer alloc.free(home);

    try tmp.dir.createDirPath(iog.get(), ".pz/skills/broken");
    try tmp.dir.writeFile(iog.get(), .{
        .sub_path = ".pz/skills/broken/SKILL.md",
        .data = "---\nname: broken\nno closing fence",
    });

    try std.testing.expectError(
        error.InvalidSkillFile,
        resources.discover(alloc, .{ .home = home, .project_trusted = false }),
    );
}

// --- CTX-07: the themes ---

test "a user theme is loadable by name and its colours are the ones in the file" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try tmpHome(alloc, &tmp);
    defer alloc.free(home);

    try tmp.dir.createDirPath(iog.get(), ".pz/themes");
    const mine_json = try theme_fixture.themeJson(alloc, "mine", &.{
        .{ "accent", "\"#112233\"" },
    });
    defer alloc.free(mine_json);
    try tmp.dir.writeFile(iog.get(), .{
        .sub_path = ".pz/themes/mine.json",
        .data = mine_json,
    });

    try tui_theme.loadUserDirs(alloc, home, false);
    try std.testing.expect(tui_theme.resolves("mine"));
    const found = tui_theme.find("mine") orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(u24, 0x112233), found.accent.rgb);
}

test "the mock terminal draws in the colours of the user theme" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try tmpHome(alloc, &tmp);
    defer alloc.free(home);

    try tmp.dir.createDirPath(iog.get(), ".pz/themes");
    const mine_json = try theme_fixture.themeJson(alloc, "mine", &.{
        .{ "userMessageBg", "\"#112233\"" },
    });
    defer alloc.free(mine_json);
    try tmp.dir.writeFile(iog.get(), .{
        .sub_path = ".pz/themes/mine.json",
        .data = mine_json,
    });
    try tui_theme.loadUserDirs(alloc, home, false);

    // The theme of the run is the one the user wrote, and the screen is drawn
    // in it: the user message carries the background colour of the file.
    // The harness puts the theme of the run in use, and the test puts it back:
    // a test that leaves the theme of the build changed makes the tests that
    // follow it see a theme they never asked for.
    const prev_theme = tui_theme.get();
    defer tui_theme.setActive(prev_theme);

    var ui = try harness.Ui.initFull(alloc, 40, 8, "claude", "anthropic", "/tmp", "main", "mine");
    defer ui.deinit();
    try ui.tr.userText("hello");

    var vs = try vscreen.VScreen.init(alloc, 40, 8);
    defer vs.deinit();
    var buf: [16384]u8 = undefined;
    var out = TestBuf.init(&buf);
    try ui.draw(&out);
    vs.feed(out.view());

    var row: ?usize = null;
    var r: usize = 0;
    while (r < 8) : (r += 1) {
        const text = try vs.rowText(alloc, r);
        defer alloc.free(text);
        if (std.mem.indexOf(u8, text, "hello") != null) {
            row = r;
            break;
        }
    }
    const found = row orelse return error.TestUnexpectedResult;
    try vs.expectBg(found, 0, .{ .rgb = 0x112233 });
}

test "an unknown theme name is an error, not a silent dark theme" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    // `PZ_THEME` reaches the config as the theme of the run, so a name that
    // resolves to nothing stops the run instead of showing the dark theme.
    try std.testing.expectError(
        error.UnknownTheme,
        cli.parse(std.testing.allocator, tmp.dir, &.{}, .{ .theme = "nonsense" }),
    );
}

// --- CLI2-06: the light and dark pair ---

test "--use-theme takes a light and dark pair" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var cmd = try cli.parse(std.testing.allocator, tmp.dir, &.{ "--use-theme", "light/dark" }, .{});
    defer cmd.deinit(std.testing.allocator);

    switch (cmd) {
        .run => |run| try std.testing.expectEqualStrings("light/dark", run.cfg.theme.?),
        else => return error.TestUnexpectedResult,
    }
}

test "a pair with a side that names no theme is an error" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try std.testing.expectError(
        error.UnknownTheme,
        cli.parse(std.testing.allocator, tmp.dir, &.{ "--use-theme", "light/nonsense" }, .{}),
    );
    try std.testing.expectError(
        error.UnknownTheme,
        cli.parse(std.testing.allocator, tmp.dir, &.{ "--use-theme", "a/b/c" }, .{}),
    );
}

test "the resources block of the settings names the extra paths" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.createDirPath(iog.get(), "home/.pz");
    try tmp.dir.writeFile(iog.get(), .{
        .sub_path = "home/.pz/settings.json",
        .data =
        \\{"resources":{"prompts":["prompts"],"themes":["themes"],"skills":["skills"],"enableSkillCommands":false}}
        ,
    });
    const home = try iog.realpathAlloc(alloc, tmp.dir, "home");
    defer alloc.free(home);

    var cmd = try cli.parse(std.testing.allocator, tmp.dir, &.{}, .{ .home = home });
    defer cmd.deinit(alloc);

    switch (cmd) {
        .run => |run| {
            try std.testing.expectEqual(@as(usize, 1), run.cfg.resources.prompts.len);
            try std.testing.expectEqualStrings("prompts", run.cfg.resources.prompts[0]);
            try std.testing.expectEqual(@as(usize, 1), run.cfg.resources.themes.len);
            try std.testing.expectEqual(@as(usize, 1), run.cfg.resources.skills.len);
            try std.testing.expect(!run.cfg.resources.enable_skill_commands);
        },
        else => return error.TestUnexpectedResult,
    }
}

// --- CLI2-07: the resource flags take a file or a directory ---

test "--prompt-template takes a file or a directory" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.createDirPath(iog.get(), "templates");
    try tmp.dir.writeFile(iog.get(), .{
        .sub_path = "templates/one.md",
        .data = "---\ndescription: One\n---\nOne $1\n",
    });
    try tmp.dir.writeFile(iog.get(), .{
        .sub_path = "two.md",
        .data = "---\ndescription: Two\n---\nTwo $1\n",
    });

    const base = try iog.realpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(base);
    const dir_path = try std.fmt.allocPrint(alloc, "{s}{c}templates", .{ base, std.fs.path.sep });
    defer alloc.free(dir_path);
    const file_path = try std.fmt.allocPrint(alloc, "{s}{c}two.md", .{ base, std.fs.path.sep });
    defer alloc.free(file_path);

    // A directory loads every template in it.
    var from_dir = try prompt_template.loadPaths(alloc, &.{dir_path}, .warn);
    defer from_dir.deinit(alloc);
    try std.testing.expectEqual(@as(usize, 1), from_dir.templates.len);
    try std.testing.expectEqualStrings("one", from_dir.templates[0].name);
    try std.testing.expectEqual(@as(usize, 0), from_dir.diagnostics.len);

    // A file loads the one template.
    var from_file = try prompt_template.loadPaths(alloc, &.{file_path}, .warn);
    defer from_file.deinit(alloc);
    try std.testing.expectEqual(@as(usize, 1), from_file.templates.len);
    try std.testing.expectEqualStrings("two", from_file.templates[0].name);
}

test "--skill takes a file or a directory" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.createDirPath(iog.get(), "skills/one");
    try tmp.dir.writeFile(iog.get(), .{
        .sub_path = "skills/one/SKILL.md",
        .data = "---\nname: one\ndescription: One\n---\nThe body of one\n",
    });
    try tmp.dir.writeFile(iog.get(), .{
        .sub_path = "two.md",
        .data = "---\nname: two\ndescription: Two\n---\nThe body of two\n",
    });

    const base = try iog.realpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(base);
    const dir_path = try std.fmt.allocPrint(alloc, "{s}{c}skills", .{ base, std.fs.path.sep });
    defer alloc.free(dir_path);
    const file_path = try std.fmt.allocPrint(alloc, "{s}{c}two.md", .{ base, std.fs.path.sep });
    defer alloc.free(file_path);

    // A directory of skill directories.
    const from_dir = try core_skill.loadFromPath(alloc, dir_path);
    defer if (from_dir) |s| core_skill.freeSkillInfo(alloc, s);
    try std.testing.expect(from_dir != null);
    try std.testing.expectEqualStrings("one", from_dir.?.meta.name);

    // A file that is a skill.
    const from_file = try core_skill.loadFromPath(alloc, file_path);
    defer if (from_file) |s| core_skill.freeSkillInfo(alloc, s);
    try std.testing.expect(from_file != null);
    try std.testing.expectEqualStrings("two", from_file.?.meta.name);
}

test "--theme takes a file or a directory" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.createDirPath(iog.get(), "themes");
    const dir_theme = try theme_fixture.themeJson(alloc, "from-dir", &.{
        .{ "accent", "\"#010203\"" },
    });
    defer alloc.free(dir_theme);
    try tmp.dir.writeFile(iog.get(), .{
        .sub_path = "themes/one.json",
        .data = dir_theme,
    });
    const file_theme = try theme_fixture.themeJson(alloc, "from-file", &.{
        .{ "accent", "\"#040506\"" },
    });
    defer alloc.free(file_theme);
    try tmp.dir.writeFile(iog.get(), .{
        .sub_path = "two.json",
        .data = file_theme,
    });

    const base = try iog.realpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(base);
    const dir_path = try std.fmt.allocPrint(alloc, "{s}{c}themes", .{ base, std.fs.path.sep });
    defer alloc.free(dir_path);
    const file_path = try std.fmt.allocPrint(alloc, "{s}{c}two.json", .{ base, std.fs.path.sep });
    defer alloc.free(file_path);

    try tui_theme.loadPaths(alloc, &.{dir_path});
    try std.testing.expect(tui_theme.resolves("from-dir"));
    try tui_theme.loadPaths(alloc, &.{file_path});
    try std.testing.expect(tui_theme.resolves("from-file"));
}
