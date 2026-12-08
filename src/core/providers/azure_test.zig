//! P-28: the azure provider and its `azure-openai-responses` writer.
//!
//! `azure_reference.json` is the oracle: 15 request bodies written by the real pi-ai 1.4.0
//! modules (`tools/azure_oracle/azure_oracle.mjs`, provenance alongside the fixture). Each
//! case is replayed through the same path a session uses - a models.json text,
//! `models_json.parse`, `resolveModelTarget`, `azure.specFromTarget`, `azure.resolve`,
//! `azure.writeBody` - and the body is compared byte for byte, key order included.
const std = @import("std");
const testing = std.testing;
const providers = @import("api.zig");
const models_json = @import("models_json.zig");
const azure = @import("azure.zig");
const azure_config = @import("azure_openai_config.zig");
const openai_compat = @import("openai_compat.zig");
const provider_registry = @import("../providers.zig");

const Value = std.json.Value;
const ObjectMap = std.json.ObjectMap;
const Allocator = std.mem.Allocator;
const fixture_text = @embedFile("azure_reference.json");

fn parseValue(a: Allocator, text: []const u8) !Value {
    return std.json.parseFromSliceLeaky(Value, a, text, .{});
}

fn strOf(o: ObjectMap, key: []const u8) ?[]const u8 {
    const v = o.get(key) orelse return null;
    return if (v == .string) v.string else null;
}

fn objOf(o: ObjectMap, key: []const u8) ?ObjectMap {
    const v = o.get(key) orelse return null;
    return if (v == .object) v.object else null;
}

fn boolOf(o: ObjectMap, key: []const u8, default: bool) bool {
    const v = o.get(key) orelse return default;
    return if (v == .bool) v.bool else default;
}

fn jsonText(a: Allocator, v: Value) ![]u8 {
    return std.json.Stringify.valueAlloc(a, v, .{});
}

/// The `thinking` a pz request carries for a pi level: pz's budget back to the level
/// (`pi_wire.requestedLevel`'s mapping, in reverse).
fn thinkingFor(level: []const u8) providers.Opts {
    if (std.mem.eql(u8, level, "off")) return .{ .thinking = .off };
    const budget: u32 = if (std.mem.eql(u8, level, "minimal"))
        1024
    else if (std.mem.eql(u8, level, "low"))
        4096
    else if (std.mem.eql(u8, level, "medium"))
        10240
    else if (std.mem.eql(u8, level, "high"))
        32768
    else if (std.mem.eql(u8, level, "xhigh"))
        65536
    else if (std.mem.eql(u8, level, "max"))
        131072
    else
        return .{ .thinking = .adaptive };
    return .{ .thinking = .budget, .thinking_budget = budget };
}

/// The pz messages the fixture's pi-shaped context describes: the leading system message
/// (with its sections), then one message per pi message.
fn messagesFor(a: Allocator, context: ObjectMap) ![]const providers.Msg {
    var out: std.ArrayListUnmanaged(providers.Msg) = .empty;
    var lead_parts: std.ArrayListUnmanaged(providers.Part) = .empty;
    if (strOf(context, "systemPrompt")) |prompt| try lead_parts.append(a, .{ .text = prompt });
    var lead_sections: std.ArrayListUnmanaged(providers.Section) = .empty;
    if (objOf(context, "systemSections")) |sections| {
        var it = sections.iterator();
        while (it.next()) |entry| {
            const text_value: ?[]const u8 = if (entry.value_ptr.* == .string) entry.value_ptr.string else null;
            try lead_sections.append(a, .{ .name = entry.key_ptr.*, .text = text_value });
        }
    }
    try out.append(a, .{
        .role = .system,
        .parts = try lead_parts.toOwnedSlice(a),
        .sections = try lead_sections.toOwnedSlice(a),
        .timestamp_ms = 0,
    });

    const msgs_value = context.get("messages") orelse return out.toOwnedSlice(a);
    for (msgs_value.array.items) |msg_value| {
        const msg = msg_value.object;
        const role = strOf(msg, "role").?;
        if (std.mem.eql(u8, role, "system")) {
            var parts: std.ArrayListUnmanaged(providers.Part) = .empty;
            if (strOf(msg, "content")) |content| {
                if (content.len > 0) try parts.append(a, .{ .text = content });
            }
            var sections: std.ArrayListUnmanaged(providers.Section) = .empty;
            if (objOf(msg, "sections")) |map| {
                var it = map.iterator();
                while (it.next()) |entry| {
                    const text_value: ?[]const u8 = if (entry.value_ptr.* == .string) entry.value_ptr.string else null;
                    try sections.append(a, .{ .name = entry.key_ptr.*, .text = text_value });
                }
            }
            try out.append(a, .{
                .role = .system,
                .parts = try parts.toOwnedSlice(a),
                .sections = try sections.toOwnedSlice(a),
                .timestamp_ms = 0,
            });
            continue;
        }
        if (std.mem.eql(u8, role, "user")) {
            var parts: std.ArrayListUnmanaged(providers.Part) = .empty;
            for (msg.get("content").?.array.items) |block_value| {
                const block = block_value.object;
                const kind = strOf(block, "type").?;
                if (std.mem.eql(u8, kind, "text")) {
                    try parts.append(a, .{ .text = strOf(block, "text").? });
                } else if (std.mem.eql(u8, kind, "image")) {
                    try parts.append(a, .{ .image = .{
                        .mime_type = strOf(block, "mimeType").?,
                        .data = strOf(block, "data").?,
                    } });
                } else return error.TestUnexpectedResult;
            }
            try out.append(a, .{ .role = .user, .parts = try parts.toOwnedSlice(a), .timestamp_ms = 0 });
            continue;
        }
        if (std.mem.eql(u8, role, "assistant")) {
            var parts: std.ArrayListUnmanaged(providers.Part) = .empty;
            for (msg.get("content").?.array.items) |block_value| {
                const block = block_value.object;
                const kind = strOf(block, "type").?;
                if (std.mem.eql(u8, kind, "text")) {
                    try parts.append(a, .{ .text = strOf(block, "text").? });
                } else if (std.mem.eql(u8, kind, "toolCall")) {
                    try parts.append(a, .{ .tool_call = .{
                        .id = strOf(block, "id").?,
                        .name = strOf(block, "name").?,
                        .args = try jsonText(a, block.get("arguments").?),
                    } });
                } else if (std.mem.eql(u8, kind, "thinking")) {
                    // A thinking block replays only as a pi reasoning item; the writer drops it.
                } else return error.TestUnexpectedResult;
            }
            try out.append(a, .{ .role = .assistant, .parts = try parts.toOwnedSlice(a), .timestamp_ms = 0 });
            continue;
        }
        if (std.mem.eql(u8, role, "toolResult")) {
            const id = strOf(msg, "toolCallId").?;
            var text_parts: std.ArrayListUnmanaged(u8) = .empty;
            for (msg.get("content").?.array.items) |block_value| {
                const block = block_value.object;
                if (!std.mem.eql(u8, strOf(block, "type").?, "text")) return error.TestUnexpectedResult;
                if (text_parts.items.len > 0) try text_parts.append(a, '\n');
                try text_parts.appendSlice(a, strOf(block, "text").?);
            }
            const result: providers.ToolResult = .{ .id = id, .output = try text_parts.toOwnedSlice(a) };
            try out.append(a, .{ .role = .tool, .parts = try a.dupe(providers.Part, &.{.{ .tool_result = result }}), .timestamp_ms = 0 });
            continue;
        }
        return error.TestUnexpectedResult;
    }
    return out.toOwnedSlice(a);
}

fn toolsFor(a: Allocator, context: ObjectMap) ![]const providers.Tool {
    const list = context.get("tools") orelse return &.{};
    const items = list.array.items;
    const tools = try a.alloc(providers.Tool, items.len);
    for (items, tools) |item, *tool| {
        tool.* = .{
            .name = strOf(item.object, "name").?,
            .desc = strOf(item.object, "description").?,
            .schema = try jsonText(a, item.object.get("parameters").?),
        };
    }
    return tools;
}

/// The models.json text a session would load for this case's model.
fn modelsJsonFor(a: Allocator, model: Value) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(a);
    try out.writer.writeAll("{\"providers\":{\"azure\":{\"baseUrl\":\"http://127.0.0.1:1/v1\",\"api\":\"azure-openai-responses\",\"models\":[");
    try std.json.Stringify.value(model, .{}, &out.writer);
    try out.writer.writeAll("]}}}");
    return out.toOwnedSlice();
}

/// The `azure.Options` a case names: the `AZURE_OPENAI_*` values and the request's overrides.
fn optionsFor(a: Allocator, case: ObjectMap) !azure.Options {
    var options: azure.Options = .{};
    if (objOf(case, "azure")) |az| {
        if (objOf(az, "env")) |env| {
            options.env.base_url = strOf(env, "AZURE_OPENAI_BASE_URL");
            options.env.resource_name = strOf(env, "AZURE_OPENAI_RESOURCE_NAME");
            options.env.api_version = strOf(env, "AZURE_OPENAI_API_VERSION");
            options.env.deployment_map = strOf(env, "AZURE_OPENAI_DEPLOYMENT_NAME_MAP");
        }
        options.base_url = strOf(az, "azureBaseUrl");
        options.resource_name = strOf(az, "azureResourceName");
        options.api_version = strOf(az, "azureApiVersion");
        options.deployment_name = strOf(az, "azureDeploymentName");
    }
    if (objOf(case, "request")) |request| {
        options.reasoning_summary = strOf(request, "reasoningSummary");
        if (request.get("toolChoice")) |v| options.tool_choice = try jsonText(a, v);
    }
    return options;
}

test "PI140-P28-azure-provider: the provider is `azure`, and it serves both of pi's dialects" {
    // pi 1.4.0 renamed the provider from `azure-openai-responses`; the api id kept its name.
    try testing.expectEqualStrings("azure", azure.provider_id);
    try testing.expectEqualStrings("Azure", azure.provider_name);
    try testing.expectEqualStrings("azure-openai-responses", models_json.Api.azure.dialectId());
    try testing.expectEqualStrings("AZURE_OPENAI_API_KEY", azure.api_key_env);

    // `providers/azure.js`: the Responses dialect and Foundry Chat Completions.
    try testing.expect(azure.servesDialect("azure-openai-responses"));
    try testing.expect(azure.servesDialect("openai-completions"));
    try testing.expect(!azure.servesDialect("anthropic-messages"));
    try testing.expect(!azure.servesDialect("azure"));

    // The provider is registered under its own name, not the api's.
    try testing.expect(@hasDecl(provider_registry, "azure"));
    try testing.expect(@hasDecl(provider_registry, "azure_openai_config"));
    // The registered module is this writer: the row's name is the export.
    try testing.expectEqualStrings(azure.provider_id, provider_registry.azure.provider_id);
    try testing.expectEqualStrings(azure_config.default_api_version, provider_registry.azure_openai_config.default_api_version);
}

test "PI140-P28-azure-config: v1 is the default, and the deployment map names the wire model" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    // `DEFAULT_AZURE_API_VERSION = "v1"`, and an Azure host lands on `/openai/v1`.
    const cfg = try azure_config.resolveConfig(a, .{ .model_base_url = "https://res.openai.azure.com/" });
    try testing.expectEqualStrings("v1", cfg.api_version);
    try testing.expectEqualStrings("https://res.openai.azure.com/openai/v1", cfg.base_url);

    // A resource name builds the default base URL from the environment.
    const resource = try azure_config.resolveConfig(a, .{ .env = .{ .resource_name = "my-res" } });
    try testing.expectEqualStrings("https://my-res.openai.azure.com/openai/v1", resource.base_url);
    try testing.expectEqualStrings("v1", resource.api_version);
    // A request option wins over the environment, the way pi layers them.
    const option = try azure_config.resolveConfig(a, .{
        .base_url = "https://chosen.openai.azure.com/openai",
        .env = .{ .resource_name = "my-res", .base_url = "https://env.openai.azure.com" },
    });
    try testing.expectEqualStrings("https://chosen.openai.azure.com/openai/v1", option.base_url);
    // A non-Azure host keeps its path, and a trailing slash is never kept.
    const local = try azure_config.resolveConfig(a, .{ .env = .{ .base_url = " http://127.0.0.1:1/v1/ " } });
    try testing.expectEqualStrings("http://127.0.0.1:1/v1", local.base_url);
    // pi rewrites the responses path back to the v1 root.
    const root = try azure_config.resolveConfig(a, .{ .model_base_url = "https://res.openai.azure.com/openai/v1/responses" });
    try testing.expectEqualStrings("https://res.openai.azure.com/openai/v1", root.base_url);
    // No endpoint at all is pi's named refusal, and a dated api version is refused because
    // pz writes only the v1 surface.
    try testing.expectError(error.MissingBaseUrl, azure_config.resolveConfig(a, .{}));
    try testing.expectError(error.UnsupportedApiVersion, azure_config.resolveConfig(a, .{
        .model_base_url = "https://res.openai.azure.com",
        .env = .{ .api_version = "2024-10-21" },
    }));

    // `resolveDeploymentName`: an explicit name, then the map, then the model id.
    const map = "gpt-5.2=prod-deploy, other = other-deploy ,broken,=x,y=";
    try testing.expectEqualStrings("prod-deploy", try azure_config.resolveDeploymentName(a, "gpt-5.2", .{ .env = .{ .deployment_map = map } }));
    try testing.expectEqualStrings("other-deploy", try azure_config.resolveDeploymentName(a, "other", .{ .env = .{ .deployment_map = map } }));
    try testing.expectEqualStrings("gpt-5.2", try azure_config.resolveDeploymentName(a, "gpt-5.2", .{ .env = .{ .deployment_map = "other=other-deploy" } }));
    try testing.expectEqualStrings("chosen", try azure_config.resolveDeploymentName(a, "gpt-5.2", .{
        .deployment_name = "chosen",
        .env = .{ .deployment_map = "gpt-5.2=prod-deploy" },
    }));
    try testing.expectEqualStrings("gpt-5.2", try azure_config.resolveDeploymentName(a, "gpt-5.2", .{}));
}

test "PI140-P28-azure-writer: every oracle body is pi's, byte for byte" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const fixture = try parseValue(a, fixture_text);
    const cases = fixture.object.get("cases").?.array.items;
    try testing.expectEqual(@as(usize, 15), cases.len);

    var checked: usize = 0;
    for (cases) |case_value| {
        const case = case_value.object;
        const name = strOf(case, "name").?;
        errdefer std.debug.print("case {s}\n", .{name});

        const model_value = case.get("model").?;
        const model_id = strOf(model_value.object, "id").?;
        const json = try modelsJsonFor(a, model_value);
        const cfg = try models_json.parse(a, json);
        const entry = cfg.get("azure") orelse return error.TestUnexpectedResult;
        const target = (try models_json.resolveModelTarget(a, entry, model_id)) orelse return error.TestUnexpectedResult;
        try testing.expectEqual(models_json.Api.azure, target.api);

        const spec = azure.specFromTarget("azure", model_id, target);
        const options = try optionsFor(a, case);
        var wire = try azure.resolve(a, spec, options);

        // The resolved config is pi's too.
        const resolved = case.get("resolved").?.object;
        try testing.expectEqualStrings(strOf(resolved, "deploymentName").?, wire.model);
        try testing.expectEqualStrings(strOf(resolved, "baseUrl").?, wire.base_url);
        try testing.expectEqualStrings(strOf(resolved, "apiVersion").?, wire.api_version);

        const context = case.get("context").?.object;
        const request = case.get("request").?.object;
        var opts: providers.Opts = thinkingFor(strOf(request, "reasoning").?);
        if (request.get("maxTokens")) |v| opts.max_out = @intCast(@as(i64, @intFromFloat(switch (v) {
            .integer => |i| @as(f64, @floatFromInt(i)),
            .float => |f| f,
            else => return error.TestUnexpectedResult,
        })));
        if (request.get("temperature")) |v| opts.temp = @floatCast(switch (v) {
            .integer => |i| @as(f64, @floatFromInt(i)),
            .float => |f| f,
            else => return error.TestUnexpectedResult,
        });
        if (request.get("toolChoice")) |v| {
            // `optionsFor` already carries it as JSON text; this asserts the shape is a
            // value pi would put on the wire.
            try testing.expect(v == .string);
        }

        const req: providers.Request = .{
            .model = model_id,
            .provider = "azure",
            .msgs = try messagesFor(a, context),
            .tools = try toolsFor(a, context),
            .opts = opts,
            .session_id = strOf(request, "sessionId"),
        };
        const body = try azure.writeBody(a, req, &wire);
        try testing.expectEqualStrings(strOf(case, "bodyText").?, body);
        checked += 1;
    }
    try testing.expectEqual(@as(usize, 15), checked);
}

test "PI140-P28-azure-reasoning: reasoningSummary alone is `medium`, and the off map rules" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const msgs = [_]providers.Msg{.{ .role = .user, .parts = &.{.{ .text = "hi" }} }};
    const req: providers.Request = .{
        .model = "gpt-5.2",
        .msgs = &msgs,
        .opts = .{ .thinking = .off },
        .session_id = "s",
    };

    // `reasoningEffort ?? (reasoningSummary ? "medium" : undefined)`: a summary with no level
    // writes `medium`, `auto` would be the summary and the include list follows.
    {
        const spec: azure.Spec = .{ .id = "gpt-5.2", .provider = "azure", .base_url = "https://r.openai.azure.com/openai/v1", .reasoning = true };
        var wire = try azure.resolve(a, spec, .{ .reasoning_summary = "concise" });
        const body = try azure.writeBody(a, req, &wire);
        try testing.expect(std.mem.indexOf(u8, body, "\"reasoning\":{\"effort\":\"medium\",\"summary\":\"concise\"}") != null);
        try testing.expect(std.mem.indexOf(u8, body, "\"include\":[\"reasoning.encrypted_content\"]") != null);

        var default_wire = try azure.resolve(a, spec, .{ .reasoning_summary = "" });
        const default_body = try azure.writeBody(a, req, &default_wire);
        // No summary and no level: the off effort is `none`.
        try testing.expect(std.mem.indexOf(u8, default_body, "\"reasoning\":{\"effort\":\"none\"}") != null);
    }
    // A map that names `off` unsupported: `off` clamps to the nearest level the model has.
    {
        const spec: azure.Spec = .{
            .id = "gpt-5.2",
            .provider = "azure",
            .base_url = "https://r.openai.azure.com/openai/v1",
            .reasoning = true,
            .thinking_level_map = .{ .off = .unsupported },
        };
        var wire = try azure.resolve(a, spec, .{});
        const body = try azure.writeBody(a, req, &wire);
        try testing.expect(std.mem.indexOf(u8, body, "\"reasoning\":{\"effort\":\"minimal\",\"summary\":\"auto\"}") != null);
    }
    // A map that spells `off`: that value is the off effort.
    {
        const spec: azure.Spec = .{
            .id = "gpt-5.2",
            .provider = "azure",
            .base_url = "https://r.openai.azure.com/openai/v1",
            .reasoning = true,
            .thinking_level_map = .{ .off = .{ .value = "none" } },
        };
        var wire = try azure.resolve(a, spec, .{});
        const body = try azure.writeBody(a, req, &wire);
        try testing.expect(std.mem.indexOf(u8, body, "\"reasoning\":{\"effort\":\"none\"}") != null);
    }
    // A non-reasoning model writes no reasoning field at all.
    {
        const spec: azure.Spec = .{ .id = "gpt-5.2", .provider = "azure", .base_url = "https://r.openai.azure.com/openai/v1" };
        var wire = try azure.resolve(a, spec, .{ .reasoning_summary = "concise" });
        const body = try azure.writeBody(a, req, &wire);
        try testing.expect(std.mem.indexOf(u8, body, "\"reasoning\"") == null);
        try testing.expect(std.mem.indexOf(u8, body, "\"include\"") == null);
    }
}

test "PI140-P28-azure-client: a Pi profile's azure client writes the oracle body" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    // The shape `initCustomProvider` builds for a Pi profile that names the api: the target's
    // spec, the environment's `AZURE_OPENAI_*` values, and a Responses client whose body is the
    // azure writer's.
    const json =
        \\{"providers":{"acme":{"baseUrl":"https://res.openai.azure.com/openai/v1","api":"azure-openai-responses","models":[{"id":"gpt-5.2","name":"GPT-5.2","reasoning":true,"input":["text"],"contextWindow":32000,"maxTokens":4096}]}}}
    ;
    const cfg = try models_json.parse(a, json);
    const entry = cfg.get("acme") orelse return error.TestUnexpectedResult;
    const target = (try models_json.resolveModelTarget(a, entry, "gpt-5.2")) orelse return error.TestUnexpectedResult;
    try target.api.requirePi();

    var client = try openai_compat.Client.init(a, .{
        .dialect = .responses,
        .base_url = target.base_url,
        .api_key = "fixture-azure-key",
        .pi_azure = .{
            .spec = azure.specFromTarget("acme", "gpt-5.2", target),
            .options = .{ .env = .{ .resource_name = "res", .deployment_map = "gpt-5.2=prod" }, .reasoning_summary = "concise" },
        },
    });
    defer client.deinit();

    // pi's identity header, and the endpoint the v1 surface answers on.
    try testing.expectEqualStrings("User-Agent", client.endpoint.headers[0].name);
    try testing.expect(std.mem.startsWith(u8, client.endpoint.headers[0].value, "pi/1.4.0"));
    try testing.expect(client.pi == null);
    try testing.expect(client.pi_azure != null);

    const req: providers.Request = .{
        .model = "gpt-5.2",
        .provider = "acme",
        .msgs = &.{.{ .role = .system, .parts = &.{.{ .text = "SYS" }} }, .{ .role = .user, .parts = &.{.{ .text = "hi" }} }},
        .opts = .{ .thinking = .budget, .thinking_budget = 32768, .max_out = 4096 },
        .session_id = "sess",
    };
    const body = try client.responsesBody(a, req);
    try testing.expectEqualStrings(
        \\{"model":"prod","input":[{"role":"developer","content":"SYS"},{"role":"user","content":[{"type":"input_text","text":"hi"}]}],"stream":true,"prompt_cache_key":"sess","store":false,"max_output_tokens":4096,"reasoning":{"effort":"high","summary":"concise"},"include":["reasoning.encrypted_content"]}
    , body);
}

test "PI140-P28-azure-gate: a Pi profile naming the api builds pi's request" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    // The registry row names this module as the dialect's writer, and the gate admits it.
    var rowed = false;
    for (models_json.dialects) |dialect| {
        if (dialect.api != .azure) continue;
        rowed = true;
        try testing.expectEqualStrings("azure", dialect.writer.?);
    }
    try testing.expect(rowed);
    try models_json.Api.azure.requirePi();
    try testing.expect(models_json.Api.azure.hasPiWriter());
    // A classifier dialect still refuses for chat, by name: its writer landed
    // in P-30a, but pi's api registry has no stream for it.
    defer models_json.refused_dialect = null;
    try testing.expectError(error.PiDialectNotPorted, models_json.Api.openai_decisions.requirePi());

    // A Pi profile that names `azure-openai-responses` now builds a request: the gate passes,
    // the model target is the azure dialect, and the body is the writer's. pz's models.json
    // requires a baseUrl per model; pi's Azure env values still take precedence over it.
    const json =
        \\{"providers":{"azure":{"baseUrl":"https://fallback.openai.azure.com","api":"azure-openai-responses","models":[{"id":"gpt-5.2","name":"GPT-5.2","reasoning":true,"input":["text"],"contextWindow":32000,"maxTokens":4096}]}}}
    ;
    var cfg = try models_json.parse(a, json);
    const entry = cfg.get("azure") orelse return error.TestUnexpectedResult;
    var target = (try models_json.resolveModelTarget(a, entry, "gpt-5.2")) orelse return error.TestUnexpectedResult;
    try testing.expectEqual(models_json.Api.azure, target.api);
    try target.api.requirePi();

    const spec = azure.specFromTarget("azure", "gpt-5.2", target);
    var wire = try azure.resolve(a, spec, .{ .env = .{ .resource_name = "res" } });
    try testing.expectEqualStrings("https://res.openai.azure.com/openai/v1", wire.base_url);
    const req: providers.Request = .{
        .model = "gpt-5.2",
        .provider = "azure",
        .msgs = &.{.{ .role = .system, .parts = &.{.{ .text = "SYS" }} }, .{ .role = .user, .parts = &.{.{ .text = "hi" }} }},
        .tools = &.{.{ .name = "read", .desc = "Read a file", .schema = "{\"type\":\"object\",\"properties\":{}}" }},
        .opts = .{ .thinking = .off, .max_out = 4096 },
        .session_id = "sess",
    };
    const body = try azure.writeBody(a, req, &wire);
    const endpoint = try azure.endpoint(a, &wire);
    try testing.expectEqualStrings("https://res.openai.azure.com/openai/v1/responses", endpoint);
    try testing.expectEqualStrings(
        \\{"model":"gpt-5.2","input":[{"role":"developer","content":"SYS"},{"role":"user","content":[{"type":"input_text","text":"hi"}]}],"stream":true,"prompt_cache_key":"sess","store":false,"max_output_tokens":4096,"tools":[{"type":"function","name":"read","description":"Read a file","parameters":{"type":"object","properties":{}},"strict":false}],"reasoning":{"effort":"none"}}
    , body);
}
