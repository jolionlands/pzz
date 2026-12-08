//! Test fixture: a tiny MCP stdio server (newline-delimited JSON-RPC 2.0) for
//! the client tests in core/mcp/client.zig.
//!
//! Flags:
//!   --proto <version>  protocolVersion answered to initialize
//!   --garbage          before every reply, write a non-JSON line, an invalid
//!                      JSON-RPC line, a notification and a stray response
//!                      whose id nobody asked for
//!   --resources        advertise the `resources` capability and answer
//!                      resources/list (two entries), resources/templates/list
//!                      (one template) and resources/read (the URI's text)
//!   --catalog <path>   advertise the tools of a JSON catalog file instead of
//!                      the built-in ones (SVC-MCP: the captured bmcp catalog)
//!   --record <path>    append every tools/call to that file, one JSON
//!                      object per line, so a test can see what reached the
//!                      server
//!   --fail <tool>      answer that tool with an isError result
//!   --big <tool>       answer that tool with a text longer than Pi's output
//!                      limit, so the limiter is exercised
//!   --crash <tool>     exit without answering when that tool is called
//!   --starts <dir>     create one empty file named `start-<random hex>` in
//!                      that directory when the process starts, so a test can
//!                      count how many times the server was started
//!   --exit-if <path>   exit with status 3 at start, before reading anything,
//!                      when that file exists
//!   --slow-if <path>   when that file exists at start, wait the number of
//!                      milliseconds it holds before every reply (`--slow`)
//!
//! A file named `<executable>.tools` next to the server makes it advertise
//! exactly the tools of that sidecar: tool names separated by commas, spaces
//! or newlines, or a whole catalog document when the file starts with `{`
//! (`{"tools":[{"name":…,"description":…,"inputSchema":{…},"annotations":{…}}]}`).
//! A sidecar's tools are answered like a catalog's. The BMCP route starts a
//! bmcp binary with no arguments, so a test that copies this server as
//! `bmcp-social` uses the sidecar to shape the tools it should advertise,
//! annotations included.
//!
//! Tools: echo (arguments.text), env (value of arguments.name in this
//! process's environment, or "<unset>"), fail (isError result), hang (never
//! answers), crash (exits without answering), relay (sends ping id 78 and
//! sampling/createMessage id 77, then returns the two client answers as text).
//! Any other tool name gets JSON-RPC error -32602. Requests sent before
//! notifications/initialized get error -32002.
//!
//! A catalog tool is answered with the text `<tool> called with <arguments>`,
//! so a test can see the arguments the model sent.

const std = @import("std");
const iog = @import("iog");

const EmptyObject = struct {};

const echo_tool = .{ .name = "echo", .description = "Echo arguments.text", .inputSchema = .{ .@"type" = "object" } };
const env_tool = .{ .name = "env", .description = "Read one environment variable", .inputSchema = .{ .@"type" = "object" } };
const fail_tool = .{ .name = "fail", .description = "Return an isError result", .inputSchema = .{ .@"type" = "object" } };
const hang_tool = .{ .name = "hang", .description = "Never answers", .inputSchema = .{ .@"type" = "object" } };
const crash_tool = .{ .name = "crash", .description = "Exit without answering", .inputSchema = .{ .@"type" = "object" } };
const relay_tool = .{ .name = "relay", .description = "Exercise server requests", .inputSchema = .{ .@"type" = "object" } };

/// One tool of a catalog file: the name, the description, the input
/// schema and the annotations the server advertises for it.
const CatalogTool = struct {
    name: []const u8,
    description: []const u8,
    schema: std.json.Value,
    /// The `annotations` object of the catalog entry, passed through to
    /// `tools/list` untouched. Null when the entry names none. pz does not
    /// read MCP annotations anywhere, so a test that puts
    /// `{"readOnlyHint":false,"destructiveHint":true}` here is saying "this
    /// tool is not read-only" to a client that ignores it.
    annotations: ?std.json.Value = null,
};

/// Reads a catalog document: `{"tools":[{"name":…,"description":…,
/// "inputSchema":{…},"annotations":{…}}]}`.
fn loadCatalogDocument(alloc: std.mem.Allocator, bytes: []const u8) ![]CatalogTool {
    const parsed = try std.json.parseFromSliceLeaky(std.json.Value, alloc, bytes, .{});
    if (parsed != .object) return error.InvalidCatalog;
    const tools = parsed.object.get("tools") orelse return error.InvalidCatalog;
    if (tools != .array) return error.InvalidCatalog;
    var out: std.ArrayList(CatalogTool) = .empty;
    for (tools.array.items) |item| {
        if (item != .object) return error.InvalidCatalog;
        const name = item.object.get("name") orelse return error.InvalidCatalog;
        if (name != .string) return error.InvalidCatalog;
        const description = item.object.get("description");
        const schema = item.object.get("inputSchema") orelse std.json.Value{ .object = .empty };
        const annotations = item.object.get("annotations");
        try out.append(alloc, .{
            .name = name.string,
            .description = if (description) |d| (if (d == .string) d.string else "") else "",
            .schema = schema,
            .annotations = if (annotations) |a| (if (a == .object) a else null) else null,
        });
    }
    return out.toOwnedSlice(alloc);
}

/// Reads a catalog file, in the shape `loadCatalogDocument` takes.
fn loadCatalog(alloc: std.mem.Allocator, path: []const u8) ![]CatalogTool {
    const file = try iog.openFileAbsolute(path, .{});
    defer file.close(iog.get());
    const bytes = try iog.readFileAllocHandle(alloc, file, 4 * 1024 * 1024);
    return loadCatalogDocument(alloc, bytes);
}

/// The text a catalog tool answers with: the tool's name and the arguments
/// the caller sent, so a test can see what reached the server.
fn catalogText(alloc: std.mem.Allocator, tool: []const u8, args: ?std.json.Value) ![]u8 {
    const args_json = if (args) |value| try std.json.Stringify.valueAlloc(alloc, value, .{}) else "{}";
    return std.fmt.allocPrint(alloc, "{s} called with {s}", .{ tool, args_json });
}

/// Writes the calls the server has seen to the record file, one JSON object
/// per line, so a test can read what reached the server.
fn recordCall(alloc: std.mem.Allocator, path: []const u8, lines: *std.ArrayList([]u8), tool: []const u8, args: ?std.json.Value) !void {
    const line = try std.json.Stringify.valueAlloc(alloc, .{
        .tool = tool,
        .arguments = args orelse std.json.Value{ .object = .empty },
    }, .{});
    try lines.append(alloc, line);
    var text: std.ArrayList(u8) = .empty;
    for (lines.items) |entry| {
        try text.appendSlice(alloc, entry);
        try text.append(alloc, '\n');
    }
    const file = try iog.createFileAbsolute(path, .{ .truncate = true });
    defer file.close(iog.get());
    try iog.fileWriteAll(file, text.items);
}

/// The text of the long answer of the `--big` tool: more than Pi's 20 KiB
/// output limit, so the limiter cuts it.
fn bigText(alloc: std.mem.Allocator, tool: []const u8) ![]u8 {
    const filler = "0123456789abcdef";
    var out: std.ArrayList(u8) = .empty;
    try out.appendSlice(alloc, tool);
    try out.appendSlice(alloc, ":");
    var i: usize = 0;
    while (out.items.len < 30 * 1024) : (i += 1) {
        try out.append(alloc, filler[i % filler.len]);
    }
    return out.toOwnedSlice(alloc);
}

/// Reads `<executable>.tools` when it is there: tool names separated by
/// commas, spaces or newlines, or a whole catalog document
/// (`loadCatalogDocument`'s shape) when the file starts with `{`. A test
/// copies the mock server under the name of a bmcp binary and puts the
/// sidecar next to it, because the route starts the binary with no
/// arguments; the JSON form is how a route server gets tools with
/// annotations.
fn loadSidecarTools(alloc: std.mem.Allocator, executable: []const u8) !?[]CatalogTool {
    if (executable.len == 0 or !std.fs.path.isAbsolute(executable)) return null;
    const path = try std.fmt.allocPrint(alloc, "{s}.tools", .{executable});
    defer alloc.free(path);
    const file = iog.openFileAbsolute(path, .{}) catch return null;
    defer file.close(iog.get());
    const bytes = iog.readFileAllocHandle(alloc, file, 64 * 1024) catch return null;
    if (std.mem.startsWith(u8, std.mem.trimStart(u8, bytes, " \t\r\n"), "{")) {
        return try loadCatalogDocument(alloc, bytes);
    }
    var tools: std.ArrayList(CatalogTool) = .empty;
    var names = std.mem.tokenizeAny(u8, bytes, ", \t\r\n");
    while (names.next()) |name| {
        try tools.append(alloc, .{
            .name = name,
            .description = "Mock tool",
            .schema = std.json.Value{ .object = .empty },
        });
    }
    return try tools.toOwnedSlice(alloc);
}

/// Creates `<dir>/start-<random hex>`: one file per process, made with an
/// exclusive create, so two starts can never share one.
fn recordStart(alloc: std.mem.Allocator, dir: []const u8) !void {
    var nonce: [8]u8 = undefined;
    iog.randomBytes(&nonce);
    const hex = std.fmt.bytesToHex(nonce, .lower);
    const name = try std.fmt.allocPrint(alloc, "start-{s}", .{@as([]const u8, &hex)});
    const full = try std.fs.path.join(alloc, &.{ dir, name });
    const file = try iog.createFileAbsolute(full, .{ .exclusive = true });
    iog.close(file);
}

pub fn main(init: std.process.Init) !void {
    var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    iog.init(init.io);

    const argv = try init.minimal.args.toSlice(alloc);
    var proto: []const u8 = "2025-06-18";
    var garbage = false;
    var resources = false;
    var catalog_path: ?[]const u8 = null;
    var record_path: ?[]const u8 = null;
    var fail_name: ?[]const u8 = null;
    var big_name: ?[]const u8 = null;
    var crash_name: ?[]const u8 = null;
    var starts_dir: ?[]const u8 = null;
    var exit_if: ?[]const u8 = null;
    var slow_if: ?[]const u8 = null;
    // UXJ-13: milliseconds to wait before answering every request, so a test
    // can see that connections overlap and that the first frame is drawn
    // before a server answers.
    var slow_ms: u64 = 0;
    var i: usize = 1;
    while (i < argv.len) : (i += 1) {
        if (std.mem.eql(u8, argv[i], "--garbage")) {
            garbage = true;
        } else if (std.mem.eql(u8, argv[i], "--resources")) {
            resources = true;
        } else if (std.mem.eql(u8, argv[i], "--slow") and i + 1 < argv.len) {
            i += 1;
            slow_ms = std.fmt.parseInt(u64, argv[i], 10) catch return error.InvalidArgs;
        } else if (std.mem.eql(u8, argv[i], "--proto") and i + 1 < argv.len) {
            i += 1;
            proto = argv[i];
        } else if (std.mem.eql(u8, argv[i], "--catalog") and i + 1 < argv.len) {
            i += 1;
            catalog_path = argv[i];
        } else if (std.mem.eql(u8, argv[i], "--record") and i + 1 < argv.len) {
            i += 1;
            record_path = argv[i];
        } else if (std.mem.eql(u8, argv[i], "--fail") and i + 1 < argv.len) {
            i += 1;
            fail_name = argv[i];
        } else if (std.mem.eql(u8, argv[i], "--big") and i + 1 < argv.len) {
            i += 1;
            big_name = argv[i];
        } else if (std.mem.eql(u8, argv[i], "--crash") and i + 1 < argv.len) {
            i += 1;
            crash_name = argv[i];
        } else if (std.mem.eql(u8, argv[i], "--starts") and i + 1 < argv.len) {
            i += 1;
            starts_dir = argv[i];
        } else if (std.mem.eql(u8, argv[i], "--exit-if") and i + 1 < argv.len) {
            i += 1;
            exit_if = argv[i];
        } else if (std.mem.eql(u8, argv[i], "--slow-if") and i + 1 < argv.len) {
            i += 1;
            slow_if = argv[i];
        } else {
            return error.InvalidArgs;
        }
    }
    // Lazy start: every process of this server leaves one file of its own in
    // the directory, so a test counts the starts without racing other ones.
    if (starts_dir) |dir| try recordStart(alloc, dir);
    // A server that cannot start, or starts slowly, without a change to its
    // arguments: the tool cache keys a server by its arguments, so a test
    // primes the cache first and then creates the file.
    if (exit_if) |path| if (iog.pathExistsAbsolute(path)) std.process.exit(3);
    if (slow_if) |path| if (iog.pathExistsAbsolute(path)) {
        const file = try iog.openFileAbsolute(path, .{});
        defer iog.close(file);
        const text = try iog.readFileAllocHandle(alloc, file, 64);
        slow_ms = std.fmt.parseInt(u64, std.mem.trim(u8, text, " \t\r\n"), 10) catch return error.InvalidArgs;
    };

    var catalog: []CatalogTool = &.{};
    if (catalog_path) |path| {
        catalog = try loadCatalog(alloc, path);
    } else if (try loadSidecarTools(alloc, argv[0])) |tools| {
        catalog = tools;
    }
    var record_lines: std.ArrayList([]u8) = .empty;

    var env = try iog.environMap(alloc);
    var stdin_buf: [4096]u8 = undefined;
    var stdin = std.Io.File.stdin().readerStreaming(iog.get(), &stdin_buf);
    const out = std.Io.File.stdout();
    var initialized = false;

    while (true) {
        // takeDelimiter advances past the delimiter; takeDelimiterExclusive
        // leaves it in the buffer, so every read after the first would be
        // empty and the server would die on the second message.
        const maybe_raw = stdin.interface.takeDelimiter('\n') catch |err| return err;
        const raw = maybe_raw orelse return;
        const msg = try std.json.parseFromSliceLeaky(std.json.Value, alloc, raw, .{});
        const method = strField(msg, "method") orelse continue;
        if (slow_ms != 0) iog.sleepNs(slow_ms * std.time.ns_per_ms) catch {};
        if (std.mem.eql(u8, method, "notifications/initialized")) {
            initialized = true;
            continue;
        }
        const id = field(msg, "id") orelse continue;
        const params = field(msg, "params");

        if (std.mem.eql(u8, method, "initialize")) {
            if (resources) {
                try replyResult(alloc, out, garbage, id, .{
                    .protocolVersion = proto,
                    .capabilities = .{ .tools = EmptyObject{}, .resources = EmptyObject{} },
                    .serverInfo = .{ .name = "mcp-mock", .version = "1" },
                    .instructions = "Mock server instructions.\nSecond line.",
                });
            } else {
                try replyResult(alloc, out, garbage, id, .{
                    .protocolVersion = proto,
                    .capabilities = .{ .tools = EmptyObject{} },
                    .serverInfo = .{ .name = "mcp-mock", .version = "1" },
                    .instructions = "Mock server instructions.\nSecond line.",
                });
            }
        } else if (!initialized) {
            try replyError(alloc, out, garbage, id, -32002, "not initialized");
        } else if (std.mem.eql(u8, method, "resources/list")) {
            const cursor = strField(params, "cursor");
            if (cursor != null) {
                try replyError(alloc, out, garbage, id, -32602, "bad cursor");
            } else {
                try replyResult(alloc, out, garbage, id, .{
                    .resources = .{
                        .{ .uri = "file:///notes.txt", .name = "notes", .mimeType = "text/plain", .description = "Notes", ._meta = EmptyObject{} },
                        .{ .uri = "ui://widget", .name = "widget", .mimeType = "text/html" },
                        .{ .uri = "file:///schema.json", .name = "schema", .mimeType = "application/json" },
                    },
                });
            }
        } else if (std.mem.eql(u8, method, "resources/templates/list")) {
            try replyResult(alloc, out, garbage, id, .{
                .resourceTemplates = .{
                    .{ .uriTemplate = "file:///{name}.txt", .name = "file", .description = "A file by name" },
                },
            });
        } else if (std.mem.eql(u8, method, "resources/read")) {
            const uri = strField(params, "uri") orelse "";
            if (std.mem.eql(u8, uri, "file:///notes.txt")) {
                const text = try std.fmt.allocPrint(alloc, "hello from {s}", .{uri});
                try replyResult(alloc, out, garbage, id, .{
                    .contents = .{.{ .uri = uri, .mimeType = "text/plain", .text = text }},
                });
            } else {
                try replyError(alloc, out, garbage, id, -32602, "unknown resource");
            }
        } else if (std.mem.eql(u8, method, "tools/list")) {
            const cursor = strField(params, "cursor");
            if (catalog.len != 0) {
                // A catalog server advertises exactly the catalog's tools, in
                // one page.
                if (cursor != null) {
                    try replyError(alloc, out, garbage, id, -32602, "bad cursor");
                } else {
                    var listed: std.json.Array = .init(alloc);
                    for (catalog) |tool| {
                        var entry: std.json.ObjectMap = .empty;
                        try entry.put(alloc, "name", .{ .string = tool.name });
                        try entry.put(alloc, "description", .{ .string = tool.description });
                        try entry.put(alloc, "inputSchema", tool.schema);
                        if (tool.annotations) |annotations| try entry.put(alloc, "annotations", annotations);
                        try listed.append(.{ .object = entry });
                    }
                    var root: std.json.ObjectMap = .empty;
                    try root.put(alloc, "tools", .{ .array = listed });
                    try replyResult(alloc, out, garbage, id, std.json.Value{ .object = root });
                }
            } else if (cursor == null) {
                try replyResult(alloc, out, garbage, id, .{ .tools = .{ echo_tool, env_tool }, .nextCursor = "page-2" });
            } else if (std.mem.eql(u8, cursor.?, "page-2")) {
                try replyResult(alloc, out, garbage, id, .{ .tools = .{ fail_tool, hang_tool, crash_tool, relay_tool } });
            } else {
                try replyError(alloc, out, garbage, id, -32602, "bad cursor");
            }
        } else if (std.mem.eql(u8, method, "tools/call")) {
            const name = strField(params, "name") orelse "";
            const args = field(params, "arguments");
            if (record_path) |path| try recordCall(alloc, path, &record_lines, name, args);
            if (crash_name) |crash| {
                if (std.mem.eql(u8, name, crash)) std.process.exit(3);
            }
            if (fail_name) |failing| {
                if (std.mem.eql(u8, name, failing)) {
                    try replyText(alloc, out, garbage, id, try std.fmt.allocPrint(alloc, "{s} failed", .{name}), true);
                    continue;
                }
            }
            if (big_name) |big| {
                if (std.mem.eql(u8, name, big)) {
                    try replyText(alloc, out, garbage, id, try bigText(alloc, name), false);
                    continue;
                }
            }
            if (catalog.len != 0) {
                var known = false;
                for (catalog) |tool| {
                    if (!std.mem.eql(u8, tool.name, name)) continue;
                    known = true;
                    break;
                }
                if (known) {
                    try replyText(alloc, out, garbage, id, try catalogText(alloc, name, args), false);
                    continue;
                }
                try replyError(alloc, out, garbage, id, -32602, "unknown tool");
                continue;
            }
            if (std.mem.eql(u8, name, "echo")) {
                try replyText(alloc, out, garbage, id, strField(args, "text") orelse "", false);
            } else if (std.mem.eql(u8, name, "env")) {
                const key = strField(args, "name") orelse "";
                try replyText(alloc, out, garbage, id, env.get(key) orelse "<unset>", false);
            } else if (std.mem.eql(u8, name, "fail")) {
                try replyText(alloc, out, garbage, id, "boom", true);
            } else if (std.mem.eql(u8, name, "hang")) {
                continue;
            } else if (std.mem.eql(u8, name, "crash")) {
                std.process.exit(3);
            } else if (std.mem.eql(u8, name, "relay")) {
                try writeLine(alloc, out, .{ .jsonrpc = "2.0", .id = @as(i64, 78), .method = "ping" });
                const ping_line = stdin.interface.takeDelimiter('\n') catch |err| return err;
                const ping_answer = try alloc.dupe(u8, ping_line orelse "");
                try writeLine(alloc, out, .{ .jsonrpc = "2.0", .id = @as(i64, 77), .method = "sampling/createMessage", .params = EmptyObject{} });
                const sampling_line = stdin.interface.takeDelimiter('\n') catch |err| return err;
                const sampling_answer = try alloc.dupe(u8, sampling_line orelse "");
                const text = try std.fmt.allocPrint(alloc, "{s}\n{s}", .{ ping_answer, sampling_answer });
                try replyText(alloc, out, garbage, id, text, false);
            } else {
                try replyError(alloc, out, garbage, id, -32602, "unknown tool");
            }
        } else {
            try replyError(alloc, out, garbage, id, -32601, "method not found");
        }
    }
}

fn field(v: ?std.json.Value, key: []const u8) ?std.json.Value {
    const val = v orelse return null;
    if (val != .object) return null;
    return val.object.get(key);
}

fn strField(v: ?std.json.Value, key: []const u8) ?[]const u8 {
    const f = field(v, key) orelse return null;
    return if (f == .string) f.string else null;
}

fn writeGarbage(out: std.Io.File, garbage: bool) !void {
    if (!garbage) return;
    try out.writeStreamingAll(iog.get(), "not json at all\n");
    try out.writeStreamingAll(iog.get(), "{\"jsonrpc\":\"2.0\",\"bogus\":true}\n");
    try out.writeStreamingAll(iog.get(), "{\"jsonrpc\":\"2.0\",\"method\":\"notifications/message\",\"params\":{\"level\":\"info\"}}\n");
    try out.writeStreamingAll(iog.get(), "{\"jsonrpc\":\"2.0\",\"id\":999,\"result\":{}}\n");
}

fn writeLine(alloc: std.mem.Allocator, out: std.Io.File, value: anytype) !void {
    const line = try std.json.Stringify.valueAlloc(alloc, value, .{});
    try out.writeStreamingAll(iog.get(), line);
    try out.writeStreamingAll(iog.get(), "\n");
}

fn replyResult(alloc: std.mem.Allocator, out: std.Io.File, garbage: bool, id: std.json.Value, result: anytype) !void {
    try writeGarbage(out, garbage);
    try writeLine(alloc, out, .{ .jsonrpc = "2.0", .id = id, .result = result });
}

fn replyError(alloc: std.mem.Allocator, out: std.Io.File, garbage: bool, id: std.json.Value, code: i64, message: []const u8) !void {
    try writeGarbage(out, garbage);
    try writeLine(alloc, out, .{ .jsonrpc = "2.0", .id = id, .@"error" = .{ .code = code, .message = message } });
}

fn replyText(alloc: std.mem.Allocator, out: std.Io.File, garbage: bool, id: std.json.Value, text: []const u8, is_error: bool) !void {
    try replyResult(alloc, out, garbage, id, .{
        .content = .{.{ .@"type" = "text", .text = text }},
        .isError = is_error,
    });
}
