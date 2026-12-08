//! The tool surface of a Pi-profile run: every tool the run registers, whether a request
//! declares it, and what its declaration weighs.
//!
//! The declarations ride in every request. `--inspect-pi-profile` prints this listing
//! (`pi_prompt.tool_surface`), so the cost of a profile's tools can be read without capturing
//! a request.
const std = @import("std");
const core = @import("../core.zig");

const Allocator = std.mem.Allocator;

/// What the listing covers and what its sizes are. It is measured on the registry a run builds
/// from the profile's tool selection alone: no MCP server is started for an inspection, and
/// the settings of pz's own configuration (patch mode, codemode) are at their defaults.
pub const note = "Tools a run of this profile registers before an MCP server connects, with pz's default settings. bytes = name + description + parameter schema, before the provider's framing.";

/// One registered tool.
pub const Tool = struct {
    name: []const u8,
    /// `declared`: every request carries the declaration. `deferred`: registered, and declared
    /// once `tool_search` loads it. `undeclared`: registered and callable, and no request of
    /// this run declares it.
    state: []const u8,
    description_bytes: usize,
    schema_bytes: usize,
    /// The name, the description and the schema together.
    bytes: usize,
};

/// The listing as the inspection prints it. The tools are in registry order, which is the
/// order of a request's declarations.
pub const Report = struct {
    note: []const u8 = note,
    declared: usize = 0,
    declared_bytes: usize = 0,
    deferred: usize = 0,
    deferred_bytes: usize = 0,
    /// Whether the run declares `tool_search`, the tool that loads the deferred ones.
    tool_search: bool = false,
    tools: []const Tool = &.{},
};

pub const Surface = struct {
    alloc: Allocator,
    report: Report,

    pub fn deinit(self: *Surface) void {
        self.alloc.free(self.report.tools);
        self.* = undefined;
    }
};

/// Measures every entry of the registry as a request would declare it (`loop.buildReqTool`).
/// The names are the registry's own and live as long as it does.
pub fn measure(alloc: Allocator, reg: core.tools.Registry) Allocator.Error!Surface {
    const listed = try alloc.alloc(Tool, reg.entries.len);
    errdefer alloc.free(listed);
    var report: Report = .{};
    for (reg.entries, listed) |entry, *slot| {
        // The schema of a tool without one of its own is written into memory; the only way
        // that write fails is the allocation.
        const declaration = core.loop.buildReqTool(alloc, entry) catch |err| switch (err) {
            error.OutOfMemory, error.WriteFailed => return error.OutOfMemory,
        };
        defer alloc.free(declaration.schema);
        const bytes = declaration.name.len + declaration.desc.len + declaration.schema.len;
        const declared = reg.declared(entry);
        slot.* = .{
            .name = entry.name,
            .state = if (declared) "declared" else if (entry.exposure == .deferred) "deferred" else "undeclared",
            .description_bytes = declaration.desc.len,
            .schema_bytes = declaration.schema.len,
            .bytes = bytes,
        };
        if (declared) {
            report.declared += 1;
            report.declared_bytes += bytes;
            if (std.mem.eql(u8, entry.name, core.tools.builtin.tool_search.tool_name)) report.tool_search = true;
        } else if (entry.exposure == .deferred) {
            report.deferred += 1;
            report.deferred_bytes += bytes;
        }
    }
    report.tools = listed;
    return .{ .alloc = alloc, .report = report };
}

test "P44 tool surface: a loaded tool moves from deferred to declared, and a failed allocation unwinds" {
    const alloc = std.testing.allocator;
    var runtime = core.tools.builtin.Runtime.init(.{
        .alloc = alloc,
        .tool_mask = core.tools.builtin.mask_all,
        .tool_ceiling = core.tools.builtin.mask_all,
        .pi = .{ .order = &.{ "read", "tool_search" }, .deferred = &.{"hub_supervisor_list"}, .hub = true },
    });
    defer runtime.deinit();
    const reg = runtime.registry();

    var before = try measure(alloc, reg);
    defer before.deinit();
    try std.testing.expectEqual(@as(usize, 3), before.report.tools.len);
    try std.testing.expectEqual(@as(usize, 2), before.report.declared);
    try std.testing.expectEqual(@as(usize, 1), before.report.deferred);
    try std.testing.expect(before.report.tool_search);
    try std.testing.expectEqualStrings("deferred", before.report.tools[2].state);
    try std.testing.expectEqual(before.report.declared_bytes, before.report.tools[0].bytes + before.report.tools[1].bytes);
    try std.testing.expectEqual(before.report.deferred_bytes, before.report.tools[2].bytes);

    // What `tool_search` does when it loads the tool.
    try runtime.activation.activate(&.{"hub_supervisor_list"});
    var after = try measure(alloc, reg);
    defer after.deinit();
    try std.testing.expectEqual(@as(usize, 3), after.report.declared);
    try std.testing.expectEqual(@as(usize, 0), after.report.deferred);
    try std.testing.expectEqualStrings("declared", after.report.tools[2].state);
    try std.testing.expectEqual(before.report.declared_bytes + before.report.deferred_bytes, after.report.declared_bytes);

    // Every allocation of a measurement can fail: the error is the allocator's and nothing leaks
    // (the testing allocator under the failing one reports a leak).
    var failures: usize = 0;
    while (true) : (failures += 1) {
        var failing = std.testing.FailingAllocator.init(alloc, .{ .fail_index = failures });
        var surface = measure(failing.allocator(), reg) catch |err| {
            try std.testing.expectEqual(error.OutOfMemory, err);
            continue;
        };
        surface.deinit();
        break;
    }
    try std.testing.expect(failures > 0);
}
