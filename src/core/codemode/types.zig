//! The codemode type spine (plan section 3.4, "the module layout and the type spine").
//!
//! CM-2's engine, CM-4's renderer and store, and CM-7's executor all speak these types, so a run's
//! output, its call records, its failure, the store writes it wants to append and the value it
//! returns cross module boundaries without a translation layer. Nothing here allocates; the fields
//! are slices whose lifetime the producer decides (the executor frees them after it renders).
//!
//! Where a type mirrors a Pi shape, the Pi source is named. Pi's `Execution` result
//! (`execution.js:349-362`) is `{ ok, value, output, calls, storeWrites, error }`; `RunResult` is
//! that in Zig.

const std = @import("std");

/// An image a script produced (`vm.js:230-231`: `{ type:"image", data, mimeType }`). `data` is
/// base64, as Pi's bridge carries it.
pub const Image = struct { data: []const u8, mime_type: []const u8 };

/// One output item of a run. Pi's items are `{type:"text", text}` (`text()` and a returned value),
/// `{type:"text", text, console:true}` (`console.*`) and `{type:"image", data, mimeType}`
/// (`vm.js:227-235`). The console flag is its own variant because CM-4's `formatOutput` treats it
/// differently: it collects the lines into one trailing block and does not count towards the
/// `==> text N/M <==` total.
pub const Item = union(enum) { text: []const u8, console: []const u8, image: Image };

/// A nested call's state. Pi's own names are `running`, `ok`, `error` and `cancelled`
/// (`execute.js:463-471`); `failed` is pz's spelling of `error`, and `statusText` is the one place
/// that knows the Pi string.
pub const CallStatus = enum {
    running,
    ok,
    failed,
    cancelled,

    /// The status as Pi writes it in a call record and in its call summary (`execute.js:469`).
    pub fn text(self: CallStatus) []const u8 {
        return switch (self) {
            .running => "running",
            .ok => "ok",
            .failed => "error",
            .cancelled => "cancelled",
        };
    }

    /// A status from Pi's own string, for the executor that decodes what the VM reported.
    pub fn fromText(text_value: []const u8) ?CallStatus {
        if (std.mem.eql(u8, text_value, "running")) return .running;
        if (std.mem.eql(u8, text_value, "ok")) return .ok;
        if (std.mem.eql(u8, text_value, "error")) return .failed;
        if (std.mem.eql(u8, text_value, "cancelled")) return .cancelled;
        return null;
    }
};

/// One nested tool call, as Pi records it (`execute.js:449-481`): the tool call id, the tool's raw
/// name, the arguments preview (`previewArgs`, at most `ARGS_PREVIEW_CHARS`), the status, the wall
/// time and the error preview of a failed call (at most `ERROR_PREVIEW_CHARS`).
pub const CallRecord = struct {
    id: []u8,
    name: []const u8,
    args_preview: []u8,
    status: CallStatus = .running,
    duration_ms: ?u64 = null,
    err: ?[]u8 = null,
};

/// Why a run failed (`execution.js:95, 144, 227, 281`).
pub const FailureKind = enum { script, timeout, aborted, sandbox };

/// A run's failure. `message` is the throw's message for `.script`, the termination reason for
/// `.timeout`/`.aborted`, and the bridge's `BridgeError`/host message for `.sandbox`. `stack` is the
/// script's stack when the VM reported one, and `name` its error class (`Error`, `TypeError`, …);
/// `formatError` prints `stack` when there is one and `name: message` otherwise.
pub const Failure = struct {
    kind: FailureKind,
    message: []u8,
    stack: ?[]u8 = null,
    name: ?[]u8 = null,
};

/// One `store(key, value)` write: the key and the value as JSON text.
pub const StoreEntry = struct { key: []const u8, value_json: []const u8 };

/// A successful run's store writes, as Pi's `parseStoreWrites` returns them
/// (`execution.js:66-84`): `set` in the order the script set the keys, `delete` in the order it
/// deleted them.
pub const StoreWrites = struct {
    set: []StoreEntry = &.{},
    delete: []const []const u8 = &.{},
};

/// The result of one script run, from the engine's point of view: what the VM reported, decoded.
pub const RunResult = struct {
    ok: bool,
    /// The returned value as JSON text (`JSON.stringify(value)` as the prelude sent it); null when
    /// the script returned nothing, which Pi treats as `undefined` and does not print.
    value_json: ?[]const u8 = null,
    /// The output items, in the order the script produced them.
    output: []Item = &.{},
    /// The nested calls, in the order they started.
    calls: []CallRecord = &.{},
    /// The `store()` writes a successful run wants appended.
    store_writes: StoreWrites = .{},
    /// Set when `ok` is false.
    failure: ?Failure = null,
};

/// One tool or global call the VM is waiting on (`vm.js`'s bridge `"call"` message): the id the
/// reply must carry, whether a tool or a global is meant, its registered name and its arguments as
/// JSON text (null for a call with no arguments).
pub const HostCall = struct {
    id: f64,
    target: enum { tool, global },
    name: []const u8,
    args_json: ?[]const u8,
};

/// JavaScript cuts a text between the two halves of an emoji, and its JSON then
/// has a half as `\ud83d`, which is no character: a strict reader refuses the
/// whole text. Returns a copy with the replacement character in its place, or
/// null when there is nothing to repair.
pub fn repairedJson(a: std.mem.Allocator, text: []const u8) std.mem.Allocator.Error!?[]u8 {
    var out: ?[]u8 = null;
    var i: usize = 0;
    while (std.mem.indexOfScalarPos(u8, text, i, '\\')) |at| {
        const unit = escape(text, at) orelse {
            i = at + 2;
            if (i >= text.len) break;
            continue;
        };
        i = at + 6;
        if (unit < 0xD800 or unit >= 0xE000) continue;
        if (unit < 0xDC00) if (escape(text, i)) |low| if (low >= 0xDC00 and low < 0xE000) {
            i += 6;
            continue;
        };
        if (out == null) out = try a.dupe(u8, text);
        @memcpy(out.?[at + 2 ..][0..4], "fffd");
    }
    return out;
}

/// The code unit of a `\uXXXX` that starts at `at`.
fn escape(text: []const u8, at: usize) ?u16 {
    if (at + 6 > text.len or text[at] != '\\' or text[at + 1] != 'u') return null;
    return std.fmt.parseInt(u16, text[at + 2 ..][0..4], 16) catch null;
}

test "CM repaired JSON: only a half of a pair is replaced" {
    const a = std.testing.allocator;
    for ([_][2][]const u8{
        .{ "\"\\ud83d\"", "\"\\ufffd\"" },
        .{ "\"\\ude00 \\uD83D\\u0041\"", "\"\\ufffd \\ufffd\\u0041\"" },
        .{ "\"\\ud83d\\ud83d\\ude00\"", "\"\\ufffd\\ud83d\\ude00\"" },
    }) |case| {
        const got = (try repairedJson(a, case[0])).?;
        defer a.free(got);
        try std.testing.expectEqualStrings(case[1], got);
    }
    for ([_][]const u8{ "\"\\ud83d\\ude00\"", "\"\\\\ud83d\"", "\"plain\\n\"", "\\", "\"\\u12" }) |fine|
        try std.testing.expect(try repairedJson(a, fine) == null);
}
