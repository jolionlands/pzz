//! Native image of plugins/extensions/laguna-sampling.ts. The original is never mutated.
const std = @import("std");
const api = @import("../api.zig");
const load = @import("../load.zig");
const value = @import("../value.zig");
const errors = @import("../err.zig");
const args = @import("../../tools/pi_args.zig");
const jstext = @import("../../jstext.zig");

pub const provider = "laguna-lan";
pub const model_id = "laguna-s-2.1-int4";
pub const ext: load.Ext = .{
    .id = "laguna-sampling.ts",
    .pins = &.{.{ .file = .{ .name = "laguna-sampling.ts", .sha256 = "16346caebe7387b5bfa63dce699e370c2c113dec88953ca8438636a5efb0e017" } }},
    .init = init,
};
const State = struct {};
fn init(pi: *api.Api) !void {
    try pi.on(.before_provider_request, State, try pi.state(State), onRequest);
}

pub fn temperature(a: std.mem.Allocator, configured: ?[]const u8) !f64 {
    const text = configured orelse return 0.7;
    if (text.len > 1024 * 1024) return error.ExtEnvironmentTooLarge;
    if (jstext.trim(text).len == 0) return 0.7;
    // Reuse the public pi-ai bridge's EXACT Number(string) primitive, not TypeBox's
    // broader TryNumber (which also accepts true/false and bigint text). New-files-only
    // X0a cannot expose pi_args.jsToNumber; coercePrimitive(.number) calls that primitive.
    const schema = try std.json.parseFromSlice(value.Value, a, "{\"type\":\"number\",\"minimum\":0,\"maximum\":2}", .{});
    defer schema.deinit();
    var prepared = args.prepare(a, "laguna-temperature", schema.value, false, .{ .string = text }) catch |e| switch (e) {
        error.UnsupportedValue => return error.InvalidTemperature,
        else => return e,
    };
    defer prepared.deinit();
    return switch (prepared.outcome) {
        .valid => |v| if (v == .float) v.float else error.InvalidTemperature,
        .invalid => error.InvalidTemperature,
    };
}

/// H1 pure transform. Returned maps use a request arena; nested values are shared, never edited.
pub fn transform(a: std.mem.Allocator, original: value.Value, t: f64) !value.Value {
    if (original != .object) return original;
    if (!std.math.isFinite(t) or t < 0 or t > 2) return error.InvalidTemperature;
    try value.check(original);
    var payload = try value.spread(a, original);
    try payload.put(a, "temperature", .{ .float = t });
    try payload.put(a, "top_p", .{ .float = 0.95 });
    try payload.put(a, "top_k", .{ .integer = 20 });
    try payload.put(a, "parallel_tool_calls", .{ .bool = false });
    var kwargs = try value.spread(a, payload.get("chat_template_kwargs") orelse .null);
    try kwargs.put(a, "enable_thinking", .{ .bool = true });
    try kwargs.put(a, "preserve_thinking", .{ .bool = true });
    try payload.put(a, "chat_template_kwargs", .{ .object = kwargs });
    try payload.put(a, if (payload.contains("max_completion_tokens")) "max_completion_tokens" else "max_tokens", .{ .integer = 8192 });
    return .{ .object = payload };
}

/// Returns an owned line with any allocator; payload keys/values stay borrowed.
pub fn traceLine(a: std.mem.Allocator, payload: value.Value) ![]u8 {
    if (payload != .object) return error.InvalidTracePayload;
    var trace: std.json.ObjectMap = .empty;
    defer trace.deinit(a);
    const fields = [_][]const u8{
        "model", "temperature", "top_p", "top_k", "max_tokens", "max_completion_tokens",
        "parallel_tool_calls", "chat_template_kwargs",
    };
    for (fields) |key| if (payload.object.get(key)) |v| try trace.put(a, key, v);
    const count: usize = if (payload.object.get("tools")) |v| if (v == .array) v.array.items.len else 0 else 0;
    try trace.put(a, "toolCount", .{ .integer = @intCast(count) });
    const json = try value.stringify(a, .{ .object = trace });
    defer a.free(json);
    return std.fmt.allocPrint(a, "{s}\n", .{json});
}

fn onRequest(_: *State, ev: *api.BeforeRequest, cx: *api.Ctx) !api.Result {
    const model = cx.model orelse return .keep;
    if (!std.mem.eql(u8, model.provider, provider) or !std.mem.eql(u8, model.id, model_id)) return .keep;
    if (ev.payload.* != .object) return .keep;
    const configured = try cx.ports.getenv(cx.alloc, "PI_LAGUNA_TEMPERATURE");
    defer if (configured) |text| cx.alloc.free(text);
    const t = temperature(cx.alloc, configured) catch |e| switch (e) {
        error.InvalidTemperature => return cx.fail(errors.invalid_temperature),
        else => return e,
    };
    const next = try transform(cx.alloc, ev.payload.*, t);
    if (try cx.ports.getenv(cx.alloc, "PI_LAGUNA_TRACE_FILE")) |path| {
        defer cx.alloc.free(path);
        if (path.len != 0) {
            if (path.len > 32768) return error.ExtPathTooLong;
            const line = try traceLine(cx.alloc, next);
            defer cx.alloc.free(line);
            try cx.appendTrace(path, line);
        }
    }
    return .{ .replace = next };
}
