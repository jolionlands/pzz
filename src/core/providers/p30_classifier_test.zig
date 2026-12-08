//! Replay of the pi-ai 1.4.0 classifier oracle against pz's three classifier
//! writers (P-30a).
//!
//! `p30_classifier_reference.json` is the output of
//! `tools/p30_oracle/oracle.mjs`: pi-ai 1.4.0's own `classify` of
//! `openai-decisions`, `llama-cpp-classify`, `typesafe-system-one` and
//! `cloudflare-workers-ai-system-one`, driven through a stub `fetch`. Each case
//! carries what pi sent (the exact url, headers and body of every request), what
//! the stub answered, and what pi decoded out of that answer.
//!
//! Every case is replayed twice: the endpoint and each request body are compared
//! byte for byte against the recorded request, and the recorded reply is decoded
//! through pz's writer and compared with pi's own `answers` JSON.
const std = @import("std");
const testing = std.testing;
const classifier = @import("classifier.zig");
const decisions = @import("decisions.zig");
const system_one = @import("system_one.zig");
const models_json = @import("models_json.zig");
const providers = @import("../providers.zig");

const Allocator = std.mem.Allocator;
const Value = std.json.Value;
const ObjectMap = std.json.ObjectMap;

const fixture_text = @embedFile("p30_classifier_reference.json");

fn parse(a: Allocator, text: []const u8) !Value {
    return std.json.parseFromSliceLeaky(Value, a, text, .{});
}

fn cases(a: Allocator) ![]Value {
    const root = try parse(a, fixture_text);
    return root.object.get("cases").?.array.items;
}

fn strOf(o: ObjectMap, name: []const u8) ?[]const u8 {
    const value = o.get(name) orelse return null;
    return switch (value) {
        .string => |s| s,
        else => null,
    };
}

fn intOf(o: ObjectMap, name: []const u8) ?i64 {
    const value = o.get(name) orelse return null;
    return switch (value) {
        .integer => |n| n,
        .float => |n| @intFromFloat(n),
        else => null,
    };
}

// ── The fixture's inputs, as the writer's own types ───────────────────

fn questionOf(a: Allocator, value: Value) !classifier.Question {
    const o = value.object;
    const kind = strOf(o, "type").?;
    const instructions = strOf(o, "instructions").?;
    if (std.mem.eql(u8, kind, "choice")) {
        const criteria = o.get("criteria").?.object;
        const list = try a.alloc(classifier.Criterion, criteria.count());
        for (criteria.keys(), criteria.values(), 0..) |key, entry, i| {
            const description: ?[]const u8 = switch (entry) {
                .string => |s| if (s.len == 0) null else s,
                else => null,
            };
            list[i] = .{ .value = key, .description = description };
        }
        return .{ .choice = .{ .instructions = instructions, .criteria = list } };
    }
    if (std.mem.eql(u8, kind, "score")) {
        const items = o.get("criteria").?.array.items;
        const levels = try a.alloc([]const u8, items.len);
        for (items, 0..) |level, i| levels[i] = level.string;
        return .{ .score = .{ .instructions = instructions, .levels = levels } };
    }
    const criteria = o.get("criteria").?.object;
    return .{ .bool = .{
        .instructions = instructions,
        .true_meaning = strOf(criteria, "true"),
        .false_meaning = strOf(criteria, "false"),
    } };
}

fn contextOf(a: Allocator, value: Value) !classifier.Context {
    const o = value.object;
    const questions = o.get("questions").?.object;
    const named = try a.alloc(classifier.NamedQuestion, questions.count());
    for (questions.keys(), questions.values(), 0..) |id, question, i| {
        named[i] = .{ .id = id, .question = try questionOf(a, question) };
    }
    var images: []const classifier.Image = &.{};
    if (o.get("images")) |list| {
        const owned = try a.alloc(classifier.Image, list.array.items.len);
        for (list.array.items, 0..) |image, i| {
            owned[i] = .{ .mime_type = strOf(image.object, "mimeType").?, .data = strOf(image.object, "data").? };
        }
        images = owned;
    }
    return .{ .state = o.get("state").?, .questions = named, .images = images };
}

fn decisionsSpec(value: Value) decisions.Spec {
    const o = value.object;
    return .{ .id = strOf(o, "id").?, .base_url = strOf(o, "baseUrl").? };
}

fn systemOneSpec(value: Value) system_one.Spec {
    const o = value.object;
    var input_image = false;
    for (o.get("input").?.array.items) |item| {
        if (std.mem.eql(u8, item.string, "image")) input_image = true;
    }
    return .{
        .id = strOf(o, "id").?,
        .provider = strOf(o, "provider").?,
        .base_url = strOf(o, "baseUrl").?,
        .image_input = input_image,
    };
}

fn modelId(value: Value) []const u8 {
    return strOf(value.object, "id").?;
}

// ── The recorded requests ─────────────────────────────────────────────

/// One recorded request and the reply the stub answered with.
const Pair = struct { url: []const u8, body: []const u8, reply: Value };

fn pairsWith(a: Allocator, case: ObjectMap, suffix: []const u8) ![]Pair {
    const requests = case.get("requests").?.array.items;
    const responses = case.get("responses").?.array.items;
    var list: std.ArrayList(Pair) = .empty;
    for (requests, responses) |request, response| {
        const o = request.object;
        const url = strOf(o, "url").?;
        if (!std.mem.endsWith(u8, url, suffix)) continue;
        const reply = try parse(a, strOf(response.object, "body").?);
        try list.append(a, .{ .url = url, .body = strOf(o, "body").?, .reply = reply });
    }
    return list.toOwnedSlice(a);
}

fn onlyPair(a: Allocator, case: ObjectMap) !Pair {
    const list = try pairsWith(a, case, "");
    try testing.expectEqual(@as(usize, 1), list.len);
    return list[0];
}

// ── Comparing decoded answers with pi's own JSON ──────────────────────

/// pi's `answers` JSON against the writer's, structurally: every string must
/// match exactly, and every number within `tolerance` (0 where the numbers come
/// straight off the wire, larger where they come out of a softmax, whose last
/// bit may differ between V8's and Zig's `exp`).
fn expectAnswersText(mine: []const u8, pi_text: []const u8, tolerance: f64) !void {
    var mine_arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer mine_arena.deinit();
    var pi_arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer pi_arena.deinit();
    const left = try parse(mine_arena.allocator(), mine);
    const right = try parse(pi_arena.allocator(), pi_text);
    try compareValue(left, right, tolerance);
}

fn compareValue(mine: Value, pi: Value, tolerance: f64) !void {
    switch (mine) {
        .null => try testing.expect(pi == .null),
        .bool => |flag| {
            try testing.expect(pi == .bool);
            try testing.expectEqual(flag, pi.bool);
        },
        .string => |text| {
            try testing.expect(pi == .string);
            try testing.expectEqualStrings(pi.string, text);
        },
        .integer, .float, .number_string => {
            const left = classifier.number(mine) orelse return error.NotANumber;
            const right = classifier.number(pi) orelse return error.NotANumber;
            try testing.expectApproxEqAbs(right, left, tolerance);
        },
        .array => |items| {
            try testing.expect(pi == .array);
            try testing.expectEqual(items.items.len, pi.array.items.len);
            for (items.items, pi.array.items) |left, right| try compareValue(left, right, tolerance);
        },
        .object => |map| {
            try testing.expect(pi == .object);
            try testing.expectEqual(map.count(), pi.object.count());
            for (map.keys(), map.values()) |key, left| {
                const right = pi.object.get(key) orelse return error.MissingKey;
                try compareValue(left, right, tolerance);
            }
        },
    }
}

// ── The decisions adapter ─────────────────────────────────────────────

test "PI140-P30-new-apis: the decisions adapter sends pi's body to POST <baseUrl>/decisions" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var seen: usize = 0;
    for (try cases(a)) |case| {
        const o = case.object;
        if (!std.mem.eql(u8, strOf(o, "adapter").?, "decisions")) continue;
        seen += 1;
        const spec = decisionsSpec(o.get("model").?);
        const context = try contextOf(a, o.get("context").?);
        const recorded = try onlyPair(a, o);

        // The endpoint is pi's `new URL("decisions", \`${baseUrl}/`)`.
        try testing.expectEqualStrings(recorded.url, try decisions.endpoint(a, spec.base_url));

        // The body is `{ model, input, questions }`, byte for byte.
        const body = try decisions.writeBody(a, spec, context);
        try testing.expectEqualStrings(recorded.body, body);
    }
    try testing.expectEqual(@as(usize, 3), seen);
}

test "PI140-P30-new-apis: the decisions adapter decodes pi's answers" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var seen: usize = 0;
    for (try cases(a)) |case| {
        const o = case.object;
        if (!std.mem.eql(u8, strOf(o, "adapter").?, "decisions")) continue;
        seen += 1;
        const context = try contextOf(a, o.get("context").?);
        const recorded = try onlyPair(a, o);
        const output = try decisions.decode(a, context, recorded.reply, .{});
        const pi_output = o.get("output").?.object;

        // pi's answers, the stop reason, and its in-band error text.
        try expectAnswersText(try classifier.answersText(a, output.answers), strOf(pi_output, "answers_text").?, 0);
        try testing.expectEqualStrings(strOf(pi_output, "stop_reason").?, output.stop_reason.text());
        try testing.expectEqual(strOf(pi_output, "error_message") != null, output.error_message != null);
        if (output.error_message) |message| try testing.expectEqualStrings(strOf(pi_output, "error_message").?, message);

        // The usage counters. pi sets them before it parses the answers, so a
        // billed failure keeps them; the fixture's refusal case has no usage
        // because the stub answered none.
        const pi_usage = pi_output.get("usage") orelse Value{ .null = {} };
        if (pi_usage != .null) {
            try testing.expect(output.usage != null);
            try testing.expectEqual(@as(u64, @intCast(intOf(pi_usage.object, "input").?)), output.usage.?.input);
            try testing.expectEqual(@as(u64, @intCast(intOf(pi_usage.object, "output").?)), output.usage.?.output);
        } else {
            try testing.expect(output.usage == null);
        }
    }
    try testing.expectEqual(@as(usize, 3), seen);
}

// ── The llama.cpp classifier ──────────────────────────────────────────

fn llamaCases(a: Allocator) ![]Value {
    var list: std.ArrayList(Value) = .empty;
    for (try cases(a)) |case| {
        if (std.mem.eql(u8, strOf(case.object, "adapter").?, "llama")) try list.append(a, case);
    }
    return list.toOwnedSlice(a);
}

/// The reply to the `/tokenize` of `content`, or null when pi asked it none.
fn tokenizeReply(a: Allocator, pairs: []const Pair, content: []const u8) !?Value {
    for (pairs) |pair| {
        const request = try parse(a, pair.body);
        const asked = request.object.get("content") orelse continue;
        if (asked != .string) continue;
        if (std.mem.eql(u8, asked.string, content)) return pair.reply;
    }
    return null;
}

/// The reply to the `/apply-template` whose user message is `content`, or null.
fn templateReply(a: Allocator, pairs: []const Pair, content: []const u8) !?Value {
    for (pairs) |pair| {
        const body = try parse(a, pair.body);
        const messages = body.object.get("messages") orelse continue;
        if (messages != .array or messages.array.items.len != 2) continue;
        const asked = messages.array.items[1].object.get("content") orelse continue;
        if (asked != .string) continue;
        if (std.mem.eql(u8, asked.string, content)) return pair.reply;
    }
    return null;
}

fn sortedCopy(a: Allocator, items: []const []const u8) ![][]const u8 {
    const copy = try a.dupe([]const u8, items);
    std.mem.sort([]const u8, copy, {}, struct {
        fn lessThan(_: void, left: []const u8, right: []const u8) bool {
            return std.mem.order(u8, left, right) == .lt;
        }
    }.lessThan);
    return copy;
}

/// Every recorded body of one route, against the bodies pz builds.
fn expectSameBodies(a: Allocator, recorded: []const Pair, suffix: []const u8, built: []const []const u8) !void {
    var pi: std.ArrayList([]const u8) = .empty;
    for (recorded) |pair| {
        if (!std.mem.endsWith(u8, pair.url, suffix)) continue;
        try pi.append(a, pair.body);
    }
    try testing.expectEqual(pi.items.len, built.len);
    const left = try sortedCopy(a, pi.items);
    const right = try sortedCopy(a, built);
    for (left, right) |one, other| try testing.expectEqualStrings(one, other);
}

test "PI140-P30-new-apis: the llama.cpp classifier sends pi's tokenize, template and completion bodies" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const llama_cases = try llamaCases(a);
    try testing.expectEqual(@as(usize, 2), llama_cases.len);
    for (llama_cases) |case| {
        const o = case.object;
        const model = modelId(o.get("model").?);
        const context = try contextOf(a, o.get("context").?);
        const recorded = try pairsWith(a, o, "");

        var tokenize_bodies: std.ArrayList([]const u8) = .empty;
        var template_bodies: std.ArrayList([]const u8) = .empty;
        var completion_bodies: std.ArrayList([]const u8) = .empty;

        for (context.questions) |named| {
            const rendered = try classifier.renderQuestion(a, context, named.id);

            // `/tokenize`: each label is resolved on its own, and pi tokenizes
            // the bare newline again in front of every one of them.
            for (rendered.labels) |label| {
                const content = try std.mem.concat(a, u8, &.{ "\n", label });
                try tokenize_bodies.append(a, try classifier.tokenizeBody(a, model, "\n"));
                try tokenize_bodies.append(a, try classifier.tokenizeBody(a, model, content));
            }

            // `/apply-template`: the rendered question through the model's own
            // chat template.
            try template_bodies.append(a, try classifier.applyTemplateBody(a, model, rendered.content));

            // `/completion`: the templated prompt at pi's first readout depth.
            const template = try templateReply(a, recorded, rendered.content) orelse return error.NoTemplateReply;
            const prompt = try classifier.renderPrompt(a, template);
            const depth = classifier.depths(rendered.labels.len)[0];
            try completion_bodies.append(a, try classifier.completionBody(a, model, prompt, depth));
        }

        // Every recorded body of a route, byte for byte, as a set: pi issues the
        // tokenize and template requests concurrently, so their order is not a
        // contract.
        try expectSameBodies(a, recorded, "/tokenize", tokenize_bodies.items);
        try expectSameBodies(a, recorded, "/apply-template", template_bodies.items);
        try expectSameBodies(a, recorded, "/completion", completion_bodies.items);
    }
}

test "PI140-P30-new-apis: the llama.cpp classifier decodes label probabilities into pi's answers" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const llama_cases = try llamaCases(a);
    try testing.expectEqual(@as(usize, 2), llama_cases.len);
    for (llama_cases) |case| {
        const o = case.object;
        const context = try contextOf(a, o.get("context").?);
        const tokenize = try pairsWith(a, o, "/tokenize");
        const completions = try pairsWith(a, o, "/completion");
        try testing.expectEqual(context.questions.len, completions.len);

        const requested = o.get("options").?.object.get("temperature") orelse Value{ .null = {} };
        const temperature = try classifier.resolveTemperature(classifier.number(requested));

        const answers = try a.alloc(classifier.NamedAnswer, context.questions.len);
        for (context.questions, 0..) |named, index| {
            const rendered = try classifier.renderQuestion(a, context, named.id);

            // The label token ids: the id the model emits for a label after a
            // newline, which is the rule `resolveLabelToken` encodes.
            const newline = (try tokenizeReply(a, tokenize, "\n")) orelse return error.NoNewlineTokens;
            const newline_ids = try classifier.tokenIds(a, newline);
            const tokens = try a.alloc(i64, rendered.labels.len);
            for (rendered.labels, 0..) |label, i| {
                const content = try std.mem.concat(a, u8, &.{ "\n", label });
                const with_label = (try tokenizeReply(a, tokenize, content)) orelse return error.NoLabelTokens;
                tokens[i] = classifier.resolveLabelToken(newline_ids, try classifier.tokenIds(a, with_label), &.{}) orelse
                    return error.LabelNotSingleToken;
            }

            // The pre-sampling log-probabilities of those ids, the softmax over
            // them, and the answer pi derives from it.
            const logprobs = try classifier.nextTokenLogprobs(a, completions[index].reply, tokens);
            const values = try a.alloc(f64, logprobs.len);
            for (logprobs, 0..) |logprob, i| values[i] = logprob orelse return error.MissingLabel;
            const probabilities = try classifier.labelProbabilities(a, values, temperature);
            answers[index] = .{ .id = named.id, .answer = try classifier.answerFromProbabilities(a, named.question, rendered.keys, probabilities) };
        }

        const pi_output = o.get("output").?.object;
        // V8's and Zig's `exp` may differ in the last bit, so the softmax
        // numbers are compared with a tolerance, the strings exactly.
        try expectAnswersText(try classifier.answersText(a, answers), strOf(pi_output, "answers_text").?, 1e-12);
        try testing.expectEqualStrings(strOf(pi_output, "stop_reason").?, "stop");
    }
}

// ── The System One adapters ───────────────────────────────────────────

fn transportOf(adapter: []const u8) ?system_one.Transport {
    if (std.mem.eql(u8, adapter, "typesafe")) return .typesafe;
    if (std.mem.eql(u8, adapter, "cloudflare")) return .cloudflare;
    return null;
}

test "PI140-P30-new-apis: the system-one adapters send pi's body to systemone and run" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var seen: usize = 0;
    for (try cases(a)) |case| {
        const o = case.object;
        const transport = transportOf(strOf(o, "adapter").?) orelse continue;
        seen += 1;
        const spec = systemOneSpec(o.get("model").?);
        const context = try contextOf(a, o.get("context").?);
        const recorded = try onlyPair(a, o);

        // The endpoint is `systemone` beside TypeSafe and `run` beside Workers AI.
        try testing.expectEqualStrings(recorded.url, try system_one.endpoint(a, transport, spec.base_url));

        // The body: `{ model, state, questions }` and its images for TypeSafe,
        // `{ model, input: { ... } }` for Cloudflare.
        const body = try system_one.writeBody(a, transport, spec, context);
        try testing.expectEqualStrings(recorded.body, body);

        // The image opt-in header belongs to the request only where pi sets it:
        // TypeSafe's `assets` route, and only when the request adds images.
        const resolved = system_one.resolve(transport, spec);
        const has_assets = std.mem.indexOf(u8, recorded.body, "\"assets\":") != null;
        try testing.expectEqual(has_assets, system_one.sendsImageOptInHeader(transport, spec) and context.images.len != 0);
        if (resolved.image_input == .assets and transport == .typesafe) try testing.expect(resolved.send_image_opt_in_header);
    }
    try testing.expectEqual(@as(usize, 5), seen);
}

test "PI140-P30-new-apis: the system-one adapters decode both cloudflare envelopes" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var seen: usize = 0;
    for (try cases(a)) |case| {
        const o = case.object;
        const transport = transportOf(strOf(o, "adapter").?) orelse continue;
        seen += 1;
        const context = try contextOf(a, o.get("context").?);
        const recorded = try onlyPair(a, o);
        const output = try system_one.decode(a, transport, context, recorded.reply, .{});
        const pi_output = o.get("output").?.object;

        // The public answers: `noul` comes back as a bool, and the choice and
        // score shapes are pi's.
        try expectAnswersText(try classifier.answersText(a, output.answers), strOf(pi_output, "answers_text").?, 0);
        try testing.expectEqualStrings(strOf(pi_output, "stop_reason").?, output.stop_reason.text());
        try testing.expectEqual(strOf(pi_output, "error_message") != null, output.error_message != null);
        if (output.error_message) |message| try testing.expectEqualStrings(strOf(pi_output, "error_message").?, message);

        if (pi_output.get("usage")) |usage| {
            if (usage != .null) {
                try testing.expect(output.usage != null);
                try testing.expectEqual(@as(u64, @intCast(intOf(usage.object, "input").?)), output.usage.?.input);
                try testing.expectEqual(@as(u64, @intCast(intOf(usage.object, "output").?)), output.usage.?.output);
            } else try testing.expect(output.usage == null);
        } else try testing.expect(output.usage == null);
    }
    try testing.expectEqual(@as(usize, 5), seen);
}

// ── Registration ─────────────────────────────────────────────────────

test "PI140-P30-new-apis: the four classifier dialects are registered writers the chat gate refuses" {
    defer models_json.refused_dialect = null;

    // The registry names the module that writes each dialect and the
    // provider layer exports that module. The dialect is a classifier one:
    // pi streams no chat reply for it, so the chat gate refuses it with pi's
    // line even though its writer landed, and the writer is reached through
    // the classifier entry point this file exercises below.
    const rows = [_]struct { id: []const u8, module: []const u8 }{
        .{ .id = "openai-decisions", .module = "decisions" },
        .{ .id = "llama-cpp-classify", .module = "classifier" },
        .{ .id = "typesafe-system-one", .module = "system_one" },
        .{ .id = "cloudflare-workers-ai-system-one", .module = "system_one" },
    };
    for (rows) |row| {
        const api = models_json.dialectForId(row.id) orelse return error.UnknownDialect;
        try testing.expect(api.hasPiWriter());
        try testing.expect(!api.streamsPiChat());
        try testing.expectError(error.PiDialectNotPorted, api.requirePi());
        try testing.expectEqualStrings(row.id, models_json.lastRefusedDialect().?);
        const refusal = try models_json.piRefusalMessage(testing.allocator, row.id);
        defer testing.allocator.free(refusal);
        var expected: [128]u8 = undefined;
        try testing.expectEqualStrings(
            try std.fmt.bufPrint(&expected, "No API provider registered for api: {s}", .{row.id}),
            refusal,
        );
        for (models_json.dialects) |dialect| {
            if (dialect.api != api) continue;
            try testing.expectEqualStrings(row.id, dialect.id);
            try testing.expectEqualStrings(row.module, dialect.writer.?);
            try testing.expectEqual(models_json.Dialect.Kind.classifier, dialect.kind);
        }
    }
    inline for (rows) |row| {
        try testing.expect(@hasDecl(providers, row.module));
    }

    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    // Every writer serves the dialect id its row names, and pi's llama.cpp server
    // root drops the OpenAI-compatible `/v1` suffix its models are configured with.
    try testing.expectEqualStrings(decisions.dialect_id, models_json.Api.openai_decisions.dialectId());
    try testing.expectEqualStrings(classifier.dialect_id, models_json.Api.llama_cpp_classify.dialectId());
    try testing.expectEqualStrings(system_one.typesafe_dialect, models_json.Api.system_one.dialectId());
    try testing.expectEqualStrings(system_one.cloudflare_dialect, models_json.Api.cloudflare_system_one.dialectId());
    try testing.expectEqualStrings("http://127.0.0.1:8080", try classifier.serverRoot(a, "http://127.0.0.1:8080/v1/"));
    try testing.expectEqualStrings("http://gpu.local:9000", try classifier.serverRoot(a, "http://gpu.local:9000"));
    try testing.expectEqualStrings("OpenAI Decisions", decisions.label);
    try testing.expectEqualStrings("llama.cpp", classifier.label);

    // A question pi cannot label is refused, and the refusal counts the options
    // the way pi's text does.
    const no_options = classifier.Question{ .choice = .{ .instructions = "?", .criteria = &.{} } };
    try testing.expectError(error.QuestionNotLabelable, classifier.questionLabels(a, no_options));
    try testing.expectEqualStrings("A choice question needs 2 to 62 options, got 0", try classifier.questionErrorMessage(a, no_options));

    // The two decodable transports, and the image mode each detects.
    try testing.expectEqual(system_one.ImageInput.assets, system_one.resolve(.typesafe, .{ .id = "jev", .provider = "typesafe" }).image_input);
    try testing.expectEqual(system_one.ImageInput.state_image_urls, system_one.resolve(.typesafe, .{ .id = "jev", .provider = "openrouter" }).image_input);
    try testing.expectEqual(system_one.ImageInput.images, system_one.resolve(.cloudflare, .{ .id = "@cf/cloudflare/clef" }).image_input);
    try testing.expectEqual(system_one.ImageInput.assets, system_one.resolve(.cloudflare, .{ .id = "typesafe/jev" }).image_input);
    try testing.expectEqualStrings("TypeSafe-Danger-Zone-Images", system_one.image_opt_in_header);
    try testing.expectEqualStrings("true", system_one.image_opt_in_value);

    // pi refuses an image a route cannot take, in-band and before any request is
    // built.
    const webp = [_]classifier.Image{.{ .mime_type = "image/webp", .data = "AA" }};
    const typesafe_assets = system_one.Spec{ .id = "jev", .provider = "typesafe", .image_input = true };
    const webp_context = classifier.Context{ .state = .null, .questions = &.{}, .images = &webp };
    try testing.expectEqualStrings(
        "System One API accepts PNG and JPEG images for jev, got image/webp",
        (try system_one.imageRefusal(a, .typesafe, typesafe_assets, webp_context)).?,
    );
    try testing.expectError(error.BadImage, system_one.writeBody(a, .typesafe, typesafe_assets, webp_context));
    var blind = typesafe_assets;
    blind.image_input = false;
    try testing.expectEqualStrings(
        "System One API does not support image input for jev",
        (try system_one.imageRefusal(a, .typesafe, blind, webp_context)).?,
    );

    // The Decisions endpoint takes at most 128 images per request.
    var many: [129]classifier.Image = undefined;
    for (&many) |*image| image.* = .{ .mime_type = "image/png", .data = "AA" };
    const many_context = classifier.Context{ .state = .null, .questions = &.{}, .images = &many };
    try testing.expectError(error.TooManyImages, decisions.writeBody(a, .{ .id = "m" }, many_context));
}
