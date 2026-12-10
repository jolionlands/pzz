//! Row P20, part A (`P20-A`): `/subagents` and `/subagents-fleet` with a
//! keyboard, native.
//!
//! `src/modes/tui/subagents_panel.zig` and `subagents_fleet.zig` are the
//! package's dialogs and its inspector. This file is what the package's
//! handlers do with them:
//!
//!   * `/subagents` is `openSubagentsAdmin` (`src/slash/subagents-admin.js:380-452`):
//!     pick an agent, pick an action, then pick a model, pick a thinking
//!     level or edit the system prompt, and write the answer into the agent's
//!     definition file (`saveAgentModel`, `saveAgentThinking`,
//!     `saveAgentSystemPrompt`, `:286-363`);
//!   * `/subagents-fleet` is `showFleet` (`slash-commands.js:575-591`): the
//!     inspector over the run's jobs, with the package's steer and stop.
//!
//! A run with no keyboard keeps the text answers of `subagents_cmds.zig`.
//!
//! Where pz writes a definition file it edits the one line (or the body) the
//! choice changes, and leaves every other line as it is. The package writes
//! the whole file back through `serializeAgent`, which re-emits the fields it
//! knows in its own order; pz's definition reader does not hold all of them,
//! so a rewrite would drop what it does not hold.
const std = @import("std");
const iog = @import("iog");
const cmds = @import("subagents_cmds.zig");
const subagents = @import("../core/subagents.zig");
const panel_mod = @import("../modes/tui/subagents_panel.zig");
const fleet_mod = @import("../modes/tui/subagents_fleet.zig");
const advisor = @import("../core/tools/plugins/advisor.zig");

const Allocator = std.mem.Allocator;
const Ctx = cmds.Ctx;
const Agent = cmds.Agent;
const Panel = panel_mod.Panel;

pub const Start = union(enum) {
    /// The package answered with text (nothing to pick from).
    text: cmds.Reply,
    /// A panel to put on the screen.
    panel: *Panel,
};

/// The panel a command opens, or null for a command that has none.
pub fn open(alloc: Allocator, ctx: Ctx, kind: cmds.Command, arg: []const u8) cmds.ExecError!?Start {
    return switch (kind) {
        .subagents => try openAdmin(alloc, ctx, arg),
        .subagents_fleet => try openFleet(alloc, ctx),
        else => null,
    };
}

// ---------------------------------------------------------------------------
// /subagents
// ---------------------------------------------------------------------------

const inherit_model = "Default / inherit session model";
const inherit_thinking = "Default / inherit session thinking";

const action_model = "Change model";
const action_thinking = "Change thinking level";
const action_prompt = "Edit system prompt";
const action_details = "Show details";
const action_done = "Done";

const Stage = enum { pick_agent, pick_duplicate, action, model, thinking, prompt };
const Action = enum { model, thinking, prompt, details, done };

const Admin = struct {
    alloc: Allocator,
    arena: std.heap.ArenaAllocator,
    ctx: Ctx,
    /// The agents the list that is open stands for, by row.
    choices: []const Agent = &.{},
    chosen: ?Agent = null,
    stage: Stage = .pick_agent,

    fn destroy(context: *anyopaque) void {
        const self: *Admin = @ptrCast(@alignCast(context));
        const alloc = self.alloc;
        self.arena.deinit();
        alloc.destroy(self);
    }

    fn answered(context: *anyopaque, panel: *Panel, answer: panel_mod.Answer) void {
        const self: *Admin = @ptrCast(@alignCast(context));
        self.step(panel, answer) catch |err| {
            const name = if (self.chosen) |agent| agent.name else "subagent";
            const message = std.fmt.allocPrint(self.arena.allocator(), "Failed to update '{s}': {s}", .{ name, @errorName(err) }) catch "Failed to update the subagent.";
            panel.say(message) catch {};
            panel.finish();
        };
    }

    fn a(self: *Admin) Allocator {
        return self.arena.allocator();
    }

    /// `agentLabel` (`subagents-admin.js:29-32`).
    fn label(self: *Admin, agent: Agent) Allocator.Error![]const u8 {
        const model = if (agent.hasModel()) try std.fmt.allocPrint(self.a(), " \u{00B7} {s}", .{agent.model.?}) else "";
        return std.fmt.allocPrint(self.a(), "{s} [{s}]{s} \u{2014} {s}", .{ agent.name, agent.source.label(), model, agent.description });
    }

    /// `agentChoices` (`:33-42`): a label two agents share gets the file path.
    fn items(self: *Admin, agents: []const Agent) Allocator.Error![]const panel_mod.Item {
        const labels = try self.a().alloc([]const u8, agents.len);
        for (agents, 0..) |agent, i| labels[i] = try self.label(agent);
        const out = try self.a().alloc(panel_mod.Item, agents.len);
        for (agents, 0..) |agent, i| {
            var shared: usize = 0;
            for (labels) |other| {
                if (std.mem.eql(u8, other, labels[i])) shared += 1;
            }
            const text = if (shared == 1) labels[i] else try std.fmt.allocPrint(self.a(), "{s} \u{00B7} {s}", .{ labels[i], agent.file_path });
            out[i] = .{ .value = try std.fmt.allocPrint(self.a(), "{d}", .{i}), .label = text };
        }
        return out;
    }

    /// `metadataSummary` (`:337-343`).
    fn summary(self: *Admin, agent: Agent) Allocator.Error![]const u8 {
        const thinking = if (agent.thinking_off) "off" else agent.thinking orelse "default / inherit";
        return std.fmt.allocPrint(self.a(), "Source: {s} \u{00B7} Model: {s} \u{00B7} Thinking: {s}", .{ agent.source.label(), agent.modelOrInherit(), thinking });
    }

    fn pickAgent(self: *Admin, panel: *Panel, agents: []const Agent, title: []const u8, stage: Stage) !void {
        self.choices = agents;
        self.stage = stage;
        try panel.openPick(title, null, try self.items(agents));
    }

    /// What the agent chosen is asked: the menu, or the action the second
    /// word of the arguments names (`:401-413`).
    fn chosenAgent(self: *Admin, panel: *Panel, requested_action: []const u8) !void {
        const agent = self.chosen.?;
        var lower_buf: [32]u8 = undefined;
        const lower = std.ascii.lowerString(&lower_buf, requested_action[0..@min(requested_action.len, lower_buf.len)]);
        if (std.mem.eql(u8, lower, "model")) return self.perform(panel, .model);
        if (std.mem.eql(u8, lower, "thinking")) return self.perform(panel, .thinking);
        if (std.mem.eql(u8, lower, "prompt") or std.mem.eql(u8, lower, "system-prompt") or std.mem.eql(u8, lower, "edit")) return self.perform(panel, .prompt);
        if (std.mem.eql(u8, lower, "details") or std.mem.eql(u8, lower, "info")) return self.perform(panel, .details);
        self.stage = .action;
        const title = try std.fmt.allocPrint(self.a(), "Administer {s}\n{s}", .{ agent.name, try self.summary(agent) });
        try panel.openMenu(title, &.{ action_model, action_thinking, action_prompt, action_details, action_done });
    }

    fn perform(self: *Admin, panel: *Panel, action: Action) !void {
        const agent = self.chosen.?;
        switch (action) {
            .model => try self.openModels(panel, agent),
            .thinking => try self.openThinking(panel, agent),
            .prompt => {
                self.stage = .prompt;
                try panel.openEdit(try std.fmt.allocPrint(self.a(), "Edit '{s}' system prompt", .{agent.name}), agent.body);
            },
            .details => {
                // Full metadata is opt-in (`:442-445`).
                const reply = try cmds.metadata(self.ctx, agent);
                try panel.say(reply.text);
                panel.finish();
            },
            .done => panel.finish(),
        }
    }

    // ---- the model

    /// `chooseModel` (`:215-230`).
    fn openModels(self: *Admin, panel: *Panel, agent: Agent) !void {
        var list: std.ArrayListUnmanaged(panel_mod.Item) = .empty;
        const has_model = agent.hasModel();
        try list.append(self.a(), .{ .value = inherit_model, .label = inherit_model, .current = !has_model });
        const registry = try self.registryModels();
        if (has_model) {
            var known = false;
            for (registry) |entry| {
                if (std.mem.eql(u8, entry.full, agent.model.?)) known = true;
            }
            if (!known) try list.append(self.a(), .{ .value = agent.model.?, .label = agent.model.?, .current = true });
        }
        for (registry) |entry| {
            try list.append(self.a(), .{
                .value = entry.full,
                .label = entry.id,
                .badge = if (entry.provider.len == 0) null else entry.provider,
                .current = has_model and std.mem.eql(u8, entry.full, agent.model.?),
            });
        }
        self.stage = .model;
        const current = if (has_model) agent.model.? else inherit_model;
        try panel.openPick(try std.fmt.allocPrint(self.a(), "Select model for {s}", .{agent.name}), current, list.items);
    }

    const RegistryModel = struct { provider: []const u8, id: []const u8, full: []const u8 };

    /// `ctx.modelRegistry.getAvailable()`: the registry's models, each as
    /// `provider/id`; a built-in model keeps its bare id.
    fn registryModels(self: *Admin) ![]const RegistryModel {
        var out: std.ArrayListUnmanaged(RegistryModel) = .empty;
        for (self.ctx.model_infos) |info| try out.append(self.a(), .{ .provider = info.provider, .id = info.id, .full = try fullId(self.a(), info) });
        if (self.ctx.model_infos.len == 0) {
            for (self.ctx.models) |ref| {
                if (std.mem.indexOfScalar(u8, ref, '/')) |slash| {
                    try out.append(self.a(), .{ .provider = ref[0..slash], .id = ref[slash + 1 ..], .full = ref });
                } else try out.append(self.a(), .{ .provider = "", .id = ref, .full = ref });
            }
        }
        return out.items;
    }

    // ---- the thinking level

    fn splitThinkingSuffix(model: []const u8) []const u8 {
        const colon = std.mem.lastIndexOfScalar(u8, model, ':') orelse return model;
        const suffix = model[colon + 1 ..];
        for (cmds.thinking_levels) |level| {
            if (std.mem.eql(u8, level, suffix)) return model[0..colon];
        }
        return model;
    }

    /// `findModelInfo` (`model-info.js:60-72`).
    fn findInfo(self: *Admin, model: ?[]const u8, preferred_provider: ?[]const u8) ?cmds.ModelInfo {
        const name = splitThinkingSuffix(model orelse return null);
        var by_id: ?cmds.ModelInfo = null;
        var ambiguous = false;
        for (self.ctx.model_infos) |info| {
            const full = fullId(self.a(), info) catch continue;
            if (std.mem.eql(u8, full, name)) return info;
            if (std.mem.eql(u8, info.id, name)) {
                if (preferred_provider) |provider| {
                    if (std.mem.eql(u8, info.provider, provider)) return info;
                }
                if (by_id != null) ambiguous = true;
                by_id = info;
            }
        }
        return if (ambiguous) null else by_id;
    }

    /// `getSupportedThinkingLevels` (`model-info.js:87-103`).
    fn supported(self: *Admin, info: ?cmds.ModelInfo) ![]const []const u8 {
        var out: std.ArrayListUnmanaged([]const u8) = .empty;
        const model = info orelse {
            for (cmds.thinking_levels[0 .. cmds.thinking_levels.len - 1]) |level| try out.append(self.a(), level);
            return out.items;
        };
        if (model.reasoning) |reasoning| {
            if (!reasoning) {
                try out.append(self.a(), "off");
                return out.items;
            }
        }
        const levels = model.levels orelse {
            for (cmds.thinking_levels[0 .. cmds.thinking_levels.len - 1]) |level| try out.append(self.a(), level);
            return out.items;
        };
        for (cmds.thinking_levels, 0..) |level, i| {
            if (levels[i]) try out.append(self.a(), level);
        }
        return out.items;
    }

    /// `chooseThinking` (`:231-250`).
    fn openThinking(self: *Admin, panel: *Panel, agent: Agent) !void {
        const effective: ?[]const u8 = if (agent.hasModel()) agent.model.? else self.ctx.current_model;
        const preferred: ?[]const u8 = if (self.ctx.current_model) |current| (if (std.mem.indexOfScalar(u8, current, '/')) |slash| current[0..slash] else null) else null;
        const levels = try self.supported(self.findInfo(effective, preferred));
        const current: []const u8 = if (agent.thinking_off) "off" else agent.thinking orelse inherit_thinking;
        var values: std.ArrayListUnmanaged([]const u8) = .empty;
        try values.append(self.a(), inherit_thinking);
        var present = std.mem.eql(u8, current, inherit_thinking);
        for (levels) |level| {
            if (std.mem.eql(u8, level, current)) present = true;
        }
        if (!present) try values.append(self.a(), current);
        try values.appendSlice(self.a(), levels);
        const note = if (agent.hasModel())
            try std.fmt.allocPrint(self.a(), "Model: {s}", .{agent.model.?})
        else if (effective) |model|
            try std.fmt.allocPrint(self.a(), "Session model: {s}", .{model})
        else
            "Model: default / inherit";
        const rows = try self.a().alloc(panel_mod.Item, values.items.len);
        for (values.items, 0..) |value, i| rows[i] = .{ .value = value, .label = value, .current = std.mem.eql(u8, value, current) };
        self.stage = .thinking;
        try panel.openPick(
            try std.fmt.allocPrint(self.a(), "Select thinking level for {s}", .{agent.name}),
            try std.fmt.allocPrint(self.a(), "{s} \u{00B7} {s}", .{ note, current }),
            rows,
        );
    }

    // ---- the answers

    fn step(self: *Admin, panel: *Panel, answer: panel_mod.Answer) !void {
        switch (answer) {
            .cancelled => panel.finish(),
            .chosen => |value| switch (self.stage) {
                .pick_agent, .pick_duplicate => {
                    const index = std.fmt.parseInt(usize, value, 10) catch return panel.finish();
                    if (index >= self.choices.len) return panel.finish();
                    self.chosen = self.choices[index];
                    try self.chosenAgent(panel, "");
                },
                .action => {
                    if (std.mem.eql(u8, value, action_model)) return self.perform(panel, .model);
                    if (std.mem.eql(u8, value, action_thinking)) return self.perform(panel, .thinking);
                    if (std.mem.eql(u8, value, action_prompt)) return self.perform(panel, .prompt);
                    if (std.mem.eql(u8, value, action_details)) return self.perform(panel, .details);
                    return self.perform(panel, .done);
                },
                .model => {
                    const agent = self.chosen.?;
                    const model: ?[]const u8 = if (std.mem.eql(u8, value, inherit_model)) null else value;
                    try panel.say(try saveField(self.a(), agent, "model", model, &model_anchors));
                    panel.finish();
                },
                .thinking => {
                    const agent = self.chosen.?;
                    const level: ?[]const u8 = if (std.mem.eql(u8, value, inherit_thinking)) null else value;
                    try panel.say(try saveField(self.a(), agent, "thinking", level, &thinking_anchors));
                    panel.finish();
                },
                .prompt => panel.finish(),
            },
            .submitted => |text| {
                const agent = self.chosen.?;
                try panel.say(try savePrompt(self.a(), agent, text));
                panel.finish();
            },
        }
    }
};

/// `provider/id`, or the bare id of a built-in model.
fn fullId(a: Allocator, info: cmds.ModelInfo) Allocator.Error![]const u8 {
    if (info.provider.len == 0) return info.id;
    return std.fmt.allocPrint(a, "{s}/{s}", .{ info.provider, info.id });
}

/// `openSubagentsAdmin` (`subagents-admin.js:380-452`).
fn openAdmin(alloc: Allocator, ctx: Ctx, arg: []const u8) cmds.ExecError!Start {
    var text_ctx = ctx;
    text_ctx.has_ui = false;
    const admin = try alloc.create(Admin);
    admin.* = .{ .alloc = alloc, .arena = std.heap.ArenaAllocator.init(alloc), .ctx = ctx };
    var handed_over = false;
    defer if (!handed_over) Admin.destroy(admin);
    admin.ctx.alloc = admin.arena.allocator();
    admin.ctx.has_ui = true;
    const a = admin.a();
    // The panel outlives the command, so it keeps its own copy of what the
    // run lent the command: the registry may be rebuilt under it.
    const infos = try a.alloc(cmds.ModelInfo, ctx.model_infos.len);
    for (ctx.model_infos, 0..) |info, i| infos[i] = .{ .provider = try a.dupe(u8, info.provider), .id = try a.dupe(u8, info.id), .reasoning = info.reasoning, .levels = info.levels };
    admin.ctx.model_infos = infos;
    const refs = try a.alloc([]const u8, ctx.models.len);
    for (ctx.models, 0..) |ref, i| refs[i] = try a.dupe(u8, ref);
    admin.ctx.models = refs;
    if (ctx.current_model) |current| admin.ctx.current_model = try a.dupe(u8, current);
    admin.ctx.cwd = try a.dupe(u8, ctx.cwd);
    if (ctx.agent_dir) |dir| admin.ctx.agent_dir = try a.dupe(u8, dir);

    const found = try cmds.discover(admin.ctx);
    var visible: std.ArrayListUnmanaged(Agent) = .empty;
    for (found.agents) |agent| {
        if (!agent.disabled) try visible.append(a, agent);
    }
    // Nothing to pick from, or an unknown name: the package's text.
    var word_iter = std.mem.tokenizeAny(u8, arg, " \t\r\n");
    const requested = word_iter.next() orelse "";
    const requested_action = word_iter.next() orelse "";
    if (visible.items.len == 0) return .{ .text = try cmds.execute(text_ctx, .subagents, arg) };

    var matches: std.ArrayListUnmanaged(Agent) = .empty;
    if (requested.len != 0) {
        for (visible.items) |agent| {
            if (std.mem.eql(u8, agent.name, requested)) try matches.append(a, agent);
        }
        if (matches.items.len == 0) return .{ .text = try cmds.execute(text_ctx, .subagents, arg) };
    }

    const panel = try Panel.create(alloc, .{
        .context = admin,
        .answered = Admin.answered,
        .destroy = Admin.destroy,
    });
    handed_over = true;
    errdefer panel.deinit();
    if (requested.len == 0) {
        try admin.pickAgent(panel, visible.items, "Select subagent", .pick_agent);
    } else if (matches.items.len == 1) {
        admin.chosen = matches.items[0];
        try admin.chosenAgent(panel, requested_action);
    } else {
        const title = try std.fmt.allocPrint(a, "Multiple subagents named '{s}'", .{requested});
        try admin.pickAgent(panel, matches.items, title, .pick_duplicate);
    }
    return .{ .panel = panel };
}

// ---------------------------------------------------------------------------
// The definition file
// ---------------------------------------------------------------------------

/// The keys the package's serializer writes before `model`
/// (`agent-serializer.js:56-81`), and before `thinking`.
const model_anchors = [_][]const u8{ "name", "package", "description", "advertise", "alias", "aliases", "tools", "excludeTools", "allowNestedSubagents", "allowedAgents" };
const thinking_anchors = model_anchors ++ [_][]const u8{ "model", "fast" };

const Split = struct {
    /// The bytes up to and including the opening `---` line.
    open_end: usize,
    /// Where the closing `---` line starts, and where the line after it does.
    close_start: usize,
    close_end: usize,
    newline: []const u8,
};

fn splitFrontmatter(content: []const u8) ?Split {
    const newline: []const u8 = if (std.mem.startsWith(u8, content, "---\r\n")) "\r\n" else if (std.mem.startsWith(u8, content, "---\n")) "\n" else return null;
    const open_end = 3 + newline.len;
    var pos = open_end;
    while (pos <= content.len) {
        const line_end = std.mem.indexOfScalarPos(u8, content, pos, '\n') orelse content.len;
        const line = std.mem.trimEnd(u8, content[pos..line_end], "\r");
        if (std.mem.eql(u8, line, "---")) {
            return .{ .open_end = open_end, .close_start = pos, .close_end = @min(content.len, line_end + 1), .newline = newline };
        }
        if (line_end >= content.len) break;
        pos = line_end + 1;
    }
    return null;
}

fn lineKey(line: []const u8) ?[]const u8 {
    if (line.len == 0 or line[0] == ' ' or line[0] == '\t' or line[0] == '#') return null;
    const colon = std.mem.indexOfScalar(u8, line, ':') orelse return null;
    return std.mem.trim(u8, line[0..colon], " \t");
}

/// `content` with `key` set to `value` (a line `key: value`) or removed.
fn withField(a: Allocator, content: []const u8, key: []const u8, value: ?[]const u8, anchors: []const []const u8, name: []const u8, description: []const u8) Allocator.Error![]u8 {
    const split = splitFrontmatter(content) orelse {
        // A definition with no frontmatter gets one, the way the package's
        // serializer always writes one.
        var out: std.ArrayListUnmanaged(u8) = .empty;
        try out.print(a, "---\nname: {s}\ndescription: {s}\n", .{ name, description });
        if (value) |v| try out.print(a, "{s}: {s}\n", .{ key, v });
        try out.print(a, "---\n\n{s}", .{content});
        return out.toOwnedSlice(a);
    };
    const front = content[split.open_end..split.close_start];
    var lines: std.ArrayListUnmanaged([]const u8) = .empty;
    var iter = std.mem.splitScalar(u8, front, '\n');
    while (iter.next()) |line| {
        // The split leaves an empty tail after the last newline.
        try lines.append(a, std.mem.trimEnd(u8, line, "\r"));
    }
    if (lines.items.len > 0 and lines.items[lines.items.len - 1].len == 0) _ = lines.pop();

    var out_lines: std.ArrayListUnmanaged([]const u8) = .empty;
    var replaced = false;
    // Where a new line goes: after the last key the serializer writes before
    // it, with the continuation lines of that key.
    var insert_at: ?usize = null;
    var in_anchor = false;
    var best_rank: ?usize = null;
    var i: usize = 0;
    while (i < lines.items.len) : (i += 1) {
        const line = lines.items[i];
        const continuation = line.len > 0 and (line[0] == ' ' or line[0] == '\t');
        const line_key = lineKey(line);
        if (line_key != null and std.mem.eql(u8, line_key.?, key)) {
            // A field is replaced with its continuation lines (a block value).
            var j = i + 1;
            while (j < lines.items.len and lines.items[j].len > 0 and (lines.items[j][0] == ' ' or lines.items[j][0] == '\t')) j += 1;
            if (value) |v| try out_lines.append(a, try std.fmt.allocPrint(a, "{s}: {s}", .{ key, v }));
            replaced = true;
            i = j - 1;
            continue;
        }
        try out_lines.append(a, line);
        if (continuation) {
            if (in_anchor) insert_at = out_lines.items.len;
        } else {
            in_anchor = false;
            if (line_key) |k| {
                // The key the serializer writes last before this one wins.
                for (anchors, 0..) |anchor, rank| {
                    if (std.mem.eql(u8, k, anchor) and (best_rank == null or rank >= best_rank.?)) {
                        in_anchor = true;
                        best_rank = rank;
                        insert_at = out_lines.items.len;
                    }
                }
            }
        }
    }
    if (!replaced) {
        if (value) |v| {
            const line = try std.fmt.allocPrint(a, "{s}: {s}", .{ key, v });
            try out_lines.insert(a, insert_at orelse out_lines.items.len, line);
        }
    }
    var out: std.ArrayListUnmanaged(u8) = .empty;
    try out.appendSlice(a, content[0..split.open_end]);
    for (out_lines.items) |line| {
        try out.appendSlice(a, line);
        try out.appendSlice(a, split.newline);
    }
    try out.appendSlice(a, content[split.close_start..]);
    return out.toOwnedSlice(a);
}

fn readAll(a: Allocator, path: []const u8) ?[]u8 {
    const file = iog.openFileAbsolute(path, .{ .mode = .read_only }) catch return null;
    defer iog.close(file);
    return iog.readFileAllocHandle(a, file, 4 * 1024 * 1024) catch null;
}

fn writeAll(path: []const u8, bytes: []const u8) !void {
    const file = try iog.createFileAbsolute(path, .{ .truncate = true });
    defer iog.close(file);
    try iog.fileWriteAll(file, bytes);
}

/// `saveAgentModel` / `saveAgentThinking` (`subagents-admin.js:286-335`): the
/// text the package sends after it wrote the field.
fn saveField(a: Allocator, agent: Agent, key: []const u8, value: ?[]const u8, anchors: []const []const u8) ![]const u8 {
    const content = readAll(a, agent.file_path) orelse return error.FileNotFound;
    const next = try withField(a, content, key, value, anchors, agent.name, agent.description);
    try writeAll(agent.file_path, next);
    if (value) |v| return std.fmt.allocPrint(a, "Updated '{s}' {s} to '{s}' in {s}.", .{ agent.name, key, v, agent.file_path });
    return std.fmt.allocPrint(a, "Cleared '{s}' {s} in {s}.", .{ agent.name, key, agent.file_path });
}

/// `editSystemPrompt` and `saveAgentSystemPrompt` (`:344-379`).
fn savePrompt(a: Allocator, agent: Agent, edited: []const u8) ![]const u8 {
    const next_prompt = std.mem.trimEnd(u8, edited, " \t\r\n");
    if (std.mem.eql(u8, next_prompt, std.mem.trimEnd(u8, agent.body, " \t\r\n"))) {
        return std.fmt.allocPrint(a, "System prompt for '{s}' left unchanged.", .{agent.name});
    }
    const content = readAll(a, agent.file_path) orelse return error.FileNotFound;
    var out: std.ArrayListUnmanaged(u8) = .empty;
    if (splitFrontmatter(content)) |split| {
        try out.appendSlice(a, content[0..split.close_end]);
        if (!std.mem.endsWith(u8, out.items, "\n")) try out.appendSlice(a, split.newline);
        try out.appendSlice(a, split.newline);
    } else {
        try out.print(a, "---\nname: {s}\ndescription: {s}\n---\n\n", .{ agent.name, agent.description });
    }
    try out.appendSlice(a, next_prompt);
    try out.append(a, '\n');
    try writeAll(agent.file_path, out.items);
    return std.fmt.allocPrint(a, "Updated '{s}' system prompt in {s}.", .{ agent.name, agent.file_path });
}

// ---------------------------------------------------------------------------
// /subagents-fleet
// ---------------------------------------------------------------------------

const FleetCtx = struct {
    alloc: Allocator,
    run: ?*subagents.Run,

    fn destroy(context: *anyopaque) void {
        const self: *FleetCtx = @ptrCast(@alignCast(context));
        const alloc = self.alloc;
        alloc.destroy(self);
    }
};

/// `MAX_RECENT_ASYNC_RUNS` (`fleet.js:25`).
const max_recent_runs: usize = 20;

/// The package's state word for a job (`complete`, `failed`, `stopped`).
fn stateWord(state: subagents.JobState) []const u8 {
    return switch (state) {
        .running => "running",
        .done => "complete",
        .err => "failed",
        .canceled => "stopped",
    };
}

fn jobUpdatedMs(job: *const subagents.Job) i64 {
    return job.ended_ms orelse job.started_ms;
}

fn startedBefore(_: void, left: *subagents.Job, right: *subagents.Job) bool {
    if (left.started_ms != right.started_ms) return left.started_ms < right.started_ms;
    return std.mem.lessThan(u8, left.id, right.id);
}

fn updatedAfter(_: void, left: *subagents.Job, right: *subagents.Job) bool {
    return jobUpdatedMs(left) > jobUpdatedMs(right);
}

/// `formatModelThinking` (`formatters.js:33-44`) for a model with no
/// thinking level: the model's name after its provider.
fn displayModel(model: []const u8) []const u8 {
    const slash = std.mem.lastIndexOfScalar(u8, model, '/') orelse return model;
    return model[slash + 1 ..];
}

fn isoMs(a: Allocator, ms: i64) Allocator.Error![]const u8 {
    return advisor.isoTimestamp(a, ms);
}

/// The last `count` non-blank lines of `text`.
fn tailLines(a: Allocator, text: []const u8, count: usize, keep_blank: bool) Allocator.Error![]const []const u8 {
    var all: std.ArrayListUnmanaged([]const u8) = .empty;
    var iter = std.mem.splitScalar(u8, text, '\n');
    while (iter.next()) |raw| {
        const line = std.mem.trimEnd(u8, raw, "\r");
        if (!keep_blank and std.mem.trim(u8, line, " \t").len == 0) continue;
        try all.append(a, line);
    }
    // A trailing newline leaves one empty line that is not content.
    if (keep_blank and all.items.len > 0 and all.items[all.items.len - 1].len == 0) _ = all.pop();
    const from = all.items.len -| count;
    return all.items[from..];
}

fn oneLine(a: Allocator, text: []const u8, limit: usize) Allocator.Error![]const u8 {
    var out: std.ArrayListUnmanaged(u8) = .empty;
    var in_space = true;
    for (text) |c| {
        if (c == ' ' or c == '\t' or c == '\r' or c == '\n') {
            if (!in_space) try out.append(a, ' ');
            in_space = true;
        } else {
            try out.append(a, c);
            in_space = false;
        }
    }
    const trimmed = std.mem.trimEnd(u8, out.items, " ");
    const cut = @import("../modes/tui/subagents_ui.zig").prefixFitting(trimmed, limit);
    if (cut < trimmed.len) return std.fmt.allocPrint(a, "{s}\u{2026}", .{trimmed[0..@max(1, cut -| 1)]});
    return trimmed;
}

/// `foregroundActiveDetail` (`fleet.js:320-350`).
fn activeDetail(a: Allocator, job: *subagents.Job) Allocator.Error![]const []const u8 {
    var out: std.ArrayListUnmanaged([]const u8) = .empty;
    try out.append(a, try std.fmt.allocPrint(a, "Run: {s}", .{job.id}));
    try out.append(a, "Source: foreground");
    try out.append(a, "State: running");
    try out.append(a, "Mode: single");
    try out.append(a, try std.fmt.allocPrint(a, "Child: 0 ({s})", .{job.agent_id}));
    if (job.model) |model| try out.append(a, try std.fmt.allocPrint(a, "Model: {s}", .{displayModel(model)}));
    try out.append(a, try std.fmt.allocPrint(a, "Task: {s}", .{try oneLine(a, job.prompt, 160)}));
    try out.append(a, try std.fmt.allocPrint(a, "Started: {s}", .{try isoMs(a, job.started_ms)}));
    try out.append(a, "");
    try out.append(a, "Transcript");
    try out.append(a, "Live foreground output remains in the expanded subagent tool result. Persisted output and session paths appear here after the child settles.");
    return out.toOwnedSlice(a);
}

/// `foregroundRecentDetail` (`fleet.js:110-133`).
fn recentDetail(a: Allocator, job: *subagents.Job) Allocator.Error![]const []const u8 {
    var out: std.ArrayListUnmanaged([]const u8) = .empty;
    try out.append(a, try std.fmt.allocPrint(a, "Run: {s}", .{job.id}));
    try out.append(a, "Source: foreground");
    try out.append(a, try std.fmt.allocPrint(a, "State: {s}", .{stateWord(job.getState())}));
    try out.append(a, "Mode: single");
    try out.append(a, try std.fmt.allocPrint(a, "Child: 0 ({s})", .{job.agent_id}));
    if (job.model) |model| try out.append(a, try std.fmt.allocPrint(a, "Model: {s}", .{displayModel(model)}));
    try out.append(a, try std.fmt.allocPrint(a, "Updated: {s}", .{try isoMs(a, jobUpdatedMs(job))}));
    if (job.saved_output_path orelse job.output_path) |path| try out.append(a, try std.fmt.allocPrint(a, "Output: {s}", .{path}));
    if (job.err_msg) |message| try out.append(a, try std.fmt.allocPrint(a, "Error: {s}", .{message}));
    if (job.output_error) |message| try out.append(a, try std.fmt.allocPrint(a, "Output warning: {s}", .{message}));
    try out.append(a, "");
    try out.append(a, "Result transcript tail");
    const text: []const u8 = if (job.result) |r| r else (job.outputCopy(a) catch "");
    const lines = try tailLines(a, text, 200, false);
    if (lines.len == 0) try out.append(a, "(no recovered output available)") else try out.appendSlice(a, lines);
    return out.toOwnedSlice(a);
}

/// `formatAsyncRunTranscript` (`fleet-view.js:540-608`) for a run pz holds:
/// the run, its state, the child, the artifacts and the tail of what the
/// child wrote.
fn backgroundDetail(a: Allocator, job: *subagents.Job) Allocator.Error![]const []const u8 {
    var out: std.ArrayListUnmanaged([]const u8) = .empty;
    const state = stateWord(job.getState());
    try out.append(a, try std.fmt.allocPrint(a, "Run: {s}", .{job.id}));
    try out.append(a, try std.fmt.allocPrint(a, "State: {s}", .{state}));
    try out.append(a, "Mode: single");
    // `stepStateLine` (`:437-450`).
    var step: std.ArrayListUnmanaged(u8) = .empty;
    try step.print(a, "Step: 0 ({s}) | {s}", .{ job.agent_id, state });
    if (job.model) |model| try step.print(a, " | {s}", .{displayModel(model)});
    // The worker writes the answer and the error before it publishes the
    // state, so they are read once the state is terminal.
    const finished = job.getState().terminal();
    if (finished) {
        if (job.err_msg) |message| try step.print(a, " | error: {s}", .{message});
    }
    try out.append(a, step.items);
    if (job.saved_output_path orelse job.output_path) |path| {
        try out.append(a, "Artifacts:");
        try out.append(a, try std.fmt.allocPrint(a, "  Output: {s}", .{path}));
    }
    const written: []const u8 = job.outputCopy(a) catch "";
    const text: []const u8 = if (written.len != 0) written else (if (finished) job.result orelse "" else "");
    const lines = try tailLines(a, text, 201, true);
    const truncated = lines.len > 200;
    const shown = if (truncated) lines[lines.len - 200 ..] else lines;
    try out.append(a, if (truncated) "Transcript tail (tail truncated):" else "Transcript tail:");
    var any = false;
    for (shown) |line| {
        if (std.mem.trim(u8, line, " \t").len != 0) any = true;
    }
    if (!any) {
        try out.append(a, "  (no transcript lines available yet)");
    } else for (shown) |line| try out.append(a, try std.fmt.allocPrint(a, "  {s}", .{line}));
    return out.toOwnedSlice(a);
}

fn fleetItem(a: Allocator, job: *subagents.Job, kind: fleet_mod.Kind) Allocator.Error!fleet_mod.Item {
    const prefix: []const u8 = switch (kind) {
        .background => "async",
        .foreground_active => "foreground-active",
        .foreground_recent => "foreground-recent",
    };
    return .{
        .key = try std.fmt.allocPrint(a, "{s}:{s}:0", .{ prefix, job.id }),
        .kind = kind,
        .run_id = try a.dupe(u8, job.id),
        .agent = try a.dupe(u8, job.agent_id),
        .state = stateWord(job.getState()),
        .detail = switch (kind) {
            .background => try backgroundDetail(a, job),
            .foreground_active => try activeDetail(a, job),
            .foreground_recent => try recentDetail(a, job),
        },
    };
}

/// `collectFleetSnapshot` (`fleet.js:137-269`): the live foreground runs, the
/// background runs (the live ones oldest first, then the newest finished
/// ones), and the finished foreground runs.
fn snapshot(context: *anyopaque, a: Allocator) anyerror![]const fleet_mod.Item {
    const self: *FleetCtx = @ptrCast(@alignCast(context));
    const run = self.run orelse return &.{};
    const jobs = try run.snapshotJobs(a);
    var live_fg: std.ArrayListUnmanaged(*subagents.Job) = .empty;
    var live_bg: std.ArrayListUnmanaged(*subagents.Job) = .empty;
    var done_bg: std.ArrayListUnmanaged(*subagents.Job) = .empty;
    var done_fg: std.ArrayListUnmanaged(*subagents.Job) = .empty;
    for (jobs) |job| {
        const finished = job.getState().terminal();
        if (job.isBackground()) {
            try (if (finished) &done_bg else &live_bg).append(a, job);
        } else {
            try (if (finished) &done_fg else &live_fg).append(a, job);
        }
    }
    std.mem.sort(*subagents.Job, live_fg.items, {}, startedBefore);
    std.mem.sort(*subagents.Job, live_bg.items, {}, startedBefore);
    std.mem.sort(*subagents.Job, done_bg.items, {}, updatedAfter);
    std.mem.sort(*subagents.Job, done_fg.items, {}, updatedAfter);
    var items: std.ArrayListUnmanaged(fleet_mod.Item) = .empty;
    for (live_fg.items) |job| try items.append(a, try fleetItem(a, job, .foreground_active));
    for (live_bg.items) |job| try items.append(a, try fleetItem(a, job, .background));
    for (done_bg.items[0..@min(done_bg.items.len, max_recent_runs)]) |job| try items.append(a, try fleetItem(a, job, .background));
    for (done_fg.items) |job| try items.append(a, try fleetItem(a, job, .foreground_recent));
    return items.toOwnedSlice(a);
}

fn fleetSteer(context: *anyopaque, a: Allocator, run_id: []const u8, message: []const u8, mode: fleet_mod.SteerMode) fleet_mod.Notice {
    _ = mode;
    const self: *FleetCtx = @ptrCast(@alignCast(context));
    const run = self.run orelse return .{ .text = "Fleet controls are unavailable in this context.", .is_error = true };
    const job = run.findJob(run_id) orelse return .{ .text = std.fmt.allocPrint(a, "No current-session async run found for '{s}'.", .{run_id}) catch "No current-session async run found.", .is_error = true };
    if (job.getState() != .running) return .{ .text = std.fmt.allocPrint(a, "Subagent run '{s}' is not running.", .{run_id}) catch "The run is not running.", .is_error = true };
    run.steer(run_id, message) catch |err| return .{ .text = std.fmt.allocPrint(a, "Subagent run '{s}' could not be steered ({s}).", .{ run_id, @errorName(err) }) catch "The run could not be steered.", .is_error = true };
    return .{ .text = std.fmt.allocPrint(a, "Steered subagent run '{s}'.", .{run_id}) catch "Steered." };
}

fn fleetStop(context: *anyopaque, a: Allocator, run_id: []const u8) fleet_mod.Notice {
    const self: *FleetCtx = @ptrCast(@alignCast(context));
    const run = self.run orelse return .{ .text = "Fleet controls are unavailable in this context.", .is_error = true };
    const job = run.findJob(run_id) orelse return .{ .text = std.fmt.allocPrint(a, "No current-session async run found for '{s}'.", .{run_id}) catch "No current-session async run found.", .is_error = true };
    if (job.getState().terminal()) return .{ .text = std.fmt.allocPrint(a, "Subagent run '{s}' is not running.", .{run_id}) catch "The run is not running.", .is_error = true };
    run.stop(run_id) catch |err| return .{ .text = std.fmt.allocPrint(a, "Subagent run '{s}' could not be stopped ({s}).", .{ run_id, @errorName(err) }) catch "The run could not be stopped.", .is_error = true };
    return .{ .text = std.fmt.allocPrint(a, "Stopped subagent run '{s}'.", .{run_id}) catch "Stopped." };
}

/// `handleInspectorAction("inspector.open")` with no inspector plugin
/// (`src/inspectors/actions.js:141`): pz has no inspector host.
fn fleetInspect(context: *anyopaque, a: Allocator, run_id: []const u8) fleet_mod.Notice {
    _ = context;
    _ = a;
    _ = run_id;
    return .{ .text = "No inspector plugin is available. Start a supported inspector host, or use inspector.command for a standalone command.", .is_error = true };
}

/// `showFleet` (`slash-commands.js:575-591`).
fn openFleet(alloc: Allocator, ctx: Ctx) cmds.Error!Start {
    const state = try alloc.create(FleetCtx);
    state.* = .{ .alloc = alloc, .run = ctx.run };
    var handed_over = false;
    defer if (!handed_over) FleetCtx.destroy(state);
    const panel = try Panel.create(alloc, null);
    errdefer panel.deinit();
    try panel.openFleet(.{
        .context = state,
        .snapshot = snapshot,
        .steer = fleetSteer,
        .stop = fleetStop,
        .inspect = fleetInspect,
        .destroy = FleetCtx.destroy,
    });
    handed_over = true;
    return .{ .panel = panel };
}

/// The models of a registry, for the pickers: each with its provider, its id
/// and what the thinking picker needs of it. The slice is the caller's; the
/// strings borrow the registry.
pub fn modelInfos(alloc: Allocator, registry: @import("../core/providers/models_json.zig").Registry) Allocator.Error![]cmds.ModelInfo {
    const out = try alloc.alloc(cmds.ModelInfo, registry.models.len);
    for (registry.models, 0..) |entry, index| {
        var info = cmds.ModelInfo{ .provider = entry.provider orelse "", .id = entry.id };
        if (entry.provider) |provider_name| {
            if (registry.providerEntry(provider_name)) |provider| {
                for (provider.models) |model| {
                    if (!std.mem.eql(u8, model.id, entry.id)) continue;
                    info.reasoning = model.reasoning;
                    if (model.thinking_level_map) |map| {
                        var levels: [cmds.thinking_levels.len]bool = undefined;
                        for (cmds.thinking_levels, 0..) |level, i| {
                            // `xhigh` and `max` need a mapped value; the other
                            // levels only need not to be mapped to null
                            // (`getSupportedThinkingLevels`).
                            levels[i] = if (std.mem.eql(u8, level, "xhigh") or std.mem.eql(u8, level, "max"))
                                map.wire(level) != null
                            else
                                !map.unsupported(level);
                        }
                        info.levels = levels;
                    }
                    break;
                }
            }
        }
        out[index] = info;
    }
    return out;
}

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

const testing = std.testing;
const rpc = @import("../core/agent.zig");
const ui = @import("../modes/tui/subagents_ui.zig");

/// A temp profile: `<root>/agent` is the profile's agent directory and
/// `<root>/project` the run's cwd.
const Fixture = struct {
    tmp: std.testing.TmpDir,
    arena: std.heap.ArenaAllocator,
    agent_dir: []const u8,
    cwd: []const u8,

    fn init() !Fixture {
        var tmp = std.testing.tmpDir(.{});
        errdefer tmp.cleanup();
        var arena = std.heap.ArenaAllocator.init(testing.allocator);
        errdefer arena.deinit();
        const arena_alloc = arena.allocator();
        const root = try iog.realpathAlloc(arena_alloc, tmp.dir, ".");
        try iog.makePath(tmp.dir, "agent/agents");
        try iog.makePath(tmp.dir, "project");
        return .{
            .tmp = tmp,
            .arena = arena,
            .agent_dir = try std.fs.path.join(arena_alloc, &.{ root, "agent" }),
            .cwd = try std.fs.path.join(arena_alloc, &.{ root, "project" }),
        };
    }

    fn deinit(self: *Fixture) void {
        self.arena.deinit();
        self.tmp.cleanup();
    }

    fn a(self: *Fixture) Allocator {
        return self.arena.allocator();
    }

    fn write(self: *Fixture, relative: []const u8, bytes: []const u8) !void {
        if (std.fs.path.dirname(relative)) |dir| try iog.makePath(self.tmp.dir, dir);
        try iog.writeFile(self.tmp.dir, relative, bytes);
    }

    fn read(self: *Fixture, relative: []const u8) ![]u8 {
        const file = try self.tmp.dir.openFile(iog.get(), relative, .{ .mode = .read_only });
        defer file.close(iog.get());
        return iog.readFileAllocHandle(self.a(), file, 1 << 20);
    }

    fn ctx(self: *Fixture) Ctx {
        return .{ .alloc = testing.allocator, .cwd = self.cwd, .agent_dir = self.agent_dir };
    }

    fn agents(self: *Fixture) !void {
        try self.write("agent/agents/worker.md",
            \\---
            \\name: worker
            \\description: Writes the change
            \\model: acme/m2
            \\tools: read, edit
            \\inheritSkills: true
            \\---
            \\You are the worker.
        );
        try self.write("agent/agents/scout.md",
            \\---
            \\description: Reads the tree
            \\---
            \\You are the scout.
        );
    }

    fn path(self: *Fixture, name: []const u8) ![]const u8 {
        return std.fs.path.join(self.a(), &.{ self.agent_dir, "agents", name });
    }
};

const model_infos = [_]cmds.ModelInfo{
    .{ .provider = "acme", .id = "m1" },
    .{ .provider = "acme", .id = "m2", .reasoning = true },
    .{ .provider = "", .id = "claude-x" },
};

fn texts(a: Allocator, panel: *Panel) ![]const []const u8 {
    const lines = try panel.linesForTest(100, 40);
    const out = try a.alloc([]const u8, lines.len);
    for (lines, 0..) |line, i| out[i] = try ui.lineText(a, line);
    return out;
}

fn expectHas(lines: []const []const u8, needle: []const u8) !void {
    for (lines) |line| {
        if (std.mem.eql(u8, line, needle)) return;
    }
    std.debug.print("no line |{s}| in:\n", .{needle});
    for (lines) |line| std.debug.print("  |{s}|\n", .{line});
    return error.TestUnexpectedResult;
}

fn sayOf(panel: *Panel, index: usize) []const u8 {
    return panel.messages.items[index];
}

test "P20-A /subagents picks an agent, offers the package's actions and shows the details" {
    // `openSubagentsAdmin` (`subagents-admin.js:380-452`).
    var fixture = try Fixture.init();
    defer fixture.deinit();
    try fixture.agents();
    const a = fixture.a();
    const start = (try open(testing.allocator, fixture.ctx(), .subagents, "")) orelse return error.TestUnexpectedResult;
    const panel = start.panel;
    defer panel.deinit();

    // "Select subagent": the agents by name, each as the package labels it.
    var lines = try texts(a, panel);
    try testing.expectEqualStrings("Select subagent", lines[2]);
    try expectHas(lines, "\u{2192} scout [user] \u{2014} Reads the tree");
    try expectHas(lines, "  worker [user] \u{00B7} acme/m2 \u{2014} Writes the change");

    // The second row, then the menu of that agent.
    _ = try panel.handleKey(.down);
    try testing.expect(!(try panel.handleKey(.enter)));
    lines = try texts(a, panel);
    try expectHas(lines, " Administer worker");
    try expectHas(lines, " Source: user \u{00B7} Model: acme/m2 \u{00B7} Thinking: default / inherit");
    try expectHas(lines, " \u{2192} Change model");
    try expectHas(lines, "   Change thinking level");
    try expectHas(lines, "   Edit system prompt");
    try expectHas(lines, "   Show details");
    try expectHas(lines, "   Done");

    // "Show details" posts the package's record, and ends the panel.
    for (0..3) |_| _ = try panel.handleKey(.down);
    try testing.expect(try panel.handleKey(.enter));
    var arena_ctx = fixture.ctx();
    arena_ctx.alloc = a;
    const want = (try cmds.metadata(arena_ctx, (try cmds.discover(arena_ctx)).agents[1])).text;
    try testing.expectEqualStrings(want, sayOf(panel, 0));
    try testing.expect(std.mem.startsWith(u8, want, "Agent: worker (user)\nPath: "));
}

test "P20-A /subagents changes a model into the definition and keeps every other line" {
    // `chooseModel` and `saveAgentModel` (`subagents-admin.js:215-230`, `:286-310`).
    var fixture = try Fixture.init();
    defer fixture.deinit();
    try fixture.agents();
    const a = fixture.a();
    var ctx = fixture.ctx();
    ctx.model_infos = &model_infos;
    ctx.current_model = "acme/m1";
    const start = (try open(testing.allocator, ctx, .subagents, "worker model")) orelse return error.TestUnexpectedResult;
    const panel = start.panel;
    defer panel.deinit();

    var lines = try texts(a, panel);
    try testing.expectEqualStrings("Select model for worker", lines[2]);
    try testing.expectEqualStrings("acme/m2", lines[3]);
    try expectHas(lines, "  Default / inherit session model");
    try expectHas(lines, "  m1 [acme]");
    try expectHas(lines, "\u{2192} m2 [acme] \u{2713}");
    try expectHas(lines, "  claude-x");

    // Up to m1, Enter: the package's message, and the definition changed in
    // that one line.
    _ = try panel.handleKey(.up);
    try testing.expect(try panel.handleKey(.enter));
    const worker = try fixture.path("worker.md");
    const want = try std.fmt.allocPrint(a, "Updated 'worker' model to 'acme/m1' in {s}.", .{worker});
    try testing.expectEqualStrings(want, sayOf(panel, 0));
    try testing.expectEqualStrings(
        "---\nname: worker\ndescription: Writes the change\nmodel: acme/m1\ntools: read, edit\ninheritSkills: true\n---\nYou are the worker.",
        try fixture.read("agent/agents/worker.md"),
    );

    // The inherit row clears the field.
    const again = (try open(testing.allocator, ctx, .subagents, "worker model")) orelse return error.TestUnexpectedResult;
    defer again.panel.deinit();
    lines = try texts(a, again.panel);
    try expectHas(lines, "  Default / inherit session model");
    // The list opens on the current model (m1), one row under the inherit row.
    _ = try again.panel.handleKey(.up);
    _ = try again.panel.handleKey(.enter);
    const cleared = try std.fmt.allocPrint(a, "Cleared 'worker' model in {s}.", .{worker});
    try testing.expectEqualStrings(cleared, sayOf(again.panel, 0));
    try testing.expectEqualStrings(
        "---\nname: worker\ndescription: Writes the change\ntools: read, edit\ninheritSkills: true\n---\nYou are the worker.",
        try fixture.read("agent/agents/worker.md"),
    );
}

test "P20-A /subagents offers the thinking levels the model supports and writes the choice" {
    // `chooseThinking` and `saveAgentThinking` (`subagents-admin.js:231-250`, `:311-335`).
    var fixture = try Fixture.init();
    defer fixture.deinit();
    try fixture.agents();
    const a = fixture.a();
    var ctx = fixture.ctx();
    ctx.model_infos = &model_infos;
    ctx.current_model = "acme/m1";
    // The session model, no map: every level but `max`.
    {
        const start = (try open(testing.allocator, ctx, .subagents, "scout thinking")) orelse return error.TestUnexpectedResult;
        const panel = start.panel;
        defer panel.deinit();
        const lines = try texts(a, panel);
        try testing.expectEqualStrings("Select thinking level for scout", lines[2]);
        try testing.expectEqualStrings("Session model: acme/m1 \u{00B7} Default / inherit session thinking", lines[3]);
        try testing.expectEqualStrings("\u{2192} Default / inherit session thinking \u{2713}", lines[7]);
        try expectHas(lines, "  off");
        try expectHas(lines, "  xhigh");
        for (lines) |line| try testing.expect(!std.mem.eql(u8, line, "  max"));
        // `high` is the fifth level after the inherit row.
        for (0..5) |_| _ = try panel.handleKey(.down);
        try testing.expect(try panel.handleKey(.enter));
        const scout = try fixture.path("scout.md");
        try testing.expectEqualStrings(try std.fmt.allocPrint(a, "Updated 'scout' thinking to 'high' in {s}.", .{scout}), sayOf(panel, 0));
        try testing.expectEqualStrings("---\ndescription: Reads the tree\nthinking: high\n---\nYou are the scout.", try fixture.read("agent/agents/scout.md"));
    }
    // The agent's own model decides: a model that does not reason has `off`
    // only, and the thinking line goes after the model line.
    {
        var no_reasoning = [_]cmds.ModelInfo{.{ .provider = "acme", .id = "m2", .reasoning = false }};
        ctx.model_infos = &no_reasoning;
        const start = (try open(testing.allocator, ctx, .subagents, "worker thinking")) orelse return error.TestUnexpectedResult;
        const panel = start.panel;
        defer panel.deinit();
        const lines = try texts(a, panel);
        try testing.expectEqualStrings("Model: acme/m2 \u{00B7} Default / inherit session thinking", lines[3]);
        try expectHas(lines, "  off");
        for (lines) |line| try testing.expect(!std.mem.eql(u8, line, "  low"));
        _ = try panel.handleKey(.down);
        _ = try panel.handleKey(.enter);
        try testing.expectEqualStrings(
            "---\nname: worker\ndescription: Writes the change\nmodel: acme/m2\nthinking: off\ntools: read, edit\ninheritSkills: true\n---\nYou are the worker.",
            try fixture.read("agent/agents/worker.md"),
        );
    }
    // The map decides: `xhigh` and `max` need a mapped value.
    {
        var mapped = [_]cmds.ModelInfo{.{ .provider = "acme", .id = "m2", .reasoning = true, .levels = .{ true, false, true, true, true, true, false } }};
        ctx.model_infos = &mapped;
        const start = (try open(testing.allocator, ctx, .subagents, "worker thinking")) orelse return error.TestUnexpectedResult;
        const panel = start.panel;
        defer panel.deinit();
        const lines = try texts(a, panel);
        // The agent's `thinking: off` is current and in the list once.
        try testing.expectEqualStrings("Model: acme/m2 \u{00B7} off", lines[3]);
        try expectHas(lines, "\u{2192} off \u{2713}");
        for (lines) |line| {
            try testing.expect(!std.mem.eql(u8, line, "  minimal"));
            try testing.expect(!std.mem.eql(u8, line, "  max"));
        }
        try expectHas(lines, "  xhigh");
        // The list opens on `off`; the row above it is inherit, which clears
        // the line.
        _ = try panel.handleKey(.up);
        _ = try panel.handleKey(.enter);
        try testing.expect(std.mem.startsWith(u8, sayOf(panel, 0), "Cleared 'worker' thinking in "));
    }
}

test "P20-A /subagents edits the system prompt in its editor and writes the body" {
    // `editSystemPrompt` and `saveAgentSystemPrompt` (`subagents-admin.js:344-379`).
    var fixture = try Fixture.init();
    defer fixture.deinit();
    try fixture.agents();
    const a = fixture.a();
    const worker = try fixture.path("worker.md");
    {
        const start = (try open(testing.allocator, fixture.ctx(), .subagents, "worker prompt")) orelse return error.TestUnexpectedResult;
        const panel = start.panel;
        defer panel.deinit();
        const lines = try texts(a, panel);
        try expectHas(lines, " Edit 'worker' system prompt");
        try expectHas(lines, "You are the worker. ");
        for (" Be brief.") |c| _ = try panel.handleKey(.{ .char = c });
        try testing.expect(try panel.handleKey(.enter));
        try testing.expectEqualStrings(try std.fmt.allocPrint(a, "Updated 'worker' system prompt in {s}.", .{worker}), sayOf(panel, 0));
        try testing.expectEqualStrings(
            "---\nname: worker\ndescription: Writes the change\nmodel: acme/m2\ntools: read, edit\ninheritSkills: true\n---\n\nYou are the worker. Be brief.\n",
            try fixture.read("agent/agents/worker.md"),
        );
    }
    // A prompt left as it was changes nothing (trailing whitespace aside).
    {
        const before = try fixture.read("agent/agents/worker.md");
        const start = (try open(testing.allocator, fixture.ctx(), .subagents, "worker edit")) orelse return error.TestUnexpectedResult;
        const panel = start.panel;
        defer panel.deinit();
        _ = try panel.handleKey(.ctrl_j);
        try testing.expect(try panel.handleKey(.enter));
        try testing.expectEqualStrings("System prompt for 'worker' left unchanged.", sayOf(panel, 0));
        try testing.expectEqualStrings(before, try fixture.read("agent/agents/worker.md"));
    }
}

test "P20-A /subagents writes nothing when a dialog is cancelled" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    try fixture.agents();
    const before = try fixture.read("agent/agents/worker.md");
    for ([_][]const u8{ "", "worker", "worker model", "worker thinking", "worker prompt" }) |arg| {
        const start = (try open(testing.allocator, fixture.ctx(), .subagents, arg)) orelse return error.TestUnexpectedResult;
        const panel = start.panel;
        defer panel.deinit();
        if (arg.len == 0) {
            // The list, then the menu of the first agent.
            _ = try panel.handleKey(.enter);
        }
        try testing.expect(try panel.handleKey(.esc));
        try testing.expectEqual(@as(usize, 0), panel.messages.items.len);
    }
    try testing.expectEqualStrings(before, try fixture.read("agent/agents/worker.md"));
}

test "P20-A /subagents names an unknown agent and an empty directory with the package's text" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    const empty = (try open(testing.allocator, fixture.ctx(), .subagents, "")) orelse return error.TestUnexpectedResult;
    defer testing.allocator.free(empty.text.text);
    try testing.expectEqualStrings("Available subagents:\n- (none)", empty.text.text);
    try fixture.agents();
    const unknown = (try open(testing.allocator, fixture.ctx(), .subagents, "nobody")) orelse return error.TestUnexpectedResult;
    defer testing.allocator.free(unknown.text.text);
    try testing.expectEqualStrings("Subagent 'nobody' not found.\n\nAvailable subagents:\n- scout (user)\n- worker (user)", unknown.text.text);
    // A disabled agent is not offered.
    try fixture.write("agent/agents/off.md", "---\ndescription: Off\ndisabled: true\n---\nOff.");
    const start = (try open(testing.allocator, fixture.ctx(), .subagents, "")) orelse return error.TestUnexpectedResult;
    defer start.panel.deinit();
    const lines = try texts(fixture.a(), start.panel);
    for (lines) |line| try testing.expect(std.mem.indexOf(u8, line, "off [") == null);
}

test "P20-A /subagents lets you choose between agents that share a name, with their paths" {
    // `agentChoices` (`subagents-admin.js:33-42`).
    var fixture = try Fixture.init();
    defer fixture.deinit();
    try fixture.write(".pi/agents/twin.md", "---\ndescription: Same\n---\nOne.");
    try fixture.write("project/.pi/agents/twin.md", "---\ndescription: Same\n---\nProject.");
    try fixture.write("project/.agents/twin.md", "---\ndescription: Same\n---\nOther.");
    const start = (try open(testing.allocator, fixture.ctx(), .subagents, "twin")) orelse return error.TestUnexpectedResult;
    defer start.panel.deinit();
    const lines = try texts(fixture.a(), start.panel);
    try testing.expectEqualStrings("Multiple subagents named 'twin'", lines[2]);
    // The two project definitions have one label, so each carries its path.
    const one = try std.fs.path.join(fixture.a(), &.{ fixture.cwd, ".pi", "agents", "twin.md" });
    const two = try std.fs.path.join(fixture.a(), &.{ fixture.cwd, ".agents", "twin.md" });
    try expectHas(lines, try std.fmt.allocPrint(fixture.a(), "\u{2192} twin [project] \u{2014} Same \u{00B7} {s}", .{one}));
    try expectHas(lines, try std.fmt.allocPrint(fixture.a(), "  twin [project] \u{2014} Same \u{00B7} {s}", .{two}));
}

test "P20-A the definition edit changes one line and keeps the rest of the file" {
    const a = testing.allocator;
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const s = arena.allocator();
    const text = "---\nname: w\ndescription: D\nmodel: old\nextra: kept\nbig:\n  nested: yes\n---\nBody\n";
    // Replace in place.
    try testing.expectEqualStrings("---\nname: w\ndescription: D\nmodel: new\nextra: kept\nbig:\n  nested: yes\n---\nBody\n", try withField(s, text, "model", "new", &model_anchors, "w", "D"));
    // Remove.
    try testing.expectEqualStrings("---\nname: w\ndescription: D\nextra: kept\nbig:\n  nested: yes\n---\nBody\n", try withField(s, text, "model", null, &model_anchors, "w", "D"));
    // Insert after the last key the serializer writes before it.
    const bare = "---\nname: w\ndescription: D\ntools: a\nextra: kept\n---\nBody\n";
    try testing.expectEqualStrings("---\nname: w\ndescription: D\ntools: a\nmodel: m\nextra: kept\n---\nBody\n", try withField(s, bare, "model", "m", &model_anchors, "w", "D"));
    try testing.expectEqualStrings("---\nname: w\ndescription: D\nmodel: old\nthinking: low\nextra: kept\nbig:\n  nested: yes\n---\nBody\n", try withField(s, text, "thinking", "low", &thinking_anchors, "w", "D"));
    // A key with a block value keeps the block before the new line.
    const block = "---\nname: w\ntools:\n  - a\n  - b\nextra: kept\n---\nBody\n";
    try testing.expectEqualStrings("---\nname: w\ntools:\n  - a\n  - b\nmodel: m\nextra: kept\n---\nBody\n", try withField(s, block, "model", "m", &model_anchors, "w", "D"));
    // Windows line endings stay.
    const crlf = "---\r\nname: w\r\ndescription: D\r\n---\r\nBody\r\n";
    try testing.expectEqualStrings("---\r\nname: w\r\ndescription: D\r\nmodel: m\r\n---\r\nBody\r\n", try withField(s, crlf, "model", "m", &model_anchors, "w", "D"));
    // A file with no frontmatter gets one.
    try testing.expectEqualStrings("---\nname: w\ndescription: D\nmodel: m\n---\n\nJust a body\n", try withField(s, "Just a body\n", "model", "m", &model_anchors, "w", "D"));
    // A value that is not one of ours with the same prefix is not touched.
    const prefixed = "---\nname: w\nmodelX: keep\n---\nBody";
    try testing.expectEqualStrings("---\nname: w\nmodel: m\nmodelX: keep\n---\nBody", try withField(s, prefixed, "model", "m", &model_anchors, "w", "D"));
}

// ---- the fleet

const Spawn = struct {
    mode: rpc.ChildMode = .silent,

    fn spawn(context: ?*const anyopaque, alloc: Allocator, agent_id: []const u8, hash: []const u8) !rpc.ChildProc {
        const raw: *const anyopaque = context.?;
        const self: *@This() = @ptrCast(@alignCast(@constCast(raw)));
        const build_options = @import("build_options");
        return rpc.ChildProc.spawnHarness(alloc, build_options.agent_child_harness_path, self.mode, agent_id, hash);
    }

    fn spawner(self: *@This()) subagents.Spawner {
        return .{ .context = self, .spawn_fn = spawn };
    }
};

const policy_hash = "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef";

fn frameText(a: Allocator, frm: *const ui.Frame) ![]const u8 {
    var out: std.ArrayListUnmanaged(u8) = .empty;
    for (0..frm.h) |row| {
        var x: usize = 0;
        while (x < frm.w) : (x += 1) {
            const cell = try frm.cell(x, row);
            if (cell.cp == ui.Frame.wide_pad) continue;
            var buf: [4]u8 = undefined;
            const n = try std.unicode.utf8Encode(cell.cp, &buf);
            try out.appendSlice(a, buf[0..n]);
        }
        try out.append(a, '\n');
    }
    return out.toOwnedSlice(a);
}

test "P20-A /subagents-fleet lists the run's jobs, steers a running one and stops it after a confirmation" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    const a = fixture.a();
    var silent = Spawn{ .mode = .silent };
    var run = subagents.Run.init(testing.allocator, silent.spawner(), policy_hash);
    defer run.deinit();
    var echo = Spawn{ .mode = .echo };
    // One finished foreground run, then one background run that never answers.
    run.spawner = echo.spawner();
    const done = try run.runForeground(.{ .agent = "scout", .task = "count the files" }, null);
    defer testing.allocator.free(done.text);
    defer testing.allocator.free(done.output);
    run.spawner = silent.spawner();
    const bg_id = try run.spawnBackground(.{ .agent = "worker", .task = "a long task", .model = "acme/m2" });
    try testing.expectEqualStrings("subagent-2", bg_id);

    var ctx = fixture.ctx();
    ctx.run = &run;
    const start = (try open(testing.allocator, ctx, .subagents_fleet, "")) orelse return error.TestUnexpectedResult;
    const panel = start.panel;
    defer panel.deinit();
    try testing.expect(!panel.isBottom());

    var frm = try ui.Frame.init(testing.allocator, 130, 36);
    defer frm.deinit(testing.allocator);
    try panel.renderBox(&frm, 0, 0, 130, 36);
    var screen = try frameText(a, &frm);
    // The running background run comes first (the package's order), then the
    // finished foreground run.
    try testing.expect(std.mem.indexOf(u8, screen, "\u{203A} \u{25CF} worker \u{00B7} subagent-2") != null);
    try testing.expect(std.mem.indexOf(u8, screen, "\u{2713} scout \u{00B7} subagent-1") != null);
    try testing.expect(std.mem.indexOf(u8, screen, "Run: subagent-2") != null);
    try testing.expect(std.mem.indexOf(u8, screen, "Step: 0 (worker) | running | m2") != null);
    try testing.expect(std.mem.indexOf(u8, screen, "(no transcript lines available yet)") != null);

    // The second row is the finished foreground run: its tail is the answer.
    _ = try panel.handleKey(.{ .char = 'j' });
    try panel.renderBox(&frm, 0, 0, 130, 36);
    screen = try frameText(a, &frm);
    try testing.expect(std.mem.indexOf(u8, screen, "Source: foreground") != null);
    try testing.expect(std.mem.indexOf(u8, screen, "State: complete") != null);
    try testing.expect(std.mem.indexOf(u8, screen, "Result transcript tail") != null);
    try testing.expect(std.mem.indexOf(u8, screen, "echo:count the files") != null);

    // Steer the running run: the child receives the message.
    _ = try panel.handleKey(.{ .char = 'k' });
    _ = try panel.handleKey(.{ .char = 's' });
    for ("look here") |c| _ = try panel.handleKey(.{ .char = c });
    _ = try panel.handleKey(.enter);
    const job = run.findJob(bg_id).?;
    const deadline = iog.unixMilli() + 20_000;
    var seen = false;
    while (iog.unixMilli() < deadline) {
        const output = try job.outputCopy(a);
        if (std.mem.indexOf(u8, output, "steer:look here") != null) {
            seen = true;
            break;
        }
        iog.sleepNs(5 * std.time.ns_per_ms) catch {};
    }
    try testing.expect(seen);
    try panel.renderBox(&frm, 0, 0, 130, 36);
    screen = try frameText(a, &frm);
    try testing.expect(std.mem.indexOf(u8, screen, "Steered subagent run 'subagent-2'.") != null);

    // D asks first; Y stops the child and the row turns to `stopped`.
    _ = try panel.handleKey(.{ .char = 'D' });
    try testing.expect(job.getState() == .running);
    _ = try panel.handleKey(.{ .char = 'y' });
    const waited = try run.wait(bg_id, 20_000, null);
    try testing.expectEqual(subagents.JobState.canceled, waited.state);
    _ = try panel.tick(iog.unixMilli() + 10_000);
    try panel.renderBox(&frm, 0, 0, 130, 36);
    screen = try frameText(a, &frm);
    try testing.expect(std.mem.indexOf(u8, screen, "\u{25A0} worker \u{00B7} subagent-2") != null);
    try testing.expect(std.mem.indexOf(u8, screen, "Stopped subagent run 'subagent-2'.") != null);

    // Esc closes the inspector.
    try testing.expect(try panel.handleKey(.esc));
}

test "P20-A /subagents-fleet shows a live foreground run and a detached one" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    const a = fixture.a();
    var silent = Spawn{ .mode = .silent };
    var run = subagents.Run.init(testing.allocator, silent.spawner(), policy_hash);
    defer run.deinit();
    const Call = struct {
        run: *subagents.Run,
        result: ?subagents.ForegroundResult = null,
        fn main(self: *@This()) void {
            self.result = self.run.runForeground(.{ .agent = "worker", .task = "the long task of the worker" }, null) catch null;
        }
    };
    var call = Call{ .run = &run };
    const thread = try std.Thread.spawn(.{}, Call.main, .{&call});
    var joined = false;
    defer if (!joined) thread.join();
    const wait_until = iog.unixMilli() + 20_000;
    while (run.findJob("subagent-1") == null and iog.unixMilli() < wait_until) iog.sleepNs(5 * std.time.ns_per_ms) catch {};

    var ctx = fixture.ctx();
    ctx.run = &run;
    const start = (try open(testing.allocator, ctx, .subagents_fleet, "")) orelse return error.TestUnexpectedResult;
    const panel = start.panel;
    defer panel.deinit();
    var frm = try ui.Frame.init(testing.allocator, 130, 36);
    defer frm.deinit(testing.allocator);
    try panel.renderBox(&frm, 0, 0, 130, 36);
    var screen = try frameText(a, &frm);
    try testing.expect(std.mem.indexOf(u8, screen, "\u{25CF} worker \u{00B7} subagent-1") != null);
    try testing.expect(std.mem.indexOf(u8, screen, "Source: foreground") != null);
    try testing.expect(std.mem.indexOf(u8, screen, "Child: 0 (worker)") != null);
    try testing.expect(std.mem.indexOf(u8, screen, "Task: the long task of the worker") != null);
    try testing.expect(std.mem.indexOf(u8, screen, "Live foreground output remains in the expanded subagent tool result.") != null);
    // A foreground run has no fleet controls.
    _ = try panel.handleKey(.{ .char = 'D' });
    try panel.renderBox(&frm, 0, 0, 130, 36);
    screen = try frameText(a, &frm);
    try testing.expect(std.mem.indexOf(u8, screen, "Fleet controls are available for current-session top-level async runs only.") != null);

    // Detached, the run is a background run with controls.
    try testing.expect(run.detach("subagent-1"));
    thread.join();
    joined = true;
    if (call.result) |outcome| {
        testing.allocator.free(outcome.text);
        testing.allocator.free(outcome.output);
    }
    _ = try panel.tick(iog.unixMilli() + 10_000);
    try panel.renderBox(&frm, 0, 0, 130, 36);
    screen = try frameText(a, &frm);
    try testing.expect(std.mem.indexOf(u8, screen, "Step: 0 (worker) | running") != null);
    _ = try panel.handleKey(.{ .char = 'D' });
    _ = try panel.handleKey(.enter);
    const waited = try run.wait("subagent-1", 20_000, null);
    try testing.expectEqual(subagents.JobState.canceled, waited.state);
}
