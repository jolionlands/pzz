//! Pi-profile tool call rendering.
//!
//! The layout of Pi 1.4.0's tool components (`core/tools/renderers/*.js`) as
//! plain text plus role spans: one bold header per tool, then the result body
//! with Pi's collapsed line windows, the `... (N earlier/more lines, ctrl+o to
//! expand)` hint, the shell timer line and the error styling. The transcript
//! maps the roles onto theme colours.
const std = @import("std");
const shared = @import("../../core/tools/shared.zig");
/// The word-wrap rule the transcript draws with: a preview cut by visual lines must count the rows
/// the transcript will actually draw.
const wrap = @import("wrap.zig");
/// P18: the owner's `pi-spark` package replaces the `write` presentation.
const spark_write = @import("spark_write.zig");
/// The Loader's braille frames (`pi-tui/dist/components/loader.js` `DEFAULT_FRAMES`), the same
/// ones the composer's spinner uses.
const spin = @import("spinner.zig");
/// Agents and workflows have rows of their own.
const agent_view = @import("agent_view.zig");

pub const Role = enum {
    /// Bold tool title (`toolTitle`).
    title,
    /// Accent path / pattern / quoted argument (`accent`).
    path,
    /// The `$ command` header of the user's `!command` (`bashMode`, bold):
    /// `theme.fg(this.colorKey, theme.bold(...))` (`bash-execution.js:151`).
    bash_mode,
    /// The rest of a `!command` row in `bashMode` without the header's bold: Pi's two
    /// `DynamicBorder` rules and the Loader's spinner (`bash-execution.js:38,56`).
    bash_rule,
    /// Tool result text (`toolOutput`).
    output,
    /// Secondary text (`muted`).
    muted,
    /// Dim text (`dim`): the `ctrl+o` key, and a `!!command` row's body, rules and spinner.
    dim,
    /// The `$ command` header of a `!!command` row: `colorKey` is `dim` there, and the header is
    /// the one part Pi bolds (`bash-execution.js:38,151`).
    dim_header,
    /// What went well (`success`).
    ok,
    /// Error text (`error`).
    err,
    /// Warning text (`warning`), e.g. the read line range.
    warn,
    /// Diff lines (`toolDiffAdded`, `toolDiffRemoved`, `toolDiffContext`).
    diff_add,
    diff_rm,
    diff_ctx,
};

pub const Span = struct {
    start: usize,
    end: usize,
    role: Role,
};

pub const Result = struct {
    output: []const u8 = "",
    is_err: bool = false,
    /// The user interrupted the command (Pi's `bashExecution.status`).
    cancelled: bool = false,
    /// The edit tool's `result.details.diff`, when the result carries one.
    diff: ?[]const u8 = null,
};

pub const Args = struct {
    name: []const u8,
    /// The JSON arguments of the tool call. A shell command may arrive as the
    /// bare command text, the way pz's `!cmd` composer path emits it.
    args_json: []const u8 = "",
    /// Null while the tool is still running.
    result: ?Result = null,
    /// Pi's `result.details`, as JSON: the edit tool's diff, and CM-9's `codemode`
    /// row — `{"calls":[…],"fullOutputPath"?}`.
    details_json: ?[]const u8 = null,
    /// Pi's `app.tools.expand` state (ctrl+o).
    expanded: bool = false,
    /// Pi's `context.durationMs`: the tool result's recorded execution time.
    /// Null when the result carries none; the row's own clock is the fallback.
    duration_ms: ?i64 = null,
    /// Pi's `state.startedAt`: when the row's clock started (the tool call).
    started_ms: ?i64 = null,
    /// The clock reading of the result (Pi's `Date.now()`).
    now_ms: i64 = 0,
    /// The owner's `pi-spark` package replaces the `write` presentation
    /// (`src/features/write/index.ts:130-166`): a long, streaming call keeps
    /// its latest lines visible.
    spark_write: bool = false,
    /// The width the row is drawn at (Pi's `render(width)`), when the caller knows it: Pi's
    /// `VisualLinePreview` cuts the script and the output by *visual* lines at this width
    /// (`renderer.js:104-113,124-136`), not by raw `\n`s. Null keeps the logical-line preview the
    /// row has always had (a caller with no terminal, such as a unit test of the text alone).
    width: ?usize = null,
    /// Pi's `options.isPartial` of `renderResult`: the row is redrawn from a running tool's
    /// `onUpdate` snapshot (`interactive-mode.js:2895-2901`), so the output is suppressed and the
    /// timer counts up (`renderer.js:71,116-118`).
    partial: bool = false,
    /// An agent's row whose job is in this session: its details are the job's,
    /// not the ones of the time the call returned.
    live: bool = false,
    /// The user's own `!command` (Pi's `BashExecutionComponent`,
    /// `modes/interactive/components/bash-execution.js`), not the model's bash tool: `$ command`,
    /// the output, and the `Running... (escape/ctrl+c to cancel)` loader or the exit status. No
    /// timer: Pi's component has none.
    bash_execution: bool = false,
    /// `!!`: Pi's `colorKey = "dim"` — the output stays out of the model's context and the whole
    /// row is drawn dim (`bash-execution.js:35-40`).
    exclude_from_context: bool = false,
    /// Pi's `bashExecution.exitCode`: non-zero shows `(exit N)`.
    exit_code: ?i64 = null,
    /// Pi's `fullOutputPath` (`bash-execution.js:88-103,180-186`): when the output was cut to
    /// `DEFAULT_MAX_LINES`/`DEFAULT_MAX_BYTES`, Pi writes the whole output to a temp file and the row
    /// names it — `Output truncated. Full output: <path>` in `warning`.
    full_output_path: ?[]const u8 = null,
    /// The Loader's spinner frame (`loader.js` `DEFAULT_FRAMES`), the one the composer shows.
    spin: u8 = 0,
    /// Pi's `outputPad` (`Text`'s `paddingX`): the column the `!command` row's header, output and
    /// status start in (`bash-execution.js:151,157-186`, `interactive-mode.js:5848`). Pi's setting
    /// is 0 or 1 and its default is 1 (`core/settings-defaults.js:52`).
    output_pad: u8 = 1,
};

pub const Render = struct {
    text: []u8 = &.{},
    spans: []Span = &.{},

    pub fn deinit(self: *Render, alloc: std.mem.Allocator) void {
        if (self.text.len != 0) alloc.free(self.text);
        if (self.spans.len != 0) alloc.free(self.spans);
        self.* = .{};
    }
};

pub const Kind = enum { bash, read, edit, write, grep, find, ls, codemode, fetch_content, other };

pub fn kindOf(name: []const u8) Kind {
    if (std.mem.eql(u8, name, "bash") or std.mem.eql(u8, name, "Bash") or std.mem.eql(u8, name, "powershell")) return .bash;
    if (std.mem.eql(u8, name, "read")) return .read;
    if (std.mem.eql(u8, name, "edit")) return .edit;
    if (std.mem.eql(u8, name, "write")) return .write;
    if (std.mem.eql(u8, name, "grep")) return .grep;
    if (std.mem.eql(u8, name, "find")) return .find;
    if (std.mem.eql(u8, name, "ls")) return .ls;
    if (std.mem.eql(u8, name, "codemode")) return .codemode;
    if (std.mem.eql(u8, name, "fetch_content")) return .fetch_content;
    return .other;
}

/// Pi's collapsed preview sizes (`BASH_PREVIEW_LINES`, grep/ls/find/write caps).
fn previewLines(kind: Kind) usize {
    return switch (kind) {
        .bash => 5,
        .read, .write, .other, .fetch_content => 10,
        .codemode => 10,
        .grep => 15,
        .find, .ls => 20,
        .edit => 10,
    };
}

/// The collapsed window: bash keeps the tail (`keep: "end"`), every other
/// renderer keeps the head of the output.
fn keepTail(kind: Kind) bool {
    return kind == .bash;
}

pub fn render(alloc: std.mem.Allocator, a: Args) !Render {
    // UX-47/UX-22: the user's own `!command` is Pi's `BashExecutionComponent`,
    // a different component from the model's bash tool row.
    if (a.bash_execution) return bashExecution(alloc, a);

    var parsed: ?std.json.Parsed(std.json.Value) = null;
    if (a.args_json.len > 0 and a.args_json[0] == '{') {
        parsed = std.json.parseFromSlice(std.json.Value, alloc, a.args_json, .{}) catch null;
    }
    defer if (parsed) |*p| p.deinit();
    const root: ?std.json.Value = if (parsed) |p| p.value else null;

    var b = Builder{ .alloc = alloc };
    errdefer b.deinit();

    // An agent's row is a line of a list, not a box.
    if (try agent_view.row(&b, a, root)) return b.finish();
    try b.newline(); // Pi's Box paddingY top line
    try header(&b, a, root);
    try body(&b, a, root);
    try b.newline(); // Pi's Box paddingY bottom line
    return b.finish();
}

fn header(b: *Builder, a: Args, root: ?std.json.Value) !void {
    const kind = kindOf(a.name);
    switch (kind) {
        .bash => {
            // A bare command (pz's `!cmd` path) is not JSON: it is the command.
            const cmd = strField(root, "command") orelse strField(root, "cmd") orelse blk: {
                if (root != null) break :blk null;
                if (a.args_json.len == 0) break :blk null;
                break :blk a.args_json;
            };
            try b.put("$ ", .title);
            try b.put(cmd orelse "...", .title);
        },
        .read => {
            try b.put("read", .title);
            try b.put(" ", null);
            try pathArg(b, root);
            if (readRange(b.alloc, root)) |range| {
                defer b.alloc.free(range);
                try b.put(range, .warn);
            }
        },
        .edit => {
            try b.put("edit", .title);
            try b.put(" ", null);
            try pathArg(b, root);
        },
        .write => {
            try b.put("write", .title);
            try b.put(" ", null);
            try pathArg(b, root);
        },
        .grep => {
            try b.put("grep", .title);
            try b.put(" ", null);
            try b.put("/", .path);
            try b.put(strField(root, "pattern") orelse "", .path);
            try b.put("/", .path);
            try b.put(" in ", .output);
            try b.put(strField(root, "path") orelse ".", .output);
            if (strField(root, "glob")) |glob| {
                try b.put(" (", .output);
                try b.put(glob, .output);
                try b.put(")", .output);
            }
            try b.putLimit(root);
        },
        .find => {
            try b.put("find", .title);
            try b.put(" ", null);
            try b.put(strField(root, "pattern") orelse "", .path);
            try b.put(" in ", .output);
            try b.put(strField(root, "path") orelse ".", .output);
            try b.putLimit(root);
        },
        .ls => {
            try b.put("ls", .title);
            try b.put(" ", null);
            try b.put(strField(root, "path") orelse ".", .path);
            try b.putLimit(root);
        },
        .codemode => {
            try b.put("codemode", .title);
            // `str(args?.code)` (`render-utils.js`): a missing code is the empty string, a code
            // that is not a string is `null`, which Pi shows as `[invalid arg]`.
            const raw = root orelse {
                return;
            };
            if (raw != .object) return;
            const field = raw.object.get("code") orelse return;
            const code = switch (field) {
                .string => |text| text,
                .null => return,
                else => {
                    try b.put(" ", null);
                    try b.put("[invalid arg]", .err);
                    return;
                },
            };
            if (code.len == 0) return;
            // `highlightCode(replaceTabs(code.replace(/\r/g, "").trimEnd()), "javascript")`: pz
            // renders plain text, so the script shows as it was written, without a trailing
            // newline and with Pi's three-space tabs.
            const text = try codemodeDisplay(b.alloc, code);
            defer b.alloc.free(text);
            try b.newline();
            if (a.expanded) {
                try b.putLines(text, lineCount(text), true);
            } else {
                // `VisualLinePreview({ text: highlighted, maxVisualLines: CODE_PREVIEW_LINES,
                // keep: "start" })`: the script is cut by *visual* lines, so a long line occupies
                // the rows it wraps to (`renderer.js:104-113`).
                try previewHeadWidth(b, text, CODE_PREVIEW_LINES, "lines", a.width, .output);
            }
        },
        .other, .fetch_content => {
            try b.put(a.name, .title);
            if (pairsAlloc(b.alloc, root, a.args_json)) |pairs| {
                defer b.alloc.free(pairs);
                if (pairs.len != 0) {
                    try b.put(" ", null);
                    try b.put(pairs, .muted);
                }
            }
        },
    }
}

/// `formatReadLineRange`: `:start` or `:start-end`, empty when malformed.
fn readRange(alloc: std.mem.Allocator, root: ?std.json.Value) ?[]u8 {
    const offset = intField(root, "offset");
    const limit = intField(root, "limit");
    if (offset == null and limit == null) return null;
    const start = offset orelse 1;
    if (start < 0) return null;
    if (limit) |n| {
        if (n < 0) return null;
        const end = start + n - 1;
        if (end <= 0) return std.fmt.allocPrint(alloc, ":{d}", .{start}) catch null;
        return std.fmt.allocPrint(alloc, ":{d}-{d}", .{ start, end }) catch null;
    }
    return std.fmt.allocPrint(alloc, ":{d}", .{start}) catch null;
}

fn pathArg(b: *Builder, root: ?std.json.Value) !void {
    const p = strField(root, "file_path") orelse strField(root, "path");
    if (p) |path| {
        try b.put(path, .path);
    } else {
        try b.put("[invalid arg]", .err);
    }
}

/// The generic (`other`) collapsed argument preview: `key=value` pairs, cut to
/// Pi's `COLLAPSED_ARGS_CHARS`.
fn pairsAlloc(alloc: std.mem.Allocator, root: ?std.json.Value, raw: []const u8) ?[]u8 {
    const value = root orelse {
        if (raw.len == 0) return null;
        return alloc.dupe(u8, raw) catch null;
    };
    var out: std.ArrayListUnmanaged(u8) = .empty;
    defer out.deinit(alloc);
    const obj = switch (value) {
        .object => |o| o,
        else => return alloc.dupe(u8, raw) catch null,
    };
    var it = obj.iterator();
    while (it.next()) |entry| {
        if (out.items.len != 0) out.append(alloc, ' ') catch return null;
        out.appendSlice(alloc, entry.key_ptr.*) catch return null;
        out.append(alloc, '=') catch return null;
        switch (entry.value_ptr.*) {
            .string => |s| out.appendSlice(alloc, s) catch return null,
            .integer => |i| {
                var num: [24]u8 = undefined;
                out.appendSlice(alloc, std.fmt.bufPrint(&num, "{d}", .{i}) catch "") catch return null;
            },
            .float => |f| {
                var num: [40]u8 = undefined;
                out.appendSlice(alloc, std.fmt.bufPrint(&num, "{d}", .{f}) catch "") catch return null;
            },
            .bool => |b| out.appendSlice(alloc, if (b) "true" else "false") catch return null,
            .null => out.appendSlice(alloc, "null") catch return null,
            else => out.appendSlice(alloc, "[...]") catch return null,
        }
    }
    const pairs = out.toOwnedSlice(alloc) catch return null;
    const max: usize = 100;
    if (pairs.len <= max) return pairs;
    defer alloc.free(pairs);
    return std.fmt.allocPrint(alloc, "{s}...", .{pairs[0 .. max - 3]}) catch null;
}

fn body(b: *Builder, a: Args, root: ?std.json.Value) !void {
    const kind = kindOf(a.name);
    const res = a.result;

    // CM-9: Pi's codemode result (`extensions/codemode/renderer.js:70-140`): the nested calls,
    // the script output without its `Script completed…Output:` header, and the row's clock.
    if (kind == .codemode) {
        // Pi's `renderResult` draws the nested calls from `result.details.calls` for a *partial*
        // result too (`renderer.js:70-140`): a running script's `onUpdate` snapshot carries the
        // call list in its `details` (`execute.js:445-447,463-474`), so the row shows the running
        // call before the tool has a result of its own. The snapshot's output is suppressed
        // (`options.isPartial`, `renderer.js:116-118`), so the empty result is the whole of it.
        if (res) |r| {
            try codemodeBody(b, a, r);
        } else if (a.details_json != null) {
            try codemodeBody(b, a, .{});
        }
        return;
    }

    // write renders the content of the call, not the result.
    if (kind == .write) {
        if (res) |r| {
            if (r.is_err and r.output.len != 0) {
                try b.beginBody();
                try b.put(trimTrailingNewlines(r.output), .err);
                return;
            }
        }
        const content = strField(root, "content");
        if (content) |c| {
            if (a.spark_write) {
                try sparkWriteBody(b, c, a.expanded);
            } else {
                try preview(b, kind, trimTrailingNewlines(c), false);
            }
        }
        return;
    }

    const r = res orelse {
        // Still running: Pi's Loader inside the tool box, then the row's
        // running clock (`Elapsed 4.2s`: `toolTimerText` with a partial
        // result, which Pi refreshes from a one-second interval).
        if (kind == .bash) {
            try b.beginBody();
            try b.put("Running... (", .muted);
            try b.put("esc", .dim);
            try b.put(" to cancel)", .muted);
            var timer_buf: [shared.timer_buf_len]u8 = undefined;
            const timer = shared.toolTimerText(&timer_buf, .{
                .started_at_ms = a.started_ms,
                .now_ms = a.now_ms,
                .is_partial = true,
            });
            if (timer) |line| {
                try b.beginBody();
                try b.put(line, .muted);
            }
        }
        return;
    };

    if (kind == .edit) {
        if (try diffLines(b, r)) return;
        if (r.output.len != 0) try preview(b, kind, r.output, a.expanded);
        return;
    }

    // Juice P-3: a finished shell row is one header row. The duration Pi draws
    // on a line of its own (`Took 4.2s`, `toolTimerText`) is appended to the
    // `$ cmd` header as a dim ` · 4.2s` tag, and the body below is indented
    // under it. A running row keeps its running display (above), and the user's
    // own `!command` row is Pi's `BashExecutionComponent` (`bashExecution`).
    if (kind == .bash) {
        // `toolTimerText`'s own reading, without its `Took`/`Elapsed` label: the
        // recorded duration wins over the row's clock, exactly as there.
        const ms: ?i64 = if (a.duration_ms) |d| d else if (a.started_ms) |s| a.now_ms - s else null;
        if (ms) |elapsed| {
            var dur_buf: [shared.timer_buf_len]u8 = undefined;
            const dur = shared.formatToolDuration(&dur_buf, elapsed);
            try b.put(" ", .dim);
            try b.put("\u{00b7}", .dim);
            try b.put(" ", .dim);
            try b.put(dur, .dim);
        }
        b.pad = 2;
    }

    // P23/R-02b: `fetch_content`'s single-URL row is the package's `renderResult` (`index.ts:2831-2865`),
    // whose status line carries the `[N images]` badge.
    if (kind == .fetch_content and try fetchContentBody(b, a, r)) return;

    // read shows nothing while collapsed unless the result failed.
    if (kind == .read and !a.expanded and !r.is_err) return;

    const text = trimTrailingNewlines(r.output);
    var wrote_body = false;
    if (text.len != 0) {
        try preview(b, kind, text, a.expanded);
        wrote_body = true;
    }

    if (kind == .bash and r.cancelled) {
        if (wrote_body) try b.newline() else try b.beginBody();
        try b.put("(cancelled)", .warn);
    }
}

// -- fetch_content (P23/R-02b, `index.ts:2790-2875`) ------------------------

/// `fetch_content`'s `renderResult` for the single-URL answer
/// (`index.ts:2831-2865`):
///
///     if (details?.urlCount === 1) {
///         const title = details?.title || "Untitled";
///         const imgCount = details?.imageCount ?? (details?.hasImage ? 1 : 0);
///         const imageBadge = imgCount > 1
///             ? theme.fg("accent", ` [${imgCount} images]`)
///             : imgCount === 1
///                 ? theme.fg("accent", " [image]")
///                 : "";
///         let statusLine = theme.fg("success", title) + theme.fg("muted", ` (${details?.totalChars ?? 0} chars)`) + imageBadge;
///         if (details?.truncated) statusLine += theme.fg("warning", " [truncated]");
///         if (typeof details?.duration === "number") statusLine += theme.fg("muted", ` | ${formatSeconds(Math.floor(details.duration))} total`);
///
/// then, collapsed, the first 200 characters of the result text and, expanded,
/// the `timestamp`/`frames` lines and the first 500 characters (`:2846-2864`).
///
/// Returns false for a row this does not describe - an error, or several URLs
/// (`:2867-2874`) - which the generic preview draws as before.
fn fetchContentBody(b: *Builder, a: Args, r: Result) !bool {
    if (r.is_err) return false;
    const raw = a.details_json orelse return false;
    var parsed = std.json.parseFromSlice(std.json.Value, b.alloc, raw, .{}) catch return false;
    defer parsed.deinit();
    const details = parsed.value;
    if (details != .object) return false;
    const root = details.object;
    if (root.get("error") != null) return false;
    const url_count = root.get("urlCount") orelse return false;
    if (url_count != .integer or url_count.integer != 1) return false;

    const title = blk: {
        const value = root.get("title") orelse break :blk "Untitled";
        if (value != .string or value.string.len == 0) break :blk "Untitled";
        break :blk value.string;
    };
    const total: i64 = blk: {
        const value = root.get("totalChars") orelse break :blk 0;
        break :blk switch (value) {
            .integer => |i| i,
            .float => |f| @intFromFloat(f),
            else => 0,
        };
    };
    const images: i64 = blk: {
        if (root.get("imageCount")) |count| switch (count) {
            .integer => |i| break :blk i,
            .float => |f| break :blk @intFromFloat(f),
            else => {},
        };
        if (root.get("hasImage")) |flag| if (flag == .bool and flag.bool) break :blk 1;
        break :blk 0;
    };

    try b.beginBody();
    try b.put(title, .output); // Pi's `success` colour for the title
    var num: [48]u8 = undefined;
    try b.put(std.fmt.bufPrint(&num, " ({d} chars)", .{total}) catch "", .muted);
    if (images > 1) {
        var badge: [48]u8 = undefined;
        try b.put(std.fmt.bufPrint(&badge, " [{d} images]", .{images}) catch "", .path);
    } else if (images == 1) {
        try b.put(" [image]", .path);
    }
    if (root.get("truncated")) |flag| if (flag == .bool and flag.bool) try b.put(" [truncated]", .warn);
    if (jsonNumber(details, "duration")) |seconds| {
        var clock: [32]u8 = undefined;
        try b.put(" | ", .muted);
        try b.put(clockText(&clock, seconds), .muted);
        try b.put(" total", .muted);
    }

    const text = trimTrailingNewlines(r.output);
    if (!a.expanded) {
        const brief = clipText(text, 200);
        if (brief.len != 0) {
            try b.newline();
            try b.put(brief, .dim);
            if (brief.len != text.len) try b.put("...", .dim);
        }
        return true;
    }
    if (strField(details, "timestamp")) |stamp| {
        try b.newline();
        try b.put("  timestamp: ", .dim);
        try b.put(stamp, .dim);
    }
    if (jsonNumber(details, "frames")) |frames| {
        var count_buf: [40]u8 = undefined;
        try b.newline();
        try b.put("  frames: ", .dim);
        try b.put(std.fmt.bufPrint(&count_buf, "{d}", .{frames}) catch "", .dim);
    }
    const body_text = clipText(text, 500);
    if (body_text.len != 0) {
        try b.newline();
        try b.put(body_text, .dim);
        if (body_text.len != text.len) try b.put("...", .dim);
    }
    return true;
}

/// `text.slice(0, max)` on a UTF-8 boundary: the caller appends the `...`.
fn clipText(text: []const u8, max: usize) []const u8 {
    if (text.len <= max) return text;
    var end = max;
    while (end > 0 and (text[end] & 0xC0) == 0x80) end -= 1;
    return text[0..end];
}

/// `formatSeconds(Math.floor(seconds))`: `M:SS`, or `H:MM:SS` past an hour.
fn clockText(buffer: *[32]u8, seconds: f64) []const u8 {
    const whole = if (std.math.isFinite(seconds) and seconds > 0) seconds else 0;
    const total: u64 = @intFromFloat(@floor(whole));
    const hours = total / 3600;
    const minutes = (total % 3600) / 60;
    const secs = total % 60;
    if (hours > 0) return std.fmt.bufPrint(buffer, "{d}:{d:0>2}:{d:0>2}", .{ hours, minutes, secs }) catch "";
    return std.fmt.bufPrint(buffer, "{d}:{d:0>2}", .{ minutes, secs }) catch "";
}

// -- the user's `!command` (Pi's `BashExecutionComponent`) -------------------
/// `PREVIEW_LINES` (`bash-execution.js:15`): the output lines a collapsed row shows.
const BASH_EXECUTION_PREVIEW_LINES: usize = 20;

/// Pi's `BashExecutionComponent`: the user's own `!command`/`!!command`.
///
/// `updateDisplay` (`bash-execution.js:105-186`): the `$ command` header, then the output muted,
/// then — while it runs — the Loader (`⠋ Running... (escape/ctrl+c to cancel)`), or, when it is
/// done, the status parts: the collapsed-preview hint, `(cancelled)` and `(exit N)`. There is no
/// timer line: this is not a tool row.
fn bashExecution(alloc: std.mem.Allocator, a: Args) !Render {
    var b = Builder{ .alloc = alloc };
    errdefer b.deinit();
    // `const borderColor = (str) => theme.fg(this.colorKey, str);` (`bash-execution.js:38`): the
    // rules and the Loader's spinner are the row's colour key plain; only the header takes the
    // `theme.bold` (`:151`).
    const key: Role = if (a.exclude_from_context) .dim else .bash_rule;
    const head_role: Role = if (a.exclude_from_context) .dim_header else .bash_mode;

    try b.newline(); // the Spacer(1) above the component
    // `this.addChild(new DynamicBorder(borderColor))`: one full-width `─` row above the content and
    // one below it (`dynamic-border.js:20-22`), in the row's own colour key.
    // The header line starts under the rule; a render with no known width draws no rule and so has
    // no line to end either.
    if (try bashRule(&b, a.width, key)) try b.newline();
    // `new Text(theme.fg(this.colorKey, theme.bold(`$ ${this.command}`)), this.outputPad, 0)`
    // (`bash-execution.js:151`): `outputPad` is the `Text`'s `paddingX` (`text.js:70-80`), the one
    // column every part of pi's rows starts in (`interactive-mode.js:5848` passes
    // `getOutputPad()`); the `DynamicBorder` rules still span the whole width.
    try bashPad(&b, a.output_pad);
    try b.put("$ ", head_role);
    try b.put(a.args_json, head_role);

    const output = if (a.result) |r| trimTrailingNewlines(r.output) else "";
    const available = lineCount(output);
    const shown = @min(BASH_EXECUTION_PREVIEW_LINES, available);
    // `previewLogicalLines = availableLines.slice(-PREVIEW_LINES)`; the collapsed row keeps the
    // tail, and the hint counts what that left out even when the row is expanded.
    const hidden = available - shown;

    if (output.len != 0) {
        try b.beginBody();
        if (a.expanded) {
            try b.putLinesRolePad(output, available, true, .muted, a.output_pad);
        } else {
            try b.putLinesRolePad(output, shown, false, .muted, a.output_pad);
        }
    }

    if (a.result == null) {
        // `this.contentContainer.addChild(this.loader)`: the Loader's own Text starts with a blank
        // line (`loader.js` `render()` returns `["", ...]`).
        try b.beginBody();
        // The Loader is a `Text` of its own whose `paddingX` is always 1 (`loader.js:28-31`,
        // `super("", 1, 0)`), not the row's `outputPad`.
        try bashPad(&b, 1);
        var spin_buf: [4]u8 = undefined;
        try b.put(spin.utf8(a.spin, &spin_buf), key);
        try b.put(" Running... (", .muted);
        try b.put("escape/ctrl+c", .dim);
        try b.put(" to cancel)", .muted);
        // Pi's component ends with the bottom `DynamicBorder` (`bash-execution.js:49-58`): the
        // rule closes the loader's line and is the row's last line.
        try bashBottomRule(&b, a.width, key);
        return b.finish();
    }

    var wrote_any = false;
    if (hidden > 0) {
        try bashStatusLine(&b, a.output_pad, true);
        if (a.expanded) {
            try b.put("(", .muted);
            try b.put("ctrl+o", .dim);
            try b.put(" to collapse)", .muted);
        } else {
            try b.put("... (", .muted);
            var num: [24]u8 = undefined;
            try b.put(std.fmt.bufPrint(&num, "{d} more lines,", .{hidden}) catch "", .muted);
            try b.put(" ", .muted);
            try b.put("ctrl+o", .dim);
            try b.put(" to expand)", .muted);
        }
        wrote_any = true;
    }
    if (a.result.?.cancelled) {
        try bashStatusLine(&b, a.output_pad, !wrote_any);
        try b.put("(cancelled)", .warn);
        wrote_any = true;
    } else if (a.exit_code) |code| {
        if (code != 0) {
            try bashStatusLine(&b, a.output_pad, !wrote_any);
            var num: [32]u8 = undefined;
            try b.put(std.fmt.bufPrint(&num, "(exit {d})", .{code}) catch unreachable, .err);
            wrote_any = true;
        }
    }
    // `if (wasTruncated && this.fullOutputPath) statusParts.push(theme.fg("warning",
    // \`Output truncated. Full output: ${this.fullOutputPath}\`));` (`bash-execution.js:180-186`): the
    // last status part, so the user can read what the row was not allowed to keep.
    if (a.full_output_path) |path| {
        try bashStatusLine(&b, a.output_pad, !wrote_any);
        try b.put("Output truncated. Full output: ", .warn);
        try b.put(path, .warn);
    }
    // The bottom rule closes the last status line and the row itself (`bash-execution.js:49-58`):
    // nothing follows it, so there is no blank row after the rule.
    try bashBottomRule(&b, a.width, key);
    return b.finish();
}

/// The row's last line: the line break after the last content line and Pi's bottom
/// `DynamicBorder`. Pi's component ends with the rule, so nothing follows it; a render with no
/// known width draws neither the rule nor a line break after the content.
fn bashBottomRule(b: *Builder, width: ?usize, role: Role) !void {
    const w = width orelse return;
    if (w == 0) return;
    try b.newline();
    _ = try bashRule(b, w, role);
}

/// Pi's `Text(..., this.outputPad, 0)` left margin (`pi-tui/dist/components/text.js:70-80`):
/// `outputPad` spaces before every line of the content container.
fn bashPad(b: *Builder, pad: u8) !void {
    var i: u8 = 0;
    while (i < pad) : (i += 1) try b.put(" ", null);
}

/// The first line of a status part. Pi joins the status parts into one `Text` that starts with a
/// newline (`new Text(`\n${statusParts.join("\n")}`, this.outputPad, 0)`, `bash-execution.js:171-186`),
/// so the first part opens the blank line below the output and every later one starts a line, each
/// with the row's padding.
fn bashStatusLine(b: *Builder, pad: u8, first: bool) !void {
    if (first) try b.beginBody() else try b.newline();
    try bashPad(b, pad);
}

/// Pi's `DynamicBorder` (`components/dynamic-border.js:20-22`): `[this.color("─".repeat(Math.max(1,
/// width)))]`, the full width of the component in the row's colour key. Writes the rule and leaves
/// the line open - the caller after the top rule starts the header line - and returns whether a rule
/// was written: the bottom rule is the last thing in the row (Pi's component ends there, so no blank
/// row follows it). Without a known width (a text-only render, where the caller has no terminal)
/// there is no width to fill, and no rule is drawn at all.
fn bashRule(b: *Builder, width: ?usize, role: Role) !bool {
    const w = width orelse return false;
    if (w == 0) return false;
    const start = b.text.items.len;
    var i: usize = 0;
    while (i < w) : (i += 1) try b.text.appendSlice(b.alloc, "─");
    try b.spans.append(b.alloc, .{ .start = start, .end = b.text.items.len, .role = role });
    return true;
}

// -- codemode (`extensions/codemode/renderer.js`) ---------------------------


/// `CODE_PREVIEW_LINES` (`renderer.js:20`): the script lines a collapsed row shows.
const CODE_PREVIEW_LINES: usize = 10;
/// `CALL_PREVIEW_COUNT` (`renderer.js:21`): the nested calls a collapsed row shows, from the end.
const CALL_PREVIEW_COUNT: usize = 8;
/// `OUTPUT_PREVIEW_LINES` (`renderer.js:22`): the script output lines a collapsed row shows.
const OUTPUT_PREVIEW_LINES: usize = 5;
/// `COLLAPSED_ARGS_CHARS` (`renderer.js:23`): the longest argument preview of a call line.
const COLLAPSED_ARGS_CHARS: usize = 80;

/// The result half of Pi's codemode row (`renderResult`, `renderer.js:70-140`): the nested calls
/// with their status and duration, the output without Pi's header, and the timer.
fn codemodeBody(b: *Builder, a: Args, r: Result) !void {
    var parsed: ?std.json.Parsed(std.json.Value) = null;
    if (a.details_json) |raw| parsed = std.json.parseFromSlice(std.json.Value, b.alloc, raw, .{}) catch null;
    defer if (parsed) |*p| p.deinit();
    const root: ?std.json.Value = if (parsed) |p| p.value else null;
    const calls: []const std.json.Value = blk: {
        const value = root orelse break :blk &.{};
        if (value != .object) break :blk &.{};
        const field = value.object.get("calls") orelse break :blk &.{};
        if (field != .array) break :blk &.{};
        break :blk field.array.items;
    };

    if (calls.len != 0) {
        // Collapsed, only the last eight calls are shown, with Pi's hint naming the ones hidden;
        // expanded, every call is.
        const start = if (a.expanded or calls.len <= CALL_PREVIEW_COUNT) 0 else calls.len - CALL_PREVIEW_COUNT;
        try b.beginBody();
        if (start != 0) {
            // Pi's earlier-calls hint has no `more`: `... (2 earlier calls, ctrl+o to expand)`.
            try b.put("... (", .muted);
            var hidden_buf: [48]u8 = undefined;
            try b.put(std.fmt.bufPrint(&hidden_buf, "{d} earlier calls,", .{start}) catch "", .muted);
            try b.put(" ", .muted);
            try b.put("ctrl+o", .dim);
            try b.put(" to expand)", .muted);
            try b.newline();
        }
        for (calls[start..], 0..) |call, index| {
            if (index != 0) try b.newline();
            try formatCall(b, call, a.expanded);
        }
        // Pi's total counts every priced call, including the ones the collapsed row hides.
        var priced: usize = 0;
        var total: f64 = 0;
        for (calls) |call| {
            if (jsonNumber(call, "cost")) |cost| {
                priced += 1;
                total += cost;
            }
        }
        if (priced > 1) {
            var total_buf: [32]u8 = undefined;
            var cost_buf: [32]u8 = undefined;
            try b.newline();
            try b.put(std.fmt.bufPrint(&total_buf, "Model calls: {s}", .{formatCost(&cost_buf, total)}) catch "", .muted);
        }    }

    // Drop the `Script completed\nWall time … seconds\nOutput:\n` header; rejected input (an
    // invalid `@options` line) has none.
    //
    // `options.isPartial` suppresses the output entirely (`renderer.js:116-118`): a running script
    // has no result text yet, and Pi shows only the call lines and the `Elapsed` timer.
    const output = if (a.partial) "" else std.mem.trim(u8, stripScriptHeader(r.output), " \t\r\n");
    if (output.len != 0) {
        const role: Role = if (r.is_err) .err else .output;
        const text = try codemodeDisplay(b.alloc, output);
        defer b.alloc.free(text);
        try b.beginBody();
        if (a.expanded) {
            try b.putLinesRole(text, lineCount(text), true, role);
        } else {
            // `VisualLinePreview({ maxVisualLines: OUTPUT_PREVIEW_LINES, keep: "start" })`: the
            // output is cut by visual lines too — "script output is often one long JSON line"
            // (`renderer.js:122-136`).
            try previewHeadWidth(b, text, OUTPUT_PREVIEW_LINES, "lines", a.width, role);
        }
        // The collapsed preview hides the truncation notice at the end of the text, so Pi names
        // the file the whole run went to. An expanded row shows the notice itself.
        if (!a.expanded) if (jsonString(root, "fullOutputPath")) |path| {
            try b.newline();
            var path_buf: [512]u8 = undefined;
            try b.put(std.fmt.bufPrint(&path_buf, "Full output: {s}", .{path}) catch "", .muted);
        };
    }

    // Pi's `toolTimerText(context, options.isPartial)`: `Took 4.2s` once the result is final,
    // `Elapsed 4.2s` while the script runs (`render-utils.js`, `renderer.js:117`).
    var timer_buf: [shared.timer_buf_len]u8 = undefined;
    const timer = shared.toolTimerText(&timer_buf, .{
        .duration_ms = a.duration_ms,
        .started_at_ms = a.started_ms,
        .now_ms = a.now_ms,
        .is_partial = a.partial,
    });
    if (timer) |line| {
        try b.beginBody();
        try b.put(line, .muted);
    }
}

/// `formatCall` (`renderer.js:52-68`): `✓ name args 12ms`, with the error lines indented when the
/// row is expanded.
fn formatCall(b: *Builder, call: std.json.Value, expanded: bool) !void {
    if (call != .object) return;
    const name = jsonString(call, "name") orelse "";
    const status = jsonString(call, "status") orelse "ok";
    const Icon = struct { text: []const u8, role: Role };
    const icon: Icon = if (std.mem.eql(u8, status, "running"))
        .{ .text = "…", .role = .warn }
    else if (std.mem.eql(u8, status, "ok"))
        .{ .text = "✓", .role = .output }
    else if (std.mem.eql(u8, status, "error"))
        .{ .text = "✗", .role = .err }
    else if (std.mem.eql(u8, status, "cancelled"))
        .{ .text = "⊘", .role = .muted }
    else
        .{ .text = "…", .role = .warn };
    try b.put(icon.text, icon.role);
    try b.put(" ", null);
    try b.put(name, .title);
    if (jsonString(call, "args")) |args| {
        if (args.len != 0) {
            try b.put(" ", null);
            if (!expanded and args.len > COLLAPSED_ARGS_CHARS) {
                try b.put(args[0 .. COLLAPSED_ARGS_CHARS - 3], .muted);
                try b.put("...", .muted);
            } else {
                try b.put(args, .muted);
            }
        }
    }
    if (jsonNumber(call, "durationMs")) |ms| {
        var buf: [24]u8 = undefined;
        try b.put(" ", null);
        try b.put(formatDuration(&buf, ms), .dim);
    }
    if (jsonNumber(call, "cost")) |cost| {
        var buf: [24]u8 = undefined;
        try b.put(" ", null);
        try b.put(formatCost(&buf, cost), .dim);
    }
    if (expanded) if (jsonString(call, "error")) |message| {
        var it = std.mem.splitScalar(u8, message, '\n');
        while (it.next()) |line| {
            try b.newline();
            try b.put("    ", null);
            try b.put(line, .err);
        }
    };
}

/// `formatDuration` (`renderer.js:32-37`): whole milliseconds below a second, one decimal above.
fn formatDuration(buf: []u8, ms: f64) []const u8 {
    if (ms < 1000) return std.fmt.bufPrint(buf, "{d}ms", .{@as(i64, @intFromFloat(@round(ms)))}) catch "";
    return std.fmt.bufPrint(buf, "{d:.1}s", .{ms / 1000}) catch "";
}

/// `formatCost` (`renderer.js:39-44`): cents for larger amounts, two significant digits for the
/// fractions of a cent a classifier call costs. pz has no model usage yet (plan finding F8), so
/// this only drives the shared `Model calls:` rule.
fn formatCost(buf: []u8, cost: f64) []const u8 {
    if (cost >= 0.01) return std.fmt.bufPrint(buf, "${d:.2}", .{cost}) catch "";
    return std.fmt.bufPrint(buf, "${d:.4}", .{cost}) catch "";
}

/// `replaceTabs(code.replace(/\r/g, "").trimEnd())` (`render-utils.js`): Pi shows the script and
/// its output with carriage returns dropped, tabs as three spaces and no trailing whitespace.
fn codemodeDisplay(a: std.mem.Allocator, text: []const u8) ![]u8 {
    const trimmed = std.mem.trimEnd(u8, text, " \t\r\n");
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(a);
    for (trimmed) |c| switch (c) {
        '\r' => {},
        '\t' => try out.appendSlice(a, "   "),
        else => try out.append(a, c),
    };
    return out.toOwnedSlice(a);
}

/// `VisualLinePreview({ maxVisualLines, keep: "start", formatHint: expandHint })` at an unknown
/// width: the head of the text by logical lines, then Pi's hint naming the hidden ones. pz's row has
/// no width when it is rendered outside a terminal (a unit test, a transcript that has not drawn a
/// frame yet); the transcript hands the frame's width to `Args.width` and gets Pi's visual cut.
fn previewHeadWidth(b: *Builder, text: []const u8, max: usize, noun: []const u8, width: ?usize, role: Role) !void {
    if (width) |w| {
        if (w != 0) {
            const cut = wrap.truncateToVisualLines(text, max, w);
            // `cachedLines = [...lines, hint]`: the kept rows, then the hint on its own row. The
            // kept prefix may end mid-line (that is the last visual row) and keeps its trailing
            // newline only when the next row is hidden.
            const kept = std.mem.trimEnd(u8, cut.kept, "\n");
            try b.putRole(kept, role);
            if (cut.hidden > 0) {
                try b.newline();
                try expandHintWidth(b, cut.hidden, noun, w);
            }
            return;
        }
    }
    const count = lineCount(text);
    const shown = @min(max, count);
    try b.putLinesRole(text, shown, true, role);
    if (count > shown) {
        try b.newline();
        try expandHint(b, count - shown, noun);
    }
}

/// `expandHint` (`renderer.js:25-27`): `... (2 more lines,` + the key hint + `)`.
fn expandHint(b: *Builder, hidden: usize, noun: []const u8) !void {
    try expandHintWidth(b, hidden, noun, null);
}

/// `truncateToWidth(formatHint(hidden), width, "...")` (`visual-truncate.js:51`): the hint, cut to
/// the terminal's width. Only a hint wider than the terminal loses its key-hint colouring, because
/// the cut is written as one muted run.
fn expandHintWidth(b: *Builder, hidden: usize, noun: []const u8, width: ?usize) !void {
    if (width) |w| {
        var plain_buf: [96]u8 = undefined;
        const plain = std.fmt.bufPrint(&plain_buf, "... ({d} more {s}, ctrl+o to expand)", .{ hidden, noun }) catch "";
        if (plain.len != 0 and !fits(plain, w)) {
            const cut = try wrap.truncateToWidth(b.alloc, plain, w);
            defer b.alloc.free(cut);
            try b.put(cut, .muted);
            return;
        }
    }
    try b.put("... (", .muted);
    var buf: [64]u8 = undefined;
    try b.put(std.fmt.bufPrint(&buf, "{d} more {s},", .{ hidden, noun }) catch "", .muted);
    try b.put(" ", .muted);
    try b.put("ctrl+o", .dim);
    try b.put(" to expand)", .muted);
}

/// Whether `text` fits in `width` columns.
fn fits(text: []const u8, width: usize) bool {
    return wrap.strwidth(text) <= width;
}

/// `SCRIPT_HEADER` (`renderer.js:24`): `/^Script (completed|failed)\nWall time [\d.]+ seconds\nOutput:\n/`.
fn stripScriptHeader(text: []const u8) []const u8 {
    var rest: []const u8 = undefined;
    if (std.mem.startsWith(u8, text, "Script completed\n")) {
        rest = text["Script completed\n".len..];
    } else if (std.mem.startsWith(u8, text, "Script failed\n")) {
        rest = text["Script failed\n".len..];
    } else return text;
    if (!std.mem.startsWith(u8, rest, "Wall time ")) return text;
    rest = rest["Wall time ".len..];
    var i: usize = 0;
    while (i < rest.len and (std.ascii.isDigit(rest[i]) or rest[i] == '.')) : (i += 1) {}
    if (i == 0) return text;
    rest = rest[i..];
    if (!std.mem.startsWith(u8, rest, " seconds\nOutput:\n")) return text;
    return rest[" seconds\nOutput:\n".len..];
}

fn lineCount(text: []const u8) usize {
    var count: usize = 1;
    for (text) |c| {
        if (c == '\n') count += 1;
    }
    return count;
}

fn jsonString(root: ?std.json.Value, key: []const u8) ?[]const u8 {
    const value = root orelse return null;
    if (value != .object) return null;
    const field = value.object.get(key) orelse return null;
    return if (field == .string) field.string else null;
}

fn jsonNumber(call: std.json.Value, key: []const u8) ?f64 {
    if (call != .object) return null;
    const field = call.object.get(key) orelse return null;
    return switch (field) {
        .integer => |number| @floatFromInt(number),
        .float => |number| number,
        else => null,
    };
}

fn preview(b: *Builder, kind: Kind, text: []const u8, expanded: bool) !void {
    const max = previewLines(kind);
    var count: usize = 1;
    for (text) |c| {
        if (c == '\n') count += 1;
    }
    const shown = if (expanded) count else @min(max, count);
    const hidden = count - shown;
    try b.beginBody();
    // UX-21: a tail preview puts Pi's hint *above* the lines it kept.
    // `VisualLinePreview.render` (`visual-truncate.js:68-70`):
    // `this.cachedLines = keep === "start" ? [...lines, hint] : [hint, ...lines]`, and the bash
    // renderer uses `keep: "end"` (`renderers/bash.js:49-56`), so a collapsed bash result reads
    // `... (2 earlier lines, ctrl+o to expand)` and then the five lines it kept.
    if (keepTail(kind) and !expanded and hidden > 0) {
        try earlierHint(b, hidden);
        try b.newline();
        try b.putLines(text, shown, false);
        return;
    }
    if (expanded or keepTail(kind)) {
        try b.putLines(text, shown, false);
    } else {
        try b.putLines(text, shown, true);
    }
    if (hidden > 0) {
        try b.newline();
        if (keepTail(kind)) {
            try b.put("... (", .muted);
            var num: [24]u8 = undefined;
            try b.put(std.fmt.bufPrint(&num, "{d} earlier lines,", .{hidden}) catch "", .muted);
        } else if (kind == .write) {
            var num: [48]u8 = undefined;
            try b.put(std.fmt.bufPrint(&num, "... ({d} more lines, {d} total,", .{ hidden, count }) catch "", .muted);
        } else {
            var num: [24]u8 = undefined;
            try b.put(std.fmt.bufPrint(&num, "... ({d} more lines,", .{hidden}) catch "", .muted);
        }
        try b.put(" ", .muted);
        try b.put("ctrl+o", .dim);
        try b.put(" to expand)", .muted);
    }
}

/// `... (N earlier lines,` + the `ctrl+o` key hint + `)`: the hint of a tail preview
/// (`renderers/bash.js:55-57`).
fn earlierHint(b: *Builder, hidden: usize) !void {
    try b.put("... (", .muted);
    var num: [24]u8 = undefined;
    try b.put(std.fmt.bufPrint(&num, "{d} earlier lines,", .{hidden}) catch "", .muted);
    try b.put(" ", .muted);
    try b.put("ctrl+o", .dim);
    try b.put(" to expand)", .muted);
}

/// The `write` body of the owner's `pi-spark` package: the tail of the
/// content, with the count of the hidden lines above it
/// (`formatWriteCall`, `src/features/write/index.ts:116-131`).
///
/// The package writes the omission line first and the preview below it, so
/// the count of the hidden lines is above the preview.
fn sparkWriteBody(b: *Builder, content: []const u8, expanded: bool) !void {
    const normalized = try spark_write.normalize(b.alloc, content);
    defer b.alloc.free(normalized);
    const text = spark_write.trimTrailingEmptyLines(normalized);
    const t = spark_write.tail(text, expanded);
    try b.beginBody();
    if (t.hidden > 0) {
        var num: [64]u8 = undefined;
        try b.put(spark_write.omissionText(&num, t.hidden, t.total), .muted);
        try b.put(" ", .muted);
        try b.put("ctrl+o", .dim);
        try b.put(" to expand)", .muted);
        try b.newline();
    }
    try b.putLines(text, t.total - t.hidden, false);
}

/// edit: Pi renders `result.details.diff` with diff colours. The diff travels
/// in the tool result's details JSON; without one the output is shown as text.
///
/// Juice P-11: only the `+`/`-` gutter cell takes the diff role
/// (`toolDiffAdded`/`toolDiffRemoved`); the line's text keeps the block's normal
/// colour and a context line is plain, so a repaint touches two cells per row
/// instead of the whole row. The file headers and the hunk line stay muted.
fn diffLines(b: *Builder, r: Result) !bool {
    const diff = r.diff orelse return false;
    const text = trimTrailingNewlines(diff);
    if (text.len == 0) return false;
    try b.beginBody();
    var it = std.mem.splitScalar(u8, text, '\n');
    var first = true;
    while (it.next()) |line| {
        if (!first) try b.newline();
        first = false;
        const role: ?Role = if (line.len == 0)
            null
        else switch (line[0]) {
            '+' => if (std.mem.startsWith(u8, line, "+++")) Role.muted else .diff_add,
            '-' => if (std.mem.startsWith(u8, line, "---")) Role.muted else .diff_rm,
            '@' => .muted,
            else => null,
        };
        if (role != null and role.? != .muted) {
            // The gutter cell, then the rest of the line in the normal colour.
            try b.put(line[0..1], role);
            try b.put(line[1..], null);
        } else {
            try b.put(line, role);
        }
    }
    return true;
}

fn trimTrailingNewlines(text: []const u8) []const u8 {
    return std.mem.trimEnd(u8, text, "\n");
}

// -- JSON helpers -----------------------------------------------------------

fn strField(root: ?std.json.Value, key: []const u8) ?[]const u8 {
    const value = root orelse return null;
    switch (value) {
        .object => |o| {
            const field = o.get(key) orelse return null;
            return switch (field) {
                .string => |s| s,
                else => null,
            };
        },
        else => return null,
    }
}

fn intField(root: ?std.json.Value, key: []const u8) ?i64 {
    const value = root orelse return null;
    switch (value) {
        .object => |o| {
            const field = o.get(key) orelse return null;
            return switch (field) {
                .integer => |i| i,
                .float => |f| @intFromFloat(f),
                else => null,
            };
        },
        else => return null,
    }
}

pub const Builder = struct {
    alloc: std.mem.Allocator,
    text: std.ArrayListUnmanaged(u8) = .empty,
    spans: std.ArrayListUnmanaged(Span) = .empty,
    /// Columns of indent before every line written from now on (juice P-3: the
    /// body of a finished shell row sits under its `$ cmd` header). The pad is
    /// written when a line's first content arrives, so an empty row stays
    /// empty and the block's last row keeps no trailing blanks.
    pad: u8 = 0,

    pub fn deinit(self: *Builder) void {
        self.text.deinit(self.alloc);
        self.spans.deinit(self.alloc);
    }

    pub fn newline(self: *Builder) !void {
        try self.text.append(self.alloc, '\n');
    }

    /// Terminate the header line and open the blank line Pi puts between the
    /// header and the result body (its Box padding + Spacer(1)).
    fn beginBody(self: *Builder) !void {
        try self.newline();
        try self.newline();
    }

    pub fn put(self: *Builder, s: []const u8, role: ?Role) !void {
        if (s.len == 0) return;
        if (self.pad != 0 and (self.text.items.len == 0 or self.text.items[self.text.items.len - 1] == '\n')) {
            try self.text.appendNTimes(self.alloc, ' ', self.pad);
        }
        const start = self.text.items.len;
        try self.text.appendSlice(self.alloc, s);
        if (role) |r| try self.spans.append(self.alloc, .{ .start = start, .end = self.text.items.len, .role = r });
    }

    /// Write a multi-line run (a whole preview block) with one role, without splitting it into
    /// lines first: a visual-line cut may end mid-line, and its newlines are part of the row.
    fn putRole(self: *Builder, s: []const u8, role: Role) !void {
        return self.put(s, role);
    }

    /// Write `count` lines of `text`, from the head or the tail.
    fn putLines(self: *Builder, text: []const u8, count: usize, from_head: bool) !void {
        try self.putLinesRole(text, count, from_head, .output);
    }

    /// `putLines`, with the role the row paints the lines (Pi's `toolOutput` for output, `error`
    /// for a failed script, `toolOutput` for a script's source).
    fn putLinesRole(self: *Builder, text: []const u8, count: usize, from_head: bool, role: Role) !void {
        return self.putLinesRolePad(text, count, from_head, role, 0);
    }

    /// `putLinesRole`, with `pad` spaces before each line: Pi's `Text(..., paddingX, 0)` margin
    /// (`pi-tui/dist/components/text.js:70-80`).
    pub fn putLinesRolePad(self: *Builder, text: []const u8, count: usize, from_head: bool, role: Role, pad: u8) !void {
        if (count == 0) return;
        var all: usize = 1;
        for (text) |c| {
            if (c == '\n') all += 1;
        }
        const skip = if (from_head) 0 else all - count;
        var it = std.mem.splitScalar(u8, text, '\n');
        var idx: usize = 0;
        var written: usize = 0;
        while (it.next()) |line| : (idx += 1) {
            if (idx < skip) continue;
            if (written > 0) try self.newline();
            var i: u8 = 0;
            while (i < pad) : (i += 1) try self.put(" ", null);
            try self.put(line, role);
            written += 1;
            if (written == count) break;
        }
    }

    fn putLimit(self: *Builder, root: ?std.json.Value) !void {
        const limit = intField(root, "limit") orelse return;
        var buf: [32]u8 = undefined;
        try self.put(std.fmt.bufPrint(&buf, " limit {d}", .{limit}) catch "", .output);
    }

    fn finish(self: *Builder) !Render {
        const text = try self.text.toOwnedSlice(self.alloc);
        errdefer self.alloc.free(text);
        const spans = try self.spans.toOwnedSlice(self.alloc);
        self.text = .empty;
        self.spans = .empty;
        return .{ .text = text, .spans = spans };
    }
};

// -- tests ------------------------------------------------------------------

test "CM9-visual: the script and output previews are cut by visual lines at the row's width" {
    // Pi 1.4.0 `extensions/codemode/renderer.js:104-113,122-136`: both previews are a
    // `VisualLinePreview`, i.e. `truncateToVisualLines(text, max, width)` — the text is rendered at
    // the terminal width and the *wrapped rows* are counted, so one long line can use up the whole
    // preview. pz counted logical lines until CM-9, which showed a 60-line script's worth of rows
    // for one minified JSON line.
    const a = testing.allocator;

    // A 12-logical-line script whose first line is 300 columns wide: 6 visual rows at width 50,
    // plus 11 short lines = 17 visual rows for a 10-row preview.
    var script: std.ArrayList(u8) = .empty;
    defer script.deinit(a);
    try script.appendNTimes(a, 'a', 300);
    for (0..11) |i| {
        var line_buf: [32]u8 = undefined;
        try script.appendSlice(a, try std.fmt.bufPrint(&line_buf, "\nscript_line_{d}", .{i + 1}));
    }
    // The JSON-escaped `code` the call carries.
    var code_json: std.ArrayList(u8) = .empty;
    defer code_json.deinit(a);
    try code_json.append(a, '"');
    for (script.items) |c| switch (c) {
        '\n' => try code_json.appendSlice(a, "\\n"),
        '"' => try code_json.appendSlice(a, "\\\""),
        '\\' => try code_json.appendSlice(a, "\\\\"),
        else => try code_json.append(a, c),
    };
    try code_json.append(a, '"');
    const args_json = try std.fmt.allocPrint(a, "{{\"code\":{s}}}", .{code_json.items});
    defer a.free(args_json);

    // Without a width the row counts logical lines, exactly as before CM-9: ten of the twelve.
    const logical = try renderText(a, .{ .name = "codemode", .args_json = args_json });
    defer a.free(logical);
    try testing.expect(std.mem.indexOf(u8, logical, "... (2 more lines, ctrl+o to expand)") != null);
    try testing.expect(std.mem.indexOf(u8, logical, "script_line_9") != null);
    try testing.expect(std.mem.indexOf(u8, logical, "script_line_10") == null);

    // At width 50 the 300-column first line alone is six rows: four script lines fit beside it,
    // and the hint counts the seven *visual* rows it hid.
    const visual = try renderText(a, .{ .name = "codemode", .args_json = args_json, .width = 50 });
    defer a.free(visual);
    try testing.expect(std.mem.indexOf(u8, visual, "... (7 more lines, ctrl+o to expand)") != null);
    try testing.expect(std.mem.indexOf(u8, visual, "script_line_4") != null);
    try testing.expect(std.mem.indexOf(u8, visual, "script_line_5") == null);

    // The output preview is cut the same way (`OUTPUT_PREVIEW_LINES = 5`): a 300-column single-line
    // result is six rows at width 50, so five rows are shown and one is hidden.
    var filler: [300]u8 = undefined;
    @memset(&filler, 'o');
    const long_output = try std.fmt.allocPrint(
        a,
        "Script completed\nWall time 0.1 seconds\nOutput:\n{s}",
        .{filler},
    );
    defer a.free(long_output);
    const out_args = "{\"code\":\"return 1\"}";
    const logical_out = try renderText(a, .{
        .name = "codemode",
        .args_json = out_args,
        .result = .{ .output = long_output },
    });
    defer a.free(logical_out);
    // One logical line fits, so the old row shows the whole 300-column result and no hint.
    try testing.expect(std.mem.indexOf(u8, logical_out, "... (") == null);
    const visual_out = try renderText(a, .{
        .name = "codemode",
        .args_json = out_args,
        .result = .{ .output = long_output },
        .width = 50,
    });
    defer a.free(visual_out);
    try testing.expect(std.mem.indexOf(u8, visual_out, "... (1 more lines, ctrl+o to expand)") != null);
    try testing.expect(std.mem.indexOf(u8, visual_out, "Script completed") == null);

    // The hint itself is cut to the terminal's width (`truncateToWidth(hint, width, "...")`): at 20
    // columns it cannot fit, so it ends in an ellipsis instead of naming the key.
    const narrow = try renderText(a, .{ .name = "codemode", .args_json = args_json, .width = 20 });
    defer a.free(narrow);
    try testing.expect(std.mem.indexOf(u8, narrow, "... (") != null);
    try testing.expect(std.mem.indexOf(u8, narrow, "line...") != null);
    try testing.expect(std.mem.indexOf(u8, narrow, "to expand)") == null);
}

const testing = std.testing;

fn roleAt(spans: []const Span, pos: usize) Role {
    for (spans) |s| {
        if (pos >= s.start and pos < s.end) return s.role;
    }
    return .output;
}

fn renderText(alloc: std.mem.Allocator, a: Args) ![]u8 {
    var r = try render(alloc, a);
    defer r.deinit(alloc);
    return alloc.dupe(u8, r.text);
}

test "PZZ Pi shell replay preserves the full imported exit status" {
    const a = std.testing.allocator;
    const rendered = try renderText(a, .{
        .name = "bash",
        .args_json = "imported",
        .bash_execution = true,
        .result = .{ .output = "" },
        .exit_code = std.math.minInt(i64),
    });
    defer a.free(rendered);
    try std.testing.expectEqualStrings("\n $ imported\n\n (exit -9223372036854775808)", rendered);
}

test "tool view: bash header and 5-line tail preview" {
    const a = testing.allocator;
    const out = try renderText(a, .{
        .name = "bash",
        .args_json = "{\"command\":\"seq 1 9\"}",
        .result = .{ .output = "1\n2\n3\n4\n5\n6\n7\n8\n9\n" },
        .started_ms = 1000,
        .now_ms = 1040,
    });
    defer a.free(out);
    try testing.expectEqualStrings(
        \\
        \\$ seq 1 9 · 0.0s
        \\
        \\  ... (4 earlier lines, ctrl+o to expand)
        \\  5
        \\  6
        \\  7
        \\  8
        \\  9
        \\
    , out);
}

test "UXR2-21 pi-profile puts the earlier-lines hint above the kept tail" {
    // Pi 1.4.0 `modes/interactive/components/visual-truncate.js:63-71`:
    //     const hint = truncateToWidth(formatHint(preview.skippedCount), width, "...");
    //     this.cachedLines = keep === "start" ? [...lines, hint] : [hint, ...lines];
    // and the shell renderer is `keep: "end"` (`core/tools/renderers/bash.js:49-56`), so a
    // collapsed bash result prints `... (2 earlier lines, ctrl+o to expand)` and *then* the five
    // lines it kept. The audit's `pz-tool/01-tool-done` had the hint after them.
    const a = testing.allocator;
    const out = try renderText(a, .{
        .name = "bash",
        .args_json = "{\"command\":\"ls -la\"}",
        .result = .{ .output = "a\nb\nc\nd\ne\nf\ng" },
        .started_ms = 1000,
        .now_ms = 1040,
    });
    defer a.free(out);
    const hint_at = std.mem.indexOf(u8, out, "... (2 earlier lines, ctrl+o to expand)") orelse
        return error.TestUnexpectedResult;
    const first_kept = std.mem.indexOf(u8, out, "\n  c\n") orelse return error.TestUnexpectedResult;
    try testing.expect(hint_at < first_kept);
    try testing.expectEqualStrings(
        \\
        \\$ ls -la · 0.0s
        \\
        \\  ... (2 earlier lines, ctrl+o to expand)
        \\  c
        \\  d
        \\  e
        \\  f
        \\  g
        \\
    , out);
}

test "UXR2-47 the ! command view is Pi's BashExecutionComponent" {
    // Pi 1.4.0 `modes/interactive/components/bash-execution.js`:
    //   * `:151` `const header = new Text(theme.fg(this.colorKey, theme.bold(`$ ${this.command}`)), …)`
    //     — no echo of the typed `!command` line, which never becomes a message
    //     (`interactive-mode.js:5848-5876` adds the component instead);
    //   * `:56` the Loader: `new Loader(ui, …, `Running... (${keyText("tui.select.cancel")} to cancel)`)`
    //     and `tui.select.cancel` is `["escape","ctrl+c"]` (`pi-tui/dist/keybindings.js`), so the
    //     running row reads `⠋ Running... (escape/ctrl+c to cancel)`, with no timer line;
    //   * `:158-176` the status parts: `(cancelled)` in `warning`, `(exit N)` in `error`, and the
    //     collapsed-preview hint; a clean exit prints nothing.
    const a = testing.allocator;

    // Running: the header, the loader.
    var spin_buf: [4]u8 = undefined;
    const running = try renderText(a, .{
        .name = "bash",
        .args_json = "sleep 5",
        .bash_execution = true,
        .spin = 2,
    });
    defer a.free(running);
    var want_buf: [160]u8 = undefined;
    const want = try std.fmt.bufPrint(
        &want_buf,
        // UX-47f: Pi's `outputPad` puts the header one column in; the Loader keeps its own fixed
        // `paddingX` of 1 (`loader.js:28-31`, `super("", 1, 0)`).
        "\n $ sleep 5\n\n {s} Running... (escape/ctrl+c to cancel)",
        .{spin.utf8(2, &spin_buf)},
    );
    try testing.expectEqualStrings(want, running);
    try testing.expect(std.mem.indexOf(u8, running, "Took ") == null);
    try testing.expect(std.mem.indexOf(u8, running, "Elapsed ") == null);
    try testing.expect(std.mem.indexOf(u8, running, "esc to cancel") == null);

    // Finished, exit 0: the header and the output, nothing else.
    const done = try renderText(a, .{
        .name = "bash",
        .args_json = "printf 'one\\ntwo\\n'",
        .bash_execution = true,
        .result = .{ .output = "one\ntwo\n" },
        .exit_code = 0,
    });
    defer a.free(done);
    try testing.expectEqualStrings("\n $ printf 'one\\ntwo\\n'\n\n one\n two", done);
    try testing.expect(std.mem.indexOf(u8, done, "Took ") == null);

    // A non-zero exit: `(exit 3)`.
    const failed = try renderText(a, .{
        .name = "bash",
        .args_json = "false",
        .bash_execution = true,
        .result = .{ .output = "" },
        .exit_code = 3,
    });
    defer a.free(failed);
    try testing.expectEqualStrings("\n $ false\n\n (exit 3)", failed);

    // Cancelled: `(cancelled)`, never `(exit …)`.
    const stopped = try renderText(a, .{
        .name = "bash",
        .args_json = "sleep 5",
        .bash_execution = true,
        .result = .{ .output = "", .cancelled = true },
        .exit_code = 143,
    });
    defer a.free(stopped);
    try testing.expectEqualStrings("\n $ sleep 5\n\n (cancelled)", stopped);

    // `!!`: same texts, and the whole row is `dim` (`colorKey = excludeFromContext ? "dim" :
    // "bashMode"`, `bash-execution.js:38`), not the bash-mode colour.
    var dim = try render(a, .{
        .name = "bash",
        .args_json = "true",
        .bash_execution = true,
        .exclude_from_context = true,
        .result = .{ .output = "" },
        .exit_code = 0,
    });
    defer dim.deinit(a);
    try testing.expectEqualStrings("\n $ true", dim.text);
    for (dim.spans) |s| {
        // UX-47e: the header keeps Pi's bold, the rules do not (`:151`).
        try testing.expect(s.role == Role.dim or s.role == Role.dim_header);
    }
    var plain = try render(a, .{
        .name = "bash",
        .args_json = "true",
        .bash_execution = true,
        .result = .{ .output = "" },
        .exit_code = 0,
    });
    defer plain.deinit(a);
    for (plain.spans) |s| {
        try testing.expect(s.role == Role.bash_mode or s.role == Role.bash_rule);
    }

    // More than PREVIEW_LINES (20) lines: the tail of twenty, the count of the rest above them
    // (`updateDisplay`, `bash-execution.js:118-140`).
    var many: std.ArrayListUnmanaged(u8) = .empty;
    defer many.deinit(a);
    for (0..25) |i| {
        var num: [16]u8 = undefined;
        try many.appendSlice(a, try std.fmt.bufPrint(&num, "out {d}\n", .{i + 1}));
    }
    const long = try renderText(a, .{
        .name = "bash",
        .args_json = "seq 1 25",
        .bash_execution = true,
        .result = .{ .output = many.items },
        .exit_code = 0,
    });
    defer a.free(long);
    try testing.expect(std.mem.indexOf(u8, long, "... (5 more lines, ctrl+o to expand)") != null);
    try testing.expect(std.mem.indexOf(u8, long, " out 6\n") != null);
    try testing.expect(std.mem.indexOf(u8, long, "\n out 5\n") == null);
}

test "UXR2-47b the ! command row is framed by Pi's two DynamicBorders" {
    // Pi 1.4.0 `modes/interactive/components/bash-execution.js:49-58`:
    //     // Add spacer
    //     this.addChild(new Spacer(1));
    //     // Top border
    //     this.addChild(new DynamicBorder(borderColor));
    //     // Content container (holds dynamic content between borders)
    //     this.contentContainer = new Container();
    //     this.addChild(this.contentContainer);
    //     // Bottom border
    //     this.addChild(new DynamicBorder(borderColor));
    // and the colour is the row's key, `const borderColor = (str) => theme.fg(this.colorKey, str);`
    // (`:38`): `bashMode` for `!`, `dim` for `!!`. `components/dynamic-border.js:20-22` is
    //     render(width) { return [this.color("─".repeat(Math.max(1, width)))]; }
    // one row as wide as the component, drawn above the header and below the loader/status.
    const a = testing.allocator;

    var rule_buf: [64 * 3]u8 = undefined;
    const rule = dashRule(&rule_buf, 30);

    // Running: the rule, the header, the loader, the rule.
    var want_buf: [256]u8 = undefined;
    var spin_buf: [4]u8 = undefined;
    const want = try std.fmt.bufPrint(
        &want_buf,
        // UX-47f: `outputPad` puts the header and the loader one column in.
        "\n{s}\n $ sleep 5\n\n {s} Running... (escape/ctrl+c to cancel)\n{s}",
        .{ rule, spin.utf8(2, &spin_buf), rule },
    );
    var running = try render(a, .{
        .name = "bash",
        .args_json = "sleep 5",
        .bash_execution = true,
        .width = 30,
        .spin = 2,
    });
    defer running.deinit(a);
    try testing.expectEqualStrings(want, running.text);
    // The rules take the header's colour key, not the muted body colour, and - UX-47e - without
    // the header's bold (`bash-execution.js:38,151`).
    const top_rule = std.mem.indexOf(u8, running.text, rule).?;
    try testing.expectEqual(Role.bash_rule, roleAt(running.spans, top_rule));
    const bottom_rule = std.mem.lastIndexOf(u8, running.text, rule).?;
    try testing.expectEqual(Role.bash_rule, roleAt(running.spans, bottom_rule));

    // Finished with output: the same frame around `$ command` and the body.
    const done_want = try std.fmt.bufPrint(
        &want_buf,
        "\n{s}\n $ printf 'one\\ntwo\\n'\n\n one\n two\n{s}",
        .{ rule, rule },
    );
    var done = try render(a, .{
        .name = "bash",
        .args_json = "printf 'one\\ntwo\\n'",
        .bash_execution = true,
        .width = 30,
        .result = .{ .output = "one\ntwo\n" },
        .exit_code = 0,
    });
    defer done.deinit(a);
    try testing.expectEqualStrings(done_want, done.text);

    // `!!`: the same two rules, in `dim` (`colorKey = excludeFromContext ? "dim" : "bashMode"`).
    var dim_rule_buf: [64 * 3]u8 = undefined;
    const dim_rule = dashRule(&dim_rule_buf, 12);
    const dim_want = try std.fmt.bufPrint(
        &want_buf,
        "\n{s}\n $ true\n{s}",
        .{ dim_rule, dim_rule },
    );
    var dim = try render(a, .{
        .name = "bash",
        .args_json = "true",
        .bash_execution = true,
        .width = 12,
        .exclude_from_context = true,
        .result = .{ .output = "" },
        .exit_code = 0,
    });
    defer dim.deinit(a);
    try testing.expectEqualStrings(dim_want, dim.text);
    for (dim.spans) |s| {
        // UX-47e: the header is `dim_header` (Pi's bold), the rules are plain `dim`.
        try testing.expect(s.role == Role.dim or s.role == Role.dim_header);
    }
}

/// `dashRule`: `"─".repeat(width)`, the row Pi's `DynamicBorder` draws.
fn dashRule(buf: []u8, width: usize) []const u8 {
    const one = "─";
    var i: usize = 0;
    while (i < width) : (i += 1) @memcpy(buf[i * one.len ..][0..one.len], one);
    return buf[0 .. width * one.len];
}

test "tool view: bash expanded shows every line" {
    const a = testing.allocator;
    const out = try renderText(a, .{
        .name = "bash",
        .args_json = "{\"command\":\"seq 1 7\"}",
        .result = .{ .output = "1\n2\n3\n4\n5\n6\n7" },
        .expanded = true,
        .started_ms = 1000,
        .now_ms = 13340,
    });
    defer a.free(out);
    try testing.expect(std.mem.indexOf(u8, out, "... (") == null);
    try testing.expect(std.mem.indexOf(u8, out, "  1\n  2\n  3\n  4\n  5\n  6\n  7") != null);
    try testing.expect(std.mem.indexOf(u8, out, "· 12.3s") != null);
}

test "tool view: read is silent while collapsed and shows ten lines on error" {
    const a = testing.allocator;
    const silent = try renderText(a, .{
        .name = "read",
        .args_json = "{\"path\":\"notes.txt\"}",
        .result = .{ .output = "note 1\nnote 2\n" },
    });
    defer a.free(silent);
    try testing.expectEqualStrings("\nread notes.txt\n", silent);

    var lines: [640]u8 = undefined;
    var n: usize = 0;
    for (0..12) |i| {
        n += (try std.fmt.bufPrint(lines[n..], "note {d}\n", .{i + 1})).len;
    }
    const failed = try renderText(a, .{
        .name = "read",
        .args_json = "{\"path\":\"notes.txt\",\"offset\":2,\"limit\":5}",
        .result = .{ .output = lines[0..n], .is_err = true },
    });
    defer a.free(failed);
    try testing.expect(std.mem.startsWith(u8, failed, "\nread notes.txt:2-6\n\n"));
    try testing.expect(std.mem.indexOf(u8, failed, "note 10") != null);
    try testing.expect(std.mem.indexOf(u8, failed, "note 11") == null);
    try testing.expect(std.mem.indexOf(u8, failed, "... (2 more lines, ctrl+o to expand)") != null);
}

test "tool view: grep keeps 15 lines from the head and shows the path" {
    const a = testing.allocator;
    var buf: [512]u8 = undefined;
    var n: usize = 0;
    for (0..20) |i| {
        n += (try std.fmt.bufPrint(buf[n..], "hit {d}\n", .{i + 1})).len;
    }
    const out = try renderText(a, .{
        .name = "grep",
        .args_json = "{\"pattern\":\"needle\",\"path\":\"src\",\"glob\":\"*.zig\"}",
        .result = .{ .output = buf[0..n] },
    });
    defer a.free(out);
    try testing.expect(std.mem.startsWith(u8, out, "\ngrep /needle/ in src (*.zig)\n\nhit 1\n"));
    try testing.expect(std.mem.indexOf(u8, out, "hit 15") != null);
    try testing.expect(std.mem.indexOf(u8, out, "hit 16") == null);
    try testing.expect(std.mem.indexOf(u8, out, "... (5 more lines, ctrl+o to expand)") != null);
}

test "tool view: write shows the content preview and the total" {
    const a = testing.allocator;
    var buf: [512]u8 = undefined;
    var n: usize = 0;
    for (0..12) |i| {
        n += (try std.fmt.bufPrint(buf[n..], "line {d}\\n", .{i + 1})).len;
    }
    const args = try std.fmt.allocPrint(a, "{{\"path\":\"a.txt\",\"content\":\"{s}\"}}", .{buf[0..n]});
    defer a.free(args);
    const out = try renderText(a, .{
        .name = "write",
        .args_json = args,
        .result = .{ .output = "" },
    });
    defer a.free(out);
    try testing.expect(std.mem.startsWith(u8, out, "\nwrite a.txt\n\nline 1\n"));
    try testing.expect(std.mem.indexOf(u8, out, "line 10") != null);
    try testing.expect(std.mem.indexOf(u8, out, "line 11") == null);
    try testing.expect(std.mem.indexOf(u8, out, "... (2 more lines, 12 total, ctrl+o to expand)") != null);
}

test "tool view: edit renders the diff with diff roles" {
    const a = testing.allocator;
    var r = try render(a, .{
        .name = "edit",
        .args_json = "{\"path\":\"a.zig\"}",
        .result = .{
            .output = "ok",
            .diff = "--- a.zig\n+++ a.zig\n@@ -1 +1 @@\n-old\n+new",
        },
    });
    defer r.deinit(a);
    try testing.expectEqualStrings(
        \\
        \\edit a.zig
        \\
        \\--- a.zig
        \\+++ a.zig
        \\@@ -1 +1 @@
        \\-old
        \\+new
        \\
    , r.text);
    var roles: [8]Role = undefined;
    var n: usize = 0;
    for (r.spans) |s| {
        roles[n] = s.role;
        n += 1;
    }
    try testing.expect(n >= 6);
    // The header spans (title, path) come first; the diff lines follow.
    const rm_at = std.mem.indexOf(u8, r.text, "-old").?;
    const add_at = std.mem.indexOf(u8, r.text, "+new").?;
    const hunk_at = std.mem.indexOf(u8, r.text, "@@").?;
    try testing.expectEqual(Role.diff_rm, roleAt(r.spans, rm_at));
    try testing.expectEqual(Role.diff_add, roleAt(r.spans, add_at));
    try testing.expectEqual(Role.muted, roleAt(r.spans, hunk_at));
    try testing.expectEqual(Role.title, roles[0]);
}

test "tool view: running shell shows Pi's Running loader" {
    const a = testing.allocator;
    const out = try renderText(a, .{ .name = "bash", .args_json = "ls -la" });
    defer a.free(out);
    try testing.expectEqualStrings("\n$ ls -la\n\nRunning... (esc to cancel)\n", out);
}

test "tool view: cancelled shell shows Pi's (cancelled) warning" {
    const a = testing.allocator;
    const out = try renderText(a, .{
        .name = "bash",
        .args_json = "{\"command\":\"sleep 9\"}",
        .result = .{ .output = "partial", .cancelled = true },
        .started_ms = 1000,
        .now_ms = 3000,
    });
    defer a.free(out);
    try testing.expect(std.mem.indexOf(u8, out, "\n  partial\n") != null);
    try testing.expect(std.mem.indexOf(u8, out, "  (cancelled)") != null);
    try testing.expect(std.mem.indexOf(u8, out, "· 2.0s") != null);
}

test "tool view: unknown tools use key=value pairs and ten lines" {
    const a = testing.allocator;
    const out = try renderText(a, .{
        .name = "custom",
        .args_json = "{\"alpha\":\"one\",\"beta\":2}",
        .result = .{ .output = "ok" },
    });
    defer a.free(out);
    try testing.expectEqualStrings("\ncustom alpha=one beta=2\n\nok\n", out);
}

test "PI140-P07-tool-duration-tui-line" {
    // Juice P-3: the timing text is appended to the `$ cmd` header row as a dim
    // ` · 4.2s` tag (`toolTimerText`, Pi's `formatToolDuration`) instead of
    // taking a muted row of its own.
    const a = testing.allocator;
    const out = try renderText(a, .{
        .name = "bash",
        .args_json = "{\"command\":\"seq 1 3\"}",
        .result = .{ .output = "1\n2\n3" },
        .started_ms = 1000,
        .now_ms = 1400,
    });
    defer a.free(out);
    try testing.expectEqualStrings("\n$ seq 1 3 · 0.4s\n\n  1\n  2\n  3\n", out);

    // The recorded duration of the result wins over the row's own clock.
    const recorded = try renderText(a, .{
        .name = "bash",
        .args_json = "{\"command\":\"seq 1 3\"}",
        .result = .{ .output = "1\n2\n3" },
        .duration_ms = 65_000,
        .started_ms = 1000,
        .now_ms = 1400,
    });
    defer a.free(recorded);
    try testing.expect(std.mem.indexOf(u8, recorded, " · 1m 5s\n") != null);

    // A result with neither a recorded duration nor a clock has no timing line.
    const none = try renderText(a, .{
        .name = "bash",
        .args_json = "{\"command\":\"seq 1 3\"}",
        .result = .{ .output = "1\n2\n3" },
    });
    defer a.free(none);
    try testing.expect(std.mem.indexOf(u8, none, "Took ") == null);
    try testing.expect(std.mem.indexOf(u8, none, "\u{00b7}") == null);

    // The tag is the dim colour.
    var r = try render(a, .{
        .name = "bash",
        .args_json = "{\"command\":\"seq 1 3\"}",
        .result = .{ .output = "1\n2\n3" },
        .started_ms = 1000,
        .now_ms = 1400,
    });
    defer r.deinit(a);
    const at = std.mem.indexOf(u8, r.text, "0.4s").?;
    try testing.expectEqual(Role.dim, roleAt(r.spans, at));
}

test "UXJ-11 a diff's spans colour the gutter cell only" {
    // Juice P-11: the `+`/`-` gutter cell carries the diff role, the line's text
    // keeps the block's normal colour, a context line is plain, and the file
    // headers and the hunk line stay muted.
    const a = testing.allocator;
    var r = try render(a, .{
        .name = "edit",
        .args_json = "{\"path\":\"a.zig\"}",
        .result = .{
            .output = "ok",
            .diff = "--- a.zig\n+++ a.zig\n@@ -1,2 +1,2 @@\n keep\n-old\n+new",
        },
    });
    defer r.deinit(a);
    const rm_at = std.mem.indexOf(u8, r.text, "-old").?;
    const add_at = std.mem.indexOf(u8, r.text, "+new").?;
    const ctx_at = std.mem.indexOf(u8, r.text, "keep").?;
    try testing.expectEqual(Role.diff_rm, roleAt(r.spans, rm_at));
    try testing.expectEqual(Role.diff_add, roleAt(r.spans, add_at));
    try testing.expectEqual(Role.output, roleAt(r.spans, rm_at + 1));
    try testing.expectEqual(Role.output, roleAt(r.spans, add_at + 1));
    try testing.expectEqual(Role.output, roleAt(r.spans, ctx_at));
    try testing.expectEqual(Role.muted, roleAt(r.spans, std.mem.indexOf(u8, r.text, "--- a.zig").?));
    try testing.expectEqual(Role.muted, roleAt(r.spans, std.mem.indexOf(u8, r.text, "@@").?));
}

test "UXJ-3 a finished bash row folds the duration into its header" {
    // One header row per tool block (juice P-3): the duration that Pi draws on
    // a row of its own (`Took 4.2s`, `toolTimerText`) is appended to the `$ cmd`
    // header as a dim ` · 4.2s` tag, and the body is indented under the header.
    // A running row keeps its running display, and the user's own `!command`
    // row is Pi's bordered component, which this does not touch.
    const a = testing.allocator;
    var r = try render(a, .{
        .name = "bash",
        .args_json = "{\"command\":\"echo hi\"}",
        .result = .{ .output = "hi\n" },
        .started_ms = 1000,
        .now_ms = 1400,
    });
    defer r.deinit(a);
    try testing.expectEqualStrings("\n$ echo hi \u{00b7} 0.4s\n\n  hi\n", r.text);

    // The tag is dim, both the separator and the duration.
    const dot_at = std.mem.indexOf(u8, r.text, "\u{00b7}").?;
    try testing.expectEqual(Role.dim, roleAt(r.spans, dot_at));
    const dur_at = std.mem.indexOf(u8, r.text, "0.4s").?;
    try testing.expectEqual(Role.dim, roleAt(r.spans, dur_at));
    // The timer has no row of its own any more.
    try testing.expect(std.mem.indexOf(u8, r.text, "Took ") == null);

    // The collapsed hint and the kept tail are indented under the header too.
    const tail = try renderText(a, .{
        .name = "bash",
        .args_json = "{\"command\":\"ls -la\"}",
        .result = .{ .output = "a\nb\nc\nd\ne\nf\ng" },
        .started_ms = 1000,
        .now_ms = 1000,
    });
    defer a.free(tail);
    try testing.expectEqualStrings(
        "\n$ ls -la \u{00b7} 0.0s\n\n  ... (2 earlier lines, ctrl+o to expand)\n  c\n  d\n  e\n  f\n  g\n",
        tail,
    );

    // A running row keeps its running display: no tag, no indent.
    const running = try renderText(a, .{ .name = "bash", .args_json = "{\"command\":\"sleep 5\"}" });
    defer a.free(running);
    try testing.expectEqualStrings("\n$ sleep 5\n\nRunning... (esc to cancel)\n", running);

    // The user's `!command` row: unchanged, Pi's `BashExecutionComponent`.
    const bang = try renderText(a, .{
        .name = "bash",
        .args_json = "echo hi",
        .bash_execution = true,
        .result = .{ .output = "hi\n" },
        .exit_code = 0,
    });
    defer a.free(bang);
    try testing.expectEqualStrings("\n $ echo hi\n\n hi", bang);
}
