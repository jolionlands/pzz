//! Pi-profile tool registrations. No executor, Api or Instance publication lives here.
const std = @import("std");
const prompt = @import("../pi_prompt.zig");
const Allocator = std.mem.Allocator;
pub const Error = Allocator.Error || error{InputTooLarge};

// Explicit pz work budgets, NOT Pi limits: ext-host-brief INV-8 proposes 256
// registered tools and 64-byte names. Pi has eight builtins; real installed
// catalogs include MMX's nine tools (p06-p04-p01 brief:171-183) and todo's two
// (extensions/todo.ts:66,120). This leaves ample headroom without feeding 65K
// entries into pi_tools/ pi_prompt's inherited quadratic scans. Refuse, never
// truncate. The aggregate active guideline count is bounded separately too.
pub const max_names = 256;
pub const max_name_bytes = 64;
pub const max_prompt_guidelines = 256;
// Real source samples under .parity-notes/plugins/npm/: pi-apply-patch/src/
// tool.ts:42-45 (2 guides <=384 B total), pi-advisor-flow/src/tools/
// register-ask-advisor.ts:316-318 (1 <=512 B), pi-blackhole/src/tools/
// recall.ts:423-426 (2 <=768 B total), pi-subagents/src/extension/
// tool-description.js:26-28 (1 <=128 B). Conservative UTF-8 upper bounds,
// not a complete live-registry inventory: 6 guides <=1792 B altogether.
// Allow >=8x per-guide, >21x per-definition, >146x sampled registry headroom.
// Count RAW bytes, including duplicates/whitespace, before any payload clone.
pub const max_guideline_bytes = 4_096;
pub const max_definition_guideline_bytes = 16_384;
pub const max_registry_guideline_bytes = 262_144;
// active occurrence count * raw bytes bounds each inherited dedupe phase.
// With build's three fixed additions, combined comparison input stays <17 MiB.
pub const max_guideline_comparison_bytes = 8 * 1024 * 1024;
// A definition's WHOLE cloned payload, not only its guidelines: every text byte
// RegEntry.clone copies. Evidence under .parity-notes/plugins (read only): the
// largest real definition is pi-subagents, which lets the owner supply a custom
// tool description of up to 50 KiB (npm/pi-subagents/src/extension/
// tool-description.js:6 CUSTOM_TOOL_DESCRIPTION_MAX_BYTES = 50 * 1024) on top of
// a multi-KiB built-in description and its 99 B guideline (:26-28); MMX
// registers nine tools against shared schemas (extensions/mmx.ts:19), and the
// whole installed catalog is ~37 registrations. 128 KiB is >2x that real
// ceiling: no legal definition is refused, and one definition can no longer
// clone process-scale text.
pub const max_definition_bytes = 128 * 1024;
// The whole registry's cloned payload, checked before the FIRST clone. The real
// catalog is eight builtins (pi_defs.zig is 9 KiB including its code) plus ~37
// tools: far under 100 KiB. 4 MiB leaves >40x headroom and still caps any single
// seed/refresh/reload copy, which is what a bounded registry has to mean.
pub const max_registry_bytes = 4 * 1024 * 1024;
// Raw flattened registration inputs per seed/refresh/reload: a separate and
// LARGER bound than the 256-key registry, because replaced, duplicate and
// filtered-out entries consume no registry space. The owner's installed catalog
// is ~37 registrations (at most four in one extension file), so 1,024 is ~27x
// that and 4x the registry. It also keeps the inherited pi_tools seed scan at a
// few million <=64-byte comparisons (tens of MiB), never GiB scale.
pub const max_registrations = 1_024;
pub const max_text_bytes = 1_048_576;

pub fn checkText(text: []const u8) Error!void {
    if (text.len > max_text_bytes) return error.InputTooLarge;
}
pub fn checkName(name: []const u8) Error!void {
    if (name.len > max_name_bytes) return error.InputTooLarge;
}
pub fn checkNames(names: []const []const u8) Error!void {
    if (names.len > max_names) return error.InputTooLarge;
    for (names) |name| try checkName(name);
}
/// Add one text field to a definition's cloned payload. Length arithmetic only,
/// so a refusal always precedes the first payload allocation.
fn addText(total: usize, text: []const u8) Error!usize {
    try checkText(text);
    const sum = std.math.add(usize, total, text.len) catch return error.InputTooLarge;
    if (sum > max_definition_bytes) return error.InputTooLarge;
    return sum;
}
fn copyText(alloc: Allocator, text: []const u8) Error![]const u8 {
    try checkText(text);
    return alloc.dupe(u8, text);
}
pub fn copyNames(alloc: Allocator, names: []const []const u8) Error![]const []const u8 {
    try checkNames(names);
    return copyTexts(alloc, names);
}
fn copyTexts(alloc: Allocator, names: []const []const u8) Error![]const []const u8 {
    if (names.len > max_names) return error.InputTooLarge;
    const out = try alloc.alloc([]const u8, names.len);
    errdefer alloc.free(out);
    var copied: usize = 0;
    errdefer freeNames(alloc, out[0..copied]);
    for (names, out) |name, *slot| {
        slot.* = try copyText(alloc, name);
        copied += 1;
    }
    return out;
}
fn freeNames(alloc: Allocator, names: []const []const u8) void {
    for (names) |name| alloc.free(name);
    // copyTexts' partial-error path frees its outer allocation separately.
}

pub const SourceInfo = struct {
    path: []const u8,
    source: []const u8,
    scope: []const u8 = "temporary",
    origin: []const u8 = "top-level",
    baseDir: ?[]const u8 = null,
};

pub const ToolReg = struct {
    name: []const u8,
    description: []const u8,
    /// Compact JSON schema; a registration's caller supplies validated JSON.
    parameters: []const u8,
    prompt_snippet: ?[]const u8 = null,
    /// Null (absent) is distinct from a present empty guideline list in getAllTools.
    prompt_guidelines: ?[]const []const u8 = null,
};

/// getAllTools' field set, deliberately without promptSnippet. The schema is
/// compact JSON, not a quoted string on a provider wire (publication is X1c).
pub const ToolInfo = struct {
    name: []const u8,
    description: []const u8,
    parameters: []const u8,
    promptGuidelines: ?[]const []const u8,
    sourceInfo: SourceInfo,
};

pub const RegEntry = struct {
    definition: ToolReg,
    source_info: SourceInfo,

    /// No allocation or text copying. Count repeated raw strings separately:
    /// each retained occurrence would otherwise require its own owned copy.
    pub fn guidelineBytes(self: RegEntry) Error!usize {
        const guides = self.definition.prompt_guidelines orelse return 0;
        if (guides.len > max_prompt_guidelines) return error.InputTooLarge;
        var bytes: usize = 0;
        for (guides) |guide| {
            if (guide.len > max_guideline_bytes) return error.InputTooLarge;
            bytes = std.math.add(usize, bytes, guide.len) catch return error.InputTooLarge;
            if (bytes > max_definition_guideline_bytes) return error.InputTooLarge;
        }
        return bytes;
    }

    /// Every byte clone() will copy for this definition, including the fields
    /// the guideline budgets cannot see. Lengths only: no allocation, no copy.
    pub fn payloadBytes(self: RegEntry) Error!usize {
        const def = self.definition;
        var bytes: usize = 0;
        bytes = try addText(bytes, def.name);
        bytes = try addText(bytes, def.description);
        bytes = try addText(bytes, def.parameters);
        if (def.prompt_snippet) |snippet| bytes = try addText(bytes, snippet);
        if (def.prompt_guidelines) |guides| {
            for (guides) |guide| bytes = try addText(bytes, guide);
        }
        const src = self.source_info;
        bytes = try addText(bytes, src.path);
        bytes = try addText(bytes, src.source);
        bytes = try addText(bytes, src.scope);
        bytes = try addText(bytes, src.origin);
        if (src.baseDir) |dir| bytes = try addText(bytes, dir);
        return bytes;
    }

    /// Validate resource bounds without allocating. Even overwritten definitions
    /// must be checked, although their text will never be cloned by Active.
    pub fn checkBounds(self: RegEntry) Error!void {
        try checkName(self.definition.name);
        // Guideline budgets first: they are the stricter, dedupe-specific caps.
        _ = try self.guidelineBytes();
        _ = try self.payloadBytes();
    }

    /// Deep copy. On success the caller owns every field, or may use an arena.
    /// On failure no partial allocation is retained, even with a non-arena allocator.
    pub fn clone(self: RegEntry, alloc: Allocator) Error!RegEntry {
        try self.checkBounds();
        var out = self;
        out.definition.name = try copyText(alloc, self.definition.name);
        errdefer alloc.free(out.definition.name);
        out.definition.description = try copyText(alloc, self.definition.description);
        errdefer alloc.free(out.definition.description);
        out.definition.parameters = try copyText(alloc, self.definition.parameters);
        errdefer alloc.free(out.definition.parameters);
        out.definition.prompt_snippet = if (self.definition.prompt_snippet) |s| try copyText(alloc, s) else null;
        errdefer if (out.definition.prompt_snippet) |s| alloc.free(s);
        out.definition.prompt_guidelines = if (self.definition.prompt_guidelines) |g| try copyTexts(alloc, g) else null;
        errdefer if (out.definition.prompt_guidelines) |g| {
            freeNames(alloc, g);
            alloc.free(g);
        };
        out.source_info.path = try copyText(alloc, self.source_info.path);
        errdefer alloc.free(out.source_info.path);
        out.source_info.source = try copyText(alloc, self.source_info.source);
        errdefer alloc.free(out.source_info.source);
        out.source_info.scope = try copyText(alloc, self.source_info.scope);
        errdefer alloc.free(out.source_info.scope);
        out.source_info.origin = try copyText(alloc, self.source_info.origin);
        errdefer alloc.free(out.source_info.origin);
        out.source_info.baseDir = if (self.source_info.baseDir) |dir| try copyText(alloc, dir) else null;
        return out;
    }

    /// Only for a successful clone; never call on borrowed/static registrations.
    pub fn deinitOwned(self: RegEntry, alloc: Allocator) void {
        alloc.free(self.definition.name);
        alloc.free(self.definition.description);
        alloc.free(self.definition.parameters);
        if (self.definition.prompt_snippet) |s| alloc.free(s);
        if (self.definition.prompt_guidelines) |g| {
            freeNames(alloc, g);
            alloc.free(g);
        }
        alloc.free(self.source_info.path);
        alloc.free(self.source_info.source);
        alloc.free(self.source_info.scope);
        alloc.free(self.source_info.origin);
        if (self.source_info.baseDir) |dir| alloc.free(dir);
    }

    pub fn info(self: RegEntry) ToolInfo {
        const def = self.definition;
        return .{ .name = def.name, .description = def.description, .parameters = def.parameters, .promptGuidelines = def.prompt_guidelines, .sourceInfo = self.source_info };
    }

    pub fn promptDef(self: RegEntry) prompt.ToolDef {
        const def = self.definition;
        return .{ .name = def.name, .prompt_snippet = def.prompt_snippet, .prompt_guidelines = def.prompt_guidelines };
    }
};

/// EH15: a returned failure is NOT a thrown/loop-synthesized error in Pi.
/// Borrowed text/details; execution and session-store ownership remain X1c.
pub const Outcome = struct {
    pub const Kind = enum { ok, returned_failure, thrown };
    kind: Kind = .ok,
    text: []const u8,
    details_json: ?[]const u8 = null,

    pub fn isError(self: Outcome) bool {
        return self.kind == .thrown;
    }
    pub fn details(self: Outcome) ?[]const u8 {
        return if (self.kind == .thrown) "{}" else self.details_json;
    }
};
