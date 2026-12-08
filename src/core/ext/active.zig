//! Pure Pi-profile tool registry; no Api, Instance, request or native-pz changes.
//! Extension inputs are the runner's flattened registrations in LOAD ORDER, then
//! SDK tools. X1b must resolve cross-Instance duplicates FIRST-owner-wins before
//! passing them here. This registry's Map.set semantics are LATER-entry-wins.
const std = @import("std");
const tools = @import("tools.zig");
const pi_tools = @import("../tools/pi_tools.zig");
const pi_prompt = @import("../pi_prompt.zig");
const Allocator = std.mem.Allocator;

pub const Error = tools.Error || error{GenerationOverflow};
pub const Active = struct {
    arena: std.heap.ArenaAllocator,
    names_arena: std.heap.ArenaAllocator,
    reg: []const tools.RegEntry = &.{},
    names: []const []const u8 = &.{},
    /// Successful mutations (including direct sets) invalidate prompt consumers.
    /// A seed is generation zero; failures never change a generation or snapshot.
    gen: u64 = 0,
    allow: ?[]const []const u8 = null,
    exclude: []const []const u8 = &.{},
    index: std.StringHashMapUnmanaged(usize) = .empty,
    allow_index: std.StringHashMapUnmanaged(void) = .empty,
    exclude_index: std.StringHashMapUnmanaged(void) = .empty,

    fn empty(backing: Allocator, allow: ?[]const []const u8, exclude: []const []const u8) Error!Active {
        var out: Active = .{ .arena = .init(backing), .names_arena = .init(backing) };
        errdefer out.deinit();
        const alloc = out.arena.allocator();
        out.allow = if (allow) |names| try tools.copyNames(alloc, names) else null;
        out.exclude = try tools.copyNames(alloc, exclude);
        if (out.allow) |names| for (names) |name| try out.allow_index.put(alloc, name, {});
        for (out.exclude) |name| try out.exclude_index.put(alloc, name, {});
        return out;
    }

    /// Own all registry/filter strings. Only the seed is delegated to pi_tools;
    /// do not turn its one-shot result into a second live-selection algorithm.
    pub fn seed(backing: Allocator, sel: pi_tools.Selection, extension: []const tools.RegEntry) Error!Active {
        if (sel.default_tools) |names| try tools.checkNames(names);
        var out = try empty(backing, sel.tools orelse (if (sel.no_tools) &.{} else null), sel.exclude);
        errdefer out.deinit();
        try out.registry(extension);
        const ext_names = try backing.alloc([]const u8, extension.len);
        defer backing.free(ext_names);
        for (extension, ext_names) |entry, *name| name.* = entry.definition.name;
        // registry/filters/defaults are checked first, so the inherited seed
        // sees at most max_registrations <=64-byte extension names, the eight
        // builtin keys and <=512 candidate names: a few million comparisons of
        // short strings, not the GiB-scale quadratic of an unbounded list.
        var initial = try pi_tools.resolveActive(backing, sel, ext_names);
        defer initial.deinit();
        out.names = try out.select(out.names_arena.allocator(), initial.names, true);
        return out;
    }

    pub fn deinit(self: *Active) void {
        self.names_arena.deinit();
        for (self.reg) |entry| entry.deinitOwned(self.arena.child_allocator);
        self.arena.deinit();
    }

    fn allowed(self: *const Active, name: []const u8) bool {
        if (self.allow != null and !self.allow_index.contains(name)) return false;
        return !self.exclude_index.contains(name);
    }
    fn put(self: *Active, list: *std.ArrayList(tools.RegEntry), entry: tools.RegEntry) Error!void {
        if (!self.allowed(entry.definition.name)) return;
        const pos = self.index.get(entry.definition.name);
        try entry.checkBounds();
        // Borrow while collapsing the complete input; clone ONLY the winners.
        // There is no superseded owned text to retain, even when the backing
        // allocator is an arena whose free() cannot reclaim arbitrary entries.
        if (pos) |i| {
            list.items[i] = entry;
        } else {
            const alloc = self.arena.allocator();
            const key = try alloc.dupe(u8, entry.definition.name);
            try self.index.put(alloc, key, list.items.len);
            try list.append(alloc, entry);
        }
    }
    fn registry(self: *Active, extension: []const tools.RegEntry) Error!void {
        // Two distinct budgets. The raw list is bounded only as INPUT WORK:
        // duplicates, replaced names and filtered entries collapse below, so it
        // gets its own larger name. The 256-key budget is then applied to the
        // registry that survives selection, because an allow-list or a builtin
        // replacement must not be refused for a registry Pi publishes.
        if (extension.len > tools.max_registrations) return error.InputTooLarge;
        const alloc = self.arena.allocator();
        var list: std.ArrayList(tools.RegEntry) = .empty;
        var cloned: usize = 0;
        errdefer for (list.items[0..cloned]) |entry| entry.deinitOwned(self.arena.child_allocator);
        for (pi_tools.defs.all) |def| {
            // pi_defs represents no guidelines as an empty slice; Pi's original
            // no-guideline builtin field is absent, NOT a present empty array.
            try self.put(&list, .{ .definition = .{
                .name = def.name, .description = def.description, .parameters = def.parameters,
                .prompt_snippet = def.snippet,
                .prompt_guidelines = if (def.guidelines.len == 0) null else def.guidelines,
            }, .source_info = .{
                .path = try std.fmt.allocPrint(alloc, "<builtin:{s}>", .{def.name}), .source = "builtin",
            } });
        }
        for (extension) |entry| {
            try tools.checkName(entry.definition.name);
            try self.put(&list, entry);
        }
        // The registry budget Pi-parity cares about: the keys that remain.
        if (list.items.len > tools.max_names) return error.InputTooLarge;
        // Registry payload budgets, across ALL retained definitions and before
        // cloning even the first winner's payload. Each definition may be legal
        // on its own and still push the whole registry past what one
        // seed/refresh/reload is allowed to copy.
        var payload_bytes: usize = 0;
        var guideline_bytes: usize = 0;
        for (list.items) |entry| {
            payload_bytes = std.math.add(usize, payload_bytes, try entry.payloadBytes()) catch return error.InputTooLarge;
            if (payload_bytes > tools.max_registry_bytes) return error.InputTooLarge;
            guideline_bytes = std.math.add(usize, guideline_bytes, try entry.guidelineBytes()) catch return error.InputTooLarge;
            if (guideline_bytes > tools.max_registry_guideline_bytes) return error.InputTooLarge;
        }
        for (list.items) |*entry| {
            entry.* = try entry.clone(self.arena.child_allocator);
            cloned += 1;
        }
        self.reg = try list.toOwnedSlice(alloc);
    }
    fn appendKnown(self: *const Active, alloc: Allocator, list: *std.ArrayList([]const u8), seen: ?*std.StringHashMapUnmanaged(void), name: []const u8) Error!void {
        const pos = self.index.get(name) orelse return;
        const owned_name = self.reg[pos].definition.name;
        if (seen) |map| {
            const entry = try map.getOrPut(alloc, owned_name);
            if (entry.found_existing) return;
        }
        try list.append(alloc, owned_name);
    }
    fn select(self: *const Active, alloc: Allocator, requested: []const []const u8, dedupe: bool) Error![]const []const u8 {
        try tools.checkNames(requested);
        var list: std.ArrayList([]const u8) = .empty;
        var seen: std.StringHashMapUnmanaged(void) = .empty;
        for (requested) |name| try self.appendKnown(alloc, &list, if (dedupe) &seen else null, name);
        return list.toOwnedSlice(alloc);
    }
    fn nextGen(self: *const Active) Error!u64 {
        return std.math.add(u64, self.gen, 1) catch error.GenerationOverflow;
    }
    fn setNames(self: *Active, requested: []const []const u8, dedupe: bool) Error!void {
        const gen = try self.nextGen();
        var arena = std.heap.ArenaAllocator.init(self.arena.child_allocator);
        errdefer arena.deinit();
        const names = try self.select(arena.allocator(), requested, dedupe);
        self.names_arena.deinit();
        self.names_arena = arena;
        self.names = names;
        self.gen = gen;
    }

    /// The plan's ordered, first-wins deduplicating set.
    pub fn set(self: *Active, requested: []const []const u8) Error!void {
        return self.setNames(requested, true);
    }
    /// Actual Pi setActiveToolsByName preserves repeats (accepted r4). This is
    /// deliberately distinct from set: refresh/reload are the deduplication
    /// boundaries. The future bound Api.setActiveTools must call THIS method.
    pub fn setDirect(self: *Active, requested: []const []const u8) Error!void {
        return self.setNames(requested, false);
    }

    fn rebuild(self: *Active, extension: []const tools.RegEntry, include_all: bool) Error!void {
        const gen = try self.nextGen();
        var next = try empty(self.arena.child_allocator, self.allow, self.exclude);
        errdefer next.deinit();
        try next.registry(extension);
        const alloc = next.names_arena.allocator();
        var list: std.ArrayList([]const u8) = .empty;
        var seen: std.StringHashMapUnmanaged(void) = .empty;
        for (self.names) |name| try next.appendKnown(alloc, &list, &seen, name);
        if (next.allow != null) {
            // Allow-lists re-enable all known allowed keys, in registry order.
            for (next.reg) |entry| try next.appendKnown(alloc, &list, &seen, entry.definition.name);
        } else if (include_all) {
            for (extension) |entry| try next.appendKnown(alloc, &list, &seen, entry.definition.name);
        } else {
            // Do not re-enable an existing but inactive tool, even if replaced.
            for (next.reg) |entry| {
                if (!self.index.contains(entry.definition.name))
                    try next.appendKnown(alloc, &list, &seen, entry.definition.name);
            }
        }
        next.names = try list.toOwnedSlice(alloc);
        next.gen = gen;
        // Inputs can alias self.reg/self.names/filters. Retire them only after
        // every new allocation and copy succeeds; OOM is an atomic no-op.
        self.deinit();
        self.* = next;
    }

    /// Complete new flattened extension/SDK registration list, not a delta.
    pub fn refresh(self: *Active, extension: []const tools.RegEntry) Error!void {
        return self.rebuild(extension, false);
    }
    /// Keep current active names, then add all extension/SDK names. This does
    /// NOT run factories or reload resources; those lifecycle operations are X1b.
    /// LIMIT: whether Pi reactivates a currently INACTIVE SDK tool here is
    /// indeterminate (the accepted reference has no such row); see active_test.zig.
    pub fn reload(self: *Active, extension: []const tools.RegEntry) Error!void {
        return self.rebuild(extension, true);
    }

    /// Caller owns the outer slice; its fields borrow from this registry until
    /// refresh/reload/deinit. There is intentionally no promptSnippet field.
    pub fn all(self: *const Active, alloc: Allocator) Error![]tools.ToolInfo {
        const out = try alloc.alloc(tools.ToolInfo, self.reg.len);
        for (self.reg, out) |entry, *slot| slot.* = entry.info();
        return out;
    }
    /// Detached tool-dependent prompt inputs. Normalization/deduplication stays
    /// exclusively in pi_prompt.assemble/buildState, never in the state machine.
    pub fn prompt(self: *const Active, alloc: Allocator) Error!pi_prompt.Assembled {
        // Bound inherited per-definition and global guideline deduplication too,
        // including repeats preserved by setDirect. No excess reaches assemble.
        var guideline_count: usize = 0;
        var guideline_bytes: usize = 0;
        for (self.names) |name| {
            const pos = self.index.get(name) orelse continue;
            if (self.reg[pos].definition.prompt_guidelines) |guides| {
                guideline_count = std.math.add(usize, guideline_count, guides.len) catch return error.InputTooLarge;
                guideline_bytes = std.math.add(usize, guideline_bytes, try self.reg[pos].guidelineBytes()) catch return error.InputTooLarge;
                if (guideline_count > tools.max_prompt_guidelines or guideline_bytes > tools.max_registry_guideline_bytes) return error.InputTooLarge;
            }
        }
        const comparison_bytes = std.math.mul(usize, guideline_bytes, guideline_count) catch return error.InputTooLarge;
        if (comparison_bytes > tools.max_guideline_comparison_bytes) return error.InputTooLarge;
        const defs = try alloc.alloc(pi_prompt.ToolDef, self.reg.len);
        defer alloc.free(defs);
        // agent-session.js:740 uses {}, not a null-prototype dictionary.
        // system-prompt.js:42-43 therefore reads inherited properties when no
        // normalized own snippet was assigned. Accepted r4 pins __proto__; the
        // other native-function strings below have pz robustness coverage only,
        // NOT additional actual-Pi reference rows. Registry data stays untouched.
        const inherited = std.StaticStringMap([]const u8).initComptime(.{
            .{ "__proto__", "[object Object]" },
            .{ "constructor", "function Object() { [native code] }" },
            .{ "__defineGetter__", "function __defineGetter__() { [native code] }" },
            .{ "__defineSetter__", "function __defineSetter__() { [native code] }" },
            .{ "hasOwnProperty", "function hasOwnProperty() { [native code] }" },
            .{ "__lookupGetter__", "function __lookupGetter__() { [native code] }" },
            .{ "__lookupSetter__", "function __lookupSetter__() { [native code] }" },
            .{ "isPrototypeOf", "function isPrototypeOf() { [native code] }" },
            .{ "propertyIsEnumerable", "function propertyIsEnumerable() { [native code] }" },
            .{ "toString", "function toString() { [native code] }" },
            .{ "valueOf", "function valueOf() { [native code] }" },
            .{ "toLocaleString", "function toLocaleString() { [native code] }" },
        });
        for (self.reg, defs) |entry, *slot| {
            slot.* = entry.promptDef();
            if (inherited.get(slot.name)) |text| {
                // __proto__'s inherited setter ignores ALL string assignments.
                if (std.mem.eql(u8, slot.name, "__proto__")) {
                    slot.prompt_snippet = text;
                    continue;
                }
                const normalized = if (slot.prompt_snippet) |raw| try pi_prompt.normalizeSnippet(alloc, raw) else null;
                defer if (normalized) |owned| alloc.free(owned);
                if (normalized == null) slot.prompt_snippet = text;
            }
        }
        // assemble owns names, snippets and per-tool guidelines (detached from the registry).
        return pi_prompt.assemble(alloc, defs, self.names);
    }
};
