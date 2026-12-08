//! The names pz uses for the systems it talks to, set from the user's settings.
//!
//! The source says `hub`, `bmcp` and `mstore`. A user whose hub, bundled MCP
//! servers or memory store are called something else names them once, in the
//! `hub` block of `~/.pz/settings.json`:
//!
//!     "hub": { "name": "...", "mcp": "...", "memory": "..." }
//!
//! Each value is one lowercase word. `real` turns a name pz built from the
//! neutral words into the name on the wire, in a header, an environment
//! variable, a tool name, a file name or an executable name: every neutral word
//! in it is replaced by the configured one, in the same case (`hub`, `Hub`,
//! `HUB`). Without the block the neutral words stand: that is the documented
//! default, not a fallback, and a block that is wrong is an error.
const std = @import("std");

pub const Roots = struct {
    /// The hub: provider id, MCP server name, header and environment names,
    /// tool-name prefix, extension and directory names.
    hub: []const u8 = "hub",
    /// The bundled MCP servers: `<mcp>-<tool>.exe` and their environment names.
    mcp: []const u8 = "bmcp",
    /// The memory store: its program, tools and environment names.
    mem: []const u8 = "mstore",
};

pub const default_roots: Roots = .{};

pub const Error = error{
    /// The `hub` block is not an object.
    HubBlockNotObject,
    /// The `hub` block has a key pz does not know.
    HubBlockUnknownKey,
    /// A value in the `hub` block is not a string.
    HubBlockWrongType,
    /// A value is not one lowercase word of 2 to 32 letters and digits.
    HubBlockBadName,
    OutOfMemory,
};

var active: Roots = .{};
var configured = false;
var lock: std.atomic.Value(u32) = .init(0);
var map: std.StringHashMapUnmanaged([]const u8) = .empty;

fn acquire() void {
    while (lock.cmpxchgWeak(0, 1, .acquire, .monotonic) != null) std.atomic.spinLoopHint();
}

fn release() void {
    lock.store(0, .release);
}

pub fn validName(s: []const u8) bool {
    if (s.len < 2 or s.len > 32) return false;
    for (s) |c| {
        if (!((c >= 'a' and c <= 'z') or (c >= '0' and c <= '9'))) return false;
    }
    return s[0] >= 'a' and s[0] <= 'z';
}

/// Read the `hub` value of a settings file. `null` is "no block".
pub fn fromJson(block: ?std.json.Value) Error!Roots {
    var out: Roots = .{};
    const value = block orelse return out;
    const obj = switch (value) {
        .object => |o| o,
        else => return error.HubBlockNotObject,
    };
    var it = obj.iterator();
    while (it.next()) |entry| {
        const key = entry.key_ptr.*;
        const text = switch (entry.value_ptr.*) {
            .string => |s| s,
            else => return error.HubBlockWrongType,
        };
        if (!validName(text)) return error.HubBlockBadName;
        if (std.mem.eql(u8, key, "name")) {
            out.hub = text;
        } else if (std.mem.eql(u8, key, "mcp")) {
            out.mcp = text;
        } else if (std.mem.eql(u8, key, "memory")) {
            out.mem = text;
        } else return error.HubBlockUnknownKey;
    }
    return out;
}

/// Make `roots` the names of the run. Called once, before the first name is
/// used; the strings must outlive the run.
pub fn configure(roots: Roots) Error!void {
    if (!validName(roots.hub) or !validName(roots.mcp) or !validName(roots.mem)) return error.HubBlockBadName;
    const keep = std.heap.page_allocator;
    const own: Roots = .{
        .hub = keep.dupe(u8, roots.hub) catch return error.OutOfMemory,
        .mcp = keep.dupe(u8, roots.mcp) catch return error.OutOfMemory,
        .mem = keep.dupe(u8, roots.mem) catch return error.OutOfMemory,
    };
    acquire();
    defer release();
    active = own;
    configured = !(std.mem.eql(u8, roots.hub, default_roots.hub) and
        std.mem.eql(u8, roots.mcp, default_roots.mcp) and
        std.mem.eql(u8, roots.mem, default_roots.mem));
    map = .empty; // earlier results are dropped with their arena, below
}

/// Back to the neutral words (tests).
pub fn reset() void {
    acquire();
    defer release();
    active = .{};
    configured = false;
    map = .empty;
}

pub fn current() Roots {
    return active;
}

/// True when `id` is the hub's provider id.
pub fn isHub(id: []const u8) bool {
    return std.mem.eql(u8, id, active.hub);
}

/// The same, ignoring case (provider keys of a settings file).
pub fn isHubIgnoreCase(id: []const u8) bool {
    return std.ascii.eqlIgnoreCase(id, active.hub);
}

fn isLetterOrDigit(c: u8) bool {
    return std.ascii.isAlphanumeric(c);
}

fn caseKind(s: []const u8) enum { lower, title, upper } {
    if (std.ascii.isUpper(s[0])) {
        if (s.len > 1 and std.ascii.isUpper(s[1])) return .upper;
        return .title;
    }
    return .lower;
}

fn appendRoot(list: *std.ArrayList(u8), alloc: std.mem.Allocator, root: []const u8, kind: @TypeOf(caseKind("a"))) !void {
    switch (kind) {
        .lower => try list.appendSlice(alloc, root),
        .title => {
            try list.append(alloc, std.ascii.toUpper(root[0]));
            try list.appendSlice(alloc, root[1..]);
        },
        .upper => for (root) |c| try list.append(alloc, std.ascii.toUpper(c)),
    }
}

/// `s` with every neutral word replaced by the configured one. The caller
/// frees the result.
pub fn substitute(alloc: std.mem.Allocator, s: []const u8, r: Roots) ![]u8 {
    const words = [_]struct { neutral: []const u8, real: []const u8 }{
        .{ .neutral = default_roots.hub, .real = r.hub },
        .{ .neutral = default_roots.mcp, .real = r.mcp },
        .{ .neutral = default_roots.mem, .real = r.mem },
    };
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(alloc);
    var i: usize = 0;
    scan: while (i < s.len) {
        // A neutral word starts at a boundary: not after a letter or digit.
        if (i == 0 or !isLetterOrDigit(s[i - 1])) {
            for (words) |w| {
                if (i + w.neutral.len > s.len) continue;
                const cand = s[i .. i + w.neutral.len];
                if (!std.ascii.eqlIgnoreCase(cand, w.neutral)) continue;
                const kind = caseKind(cand);
                // The word ends at a boundary: not before a letter of its case.
                if (i + w.neutral.len < s.len) {
                    const next = s[i + w.neutral.len];
                    const continues = switch (kind) {
                        .upper => std.ascii.isUpper(next) or std.ascii.isDigit(next),
                        else => std.ascii.isLower(next) or std.ascii.isDigit(next),
                    };
                    if (continues) continue;
                }
                // The letters after the first must match the case kind.
                var ok = true;
                for (cand[1..]) |c| switch (kind) {
                    .upper => if (!std.ascii.isUpper(c)) {
                        ok = false;
                    },
                    else => if (!std.ascii.isLower(c)) {
                        ok = false;
                    },
                };
                if (!ok) continue;
                try appendRoot(&out, alloc, w.real, kind);
                i += w.neutral.len;
                continue :scan;
            }
        }
        try out.append(alloc, s[i]);
        i += 1;
    }
    return out.toOwnedSlice(alloc);
}

/// The wire form of a name built from the neutral words. Without a `hub`
/// block it is `s` itself. The result lives for the rest of the run.
pub fn real(s: []const u8) []const u8 {
    acquire();
    defer release();
    if (!configured) return s;
    if (map.get(s)) |hit| return hit;
    const alloc = std.heap.page_allocator;
    const out = substitute(alloc, s, active) catch return s;
    const key = alloc.dupe(u8, s) catch return out;
    map.put(alloc, key, out) catch {};
    return out;
}

/// `real` into a caller's buffer, for the places that cannot hold a global.
pub fn realAlloc(alloc: std.mem.Allocator, s: []const u8) ![]u8 {
    acquire();
    const r = if (configured) active else default_roots;
    release();
    return substitute(alloc, s, r);
}

test "NAMES default roots leave every name as it is" {
    reset();
    try std.testing.expectEqualStrings("x-hub-identity", real("x-hub-identity"));
    try std.testing.expect(isHub("hub"));
    try std.testing.expect(!isHub("meh"));
}

test "NAMES a configured block renames each word in its case and only at word edges" {
    defer reset();
    try configure(.{ .hub = "portal", .mcp = "tools", .mem = "recall" });
    try std.testing.expectEqualStrings("x-portal-identity", real("x-hub-identity"));
    try std.testing.expectEqualStrings("X-Portal-Harness-Version", real("X-Hub-Harness-Version"));
    try std.testing.expectEqualStrings("PORTAL_MCP_TOKEN", real("HUB_MCP_TOKEN"));
    try std.testing.expectEqualStrings("mcp__portal__subagent_spawn", real("mcp__hub__subagent_spawn"));
    try std.testing.expectEqualStrings("portal_subagent_spawn", real("hub_subagent_spawn"));
    try std.testing.expectEqualStrings("provider-portal.ts", real("provider-hub.ts"));
    try std.testing.expectEqualStrings("portal-auto", real("hub-auto"));
    try std.testing.expectEqualStrings("tools-fs.exe", real("bmcp-fs.exe"));
    try std.testing.expectEqualStrings("PZ_TOOLS_DIR", real("PZ_BMCP_DIR"));
    try std.testing.expectEqualStrings("recall.exe", real("mstore.exe"));
    try std.testing.expectEqualStrings("RECALL_BIN", real("MSTORE_BIN"));
    // a word inside another word is not the neutral word
    try std.testing.expectEqualStrings("github.com/hubble", real("github.com/hubble"));
    try std.testing.expect(isHub("portal"));
    try std.testing.expect(!isHub("hub"));
    try std.testing.expect(isHubIgnoreCase("Portal"));
}

test "NAMES the settings block is checked strictly" {
    const alloc = std.testing.allocator;
    const parse = struct {
        fn run(a: std.mem.Allocator, text: []const u8) !std.json.Parsed(std.json.Value) {
            return std.json.parseFromSlice(std.json.Value, a, text, .{});
        }
    }.run;
    {
        const p = try parse(alloc, "{\"name\":\"portal\",\"mcp\":\"tools\",\"memory\":\"recall\"}");
        defer p.deinit();
        const r = try fromJson(p.value);
        try std.testing.expectEqualStrings("portal", r.hub);
        try std.testing.expectEqualStrings("tools", r.mcp);
        try std.testing.expectEqualStrings("recall", r.mem);
    }
    const bad = [_]struct { text: []const u8, err: Error }{
        .{ .text = "[]", .err = error.HubBlockNotObject },
        .{ .text = "{\"nam\":\"portal\"}", .err = error.HubBlockUnknownKey },
        .{ .text = "{\"name\":3}", .err = error.HubBlockWrongType },
        .{ .text = "{\"name\":\"Portal\"}", .err = error.HubBlockBadName },
        .{ .text = "{\"name\":\"x\"}", .err = error.HubBlockBadName },
        .{ .text = "{\"mcp\":\"a b\"}", .err = error.HubBlockBadName },
    };
    for (bad) |case| {
        const p = try parse(alloc, case.text);
        defer p.deinit();
        try std.testing.expectError(case.err, fromJson(p.value));
    }
    try std.testing.expectEqual(default_roots.hub, (try fromJson(null)).hub);
}
