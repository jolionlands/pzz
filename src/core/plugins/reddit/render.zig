//! Pure response-to-text rendering. Returned-error flags are NOT agent-loop flags.
//! No HTTP, runtime, registration, clock source, or offline policy lives here.
const std = @import("std");
const js = @import("../../jsjson.zig");
const jstext = @import("../../jstext.zig");
const text = @import("../common/text.zig");
const req = @import("request.zig");
const Allocator = std.mem.Allocator;
const Value = js.Value;
pub const Clock = struct {
    context: ?*anyopaque = null,
    now_fn: *const fn (?*anyopaque) f64,
    pub fn now(self: Clock) f64 { return self.now_fn(self.context); }
};
pub const Output = struct {
    text: []u8,
    details_json: ?[]u8 = null,
    is_error: bool = false,
    pub fn deinit(self: Output, a: Allocator) void { a.free(self.text); if (self.details_json) |d| a.free(d); }
};

const Build = struct {
    a: Allocator,
    clock: Clock,
    lines: std.ArrayListUnmanaged(u8) = .empty,
    fn add(self: *Build, comptime fmt: []const u8, args: anytype) !void {
        const line = try std.fmt.allocPrint(self.a, fmt, args);
        defer self.a.free(line);
        // Input/tree bounds are upstream; Pi does not independently truncate text.
        _ = std.math.add(usize, self.lines.items.len, line.len) catch return error.OutputLimit;
        try self.lines.appendSlice(self.a, line);
    }
    fn str(self: *Build, v: ?Value) ![]const u8 { return js.toStr(self.a, v); }
    fn field(self: *Build, v: ?Value, name: []const u8) ![]const u8 { return self.str(js.prop(v, name)); }
    fn age(self: *Build, v: ?Value) ![]const u8 {
        if (!js.truthy(v)) return "";
        const now_ms = self.clock.now(); // Date.now precedes timestamp coercion.
        return text.ageRelative(self.a, now_ms, try js.toNumber(v));
    }
    fn finish(self: *Build, a: Allocator, details: Value) !Output {
        const visible = try text.sanitize(a, text.trimEnd(self.lines.items));
        errdefer a.free(visible);
        return .{ .text = visible, .details_json = try js.stringify(a, details) };
    }
};

fn isString(v: ?Value, s: []const u8) bool {
    const value = v orelse return false;
    return value == .string and std.mem.eql(u8, value.string, s);
}

fn includesReddit(v: Value) !bool {
    return switch (v) {
        .string => std.mem.indexOf(u8, v.string, "reddit.com") != null,
        .array => blk: {
            for (v.array) |item| if (isString(item, "reddit.com")) break :blk true;
            break :blk false;
        },
        else => error.UrlIncludes,
    };
}

fn failure(a: Allocator, message: []const u8) !Output {
    return .{ .text = try text.sanitize(a, message), .is_error = true };
}

fn search(a: Allocator, b: *Build, params: Value, body: Value) !Output {
    const raw_children = js.prop(js.prop(body, "data"), "children");
    const children = if (js.nullish(raw_children)) &.{} else switch (raw_children.?) {
        .array => |v| v,
        else => return error.ChildrenForEach,
    };
    const sub = js.prop(params, "subreddit");
    try b.add("Query: {s}", .{try b.field(params, "query")});
    if (js.truthy(sub)) try b.add(" in r/{s}", .{try b.str(sub)});
    try b.add("\nSort: {s} · Time: {s} · Results: {d}\n\n", .{
        try b.str(req.option(params, "sort", .{ .string = "relevance" })),
        try b.str(req.option(params, "time", .{ .string = "year" })), children.len,
    });
    for (children, 0..) |c, i| {
        if (c == .null) return error.NullChild;
        const d = js.prop(c, "data");
        try b.add("{d}. {s}\n", .{ i + 1, try b.field(d, "title") });
        try b.add("   r/{s} · u/{s} · score {s} · {s} comments · {s}\n", .{
            try b.field(d, "subreddit"), try b.field(d, "author"), try b.field(d, "score"), try b.field(d, "num_comments"), try b.age(js.prop(d, "created_utc")),
        });
        try b.add("   https://www.reddit.com{s}\n", .{try b.field(d, "permalink")});
        const selftext = js.prop(d, "selftext");
        const url = js.prop(d, "url");
        if (js.truthy(selftext)) {
            const preview = try text.preview(b.a, try b.str(selftext));
            if (preview.len != 0) try b.add("   {s}\n", .{preview});
        } else if (js.truthy(url) and !try includesReddit(url.?)) {
            try b.add("   link → {s}\n", .{try b.str(url)});
        }
        try b.add("\n", .{});
    }
    var fields: std.ArrayListUnmanaged(js.Property) = .empty;
    try fields.appendSlice(b.a, &.{ .{ .key = "action", .value = .{ .string = "search" } }, .{ .key = "count", .value = .{ .number = @floatFromInt(children.len) } } });
    if (js.prop(params, "query")) |v| try fields.append(b.a, .{ .key = "query", .value = v });
    if (sub) |v| try fields.append(b.a, .{ .key = "subreddit", .value = v });
    return b.finish(a, .{ .object = fields.items });
}

const Comment = struct { author: ?Value, body: []const u8, score: ?Value, depth: usize };
const Frame = struct { nodes: []const Value, index: usize = 0, depth: usize };

fn iterable(v: ?Value, comptime err: anyerror) ![]const Value {
    if (js.nullish(v)) return &.{};
    return switch (v.?) {
        .array => |arr| arr,
        .string => &.{}, // Each code point is a primitive: no kind, data, or replies.
        else => err,
    };
}

fn flatten(a: Allocator, tree: ?Value, cap: f64) ![]const Comment {
    var out: std.ArrayListUnmanaged(Comment) = .empty;
    var stack: std.ArrayListUnmanaged(Frame) = .empty;
    try stack.append(a, .{ .nodes = try iterable(tree, error.CommentTreeIterable), .depth = 0 });
    while (stack.items.len > 0 and !(@as(f64, @floatFromInt(out.items.len)) >= cap)) {
        const top = &stack.items[stack.items.len - 1];
        if (top.index == top.nodes.len) { _ = stack.pop(); continue; }
        const node = top.nodes[top.index];
        const depth = top.depth;
        top.index += 1;
        if (!js.truthy(node)) continue;
        const data = js.prop(node, "data");
        const author = js.prop(data, "author");
        const body = js.prop(data, "body");
        if (isString(js.prop(node, "kind"), "t1") and js.truthy(body) and !isString(author, "[deleted]")) {
            try out.append(a, .{
                .author = if (js.nullish(author)) .{ .string = "(unknown)" } else author,
                .score = if (js.nullish(js.prop(data, "score"))) .{ .number = 0 } else js.prop(data, "score"),
                .body = try js.toStr(a, body), .depth = depth,
            });
        }
        // Pi resolves the iterable even when adding this node reached the cap.
        const replies = try iterable(js.prop(js.prop(js.prop(data, "replies"), "data"), "children"), error.RepliesIterable);
        if (replies.len > 0 and !(@as(f64, @floatFromInt(out.items.len)) >= cap)) {
            if (depth >= js.max_depth) return error.DepthLimit;
            try stack.append(a, .{ .nodes = replies, .depth = depth + 1 });
        }
    }
    return out.items;
}

fn thread(a: Allocator, b: *Build, params: Value, body: Value) !Output {
    const id = req.resolveId(params) orelse return failure(a, "Provide either a Reddit thread `url` or a post `id`.");
    const post = js.prop(js.prop(js.prop(js.prop(js.prop(body, "0"), "data"), "children"), "0"), "data");
    if (!js.truthy(post)) return failure(a, try std.fmt.allocPrint(b.a, "No post found for id \"{s}\".", .{try b.str(id)}));
    const tree = js.prop(js.prop(js.prop(body, "1"), "data"), "children");
    const comments = try flatten(b.a, tree, try req.cap(params, "comment_limit", 30, 200));
    try b.add("# {s}\n", .{try b.field(post, "title")});
    try b.add("r/{s} · u/{s} · score {s} · {s} comments · {s}\nhttps://www.reddit.com{s}", .{
        try b.field(post, "subreddit"), try b.field(post, "author"), try b.field(post, "score"), try b.field(post, "num_comments"), try b.age(js.prop(post, "created_utc")), try b.field(post, "permalink"),
    });
    const selftext = js.prop(post, "selftext");
    const url = js.prop(post, "url");
    if (js.truthy(selftext)) {
        if (selftext.? != .string) return error.SelftextTrim;
        try b.add("\n\n{s}", .{jstext.trim(selftext.?.string)});
    } else if (js.truthy(url) and !try includesReddit(url.?)) {
        try b.add("\n\nLink: {s}", .{try b.str(url)});
    }
    try b.add("\n\n---  {d} comments  ---", .{comments.len});
    for (comments) |c| {
        const spaces = "            ";
        const indent = spaces[0 .. @as(usize, @min(c.depth, 6)) * 2];
        try b.add("\n\n{s}• u/{s} · {s}", .{ indent, try b.str(c.author), try b.str(c.score) });
        const normalized = try text.commentBody(b.a, c.body);
        var lines = std.mem.splitScalar(u8, normalized, '\n');
        while (lines.next()) |line| try b.add("\n{s}  {s}", .{ indent, line });
    }
    var fields: std.ArrayListUnmanaged(js.Property) = .empty;
    try fields.appendSlice(b.a, &.{ .{ .key = "action", .value = .{ .string = "thread" } }, .{ .key = "id", .value = id } });
    if (js.prop(post, "title")) |v| try fields.append(b.a, .{ .key = "title", .value = v });
    try fields.append(b.a, .{ .key = "comments", .value = .{ .number = @floatFromInt(comments.len) } });
    return b.finish(a, .{ .object = fields.items });
}

/// Pure counterpart to the installed action renderers. OOM and explicit safety
/// limits propagate; call-site TypeErrors use the installed wrapper's text.
pub fn render(a: Allocator, params: Value, body: Value, clock: Clock) !Output {
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    var b: Build = .{ .a = arena.allocator(), .clock = clock };
    const Action = enum { search, thread };
    const actions = std.StaticStringMap(Action).initComptime(.{ .{ "search", .search }, .{ "thread", .thread } });
    const action_value = js.prop(params, "action");
    const action = if (action_value != null and action_value.? == .string) actions.get(action_value.?.string) else null;
    const result = switch (action orelse return failure(a, "Unknown action.")) {
        .search => search(a, &b, params, body),
        .thread => thread(a, &b, params, body),
    };
    return result catch |err| {
        const msg = switch (err) {
            error.ChildrenForEach => "children.forEach is not a function",
            error.NullChild => "Cannot read properties of null (reading 'data')",
            error.UrlIncludes => if (action.? == .search) "d.url.includes is not a function" else "post.url.includes is not a function",
            error.SelftextTrim => "post.selftext.trim is not a function",
            error.CommentTreeIterable => "commentTree is not iterable",
            error.RepliesIterable => "replies is not iterable",
            error.CannotConvertToPrimitive => "Cannot convert object to primitive value",
            else => return err,
        };
        return failure(a, try std.fmt.allocPrint(b.a, "reddit {s} failed: {s}", .{ @tagName(action.?), msg }));
    };
}
