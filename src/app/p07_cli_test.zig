const std = @import("std");
const iog = @import("iog");
const cli = @import("cli.zig");

test "P07 antigravity: an auth.json credential alone lists the provider and its Claude/GPT-OSS models" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try iog.writeFile(tmp.dir, "models.json", "{\"providers\":{}}");
    try iog.writeFile(tmp.dir, "auth.json",
        \\{"google-antigravity":{"type":"oauth","access":"fake-access","refresh":"fake-refresh","expires":4102444800000}}
    );
    const profile_path = try iog.realpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(profile_path);

    var listed = try cli.parse(alloc, tmp.dir, &.{ "--pi-profile", profile_path, "--no-config", "--list-models" }, .{ .home = profile_path });
    defer listed.deinit(alloc);
    try std.testing.expect(listed == .list_models);
    try std.testing.expect(std.mem.indexOf(u8, listed.list_models, "google-antigravity") != null);
    try std.testing.expect(std.mem.indexOf(u8, listed.list_models, "claude-sonnet-4-6") != null);
    try std.testing.expect(std.mem.indexOf(u8, listed.list_models, "claude-opus-4-6-thinking") != null);
    try std.testing.expect(std.mem.indexOf(u8, listed.list_models, "gpt-oss-120b-medium") != null);

    var searched = try cli.parse(alloc, tmp.dir, &.{ "--pi-profile", profile_path, "--no-config", "--list-models", "gpt-oss" }, .{ .home = profile_path });
    defer searched.deinit(alloc);
    try std.testing.expect(searched == .list_models);
    try std.testing.expect(std.mem.indexOf(u8, searched.list_models, "gpt-oss-120b-medium") != null);
    try std.testing.expect(std.mem.indexOf(u8, searched.list_models, "claude-sonnet-4-6") == null);

    // The extension file alone enables the provider too.
    try tmp.dir.deleteFile(iog.get(), "auth.json");
    try tmp.dir.createDirPath(iog.get(), "extensions");
    try iog.writeFile(tmp.dir, "extensions/provider-antigravity.ts", "// the owner's provider extension\n");
    var extension_only = try cli.parse(alloc, tmp.dir, &.{ "--pi-profile", profile_path, "--no-config", "--list-models", "claude-opus" }, .{ .home = profile_path });
    defer extension_only.deinit(alloc);
    try std.testing.expect(extension_only == .list_models);
    try std.testing.expect(std.mem.indexOf(u8, extension_only.list_models, "google-antigravity") != null);
    try std.testing.expect(std.mem.indexOf(u8, extension_only.list_models, "claude-opus-4-6-thinking") != null);
}
