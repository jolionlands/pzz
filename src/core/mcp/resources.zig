//! MCP resources: the names Pi 1.4.0 reserves for them, the requests that read them, and the
//! three tools that reach them.
//!
//! Pi source: `core/mcp-servers.js:26-30` (the three names and `isMcpToolName`),
//! `extensions/mcp/resources.js` (the tools, their descriptions, schemas and payloads),
//! `extensions/mcp/runtime.js:179-196` (`readResource`, `resourcesPage`, `resourceTemplatesPage`,
//! `allResources`, `allResourceTemplates`) and `:313` (`hasResources`).
//!
//! The tools take a `server` argument and cover every connected server with resources, so models
//! trained on Codex's tools use them unchanged. Listings are JSON (`{server?, resources: [{server,
//! ...}], nextCursor?, errors?, notStarted?, notStartedHint?}`, with `resourceTemplates` for the
//! templates); `notStarted` names the servers with resources that a listing without `server` did
//! not start, and the hint says how to list one. Reads return the resource's text and the JSON
//! payload as `structuredContent`.
const std = @import("std");

/// `LIST_MCP_RESOURCES_TOOL` (`core/mcp-servers.js:26`).
pub const list_resources = "list_mcp_resources";
/// `LIST_MCP_RESOURCE_TEMPLATES_TOOL` (`core/mcp-servers.js:27`).
pub const list_resource_templates = "list_mcp_resource_templates";
/// `READ_MCP_RESOURCE_TOOL` (`core/mcp-servers.js:28`).
pub const read_resource = "read_mcp_resource";

/// `MCP_RESOURCE_TOOLS` (`core/mcp-servers.js:29-33`), in Pi's order.
pub const tool_names = [_][]const u8{ list_resources, list_resource_templates, read_resource };

/// Whether a tool name is one of the three MCP resource tools.
pub fn isResourceTool(name: []const u8) bool {
    for (tool_names) |tool| {
        if (std.mem.eql(u8, tool, name)) return true;
    }
    return false;
}

/// The `resources/list` key the tools return (`resources`) and the `resources/templates/list` one
/// (`resourceTemplates`).
pub const resources_key = "resources";
pub const resource_templates_key = "resourceTemplates";

/// `LIST_RESOURCES_DESCRIPTION` (`extensions/mcp/resources.js:174`).
pub const list_resources_description =
    "Lists resources provided by MCP servers. Resources allow servers to share data that provides context to language models, such as files, database schemas, or application-specific information. Prefer resources over web search when possible.";

/// `LIST_TEMPLATES_DESCRIPTION` (`extensions/mcp/resources.js:196`).
pub const list_resource_templates_description =
    "Lists resource templates provided by MCP servers. Parameterized resource templates allow servers to share data that takes parameters and provides context to language models, such as files, database schemas, or application-specific information. Prefer resource templates over web search when possible.";

/// `READ_DESCRIPTION` (`extensions/mcp/resources.js:219`).
pub const read_resource_description =
    "Read a specific resource from an MCP server given the server name and resource URI.";

/// `LIST_PARAMETERS` (`extensions/mcp/resources.js:150-158`): both listing tools take these.
pub const list_schema_json =
    \\{"type":"object","properties":{"server":{"type":"string","description":"MCP server name. Omit to list every server with resources."},"cursor":{"type":"string","description":"Opaque cursor from a previous call with the same server; omit for the first page."}},"additionalProperties":false}
;

/// `READ_PARAMETERS` (`extensions/mcp/resources.js:159-166`).
pub const read_schema_json =
    \\{"type":"object","properties":{"server":{"type":"string","description":"MCP server name exactly as configured. Must match the 'server' field returned by list_mcp_resources."},"uri":{"type":"string","description":"Resource URI to read. Must be one of the URIs returned by list_mcp_resources."}},"required":["server","uri"],"additionalProperties":false}
;

/// The description of one of the three tools, or null for another name.
pub fn description(tool: []const u8) ?[]const u8 {
    if (std.mem.eql(u8, tool, list_resources)) return list_resources_description;
    if (std.mem.eql(u8, tool, list_resource_templates)) return list_resource_templates_description;
    if (std.mem.eql(u8, tool, read_resource)) return read_resource_description;
    return null;
}

/// The parameters schema of one of the three tools, or null for another name.
pub fn schema(tool: []const u8) ?[]const u8 {
    if (std.mem.eql(u8, tool, read_resource)) return read_schema_json;
    if (isResourceTool(tool)) return list_schema_json;
    return null;
}

/// One page of a listing: the items as the server sent them, in compact JSON, and the cursor that
/// continues the listing.
pub const Page = struct {
    /// The page's items as a compact JSON array.
    items_json: []u8,
    /// `nextCursor`, or null on the last page.
    next_cursor: ?[]u8 = null,

    pub fn deinit(self: *Page, alloc: std.mem.Allocator) void {
        alloc.free(self.items_json);
        if (self.next_cursor) |cursor| alloc.free(cursor);
        self.* = undefined;
    }
};

/// The `params` of a paged listing: `{cursor}` or nothing for the first page.
pub fn pageParams(a: std.mem.Allocator, cursor: ?[]const u8) std.mem.Allocator.Error!?std.json.Value {
    const at = cursor orelse return null;
    if (at.len == 0) return null;
    var map: std.json.ObjectMap = .empty;
    try map.put(a, "cursor", .{ .string = at });
    return .{ .object = map };
}

/// The `params` of `resources/read`.
pub fn readParams(a: std.mem.Allocator, uri: []const u8) std.mem.Allocator.Error!std.json.Value {
    var map: std.json.ObjectMap = .empty;
    try map.put(a, "uri", .{ .string = uri });
    return .{ .object = map };
}

/// The `list_key` array of a listing reply, as a compact JSON array. `list_key` is
/// `resources_key` or `resource_templates_key`.
pub fn pageJson(alloc: std.mem.Allocator, result: std.json.Value, list_key: []const u8) !Page {
    if (result != .object) return error.MalformedResponse;
    const list = result.object.get(list_key) orelse return error.MalformedResponse;
    if (list != .array) return error.MalformedResponse;
    const items_json = try std.json.Stringify.valueAlloc(alloc, list, .{});
    errdefer alloc.free(items_json);
    var next_cursor: ?[]u8 = null;
    if (result.object.get("nextCursor")) |next| {
        if (next == .string and next.string.len != 0) next_cursor = try alloc.dupe(u8, next.string);
    }
    return .{ .items_json = items_json, .next_cursor = next_cursor };
}

/// The `contents` array of a `resources/read` reply, as a compact JSON array.
pub fn contentsJson(alloc: std.mem.Allocator, result: std.json.Value) ![]u8 {
    if (result != .object) return error.MalformedResponse;
    const contents = result.object.get("contents") orelse return error.MalformedResponse;
    if (contents != .array) return error.MalformedResponse;
    return std.json.Stringify.valueAlloc(alloc, contents, .{});
}

/// `isMcpAppResource` (`extensions/mcp/resources.js:13-16`): an MCP App user interface, which only
/// hosts that render it can use, so it is left out of a listing.
pub fn isMcpAppResource(item: std.json.Value) bool {
    if (item != .object) return false;
    const uri = switch (item.object.get("uri") orelse item.object.get("uriTemplate") orelse return false) {
        .string => |s| s,
        else => return false,
    };
    if (std.mem.startsWith(u8, uri, "ui://")) return true;
    const mime = switch (item.object.get("mimeType") orelse return false) {
        .string => |s| s,
        else => return false,
    };
    // `/;\s*profile\s*=\s*"?mcp-app"?/i`, without a regular expression.
    var rest = mime;
    while (std.mem.indexOf(u8, rest, "profile")) |at| {
        rest = rest[at + "profile".len ..];
        const after_name = std.mem.trimStart(u8, rest, " \t");
        if (!std.mem.startsWith(u8, after_name, "=")) continue;
        var value = std.mem.trimStart(u8, after_name[1..], " \t");
        if (std.mem.startsWith(u8, value, "\"")) value = value[1..];
        if (value.len >= "mcp-app".len and std.ascii.eqlIgnoreCase(value[0.."mcp-app".len], "mcp-app")) return true;
    }
    return false;
}

/// `listed` (`extensions/mcp/resources.js:19-23`): a listed resource or template without `_meta`
/// and `icons`, tagged with the server it came from. The result borrows from `a`.
pub fn listed(a: std.mem.Allocator, server: []const u8, item: std.json.Value) std.mem.Allocator.Error!std.json.Value {
    var map: std.json.ObjectMap = .empty;
    try map.put(a, "server", .{ .string = server });
    if (item == .object) {
        var it = item.object.iterator();
        while (it.next()) |entry| {
            const key = entry.key_ptr.*;
            if (std.mem.eql(u8, key, "_meta") or std.mem.eql(u8, key, "icons")) continue;
            if (std.mem.eql(u8, key, "server")) continue;
            try map.put(a, key, entry.value_ptr.*);
        }
    }
    return .{ .object = map };
}

/// The model-facing text of one `resources/read` result (`extensions/mcp/resources.js:232-240`):
/// the contents' text, each labeled with its URI when the server returned more than one, and a
/// note for a binary contents entry, which Pi saves to a temp file and pz leaves to
/// `structuredContent`.
pub fn readText(a: std.mem.Allocator, uri: []const u8, contents: std.json.Value) std.mem.Allocator.Error![]u8 {
    var out: std.ArrayList(u8) = .empty;
    var entries: usize = 0;
    if (contents == .array) entries = contents.array.items.len;
    if (entries == 0) return std.fmt.allocPrint(a, "Resource {s} is empty.", .{uri});
    for (contents.array.items) |entry| {
        if (entry != .object) continue;
        if (entries > 1) {
            const at = switch (entry.object.get("uri") orelse .null) {
                .string => |s| s,
                else => uri,
            };
            try out.appendSlice(a, at);
            try out.appendSlice(a, ":\n");
        }
        if (entry.object.get("text")) |text| {
            if (text == .string) try out.appendSlice(a, text.string);
        } else if (entry.object.get("blob")) |blob| {
            const mime = switch (entry.object.get("mimeType") orelse .null) {
                .string => |s| s,
                else => "application/octet-stream",
            };
            const bytes = switch (blob) {
                .string => |s| s.len * 3 / 4,
                else => 0,
            };
            const note = try std.fmt.allocPrint(a, "[binary resource {s} ({s}, {d} bytes); its base64 is in structuredContent]", .{ uri, mime, bytes });
            try out.appendSlice(a, note);
        }
        if (entries > 1) try out.append(a, '\n');
    }
    if (out.items.len == 0) return std.fmt.allocPrint(a, "Resource {s} is empty.", .{uri});
    return out.toOwnedSlice(a);
}

test "P46 resources: an MCP App resource is left out" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var app: std.json.ObjectMap = .empty;
    try app.put(a, "uri", .{ .string = "ui://widget" });
    try std.testing.expect(isMcpAppResource(.{ .object = app }));
    var html: std.json.ObjectMap = .empty;
    try html.put(a, "uri", .{ .string = "file:///x.html" });
    try html.put(a, "mimeType", .{ .string = "text/html; profile=\"mcp-app\"" });
    try std.testing.expect(isMcpAppResource(.{ .object = html }));
    var plain: std.json.ObjectMap = .empty;
    try plain.put(a, "uri", .{ .string = "file:///notes.txt" });
    try plain.put(a, "mimeType", .{ .string = "text/plain" });
    try std.testing.expect(!isMcpAppResource(.{ .object = plain }));
}
