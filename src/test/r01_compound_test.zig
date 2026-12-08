//! R01: a Pi-profile run of the `compound-engineering-pi` 0.2.4 package.
//!
//! The package is resources only: the Pi profile inventory records it with
//! `"extensions": []`, so Pi loads its selected skills and prompts and activates
//! no extension. This test builds that shape in a temporary profile, with every
//! byte fake, and checks the end-to-end path a bare `pz` takes: the profile's
//! package filters select the package's own skills and prompts, the selected
//! files are discovered through the package's resource plan, and a reference
//! inside a skill body resolves relative to the skill's own directory.
const std = @import("std");
const iog = @import("iog");
const pi_profile = @import("../app/pi_profile.zig");
const plugin_enable = @import("../app/plugin_enable.zig");
const pi_mode = @import("../app/pi_mode.zig");
const resources = @import("../app/resources.zig");

const Allocator = std.mem.Allocator;

/// A profile file read from the temporary profile. Absent is null, like Pi's
/// `readFile` guard; the owner's directories are never consulted.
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

fn exists(alloc: Allocator, path: []const u8) bool {
    const file = iog.openFileAbsolute(path, .{}) catch return false;
    iog.close(file);
    _ = alloc;
    return true;
}

test "R01 compound-engineering-pi 0.2.4 selects its skills and prompts and keeps its extension inactive" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try iog.realpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(root);

    // the Pi profile inventory: `npm:compound-engineering-pi`, 0.2.4, with
    // `extensions: []`. The package itself declares where its resources live.
    const manifest_relative = "npm/node_modules/compound-engineering-pi/package.json";
    const skill_relative = "npm/node_modules/compound-engineering-pi/skills/writing-guide/SKILL.md";
    const reference_relative = "npm/node_modules/compound-engineering-pi/skills/writing-guide/references/checklist.md";
    const prompt_relative = "npm/node_modules/compound-engineering-pi/prompts/review.md";
    const extension_relative = "npm/node_modules/compound-engineering-pi/src/index.ts";
    try iog.makePath(tmp.dir, "npm/node_modules/compound-engineering-pi/skills/writing-guide/references");
    try iog.makePath(tmp.dir, "npm/node_modules/compound-engineering-pi/prompts");
    try iog.makePath(tmp.dir, "npm/node_modules/compound-engineering-pi/src");
    try tmp.dir.writeFile(iog.get(), .{ .sub_path = manifest_relative, .data =
    \\{"name":"compound-engineering-pi","version":"0.2.4","pi":{"skills":["skills"],"prompts":["prompts"],"extensions":["src/index.ts"]}}
    });
    try tmp.dir.writeFile(iog.get(), .{ .sub_path = skill_relative, .data =
    \\---
    \\name: writing-guide
    \\description: Fake compound-engineering writing skill
    \\---
    \\Read references/checklist.md before writing.
    \\
    });
    try tmp.dir.writeFile(iog.get(), .{ .sub_path = reference_relative, .data = "# fake checklist\n- one item\n" });
    try tmp.dir.writeFile(iog.get(), .{ .sub_path = prompt_relative, .data = "Review the change: $ARGUMENTS\n" });
    try tmp.dir.writeFile(iog.get(), .{ .sub_path = extension_relative, .data = "// fake extension source\n" });

    // The profile's own selection: the whole package, with its extension
    // excluded (`extensions: []`) and its skill and prompt selected by their
    // package-relative names.
    const settings =
        \\{"packages":[{"source":"npm:compound-engineering-pi@0.2.4","extensions":[],"skills":["skills/writing-guide"],"prompts":["prompts/review.md"]}]}
    ;
    var profile = try pi_profile.prepare(alloc, .{
        .profile_dir = root,
        .home_dir = root,
        .project_dir = root,
        .settings_json = settings,
    }, .{ .context = undefined, .readFn = readTemporary });
    defer profile.deinit();

    try std.testing.expectEqual(@as(usize, 1), profile.packages.len);
    const package = profile.packages[0];
    try std.testing.expectEqualStrings("compound-engineering-pi", package.name);
    try std.testing.expectEqualStrings("0.2.4", package.version);
    // `extensions: []` is an explicit empty filter, not an absent one: the
    // package contributes no extension resource at all.
    try std.testing.expectEqual(@as(usize, 0), package.filters.extensions.?.len);
    for (profile.resources) |resource| {
        if (!std.mem.eql(u8, resource.root, package.root)) continue;
        try std.testing.expect(resource.kind != .extensions);
    }

    // The extension stays inactive: nothing the package declares enables a
    // native plugin tool, and no extension file of the package is loaded.
    var resolved = try plugin_enable.resolve(alloc, &profile, plugin_enable.SysFs.fs(), .{});
    defer resolved.deinit();
    try std.testing.expect(!resolved.set.any());
    try std.testing.expect(!resolved.todo);
    try std.testing.expectEqual(@as(usize, 0), resolved.native_files.items.len);
    try std.testing.expectEqual(@as(usize, 0), resolved.activated.items.len);
    const extension_tools = try pi_mode.extensionTools(alloc, &resolved);
    defer alloc.free(extension_tools);
    try std.testing.expectEqual(@as(usize, 0), extension_tools.len);

    // The selected skill and prompt are discovered from the package's own
    // plan (`pi.skills` / `pi.prompts`), through the run's resource resolver.
    var found = try resources.discover(alloc, .{
        .cwd = root,
        .home = root,
        .raw_home = root,
        .selected_profile = true,
        .selected_resources = profile.resources,
        .profile = &profile,
        .project_trusted = false,
    });
    defer found.deinit(alloc);

    try std.testing.expectEqual(@as(usize, 1), found.skills.len);
    const skill = found.skills[0];
    try std.testing.expectEqualStrings("writing-guide", skill.meta.name);
    const skill_path = try nativePath(alloc, root, skill_relative);
    defer alloc.free(skill_path);
    try std.testing.expectEqualStrings(skill_path, skill.path);
    // The body keeps the reference; the reference is a file beside the skill,
    // so the skill's own directory resolves it.
    try std.testing.expect(std.mem.indexOf(u8, skill.meta.body, "references/checklist.md") != null);
    const skill_dir = std.fs.path.dirname(skill.path) orelse return error.TestUnexpectedResult;
    const reference_path = try std.fs.path.join(alloc, &.{ skill_dir, "references", "checklist.md" });
    defer alloc.free(reference_path);
    try std.testing.expect(exists(alloc, reference_path));

    // The prompt template is the selected package prompt, and its placeholders
    // resolve against the command line.
    var review: ?usize = null;
    for (found.discovered, 0..) |template, index| {
        if (std.mem.eql(u8, template.name, "review")) review = index;
    }
    _ = review orelse return error.TestUnexpectedResult;
    const prompt_path = try nativePath(alloc, root, prompt_relative);
    defer alloc.free(prompt_path);
    var prompt_selected = false;
    for (profile.resources) |resource| {
        if (resource.kind == .prompts and samePath(resource.path, prompt_path)) prompt_selected = true;
    }
    try std.testing.expect(prompt_selected);
    const text = (try resources.expandResourceCommand(alloc, "/review the diff", &found)) orelse
        return error.TestUnexpectedResult;
    defer alloc.free(text);
    try std.testing.expectEqualStrings("Review the change: the diff\n", text);
}

/// `root` joined with a `/`-spelled relative path in the platform's separators:
/// discovery reports native paths (`\` on Windows).
fn nativePath(alloc: std.mem.Allocator, root: []const u8, relative: []const u8) ![]u8 {
    const rel = try alloc.dupe(u8, relative);
    defer alloc.free(rel);
    std.mem.replaceScalar(u8, rel, '/', std.fs.path.sep);
    return std.fs.path.join(alloc, &.{ root, rel });
}

/// Whether two paths name the same file text, whatever separator each uses: a
/// Windows profile may spell a package resource with `/` after its root.
fn samePath(a: []const u8, b: []const u8) bool {
    if (a.len != b.len) return false;
    for (a, b) |x, y| {
        const xs = x == '/' or x == '\\';
        const ys = y == '/' or y == '\\';
        if (xs != ys) return false;
        if (!xs and x != y) return false;
    }
    return true;
}
