//! Prepare a replacement transcript before publishing a session cursor.
const std = @import("std");
const pi = @import("../core/session/pi_format.zig");
const interop = @import("../core/session/pi_interop.zig");
const schema = @import("../core/session/schema.zig");
const args = @import("args.zig");
const models_json = @import("../core/providers/models_json.zig");
const tui = @import("../modes/tui/harness.zig");
const overlay = @import("../modes/tui/overlay.zig");

pub const Selection = struct {
    alloc: std.mem.Allocator,
    model: ?[]u8 = null,
    provider: ?[]u8 = null,
    thinking: ?args.ThinkingLevel = null,

    pub fn deinit(self: *Selection) void {
        if (self.model) |s| self.alloc.free(s);
        if (self.provider) |s| self.alloc.free(s);
    }
};

/// The latest session_info entry names the whole document, including an explicit clear.
pub fn sessionName(doc: *const pi.Session) []const u8 {
    var i = doc.entries.items.len;
    while (i > 0) {
        i -= 1;
        const entry = &doc.entries.items[i];
        if (entry.kind == .session_info) return std.mem.trim(u8, entry.sessionName() orelse "", " \t\r\n");
    }
    return "";
}

/// Follow the complete branch, including selection changes before compaction.
/// The model, provider and thinking level the session's leaf runs with.
///
/// `models` is the run's model catalog. A model the session keeps as its
/// `provider/id` reference names its provider (`Registry.refProvider`), so a
/// session saved with the provider the run had before the pick resumes on
/// the provider that serves the model. Null keeps the provider as saved.
pub fn selection(alloc: std.mem.Allocator, doc: *const pi.Session, models: ?*const models_json.Registry) !Selection {
    var out = try savedSelection(alloc, doc);
    errdefer out.deinit();
    const reg = models orelse return out;
    const model = out.model orelse return out;
    const name = reg.refProvider(out.provider orelse "", model) orelse return out;
    const owned = try alloc.dupe(u8, name);
    if (out.provider) |old| alloc.free(old);
    out.provider = owned;
    return out;
}

fn savedSelection(alloc: std.mem.Allocator, doc: *const pi.Session) !Selection {
    var out = Selection{ .alloc = alloc };
    errdefer out.deinit();
    var index: std.StringHashMapUnmanaged(*const pi.Entry) = .empty;
    defer index.deinit(alloc);
    for (doc.entries.items) |*e| if (e.id()) |id| try index.put(alloc, id, e);
    var entry: ?*const pi.Entry = if (doc.entries.items.len > 0) &doc.entries.items[doc.entries.items.len - 1] else null;
    var visited: usize = 0;
    while (entry) |e| {
        visited += 1;
        if (visited > doc.entries.items.len) return error.CyclicSessionGraph;
        if (out.thinking == null and e.kind == .thinking_level_change) if (e.thinkingLevel()) |level| {
            out.thinking = std.meta.stringToEnum(args.ThinkingLevel, level) orelse return error.UnsupportedThinkingLevel;
        };
        if (out.model == null and e.kind == .model_change) {
            if (e.modelId()) |model| {
                if (model.len > 0) {
                    out.model = try alloc.dupe(u8, model);
                    if (e.modelProvider()) |provider| if (provider.len > 0) {
                        out.provider = try alloc.dupe(u8, provider);
                    };
                }
            }
        } else if (out.model == null and e.kind == .message) {
            if (e.messageRole()) |role| if (std.mem.eql(u8, role, "assistant")) {
                const message = e.messageObject().?;
                if (message.get("model")) |model| if (model == .string and model.string.len > 0) {
                    out.model = try alloc.dupe(u8, model.string);
                    if (message.get("provider")) |provider| if (provider == .string and provider.string.len > 0) {
                        out.provider = try alloc.dupe(u8, provider.string);
                    };
                };
            };
        }
        entry = if (e.parentId()) |parent| index.get(parent) orelse return error.MissingParentEntry else null;
    }
    return out;
}

pub fn promptText(alloc: std.mem.Allocator, entry: *const pi.Entry) ![]u8 {
    const message = entry.messageObject() orelse return alloc.dupe(u8, "");
    const content = message.get("content") orelse return alloc.dupe(u8, "");
    if (content == .string) return alloc.dupe(u8, content.string);
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(alloc);
    if (content == .array) for (content.array.items) |part| {
        if (part != .object) continue;
        const kind = part.object.get("type") orelse continue;
        if (kind != .string or !std.mem.eql(u8, kind.string, "text")) continue;
        const text = part.object.get("text") orelse continue;
        if (text == .string) {
            if (out.items.len > 0) try out.append(alloc, '\n');
            try out.appendSlice(alloc, text.string);
        }
    };
    return out.toOwnedSlice(alloc);
}

pub fn rows(alloc: std.mem.Allocator, doc: *const pi.Session) ![]overlay.Overlay.SessionRow {
    var out: std.ArrayList(overlay.Overlay.SessionRow) = .empty;
    errdefer {
        for (out.items) |row| freeRow(alloc, row);
        out.deinit(alloc);
    }
    var index: std.StringHashMapUnmanaged(*const pi.Entry) = .empty;
    defer index.deinit(alloc);
    for (doc.entries.items) |*entry| if (entry.id()) |id| try index.put(alloc, id, entry);
    var active: ?[]const u8 = null;
    if (doc.entries.items.len > 0) {
        const last = &doc.entries.items[doc.entries.items.len - 1];
        active = if (last.customType()) |t| if (std.mem.eql(u8, t, "pz.cursor")) last.parentId() else last.id() else last.id();
    }
    // One capacity allocation up front: incremental growth calls resize, and whether an
    // in-place resize succeeds depends on heap layout, which makes the allocation count
    // (and with it every injected failure point) vary between identical runs.
    try out.ensureTotalCapacity(alloc, doc.entries.items.len + 1);
    {
        const root = try makeRow(alloc, "@root", "Session root", "", if (active == null) "active" else "", 0);
        errdefer freeRow(alloc, root);
        try out.append(alloc, root);
    }
    for (doc.entries.items) |*entry| {
        if (entry.customType()) |t| if (std.mem.eql(u8, t, "pz.events") or std.mem.eql(u8, t, "pz.cursor")) continue;
        const id = entry.id() orelse continue;
        const text = try promptText(alloc, entry);
        defer alloc.free(text);
        var snippet = text[0..@min(text.len, 90)];
        while (!std.unicode.utf8ValidateSlice(snippet)) snippet = snippet[0 .. snippet.len - 1];
        const title = try std.fmt.allocPrint(alloc, "{s} {s}: {s}", .{ id[0..@min(id.len, 8)], entry.messageRole() orelse entry.kind.typeName(), snippet });
        defer alloc.free(title);
        for (title) |*byte| if (byte.* < 0x20 or byte.* == 0x7f) {
            byte.* = ' ';
        };
        var depth: u8 = 1;
        var walked: usize = 0;
        var parent = entry.parentId();
        while (parent) |p| {
            if (depth >= 12 or walked >= 64) break;
            walked += 1;
            const e = index.get(p) orelse return error.MissingParentEntry;
            if (e.customType() == null) depth += 1;
            parent = e.parentId();
        }
        const row = try makeRow(alloc, id, title, entry.timestamp() orelse "", if (active != null and std.mem.eql(u8, active.?, id)) "active" else "", depth);
        errdefer freeRow(alloc, row);
        try out.append(alloc, row);
    }
    return out.toOwnedSlice(alloc);
}

fn makeRow(alloc: std.mem.Allocator, sid: []const u8, title: []const u8, time: []const u8, tokens: []const u8, depth: u8) !overlay.Overlay.SessionRow {
    const id = try alloc.dupe(u8, sid);
    errdefer alloc.free(id);
    const label = try alloc.dupe(u8, title);
    errdefer alloc.free(label);
    const at = try alloc.dupe(u8, time);
    errdefer alloc.free(at);
    return .{ .sid = id, .title = label, .time = at, .tokens = try alloc.dupe(u8, tokens), .depth = depth };
}

fn freeRow(alloc: std.mem.Allocator, row: overlay.Overlay.SessionRow) void {
    alloc.free(row.sid);
    alloc.free(row.title);
    alloc.free(row.time);
    alloc.free(row.tokens);
}

pub const Prepared = struct {
    next: tui.Ui,
    selected: Selection,
    restore_editor: bool,

    pub fn deinit(self: *Prepared) void {
        self.next.tr.deinit();
        self.next.panels.deinit();
        self.next.ed.deinit();
        self.selected.deinit();
    }

    /// All allocation happens in prepare; publication cannot fail after save.
    /// The run owns sid for the lifetime of this published view.
    pub fn publish(self: *Prepared, ui: *tui.Ui, sid: []const u8) void {
        self.next.panels.session_id = sid;
        std.mem.swap(@TypeOf(ui.tr), &ui.tr, &self.next.tr);
        std.mem.swap(@TypeOf(ui.panels), &ui.panels, &self.next.panels);
        if (self.restore_editor) {
            std.mem.swap(@TypeOf(ui.ed.buf), &ui.ed.buf, &self.next.ed.buf);
            ui.ed.cur = ui.ed.buf.items.len;
            ui.ed.hist_idx = null;
            ui.ed.last_was_kill = false;
            ui.ed.yank_mark = null;
        }
        ui.picker = null;
        ui.tr.scrollToBottom();
    }
};

pub fn prepare(alloc: std.mem.Allocator, ui: *const tui.Ui, doc: *const pi.Session, prompt: ?[]const u8, models: ?*const models_json.Registry) !Prepared {
    var next = ui.*;
    next.tr = ui.tr.emptyForReplay(alloc);
    errdefer next.tr.deinit();
    next.ed = @TypeOf(ui.ed).init(alloc);
    errdefer next.ed.deinit();
    var selected = try selection(alloc, doc, models);
    errdefer selected.deinit();
    next.panels = try @TypeOf(ui.panels).initFull(alloc, selected.model orelse ui.panels.model.items, selected.provider orelse ui.panels.provider.items, ui.panels.cwd, ui.panels.branch);
    errdefer next.panels.deinit();
    try next.panels.setSessionName(sessionName(doc));
    next.panels.spark_footer = ui.panels.spark_footer;
    next.panels.spark_status_below = ui.panels.spark_status_below;
    next.panels.meter_ascii = ui.panels.meter_ascii;
    if (std.mem.eql(u8, next.panels.model.items, ui.panels.model.items) and
        std.mem.eql(u8, next.panels.provider.items, ui.panels.provider.items))
        next.panels.cost = ui.panels.cost;
    next.panels.ctx_limit = ui.panels.ctx_limit;
    next.panels.bg_launched = ui.panels.bg_launched;
    next.panels.bg_running = ui.panels.bg_running;
    next.panels.bg_done = ui.panels.bg_done;
    next.panels.input_mode = ui.panels.input_mode;
    next.panels.queued_msgs = ui.panels.queued_msgs;
    next.panels.is_sub = ui.panels.is_sub;
    next.panels.home = ui.panels.home;
    next.panels.pi_mode = ui.panels.pi_mode;
    next.panels.provider_count = ui.panels.provider_count;
    next.panels.model_reasoning = ui.panels.model_reasoning;
    next.panels.auto_compact = ui.panels.auto_compact;
    next.panels.thinking_label = if (selected.thinking) |level| @tagName(level) else ui.panels.thinking_label;
    if (prompt) |text| try next.ed.setText(text);
    // UXJ-17: a replayed session has no clock for the blocks it shows, so its
    // thinking rows say `Thought` without a duration.
    next.tr.replay = true;
    const events = try interop.importEvents(alloc, doc);
    defer {
        for (events) |event| event.free(alloc);
        alloc.free(events);
    }
    for (events) |event| try replayEvent(&next, event);
    next.tr.replay = false;
    next.panels.run_state = .idle;
    return .{ .next = next, .selected = selected, .restore_editor = prompt != null };
}

fn replayEvent(ui: *tui.Ui, ev: schema.Event) !void {
    switch (ev.data) {
        .noop => {},
        .prompt => |p| try ui.tr.userText(p.text),
        .text => |t| try ui.onProvider(.{ .text = t.text }),
        .thinking => |t| try ui.onProvider(.{ .thinking = t.text }),
        .tool_call => |tc| try ui.onProvider(.{ .tool_call = .{ .id = tc.id, .name = tc.name, .args = tc.args } }),
        .tool_result => |tr| {
            // A user shell command has no tool call ID. Give each execution
            // its own row so that two adjacent results never share an ID.
            if (tr.bash) |bash| {
                try ui.tr.piBashStart(bash.command, bash.exclude_from_context, ev.at_ms);
                try ui.tr.piBashFinish(tr.output, bash.exit_code, bash.cancelled, bash.full_output_path);
                return;
            }
            try ui.onProvider(.{ .tool_result = .{ .id = tr.id, .output = tr.output, .is_err = tr.is_err } });
        },
        .usage => |u| try ui.onProvider(.{ .usage = .{ .in_tok = u.in_tok, .out_tok = u.out_tok, .tot_tok = u.tot_tok, .cache_read = u.cache_read, .cache_write = u.cache_write } }),
        .stop => |s| try ui.onProvider(.{ .stop = .{ .reason = switch (s.reason) {
            .done => .done,
            .max_out => .max_out,
            .tool => .tool,
            .canceled => .canceled,
            .err => .err,
        } } }),
        .err => |t| try ui.onProvider(.{ .err = t.text }),
        // Pi 1.4.0 bookkeeping rows: `usage` is a model-call ledger that never
        // reaches the transcript, `context_edit` is already applied to the
        // imported content, so neither is replayed as a transcript row.
        .usage_entry, .context_edit => {},
        // A system message is model context, not a turn the transcript shows.
        .system => {},
    }
}

test "session depth: view renders deep calls without changing arguments and rejects deep Values" {
    const alloc = std.testing.allocator;
    const fixture = @import("../core/session/depth_fixture.zig");
    const document = @import("../core/session/document.zig");
    for (fixture.levels) |levels| {
        const args_json = try fixture.nested(alloc, levels);
        defer alloc.free(args_json);
        var doc = try document.init(alloc, "s");
        defer doc.deinit();
        try document.appendEvents(&doc, &.{
            .{ .data = .{ .prompt = .{ .text = "inspect" } } },
            .{ .data = .{ .tool_call = .{ .id = "tc", .name = "bash", .args = args_json } } },
        });
        var ui = try tui.Ui.init(alloc, 80, 12, "m", "p");
        defer ui.deinit();
        var prepared = try prepare(alloc, &ui, &doc, null, null);
        defer prepared.deinit();
        var rendered: std.Io.Writer.Allocating = .init(alloc);
        defer rendered.deinit();
        for (prepared.next.tr.blocks.items) |block| try rendered.writer.print("{s}\n", .{block.buf.items});
        // Tool display deliberately shows a short label, not raw argument JSON.
        try @import("../test/helpers.zig").expectSnapText(@src(), "inspect\n $ <command>\n", rendered.written());
        const events = try interop.importEvents(alloc, &doc);
        defer interop.freeEvents(alloc, events);
        try std.testing.expectEqual(@as(usize, 2), events.len);
        try std.testing.expect(std.mem.eql(u8, args_json, events[1].data.tool_call.args));
        // A caller can mutate a retained entry without going through appendEntry.
        const deep = try fixture.value(doc.allocator(), levels);
        try doc.entries.items[0].obj.put(doc.allocator(), "future", deep);
        try std.testing.expectError(error.SessionJsonDepthExceeded, prepare(alloc, &ui, &doc, null, null));
        const raw = try fixture.disk(alloc, args_json);
        defer alloc.free(raw);
        try std.testing.expectError(error.SessionJsonDepthExceeded, pi.parseSession(alloc, raw));
    }
}

test "UX33 replaying a long session wraps nothing and publishing then wraps only the viewport" {
    const alloc = std.testing.allocator;
    const document = @import("../core/session/document.zig");
    var doc = try document.init(alloc, "long");
    defer doc.deinit();
    const n: usize = 1000;
    const evs = try alloc.alloc(schema.Event, n * 2);
    defer alloc.free(evs);
    for (0..n) |k| {
        evs[2 * k] = .{ .data = .{ .prompt = .{ .text = "please refactor the parser and explain it at length so that it wraps" } } };
        evs[2 * k + 1] = .{ .data = .{ .text = .{ .text = "## Findings\n\nThe quick brown fox jumps over the lazy dog while walking the tree.\n\n- one\n- two\n" } } };
    }
    try document.appendEvents(&doc, evs);
    var ui = try tui.Ui.init(alloc, 80, 24, "m", "p");
    defer ui.deinit();
    const Tr = @TypeOf(ui.tr);
    Tr.wrap_computations = 0;
    var prepared = try prepare(alloc, &ui, &doc, null, null);
    defer prepared.deinit();
    // Replay is lazy: no per-message wrapping while the transcript is built.
    try std.testing.expectEqual(@as(usize, 0), Tr.wrap_computations);
    prepared.publish(&ui, doc.header.id);
    var buf: [65536]u8 = undefined;
    var out = std.Io.Writer.fixed(&buf);
    try ui.draw(&out);
    // The first frame wraps each block at most once per width slot (two slots), never per replayed event twice.
    try std.testing.expect(Tr.wrap_computations <= 2 * 2 * n);
    // A second frame and a scroll step reuse the cache.
    Tr.wrap_computations = 0;
    out = std.Io.Writer.fixed(&buf);
    ui.tr.scrollUp(12);
    try ui.draw(&out);
    try std.testing.expect(Tr.wrap_computations <= 4);
}

test "session-undo: prepared view replaces history and editor only on publish" {
    const alloc = std.testing.allocator;
    const raw =
        \\{"type":"session","version":3,"id":"view","timestamp":"2026-10-20T00:00:00.000Z","cwd":"C:/tmp"}
        \\{"type":"message","id":"u1","parentId":null,"timestamp":"2026-10-20T00:00:00.000Z","message":{"role":"user","content":"retained prompt","timestamp":1}}
        \\{"type":"message","id":"a1","parentId":"u1","timestamp":"2026-10-20T00:00:00.000Z","message":{"role":"assistant","content":[{"type":"text","text":"retained answer"}],"timestamp":2,"stopReason":"stop"}}
        \\
    ;
    var doc = try pi.parseSession(alloc, raw);
    defer doc.deinit();
    var ui = try tui.Ui.init(alloc, 80, 12, "m", "p");
    defer ui.deinit();
    ui.setPiMode(true);
    ui.tr.show_thinking = false;
    ui.tr.pi_scrollbar = .hidden;
    ui.tr.next_line_id = 100;
    ui.panels.spark_footer = true;
    try ui.tr.infoText("old branch");
    try ui.ed.setText("old editor");
    var prepared = try prepare(alloc, &ui, &doc, "restored prompt", null);
    defer prepared.deinit();
    try std.testing.expectEqualStrings("old editor", ui.ed.text());
    try std.testing.expectEqualStrings("old branch", ui.tr.blocks.items[0].buf.items);
    prepared.publish(&ui, doc.header.id);
    try std.testing.expect(ui.pi and ui.tr.pi and ui.panels.spark_footer);
    try std.testing.expect(!ui.tr.show_thinking and !ui.tr.replay);
    try std.testing.expect(ui.tr.pi_scrollbar == .hidden and ui.tr.next_line_id >= 100);
    try std.testing.expectEqualStrings("view", ui.panels.session_id);
    try std.testing.expectEqualStrings("restored prompt", ui.ed.text());
    var saw_prompt = false;
    var saw_answer = false;
    var saw_old = false;
    for (ui.tr.blocks.items) |block| {
        saw_prompt = saw_prompt or std.mem.eql(u8, block.buf.items, "retained prompt");
        saw_answer = saw_answer or std.mem.eql(u8, block.buf.items, "retained answer");
        saw_old = saw_old or std.mem.eql(u8, block.buf.items, "old branch");
    }
    try std.testing.expect(saw_prompt and saw_answer and !saw_old);
    var buf: [16384]u8 = undefined;
    var out = std.Io.Writer.fixed(&buf);
    try ui.draw(&out);
    try ui.resize(54, 10);
    try ui.draw(&out);
}

const selection_fixture =
    \\{"type":"session","version":3,"id":"selection","timestamp":"2026-10-20T00:00:00.000Z","cwd":"C:/tmp"}
    \\{"type":"model_change","id":"m1","parentId":null,"timestamp":"2026-10-20T00:00:00.000Z","provider":"initial-provider","modelId":"initial-model"}
    \\{"type":"thinking_level_change","id":"t1","parentId":"m1","timestamp":"2026-10-20T00:00:00.000Z","thinkingLevel":"high"}
    \\{"type":"message","id":"a1","parentId":"t1","timestamp":"2026-10-20T00:00:00.000Z","message":{"role":"assistant","content":[{"type":"text","text":"retained answer"}],"model":"answer-model","provider":"answer-provider","timestamp":1,"stopReason":"stop"}}
    \\{"type":"message","id":"u1","parentId":"a1","timestamp":"2026-10-20T00:00:00.000Z","message":{"role":"user","content":"retained prompt","model":"user-metadata","provider":"user-metadata","timestamp":2}}
    \\{"type":"custom","id":"c1","parentId":"u1","timestamp":"2026-10-20T00:00:00.000Z","customType":"plugin.metadata","data":{},"modelId":"plugin-model","provider":"plugin-provider","thinkingLevel":"plugin-mode"}
    \\
;

test "session-undo: selection ignores custom and user fields named like model state" {
    const alloc = std.testing.allocator;
    var doc = try pi.parseSession(alloc, selection_fixture);
    defer doc.deinit();
    var selected = try selection(alloc, &doc, null);
    defer selected.deinit();
    const actual = try std.fmt.allocPrint(alloc, "model={s} provider={s} thinking={s}", .{ selected.model orelse "none", selected.provider orelse "none", if (selected.thinking) |level| @tagName(level) else "none" });
    defer alloc.free(actual);
    try @import("../test/helpers.zig").expectSnapText(@src(), "model=answer-model provider=answer-provider thinking=high", actual);
}

// The owner's resumed session saved `ollama-cloud` beside the hub lane the
// picker had set: the footer read `ollama-cloud/hub/host/lane` and the
// turn asked Ollama Cloud for the lane, which answered 404.
test "a resumed session's model reference names its provider in the run's catalog" {
    const alloc = std.testing.allocator;
    const cfg = try models_json.parse(alloc,
        \\{"hub":{"baseUrl":"https://hub.test/v1","api":"openai-completions","apiKey":"k","models":[{"id":"host/lane"}]}}
    );
    var reg = try models_json.buildRegistry(alloc, .{ .providers = &.{}, .models = &.{} }, cfg, null);
    defer reg.deinit();
    var doc = try pi.parseSession(alloc,
        \\{"type":"session","version":3,"id":"picked","timestamp":"2026-12-09T00:00:00.000Z","cwd":"C:/tmp"}
        \\{"type":"model_change","id":"m1","parentId":null,"timestamp":"2026-12-09T00:00:00.000Z","provider":"ollama-cloud","modelId":"hub/host/lane"}
        \\
    );
    defer doc.deinit();
    var ui = try tui.Ui.init(alloc, 80, 12, "old-model", "old-provider");
    defer ui.deinit();
    var prepared = try prepare(alloc, &ui, &doc, null, &reg);
    defer prepared.deinit();
    const actual = try std.fmt.allocPrint(alloc, "model={s} provider={s} footer={s} {s}", .{
        prepared.selected.model orelse "none",
        prepared.selected.provider orelse "none",
        prepared.next.panels.providerName(),
        prepared.next.panels.modelName(),
    });
    defer alloc.free(actual);
    try @import("../test/helpers.zig").expectSnapText(@src(), "model=hub/host/lane provider=hub footer=hub hub/host/lane", actual);

    // Without a catalog the provider stays as saved, and a provider that
    // serves the model under that id stands.
    var saved = try selection(alloc, &doc, null);
    defer saved.deinit();
    try std.testing.expectEqualStrings("ollama-cloud", saved.provider.?);
    var own = try pi.parseSession(alloc,
        \\{"type":"session","version":3,"id":"own","timestamp":"2026-12-09T00:00:00.000Z","cwd":"C:/tmp"}
        \\{"type":"model_change","id":"m1","parentId":null,"timestamp":"2026-12-09T00:00:00.000Z","provider":"hub","modelId":"host/lane"}
        \\
    );
    defer own.deinit();
    var kept = try selection(alloc, &own, &reg);
    defer kept.deinit();
    try std.testing.expectEqualStrings("hub", kept.provider.?);
    try std.testing.expectEqualStrings("host/lane", kept.model.?);
}

test "session-undo: preparing a view preserves the prior editor on every allocation failure" {
    const alloc = std.testing.allocator;
    var doc = try pi.parseSession(alloc, selection_fixture);
    defer doc.deinit();
    var ui = try tui.Ui.init(alloc, 80, 12, "old-model", "old-provider");
    defer ui.deinit();
    try ui.ed.setText("prior editor");
    try ui.tr.infoText("prior transcript");
    // SafeAllocator remaps depend on bucket fill. Force allocate/copy so every
    // failure pass visits the same allocations, including the projection arena.
    var stable = std.testing.FailingAllocator.init(alloc, .{ .resize_fail_index = 0 });
    try std.testing.checkAllAllocationFailures(stable.allocator(), struct {
        fn check(failing: std.mem.Allocator, source: *const tui.Ui, session: *const pi.Session) !void {
            var prepared = prepare(failing, source, session, "restored prompt", null) catch |err| {
                try std.testing.expectEqualStrings("prior editor", source.ed.text());
                try std.testing.expectEqualStrings("prior transcript", source.tr.blocks.items[0].buf.items);
                return err;
            };
            defer prepared.deinit();
            try std.testing.expectEqualStrings("prior editor", source.ed.text());
            try std.testing.expectEqualStrings("restored prompt", prepared.next.ed.text());
        }
    }.check, .{ &ui, &doc });
}

test "session-undo: branch rows release every allocation on failure" {
    const alloc = std.testing.allocator;
    var doc = try pi.parseSession(alloc, selection_fixture);
    defer doc.deinit();
    try std.testing.checkAllAllocationFailures(alloc, struct {
        fn check(failing: std.mem.Allocator, session: *const pi.Session) !void {
            const branch_rows = try rows(failing, session);
            defer {
                for (branch_rows) |row| freeRow(failing, row);
                failing.free(branch_rows);
            }
            try std.testing.expectEqual(@as(usize, 6), branch_rows.len);
            try std.testing.expectEqualStrings("active", branch_rows[branch_rows.len - 1].tokens);
        }
    }.check, .{&doc});
}

test "PZZ Pi shell replay preserves separate included and excluded results with their status" {
    const a = std.testing.allocator;
    const document = @import("../core/session/document.zig");
    var doc = try document.init(a, "shell");
    defer doc.deinit();
    for ([_]bool{ false, true }) |hidden| {
        try document.appendEvents(&doc, &.{.{ .at_ms = 17, .data = .{ .tool_result = .{
            .id = "",
            .output = if (hidden) "SECOND-OUT" else "FIRST-OUT",
            .bash = .{
                .command = if (hidden) "second-shell" else "first-shell",
                .exit_code = if (hidden) null else 7,
                .exclude_from_context = hidden,
                .cancelled = hidden,
                .truncated = !hidden,
                .full_output_path = if (hidden) null else "first-file.log",
            },
        } } }});
    }
    var ui = try tui.Ui.init(a, 90, 25, "m", "p");
    defer ui.deinit();
    ui.setPiMode(true);
    var prepared = try prepare(a, &ui, &doc, null, null);
    defer prepared.deinit();
    const blocks = prepared.next.tr.blocks.items;
    try std.testing.expectEqual(@as(usize, 2), blocks.len);
    for (blocks, 0..) |block, i| {
        const tool = block.pi_tool orelse return error.MissingShellRow;
        try std.testing.expect(tool.user_bash and tool.has_result);
        try std.testing.expectEqual(i == 1, tool.exclude_from_context);
        const body = block.buf.items;
        for (if (i == 0) @as([]const []const u8, &.{ "$ first-shell", "FIRST-OUT", "(exit 7)", "first-file.log" }) else @as([]const []const u8, &.{ "$ second-shell", "SECOND-OUT", "(cancelled)" })) |part| {
            try std.testing.expect(std.mem.indexOf(u8, body, part) != null);
        }
        try std.testing.expect(std.mem.indexOf(u8, body, if (i == 1) "FIRST-OUT" else "SECOND-OUT") == null);
    }
}
