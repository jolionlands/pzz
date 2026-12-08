//! Installed tool data only; publishing/dispatch belongs to I3/X1, not this module.
const std = @import("std");
pub const name = "apply_patch";
pub const label = "apply_patch";
pub const description = @embedFile("p22_reference/apply_patch_description.txt");
pub const description_sha256 = "8f7b6d37c05486bee3dc67bdaf3d9222905d354e9f76ecf57fb614023da9fcdc";
pub const snippet = "Apply Codex-style structured patch edits to files (Add/Delete/Update + Move + @@ hunks)";
pub const guidelines: []const []const u8 = &.{
    "Use apply_patch for file edits when it is active: provide the full patch text in the input field, including *** Begin Patch / *** End Patch and Add/Delete/Update headers.",
    "With apply_patch active, prefer it over edit and write for multi-file or multi-hunk changes; prefix every new line with +, including when creating a file.",
};
pub const parameters = "{\"type\":\"object\",\"required\":[\"input\"],\"properties\":{\"input\":{\"type\":\"string\",\"description\":\"The entire contents of the apply_patch command\"}}}";

pub fn json(a: std.mem.Allocator) ![]u8 {
    const schema = try std.json.parseFromSlice(std.json.Value, a, parameters, .{});
    defer schema.deinit();
    return std.json.Stringify.valueAlloc(a, .{
        .name = @as([]const u8, name),
        .label = @as([]const u8, label),
        .description = @as([]const u8, description),
        .descriptionSha256 = @as([]const u8, description_sha256),
        .promptSnippet = @as([]const u8, snippet),
        .promptGuidelines = guidelines,
        .parameters = schema.value,
    }, .{ .emit_null_optional_fields = true });
}
