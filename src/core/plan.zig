//! Pure, owned Plan state. Session persistence and selected ancestry belong to the caller.
const std = @import("std");

pub const Mode = enum { normal, plan, execute };
pub const Step = struct { step: usize, text: []u8, completed: bool };

/// Forwards alloc/free but never grows a block in place. std.json parses into
/// an internal arena that asks its backing allocator to resize its current
/// node; whether that succeeds depends on heap layout, so the number of
/// allocations (and with it the failure points) varied between identical runs.
/// Refusing in-place growth makes the allocation sequence a function of the
/// input alone.
const FixedBlocks = struct {
    child: std.mem.Allocator,

    fn allocator(self: *FixedBlocks) std.mem.Allocator {
        return .{ .ptr = self, .vtable = &.{
            .alloc = alloc,
            .resize = std.mem.Allocator.noResize,
            .remap = std.mem.Allocator.noRemap,
            .free = free,
        } };
    }
    fn alloc(ctx: *anyopaque, len: usize, alignment: std.mem.Alignment, ret_addr: usize) ?[*]u8 {
        const self: *FixedBlocks = @ptrCast(@alignCast(ctx));
        return self.child.rawAlloc(len, alignment, ret_addr);
    }
    fn free(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, ret_addr: usize) void {
        const self: *FixedBlocks = @ptrCast(@alignCast(ctx));
        self.child.rawFree(memory, alignment, ret_addr);
    }
};

pub const State = struct {
    alloc: std.mem.Allocator,
    mode: Mode = .normal,
    steps: std.ArrayList(Step) = .empty,

    pub fn init(alloc: std.mem.Allocator) State {
        return .{ .alloc = alloc };
    }
    pub fn deinit(self: *State) void {
        self.clear();
        self.steps.deinit(self.alloc);
        self.* = init(self.alloc);
    }
    pub fn clone(self: *const State) !State {
        var copy = init(self.alloc);
        errdefer copy.deinit();
        copy.mode = self.mode;
        try copy.steps.ensureTotalCapacity(copy.alloc, self.steps.items.len);
        for (self.steps.items) |step| copy.steps.appendAssumeCapacity(.{
            .step = step.step,
            .text = try copy.alloc.dupe(u8, step.text),
            .completed = step.completed,
        });
        return copy;
    }
    pub fn enterPlan(self: *State) void {
        self.clear();
        self.mode = .plan;
    }
    pub fn normal(self: *State) void {
        self.clear();
        self.mode = .normal;
    }
    pub fn execute(self: *State) !void {
        self.mode = if (self.steps.items.len > 0) .execute else .normal;
    }
    pub fn parsePlan(self: *State, text: []const u8) !bool {
        if (!std.unicode.utf8ValidateSlice(text)) return error.InvalidPlan;
        const start = try planStart(text) orelse return false;
        var next = init(self.alloc);
        defer next.deinit();
        try extract(&next, text[start..], .numbered);
        if (next.steps.items.len == 0) try extract(&next, text[start..], .bullet);
        if (next.steps.items.len == 0) return false;
        std.mem.swap(std.ArrayList(Step), &self.steps, &next.steps);
        return true;
    }
    pub fn applyDone(self: *State, text: []const u8) bool {
        if (self.mode != .execute or self.steps.items.len == 0) return false;
        var changed = false;
        var i: usize = 0;
        while (i + 7 <= text.len) : (i += 1) {
            if (!std.ascii.eqlIgnoreCase(text[i..][0..6], "[DONE:")) continue;
            var end = i + 6;
            while (end < text.len and std.ascii.isDigit(text[end])) : (end += 1) {}
            if (end == i + 6 or end == text.len or text[end] != ']') continue;
            const id = std.fmt.parseInt(usize, text[i + 6 .. end], 10) catch |err| switch (err) {
                error.InvalidCharacter, error.Overflow => continue,
            };
            for (self.steps.items) |*step| {
                if (step.step == id and !step.completed) {
                    step.completed = true;
                    changed = true;
                    break;
                }
            }
            i = end;
        }
        return changed;
    }
    pub fn completedCount(self: *const State) usize {
        var count: usize = 0;
        for (self.steps.items) |step| if (step.completed) {
            count += 1;
        };
        return count;
    }
    pub fn allDone(self: *const State) bool {
        return self.steps.items.len > 0 and self.completedCount() == self.steps.items.len;
    }
    pub fn dataJson(self: *const State) ![]u8 {
        return std.json.Stringify.valueAlloc(self.alloc, .{ .mode = self.mode, .steps = self.steps.items }, .{});
    }
    pub fn restoreJson(self: *State, raw: []const u8) !void {
        var fixed = FixedBlocks{ .child = self.alloc };
        const parsed = std.json.parseFromSlice(std.json.Value, fixed.allocator(), raw, .{ .allocate = .alloc_always }) catch |err| switch (err) {
            error.OutOfMemory => return err,
            else => return error.InvalidPlan,
        };
        defer parsed.deinit();
        const obj = switch (parsed.value) {
            .object => |v| v,
            else => return error.InvalidPlan,
        };
        const mode = switch (obj.get("mode") orelse return error.InvalidPlan) {
            .string => |s| modes.get(s) orelse return error.InvalidPlan,
            else => return error.InvalidPlan,
        };
        const items = switch (obj.get("steps") orelse return error.InvalidPlan) {
            .array => |a| a.items,
            else => return error.InvalidPlan,
        };
        var next = init(self.alloc);
        defer next.deinit();
        next.mode = mode;
        try next.steps.ensureTotalCapacity(next.alloc, items.len);
        var seen: std.AutoHashMapUnmanaged(usize, void) = .{};
        defer seen.deinit(self.alloc);
        for (items) |item| {
            const step = switch (item) {
                .object => |v| v,
                else => return error.InvalidPlan,
            };
            const id: usize = switch (step.get("step") orelse return error.InvalidPlan) {
                .integer => |n| if (n > 0) std.math.cast(usize, n) orelse return error.InvalidPlan else return error.InvalidPlan,
                else => return error.InvalidPlan,
            };
            if (seen.contains(id)) return error.InvalidPlan;
            try seen.put(self.alloc, id, {});
            const text = switch (step.get("text") orelse return error.InvalidPlan) {
                .string => |s| s,
                else => return error.InvalidPlan,
            };
            if (!std.unicode.utf8ValidateSlice(text)) return error.InvalidPlan;
            const completed = switch (step.get("completed") orelse return error.InvalidPlan) {
                .bool => |b| b,
                else => return error.InvalidPlan,
            };
            next.steps.appendAssumeCapacity(.{ .step = id, .text = try self.alloc.dupe(u8, text), .completed = completed });
        }
        std.mem.swap(std.ArrayList(Step), &self.steps, &next.steps);
        self.mode = next.mode;
    }
    pub fn statusText(self: *const State) ![]u8 {
        if (self.steps.items.len == 0) return self.alloc.dupe(u8, "No active plan. Use /plan to start.");
        var out: std.ArrayList(u8) = .empty;
        defer out.deinit(self.alloc);
        try out.appendSlice(self.alloc, "Plan (");
        try out.appendSlice(self.alloc, @tagName(self.mode));
        try out.appendSlice(self.alloc, "):");
        for (self.steps.items) |step| {
            try out.appendSlice(self.alloc, if (step.completed) "\n✓ " else "\n○ ");
            try out.appendSlice(self.alloc, step.text);
        }
        return out.toOwnedSlice(self.alloc);
    }
    pub fn contextText(self: *const State) !?[]u8 {
        switch (self.mode) {
            .normal => return null,
            .plan => return try self.alloc.dupe(u8, plan_context),
            .execute => {
                if (self.steps.items.len == 0) return null;
                var out: std.ArrayList(u8) = .empty;
                defer out.deinit(self.alloc);
                try out.appendSlice(self.alloc, "[EXECUTING PLAN]\n\nRemaining steps:\n");
                var first = true;
                for (self.steps.items) |step| {
                    if (step.completed) continue;
                    if (!first) try out.append(self.alloc, '\n');
                    first = false;
                    var digits: [32]u8 = undefined;
                    try out.appendSlice(self.alloc, try std.fmt.bufPrint(&digits, "{d}. ", .{step.step}));
                    try out.appendSlice(self.alloc, step.text);
                }
                try out.appendSlice(self.alloc, "\n\nExecute each step in order.\nAfter completing a step, include a [DONE:n] tag in your response.\nUse only the tools permitted by the current configuration and policy.");
                return try out.toOwnedSlice(self.alloc);
            },
        }
    }
    fn clear(self: *State) void {
        for (self.steps.items) |step| self.alloc.free(step.text);
        self.steps.clearRetainingCapacity();
    }
};

pub fn isObsoleteContext(text: []const u8) bool {
    return std.mem.indexOf(u8, text, "[PLAN MODE ACTIVE]") != null;
}

const modes = std.StaticStringMap(Mode).initComptime(.{ .{ "normal", .normal }, .{ "plan", .plan }, .{ "execute", .execute } });
const plan_context =
    \\[PLAN MODE ACTIVE]
    \\You are in plan mode — a read-only exploration mode for safe code analysis.
    \\
    \\Restrictions:
    \\- Read tools (read, bash, grep, find, ls) remain limited by the current configuration and policy
    \\- File modifications, unknown MCP effects and delegation are disabled
    \\- Bash and PowerShell are restricted to a conservative read-only command subset
    \\
    \\Instructions:
    \\- Analyze the codebase and understand the task
    \\- Ask clarifying questions if needed
    \\- Output a detailed numbered plan under a "Plan:" header
    \\
    \\Plan:
    \\1. First step description
    \\2. Second step description
    \\...
    \\
    \\Do NOT attempt to make changes — just describe what you would do.
;

const Point = struct { value: u21, len: usize };
fn point(text: []const u8, at: usize) !Point {
    const len = std.unicode.utf8ByteSequenceLength(text[at]) catch return error.InvalidPlan;
    if (len > text.len - at) return error.InvalidPlan;
    return .{ .value = std.unicode.utf8Decode(text[at..][0..len]) catch return error.InvalidPlan, .len = len };
}

// ECMAScript whitespace used by the installed parser's \s and String.trim.
fn space(cp: u21) bool {
    return switch (cp) {
        9...13, 32, 0xa0, 0x1680, 0x2000...0x200a, 0x2028, 0x2029, 0x202f, 0x205f, 0x3000, 0xfeff => true,
        else => false,
    };
}
fn line(cp: u21) bool {
    return switch (cp) {
        '\n', '\r', 0x2028, 0x2029 => true,
        else => false,
    };
}
fn skipSpace(text: []const u8, start: usize) !usize {
    var at = start;
    while (at < text.len) {
        const cp = try point(text, at);
        if (!space(cp.value)) break;
        at += cp.len;
    }
    return at;
}
fn trim(text: []const u8) ![]const u8 {
    var start: ?usize = null;
    var end: usize = 0;
    var at: usize = 0;
    while (at < text.len) {
        const cp = try point(text, at);
        if (!space(cp.value)) {
            if (start == null) start = at;
            end = at + cp.len;
        }
        at += cp.len;
    }
    return text[start orelse end .. end];
}
fn units(text: []const u8) !usize {
    var count: usize = 0;
    var at: usize = 0;
    while (at < text.len) {
        const cp = try point(text, at);
        count += if (cp.value > 0xffff) @as(usize, 2) else 1;
        at += cp.len;
    }
    return count;
}

// Match the reference header grammar, including its greedy whitespace and the
// required colon plus LF. Header matching anchors only at the start or after LF.
fn planStart(text: []const u8) !?usize {
    var anchor: usize = 0;
    while (anchor < text.len) {
        var at = try skipSpace(text, anchor);
        const first = at;
        if (at < text.len and text[at] == '#') {
            const hash = at;
            while (at < text.len and text[at] == '#') : (at += 1) {}
            if (at - hash > 3) {
                anchor = nextLf(text, first) orelse return null;
                continue;
            }
            const after = try skipSpace(text, at);
            if (after == at) {
                anchor = nextLf(text, first) orelse return null;
                continue;
            }
            at = after;
        }
        at += stars(text, at);
        if (at + 4 <= text.len and std.ascii.eqlIgnoreCase(text[at..][0..4], "plan")) {
            at += 4;
            at += stars(text, at);
            at = try skipSpace(text, at);
            const colon: usize = if (at < text.len and text[at] == ':') 1 else if (std.mem.startsWith(u8, text[at..], "：")) 3 else 0;
            if (colon != 0) {
                at += colon;
                const whitespace = try skipSpace(text, at);
                const after_stars = whitespace + stars(text, whitespace);
                const end = try skipSpace(text, after_stars);
                // Greediness can consume newlines before or after optional stars.
                // A later non-newline suffix makes the regex backtrack to an LF
                // from the first whitespace group.
                if (lastLf(text[after_stars..end])) |n| return after_stars + n + 1;
                if (lastLf(text[at..whitespace])) |n| return at + n + 1;
            }
        }
        anchor = nextLf(text, first) orelse return null;
    }
    return null;
}
fn stars(text: []const u8, at: usize) usize {
    var count: usize = 0;
    while (count < 2 and at + count < text.len and text[at + count] == '*') : (count += 1) {}
    return count;
}
fn nextLf(text: []const u8, at: usize) ?usize {
    const offset = std.mem.indexOfScalar(u8, text[at..], '\n') orelse return null;
    return at + offset + 1;
}
fn lastLf(text: []const u8) ?usize {
    return std.mem.lastIndexOfScalar(u8, text, '\n');
}
fn nextLine(text: []const u8, start: usize) !?usize {
    var at = start;
    while (at < text.len) {
        const cp = try point(text, at);
        at += cp.len;
        if (line(cp.value)) return at;
    }
    return null;
}

const List = enum { numbered, bullet };
fn extract(state: *State, text: []const u8, kind: List) !void {
    var anchor: usize = 0;
    while (anchor < text.len) {
        var at = try skipSpace(text, anchor);
        const begin = at;
        var matched = false;
        switch (kind) {
            .numbered => {
                while (at < text.len and std.ascii.isDigit(text[at])) : (at += 1) {}
                if (at > begin and at < text.len and (text[at] == '.' or text[at] == ')')) {
                    at += 1;
                    const after = try skipSpace(text, at);
                    if (after > at) {
                        at = after;
                        matched = true;
                    }
                }
            },
            .bullet => {
                if (at < text.len and (text[at] == '-' or text[at] == '*')) {
                    at += 1;
                    const after = try skipSpace(text, at);
                    if (after > at) {
                        at = after + stars(text, after);
                        matched = true;
                    }
                }
            },
        }
        if (matched and at < text.len) {
            var end = at;
            while (end < text.len) {
                const cp = try point(text, end);
                if (switch (kind) {
                    .numbered => line(cp.value),
                    .bullet => cp.value == '*' or cp.value == '\n',
                }) break;
                end += cp.len;
            }
            if (end > at) {
                try addStep(state, text[at..end]);
                anchor = try nextLine(text, end) orelse break;
                continue;
            }
        }
        anchor = try nextLine(text, begin) orelse break;
    }
}

fn addStep(state: *State, raw: []const u8) !void {
    const trimmed = try trim(raw);
    if (try units(trimmed) < 5) return;
    const cleaned = try clean(state.alloc, trimmed);
    errdefer state.alloc.free(cleaned);
    if (try units(cleaned) <= 3) {
        state.alloc.free(cleaned);
        return;
    }
    try state.steps.append(state.alloc, .{ .step = state.steps.items.len + 1, .text = cleaned, .completed = false });
}

const Markup = enum { stars, ticks, links };
fn strip(alloc: std.mem.Allocator, text: []const u8, kind: Markup) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(alloc);
    var at: usize = 0;
    while (at < text.len) {
        const marker: u8 = switch (kind) {
            .stars => '*',
            .ticks => '`',
            .links => '[',
        };
        if (text[at] == marker) matched: {
            const prefix: usize = if (kind == .stars) stars(text, at) else 1;
            const close: u8 = if (kind == .links) ']' else marker;
            const offset = std.mem.indexOfScalar(u8, text[at + prefix ..], close) orelse break :matched;
            if (offset == 0) break :matched;
            const end = at + prefix + offset;
            var after = end + if (kind == .stars) stars(text, end) else @as(usize, 1);
            if (kind == .links) {
                if (after == text.len or text[after] != '(') break :matched;
                const href = std.mem.indexOfScalar(u8, text[after + 1 ..], ')') orelse break :matched;
                if (href == 0) break :matched;
                after += href + 2;
            }
            try out.appendSlice(alloc, text[at + prefix .. end]);
            at = after;
            continue;
        }
        try out.append(alloc, text[at]);
        at += 1;
    }
    return out.toOwnedSlice(alloc);
}

fn clean(alloc: std.mem.Allocator, raw: []const u8) ![]u8 {
    const no_stars = try strip(alloc, raw, .stars);
    defer alloc.free(no_stars);
    const no_ticks = try strip(alloc, no_stars, .ticks);
    defer alloc.free(no_ticks);
    const no_links = try strip(alloc, no_ticks, .links);
    defer alloc.free(no_links);
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(alloc);
    var at: usize = 0;
    var pending_space = false;
    while (at < no_links.len) {
        const cp = try point(no_links, at);
        if (space(cp.value)) {
            pending_space = out.items.len > 0;
        } else {
            if (pending_space) try out.append(alloc, ' ');
            pending_space = false;
            try out.appendSlice(alloc, no_links[at..][0..cp.len]);
        }
        at += cp.len;
    }
    var upper = try upperFirst(alloc, out.items);
    errdefer alloc.free(upper);
    if (try units(upper) <= 60) return upper;
    var count: usize = 0;
    var end: usize = 0;
    while (end < upper.len) {
        const cp = try point(upper, end);
        const len: usize = if (cp.value > 0xffff) 2 else 1;
        if (count + len > 57) break;
        count += len;
        end += cp.len;
    }
    const shortened = try alloc.alloc(u8, end + 3);
    @memcpy(shortened[0..end], upper[0..end]);
    @memcpy(shortened[end..], "...");
    alloc.free(upper);
    upper = shortened;
    return upper;
}

fn upperFirst(alloc: std.mem.Allocator, text: []const u8) ![]u8 {
    if (text.len == 0) return alloc.dupe(u8, text);
    const first = try point(text, 0);
    if (first.value > 0xffff) return alloc.dupe(u8, text); // JS charAt(0) is a high surrogate.
    for (upper_expansions) |entry| if (entry.from == first.value) {
        const out = try alloc.alloc(u8, entry.to.len + text.len - first.len);
        @memcpy(out[0..entry.to.len], entry.to);
        @memcpy(out[entry.to.len..], text[first.len..]);
        return out;
    };
    var cp = first.value;
    for (upper_ranges) |range| if (cp >= range.first and cp <= range.last and (cp - range.first) % range.stride == 0) {
        cp = @intCast(@as(i32, @intCast(cp)) + range.delta);
        break;
    };
    if (cp == first.value) for (upper_pairs) |pair| if (pair.from == cp) {
        cp = pair.to;
        break;
    };
    var encoded: [4]u8 = undefined;
    const len = try std.unicode.utf8Encode(cp, &encoded);
    const out = try alloc.alloc(u8, len + text.len - first.len);
    @memcpy(out[0..len], encoded[0..len]);
    @memcpy(out[len..], text[first.len..]);
    return out;
}

// BMP first-code-unit uppercase mappings generated from Node v25.9.0, Unicode 17.0.
// Reproduce with the audited plan-core-uppercase.mjs. Astral first characters
// remain unchanged, matching JavaScript charAt(0). No host locale dependency.
const UpperRange = struct { first: u21, last: u21, stride: u21, delta: i32 };
const upper_ranges = [_]UpperRange{
    .{ .first = 0x61, .last = 0x7a, .stride = 1, .delta = -32 },
    .{ .first = 0xe0, .last = 0xf6, .stride = 1, .delta = -32 },
    .{ .first = 0xf8, .last = 0xfe, .stride = 1, .delta = -32 },
    .{ .first = 0x101, .last = 0x12f, .stride = 2, .delta = -1 },
    .{ .first = 0x133, .last = 0x137, .stride = 2, .delta = -1 },
    .{ .first = 0x13a, .last = 0x148, .stride = 2, .delta = -1 },
    .{ .first = 0x14b, .last = 0x177, .stride = 2, .delta = -1 },
    .{ .first = 0x17a, .last = 0x17e, .stride = 2, .delta = -1 },
    .{ .first = 0x1a1, .last = 0x1a5, .stride = 2, .delta = -1 },
    .{ .first = 0x1ce, .last = 0x1dc, .stride = 2, .delta = -1 },
    .{ .first = 0x1df, .last = 0x1ef, .stride = 2, .delta = -1 },
    .{ .first = 0x1f9, .last = 0x21f, .stride = 2, .delta = -1 },
    .{ .first = 0x223, .last = 0x233, .stride = 2, .delta = -1 },
    .{ .first = 0x247, .last = 0x24f, .stride = 2, .delta = -1 },
    .{ .first = 0x37b, .last = 0x37d, .stride = 1, .delta = 130 },
    .{ .first = 0x3ad, .last = 0x3af, .stride = 1, .delta = -37 },
    .{ .first = 0x3b1, .last = 0x3c1, .stride = 1, .delta = -32 },
    .{ .first = 0x3c3, .last = 0x3cb, .stride = 1, .delta = -32 },
    .{ .first = 0x3d9, .last = 0x3ef, .stride = 2, .delta = -1 },
    .{ .first = 0x430, .last = 0x44f, .stride = 1, .delta = -32 },
    .{ .first = 0x450, .last = 0x45f, .stride = 1, .delta = -80 },
    .{ .first = 0x461, .last = 0x481, .stride = 2, .delta = -1 },
    .{ .first = 0x48b, .last = 0x4bf, .stride = 2, .delta = -1 },
    .{ .first = 0x4c2, .last = 0x4ce, .stride = 2, .delta = -1 },
    .{ .first = 0x4d1, .last = 0x52f, .stride = 2, .delta = -1 },
    .{ .first = 0x561, .last = 0x586, .stride = 1, .delta = -48 },
    .{ .first = 0x10d0, .last = 0x10fa, .stride = 1, .delta = 3008 },
    .{ .first = 0x10fd, .last = 0x10ff, .stride = 1, .delta = 3008 },
    .{ .first = 0x13f8, .last = 0x13fd, .stride = 1, .delta = -8 },
    .{ .first = 0x1e01, .last = 0x1e95, .stride = 2, .delta = -1 },
    .{ .first = 0x1ea1, .last = 0x1eff, .stride = 2, .delta = -1 },
    .{ .first = 0x1f00, .last = 0x1f07, .stride = 1, .delta = 8 },
    .{ .first = 0x1f10, .last = 0x1f15, .stride = 1, .delta = 8 },
    .{ .first = 0x1f20, .last = 0x1f27, .stride = 1, .delta = 8 },
    .{ .first = 0x1f30, .last = 0x1f37, .stride = 1, .delta = 8 },
    .{ .first = 0x1f40, .last = 0x1f45, .stride = 1, .delta = 8 },
    .{ .first = 0x1f51, .last = 0x1f57, .stride = 2, .delta = 8 },
    .{ .first = 0x1f60, .last = 0x1f67, .stride = 1, .delta = 8 },
    .{ .first = 0x1f72, .last = 0x1f75, .stride = 1, .delta = 86 },
    .{ .first = 0x2170, .last = 0x217f, .stride = 1, .delta = -16 },
    .{ .first = 0x24d0, .last = 0x24e9, .stride = 1, .delta = -26 },
    .{ .first = 0x2c30, .last = 0x2c5f, .stride = 1, .delta = -48 },
    .{ .first = 0x2c68, .last = 0x2c6c, .stride = 2, .delta = -1 },
    .{ .first = 0x2c81, .last = 0x2ce3, .stride = 2, .delta = -1 },
    .{ .first = 0x2d00, .last = 0x2d25, .stride = 1, .delta = -7264 },
    .{ .first = 0xa641, .last = 0xa66d, .stride = 2, .delta = -1 },
    .{ .first = 0xa681, .last = 0xa69b, .stride = 2, .delta = -1 },
    .{ .first = 0xa723, .last = 0xa72f, .stride = 2, .delta = -1 },
    .{ .first = 0xa733, .last = 0xa76f, .stride = 2, .delta = -1 },
    .{ .first = 0xa77f, .last = 0xa787, .stride = 2, .delta = -1 },
    .{ .first = 0xa797, .last = 0xa7a9, .stride = 2, .delta = -1 },
    .{ .first = 0xa7b5, .last = 0xa7c3, .stride = 2, .delta = -1 },
    .{ .first = 0xa7cd, .last = 0xa7db, .stride = 2, .delta = -1 },
    .{ .first = 0xab70, .last = 0xabbf, .stride = 1, .delta = -38864 },
    .{ .first = 0xff41, .last = 0xff5a, .stride = 1, .delta = -32 },
};
const UpperPair = struct { from: u21, to: u21 };
const upper_pairs = [_]UpperPair{
    .{ .from = 0xb5, .to = 0x39c },
    .{ .from = 0xff, .to = 0x178 },
    .{ .from = 0x131, .to = 0x49 },
    .{ .from = 0x17f, .to = 0x53 },
    .{ .from = 0x180, .to = 0x243 },
    .{ .from = 0x183, .to = 0x182 },
    .{ .from = 0x185, .to = 0x184 },
    .{ .from = 0x188, .to = 0x187 },
    .{ .from = 0x18c, .to = 0x18b },
    .{ .from = 0x192, .to = 0x191 },
    .{ .from = 0x195, .to = 0x1f6 },
    .{ .from = 0x199, .to = 0x198 },
    .{ .from = 0x19a, .to = 0x23d },
    .{ .from = 0x19b, .to = 0xa7dc },
    .{ .from = 0x19e, .to = 0x220 },
    .{ .from = 0x1a8, .to = 0x1a7 },
    .{ .from = 0x1ad, .to = 0x1ac },
    .{ .from = 0x1b0, .to = 0x1af },
    .{ .from = 0x1b4, .to = 0x1b3 },
    .{ .from = 0x1b6, .to = 0x1b5 },
    .{ .from = 0x1b9, .to = 0x1b8 },
    .{ .from = 0x1bd, .to = 0x1bc },
    .{ .from = 0x1bf, .to = 0x1f7 },
    .{ .from = 0x1c5, .to = 0x1c4 },
    .{ .from = 0x1c6, .to = 0x1c4 },
    .{ .from = 0x1c8, .to = 0x1c7 },
    .{ .from = 0x1c9, .to = 0x1c7 },
    .{ .from = 0x1cb, .to = 0x1ca },
    .{ .from = 0x1cc, .to = 0x1ca },
    .{ .from = 0x1dd, .to = 0x18e },
    .{ .from = 0x1f2, .to = 0x1f1 },
    .{ .from = 0x1f3, .to = 0x1f1 },
    .{ .from = 0x1f5, .to = 0x1f4 },
    .{ .from = 0x23c, .to = 0x23b },
    .{ .from = 0x23f, .to = 0x2c7e },
    .{ .from = 0x240, .to = 0x2c7f },
    .{ .from = 0x242, .to = 0x241 },
    .{ .from = 0x250, .to = 0x2c6f },
    .{ .from = 0x251, .to = 0x2c6d },
    .{ .from = 0x252, .to = 0x2c70 },
    .{ .from = 0x253, .to = 0x181 },
    .{ .from = 0x254, .to = 0x186 },
    .{ .from = 0x256, .to = 0x189 },
    .{ .from = 0x257, .to = 0x18a },
    .{ .from = 0x259, .to = 0x18f },
    .{ .from = 0x25b, .to = 0x190 },
    .{ .from = 0x25c, .to = 0xa7ab },
    .{ .from = 0x260, .to = 0x193 },
    .{ .from = 0x261, .to = 0xa7ac },
    .{ .from = 0x263, .to = 0x194 },
    .{ .from = 0x264, .to = 0xa7cb },
    .{ .from = 0x265, .to = 0xa78d },
    .{ .from = 0x266, .to = 0xa7aa },
    .{ .from = 0x268, .to = 0x197 },
    .{ .from = 0x269, .to = 0x196 },
    .{ .from = 0x26a, .to = 0xa7ae },
    .{ .from = 0x26b, .to = 0x2c62 },
    .{ .from = 0x26c, .to = 0xa7ad },
    .{ .from = 0x26f, .to = 0x19c },
    .{ .from = 0x271, .to = 0x2c6e },
    .{ .from = 0x272, .to = 0x19d },
    .{ .from = 0x275, .to = 0x19f },
    .{ .from = 0x27d, .to = 0x2c64 },
    .{ .from = 0x280, .to = 0x1a6 },
    .{ .from = 0x282, .to = 0xa7c5 },
    .{ .from = 0x283, .to = 0x1a9 },
    .{ .from = 0x287, .to = 0xa7b1 },
    .{ .from = 0x288, .to = 0x1ae },
    .{ .from = 0x289, .to = 0x244 },
    .{ .from = 0x28a, .to = 0x1b1 },
    .{ .from = 0x28b, .to = 0x1b2 },
    .{ .from = 0x28c, .to = 0x245 },
    .{ .from = 0x292, .to = 0x1b7 },
    .{ .from = 0x29d, .to = 0xa7b2 },
    .{ .from = 0x29e, .to = 0xa7b0 },
    .{ .from = 0x345, .to = 0x399 },
    .{ .from = 0x371, .to = 0x370 },
    .{ .from = 0x373, .to = 0x372 },
    .{ .from = 0x377, .to = 0x376 },
    .{ .from = 0x3ac, .to = 0x386 },
    .{ .from = 0x3c2, .to = 0x3a3 },
    .{ .from = 0x3cc, .to = 0x38c },
    .{ .from = 0x3cd, .to = 0x38e },
    .{ .from = 0x3ce, .to = 0x38f },
    .{ .from = 0x3d0, .to = 0x392 },
    .{ .from = 0x3d1, .to = 0x398 },
    .{ .from = 0x3d5, .to = 0x3a6 },
    .{ .from = 0x3d6, .to = 0x3a0 },
    .{ .from = 0x3d7, .to = 0x3cf },
    .{ .from = 0x3f0, .to = 0x39a },
    .{ .from = 0x3f1, .to = 0x3a1 },
    .{ .from = 0x3f2, .to = 0x3f9 },
    .{ .from = 0x3f3, .to = 0x37f },
    .{ .from = 0x3f5, .to = 0x395 },
    .{ .from = 0x3f8, .to = 0x3f7 },
    .{ .from = 0x3fb, .to = 0x3fa },
    .{ .from = 0x4cf, .to = 0x4c0 },
    .{ .from = 0x1c80, .to = 0x412 },
    .{ .from = 0x1c81, .to = 0x414 },
    .{ .from = 0x1c82, .to = 0x41e },
    .{ .from = 0x1c83, .to = 0x421 },
    .{ .from = 0x1c84, .to = 0x422 },
    .{ .from = 0x1c85, .to = 0x422 },
    .{ .from = 0x1c86, .to = 0x42a },
    .{ .from = 0x1c87, .to = 0x462 },
    .{ .from = 0x1c88, .to = 0xa64a },
    .{ .from = 0x1c8a, .to = 0x1c89 },
    .{ .from = 0x1d79, .to = 0xa77d },
    .{ .from = 0x1d7d, .to = 0x2c63 },
    .{ .from = 0x1d8e, .to = 0xa7c6 },
    .{ .from = 0x1e9b, .to = 0x1e60 },
    .{ .from = 0x1f70, .to = 0x1fba },
    .{ .from = 0x1f71, .to = 0x1fbb },
    .{ .from = 0x1f76, .to = 0x1fda },
    .{ .from = 0x1f77, .to = 0x1fdb },
    .{ .from = 0x1f78, .to = 0x1ff8 },
    .{ .from = 0x1f79, .to = 0x1ff9 },
    .{ .from = 0x1f7a, .to = 0x1fea },
    .{ .from = 0x1f7b, .to = 0x1feb },
    .{ .from = 0x1f7c, .to = 0x1ffa },
    .{ .from = 0x1f7d, .to = 0x1ffb },
    .{ .from = 0x1fb0, .to = 0x1fb8 },
    .{ .from = 0x1fb1, .to = 0x1fb9 },
    .{ .from = 0x1fbe, .to = 0x399 },
    .{ .from = 0x1fd0, .to = 0x1fd8 },
    .{ .from = 0x1fd1, .to = 0x1fd9 },
    .{ .from = 0x1fe0, .to = 0x1fe8 },
    .{ .from = 0x1fe1, .to = 0x1fe9 },
    .{ .from = 0x1fe5, .to = 0x1fec },
    .{ .from = 0x214e, .to = 0x2132 },
    .{ .from = 0x2184, .to = 0x2183 },
    .{ .from = 0x2c61, .to = 0x2c60 },
    .{ .from = 0x2c65, .to = 0x23a },
    .{ .from = 0x2c66, .to = 0x23e },
    .{ .from = 0x2c73, .to = 0x2c72 },
    .{ .from = 0x2c76, .to = 0x2c75 },
    .{ .from = 0x2cec, .to = 0x2ceb },
    .{ .from = 0x2cee, .to = 0x2ced },
    .{ .from = 0x2cf3, .to = 0x2cf2 },
    .{ .from = 0x2d27, .to = 0x10c7 },
    .{ .from = 0x2d2d, .to = 0x10cd },
    .{ .from = 0xa77a, .to = 0xa779 },
    .{ .from = 0xa77c, .to = 0xa77b },
    .{ .from = 0xa78c, .to = 0xa78b },
    .{ .from = 0xa791, .to = 0xa790 },
    .{ .from = 0xa793, .to = 0xa792 },
    .{ .from = 0xa794, .to = 0xa7c4 },
    .{ .from = 0xa7c8, .to = 0xa7c7 },
    .{ .from = 0xa7ca, .to = 0xa7c9 },
    .{ .from = 0xa7f6, .to = 0xa7f5 },
    .{ .from = 0xab53, .to = 0xa7b3 },
};
const UpperExpansion = struct { from: u21, to: []const u8 };
const upper_expansions = [_]UpperExpansion{
    .{ .from = 0xdf, .to = "SS" },
    .{ .from = 0x149, .to = "ʼN" },
    .{ .from = 0x1f0, .to = "J̌" },
    .{ .from = 0x390, .to = "Ϊ́" },
    .{ .from = 0x3b0, .to = "Ϋ́" },
    .{ .from = 0x587, .to = "ԵՒ" },
    .{ .from = 0x1e96, .to = "H̱" },
    .{ .from = 0x1e97, .to = "T̈" },
    .{ .from = 0x1e98, .to = "W̊" },
    .{ .from = 0x1e99, .to = "Y̊" },
    .{ .from = 0x1e9a, .to = "Aʾ" },
    .{ .from = 0x1f50, .to = "Υ̓" },
    .{ .from = 0x1f52, .to = "Υ̓̀" },
    .{ .from = 0x1f54, .to = "Υ̓́" },
    .{ .from = 0x1f56, .to = "Υ̓͂" },
    .{ .from = 0x1f80, .to = "ἈΙ" },
    .{ .from = 0x1f81, .to = "ἉΙ" },
    .{ .from = 0x1f82, .to = "ἊΙ" },
    .{ .from = 0x1f83, .to = "ἋΙ" },
    .{ .from = 0x1f84, .to = "ἌΙ" },
    .{ .from = 0x1f85, .to = "ἍΙ" },
    .{ .from = 0x1f86, .to = "ἎΙ" },
    .{ .from = 0x1f87, .to = "ἏΙ" },
    .{ .from = 0x1f88, .to = "ἈΙ" },
    .{ .from = 0x1f89, .to = "ἉΙ" },
    .{ .from = 0x1f8a, .to = "ἊΙ" },
    .{ .from = 0x1f8b, .to = "ἋΙ" },
    .{ .from = 0x1f8c, .to = "ἌΙ" },
    .{ .from = 0x1f8d, .to = "ἍΙ" },
    .{ .from = 0x1f8e, .to = "ἎΙ" },
    .{ .from = 0x1f8f, .to = "ἏΙ" },
    .{ .from = 0x1f90, .to = "ἨΙ" },
    .{ .from = 0x1f91, .to = "ἩΙ" },
    .{ .from = 0x1f92, .to = "ἪΙ" },
    .{ .from = 0x1f93, .to = "ἫΙ" },
    .{ .from = 0x1f94, .to = "ἬΙ" },
    .{ .from = 0x1f95, .to = "ἭΙ" },
    .{ .from = 0x1f96, .to = "ἮΙ" },
    .{ .from = 0x1f97, .to = "ἯΙ" },
    .{ .from = 0x1f98, .to = "ἨΙ" },
    .{ .from = 0x1f99, .to = "ἩΙ" },
    .{ .from = 0x1f9a, .to = "ἪΙ" },
    .{ .from = 0x1f9b, .to = "ἫΙ" },
    .{ .from = 0x1f9c, .to = "ἬΙ" },
    .{ .from = 0x1f9d, .to = "ἭΙ" },
    .{ .from = 0x1f9e, .to = "ἮΙ" },
    .{ .from = 0x1f9f, .to = "ἯΙ" },
    .{ .from = 0x1fa0, .to = "ὨΙ" },
    .{ .from = 0x1fa1, .to = "ὩΙ" },
    .{ .from = 0x1fa2, .to = "ὪΙ" },
    .{ .from = 0x1fa3, .to = "ὫΙ" },
    .{ .from = 0x1fa4, .to = "ὬΙ" },
    .{ .from = 0x1fa5, .to = "ὭΙ" },
    .{ .from = 0x1fa6, .to = "ὮΙ" },
    .{ .from = 0x1fa7, .to = "ὯΙ" },
    .{ .from = 0x1fa8, .to = "ὨΙ" },
    .{ .from = 0x1fa9, .to = "ὩΙ" },
    .{ .from = 0x1faa, .to = "ὪΙ" },
    .{ .from = 0x1fab, .to = "ὫΙ" },
    .{ .from = 0x1fac, .to = "ὬΙ" },
    .{ .from = 0x1fad, .to = "ὭΙ" },
    .{ .from = 0x1fae, .to = "ὮΙ" },
    .{ .from = 0x1faf, .to = "ὯΙ" },
    .{ .from = 0x1fb2, .to = "ᾺΙ" },
    .{ .from = 0x1fb3, .to = "ΑΙ" },
    .{ .from = 0x1fb4, .to = "ΆΙ" },
    .{ .from = 0x1fb6, .to = "Α͂" },
    .{ .from = 0x1fb7, .to = "Α͂Ι" },
    .{ .from = 0x1fbc, .to = "ΑΙ" },
    .{ .from = 0x1fc2, .to = "ῊΙ" },
    .{ .from = 0x1fc3, .to = "ΗΙ" },
    .{ .from = 0x1fc4, .to = "ΉΙ" },
    .{ .from = 0x1fc6, .to = "Η͂" },
    .{ .from = 0x1fc7, .to = "Η͂Ι" },
    .{ .from = 0x1fcc, .to = "ΗΙ" },
    .{ .from = 0x1fd2, .to = "Ϊ̀" },
    .{ .from = 0x1fd3, .to = "Ϊ́" },
    .{ .from = 0x1fd6, .to = "Ι͂" },
    .{ .from = 0x1fd7, .to = "Ϊ͂" },
    .{ .from = 0x1fe2, .to = "Ϋ̀" },
    .{ .from = 0x1fe3, .to = "Ϋ́" },
    .{ .from = 0x1fe4, .to = "Ρ̓" },
    .{ .from = 0x1fe6, .to = "Υ͂" },
    .{ .from = 0x1fe7, .to = "Ϋ͂" },
    .{ .from = 0x1ff2, .to = "ῺΙ" },
    .{ .from = 0x1ff3, .to = "ΩΙ" },
    .{ .from = 0x1ff4, .to = "ΏΙ" },
    .{ .from = 0x1ff6, .to = "Ω͂" },
    .{ .from = 0x1ff7, .to = "Ω͂Ι" },
    .{ .from = 0x1ffc, .to = "ΩΙ" },
    .{ .from = 0xfb00, .to = "FF" },
    .{ .from = 0xfb01, .to = "FI" },
    .{ .from = 0xfb02, .to = "FL" },
    .{ .from = 0xfb03, .to = "FFI" },
    .{ .from = 0xfb04, .to = "FFL" },
    .{ .from = 0xfb05, .to = "ST" },
    .{ .from = 0xfb06, .to = "ST" },
    .{ .from = 0xfb13, .to = "ՄՆ" },
    .{ .from = 0xfb14, .to = "ՄԵ" },
    .{ .from = 0xfb15, .to = "ՄԻ" },
    .{ .from = 0xfb16, .to = "ՎՆ" },
    .{ .from = 0xfb17, .to = "ՄԽ" },
};

const OhSnap = @import("ohsnap");
const oh = OhSnap{};

test "plan numbered extraction preserves source header, cleanup, precedence and remainder behavior" {
    var state = State.init(std.testing.allocator);
    defer state.deinit();
    state.enterPlan();
    try std.testing.expect(try state.parsePlan(
        "Introduction\n### **pLaN**：**\n9) **inspect** the `engine`\n- ignored bullet text\n2. [write tests](https://example.test) now\n\n## Later section\n70. final check",
    ));
    const data = try state.dataJson();
    defer state.alloc.free(data);
    try oh.snap(@src(),
        \\[]u8
        \\  "{"mode":"plan","steps":[{"step":1,"text":"Inspect the engine","completed":false},{"step":2,"text":"Write tests now","completed":false},{"step":3,"text":"Final check","completed":false}]}"
    ).expectEqual(data);
}

test "plan bullet extraction retains installed inner-star and raw-length behavior" {
    var state = State.init(std.testing.allocator);
    defer state.deinit();
    try std.testing.expect(try state.parsePlan("Plan:\n- **inspect** the engine\n* review the **tool** calls\n- tiny\n- abcd\n"));
    const data = try state.dataJson();
    defer state.alloc.free(data);
    try oh.snap(@src(),
        \\[]u8
        \\  "{"mode":"normal","steps":[{"step":1,"text":"Inspect","completed":false},{"step":2,"text":"Review the","completed":false}]}"
    ).expectEqual(data);
    try std.testing.expect(try state.parsePlan("Plan:\n1. tiny\n2. abcd\n3. **abc**\n- inspect the engine"));
    try std.testing.expectEqual(@as(usize, 1), state.steps.items.len);
    try std.testing.expectEqualStrings("Inspect the engine", state.steps.items[0].text);
}

test "plan missing header or unusable list preserves the active plan" {
    var state = State.init(std.testing.allocator);
    defer state.deinit();
    try std.testing.expect(try state.parsePlan("Plan:\n1. inspect the engine"));
    const before = try state.dataJson();
    defer state.alloc.free(before);
    for ([_][]const u8{
        "## Plan\n1. inspect files", "Plan: 1. inspect files",    "#### Plan:\n1. inspect files",
        "Plan:\n1. tiny\n- abcd",    "A Plan:\n1. inspect files", "Plan:\nthere is no list",
    }) |text| {
        try std.testing.expect(!try state.parsePlan(text));
        const after = try state.dataJson();
        defer state.alloc.free(after);
        try std.testing.expectEqualStrings(before, after);
    }
}

test "plan cleanup counts UTF16 units and uppercases the first BMP character" {
    var state = State.init(std.testing.allocator);
    defer state.deinit();
    try std.testing.expect(try state.parsePlan("Plan:\n1. élève in the café\n2. ßeta read path\n3. İSTANBUL route\n4. aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa😀😀😀😀 terminal text"));
    const data = try state.dataJson();
    defer state.alloc.free(data);
    try oh.snap(@src(),
        \\[]u8
        \\  "{"mode":"normal","steps":[{"step":1,"text":"Élève in the café","completed":false},{"step":2,"text":"SSeta read path","completed":false},{"step":3,"text":"İSTANBUL route","completed":false},{"step":4,"text":"Aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa😀😀...","completed":false}]}"
    ).expectEqual(data);
}

test "plan truncation never creates a split surrogate or invalid UTF8" {
    var state = State.init(std.testing.allocator);
    defer state.deinit();
    try std.testing.expect(try state.parsePlan("Plan:\n1. aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa😀 more trailing text"));
    try std.testing.expectEqualStrings("Aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa...", state.steps.items[0].text);
    try std.testing.expect(std.unicode.utf8ValidateSlice(state.steps.items[0].text));
}

test "plan progress ignores unknown duplicate malformed and overflowing DONE markers" {
    var state = State.init(std.testing.allocator);
    defer state.deinit();
    state.enterPlan();
    try std.testing.expect(try state.parsePlan("Plan:\n1. inspect the engine\n2. verify the parser"));
    try std.testing.expect(!state.applyDone("[DONE:1]"));
    try state.execute();
    try std.testing.expect(state.applyDone("[done:02] [DONE:2] [DONE:99] [DONE: 1] [DONE:-1] [DONE:9999999999999999999999999999999999999999]"));
    try std.testing.expectEqual(@as(usize, 1), state.completedCount());
    try std.testing.expect(!state.allDone());
    const status = try state.statusText();
    defer state.alloc.free(status);
    try oh.snap(@src(),
        \\[]u8
        \\  "Plan (execute):
        \\○ Inspect the engine
        \\✓ Verify the parser"
    ).expectEqual(status);
    try std.testing.expect(state.applyDone("[DoNe:1]"));
    try std.testing.expect(state.allDone());
    try std.testing.expect(!state.applyDone("[DONE:1]"));
}

test "plan clone is detached and transitions clear completed steps" {
    var state = State.init(std.testing.allocator);
    defer state.deinit();
    state.enterPlan();
    try std.testing.expect(try state.parsePlan("Plan:\n1. inspect the engine"));
    try state.execute();
    var copy = try state.clone();
    defer copy.deinit();
    try std.testing.expect(copy.applyDone("[DONE:1]"));
    try std.testing.expect(!state.allDone());
    state.enterPlan();
    try std.testing.expectEqual(@as(usize, 0), state.steps.items.len);
    try std.testing.expect(!state.allDone());
    state.normal();
    try state.execute();
    try std.testing.expectEqual(Mode.normal, state.mode);
    try std.testing.expect(copy.allDone());
    try std.testing.expectEqualStrings("Inspect the engine", copy.steps.items[0].text);
    copy.normal();
    try std.testing.expectEqual(@as(usize, 0), copy.steps.items.len);
    const empty_status = try copy.statusText();
    defer copy.alloc.free(empty_status);
    try std.testing.expectEqualStrings("No active plan. Use /plan to start.", empty_status);
}

test "plan restore validates the whole record before publication" {
    var state = State.init(std.testing.allocator);
    defer state.deinit();
    try state.restoreJson("{\"mode\":\"execute\",\"future\":42,\"steps\":[{\"step\":8,\"text\":\"Review branch\",\"completed\":true,\"future\":0}]}");
    const before = try state.dataJson();
    defer state.alloc.free(before);
    for ([_][]const u8{
        "{}",                                                                                    "{\"mode\":\"surprise\",\"steps\":[]}",                                                                                                       "{\"mode\":\"plan\",\"steps\":[{\"step\":1,\"text\":\"Good\",\"completed\":false},{\"step\":2,\"text\":0,\"completed\":false}]}",
        "{\"mode\":\"execute\",\"steps\":[{\"step\":0,\"text\":\"Bad\",\"completed\":false}]}",  "{\"mode\":\"plan\",\"steps\":[{\"step\":1,\"text\":\"First\",\"completed\":false},{\"step\":1,\"text\":\"Duplicate\",\"completed\":true}]}", "{\"mode\":\"normal\",\"steps\":[{\"step\":1.5,\"text\":\"Bad\",\"completed\":false}]}",
        "{\"mode\":\"plan\",\"steps\":[{\"step\":1,\"text\":\"Bad\",\"completed\":\"false\"}]}", "{\"mode\":\"plan\",\"mode\":\"execute\",\"steps\":[]}",                                                                                      "{\"mode\":\"plan\",\"steps\":[{\"step\":1,\"text\":\"\\ud800\",\"completed\":false}]}",
    }) |raw| {
        try std.testing.expectError(error.InvalidPlan, state.restoreJson(raw));
        const after = try state.dataJson();
        defer state.alloc.free(after);
        try std.testing.expectEqualStrings(before, after);
    }
    try std.testing.expect(state.allDone());
}

test "plan provider context follows mode and remaining progress" {
    var state = State.init(std.testing.allocator);
    defer state.deinit();
    try std.testing.expect((try state.contextText()) == null);
    state.enterPlan();
    const plan_mode_context = (try state.contextText()) orelse return error.TestUnexpectedResult;
    defer state.alloc.free(plan_mode_context);
    try std.testing.expect(isObsoleteContext(plan_mode_context));
    try std.testing.expect(std.mem.indexOf(u8, plan_mode_context, "Plan:") != null);
    try std.testing.expect(std.mem.indexOf(u8, plan_mode_context, "read-only") != null);
    try std.testing.expect(try state.parsePlan("Plan:\n1. inspect the engine\n2. verify the parser"));
    try state.execute();
    try std.testing.expect(state.applyDone("[DONE:1]"));
    const context = (try state.contextText()) orelse return error.TestUnexpectedResult;
    defer state.alloc.free(context);
    try std.testing.expect(std.mem.indexOf(u8, context, "2. Verify the parser") != null);
    try std.testing.expect(std.mem.indexOf(u8, context, "1. Inspect the engine") == null);
    try std.testing.expect(std.mem.indexOf(u8, context, "[DONE:n]") != null);
    try std.testing.expect(!isObsoleteContext("An ordinary discussion about plan mode."));
}

test "plan allocation failures preserve parsed and restored state and release owned clones" {
    try std.testing.checkAllAllocationFailures(std.testing.allocator, struct {
        fn run(alloc: std.mem.Allocator) !void {
            var state = State.init(alloc);
            defer state.deinit();
            state.enterPlan();
            try std.testing.expect(try state.parsePlan("Plan:\n1. inspect the engine"));
            const old_ptr = state.steps.items[0].text.ptr;
            _ = state.parsePlan("Plan:\n1. **ß**eta aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa\n2. verify the runtime") catch |err| {
                try std.testing.expectEqual(old_ptr, state.steps.items[0].text.ptr);
                return err;
            };
            const new_ptr = state.steps.items[0].text.ptr;
            state.restoreJson("{\"mode\":\"execute\",\"steps\":[{\"step\":9,\"text\":\"Restore branch\",\"completed\":false}]}") catch |err| {
                try std.testing.expectEqual(new_ptr, state.steps.items[0].text.ptr);
                return err;
            };
            var copy = try state.clone();
            defer copy.deinit();
            const data = try copy.dataJson();
            defer alloc.free(data);
            const status = try copy.statusText();
            defer alloc.free(status);
            if (try copy.contextText()) |context| alloc.free(context);
        }
    }.run, .{});
}

test "plan reference matrix retains whitespace header and markup edge behavior" {
    const Case = struct { name: []const u8, text: []const u8, found: bool = true };
    const cases = [_]Case{
        .{ .name = "crlf", .text = "\r\n\t**Plan:**\r\n  8. inspect\tthe\u{a0}engine\r\n  1) verify tests\r\n" },
        .{ .name = "split_number", .text = "Plan:\n1.\n\n2. second line description\n3. third line description" },
        .{ .name = "markup_runs", .text = "Plan:\n1. ***inspect*** the ``engine``\n2. [review [nested] label](url) now\n3. plain `code` and *italic* text" },
        .{ .name = "blank_suffix", .text = "Plan:\n\n**\n\n1. inspect the engine" },
        .{ .name = "cross_header", .text = "\n\n##\n**Plan**\n：\n**\n1. inspect the engine" },
        .{ .name = "bullet_separator", .text = "Plan:\n- first item\u{2028}- second item\n" },
        .{ .name = "astral", .text = "Plan:\n1. 𐐨 review engine\n" },
        .{ .name = "empty_bullet", .text = "Plan:\n-   \n* inspect the engine\n" },
        .{ .name = "empty_number", .text = "Plan:\n1.   \n- inspect the engine\n2. verify the parser\n" },
        .{ .name = "whitespace", .text = " \n\t\n\u{a0}\n", .found = false },
    };
    var result: std.ArrayList(u8) = .empty;
    defer result.deinit(std.testing.allocator);
    for (cases, 0..) |case, i| {
        var state = State.init(std.testing.allocator);
        defer state.deinit();
        try std.testing.expectEqual(case.found, try state.parsePlan(case.text));
        if (i > 0) try result.append(std.testing.allocator, '\n');
        try result.appendSlice(std.testing.allocator, case.name);
        try result.append(std.testing.allocator, '=');
        for (state.steps.items, 0..) |step, j| {
            if (j > 0) try result.append(std.testing.allocator, '|');
            try result.appendSlice(std.testing.allocator, step.text);
        }
    }
    try oh.snap(@src(),
        \\[]u8
        \\  "crlf=Inspect the engine|Verify tests
        \\split_number=2. second line description|Third line description
        \\markup_runs=*inspect* the `engine`|[review [nested] label](url) now|Plain code and italic text
        \\blank_suffix=Inspect the engine
        \\cross_header=Inspect the engine
        \\bullet_separator=First item - second item
        \\astral=𐐨 review engine
        \\empty_bullet=Inspect the engine
        \\empty_number=- inspect the engine|Verify the parser
        \\whitespace="
    ).expectEqual(result.items);
}

test "plan BMP uppercase agrees with the installed runtime for every valid code point" {
    // Independent Node 25.9.0/Unicode17 reference: uppercase each nonsurrogate
    // BMP character, hash its UTF8 bytes followed by NUL, in code point order.
    var hasher = std.crypto.hash.sha2.Sha256.init(.{});
    var storage: [16]u8 = undefined;
    var scratch = std.heap.FixedBufferAllocator.init(&storage);
    for (0..0x10000) |value| {
        if (value >= 0xd800 and value <= 0xdfff) continue;
        var input: [4]u8 = undefined;
        const len = try std.unicode.utf8Encode(@intCast(value), &input);
        const upper = try upperFirst(scratch.allocator(), input[0..len]);
        hasher.update(upper);
        hasher.update(&.{0});
        scratch.reset();
    }
    var digest: [32]u8 = undefined;
    hasher.final(&digest);
    const hex = std.fmt.bytesToHex(digest, .lower);
    try std.testing.expectEqualStrings("4d0d11a538d826f1e43f55281afdddba16e890686ba0ac0894ccc2e45e923b67", &hex);
}

test "plan long whitespace prefixes preserve later valid headers and list entries" {
    var text: std.ArrayList(u8) = .empty;
    defer text.deinit(std.testing.allocator);
    for (0..4096) |_| try text.appendSlice(std.testing.allocator, " \n");
    try text.appendSlice(std.testing.allocator, "Plan without colon\nPlan:\n");
    for (0..4096) |_| try text.appendSlice(std.testing.allocator, " \n");
    try text.appendSlice(std.testing.allocator, "1. inspect the engine\n");
    var state = State.init(std.testing.allocator);
    defer state.deinit();
    try std.testing.expect(try state.parsePlan(text.items));
    try std.testing.expectEqual(@as(usize, 1), state.steps.items.len);
    try std.testing.expectEqualStrings("Inspect the engine", state.steps.items[0].text);
}

test "plan parser mutation property preserves prior state on rejection and round trips on success" {
    const zc = @import("zcheck");
    try zc.check(struct {
        fn prop(args: struct { bytes: [32]u8, pick: u8, replacement: u8 }) bool {
            return run(args.bytes, args.pick, args.replacement) catch false;
        }
        fn run(bytes: [32]u8, pick: u8, replacement: u8) !bool {
            var printable: [32]u8 = undefined;
            for (bytes, 0..) |b, i| printable[i] = 32 + b % 95;
            const prefix = "Plan:\n1. ";
            var input: [prefix.len + printable.len]u8 = undefined;
            @memcpy(input[0..prefix.len], prefix);
            @memcpy(input[prefix.len..], &printable);
            input[pick % input.len] = replacement;
            var state = State.init(std.testing.allocator);
            defer state.deinit();
            state.enterPlan();
            if (!try state.parsePlan("Plan:\n1. Preserve this plan")) return false;
            const before = try state.dataJson();
            defer state.alloc.free(before);
            const found = state.parsePlan(&input) catch |err| switch (err) {
                error.InvalidPlan => false,
                else => return err,
            };
            const after = try state.dataJson();
            defer state.alloc.free(after);
            if (!found) return std.mem.eql(u8, before, after);
            if (state.mode != .plan or state.steps.items.len == 0) return false;
            for (state.steps.items, 0..) |step, i| {
                if (step.step != i + 1 or step.completed or !std.unicode.utf8ValidateSlice(step.text)) return false;
            }
            var restored = State.init(std.testing.allocator);
            defer restored.deinit();
            try restored.restoreJson(after);
            const roundtrip = try restored.dataJson();
            defer restored.alloc.free(roundtrip);
            return std.mem.eql(u8, after, roundtrip);
        }
    }.prop, .{ .iterations = 256, .seed = 0x1020a });
}
