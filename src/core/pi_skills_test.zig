//! CORE-A1 replay of Pi 0.85.1's skill loading (`dist/core/skills.js`) for the system prompt.
//!
//! `pi_skills_reference.json` is the output of a throwaway oracle script that built the tree in
//! its `files` map and ran the installed `loadSkillsFromDir` and `loadSkills` over it (Node
//! 25.9, yaml 2.9.0, skills.js sha256 in `source`). It covers the walk order, which directories
//! are skipped, YAML front matter shapes (plain, quoted, block and folded scalars, comments,
//! non-string values, bad YAML) and Pi's `disable-model-invocation === true` rule. The order
//! of the walk is the file system's own, which on NTFS is Node's `readdirSync` order too.
const std = @import("std");
const builtin = @import("builtin");
const iog = @import("iog");
const skills_mod = @import("pi_skills.zig");

const Allocator = std.mem.Allocator;
const Value = std.json.Value;

const reference = @embedFile("pi_skills_reference.json");

fn writeTree(tmp: anytype, files: std.json.ObjectMap) !void {
    var it = files.iterator();
    while (it.next()) |entry| {
        const rel = entry.key_ptr.*;
        if (std.fs.path.dirname(rel)) |dir| try iog.makePath(tmp.dir, dir);
        try tmp.dir.writeFile(iog.get(), .{ .sub_path = rel, .data = entry.value_ptr.*.string });
    }
}

fn tmpRoot(alloc: Allocator, tmp: anytype) ![]u8 {
    const raw = try iog.realpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(raw);
    return @import("pi_context.zig").stripVerbatimAlloc(alloc, raw);
}

fn native(alloc: Allocator, root: []const u8, rel: []const u8) ![]u8 {
    const out = try std.fmt.allocPrint(alloc, "{s}{c}{s}", .{ root, std.fs.path.sep, rel });
    for (out[root.len + 1 ..]) |*byte| {
        if (byte.* == '/') byte.* = std.fs.path.sep;
    }
    return out;
}

test "CA1K replay: Pi's skill walk and front matter, file by file" {
    const alloc = std.testing.allocator;
    var parsed = try std.json.parseFromSlice(Value, alloc, reference, .{});
    defer parsed.deinit();
    const root_json = parsed.value.object;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeTree(&tmp, root_json.get("files").?.object);
    const root = try tmpRoot(alloc, &tmp);
    defer alloc.free(root);
    const pi_dir = try native(alloc, root, "pi");
    defer alloc.free(pi_dir);

    var loaded = try skills_mod.load(alloc, &.{.{ .path = pi_dir }});
    defer loaded.deinit();

    const walk = root_json.get("walk").?.object;
    const want = walk.get("skills").?.array.items;
    // Pinned: a regenerated oracle with another count must be reviewed, not absorbed.
    try std.testing.expectEqual(@as(usize, 33), want.len);

    var bad: usize = 0;
    const common = @min(want.len, loaded.skills.len);
    for (want[0..common], loaded.skills[0..common]) |expected, ordered| {
        const file = try native(alloc, root, expected.object.get("file").?.string);
        defer alloc.free(file);
        // This walk fixture records NTFS enumeration. Keep its exact order on
        // Windows; POSIX readdir order is out of scope, but every file's metadata
        // must still match. Do not sort production results or collision winners.
        const got = if (builtin.os.tag == .windows) ordered else by_file: {
            for (loaded.skills) |candidate| {
                if (std.mem.eql(u8, file, candidate.file_path)) break :by_file candidate;
            }
            std.debug.print("oracle skill not loaded: {s}\n", .{file});
            return error.TestUnexpectedResult;
        };
        const e = expected.object;
        const same = std.mem.eql(u8, file, got.file_path) and
            std.mem.eql(u8, e.get("name").?.string, got.name) and
            std.mem.eql(u8, e.get("description").?.string, got.description) and
            e.get("hidden").?.bool == got.disable_model_invocation;
        if (!same) {
            bad += 1;
            std.debug.print("skill differs:\n  want {s} | {s} | {s} | hidden={}\n  got  {s} | {s} | {s} | hidden={}\n", .{
                file,                                                 e.get("name").?.string, e.get("description").?.string, e.get("hidden").?.bool,
                got.file_path, got.name, got.description, got.disable_model_invocation,
            });
        }
    }
    if (want.len != loaded.skills.len) {
        std.debug.print("skill count: want {d} got {d}\n", .{ want.len, loaded.skills.len });
        bad += 1;
    }
    try std.testing.expectEqual(@as(usize, 0), bad);

    // Every SKILL.md that yields no skill is reported, like Pi's warning diagnostics.
    var expected_skipped: std.ArrayList([]const u8) = .empty;
    defer expected_skipped.deinit(alloc);
    for (walk.get("diagnostics").?.array.items) |diag| {
        const file = diag.object.get("file").?.string;
        var has_skill = false;
        for (want) |skill| {
            if (std.mem.eql(u8, skill.object.get("file").?.string, file)) has_skill = true;
        }
        if (!has_skill) try expected_skipped.append(alloc, file);
    }
    try std.testing.expectEqual(@as(usize, 11), expected_skipped.items.len);
    var missing: usize = 0;
    for (expected_skipped.items) |rel| {
        const file = try native(alloc, root, rel);
        defer alloc.free(file);
        var found = false;
        for (loaded.warnings) |warning| {
            if (std.mem.eql(u8, warning.path, file)) found = true;
        }
        if (!found) {
            missing += 1;
            std.debug.print("no warning for {s}\n", .{file});
        }
    }
    try std.testing.expectEqual(@as(usize, 0), missing);
    try std.testing.expectEqual(expected_skipped.items.len, loaded.warnings.len);
}

test "CA1K replay: the first skill of a name wins and the other is reported" {
    const alloc = std.testing.allocator;
    var parsed = try std.json.parseFromSlice(Value, alloc, reference, .{});
    defer parsed.deinit();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeTree(&tmp, parsed.value.object.get("files").?.object);
    const root = try tmpRoot(alloc, &tmp);
    defer alloc.free(root);
    const one = try native(alloc, root, "dup/one");
    defer alloc.free(one);
    const two = try native(alloc, root, "dup/two");
    defer alloc.free(two);
    var loaded = try skills_mod.load(alloc, &.{ .{ .path = one }, .{ .path = two } });
    defer loaded.deinit();
    const want = parsed.value.object.get("collision").?.object.get("skills").?.array.items;
    try std.testing.expectEqual(@as(usize, 1), want.len);
    try std.testing.expectEqual(@as(usize, 1), loaded.skills.len);
    try std.testing.expectEqualStrings("same", loaded.skills[0].name);
    try std.testing.expectEqualStrings("First one", loaded.skills[0].description);
    try std.testing.expectEqual(@as(usize, 1), loaded.warnings.len);
    const loser = try native(alloc, root, "dup/two/SKILL.md");
    defer alloc.free(loser);
    try std.testing.expectEqualStrings(loser, loaded.warnings[0].path);
}

test "CA1K sources: forward slashes become native, a file is one skill, bad paths are reported" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try iog.makePath(tmp.dir, "s/one");
    try tmp.dir.writeFile(iog.get(), .{ .sub_path = "s/one/SKILL.md", .data = "---\nname: one\ndescription: One\n---\n" });
    try tmp.dir.writeFile(iog.get(), .{ .sub_path = "s/loose.md", .data = "---\ndescription: Loose\n---\n" });
    try tmp.dir.writeFile(iog.get(), .{ .sub_path = "s/notes.txt", .data = "text" });
    const root = try tmpRoot(alloc, &tmp);
    defer alloc.free(root);

    const slashed = try std.fmt.allocPrint(alloc, "{s}/s", .{root});
    defer alloc.free(slashed);
    for (slashed) |*byte| {
        if (byte.* == '\\') byte.* = '/';
    }
    var dir_load = try skills_mod.load(alloc, &.{.{ .path = slashed }});
    defer dir_load.deinit();
    // Directory order: loose.md, notes.txt, one. A loose file without a name takes the name
    // of its directory.
    try std.testing.expectEqual(@as(usize, 2), dir_load.skills.len);
    try std.testing.expectEqualStrings("s", dir_load.skills[0].name);
    try std.testing.expectEqualStrings("one", dir_load.skills[1].name);
    for (dir_load.skills) |skill| try std.testing.expect(std.mem.indexOfScalar(u8, skill.file_path, if (std.fs.path.sep == '\\') '/' else '\\') == null);

    const file = try native(alloc, root, "s/one/SKILL.md");
    defer alloc.free(file);
    const txt = try native(alloc, root, "s/notes.txt");
    defer alloc.free(txt);
    const absent = try native(alloc, root, "s/absent");
    defer alloc.free(absent);
    var single = try skills_mod.load(alloc, &.{ .{ .path = file }, .{ .path = txt }, .{ .path = absent } });
    defer single.deinit();
    try std.testing.expectEqual(@as(usize, 1), single.skills.len);
    try std.testing.expectEqualStrings(file, single.skills[0].file_path);
    try std.testing.expectEqual(@as(usize, 2), single.warnings.len);
    try std.testing.expectEqualStrings(txt, single.warnings[0].path);
    try std.testing.expectEqualStrings(absent, single.warnings[1].path);
}

test "CA1K agents mode: loose markdown counts below the root only" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try iog.makePath(tmp.dir, "ag/sub/y");
    try tmp.dir.writeFile(iog.get(), .{ .sub_path = "ag/root.md", .data = "---\ndescription: Not a skill in agents mode\n---\n" });
    try tmp.dir.writeFile(iog.get(), .{ .sub_path = "ag/sub/x.md", .data = "---\nname: x\ndescription: Below the root\n---\n" });
    try tmp.dir.writeFile(iog.get(), .{ .sub_path = "ag/sub/y/SKILL.md", .data = "---\nname: y\ndescription: A directory skill\n---\n" });
    const root = try tmpRoot(alloc, &tmp);
    defer alloc.free(root);
    const dir = try native(alloc, root, "ag");
    defer alloc.free(dir);
    var loaded = try skills_mod.load(alloc, &.{.{ .path = dir, .mode = .agents }});
    defer loaded.deinit();
    try std.testing.expectEqual(@as(usize, 2), loaded.skills.len);
    try std.testing.expectEqualStrings("x", loaded.skills[0].name);
    try std.testing.expectEqualStrings("y", loaded.skills[1].name);
    var pi_mode = try skills_mod.load(alloc, &.{.{ .path = dir, .mode = .pi }});
    defer pi_mode.deinit();
    // The root file counts, x.md below the root does not, y is a directory skill.
    try std.testing.expectEqual(@as(usize, 2), pi_mode.skills.len);
    try std.testing.expectEqualStrings("ag", pi_mode.skills[0].name);
    try std.testing.expectEqualStrings("y", pi_mode.skills[1].name);
}
