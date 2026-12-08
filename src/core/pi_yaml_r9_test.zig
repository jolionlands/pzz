//! R9/R10 source-backed regressions, NOT newly executed oracle fixtures.
const std = @import("std");
const yaml = @import("pi_yaml.zig");
const skills = @import("pi_skills.zig");
const iog = @import("iog");
const oh = @import("ohsnap"){};

fn summary(a: std.mem.Allocator, text: []const u8) ![]const u8 {
    const f = try yaml.frontmatter(a, text);
    return std.fmt.allocPrint(a, "{s}|{s}|{any}", .{
        switch (f.name) { .string => |s| s, else => "<other>" },
        switch (f.description) { .string => |s| s, else => "<other>" },
        switch (f.disable_model_invocation) { .boolean => |b| b, else => false },
    });
}

test "CA1F-skills R9 primitive tag failures retain original strings" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    for ([_][]const u8{ "!!int --12", "!!bool yes", "!!float NaN" }, [_][]const u8{ "--12", "yes", "NaN" }) |tag, value| {
        const input = try std.fmt.allocPrint(a, "---\nname: {s}\ndescription: Useful\ndisable-model-invocation: !!bool yes\n---", .{tag});
        const expected = try std.fmt.allocPrint(a, "[]const u8\n  \"{s}|Useful|false\"", .{value});
        try oh.snap(@src(), expected).expectEqual(try summary(a, input));
    }
}

test "CA1F-skills R9 keep chomping preserves trailing breaks" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const first = try yaml.frontmatter(a, "---\nname: demo\ndescription: |+\n  Useful\n\n---");
    const second = try yaml.frontmatter(a, "---\nname: demo\ndescription: >+\n  First\n  second\n\ndisable-model-invocation: true\n---");
    try oh.snap(@src(),
        \\[]u8
        \\  "Useful
        \\|First second
        \\
        \\|true"
    ).expectEqual(try std.fmt.allocPrint(a, "{s}|{s}|{any}", .{first.description.string, second.description.string, second.disable_model_invocation.boolean}));
}

test "CA1F-skills R9 document map boolean keys and raw NUL" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const f = try yaml.frontmatter(a, "---\n!!map\ntrue: ignored\n01: ignored too\nname: demo\ndescription: Use\x00ful\ndisable-model-invocation: true\n---");
    try oh.snap(@src(),
        \\[]u8
        \\  "demo|5573650066756c|true"
    ).expectEqual(try std.fmt.allocPrint(a, "{s}|{s}|{any}", .{ f.name.string, std.fmt.bytesToHex(f.description.string[0..7].*, .lower), f.disable_model_invocation.boolean }));
    try std.testing.expectError(error.InvalidYaml, yaml.frontmatter(a, "---\ntrue: x\nTRUE: y\n---"));
}

fn allocationCase(backing: std.mem.Allocator) !void {
    var arena = std.heap.ArenaAllocator.init(backing);
    defer arena.deinit();
    _ = try summary(arena.allocator(), "---\n!!map\nfalse: x\nname: !!int --12\ndescription: |+\n  Useful\n\n---");
}

test "CA1F-skills R9 allocations and retained bounds" {
    try std.testing.checkAllAllocationFailures(std.testing.allocator, allocationCase, .{});
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const huge = try a.alloc(u8, 4 * 1024 * 1024 + 1);
    @memset(huge, 'x');
    try std.testing.expectError(error.SkillYamlLimitExceeded, yaml.parse(a, huge));
    var deep: std.ArrayList(u8) = .empty;
    try deep.appendSlice(a, "---\nmeta: ");
    try deep.appendNTimes(a, '[', 34);
    try deep.appendNTimes(a, ']', 34);
    try deep.appendSlice(a, "\n---");
    try std.testing.expectError(error.SkillYamlLimitExceeded, yaml.parse(a, deep.items));
}

fn loadAllocationCase(a: std.mem.Allocator, root: []const u8) !void {
    var loaded = try skills.load(a, &.{.{ .path = root }});
    defer loaded.deinit();
    try std.testing.expectEqual(@as(usize, 1), loaded.skills.len);
}

test "CA1F-skills R9 duplicate numeric source failure isolates file and unsupported forms stay per-file" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try iog.makePath(tmp.dir, "bad");
    try tmp.dir.writeFile(iog.get(), .{ .sub_path = "bad/SKILL.md", .data = "---\n01: one\n1: two\nname: bad\ndescription: Useful\n---" });
    try tmp.dir.writeFile(iog.get(), .{ .sub_path = "good.md", .data = "---\nname: demo\ndescription: Useful\n---" });
    const raw = try iog.realpathAlloc(std.testing.allocator, tmp.dir, ".");
    defer std.testing.allocator.free(raw);
    const root = try @import("pi_context.zig").stripVerbatimAlloc(std.testing.allocator, raw);
    defer std.testing.allocator.free(root);
    // Disable in-place arena growth so failure injection has a stable allocation count.
    var backing = std.testing.FailingAllocator.init(std.testing.allocator, .{ .resize_fail_index = 0 });
    try std.testing.checkAllAllocationFailures(backing.allocator(), loadAllocationCase, .{root});
    var loaded = try skills.load(std.testing.allocator, &.{.{ .path = root }});
    defer loaded.deinit();
    try oh.snap(@src(),
        \\[]u8
        \\  "1|demo|1"
    ).expectEqual(try std.fmt.allocPrint(loaded.arena.allocator(), "{d}|{s}|{d}", .{loaded.skills.len, loaded.skills[0].name, loaded.warnings.len}));
    try tmp.dir.writeFile(iog.get(), .{ .sub_path = "bad/SKILL.md", .data = "---\nname: !custom demo\ndescription: Useful\n---" });
    {
        var after_unsupported = try skills.load(std.testing.allocator, &.{.{ .path = root }});
        defer after_unsupported.deinit();
        try std.testing.expectEqual(@as(usize, 1), after_unsupported.skills.len);
        // The duplicate-key file was replaced, so its warning is gone: one warning remains.
        try std.testing.expectEqual(@as(usize, 1), after_unsupported.warnings.len);
        var saw_unsupported = false;
        for (after_unsupported.warnings) |warning| {
            if (std.mem.indexOf(u8, warning.message, "unsupported front matter") != null) saw_unsupported = true;
        }
        try std.testing.expect(saw_unsupported);
    }
    var deep: std.ArrayList(u8) = .empty;
    defer deep.deinit(std.testing.allocator);
    try deep.appendSlice(std.testing.allocator, "---\nmeta: ");
    try deep.appendNTimes(std.testing.allocator, '[', 34);
    try deep.appendNTimes(std.testing.allocator, ']', 34);
    try deep.appendSlice(std.testing.allocator, "\ndescription: Useful\n---");
    try tmp.dir.writeFile(iog.get(), .{ .sub_path = "bad/SKILL.md", .data = deep.items });
    {
        var after_deep = try skills.load(std.testing.allocator, &.{.{ .path = root }});
        defer after_deep.deinit();
        try std.testing.expectEqual(@as(usize, 1), after_deep.skills.len);
        try std.testing.expectEqual(@as(usize, 1), after_deep.warnings.len);
        var saw_limit = false;
        for (after_deep.warnings) |warning| {
            if (std.mem.indexOf(u8, warning.message, "exceeds pz YAML limits") != null) saw_limit = true;
        }
        try std.testing.expect(saw_limit);
    }
}

// Exact yaml 2.9.0: toJS.js starts count at 1; Alias.js increments before
// testing count * cached getAliasCount(source) > 100. Expectations are source
// deductions, not an executed Node oracle. See untracked R10 oracle request.
fn aliasInput(a: std.mem.Allocator, prefix: []const u8, target: []const u8, copies: usize, suffix: []const u8) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    try out.appendSlice(a, "---\n");
    try out.appendSlice(a, prefix);
    try out.appendSlice(a, "\nuses: [");
    for (0..copies) |i| {
        if (i != 0) try out.append(a, ',');
        try out.append(a, '*');
        try out.appendSlice(a, target);
    }
    try out.appendSlice(a, "]\n");
    try out.appendSlice(a, suffix);
    try out.appendSlice(a, "\nname: demo\ndescription: Useful\ndisable-model-invocation: true\n---\nBody");
    return out.items;
}

fn expectAliasFields(a: std.mem.Allocator, input: []const u8) !void {
    try oh.snap(@src(),
        \\[]const u8
        \\  "demo|Useful|true"
    ).expectEqual(try summary(a, input));
}

test "CA1F-skills R10 alias scalar and collection weight boundaries" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    for ([_][]const u8{ "a: &a text", "a: &a true", "a: &a 12", "a: &a null", "a: &a [text]", "a: &a { k: [] }", "a: &a\n  k: text", "a: &a\n  - text" }) |prefix| {
        try expectAliasFields(a, try aliasInput(a, prefix, "a", 99, ""));
        try std.testing.expectError(error.InvalidYaml, yaml.frontmatter(a, try aliasInput(a, prefix, "a", 100, "")));
    }
    // A sequence containing only empty collections has weight zero, not one.
    for ([_][]const u8{ "a: &a []", "a: &a {}", "a: &a [[], {}]" }) |prefix| {
        try expectAliasFields(a, try aliasInput(a, prefix, "a", 150, ""));
    }
}

test "CA1F-skills R10 nested aliases use maximum child weight and lazy cache" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // a count=4; b count=3 and cached weight=4. c weight=max(12,12)=12,
    // NOT the sum. Seven references => (1+7)*12=96; eight =>108.
    const prefix = "a: &a [x]\nb: &b [*a,*a,*a]\nc: &c [*b,*b]";
    try expectAliasFields(a, try aliasInput(a, prefix, "c", 7, ""));
    try std.testing.expectError(error.InvalidYaml, yaml.frontmatter(a, try aliasInput(a, prefix, "c", 8, "")));
    // b caches weight 2 at its first alias, before the subsequent references to a.
    // A conversion computed from final counts would wrongly reject this document.
    const cached = try aliasInput(a, "a: &a text\nb: &b [*a]\nfirst: *b", "a", 50, "");
    const cut = std.mem.indexOf(u8, cached, "\nname:") orelse return error.TestUnexpectedResult;
    const use_at = std.mem.indexOf(u8, cached, "uses:") orelse return error.TestUnexpectedResult;
    const head = try std.fmt.allocPrint(a, "{s}early{s}", .{ cached[4..use_at], cached[use_at + 4 .. cut] });
    try expectAliasFields(a, try aliasInput(a, head, "b", 48, ""));
    try std.testing.expectError(error.InvalidYaml, yaml.frontmatter(a, try aliasInput(a, head, "b", 49, "")));
}

test "CA1F-skills R10 duplicate anchor identities and source-order counts" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const first = try aliasInput(a, "a: &x old", "x", 99, "b: &x new");
    const cut = std.mem.indexOf(u8, first, "\nname:") orelse return error.TestUnexpectedResult;
    // Two separate targets with the same spelling each get their own count.
    const input = try aliasInput(a, first[4..cut], "x", 99, "");
    // Avoid duplicate 'uses' keys while preserving conversion order.
    const at = std.mem.lastIndexOf(u8, input, "uses:") orelse return error.TestUnexpectedResult;
    const renamed = try std.fmt.allocPrint(a, "{s}more:{s}", .{input[0..at], input[at + 5 ..]});
    try expectAliasFields(a, renamed);
    try std.testing.expectError(error.InvalidYaml, yaml.frontmatter(a, try aliasInput(a, "a: &x old\nb: &x new", "x", 100, "")));
    // Forward references remain genuine source errors, not unsupported-form skips.
    try std.testing.expectError(error.InvalidYaml, yaml.frontmatter(a, "---\nname: *later\na: &later demo\n---"));
}

fn aliasAllocationCase(backing: std.mem.Allocator) !void {
    var arena = std.heap.ArenaAllocator.init(backing);
    defer arena.deinit();
    const a = arena.allocator();
    try expectAliasFields(a, try aliasInput(a, "a: &a [text]\nb: &b { k: *a }", "b", 49, ""));
}

test "CA1F-skills R10 alias accounting allocation failures and file isolation" {
    var backing = std.testing.FailingAllocator.init(std.testing.allocator, .{ .resize_fail_index = 0 });
    try std.testing.checkAllAllocationFailures(backing.allocator(), aliasAllocationCase, .{});
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try iog.makePath(tmp.dir, "bad");
    const bad = try aliasInput(a, "a: &a text", "a", 100, "");
    const name_at = std.mem.indexOf(u8, bad, "name: demo") orelse return error.TestUnexpectedResult;
    const distinct = try std.fmt.allocPrint(a, "{s}name: broken{s}", .{ bad[0..name_at], bad[name_at + 10 ..] });
    try tmp.dir.writeFile(iog.get(), .{ .sub_path = "bad/SKILL.md", .data = distinct });
    try tmp.dir.writeFile(iog.get(), .{ .sub_path = "good.md", .data = "---\nname: demo\ndescription: Useful\n---" });
    const raw = try iog.realpathAlloc(a, tmp.dir, ".");
    const root = try @import("pi_context.zig").stripVerbatimAlloc(a, raw);
    var loaded = try skills.load(std.testing.allocator, &.{.{ .path = root }});
    defer loaded.deinit();
    try oh.snap(@src(),
        \\[]u8
        \\  "1|demo|1"
    ).expectEqual(try std.fmt.allocPrint(a, "{d}|{s}|{d}", .{loaded.skills.len, loaded.skills[0].name, loaded.warnings.len}));
}

// resolve-flow-scalar.js doubleQuotedValue appends escapeCodes directly, then
// appends foldNewline's separator. Only RAW trailing spaces/tabs are trimmed.
test "CA1F-skills R10 quoted escapes survive physical newline folding" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    for ([_][]const u8{ "\\t", "\\x09", "\\u0009", "\\\t" }) |escaped_tab| {
        for ([_]bool{ false, true }) |flow| {
            const input = if (flow)
                try std.fmt.allocPrint(a, "---\n{{ name: demo, description: \"Use{s} \n  ful\", disable-model-invocation: true }}\n---", .{escaped_tab})
            else
                try std.fmt.allocPrint(a, "---\nname: demo\ndescription: \"Use{s} \n  ful\"\ndisable-model-invocation: true\n---", .{escaped_tab});
            const f = try yaml.frontmatter(a, input);
            try std.testing.expect(f.description == .string);
            try std.testing.expectEqual(@as(usize, 8), f.description.string.len);
            try oh.snap(@src(),
                \\[]u8
                \\  "demo|557365092066756c|true"
            ).expectEqual(try std.fmt.allocPrint(a, "{s}|{s}|{any}", .{ f.name.string, std.fmt.bytesToHex(f.description.string[0..8].*, .lower), f.disable_model_invocation.boolean }));
        }
    }
    const raw = try yaml.frontmatter(a, "---\nname: demo\ndescription: \"Use\t \n  ful\"\n---");
    try std.testing.expectEqualStrings("Use ful", raw.description.string);
    const space = try yaml.frontmatter(a, "---\ndescription: \"Use\\x20\n  ful\"\n---");
    try std.testing.expectEqualStrings("Use  ful", space.description.string);
}

test "CA1F-skills R10 keys consume block and flow node budgets" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var flow: std.ArrayList(u8) = .empty;
    try flow.appendSlice(a, "---\n[");
    // Sequence=1, 2730*(map+key+null)=8190, final scalar=1: exactly8192.
    for (0..2730) |_| try flow.appendSlice(a, "{k:},");
    const end = flow.items.len;
    try flow.appendSlice(a, "null]\n---");
    _ = try yaml.frontmatter(a, flow.items);
    flow.items.len = end;
    try flow.appendSlice(a, "null,null]\n---");
    try std.testing.expectError(error.SkillYamlLimitExceeded, yaml.frontmatter(a, flow.items));

    var block: std.ArrayList(u8) = .empty;
    try block.appendSlice(a, "---\nk0:\n");
    // Mapping=1, 4095*(key+null)=8190:8191. One more pair crosses8192.
    for (1..4095) |i| try block.appendSlice(a, try std.fmt.allocPrint(a, "k{d}:\n", .{i}));
    const block_end = block.items.len;
    try block.appendSlice(a, "---");
    _ = try yaml.frontmatter(a, block.items);
    block.items.len = block_end;
    try block.appendSlice(a, "overflow:\n---");
    try std.testing.expectError(error.SkillYamlLimitExceeded, yaml.frontmatter(a, block.items));
}
