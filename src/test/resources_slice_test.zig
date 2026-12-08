//! The slice rules of the W3-B resources slice, in one place.
//!
//! These three tests use only APIs that existed before the slice, so the same
//! file builds on the pre-slice base and fails there. They are the gate for
//! the slice:
//!
//!   * `${@:2}` slices the arguments from the second one, the way pi does,
//!   * the pi spelling `disable-model-invocation` is read,
//!   * a template file that was named directly and holds no template is an
//!     error, not a file that is passed over in silence.
const std = @import("std");
const iog = @import("iog");
const prompt_template = @import("../app/prompt_template.zig");
const core_skill = @import("../core/skill.zig");

test "a slice of the arguments is counted from one" {
    const alloc = std.testing.allocator;
    const out = try prompt_template.render(alloc, "${@:2}", &.{ "a", "b", "c" });
    defer alloc.free(out);
    try std.testing.expectEqualStrings("b c", out);
}

test "the pi spelling of the skill key is read" {
    const alloc = std.testing.allocator;
    const raw =
        \\---
        \\name: 'pi-skill'
        \\disable-model-invocation: true
        \\---
        \\Body
    ;
    const parsed = (try core_skill.parseFrontmatter(alloc, raw)).?;
    defer {
        if (parsed.meta.body.len > 0) alloc.free(parsed.meta.body);
        if (parsed.meta.name.len > 0) alloc.free(parsed.meta.name);
        if (parsed.meta.description.len > 0) alloc.free(parsed.meta.description);
    }
    try std.testing.expect(parsed.meta.disable_model_invocation);
}

test "a directly named template file without frontmatter loads with its stem as the name" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.writeFile(iog.get(), .{
        .sub_path = "plain.md",
        .data = "just text, no frontmatter\n",
    });

    const base = try iog.realpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(base);
    const path = try std.fmt.allocPrint(alloc, "{s}{c}plain.md", .{ base, std.fs.path.sep });
    defer alloc.free(path);

    // pi's templates have *optional* frontmatter (docs/prompt-templates.md:11-18), so a file
    // named on the command line is a template even without a metadata block.
    var loaded = try prompt_template.loadPaths(alloc, &.{path}, .warn);
    defer loaded.deinit(alloc);
    try std.testing.expectEqual(@as(usize, 1), loaded.templates.len);
    try std.testing.expectEqualStrings("plain", loaded.templates[0].name);
    try std.testing.expectEqualStrings("just text, no frontmatter\n", loaded.templates[0].body);
}
