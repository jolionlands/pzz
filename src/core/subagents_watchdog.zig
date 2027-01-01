//! P20: the reviewer child's two tools, `watchdog_diff` and `watchdog_warn`
//! (`src/watchdog/diff-tool.js`, `review.js`). They are internal plugin
//! specs: ordinary autoload skips them, and a reviewer's toolset enables them
//! through `Runtime.setPluginEnabled`. State lives in the app behind
//! `plugin.WatchdogBridge`.
const std = @import("std");
const plugin = @import("tools/plugin.zig");

const Value = std.json.Value;

pub const diff_name = "watchdog_diff";
pub const warn_name = "watchdog_warn";

const diff_schema =
    \\{"type":"object","properties":{"path":{"type":"string","description":"Restrict the diff to one file or directory, relative to the repo root."},"stat":{"type":"boolean","description":"Return per-file change counts instead of the full diff."}},"additionalProperties":false}
;

const warn_schema =
    \\{"type":"object","properties":{"severity":{"type":"string","enum":["concern","blocker"],"description":"concern for actionable risk, blocker for a likely wrong or unsafe outcome"},"importance":{"type":"string","enum":["low","medium","high"],"description":"low or medium for user-only visibility; high when the parent model must receive the finding"},"summary":{"type":"string","description":"One concise sentence naming the issue."},"evidence":{"type":"string","description":"Specific evidence from the turn delta or inspected files."},"recommendedAction":{"type":"string","description":"Specific action the parent should take before accepting or continuing."},"category":{"type":"string","enum":["correctness","missed-constraint","test-gap","unsafe-change","scope-drift","stale-fact","loop-risk","other"]}},"required":["severity","importance","summary","evidence","recommendedAction"],"additionalProperties":false}
;

fn notConfigured(ctx: *const plugin.Ctx, name: []const u8) !plugin.Outcome {
    const text = try std.fmt.allocPrint(ctx.alloc, "{s} is not configured for this run.", .{name});
    return .{ .text = text, .is_err = true };
}

fn str(obj: std.json.ObjectMap, key: []const u8) ?[]const u8 {
    const v = obj.get(key) orelse return null;
    return if (v == .string) v.string else null;
}

fn fail(ctx: *const plugin.Ctx, text: []const u8) !plugin.Outcome {
    return .{ .text = try ctx.alloc.dupe(u8, text), .is_err = true };
}

pub fn executeDiff(ctx: *const plugin.Ctx, args: Value) anyerror!plugin.Outcome {
    const bridge = ctx.watchdog orelse return notConfigured(ctx, diff_name);
    if (args != .object) return fail(ctx, "watchdog_diff arguments must be an object.");
    const stat = if (args.object.get("stat")) |v| (v == .bool and v.bool) else false;
    return bridge.diff_fn(bridge.context, ctx.alloc, str(args.object, "path"), stat);
}

pub fn executeWarn(ctx: *const plugin.Ctx, args: Value) anyerror!plugin.Outcome {
    const bridge = ctx.watchdog orelse return notConfigured(ctx, warn_name);
    if (args != .object) return fail(ctx, "watchdog_warn arguments must be an object.");
    const o = args.object;
    const w: plugin.WatchdogWarn = .{
        .severity = str(o, "severity") orelse return fail(ctx, "watchdog_warn.severity must be a string."),
        .importance = str(o, "importance") orelse return fail(ctx, "watchdog_warn.importance must be a string."),
        .summary = str(o, "summary") orelse return fail(ctx, "watchdog_warn.summary must be a non-empty string."),
        .evidence = str(o, "evidence") orelse return fail(ctx, "watchdog_warn.evidence must be a non-empty string."),
        .recommended_action = str(o, "recommendedAction") orelse return fail(ctx, "watchdog_warn.recommendedAction must be a non-empty string."),
        .category = str(o, "category"),
    };
    return bridge.warn_fn(bridge.context, ctx.alloc, w);
}

pub const ask_name = "watchdog_ask";

const ask_schema =
    \\{"type":"object","properties":{"question":{"type":"string","description":"One focused question for the orchestrator."},"evidence":{"type":"string","description":"Concrete evidence showing why the missing context prevents a judgment."}},"required":["question","evidence"],"additionalProperties":false}
;

pub fn executeAsk(ctx: *const plugin.Ctx, args: Value) anyerror!plugin.Outcome {
    const bridge = ctx.watchdog orelse return notConfigured(ctx, ask_name);
    const ask = bridge.ask_fn orelse return fail(ctx, "watchdog_ask is not available in this review.");
    if (args != .object) return fail(ctx, "watchdog_ask arguments must be an object.");
    const q = str(args.object, "question") orelse return fail(ctx, "watchdog_ask.question must be a non-empty string.");
    const e = str(args.object, "evidence") orelse return fail(ctx, "watchdog_ask.evidence must be a non-empty string.");
    return ask(bridge.context, ctx.alloc, q, e);
}

pub const ask_spec: plugin.Spec = .{
    .name = ask_name,
    .label = "Watchdog question",
    .description = "Ask the main session one focused question when missing orchestrator context prevents a concrete judgment. Yields and ends the review; not approval, permission, or a warning.",
    .schema_json = ask_schema,
    .ext = .{ .package_tool = "pi-subagents" },
    .plan = false,
    .network = false,
    .internal = true,
    .reads = .yes,
    .handler = executeAsk,
};

pub const diff_spec: plugin.Spec = .{
    .name = diff_name,
    .label = "Watchdog diff",
    .description = "Show the repo diff since the session baseline (read-only). Pass a path to narrow it, or stat for per-file counts.",
    .schema_json = diff_schema,
    .ext = .{ .package_tool = "pi-subagents" },
    .plan = false,
    .network = false,
    .internal = true,
    .reads = .yes,
    .handler = executeDiff,
};

pub const warn_spec: plugin.Spec = .{
    .name = warn_name,
    .label = "Watchdog warning",
    .description = "Emit one actionable main-session watchdog warning. Set importance explicitly: low or medium for user-only visibility, high only when the parent model must receive the finding. Do not use for nits, praise, informational notes, or clean reviews.",
    .schema_json = warn_schema,
    .ext = .{ .package_tool = "pi-subagents" },
    .plan = false,
    .network = false,
    .internal = true,
    .reads = .yes,
    .handler = executeWarn,
};

fn nopDiff(_: ?*anyopaque, a: std.mem.Allocator, path: ?[]const u8, stat: bool) anyerror!plugin.Outcome {
    return .{ .text = try std.fmt.allocPrint(a, "{s}|{any}", .{ path orelse "-", stat }) };
}
fn nopWarn(_: ?*anyopaque, a: std.mem.Allocator, w: plugin.WatchdogWarn) anyerror!plugin.Outcome {
    return .{ .text = try a.dupe(u8, w.recommended_action) };
}

test "watchdog tools are internal, unconfigured without a bridge, and reach the bridge" {
    const a = std.testing.allocator;
    try std.testing.expect(diff_spec.internal and warn_spec.internal);
    const bare: plugin.Ctx = .{ .alloc = a };
    const none = try executeDiff(&bare, .{ .object = .empty });
    defer none.deinit(a);
    try std.testing.expect(none.is_err);
    const bridge: plugin.WatchdogBridge = .{ .diff_fn = nopDiff, .warn_fn = nopWarn };
    const ctx: plugin.Ctx = .{ .alloc = a, .watchdog = &bridge };
    var obj: std.json.ObjectMap = .empty;
    defer obj.deinit(a);
    try obj.put(a, "path", .{ .string = "src" });
    const out = try executeDiff(&ctx, .{ .object = obj });
    defer out.deinit(a);
    try std.testing.expectEqualStrings("src|false", out.text);
}
