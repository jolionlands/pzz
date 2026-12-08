//! CM-10 item 7: what `prepareCodemodeLoadout` costs, and what caching it saves.
//!
//! Pi renders the `codemode` description once per loadout change: `prepareLoadout` runs when the
//! tool set changes, and `createCodemodeDescription` (`extensions/codemode/tool.js:124-160`) walks
//! every listed tool, parses its JSON schema and renders one TypeScript section for it. pz's
//! `Runtime.registry()` prepared the loadout on **every** registry build while the codemode tool was
//! active (`src/core/tools/builtin.zig` `finishPiRegistry`), so a profile with 500 MCP tools paid
//! the whole render per request, for text that had not changed.
//!
//! This file measures that with a counting allocator (`CountingAllocator`) over a catalogue of
//! `tool_count` tools — a deterministic quantity, unlike a wall clock, and the one the plan's
//! CM-10 note asks for ("Measure it with a counting allocator or instruction counter"). Two builds
//! of the same registry are measured:
//!
//!   * before (`codemode_loadout.prepare`, the CM-9 behaviour): the second build renders every
//!     section again, so it costs the same as the first;
//!   * after (`codemode_loadout.Cache.prepare`, CM-10 item 7): the fingerprint of the registry's
//!     inputs matches, so the second build allocates nothing for the render.
//!
//! Selected with `zig build test -Dtest-filter=CM10-COST`.

const std = @import("std");
const testing = std.testing;

const tools = @import("../core/tools.zig");
const codemode = @import("../core/tools/codemode.zig");
const codemode_loadout = @import("../core/tools/codemode_loadout.zig");

/// The catalogue size the measurement uses: a profile with the owner's 31 bmcp servers is in this
/// order of magnitude, and 500 makes the per-tool cost visible.
const tool_count = 500;

/// What one measured call allocated.
const Cost = struct {
    blocks: usize = 0,
    bytes: usize = 0,

    pub fn format(self: Cost, writer: *std.Io.Writer) std.Io.Writer.Error!void {
        try writer.print("{d} blocks / {d} bytes", .{ self.blocks, self.bytes });
    }
};

/// Counts blocks and bytes; resizes and remaps are forwarded so the count is of new blocks, which
/// is what a render allocates (`ArrayList` growth goes through remap where it can).
const CountingAllocator = struct {
    inner: std.mem.Allocator,
    blocks: usize = 0,
    bytes: usize = 0,

    fn allocator(self: *CountingAllocator) std.mem.Allocator {
        return .{ .ptr = self, .vtable = &.{ .alloc = alloc, .resize = resize, .remap = remap, .free = free } };
    }

    fn reset(self: *CountingAllocator) void {
        self.blocks = 0;
        self.bytes = 0;
    }

    fn cost(self: *const CountingAllocator) Cost {
        return .{ .blocks = self.blocks, .bytes = self.bytes };
    }

    fn alloc(ctx: *anyopaque, len: usize, alignment: std.mem.Alignment, ret_addr: usize) ?[*]u8 {
        const self: *CountingAllocator = @ptrCast(@alignCast(ctx));
        const memory = self.inner.rawAlloc(len, alignment, ret_addr) orelse return null;
        self.blocks += 1;
        self.bytes += len;
        return memory;
    }

    fn resize(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ret_addr: usize) bool {
        const self: *CountingAllocator = @ptrCast(@alignCast(ctx));
        const grew = self.inner.rawResize(memory, alignment, new_len, ret_addr);
        if (grew and new_len > memory.len) self.bytes += new_len - memory.len;
        return grew;
    }

    fn remap(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ret_addr: usize) ?[*]u8 {
        const self: *CountingAllocator = @ptrCast(@alignCast(ctx));
        const moved = self.inner.rawRemap(memory, alignment, new_len, ret_addr) orelse return null;
        if (new_len > memory.len) self.bytes += new_len - memory.len;
        return moved;
    }

    fn free(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, ret_addr: usize) void {
        const self: *CountingAllocator = @ptrCast(@alignCast(ctx));
        self.inner.rawFree(memory, alignment, ret_addr);
    }
};

/// The rows the measurement registry is made of. Dispatch never runs: the measurement is about the
/// description text.
const Stub = struct {
    dispatch: tools.Dispatch = .{ .vt = &tools.Dispatch.Bind(@This(), run).vt },

    fn run(_: *@This(), _: tools.Call, _: *tools.Sink) anyerror!tools.Result {
        return error.Unreachable;
    }
};

/// The catalogue: `tool_count` MCP tools with a description and a four-property schema each, plus
/// the two declared builtin tools a mode-`on` run rewrites. The strings live in `scratch`.
const Fixture = struct {
    rows: []tools.Entry,
    names: [tool_count][40]u8 = undefined,
    schemas: [tool_count][320]u8 = undefined,
    descriptions: [tool_count][192]u8 = undefined,

    fn init(a: std.mem.Allocator, stub: *Stub) !Fixture {
        var self: Fixture = .{ .rows = try a.alloc(tools.Entry, tool_count + 2) };
        for (0..tool_count) |i| {
            const name = try std.fmt.bufPrint(&self.names[i], "mcp__kb__document_search_{d:0>3}", .{i});
            const description = try std.fmt.bufPrint(
                &self.descriptions[i],
                "Search the knowledge base for documents matching a query. Returns ranked documents with their ids, titles and snippets; tool number {d} of the catalogue.",
                .{i},
            );
            const schema = try std.fmt.bufPrint(
                &self.schemas[i],
                "{{\"type\":\"object\",\"required\":[\"query\"],\"properties\":{{\"query\":{{\"type\":\"string\",\"description\":\"Full-text query {d}\"}},\"limit\":{{\"type\":\"integer\",\"minimum\":1,\"maximum\":50}},\"mode\":{{\"type\":\"string\",\"enum\":[\"fast\",\"thorough\"]}},\"since\":{{\"type\":\"string\",\"format\":\"date\"}}}}}}",
                .{i},
            );
            self.rows[i] = .{
                .name = name,
                .kind = .mcp,
                .spec = .{
                    .kind = .mcp,
                    .desc = description,
                    .params = &.{},
                    .schema_json = schema,
                    .out = .{ .max_bytes = 64 * 1024, .stream = false },
                    .timeout_ms = 0,
                    .destructive = false,
                },
                .dispatch = &stub.dispatch,
                // A `codemode` exposure: mode `on` lists it (`tool.js:222-232`), which is the
                // render the cache removes.
                .exposure = .codemode,
            };
        }
        self.rows[tool_count] = .{
            .name = "read",
            .kind = .bash,
            .spec = .{
                .kind = .bash,
                .desc = "Read a file from the local filesystem.",
                .params = &.{},
                .schema_json = "{\"type\":\"object\",\"required\":[\"path\"],\"properties\":{\"path\":{\"type\":\"string\"}}}",
                .out = .{ .max_bytes = 64 * 1024, .stream = false },
                .timeout_ms = 0,
                .destructive = false,
            },
            .dispatch = &stub.dispatch,
            .exposure = .direct,
        };
        self.rows[tool_count + 1] = .{
            .name = codemode.CODEMODE_TOOL_NAME,
            .kind = .codemode,
            .spec = .{
                .kind = .codemode,
                .desc = codemode.DESCRIPTION_INTRO,
                .params = &.{},
                .schema_json = codemode.codemodeSchema,
                .out = .{ .max_bytes = 64 * 1024, .stream = false },
                .timeout_ms = 0,
                .destructive = false,
            },
            .dispatch = &stub.dispatch,
            .exposure = .direct,
        };
        return self;
    }

    fn deinit(self: *Fixture, a: std.mem.Allocator) void {
        a.free(self.rows);
        self.* = undefined;
    }
};

test "CM10-COST codemode description: an unchanged registry re-renders nothing" {
    const a = testing.allocator;
    var stub: Stub = .{};
    var fixture = try Fixture.init(a, &stub);
    defer fixture.deinit(a);
    const reg = tools.Registry.init(fixture.rows);
    const options: codemode_loadout.Options = .{ .active = true, .mode = .on };

    // ── before: `prepare` on every build (the CM-9 behaviour) ────────────────────────────────
    var counting = CountingAllocator{ .inner = a };
    const counting_alloc = counting.allocator();
    var first = try codemode_loadout.prepare(counting_alloc, reg, options);
    const before_first = counting.cost();
    counting.reset();
    var second = try codemode_loadout.prepare(counting_alloc, reg, options);
    const before_second = counting.cost();
    // The two builds render byte-identical text, and the second one paid for it again.
    try testing.expectEqualStrings(first.description, second.description);
    try testing.expect(before_second.bytes > 0);
    try testing.expect(before_second.bytes * 10 > before_first.bytes * 9);
    // The description is the catalogue's: sections under `Nested tools:` for the MCP tools that fit
    // the inline budget (the render touches every one; `selectCatalog` cuts afterwards), and the
    // declared `read` tool is rewritten instead (`tool.js:213-217,222-232`).
    try testing.expect(std.mem.count(u8, first.description, "### `") > 0);
    try testing.expect(std.mem.indexOf(u8, first.description, "### `read`") == null);
    try testing.expectEqual(@as(usize, 1), first.descriptions.len);
    try testing.expect(std.mem.endsWith(u8, first.descriptions[0].description, "resolves to a string."));
    first.deinit();
    second.deinit();

    // ── after: the same two builds through the cache ─────────────────────────────────────────
    var cache: codemode_loadout.Cache = .{};
    defer cache.deinit();
    counting.reset();
    const cached_first = try cache.prepare(counting_alloc, reg, options);
    const after_first = counting.cost();
    counting.reset();
    const cached_second = try cache.prepare(counting_alloc, reg, options);
    const after_second = counting.cost();
    // The hit returns the very same text — no re-render, no copy.
    try testing.expectEqualStrings(cached_first.description, cached_second.description);
    try testing.expectEqual(@as(u64, 1), cache.hits);
    try testing.expectEqual(@as(u64, 1), cache.misses);
    // A hit allocates nothing for the render (the fingerprint is hashing, not allocation).
    try testing.expectEqual(@as(usize, 0), after_second.blocks);
    try testing.expectEqual(@as(usize, 0), after_second.bytes);
    // A changed registry is a miss, and the new render carries the new text: the declared `read`
    // tool's rewritten description names the changed input. The cached loadout's text is copied
    // first — the next `prepare` replaces it in place (the pointer is valid until then).
    const saved_read = try a.dupe(u8, cached_first.declarationOf("read").?);
    defer a.free(saved_read);
    const changed_desc = "Read a file from the local filesystem (now with a different description).";
    fixture.rows[tool_count].spec.desc = changed_desc;
    const changed = try cache.prepare(counting_alloc, reg, options);
    try testing.expectEqual(@as(u64, 1), cache.hits);
    try testing.expectEqual(@as(u64, 2), cache.misses);
    const changed_read = changed.declarationOf("read") orelse return error.TestUnexpectedResult;
    try testing.expect(std.mem.startsWith(u8, changed_read, changed_desc));
    try testing.expect(!std.mem.eql(u8, changed_read, saved_read));

    // The measurement, on stderr, so a green run still shows the numbers.
    std.debug.print(
        "CM10-COST codemode description over {d} tools ({d} description chars): before, build 1 = {f}, build 2 = {f}; after, build 1 = {f}, build 2 = {f}\n",
        .{ tool_count, changed.description.len, before_first, before_second, after_first, after_second },
    );
}
