//! The `mcp_servers` system-prompt section.
//!
//! Pi source: `extensions/mcp/index.js:76-136`. The section lists every enabled server whose tools
//! are not declared to the model - a `codemode` or `deferred` exposure, either on the server or on
//! one of its tools through `toolExposure` - with the way its tools are reached and a one-line
//! summary. A `direct` server is not listed (the model has its tools) and a `hidden` one is not
//! either (nothing reaches it). Without such a server there is no section at all.
//!
//! The section exists because neither codemode nor `tool_search` lists the servers: it is how the
//! model learns that they are there.
//!
//! Sizes are Pi's: a summary is at most `max_server_description_chars` (Codex's limit for deferred
//! namespaces), and the whole section at most `max_section_chars`. Summaries shrink to fit; when
//! even the server lines do not fit, the last servers are left out and counted in a closing line.
const std = @import("std");
const config = @import("config.zig");
const naming = @import("naming.zig");

const Allocator = std.mem.Allocator;

/// `MCP_SERVERS_SECTION` (`extensions/mcp/index.js:76`): the section name in the system prompt.
pub const name = "mcp_servers";

/// `MAX_SERVER_DESCRIPTION_CHARS` (`index.js:78`): characters of one server's summary.
pub const max_server_description_chars: usize = 250;

/// `MAX_SERVERS_SECTION_CHARS` (`index.js:83`): characters of the whole section.
pub const max_section_chars: usize = 4096;

/// One server as the section sees it, from its `mcp.json` entry and its connection.
pub const Server = struct {
    name: []const u8,
    /// `entry.config.exposure`, Pi's `exposureOf` default of `codemode` included.
    exposure: config.Exposure = .codemode,
    /// `entry.config.toolExposure`: per-tool overrides, which make the server reach codemode (or
    /// tool_search) even when its own exposure says otherwise.
    tool_exposures: []const config.ToolExposure = &.{},
    /// `entry.config.description`; the first line becomes the summary.
    description: []const u8 = "",
    /// The server's `instructions` from the `initialize` reply; the summary when the configuration
    /// names no description.
    instructions: []const u8 = "",
    /// `enabled: false` in the entry: a disabled server is not listed.
    enabled: bool = true,
};

pub const Options = struct {
    /// Whether a codemode tool is active, which is what makes the intro's codemode sentence true.
    ///
    /// Pi's extension prints the sentence from the listed servers' exposures alone
    /// (`serversSectionIntro`, `index.js:86-93`). pz has no codemode tool yet (P-51 registers one),
    /// so the caller says whether there is one; until then the sentence would promise a tool the
    /// model does not have.
    codemode_active: bool = false,
};

/// `configuredExposures` (`index.js:68-70`): the server's own exposure and the ones its
/// `toolExposure` entries name.
fn hasExposure(server: Server, want: config.Exposure) bool {
    if (server.exposure == want) return true;
    for (server.tool_exposures) |entry| {
        if (entry.exposure == want) return true;
    }
    return false;
}

/// `hasIndirectTools` (`index.js:77-81`): some of the server's tools are reached through codemode
/// or `tool_search`, so the model has to be told the server exists. Without an active codemode
/// tool, decision D-11 declares `codemode` tools directly, so only `deferred` ones are indirect.
fn hasIndirectTools(server: Server, codemode_active: bool) bool {
    return (codemode_active and hasExposure(server, .codemode)) or hasExposure(server, .deferred);
}

/// How the server's tools are reached: `codemode` when the server knows that exposure and a
/// codemode tool is active, `tool_search` otherwise (`index.js:110-111`, D-11).
fn reachesCodemode(server: Server, codemode_active: bool) bool {
    return codemode_active and hasExposure(server, .codemode);
}

fn reach(server: Server, codemode_active: bool) []const u8 {
    return if (reachesCodemode(server, codemode_active)) "codemode" else "tool_search";
}

/// `serversSectionIntro` (`index.js:86-93`): the first line, plus the sentence for each way of
/// reaching tools the listed servers actually use.
fn introText(a: Allocator, reaches_codemode: bool, reaches_tool_search: bool, codemode_active: bool) Allocator.Error![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    try out.appendSlice(a, "MCP servers whose tools are not declared to you.");
    if (reaches_codemode and codemode_active)
        try out.appendSlice(a, " Call the tools of `codemode` servers from codemode scripts.");
    if (reaches_tool_search)
        try out.appendSlice(a, " Load the tools of `tool_search` servers with `tool_search`.");
    return out.toOwnedSlice(a);
}

/// `truncate` (`index.js:95-100`): the text as it is when it fits, else its start and Pi's
/// ellipsis. The cut backs off to a UTF-8 boundary; Pi counts UTF-16 code units, and for the ASCII
/// summaries a server description usually holds the two agree.
fn truncate(a: Allocator, text: []const u8, max: usize) Allocator.Error![]const u8 {
    if (text.len <= max) return text;
    if (max <= 1) return "";
    var cut = max - 1;
    while (cut > 0 and (text[cut] & 0xc0) == 0x80) cut -= 1;
    const kept = std.mem.trimEnd(u8, text[0..cut], " \t\r\n");
    return std.fmt.allocPrint(a, "{s}\xe2\x80\xa6", .{kept});
}

/// `serverSummary` (`index.js:102-105`): the first line of the configured description, else of the
/// server's instructions, trimmed.
fn serverSummary(server: Server) []const u8 {
    const text = blk: {
        const configured = std.mem.trim(u8, server.description, " \t\r\n");
        if (configured.len != 0) break :blk configured;
        break :blk server.instructions;
    };
    const first_line = text[0 .. std.mem.indexOfScalar(u8, text, '\n') orelse text.len];
    return std.mem.trim(u8, first_line, " \t\r\n");
}

/// `omitted` (`index.js:113`): the closing line that counts the servers left out.
fn omittedLine(a: Allocator, count: usize) Allocator.Error![]u8 {
    if (count == 0) return "";
    return std.fmt.allocPrint(
        a,
        "- \xe2\x80\xa6 {d} more server{s}; find their tools with searchTools()",
        .{ count, if (count == 1) "" else "s" },
    );
}

/// The characters of the intro, the first `kept` server lines without descriptions, and the closing
/// line, joined with `\n` (`index.js:115-116`).
fn sizeOf(a: Allocator, intro: []const u8, heads: []const []const u8, total: usize, kept: usize) Allocator.Error!usize {
    var len = intro.len;
    var parts: usize = 1;
    for (heads[0..kept]) |head| {
        len += head.len;
        parts += 1;
    }
    if (total > kept) {
        len += (try omittedLine(a, total - kept)).len;
        parts += 1;
    }
    return len + parts - 1;
}

fn byName(_: void, left: Server, right: Server) bool {
    return std.mem.lessThan(u8, left.name, right.name);
}

/// `renderServersSection` (`index.js:107-135`): the section text, or null when no server has
/// tools that are not declared. Owned by `a`.
pub fn renderServersSection(a: Allocator, servers: []const Server, opts: Options) Allocator.Error!?[]u8 {
    var listed: std.ArrayList(Server) = .empty;
    for (servers) |server| {
        if (!server.enabled or !hasIndirectTools(server, opts.codemode_active)) continue;
        try listed.append(a, server);
    }
    if (listed.items.len == 0) return null;
    std.sort.block(Server, listed.items, {}, byName);

    var reaches_codemode = false;
    var reaches_tool_search = false;
    for (listed.items) |server| {
        if (reachesCodemode(server, opts.codemode_active)) {
            reaches_codemode = true;
        } else {
            reaches_tool_search = true;
        }
    }
    const intro = try introText(a, reaches_codemode, reaches_tool_search, opts.codemode_active);

    const total = listed.items.len;
    const heads = try a.alloc([]const u8, total);
    for (listed.items, heads) |server, *slot| {
        slot.* = try std.fmt.allocPrint(a, "- {s} ({s})", .{ try naming.namespace(a, server.name), reach(server, opts.codemode_active) });
    }

    var kept = total;
    var size = try sizeOf(a, intro, heads, total, kept);
    while (kept > 0 and size > max_section_chars) {
        kept -= 1;
        size = try sizeOf(a, intro, heads, total, kept);
    }
    // Each summary also takes its `": "` separator.
    const per_server: i64 = if (kept == 0)
        0
    else
        @min(
            @as(i64, max_server_description_chars),
            @divFloor(@as(i64, max_section_chars) - @as(i64, @intCast(size)), @as(i64, @intCast(kept))) - 2,
        );

    var out: std.ArrayList(u8) = .empty;
    try out.appendSlice(a, intro);
    for (heads[0..kept], 0..) |head, index| {
        try out.append(a, '\n');
        if (per_server > 0) {
            const summary = try truncate(a, serverSummary(listed.items[index]), @intCast(per_server));
            if (summary.len != 0) {
                try out.appendSlice(a, head);
                try out.appendSlice(a, ": ");
                try out.appendSlice(a, summary);
                continue;
            }
        }
        try out.appendSlice(a, head);
    }
    if (total > kept) {
        try out.append(a, '\n');
        try out.appendSlice(a, try omittedLine(a, total - kept));
    }
    return try out.toOwnedSlice(a);
}

test "P45 section: one codemode server with a two-line description" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const text = (try renderServersSection(a, &.{
        .{ .name = "radius-tools", .exposure = .codemode, .description = "Radius API tools\nsecond line" },
    }, .{ .codemode_active = true })).?;
    try std.testing.expectEqualStrings(
        "MCP servers whose tools are not declared to you. Call the tools of `codemode` servers from codemode scripts.\n" ++
            "- mcp__radius_tools (codemode): Radius API tools",
        text,
    );
}

test "P45 section: nothing to say without an indirect server" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try std.testing.expect(try renderServersSection(a, &.{}, .{}) == null);
    try std.testing.expect(try renderServersSection(a, &.{
        .{ .name = "direct", .exposure = .direct },
        .{ .name = "hidden", .exposure = .hidden },
    }, .{}) == null);
}
