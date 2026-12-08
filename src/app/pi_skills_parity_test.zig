//! A1F skill/settings follow-ups. Installed-Pi 0.85.1 oracle replay: a1fs-r4-oracle.
//! New Windows literal-runtime check pending; the lead verified the preceding revision.
const std = @import("std");
const builtin = @import("builtin");
const iog = @import("iog");
const profile_mod = @import("pi_profile.zig");
const mode = @import("pi_mode.zig");
const skills = @import("../core/pi_skills.zig");
const paths = @import("../core/pi_context.zig");
const OhSnap = @import("ohsnap");
const oh = OhSnap{};
const Allocator = std.mem.Allocator;

fn consumerNames(a: Allocator, opts: @import("resources.zig").DiscoverOpts) ![]u8 {
    var found = try @import("resources.zig").discover(a, opts);
    defer found.deinit(a);
    const names = try a.alloc([]const u8, found.skills.len);
    defer a.free(names);
    for (found.skills, names) |entry, *name| name.* = entry.meta.name;
    std.mem.sort([]const u8, names, {}, struct {
        fn less(_: void, lhs: []const u8, rhs: []const u8) bool {
            return std.mem.lessThan(u8, lhs, rhs);
        }
    }.less);
    return std.mem.join(a, ",", names);
}

test "resources-profile personal skills consume raw HOME distinct from OS home" {
    // Pi package-manager.js:78-79,1976,2017: HOME || homedir(), not package tilde home.
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try skill(&tmp, "home/.agents/skills/os/SKILL.md", "os-home", "OS home");
    try skill(&tmp, "raw/.agents/skills/env/SKILL.md", "raw-home", "Raw HOME");
    try iog.makePath(tmp.dir, "project");
    const root = try rootPath(a, &tmp);
    var p = try profile(a, root, "{}");
    defer p.deinit();
    const req = try request(a, root, &p);
    const raw = try paths.join(a, paths.native_flavor, root, "raw");
    for ([_]?[]const u8{ raw, "", null }) |home| {
        const actual = try consumerNames(a, .{
            .profile = &p, .selected_profile = true, .cwd = req.cwd,
            .home = req.home, .raw_home = home, .no_prompt_templates = true,
        });
        if (home != null and home.?.len != 0) {
            try oh.snap(@src(),
                \\[]u8
                \\  "raw-home"
            ).expectEqual(actual);
        } else {
            try oh.snap(@src(),
                \\[]u8
                \\  "os-home"
            ).expectEqual(actual);
        }
    }
}

fn personalConsumerAllocations(a: Allocator, opts: @import("resources.zig").DiscoverOpts) !void {
    const names = try consumerNames(a, opts);
    defer a.free(names);
    try std.testing.expectEqualStrings("raw-home", names);
}

test "resources-profile personal HOME consumer propagates every allocation failure" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try skill(&tmp, "raw/.agents/skills/env/SKILL.md", "raw-home", "Raw HOME");
    try iog.makePath(tmp.dir, "project");
    const root = try rootPath(a, &tmp);
    var p = try profile(a, root, "{}");
    defer p.deinit();
    const req = try request(a, root, &p);
    const opts: @import("resources.zig").DiscoverOpts = .{
        .profile = &p, .selected_profile = true, .cwd = req.cwd,
        .home = req.home, .raw_home = try paths.join(a, paths.native_flavor, root, "raw"),
        .no_prompt_templates = true,
    };
    var backing = std.testing.FailingAllocator.init(std.testing.allocator, .{ .resize_fail_index = 0 });
    try std.testing.checkAllAllocationFailures(backing.allocator(), personalConsumerAllocations, .{opts});
}

// Keep this fixture's reparse payload fully initialized: both wide names need
// terminating NULs, including when the backing stack memory is poisoned.
fn makeConsumerJunction(a: Allocator, dir: std.Io.Dir, name: []const u8, target: []const u8) !void {
    const w = std.os.windows;
    const Win = struct {
        extern "kernel32" fn CreateFileW([*:0]const u16, u32, u32, ?*anyopaque, u32, u32, ?w.HANDLE) callconv(.winapi) w.HANDLE;
        extern "kernel32" fn DeviceIoControl(w.HANDLE, u32, ?*const anyopaque, u32, ?*anyopaque, u32, ?*u32, ?*anyopaque) callconv(.winapi) i32;
    };
    try dir.createDirPath(iog.get(), name);
    const absolute = try iog.realpathAlloc(a, dir, name);
    defer a.free(absolute);
    const wide = try std.unicode.utf8ToUtf16LeAllocZ(a, absolute);
    defer a.free(wide);
    const handle = Win.CreateFileW(wide.ptr, 0x40000000, 7, null, 3, 0x02200000, null);
    if (handle == w.INVALID_HANDLE_VALUE) return error.JunctionCreateFailed;
    defer w.CloseHandle(handle);
    const substitute = try std.fmt.allocPrint(a, "\\??\\{s}", .{target});
    defer a.free(substitute);
    const sub = try std.unicode.utf8ToUtf16LeAlloc(a, substitute);
    defer a.free(sub);
    const print = try std.unicode.utf8ToUtf16LeAlloc(a, target);
    defer a.free(print);
    const path_bytes = (sub.len + 1 + print.len + 1) * 2;
    var buf: [4096]u8 = @splat(0);
    if (16 + path_bytes > buf.len) return error.JunctionCreateFailed;
    std.mem.writeInt(u32, buf[0..4], 0xa0000003, .little);
    std.mem.writeInt(u16, buf[4..6], @intCast(8 + path_bytes), .little);
    std.mem.writeInt(u16, buf[10..12], @intCast(sub.len * 2), .little);
    std.mem.writeInt(u16, buf[12..14], @intCast((sub.len + 1) * 2), .little);
    std.mem.writeInt(u16, buf[14..16], @intCast(print.len * 2), .little);
    @memcpy(buf[16..][0 .. sub.len * 2], std.mem.sliceAsBytes(sub));
    @memcpy(buf[16 + (sub.len + 1) * 2 ..][0 .. print.len * 2], std.mem.sliceAsBytes(print));
    var returned: u32 = 0;
    if (Win.DeviceIoControl(handle, 0x000900a4, &buf, @intCast(16 + path_bytes), null, 0, &returned, null) == 0)
        return error.JunctionCreateFailed;
}

test "resources-profile omitted cwd consumes lexical junction ancestry" {
    if (builtin.os.tag != .windows) return error.SkipZigTest;
    // Pi package-manager.js:274-302 walks resolve(cwd), never realpath(cwd).
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try skill(&tmp, "lexical/.agents/skills/lex/SKILL.md", "lexical", "Lexical ancestor");
    try skill(&tmp, "physical/.agents/skills/phys/SKILL.md", "physical", "Physical ancestor");
    try write(&tmp, "lexical/.git/HEAD", "ref: refs/heads/main\n");
    try write(&tmp, "physical/.git/HEAD", "ref: refs/heads/main\n");
    try iog.makePath(tmp.dir, "physical/child");
    const root = try rootPath(a, &tmp);
    // paths.join uses portable '/' separators. The junction helper writes
    // an NT substitute name (\\??\\...), whose separators must be backslashes.
    const physical = try a.dupe(u8, try paths.join(a, paths.native_flavor, root, "physical/child"));
    std.mem.replaceScalar(u8, physical, '/', '\\');
    try makeConsumerJunction(a, tmp.dir, "lexical/alias", physical);
    var p = try profile(a, root, "{}");
    defer p.deinit();
    const alias = try a.dupe(u8, try paths.join(a, paths.native_flavor, root, "lexical/alias"));
    std.mem.replaceScalar(u8, alias, '/', '\\');
    const alias_w = try std.unicode.utf8ToUtf16LeAllocZ(a, alias);
    const Win = struct {
        extern "kernel32" fn SetCurrentDirectoryW([*:0]const u16) callconv(.winapi) i32;
    };
    var guard = try @import("../core/tools/path_guard.zig").CwdGuard.enter(tmp.dir);
    defer guard.deinit();
    if (Win.SetCurrentDirectoryW(alias_w) == 0) return error.SetCurrentDirectoryFailed;
    const literal = try iog.cwdAlloc(a);
    try std.testing.expect(std.ascii.eqlIgnoreCase(alias, literal));
    // Explicit and omitted cwd must select the lexical ancestor, not the target's parent.
    for ([_]?[]const u8{ alias, null }) |cwd| {
        try oh.snap(@src(),
            \\[]u8
            \\  "lexical"
        ).expectEqual(try consumerNames(a, .{
            .profile = &p, .selected_profile = true, .cwd = cwd,
            .home = p.home_dir, .project_trusted = true, .no_prompt_templates = true,
        }));
    }
}

const manifest = "{\"name\":\"demo\",\"version\":\"1.0.0\",\"pi\":{\"skills\":[\"skills\"]}}";
const Reader = struct {
    fn read(_: *anyopaque, a: Allocator, path: []const u8, _: usize) profile_mod.ReadError!?[]u8 {
        if (std.mem.endsWith(u8, path, "/npm/node_modules/demo/package.json")) return try a.dupe(u8, manifest);
        return null;
    }
};

fn profile(a: Allocator, root: []const u8, json: []const u8) !profile_mod.Profile {
    return profileWithManifest(a, root, json, manifest);
}

fn profileWithManifest(a: Allocator, root: []const u8, json: []const u8, package_json: []const u8) !profile_mod.Profile {
    const PackageReader = struct {
        bytes: []const u8,
        fn read(context: *anyopaque, alloc: Allocator, path: []const u8, _: usize) profile_mod.ReadError!?[]u8 {
            const self: *const @This() = @ptrCast(@alignCast(context));
            if (std.mem.endsWith(u8, path, "/npm/node_modules/demo/package.json")) return try alloc.dupe(u8, self.bytes);
            return null;
        }
    };
    const profile_dir = try paths.join(a, paths.native_flavor, root, "profile");
    defer a.free(profile_dir);
    const home_dir = try paths.join(a, paths.native_flavor, root, "home");
    defer a.free(home_dir);
    const project_dir = try paths.join(a, paths.native_flavor, root, "project");
    defer a.free(project_dir);
    var reader: PackageReader = .{ .bytes = package_json };
    return profile_mod.prepare(a, .{
        .profile_dir = profile_dir,
        .home_dir = home_dir,
        .project_dir = project_dir,
        .settings_json = json,
    }, .{ .context = &reader, .readFn = PackageReader.read });
}

fn rootPath(a: Allocator, tmp: anytype) ![]const u8 {
    const raw = try iog.realpathAlloc(a, tmp.dir, ".");
    defer a.free(raw);
    return paths.stripVerbatimAlloc(a, raw);
}

fn write(tmp: anytype, rel: []const u8, text: []const u8) !void {
    if (std.fs.path.dirname(rel)) |parent| try iog.makePath(tmp.dir, parent);
    try tmp.dir.writeFile(iog.get(), .{ .sub_path = rel, .data = text });
}

fn skill(tmp: anytype, rel: []const u8, name: []const u8, description: []const u8) !void {
    const text = try std.fmt.allocPrint(std.testing.allocator, "---\nname: {s}\ndescription: {s}\n---\nBody.\n", .{ name, description });
    defer std.testing.allocator.free(text);
    try write(tmp, rel, text);
}

fn request(a: Allocator, root: []const u8, p: *const profile_mod.Profile) !mode.PromptRequest {
    return .{
        .cwd = try paths.join(a, paths.native_flavor, root, "project"),
        .home = try paths.join(a, paths.native_flavor, root, "home"),
        .profile = p,
        .trusted = false,
        .no_context_files = true,
        .no_skills = false,
        .active_tools = &.{"read"},
    };
}

fn environment() mode.PromptEnv {
    const Empty = struct {
        fn get(_: ?*const anyopaque, _: []const u8) ?[]const u8 {
            return null;
        }
    };
    return .{ .env = .{ .context = null, .get_fn = Empty.get } };
}

fn stable(a: Allocator, root: []const u8, text: []const u8) ![]u8 {
    const out = try a.dupe(u8, text);
    for (out) |*byte| if (byte.* == '\\') {
        byte.* = '/';
    };
    const normalized_root = try a.dupe(u8, root);
    for (normalized_root) |*byte| if (byte.* == '\\') {
        byte.* = '/';
    };
    return std.mem.replaceOwned(u8, a, out, normalized_root, "<ROOT>");
}

const skills_first = "{\"skills\":[\"extra\"],\"packages\":[\"npm:demo\"]}";
const packages_first = "{\"packages\":[\"npm:demo\"],\"skills\":[\"extra\"]}";

test "CA1F-skills preparation resolves packages before settings regardless of key order" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    for ([_][]const u8{ skills_first, packages_first }) |json| {
        var p = try profile(a, "/synthetic", json);
        defer p.deinit();
        var order: std.ArrayList(u8) = .empty;
        for (p.resources) |resource| {
            if (resource.kind != .skills) continue;
            try order.appendSlice(a, @tagName(resource.origin));
            try order.append(a, '\n');
        }
        // source-derived; oracle replay a1fs-review-oracle: package-manager.js:698-731 (insertion, not final rank).
        try oh.snap(@src(),
            \\[]u8
            \\  "package_manifest
            \\settings
            \\profile
            \\"
        ).expectEqual(try order.toOwnedSlice(a));
    }
}

test "CA1F-skills prompt collision follows Pi final precedence not JSON key order" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try skill(&tmp, "profile/extra/SKILL.md", "same", "Settings wins");
    try skill(&tmp, "profile/npm/node_modules/demo/skills/SKILL.md", "same", "Package loses");
    try iog.makePath(tmp.dir, "project");
    const root = try rootPath(a, &tmp);
    for ([_][]const u8{
        skills_first, packages_first,
        // Package ownership is decided before final sorting, even if a settings FILE
        // overlaps a package DIRECTORY and is listed before another local competitor.
        "{\"skills\":[\"npm/node_modules/demo/skills/SKILL.md\",\"extra/SKILL.md\"],\"packages\":[\"npm:demo\"]}",
    }) |json| {
        var p = try profile(a, root, json);
        defer p.deinit();
        var built = try mode.buildPrompt(a, environment(), try request(a, root, &p));
        defer built.deinit();
        const start = std.mem.indexOf(u8, built.text, "<available_skills>") orelse return error.TestUnexpectedResult;
        const end = std.mem.indexOf(u8, built.text[start..], "</available_skills>") orelse return error.TestUnexpectedResult;
        // source-derived; oracle replay a1fs-review-oracle: package-manager.js:46-66,2070-2084 sorts local before
        // packages; resource-loader.js:297-334 preserves it; skills.js:320-339 is first-name-wins.
        try oh.snap(@src(),
            \\[]u8
            \\  "<available_skills>
            \\  <skill>
            \\    <name>same</name>
            \\    <description>Settings wins</description>
            \\    <location><ROOT>/profile/extra/SKILL.md</location>
            \\  </skill>
            \\</available_skills>"
        ).expectEqual(try stable(a, root, built.text[start .. start + end + "</available_skills>".len]));
    }
}

fn loadedNames(a: Allocator, root: []const u8, entries: []const []const u8) ![]u8 {
    const json = try std.json.Stringify.valueAlloc(a, .{ .skills = entries }, .{});
    var p = try profile(a, root, json);
    defer p.deinit();
    const sources = try mode.skillSources(a, environment(), try request(a, root, &p));
    return sourceSummary(a, sources);
}

fn sourceSummary(a: Allocator, sources: []const skills.Source) ![]u8 {
    var loaded = try skills.load(a, sources);
    defer loaded.deinit();
    const names = try a.alloc([]const u8, loaded.skills.len);
    for (loaded.skills, names) |s, *dest| dest.* = s.name;
    std.mem.sort([]const u8, names, {}, struct {
        fn less(_: void, lhs: []const u8, rhs: []const u8) bool {
            return std.mem.lessThan(u8, lhs, rhs);
        }
    }.less);
    const joined = try std.mem.join(a, ",", names);
    return std.fmt.allocPrint(a, "{s};warnings={d}", .{ joined, loaded.warnings.len });
}

test "CA1F-skills exact minus removes discovered files and parent directories" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try skill(&tmp, "profile/skills/demo/SKILL.md", "demo", "Demo");
    try skill(&tmp, "profile/skills/nested/deep/SKILL.md", "deep", "Deep");
    try skill(&tmp, "home/.agents/skills/user/SKILL.md", "user", "User");
    const root = try rootPath(a, &tmp);
    const absolute_parent = try paths.join(a, paths.native_flavor, root, "profile/skills/demo");
    const absolute_file = try paths.join(a, paths.native_flavor, root, "profile/skills/demo/SKILL.md");
    const patterns = [_][]const u8{
        "-skills/demo", "-skills/demo/SKILL.md", "-./skills/demo", "-.\\skills/demo",
        try std.fmt.allocPrint(a, "-{s}", .{absolute_parent}),
        try std.fmt.allocPrint(a, "-{s}", .{absolute_file}),
    };
    for (patterns) |pattern| {
        // source-derived; oracle replay a1fs-review-oracle: package-manager.js:492-536,1984 (exact parent/file).
        try oh.snap(@src(),
            \\[]u8
            \\  "deep,user;warnings=0"
        ).expectEqual(try loadedNames(a, root, &.{pattern}));
    }
    // ~/.agents resources use ~/.agents, not the profile, as the relative-path base.
    // source-derived; oracle replay a1fs-review-oracle: package-manager.js:2021-2027.
    try oh.snap(@src(),
        \\[]u8
        \\  "deep,demo;warnings=0"
    ).expectEqual(try loadedNames(a, root, &.{"-skills/user"}));
}

test "CA1F-skills plus is not discovery and minus wins regardless of override order" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try skill(&tmp, "profile/skills/demo/SKILL.md", "demo", "Demo");
    try skill(&tmp, "profile/extra/SKILL.md", "extra", "Extra");
    const root = try rootPath(a, &tmp);
    // source-derived; oracle replay a1fs-review-oracle: package-manager.js:528-534,1926-1938.
    try oh.snap(@src(),
        \\[]u8
        \\  "demo;warnings=0"
    ).expectEqual(try loadedNames(a, root, &.{ "+skills/demo", "+extra", "+missing" }));
    for ([_][]const []const u8{
        &.{ "+skills/demo", "-skills/demo" }, &.{ "-skills/demo", "+skills/demo" },
    }) |entries| {
        try oh.snap(@src(),
            \\[]u8
            \\  ";warnings=0"
        ).expectEqual(try loadedNames(a, root, entries));
    }
    // The same rules apply to files collected from an explicit settings.skills directory.
    try oh.snap(@src(),
        \\[]u8
        \\  "demo;warnings=0"
    ).expectEqual(try loadedNames(a, root, &.{ "extra", "+extra", "-extra" }));
}

test "CA1F-skills exact overrides do not match basenames ancestors case or normalized dot segments" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try skill(&tmp, "profile/skills/demo/SKILL.md", "demo", "Demo");
    const root = try rootPath(a, &tmp);
    for ([_][]const u8{ "-demo", "-SKILL.md", "-skills", "-skills/demo/", "-skills/./demo", "-skills/DEMO", "-skills/demo/skill.md", "-././skills/demo", "-skills/de*", "-skills/[d]emo" }) |pattern| {
        // source-derived; oracle replay a1fs-review-oracle: package-manager.js:492-514 (no basename/folding/resolve).
        try oh.snap(@src(),
            \\[]u8
            \\  "demo;warnings=0"
        ).expectEqual(try loadedNames(a, root, &.{pattern}));
    }
}

test "CA1F-skills overrides handle explicit markdown and match loose files not their parent" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try skill(&tmp, "profile/skills/loose.md", "loose", "Loose");
    try skill(&tmp, "profile/extra/one.md", "one", "One");
    const root = try rootPath(a, &tmp);
    // source-derived; oracle replay a1fs-review-oracle: package-manager.js:499-513,2030-2038; only SKILL.md
    // has a parent-directory exact alias, while an explicit .md source is a loadable skill.
    try oh.snap(@src(),
        \\[]u8
        \\  "loose,one;warnings=0"
    ).expectEqual(try loadedNames(a, root, &.{ "extra/one.md", "-skills" }));
    try oh.snap(@src(),
        \\[]u8
        \\  "loose;warnings=0"
    ).expectEqual(try loadedNames(a, root, &.{ "extra/one.md", "-extra/one.md" }));
    try oh.snap(@src(),
        \\[]u8
        \\  "one;warnings=0"
    ).expectEqual(try loadedNames(a, root, &.{ "extra/one.md", "-skills/loose.md" }));
}

test "CA1F-skills disabled local file is not rediscovered under another base but CLI can load it" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try skill(&tmp, "home/.agents/skills/user/SKILL.md", "user", "User");
    const root = try rootPath(a, &tmp);
    const json = "{\"skills\":[\"../home/.agents/skills\",\"-../home/.agents/skills/user\"]}";
    var p = try profile(a, root, json);
    defer p.deinit();
    var req = try request(a, root, &p);
    // source-derived; oracle replay a1fs-review-oracle: package-manager.js:2057-2061 keeps the first file
    // state, including disabled, before auto discovery with a different relative base.
    try oh.snap(@src(),
        \\[]u8
        \\  ";warnings=0"
    ).expectEqual(try sourceSummary(a, try mode.skillSources(a, environment(), req)));
    req.skill_paths = &.{try paths.join(a, paths.native_flavor, root, "home/.agents/skills/user/SKILL.md")};
    // source-derived; oracle replay a1fs-review-oracle: resource-loader.js:330-334 merges explicit --skill
    // after enabled resources; an explicitly requested file can therefore still load.
    try oh.snap(@src(),
        \\[]u8
        \\  "user;warnings=0"
    ).expectEqual(try sourceSummary(a, try mode.skillSources(a, environment(), req)));
}

test "CA1F-skills global overrides do not disable package or trusted project skills" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try skill(&tmp, "profile/npm/node_modules/demo/skills/SKILL.md", "package", "Package");
    try skill(&tmp, "project/.pi/skills/local/SKILL.md", "local", "Local");
    try write(&tmp, "project/.git/HEAD", "ref: refs/heads/main\n");
    const root = try rootPath(a, &tmp);
    var p = try profile(a, root, "{\"skills\":[\"-npm/node_modules/demo/skills\",\"-../project/.pi/skills/local\"],\"packages\":[\"npm:demo\"]}");
    defer p.deinit();
    var req = try request(a, root, &p);
    req.trusted = true;
    // source-derived; oracle replay a1fs-review-oracle: package-manager.js:1984-2027 applies each scope's
    // own overrides; user settings patterns are not package/project overrides.
    try oh.snap(@src(),
        \\[]u8
        \\  "local,package;warnings=0"
    ).expectEqual(try sourceSummary(a, try mode.skillSources(a, environment(), req)));
}

test "CA1F-skills B1 disabled package ownership survives settings aliases but CLI can load it" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try skill(&tmp, "profile/npm/node_modules/demo/skills/SKILL.md", "package", "Package");
    const root = try rootPath(a, &tmp);
    for ([_][]const u8{
        "{\"packages\":[{\"source\":\"npm:demo\",\"skills\":[]}],\"skills\":[\"npm/node_modules/demo/skills/SKILL.md\"]}",
        "{\"skills\":[\"npm/node_modules/demo/skills\",\"+npm/node_modules/demo/skills\"],\"packages\":[{\"source\":\"npm:demo\",\"skills\":[]}]}",
    }) |json| {
        var p = try profile(a, root, json);
        defer p.deinit();
        var req = try request(a, root, &p);
        // source-derived; oracle replay a1fs-review-oracle: package-manager.js:1858-1863,2057-2061.
        // A disabled package owner is still first; later local aliases cannot enable it.
        try oh.snap(@src(),
            \\[]u8
            \\  ";warnings=0"
        ).expectEqual(try sourceSummary(a, try mode.skillSources(a, environment(), req)));
        var built = try mode.buildPrompt(a, environment(), req);
        defer built.deinit();
        try std.testing.expect(std.mem.indexOf(u8, built.text, "<available_skills>") == null);
        req.skill_paths = &.{try paths.join(a, paths.native_flavor, root, "profile/npm/node_modules/demo/skills/SKILL.md")};
        try oh.snap(@src(),
            \\[]u8
            \\  "package;warnings=0"
        ).expectEqual(try sourceSummary(a, try mode.skillSources(a, environment(), req)));
    }
}

test "CA1F-skills B1 partial package filters reserve unselected files before settings" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try skill(&tmp, "profile/npm/node_modules/demo/skills/keep/SKILL.md", "keep", "Keep");
    try skill(&tmp, "profile/npm/node_modules/demo/skills/drop/SKILL.md", "drop", "Drop");
    const root = try rootPath(a, &tmp);
    for ([_][]const u8{ "skills/keep/SKILL.md", "skills/keep" }) |selected| {
        const json = try std.json.Stringify.valueAlloc(a, .{
            .packages = &.{.{ .source = "npm:demo", .skills = &.{selected} }},
            .skills = &.{"npm/node_modules/demo/skills"},
        }, .{});
        var p = try profile(a, root, json);
        defer p.deinit();
        // source-derived; oracle replay a1fs-review-oracle: package-manager.js:1866-1869,2057-2061.
        try oh.snap(@src(),
            \\[]u8
            \\  "keep;warnings=0"
        ).expectEqual(try sourceSummary(a, try mode.skillSources(a, environment(), try request(a, root, &p))));
    }
}

test "CA1F-skills B1R1 package selection order cannot reorder manifest collision winners" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try skill(&tmp, "profile/npm/node_modules/demo/a/SKILL.md", "same", "A");
    try skill(&tmp, "profile/npm/node_modules/demo/b/SKILL.md", "same", "B");
    const root = try rootPath(a, &tmp);
    var p = try profileWithManifest(a, root,
        "{\"packages\":[{\"source\":\"npm:demo\",\"skills\":[\"b/SKILL.md\",\"a/SKILL.md\"]}]}",
        "{\"name\":\"demo\",\"version\":\"1.0.0\",\"pi\":{\"skills\":[\"a/SKILL.md\",\"b/SKILL.md\"]}}");
    defer p.deinit();
    var loaded = try skills.load(a, try mode.skillSources(a, environment(), try request(a, root, &p)));
    defer loaded.deinit();
    try std.testing.expectEqual(@as(usize, 1), loaded.skills.len);
    try std.testing.expectEqual(@as(usize, 1), loaded.warnings.len);
    const summary = try std.fmt.allocPrint(a, "winner={s};file={s};loser={s}", .{
        loaded.skills[0].description, loaded.skills[0].file_path, loaded.warnings[0].path,
    });
    // source-derived; oracle replay a1fs-b1r-oracle-complete: package-manager.js:1866-1869,1916-1923;
    // skills.js:329-344. User filter order never changes allFiles insertion order.
    try oh.snap(@src(),
        \\[]u8
        \\  "winner=A;file=<ROOT>/profile/npm/node_modules/demo/a/SKILL.md;loser=<ROOT>/profile/npm/node_modules/demo/b/SKILL.md"
    ).expectEqual(try stable(a, root, summary));
}

test "CA1F-skills B1R2 absent and empty manifest skills reserve convention files when filtered" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try skill(&tmp, "profile/npm/node_modules/demo/skills/demo/SKILL.md", "demo", "Demo");
    const root = try rootPath(a, &tmp);
    for ([_][]const u8{
        "{\"name\":\"demo\",\"version\":\"1.0.0\"}",
        "{\"name\":\"demo\",\"version\":\"1.0.0\",\"pi\":{}}",
        "{\"name\":\"demo\",\"version\":\"1.0.0\",\"pi\":{\"skills\":[]}}",
    }) |package_json| {
        var p = try profileWithManifest(a, root,
            "{\"packages\":[{\"source\":\"npm:demo\",\"skills\":[]}],\"skills\":[\"npm/node_modules/demo/skills\"]}", package_json);
        defer p.deinit();
        // source-derived; oracle replay a1fs-b1r-oracle-complete: package-manager.js:1890-1901,1858-1863.
        try oh.snap(@src(),
            \\[]u8
            \\  ";warnings=0"
        ).expectEqual(try sourceSummary(a, try mode.skillSources(a, environment(), try request(a, root, &p))));
    }
}

test "CA1F-skills B1R3 manifest excluded files are not owned by a disabled package" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try skill(&tmp, "profile/npm/node_modules/demo/skills/keep/SKILL.md", "keep", "Keep");
    try skill(&tmp, "profile/npm/node_modules/demo/skills/drop/SKILL.md", "drop", "Drop");
    const root = try rootPath(a, &tmp);
    var p = try profileWithManifest(a, root,
        "{\"packages\":[{\"source\":\"npm:demo\",\"skills\":[]}],\"skills\":[\"npm/node_modules/demo/skills/drop/SKILL.md\"]}",
        "{\"name\":\"demo\",\"version\":\"1.0.0\",\"pi\":{\"skills\":[\"skills\",\"-skills/drop\"]}}");
    defer p.deinit();
    // source-derived; oracle replay a1fs-b1r-oracle-complete: package-manager.js:1892-1894 removes manifest
    // exclusions BEFORE allFiles ownership registration, not as disabled package entries.
    try oh.snap(@src(),
        \\[]u8
        \\  "drop;warnings=0"
    ).expectEqual(try sourceSummary(a, try mode.skillSources(a, environment(), try request(a, root, &p))));
}

test "CA1F-skills B1R4 package patterns apply manifest eligibility before selection membership" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try skill(&tmp, "profile/npm/node_modules/demo/a/SKILL.md", "same", "A");
    try skill(&tmp, "profile/npm/node_modules/demo/b/SKILL.md", "same", "B");
    const root = try rootPath(a, &tmp);
    var summary: std.ArrayList(u8) = .empty;
    const Case = struct { entries: []const []const u8, selected: []const []const u8 };
    for ([_]Case{
        .{ .entries = &.{ "a", "b" }, .selected = &.{ "b", "+a" } },
        .{ .entries = &.{ "a", "b" }, .selected = &.{ "SKILL.md", "-b" } },
        .{ .entries = &.{ "a", "b" }, .selected = &.{"b"} },
        .{ .entries = &.{ "a", "b" }, .selected = &.{ "SKILL.md", "-a", "+a" } },
        .{ .entries = &.{ "a", "b", "+a", "-a" }, .selected = &.{ "+a", "+missing" } },
        .{ .entries = &.{ "a", "a", "b" }, .selected = &.{"missing"} },
    }) |case| {
        const package_json = try std.json.Stringify.valueAlloc(a, .{ .name = "demo", .version = "1.0.0", .pi = .{ .skills = case.entries } }, .{});
        const json = try std.json.Stringify.valueAlloc(a, .{ .packages = &.{.{ .source = "npm:demo", .skills = case.selected }} }, .{});
        var p = try profileWithManifest(a, root, json, package_json);
        defer p.deinit();
        var loaded = try skills.load(a, try mode.skillSources(a, environment(), try request(a, root, &p)));
        defer loaded.deinit();
        const description = if (loaded.skills.len == 0) "" else loaded.skills[0].description;
        try summary.appendSlice(a, try std.fmt.allocPrint(a, "{s};warnings={d}\n", .{ description, loaded.warnings.len }));
    }
    // source-derived; oracle replay a1fs-b1r-oracle-complete: package-manager.js:469-490,544-588,1856-1869,
    // 1887-1894. Plain includes match basenames; exact + does not discover new files.
    try oh.snap(@src(),
        \\[]u8
        \\  "A;warnings=1
        \\A;warnings=0
        \\B;warnings=0
        \\B;warnings=0
        \\B;warnings=0
        \\;warnings=0
        \\"
    ).expectEqual(try summary.toOwnedSlice(a));
}

test "CA1F-skills B1R5 unfiltered convention fallback distinguishes missing pi and empty entries" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try skill(&tmp, "profile/npm/node_modules/demo/skills/demo/SKILL.md", "demo", "Demo");
    const root = try rootPath(a, &tmp);
    var summary: std.ArrayList(u8) = .empty;
    const Case = struct { package_json: []const u8, settings: []const u8 };
    for ([_]Case{
        .{ .package_json = "{\"name\":\"demo\",\"version\":\"1.0.0\"}", .settings = "{\"packages\":[\"npm:demo\"]}" },
        .{ .package_json = "{\"name\":\"demo\",\"version\":\"1.0.0\",\"pi\":{}}", .settings = "{\"packages\":[\"npm:demo\"]}" },
        .{ .package_json = "{\"name\":\"demo\",\"version\":\"1.0.0\",\"pi\":{\"skills\":[]}}", .settings = "{\"packages\":[\"npm:demo\"]}" },
        .{ .package_json = "{\"name\":\"demo\",\"version\":\"1.0.0\",\"pi\":{}}", .settings = "{\"packages\":[{\"source\":\"npm:demo\"}]}" },
        .{ .package_json = "{\"name\":\"demo\",\"version\":\"1.0.0\",\"pi\":{\"skills\":[]}}", .settings = "{\"packages\":[{\"source\":\"npm:demo\"}]}" },
    }) |case| {
        var p = try profileWithManifest(a, root, case.settings, case.package_json);
        defer p.deinit();
        try summary.appendSlice(a, try sourceSummary(a, try mode.skillSources(a, environment(), try request(a, root, &p))));
        try summary.append(a, '\n');
    }
    // source-derived; oracle replay a1fs-b1r-oracle-phases: package-manager.js:1801-1854.
    // Empty [] is truthy for collectDefaultResources, but not a nonempty declaration.
    try oh.snap(@src(),
        \\[]u8
        \\  "demo;warnings=0
        \\;warnings=0
        \\;warnings=0
        \\demo;warnings=0
        \\;warnings=0
        \\"
    ).expectEqual(try summary.toOwnedSlice(a));
}

test "CA1F-skills B1R7 skill commands consume staged package eligibility" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try skill(&tmp, "profile/npm/node_modules/demo/skills/keep/SKILL.md", "keep", "Keep");
    try skill(&tmp, "profile/npm/node_modules/demo/skills/drop/SKILL.md", "drop", "Drop");
    const root = try rootPath(a, &tmp);
    var p = try profileWithManifest(a, root,
        "{\"packages\":[{\"source\":\"npm:demo\",\"skills\":[\"SKILL.md\"]}]}",
        "{\"name\":\"demo\",\"version\":\"1.0.0\",\"pi\":{\"skills\":[\"skills\",\"-skills/drop\"]}}");
    defer p.deinit();
    var commands = try @import("resources.zig").discover(a, .{
        .selected_profile = true, .selected_resources = p.resources, .profile = &p,
        .project_trusted = false, .no_prompt_templates = true,
    });
    defer commands.deinit(a);
    try std.testing.expectEqual(@as(usize, 1), commands.skills.len);
    // source-derived; oracle replay a1fs-b1r-oracle-complete: package-manager.js:1887-1923.
    try oh.snap(@src(),
        \\[]const u8
        \\  "keep"
    ).expectEqual(commands.skills[0].meta.name);
}

fn commandSummary(a: Allocator, commands: anytype) ![]const u8 {
    var entries: std.ArrayList([]const u8) = .empty;
    for (commands.skills) |entry| {
        try entries.append(a, try std.fmt.allocPrint(a, "{s}:{s}", .{ entry.meta.name, entry.meta.description }));
    }
    return std.mem.join(a, "|", entries.items);
}

test "CA1F-skills R1 staged commands retain two enabled marker skills" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try skill(&tmp, "profile/npm/node_modules/demo/skills/a/SKILL.md", "a", "A");
    try skill(&tmp, "profile/npm/node_modules/demo/skills/b/SKILL.md", "b", "B");
    const root = try rootPath(a, &tmp);
    var p = try profileWithManifest(a, root, "{\"packages\":[\"npm:demo\"]}",
        "{\"name\":\"demo\",\"version\":\"1.0.0\",\"pi\":{\"skills\":[\"skills/a/SKILL.md\",\"skills/b/SKILL.md\"]}}");
    defer p.deinit();
    var commands = try @import("resources.zig").discover(a, .{
        .selected_profile = true, .selected_resources = p.resources, .profile = &p,
        .project_trusted = false, .no_prompt_templates = true,
    });
    defer commands.deinit(a);
    // source-derived, oracle pending: skills.js:329-345 keys by skill.name, not SKILL.md.
    // Explicit manifest files pin order without relying on directory enumeration.
    try oh.snap(@src(),
        \\[]const u8
        \\  "a:A|b:B"
    ).expectEqual(try commandSummary(a, commands));
    try std.testing.expect(@import("../core/skill.zig").findByName(commands.skills, "a") != null);
    try std.testing.expect(@import("../core/skill.zig").findByName(commands.skills, "b") != null);
}

test "CA1F-skills R1 staged commands key mixed and multiple packages by declared name" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try skill(&tmp, "profile/npm/node_modules/demo/slot/SKILL.md", "demo-name", "Demo");
    try skill(&tmp, "profile/npm/node_modules/demo/first/SKILL.md", "shared", "First");
    try skill(&tmp, "profile/npm/node_modules/other/slot/SKILL.md", "other-name", "Other");
    try skill(&tmp, "profile/npm/node_modules/other/last/SKILL.md", "shared", "Last");
    try skill(&tmp, "profile/extra/slot/SKILL.md", "settings-name", "Settings");
    try skill(&tmp, "profile/skills/slot/SKILL.md", "auto-name", "Auto");
    try skill(&tmp, "profile/loose.md", "loose-name", "Loose");
    try write(&tmp, "profile/extra/unnamed/SKILL.md", "---\ndescription: Unnamed\n---\nBody.\n");
    const root = try rootPath(a, &tmp);
    const Packages = struct {
        fn read(_: *anyopaque, alloc: Allocator, path: []const u8, _: usize) profile_mod.ReadError!?[]u8 {
            if (std.mem.endsWith(u8, path, "/demo/package.json")) return try alloc.dupe(u8,
                "{\"name\":\"demo\",\"version\":\"1.0.0\",\"pi\":{\"skills\":[\"slot/SKILL.md\",\"first/SKILL.md\"]}}");
            if (std.mem.endsWith(u8, path, "/other/package.json")) return try alloc.dupe(u8,
                "{\"name\":\"other\",\"version\":\"1.0.0\",\"pi\":{\"skills\":[\"slot/SKILL.md\",\"last/SKILL.md\"]}}");
            return null;
        }
    };
    var marker: u8 = 0;
    var p = try profile_mod.prepare(a, .{
        .profile_dir = try paths.join(a, paths.native_flavor, root, "profile"),
        .home_dir = try paths.join(a, paths.native_flavor, root, "home"),
        .project_dir = try paths.join(a, paths.native_flavor, root, "project"),
        .settings_json = "{\"packages\":[\"npm:demo\",\"npm:other\"],\"skills\":[\"extra/slot/SKILL.md\",\"extra/unnamed/SKILL.md\",\"loose.md\"]}",
    }, .{ .context = &marker, .readFn = Packages.read });
    defer p.deinit();
    var commands = try @import("resources.zig").discover(a, .{
        .selected_profile = true, .selected_resources = p.resources, .profile = &p,
        .project_trusted = false, .no_prompt_templates = true,
    });
    defer commands.deinit(a);
    // source-derived, oracle pending: package-manager.js:61-65,2077; skills.js:243-245,329-345.
    // Preserve final precedence and within-source order; never sort the summary.
    try oh.snap(@src(),
        \\[]const u8
        \\  "settings-name:Settings|unnamed:Unnamed|loose-name:Loose|auto-name:Auto|demo-name:Demo|shared:First|other-name:Other"
    ).expectEqual(try commandSummary(a, commands));
    var backing = std.testing.FailingAllocator.init(std.testing.allocator, .{ .resize_fail_index = 0 });
    try std.testing.checkAllAllocationFailures(backing.allocator(), commandPackageAllocationCase, .{ &p, 7 });
}

fn precedenceProfile(a: Allocator, tmp: anytype, root: []const u8) !profile_mod.Profile {
    try skill(tmp, "profile/local-shared/SKILL.md", "shared", "Settings winner");
    try skill(tmp, "profile/local-only/SKILL.md", "settings-only", "Settings only");
    try skill(tmp, "profile/skills/SKILL.md", "auto-shared", "Auto winner");
    try skill(tmp, "profile/npm/node_modules/demo/pkg-settings/SKILL.md", "shared", "Package settings loser");
    try skill(tmp, "profile/npm/node_modules/demo/pkg-auto/SKILL.md", "auto-shared", "Package auto loser");
    try skill(tmp, "profile/npm/node_modules/demo/pkg-only/SKILL.md", "package-only", "Package only");
    return profileWithManifest(a, root,
        "{\"packages\":[\"npm:demo\"],\"skills\":[\"local-shared/SKILL.md\",\"local-only/SKILL.md\"]}",
        "{\"name\":\"demo\",\"version\":\"1.0.0\",\"pi\":{\"skills\":[\"pkg-settings/SKILL.md\",\"pkg-auto/SKILL.md\",\"pkg-only/SKILL.md\"]}}");
}

fn profileCommands(a: Allocator, p: *const profile_mod.Profile) !@import("resources.zig").ResourceCommands {
    return @import("resources.zig").discover(a, .{
        .selected_profile = true, .selected_resources = p.resources, .profile = p,
        .cwd = p.project_dir, .project_trusted = false, .no_prompt_templates = true,
    });
}

fn collisionPaths(a: Allocator, root: []const u8, warnings: []const skills.Warning) ![]const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    for (warnings) |warning| try out.append(a, try stable(a, root, warning.path));
    return std.mem.join(a, "|", out.items);
}

// Read the actual <available_skills> order, not an independently sorted metadata list.
fn promptWinners(a: Allocator, text: []const u8) ![]const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    var at = std.mem.indexOf(u8, text, "<available_skills>") orelse return error.TestUnexpectedResult;
    while (std.mem.indexOfPos(u8, text, at, "<name>")) |start| {
        const name_start = start + "<name>".len;
        const name_end = std.mem.indexOfPos(u8, text, name_start, "</name>") orelse return error.TestUnexpectedResult;
        const description_tag = std.mem.indexOfPos(u8, text, name_end, "<description>") orelse return error.TestUnexpectedResult;
        const description_start = description_tag + "<description>".len;
        const description_end = std.mem.indexOfPos(u8, text, description_start, "</description>") orelse return error.TestUnexpectedResult;
        try out.append(a, try std.fmt.allocPrint(a, "{s}:{s}", .{ text[name_start..name_end], text[description_start..description_end] }));
        at = description_end;
    }
    return std.mem.join(a, "|", out.items);
}

test "CA1F-skills R5 staged commands apply Pi source precedence without sorting output" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try rootPath(a, &tmp);
    var p = try precedenceProfile(a, &tmp, root);
    defer p.deinit();
    var commands = try profileCommands(a, &p);
    defer commands.deinit(a);
    var loaded = try skills.load(a, try mode.skillSources(a, environment(), try request(a, root, &p)));
    defer loaded.deinit();
    // source-derived, oracle pending: package-manager.js:61-65,2077; skills.js:329-345.
    // Settings and auto beat packages, with losing paths still diagnosed by the prompt.
    try oh.snap(@src(),
        \\[]u8
        \\  "commands=shared:Settings winner|settings-only:Settings only|auto-shared:Auto winner|package-only:Package only
        \\losers=<ROOT>/profile/npm/node_modules/demo/pkg-settings/SKILL.md|<ROOT>/profile/npm/node_modules/demo/pkg-auto/SKILL.md"
    ).expectEqual(try std.fmt.allocPrint(a, "commands={s}\nlosers={s}", .{
        try commandSummary(a, commands), try collisionPaths(a, root, loaded.warnings),
    }));
}

test "CA1F-skills R5 staged YAML quotes share names descriptions and duplicate identity" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try skill(&tmp, "profile/npm/node_modules/demo/double/SKILL.md", "\"double\"", "\"Double description\"");
    try skill(&tmp, "profile/npm/node_modules/demo/single/SKILL.md", "'single'", "'Single description'");
    try skill(&tmp, "profile/npm/node_modules/demo/plain/SKILL.md", "plain", "Plain description");
    try skill(&tmp, "profile/npm/node_modules/demo/quoted/SKILL.md", "\"duplicate\"", "\"Quoted winner\"");
    try skill(&tmp, "profile/npm/node_modules/demo/unquoted/SKILL.md", "duplicate", "Unquoted loser");
    const root = try rootPath(a, &tmp);
    var p = try profileWithManifest(a, root, "{\"packages\":[\"npm:demo\"]}",
        "{\"name\":\"demo\",\"version\":\"1.0.0\",\"pi\":{\"skills\":[\"double/SKILL.md\",\"single/SKILL.md\",\"plain/SKILL.md\",\"quoted/SKILL.md\",\"unquoted/SKILL.md\"]}}");
    defer p.deinit();
    var commands = try profileCommands(a, &p);
    defer commands.deinit(a);
    var loaded = try skills.load(a, try mode.skillSources(a, environment(), try request(a, root, &p)));
    defer loaded.deinit();
    // source-derived, oracle pending: utils/frontmatter.js:18-24; skills.js:243-245,329-345.
    try oh.snap(@src(),
        \\[]u8
        \\  "commands=double:Double description|single:Single description|plain:Plain description|duplicate:Quoted winner
        \\losers=<ROOT>/profile/npm/node_modules/demo/unquoted/SKILL.md"
    ).expectEqual(try std.fmt.allocPrint(a, "commands={s}\nlosers={s}", .{
        try commandSummary(a, commands), try collisionPaths(a, root, loaded.warnings),
    }));
    var backing = std.testing.FailingAllocator.init(std.testing.allocator, .{ .resize_fail_index = 0 });
    try std.testing.checkAllAllocationFailures(backing.allocator(), commandPackageAllocationCase, .{ &p, 4 });
}

test "CA1F-skills R5 prompt available skills and commands have identical ordered winners" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try rootPath(a, &tmp);
    var p = try precedenceProfile(a, &tmp, root);
    defer p.deinit();
    // A quoted settings name must also collide with the unquoted package name.
    try skill(&tmp, "profile/local-shared/SKILL.md", "\"shared\"", "\"Settings winner\"");
    var commands = try profileCommands(a, &p);
    defer commands.deinit(a);
    var built = try mode.buildPrompt(a, environment(), try request(a, root, &p));
    defer built.deinit();
    // source-derived, oracle pending: package-manager.js:2077; skills.js:243-245,329-345.
    try oh.snap(@src(),
        \\[]u8
        \\  "prompt=shared:Settings winner|settings-only:Settings only|auto-shared:Auto winner|package-only:Package only
        \\commands=shared:Settings winner|settings-only:Settings only|auto-shared:Auto winner|package-only:Package only"
    ).expectEqual(try std.fmt.allocPrint(a, "prompt={s}\ncommands={s}", .{
        try promptWinners(a, built.text), try commandSummary(a, commands),
    }));
}

test "CA1F-skills R5 staged invocation uses Pi normalized body and unquoted name" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try write(&tmp, "profile/npm/node_modules/demo/skills/SKILL.md",
        "\xEF\xBB\xBF---\r\nname: \"demo\"\r\ndescription: 'Demo'\r\n---\r\n\r\nLine one\r\nLine two\r\n");
    const root = try rootPath(a, &tmp);
    var p = try profile(a, root, "{\"packages\":[\"npm:demo\"]}");
    defer p.deinit();
    var commands = try profileCommands(a, &p);
    defer commands.deinit(a);
    const expanded = (try @import("resources.zig").expandResourceCommand(a, "/skill:demo argument", &commands)) orelse return error.TestUnexpectedResult;
    // source-derived, oracle pending: utils/frontmatter.js:3-24; agent-session.js skill expansion.
    try oh.snap(@src(),
        \\[]u8
        \\  "<skill name="demo" location="<ROOT>/profile/npm/node_modules/demo/skills/SKILL.md">
        \\References are relative to <ROOT>/profile/npm/node_modules/demo/skills.
        \\
        \\Line one
        \\Line two
        \\</skill>
        \\
        \\argument"
    ).expectEqual(try stable(a, root, expanded));
}

// Post-fix parser audit: retain native strict-read coverage in runtime's SC02 tests,
// but prepared Pi profiles must have the same decode/metadata rules as their prompt.
test "CA1F-skills R5 Pi commands share lossy decoding size and metadata rules" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const file = "profile/npm/node_modules/demo/skills/SKILL.md";
    const header = "---\nname: demo\ndescription: Demo\nuser-invocable: false\n---\n";
    try write(&tmp, file, header ++ "\xff");
    const root = try rootPath(a, &tmp);
    var p = try profile(a, root, "{\"packages\":[\"npm:demo\"]}");
    defer p.deinit();
    var commands = try profileCommands(a, &p);
    defer commands.deinit(a);
    try std.testing.expectEqual(@as(usize, 1), commands.skills.len);
    const meta = commands.skills[0].meta;
    // source-derived, oracle pending: skills.js:213,255-263 reads UTF-8 text and ignores
    // user-invocable; Node replaces invalid UTF-8 body bytes rather than failing the read.
    try oh.snap(@src(),
        \\[]u8
        \\  "name=demo;body=�;user_invocable=null"
    ).expectEqual(try std.fmt.allocPrint(a, "name={s};body={s};user_invocable={any}", .{
        meta.name, meta.body, meta.user_invocable,
    }));
    const contents = try a.alloc(u8, 64 * 1024 + 1);
    @memset(contents, 'x');
    @memcpy(contents[0..header.len], header);
    try write(&tmp, file, contents);
    var larger = try profileCommands(a, &p);
    defer larger.deinit(a);
    // source-derived, oracle pending: skills.js:213 has no native pz 64-KiB read bound.
    // The shared pz Pi loader still has its existing explicit 4-MiB safety limit.
    try std.testing.expectEqual(@as(usize, 1), larger.skills.len);
    try std.testing.expectEqual(contents.len - header.len, larger.skills[0].meta.body.len);
}

test "CA1F-skills R6 tagged metadata keeps command collision identity" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try skill(&tmp, "profile/local/SKILL.md", "!!str demo", "!!str Useful");
    try skill(&tmp, "profile/npm/node_modules/demo/skills/SKILL.md", "demo", "Package loser");
    const root = try rootPath(a, &tmp);
    var p = try profile(a, root, "{\"packages\":[\"npm:demo\"],\"skills\":[\"local/SKILL.md\"]}");
    defer p.deinit();
    var commands = try profileCommands(a, &p);
    defer commands.deinit(a);
    var built = try mode.buildPrompt(a, environment(), try request(a, root, &p));
    defer built.deinit();
    // source-derived, oracle pending: frontmatter.js:23; skills.js:231-245,329-345.
    try oh.snap(@src(),
        \\[]u8
        \\  "commands=demo:Useful
        \\prompt=demo:Useful"
    ).expectEqual(try std.fmt.allocPrint(a, "commands={s}\nprompt={s}", .{
        try commandSummary(a, commands), try promptWinners(a, built.text),
    }));
}

test "CA1F-skills R6 unsupported metadata is isolated per file through command and prompt consumers" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try skill(&tmp, "profile/npm/node_modules/demo/skills/SKILL.md", "!custom demo", "Useful");
    const root = try rootPath(a, &tmp);
    var p = try profile(a, root, "{\"packages\":[\"npm:demo\"]}");
    defer p.deinit();
    // One unreadable skill no longer kills the run: neither consumer fails, nothing is
    // registered, and the prompt carries Pi's per-file warning line.
    const commands = try profileCommands(a, &p);
    try std.testing.expectEqual(@as(usize, 0), commands.skills.len);
    const built = try mode.buildPrompt(a, environment(), try request(a, root, &p));
    // No skill is registered, so the prompt carries no <available_skills> block at all.
    try std.testing.expect(std.mem.indexOf(u8, built.text, "<available_skills>") == null);
    try std.testing.expectEqual(@as(usize, 1), built.warnings.len);
    try std.testing.expect(std.mem.indexOf(u8, built.warnings[0], "Warning: skill ") != null);
}

const r6_file = "profile/npm/node_modules/demo/skills/SKILL.md";
const r6_command = "/skill:demo argument";

test "CA1F-skills R6 staged invocation rereads edited body with registered metadata" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try skill(&tmp, r6_file, "demo", "Original");
    const root = try rootPath(a, &tmp);
    var p = try profile(a, root, "{\"packages\":[\"npm:demo\"]}");
    defer p.deinit();
    var commands = try profileCommands(a, &p);
    defer commands.deinit(a);
    try write(&tmp, r6_file, "\xEF\xBB\xBF---\r\nname: renamed\r\ndescription: Changed\r\n---\r\n New body. \r\n");
    const expanded = (try @import("resources.zig").expandResourceCommand(a, r6_command, &commands)) orelse return error.TestUnexpectedResult;
    // Installed-Pi R8 replay: agent-session.js:993-997 rereads, keeping the registered name.
    try oh.snap(@src(),
        \\[]u8
        \\  "metadata=demo:Original
        \\<skill name="demo" location="<ROOT>/profile/npm/node_modules/demo/skills/SKILL.md">
        \\References are relative to <ROOT>/profile/npm/node_modules/demo/skills.
        \\
        \\New body.
        \\</skill>
        \\
        \\argument"
    ).expectEqual(try stable(a, root, try std.fmt.allocPrint(a, "metadata={s}\n{s}", .{ try commandSummary(a, commands), expanded })));
}

fn r6FailureBody(kind: enum { deleted, unreadable, invalid_yaml }) !void {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try skill(&tmp, r6_file, "demo", "Original");
    const root = try rootPath(a, &tmp);
    var p = try profile(a, root, "{\"packages\":[\"npm:demo\"]}");
    defer p.deinit();
    var commands = try profileCommands(a, &p);
    defer commands.deinit(a);
    switch (kind) {
        .deleted => try tmp.dir.deleteFile(iog.get(), r6_file),
        .unreadable => {
            try tmp.dir.deleteFile(iog.get(), r6_file);
            try tmp.dir.createDirPath(iog.get(), r6_file);
        },
        .invalid_yaml => try write(&tmp, r6_file, "---\nname: demo\ndescription: One\ndescription: Two\n---\nChanged body"),
    }
    const resources = @import("resources.zig");
    const result = try resources.expandResourceCommandReported(a, r6_command, &commands);
    const expanded = result.text orelse return error.TestUnexpectedResult;
    const failure = result.failure orelse return error.TestUnexpectedResult;
    if (kind == .invalid_yaml) try std.testing.expectEqual(error.InvalidYaml, failure.cause);
    if (kind == .deleted) try std.testing.expectEqual(error.FileNotFound, failure.cause);
    // Installed-Pi R8 replay: agent-session.js:998-1005 emits path/event/error,
    // returns original text, and does NOT let the slash dispatcher consume the message.
    try oh.snap(@src(),
        \\[]u8
        \\  "/skill:demo argument
        \\event=skill_expansion
        \\path=<ROOT>/profile/npm/node_modules/demo/skills/SKILL.md"
    ).expectEqual(try stable(a, root, try std.fmt.allocPrint(a, "{s}\nevent={s}\npath={s}", .{ expanded, failure.event, failure.extension_path })));
    if (kind == .invalid_yaml) {
        var output: std.Io.Writer.Allocating = .init(a);
        defer output.deinit();
        try resources.writeExpansionError(&output.writer, failure);
        try oh.snap(@src(),
            \\[]u8
            \\  "Error (skill_expansion, <ROOT>/profile/npm/node_modules/demo/skills/SKILL.md): InvalidYaml
            \\"
        ).expectEqual(try stable(a, root, output.written()));
    }
    // Consumers without a reporting channel receive the original error, never cached text.
    try std.testing.expectError(failure.cause, resources.expandResourceCommand(a, r6_command, &commands));
}

test "CA1F-skills R6 staged invocation returns original command after deletion" {
    try r6FailureBody(.deleted);
}

test "CA1F-skills R6 staged invocation returns original command after read failure" {
    try r6FailureBody(.unreadable);
}

test "CA1F-skills R6 staged invocation returns original command after parse failure" {
    try r6FailureBody(.invalid_yaml);
}

fn r6ExpansionAllocations(a: Allocator, commands: *const @import("resources.zig").ResourceCommands, failed: bool) !void {
    const result = try @import("resources.zig").expandResourceCommandReported(a, r6_command, commands);
    const text = result.text orelse return error.TestUnexpectedResult;
    defer a.free(text);
    try std.testing.expectEqual(failed, result.failure != null);
    try std.testing.expect(text.len > 0);
}

test "CA1F-skills R6 fresh invocation and reported failure propagate allocation errors" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try skill(&tmp, r6_file, "demo", "Original");
    const root = try rootPath(a, &tmp);
    var p = try profile(a, root, "{\"packages\":[\"npm:demo\"]}");
    defer p.deinit();
    var commands = try profileCommands(a, &p);
    defer commands.deinit(a);
    var backing = std.testing.FailingAllocator.init(std.testing.allocator, .{ .resize_fail_index = 0 });
    try std.testing.checkAllAllocationFailures(backing.allocator(), r6ExpansionAllocations, .{ &commands, false });
    try tmp.dir.deleteFile(iog.get(), r6_file);
    try std.testing.checkAllAllocationFailures(backing.allocator(), r6ExpansionAllocations, .{ &commands, true });
}

test "CA1F-skills R6 native invocation keeps discovery body after edit and deletion" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try skill(&tmp, "native/demo/SKILL.md", "demo", "Original");
    const root = try rootPath(a, &tmp);
    const file = try paths.join(a, paths.native_flavor, root, "native/demo/SKILL.md");
    const resources = @import("resources.zig");
    var commands = try resources.discover(a, .{ .skill_paths = &.{file}, .project_trusted = false, .no_prompt_templates = true });
    defer commands.deinit(a);
    try write(&tmp, "native/demo/SKILL.md", "---\nname: demo\ndescription: Changed\n---\nChanged body.\n");
    const edited = (try resources.expandResourceCommand(a, r6_command, &commands)) orelse return error.TestUnexpectedResult;
    try tmp.dir.deleteFile(iog.get(), "native/demo/SKILL.md");
    const deleted = (try resources.expandResourceCommand(a, r6_command, &commands)) orelse return error.TestUnexpectedResult;
    // Native caching is deliberately different from Pi's invocation-time reread.
    try std.testing.expect(!commands.reread_skills);
    try oh.snap(@src(),
        \\[]u8
        \\  "<skill name="demo" location="<ROOT>/native/demo/SKILL.md">
        \\References are relative to <ROOT>/native/demo.
        \\
        \\Body.
        \\</skill>
        \\
        \\argument"
    ).expectEqual(try stable(a, root, edited));
    try oh.snap(@src(),
        \\[]u8
        \\  "<skill name="demo" location="<ROOT>/native/demo/SKILL.md">
        \\References are relative to <ROOT>/native/demo.
        \\
        \\Body.
        \\</skill>
        \\
        \\argument"
    ).expectEqual(try stable(a, root, deleted));
}

test "CA1F-skills R6 trusted project skill wins user collision for command and prompt" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try skill(&tmp, "project/.pi/skills/SKILL.md", "demo", "Project winner");
    try write(&tmp, "project/.git/HEAD", "ref: refs/heads/main\n");
    try skill(&tmp, "profile/skills/SKILL.md", "demo", "User loser");
    const root = try rootPath(a, &tmp);
    var p = try profile(a, root, "{\"skills\":[\"skills/SKILL.md\"]}");
    defer p.deinit();
    var untrusted = try profileCommands(a, &p);
    defer untrusted.deinit(a);
    var untrusted_prompt = try mode.buildPrompt(a, environment(), try request(a, root, &p));
    defer untrusted_prompt.deinit();
    // Installed-Pi R8 replay: untrusted projects contribute no skills
    // (package-manager.js:1977-1992), so the same user settings file wins here.
    try oh.snap(@src(),
        \\[]u8
        \\  "commands=demo:User loser
        \\prompt=demo:User loser"
    ).expectEqual(try std.fmt.allocPrint(a, "commands={s}\nprompt={s}", .{
        try commandSummary(a, untrusted), try promptWinners(a, untrusted_prompt.text),
    }));
    var commands = try @import("resources.zig").discover(a, .{
        .selected_profile = true, .selected_resources = p.resources, .profile = &p,
        .cwd = p.project_dir, .project_trusted = true, .no_prompt_templates = true,
    });
    defer commands.deinit(a);
    var req = try request(a, root, &p);
    req.trusted = true;
    var built = try mode.buildPrompt(a, environment(), req);
    defer built.deinit();
    // Installed-Pi R8 replay: package-manager.js:61-65,2077 ranks project above user.
    try oh.snap(@src(),
        \\[]u8
        \\  "commands=demo:Project winner
        \\prompt=demo:Project winner
        \\path=<ROOT>/project/.pi/skills/SKILL.md"
    ).expectEqual(try stable(a, root, try std.fmt.allocPrint(a, "commands={s}\nprompt={s}\npath={s}", .{
        try commandSummary(a, commands), try promptWinners(a, built.text), commands.skills[0].path,
    })));
}

test "CA1F-skills R2 POSIX manifest backslashes refuse instead of retargeting a slash path" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try skill(&tmp, "profile/npm/node_modules/demo/a\\b/SKILL.md", "literal", "Literal");
    try skill(&tmp, "profile/npm/node_modules/demo/a/b/SKILL.md", "retargeted", "Retargeted");
    const root = try rootPath(a, &tmp);
    const Check = struct {
        fn prepare(alloc: Allocator, fixture_root: []const u8) !void {
            var p = try profileWithManifest(alloc, fixture_root, "{\"packages\":[\"npm:demo\"]}",
                "{\"name\":\"demo\",\"version\":\"1.0.0\",\"pi\":{\"skills\":[\"a\\\\b/SKILL.md\"]}}");
            defer p.deinit();
        }
    };
    // package-manager.js:1918-1919 resolves literal POSIX backslashes unchanged.
    // pz intentionally refuses this spelling instead of selecting the slash decoy.
    try std.testing.expectError(error.UnsupportedPackageSkillPattern, Check.prepare(a, root));
}

test "CA1F-skills R2 Windows manifest backslashes remain path separators" {
    if (builtin.os.tag != .windows) return error.SkipZigTest;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try skill(&tmp, "profile/npm/node_modules/demo/a/b/SKILL.md", "nested", "Nested");
    const root = try rootPath(a, &tmp);
    var p = try profileWithManifest(a, root, "{\"packages\":[\"npm:demo\"]}",
        "{\"name\":\"demo\",\"version\":\"1.0.0\",\"pi\":{\"skills\":[\"a\\\\b/SKILL.md\"]}}");
    defer p.deinit();
    // source-derived, oracle pending (Windows filesystem): package-manager.js:1918-1919.
    try oh.snap(@src(),
        \\[]u8
        \\  "nested;warnings=0"
    ).expectEqual(try sourceSummary(a, try mode.skillSources(a, environment(), try request(a, root, &p))));
}

test "CA1F-skills B1R6 unsupported package minimatch kinds have an explicit named refusal" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    for ([_][]const u8{ "!skills/drop", "skills/*" }) |entry| {
        const package_json = try std.json.Stringify.valueAlloc(a, .{ .name = "demo", .version = "1.0.0", .pi = .{ .skills = &.{ "skills", entry } } }, .{});
        try std.testing.expectError(error.UnsupportedPackageSkillPattern, profileWithManifest(a, "/synthetic", "{\"packages\":[\"npm:demo\"]}", package_json));
    }
    // Pi uses full minimatch here (package-manager.js:469-490,544-588); these are
    // deliberate pz refusals, never literals or an approximate glob interpretation.
    for ([_][]const u8{ "!skills/drop", "skills/*", "@(skills|other)", "#skills", "skills/[ab]" }) |entry| {
        const json = try std.json.Stringify.valueAlloc(a, .{ .packages = &.{.{ .source = "npm:demo", .skills = &.{entry} }} }, .{});
        try std.testing.expectError(error.UnsupportedPackageSkillPattern, profile(a, "/synthetic", json));
    }
}

fn packageAllocationCase(a: Allocator, plan: @import("../core/pi_package_skills.zig").Plan, enabled: bool) !void {
    var resolved = try @import("../core/pi_package_skills.zig").resolve(a, plan, .{});
    defer resolved.deinit();
    try std.testing.expectEqual(@as(usize, 1), resolved.sources.len);
    try std.testing.expectEqual(enabled, resolved.sources[0].enabled);
}

fn commandPackageAllocationCase(a: Allocator, p: *const profile_mod.Profile, count: usize) !void {
    var commands = try profileCommands(a, p);
    defer commands.deinit(a);
    try std.testing.expectEqual(count, commands.skills.len);
}

test "CA1F-skills B1R8 package discovery limits and staged allocations fail explicitly" {
    const packages = @import("../core/pi_package_skills.zig");
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try skill(&tmp, "profile/npm/node_modules/demo/skills/keep/SKILL.md", "keep", "Keep");
    try skill(&tmp, "profile/npm/node_modules/demo/skills/drop/SKILL.md", "drop", "Drop");
    const root = try rootPath(a, &tmp);
    var p = try profileWithManifest(a, root,
        "{\"packages\":[{\"source\":\"npm:demo\",\"skills\":[]}]}",
        "{\"name\":\"demo\",\"version\":\"1.0.0\",\"pi\":{\"skills\":[\"skills\",\"skills\",\"+skills/drop\",\"-skills/drop\"]}}");
    defer p.deinit();
    const plan = p.resources[0].skill_package orelse return error.TestUnexpectedResult;
    try std.testing.expectError(error.PackageSkillLimit, packages.resolve(std.testing.allocator, plan, .{ .entries = 1 }));
    try std.testing.expectError(error.PackageSkillLimit, packages.resolve(std.testing.allocator, plan, .{ .depth = 1 }));
    // No large fixture or load generation: inject tiny budgets into a two-file tree.
    var backing = std.testing.FailingAllocator.init(std.testing.allocator, .{ .resize_fail_index = 0 });
    try std.testing.checkAllAllocationFailures(backing.allocator(), packageAllocationCase, .{ plan, false });
    try std.testing.checkAllAllocationFailures(backing.allocator(), commandPackageAllocationCase, .{ &p, 0 });
    var enabled = plan;
    enabled.selection = null;
    var selected = [_]profile_mod.Resource{p.resources[0]};
    selected[0].skill_package = enabled;
    try std.testing.checkAllAllocationFailures(backing.allocator(), packageAllocationCase, .{ enabled, true });
    var enabled_profile = p;
    enabled_profile.resources = &selected;
    try std.testing.checkAllAllocationFailures(backing.allocator(), commandPackageAllocationCase, .{ &enabled_profile, 1 });
}

test "CA1F-skills B2 preparation preserves drive spelling and case insensitive resource identity" {
    const a = std.testing.allocator;
    var marker: u8 = 0;
    var p = try profile_mod.prepare(a, .{
        .profile_dir = "c:\\Agent",
        .home_dir = "d:/Home",
        .project_dir = "e:/Work",
        .settings_json = "{\"skills\":[\"skills/demo\",\"C:/Agent/skills/demo\",\"c:/agent/skills/demo\"],\"packages\":[\"npm:demo\"]}",
    }, .{ .context = &marker, .readFn = Reader.read });
    defer p.deinit();
    var found: ?profile_mod.Resource = null;
    var count: usize = 0;
    for (p.resources) |resource| {
        if (resource.kind != .skills or resource.origin != .settings) continue;
        found = resource;
        count += 1;
    }
    const resource = found orelse return error.TestUnexpectedResult;
    const summary = try std.fmt.allocPrint(a, "profile={s};settings={s};models={s};home={s};project={s};skill={s};id={s};count={d};package={s}", .{
        p.profile_dir, p.settings_path, p.models_path, p.home_dir, p.project_dir,
        resource.path, resource.source_id, count, p.packages[0].root,
    });
    defer a.free(summary);
    // source-derived, oracle pending (Windows filesystem): utils/paths.js:82-85,
    // package-manager.js:611-612. Node win32 exact stages passed a1fs-review-oracle.
    // Drive spelling changes for ALL prepared profile paths; case-insensitive identity
    // and first provenance must remain stable for extension/theme/model consumers too.
    //
    // `profile_dir` is Pi's `getAgentDir()` value, and Pi builds it with
    // `path.join` (`config.js`): on Windows that path reads `c:\Agent` (Node
    // normalizes the host separator), so the field is spelled per host. Every
    // other prepared path stays in the profile's `/` spelling — the resource
    // identity is one spelling on every host (`pi_profile.profileSpelling`).
    const agent_dir = if (builtin.os.tag == .windows) "c:\\Agent" else "c:/Agent";
    const snapshot = try std.fmt.allocPrint(a,
        \\[]u8
        \\  "profile={s};settings=c:/Agent/settings.json;models=c:/Agent/models.json;home=d:/Home;project=e:/Work;skill=c:/Agent/skills/demo;id=skills:c:/agent/skills/demo;count=1;package=c:/Agent/npm/node_modules/demo"
    , .{agent_dir});
    defer a.free(snapshot);
    try oh.snap(@src(), snapshot).expectEqual(summary);
}

test "CA1F-skills B2 Windows exact overrides retain the candidate drive spelling" {
    if (builtin.os.tag != .windows) return error.SkipZigTest;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try skill(&tmp, "profile/skills/demo/SKILL.md", "demo", "Demo");
    const root = try a.dupe(u8, try rootPath(a, &tmp));
    try std.testing.expect(root.len >= 3 and std.ascii.isAlphabetic(root[0]) and root[1] == ':');
    root[0] = std.ascii.toLower(root[0]);
    const lower = try paths.join(a, paths.native_flavor, root, "profile/skills/demo/SKILL.md");
    const upper = try a.dupe(u8, lower);
    upper[0] = std.ascii.toUpper(upper[0]);
    const minus_lower = try std.fmt.allocPrint(a, "-{s}", .{lower});
    const minus_upper = try std.fmt.allocPrint(a, "-{s}", .{upper});
    // source-derived, oracle pending (Windows filesystem): package-manager.js:508 compares
    // absolute spelling exactly. Node win32 exact stages passed a1fs-review-oracle; native
    // case-insensitive filesystem lookup must not case-fold the comparison.
    try oh.snap(@src(),
        \\[]u8
        \\  ";warnings=0"
    ).expectEqual(try loadedNames(a, root, &.{minus_lower}));
    try oh.snap(@src(),
        \\[]u8
        \\  "demo;warnings=0"
    ).expectEqual(try loadedNames(a, root, &.{minus_upper}));
    try oh.snap(@src(),
        \\[]u8
        \\  ";warnings=0"
    ).expectEqual(try loadedNames(a, root, &.{ lower, minus_lower }));
    try oh.snap(@src(),
        \\[]u8
        \\  "demo;warnings=0"
    ).expectEqual(try loadedNames(a, root, &.{ upper, minus_lower }));
}

test "CA1F-skills exact force include re-enables a precomputed exclusion and minus still wins" {
    const a = std.testing.allocator;
    const file = if (builtin.os.tag == .windows) "C:\\agent\\skills\\demo\\SKILL.md" else "/agent/skills/demo/SKILL.md";
    const base = if (builtin.os.tag == .windows) "C:\\agent" else "/agent";
    const plus = try skills.applyExactOverrides(a, file, .{ .base_dir = base, .patterns = &.{.{ .path = "skills/demo", .include = true }} }, false);
    const both = try skills.applyExactOverrides(a, file, .{ .base_dir = base, .patterns = &.{
        .{ .path = "skills/demo", .include = true }, .{ .path = "skills/demo", .include = false },
    } }, false);
    // source-derived; oracle replay a1fs-review-oracle: package-manager.js:524-534. This exercises the
    // exact stages after a precomputed exclusion; !glob settings remain refused.
    const summary = try std.fmt.allocPrint(a, "plus={any};plus-minus={any}", .{ plus, both });
    defer a.free(summary);
    try oh.snap(@src(),
        \\[]u8
        \\  "plus=true;plus-minus=false"
    ).expectEqual(summary);
}

test "CA1F-skills Windows overrides accept native separators but compare case exactly" {
    if (builtin.os.tag != .windows) return error.SkipZigTest;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try skill(&tmp, "profile/skills/demo/SKILL.md", "demo", "Demo");
    const root = try rootPath(a, &tmp);
    // source-derived, oracle pending (Windows filesystem): package-manager.js:75-76,492-514.
    try oh.snap(@src(),
        \\[]u8
        \\  ";warnings=0"
    ).expectEqual(try loadedNames(a, root, &.{"-.\\skills\\demo"}));
    try oh.snap(@src(),
        \\[]u8
        \\  "demo;warnings=0"
    ).expectEqual(try loadedNames(a, root, &.{"-skills\\DEMO"}));
}

test "CA1F-skills bang glob overrides remain explicit unsupported patterns" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    for ([_][]const u8{ "{\"skills\":[\"!skills/demo\"]}", "{\"skills\":[\"!**\",\"+skills/demo\"]}" }) |json| {
        try std.testing.expectError(error.UnsupportedPattern, profile(arena.allocator(), "/synthetic", json));
    }
}

fn toolSummary(a: Allocator, json: []const u8) ![]u8 {
    var p = try profile(a, "/synthetic", json);
    defer p.deinit();
    var selected = try mode.selectTools(a, p.default_tools, .{}, &.{});
    defer selected.deinit();
    return std.fmt.allocPrint(a, "active={s};ignored({d})={s}", .{ try std.mem.join(a, ",", selected.active), selected.ignored.len, try std.mem.join(a, ",", selected.ignored) });
}

test "CA1F-defaultTools strings spread by Unicode code point rather than becoming a tool name" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // source-derived; oracle replay a1fs-review-oracle: settings-manager.js:188-254,916-919; sdk.js:139-144;
    // agent-session.js:659-668 drops unregistered names rather than interpreting a string.
    try oh.snap(@src(),
        \\[]u8
        \\  "active=;ignored(4)=r,e,a,d"
    ).expectEqual(try toolSummary(a, "{\"defaultTools\":\"read\"}"));
    try oh.snap(@src(),
        \\[]u8
        \\  "active=;ignored(3)=r,🐈,é"
    ).expectEqual(try toolSummary(a, "{\"defaultTools\":\"r🐈é\"}"));
    try oh.snap(@src(),
        \\[]u8
        \\  "active=read,bash,edit,write;ignored(0)="
    ).expectEqual(try toolSummary(a, "{\"defaultTools\":\"\"}"));
}

test "CA1F-defaultTools array empty names are ignored and do not fail preparation" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // source-derived; oracle replay a1fs-review-oracle: settings-manager.js:916-919; agent-session.js:659-668.
    try oh.snap(@src(),
        \\[]u8
        \\  "active=read;ignored(1)="
    ).expectEqual(try toolSummary(a, "{\"defaultTools\":[\"\",\"read\"]}"));
    try oh.snap(@src(),
        \\[]u8
        \\  "active=;ignored(1)="
    ).expectEqual(try toolSummary(a, "{\"defaultTools\":[\"\"]}"));
}

test "CA1F-defaultTools truthy numbers and objects fail explicitly where Pi throws TypeError" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    // source-derived; oracle replay a1fs-review-oracle: settings-manager.js:916-919 spreads non-iterables.
    for ([_][]const u8{ "{\"defaultTools\":7}", "{\"defaultTools\":-1}", "{\"defaultTools\":1.5}", "{\"defaultTools\":{}}" }) |json| {
        try std.testing.expectError(error.WrongType, profile(arena.allocator(), "/synthetic", json));
    }
}

fn prepareAllocationCase(a: Allocator) !void {
    for ([_][]const u8{
        "{\"skills\":[\"+skills/demo\",\"-skills/demo\",\"extra\"],\"packages\":[\"npm:demo\"],\"defaultTools\":[\"\",\"read\"]}",
        "{\"defaultTools\":\"r🐈é\"}",
        "{\"packages\":[{\"source\":\"npm:demo\",\"skills\":[]}],\"defaultTools\":[\"\"]}",
        "{\"packages\":[{\"source\":\"npm:demo\",\"skills\":[\"skills/SKILL.md\"]}],\"defaultTools\":[]}",
    }) |json| {
        var p = try profile(a, "/synthetic", json);
        defer p.deinit();
        try std.testing.expect(p.default_tools != null);
    }
}

test "CA1F-skills and defaultTools preparation propagate every allocation failure" {
    // SafeAllocator remap success depends on bucket fill; keep failure indices stable.
    var backing = std.testing.FailingAllocator.init(std.testing.allocator, .{ .resize_fail_index = 0 });
    try std.testing.checkAllAllocationFailures(backing.allocator(), prepareAllocationCase, .{});
}

fn loadAllocationCase(a: Allocator, sources: []const skills.Source) !void {
    var loaded = try skills.load(a, sources);
    defer loaded.deinit();
    try std.testing.expectEqual(@as(usize, 1), loaded.skills.len);
    try std.testing.expectEqual(@as(usize, 0), loaded.warnings.len);
}

fn promptAllocationCase(a: Allocator, req: mode.PromptRequest) !void {
    var prompt = try mode.buildPrompt(a, environment(), req);
    defer prompt.deinit();
    try std.testing.expect(std.mem.indexOf(u8, prompt.text, "<available_skills>") != null);
}

test "CA1F-skills overrides and resource ownership propagate load and prompt allocation failures" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try skill(&tmp, "profile/skills/demo/SKILL.md", "demo", "Demo");
    try skill(&tmp, "profile/npm/node_modules/demo/skills/SKILL.md", "package", "Package");
    const root = try rootPath(a, &tmp);
    var p = try profile(a, root, "{\"skills\":[\"npm/node_modules/demo/skills/SKILL.md\",\"-skills/demo\"],\"packages\":[\"npm:demo\"]}");
    defer p.deinit();
    const req = try request(a, root, &p);
    const sources = try mode.skillSources(a, environment(), req);
    // Take allocate/copy instead of bucket-dependent in-place arena growth on every pass.
    var backing = std.testing.FailingAllocator.init(std.testing.allocator, .{ .resize_fail_index = 0 });
    try std.testing.checkAllAllocationFailures(backing.allocator(), loadAllocationCase, .{sources});
    try std.testing.checkAllAllocationFailures(backing.allocator(), promptAllocationCase, .{req});
}

test "CA1F-defaultTools falsy zero null and false use SDK defaults" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // source-derived; oracle replay a1fs-review-oracle: settings-manager.js:918 (truthiness), sdk.js:144 (??).
    for ([_][]const u8{ "0", "0.0", "-0", "-0.0", "null", "false" }) |value| {
        const json = try std.fmt.allocPrint(a, "{{\"defaultTools\":{s}}}", .{value});
        try oh.snap(@src(),
            \\[]u8
            \\  "active=read,bash,edit,write;ignored(0)="
        ).expectEqual(try toolSummary(a, json));
    }
}
