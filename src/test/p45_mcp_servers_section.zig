//! P-45: Pi 1.4.0's `mcp_servers` system-prompt section.
//!
//! Pi source: `extensions/mcp/index.js:76` (`MCP_SERVERS_SECTION`), `:83`
//! (`MAX_SERVERS_SECTION_CHARS = 4096`), `:104-136` (`serversSectionIntro`, `truncate`,
//! `serverSummary`, `renderServersSection`). The section lists every enabled server whose tools
//! are not declared to the model (a `codemode` or `deferred` exposure), with how its tools are
//! reached and a one-line summary. Without such a server there is no section at all.
const std = @import("std");
const section = @import("../core/mcp/section.zig");
const config = @import("../core/mcp/config.zig");
const mode = @import("../app/pi_mode.zig");
const pi_profile = @import("../app/pi_profile.zig");
const memory = @import("pi_memfs.zig");
const MemFs = memory.MemFs;
const FakeEnv = memory.FakeEnv;

const codemode = config.Exposure.codemode;
const deferred = config.Exposure.deferred;
const direct = config.Exposure.direct;
const hidden = config.Exposure.hidden;

fn rendered(a: std.mem.Allocator, servers: []const section.Server, codemode_active: bool) !?[]const u8 {
    return section.renderServersSection(a, servers, .{ .codemode_active = codemode_active });
}

test "PI140-P45-mcp-servers-section" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    // No server, or only servers whose tools are declared or unreachable: no section.
    try std.testing.expect(try rendered(a, &.{}, true) == null);
    try std.testing.expect(try rendered(a, &.{
        .{ .name = "one", .exposure = direct },
        .{ .name = "two", .exposure = hidden },
        .{ .name = "three", .exposure = codemode, .enabled = false },
    }, true) == null);

    // One `codemode` server, codemode active: Pi's intro names the codemode way of reaching tools.
    // The line is `- mcp__<server> (codemode|tool_search): <summary>`.
    const one = (try rendered(a, &.{
        .{ .name = "radius-tools", .exposure = codemode, .description = "Radius API tools\nsecond line" },
    }, true)).?;
    try std.testing.expectEqualStrings(
        "MCP servers whose tools are not declared to you. Call the tools of `codemode` servers from codemode scripts.\n" ++
            "- mcp__radius_tools (codemode): Radius API tools",
        one,
    );
    // The `-` of the namespace is replaced by `_`, and only the first line of a description is used.

    // Without an active codemode tool (a run whose selection leaves it out), a `codemode` server's
    // tools are reachable by nobody the model can see, so the section is absent. Since CM-8's D-11
    // flip that is a real state: the tools are callable-only, and the section names the server as
    // soon as the codemode tool is active.
    try std.testing.expect(try rendered(a, &.{
        .{ .name = "radius-tools", .exposure = codemode, .description = "Radius API tools" },
    }, false) == null);

    // A `deferred` server is reached through `tool_search`, so its line says so and the intro
    // carries Pi's tool_search sentence.
    const deferred_one = (try rendered(a, &.{
        .{ .name = "kb", .exposure = deferred, .description = "Knowledge base" },
    }, false)).?;
    try std.testing.expectEqualStrings(
        "MCP servers whose tools are not declared to you. Load the tools of `tool_search` servers with `tool_search`.\n" ++
            "- mcp__kb (tool_search): Knowledge base",
        deferred_one,
    );

    // A `toolExposure` entry makes the server reach codemode even when its exposure is deferred,
    // and `codemode` wins when a server has both.
    const overridden = (try rendered(a, &.{
        .{
            .name = "mixed",
            .exposure = deferred,
            .tool_exposures = &.{.{ .pattern = "search", .exposure = codemode }},
            .description = "Mixed",
        },
    }, true)).?;
    try std.testing.expectEqualStrings(
        "MCP servers whose tools are not declared to you. Call the tools of `codemode` servers from codemode scripts.\n" ++
            "- mcp__mixed (codemode): Mixed",
        overridden,
    );

    // Servers are listed by name, whatever order they arrive in.
    const sorted = (try rendered(a, &.{
        .{ .name = "zeta", .exposure = codemode, .description = "Z" },
        .{ .name = "alpha", .exposure = codemode, .description = "A" },
    }, true)).?;
    try std.testing.expectEqualStrings(
        "MCP servers whose tools are not declared to you. Call the tools of `codemode` servers from codemode scripts.\n" ++
            "- mcp__alpha (codemode): A\n- mcp__zeta (codemode): Z",
        sorted,
    );

    // A summary is the configured description trimmed of its first line, else the server's own
    // instructions, else nothing (then the line has no `: <summary>` tail).
    const summaries = (try rendered(a, &.{
        .{ .name = "from-config", .exposure = codemode, .description = "  configured  ", .instructions = "ignored" },
        .{ .name = "from-instructions", .exposure = codemode, .instructions = "  from initialize\nmore  " },
        .{ .name = "empty", .exposure = codemode, .description = "   " },
    }, true)).?;
    try std.testing.expectEqualStrings(
        "MCP servers whose tools are not declared to you. Call the tools of `codemode` servers from codemode scripts.\n" ++
            "- mcp__empty (codemode)\n" ++
            "- mcp__from_config (codemode): configured\n" ++
            "- mcp__from_instructions (codemode): from initialize",
        summaries,
    );

    // A single summary is capped at 250 characters (`MAX_SERVER_DESCRIPTION_CHARS`), with Pi's
    // ellipsis on the cut.
    const long = try a.alloc(u8, 400);
    @memset(long, 'x');
    const long_intro = "MCP servers whose tools are not declared to you. Call the tools of `codemode` servers from codemode scripts.\n";
    const long_head = "- mcp__long (codemode): ";
    const capped = (try rendered(a, &.{
        .{ .name = "long", .exposure = codemode, .description = long },
    }, true)).?;
    try std.testing.expect(std.mem.startsWith(u8, capped, long_intro ++ long_head));
    const summary_text = capped[long_intro.len + long_head.len ..];
    // 249 characters of the description, then the ellipsis: 250 characters in all.
    try std.testing.expectEqual(@as(usize, 249 + 3), summary_text.len);
    try std.testing.expectEqualStrings("\xe2\x80\xa6", summary_text[249..]);
    for (summary_text[0..249]) |c| try std.testing.expectEqual(@as(u8, 'x'), c);
    try std.testing.expect(section.max_server_description_chars == 250);

    // The whole section is capped at 4096 characters. Descriptions shrink to fit; when even the
    // server lines do not fit, the last servers are left out and counted in Pi's closing line.
    var many: std.ArrayList(section.Server) = .empty;
    var i: usize = 0;
    while (i < 300) : (i += 1) {
        const name = try std.fmt.allocPrint(a, "s{d:0>3}", .{i});
        const description = try std.fmt.allocPrint(a, "server {d}", .{i});
        try many.append(a, .{ .name = name, .exposure = codemode, .description = description });
    }
    const huge = (try rendered(a, many.items, true)).?;
    try std.testing.expect(huge.len <= section.max_section_chars);
    try std.testing.expect(std.mem.indexOf(u8, huge, "more server") != null);
    try std.testing.expect(std.mem.indexOf(u8, huge, "- \xe2\x80\xa6 ") != null);
}

fn loadProfile(alloc: std.mem.Allocator, profile_dir: []const u8) !pi_profile.Profile {
    const Reader = struct {
        fn read(_: *anyopaque, _: std.mem.Allocator, _: []const u8, _: usize) pi_profile.ReadError!?[]u8 {
            return null;
        }
    };
    var marker: u8 = 0;
    return pi_profile.prepare(alloc, .{
        .profile_dir = profile_dir,
        .home_dir = "C:/Users/u",
        .project_dir = "C:/w/proj",
        .settings_json = "{}",
    }, .{ .context = &marker, .readFn = Reader.read });
}

test "PI140-P45-mcp-servers-section-prompt" {
    // The section reaches the system prompt as one named section of Pi's shape, so a later request
    // can diff it (`diffSystemPromptSections`) instead of resending the whole prompt.
    const alloc = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    var mem: MemFs = .{ .entries = &.{} };
    const env = FakeEnv{ .pairs = &.{} };
    const pe: mode.PromptEnv = .{ .ctx = mem.ctx(), .env = env.env() };
    var profile = try loadProfile(alloc, "C:/agent");
    defer profile.deinit();

    var built = try mode.buildPrompt(alloc, pe, .{
        .cwd = "C:\\w\\proj",
        .home = "C:/Users/u",
        .profile = &profile,
        .trusted = false,
        .no_context_files = true,
        .no_skills = true,
        .active_tools = &.{ "read", "bash", "edit", "write" },
        .mcp_servers = &.{
            .{ .name = "kb", .exposure = config.Exposure.deferred, .description = "Knowledge base" },
        },
        .codemode_active = false,
    });
    defer built.deinit();
    const text = built.state.get("mcp_servers") orelse return error.TestUnexpectedResult;
    try std.testing.expectEqualStrings(
        "<mcp_servers>\nMCP servers whose tools are not declared to you. Load the tools of `tool_search` servers with `tool_search`.\n- mcp__kb (tool_search): Knowledge base\n</mcp_servers>",
        text,
    );
    try std.testing.expect(std.mem.indexOf(u8, built.text, "- mcp__kb (tool_search): Knowledge base") != null);

    // A run whose servers all declare their tools has no section, as in Pi.
    var plain = try mode.buildPrompt(alloc, pe, .{
        .cwd = "C:\\w\\proj",
        .home = "C:/Users/u",
        .profile = &profile,
        .trusted = false,
        .no_context_files = true,
        .no_skills = true,
        .active_tools = &.{ "read", "bash", "edit", "write" },
        .mcp_servers = &.{.{ .name = "kb", .exposure = config.Exposure.direct }},
    });
    defer plain.deinit();
    try std.testing.expect(plain.state.get("mcp_servers") == null);
    try std.testing.expect(std.mem.indexOf(u8, plain.text, "mcp_servers") == null);
}
