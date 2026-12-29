//! Model-facing event projection of canonical Pi JSONL sessions.
//!
//! Durable history retains raw entries in `document.zig`; this projection
//! supplies message events to pz and emits Pi messages for new events.
//! Bookkeeping entries stay available in the raw document without reaching
//! provider text. Native pz.events records retain exact event metadata.
const std = @import("std");
const iog = @import("iog");
const schema = @import("schema.zig");
const pi = @import("pi_format.zig");
const json_depth = @import("json_depth.zig");
const codec = @import("pi_json.zig");
const spans = @import("json_spans.zig");
const pj = @import("../pi_stream_json.zig");
const pc = @import("pi_compaction.zig");
const projection = @import("../om/context_projection.zig");
const api = @import("../providers/api.zig");

/// What the header of an exported pi session holds.
pub const ExportOptions = struct {
    /// The session id pi writes into the header.
    session_id: []const u8,
    /// The working directory pi writes into the header.
    cwd: []const u8,
    /// The ISO-8601 UTC creation time pi writes into the header.
    timestamp: []const u8,
    /// The provider pi writes into an assistant message.
    provider: []const u8 = "",
    /// The model pi writes into an assistant message.
    model: []const u8 = "",
    /// The api pi writes into an assistant message.
    api: []const u8 = "",
    /// The session the exported one was branched from.
    parent_session: ?[]const u8 = null,
    /// Memory-only RPC exports have no document writer to project state.
    include_selection: bool = false,
};

// ---------------------------------------------------------------------------
// pi -> pz
// ---------------------------------------------------------------------------

/// The pz events a pi session holds.
///
/// The session is read through its compaction: the entries a compaction
/// dropped are not part of the context, so they are not part of the pz
/// events either. That is what keeps a long session from growing without
/// bound.
pub fn importEvents(alloc: std.mem.Allocator, session: *const pi.Session) ![]schema.Event {
    return importEventsOpts(alloc, session, .{ .pi_carriers = false });
}

/// Import options. There is deliberately no default: Pi-profile paths opt in to
/// complete assistant carriers, native paths get exactly the pre-carrier events.
pub const ImportOptions = struct {
    /// Attach the complete private Pi assistant (strict parse, synthetic noop
    /// for thinking-only/empty responses, strict usage). Pi profile only.
    pi_carriers: bool,
    /// The store keeps returned events in a turn arena. Its projection and
    /// decoding scratch must be released before the next history read.
    work: ?std.mem.Allocator = null,
    /// Same open handle used for the indexed model read, valid until return.
    file: ?std.Io.File = null,
};

/// Native-shaped events unless `opts.pi_carriers` is set.
pub fn importEventsOpts(alloc: std.mem.Allocator, session: *const pi.Session, opts: ImportOptions) ![]schema.Event {
    return importEventsDiagnosticOpts(alloc, session, null, opts);
}

/// The diagnostic identifies the original physical entry for projection errors.
pub fn importEventsDiagnostic(alloc: std.mem.Allocator, session: *const pi.Session, diagnostic: ?*pi.Diagnostic) ![]schema.Event {
    return importEventsDiagnosticOpts(alloc, session, diagnostic, .{ .pi_carriers = false });
}

pub fn importEventsDiagnosticOpts(alloc: std.mem.Allocator, session: *const pi.Session, diagnostic: ?*pi.Diagnostic, opts: ImportOptions) ![]schema.Event {
    var local: pi.Diagnostic = .{};
    try pi.validateJsonDiagnostic(session, diagnostic orelse &local);
    const work = opts.work orelse alloc;
    const context = try pi.buildContextEntries(work, session, null);
    defer work.free(context);
    var edit_arena = std.heap.ArenaAllocator.init(work);
    defer edit_arena.deinit();
    const projected = try pi.applyContextEdits(edit_arena.allocator(), context);
    var events = try importContextDiagnostic(alloc, projected, diagnostic, opts, session);
    errdefer freeEvents(alloc, events);
    // Pi's getSessionName reads the whole document. A branch change or
    // compaction can hide the last rename without undoing it. Restore only
    // that metadata, never the omitted branch's conversation.
    if (context.len < session.entries.items.len) {
        if (missingTitle(session.entries.items, context)) |entry| {
            const event = try titleEvent(alloc, entry);
            errdefer event.free(alloc);
            events = try alloc.realloc(events, events.len + 1);
            events[events.len - 1] = event;
        }
    }
    // The header is authoritative for a fork's immediate source, even when
    // older native metadata in the copied tree mentions an earlier parent.
    if (session.header.parent_session) |parent| {
        const base = std.fs.path.basename(parent);
        const id = if (std.mem.endsWith(u8, base, ".jsonl")) base[0 .. base.len - 6] else base;
        const owned = try alloc.dupe(u8, id);
        errdefer alloc.free(owned);
        events = try alloc.realloc(events, events.len + 1);
        events[events.len - 1] = .{ .parent = owned, .data = .{ .noop = {} } };
    }
    return events;
}

fn missingTitle(entries: []const pi.Entry, context: []const pi.Entry) ?*const pi.Entry {
    var i = entries.len;
    while (i > 0) {
        i -= 1;
        const entry = &entries[i];
        if (entry.kind != .session_info) continue;
        const id = entry.id() orelse return null;
        for (context) |*item| {
            if (item.kind == .session_info and std.mem.eql(u8, item.id() orelse continue, id)) return null;
        }
        return entry;
    }
    return null;
}

fn entryTime(entry: *const pi.Entry) ?i64 {
    return pi.isoToUnixMs(entry.timestamp() orelse return null);
}

fn setEntryTime(event: *schema.Event, instant: ?i64) void {
    if (event.at_ms != 0) return;
    event.at_ms = instant orelse return;
    event.pi_entry_epoch = event.at_ms == 0;
}

fn titleEvent(alloc: std.mem.Allocator, entry: *const pi.Entry) !schema.Event {
    // A missing or blank name clears the title. A null event.name would
    // instead be a plain noop and resurrect the previous name on export.
    const name = std.mem.trim(u8, entry.sessionName() orelse "", " \t\r\n");
    var event = schema.nameEvent(try alloc.dupe(u8, name));
    setEntryTime(&event, entryTime(entry));
    return event;
}

/// Project an already selected slice without retracing parent links. Compaction
/// uses this to summarize a raw prefix and retain whole original messages.
pub fn importContext(alloc: std.mem.Allocator, context: []const pi.Entry) ![]schema.Event {
    return importContextDiagnostic(alloc, context, null, .{ .pi_carriers = false }, null);
}

pub fn importContextOpts(alloc: std.mem.Allocator, context: []const pi.Entry, opts: ImportOptions) ![]schema.Event {
    return importContextDiagnostic(alloc, context, null, opts, null);
}

fn importContextDiagnostic(alloc: std.mem.Allocator, context: []const pi.Entry, diagnostic: ?*pi.Diagnostic, opts: ImportOptions, source: ?*const pi.Session) ![]schema.Event {
    // Callers may supply mutable Values without ever reading a disk file.
    // Check even opaque fields before native records or retained tails walk it.
    var remaining = json_depth.max_bytes;
    for (context) |entry| {
        if (diagnostic) |value| value.line = entry.source_line;
        // Charge before traversal, including a JSONL separator. Repeated DAG
        // children and entries share the same session-wide work/output bound.
        if (remaining == 0) return error.SessionTooLarge;
        const size = try entry.jsonSize(remaining - 1);
        remaining -= size + 1; // valueSize proved size + 1 <= remaining
    }
    // Projection helpers build a temporary view in one owned arena. A failure
    // between nested JSON/string construction and list insertion cannot leak
    // partially built events. Only detached, fully owned events escape.
    const work = opts.work orelse alloc;
    var arena = std.heap.ArenaAllocator.init(work);
    defer arena.deinit();
    var list = try importView(arena.allocator(), work, context, diagnostic, opts, source);
    defer list.deinit(work);
    const view = list.items;
    const events = try alloc.alloc(schema.Event, view.len);
    var count: usize = 0;
    errdefer {
        for (events[0..count]) |event| event.free(alloc);
        alloc.free(events);
    }
    for (view, 0..) |event, i| {
        events[i] = try event.dupe(alloc);
        count += 1;
    }
    return events;
}

fn importView(alloc: std.mem.Allocator, work: std.mem.Allocator, context: []const pi.Entry, diagnostic: ?*pi.Diagnostic, opts: ImportOptions, source: ?*const pi.Session) !std.ArrayListUnmanaged(schema.Event) {
    const carriers = opts.pi_carriers;
    // The row scratch and nested values belong to the projection arena.
    // Keep the long, growing vector on a releasing allocator so old capacities
    // do not accumulate in the arena alongside the final owned results.
    var row: std.ArrayListUnmanaged(schema.Event) = .empty;
    var out: std.ArrayListUnmanaged(schema.Event) = .empty;
    errdefer out.deinit(work);

    // Exact native event records are an optional derived-view aid. They only
    // replace their ordinary Pi messages when the complete batch is retained
    // on this selected context; a branch/compaction may keep only a prefix.
    var covered: std.StringHashMapUnmanaged(void) = .empty;
    defer covered.deinit(alloc);
    var records: std.StringHashMapUnmanaged(void) = .empty;
    defer records.deinit(alloc);
    var positions: std.StringHashMapUnmanaged(usize) = .empty;
    defer positions.deinit(alloc);
    var proj: ImportProjection = .{ .context = context, .positions = &positions };
    for (context, 0..) |*entry, i| {
        if (entry.id()) |id| try positions.put(alloc, id, i);
        if (entry.kind == .context_edit) proj.edited_source = source;
    }
    for (context, 0..) |*entry, position| {
        if (!isNativeRecord(entry)) continue;
        if (diagnostic) |value| value.line = entry.source_line;
        const data = try nativeRecordData(entry);
        const ids_value = data.get("entryIds") orelse return error.MalformedSessionMetadata;
        const ids = switch (ids_value) {
            .array => |a| a,
            else => return error.MalformedSessionMetadata,
        };
        var complete = true;
        for (ids.items) |value| {
            const id = switch (value) {
                .string => |s| s,
                else => return error.MalformedSessionMetadata,
            };
            const target = positions.get(id);
            if (target == null or target.? >= position) {
                complete = false;
                continue;
            }
            // The canonical entry owns shell privacy. Ignore a stale native
            // copy of that batch and project its canonical entries instead.
            if (context[target.?].excludedBash()) complete = false;
        }
        if (!complete) continue;
        try records.put(alloc, entry.id() orelse return error.MalformedSessionMetadata, {});
        for (ids.items) |value| try covered.put(alloc, value.string, {});
    }

    try proj.resolve(alloc, work, source);

    var scratch = std.heap.ArenaAllocator.init(work);
    defer scratch.deinit();
    for (context) |*entry| {
        row.clearRetainingCapacity();
        if (diagnostic) |value| value.line = entry.source_line;
        if (entry.id()) |id| {
            if (covered.contains(id)) continue;
            if (records.contains(id)) {
                const data = try nativeRecordData(entry);
                var assistant: ?std.json.ObjectMap = null;
                if (if (carriers) data.get("piAssistantId") else null) |reference| {
                    if (reference != .string) return error.MalformedSessionMetadata;
                    const index = positions.get(reference.string) orelse return error.MalformedSessionMetadata;
                    const target = &context[index];
                    if (!std.mem.eql(u8, target.messageRole() orelse "", "assistant")) return error.MalformedSessionMetadata;
                    var member = false;
                    for (data.get("entryIds").?.array.items) |value| {
                        if (std.mem.eql(u8, value.string, reference.string)) member = true;
                    }
                    if (!member) return error.MalformedSessionMetadata;
                    assistant = target.messageObject().?;
                }
                var selected = entry.*;
                var owned: ?[]u8 = null;
                defer if (owned) |bytes| work.free(bytes);
                if (selected.packed_events) |*batch| {
                    if (batch.raw == null) {
                        owned = try batch.read(work, opts.file orelse return error.ReadOnlySession);
                        batch.raw = owned;
                    }
                }
                try importNativeRecord(alloc, &row, &selected, assistant, &proj, &scratch);
                try out.appendSlice(work, row.items);
                continue;
            }
        }
        try importEntry(alloc, &row, entry, carriers, &proj);
        try out.appendSlice(work, row.items);
    }
    return out;
}

fn isNativeRecord(entry: *const pi.Entry) bool {
    return entry.kind == .custom and std.mem.eql(u8, entry.customType() orelse "", "pz.events");
}

fn nativeRecordData(entry: *const pi.Entry) !std.json.ObjectMap {
    const value = entry.field("data") orelse return error.MalformedSessionMetadata;
    const data = switch (value) {
        .object => |o| o,
        else => return error.MalformedSessionMetadata,
    };
    if ((getInt(data, "version") orelse return error.MalformedSessionMetadata) != 1) return error.UnsupportedSessionMetadata;
    return data;
}

fn importNativeRecord(alloc: std.mem.Allocator, out: *std.ArrayListUnmanaged(schema.Event), entry: *const pi.Entry, assistant: ?std.json.ObjectMap, proj: *const ImportProjection, scratch: *std.heap.ArenaAllocator) !void {
    const data = try nativeRecordData(entry);
    const value = data.get("events") orelse return error.MalformedSessionMetadata;
    const events = switch (value) {
        .array => |a| a,
        else => return error.MalformedSessionMetadata,
    };
    var tools = try proj.nativeTools(alloc, data.get("entryIds").?.array.items);
    defer tools.deinit(alloc);
    const start = out.items.len;
    var rest: []const u8 = if (entry.packed_events) |batch| blk: {
        const bytes = batch.raw orelse return error.ReadOnlySession;
        break :blk bytes[1 .. bytes.len - 1];
    } else "";
    var index: usize = 0;
    while (true) {
        const temp = scratch.allocator();
        // Normalize each selected native event through the same Pi decoder
        // (including duplicate keys and numeric lexemes) as an editable read.
        const event = if (entry.packed_events != null) blk: {
            const token = spans.takeValue(&rest) orelse break;
            break :blk try codec.parseLeaky(temp, token, json_depth.piLimits(token.len, 3));
        } else blk: {
            if (index == events.items.len) break;
            index += 1;
            break :blk events.items[index - 1];
        };
        defer _ = scratch.reset(.retain_capacity);
        const raw = try std.json.Stringify.valueAlloc(temp, event, .{});
        var parsed = try schema.decodeSlice(temp, raw);
        defer parsed.deinit();
        try validateEventJson(parsed.value);
        var projected = parsed.value;
        if (projected.data == .tool_result) {
            const result = &projected.data.tool_result;
            if (tools.getPtr(result.id)) |pending| {
                if (pending.pop()) |target| try proj.applyNative(alloc, target, result);
            }
        }
        const copy = try projected.dupe(alloc);
        errdefer copy.free(alloc);
        try out.append(alloc, copy);
    }
    if (assistant) |message| {
        // appendEvents splits immediately after a complete carrier. Only its
        // final event may stand for the referenced complete ordinary message.
        if (out.items.len == start) return error.MalformedSessionMetadata;
        const last = &out.items[out.items.len - 1];
        switch (last.data) {
            .stop, .noop, .usage, .text, .thinking, .tool_call => {},
            else => return error.MalformedSessionMetadata,
        }
        try attachAssistant(alloc, last, message);
    }
}

/// Free the events `importEvents` returned.
pub fn freeEvents(alloc: std.mem.Allocator, events: []schema.Event) void {
    for (events) |ev| ev.free(alloc);
    alloc.free(events);
}

/// The package's `context` hook (`src/hooks/compaction-context.ts`), applied
/// while the session is replayed: the append chain replaces the one fallback
/// summary, and the tool outputs the compaction dropped carry the package's
/// omission marker.
const ImportProjection = struct {
    context: []const pi.Entry,
    positions: *const std.StringHashMapUnmanaged(usize),
    edited_source: ?*const pi.Session = null,
    branch: ?projection.BranchProjection = null,
    markers: std.StringHashMapUnmanaged([]const u8) = .empty,

    /// The hook consults the selected branch before Pi trims the retained
    /// context and applies edits. Only the projected context emits events.
    fn resolve(self: *ImportProjection, arena: std.mem.Allocator, work: std.mem.Allocator, source: ?*const pi.Session) !void {
        const latest = projection.findLatestCompaction(self.context) orelse return;
        const details = latest.field("details");
        const append = projection.isAppendDetails(details);
        var budget: ?projection.RetainedProjection = null;
        if (append) {
            if (!self.uniqueFallback(latest)) return;
        } else {
            budget = try projection.retainedProjectionOf(arena, details) orelse return;
            if (budget.?.omissions.len == 0) return;
        }
        const path: ?[]const pi.Entry = if (source) |doc| try pc.branchEntries(work, doc) else null;
        defer if (path) |entries| work.free(entries);
        const selected = path orelse self.context;
        if (append) {
            // A broken chain keeps Pi's complete fallback and its outputs.
            self.branch = try projection.branchProjection(arena, selected) orelse return;
            budget = try projection.retainedProjectionOf(arena, details) orelse return;
        }
        try self.resolveMarkers(arena, work, selected, budget.?);
    }

    /// The latest compaction itself must supply the only visible matching
    /// fallback. If replacement is ambiguous, the hook also skips its budget.
    fn uniqueFallback(self: *const ImportProjection, latest: *const pi.Entry) bool {
        const summary = latest.compactionSummary() orelse return false;
        for (self.context) |*entry| {
            if (entry == latest) continue;
            const other = switch (entry.kind) {
                .compaction => entry.compactionSummary() orelse continue,
                .message => blk: {
                    if (!std.mem.eql(u8, entry.messageRole() orelse "", "compactionSummary")) continue;
                    break :blk getString(entry.messageObject().?, "summary") orelse continue;
                },
                else => continue,
            };
            if (std.mem.eql(u8, summary, other)) return false;
        }
        return true;
    }

    fn isTool(entry: *const pi.Entry) bool {
        if (entry.kind != .message) return false;
        const role = entry.messageRole() orelse return false;
        return std.mem.eql(u8, role, "toolResult") or std.mem.eql(u8, role, "bashExecution");
    }

    fn callId(entry: *const pi.Entry) []const u8 {
        return getString(entry.messageObject().?, "toolCallId") orelse "";
    }

    fn sameMessage(original: *const pi.Entry, current: *const pi.Entry) bool {
        // Shallow branch copies share the message map. An edit clones it.
        const a = original.messageObject() orelse return false;
        const b = current.messageObject() orelse return false;
        return a.values().ptr == b.values().ptr;
    }

    const Target = struct {
        visible_id: ?[]const u8 = null,
        detached: ?*const pi.Entry = null,
    };

    fn resolveMarkers(self: *ImportProjection, arena: std.mem.Allocator, work: std.mem.Allocator, selected: []const pi.Entry, budget: projection.RetainedProjection) !void {
        var targets: std.StringHashMapUnmanaged(Target) = .empty;
        var calls: std.StringHashMapUnmanaged(void) = .empty;
        for (budget.omissions) |omission| try targets.put(arena, omission.entry_id, .{});
        for (selected) |*original| {
            const id = original.id() orelse continue;
            const target = targets.getPtr(id) orelse continue;
            if (!isTool(original)) continue;
            if (self.positions.get(id)) |i| {
                if (sameMessage(original, &self.context[i])) {
                    target.visible_id = id;
                    continue;
                }
            }
            target.detached = original;
            try calls.put(arena, callId(original), {});
        }

        // Only detached messages need the package's JSON.stringify fallback.
        // Index candidates once and mark ambiguous copies as unmatchable.
        if (calls.count() != 0) {
            var exact: std.StringHashMapUnmanaged(?[]const u8) = .empty;
            defer {
                var keys = exact.keyIterator();
                while (keys.next()) |key| work.free(key.*);
                exact.deinit(work);
            }
            for (self.context) |*candidate| {
                if (!isTool(candidate) or !calls.contains(callId(candidate))) continue;
                const key = try pc.jsonStringify(work, candidate.field("message").?);
                const slot = exact.getOrPut(work, key) catch |err| {
                    work.free(key);
                    return err;
                };
                if (slot.found_existing) work.free(key);
                slot.value_ptr.* = if (slot.found_existing) null else candidate.id();
            }
            var it = targets.valueIterator();
            while (it.next()) |target| {
                const original = target.detached orelse continue;
                const key = try pc.jsonStringify(work, original.field("message").?);
                defer work.free(key);
                target.visible_id = exact.get(key) orelse null;
            }
        }
        // Apply repeated decisions in persisted order, even for copied rows.
        for (budget.omissions) |omission| {
            const id = targets.get(omission.entry_id).?.visible_id orelse continue;
            try self.markers.put(arena, id, omission.marker);
        }
    }

    const NativeTools = std.StringHashMapUnmanaged(std.ArrayListUnmanaged(*const pi.Entry));

    /// One assistant row can cover many deltas. Pair only tool results,
    /// in batch order within each call ID, including repeated IDs.
    fn nativeTools(self: *const ImportProjection, arena: std.mem.Allocator, ids: []const std.json.Value) !NativeTools {
        var tools: NativeTools = .empty;
        if (self.markers.count() == 0 and self.edited_source == null) return tools;
        var i = ids.len;
        while (i > 0) {
            i -= 1;
            const entry = &self.context[self.positions.get(ids[i].string).?];
            if (entry.kind != .message or !std.mem.eql(u8, entry.messageRole() orelse "", "toolResult")) continue;
            const slot = try tools.getOrPut(arena, callId(entry));
            if (!slot.found_existing) slot.value_ptr.* = .empty;
            try slot.value_ptr.append(arena, entry);
        }
        return tools;
    }

    fn applyNative(self: *const ImportProjection, arena: std.mem.Allocator, entry: *const pi.Entry, result: *schema.Event.ToolResult) !void {
        const id = entry.id().?;
        const marker = self.markers.get(id);
        if (self.edited_source) |doc| {
            if (doc.findEntry(id)) |original| {
                if (!sameMessage(original, entry)) {
                    const content = entry.messageObject().?.get("content") orelse .null;
                    result.images = try contentImages(arena, content);
                    result.output = marker orelse try contentText(arena, content);
                    return;
                }
            }
        }
        if (marker) |text| result.output = text;
    }
};

fn importEntry(alloc: std.mem.Allocator, out: *std.ArrayListUnmanaged(schema.Event), entry: *const pi.Entry, carriers: bool, proj: *const ImportProjection) !void {
    // Pi 1.4.0 removed the legacy `retainedTail` compaction field: an entry
    // that still carries one is an ordinary compaction, and the field is
    // ignored. The entries a session contributes are its own tree.
    const own_time = entryTime(entry);
    const start = out.items.len;
    try importEntryOne(alloc, out, entry, carriers, proj);
    const message_ms = if (entry.messageObject()) |m| getInt(m, "timestamp") else null;
    for (out.items[start..]) |*event| {
        setEntryTime(event, own_time);
        event.pi_message_time = if (message_ms) |ms| .{ .ms = ms } else .absent;
    }
}

/// A compaction or branch summary becomes a user prompt. The Pi profile wraps it exactly as Pi's
/// `convertToLlm` does (`pi_compaction.zig`); native imports keep the raw summary.
fn appendSummaryPrompt(alloc: std.mem.Allocator, out: *std.ArrayListUnmanaged(schema.Event), summary: []const u8, kind: enum { compaction, branch }, pi_profile: bool) !void {
    const text = if (!pi_profile)
        try alloc.dupe(u8, summary)
    else switch (kind) {
        .compaction => try pc.compactionSummaryText(alloc, summary),
        .branch => try pc.branchSummaryText(alloc, summary),
    };
    errdefer alloc.free(text);
    try out.append(alloc, .{ .data = .{ .prompt = .{ .text = text } } });
}

fn importEntryOne(alloc: std.mem.Allocator, out: *std.ArrayListUnmanaged(schema.Event), entry: *const pi.Entry, carriers: bool, proj: *const ImportProjection) !void {
    switch (entry.kind) {
        .message => try importMessage(alloc, out, entry, carriers, proj),
        .compaction => {
            const summary = entry.compactionSummary() orelse return;
            // The package's `context` hook: the append chain of the branch
            // replaces the one fallback summary, and the trailing note the
            // compaction kept follows it (`src/core/compaction-chain.ts:560-606`).
            if (proj.branch) |branch| {
                if (std.mem.eql(u8, branch.entry_id, entry.id() orelse "")) {
                    for (branch.segments) |segment| {
                        try appendSummaryPrompt(alloc, out, segment.summary, .compaction, carriers);
                    }
                    if (branch.trailing.len != 0) {
                        const text = try alloc.dupe(u8, branch.trailing);
                        errdefer alloc.free(text);
                        try out.append(alloc, .{ .data = .{ .prompt = .{ .text = text } } });
                    }
                    return;
                }
            }
            try appendSummaryPrompt(alloc, out, summary, .compaction, carriers);
        },
        .branch_summary => {
            const summary = entry.branchSummaryText() orelse return;
            try appendSummaryPrompt(alloc, out, summary, .branch, carriers);
        },
        .custom_message => {
            if (std.mem.eql(u8, entry.customType() orelse "", "pi-plan-context")) return;
            if (std.mem.eql(u8, entry.customType() orelse "", "pi-plan-complete")) {
                try importCustom(alloc, out, entry, true);
                return;
            }
            const content = entry.field("content") orelse return;
            const text = try contentText(alloc, content);
            // The event owns the text from here on.
            if (text.len == 0) {
                alloc.free(text);
                return;
            }
            try out.append(alloc, .{ .data = .{ .prompt = .{ .text = text } } });
        },
        .session_info => try out.append(alloc, try titleEvent(alloc, entry)),
        // pi keeps these for its own bookkeeping; they are not part of the
        // context pi sends to the model either.
        .custom => {
            if (isNativeRecord(entry)) return;
            try importCustom(alloc, out, entry, false);
        },
        // Pi 1.4.0: `usage` is model-attributed bookkeeping that is not part of
        // the model context; keep the ledger row so a re-save reproduces it.
        .usage => try importUsageEntry(alloc, out, entry),
        // `context_edit` is applied by `pi.buildSessionProjection` before import,
        // so its effect is already in the imported content. The row itself names a
        // Pi entry id that the next export regenerates, so it is not replayed.
        .label, .model_change, .thinking_level_change, .context_edit, .unknown => {},
    }
}

/// Pi 1.4.0 `UsageEntry` back into the event that writes it.
fn importUsageEntry(alloc: std.mem.Allocator, out: *std.ArrayListUnmanaged(schema.Event), entry: *const pi.Entry) !void {
    const value = entry.field("usage") orelse return error.MalformedSessionMetadata;
    if (value != .object) return error.MalformedSessionMetadata;
    const kind = entry.stringField("kind") orelse return error.MalformedSessionMetadata;
    const provider = entry.stringField("provider") orelse return error.MalformedSessionMetadata;
    const model = entry.stringField("model") orelse return error.MalformedSessionMetadata;
    const usage = try usageOf(schema.Event.Usage, value.object);
    const owned_kind = try alloc.dupe(u8, kind);
    errdefer alloc.free(owned_kind);
    const owned_provider = try alloc.dupe(u8, provider);
    errdefer alloc.free(owned_provider);
    const owned_model = try alloc.dupe(u8, model);
    errdefer alloc.free(owned_model);
    const note = if (entry.stringField("note")) |n| try alloc.dupe(u8, n) else null;
    try out.append(alloc, .{ .data = .{ .usage_entry = .{
        .kind = owned_kind,
        .provider = owned_provider,
        .model = owned_model,
        .usage = usage,
        .note = note,
    } } });
}

/// Pi 1.4.0's system message is replayed into the model context as a system
/// message: the prompt sections, the tool loadout and the message time.
///
/// The event owns the copies `pi.systemMessage` made; the reader's own copy
/// is not freed twice.
fn importSystem(alloc: std.mem.Allocator, out: *std.ArrayListUnmanaged(schema.Event), entry: *const pi.Entry) !void {
    const held = (try pi.systemMessage(alloc, entry)) orelse return;
    try out.append(alloc, .{
        .at_ms = held.timestamp_ms,
        .data = .{ .system = .{
            .content = held.content,
            .sections = held.sections,
            .tools_added = held.tools_added,
            .tools_removed = held.tools_removed,
            .timestamp_ms = held.timestamp_ms,
        } },
    });
}

fn importCustom(alloc: std.mem.Allocator, out: *std.ArrayListUnmanaged(schema.Event), entry: *const pi.Entry, message: bool) !void {
    const custom_type = entry.customType() orelse return;
    const records = try alloc.alloc(schema.Event.Custom, 1);
    records[0] = .{
        .custom_type = try alloc.dupe(u8, custom_type),
        .data_json = try valueJson(alloc, entry.field(if (message) "content" else "data") orelse .null),
        .message = message,
        .display = if (entry.field("display")) |display| display == .bool and display.bool else false,
    };
    try out.append(alloc, .{ .custom = records });
}

/// The marker that replaces the tool output of an entry, when the compaction
/// dropped it (`applyRetainedToolOutputProjection`,
/// `src/core/tool-output-budget.ts:159-183`).
fn omittedMarker(proj: *const ImportProjection, entry: *const pi.Entry) ?[]const u8 {
    const id = entry.id() orelse return null;
    return proj.markers.get(id);
}

fn importMessage(alloc: std.mem.Allocator, out: *std.ArrayListUnmanaged(schema.Event), entry: *const pi.Entry, carriers: bool, proj: *const ImportProjection) !void {
    const message = entry.messageObject() orelse return;
    const role = getString(message, "role") orelse return;

    // Pi 1.4.0 system messages are model context: they are replayed as system
    // messages, never as user or assistant turns.
    if (std.mem.eql(u8, role, "system")) {
        try importSystem(alloc, out, entry);
        return;
    }
    if (std.mem.eql(u8, role, "assistant")) {
        const start = out.items.len;
        try importAssistant(alloc, out, message, carriers);
        if (out.items.len > start) out.items[out.items.len - 1].pi_assistant_end = true;
        return;
    }
    if (std.mem.eql(u8, role, "toolResult")) {
        const id = getString(message, "toolCallId") orelse "";
        const content = message.get("content") orelse std.json.Value{ .null = {} };
        // Avoid materializing large text that the compaction already omitted.
        const output = if (omittedMarker(proj, entry)) |marker|
            try alloc.dupe(u8, marker)
        else
            try contentText(alloc, content);
        errdefer alloc.free(output);
        const images = try contentImages(alloc, content);
        errdefer freeImages(alloc, images);
        const owned_id = try alloc.dupe(u8, id);
        errdefer alloc.free(owned_id);
        const is_err = getBool(message, "isError") orelse false;
        const details = if (message.get("details")) |value| try valueJson(alloc, value) else null;
        errdefer if (details) |json| alloc.free(json);
        try out.append(alloc, .{ .data = .{ .tool_result = .{ .id = owned_id, .output = output, .is_err = is_err, .images = images, .details_json = details } } });
        return;
    }
    if (std.mem.eql(u8, role, "bashExecution")) {
        const omitted = omittedMarker(proj, entry);
        const borrowed: schema.Event = .{ .data = .{ .tool_result = .{
            .id = "",
            .output = omitted orelse getString(message, "output") orelse "",
            .is_err = try bashExitFailed(message),
            .bash = .{
                .command = getString(message, "command") orelse "",
                .exit_code = getInt(message, "exitCode"),
                .cancelled = getBool(message, "cancelled") orelse false,
                .truncated = getBool(message, "truncated") orelse false,
                .full_output_path = if (omitted != null) null else getString(message, "fullOutputPath"),
                .exclude_from_context = entry.excludedBash(),
            },
        } } };
        const owned = try borrowed.dupe(alloc);
        errdefer owned.free(alloc);
        try out.append(alloc, owned);
        return;
    }
    if (std.mem.eql(u8, role, "user")) {
        const content = message.get("content") orelse std.json.Value{ .null = {} };
        const text = try contentText(alloc, content);
        errdefer alloc.free(text);
        const images = try contentImages(alloc, content);
        errdefer freeImages(alloc, images);
        // The event owns the text from here on.
        if (text.len == 0 and images == null) {
            alloc.free(text);
            return;
        }
        try out.append(alloc, .{ .data = .{ .prompt = .{ .text = text, .images = images } } });
        return;
    }
    if (std.mem.eql(u8, role, "custom")) {
        const text = getString(message, "text") orelse "";
        if (text.len == 0) return;
        try out.append(alloc, .{ .data = .{ .prompt = .{ .text = try alloc.dupe(u8, text) } } });
        return;
    }
    if (std.mem.eql(u8, role, "branchSummary") or std.mem.eql(u8, role, "compactionSummary")) {
        const text = getString(message, "summary") orelse "";
        if (text.len == 0) return;
        try appendSummaryPrompt(alloc, out, text, if (std.mem.eql(u8, role, "branchSummary")) .branch else .compaction, carriers);
        return;
    }
}

fn importAssistant(alloc: std.mem.Allocator, out: *std.ArrayListUnmanaged(schema.Event), message: std.json.ObjectMap, carriers: bool) !void {
    const start = out.items.len;
    var has_history = false;
    if (message.get("content")) |content| {
        switch (content) {
            .array => |blocks| {
                for (blocks.items) |block| {
                    const obj = switch (block) {
                        .object => |o| o,
                        else => continue,
                    };
                    const kind = getString(obj, "type") orelse continue;
                    if (std.mem.eql(u8, kind, "text")) {
                        const text = getString(obj, "text") orelse continue;
                        try out.append(alloc, .{ .data = .{ .text = .{ .text = try alloc.dupe(u8, text) } } });
                        has_history = true;
                    } else if (std.mem.eql(u8, kind, "thinking")) {
                        const thinking = getString(obj, "thinking") orelse continue;
                        try out.append(alloc, .{ .data = .{ .thinking = .{ .text = try alloc.dupe(u8, thinking) } } });
                    } else if (std.mem.eql(u8, kind, "toolCall")) {
                        const id = getString(obj, "id") orelse "";
                        const name = getString(obj, "name") orelse "";
                        const arguments = obj.get("arguments") orelse std.json.Value{ .null = {} };
                        // Native metadata can be absent after a partial-batch
                        // compaction. Only our explicit depth fallback is raw;
                        // ordinary JSON string arguments must keep their quotes.
                        const args = if (arguments == .string and (getBool(obj, "pz.rawArguments") orelse false))
                            try alloc.dupe(u8, arguments.string)
                        else
                            try valueJson(alloc, arguments);
                        try out.append(alloc, .{ .data = .{ .tool_call = .{
                            .id = try alloc.dupe(u8, id),
                            .name = try alloc.dupe(u8, name),
                            .args = args,
                        } } });
                        has_history = true;
                    }
                }
            },
            else => {},
        }
    }

    var stopped = false;
    // Native mode keeps the pre-carrier lenient usage projection exactly.
    const native_usage: ?std.json.ObjectMap = if (carriers) null else blk: {
        const usage = message.get("usage") orelse break :blk null;
        break :blk switch (usage) {
            .object => |o| o,
            else => return,
        };
    };
    if (native_usage) |obj| {
        if (!has_history) if (getString(message, "stopReason")) |reason| {
            const stop = stopReasonFromPi(reason);
            if (stop == .err or stop == .canceled) {
                try out.append(alloc, .{ .data = .{ .stop = .{ .reason = stop } } });
                stopped = true;
            }
        };
        try out.append(alloc, .{ .data = .{ .usage = .{
            .in_tok = @intCast(@max(getInt(obj, "input") orelse 0, 0)),
            .out_tok = @intCast(@max(getInt(obj, "output") orelse 0, 0)),
            .tot_tok = @intCast(@max(getInt(obj, "totalTokens") orelse 0, 0)),
            .cache_read = @intCast(@max(getInt(obj, "cacheRead") orelse 0, 0)),
            .cache_write = @intCast(@max(getInt(obj, "cacheWrite") orelse 0, 0)),
        } } });
    }
    if (if (carriers) try usageObject(message) else null) |obj| {
        // Replay keeps text/tool calls, but not thinking, as assistant history.
        // Without such an item it is still ended on the preceding response:
        // usage before this stop would overwrite that response's usage. Close
        // an empty failed response first; its usage remains an event without
        // becoming a successful estimate anchor or a synthetic native message.
        if (!has_history) if (getString(message, "stopReason")) |reason| {
            const stop = stopReasonFromPi(reason);
            if (stop == .err or stop == .canceled) {
                try out.append(alloc, .{ .data = .{ .stop = .{ .reason = stop } } });
                stopped = true;
            }
        };
        try out.append(alloc, .{ .data = .{ .usage = try usageOf(schema.Event.Usage, obj) } });
    }

    if (!stopped) if (getString(message, "stopReason")) |reason| {
        try out.append(alloc, .{ .data = .{ .stop = .{ .reason = stopReasonFromPi(reason) } } });
    };
    // One private complete response, attached to an existing event. This also
    // retains thinking-only/empty responses without inventing a public variant.
    // Native mode neither attaches nor invents the noop event.
    if (!carriers) return;
    if (out.items.len == start) try out.append(alloc, .{ .data = .{ .noop = {} } });
    try attachAssistant(alloc, &out.items[out.items.len - 1], message);
}

fn attachAssistant(alloc: std.mem.Allocator, event: *schema.Event, message: std.json.ObjectMap) !void {
    const owner = try alloc.create(api.OwnedPiAssistant);
    errdefer alloc.destroy(owner);
    owner.* = try assistantFromMessage(alloc, message);
    event.pi_owner = owner;
    event.pi_assistant = &owner.value;
}

/// Fixed-size lossless projection keeps WTF-8 strings and number lexemes intact
/// and exposes allocation failure as OutOfMemory, not writer WriteFailed.
fn valueJson(alloc: std.mem.Allocator, value: std.json.Value) ![]u8 {
    const raw = try alloc.alloc(u8, try json_depth.valueSize(value, 0, json_depth.max_bytes));
    errdefer alloc.free(raw);
    var writer = std.Io.Writer.fixed(raw);
    try codec.write(&writer, value, json_depth.max_depth);
    return raw;
}

/// Replay is an intentional JSON.parse boundary. Preserve raw document lexemes
/// until here, then let the shared strict parser produce JS binary64 and WTF-8.
fn assistantFromMessage(alloc: std.mem.Allocator, message: std.json.ObjectMap) !api.OwnedPiAssistant {
    const raw = try valueJson(alloc, .{ .object = message });
    defer alloc.free(raw);
    const owner = try alloc.create(pj.Parsed);
    errdefer alloc.destroy(owner);
    owner.* = try pj.parseStrict(alloc, raw, json_depth.piLimits(raw.len, 0));
    errdefer owner.deinit();
    const ar = owner.arena.allocator();
    const obj = owner.value.object;
    var content: std.ArrayListUnmanaged(api.PiContent) = .empty;
    if (obj.get("content")) |blocks| if (blocks == .array) {
        for (blocks.array) |block| {
            if (block != .object) continue;
            const kind = pjString(block.object, "type") orelse continue;
            if (std.mem.eql(u8, kind, "text")) {
                try content.append(ar, .{ .text = pjString(block.object, "text") orelse continue });
            } else if (std.mem.eql(u8, kind, "thinking")) {
                const redacted = block.object.get("redacted");
                try content.append(ar, .{ .thinking = .{
                    .text = pjString(block.object, "thinking") orelse continue,
                    .signature = pjString(block.object, "thinkingSignature"),
                    .redacted = if (redacted != null and redacted.? == .bool) redacted.?.bool else null,
                } });
            } else if (std.mem.eql(u8, kind, "toolCall")) {
                const args = block.object.get("arguments") orelse .null;
                const marker = block.object.get("pz.rawArguments");
                const raw_args = args == .string and marker != null and marker.? == .bool and marker.?.bool;
                try content.append(ar, .{ .tool_call = .{
                    .call = .{
                        .id = pjString(block.object, "id") orelse "",
                        .name = pjString(block.object, "name") orelse "",
                        // A raw-depth fallback is the original JSON bytes, not
                        // a live string argument that stringify would quote.
                        .args = if (raw_args) args.string else try pj.stringify(ar, args, schema.pi_assistant_limits),
                        .pi_args = if (raw_args) null else args,
                    },
                    .thought_signature = pjString(block.object, "thoughtSignature"),
                } });
            }
        }
    };
    const usage: ?api.Usage = if (try usageObject(message)) |value| try usageOf(api.Usage, value) else null;
    return .{ .owner = owner, .alloc = alloc, .value = .{
        .api = pjString(obj, "api") orelse "",
        .provider = pjString(obj, "provider") orelse "",
        .model = pjString(obj, "model") orelse "",
        .content = try content.toOwnedSlice(ar),
        .stop_reason = if (pjString(obj, "stopReason")) |reason| @fromBackingInt(@intCast(@backingInt(stopReasonFromPi(reason)))) else null,
        .usage = usage,
        .error_message = pjString(obj, "errorMessage"),
    } };
}

fn pjString(obj: pj.Object, key: []const u8) ?[]const u8 {
    const v = obj.get(key) orelse return null;
    return if (v == .string) v.string else null;
}

fn put(ar: std.mem.Allocator, obj: *pj.Object, key: []const u8, value: pj.Value) !void {
    try obj.properties.put(ar, key, value);
}

/// This is the deliberate JSON.stringify persistence boundary. Live graphs are
/// never replaced by this projection; NaN/Infinity/-0 project only in these
/// emitted bytes, and all strings use the shared JS escaping/key algorithm.
fn assistantMessage(ar: std.mem.Allocator, assistant: api.PiAssistant) !std.json.ObjectMap {
    var obj: pj.Object = .{};
    try put(ar, &obj, "role", .{ .string = "assistant" });
    try put(ar, &obj, "api", .{ .string = assistant.api });
    try put(ar, &obj, "provider", .{ .string = assistant.provider });
    try put(ar, &obj, "model", .{ .string = assistant.model });
    const blocks = try ar.alloc(pj.Value, assistant.content.len);
    for (assistant.content, blocks) |source, *dst| {
        var b: pj.Object = .{};
        switch (source) {
            .text => |text| {
                try put(ar, &b, "type", .{ .string = "text" });
                try put(ar, &b, "text", .{ .string = text });
            },
            .thinking => |t| {
                try put(ar, &b, "type", .{ .string = "thinking" });
                try put(ar, &b, "thinking", .{ .string = t.text });
                if (t.signature) |s| try put(ar, &b, "thinkingSignature", .{ .string = s });
                if (t.redacted) |r| try put(ar, &b, "redacted", .{ .bool = r });
            },
            .tool_call => |t| {
                try put(ar, &b, "type", .{ .string = "toolCall" });
                try put(ar, &b, "id", .{ .string = t.call.id });
                try put(ar, &b, "name", .{ .string = t.call.name });
                // Byte-only calls include detached raw-depth fallbacks. Use
                // the same argument policy as ordinary event export so the
                // marker survives reexport and real JSON strings stay quoted.
                const form: ArgumentForm = if (t.call.pi_args == null) try argumentForm(t.call.args) else .json;
                const args = if (t.call.pi_args) |v| v else switch (form) {
                    .json => (try pj.parseStrict(ar, t.call.args, json_depth.piLimits(t.call.args.len, json_depth.argument_parents))).value,
                    .text, .raw => pj.Value{ .string = t.call.args },
                };
                try put(ar, &b, "arguments", args);
                if (form == .raw) try put(ar, &b, "pz.rawArguments", .{ .bool = true });
                if (t.thought_signature) |s| try put(ar, &b, "thoughtSignature", .{ .string = s });
            },
        }
        dst.* = .{ .object = b };
    }
    try put(ar, &obj, "content", .{ .array = blocks });
    if (assistant.stop_reason) |reason| try put(ar, &obj, "stopReason", .{ .string = stopReasonToPi(@fromBackingInt(@intCast(@backingInt(reason)))) });
    if (assistant.error_message) |s| try put(ar, &obj, "errorMessage", .{ .string = s });
    if (assistant.usage) |usage| {
        var u: pj.Object = .{};
        try put(ar, &u, "input", .{ .number = try usageFloat(usage.in_tok) });
        try put(ar, &u, "output", .{ .number = try usageFloat(usage.out_tok) });
        try put(ar, &u, "totalTokens", .{ .number = try usageFloat(usage.tot_tok) });
        try put(ar, &u, "cacheRead", .{ .number = try usageFloat(usage.cache_read) });
        try put(ar, &u, "cacheWrite", .{ .number = try usageFloat(usage.cache_write) });
        try put(ar, &obj, "usage", .{ .object = u });
    }
    const raw = try pj.stringify(ar, .{ .object = obj }, schema.pi_assistant_limits);
    return (try codec.parseLeaky(ar, raw, json_depth.piLimits(raw.len, 0))).object;
}

// ---------------------------------------------------------------------------
// pz -> pi
// ---------------------------------------------------------------------------

/// The pi session pz events hold.
///
/// The assistant blocks of one turn become one assistant message, the way
/// pi keeps them: a turn that wrote text and called a tool is one message
/// with two blocks. The usage and the stop reason pi keeps inside the
/// message go back inside it.
pub fn exportSession(alloc: std.mem.Allocator, events: []const schema.Event, options: ExportOptions) !pi.Session {
    var session = try pi.initSession(alloc, .{
        .id = options.session_id,
        .timestamp = options.timestamp,
        .cwd = options.cwd,
        .parent_session = options.parent_session,
        .version = pi.current_version,
    });
    errdefer session.deinit();

    const arena = session.allocator();
    var counter: u64 = 0;
    var parent: ?[]const u8 = null;
    var tool_names: std.StringHashMapUnmanaged([]const u8) = .empty;

    // The assistant message being built.
    var pending: ?Pending = null;
    var previous: ?schema.Event.State = null;

    for (events) |ev| {
        try validateEventJson(ev);
        if (options.include_selection) {
            if (ev.state) |state| {
                const changed_model = previous == null or !std.mem.eql(u8, previous.?.provider, state.provider) or !std.mem.eql(u8, previous.?.model, state.model);
                const changed_level = previous == null or !std.mem.eql(u8, previous.?.thinking, state.thinking);
                if (changed_model or changed_level) try flushAssistant(&session, &pending, &parent, &counter);
                if (changed_model) {
                    const id = try pi.entryIdAlloc(arena, counter);
                    counter += 1;
                    try pi.appendEntry(&session, try pi.newModelChange(arena, id, parent, try timestampOf(arena, ev, options), try arena.dupe(u8, state.provider), try arena.dupe(u8, state.model)));
                    parent = id;
                }
                if (changed_level) {
                    const id = try pi.entryIdAlloc(arena, counter);
                    counter += 1;
                    try pi.appendEntry(&session, try pi.newThinkingLevelChange(arena, id, parent, try timestampOf(arena, ev, options), try arena.dupe(u8, state.thinking)));
                    parent = id;
                }
                previous = state;
            }
        }
        if (ev.custom) |records| {
            for (records) |custom| {
                try flushAssistant(&session, &pending, &parent, &counter);
                const id = try pi.entryIdAlloc(arena, counter);
                counter += 1;
                const data = try codec.parseLeaky(arena, custom.data_json, json_depth.piLimits(custom.data_json.len, 1));
                const custom_type = try arena.dupe(u8, custom.custom_type);
                const timestamp = try timestampOf(arena, ev, options);
                const entry = if (custom.message)
                    try pi.newCustomMessage(arena, id, parent, timestamp, custom_type, data, custom.display)
                else
                    try pi.newCustom(arena, id, parent, timestamp, custom_type, data);
                try pi.appendEntry(&session, entry);
                parent = id;
            }
        }
        switch (ev.data) {
            .noop => {
                if (ev.name) |name| {
                    try flushAssistant(&session, &pending, &parent, &counter);
                    const id = try pi.entryIdAlloc(arena, counter);
                    counter += 1;
                    try pi.appendEntry(&session, try pi.newSessionInfo(
                        arena,
                        id,
                        parent,
                        try timestampOf(arena, ev, options),
                        try arena.dupe(u8, name),
                    ));
                    parent = id;
                }
            },
            .prompt => |text| {
                try flushAssistant(&session, &pending, &parent, &counter);
                const id = try pi.entryIdAlloc(arena, counter);
                counter += 1;
                var message: std.json.ObjectMap = try pi.newObjectMap(arena);
                try message.put(arena, "role", .{ .string = "user" });
                try message.put(arena, "content", try promptContent(arena, text));
                try putMessageTime(arena, &message, messageTime(&ev));
                try pi.appendEntry(&session, try pi.newMessage(arena, id, parent, try timestampOf(arena, ev, options), message));
                parent = id;
            },
            .text => |text| {
                try ensureAssistant(arena, &pending, ev, options);
                try addBlock(arena, pending.?.message, "text", "text", text.text);
            },
            .thinking => |text| {
                try ensureAssistant(arena, &pending, ev, options);
                try addBlock(arena, pending.?.message, "thinking", "thinking", text.text);
            },
            .tool_call => |call| {
                try tool_names.put(arena, call.id, call.name);
                try ensureAssistant(arena, &pending, ev, options);
                var block: std.json.ObjectMap = try pi.newObjectMap(arena);
                try block.put(arena, "type", .{ .string = "toolCall" });
                try block.put(arena, "id", .{ .string = try arena.dupe(u8, call.id) });
                try block.put(arena, "name", .{ .string = try arena.dupe(u8, call.name) });
                const arguments = try argsValue(arena, call.args);
                try block.put(arena, "arguments", arguments.value);
                if (arguments.raw) try block.put(arena, "pz.rawArguments", .{ .bool = true });
                try addContentBlock(pending.?.message, block);
            },
            .tool_result => |result| {
                try flushAssistant(&session, &pending, &parent, &counter);
                const id = try pi.entryIdAlloc(arena, counter);
                counter += 1;
                var message: std.json.ObjectMap = try pi.newObjectMap(arena);
                if (result.bash) |b| {
                    try message.put(arena, "role", .{ .string = "bashExecution" });
                    try message.put(arena, "command", .{ .string = try arena.dupe(u8, b.command) });
                    try message.put(arena, "output", .{ .string = try arena.dupe(u8, result.output) });
                    if (b.exit_code) |code| try message.put(arena, "exitCode", .{ .integer = code });
                    try message.put(arena, "cancelled", .{ .bool = b.cancelled });
                    try message.put(arena, "truncated", .{ .bool = b.truncated });
                    if (b.full_output_path) |path| try message.put(arena, "fullOutputPath", .{ .string = try arena.dupe(u8, path) });
                    try message.put(arena, "excludeFromContext", .{ .bool = b.exclude_from_context });
                } else {
                    try message.put(arena, "role", .{ .string = "toolResult" });
                    try message.put(arena, "toolCallId", .{ .string = try arena.dupe(u8, result.id) });
                    try message.put(arena, "toolName", .{ .string = try arena.dupe(u8, tool_names.get(result.id) orelse "") });
                    try message.put(arena, "content", try promptContent(arena, .{ .text = result.output, .images = result.images }));
                    try message.put(arena, "isError", .{ .bool = result.is_err });
                    if (result.details_json) |json| {
                        const value = try codec.parseLeaky(arena, json, json_depth.piLimits(json.len, 2));
                        try message.put(arena, "details", value);
                    }
                }
                try putMessageTime(arena, &message, messageTime(&ev));
                try pi.appendEntry(&session, try pi.newMessage(arena, id, parent, try timestampOf(arena, ev, options), message));
                parent = id;
            },
            .usage => |usage| {
                try ensureAssistant(arena, &pending, ev, options);
                var obj: std.json.ObjectMap = try pi.newObjectMap(arena);
                try obj.put(arena, "input", try usageNumber(arena, usage.in_tok));
                try obj.put(arena, "output", try usageNumber(arena, usage.out_tok));
                try obj.put(arena, "cacheRead", try usageNumber(arena, usage.cache_read));
                try obj.put(arena, "cacheWrite", try usageNumber(arena, usage.cache_write));
                try obj.put(arena, "totalTokens", try usageNumber(arena, usage.tot_tok));
                try pending.?.message.put(arena, "usage", .{ .object = obj });
            },
            // Pi 1.4.0 `appendUsage`: model-attributed usage that stays out of the
            // model context. It is a child entry of the current leaf, like every
            // other bookkeeping entry.
            .usage_entry => |entry| {
                try flushAssistant(&session, &pending, &parent, &counter);
                const id = try pi.entryIdAlloc(arena, counter);
                counter += 1;
                try pi.appendEntry(&session, try pi.newUsage(
                    arena,
                    id,
                    parent,
                    try timestampOf(arena, ev, options),
                    try arena.dupe(u8, entry.kind),
                    try arena.dupe(u8, entry.provider),
                    try arena.dupe(u8, entry.model),
                    try usageValue(arena, entry.usage),
                    if (entry.note) |note| try arena.dupe(u8, note) else null,
                ));
                parent = id;
            },
            // Pi 1.4.0 `appendContextEdit`: `replacement: null` omits the target
            // from the model context, `{content}` replaces only its content.
            .context_edit => |edit| {
                try flushAssistant(&session, &pending, &parent, &counter);
                const id = try pi.entryIdAlloc(arena, counter);
                counter += 1;
                const replacement: ?std.json.Value = if (edit.content_json) |json| blk: {
                    var object: std.json.ObjectMap = try pi.newObjectMap(arena);
                    try object.put(arena, "content", try codec.parseLeaky(arena, json, json_depth.piLimits(json.len, 2)));
                    break :blk .{ .object = object };
                } else null;
                try pi.appendEntry(&session, try pi.newContextEdit(
                    arena,
                    id,
                    parent,
                    try timestampOf(arena, ev, options),
                    try arena.dupe(u8, edit.target_id),
                    replacement,
                ));
                parent = id;
            },
            .stop => |stop| {
                try ensureAssistant(arena, &pending, ev, options);
                try pending.?.message.put(arena, "stopReason", .{ .string = stopReasonToPi(stop.reason) });
            },
            .err => |text| {
                try ensureAssistant(arena, &pending, ev, options);
                try pending.?.message.put(arena, "stopReason", .{ .string = "error" });
                try pending.?.message.put(arena, "errorMessage", .{ .string = try arena.dupe(u8, text.text) });
            },
            .system => |system| {
                // Pi 1.4.0's system message: the prompt sections and the tool
                // loadout, written as a `message` entry with the system role.
                try flushAssistant(&session, &pending, &parent, &counter);
                const id = try pi.entryIdAlloc(arena, counter);
                counter += 1;
                const entry = try pi.newSystemMessage(arena, id, parent, try timestampOf(arena, ev, options), .{
                    .content = system.content,
                    .sections = system.sections,
                    .tools_added = system.tools_added,
                    .tools_removed = system.tools_removed,
                    .timestamp_ms = system.timestamp_ms,
                });
                try pi.appendEntry(&session, entry);
                parent = id;
            },
        }
        if (ev.pi_assistant) |assistant| {
            try ensureAssistant(arena, &pending, ev, options);
            pending.?.message.* = try assistantMessage(arena, assistant.*);
        }
        if (ev.pi_assistant_end) try flushAssistant(&session, &pending, &parent, &counter);
    }
    try flushAssistant(&session, &pending, &parent, &counter);
    return session;
}

/// The pi session file pz events hold.
///
/// Returns false and writes nothing when the session holds no assistant
/// message: pi creates the file only after the first reply.
pub fn exportFile(
    alloc: std.mem.Allocator,
    dir: std.Io.Dir,
    name: []const u8,
    events: []const schema.Event,
    options: ExportOptions,
) !bool {
    var session = try exportSession(alloc, events, options);
    defer session.deinit();
    const bytes = try pi.writeSessionAlloc(alloc, &session);
    defer alloc.free(bytes);
    return pi.writeSessionFileWithheld(dir, name, bytes, &session);
}

/// Read a pi session file and turn it into pz events.
pub fn importFile(alloc: std.mem.Allocator, dir: std.Io.Dir, name: []const u8) ![]schema.Event {
    var session = try pi.readSessionFile(alloc, dir, name);
    defer session.deinit();
    return importEvents(alloc, &session);
}

// ---------------------------------------------------------------------------
// helpers
// ---------------------------------------------------------------------------

/// Zero is the native event sentinel, but a valid time on a Pi message.
fn messageTime(event: *const schema.Event) ?i64 {
    return switch (event.pi_message_time) {
        .native => if (event.at_ms == 0) null else event.at_ms,
        .absent => null,
        .ms => |ms| ms,
    };
}

fn putMessageTime(arena: std.mem.Allocator, message: *std.json.ObjectMap, time: ?i64) !void {
    if (time) |ms| try message.put(arena, "timestamp", .{ .integer = ms });
}

/// The assistant message being built, and the time it happened.
///
/// The message is held by pointer: the map grows as the turn does, and a
/// copy of it would not see the fields that were added after the copy.
const Pending = struct {
    message: *std.json.ObjectMap,
    timestamp: []const u8,
    message_ms: ?i64,
};

fn ensureAssistant(arena: std.mem.Allocator, pending: *?Pending, ev: schema.Event, options: ExportOptions) !void {
    if (pending.* != null) return;
    const holder = try arena.create(std.json.ObjectMap);
    holder.* = try pi.newObjectMap(arena);
    try holder.put(arena, "role", .{ .string = "assistant" });
    try holder.put(arena, "api", .{ .string = try arena.dupe(u8, options.api) });
    try holder.put(arena, "provider", .{ .string = try arena.dupe(u8, options.provider) });
    try holder.put(arena, "model", .{ .string = try arena.dupe(u8, options.model) });
    try holder.put(arena, "content", .{ .array = .init(arena) });
    pending.* = .{
        .message = holder,
        .timestamp = try timestampOf(arena, ev, options),
        .message_ms = messageTime(&ev),
    };
}

fn addBlock(arena: std.mem.Allocator, message: *std.json.ObjectMap, kind: []const u8, field: []const u8, text: []const u8) !void {
    var block: std.json.ObjectMap = try pi.newObjectMap(arena);
    try block.put(arena, "type", .{ .string = kind });
    try block.put(arena, field, .{ .string = try arena.dupe(u8, text) });
    try addContentBlock(message, block);
}

fn addContentBlock(message: *std.json.ObjectMap, block: std.json.ObjectMap) !void {
    const content = message.getPtr("content") orelse return;
    switch (content.*) {
        .array => |*array| try array.append(.{ .object = block }),
        else => {},
    }
}

fn flushAssistant(
    session: *pi.Session,
    pending: *?Pending,
    parent: *?[]const u8,
    counter: *u64,
) !void {
    const held = pending.* orelse return;
    pending.* = null;
    const arena = session.allocator();
    const id = try pi.entryIdAlloc(arena, counter.*);
    counter.* += 1;
    // A complete provider response can replace the accumulated message map.
    try putMessageTime(arena, held.message, held.message_ms);
    try pi.appendEntry(session, try pi.newMessage(arena, id, parent.*, held.timestamp, held.message.*));
    parent.* = id;
}

fn textContent(arena: std.mem.Allocator, text: []const u8) !std.json.Value {
    var block: std.json.ObjectMap = try pi.newObjectMap(arena);
    try block.put(arena, "type", .{ .string = "text" });
    try block.put(arena, "text", .{ .string = try arena.dupe(u8, text) });
    var array: std.json.Array = .init(arena);
    try array.append(.{ .object = block });
    return .{ .array = array };
}

fn promptContent(arena: std.mem.Allocator, text: schema.Event.Text) !std.json.Value {
    var value = try textContent(arena, text.text);
    if (text.images) |images| {
        for (images) |image| {
            var block = try pi.newObjectMap(arena);
            try block.put(arena, "type", .{ .string = "image" });
            try block.put(arena, "mimeType", .{ .string = try arena.dupe(u8, image.mime_type) });
            try block.put(arena, "data", .{ .string = try arena.dupe(u8, image.data) });
            try value.array.append(.{ .object = block });
        }
    }
    return value;
}

fn contentImages(alloc: std.mem.Allocator, content: std.json.Value) !?[]const schema.ImagePart {
    const blocks = switch (content) {
        .array => |a| a,
        else => return null,
    };
    var images: std.ArrayListUnmanaged(schema.ImagePart) = .empty;
    errdefer {
        for (images.items) |image| {
            alloc.free(image.mime_type);
            alloc.free(image.data);
        }
        images.deinit(alloc);
    }
    for (blocks.items) |block| {
        const obj = switch (block) {
            .object => |o| o,
            else => continue,
        };
        if (!std.mem.eql(u8, getString(obj, "type") orelse "", "image")) continue;
        const mime = getString(obj, "mimeType") orelse return error.MalformedImage;
        const data = getString(obj, "data") orelse return error.MalformedImage;
        const owned_mime = try alloc.dupe(u8, mime);
        errdefer alloc.free(owned_mime);
        const owned_data = try alloc.dupe(u8, data);
        errdefer alloc.free(owned_data);
        try images.append(alloc, .{ .mime_type = owned_mime, .data = owned_data });
    }
    if (images.items.len == 0) {
        images.deinit(alloc);
        return null;
    }
    return try images.toOwnedSlice(alloc);
}

fn freeImages(alloc: std.mem.Allocator, images: ?[]const schema.ImagePart) void {
    for (images orelse return) |image| {
        alloc.free(image.mime_type);
        alloc.free(image.data);
    }
    alloc.free(images.?);
}

test "session depth: the legacy retained tail is ignored" {
    const alloc = std.testing.allocator;
    const raw = @import("depth_fixture.zig").header ++
        "{\"type\":\"compaction\",\"id\":\"a\",\"parentId\":null,\"timestamp\":\"1970-01-01T00:00:02.000Z\",\"summary\":\"outer\",\"retainedTail\":[" ++
        "{\"type\":\"compaction\",\"summary\":\"inner\",\"retainedTail\":[{\"type\":\"message\",\"message\":{\"role\":\"user\",\"content\":\"kept\"}}]}," ++
        "{\"type\":\"session_info\",\"name\":\"sibling\",\"timestamp\":\"1970-01-01T00:00:03.000Z\"}]}\n";
    var session = try pi.parseSession(alloc, raw);
    defer session.deinit();
    const events = try importEvents(alloc, &session);
    defer freeEvents(alloc, events);
    var text: std.Io.Writer.Allocating = .init(alloc);
    defer text.deinit();
    for (events) |event| {
        try text.writer.print("{s}@{d};", .{ event.name orelse event.data.prompt.text, event.at_ms });
    }
    // Pi 1.4.0 removed the field: the compaction is an ordinary one, so only
    // its own summary reaches the model context.
    try (@import("ohsnap"){}).snap(@src(),
        \\[]u8
        \\  "outer@2000;"
    ).expectEqual(text.written());
}

test "session depth: raw arguments roundtrip without native records and strings stay JSON" {
    const alloc = std.testing.allocator;
    const depth_fixture = @import("depth_fixture.zig");
    for (depth_fixture.levels) |levels| {
        const deep = try depth_fixture.nested(alloc, levels);
        defer alloc.free(deep);
        const quoted = try std.json.Stringify.valueAlloc(alloc, deep, .{});
        defer alloc.free(quoted);
        // A JSON string containing deep-looking text is only one value deep.
        for ([_][]const u8{ deep, quoted }) |args| {
            var session = try exportSession(alloc, &.{.{ .data = .{ .tool_call = .{ .id = "tc", .name = "bash", .args = args } } }}, .{ .session_id = "s", .cwd = "synthetic", .timestamp = "" });
            defer session.deinit();
            const events = try importEvents(alloc, &session);
            defer freeEvents(alloc, events);
            try std.testing.expectEqual(@as(usize, 1), events.len);
            try std.testing.expect(std.mem.eql(u8, args, events[0].data.tool_call.args));
        }
    }
}

fn expectDuplicateJson(field: enum { arguments, custom, custom_message, details }) !void {
    const alloc = std.testing.allocator;
    const json = "{\"x\":[1],\"x\":2,\"nested\":{\"v\":0,\"v\":3},\"same\":false,\"\\u0073ame\":true}";
    const event: schema.Event = switch (field) {
        .arguments => .{ .data = .{ .tool_call = .{ .id = "tc", .name = "bash", .args = json } } },
        .custom => .{ .custom = &.{.{ .custom_type = "plugin", .data_json = json }} },
        // This structured custom message is retained as metadata on projection.
        .custom_message => .{ .custom = &.{.{ .custom_type = "pi-plan-complete", .data_json = json, .message = true }} },
        .details => .{ .data = .{ .tool_result = .{ .id = "tc", .output = "done", .details_json = json } } },
    };
    try validateEventJson(event);
    var doc = try exportSession(alloc, &.{event}, .{ .session_id = "s", .cwd = "synthetic", .timestamp = "" });
    defer doc.deinit();
    try std.testing.expectEqual(@as(usize, 1), doc.entries.items.len);
    const entry = doc.entries.items[0];
    const value = switch (field) {
        .arguments => entry.messageContent().?.items[0].object.get("arguments").?,
        .custom => entry.field("data").?,
        .custom_message => entry.field("content").?,
        .details => entry.messageObject().?.get("details").?,
    };
    const raw = try std.json.Stringify.valueAlloc(alloc, value, .{});
    defer alloc.free(raw);
    try (@import("ohsnap"){}).snap(@src(),
        \\[]u8
        \\  "{"x":2,"nested":{"v":3},"same":true}"
    ).expectEqual(raw);
    // Exercise unmarked Pi-message projection without native side records.
    const events = try importEvents(alloc, &doc);
    defer freeEvents(alloc, events);
    try std.testing.expectEqual(@as(usize, 1), events.len);
    const projected = switch (field) {
        .arguments => events[0].data.tool_call.args,
        .custom, .custom_message => events[0].custom.?[0].data_json,
        .details => events[0].data.tool_result.details_json.?,
    };
    try std.testing.expect(std.mem.eql(u8, raw, projected));
}

test "session depth: duplicate arguments use last values" {
    try expectDuplicateJson(.arguments);
}

test "session depth: duplicate custom data uses last values" {
    try expectDuplicateJson(.custom);
}

test "session depth: duplicate custom-message content uses last values" {
    try expectDuplicateJson(.custom_message);
}

test "session depth: duplicate result details use last values" {
    try expectDuplicateJson(.details);
}

test "session depth: invalid arguments stay text and duplicate parsing propagates OOM" {
    for ([_][]const u8{ "[1,]", "{\"x\":1,}" }) |args| {
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        const stored = try argsValue(arena.allocator(), args);
        try std.testing.expect(stored.value == .string);
        try std.testing.expect(!stored.raw);
        try std.testing.expect(std.mem.eql(u8, args, stored.value.string));
    }
    var stable = std.testing.FailingAllocator.init(std.testing.allocator, .{ .resize_fail_index = 0 });
    try std.testing.checkAllAllocationFailures(stable.allocator(), struct {
        fn run(alloc: std.mem.Allocator) !void {
            var arena = std.heap.ArenaAllocator.init(alloc);
            defer arena.deinit();
            const stored = try argsValue(arena.allocator(), "{\"x\":[1],\"x\":2}");
            try std.testing.expect(stored.value == .object);
            try std.testing.expectEqualStrings("2", stored.value.object.get("x").?.number_string);
        }
    }.run, .{});
}

test "session depth: argument policy does not mask allocation errors" {
    var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{ .fail_index = 0 });
    try std.testing.expectError(error.OutOfMemory, argsValue(failing.allocator(), "{\"x\":0}"));
    const depth_fixture = @import("depth_fixture.zig");
    const deep = try depth_fixture.nested(std.testing.allocator, 100_000);
    defer std.testing.allocator.free(deep);
    var no_alloc = std.testing.FailingAllocator.init(std.testing.allocator, .{ .fail_index = 0 });
    // Even the bounded depth fallback must own its bytes in the session arena.
    try std.testing.expectError(error.OutOfMemory, argsValue(no_alloc.allocator(), deep));
    try std.testing.expect(no_alloc.has_induced_failure);
}

/// Validate embedded non-argument JSON while importers still know its source
/// line. These fields have no text fallback; arguments alone use argsValue.
pub fn validateEventJson(event: schema.Event) (json_depth.Error || error{ InvalidUsage, InvalidContextEdit })!void {
    // Permanent export refusals: unrepresentable usage never enters a queue.
    if (event.data == .usage and !api.Usage.representable(event.data.usage)) return error.InvalidUsage;
    if (event.data == .usage_entry) {
        const entry = event.data.usage_entry;
        if (entry.kind.len == 0) return error.InvalidUsage;
        if (!api.Usage.representable(entry.usage)) return error.InvalidUsage;
    }
    if (event.data == .context_edit) {
        const edit = event.data.context_edit;
        // Pi's appendContextEdit refuses an empty target and a replacement that is
        // neither null nor content.
        if (edit.target_id.len == 0) return error.InvalidContextEdit;
        if (edit.content_json) |json| {
            try json_depth.checkPiRaw(json, 2); // entry -> replacement -> content
            const first = std.mem.trimStart(u8, json, " \t\r\n");
            // `replacement.content` is a string or an array of content blocks.
            if (first.len == 0 or (first[0] != '"' and first[0] != '[')) return error.InvalidContextEdit;
        }
    }
    if (event.pi_assistant) |assistant| if (assistant.usage) |usage| {
        if (!api.Usage.representable(usage)) return error.InvalidUsage;
    };
    for (event.custom orelse &.{}) |custom| {
        try json_depth.checkPiRaw(custom.data_json, 1); // entry -> data/content
    }
    if (event.data == .tool_result) {
        if (event.data.tool_result.details_json) |raw| {
            try json_depth.checkPiRaw(raw, 2); // entry -> message -> details
        }
    }
}

const Arguments = struct { value: std.json.Value, raw: bool = false };
const ArgumentForm = enum { json, text, raw };

fn argumentForm(args: []const u8) json_depth.Error!ArgumentForm {
    // Only arguments have a text representation. Preserve their exact bytes
    // on invalid/over-depth input; resource failures must still propagate.
    json_depth.checkPiRaw(args, json_depth.argument_parents) catch |err| switch (err) {
        error.InvalidSessionJson => return .text,
        error.SessionJsonDepthExceeded => return .raw,
        else => return err,
    };
    return .json;
}

fn argsValue(arena: std.mem.Allocator, args: []const u8) !Arguments {
    const form = try argumentForm(args);
    if (form != .json) return .{ .value = .{ .string = try arena.dupe(u8, args) }, .raw = form == .raw };
    // The same strict parser owns validation and decoding. Valid Pi strings
    // (including lone UTF-16 units), number lexemes and last-key-wins objects
    // must not silently become a different string value or a byte array.
    return .{ .value = try codec.parseLeaky(arena, args, json_depth.piLimits(args.len, json_depth.argument_parents)) };
}

/// The timestamp pi writes for an event: the time of the event, or the
/// session's creation time when the event carries none.
fn timestampOf(arena: std.mem.Allocator, ev: schema.Event, options: ExportOptions) ![]const u8 {
    if (ev.at_ms == 0 and !ev.pi_entry_epoch) return arena.dupe(u8, options.timestamp);
    const buf = pi.isoFromUnixMs(ev.at_ms);
    return arena.dupe(u8, &buf);
}

fn stopReasonFromPi(reason: []const u8) schema.Event.StopReason {
    if (std.mem.eql(u8, reason, "length")) return .max_out;
    if (std.mem.eql(u8, reason, "toolUse")) return .tool;
    if (std.mem.eql(u8, reason, "aborted")) return .canceled;
    if (std.mem.eql(u8, reason, "error")) return .err;
    return .done;
}

fn stopReasonToPi(reason: schema.Event.StopReason) []const u8 {
    return switch (reason) {
        .done => "stop",
        .max_out => "length",
        .tool => "toolUse",
        .canceled => "aborted",
        .err => "error",
    };
}

fn getString(obj: std.json.ObjectMap, key: []const u8) ?[]const u8 {
    const v = obj.get(key) orelse return null;
    return switch (v) {
        .string => |s| s,
        else => null,
    };
}

/// Typed reads are a JSON.parse boundary, not an integer-text grammar. Decode
/// number lexemes without replacing them, then check integrality and both bounds
/// before conversion. Use exact exclusive powers of two: f64(maxInt) rounds up.
fn numberInt(comptime T: type, value: std.json.Value) ?T {
    const upper: f64 = switch (T) {
        i64 => 0x1p63,
        u64 => 0x1p64,
        else => @compileError("Pi typed numbers require a 64-bit integer"),
    };
    const number: f64 = switch (value) {
        .integer => |integer| @floatFromInt(integer),
        .float => |number| number,
        .number_string => |lexeme| std.fmt.parseFloat(f64, lexeme) catch return null,
        else => return null,
    };
    if (!std.math.isFinite(number) or @trunc(number) != number or
        number < @as(f64, @floatFromInt(std.math.minInt(T))) or number >= upper) return null;
    return @intFromFloat(number);
}

fn getInt(obj: std.json.ObjectMap, key: []const u8) ?i64 {
    return numberInt(i64, obj.get(key) orelse return null);
}

fn usageObject(message: std.json.ObjectMap) error{InvalidUsage}!?std.json.ObjectMap {
    const value = message.get("usage") orelse return null;
    return switch (value) {
        .null => null, // No counter event, but still retain the complete response.
        .object => |obj| obj,
        else => error.InvalidUsage,
    };
}

fn usageCount(obj: std.json.ObjectMap, key: []const u8) error{InvalidUsage}!u64 {
    const value = obj.get(key) orelse return 0;
    if (value == .null) return 0;
    // Pi retains fractional/negative/huge binary64 usage, but pz's event and
    // carrier counters cannot represent it. Refuse rather than silently zero,
    // clamp or truncate it; the canonical document remains lossless.
    return numberInt(u64, value) orelse error.InvalidUsage;
}

fn usageOf(comptime T: type, obj: std.json.ObjectMap) error{InvalidUsage}!T {
    return .{
        .in_tok = try usageCount(obj, "input"),
        .out_tok = try usageCount(obj, "output"),
        .tot_tok = try usageCount(obj, "totalTokens"),
        .cache_read = try usageCount(obj, "cacheRead"),
        .cache_write = try usageCount(obj, "cacheWrite"),
    };
}

fn usageFloat(count: u64) error{InvalidUsage}!f64 {
    // Values near u64max round up to 2^64 in Pi's binary64 JSON domain.
    // Reject at export instead of accepting a session that replay must refuse.
    if (!api.Usage.counterRepresentable(count)) return error.InvalidUsage;
    return @floatFromInt(count);
}

/// The `usage` object a `usage` ledger row carries: the same shape every other
/// usage object in pz's written sessions has (pi_compaction.usageValue).
fn usageValue(arena: std.mem.Allocator, usage: schema.Event.Usage) !std.json.Value {
    return pc.usageValue(arena, .{
        .input = usage.in_tok,
        .output = usage.out_tok,
        .cache_read = usage.cache_read,
        .cache_write = usage.cache_write,
        .total = usage.tot_tok,
    });
}

fn usageNumber(arena: std.mem.Allocator, count: u64) !std.json.Value {
    _ = try usageFloat(count);
    if (std.math.cast(i64, count)) |integer| return .{ .integer = integer };
    return .{ .number_string = try std.fmt.allocPrint(arena, "{d}", .{count}) };
}

fn bashExitFailed(obj: std.json.ObjectMap) error{InvalidSessionJson}!bool {
    const value = obj.get("exitCode") orelse return false;
    // Pi tests null/undefined and strict numeric zero, not integer conversion.
    // A fractional, huge or infinite nonzero exit still gets a diagnostic.
    return switch (value) {
        .null => false,
        .integer => |number| number != 0,
        .float => |number| number != 0,
        .number_string => |lexeme| (std.fmt.parseFloat(f64, lexeme) catch return error.InvalidSessionJson) != 0,
        else => true,
    };
}

test "typed Pi numbers signed metadata reads reject fractions and float bounds" {
    var obj: std.json.ObjectMap = .{};
    defer obj.deinit(std.testing.allocator);
    // Fractional first: RED detects truncation without invoking the old trap.
    for ([_]f64{ 1.5, 1e300, -1e300, 0x1p63, std.math.inf(f64), std.math.nan(f64) }) |number| {
        try obj.put(std.testing.allocator, "version", .{ .float = number });
        try std.testing.expect(getInt(obj, "version") == null);
    }
    for ([_][]const u8{ "1.0", "1e0", "0.1e1" }) |lexeme| {
        try obj.put(std.testing.allocator, "version", .{ .number_string = lexeme });
        try std.testing.expectEqual(@as(i64, 1), getInt(obj, "version") orelse return error.TestUnexpectedResult);
    }
    try obj.put(std.testing.allocator, "version", .{ .float = -0x1p63 });
    try std.testing.expectEqual(std.math.minInt(i64), getInt(obj, "version") orelse return error.TestUnexpectedResult);
    try obj.put(std.testing.allocator, "version", .{ .integer = 9007199254740993 });
    try std.testing.expectEqual(@as(i64, 9007199254740992), getInt(obj, "version") orelse return error.TestUnexpectedResult);
    try obj.put(std.testing.allocator, "version", .{ .integer = std.math.maxInt(i64) });
    try std.testing.expect(getInt(obj, "version") == null);
}

fn getBool(obj: std.json.ObjectMap, key: []const u8) ?bool {
    const v = obj.get(key) orelse return null;
    return switch (v) {
        .bool => |b| b,
        else => null,
    };
}

/// The text of a pi content value: the text blocks of an array, or the
/// string itself.
fn contentText(alloc: std.mem.Allocator, content: std.json.Value) ![]const u8 {
    switch (content) {
        .string => |s| return alloc.dupe(u8, s),
        .array => |array| {
            var out: std.ArrayListUnmanaged(u8) = .empty;
            errdefer out.deinit(alloc);
            for (array.items) |block| {
                const obj = switch (block) {
                    .object => |o| o,
                    else => continue,
                };
                const kind = getString(obj, "type") orelse continue;
                if (!std.mem.eql(u8, kind, "text")) continue;
                const text = getString(obj, "text") orelse continue;
                if (out.items.len > 0) try out.append(alloc, '\n');
                try out.appendSlice(alloc, text);
            }
            return out.toOwnedSlice(alloc);
        },
        else => return alloc.dupe(u8, ""),
    }
}

// ---------------------------------------------------------------------------
// tests
// ---------------------------------------------------------------------------

/// A pi session file, written by hand from pi's documented format.
const fixture = @embedFile("fixtures/pi_session_v3.jsonl");

fn normalizedFixture(alloc: std.mem.Allocator) ![]u8 {
    var out: std.ArrayListUnmanaged(u8) = .empty;
    errdefer out.deinit(alloc);
    for (fixture) |c| {
        if (c == '\r') continue;
        try out.append(alloc, c);
    }
    return out.toOwnedSlice(alloc);
}

fn fixtureSession(alloc: std.mem.Allocator) !pi.Session {
    const bytes = try normalizedFixture(alloc);
    defer alloc.free(bytes);
    return pi.parseSession(alloc, bytes);
}

const replay_chain =
    \\{"type":"session","version":3,"id":"s"}
    \\{"type":"message","id":"old","parentId":null,"message":{"role":"user","content":"old request"}}
    \\{"type":"compaction","id":"c1","parentId":"old","summary":"first fallback","details":{"compactor":"blackhole","version":2,"summaryMode":"append","chainStart":true,"segment":{"sequence":1,"summary":"first segment","coverage":{"firstCoveredEntryId":"old","lastCoveredEntryId":"old","firstKeptEntryId":"old","sourceMessageCount":1},"tokensBefore":40},"trailingSummary":"","sections":[],"sourceMessageCount":1,"previousSummaryUsed":false}}
    \\{"type":"compaction","id":"sibling","parentId":"old","summary":"not selected"}
    \\{"type":"message","id":"t","parentId":"c1","message":{"role":"toolResult","toolCallId":"call","content":"hidden"}}
    \\{"type":"compaction","id":"c2","parentId":"t","summary":"full fallback","firstKeptEntryId":"t","details":{"compactor":"blackhole","version":2,"summaryMode":"append","chainStart":false,"segment":{"sequence":2,"summary":"second segment","coverage":{"firstCoveredEntryId":"t","lastCoveredEntryId":"t","firstKeptEntryId":"t","sourceMessageCount":1},"tokensBefore":20},"trailingSummary":"tail","sections":[],"sourceMessageCount":1,"previousSummaryUsed":true,"retainedToolOutputProjection":{"version":1,"retainedTokens":0,"omittedTokens":1,"pendingCount":0,"omissions":[{"entryId":"t","marker":"[recall]"}]}}}
    \\
;

test "PZZ projection model and view replay resolve the full append chain of the selected branch" {
    const Reader = @import("reader.zig").ReplayReader;
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(iog.get(), .{ .sub_path = "s.jsonl", .data = replay_chain });
    for ([_]bool{ false, true }) |view| {
        for ([_]bool{ false, true }) |carriers| {
            var reader = if (view)
                try Reader.initView(a, tmp.dir, "s", .{ .pi_carriers = carriers })
            else
                try Reader.init(a, tmp.dir, "s", .{ .pi_carriers = carriers });
            defer reader.deinit();
            try std.testing.expectEqual(@as(usize, 4), reader.events.len);
            for ([_][]const u8{ "first segment", "second segment", "tail" }) |part| {
                const event = (try reader.next()).?;
                try std.testing.expect(event.data == .prompt);
                try std.testing.expect(std.mem.indexOf(u8, event.data.prompt.text, part) != null);
            }
            try std.testing.expectEqualStrings("[recall]", (try reader.next()).?.data.tool_result.output);
            try std.testing.expect(try reader.next() == null);
        }
    }
}

test "PZZ projection a missing chain start on the selected branch retains the complete fallback" {
    const a = std.testing.allocator;
    var doc = try pi.parseSession(a, replay_chain);
    defer doc.deinit();
    // The first compaction remains elsewhere in the file.
    try doc.findEntryMut("t").?.obj.put(doc.allocator(), "parentId", .{ .string = "old" });
    const events = try importEvents(a, &doc);
    defer freeEvents(a, events);
    try std.testing.expectEqual(@as(usize, 2), events.len);
    try std.testing.expectEqualStrings("full fallback", events[0].data.prompt.text);
    try std.testing.expectEqualStrings("hidden", events[1].data.tool_result.output);
}

test "PZZ projection append leaves duplicate visible fallback summaries and outputs intact" {
    const a = std.testing.allocator;
    const raw = replay_chain ++
        "{\"type\":\"message\",\"id\":\"dupe\",\"parentId\":\"c2\",\"message\":{\"role\":\"compactionSummary\",\"summary\":\"full fallback\"}}\n";
    var doc = try pi.parseSession(a, raw);
    defer doc.deinit();
    const events = try importEvents(a, &doc);
    defer freeEvents(a, events);
    try std.testing.expectEqual(@as(usize, 3), events.len);
    try std.testing.expectEqualStrings("full fallback", events[0].data.prompt.text);
    try std.testing.expectEqualStrings("hidden", events[1].data.tool_result.output);
    try std.testing.expectEqualStrings("full fallback", events[2].data.prompt.text);

    // After an edit removes the duplicate, exactly one fallback is visible.
    try pi.appendEntry(&doc, try pi.newContextEdit(doc.allocator(), "remove", "dupe", "", "dupe", null));
    const restored = try importEvents(a, &doc);
    defer freeEvents(a, restored);
    try std.testing.expectEqual(@as(usize, 4), restored.len);
    try std.testing.expectEqualStrings("first segment", restored[0].data.prompt.text);
    try std.testing.expectEqualStrings("[recall]", restored[3].data.tool_result.output);
}

test "PZZ projection append without a string fallback leaves the persisted output intact" {
    const a = std.testing.allocator;
    var doc = try pi.parseSession(a, replay_chain);
    defer doc.deinit();
    const latest = doc.findEntryMut("c2").?;
    try std.testing.expect(latest.obj.orderedRemove("summary"));
    const events = try importEvents(a, &doc);
    defer freeEvents(a, events);
    try std.testing.expectEqual(@as(usize, 1), events.len);
    try std.testing.expectEqualStrings("hidden", events[0].data.tool_result.output);
}

test "PZZ projection append and detached message matching propagate allocation failures" {
    const Sweep = struct {
        fn run(alloc: std.mem.Allocator, session: *const pi.Session, expected: []const u8) !void {
            const events = try importEvents(alloc, session);
            defer freeEvents(alloc, events);
            try std.testing.expectEqual(@as(usize, 4), events.len);
            try std.testing.expectEqualStrings(expected, events[3].data.tool_result.output);
        }
    };
    var doc = try pi.parseSession(std.testing.allocator, replay_chain);
    defer doc.deinit();
    for ([_]bool{ false, true }) |edited| {
        if (edited) {
            const ar = doc.allocator();
            var replacement = try pi.newObjectMap(ar);
            try replacement.put(ar, "content", .{ .string = "changed" });
            try pi.appendEntry(&doc, try pi.newContextEdit(ar, "edit", "c2", "", "t", .{ .object = replacement }));
        }
        var stable = std.testing.FailingAllocator.init(std.testing.allocator, .{ .resize_fail_index = 0 });
        const expected: []const u8 = if (edited) "changed" else "[recall]";
        try std.testing.checkAllAllocationFailures(stable.allocator(), Sweep.run, .{ &doc, expected });
    }
}

test "PZZ projection native batches keep metadata and apply omission and later edit to the right tool" {
    const document = @import("document.zig");
    const a = std.testing.allocator;
    const ts = "2026-01-01T00:00:00.000Z";
    var doc = try pi.initSession(a, .{ .id = "s", .cwd = "/work", .timestamp = ts, .parent_session = null, .version = pi.current_version });
    defer doc.deinit();
    try document.appendEvents(&doc, &.{
        .{ .at_ms = 10, .data = .{ .text = .{ .text = "a" } } },
        .{ .at_ms = 11, .data = .{ .text = .{ .text = "b" } } },
        .{ .at_ms = 12, .data = .{ .tool_call = .{ .id = "same", .name = "read", .args = "{}" } } },
        .{ .at_ms = 13, .data = .{ .tool_result = .{ .id = "same", .output = "kept" } } },
        .{ .at_ms = 14, .data = .{ .tool_result = .{
            .id = "same",
            .output = "hidden",
            .is_err = true,
            .images = &.{.{ .mime_type = "image/png", .data = "AA==" }},
            .details_json = "{\"n\":1}",
        } } },
    });
    try std.testing.expectEqual(@as(usize, 4), doc.entries.items.len);
    const ar = doc.allocator();
    const target = doc.entries.items[2].id().?;
    var comp = try pi.newCompaction(ar, "cut", document.leaf(&doc), ts, "summary", doc.entries.items[0].id(), 10);
    const details = try std.mem.concat(ar, u8, &.{
        "{\"retainedToolOutputProjection\":{\"version\":1,\"retainedTokens\":1,\"omittedTokens\":1,\"pendingCount\":0,\"omissions\":[{\"entryId\":\"",
        target,
        "\",\"marker\":\"[recall]\"}]}}",
    });
    try comp.obj.put(ar, "details", try codec.parseLeaky(ar, details, json_depth.piLimits(details.len, 1)));
    try pi.appendEntry(&doc, comp);
    for ([_]bool{ false, true }) |edited| {
        if (edited) {
            const repl = "{\"content\":[{\"type\":\"text\",\"text\":\"edited\"},{\"type\":\"image\",\"mimeType\":\"image/png\",\"data\":\"AQ==\"}]}";
            try pi.appendEntry(&doc, try pi.newContextEdit(ar, "edit", "cut", ts, target, try codec.parseLeaky(ar, repl, json_depth.piLimits(repl.len, 1))));
        }
        const before = try pi.writeSessionAlloc(a, &doc);
        defer a.free(before);
        for ([_]bool{ false, true }) |carriers| {
            const events = try importEventsOpts(a, &doc, .{ .pi_carriers = carriers });
            defer freeEvents(a, events);
            try std.testing.expectEqual(@as(usize, 6), events.len);
            for (events[1..], 10..) |event, time| try std.testing.expectEqual(@as(i64, @intCast(time)), event.at_ms);
            try std.testing.expectEqualStrings("kept", events[4].data.tool_result.output);
            const result = events[5].data.tool_result;
            try std.testing.expectEqualStrings(if (edited) "edited" else "[recall]", result.output);
            try std.testing.expect(result.is_err);
            try std.testing.expectEqualStrings("{\"n\":1}", result.details_json.?);
            try std.testing.expectEqualStrings(if (edited) "AQ==" else "AA==", result.images.?[0].data);
        }
        const after = try pi.writeSessionAlloc(a, &doc);
        defer a.free(after);
        try std.testing.expectEqualStrings(before, after);
    }
    // The deletion makes the native batch incomplete. Its remaining Pi result
    // still carries the later edit, and the native record must not duplicate it.
    const kept = doc.entries.items[1].id().?;
    try pi.appendEntry(&doc, try pi.newContextEdit(ar, "remove", "edit", ts, kept, null));
    const partial = try importEvents(a, &doc);
    defer freeEvents(a, partial);
    var seen: usize = 0;
    for (partial) |event| {
        if (event.data != .tool_result) continue;
        try std.testing.expectEqualStrings("edited", event.data.tool_result.output);
        seen += 1;
    }
    try std.testing.expectEqual(@as(usize, 1), seen);
}

test "PZZ projection later context edits keep new content and only unique persisted copies are omitted" {
    const a = std.testing.allocator;
    const start =
        \\{"type":"session","version":3,"id":"s"}
        \\{"type":"message","id":"off","parentId":null,"message":{"role":"toolResult","toolCallId":"x","content":[{"type":"text","text":"new"}],"n":1}}
        \\{"type":"message","id":"t","parentId":null,"message":{"role":"toolResult","toolCallId":"x","content":[{"type":"text","text":"old"}],"n":1}}
        \\
    ;
    const copy = "{\"type\":\"message\",\"id\":\"b\",\"parentId\":\"t\",\"message\":{\"role\":\"toolResult\",\"toolCallId\":\"x\",\"content\":[{\"type\":\"text\",\"text\":\"old\"}],\"n\":1.0}}\n";
    const duplicate = "{\"type\":\"message\",\"id\":\"c\",\"parentId\":\"b\",\"message\":{\"role\":\"toolResult\",\"toolCallId\":\"x\",\"content\":[{\"type\":\"text\",\"text\":\"old\"}],\"n\":1}}\n";
    const suffix =
        \\","summary":"summary","firstKeptEntryId":"t","details":{"retainedToolOutputProjection":{"version":1,"retainedTokens":0,"omittedTokens":1,"pendingCount":0,"omissions":[{"entryId":"t","marker":"[recall]"},{"entryId":"off","marker":"[wrong branch]"}]}}}
        \\{"type":"context_edit","id":"edit","parentId":"cut","targetId":"t","replacement":{"content":"new"}}
        \\
    ;
    for ([_][]const u8{ "", copy, copy ++ duplicate }, [_][]const u8{ "t", "b", "c" }, 0..) |extra, parent, copies| {
        const raw = try std.mem.concat(a, u8, &.{ start, extra, "{\"type\":\"compaction\",\"id\":\"cut\",\"parentId\":\"", parent, suffix });
        defer a.free(raw);
        var doc = try pi.parseSession(a, raw);
        defer doc.deinit();
        const events = try importEvents(a, &doc);
        defer freeEvents(a, events);
        try std.testing.expectEqual(copies + 2, events.len);
        try std.testing.expectEqualStrings("new", events[1].data.tool_result.output);
        for (events[2..]) |item| try std.testing.expectEqualStrings(if (copies == 1) "[recall]" else "old", item.data.tool_result.output);

        // Before the edit, identity wins even if another output is identical.
        var before = doc;
        before.entries.items = doc.entries.items[0 .. doc.entries.items.len - 1];
        const original = try importEvents(a, &before);
        defer freeEvents(a, original);
        try std.testing.expectEqual(copies + 2, original.len);
        try std.testing.expectEqualStrings("[recall]", original[1].data.tool_result.output);
        for (original[2..]) |item| try std.testing.expectEqualStrings("old", item.data.tool_result.output);
    }
}

test "pi 1.4.0 system-role messages are replayed and context_edit applies on import" {
    const alloc = std.testing.allocator;
    const raw =
        \\{"type":"session","version":3,"id":"s1","timestamp":"2026-08-16T00:04:12.696Z","cwd":"/tmp/x"}
        \\{"type":"message","id":"a0","parentId":null,"timestamp":"2026-08-16T00:04:12.800Z","message":{"role":"system","sections":[],"toolsAdded":[],"toolsRemoved":[],"content":null,"timestamp":1}}
        \\{"type":"message","id":"a1","parentId":"a0","timestamp":"2026-08-16T00:04:13.000Z","message":{"role":"user","content":"old","timestamp":1}}
        \\{"type":"message","id":"a2","parentId":"a1","timestamp":"2026-08-16T00:04:14.000Z","message":{"role":"user","content":"drop me","timestamp":2}}
        \\{"type":"usage","id":"u1","parentId":"a2","timestamp":"2026-08-16T00:04:15.000Z","kind":"x","provider":"p","model":"m","usage":{}}
        \\{"type":"context_edit","id":"c1","parentId":"u1","timestamp":"2026-08-16T00:04:16.000Z","targetId":"a1","replacement":{"content":"edited"}}
        \\{"type":"context_edit","id":"c2","parentId":"c1","timestamp":"2026-08-16T00:04:17.000Z","targetId":"a2","replacement":null}
        \\
    ;
    var session = try pi.parseSession(alloc, raw);
    defer session.deinit();
    const events = try importEvents(alloc, &session);
    defer freeEvents(alloc, events);
    var prompts: usize = 0;
    var systems: usize = 0;
    for (events) |ev| {
        switch (ev.data) {
            .prompt => |prompt| {
                prompts += 1;
                try std.testing.expectEqualStrings("edited", prompt.text);
            },
            // The system message is model context, not a user turn.
            .system => |system| {
                systems += 1;
                try std.testing.expectEqualStrings("", system.content);
                try std.testing.expectEqual(@as(usize, 0), system.sections.len);
                try std.testing.expectEqual(@as(i64, 1), system.timestamp_ms);
            },
            else => {},
        }
    }
    try std.testing.expectEqual(@as(usize, 1), prompts);
    try std.testing.expectEqual(@as(usize, 1), systems);
}

test "session title clears and rename times survive Pi event round trips" {
    const alloc = std.testing.allocator;
    const raw =
        \\{"type":"session","version":3,"id":"s","timestamp":"2026-01-01T00:00:00.000Z","cwd":"/w"}
        \\{"type":"session_info","id":"a","parentId":null,"timestamp":"2026-01-01T00:00:01.000Z","name":"  earlier  "}
        \\{"type":"session_info","id":"b","parentId":"a","timestamp":"1970-01-01T00:00:00.000Z"}
        \\
    ;
    var session = try pi.parseSession(alloc, raw);
    defer session.deinit();
    const events = try importEvents(alloc, &session);
    defer freeEvents(alloc, events);
    try std.testing.expectEqual(@as(usize, 2), events.len);
    const cleared = try events[1].dupe(alloc);
    defer cleared.free(alloc);
    var saved = try exportSession(alloc, &.{ events[0], cleared }, .{ .session_id = "copy", .cwd = "/w", .timestamp = "2026-01-01T00:00:00.000Z" });
    defer saved.deinit();
    const entries = saved.entries.items;
    try std.testing.expectEqual(@as(usize, 2), entries.len);
    try std.testing.expectEqualStrings("earlier", entries[0].sessionName().?);
    try std.testing.expectEqualStrings("", entries[1].sessionName().?);
    try std.testing.expectEqualStrings("2026-01-01T00:00:01.000Z", entries[0].timestamp().?);
    try std.testing.expectEqualStrings("1970-01-01T00:00:00.000Z", entries[1].timestamp().?);
}

test "session title follows the document across branch changes and compaction" {
    const alloc = std.testing.allocator;
    const raw =
        \\{"type":"session","version":3,"id":"s","timestamp":"2026-01-01T00:00:00.000Z","cwd":"/w"}
        \\{"type":"session_info","id":"a","parentId":null,"timestamp":"2026-01-01T00:00:01.000Z","name":"earlier"}
        \\{"type":"message","id":"b","parentId":"a","timestamp":"2026-01-01T00:00:02.000Z","message":{"role":"user","content":"other branch"}}
        \\{"type":"session_info","id":"c","parentId":"b","timestamp":"2026-01-01T00:00:03.000Z","name":"current"}
        \\{"type":"message","id":"d","parentId":"a","timestamp":"2026-01-01T00:00:04.000Z","message":{"role":"user","content":"active"}}
        \\
    ;
    var session = try pi.parseSession(alloc, raw);
    defer session.deinit();
    const events = try importEvents(alloc, &session);
    defer freeEvents(alloc, events);
    try std.testing.expectEqual(@as(usize, 3), events.len);
    try std.testing.expectEqualStrings("active", events[1].data.prompt.text);
    try std.testing.expectEqualStrings("current", events[2].name.?);

    var compacted = try pi.parseSession(alloc, raw ++
        \\{"type":"compaction","id":"e","parentId":"d","timestamp":"2026-01-01T00:00:05.000Z","summary":"summary","firstKeptEntryId":"e","tokensBefore":100}
        \\
    );
    defer compacted.deinit();
    const replay = try importEvents(alloc, &compacted);
    defer freeEvents(alloc, replay);
    try std.testing.expectEqual(@as(usize, 2), replay.len);
    try std.testing.expectEqualStrings("summary", replay[0].data.prompt.text);
    try std.testing.expectEqualStrings("current", replay[1].name.?);
}

test "a pi session imports into pz events" {
    const alloc = std.testing.allocator;
    var session = try fixtureSession(alloc);
    defer session.deinit();

    const events = try importEvents(alloc, &session);
    defer freeEvents(alloc, events);

    const tags = [_]schema.Event.Tag{
        .prompt, // the compaction summary
        .prompt, // the user message
        .text, // the assistant text
        .usage,
        .stop,
        .tool_call,
        .usage,
        .stop,
        .tool_result,
        .prompt, // the branch summary
        .noop, // the custom entry (metadata, not a model message)
        .prompt, // the custom message
        .noop, // the session name
    };
    try std.testing.expectEqual(tags.len, events.len);
    for (events, tags) |ev, tag| {
        try std.testing.expectEqual(tag, std.meta.activeTag(ev.data));
    }

    // The compaction summary comes first: the entries it replaced are gone.
    try std.testing.expectEqualStrings("the user said hello", events[0].data.prompt.text);
    try std.testing.expectEqualStrings("hello", events[1].data.prompt.text);
    try std.testing.expectEqualStrings("hi there", events[2].data.text.text);
    try std.testing.expectEqual(@as(u64, 12), events[3].data.usage.in_tok);
    try std.testing.expectEqual(@as(u64, 19), events[3].data.usage.tot_tok);
    try std.testing.expectEqual(schema.Event.StopReason.done, events[4].data.stop.reason);
    try std.testing.expectEqualStrings("call-1", events[5].data.tool_call.id);
    try std.testing.expectEqualStrings("bash", events[5].data.tool_call.name);
    try std.testing.expectEqualStrings("{\"command\":\"ls\"}", events[5].data.tool_call.args);
    try std.testing.expectEqual(schema.Event.StopReason.tool, events[7].data.stop.reason);
    try std.testing.expectEqualStrings("alpha", events[8].data.tool_result.output);
    const custom = events[10].custom orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(usize, 1), custom.len);
    const metadata = try std.fmt.allocPrint(alloc, "{s}:{s}", .{ custom[0].custom_type, custom[0].data_json });
    defer alloc.free(metadata);
    try @import("../../test/helpers.zig").expectSnapText(@src(), "pz-fixture:{\"note\":\"an extension payload\"}", metadata);
    try std.testing.expectEqualStrings("greeting", events[12].name.?);
}

test "canonical import cleans up every allocation failure" {
    try std.testing.checkAllAllocationFailures(std.testing.allocator, struct {
        fn check(alloc: std.mem.Allocator) !void {
            var session = try fixtureSession(alloc);
            defer session.deinit();
            const events = try importEvents(alloc, &session);
            defer freeEvents(alloc, events);
        }
    }.check, .{});
}

// Generated by installed Pi 0.85.1 SessionManager.create/appendMessage, then
// reopened by its real buildSessionContext. Only IDs/timestamps/cwd normalized.
// Source SHA256: ccace64949db25379a43971ecea750c1b7ec6344e1bc31b9d5fe596ac2f1c9f3.
const sdk_fixture =
    \\{"type":"session","version":3,"id":"pi-sdk-fixture","timestamp":"2024-01-01T00:00:00.000Z","cwd":"C:/fixture/project"}
    \\{"type":"model_change","id":"00000001","parentId":null,"timestamp":"2024-01-01T00:00:00.000Z","provider":"fixture-provider","modelId":"fixture-model"}
    \\{"type":"thinking_level_change","id":"00000002","parentId":"00000001","timestamp":"2024-01-01T00:00:00.000Z","thinkingLevel":"high"}
    \\{"type":"message","id":"00000003","parentId":"00000002","timestamp":"2024-01-01T00:00:00.000Z","message":{"role":"user","content":[{"type":"text","text":"Inspect this pixel."},{"type":"image","mimeType":"image/png","data":"iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNk+A8AAQUBAScY42YAAAAASUVORK5CYII="}],"timestamp":1704067200000}}
    \\{"type":"message","id":"00000004","parentId":"00000003","timestamp":"2024-01-01T00:00:00.000Z","message":{"role":"assistant","content":[{"type":"thinking","thinking":"Inspect the returned image.","thinkingSignature":"fixture-signature"},{"type":"text","text":"Reading."},{"type":"toolCall","id":"call-fixture","name":"read","arguments":{"path":"pixel.png"}}],"api":"openai-completions","provider":"fixture-provider","model":"fixture-model","usage":{"input":11,"output":4,"cacheRead":2,"cacheWrite":0,"totalTokens":17,"cost":{"input":0,"output":0,"cacheRead":0,"cacheWrite":0,"total":0}},"stopReason":"toolUse","timestamp":1704067200000}}
    \\{"type":"message","id":"00000005","parentId":"00000004","timestamp":"2024-01-01T00:00:00.000Z","message":{"role":"toolResult","toolCallId":"call-fixture","toolName":"read","content":[{"type":"text","text":"A single white pixel."},{"type":"image","mimeType":"image/png","data":"iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNk+A8AAQUBAScY42YAAAAASUVORK5CYII="}],"isError":false,"timestamp":1704067200000,"details":{"width":1,"height":1,"opaque":"retain-me"}}}
    \\{"type":"message","id":"00000006","parentId":"00000005","timestamp":"2024-01-01T00:00:00.000Z","message":{"role":"assistant","content":[{"type":"text","text":"The pixel is white."}],"api":"openai-completions","provider":"fixture-provider","model":"fixture-model","usage":{"input":11,"output":4,"cacheRead":2,"cacheWrite":0,"totalTokens":17,"cost":{"input":0,"output":0,"cacheRead":0,"cacheWrite":0,"total":0}},"stopReason":"stop","timestamp":1704067200000}}
    \\{"type":"custom","customType":"fixture:metadata","data":{"opaque":{"preserve":true}},"id":"00000007","parentId":"00000006","timestamp":"2024-01-01T00:00:00.000Z"}
    \\
;

fn expectSdkImages(events: []const schema.Event) !void {
    var prompt_images: usize = 0;
    var tool_images: usize = 0;
    for (events) |event| switch (event.data) {
        .prompt => |prompt| if (prompt.images) |images| {
            prompt_images += images.len;
        },
        .tool_result => |result| {
            try std.testing.expectEqualStrings("call-fixture", result.id);
            try std.testing.expectEqualStrings("A single white pixel.", result.output);
            const images = result.images orelse return error.MissingToolImage;
            tool_images += images.len;
            try std.testing.expectEqualStrings("image/png", images[0].mime_type);
            try std.testing.expect(std.mem.startsWith(u8, images[0].data, "iVBORw0KGgo"));
        },
        else => {},
    };
    try std.testing.expectEqual(@as(usize, 1), prompt_images);
    try std.testing.expectEqual(@as(usize, 1), tool_images);
}

fn sdkImageRoundTrip(alloc: std.mem.Allocator) !void {
    var original = try pi.parseSession(alloc, sdk_fixture);
    defer original.deinit();
    const preserved = try pi.writeSessionAlloc(alloc, &original);
    defer alloc.free(preserved);
    try std.testing.expectEqualStrings(sdk_fixture, preserved);
    const events = try importEvents(alloc, &original);
    defer freeEvents(alloc, events);
    try expectSdkImages(events);
    var exported = try exportSession(alloc, events, .{
        .session_id = original.header.id,
        .cwd = original.header.cwd,
        .timestamp = original.header.timestamp,
        .provider = "fixture-provider",
        .model = "fixture-model",
    });
    defer exported.deinit();
    const bytes = try pi.writeSessionAlloc(alloc, &exported);
    defer alloc.free(bytes);
    var reread = try pi.parseSession(alloc, bytes);
    defer reread.deinit();
    const replay = try importEvents(alloc, &reread);
    defer freeEvents(alloc, replay);
    try expectSdkImages(replay);
}

test "canonical SDK tool result images survive import export and allocation failure" {
    try sdkImageRoundTrip(std.testing.allocator);
    // SafeAllocator remap success depends on bucket fill; visit the same
    // allocating path on every failure pass, including arena growth.
    var stable = std.testing.FailingAllocator.init(std.testing.allocator, .{ .resize_fail_index = 0 });
    try std.testing.checkAllAllocationFailures(stable.allocator(), sdkImageRoundTrip, .{});
}

test "pz events export into a pi session" {
    const alloc = std.testing.allocator;
    const events = [_]schema.Event{
        .{ .at_ms = 1, .data = .{ .prompt = .{ .text = "hello" } } },
        .{ .at_ms = 2, .data = .{ .text = .{ .text = "hi there" } } },
        .{ .at_ms = 2, .data = .{ .usage = .{ .in_tok = 12, .out_tok = 7, .tot_tok = 19 } } },
        .{ .at_ms = 2, .data = .{ .stop = .{ .reason = .done } } },
    };

    var session = try exportSession(alloc, &events, .{
        .session_id = "s1",
        .cwd = "/tmp/x",
        .timestamp = "2026-08-16T00:04:12.696Z",
    });
    defer session.deinit();

    try std.testing.expectEqual(@as(usize, 2), session.entries.items.len);
    try std.testing.expectEqualStrings("s1", session.header.id);
    try std.testing.expectEqual(@as(u32, 3), session.header.version);

    try std.testing.expectEqualStrings("user", session.entries.items[0].messageRole().?);
    const assistant = session.entries.items[1];
    try std.testing.expectEqualStrings("assistant", assistant.messageRole().?);
    try std.testing.expectEqualStrings("hi there", assistant.messageContent().?.items[0].object.get("text").?.string);
    const assistant_message = assistant.messageObject().?;
    try std.testing.expectEqualStrings("stop", assistant_message.get("stopReason").?.string);
    try std.testing.expectEqual(@as(i64, 12), assistant_message.get("usage").?.object.get("input").?.integer);

    // pi can read what pz wrote.
    const bytes = try pi.writeSessionAlloc(alloc, &session);
    defer alloc.free(bytes);
    var reread = try pi.parseSession(alloc, bytes);
    defer reread.deinit();
    try std.testing.expectEqual(@as(usize, 2), reread.entries.items.len);
    try std.testing.expectEqualStrings("assistant", reread.entries.items[1].messageRole().?);
}

test "the assistant blocks of one turn become one pi message" {
    const alloc = std.testing.allocator;
    const events = [_]schema.Event{
        .{ .at_ms = 1, .data = .{ .text = .{ .text = "let me look" } } },
        .{ .at_ms = 1, .data = .{ .tool_call = .{ .id = "call-1", .name = "bash", .args = "{\"command\":\"ls\"}" } } },
        .{ .at_ms = 1, .data = .{ .stop = .{ .reason = .tool } } },
        .{ .at_ms = 2, .data = .{ .tool_result = .{ .id = "call-1", .output = "a" } } },
    };

    var session = try exportSession(alloc, &events, .{
        .session_id = "s1",
        .cwd = "/tmp/x",
        .timestamp = "2026-08-16T00:04:12.696Z",
    });
    defer session.deinit();

    // One assistant message with two blocks, then the tool result.
    try std.testing.expectEqual(@as(usize, 2), session.entries.items.len);
    const blocks = session.entries.items[0].messageContent().?;
    try std.testing.expectEqual(@as(usize, 2), blocks.items.len);
    try std.testing.expectEqualStrings("text", blocks.items[0].object.get("type").?.string);
    try std.testing.expectEqualStrings("toolCall", blocks.items[1].object.get("type").?.string);
    try std.testing.expectEqualStrings("toolUse", session.entries.items[0].messageObject().?.get("stopReason").?.string);
    try std.testing.expectEqualStrings("toolResult", session.entries.items[1].messageRole().?);
}

test "tool details survive canonical export import and owned event copy" {
    const alloc = std.testing.allocator;
    const details = "{\"v\":1,\"parsed\":{\"ops\":[{\"type\":\"add\",\"path\":\"note.txt\"}],\"deletedPaths\":[]}}";
    const events = [_]schema.Event{
        .{ .data = .{ .tool_call = .{ .id = "patch-1", .name = "apply_patch", .args = "{}" } } },
        .{ .data = .{ .tool_result = .{ .id = "patch-1", .output = "A note.txt", .details_json = details } } },
    };
    var exported = try exportSession(alloc, &events, .{
        .session_id = "details-test",
        .cwd = "/tmp/details",
        .timestamp = "2026-10-20T00:00:00.000Z",
    });
    defer exported.deinit();
    const metadata = exported.entries.items[1].messageObject().?.get("details") orelse return error.MissingToolDetails;
    const serialized = try std.json.Stringify.valueAlloc(alloc, metadata, .{});
    defer alloc.free(serialized);
    try (@import("ohsnap"){}).snap(@src(),
        \\[]u8
        \\  "{"v":1,"parsed":{"ops":[{"type":"add","path":"note.txt"}],"deletedPaths":[]}}"
    ).expectEqual(serialized);
    const imported = try importEvents(alloc, &exported);
    defer freeEvents(alloc, imported);
    const imported_details = imported[imported.len - 1].data.tool_result.details_json orelse return error.MissingToolDetails;
    try std.testing.expectEqualStrings(details, imported_details);
    const copy = try imported[imported.len - 1].dupe(alloc);
    defer copy.free(alloc);
    try std.testing.expectEqualStrings(details, copy.data.tool_result.details_json orelse return error.MissingToolDetails);
    try std.testing.expect(copy.data.tool_result.details_json.?.ptr != imported_details.ptr);
}

test "plan records survive canonical publication and detached replay without model prompts" {
    const alloc = std.testing.allocator;
    const raw = "{\"at_ms\":1,\"custom\":[{\"custom_type\":\"pi-plan\",\"data_json\":\"{\\\"mode\\\":\\\"plan\\\",\\\"steps\\\":[]}\"}]}";
    var parsed = try std.json.parseFromSlice(schema.Event, alloc, raw, .{ .ignore_unknown_fields = true });
    defer parsed.deinit();
    const copy = try parsed.value.dupe(alloc);
    defer copy.free(alloc);
    var exported = try exportSession(alloc, &.{copy}, .{
        .session_id = "plan-record",
        .cwd = "/tmp/plan-record",
        .timestamp = "2026-10-20T00:00:00.000Z",
    });
    defer exported.deinit();
    if (exported.entries.items.len != 1) return error.MissingPlanRecord;
    const entry = exported.entries.items[0];
    const rendered = try std.json.Stringify.valueAlloc(alloc, .{
        .kind = @tagName(entry.kind),
        .custom_type = entry.customType() orelse return error.MissingPlanRecord,
        .mode = entry.field("data").?.object.get("mode").?.string,
    }, .{});
    defer alloc.free(rendered);
    try (@import("ohsnap"){}).snap(@src(),
        \\[]u8
        \\  "{"kind":"custom","custom_type":"pi-plan","mode":"plan"}"
    ).expectEqual(rendered);
    const imported = try importEvents(alloc, &exported);
    defer freeEvents(alloc, imported);
    if (imported.len != 1) return error.MissingPlanRecord;
    const encoded = try schema.encodeAlloc(alloc, imported[0]);
    defer alloc.free(encoded);
    const value = try std.json.parseFromSlice(std.json.Value, alloc, encoded, .{});
    defer value.deinit();
    const records = value.value.object.get("custom") orelse return error.MissingPlanRecord;
    const custom = records.array.items[0];
    try std.testing.expectEqualStrings("pi-plan", custom.object.get("custom_type").?.string);
    try std.testing.expectEqualStrings("{\"mode\":\"plan\",\"steps\":[]}", custom.object.get("data_json").?.string);
    try std.testing.expect(imported[0].data == .noop);
}

test "P17 Pi import preserves absent and explicit message times independently of entry dates" {
    const alloc = std.testing.allocator;
    const raw =
        \\{"type":"session","version":3,"id":"s","timestamp":"2026-01-01T00:00:00.000Z","cwd":"/work"}
        \\{"type":"message","id":"a","parentId":null,"timestamp":"2026-01-01T00:00:01.000Z","message":{"role":"user","content":"hello","timestamp":1}}
        \\{"type":"message","id":"a1","parentId":"a","timestamp":"1970-01-01T00:00:00.000Z","message":{"role":"assistant","content":[{"type":"text","text":"first"}],"timestamp":2}}
        \\{"type":"message","id":"b","parentId":"a1","timestamp":"2026-01-01T00:00:02.000Z","message":{"role":"assistant","content":[{"type":"toolCall","id":"call","name":"read","arguments":{}}],"stopReason":"toolUse","timestamp":0}}
        \\{"type":"message","id":"c","parentId":"b","timestamp":"2026-01-01T00:00:03.000Z","message":{"role":"toolResult","toolName":"read","toolCallId":"call","content":[{"type":"text","text":"done"}],"timestamp":-1}}
        \\{"type":"message","id":"c1","parentId":"c","timestamp":"2026-01-01T00:00:03.500Z","message":{"role":"assistant","content":[{"type":"text","text":"interrupted"}],"stopReason":"aborted","timestamp":3}}
        \\{"type":"message","id":"d","parentId":"c1","timestamp":"2026-01-01T00:00:04.000Z","message":{"role":"assistant","content":[{"type":"text","text":"ok"}],"stopReason":"stop"}}
        \\{"type":"message","id":"e","parentId":"d","timestamp":"1970-01-01T00:00:00.000Z","message":{"role":"user","content":"thanks"}}
        \\{"type":"message","id":"f","parentId":"e","timestamp":"2026-01-01T00:00:06.000Z","message":{"role":"bashExecution","command":"echo ok","output":"ok","exitCode":0}}
        \\
    ;
    var source = try pi.parseSession(alloc, raw);
    defer source.deinit();
    for ([_]bool{ false, true }) |carriers| {
        const events = try importEventsOpts(alloc, &source, .{ .pi_carriers = carriers });
        defer freeEvents(alloc, events);
        var saved = try exportSession(alloc, events, .{
            .session_id = "copy",
            .cwd = "/work",
            .timestamp = source.header.timestamp,
        });
        defer saved.deinit();
        const times = [_]?i64{ 1, 2, 0, -1, 3, null, null, null };
        const document = @import("document.zig");
        var appended = try document.init(alloc, "appended");
        defer appended.deinit();
        try document.appendEvents(&appended, events);
        for ([_]*const pi.Session{ &saved, &appended }) |output| {
            var i: usize = 0;
            for (output.entries.items) |out| {
                const message = out.messageObject() orelse continue;
                try std.testing.expect(i < times.len);
                const original = source.entries.items[i];
                try std.testing.expectEqualStrings(original.timestamp().?, out.timestamp().?);
                try std.testing.expectEqualStrings(original.messageRole().?, out.messageRole().?);
                try std.testing.expectEqual(times[i] != null, message.contains("timestamp"));
                try std.testing.expectEqual(times[i], getInt(message, "timestamp"));
                i += 1;
            }
            try std.testing.expectEqual(times.len, i);
        }
    }
}

test "P17 Pi import leaves missing and invalid entry times at the session date" {
    const alloc = std.testing.allocator;
    const raw =
        \\{"type":"session","version":3,"id":"s","timestamp":"2026-01-01T00:00:00.000Z","cwd":"/work"}
        \\{"type":"message","id":"a","parentId":null,"message":{"role":"user","content":"hello","timestamp":0}}
        \\{"type":"message","id":"b","parentId":"a","timestamp":"invalid","message":{"role":"user","content":"again","timestamp":2}}
        \\{"type":"message","id":"c","parentId":"b","timestamp":"1970-01-01T00:00:00.Z","message":{"role":"user","content":"third","timestamp":3}}
        \\{"type":"message","id":"d","parentId":"c","timestamp":"1970-01-00T24:00:00.000Z","message":{"role":"user","content":"fourth","timestamp":4}}
        \\
    ;
    var source = try pi.parseSession(alloc, raw);
    defer source.deinit();
    const events = try importEvents(alloc, &source);
    defer freeEvents(alloc, events);
    var saved = try exportSession(alloc, events, .{ .session_id = "copy", .cwd = "/work", .timestamp = source.header.timestamp });
    defer saved.deinit();
    try std.testing.expectEqual(@as(usize, 4), saved.entries.items.len);
    for (saved.entries.items, [_]i64{ 0, 2, 3, 4 }) |entry, ms| {
        try std.testing.expectEqualStrings(source.header.timestamp, entry.timestamp().?);
        try std.testing.expectEqual(@as(?i64, ms), getInt(entry.messageObject().?, "timestamp"));
    }
}

test "a pi session survives the round trip through pz" {
    const alloc = std.testing.allocator;
    var session = try fixtureSession(alloc);
    defer session.deinit();

    const events = try importEvents(alloc, &session);
    defer freeEvents(alloc, events);

    var again = try exportSession(alloc, events, .{
        .session_id = "s1",
        .cwd = "/tmp/x",
        .timestamp = "2026-08-16T00:04:12.696Z",
    });
    defer again.deinit();

    // The conversation is still there: the user message, the assistant
    // text, the tool call and the tool result.
    var texts: usize = 0;
    var tool_calls: usize = 0;
    var tool_results: usize = 0;
    for (again.entries.items) |*entry| {
        if (entry.kind != .message) continue;
        const role = entry.messageRole() orelse continue;
        if (std.mem.eql(u8, role, "user")) {
            texts += 1;
            continue;
        }
        if (std.mem.eql(u8, role, "assistant")) {
            for (entry.messageContent().?.items) |block| {
                const kind = block.object.get("type").?.string;
                if (std.mem.eql(u8, kind, "text")) texts += 1;
                if (std.mem.eql(u8, kind, "toolCall")) tool_calls += 1;
            }
            continue;
        }
        if (std.mem.eql(u8, role, "toolResult")) tool_results += 1;
    }
    try std.testing.expectEqual(@as(usize, 1), tool_calls);
    try std.testing.expectEqual(@as(usize, 1), tool_results);
    try std.testing.expect(texts >= 2);

    // And what pz wrote, pi reads back.
    const bytes = try pi.writeSessionAlloc(alloc, &again);
    defer alloc.free(bytes);
    var reread = try pi.parseSession(alloc, bytes);
    defer reread.deinit();
    try std.testing.expect(reread.entries.items.len >= 3);
}

test "a pi session file is imported from a directory" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try tmp.dir.openDir(iog.get(), ".", .{});
    defer dir.close(iog.get());

    const bytes = try normalizedFixture(alloc);
    defer alloc.free(bytes);
    try pi.writeSessionFile(dir, "s.jsonl", bytes);

    const events = try importFile(alloc, dir, "s.jsonl");
    defer freeEvents(alloc, events);
    try std.testing.expect(events.len > 0);
}

test "pz events are exported into a pi session file" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try tmp.dir.openDir(iog.get(), ".", .{});
    defer dir.close(iog.get());

    const events = [_]schema.Event{
        .{ .at_ms = 1, .data = .{ .prompt = .{ .text = "hello" } } },
        .{ .at_ms = 2, .data = .{ .text = .{ .text = "hi there" } } },
    };
    const written = try exportFile(alloc, dir, "s.jsonl", &events, .{
        .session_id = "s1",
        .cwd = "/tmp/x",
        .timestamp = "2026-08-16T00:04:12.696Z",
    });
    try std.testing.expect(written);

    var session = try pi.readSessionFile(alloc, dir, "s.jsonl");
    defer session.deinit();
    try std.testing.expectEqual(@as(usize, 2), session.entries.items.len);
}

test "PI140-P39-usage-and-context-edit" {
    const alloc = std.testing.allocator;

    // The format lists every entry kind pi 1.4.0 writes, `usage` and
    // `context_edit` included (session-manager.js appendUsage/appendContextEdit).
    try std.testing.expectEqual(@as(usize, 11), pi.all_kinds.len);
    try std.testing.expectEqual(pi.Kind.usage, pi.Kind.ofType("usage"));
    try std.testing.expectEqual(pi.Kind.context_edit, pi.Kind.ofType("context_edit"));
    for (pi.all_kinds) |kind| try std.testing.expectEqual(kind, pi.Kind.ofType(kind.typeName()));

    const options: ExportOptions = .{
        .session_id = "s1",
        .cwd = "/tmp/x",
        .timestamp = "2026-08-16T00:04:12.696Z",
        .provider = "p",
        .model = "m",
    };
    const turn = [_]schema.Event{
        .{ .at_ms = 1000, .data = .{ .prompt = .{ .text = "hi" } } },
        .{ .at_ms = 2000, .data = .{ .text = .{ .text = "hello" } } },
        .{ .at_ms = 2000, .data = .{ .usage = .{ .in_tok = 12, .out_tok = 3, .tot_tok = 15 } } },
        .{ .at_ms = 2000, .data = .{ .stop = .{ .reason = .done } } },
    };

    // `context_edit` addresses a Pi entry id, so read the ids the run's entries get.
    var probe = try exportSession(alloc, &turn, options);
    defer probe.deinit();
    var user_id: ?[]const u8 = null;
    var assistant_id: ?[]const u8 = null;
    for (probe.entries.items) |*entry| {
        const role = entry.messageRole() orelse continue;
        if (std.mem.eql(u8, role, "user")) user_id = try alloc.dupe(u8, entry.id().?);
        if (std.mem.eql(u8, role, "assistant")) assistant_id = try alloc.dupe(u8, entry.id().?);
    }
    defer if (user_id) |id| alloc.free(id);
    defer if (assistant_id) |id| alloc.free(id);
    try std.testing.expect(user_id != null and assistant_id != null);

    // A run: the turn, a model call whose usage belongs to no transcript message
    // (pi's `appendUsage`), two edits of one target and one removal.
    const run = [_]schema.Event{
        turn[0],
        turn[1],
        turn[2],
        turn[3],
        .{ .at_ms = 3000, .data = .{ .usage_entry = .{
            .kind = "cache_warm",
            .provider = "p",
            .model = "m2",
            .usage = .{ .in_tok = 5, .out_tok = 0, .tot_tok = 5, .cache_read = 7 },
            .note = "extension override",
        } } },
        .{ .at_ms = 4000, .data = .{ .context_edit = .{ .target_id = assistant_id.?, .content_json = "\"first\"" } } },
        .{ .at_ms = 5000, .data = .{ .context_edit = .{ .target_id = assistant_id.?, .content_json = "\"edited\"" } } },
        .{ .at_ms = 6000, .data = .{ .context_edit = .{ .target_id = user_id.?, .content_json = null } } },
    };

    var session = try exportSession(alloc, &run, options);
    defer session.deinit();

    // The usage row: pi's `UsageEntry`, with the note only when there is one.
    var usage_entry: ?*const pi.Entry = null;
    for (session.entries.items) |*entry| if (entry.kind == .usage) {
        usage_entry = entry;
    };
    const ledger = usage_entry orelse return error.MissingUsageEntry;
    try std.testing.expectEqualStrings("usage", ledger.stringField("type").?);
    try std.testing.expectEqualStrings("cache_warm", ledger.stringField("kind").?);
    try std.testing.expectEqualStrings("p", ledger.stringField("provider").?);
    try std.testing.expectEqualStrings("m2", ledger.stringField("model").?);
    try std.testing.expectEqualStrings("extension override", ledger.stringField("note").?);
    try std.testing.expectEqualStrings(assistant_id.?, ledger.stringField("parentId").?);
    const ledger_usage = ledger.field("usage").?.object;
    try std.testing.expectEqual(@as(i64, 5), ledger_usage.get("input").?.integer);
    try std.testing.expectEqual(@as(i64, 7), ledger_usage.get("cacheRead").?.integer);
    try std.testing.expectEqual(@as(i64, 0), ledger_usage.get("output").?.integer);
    try std.testing.expectEqual(@as(i64, 0), ledger_usage.get("cost").?.object.get("total").?.integer);
    // A row without a note leaves the field out entirely.
    const bare_run = [_]schema.Event{turn[0], turn[1], turn[3], .{ .at_ms = 3000, .data = .{ .usage_entry = .{
        .kind = "cache_warm",
        .provider = "p",
        .model = "m",
        .usage = .{ .in_tok = 1, .tot_tok = 1 },
    } } }};
    var bare_session = try exportSession(alloc, &bare_run, options);
    defer bare_session.deinit();
    var bare: ?*const pi.Entry = null;
    for (bare_session.entries.items) |*entry| if (entry.kind == .usage) {
        bare = entry;
    };
    try std.testing.expect((bare orelse return error.MissingUsageEntry).field("note") == null);

    // The edits: `{targetId, replacement}`, `replacement: null` for a removal,
    // `{content}` for a replacement.
    var edits: usize = 0;
    var removal: ?*const pi.Entry = null;
    for (session.entries.items) |*entry| {
        if (entry.kind != .context_edit) continue;
        edits += 1;
        try std.testing.expectEqualStrings("context_edit", entry.stringField("type").?);
        if (entry.field("replacement").? == .null) {
            removal = entry;
            try std.testing.expectEqualStrings(user_id.?, entry.stringField("targetId").?);
        } else {
            try std.testing.expectEqualStrings(assistant_id.?, entry.stringField("targetId").?);
            const content = entry.field("replacement").?.object.get("content").?;
            try std.testing.expect(std.mem.eql(u8, "first", content.string) or std.mem.eql(u8, "edited", content.string));
        }
    }
    try std.testing.expectEqual(@as(usize, 3), edits);
    try std.testing.expect(removal != null);

    // Both round-trip byte-identically through a write/read cycle.
    const written = try pi.writeSessionAlloc(alloc, &session);
    defer alloc.free(written);
    var reread = try pi.parseSession(alloc, written);
    defer reread.deinit();
    const rewritten = try pi.writeSessionAlloc(alloc, &reread);
    defer alloc.free(rewritten);
    try std.testing.expectEqualStrings(written, rewritten);

    // The projection applies the latest edit per target; a null replacement omits it.
    const context = try pi.buildContextEntries(alloc, &reread, null);
    defer alloc.free(context);
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    const projected = try pi.applyContextEdits(arena.allocator(), context);
    var user_rows: usize = 0;
    var assistant_rows: usize = 0;
    for (projected) |*entry| {
        if (entry.kind != .message) continue;
        const message = entry.messageObject().?;
        const role = entry.messageRole().?;
        if (std.mem.eql(u8, role, "user")) user_rows += 1;
        if (!std.mem.eql(u8, role, "assistant")) continue;
        assistant_rows += 1;
        // The latest edit wins, and the role and metadata survive it.
        try std.testing.expectEqualStrings("edited", entry.messageContent().?.items[0].object.get("text").?.string);
        try std.testing.expectEqualStrings("p", message.get("provider").?.string);
    }
    try std.testing.expectEqual(@as(usize, 0), user_rows);
    try std.testing.expectEqual(@as(usize, 1), assistant_rows);

    // Import keeps the ledger row and applies the edits to the content: the
    // replaced reply is the imported text, the omitted prompt is gone.
    const events = try importEvents(alloc, &reread);
    defer freeEvents(alloc, events);
    var imported_entry: ?schema.Event.UsageEntry = null;
    var prompts: usize = 0;
    var texts: usize = 0;
    for (events) |event| switch (event.data) {
        .usage_entry => |entry| imported_entry = entry,
        .prompt => prompts += 1,
        .text => |text| {
            texts += 1;
            try std.testing.expectEqualStrings("edited", text.text);
        },
        else => {},
    };
    const imported = imported_entry orelse return error.MissingUsageEntry;
    try std.testing.expectEqualStrings("cache_warm", imported.kind);
    try std.testing.expectEqualStrings("m2", imported.model);
    try std.testing.expectEqual(@as(u64, 5), imported.usage.in_tok);
    try std.testing.expectEqual(@as(u64, 7), imported.usage.cache_read);
    try std.testing.expectEqualStrings("extension override", imported.note.?);
    try std.testing.expectEqual(@as(usize, 0), prompts);
    try std.testing.expectEqual(@as(usize, 1), texts);

    // The session writer emits both rows: the same turn through `Writer`, then
    // `appendUsageEntry` / `appendContextEdit` on the published document.
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var wr = try @import("writer.zig").Writer.init(alloc, tmp.dir, .{});
    defer wr.deinit();
    for (turn) |event| try wr.appendBuffered("w1", event);
    try wr.flushAll();
    var document = try pi.readSessionFile(alloc, tmp.dir, "w1.jsonl");
    var reply_id: ?[]const u8 = null;
    for (document.entries.items) |*entry| {
        if (std.mem.eql(u8, entry.messageRole() orelse "", "assistant")) reply_id = try alloc.dupe(u8, entry.id().?);
    }
    const reply = reply_id orelse return error.MissingAssistant;
    defer alloc.free(reply);
    document.deinit();
    try wr.appendUsageEntry("w1", .{
        .kind = "cache_warm",
        .provider = "p",
        .model = "m",
        .usage = .{ .in_tok = 3, .tot_tok = 3 },
    }, 7000);
    try wr.appendContextEdit("w1", .{ .target_id = reply, .content_json = "\"written\"" }, 8000);
    try wr.flushAll();
    var written_doc = try pi.readSessionFile(alloc, tmp.dir, "w1.jsonl");
    defer written_doc.deinit();
    var wrote_usage = false;
    var wrote_edit = false;
    for (written_doc.entries.items) |*entry| {
        if (entry.kind == .usage) {
            wrote_usage = true;
            try std.testing.expectEqualStrings(&pi.isoFromUnixMs(7000), entry.stringField("timestamp").?);
        }
        if (entry.kind == .context_edit) {
            wrote_edit = true;
            try std.testing.expectEqualStrings(reply, entry.stringField("targetId").?);
            try std.testing.expectEqualStrings("written", entry.field("replacement").?.object.get("content").?.string);
        }
    }
    try std.testing.expect(wrote_usage and wrote_edit);
}

test "PZZ Pi shell history metadata owns its strings across allocation failures" {
    const Check = struct {
        fn run(a: std.mem.Allocator) !void {
            const event = schema.Event{ .data = .{ .tool_result = .{
                .id = "",
                .output = "owned",
                .bash = .{ .command = "printf owned", .full_output_path = "log.txt", .exclude_from_context = true, .truncated = true },
            } } };
            const copy = try event.dupe(a);
            defer copy.free(a);
            const meta = copy.data.tool_result.bash.?;
            try std.testing.expect(meta.command.ptr != event.data.tool_result.bash.?.command.ptr);
            try std.testing.expect(meta.full_output_path.?.ptr != event.data.tool_result.bash.?.full_output_path.?.ptr);
            try std.testing.expectEqualStrings("owned", copy.data.tool_result.output);
            try std.testing.expect(meta.exclude_from_context);
        }
    };
    try std.testing.checkAllAllocationFailures(std.testing.allocator, Check.run, .{});
}

test "PZZ Pi shell history prefers the canonical exclusion flag over stale native metadata" {
    const a = std.testing.allocator;
    const raw =
        \\{"type":"session","id":"s","version":3,"timestamp":"2026-03-01T00:00:00.000Z","cwd":"synthetic"}
        \\{"type":"message","id":"b","parentId":null,"timestamp":"2026-03-01T00:00:00.000Z","message":{"role":"bashExecution","command":"printf private","output":"private","excludeFromContext":true}}
        \\{"type":"custom","id":"m","parentId":"b","timestamp":"2026-03-01T00:00:00.000Z","customType":"pz.events","data":{"version":1,"entryIds":["b"],"events":[{"data":{"tool_result":{"id":"","output":"stale private"}}}]}}
        \\
    ;
    var doc = try pi.parseSession(a, raw);
    defer doc.deinit();
    const replay = try importEvents(a, &doc);
    defer freeEvents(a, replay);
    try std.testing.expectEqual(@as(usize, 1), replay.len);
    const result = replay[0].data.tool_result;
    try std.testing.expect(result.bash != null and result.bash.?.exclude_from_context);
    try std.testing.expectEqualStrings("private", result.output);
    const msg = (try pc.entryMessage(&doc.entries.items[0])).?;
    const text = try pc.serializeConversation(a, &.{msg});
    defer a.free(text);
    try std.testing.expectEqualStrings("", text);
}
