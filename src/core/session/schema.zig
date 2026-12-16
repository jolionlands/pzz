//! Session event schema: versioned JSONL event types.
const std = @import("std");
const utf8 = @import("../utf8.zig");
const api = @import("../providers/api.zig");
pub const ImagePart = @import("../providers/api.zig").ImagePart;

pub const version_current: u16 = 1;

/// Same retained-session byte/work envelope as the provider snapshot. Wrapper
/// depth leaves admitted argument trees intact; document writing separately
/// enforces its existing 64-container entry budget.
pub const pi_assistant_limits: @import("../pi_stream_json.zig").Limits = .{
    .max_bytes = 256 * 1024 * 1024,
    .max_nodes = 256 * 1024 * 1024,
    .max_depth = 128,
    .max_work_bytes = 1024 * 1024 * 1024,
    .input_encoding = .wtf8,
};

test "tool details survive encoded session records" {
    const alloc = std.testing.allocator;
    const raw = try encodeAlloc(alloc, .{ .data = .{ .tool_result = .{
        .id = "call-1",
        .output = "saved",
        .details_json = "{\"counts\":{\"pending\":2}}",
    } } });
    defer alloc.free(raw);
    var decoded = try decodeSlice(alloc, raw);
    defer decoded.deinit();
    try std.testing.expectEqualStrings("{\"counts\":{\"pending\":2}}", decoded.value.data.tool_result.details_json orelse return error.MissingToolDetails);
}

pub const Event = struct {
    version: u16 = version_current,
    at_ms: i64 = 0,
    /// The session display name.
    ///
    /// The field is optional and its key is left out of the events that do
    /// not carry it, so a session file written before the field existed still
    /// decodes: the key is simply not there. An event that sets the name
    /// carries it here; every other event leaves it null.
    name: ?[]const u8 = null,
    /// The session this one was forked from.
    ///
    /// The parent id is written into the forked session's log, so the
    /// session graph (the tree `/tree` shows) can be rebuilt from the
    /// session files alone. The last event that carries a parent wins: a
    /// fork of a fork points at its immediate parent.
    parent: ?[]const u8 = null,
    /// Model selection at a user turn; persisted as Pi state entries.
    state: ?State = null,
    /// A native extension record. It is persisted independently of model text.
    custom: ?[]const Custom = null,
    data: Data = .{
        .noop = {},
    },
    /// Internal complete Pi response. Borrowed by producers; dupe owns a deep
    /// copy, and free releases only pi_owner. Never serialized as native fields.
    pi_assistant: ?*const api.PiAssistant = null,
    pi_owner: ?*api.OwnedPiAssistant = null,
    /// A Pi provider delta may report an error before EOF closes the response.
    /// Document metadata uses this only to keep that same assistant extensible.
    pi_response_pending: bool = false,
    /// A projected Pi message may have its own time, including epoch zero,
    /// or none. Its enclosing entry still determines replay order and at_ms.
    /// Kept in memory only, like the complete provider response above.
    pi_message_time: MessageTime = .native,
    /// An imported entry can explicitly name the epoch. Native at_ms == 0
    /// means there is no time, so preserve this distinction in memory.
    pi_entry_epoch: bool = false,
    /// Last projected event of one Pi assistant entry. Native stream stops
    /// can precede usage and do not mark an imported message boundary.
    pi_assistant_end: bool = false,
    /// A live steering prompt belongs to an already active conversation.
    /// Publish it before the next request. This hint stays off the wire.
    steering_prompt: bool = false,
    /// A synchronous edit (title or selection) must commit against the
    /// existing file before acknowledgment. Never create a lost session.
    publish_existing: bool = false,

    pub const MessageTime = union(enum) { native, absent, ms: i64 };

    const Public = struct {
        version: u16 = version_current,
        at_ms: i64 = 0,
        name: ?[]const u8 = null,
        parent: ?[]const u8 = null,
        state: ?State = null,
        custom: ?[]const Custom = null,
        data: Data = .{ .noop = {} },
    };

    pub fn jsonStringify(self: Event, out: anytype) !void {
        try out.write(Public{ .version = self.version, .at_ms = self.at_ms, .name = self.name, .parent = self.parent, .state = self.state, .custom = self.custom, .data = self.data });
    }

    pub fn jsonParse(alloc: std.mem.Allocator, source: anytype, options: std.json.ParseOptions) !Event {
        const p = try std.json.innerParse(Public, alloc, source, options);
        return .{ .version = p.version, .at_ms = p.at_ms, .name = p.name, .parent = p.parent, .state = p.state, .custom = p.custom, .data = p.data };
    }

    pub fn jsonParseFromValue(alloc: std.mem.Allocator, value: std.json.Value, options: std.json.ParseOptions) !Event {
        const p = try std.json.innerParseFromValue(Public, alloc, value, options);
        return .{ .version = p.version, .at_ms = p.at_ms, .name = p.name, .parent = p.parent, .state = p.state, .custom = p.custom, .data = p.data };
    }

    pub const Data = union(Tag) {
        noop: void,
        prompt: Text,
        text: Text,
        thinking: Text,
        tool_call: ToolCall,
        tool_result: ToolResult,
        usage: Usage,
        stop: Stop,
        err: Text,
        /// A model-attributed `usage` ledger entry (pi 1.4.0 `appendUsage`).
        usage_entry: UsageEntry,
        /// A `context_edit` entry (pi 1.4.0 `appendContextEdit`).
        context_edit: ContextEdit,
        /// Pi 1.4.0's system message: the prompt sections and the tool loadout
        /// a session carries. It is model context, not a conversation turn.
        system: System,
    };

    pub const Tag = enum {
        noop,
        prompt,
        text,
        thinking,
        tool_call,
        tool_result,
        usage,
        stop,
        err,
        usage_entry,
        context_edit,
        system,
    };

    /// Pi 1.4.0's `SystemMessage`: the prompt and the tools a request starts
    /// with, or the patch a later request applies to them.
    ///
    /// The sections are the keystone's `api.Section` list (a null text removes
    /// the section) and the tools are the keystone's `api.Tool` list, so the
    /// model-facing message and the session entry hold the same values.
    pub const System = struct {
        /// The message content (Pi's `content`).
        content: []const u8 = "",
        /// The named prompt sections, in order.
        sections: []const api.Section = &.{},
        /// The tools the message declares.
        tools_added: []const api.Tool = &.{},
        /// The tools the message removes.
        tools_removed: []const api.ToolRef = &.{},
        /// The message time in milliseconds.
        timestamp_ms: i64 = 0,
    };

    pub const Text = struct {
        text: []const u8,
        images: ?[]const ImagePart = null,
    };

    pub const State = struct {
        provider: []const u8,
        model: []const u8,
        thinking: []const u8,
    };

    pub const Custom = struct {
        custom_type: []const u8,
        data_json: []const u8,
        message: bool = false,
        display: bool = false,
    };

    pub const ToolCall = struct {
        id: []const u8,
        name: []const u8,
        args: []const u8,
    };

    /// Pi records a shell command typed by the user independently of
    /// model tool calls. Its output still follows tool omission limits.
    pub const BashExecution = struct {
        command: []const u8,
        exit_code: ?i64 = null,
        cancelled: bool = false,
        truncated: bool = false,
        full_output_path: ?[]const u8 = null,
        exclude_from_context: bool = false,

        fn dupe(self: BashExecution, alloc: std.mem.Allocator) !BashExecution {
            var copy = self;
            copy.command = try alloc.dupe(u8, self.command);
            errdefer alloc.free(copy.command);
            if (self.full_output_path) |path| copy.full_output_path = try alloc.dupe(u8, path);
            return copy;
        }

        fn free(self: BashExecution, alloc: std.mem.Allocator) void {
            alloc.free(self.command);
            if (self.full_output_path) |path| alloc.free(path);
        }

        fn clean(self: BashExecution, alloc: std.mem.Allocator) !BashExecution {
            var copy = self;
            copy.command = try utf8.sanitizeMaybeAlloc(alloc, self.command);
            if (self.full_output_path) |path| copy.full_output_path = try utf8.sanitizeMaybeAlloc(alloc, path);
            return copy;
        }
    };

    pub const ToolResult = struct {
        id: []const u8,
        output: []const u8,
        is_err: bool = false,
        images: ?[]const ImagePart = null,
        /// Extension result metadata, serialized independently of model text.
        details_json: ?[]const u8 = null,
        bash: ?BashExecution = null,
    };

    pub const Usage = struct {
        in_tok: u64 = 0,
        out_tok: u64 = 0,
        tot_tok: u64 = 0,
        cache_read: u64 = 0,
        cache_write: u64 = 0,
    };

    /// Pi 1.4.0 `UsageEntry`: model-attributed usage that is not part of the
    /// model context (session-manager.js `appendUsage`).
    pub const UsageEntry = struct {
        /// The usage category, e.g. `cache_warm`.
        kind: []const u8,
        provider: []const u8,
        model: []const u8,
        usage: Usage = .{},
        /// Human-readable qualifier, written only when set.
        note: ?[]const u8 = null,
    };

    /// Pi 1.4.0 `ContextEditEntry`: a branch-local edit of an earlier
    /// model-visible entry (session-manager.js `appendContextEdit`).
    pub const ContextEdit = struct {
        /// The target entry. `context_edit` rows address a Pi entry id, so the
        /// id is carried through the event stream unchanged.
        target_id: []const u8,
        /// `replacement.content` as JSON text: pi accepts a string or an array
        /// of content blocks. `null` omits the target from the model context;
        /// a value replaces only the target's content.
        content_json: ?[]const u8 = null,
    };

    pub const Stop = struct {
        reason: StopReason,
    };

    pub const StopReason = enum {
        done,
        max_out,
        tool,
        canceled,
        err,
    };

    pub fn isBashExecution(self: Event) bool {
        return self.data == .tool_result and self.data.tool_result.bash != null;
    }

    /// Deep-copy all string slices into `alloc`. The result is fully
    /// independent of the source (e.g. a ReplayReader's per-call arena).
    pub fn dupe(self: Event, alloc: std.mem.Allocator) !Event {
        const name = if (self.name) |n| try alloc.dupe(u8, n) else null;
        errdefer if (name) |n| alloc.free(n);
        const parent = if (self.parent) |p| try alloc.dupe(u8, p) else null;
        errdefer if (parent) |p| alloc.free(p);
        const state = if (self.state) |s| try dupeState(alloc, s) else null;
        errdefer if (state) |s| freeState(alloc, s);
        const custom = if (self.custom) |records| try dupeCustom(alloc, records) else null;
        errdefer if (custom) |records| freeCustom(alloc, records);
        const data = try dupeData(alloc, self.data);
        errdefer freeData(alloc, data);
        const owner = if (self.pi_assistant) |assistant| blk: {
            const p = try alloc.create(api.OwnedPiAssistant);
            errdefer alloc.destroy(p);
            p.* = try assistant.clone(alloc, pi_assistant_limits);
            break :blk p;
        } else null;
        return .{
            .version = self.version,
            .at_ms = self.at_ms,
            .name = name,
            .parent = parent,
            .state = state,
            .custom = custom,
            .data = data,
            .pi_owner = owner,
            .pi_assistant = if (owner) |p| &p.value else null,
            .pi_response_pending = self.pi_response_pending,
            .pi_message_time = self.pi_message_time,
            .pi_entry_epoch = self.pi_entry_epoch,
            .pi_assistant_end = self.pi_assistant_end,
            .steering_prompt = self.steering_prompt,
            .publish_existing = self.publish_existing,
        };
    }

    /// Free strings previously allocated by `dupe`.
    pub fn free(self: Event, alloc: std.mem.Allocator) void {
        if (self.pi_owner) |p| {
            p.deinit();
            alloc.destroy(p);
        }
        if (self.name) |n| alloc.free(n);
        if (self.parent) |p| alloc.free(p);
        if (self.state) |s| freeState(alloc, s);
        if (self.custom) |records| freeCustom(alloc, records);
        freeData(alloc, self.data);
    }

    fn dupeCustom(alloc: std.mem.Allocator, records: []const Custom) error{OutOfMemory}![]Custom {
        const out = try alloc.alloc(Custom, records.len);
        var copied: usize = 0;
        errdefer {
            for (out[0..copied]) |record| {
                alloc.free(record.custom_type);
                alloc.free(record.data_json);
            }
            alloc.free(out);
        }
        for (records, out) |record, *next| {
            const custom_type = try alloc.dupe(u8, record.custom_type);
            errdefer alloc.free(custom_type);
            next.* = record;
            next.custom_type = custom_type;
            next.data_json = try alloc.dupe(u8, record.data_json);
            copied += 1;
        }
        return out;
    }

    fn freeCustom(alloc: std.mem.Allocator, records: []const Custom) void {
        for (records) |record| {
            alloc.free(record.custom_type);
            alloc.free(record.data_json);
        }
        alloc.free(records);
    }

    fn dupeData(alloc: std.mem.Allocator, data: Data) error{OutOfMemory}!Data {
        return switch (data) {
            .noop => .{
                .noop = {},
            },
            .prompt => |t| .{
                .prompt = try dupeText(alloc, t),
            },
            .text => |t| .{
                .text = try dupeText(alloc, t),
            },
            .thinking => |t| .{
                .thinking = try dupeText(alloc, t),
            },
            .tool_call => |tc| blk: {
                const id = try alloc.dupe(u8, tc.id);
                errdefer alloc.free(id);
                const name = try alloc.dupe(u8, tc.name);
                errdefer alloc.free(name);
                const args = try alloc.dupe(u8, tc.args);
                break :blk .{ .tool_call = .{ .id = id, .name = name, .args = args } };
            },
            .tool_result => |tr| blk: {
                const id = try alloc.dupe(u8, tr.id);
                errdefer alloc.free(id);
                const details = if (tr.details_json) |json| try alloc.dupe(u8, json) else null;
                errdefer if (details) |json| alloc.free(json);
                const bash = if (tr.bash) |b| try b.dupe(alloc) else null;
                errdefer if (bash) |b| b.free(alloc);
                const out = try dupeText(alloc, .{ .text = tr.output, .images = tr.images });
                break :blk .{ .tool_result = .{ .id = id, .output = out.text, .is_err = tr.is_err, .images = out.images, .details_json = details, .bash = bash } };
            },
            .usage => |u| .{ .usage = u },
            .usage_entry => |u| .{ .usage_entry = try dupeUsageEntry(alloc, u) },
            .context_edit => |e| .{ .context_edit = try dupeContextEdit(alloc, e) },
            .stop => |s| .{ .stop = s },
            .err => |t| .{
                .err = try dupeText(alloc, t),
            },
            .system => |s| .{
                .system = try dupeSystem(alloc, s),
            },
        };
    }

    fn freeData(alloc: std.mem.Allocator, data: Data) void {
        switch (data) {
            .noop, .usage, .stop => {},
            .usage_entry => |u| freeUsageEntry(alloc, u),
            .context_edit => |e| freeContextEdit(alloc, e),
            .prompt, .text, .thinking, .err => |t| freeText(alloc, t),
            .tool_call => |tc| {
                alloc.free(tc.id);
                alloc.free(tc.name);
                alloc.free(tc.args);
            },
            .tool_result => |tr| {
                alloc.free(tr.id);
                freeText(alloc, .{ .text = tr.output, .images = tr.images });
                if (tr.details_json) |json| alloc.free(json);
                if (tr.bash) |b| b.free(alloc);
            },
            .system => |s| freeSystem(alloc, s),
        }
    }
};

fn dupeSystem(alloc: std.mem.Allocator, s: Event.System) error{OutOfMemory}!Event.System {
    const content = try alloc.dupe(u8, s.content);
    errdefer alloc.free(content);
    const sections = try alloc.alloc(api.Section, s.sections.len);
    var copied: usize = 0;
    errdefer {
        for (sections[0..copied]) |section| {
            alloc.free(section.name);
            if (section.text) |text| alloc.free(text);
        }
        alloc.free(sections);
    }
    for (s.sections, sections) |section, *next| {
        const name = try alloc.dupe(u8, section.name);
        errdefer alloc.free(name);
        const text = if (section.text) |value| try alloc.dupe(u8, value) else null;
        next.* = .{ .name = name, .text = text };
        copied += 1;
    }
    const tools = try alloc.alloc(api.Tool, s.tools_added.len);
    var tool_count: usize = 0;
    errdefer {
        for (tools[0..tool_count]) |tool| {
            alloc.free(tool.name);
            alloc.free(tool.desc);
            alloc.free(tool.schema);
        }
        alloc.free(tools);
    }
    for (s.tools_added, tools) |tool, *next| {
        const name = try alloc.dupe(u8, tool.name);
        errdefer alloc.free(name);
        const desc = try alloc.dupe(u8, tool.desc);
        errdefer alloc.free(desc);
        const schema = try alloc.dupe(u8, tool.schema);
        next.* = .{ .name = name, .desc = desc, .schema = schema };
        tool_count += 1;
    }
    const removed = try alloc.alloc(api.ToolRef, s.tools_removed.len);
    var removed_count: usize = 0;
    errdefer {
        for (removed[0..removed_count]) |ref| alloc.free(ref.name);
        alloc.free(removed);
    }
    for (s.tools_removed, removed) |ref, *next| {
        const name = try alloc.dupe(u8, ref.name);
        next.* = .{ .name = name };
        removed_count += 1;
    }
    return .{
        .content = content,
        .sections = sections,
        .tools_added = tools,
        .tools_removed = removed,
        .timestamp_ms = s.timestamp_ms,
    };
}

fn freeSystem(alloc: std.mem.Allocator, s: Event.System) void {
    alloc.free(s.content);
    for (s.sections) |section| {
        alloc.free(section.name);
        if (section.text) |text| alloc.free(text);
    }
    alloc.free(s.sections);
    for (s.tools_added) |tool| {
        alloc.free(tool.name);
        alloc.free(tool.desc);
        alloc.free(tool.schema);
    }
    alloc.free(s.tools_added);
    for (s.tools_removed) |ref| alloc.free(ref.name);
    alloc.free(s.tools_removed);
}

fn dupeState(alloc: std.mem.Allocator, s: Event.State) !Event.State {
    const provider = try alloc.dupe(u8, s.provider);
    errdefer alloc.free(provider);
    const model = try alloc.dupe(u8, s.model);
    errdefer alloc.free(model);
    return .{ .provider = provider, .model = model, .thinking = try alloc.dupe(u8, s.thinking) };
}

fn freeState(alloc: std.mem.Allocator, s: Event.State) void {
    alloc.free(s.provider);
    alloc.free(s.model);
    alloc.free(s.thinking);
}

fn dupeUsageEntry(alloc: std.mem.Allocator, u: Event.UsageEntry) !Event.UsageEntry {
    const kind = try alloc.dupe(u8, u.kind);
    errdefer alloc.free(kind);
    const provider = try alloc.dupe(u8, u.provider);
    errdefer alloc.free(provider);
    const model = try alloc.dupe(u8, u.model);
    errdefer alloc.free(model);
    const note = if (u.note) |n| try alloc.dupe(u8, n) else null;
    return .{ .kind = kind, .provider = provider, .model = model, .usage = u.usage, .note = note };
}

fn freeUsageEntry(alloc: std.mem.Allocator, u: Event.UsageEntry) void {
    alloc.free(u.kind);
    alloc.free(u.provider);
    alloc.free(u.model);
    if (u.note) |n| alloc.free(n);
}

fn dupeContextEdit(alloc: std.mem.Allocator, e: Event.ContextEdit) !Event.ContextEdit {
    const target = try alloc.dupe(u8, e.target_id);
    errdefer alloc.free(target);
    const content = if (e.content_json) |json| try alloc.dupe(u8, json) else null;
    return .{ .target_id = target, .content_json = content };
}

fn freeContextEdit(alloc: std.mem.Allocator, e: Event.ContextEdit) void {
    alloc.free(e.target_id);
    if (e.content_json) |json| alloc.free(json);
}

fn dupeText(alloc: std.mem.Allocator, t: Event.Text) !Event.Text {
    const text = try alloc.dupe(u8, t.text);
    errdefer alloc.free(text);
    const src = t.images orelse return .{ .text = text };
    const images = try alloc.alloc(ImagePart, src.len);
    var initialized: usize = 0;
    errdefer {
        for (images[0..initialized]) |img| {
            alloc.free(img.mime_type);
            alloc.free(img.data);
        }
        alloc.free(images);
    }
    for (src, images) |img, *out| {
        const mime = try alloc.dupe(u8, img.mime_type);
        errdefer alloc.free(mime);
        out.* = .{ .mime_type = mime, .data = try alloc.dupe(u8, img.data) };
        initialized += 1;
    }
    return .{ .text = text, .images = images };
}

fn freeText(alloc: std.mem.Allocator, t: Event.Text) void {
    alloc.free(t.text);
    if (t.images) |images| {
        for (images) |img| {
            alloc.free(img.mime_type);
            alloc.free(img.data);
        }
        alloc.free(images);
    }
}

pub const DecodeError = std.json.ParseError(std.json.Scanner) || error{
    UnsupportedVersion,
};

pub fn encodeAlloc(alloc: std.mem.Allocator, ev: Event) error{OutOfMemory}![]u8 {
    var out = ev;
    out.version = version_current;
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    out.data = try sanitizeData(arena.allocator(), out.data);
    // A null optional field is left out, so an event without a name is
    // encoded exactly as it was before the name field existed.
    return std.json.Stringify.valueAlloc(alloc, out, .{ .emit_null_optional_fields = false });
}

fn sanitizeData(alloc: std.mem.Allocator, data: Event.Data) error{OutOfMemory}!Event.Data {
    return switch (data) {
        .noop => .{
            .noop = {},
        },
        .prompt => |t| .{
            .prompt = .{ .text = try utf8.sanitizeMaybeAlloc(alloc, t.text), .images = t.images },
        },
        .text => |t| .{
            .text = .{ .text = try utf8.sanitizeMaybeAlloc(alloc, t.text), .images = t.images },
        },
        .thinking => |t| .{
            .thinking = .{ .text = try utf8.sanitizeMaybeAlloc(alloc, t.text), .images = t.images },
        },
        .tool_call => |tc| .{
            .tool_call = .{
                .id = try utf8.sanitizeMaybeAlloc(alloc, tc.id),
                .name = try utf8.sanitizeMaybeAlloc(alloc, tc.name),
                .args = try utf8.sanitizeMaybeAlloc(alloc, tc.args),
            },
        },
        .tool_result => |tr| .{
            .tool_result = .{
                .id = try utf8.sanitizeMaybeAlloc(alloc, tr.id),
                .output = try utf8.sanitizeMaybeAlloc(alloc, tr.output),
                .is_err = tr.is_err,
                .images = tr.images,
                .details_json = tr.details_json,
                .bash = if (tr.bash) |b| try b.clean(alloc) else null,
            },
        },
        .usage => |u| .{ .usage = u },
        .usage_entry => |u| .{ .usage_entry = .{
            .kind = try utf8.sanitizeMaybeAlloc(alloc, u.kind),
            .provider = try utf8.sanitizeMaybeAlloc(alloc, u.provider),
            .model = try utf8.sanitizeMaybeAlloc(alloc, u.model),
            .usage = u.usage,
            .note = if (u.note) |n| try utf8.sanitizeMaybeAlloc(alloc, n) else null,
        } },
        .context_edit => |e| .{ .context_edit = .{
            .target_id = try utf8.sanitizeMaybeAlloc(alloc, e.target_id),
            .content_json = if (e.content_json) |json| try utf8.sanitizeMaybeAlloc(alloc, json) else null,
        } },
        .stop => |s| .{ .stop = s },
        .err => |t| .{
            .err = .{ .text = try utf8.sanitizeMaybeAlloc(alloc, t.text), .images = t.images },
        },
        .system => |s| .{ .system = try sanitizeSystem(alloc, s) },
    };
}

fn sanitizeSystem(alloc: std.mem.Allocator, s: Event.System) error{OutOfMemory}!Event.System {
    const sections = try alloc.alloc(api.Section, s.sections.len);
    for (s.sections, sections) |section, *next| {
        next.* = .{
            .name = try utf8.sanitizeMaybeAlloc(alloc, section.name),
            .text = if (section.text) |value| try utf8.sanitizeMaybeAlloc(alloc, value) else null,
        };
    }
    const tools = try alloc.alloc(api.Tool, s.tools_added.len);
    for (s.tools_added, tools) |tool, *next| {
        next.* = .{
            .name = try utf8.sanitizeMaybeAlloc(alloc, tool.name),
            .desc = try utf8.sanitizeMaybeAlloc(alloc, tool.desc),
            .schema = try utf8.sanitizeMaybeAlloc(alloc, tool.schema),
        };
    }
    const removed = try alloc.alloc(api.ToolRef, s.tools_removed.len);
    for (s.tools_removed, removed) |ref, *next| {
        next.* = .{ .name = try utf8.sanitizeMaybeAlloc(alloc, ref.name) };
    }
    return .{
        .content = try utf8.sanitizeMaybeAlloc(alloc, s.content),
        .sections = sections,
        .tools_added = tools,
        .tools_removed = removed,
        .timestamp_ms = s.timestamp_ms,
    };
}

pub fn decodeSlice(alloc: std.mem.Allocator, raw: []const u8) DecodeError!std.json.Parsed(Event) {
    var parsed = try std.json.parseFromSlice(Event, alloc, raw, .{
        .allocate = .alloc_always,
    });
    errdefer parsed.deinit();

    if (parsed.value.version != version_current) return error.UnsupportedVersion;

    return parsed;
}

/// Require an existing session when changing its display name.
pub fn renameEvent(name: []const u8, at_ms: i64) Event {
    var event = nameEvent(name);
    event.at_ms = at_ms;
    event.publish_existing = true;
    return event;
}

/// The event that carries the session display name.
///
/// `--name` sets the name of the session it opens. The event is appended to
/// the session file, and the name is read back from it.
pub fn nameEvent(name: []const u8) Event {
    return .{
        .name = name,
        .data = .{ .noop = {} },
    };
}

/// The event that records the session a fork came from.
pub fn parentEvent(parent: []const u8) Event {
    return .{
        .parent = parent,
        .data = .{ .noop = {} },
    };
}

test "session-undo: owned images and state survive replay arena release" {
    try std.testing.checkAllAllocationFailures(std.testing.allocator, struct {
        fn run(alloc: std.mem.Allocator) !void {
            const source = Event{
                .name = "named",
                .parent = "parent",
                .state = .{ .provider = "provider", .model = "model", .thinking = "max" },
                .data = .{ .prompt = .{ .text = "inspect", .images = &.{.{ .mime_type = "image/png", .data = "aGVsbG8=" }} } },
            };
            const copy = try source.dupe(alloc);
            defer copy.free(alloc);
            const encoded = try encodeAlloc(alloc, copy);
            defer alloc.free(encoded);
            var decoded = try decodeSlice(alloc, encoded);
            defer decoded.deinit();
            try std.testing.expectEqualStrings("max", decoded.value.state.?.thinking);
            try std.testing.expectEqualStrings("aGVsbG8=", decoded.value.data.prompt.images.?[0].data);
            try std.testing.expect(copy.data.prompt.images.?.ptr != source.data.prompt.images.?.ptr);
        }
    }.run, .{});
}

test "session-undo: owned tool result images survive allocation failures" {
    const Check = struct {
        fn run(alloc: std.mem.Allocator) !void {
            const source = Event{ .data = .{ .tool_result = .{ .id = "screenshot", .output = "captured", .images = &.{.{ .mime_type = "image/png", .data = "aGVsbG8=" }} } } };
            const copy = try source.dupe(alloc);
            defer copy.free(alloc);
            const encoded = try encodeAlloc(alloc, copy);
            defer alloc.free(encoded);
            var decoded = try decodeSlice(alloc, encoded);
            defer decoded.deinit();
            try std.testing.expectEqualStrings("aGVsbG8=", decoded.value.data.tool_result.images.?[0].data);
            try std.testing.expect(copy.data.tool_result.images.?.ptr != source.data.tool_result.images.?.ptr);
        }
    };
    try std.testing.checkAllAllocationFailures(std.testing.allocator, Check.run, .{});
}

test "session event json roundtrip" {
    const OhSnap = @import("ohsnap");
    const oh = OhSnap{};
    const ev = Event{
        .version = 99,
        .at_ms = 42,
        .data = .{
            .tool_result = .{
                .id = "call-1",
                .output = "{\"ok\":true}",
                .is_err = false,
            },
        },
    };

    const raw = try encodeAlloc(std.testing.allocator, ev);
    defer std.testing.allocator.free(raw);

    var parsed = try decodeSlice(std.testing.allocator, raw);
    defer parsed.deinit();

    try oh.snap(@src(),
        \\core.session.schema.Event
        \\  .version: u16 = 1
        \\  .at_ms: i64 = 42
        \\  .name: ?[]const u8
        \\    null
        \\  .parent: ?[]const u8
        \\    null
        \\  .state: ?core.session.schema.Event.State
        \\    null
        \\  .custom: ?[]const core.session.schema.Event.Custom
        \\    null
        \\  .data: core.session.schema.Event.Data
        \\    .tool_result: core.session.schema.Event.ToolResult
        \\      .id: []const u8
        \\        "call-1"
        \\      .output: []const u8
        \\        "{"ok":true}"
        \\      .is_err: bool = false
        \\      .images: ?[]const core.providers.api.ImagePart
        \\        null
        \\      .details_json: ?[]const u8
        \\        null
        \\      .bash: ?core.session.schema.Event.BashExecution
        \\        null
        \\  .pi_assistant: ?*const core.providers.api.PiAssistant
        \\    null
        \\  .pi_owner: ?*core.providers.api.OwnedPiAssistant
        \\    null
        \\  .pi_response_pending: bool = false
        \\  .pi_message_time: core.session.schema.Event.MessageTime
        \\    .native: void = void
        \\  .pi_entry_epoch: bool = false
        \\  .pi_assistant_end: bool = false
        \\  .steering_prompt: bool = false
        \\  .publish_existing: bool = false
    ).expectEqual(parsed.value);
}

test "session event json replaces invalid utf8 lossy" {
    const utf8_case = @import("../../test/utf8_case.zig");
    const ev = Event{
        .at_ms = 7,
        .data = .{
            .tool_result = .{
                .id = "call-1",
                .output = utf8_case.bad_tool_out[0..],
                .is_err = false,
            },
        },
    };

    const raw = try encodeAlloc(std.testing.allocator, ev);
    defer std.testing.allocator.free(raw);
    try std.testing.expect(std.mem.indexOfScalar(u8, raw, 0xff) == null);
    try std.testing.expect(std.mem.indexOf(u8, raw, utf8_case.lossy_tool_out) != null);

    var parsed = try decodeSlice(std.testing.allocator, raw);
    defer parsed.deinit();
    try std.testing.expectEqualStrings(utf8_case.lossy_tool_out, parsed.value.data.tool_result.output);
}

test "session event json rejects wrong version" {
    const raw = "{\"version\":7,\"at_ms\":1,\"data\":{\"noop\":{}}}";
    try std.testing.expectError(error.UnsupportedVersion, decodeSlice(std.testing.allocator, raw));
}

test "session event without a name field still decodes" {
    // A session file written before the name field existed has no "name"
    // key. It must still load, and the name must read back as unset.
    const raw = "{\"version\":1,\"at_ms\":9,\"data\":{\"prompt\":{\"text\":\"hi\"}}}";
    var parsed = try decodeSlice(std.testing.allocator, raw);
    defer parsed.deinit();
    try std.testing.expect(parsed.value.name == null);
    try std.testing.expectEqualStrings("hi", parsed.value.data.prompt.text);
}

test "session event carries a session name" {
    const ev = Event{
        .at_ms = 3,
        .name = "Refactor auth module",
        .data = .{ .noop = {} },
    };
    const raw = try encodeAlloc(std.testing.allocator, ev);
    defer std.testing.allocator.free(raw);
    try std.testing.expect(std.mem.indexOf(u8, raw, "\"name\"") != null);

    var parsed = try decodeSlice(std.testing.allocator, raw);
    defer parsed.deinit();
    try std.testing.expectEqualStrings("Refactor auth module", parsed.value.name.?);
}

test "session event without a name encodes without a name key" {
    // The key is left out, so a file written now reads the same as one
    // written before the field existed.
    const ev = Event{ .at_ms = 3, .data = .{ .prompt = .{ .text = "hi" } } };
    const raw = try encodeAlloc(std.testing.allocator, ev);
    defer std.testing.allocator.free(raw);
    try std.testing.expect(std.mem.indexOf(u8, raw, "\"name\"") == null);
    try std.testing.expectEqualStrings(
        "{\"version\":1,\"at_ms\":3,\"data\":{\"prompt\":{\"text\":\"hi\"}}}",
        raw,
    );
}

test "Event.dupe deep-copies tool_call strings" {
    const OhSnap = @import("ohsnap");
    const oh = OhSnap{};
    const alloc = std.testing.allocator;
    const orig = Event{
        .at_ms = 42,
        .data = .{
            .tool_call = .{
                .id = "call-1",
                .name = "bash",
                .args = "{\"cmd\":\"ls\"}",
            },
        },
    };
    const d = try orig.dupe(alloc);
    defer d.free(alloc);

    try oh.snap(@src(),
        \\core.session.schema.Event
        \\  .version: u16 = 1
        \\  .at_ms: i64 = 42
        \\  .name: ?[]const u8
        \\    null
        \\  .parent: ?[]const u8
        \\    null
        \\  .state: ?core.session.schema.Event.State
        \\    null
        \\  .custom: ?[]const core.session.schema.Event.Custom
        \\    null
        \\  .data: core.session.schema.Event.Data
        \\    .tool_call: core.session.schema.Event.ToolCall
        \\      .id: []const u8
        \\        "call-1"
        \\      .name: []const u8
        \\        "bash"
        \\      .args: []const u8
        \\        "{"cmd":"ls"}"
        \\  .pi_assistant: ?*const core.providers.api.PiAssistant
        \\    null
        \\  .pi_owner: ?*core.providers.api.OwnedPiAssistant
        \\    null
        \\  .pi_response_pending: bool = false
        \\  .pi_message_time: core.session.schema.Event.MessageTime
        \\    .native: void = void
        \\  .pi_entry_epoch: bool = false
        \\  .pi_assistant_end: bool = false
        \\  .steering_prompt: bool = false
        \\  .publish_existing: bool = false
    ).expectEqual(d);

    // Verify independent allocation (pointers differ)
    const tc = d.data.tool_call;
    try std.testing.expect(tc.id.ptr != orig.data.tool_call.id.ptr);
    try std.testing.expect(tc.name.ptr != orig.data.tool_call.name.ptr);
    try std.testing.expect(tc.args.ptr != orig.data.tool_call.args.ptr);
}

test "Event.dupe deep-copies tool_result strings" {
    const OhSnap = @import("ohsnap");
    const oh = OhSnap{};
    const alloc = std.testing.allocator;
    const orig = Event{
        .at_ms = 10,
        .data = .{
            .tool_result = .{
                .id = "c2",
                .output = "output-data",
                .is_err = true,
            },
        },
    };
    const d = try orig.dupe(alloc);
    defer d.free(alloc);

    try oh.snap(@src(),
        \\core.session.schema.Event
        \\  .version: u16 = 1
        \\  .at_ms: i64 = 10
        \\  .name: ?[]const u8
        \\    null
        \\  .parent: ?[]const u8
        \\    null
        \\  .state: ?core.session.schema.Event.State
        \\    null
        \\  .custom: ?[]const core.session.schema.Event.Custom
        \\    null
        \\  .data: core.session.schema.Event.Data
        \\    .tool_result: core.session.schema.Event.ToolResult
        \\      .id: []const u8
        \\        "c2"
        \\      .output: []const u8
        \\        "output-data"
        \\      .is_err: bool = true
        \\      .images: ?[]const core.providers.api.ImagePart
        \\        null
        \\      .details_json: ?[]const u8
        \\        null
        \\      .bash: ?core.session.schema.Event.BashExecution
        \\        null
        \\  .pi_assistant: ?*const core.providers.api.PiAssistant
        \\    null
        \\  .pi_owner: ?*core.providers.api.OwnedPiAssistant
        \\    null
        \\  .pi_response_pending: bool = false
        \\  .pi_message_time: core.session.schema.Event.MessageTime
        \\    .native: void = void
        \\  .pi_entry_epoch: bool = false
        \\  .pi_assistant_end: bool = false
        \\  .steering_prompt: bool = false
        \\  .publish_existing: bool = false
    ).expectEqual(d);
    const tr = d.data.tool_result;
    try std.testing.expect(tr.id.ptr != orig.data.tool_result.id.ptr);
}

test "Event.dupe copies text variants" {
    const alloc = std.testing.allocator;
    const cases = [_]Event{
        .{
            .data = .{ .text = .{ .text = "hello" } },
        },
        .{
            .data = .{ .prompt = .{ .text = "prompt" } },
        },
        .{
            .data = .{ .thinking = .{ .text = "think" } },
        },
        .{
            .data = .{ .err = .{ .text = "oops" } },
        },
    };
    for (cases) |ev| {
        const d = try ev.dupe(alloc);
        defer d.free(alloc);
        // Encode both and compare — ensures full fidelity
        const a = try encodeAlloc(alloc, ev);
        defer alloc.free(a);
        const b = try encodeAlloc(alloc, d);
        defer alloc.free(b);
        try std.testing.expectEqualStrings(a, b);
    }
}

test "Event.dupe noop/usage/stop are trivial" {
    const alloc = std.testing.allocator;
    const noop = Event{ .data = .{ .noop = {} } };
    const d1 = try noop.dupe(alloc);
    d1.free(alloc); // no-op free

    const usage = Event{ .data = .{ .usage = .{ .in_tok = 5 } } };
    const d2 = try usage.dupe(alloc);
    try std.testing.expectEqual(@as(u64, 5), d2.data.usage.in_tok);
    d2.free(alloc);

    const stop = Event{ .data = .{ .stop = .{ .reason = .done } } };
    const d3 = try stop.dupe(alloc);
    try std.testing.expectEqual(Event.StopReason.done, d3.data.stop.reason);
    d3.free(alloc);
}

// Property: encode/decode roundtrip preserves text events
test "schema property: text event roundtrip" {
    const zc = @import("zcheck");
    try zc.check(struct {
        fn prop(args: struct { ts: i64, text: zc.String }) bool {
            const alloc = std.testing.allocator;
            const ev = Event{
                .at_ms = args.ts,
                .data = .{
                    .text = .{ .text = args.text.slice() },
                },
            };
            const raw = encodeAlloc(alloc, ev) catch return true;
            defer alloc.free(raw);
            var parsed = decodeSlice(alloc, raw) catch return false;
            defer parsed.deinit();
            if (parsed.value.at_ms != args.ts) return false;
            return switch (parsed.value.data) {
                .text => |t| std.mem.eql(u8, t.text, args.text.slice()),
                else => false,
            };
        }
    }.prop, .{ .iterations = 200 });
}

// Property: encode/decode roundtrip preserves tool_call events
test "schema property: tool_call event roundtrip" {
    const zc = @import("zcheck");
    try zc.check(struct {
        fn prop(args: struct { id: zc.Id, name: zc.Id, a: zc.String }) bool {
            const alloc = std.testing.allocator;
            const ev = Event{
                .at_ms = 100,
                .data = .{
                    .tool_call = .{
                        .id = args.id.slice(),
                        .name = args.name.slice(),
                        .args = args.a.slice(),
                    },
                },
            };
            const raw = encodeAlloc(alloc, ev) catch return true;
            defer alloc.free(raw);
            var parsed = decodeSlice(alloc, raw) catch return false;
            defer parsed.deinit();
            return switch (parsed.value.data) {
                .tool_call => |tc| std.mem.eql(u8, tc.id, args.id.slice()) and
                    std.mem.eql(u8, tc.name, args.name.slice()) and
                    std.mem.eql(u8, tc.args, args.a.slice()),
                else => false,
            };
        }
    }.prop, .{ .iterations = 200 });
}

// Property: dupe+encode == encode (dupe preserves all data)
test "schema property: dupe preserves tool_call encode" {
    const zc = @import("zcheck");
    try zc.check(struct {
        fn prop(args: struct { id: zc.Id, name: zc.Id, a: zc.String }) bool {
            const alloc = std.testing.allocator;
            const ev = Event{
                .at_ms = 100,
                .data = .{
                    .tool_call = .{
                        .id = args.id.slice(),
                        .name = args.name.slice(),
                        .args = args.a.slice(),
                    },
                },
            };
            const d = ev.dupe(alloc) catch return true;
            defer d.free(alloc);
            const a = encodeAlloc(alloc, ev) catch return true;
            defer alloc.free(a);
            const b = encodeAlloc(alloc, d) catch return true;
            defer alloc.free(b);
            return std.mem.eql(u8, a, b);
        }
    }.prop, .{ .iterations = 200 });
}

test "schema property: tool_result event roundtrip" {
    const zc = @import("zcheck");
    try zc.check(struct {
        fn prop(args: struct { id: zc.Id, out: zc.String, is_err: bool }) bool {
            const alloc = std.testing.allocator;
            const ev = Event{
                .at_ms = 100,
                .data = .{
                    .tool_result = .{
                        .id = args.id.slice(),
                        .output = args.out.slice(),
                        .is_err = args.is_err,
                    },
                },
            };
            const raw = encodeAlloc(alloc, ev) catch return true;
            defer alloc.free(raw);
            var parsed = decodeSlice(alloc, raw) catch return false;
            defer parsed.deinit();
            return switch (parsed.value.data) {
                .tool_result => |tr| std.mem.eql(u8, tr.id, args.id.slice()) and
                    std.mem.eql(u8, tr.output, args.out.slice()) and
                    tr.is_err == args.is_err,
                else => false,
            };
        }
    }.prop, .{ .iterations = 200 });
}

test "schema property: dupe preserves tool_result encode" {
    const zc = @import("zcheck");
    try zc.check(struct {
        fn prop(args: struct { id: zc.Id, out: zc.String, is_err: bool }) bool {
            const alloc = std.testing.allocator;
            const ev = Event{
                .at_ms = 100,
                .data = .{
                    .tool_result = .{
                        .id = args.id.slice(),
                        .output = args.out.slice(),
                        .is_err = args.is_err,
                    },
                },
            };
            const dup = ev.dupe(alloc) catch return true;
            defer dup.free(alloc);
            const a = encodeAlloc(alloc, ev) catch return true;
            defer alloc.free(a);
            const b = encodeAlloc(alloc, dup) catch return true;
            defer alloc.free(b);
            return std.mem.eql(u8, a, b);
        }
    }.prop, .{ .iterations = 200 });
}

test "schema property: event encode/decode roundtrip across tags" {
    const pbt = @import("../prop_test.zig");
    const Text = pbt.Utf8(24);
    const Tag = enum {
        noop,
        prompt,
        text,
        thinking,
        tool_call,
        tool_result,
        usage,
        stop,
        err,
    };
    const Args = struct {
        at_ms: i64,
        tag: Tag,
        text: Text,
        id: pbt.Id,
        name: pbt.Id,
        out: Text,
        is_err: bool,
        in_tok: u64,
        out_tok: u64,
        tot_tok: u64,
        cache_read: u64,
        cache_write: u64,
        stop: Event.StopReason,
    };
    const Store = struct {
        a: [pbt.utf8MaxBytes(Text)]u8 = undefined,
        id: [pbt.Id.MAX_LEN]u8 = undefined,
        name: [pbt.Id.MAX_LEN]u8 = undefined,

        fn keepId(self: *@This(), id: pbt.Id) []const u8 {
            const raw = id.slice();
            @memcpy(self.id[0..raw.len], raw);
            return self.id[0..raw.len];
        }

        fn keepName(self: *@This(), name: pbt.Id) []const u8 {
            const raw = name.slice();
            @memcpy(self.name[0..raw.len], raw);
            return self.name[0..raw.len];
        }
    };

    const T = struct {
        fn build(args: Args, store: *Store) Event {
            return .{
                .at_ms = args.at_ms,
                .data = switch (args.tag) {
                    .noop => .{
                        .noop = {},
                    },
                    .prompt => .{
                        .prompt = .{ .text = pbt.utf8Slice(args.text, &store.a) },
                    },
                    .text => .{
                        .text = .{ .text = pbt.utf8Slice(args.text, &store.a) },
                    },
                    .thinking => .{
                        .thinking = .{ .text = pbt.utf8Slice(args.text, &store.a) },
                    },
                    .tool_call => .{
                        .tool_call = .{
                            .id = store.keepId(args.id),
                            .name = store.keepName(args.name),
                            .args = pbt.utf8Slice(args.text, &store.a),
                        },
                    },
                    .tool_result => .{
                        .tool_result = .{
                            .id = store.keepId(args.id),
                            .output = pbt.utf8Slice(args.out, &store.a),
                            .is_err = args.is_err,
                        },
                    },
                    .usage => .{
                        .usage = .{
                            .in_tok = args.in_tok,
                            .out_tok = args.out_tok,
                            .tot_tok = args.tot_tok,
                            .cache_read = args.cache_read,
                            .cache_write = args.cache_write,
                        },
                    },
                    .stop => .{
                        .stop = .{ .reason = args.stop },
                    },
                    .err => .{
                        .err = .{ .text = pbt.utf8Slice(args.text, &store.a) },
                    },
                },
            };
        }

        fn prop(args: Args) bool {
            const alloc = std.testing.allocator;
            var store: Store = .{};
            const ev = build(args, &store);
            const raw = encodeAlloc(alloc, ev) catch return false;
            defer alloc.free(raw);
            var parsed = decodeSlice(alloc, raw) catch return false;
            defer parsed.deinit();
            const got = encodeAlloc(alloc, parsed.value) catch return false;
            defer alloc.free(got);
            return std.mem.eql(u8, raw, got);
        }
    };

    try pbt.run(T.prop, .{
        .iterations = 200,
        .use_default_values = false,
    });
}

test "fuzz decodeSlice survives arbitrary bytes" {
    try std.testing.fuzz({}, struct {
        fn f(_: void, smith: *std.testing.Smith) anyerror!void {
            const input = smith.in orelse "";
            const alloc = std.testing.allocator;
            var parsed = decodeSlice(alloc, input) catch return;
            parsed.deinit();
        }
    }.f, .{ .corpus = &.{
        "{\"version\":1,\"at_ms\":0,\"data\":{\"noop\":{}}}",
        "{\"version\":1,\"at_ms\":1,\"data\":{\"text\":{\"text\":\"hi\"}}}",
        "",
        "{}",
        "{\"version\":99}",
        "\xff\xfe\x00\x01",
    } });
}

test "schema property: Event.dupe preserves encode across tags" {
    const pbt = @import("../prop_test.zig");
    const Text = pbt.Utf8(24);
    const Tag = enum {
        noop,
        prompt,
        text,
        thinking,
        tool_call,
        tool_result,
        usage,
        stop,
        err,
    };
    const Args = struct {
        at_ms: i64,
        tag: Tag,
        text: Text,
        id: pbt.Id,
        name: pbt.Id,
        out: Text,
        is_err: bool,
        in_tok: u64,
        out_tok: u64,
        tot_tok: u64,
        cache_read: u64,
        cache_write: u64,
        stop: Event.StopReason,
    };
    const Store = struct {
        a: [pbt.utf8MaxBytes(Text)]u8 = undefined,
        id: [pbt.Id.MAX_LEN]u8 = undefined,
        name: [pbt.Id.MAX_LEN]u8 = undefined,

        fn keepId(self: *@This(), id: pbt.Id) []const u8 {
            const raw = id.slice();
            @memcpy(self.id[0..raw.len], raw);
            return self.id[0..raw.len];
        }

        fn keepName(self: *@This(), name: pbt.Id) []const u8 {
            const raw = name.slice();
            @memcpy(self.name[0..raw.len], raw);
            return self.name[0..raw.len];
        }
    };

    const T = struct {
        fn build(args: Args, store: *Store) Event {
            return .{
                .at_ms = args.at_ms,
                .data = switch (args.tag) {
                    .noop => .{
                        .noop = {},
                    },
                    .prompt => .{
                        .prompt = .{ .text = pbt.utf8Slice(args.text, &store.a) },
                    },
                    .text => .{
                        .text = .{ .text = pbt.utf8Slice(args.text, &store.a) },
                    },
                    .thinking => .{
                        .thinking = .{ .text = pbt.utf8Slice(args.text, &store.a) },
                    },
                    .tool_call => .{
                        .tool_call = .{
                            .id = store.keepId(args.id),
                            .name = store.keepName(args.name),
                            .args = pbt.utf8Slice(args.text, &store.a),
                        },
                    },
                    .tool_result => .{
                        .tool_result = .{
                            .id = store.keepId(args.id),
                            .output = pbt.utf8Slice(args.out, &store.a),
                            .is_err = args.is_err,
                        },
                    },
                    .usage => .{
                        .usage = .{
                            .in_tok = args.in_tok,
                            .out_tok = args.out_tok,
                            .tot_tok = args.tot_tok,
                            .cache_read = args.cache_read,
                            .cache_write = args.cache_write,
                        },
                    },
                    .stop => .{
                        .stop = .{ .reason = args.stop },
                    },
                    .err => .{
                        .err = .{ .text = pbt.utf8Slice(args.text, &store.a) },
                    },
                },
            };
        }

        fn prop(args: Args) bool {
            const alloc = std.testing.allocator;
            var store: Store = .{};
            const ev = build(args, &store);
            const raw = encodeAlloc(alloc, ev) catch return false;
            defer alloc.free(raw);
            const dup = ev.dupe(alloc) catch return false;
            defer dup.free(alloc);
            const got = encodeAlloc(alloc, dup) catch return false;
            defer alloc.free(got);
            return std.mem.eql(u8, raw, got);
        }
    };

    try pbt.run(T.prop, .{
        .iterations = 200,
        .use_default_values = false,
    });
}
