//! Row P04 (`P04-LAGUNA`): the owner's `laguna-sampling.ts` extension, native.
//!
//! The captured inventory (the Pi profile inventory, row P04) records the
//! extension's registration: the event `before_provider_request`, no tool, no
//! command, no shortcut, no flag. Its acceptance is "A mock endpoint observes
//! the same applicable sampling fields and model selection rules."
//!
//! The rule itself is captured in this repository: the oracle of the installed
//! extension (`src/core/ext/ports/laguna_reference.json`, 71 cases) and the
//! native port that replays it (`src/core/ext/ports/laguna.zig`). That port
//! lives in the extension host, and the extension host is never started by an
//! app run (`docs/parity/2026-11-03-plugin-rows-status.md`, row P04), so the
//! rule never reached a request. This module is the same rule for pz's own
//! request path.
//!
//! What the captured oracle records, and what this module does:
//! * The gate: the request's model identity must be exactly the provider
//!   `laguna-lan` and the model `laguna-s-2.1-int4` (the oracle's `gate-*`
//!   cases: another provider, another model, another spelling and a missing
//!   identity all leave the request untouched, and a bad temperature is not
//!   even read).
//! * The temperature: `PI_LAGUNA_TEMPERATURE` read as a JavaScript number, or
//!   0.7 when the variable is unset or blank. A value that is not a number
//!   between 0 and 2 fails the request with "PI_LAGUNA_TEMPERATURE must be a
//!   number between 0 and 2" (the oracle's `temperature-*` cases).
//! * The payload: the request keeps its own fields and gains `temperature`,
//!   `top_p` 0.95, `top_k` 20, `parallel_tool_calls` false, the
//!   `chat_template_kwargs` object with `enable_thinking` and
//!   `preserve_thinking` true, and a reply ceiling of 8192 in the field the
//!   request already had (`max_completion_tokens` when it has one, else
//!   `max_tokens`).
//! * The trace: `PI_LAGUNA_TRACE_FILE` names a file that gets one line per
//!   request with the payload's model, temperature, top_p, top_k, the reply
//!   ceiling, `parallel_tool_calls`, the `chat_template_kwargs` and the number
//!   of tools (the oracle's `extra-*` cases carry the recorded lines).
//!
//! What is pz's own: the request path pz applies the rule to is pi-ai's
//! `openai-completions` writer (`pi_wire.zig`), and the field names of the
//! reply ceiling are the ones that writer uses (`max_tokens` or
//! `max_completion_tokens`, the model's own `compat.maxTokensField`).
const std = @import("std");
const envz = @import("../../env.zig");
const iog = @import("iog");
const jstext = @import("../jstext.zig");
const args = @import("../tools/pi_args.zig");

const Allocator = std.mem.Allocator;
const Value = std.json.Value;

/// The provider the rule is for (the oracle's model identity).
pub const provider: []const u8 = "laguna-lan";

/// The model the rule is for (the oracle's model identity).
pub const model_id: []const u8 = "laguna-s-2.1-int4";

/// The extension file that registers the rule. The profile's extensions decide
/// whether it applies; the file matches by its name, the way the owner's other
/// extension files match (`app/plugin_enable.zig`).
pub const extension_file: []const u8 = "laguna-sampling.ts";

/// The temperature the rule uses when the environment names none.
pub const default_temperature: f64 = 0.7;

/// The environment variable that overrides the temperature.
pub const temperature_env: []const u8 = "PI_LAGUNA_TEMPERATURE";

/// The environment variable that names the trace file.
pub const trace_env: []const u8 = "PI_LAGUNA_TRACE_FILE";

/// The `top_p` the rule writes.
pub const top_p: f64 = 0.95;

/// The `top_k` the rule writes.
pub const top_k: u64 = 20;

/// The reply ceiling the rule writes.
pub const max_tokens: u64 = 8192;

/// The failure the rule reports for a temperature that is not a number between
/// 0 and 2 (the oracle's own wording).
pub const invalid_temperature_message: []const u8 = "PI_LAGUNA_TEMPERATURE must be a number between 0 and 2";

/// Whether this run's Pi profile loads the `laguna-sampling.ts` extension.
///
/// The extension is a TypeScript file, so pz cannot run it: the profile's
/// extensions decide whether the rule applies to this run
/// (`app/plugin_enable.zig`), and the request path reads the answer here. A
/// run has one profile, so the answer is a property of the process.
pub var active: bool = false;

/// Sets the answer for this run. The app sets it once, where it resolves the
/// profile's extensions.
pub fn setActive(value: bool) void {
    active = value;
}

/// Whether the rule applies to a request of this model identity.
pub fn matches(provider_name: []const u8, model: []const u8) bool {
    return std.mem.eql(u8, provider_name, provider) and std.mem.eql(u8, model, model_id);
}

/// The rule's failure.
pub const Error = error{ InvalidTemperature, OutOfMemory };

/// The temperature the rule writes: the environment's value read as a
/// JavaScript number, or 0.7 when the variable is unset or blank.
///
/// The read is the public pi-ai bridge's own number coercion, so "0x10",
/// "1e3", " 1 " and "1_0" are read the way JavaScript reads them; a value
/// that is not a number between 0 and 2 fails (the oracle's `temperature-*`
/// cases).
pub fn temperature(alloc: Allocator, configured: ?[]const u8) Error!f64 {
    const text = configured orelse return default_temperature;
    if (text.len > 1024 * 1024) return error.InvalidTemperature;
    if (jstext.trim(text).len == 0) return default_temperature;
    const schema = std.json.parseFromSlice(Value, alloc, "{\"type\":\"number\",\"minimum\":0,\"maximum\":2}", .{}) catch
        return error.OutOfMemory;
    defer schema.deinit();
    var prepared = args.prepare(alloc, "laguna-temperature", schema.value, false, .{ .string = text }) catch |err| switch (err) {
        // The schema is pz's own and fixed, so the only failure that is not an
        // allocation failure is a value the port refuses to coerce (the
        // oracle's `temperature-*` cases).
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.InvalidTemperature,
    };
    defer prepared.deinit();
    return switch (prepared.outcome) {
        .valid => |value| if (value == .float) value.float else error.InvalidTemperature,
        .invalid => error.InvalidTemperature,
    };
}

/// The `chat_template_kwargs` the rule writes: the request's own object with
/// the two flags set.
///
/// The oracle's `kwargs-*` cases: an object keeps its own keys, an array
/// spreads into index keys, and anything else is replaced by the two flags.
pub fn chatTemplateKwargs(alloc: Allocator, existing: ?[]const u8) Allocator.Error![]u8 {
    // The values the request's object already holds stay referenced until the
    // object is serialized, so the parse lives in an arena of its own: the
    // returned bytes are the only thing the caller owns.
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    const a = arena.allocator();
    var object: std.json.ObjectMap = .empty;
    if (existing) |raw| {
        if (raw.len != 0) {
            if (std.json.parseFromSliceLeaky(Value, a, raw, .{ .parse_numbers = false })) |parsed| {
                switch (parsed) {
                    .object => |map| for (map.keys(), map.values()) |key, item| {
                        try object.put(a, key, item);
                    },
                    .array => |items| for (items.items, 0..) |item, index| {
                        const key = try std.fmt.allocPrint(a, "{d}", .{index});
                        try object.put(a, key, item);
                    },
                    else => {},
                }
            } else |_| {}
        }
    }
    try object.put(a, "enable_thinking", .{ .bool = true });
    try object.put(a, "preserve_thinking", .{ .bool = true });
    const value: Value = .{ .object = object };
    return std.json.Stringify.valueAlloc(alloc, value, .{});
}

/// The fields a trace line carries (the oracle's recorded lines).
pub const TraceFields = struct {
    /// The request's model, as JSON text.
    model: ?[]const u8 = null,
    /// The temperature, as JSON text.
    temperature: ?[]const u8 = null,
    /// The `top_p`, as JSON text.
    top_p: ?[]const u8 = null,
    /// The `top_k`, as JSON text.
    top_k: ?[]const u8 = null,
    /// The reply ceiling of a `max_tokens` request, as JSON text.
    max_tokens: ?[]const u8 = null,
    /// The reply ceiling of a `max_completion_tokens` request, as JSON text.
    max_completion_tokens: ?[]const u8 = null,
    /// The `parallel_tool_calls`, as JSON text.
    parallel_tool_calls: ?[]const u8 = null,
    /// The `chat_template_kwargs`, as JSON text.
    chat_template_kwargs: ?[]const u8 = null,
    /// The number of tools the request carries.
    tool_count: ?usize = null,
};

/// The trace line of one request: the recorded fields, in the recorded order,
/// and a newline. A field the request does not carry is left out.
pub fn traceLine(alloc: Allocator, fields: TraceFields) (Allocator.Error || std.Io.Writer.Error)![]u8 {
    var out: std.Io.Writer.Allocating = .init(alloc);
    try out.writer.writeByte('{');
    var count: usize = 0;
    try writeField(&out, &count, "model", fields.model);
    try writeField(&out, &count, "temperature", fields.temperature);
    try writeField(&out, &count, "top_p", fields.top_p);
    try writeField(&out, &count, "top_k", fields.top_k);
    try writeField(&out, &count, "max_tokens", fields.max_tokens);
    try writeField(&out, &count, "max_completion_tokens", fields.max_completion_tokens);
    try writeField(&out, &count, "parallel_tool_calls", fields.parallel_tool_calls);
    try writeField(&out, &count, "chat_template_kwargs", fields.chat_template_kwargs);
    if (fields.tool_count) |tools| {
        if (count != 0) try out.writer.writeByte(',');
        count += 1;
        try args.writeJsonString(&out.writer, "toolCount");
        try out.writer.writeByte(':');
        try out.writer.print("{d}", .{tools});
    }
    try out.writer.writeByte('}');
    try out.writer.writeByte('\n');
    return out.toOwnedSlice();
}

fn writeField(out: *std.Io.Writer.Allocating, count: *usize, key: []const u8, value: ?[]const u8) (Allocator.Error || std.Io.Writer.Error)!void {
    const text = value orelse return;
    if (count.* != 0) try out.writer.writeByte(',');
    count.* += 1;
    try args.writeJsonString(&out.writer, key);
    try out.writer.writeByte(':');
    try out.writer.writeAll(text);
}

/// Appends the trace line to the file `path` names.
///
/// The file is created when it is not there and the line is added at its end,
/// the way the extension's own trace append does. A file that cannot be opened
/// or written fails the request: the oracle's `trace-failed` case records that
/// the extension's own append throws.
pub fn appendTrace(path: []const u8, line: []const u8) error{TraceNotWritten}!void {
    // Pi's `appendFileSync` resolves a relative path against the process's
    // working directory; the oracle's own trace path is relative.
    const file = if (std.fs.path.isAbsolute(path))
        iog.createFileAbsolute(path, .{ .truncate = false }) catch return error.TraceNotWritten
    else
        iog.cwd().createFile(iog.get(), path, .{ .truncate = false }) catch return error.TraceNotWritten;
    defer iog.close(file);
    const length = file.length(iog.get()) catch return error.TraceNotWritten;
    file.writePositionalAll(iog.get(), line, length) catch return error.TraceNotWritten;
}

test "P04 the temperature is JavaScript's number, 0.7 when blank" {
    const a = std.testing.allocator;
    try std.testing.expectEqual(default_temperature, try temperature(a, null));
    try std.testing.expectEqual(default_temperature, try temperature(a, ""));
    try std.testing.expectEqual(default_temperature, try temperature(a, " "));
    // The oracle's `temperature-*` cases: JavaScript's Number(string).
    try std.testing.expectEqual(@as(f64, 1), try temperature(a, "0x1"));
    try std.testing.expectEqual(@as(f64, 1), try temperature(a, " 1 "));
    try std.testing.expectEqual(@as(f64, 0.5), try temperature(a, ".5"));
    try std.testing.expectEqual(@as(f64, 2), try temperature(a, "2.0000000000000001"));
    try std.testing.expectEqual(@as(f64, 0), try temperature(a, "2e-99999999"));
    // Outside 0..2, or not a number at all: the rule's failure.
    try std.testing.expectError(error.InvalidTemperature, temperature(a, "5."));
    try std.testing.expectError(error.InvalidTemperature, temperature(a, "2.01"));
    try std.testing.expectError(error.InvalidTemperature, temperature(a, "-0.01"));
    try std.testing.expectError(error.InvalidTemperature, temperature(a, "NaN"));
    try std.testing.expectError(error.InvalidTemperature, temperature(a, "true"));
    try std.testing.expectError(error.InvalidTemperature, temperature(a, "1_0"));
}

test "P04 the chat_template_kwargs keep the request's own values" {
    const a = std.testing.allocator;
    // The oracle's `kwargs-*` cases: an object keeps its keys and its nested
    // values, an array spreads into index keys, and the two flags are set.
    const kept = try chatTemplateKwargs(a, "{\"nested\":{\"a\":1},\"enable_thinking\":false}");
    defer a.free(kept);
    try std.testing.expectEqualStrings("{\"nested\":{\"a\":1},\"enable_thinking\":true,\"preserve_thinking\":true}", kept);
    const spread = try chatTemplateKwargs(a, "[0,1]");
    defer a.free(spread);
    try std.testing.expectEqualStrings("{\"0\":0,\"1\":1,\"enable_thinking\":true,\"preserve_thinking\":true}", spread);
    const replaced = try chatTemplateKwargs(a, "\"str\"");
    defer a.free(replaced);
    try std.testing.expectEqualStrings("{\"enable_thinking\":true,\"preserve_thinking\":true}", replaced);
}

test "P04 the trace line carries the recorded fields in the recorded order" {
    const a = std.testing.allocator;
    const line = try traceLine(a, .{
        .model = "\"laguna-s-2.1-int4\"",
        .temperature = "0.7",
        .top_p = "0.95",
        .top_k = "20",
        .max_completion_tokens = "8192",
        .parallel_tool_calls = "false",
        .chat_template_kwargs = "{\"enable_thinking\":true,\"preserve_thinking\":true}",
        .tool_count = 2,
    });
    defer a.free(line);
    try std.testing.expectEqualStrings(
        "{\"model\":\"laguna-s-2.1-int4\",\"temperature\":0.7,\"top_p\":0.95,\"top_k\":20," ++
            "\"max_completion_tokens\":8192,\"parallel_tool_calls\":false," ++
            "\"chat_template_kwargs\":{\"enable_thinking\":true,\"preserve_thinking\":true},\"toolCount\":2}\n",
        line,
    );
}
