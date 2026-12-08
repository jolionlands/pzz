//! The pi extension capability split, as data.
//!
//! pi v0.85.1 has no MCP client at all, and its TypeScript extension
//! mechanism is a deliberate N/A (`PARITY.md`, row EXT-01). What pi's
//! extensions could do is a list of capabilities. This file says, for each
//! one, whether pz delivers it through the MCP client and what is lost
//! when it does not.
//!
//! The list is data, not prose, so it can be checked:
//!
//! - every row of the split is here, exactly once;
//! - a capability that claims to be recovered carries a substitute and the
//!   name of the test that proves it;
//! - a capability that is not recovered carries an explicit statement of
//!   what is lost.
//!
//! The loss statements are the point of the file. A capability pz does not
//! recover is not a gap in pz's roadmap: it is a difference the operator
//! has to know about, written down where a program can read it.
//!
//! The second table, `trust_rows`, points at the code that answers the
//! rows about the trust surface and the live Hub service. Those rows are
//! not about a pi feature, because pi has no MCP: they are about what pz
//! does instead, and the answer is in the module named there.

const std = @import("std");

/// One row of the pi extension capability split.
pub const Capability = struct {
    /// The `PARITY.md` row id.
    id: []const u8,
    /// The pi extension capability, in pi's own words.
    pi: []const u8,
    /// True when pz delivers the capability.
    recovered: bool,
    /// What pz delivers instead. Empty when the capability is lost.
    substitute: []const u8,
    /// What is lost. Never empty when the capability is not recovered.
    loss: []const u8,
    /// The name of the test that proves the `recovered` claim. Empty when
    /// the capability is lost.
    proof: []const u8,
};

/// The rows of the split, in order.
pub const capabilities = [_]Capability{
    .{
        .id = "EXT2-01",
        .pi = "Custom tools (pi.registerTool)",
        .recovered = true,
        .substitute = "The MCP client: tools/list puts a server's tools in the pz tool registry under mcp__<server>__<tool>, and tools/call runs one. The approval gate decides whether it may run.",
        .loss = "The tool must be an out-of-process MCP server: pz has no in-process extension host, so a tool that needs the host's own state cannot be written.",
        .proof = "mcp: a server's tool is published and can be called",
    },
    .{
        .id = "EXT2-02",
        .pi = "Tool enable and disable at runtime (pi.setActiveTools, pi.getAllTools)",
        .recovered = true,
        .substitute = "A server definition names the tools it publishes (tools) and the tools it does not (exclude_tools), and Manager.setToolEnabled switches one tool on or off while the session runs.",
        .loss = "The set is fixed when the configuration is read; only setToolEnabled changes it, and no caller uses it yet. pz has no bit for an MCP tool either: the builtin mask is a u16 over the built-ins.",
        .proof = "mcp: a tool the definition excludes is not published, and a tool switched off is not published",
    },
    .{
        .id = "EXT2-03",
        .pi = "Prompt snippets and guidelines per tool (promptSnippet, promptGuidelines)",
        .recovered = true,
        .substitute = "pz synthesises the model-facing snippet from what the server sent: the description, and the server and the tool the call comes from.",
        .loss = "MCP carries no snippet and no guideline of its own, so the text cannot be authored by the server, and the arguments are the raw JSON schema rather than written parameter descriptions.",
        .proof = "mcp: the model-facing snippet is synthesised from the server's description",
    },
    .{
        .id = "EXT2-04",
        .pi = "Custom slash commands (pi.registerCommand)",
        .recovered = false,
        .substitute = "",
        .loss = "MCP has no command concept: tools/call is the only invocation channel. A command that only edits the prompt and takes no arguments has no pz equivalent.",
        .proof = "",
    },
    .{
        .id = "EXT2-05",
        .pi = "Custom LLM providers (pi.registerProvider)",
        .recovered = false,
        .substitute = "",
        .loss = "MCP cannot register a model provider. The supported substitute is the user's models.json.",
        .proof = "",
    },
    .{
        .id = "EXT2-06",
        .pi = "Custom CLI flags (pi.registerFlag)",
        .recovered = false,
        .substitute = "",
        .loss = "pz's flags are fixed in src/app/args.zig. An MCP server cannot add one.",
        .proof = "",
    },
    .{
        .id = "EXT2-07",
        .pi = "Keyboard shortcuts (pi.registerShortcut)",
        .recovered = false,
        .substitute = "",
        .loss = "pz's key bindings are fixed. An MCP server cannot add one.",
        .proof = "",
    },
    .{
        .id = "EXT2-08",
        .pi = "Custom message and entry renderers",
        .recovered = false,
        .substitute = "",
        .loss = "pz's renderer is fixed. An MCP server cannot change how a message looks.",
        .proof = "",
    },
    .{
        .id = "EXT2-09",
        .pi = "Markdown transformers (pi.registerMarkdownTransformer)",
        .recovered = false,
        .substitute = "",
        .loss = "pz has no markdown transformer hook. An MCP server cannot rewrite the text pz shows.",
        .proof = "",
    },
    .{
        .id = "EXT2-10",
        .pi = "Event-driven behaviour (lifecycle, resource, session, agent, model, tool, user-bash, input events)",
        .recovered = false,
        .substitute = "",
        .loss = "MCP is request and response only. This is the largest silent loss: an extension can react to before_agent_start to inject context or rewrite the system prompt per turn, and pz has no way to be told to.",
        .proof = "",
    },
    .{
        .id = "EXT2-11",
        .pi = "Per-turn system-prompt rewriting (before_agent_start returning systemPrompt)",
        .recovered = false,
        .substitute = "",
        .loss = "The nearest pz has is the static SYSTEM.md and APPEND_SYSTEM.md files. A prompt that changes from turn to turn cannot be produced.",
        .proof = "",
    },
    .{
        .id = "EXT2-12",
        .pi = "Session management from an extension (ctx.newSession, fork, navigateTree, switchSession, reload)",
        .recovered = false,
        .substitute = "",
        .loss = "MCP has no session concept. A server cannot start, fork or navigate a pz session.",
        .proof = "",
    },
    .{
        .id = "EXT2-13",
        .pi = "Subprocess execution from an extension (pi.exec)",
        .recovered = false,
        .substitute = "",
        .loss = "pz has the bash tool, but an MCP server cannot call it: it must expose a tool of its own, and that tool then runs with the server's rights, not the model's.",
        .proof = "",
    },
    .{
        .id = "EXT2-14",
        .pi = "Extension packages (npm and git install)",
        .recovered = false,
        .substitute = "",
        .loss = "pz has no package manager. An MCP server is installed by hand, and a package that ships pi extensions cannot be installed at all.",
        .proof = "",
    },
};

/// A row about the trust surface or the live Hub service, and the module
/// that answers it.
pub const TrustRow = struct {
    /// The `PARITY.md` row id.
    id: []const u8,
    /// What the row is about.
    subject: []const u8,
    /// The module that answers it.
    answered_by: []const u8,
};

/// The rows about the trust surface and the live service.
pub const trust_rows = [_]TrustRow{
    .{
        .id = "MCPX-04",
        .subject = "The tool name in the wild is <server>__<tool>; pz publishes mcp__<server>__<tool>.",
        .answered_by = "core/tools/mcp_tool.zig, core/mcp/naming.zig",
    },
    .{
        .id = "MCPX-05",
        .subject = "The approval store: pz keeps its own, per tool, bound to the server identity; the wild format is refused, not read.",
        .answered_by = "core/mcp/trust.zig",
    },
    .{
        .id = "MCPX-06",
        .subject = "The pin store: pz keeps a per-tool integrity pin, and a tool whose definition changed is withheld.",
        .answered_by = "core/mcp/pins.zig, core/mcp/manager.zig",
    },
    .{
        .id = "MEY-01",
        .subject = "The endpoint is derived from a base URL, and an environment variable overrides it.",
        .answered_by = "core/mcp/config.zig, core/mcp/http_client.zig",
    },
    .{
        .id = "MEY-02",
        .subject = "The transport is HTTP with a bearer token from a file, a bounded body, and a timeout an environment variable can override.",
        .answered_by = "core/mcp/http_client.zig",
    },
    .{
        .id = "MEY-03",
        .subject = "The same service is reachable over stdio, through hub.exe --stdio.",
        .answered_by = "core/mcp/client.zig, core/mcp/manager.zig",
    },
    .{
        .id = "MEY-04",
        .subject = "The forwarder is an external service; pz reads a bearer token from a file per endpoint and never echoes it.",
        .answered_by = "core/mcp/http_client.zig",
    },
    .{
        .id = "MEY-05",
        .subject = "The expired session credential is an owner action, not a parity row.",
        .answered_by = "no code: it is an owner action",
    },
};

/// The row of the split with that id, if there is one.
pub fn find(id: []const u8) ?Capability {
    for (capabilities) |c| {
        if (std.mem.eql(u8, c.id, id)) return c;
    }
    return null;
}

/// The trust row with that id, if there is one.
pub fn findTrustRow(id: []const u8) ?TrustRow {
    for (trust_rows) |r| {
        if (std.mem.eql(u8, r.id, id)) return r;
    }
    return null;
}

// ── Tests ────────────────────────────────────────────────────────────────

const testing = std.testing;

test "mcp: the manifest covers every row of the split exactly once" {
    try testing.expectEqual(@as(usize, 14), capabilities.len);
    for (capabilities, 0..) |c, i| {
        var buf: [16]u8 = undefined;
        const id = try std.fmt.bufPrint(&buf, "EXT2-{d:0>2}", .{i + 1});
        try testing.expectEqualStrings(id, c.id);
        try testing.expect(c.pi.len > 0);
    }
    // No id is there twice.
    for (capabilities, 0..) |c, i| {
        for (capabilities, 0..) |other, j| {
            if (i == j) continue;
            try testing.expect(!std.mem.eql(u8, c.id, other.id));
        }
    }
}

test "mcp: a recovered capability carries a substitute and a proof" {
    for (capabilities) |c| {
        if (!c.recovered) continue;
        try testing.expect(c.substitute.len > 0);
        try testing.expect(c.proof.len > 0);
    }
}

test "mcp: a capability pz does not recover states what is lost" {
    for (capabilities) |c| {
        if (c.recovered) continue;
        try testing.expect(c.substitute.len == 0);
        try testing.expect(c.loss.len > 0);
    }
}

test "mcp: a capability pz recovers says what it delivers and what it loses" {
    for (capabilities) |c| {
        if (!c.recovered) continue;
        try testing.expect(c.substitute.len > 0);
        // A recovered capability may still lose something: the recovery is
        // never the whole of what pi could do.
        try testing.expect(c.loss.len > 0);
    }
}

test "mcp: every trust row names the module that answers it" {
    try testing.expectEqual(@as(usize, 8), trust_rows.len);
    for (trust_rows) |r| {
        try testing.expect(r.id.len > 0);
        try testing.expect(r.subject.len > 0);
        try testing.expect(r.answered_by.len > 0);
    }
}

test "mcp: the trust rows are the ones this slice answers" {
    for ([_][]const u8{ "MCPX-04", "MCPX-05", "MCPX-06", "MEY-01", "MEY-02", "MEY-03", "MEY-04", "MEY-05" }) |id| {
        try testing.expect(findTrustRow(id) != null);
    }
    try testing.expect(findTrustRow("MCPX-07") == null);
}
