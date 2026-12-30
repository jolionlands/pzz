//! Which model an agent runs on: the session's own one, a named one, or the
//! first that has the tags the call asks for.
//!
//! The person tags models in the profile's `model-tags.json`, best one first:
//!
//!     { "tags": { "private": ["hub/box/qwen"], "fast": ["hub/flash", "hub/box/qwen"] } }
//!
//! A model is written `provider/id`, as `--list-models` shows the two. Tag only
//! a route that ends at one place: a bare hub id can go to any host that has it.
//!
//! `private` is more than a name. A private session (`Lock`) sends nothing to a
//! model without that tag. The check compares whole names and fails closed: a
//! file that is missing or broken tags nothing.
const std = @import("std");
const iog = @import("iog");
const session = @import("session.zig");

const Allocator = std.mem.Allocator;

pub const file_name = "model-tags.json";
pub const private = "private";

/// The custom entry that keeps the lock with a session: `{"on":true}`.
pub const entry_type = "pz-private";

/// Whether a session's file says that it is private. Its last word counts, on
/// whatever branch: going back in a session does not open it.
pub fn marked(doc: *const session.pi_format.Session) bool {
    var on = false;
    for (doc.entries.items) |*entry| {
        if (entry.kind != .custom or !std.mem.eql(u8, entry.customType() orelse "", entry_type)) continue;
        const data = entry.field("data") orelse .null;
        const value = if (data == .object) data.object.get("on") orelse .null else .null;
        // Only a clear no opens it.
        on = value != .bool or value.bool;
    }
    return on;
}

pub const Tags = struct {
    tags: std.json.ArrayHashMap([]const []const u8) = .{},

    pub fn has(self: Tags, tag: []const u8, model: []const u8) bool {
        for (self.tags.map.get(tag) orelse return false) |one| if (std.mem.eql(u8, one, model)) return true;
        return false;
    }

    fn hasAll(self: Tags, words: []const []const u8, model: []const u8) bool {
        for (words) |word| if (!self.has(word, model)) return false;
        return true;
    }
};

/// The profile's tags. No profile and no file mean no tags.
pub fn read(a: Allocator, agent_dir: ?[]const u8) !Tags {
    const path = try std.fs.path.join(a, &.{ agent_dir orelse return .{}, file_name });
    const bytes = iog.cwd().readFileAlloc(iog.get(), path, a, .limited(256 * 1024)) catch |err| switch (err) {
        error.FileNotFound => return .{},
        else => return err,
    };
    return std.json.parseFromSliceLeaky(Tags, a, bytes, .{ .ignore_unknown_fields = true });
}

const levels = [_][]const u8{ "off", "minimal", "low", "medium", "high", "xhigh", "max" };

/// Cuts the thinking level off, with its colon. An id can hold a colon itself.
fn cut(text: []const u8) struct { name: []const u8, level: []const u8 } {
    if (std.mem.lastIndexOfScalar(u8, text, ':')) |at| for (levels) |level| {
        if (std.mem.eql(u8, text[at + 1 ..], level)) return .{ .name = text[0..at], .level = text[at..] };
    };
    return .{ .name = text, .level = "" };
}

/// Whether a model's text ends in a thinking level, the way `--model` takes it.
pub fn hasLevel(text: []const u8) bool {
    return cut(text).level.len != 0;
}

pub const Ask = struct {
    /// `provider/id` of the session. Empty when it is not known.
    own: []const u8,
    /// A model or tags, as the call or the agent's definition says it.
    model: ?[]const u8 = null,
    /// The session is private.
    locked: bool = false,
};

pub const Choice = union(enum) {
    /// What to try, in this order. Never empty. A null leaves it to the child.
    models: []const ?[]const u8,
    /// Why no agent starts, for the model and the person.
    refused: []const u8,
};

pub fn choose(a: Allocator, tags: Tags, ask: Ask) Allocator.Error!Choice {
    const text = std.mem.trim(u8, ask.model orelse "", " \t\r\n");
    if (text.len == 0) {
        if (ask.locked and !tags.has(private, ask.own)) return refuse(a, tags, if (ask.own.len == 0) "The session's model" else ask.own);
        const one = try a.alloc(?[]const u8, 1);
        one[0] = if (ask.own.len == 0) null else ask.own;
        return .{ .models = one };
    }
    const asked = cut(text);
    var words: std.ArrayListUnmanaged([]const u8) = .empty;
    var parts = std.mem.tokenizeAny(u8, asked.name, " ,+");
    while (parts.next()) |word| {
        // One word that is no tag makes the text the name of a model.
        if (!tags.tags.map.contains(word)) break;
        try words.append(a, word);
    } else {
        if (ask.locked) try words.append(a, private);
        var out: std.ArrayListUnmanaged(?[]const u8) = .empty;
        // The session's own model comes first when it has the tags.
        if (tags.hasAll(words.items, ask.own)) try out.append(a, try join(a, ask.own, asked.level));
        for (tags.tags.map.get(words.items[0]).?) |model| {
            if (std.mem.eql(u8, model, ask.own) or !tags.hasAll(words.items, model)) continue;
            try out.append(a, try join(a, model, asked.level));
        }
        if (out.items.len != 0) return .{ .models = try out.toOwnedSlice(a) };
        return .{ .refused = try std.fmt.allocPrint(a, "No model in {s} has the tags: {s}.", .{ file_name, try std.mem.join(a, ", ", words.items) }) };
    }
    if (ask.locked and !tags.has(private, asked.name)) return refuse(a, tags, asked.name);
    const one = try a.alloc(?[]const u8, 1);
    one[0] = text;
    return .{ .models = one };
}

fn join(a: Allocator, model: []const u8, level: []const u8) Allocator.Error![]const u8 {
    return if (level.len == 0) model else std.mem.concat(a, u8, &.{ model, level });
}

fn refuse(a: Allocator, tags: Tags, model: []const u8) Allocator.Error!Choice {
    return .{ .refused = try refusal(a, tags, model) };
}

/// Why a private session does not use `model`, and what it can use.
pub fn refusal(a: Allocator, tags: Tags, model: []const u8) Allocator.Error![]const u8 {
    const list = tags.tags.map.get(private) orelse &.{};
    if (list.len == 0) return std.fmt.allocPrint(a, "This session is private, and no model has the tag \"private\" in {s}.", .{file_name});
    return std.fmt.allocPrint(a, "This session is private, and {s} is not tagged \"private\". Private models: {s}.", .{ model, try std.mem.join(a, ", ", list) });
}

/// What `{action:"list"}` says about models. Empty without tags.
pub fn describe(a: Allocator, tags: Tags, own: []const u8, locked: bool) Allocator.Error![]const u8 {
    var out: std.ArrayListUnmanaged(u8) = .empty;
    if (locked) try out.appendSlice(a, "\n\nThis session is private: agents run on models tagged \"private\" only.");
    if (tags.tags.map.count() == 0) return out.toOwnedSlice(a);
    try out.print(a, "\n\nWithout `model` an agent runs on your own model{s}{s}. `model` also takes tags, such as \"{s}\":", .{ if (own.len == 0) "" else ", ", own, tags.tags.map.keys()[0] });
    for (tags.tags.map.keys(), tags.tags.map.values()) |tag, list| {
        try out.print(a, "\n- {s}: {s}", .{ tag, if (list.len == 0) "(none)" else try std.mem.join(a, ", ", list) });
    }
    return out.toOwnedSlice(a);
}

/// Keeps a session on private models. Every model request asks it, so a check
/// that was missed elsewhere cannot send anything out.
pub const Lock = struct {
    on: std.atomic.Value(bool) = .init(false),
    /// The profile's folder. Lives as long as the lock.
    agent_dir: ?[]const u8 = null,
    /// What the file of the open session says.
    noted: std.atomic.Value(bool) = .init(false),

    /// A run starts in this process. One process has several of them, one after
    /// another, when the person goes to another project.
    pub fn start(self: *Lock, private_run: bool, agent_dir: ?[]const u8) void {
        self.agent_dir = agent_dir;
        self.noted.store(false, .release);
        if (private_run) self.set(true);
    }

    /// Another session is open. It can lock pz, and never opens the lock: only
    /// the person does.
    pub fn opened(self: *Lock, is_marked: bool) void {
        self.noted.store(is_marked, .release);
        if (is_marked) self.set(true);
    }

    pub fn unsaved(self: *const Lock) bool {
        return self.isOn() != self.noted.load(.acquire);
    }

    /// Writes the lock into the open session. The caller is the one that writes
    /// the session now: the turn while it runs, else the main thread.
    pub fn save(self: *Lock, store: *session.SessionStore, sid: []const u8, at_ms: i64) !void {
        if (!self.unsaved()) return;
        const on = self.isOn();
        try store.append(sid, .{ .at_ms = at_ms, .custom = &.{.{ .custom_type = entry_type, .data_json = if (on) "{\"on\":true}" else "{\"on\":false}" }} });
        self.noted.store(on, .release);
    }

    pub fn set(self: *Lock, on: bool) void {
        self.on.store(on, .release);
    }

    pub fn isOn(self: *const Lock) bool {
        return self.on.load(.acquire);
    }

    /// Null when the request can go. Otherwise why not, in `a`.
    pub fn blocks(self: *const Lock, a: Allocator, provider: []const u8, id: []const u8) Allocator.Error!?[]const u8 {
        if (!self.isOn()) return null;
        // What cannot be read tags nothing.
        const tags = read(a, self.agent_dir) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => Tags{},
        };
        const model = try std.fmt.allocPrint(a, "{s}/{s}", .{ provider, id });
        return if (tags.has(private, model)) null else try refusal(a, tags, model);
    }
};

/// The lock of this process. A run inside it (the watchdog's review) and the
/// main session share it; a child process gets it as `--private`.
pub var process: Lock = .{};

const testing = std.testing;

fn sample(a: Allocator) !Tags {
    return std.json.parseFromSliceLeaky(Tags, a,
        \\{"tags":{"private":["hub/box/qwen","hub/shed/deep"],"fast":["hub/flash","hub/box/qwen"],"strong":["hub/big","hub/shed/deep"],"none":[]},"later":1}
    , .{ .ignore_unknown_fields = true });
}

fn expectChoice(a: Allocator, tags: Tags, ask: Ask, want: []const u8) !void {
    var out: std.ArrayListUnmanaged(u8) = .empty;
    switch (try choose(a, tags, ask)) {
        .refused => |why| try out.print(a, "refused: {s}", .{why}),
        .models => |list| for (list, 0..) |model, i| try out.print(a, "{s}{s}", .{ if (i == 0) "" else " > ", model orelse "(child)" }),
    }
    try testing.expectEqualStrings(want, out.items);
}

test "TAGS an agent runs on the session's model, a named one, or the tagged ones with the own first" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const tags = try sample(a);
    const own = "hub/box/qwen";
    try expectChoice(a, tags, .{ .own = own }, "hub/box/qwen");
    try expectChoice(a, tags, .{ .own = "" }, "(child)");
    try expectChoice(a, tags, .{ .own = own, .model = " hub/big:high " }, "hub/big:high");
    try expectChoice(a, tags, .{ .own = own, .model = "fast" }, "hub/box/qwen > hub/flash");
    try expectChoice(a, tags, .{ .own = "hub/big", .model = "fast" }, "hub/flash > hub/box/qwen");
    try expectChoice(a, tags, .{ .own = own, .model = "private, strong" }, "hub/shed/deep");
    try expectChoice(a, tags, .{ .own = own, .model = "fast:low" }, "hub/box/qwen:low > hub/flash:low");
    try expectChoice(a, tags, .{ .own = own, .model = "fast strong" }, "refused: No model in model-tags.json has the tags: fast, strong.");
    try expectChoice(a, tags, .{ .own = own, .model = "none" }, "refused: No model in model-tags.json has the tags: none.");
    // A name that only looks like tags stays a name, and so does an id with a colon.
    try expectChoice(a, tags, .{ .own = own, .model = "fast-model" }, "fast-model");
    try expectChoice(a, tags, .{ .own = own, .model = "flash:0731" }, "flash:0731");
    try testing.expect(!hasLevel("flash:0731") and hasLevel("flash:0731:high") and !hasLevel("flash"));
}

test "TAGS a private session never picks a model without the tag" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const tags = try sample(a);
    const own = "hub/box/qwen";
    const outside = "refused: This session is private, and {s} is not tagged \"private\". Private models: hub/box/qwen, hub/shed/deep.";
    try expectChoice(a, tags, .{ .own = own, .locked = true }, "hub/box/qwen");
    try expectChoice(a, tags, .{ .own = own, .model = "fast", .locked = true }, "hub/box/qwen");
    try expectChoice(a, tags, .{ .own = own, .model = "strong", .locked = true }, "hub/shed/deep");
    try expectChoice(a, tags, .{ .own = own, .model = "hub/shed/deep:max", .locked = true }, "hub/shed/deep:max");
    try expectChoice(a, tags, .{ .own = own, .model = "hub/big", .locked = true }, comptime std.fmt.comptimePrint(outside, .{"hub/big"}));
    // Neither a part of a name, another spelling, nor an unknown own model passes.
    try expectChoice(a, tags, .{ .own = own, .model = "box/qwen", .locked = true }, comptime std.fmt.comptimePrint(outside, .{"box/qwen"}));
    try expectChoice(a, tags, .{ .own = own, .model = "hub/box/qwen-2", .locked = true }, comptime std.fmt.comptimePrint(outside, .{"hub/box/qwen-2"}));
    try expectChoice(a, tags, .{ .own = "hub/big", .locked = true }, comptime std.fmt.comptimePrint(outside, .{"hub/big"}));
    try expectChoice(a, tags, .{ .own = "", .locked = true }, comptime std.fmt.comptimePrint(outside, .{"The session's model"}));
    try expectChoice(a, .{}, .{ .own = own, .locked = true }, "refused: This session is private, and no model has the tag \"private\" in model-tags.json.");
}

test "TAGS the lock reads the file for each request and fails closed" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var lock: Lock = .{ .agent_dir = try iog.realpathAlloc(a, tmp.dir, ".") };
    try testing.expect(try lock.blocks(a, "hub", "big") == null);
    lock.set(true);
    try testing.expect(try lock.blocks(a, "hub", "box/qwen") != null);
    try tmp.dir.writeFile(iog.get(), .{ .sub_path = file_name, .data = "{\"tags\":{\"private\":[\"hub/box/qwen\"]}}" });
    try testing.expect(try lock.blocks(a, "hub", "box/qwen") == null);
    try testing.expect(try lock.blocks(a, "hub", "big") != null);
    try testing.expect(try lock.blocks(a, "other", "box/qwen") != null);
    try tmp.dir.writeFile(iog.get(), .{ .sub_path = file_name, .data = "{\"tags\":{\"private\":[\"hub/box/qwen\"" });
    try testing.expect(try lock.blocks(a, "hub", "box/qwen") != null);
    lock.agent_dir = null;
    try testing.expect(try lock.blocks(a, "hub", "box/qwen") != null);
    // Another project in the same process: its command line says nothing.
    lock.start(false, null);
    try testing.expect(lock.isOn() and lock.unsaved());
    lock.set(false);
    try testing.expect(try lock.blocks(a, "hub", "big") == null);
}

test "TAGS the session's file keeps the lock, and its last word counts on every branch" {
    const alloc = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const head = "{\"type\":\"session\",\"version\":3,\"id\":\"s\",\"timestamp\":\"2026-10-20T00:00:00.000Z\",\"cwd\":\"C:/work\"}\n";
    const word = "{{\"type\":\"custom\",\"id\":\"e{d}\",\"parentId\":null,\"timestamp\":\"2026-10-20T00:00:00.000Z\",\"customType\":\"{s}\",\"data\":{s}}}\n";
    for ([_]struct { []const []const u8, bool }{
        .{ &.{}, false },
        .{ &.{"{\"on\":true}"}, true },
        .{ &.{ "{\"on\":true}", "{\"on\":false}" }, false },
        .{ &.{ "{\"on\":false}", "{\"on\":true}" }, true },
        // What this pz cannot read keeps it closed.
        .{ &.{"{\"on\":\"later\"}"}, true },
        .{ &.{"[]"}, true },
    }) |case| {
        var text: std.ArrayListUnmanaged(u8) = .empty;
        defer text.deinit(alloc);
        try text.appendSlice(alloc, head);
        for (case[0], 0..) |data, i| try text.print(alloc, word, .{ i, entry_type, data });
        try text.print(alloc, word, .{ 99, "other", "{\"on\":true}" });
        try tmp.dir.writeFile(iog.get(), .{ .sub_path = "s.jsonl", .data = text.items });
        var doc = try session.document.load(alloc, tmp.dir, "s");
        defer doc.deinit();
        errdefer std.debug.print("{s}\n", .{text.items});
        try testing.expectEqual(case[1], marked(&doc));
        var lock: Lock = .{};
        lock.set(true);
        lock.opened(marked(&doc));
        try testing.expect(lock.isOn());
        try testing.expectEqual(!case[1], lock.unsaved());
    }
}

test "TAGS the agent list names the own model, the tags and the lock" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try testing.expectEqualStrings("", try describe(a, .{}, "hub/big", false));
    try testing.expectEqualStrings(
        \\
        \\
        \\This session is private: agents run on models tagged "private" only.
        \\
        \\Without `model` an agent runs on your own model, hub/box/qwen. `model` also takes tags, such as "private":
        \\- private: hub/box/qwen, hub/shed/deep
        \\- fast: hub/flash, hub/box/qwen
        \\- strong: hub/big, hub/shed/deep
        \\- none: (none)
    , try describe(a, try sample(a), "hub/box/qwen", true));
}
