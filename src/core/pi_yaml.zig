//! The part of YAML that a SKILL.md needs, with Pi's front matter rule around it.
//!
//! Pi (`dist/utils/frontmatter.js`) strips a BOM, turns CRLF and CR into LF, takes the text
//! between a leading `---` line and the first `\n---`, and hands it to the `yaml` package
//! (version 2, YAML 1.2 core schema). Of the result Pi's skill loader reads three keys:
//! `name` and `description` when they are strings, and `disable-model-invocation` when it is
//! the boolean `true`.
//!
//! Decode scalar core-schema tags, anchors/aliases and block/flow mappings, validating
//! collections even when their value is irrelevant to the three fields. Unsupported YAML
//! (custom tags, complex/some scalar keys and cyclic aliases) fails with
//! UnsupportedSkillYaml, never a fabricated non-string that can drop or rename a skill.
//! Parsing is bounded by input bytes, node count and nesting; aliases share scalar values.
//!
//! Scalars follow the core schema: a plain `123`, `~`, `null` or `.inf` is not a string, and
//! `true`, `True` and `TRUE` are booleans (`yes` is a string). Strings come out of `alloc`,
//! which should be an arena.
const std = @import("std");
const jstext = @import("jstext.zig");

const Allocator = std.mem.Allocator;

// Installed-Pi R8 replay: utils/frontmatter.js:1,23 uses yaml's core schema.
// tools/pi_skills_oracle.mjs exports the hash-pinned pi_yaml_reference.json vectors.
fn expectR6Fields(text: []const u8) !void {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const fields = try frontmatter(arena.allocator(), text);
    const oh = @import("ohsnap"){};
    const actual = try std.fmt.allocPrint(arena.allocator(), "{s}|{s}|{any}", .{
        switch (fields.name) { .string => |s| s, else => "<non-string>" },
        switch (fields.description) { .string => |s| s, else => "<non-string>" },
        switch (fields.disable_model_invocation) { .boolean => |b| b, else => false },
    });
    try oh.snap(@src(),
        \\[]const u8
        \\  "demo|Useful|true"
    ).expectEqual(@as([]const u8, actual));
}

test "CA1F-skills R6 YAML core schema tags preserve string identity and boolean type" {
    try expectR6Fields("---\nname: !!str demo\ndescription: !!str Useful\ndisable-model-invocation: !!bool true\n---\nBody");
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    for ([_][]const u8{ "!!int 12", "!!float 1.5", "!!null null", "!!bool false" }) |value| {
        const input = try std.fmt.allocPrint(arena.allocator(), "---\nname: {s}\ndescription: Useful\n---\n", .{value});
        const fields = try frontmatter(arena.allocator(), input);
        try std.testing.expect(fields.name != .string);
    }
}

test "CA1F-skills R6 YAML scalar anchors aliases and tag order" {
    try expectR6Fields("---\nlabel: &n !!str demo\nname: *n\nsummary: !!str &d Useful\ndescription: *d\noff: &t true\ndisable-model-invocation: *t\n---\n");
    try expectR6Fields("---\nlabel: &n wrong\nlabel2: &n demo\nname: *n\ndescription: &d >-\n  Useful\ndisable-model-invocation: !!bool true\n---\n");
}

test "CA1F-skills R6 YAML flow mapping quoted and plain flow scalars" {
    try expectR6Fields("---\n{ name: !!str demo, description: &d \"Useful\", disable-model-invocation: !!bool true }\n---\n");
    try expectR6Fields("---\nname: 'demo'\ndescription: \"Use\\\n  ful\"\ndisable-model-invocation: true\n---\n");
}

test "CA1F-skills R6 YAML tagged literal and folded blocks" {
    try expectR6Fields("---\nname: !!str |-\n  demo\ndescription: &d >-\n  Useful\ndisable-model-invocation: true\n---\n");
}

test "CA1F-skills R6 YAML comments before flow roots and anchors in collections" {
    try expectR6Fields("---\n# comment\n{ name: demo, description: Useful, disable-model-invocation: true }\n---\n");
    try expectR6Fields("---\nmeta: {summary: &d Useful, off: &t true}\nname: demo\ndescription: *d\ndisable-model-invocation: *t\n---\n");
    try expectR6Fields("---\nmeta:\n  summary: &d Useful\n  off: &t true\nname: demo\ndescription: *d\ndisable-model-invocation: *t\n---\n");
}

test "CA1F-skills R6 YAML tagged continuation scalars and coercion fallback" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const fields = try frontmatter(a, "---\nname: !!str\n  true\ndescription: !!str\n  123\ndisable-model-invocation: !!bool 'True'\n---\n");
    const oh = @import("ohsnap"){};
    // Installed-Pi R8 replay confirms core tags apply to scalar text even when it
    // would resolve to a different type without the tag (yaml v2 core schema).
    try oh.snap(@src(),
        \\[]u8
        \\  "true|123|true"
    ).expectEqual(try std.fmt.allocPrint(a, "{s}|{s}|{any}", .{
        switch (fields.name) { .string => |s| s, else => "<non-string>" },
        switch (fields.description) { .string => |s| s, else => "<non-string>" },
        switch (fields.disable_model_invocation) { .boolean => |b| b, else => false },
    }));
    for ([_][]const u8{ "!!int --12", "!!bool yes", "!!float NaN" }) |value| {
        const input = try std.fmt.allocPrint(a, "---\nname: {s}\ndescription: Useful\n---\n", .{value});
        try std.testing.expect((try frontmatter(a, input)).name == .string);
    }
}

test "CA1F-skills R6 YAML unsupported forms fail explicitly" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    for ([_][]const u8{
        "---\nname: !custom demo\ndescription: Useful\n---\n",
        "---\n? [name, other]\n: demo\ndescription: Useful\n---\n",
        "---\nname: !!binary ZGVtbw==\ndescription: Useful\n---\n",
        "---\nmeta: &cycle [*cycle]\nname: demo\ndescription: Useful\n---\n",
        "---\nmeta:\n  - key: value\nname: demo\ndescription: Useful\n---\n",
        "---\n{name:demo, description: Useful}\n---\n",
    }) |input| try std.testing.expectError(error.UnsupportedSkillYaml, frontmatter(arena.allocator(), input));
}

test "CA1F-skills R6 YAML rejects raw control characters and invalid indicators" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    for ([_][]const u8{
        "---\n\tname: demo\ndescription: Useful\n---\n",
        "---\nname: - demo\ndescription: Useful\n---\n",
        "---\nname: demo\ndescription: ]Useful\n---\n",
    }) |input| try std.testing.expectError(error.InvalidYaml, frontmatter(arena.allocator(), input));
}

test "CA1F-skills R6 YAML literal folded and multiline scalar bytes" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const literal = try frontmatter(a, "---\nname: demo\ndescription: !!str |\n  First\n    indented\n  Last\n\n---\n");
    const folded = try frontmatter(a, "---\nname: demo\ndescription: &d >-\n  First line\n  continues\n\n  Next paragraph\n---\n");
    const plain = try frontmatter(a, "---\nname: demo\ndescription: first\n  second\n\n  third\n---\n");
    // Installed-Pi R8 replay: literal keeps breaks, folded joins normal lines and
    // preserves paragraph breaks; flow-style plain scalars fold their line breaks.
    try (@import("ohsnap"){}).snap(@src(),
        \\[]u8
        \\  "literal=First
        \\  indented
        \\Last
        \\;folded=First line continues
        \\Next paragraph;plain=first second
        \\third"
    ).expectEqual(try std.fmt.allocPrint(a, "literal={s};folded={s};plain={s}", .{ literal.description.string, folded.description.string, plain.description.string }));
}

fn r6YamlAllocations(backing: Allocator) !void {
    var arena = std.heap.ArenaAllocator.init(backing);
    defer arena.deinit();
    const parsed = try parse(arena.allocator(), "---\nmeta: { n: &n !!str demo, d: &d Useful, t: &t true }\nname: *n\ndescription: *d\ndisable-model-invocation: *t\n---\nBody\n");
    try std.testing.expect(parsed.fields.description == .string);
}

test "CA1F-skills R6 YAML bounds allocation failures and deterministic mutations" {
    var backing = std.testing.FailingAllocator.init(std.testing.allocator, .{ .resize_fail_index = 0 });
    try std.testing.checkAllAllocationFailures(backing.allocator(), r6YamlAllocations, .{});
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const too_big = try a.alloc(u8, max_bytes + 1);
    @memset(too_big, 'x');
    try std.testing.expectError(error.SkillYamlLimitExceeded, parse(a, too_big));
    var deep: std.ArrayList(u8) = .empty;
    try deep.appendSlice(a, "---\nmeta: ");
    try deep.appendNTimes(a, '[', max_depth + 1);
    try deep.appendNTimes(a, ']', max_depth + 1);
    try deep.appendSlice(a, "\n---\n");
    try std.testing.expectError(error.SkillYamlLimitExceeded, parse(a, deep.items));
    // Small, fixed crap-and-mutate corpus: never a benchmark/load generator.
    const seed = "---\nname: &n !!str demo\ndescription: *n\n---\nBody";
    for (0..seed.len) |i| {
        var scratch = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer scratch.deinit();
        const bytes = try scratch.allocator().dupe(u8, seed);
        bytes[i] = @intCast((i * 37) % 128);
        _ = parse(scratch.allocator(), bytes) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.InvalidYaml, error.UnsupportedSkillYaml, error.SkillYamlLimitExceeded => continue,
        };
    }
}

test "CA1F-skills R7 YAML empty flow map values consume the node budget" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var input: std.ArrayList(u8) = .empty;
    try input.appendSlice(a, "---\n[");
    // One sequence + 2730*(map+key+implicit null) + final scalar =8192.
    // Repeating single-key maps keeps duplicate-key checks small and remains
    // below byte/line bounds. Keys count too; the former4095-map fixture had12286 nodes.
    for (0..(max_nodes - 1) / 3) |_| try input.appendSlice(a, "{ key: },");
    const end = input.items.len;
    try input.appendSlice(a, "null]\n---\n");
    _ = try frontmatter(a, input.items);

    input.items.len = end;
    try input.appendSlice(a, "null,null]\n---\n");
    // One additional scalar makes8193: node budget alone must reject it.
    try std.testing.expectError(error.SkillYamlLimitExceeded, frontmatter(a, input.items));
}

test "CA1F-skills R8 YAML replays every installed Pi vector" {
    const reference = @embedFile("pi_yaml_reference.json");
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(reference, &digest, .{});
    const hex = std.fmt.bytesToHex(digest, .lower);
    try std.testing.expectEqualStrings("e5c40be0f1b29f8c83d77b3411ecf9f7de7179fbc8ad3193dd86b212db6facd0", &hex);
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const parsed = try std.json.parseFromSlice(std.json.Value, a, reference, .{});
    const vectors = parsed.value.object.get("vectors").?.array.items;
    try std.testing.expectEqual(@as(usize, 41), vectors.len);
    const refusal = std.StaticStringMap(Error).initComptime(.{
        .{ "UnsupportedSkillYaml", error.UnsupportedSkillYaml },
        .{ "InvalidYaml", error.InvalidYaml },
    });
    const Projection = struct {
        fn fromJson(value: std.json.Value) !Value {
            return switch (value) {
                .string => |s| .{ .string = s },
                .bool => |b| .{ .boolean = b },
                .null, .integer, .float => .other,
                else => error.TestUnexpectedResult,
            };
        }

        fn normalize(value: Value) Value {
            // Pi's oracle uses ?? null: absent and present-null are equivalent.
            return if (value == .absent) .other else value;
        }

        fn summary(alloc: Allocator, fields: Fields) ![]const u8 {
            return std.json.Stringify.valueAlloc(alloc, .{
                .name = normalize(fields.name),
                .description = normalize(fields.description),
                .disable = normalize(fields.disable_model_invocation),
            }, .{});
        }
    };
    for (vectors) |vector| {
        const v = vector.object;
        const input = try std.fmt.allocPrint(a, "---\n{s}\n---\nBody.", .{v.get("yaml").?.string});
        const expected_error = v.get("pzExpectedError").?;
        if (std.mem.eql(u8, v.get("case").?.string, "non-string-keys")) {
            // Historical fixture records Pi throwing for duplicate numeric keys.
            try std.testing.expectError(error.InvalidYaml, frontmatter(a, input));
            continue;
        }
        const r9_supported = std.StaticStringMap(void).initComptime(.{
            .{ "literal-keep", {} }, .{ "folded-keep", {} },
            .{ "invalid-int-cast", {} }, .{ "invalid-bool-cast", {} },
            .{ "invalid-float-cast", {} }, .{ "raw-control", {} },
        }).has(v.get("case").?.string);
        if (expected_error == .string and !r9_supported) {
            // Keep the historical fixture bytes/hash; R9 now checks the captured
            // Pi fields for supported forms instead of the old pz refusal annotation.
            const err = refusal.get(expected_error.string) orelse return error.TestUnexpectedResult;
            try std.testing.expectError(err, frontmatter(a, input));
            continue;
        }
        const fields = v.get("fields").?.object;
        const want = try Projection.summary(a, .{
            .name = try Projection.fromJson(fields.get("name").?),
            .description = try Projection.fromJson(fields.get("description").?),
            .disable_model_invocation = try Projection.fromJson(fields.get("disable").?),
        });
        const actual = frontmatter(a, input) catch |err| {
            std.debug.print("Pi YAML vector: {s}\n", .{v.get("case").?.string});
            return err;
        };
        const got = try Projection.summary(a, actual);
        // The hash-pinned oracle supplies the expected multi-field snapshot.
        (@import("ohsnap"){}).snap(@src(), try std.fmt.allocPrint(a, "[]const u8\n  \"{s}\"", .{want})).expectEqual(got) catch |err| {
            std.debug.print("Pi YAML vector: {s}\n", .{v.get("case").?.string});
            return err;
        };
    }
}

pub const Error = error{ OutOfMemory, InvalidYaml, UnsupportedSkillYaml, SkillYamlLimitExceeded };
const max_bytes = 4 * 1024 * 1024;
const max_nodes = 8192;
const max_depth = 32;

pub const Value = union(enum) {
    /// The key is not in the mapping.
    absent,
    string: []const u8,
    boolean: bool,
    /// Present, but not a string or a boolean: null, a number, a sequence, a mapping.
    other,
};

pub const Fields = struct {
    name: Value = .absent,
    description: Value = .absent,
    disable_model_invocation: Value = .absent,
};

fn isBlank(line: []const u8) bool {
    for (line) |byte| if (byte != ' ' and byte != '\t') return false;
    return true;
}

fn indentOf(line: []const u8) usize {
    var at: usize = 0;
    while (at < line.len and line[at] == ' ') at += 1;
    return at;
}

fn trimBoth(text: []const u8) []const u8 {
    return std.mem.trim(u8, text, " \t");
}

fn isComment(line: []const u8) bool {
    const t = std.mem.trimStart(u8, line, " \t");
    return t.len > 0 and t[0] == '#';
}

pub const Parsed = struct { fields: Fields, body: []const u8 };

/// `frontmatter(content)`: Pi's `parseFrontmatter(content).frontmatter`, for the three keys.
pub fn frontmatter(alloc: Allocator, content: []const u8) Error!Fields {
    return (try parse(alloc, content)).fields;
}

/// Parse metadata and invocation text together. utils/frontmatter.js:3-24 normalizes
/// BOM/newlines and trims the body only when it finds a closing frontmatter fence.
/// Returned strings belong to the caller's arena, just like frontmatter().
pub fn parse(alloc: Allocator, content: []const u8) Error!Parsed {
    if (content.len > max_bytes) return error.SkillYamlLimitExceeded;
    var normal: std.ArrayList(u8) = .empty;
    var at: usize = if (std.mem.startsWith(u8, content, "\xEF\xBB\xBF")) 3 else 0;
    while (at < content.len) : (at += 1) {
        const byte = content[at];
        if (byte == '\r') {
            if (at + 1 < content.len and content[at + 1] == '\n') at += 1;
            try normal.append(alloc, '\n');
        } else try normal.append(alloc, byte);
    }
    const text = normal.items;
    if (!std.mem.startsWith(u8, text, "---")) return .{ .fields = .{}, .body = text };
    const end = std.mem.indexOfPos(u8, text, 3, "\n---") orelse return .{ .fields = .{}, .body = text };
    // `slice(4, end)` is empty when the closing fence starts before index 4.
    const yaml_text = if (end > 4) text[4..end] else "";
    for (yaml_text) |ch| {
        if ((ch < 0x20 and ch != 0 and ch != '\n' and ch != '\t') or ch == 0x7f) return error.InvalidYaml;
    }
    return .{
        .fields = if (yaml_text.len == 0) .{} else try mapping(alloc, yaml_text),
        .body = jstext.trim(text[end + 4 ..]),
    };
}

fn mapping(alloc: Allocator, yaml_text: []const u8) Error!Fields {
    var ctx: Context = .{ .alloc = alloc, .source_end = @intFromPtr(yaml_text.ptr) + yaml_text.len };
    var fields: Fields = .{};
    var text = std.mem.trim(u8, yaml_text, " \t\n");
    while (std.mem.startsWith(u8, text, "#")) {
        const end = std.mem.indexOfScalar(u8, text, '\n') orelse return fields;
        text = std.mem.trimStart(u8, text[end + 1 ..], " \t\n");
    }
    if (text.len == 0) return fields;
    // Bounded document-level map property. Other collection properties still refuse.
    // Keep the untrimmed scalar tail: keep-chomping depends on its final line break.
    var document = yaml_text;
    const map_tags = [_][]const u8{ "!!map", "!<tag:yaml.org,2002:map>" };
    for (map_tags) |tag| {
        if (!std.mem.startsWith(u8, text, tag)) continue;
        if (text.len > tag.len and std.mem.indexOfScalar(u8, " \t\n", text[tag.len]) == null) continue;
        const offset = @intFromPtr(text.ptr) - @intFromPtr(yaml_text.ptr) + tag.len;
        document = std.mem.trimStart(u8, yaml_text[offset..], " \t\n");
        text = std.mem.trim(u8, document, " \t\n");
        if (text.len == 0) return fields;
        if (text[0] == '[' or !hasKeyColon(text) and text[0] != '{') return error.InvalidYaml;
        break;
    }
    if (text[0] == '{' or text[0] == '[') {
        var flow: Flow = .{ .ctx = &ctx, .text = text };
        _ = try flow.node(0, &fields);
        try flow.finish();
    } else {
        try ctx.blockMap(try splitLines(alloc, document), 0, &fields);
    }
    try ctx.checkAliases();
    return fields;
}

fn splitLines(alloc: Allocator, text: []const u8) Error![]const []const u8 {
    var lines: std.ArrayList([]const u8) = .empty;
    var split = std.mem.splitScalar(u8, text, '\n');
    while (split.next()) |line| {
        if (lines.items.len == max_nodes) return error.SkillYamlLimitExceeded;
        try lines.append(alloc, line);
    }
    return lines.items;
}

fn assign(fields: ?*Fields, key: []const u8, value: Value) void {
    const f = fields orelse return;
    const Field = enum { name, description, disable };
    const keys = std.StaticStringMap(Field).initComptime(.{
        .{ "name", .name }, .{ "description", .description }, .{ "disable-model-invocation", .disable },
    });
    switch (keys.get(key) orelse return) {
        .name => f.name = value,
        .description => f.description = value,
        .disable => f.disable_model_invocation = value,
    }
}

const Tag = enum { str, int, float, bool, nil };
const tags = std.StaticStringMap(Tag).initComptime(.{
    .{ "!!str", .str }, .{ "!!int", .int }, .{ "!!float", .float }, .{ "!!bool", .bool }, .{ "!!null", .nil },
    .{ "!<tag:yaml.org,2002:str>", .str }, .{ "!<tag:yaml.org,2002:int>", .int },
    .{ "!<tag:yaml.org,2002:float>", .float }, .{ "!<tag:yaml.org,2002:bool>", .bool },
    .{ "!<tag:yaml.org,2002:null>", .nil }, .{ "!", .str },
});
// A compact conversion trace, not expanded YAML values. An anchor's source is
// the half-open event range containing its scalar/key leaves and alias nodes.
// This retains the full source shape for getAliasCount without allocating an AST.
const AliasEvent = union(enum) { scalar, anchor: usize, alias: usize };
const Anchor = struct {
    name: []const u8,
    value: ?Value = null,
    start: usize,
    end: usize = 0,
    registered: bool = false,
    count: usize = 1,
    alias_count: usize = 0,
};
const Props = struct { rest: []const u8, tag: ?Tag = null, anchor: ?usize = null };

const Context = struct {
    alloc: Allocator,
    source_end: usize,
    anchors: std.ArrayList(Anchor) = .empty,
    events: std.ArrayList(AliasEvent) = .empty,
    nodes: usize = 0,

    fn event(self: *Context, item: AliasEvent) Error!void {
        // At most one leaf and one anchor per parsed node, plus mapping keys.
        if (self.events.items.len == 3 * max_nodes) return error.SkillYamlLimitExceeded;
        try self.events.append(self.alloc, item);
    }

    fn scalar(self: *Context) Error!void {
        try self.event(.scalar);
    }

    fn leaf(self: *Context, value: Value) Error!Value {
        try self.scalar();
        return value;
    }

    // yaml 2.9.0 dist/nodes/toJS.js: anchors register with count=1.
    // dist/nodes/Alias.js: increment count, lazily cache source weight, then
    // reject count*weight > 100. Collections use max, not sum, of children;
    // alias leaves read the target's CURRENT count*cached weight. Never expand.
    fn checkAliases(self: *Context) Error!void {
        for (self.events.items) |item| switch (item) {
            .scalar => {},
            .anchor => |i| self.anchors.items[i].registered = true,
            .alias => |i| {
                const target = &self.anchors.items[i];
                if (!target.registered) return error.InvalidYaml;
                target.count = @min(101, target.count + 1);
                if (target.alias_count == 0) {
                    var weight: usize = 0;
                    for (self.events.items[target.start..target.end]) |child| {
                        const n: usize = switch (child) {
                            .scalar => 1,
                            .anchor => 0,
                            .alias => |j| if (self.anchors.items[j].registered)
                                @min(101, self.anchors.items[j].count * self.anchors.items[j].alias_count) else 0,
                        };
                        weight = @max(weight, n);
                    }
                    target.alias_count = weight;
                }
                // Saturating each factor at 101 is exact for this >100 predicate,
                // including zero-weight empty collections, and cannot overflow.
                if (target.count * target.alias_count > 100) return error.InvalidYaml;
            },
        };
    }

    fn step(self: *Context, depth: usize) Error!void {
        if (depth > max_depth or self.nodes == max_nodes) return error.SkillYamlLimitExceeded;
        self.nodes += 1;
    }

    fn properties(self: *Context, text: []const u8) Error!Props {
        var p: Props = .{ .rest = trimStartBlank(text) };
        while (p.rest.len > 0 and (p.rest[0] == '!' or p.rest[0] == '&')) {
            // Commas inside a verbatim tag URI are not flow separators. Keep the
            // complete property for the core-tag allow-list; never split its URI.
            const token_end = if (std.mem.startsWith(u8, p.rest, "!<")) verbatim: {
                const end = (std.mem.indexOfScalar(u8, p.rest, '>') orelse return error.InvalidYaml) + 1;
                if (end < p.rest.len and std.mem.indexOfScalar(u8, " \t\n,[]{}", p.rest[end]) == null) return error.InvalidYaml;
                break :verbatim end;
            } else std.mem.indexOfAny(u8, p.rest, " \t\n,[]{}") orelse p.rest.len;
            const token = p.rest[0..token_end];
            if (token[0] == '!') {
                if (p.tag != null) return error.InvalidYaml;
                p.tag = tags.get(token) orelse return error.UnsupportedSkillYaml;
            } else {
                if (token.len == 1 or p.anchor != null) return error.InvalidYaml;
                p.anchor = self.anchors.items.len;
                if (p.anchor.? == max_nodes) return error.SkillYamlLimitExceeded;
                const id = p.anchor.?;
                try self.event(.{ .anchor = id });
                try self.anchors.append(self.alloc, .{ .name = token[1..], .start = self.events.items.len });
            }
            p.rest = std.mem.trimStart(u8, p.rest[token_end..], " \t\n");
        }
        return p;
    }

    fn remember(self: *Context, p: Props, value: Value) void {
        if (p.anchor) |i| {
            self.anchors.items[i].value = value;
            self.anchors.items[i].end = self.events.items.len;
        }
    }

    fn alias(self: *Context, token: []const u8) Error!Value {
        var at = self.anchors.items.len;
        while (at > 0) {
            at -= 1;
            const anchor = self.anchors.items[at];
            if (std.mem.eql(u8, anchor.name, token)) {
                const value = anchor.value orelse return error.UnsupportedSkillYaml;
                try self.event(.{ .alias = at });
                return value;
            }
        }
        return error.InvalidYaml; // yaml rejects an unresolved/forward alias.
    }

    fn blockMap(self: *Context, all: []const []const u8, depth: usize, fields: ?*Fields) Error!void {
        try self.step(depth);
        var seen: std.ArrayList([]const u8) = .empty;
        var boolean_keys: [2]bool = .{ false, false };
        var number_keys: std.ArrayList(f64) = .empty;
        var base: ?usize = null;
        var at: usize = 0;
        while (at < all.len) {
            const line = all[at];
            if (isBlank(line) or isComment(line)) { at += 1; continue; }
            const indent = indentOf(line);
            if (base == null) base = indent;
            if (indent != base.?) return error.InvalidYaml;
            const body = line[indent..];
            if (body[0] == '\t') return error.InvalidYaml;
            if (std.mem.indexOfScalar(u8, "?&*!%[{", body[0]) != null) return error.UnsupportedSkillYaml;
            const entry = (try splitKey(self.alloc, body)) orelse {
                if (seen.items.len != 0 or number_keys.items.len != 0 or boolean_keys[0] or boolean_keys[1]) return error.InvalidYaml;
                // Scalar/sequence documents have no skill fields, but validate their syntax.
                if (isSequence(body)) {
                    try self.blockSequence(all[at..], depth + 1);
                } else {
                    _ = try self.node(body, all[at + 1 ..], base.?, depth + 1);
                }
                return;
            };
            // Boolean keys cannot denote one of the three consumed fields. Track
            // their typed identity separately (true and "true" are distinct YAML keys).
            const key_value = if (body[0] == '"' or body[0] == '\'') Value{ .string = entry.key } else resolvePlain(entry.key);
            switch (key_value) {
                .boolean => |b| {
                    const bit: usize = @intFromBool(b);
                    if (boolean_keys[bit]) return error.InvalidYaml;
                    boolean_keys[bit] = true;
                },
                .string => {
                    for (seen.items) |key| if (std.mem.eql(u8, key, entry.key)) return error.InvalidYaml;
                    try seen.append(self.alloc, entry.key);
                },
                .other => {
                    // Finite decimal keys resolve to JS numbers, so 01 and 1
                    // are duplicates even though their source spellings differ.
                    // Null, base-prefixed and non-finite keys remain explicit refusals.
                    if (!isNumber(entry.key) or std.mem.startsWith(u8, entry.key, "0x") or
                        std.mem.startsWith(u8, entry.key, "0o")) return error.UnsupportedSkillYaml;
                    const number = std.fmt.parseFloat(f64, entry.key) catch return error.UnsupportedSkillYaml;
                    if (!std.math.isFinite(number)) return error.UnsupportedSkillYaml;
                    for (number_keys.items) |earlier| if (earlier == number) return error.InvalidYaml;
                    try number_keys.append(self.alloc, number);
                },
                .absent => return error.UnsupportedSkillYaml,
            }
            var end = at + 1;
            while (end < all.len) : (end += 1) {
                const next = all[end];
                if (isBlank(next)) continue;
                const next_indent = indentOf(next);
                if (next_indent > base.?) continue;
                if (next_indent == base.? and isSequence(next[next_indent..])) continue;
                break;
            }
            try self.step(depth + 1); // A mapping key is a node, not free syntax.
            try self.scalar(); // Mapping keys are scalar leaves in getAliasCount.
            const value = try self.node(trimStartBlank(entry.rest), all[at + 1 .. end], base.?, depth + 1);
            assign(fields, entry.key, value);
            at = end;
        }
    }

    fn blockSequence(self: *Context, all: []const []const u8, depth: usize) Error!void {
        try self.step(depth);
        var at: usize = 0;
        while (at < all.len) {
            if (isBlank(all[at]) or isComment(all[at])) { at += 1; continue; }
            const base = indentOf(all[at]);
            const body = all[at][base..];
            if (!isSequence(body)) return error.UnsupportedSkillYaml;
            var end = at + 1;
            while (end < all.len and (isBlank(all[end]) or indentOf(all[end]) > base)) end += 1;
            const rest = trimStartBlank(body[1..]);
            // Compact block maps inside sequences need a different indentation context.
            if (hasKeyColon(rest)) return error.UnsupportedSkillYaml;
            _ = try self.node(rest, all[at + 1 .. end], base, depth + 1);
            at = end;
        }
    }

    fn node(self: *Context, text: []const u8, cont: []const []const u8, base: usize, depth: usize) Error!Value {
        try self.step(depth);
        const p = try self.properties(text);
        const rest = p.rest;
        if (isSequence(rest)) return error.InvalidYaml; // A block sequence cannot start inline after a key.
        var value: Value = undefined;
        if (rest.len == 0 or rest[0] == '#') {
            var first: usize = 0;
            while (first < cont.len and (isBlank(cont[first]) or isComment(cont[first]))) first += 1;
            if (first == cont.len) {
                value = try self.leaf(if (p.tag != null) .{ .string = "" } else .other);
            } else if (isSequence(trimBoth(cont[first]))) {
                try self.blockSequence(cont[first..], depth + 1);
                value = .other;
            } else if (hasKeyColon(trimBoth(cont[first]))) {
                try self.blockMap(cont[first..], depth + 1, null);
                value = .other;
            } else {
                const next = trimBoth(cont[first]);
                value = if (p.tag == null) try self.node(next, cont[first + 1 ..], base, depth + 1) else switch (next[0]) {
                    '|', '>' => try self.leaf(try blockScalar(self.alloc, next, cont[first + 1 ..], base, self.source_end)),
                    '"', '\'' => try self.leaf(try quotedScalar(self.alloc, next, cont[first + 1 ..])),
                    '!', '&', '*', '[', '{' => return error.UnsupportedSkillYaml,
                    else => try self.leaf(try plainScalar(self.alloc, next, cont[first + 1 ..], true)),
                };
            }
        } else value = switch (rest[0]) {
            '|', '>' => try self.leaf(try blockScalar(self.alloc, rest, cont, base, self.source_end)),
            '"', '\'' => try self.leaf(try quotedScalar(self.alloc, rest, cont)),
            '[', '{' => blk: {
                const joined = try joinContinuation(self.alloc, rest, cont);
                var flow: Flow = .{ .ctx = self, .text = joined };
                const v = try flow.node(depth + 1, null);
                try flow.finish();
                break :blk v;
            },
            '*' => blk: {
                if (p.tag != null or p.anchor != null) return error.InvalidYaml;
                for (cont) |line| if (!isBlank(line) and !isComment(line)) return error.InvalidYaml;
                const token = stripComment(rest);
                if (std.mem.indexOfAny(u8, token, " \t,[]{}") != null) return error.InvalidYaml;
                break :blk try self.alias(token[1..]);
            },
            '@', '`', ']', '}', ',' => return error.InvalidYaml,
            '?', '%' => return error.UnsupportedSkillYaml,
            else => try self.leaf(try plainScalar(self.alloc, rest, cont, p.tag != null)),
        };
        if (p.tag) |tag| value = try applyTag(tag, value);
        self.remember(p, value);
        return value;
    }
};

fn isSequence(body: []const u8) bool {
    return std.mem.eql(u8, body, "-") or std.mem.startsWith(u8, body, "- ") or std.mem.startsWith(u8, body, "-\t");
}

fn joinContinuation(alloc: Allocator, rest: []const u8, cont: []const []const u8) Error![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    try out.appendSlice(alloc, rest);
    for (cont) |line| { try out.append(alloc, '\n'); try out.appendSlice(alloc, line); }
    return out.items;
}

// R8's installed yaml 2.9.0 vectors invalid-{int,bool,float}-cast show that
// a supported scalar tag with no matching resolver retains the scalar string.
// This is not a fallback for unknown tags or unsupported collection shapes.
fn applyTag(tag: Tag, value: Value) Error!Value {
    const text = switch (value) {
        .string => |s| s,
        else => return error.UnsupportedSkillYaml,
    };
    const signed = if (text.len > 0 and (text[0] == '+' or text[0] == '-')) text[1..] else text;
    return switch (tag) {
        .str => value,
        .bool => switch (resolvePlain(text)) { .boolean => |b| .{ .boolean = b }, else => value },
        .int => if (allDigits(signed, .dec) or
            (std.mem.startsWith(u8, text, "0o") and allDigits(text[2..], .oct)) or
            (std.mem.startsWith(u8, text, "0x") and allDigits(text[2..], .hex))) .other else value,
        .float => if (text.len > 0 and isNumber(text)) .other else value,
        .nil => if (text.len == 0 or std.mem.eql(u8, text, "~") or std.mem.eql(u8, text, "null") or
            std.mem.eql(u8, text, "Null") or std.mem.eql(u8, text, "NULL")) .other else value,
    };
}

fn trimStartBlank(text: []const u8) []const u8 {
    return std.mem.trimStart(u8, text, " \t");
}

const Entry = struct { key: []const u8, rest: []const u8 };

/// `key: rest` of a mapping line; null when the line has no `key:`.
fn splitKey(alloc: Allocator, body: []const u8) Error!?Entry {
    if (body.len == 0) return null;
    if (body[0] == '"' or body[0] == '\'') {
        var key: std.ArrayList(u8) = .empty;
        const closed = (try scanQuoted(alloc, &key, body[1..], body[0] == '"')) orelse return null;
        const after = std.mem.trimStart(u8, body[1 + closed ..], " \t");
        if (after.len == 0 or after[0] != ':') return null;
        if (after.len > 1 and after[1] != ' ' and after[1] != '\t') return null;
        return .{ .key = key.items, .rest = after[1..] };
    }
    var at: usize = 0;
    while (std.mem.indexOfScalarPos(u8, body, at, ':')) |colon| {
        if (colon + 1 == body.len or body[colon + 1] == ' ' or body[colon + 1] == '\t') {
            return .{ .key = std.mem.trimEnd(u8, body[0..colon], " \t"), .rest = body[colon + 1 ..] };
        }
        at = colon + 1;
    }
    return null;
}

/// Does the text contain `: ` or end with `:` (a mapping inside a plain scalar)?
fn hasKeyColon(text: []const u8) bool {
    if (std.mem.endsWith(u8, text, ":")) return true;
    return std.mem.indexOf(u8, text, ": ") != null or std.mem.indexOf(u8, text, ":\t") != null;
}

/// A plain scalar ends at ` #`; the comment is not part of it.
fn stripComment(text: []const u8) []const u8 {
    var at: usize = 0;
    while (std.mem.indexOfScalarPos(u8, text, at, '#')) |hash| {
        if (hash == 0 or text[hash - 1] == ' ' or text[hash - 1] == '\t') return std.mem.trimEnd(u8, text[0..hash], " \t");
        at = hash + 1;
    }
    return std.mem.trimEnd(u8, text, " \t");
}

fn plainScalar(alloc: Allocator, rest: []const u8, cont: []const []const u8, force_string: bool) Error!Value {
    const first = stripComment(rest);
    if (hasKeyColon(first)) return error.InvalidYaml;
    var out: std.ArrayList(u8) = .empty;
    try out.appendSlice(alloc, first);
    var continued = false;
    // A comment after the first line ends the scalar there.
    var stopped = first.len != std.mem.trimEnd(u8, rest, " \t").len;
    var blanks: usize = 0;
    for (cont) |raw| {
        if (isBlank(raw)) {
            blanks += 1;
            continue;
        }
        const line = trimBoth(raw);
        if (stopped) {
            if (line[0] != '#') return error.InvalidYaml;
            continue;
        }
        if (line[0] == '#') {
            stopped = true;
            continue;
        }
        const piece = stripComment(line);
        if (hasKeyColon(piece)) return error.InvalidYaml;
        if (blanks == 0) {
            try out.append(alloc, ' ');
        } else {
            try out.appendNTimes(alloc, '\n', blanks);
        }
        blanks = 0;
        try out.appendSlice(alloc, piece);
        continued = true;
        if (piece.len != line.len) stopped = true;
    }
    if (continued or force_string) return .{ .string = out.items };
    return resolvePlain(out.items);
}

/// The core schema's reading of a single-line plain scalar.
fn resolvePlain(text: []const u8) Value {
    if (text.len == 0) return .other;
    const nulls = [_][]const u8{ "~", "null", "Null", "NULL" };
    for (nulls) |candidate| if (std.mem.eql(u8, text, candidate)) return .other;
    for ([_][]const u8{ "true", "True", "TRUE" }) |candidate| if (std.mem.eql(u8, text, candidate)) return .{ .boolean = true };
    for ([_][]const u8{ "false", "False", "FALSE" }) |candidate| if (std.mem.eql(u8, text, candidate)) return .{ .boolean = false };
    if (isNumber(text)) return .other;
    return .{ .string = text };
}

fn allDigits(text: []const u8, comptime set: enum { dec, oct, hex }) bool {
    if (text.len == 0) return false;
    for (text) |byte| {
        const ok = switch (set) {
            .dec => byte >= '0' and byte <= '9',
            .oct => byte >= '0' and byte <= '7',
            .hex => std.ascii.isHex(byte),
        };
        if (!ok) return false;
    }
    return true;
}

fn isNumber(text: []const u8) bool {
    if (std.mem.startsWith(u8, text, "0o")) return allDigits(text[2..], .oct);
    if (std.mem.startsWith(u8, text, "0x")) return allDigits(text[2..], .hex);
    var body = text;
    if (body[0] == '-' or body[0] == '+') body = body[1..];
    if (std.mem.eql(u8, body, ".inf") or std.mem.eql(u8, body, ".Inf") or std.mem.eql(u8, body, ".INF")) return true;
    if (std.mem.eql(u8, text, ".nan") or std.mem.eql(u8, text, ".NaN") or std.mem.eql(u8, text, ".NAN")) return true;
    // [0-9]+ (\.[0-9]*)? | \.[0-9]+, then an optional exponent.
    var at: usize = 0;
    var digits: usize = 0;
    while (at < body.len and body[at] >= '0' and body[at] <= '9') : (at += 1) digits += 1;
    var fraction: usize = 0;
    if (at < body.len and body[at] == '.') {
        at += 1;
        while (at < body.len and body[at] >= '0' and body[at] <= '9') : (at += 1) fraction += 1;
    }
    if (digits == 0 and fraction == 0) return false;
    if (digits == 0 and body[0] != '.') return false;
    if (at < body.len and (body[at] == 'e' or body[at] == 'E')) {
        var exp = at + 1;
        if (exp < body.len and (body[exp] == '-' or body[exp] == '+')) exp += 1;
        const exp_start = exp;
        while (exp < body.len and body[exp] >= '0' and body[exp] <= '9') : (exp += 1) {}
        if (exp == exp_start) return false;
        at = exp;
    }
    return at == body.len;
}

/// Scan the inside of a quoted scalar on one line, appending its text to `out`. Returns the
/// number of bytes consumed up to and including the closing quote, or null when the line ends
/// first.
fn scanQuoted(alloc: Allocator, out: *std.ArrayList(u8), text: []const u8, double: bool) Error!?usize {
    var at: usize = 0;
    while (at < text.len) {
        const byte = text[at];
        if (double) {
            if (byte == '"') return at + 1;
            if (byte == '\\') {
                at += 1;
                if (at >= text.len) return null; // an escaped line break: the caller folds
                at = try escape(alloc, out, text, at);
                continue;
            }
            if (byte == ' ' or byte == '\t') {
                const start = at;
                while (at < text.len and (text[at] == ' ' or text[at] == '\t')) at += 1;
                // resolve-flow-scalar.js trims source whitespace before a physical
                // newline, NOT whitespace produced by an escape such as \\t/\\x20.
                if (at < text.len) try out.appendSlice(alloc, text[start..at]);
                continue;
            }
        } else if (byte == '\'') {
            if (at + 1 < text.len and text[at + 1] == '\'') {
                try out.append(alloc, '\'');
                at += 2;
                continue;
            }
            return at + 1;
        }
        try out.append(alloc, byte);
        at += 1;
    }
    return null;
}

/// The escape sequence whose letter is `text[at]`; returns the index after it.
fn escape(alloc: Allocator, out: *std.ArrayList(u8), text: []const u8, at: usize) Error!usize {
    const letter = text[at];
    const simple: ?u8 = switch (letter) {
        '0' => 0,
        'a' => 7,
        'b' => 8,
        't', '\t' => 9,
        'n' => 10,
        'v' => 11,
        'f' => 12,
        'r' => 13,
        'e' => 27,
        ' ' => ' ',
        '"' => '"',
        '/' => '/',
        '\\' => '\\',
        else => null,
    };
    if (simple) |byte| {
        try out.append(alloc, byte);
        return at + 1;
    }
    const special: ?u21 = switch (letter) {
        'N' => 0x85,
        '_' => 0xA0,
        'L' => 0x2028,
        'P' => 0x2029,
        else => null,
    };
    var code: u21 = undefined;
    var next = at + 1;
    if (special) |value| {
        code = value;
    } else {
        const digits: usize = switch (letter) {
            'x' => 2,
            'u' => 4,
            'U' => 8,
            else => return error.InvalidYaml,
        };
        if (next + digits > text.len) return error.InvalidYaml;
        const value = std.fmt.parseInt(u32, text[next .. next + digits], 16) catch return error.InvalidYaml;
        code = std.math.cast(u21, value) orelse return error.InvalidYaml;
        next += digits;
    }
    var buffer: [4]u8 = undefined;
    const width = std.unicode.utf8Encode(code, &buffer) catch return error.InvalidYaml;
    try out.appendSlice(alloc, buffer[0..width]);
    return next;
}

fn quotedScalar(alloc: Allocator, rest: []const u8, cont: []const []const u8) Error!Value {
    const double = rest[0] == '"';
    var out: std.ArrayList(u8) = .empty;
    var protected: usize = 0; // output bytes that end-of-line trimming must keep
    var line: []const u8 = rest[1..];
    var index: usize = 0;
    while (true) {
        const closed = try scanQuoted(alloc, &out, line, double);
        if (closed) |used| {
            const tail = trimBoth(line[used..]);
            if (tail.len != 0 and tail[0] != '#') return error.InvalidYaml;
            for (cont[index..]) |extra| if (!isBlank(extra) and !isComment(extra)) return error.InvalidYaml;
            return .{ .string = out.items };
        }
        // The line ended inside the quotes. An escaped line break drops the break and the
        // next line's indentation; any other break folds to one space (blank lines: newlines).
        const escaped_break = double and escapedAtEnd(line);
        if (!double) {
            // Single quotes cannot decode whitespace escapes. Double-quoted raw
            // whitespace was trimmed by scanQuoted, before decoding can obscure it.
            while (out.items.len > protected and (out.items[out.items.len - 1] == ' ' or out.items[out.items.len - 1] == '\t')) _ = out.pop();
        }
        var blanks: usize = 0;
        while (index < cont.len and isBlank(cont[index])) : (index += 1) blanks += 1;
        if (index == cont.len) return error.InvalidYaml;
        if (!escaped_break) {
            if (blanks == 0) {
                try out.append(alloc, ' ');
            } else {
                try out.appendNTimes(alloc, '\n', blanks);
            }
        } else if (blanks > 0) {
            try out.appendNTimes(alloc, '\n', blanks);
        }
        protected = out.items.len;
        line = std.mem.trimStart(u8, cont[index], " \t");
        index += 1;
    }
}

/// Does the line end with a backslash that starts an escape (an odd run of backslashes)?
fn escapedAtEnd(line: []const u8) bool {
    var count: usize = 0;
    var at = line.len;
    while (at > 0 and line[at - 1] == '\\') : (at -= 1) count += 1;
    return count % 2 == 1;
}

/// Flow nodes are parsed, not merely skipped: anchors in unused collections can be
/// referenced by a skill field later. No alias expansion or collection allocation needed.
const Flow = struct {
    ctx: *Context,
    text: []const u8,
    at: usize = 0,

    fn space(self: *Flow) void {
        while (self.at < self.text.len) {
            switch (self.text[self.at]) {
                ' ', '\t', '\n' => self.at += 1,
                '#' => {
                    while (self.at < self.text.len and self.text[self.at] != '\n') self.at += 1;
                },
                else => return,
            }
        }
    }

    fn finish(self: *Flow) Error!void {
        self.space();
        if (self.at != self.text.len) return error.InvalidYaml;
    }

    fn quote(self: *Flow) Error!Value {
        const start = self.at;
        const q = self.text[self.at];
        self.at += 1;
        while (self.at < self.text.len) {
            const ch = self.text[self.at];
            self.at += 1;
            if (ch == '\\' and q == '"') {
                if (self.at == self.text.len) return error.InvalidYaml;
                self.at += 1;
            } else if (ch == q) {
                if (q == '\'' and self.at < self.text.len and self.text[self.at] == '\'') {
                    self.at += 1;
                } else {
                    const lines = try splitLines(self.ctx.alloc, self.text[start..self.at]);
                    return quotedScalar(self.ctx.alloc, lines[0], lines[1..]);
                }
            }
        }
        return error.InvalidYaml;
    }

    fn key(self: *Flow) Error![]const u8 {
        self.space();
        if (self.at == self.text.len) return error.InvalidYaml;
        const ch = self.text[self.at];
        if (std.mem.indexOfScalar(u8, "?&*!{[", ch) != null) return error.UnsupportedSkillYaml;
        if (ch == '"' or ch == '\'') return (try self.quote()).string;
        const start = self.at;
        while (self.at < self.text.len and self.text[self.at] != ':') : (self.at += 1) {
            if (std.mem.indexOfScalar(u8, ",{}[]\n", self.text[self.at]) != null) return error.UnsupportedSkillYaml;
        }
        // With a plain key, `name:demo` can be the whole key, not name -> demo.
        // Refuse that compact spelling instead of fabricating a recognized field.
        if (self.at + 1 < self.text.len and std.mem.indexOfScalar(u8, " \t\n,}", self.text[self.at + 1]) == null) return error.UnsupportedSkillYaml;
        const text = trimBoth(self.text[start..self.at]);
        if (text.len == 0 or resolvePlain(text) != .string) return error.UnsupportedSkillYaml;
        return text;
    }

    fn node(self: *Flow, depth: usize, fields: ?*Fields) Error!Value {
        try self.ctx.step(depth);
        self.space();
        const start = self.at;
        const p = try self.ctx.properties(self.text[start..]);
        self.at = self.text.len - p.rest.len;
        self.space();
        var value: Value = .other;
        if (self.at == self.text.len) return error.InvalidYaml;
        switch (self.text[self.at]) {
            '[', '{' => {
                const map = self.text[self.at] == '{';
                const close: u8 = if (map) '}' else ']';
                self.at += 1;
                var seen: std.ArrayList([]const u8) = .empty;
                self.space();
                while (self.at < self.text.len and self.text[self.at] != close) {
                    const k = if (map) key_node: {
                        try self.ctx.step(depth + 1);
                        break :key_node try self.key();
                    } else "";
                    if (map) {
                        for (seen.items) |earlier| if (std.mem.eql(u8, earlier, k)) return error.InvalidYaml;
                        try seen.append(self.ctx.alloc, k);
                        try self.ctx.scalar();
                        self.space();
                        if (self.at == self.text.len or self.text[self.at] != ':') return error.InvalidYaml;
                        self.at += 1;
                    }
                    self.space();
                    // A missing flow mapping value is still a null node: charge its
                    // node/depth budget just as node() does for an explicit value.
                    const item: Value = if (map and self.at < self.text.len and
                        (self.text[self.at] == ',' or self.text[self.at] == close)) implicit_null: {
                        try self.ctx.step(depth + 1);
                        try self.ctx.scalar();
                        break :implicit_null .other;
                    } else try self.node(depth + 1, null);
                    if (map) assign(fields, k, item);
                    self.space();
                    if (self.at == self.text.len) return error.InvalidYaml;
                    if (self.text[self.at] == close) break;
                    if (self.text[self.at] != ',') return error.InvalidYaml;
                    self.at += 1;
                    self.space();
                }
                if (self.at == self.text.len) return error.InvalidYaml;
                self.at += 1;
            },
            '"', '\'' => value = try self.ctx.leaf(try self.quote()),
            '*' => {
                if (p.tag != null or p.anchor != null) return error.InvalidYaml;
                self.at += 1;
                const alias_start = self.at;
                while (self.at < self.text.len and std.mem.indexOfScalar(u8, " \t\n,[]{}", self.text[self.at]) == null) self.at += 1;
                value = try self.ctx.alias(self.text[alias_start..self.at]);
            },
            '|', '>', '@', '`' => return error.InvalidYaml,
            '?', '%' => return error.UnsupportedSkillYaml,
            ',', ']', '}' => return error.InvalidYaml,
            else => {
                if (isSequence(self.text[self.at..])) return error.InvalidYaml;
                const scalar_start = self.at;
                while (self.at < self.text.len) : (self.at += 1) {
                    const ch = self.text[self.at];
                    if (std.mem.indexOfScalar(u8, ",]}", ch) != null) break;
                    if (ch == '#' and (self.at == scalar_start or std.ascii.isWhitespace(self.text[self.at - 1]))) break;
                    if (ch == '[' or ch == '{') return error.InvalidYaml;
                    if (ch == ':' and (self.at + 1 == self.text.len or std.ascii.isWhitespace(self.text[self.at + 1]))) return error.UnsupportedSkillYaml;
                }
                const lines = try splitLines(self.ctx.alloc, self.text[scalar_start..self.at]);
                value = try self.ctx.leaf(try plainScalar(self.ctx.alloc, lines[0], lines[1..], p.tag != null));
            },
        }
        if (p.tag) |tag| value = try applyTag(tag, value);
        self.ctx.remember(p, value);
        return value;
    }
};

fn isMoreIndented(line: []const u8) bool {
    return line.len > 0 and (line[0] == ' ' or line[0] == '\t');
}

/// `|` and `>` scalars with Pi's (YAML's) indentation and chomping rules.
fn blockScalar(alloc: Allocator, rest: []const u8, cont: []const []const u8, base: usize, source_end: usize) Error!Value {
    const folded = rest[0] == '>';
    var chomp: u8 = 'c';
    var explicit: ?usize = null;
    var at: usize = 1;
    while (at < rest.len and at < 3) : (at += 1) {
        const byte = rest[at];
        if (byte == '-' or byte == '+') {
            if (chomp != 'c') return error.InvalidYaml;
            chomp = byte;
        } else if (byte >= '1' and byte <= '9') {
            if (explicit != null) return error.InvalidYaml;
            explicit = byte - '0';
        } else break;
    }
    const header_tail = trimBoth(rest[at..]);
    if (header_tail.len != 0 and header_tail[0] != '#') return error.InvalidYaml;

    var content_indent: usize = 0;
    if (explicit) |digit| {
        content_indent = base + digit;
    } else {
        for (cont) |line| {
            if (isBlank(line)) continue;
            content_indent = indentOf(line);
            break;
        }
    }

    var text_lines: std.ArrayList([]const u8) = .empty;
    var index: usize = 0;
    while (index < cont.len) : (index += 1) {
        const line = cont[index];
        if (isBlank(line) and line.len <= content_indent) {
            try text_lines.append(alloc, "");
            continue;
        }
        if (content_indent == 0 or indentOf(line) < content_indent) break;
        try text_lines.append(alloc, line[content_indent..]);
    }
    for (cont[index..]) |extra| if (!isBlank(extra) and !isComment(extra)) return error.InvalidYaml;

    var trailing: usize = 0;
    while (trailing < text_lines.items.len and text_lines.items[text_lines.items.len - 1 - trailing].len == 0) trailing += 1;
    const body_lines = text_lines.items[0 .. text_lines.items.len - trailing];

    var out: std.ArrayList(u8) = .empty;
    if (!folded) {
        for (body_lines, 0..) |line, i| {
            if (i > 0) try out.append(alloc, '\n');
            try out.appendSlice(alloc, line);
        }
    } else {
        var blanks: usize = 0;
        var previous: ?[]const u8 = null;
        for (body_lines) |line| {
            if (line.len == 0) {
                blanks += 1;
                continue;
            }
            if (previous) |before| {
                const more = isMoreIndented(line) or isMoreIndented(before);
                if (blanks == 0) {
                    try out.append(alloc, if (more) '\n' else ' ');
                } else {
                    try out.appendNTimes(alloc, '\n', if (more) blanks + 1 else blanks);
                }
            } else {
                try out.appendNTimes(alloc, '\n', blanks);
            }
            try out.appendSlice(alloc, line);
            previous = line;
            blanks = 0;
        }
    }
    switch (chomp) {
        '+' => {
            // splitLines has a sentinel empty line when the document ends in LF.
            // It is not another physical empty line. Internal scalar slices do not
            // have this sentinel; their trailing blank lines each retain a break.
            const sentinel: usize = if (cont.len > 0 and cont[cont.len - 1].len == 0 and
                @intFromPtr(cont[cont.len - 1].ptr) == source_end) 1 else 0;
            const breaks = trailing -| sentinel;
            if (body_lines.len != 0) try out.append(alloc, '\n');
            try out.appendNTimes(alloc, '\n', breaks);
        },
        '-' => {},
        else => {
            if (body_lines.len != 0) try out.append(alloc, '\n');
        },
    }
    return .{ .string = out.items };
}
