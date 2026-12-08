//! The naming conventions of the MCP world outside pz.
//!
//! Two conventions are in use on the machines this harness runs on, and pz
//! uses neither of them for its own names:
//!
//! - The tool name: `<server>__<tool>`, with a double underscore and no
//!   prefix, e.g. `minimax__web_search`.
//! - The approval rule key: `mcp:<server>/<tool>`, e.g.
//!   `mcp:longhand/list_projects`.
//!
//! pz publishes `mcp__<server>__<tool>` (see `tools/mcp_tool.zig`), sanitised
//! and shortened the way Pi 1.4.0 publishes it, and keys its own approval
//! store by server name and identity hash (see `trust.zig`). This module
//! exists so the difference between the conventions is a tested fact rather
//! than a comment, and so a rule written in the wild form can be read instead
//! of guessed at.
//!
//! The separator between the server name and the tool name in a wild tool
//! name is a double underscore. The separator in a wild rule key is a
//! single slash, and the rule key carries a `mcp:` prefix.
//!
//! Nothing here reaches the network, the disk or the environment.

const std = @import("std");

/// The separator between the server name and the tool name in a wild tool
/// name.
pub const wild_name_sep = "__";

/// The prefix a wild approval rule key carries.
pub const wild_rule_prefix = "mcp:";

/// The separator between the server name and the tool name in a wild rule
/// key.
pub const wild_rule_sep = "/";

/// The two halves of a name.
pub const Split = struct {
    server: []const u8,
    tool: []const u8,
};

// ── Published names ──────────────────────────────────────────────────────

/// The longest provider tool name. Pi 1.4.0 `extensions/mcp/tools.js:29`
/// (`MAX_TOOL_NAME_LENGTH`): a longer name is refused by the provider, so Pi
/// never sends one.
pub const max_tool_name_length: usize = 64;

/// The prefix of a published MCP tool name: `mcp__<server>__<tool>`.
pub const tool_name_prefix = "mcp__";

/// `mcpNamespace` (`core/mcp-servers.js:52-54`): the namespace of a server's tools,
/// `mcp__<server>` with every `-` of the server name replaced by `_`, the way the tool names
/// sanitise it. The `mcp_servers` prompt section names servers this way.
pub fn namespace(alloc: std.mem.Allocator, server: []const u8) std.mem.Allocator.Error![]u8 {
    const out = try alloc.alloc(u8, tool_name_prefix.len + server.len);
    @memcpy(out[0..tool_name_prefix.len], tool_name_prefix);
    for (server, 0..) |c, i| out[tool_name_prefix.len + i] = if (c == '-') '_' else c;
    return out;
}

/// The characters a published name may keep, `[A-Za-z0-9_]`.
fn isNameByte(c: u8) bool {
    return switch (c) {
        'A'...'Z', 'a'...'z', '0'...'9', '_' => true,
        else => false,
    };
}

/// Everything but `[A-Za-z0-9_]` becomes `_`, Pi's sanitisation of an MCP tool
/// name. The name is also the identifier a codemode script calls the tool by,
/// which is why the alphabet is that narrow.
pub fn sanitizeName(alloc: std.mem.Allocator, raw: []const u8) std.mem.Allocator.Error![]u8 {
    const out = try alloc.alloc(u8, raw.len);
    for (raw, 0..) |c, i| out[i] = if (isNameByte(c)) c else '_';
    return out;
}

/// The first 8 hex digits of SHA-256 of `<server>` NUL `<tool>`: the suffix Pi
/// gives a name it had to shorten or that another tool already holds.
pub fn nameHash(server: []const u8, tool: []const u8) [8]u8 {
    var hasher = std.crypto.hash.sha2.Sha256.init(.{});
    hasher.update(server);
    hasher.update(&[_]u8{0});
    hasher.update(tool);
    var digest: [std.crypto.hash.sha2.Sha256.digest_length]u8 = undefined;
    hasher.final(&digest);
    return std.fmt.bytesToHex(digest[0..4], .lower);
}

/// `createMcpToolName` (Pi 1.4.0 `extensions/mcp/tools.js:45-52`): the name a
/// server's tool is published under. `mcp__<server>__<tool>` with everything but
/// `[A-Za-z0-9_]` replaced by `_`; when that is longer than
/// `max_tool_name_length`, or `taken` already holds it, its first
/// `max_tool_name_length - 9` characters plus `_` and `nameHash` of the raw
/// server and tool.
///
/// The suffix is what keeps two tools apart when sanitisation maps them onto one
/// name (`a-b` and `a_b`), and what marks a name that had to be shortened.
pub fn createToolName(
    alloc: std.mem.Allocator,
    server: []const u8,
    tool: []const u8,
    taken: []const []const u8,
) std.mem.Allocator.Error![]u8 {
    const raw = try std.fmt.allocPrint(alloc, "{s}{s}{s}{s}", .{ tool_name_prefix, server, wild_name_sep, tool });
    defer alloc.free(raw);
    const name = try sanitizeName(alloc, raw);
    errdefer alloc.free(name);
    if (name.len <= max_tool_name_length and !isTaken(taken, name)) return name;
    const out = try suffixedToolName(alloc, name, server, tool);
    alloc.free(name);
    return out;
}

/// The name a tool takes when its published name is longer than
/// `max_tool_name_length`, or already held by another tool: the first
/// `max_tool_name_length - 9` characters of it, `_`, and `nameHash` of the raw
/// server and tool.
pub fn suffixedToolName(
    alloc: std.mem.Allocator,
    name: []const u8,
    server: []const u8,
    tool: []const u8,
) std.mem.Allocator.Error![]u8 {
    const hash = nameHash(server, tool);
    // `name.slice(0, MAX - hash.length - 1)` of the JavaScript; `slice` clamps,
    // so a short name that is only suffixed because it is taken keeps all of it.
    const keep = @min(max_tool_name_length - hash.len - 1, name.len);
    const out = try alloc.alloc(u8, keep + 1 + hash.len);
    @memcpy(out[0..keep], name[0..keep]);
    out[keep] = '_';
    @memcpy(out[keep + 1 ..], &hash);
    return out;
}

fn isTaken(names: []const []const u8, name: []const u8) bool {
    for (names) |candidate| if (std.mem.eql(u8, candidate, name)) return true;
    return false;
}

/// The name the wild convention gives a tool: `<server>__<tool>`.
///
/// pz does not publish this name. It is here so the difference between the
/// two conventions is a tested fact rather than a comment.
pub fn wildName(alloc: std.mem.Allocator, server: []const u8, tool: []const u8) ![]u8 {
    return std.fmt.allocPrint(alloc, "{s}{s}{s}", .{ server, wild_name_sep, tool });
}

/// Splits a wild tool name into its server and tool. Null when the name is
/// not one.
pub fn splitWildName(name: []const u8) ?Split {
    const idx = std.mem.indexOf(u8, name, wild_name_sep) orelse return null;
    const server = name[0..idx];
    const tool = name[idx + wild_name_sep.len..];
    if (server.len == 0 or tool.len == 0) return null;
    return .{ .server = server, .tool = tool };
}

/// The key a wild approval rule uses: `mcp:<server>/<tool>`.
pub fn wildRuleKey(alloc: std.mem.Allocator, server: []const u8, tool: []const u8) ![]u8 {
    return std.fmt.allocPrint(alloc, "{s}{s}{s}{s}", .{ wild_rule_prefix, server, wild_rule_sep, tool });
}

/// Splits a wild approval rule key into its server and tool. Null when the
/// key is not one.
pub fn splitWildRuleKey(key: []const u8) ?Split {
    if (!std.mem.startsWith(u8, key, wild_rule_prefix)) return null;
    const rest = key[wild_rule_prefix.len..];
    const idx = std.mem.indexOf(u8, rest, wild_rule_sep) orelse return null;
    const server = rest[0..idx];
    const tool = rest[idx + wild_rule_sep.len..];
    if (server.len == 0 or tool.len == 0) return null;
    return .{ .server = server, .tool = tool };
}

// ── Tests ────────────────────────────────────────────────────────────────

const testing = std.testing;

test "mcp: the wild tool name is the server and the tool" {
    const name = try wildName(testing.allocator, "minimax", "web_search");
    defer testing.allocator.free(name);
    try testing.expectEqualStrings("minimax__web_search", name);

    const split = splitWildName(name) orelse return error.TestUnexpectedResult;
    try testing.expectEqualStrings("minimax", split.server);
    try testing.expectEqualStrings("web_search", split.tool);
}

test "mcp: a name that is not a wild tool name is not split" {
    try testing.expect(splitWildName("read") == null);
    try testing.expect(splitWildName("__tool") == null);
    try testing.expect(splitWildName("server__") == null);
    try testing.expect(splitWildName("") == null);
}

test "mcp: the wild rule key is the server and the tool" {
    const key = try wildRuleKey(testing.allocator, "longhand", "list_projects");
    defer testing.allocator.free(key);
    try testing.expectEqualStrings("mcp:longhand/list_projects", key);

    const split = splitWildRuleKey(key) orelse return error.TestUnexpectedResult;
    try testing.expectEqualStrings("longhand", split.server);
    try testing.expectEqualStrings("list_projects", split.tool);
}

test "mcp: a key that is not a wild rule key is not split" {
    try testing.expect(splitWildRuleKey("bash") == null);
    try testing.expect(splitWildRuleKey("mcp:longhand") == null);
    try testing.expect(splitWildRuleKey("mcp:/tool") == null);
    try testing.expect(splitWildRuleKey("mcp:server/") == null);
    try testing.expect(splitWildRuleKey("") == null);
}
