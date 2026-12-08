
const std = @import("std");
const iog = @import("iog");
const cli = @import("cli.zig");

test "P08 gemini-cli: the extension and an auth.json credential both list and select the provider's models" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(iog.get(), "extensions");
    try iog.writeFile(tmp.dir, "models.json", "{\"providers\":{}}");
    const profile_path = try iog.realpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(profile_path);

    // The owner's profile: the extension file registers the provider, and the
    // auth.json entry is the OAuth credential.
    try iog.writeFile(tmp.dir, "extensions/provider-gemini-cli.ts", "// the owner's provider extension\n");
    try iog.writeFile(tmp.dir, "auth.json",
        \\{"google-gemini-cli":{"type":"oauth","access":"fake-access","refresh":"fake-refresh","expires":4102444800000,"projectId":"stored-project"}}
    );

    var listed = try cli.parse(alloc, tmp.dir, &.{ "--pi-profile", profile_path, "--no-config", "--list-models" }, .{ .home = profile_path });
    defer listed.deinit(alloc);
    try std.testing.expect(listed == .list_models);
    try std.testing.expect(std.mem.indexOf(u8, listed.list_models, "google-gemini-cli") != null);
    try std.testing.expect(std.mem.indexOf(u8, listed.list_models, "gemini-3.1-flash-lite-preview") != null);
    try std.testing.expect(std.mem.indexOf(u8, listed.list_models, "fake-access") == null);

    // pi-ai's built-in is enabled by the credential alone, even when the
    // extension file is not in the profile.
    try tmp.dir.deleteFile(iog.get(), "extensions/provider-gemini-cli.ts");
    var auth_only = try cli.parse(alloc, tmp.dir, &.{ "--pi-profile", profile_path, "--no-config", "--list-models", "gemini-3.1-pro" }, .{ .home = profile_path });
    defer auth_only.deinit(alloc);
    try std.testing.expect(auth_only == .list_models);
    try std.testing.expect(std.mem.indexOf(u8, auth_only.list_models, "google-gemini-cli") != null);
    try std.testing.expect(std.mem.indexOf(u8, auth_only.list_models, "gemini-3.1-pro-preview") != null);

    // ... and the extension alone enables the provider, the way the profile
    // Pi loads would register it.
    try tmp.dir.deleteFile(iog.get(), "auth.json");
    try iog.writeFile(tmp.dir, "extensions/provider-gemini-cli.ts", "// the owner's provider extension\n");
    var extension_only = try cli.parse(alloc, tmp.dir, &.{ "--pi-profile", profile_path, "--no-config", "--list-models", "gemini-3.1-flash-lite" }, .{ .home = profile_path });
    defer extension_only.deinit(alloc);
    try std.testing.expect(extension_only == .list_models);
    try std.testing.expect(std.mem.indexOf(u8, extension_only.list_models, "google-gemini-cli") != null);
    try std.testing.expect(std.mem.indexOf(u8, extension_only.list_models, "gemini-3.1-flash-lite-preview") != null);

    // A profile with no models.json at all still has the extension's provider:
    // pi's built-in catalog does not depend on a user file.
    try tmp.dir.deleteFile(iog.get(), "models.json");
    var no_models = try cli.parse(alloc, tmp.dir, &.{ "--pi-profile", profile_path, "--no-config", "--list-models" }, .{ .home = profile_path });
    defer no_models.deinit(alloc);
    try std.testing.expect(no_models == .list_models);
    try std.testing.expect(std.mem.indexOf(u8, no_models.list_models, "google-gemini-cli") != null);
}
