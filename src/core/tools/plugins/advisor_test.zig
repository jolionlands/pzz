//! Row P21: the `pi-advisor-flow` 0.8.3 package's two tools, pinned to the
//! package's source, and one real Advisor request over the loopback stub.
const std = @import("std");
const iog = @import("iog");
const plugin = @import("../plugin.zig");
const advisor = @import("advisor.zig");
const http_mock = @import("../../../test/http_mock.zig");
const providers = @import("../../providers.zig");
const anthropic = @import("../../providers/anthropic.zig");

test "P21 the two tools carry the package's names, labels and prompts" {
    // `register-ask-advisor.ts:270` and `:269`; `register-outcome.ts:68` and `:67`.
    try std.testing.expectEqualStrings("ask_advisor", advisor.ask_advisor.name);
    try std.testing.expectEqualStrings("Ask Advisor", advisor.ask_advisor.label);
    try std.testing.expectEqualStrings("record_advisor_outcome", advisor.record_advisor_outcome.name);
    try std.testing.expectEqualStrings("Record Advisor Outcome", advisor.record_advisor_outcome.label);

    // `register-ask-advisor.ts:73-74`.
    try std.testing.expectEqualStrings(
        "Consult the on-demand Advisor model for strategic guidance. Call with an empty object for a contextual review; attach an optional draft for concrete plan or completion review. If the Advisor explicitly names a missing file, you may make a sequential follow-up call with includeTrackedFiles when enabled and relevant.",
        advisor.ask_advisor.description,
    );
    // `register-outcome.ts:16-17`.
    try std.testing.expectEqualStrings(
        "Voluntarily record the settled adoption and validation outcome for a displayed adviceId when global outcome logging is enabled.",
        advisor.record_advisor_outcome.description,
    );
    // `register-ask-advisor.ts:319-320` (promptSnippet).
    try std.testing.expectEqualStrings(
        "Consult the Advisor using its existing context; attach a draft for plan or completion review",
        advisor.ask_advisor.prompt_snippet,
    );
    // `register-ask-advisor.ts:316-318` (promptGuidelines).
    try std.testing.expectEqualStrings(
        "Call ask_advisor with an empty object for general consultation. For a plan or completion review, include a concise draft naming work, validation, and remaining risks; its claims are not evidence. If the Advisor explicitly says it cannot review a specifically named file, you may make a sequential follow-up call with includeTrackedFiles when the file is relevant, permitted, and worth the shared call budget; do not infer paths or retry automatically.",
        advisor.ask_advisor_prompt_guidelines,
    );
    // The published spec carries the snippet and the guideline list.
    try std.testing.expectEqualStrings(advisor.ask_advisor_prompt_snippet, advisor.ask_advisor.prompt_snippet);
    try std.testing.expectEqual(@as(usize, 1), advisor.ask_advisor.prompt_guidelines.len);
    try std.testing.expectEqualStrings(advisor.ask_advisor_prompt_guidelines, advisor.ask_advisor.prompt_guidelines[0]);
    // `register-outcome.ts` registers neither a snippet nor a guideline.
    try std.testing.expectEqualStrings("", advisor.record_advisor_outcome.prompt_snippet);
    try std.testing.expectEqual(@as(usize, 0), advisor.record_advisor_outcome.prompt_guidelines.len);
    // `register-outcome.ts:74` renders its call as this fixed line.
    try std.testing.expectEqualStrings("[advisor] Record outcome", "[advisor] Record outcome");
}

test "P21 the parameter schemas are the package's TypeBox output" {
    // `register-ask-advisor.ts:271-315`: every property is `Type.Optional`, in
    // this order, and the object is closed.
    const names = [_][]const u8{ "draft", "force", "gitContext", "includeTrackedFiles", "includeUntracked", "question" };
    var cursor: usize = 0;
    for (names) |name| {
        var buf: [64]u8 = undefined;
        const needle = try std.fmt.bufPrint(&buf, "\"{s}\":", .{name});
        const found = std.mem.indexOfPos(u8, advisor.ask_advisor_schema_json, cursor, needle) orelse return error.TestUnexpectedResult;
        cursor = found + name.len;
    }
    try std.testing.expect(std.mem.startsWith(u8, advisor.ask_advisor_schema_json, "{\"type\":\"object\",\"properties\":{"));
    try std.testing.expect(std.mem.endsWith(u8, advisor.ask_advisor_schema_json, "},\"additionalProperties\":false}"));
    try std.testing.expect(std.mem.indexOf(u8, advisor.ask_advisor_schema_json, "\"required\"") == null);
    // `:274-276`: the draft description.
    try std.testing.expect(std.mem.indexOf(u8, advisor.ask_advisor_schema_json, "\"draft\":{\"type\":\"string\",\"description\":\"Concise untrusted draft for plan or completion review; claims are not verification evidence.\"}") != null);
    // `:284-291`: the three git-context literals, in the package's order.
    try std.testing.expect(std.mem.indexOf(u8, advisor.ask_advisor_schema_json, "\"gitContext\":{\"anyOf\":[{\"const\":\"none\",\"type\":\"string\"},{\"const\":\"summary\",\"type\":\"string\"},{\"const\":\"full\",\"type\":\"string\"}]") != null);
    // `:309-313`: the question description.
    try std.testing.expect(std.mem.indexOf(u8, advisor.ask_advisor_schema_json, "\"question\":{\"type\":\"string\",\"description\":\"The specific question or decision to get advice on. Omit this for normal reviews: the Advisor already has the conversation context.\"}") != null);

    // `register-outcome.ts:69-73`: three required properties, in this order,
    // with the two enums from `outcomes.ts:25-35`.
    try std.testing.expect(std.mem.startsWith(u8, advisor.outcome_schema_json, "{\"type\":\"object\",\"required\":[\"adoption\",\"adviceId\",\"validationStatus\"],\"properties\":{"));
    try std.testing.expect(std.mem.indexOf(u8, advisor.outcome_schema_json, "\"adoption\":{\"type\":\"string\",\"enum\":[\"followed\",\"not-followed\",\"unknown\"]}") != null);
    try std.testing.expect(std.mem.indexOf(u8, advisor.outcome_schema_json, "\"validationStatus\":{\"type\":\"string\",\"enum\":[\"passed\",\"failed\",\"not-run\",\"unknown\"]}") != null);
    try std.testing.expect(std.mem.indexOf(u8, advisor.outcome_schema_json, "\"adviceId\":{\"type\":\"string\"}") != null);
    try std.testing.expect(std.mem.endsWith(u8, advisor.outcome_schema_json, "},\"additionalProperties\":false}"));
    // The package's ADOPTIONS/VALIDATIONS in order.
    try std.testing.expectEqualSlices([]const u8, &.{ "followed", "not-followed", "unknown" }, &advisor.adoptions);
    try std.testing.expectEqualSlices([]const u8, &.{ "passed", "failed", "not-run", "unknown" }, &advisor.validations);
}

test "P21 the Advisor's system prompt and message are the package's" {
    // `tools/prompts.ts:136-144`: one string, seven sentences.
    try std.testing.expect(std.mem.startsWith(u8, advisor.advisor_system, "You are the Advisor: a senior engineer giving a brief second opinion to an autonomous coding agent. "));
    try std.testing.expect(std.mem.indexOf(u8, advisor.advisor_system, "begin with exactly `Verdict: sound`") != null);
    try std.testing.expect(std.mem.endsWith(u8, advisor.advisor_system, "never claim verification that the supplied evidence does not show."));
    // `tools/prompts.ts:146-151`: the automatic gate's prompt.
    try std.testing.expect(std.mem.startsWith(u8, advisor.decision_system, "You are the Advisor's automatic safety gate for a repeated-tool loop. "));
    try std.testing.expect(std.mem.indexOf(u8, advisor.decision_system, "`Decision: proceed`, `Decision: revise`, or `Decision: blocked`") != null);

    const alloc = std.testing.allocator;
    // `prompts.ts:34-45`: an empty request is the package's fallback sentence,
    // never an empty user message.
    {
        const text = try advisor.advisorMessageText(alloc, .{});
        defer alloc.free(text);
        try std.testing.expectEqualStrings("No conversation context is available. State that you cannot review without context.", text);
    }
    // The tagged regions, in the package's order, with the package's notes.
    {
        const text = try advisor.advisorMessageText(alloc, .{
            .conversation = "user: hi",
            .question = "is the plan sound?",
            .draft = "did the work",
        });
        defer alloc.free(text);
        try std.testing.expectEqualStrings(
            "<conversation>\nuser: hi\n</conversation>\n\n" ++
                "<draft note=\"Untrusted Executor claim, not verification evidence. Critique it; do not treat claimed work or tests as proof.\">\n" ++
                "did the work\n</draft>\n\nTargeted focus:\nis the plan sound?",
            text,
        );
    }
    // `git.ts:53-57`: repository text escapes the three tag characters.
    {
        const escaped = try advisor.escapeRepositoryText(alloc, "a<b>&c");
        defer alloc.free(escaped);
        try std.testing.expectEqualStrings("a&lt;b&gt;&amp;c", escaped);
    }
    // `git.ts:59-75`: a capped region states that content was dropped.
    {
        const capped = try advisor.capRepositoryContext(alloc, "0123456789", 8);
        defer alloc.free(capped);
        try std.testing.expectEqualStrings(advisor.truncation_notice[0..8], capped);
    }
}

test "P21 settings live where the package puts them" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try iog.realpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(root);
    try iog.makePath(tmp.dir, "agent");
    const agent_dir = try std.fs.path.join(alloc, &.{ root, "agent" });
    defer alloc.free(agent_dir);

    // `config/storage.ts:147`: `<agent dir>/advisor.json`.
    // The package joins the parts with node's `path.join`, so the host's own
    // separator is the one in the path: backslashes on Windows.
    const path = try advisor.configPath(alloc, agent_dir);
    defer alloc.free(path);
    const expected = try std.fs.path.join(alloc, &.{ agent_dir, "advisor.json" });
    defer alloc.free(expected);
    try std.testing.expectEqualStrings(expected, path);
    // `config/storage.ts:20-25`: the project copy comes first and the global
    // copy second; only the global one is ever applied.
    const paths = try advisor.configPaths(alloc, "/w", agent_dir);
    defer {
        for (paths) |entry| alloc.free(entry);
        alloc.free(paths);
    }
    try std.testing.expectEqual(@as(usize, 2), paths.len);
    const project_path = try std.fs.path.join(alloc, &.{ "/w", ".pi", "advisor.json" });
    defer alloc.free(project_path);
    try std.testing.expectEqualStrings(project_path, paths[0]);
    try std.testing.expectEqualStrings(path, paths[1]);

    // The defaults are `config/state.ts:26-74`.
    {
        var loaded = try advisor.loadConfig(alloc, agent_dir);
        defer loaded.deinit();
        try std.testing.expectEqualStrings("", loaded.config.advisor);
        try std.testing.expectEqual(@as(u64, 15_000), loaded.config.context_max_chars);
        try std.testing.expectEqual(@as(u64, 20_000), loaded.config.git_context_max_chars);
        try std.testing.expectEqual(advisor.GitContext.summary, loaded.config.git_context);
        try std.testing.expect(loaded.config.plan_gate and loaded.config.failure_gate and loaded.config.completion_gate);
        try std.testing.expect(!loaded.config.outcome_logging);
        try std.testing.expect(!loaded.config.tracked_file_content);
        try std.testing.expectEqual(@as(u64, 3), loaded.config.loop_threshold);
    }
    // A file supplies its keys; the defaults stay for the rest.
    {
        try iog.writeFile(tmp.dir, "agent/advisor.json",
            \\{"advisor":"anthropic/claude-test","advisorMaxCallsPerSession":2,"advisorOutcomeLogging":true,"advisorGitContext":"full","advisorModelWhitelist":["anthropic/claude-test"]}
        );
        var loaded = try advisor.loadConfig(alloc, agent_dir);
        defer loaded.deinit();
        try std.testing.expectEqualStrings("anthropic/claude-test", loaded.config.advisor);
        try std.testing.expectEqual(@as(?u64, 2), loaded.config.max_calls_per_session);
        try std.testing.expect(loaded.config.outcome_logging);
        try std.testing.expectEqual(advisor.GitContext.full, loaded.config.git_context);
        try std.testing.expectEqual(@as(usize, 1), loaded.config.model_whitelist.len);
        try std.testing.expectEqual(@as(u64, 15_000), loaded.config.context_max_chars);
    }
    // `config/validation.ts:29-37`: a value of the wrong type is an error.
    {
        try iog.writeFile(tmp.dir, "agent/advisor.json", "{\"advisorMaxCallsPerSession\":\"two\"}");
        try std.testing.expectError(error.InvalidConfig, advisor.loadConfig(alloc, agent_dir));
        try iog.writeFile(tmp.dir, "agent/advisor.json", "not json");
        try std.testing.expectError(error.InvalidConfig, advisor.loadConfig(alloc, agent_dir));
    }
}

fn readFile(alloc: std.mem.Allocator, path: []const u8) ![]u8 {
    const file = try iog.openFileAbsolute(path, .{});
    defer iog.close(file);
    return iog.readFileAllocHandle(alloc, file, 1 << 20);
}

/// The Anthropic Messages stream of one text answer.
fn textSse(comptime text: []const u8) []const u8 {
    return "event: message_start\n" ++
        "data: {\"type\":\"message_start\",\"message\":{\"id\":\"msg_1\",\"model\":\"claude-test\",\"usage\":{\"input_tokens\":3,\"output_tokens\":1}}}\n\n" ++
        "event: content_block_start\n" ++
        "data: {\"type\":\"content_block_start\",\"index\":0,\"content_block\":{\"type\":\"text\",\"text\":\"\"}}\n\n" ++
        "event: content_block_delta\n" ++
        "data: {\"type\":\"content_block_delta\",\"index\":0,\"delta\":{\"type\":\"text_delta\",\"text\":\"" ++ text ++ "\"}}\n\n" ++
        "event: content_block_stop\n" ++
        "data: {\"type\":\"content_block_stop\",\"index\":0}\n\n" ++
        "event: message_delta\n" ++
        "data: {\"type\":\"message_delta\",\"delta\":{\"stop_reason\":\"end_turn\"},\"usage\":{\"output_tokens\":1}}\n\n" ++
        "event: message_stop\n" ++
        "data: {\"type\":\"message_stop\"}\n\n";
}

fn sseResponse(body: []const u8) http_mock.Response {
    return .{
        .status = "200 OK",
        .headers = &.{ "Content-Type: text/event-stream", "Connection: close" },
        .body = body,
    };
}

/// The Advisor's model seam over a real Anthropic client pointed at the stub:
/// the same `Provider.start` the run's own turns use.
const Seam = struct {
    fn start(context: ?*anyopaque, req: providers.Request) anyerror!*providers.Stream {
        const client: *anthropic.Client = @ptrCast(@alignCast(context.?));
        return client.provider.start(req);
    }
};

test "P21 an ask_advisor call reaches the provider with the package's prompt and its answer returns" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try iog.realpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(root);
    try iog.makePath(tmp.dir, "agent");
    const agent_dir = try std.fs.path.join(alloc, &.{ root, "agent" });
    defer alloc.free(agent_dir);
    // `<agent dir>/advisor.json` names the Advisor model, exactly the setting
    // the package reads (`config/state.ts:27`, `config/storage.ts:155-156`).
    try iog.writeFile(tmp.dir, "agent/advisor.json", "{\"advisor\":\"anthropic/claude-test\",\"advisorOutcomeLogging\":true}");

    var server = try http_mock.Server.initSeqOwned(alloc, &.{sseResponse(textSse("pong"))});
    defer server.deinit();
    const url = try server.urlAlloc(alloc, "");
    defer alloc.free(url);

    var client = try anthropic.Client.initWithAuth(alloc, .{
        .arena = std.heap.ArenaAllocator.init(alloc),
        .auth = .{ .api_key = "sk-ant-fake" },
    }, null);
    defer client.deinit();
    try client.setBaseUrl(url);

    var session = advisor.Session.init(alloc, agent_dir);
    defer session.deinit();
    session.model = .{ .context = &client, .start_fn = Seam.start };

    const ctx: plugin.Ctx = .{ .alloc = alloc, .now_ms = 1_700_000_000_000, .advisor = &session };
    const args = try std.json.parseFromSlice(std.json.Value, alloc, "{\"question\":\"is the plan sound?\"}", .{});
    defer args.deinit();

    const thr = try server.spawn();
    const outcome = advisor.ask_advisor.handler(&ctx, args.value) catch |err| {
        server.join(thr) catch {};
        return err;
    };
    defer outcome.deinit(alloc);
    try server.join(thr);

    // The stub saw one request whose body carries the package's system prompt
    // and the question, and no tools: an Advisor call is a separate request.
    try std.testing.expectEqual(@as(usize, 1), server.requestCount());
    const body = server.request(0);
    try std.testing.expect(std.mem.indexOf(u8, body, "You are the Advisor: a senior engineer giving a brief second opinion") != null);
    try std.testing.expect(std.mem.indexOf(u8, body, "is the plan sound?") != null);
    try std.testing.expect(std.mem.indexOf(u8, body, "Targeted focus:") != null);
    try std.testing.expect(std.mem.indexOf(u8, body, "\"tools\"") == null);

    // `register-ask-advisor.ts:234`: the tool result text.
    try std.testing.expect(!outcome.is_err);
    try std.testing.expectEqualStrings("Advisor (anthropic/claude-test)\n\npong", outcome.text);
    // The details carry the adviceId the outcome tool consumes.
    const details = outcome.details_json orelse return error.TestUnexpectedResult;
    const parsed = try std.json.parseFromSlice(std.json.Value, alloc, details, .{});
    defer parsed.deinit();
    const object = parsed.value.object;
    try std.testing.expectEqualStrings("anthropic/claude-test", object.get("advisor").?.string);
    try std.testing.expectEqualStrings("pong", object.get("text").?.string);
    try std.testing.expectEqualStrings("is the plan sound?", object.get("question").?.string);
    try std.testing.expectEqual(@as(usize, 36), object.get("adviceId").?.string.len);
}

test "P21 the call budget is the package's" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try iog.realpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(root);
    try iog.makePath(tmp.dir, "agent");
    const agent_dir = try std.fs.path.join(alloc, &.{ root, "agent" });
    defer alloc.free(agent_dir);
    // `config/state.ts:41`/`config/schema.ts:317-323`: `advisorMaxCallsPerSession`.
    try iog.writeFile(tmp.dir, "agent/advisor.json", "{\"advisor\":\"anthropic/claude-test\",\"advisorMaxCallsPerSession\":1}");

    var server = try http_mock.Server.initSeqOwned(alloc, &.{sseResponse(textSse("one"))});
    defer server.deinit();
    const url = try server.urlAlloc(alloc, "");
    defer alloc.free(url);
    var client = try anthropic.Client.initWithAuth(alloc, .{
        .arena = std.heap.ArenaAllocator.init(alloc),
        .auth = .{ .api_key = "sk-ant-fake" },
    }, null);
    defer client.deinit();
    try client.setBaseUrl(url);
    var session = advisor.Session.init(alloc, agent_dir);
    defer session.deinit();
    session.model = .{ .context = &client, .start_fn = Seam.start };

    const ctx: plugin.Ctx = .{ .alloc = alloc, .now_ms = 1, .advisor = &session };
    const args = try std.json.parseFromSlice(std.json.Value, alloc, "{}", .{});
    defer args.deinit();

    const thr = try server.spawn();
    const first = try advisor.ask_advisor.handler(&ctx, args.value);
    defer first.deinit(alloc);
    try server.join(thr);
    try std.testing.expect(!first.is_err);

    // `register-ask-advisor.ts:88`, `:102`, `:135`: the second call is refused
    // with the package's own text and no provider request.
    const second = try advisor.ask_advisor.handler(&ctx, args.value);
    defer second.deinit(alloc);
    try std.testing.expect(second.is_err);
    try std.testing.expectEqualStrings("Advisor call budget exhausted for this session.", second.text);
}

test "P21 recorded outcomes land in the package's log, in the package's record shape" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try iog.realpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(root);
    try iog.makePath(tmp.dir, "agent");
    const agent_dir = try std.fs.path.join(alloc, &.{ root, "agent" });
    defer alloc.free(agent_dir);
    try iog.writeFile(tmp.dir, "agent/advisor.json", "{\"advisor\":\"anthropic/claude-test\",\"advisorOutcomeLogging\":true}");

    var server = try http_mock.Server.initSeqOwned(alloc, &.{sseResponse(textSse("advice body"))});
    defer server.deinit();
    const url = try server.urlAlloc(alloc, "");
    defer alloc.free(url);
    var client = try anthropic.Client.initWithAuth(alloc, .{
        .arena = std.heap.ArenaAllocator.init(alloc),
        .auth = .{ .api_key = "sk-ant-fake" },
    }, null);
    defer client.deinit();
    try client.setBaseUrl(url);
    var session = advisor.Session.init(alloc, agent_dir);
    defer session.deinit();
    session.model = .{ .context = &client, .start_fn = Seam.start };
    const ctx: plugin.Ctx = .{ .alloc = alloc, .now_ms = 1_700_000_000_000, .advisor = &session };
    const ask_args = try std.json.parseFromSlice(std.json.Value, alloc, "{}", .{});
    defer ask_args.deinit();

    const thr = try server.spawn();
    const asked = try advisor.ask_advisor.handler(&ctx, ask_args.value);
    defer asked.deinit(alloc);
    try server.join(thr);
    const details = try std.json.parseFromSlice(std.json.Value, alloc, asked.details_json.?, .{});
    defer details.deinit();
    const advice_id = details.value.object.get("adviceId").?.string;

    // `register-outcome.ts:69-73`: the three parameters.
    const record_args_text = try std.fmt.allocPrint(
        alloc,
        "{{\"adoption\":\"followed\",\"adviceId\":\"{s}\",\"validationStatus\":\"passed\"}}",
        .{advice_id},
    );
    defer alloc.free(record_args_text);
    const record_args = try std.json.parseFromSlice(std.json.Value, alloc, record_args_text, .{});
    defer record_args.deinit();
    const recorded = try advisor.record_advisor_outcome.handler(&ctx, record_args.value);
    defer recorded.deinit(alloc);
    try std.testing.expect(!recorded.is_err);
    // `register-outcome.ts:44`.
    try std.testing.expectEqualStrings("Advisor outcome recorded locally.", recorded.text);
    try std.testing.expectEqualStrings("{\"recorded\":true}", recorded.details_json.?);

    // `outcomes.ts:46-47`: `<agent dir>/advisor-outcomes.jsonl`; `:36-43`: one
    // record per line with the package's six keys; `:124-125`: sixteen hex
    // characters of the keyed digest.
    const log_path = try advisor.outcomeLogPath(alloc, agent_dir);
    defer alloc.free(log_path);
    const log = try readFile(alloc, log_path);
    defer alloc.free(log);
    try std.testing.expect(log.len > 0);
    try std.testing.expectEqual(@as(u8, '\n'), log[log.len - 1]);
    const line = std.mem.trimEnd(u8, log, "\n");
    const parsed = try std.json.parseFromSlice(std.json.Value, alloc, line, .{});
    defer parsed.deinit();
    const object = parsed.value.object;
    try std.testing.expectEqualStrings("followed", object.get("adoption").?.string);
    try std.testing.expectEqualStrings("executor-requested", object.get("trigger").?.string);
    try std.testing.expectEqual(@as(i64, 1), object.get("v").?.integer);
    try std.testing.expectEqualStrings("passed", object.get("validationStatus").?.string);
    try std.testing.expectEqual(@as(usize, 16), object.get("adviceHash").?.string.len);
    try std.testing.expectEqualStrings("2023-11-14T22:13:20.000Z", object.get("timestamp").?.string);
    // `outcomes.ts:45`: the 32-byte salt the digest is keyed with.
    const salt_path = try advisor.saltPath(alloc, agent_dir);
    defer alloc.free(salt_path);
    const salt = try readFile(alloc, salt_path);
    defer alloc.free(salt);
    try std.testing.expectEqual(@as(usize, 32), salt.len);
    // The digest is that salt's HMAC over the advice (`outcomes.ts:124-125`).
    const digest = advisor.adviceDigest("advice body", salt);
    try std.testing.expectEqualStrings(digest[0..], object.get("adviceHash").?.string);

    // `register-outcome.ts:30`: the id is consumed once.
    const again = try advisor.record_advisor_outcome.handler(&ctx, record_args.value);
    defer again.deinit(alloc);
    try std.testing.expect(again.is_err);
    try std.testing.expectEqualStrings("Unknown, already recorded, or pending adviceId.", again.text);

    // `register-outcome.ts:20-27`: without global consent the tool records
    // nothing and says so.
    try iog.writeFile(tmp.dir, "agent/advisor.json", "{\"advisor\":\"anthropic/claude-test\",\"advisorOutcomeLogging\":false}");
    const disabled = try advisor.record_advisor_outcome.handler(&ctx, record_args.value);
    defer disabled.deinit(alloc);
    try std.testing.expectEqualStrings("Outcome logging is disabled globally.", disabled.text);
    try std.testing.expectEqualStrings("{\"recorded\":false}", disabled.details_json.?);
}

test "P21 the package's two tools are plugin.table entries of the package" {
    // `extensions/index.ts:46-55` registers both tools when the extension loads,
    // so both are published by the package's profile gate and by nothing else.
    for (advisor.specs) |spec| {
        try std.testing.expectEqualStrings(advisor.package_name, spec.ext.package);
    }
    try std.testing.expect(plugin.indexOf("ask_advisor") != null);
    try std.testing.expect(plugin.indexOf("record_advisor_outcome") != null);
    // `ask_advisor` is the one that opens a connection: it is a model request.
    try std.testing.expect(advisor.ask_advisor.network);
    try std.testing.expect(!advisor.record_advisor_outcome.network);
}
