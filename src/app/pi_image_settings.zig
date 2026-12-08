//! Pi `settings.images` for a Pi-profile run.
//!
//! pi's schema has two keys in the block (`core/settings-schema.js:78-84`,
//! `core/settings-defaults.js:41-43`):
//!
//!  * `images.autoResize` (default true), read by
//!    `core/settings-manager.js` `getImageAutoResize()`:
//!    `return this.settings.images?.autoResize ?? SETTINGS_DEFAULTS.images.autoResize;`
//!    Its caller is `AgentSession._normalizePromptImages` and `_afterToolCall`,
//!    which hand it to `processImage` as `autoResizeImages`: off attaches the
//!    picture's own bytes, unresized and with no note (`utils/image-process.js`).
//!  * `images.blockImages` (default false), read by `getBlockImages()`
//!    (`core/settings-manager.js:1045-1047`:
//!    `return this.settings.images?.blockImages ?? SETTINGS_DEFAULTS.images.blockImages;`)
//!    and consumed by the SDK's `convertToLlm` image filter
//!    (`core/sdk.js:161-190`: an image block becomes the text
//!    `Image reading is disabled.`, and consecutive placeholders collapse).
//!    Its caller checks it for every request (`core/sdk.js:165`, "Check
//!    setting dynamically so mid-session changes take effect"), so pz reads it
//!    again for every request too (`Files.read`), and the core request
//!    builder applies it (`core/loop.zig`, `Opts.pi_block_images`).
//!
//! The settings layers merge the way pi merges them (`deepMergeSettings` over
//! the global file and the project file): an object merges one level down, and
//! a value that is not an object replaces the block. `settings.images` is then
//! read with JavaScript's `?.` and `??`: a missing block, a `null` block, or a
//! missing/`null` `autoResize` is pi's default `true`, and any other value is
//! used as it is, so `if (autoResizeImages)` is JavaScript truthiness.

const std = @import("std");
const prr = @import("pi_provider_retry.zig");
const iog = @import("iog");

const Value = std.json.Value;

/// `getImageAutoResize()` over pz's settings layers, global first.
///
/// The layers are pi's: the selected profile's settings, then pz's global
/// settings file, then the project one, each one `null` when it is not there.
pub fn resolveAutoResize(global: ?Value, project: ?Value) bool {
    return autoResizeOf(prr.effective(prr.children(.{ null, prr.member(global, "images"), prr.member(project, "images") }, "autoResize")));
}

/// `settings.images?.autoResize ?? SETTINGS_DEFAULTS.images.autoResize` for one
/// already-resolved value, as `if (autoResizeImages)` reads it.
pub fn autoResizeOf(value: ?Value) bool {
    const leaf = value orelse return true;
    return switch (leaf) {
        .null => true,
        .bool => |b| b,
        .integer => |n| n != 0,
        .float => |n| n != 0,
        .number_string => |text| truthyNumber(text),
        .string => |text| text.len > 0,
        // An object or an array is truthy in JavaScript.
        .object, .array => true,
    };
}

/// `getBlockImages()` over pz's settings layers, global first.
///
/// The layers are pi's: the selected profile's settings, then pz's global
/// settings file, then the project one, each one `null` when it is not there.
/// `core/settings-manager.js:1045`:
/// `return this.settings.images?.blockImages ?? SETTINGS_DEFAULTS.images.blockImages;`
pub fn resolveBlockImages(global: ?Value, project: ?Value) bool {
    return blockImagesOf(prr.effective(prr.children(.{ null, prr.member(global, "images"), prr.member(project, "images") }, "blockImages")));
}

/// `settings.images?.blockImages ?? SETTINGS_DEFAULTS.images.blockImages` for
/// one already-resolved value (`core/settings-defaults.js:42`:
/// `blockImages: false`), as `if (!settingsManager.getBlockImages())` reads it.
pub fn blockImagesOf(value: ?Value) bool {
    const leaf = value orelse return false;
    return switch (leaf) {
        .null => false,
        .bool => |b| b,
        .integer => |n| n != 0,
        .float => |n| n != 0,
        .number_string => |text| truthyNumber(text),
        .string => |text| text.len > 0,
        // An object or an array is truthy in JavaScript.
        .object, .array => true,
    };
}

/// The settings files `getBlockImages()` reads, as files on disk.
///
/// Pi reads the value again for every request (`core/sdk.js:165`: "Check
/// setting dynamically so mid-session changes take effect"), so pz reads the
/// files again for every request: a change the settings selector writes
/// applies to the next request.
pub const Files = struct {
    /// pi's agent-level settings: the selected profile's `settings.json`, the
    /// file the settings selector writes (`/settings`).
    global: ?[]const u8 = null,
    /// The project settings file, on top of the agent-level one
    /// (`.pz/settings.json` of the run's directory).
    project: ?[]const u8 = null,

    /// `getBlockImages()` over the files, read now.
    ///
    /// A file that is not there, or that does not parse, sets nothing: it is
    /// one missing layer, and a request is never refused over a setting
    /// (`settings-manager.js` reads its own settings the same way).
    pub fn read(self: Files, alloc: std.mem.Allocator) bool {
        var arena_state = std.heap.ArenaAllocator.init(alloc);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        return resolveBlockImages(readLayer(arena, self.global), readLayer(arena, self.project));
    }
};

fn readLayer(arena: std.mem.Allocator, path: ?[]const u8) ?Value {
    const file = iog.openFile(std.Io.Dir.cwd(), path orelse return null, .{}) catch return null;
    defer iog.close(file);
    const bytes = iog.readFileAllocHandle(arena, file, 4 * 1024 * 1024) catch return null;
    const parsed = std.json.parseFromSlice(Value, arena, bytes, .{}) catch return null;
    return parsed.value;
}

/// A number JavaScript would parse from the text of a JSON number. A string
/// that parses to zero or to NaN is falsy; `settings` values here are written
/// by `std.json`, so this only decides the `0`/`0.0`/`-0` case.
fn truthyNumber(text: []const u8) bool {
    const n = std.fmt.parseFloat(f64, text) catch return false;
    return n != 0 and !std.math.isNan(n);
}

test "PI140-B6F2 images.autoResize defaults to true, as pi's does" {
    // `settings.images?.autoResize ?? SETTINGS_DEFAULTS.images.autoResize`
    // with `SETTINGS_DEFAULTS.images.autoResize = true`.
    try std.testing.expect(resolveAutoResize(null, null));
    try std.testing.expect(autoResizeOf(null));
    // A `null` block leaves the key unset: `settings.images?.autoResize` is
    // `undefined`, and `?? true` decides.
    try std.testing.expect(autoResizeOf(Value{ .null = {} }));
}

test "PI140-B6F2 a project images.autoResize wins over the global one" {
    // `deepMergeSettings(global, project)`: the project layer is on top.
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const alloc = arena_state.allocator();
    const global = try std.json.parseFromSliceLeaky(Value, alloc, "{\"images\":{\"autoResize\":false}}", .{ .allocate = .alloc_if_needed });
    const project = try std.json.parseFromSliceLeaky(Value, alloc, "{\"images\":{\"autoResize\":true}}", .{ .allocate = .alloc_if_needed });
    try std.testing.expect(resolveAutoResize(global, project));
    try std.testing.expect(!resolveAutoResize(global, null));
    try std.testing.expect(!resolveAutoResize(null, global));
    // `blockImages` in the project layer does not disturb `autoResize` from
    // the global one: an object merges one level down.
    const block_only = try std.json.parseFromSliceLeaky(Value, alloc, "{\"images\":{\"blockImages\":true}}", .{ .allocate = .alloc_if_needed });
    try std.testing.expect(!resolveAutoResize(global, block_only));
}

test "PI140-B6F2 a value that is not a boolean is JavaScript truthiness" {
    // `if (autoResizeImages)`: 0, "" and null are falsy, everything else is
    // truthy, and pi never refuses the settings file over the type.
    try std.testing.expect(!autoResizeOf(.{ .bool = false }));
    try std.testing.expect(autoResizeOf(.{ .bool = true }));
    try std.testing.expect(!autoResizeOf(.{ .integer = 0 }));
    try std.testing.expect(autoResizeOf(.{ .integer = 2 }));
    try std.testing.expect(!autoResizeOf(.{ .string = "" }));
    try std.testing.expect(autoResizeOf(.{ .string = "no" }));
    // `settings.images = 5`: `5?.autoResize` is `undefined`, so the default.
    try std.testing.expect(resolveAutoResize(.{ .integer = 5 }, null));
}

// ── R-18: `settings.images.blockImages` (`core/sdk.js:161-190`) ────────────

test "R18 images.blockImages is read pi's way: the default, the layers and the files" {
    // `getBlockImages()` (`core/settings-manager.js:1045-1047`):
    // `return this.settings.images?.blockImages ?? SETTINGS_DEFAULTS.images.blockImages;`
    // with `SETTINGS_DEFAULTS.images.blockImages === false`
    // (`core/settings-defaults.js:42`).
    try std.testing.expect(!resolveBlockImages(null, null));
    try std.testing.expect(!blockImagesOf(null));
    // A `null` block leaves the key unset, and a `null` key is pi's default.
    try std.testing.expect(!blockImagesOf(Value{ .null = {} }));
    try std.testing.expect(blockImagesOf(Value{ .bool = true }));
    try std.testing.expect(!blockImagesOf(Value{ .bool = false }));
    // A value that is not a boolean is JavaScript truthiness.
    try std.testing.expect(!blockImagesOf(.{ .integer = 0 }));
    try std.testing.expect(blockImagesOf(.{ .integer = 2 }));
    try std.testing.expect(!blockImagesOf(.{ .string = "" }));
    try std.testing.expect(blockImagesOf(.{ .string = "no" }));

    const alloc = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    // `deepMergeSettings(global, project)`: the project layer is on top.
    const global = try std.json.parseFromSliceLeaky(Value, arena, "{\"images\":{\"blockImages\":true}}", .{ .allocate = .alloc_if_needed });
    const project = try std.json.parseFromSliceLeaky(Value, arena, "{\"images\":{\"blockImages\":false}}", .{ .allocate = .alloc_if_needed });
    try std.testing.expect(!resolveBlockImages(global, project));
    try std.testing.expect(resolveBlockImages(global, null));
    try std.testing.expect(resolveBlockImages(null, global));
    // `images.autoResize` in one layer does not disturb `blockImages` in the
    // other: an object merges one level down.
    const resize_only = try std.json.parseFromSliceLeaky(Value, arena, "{\"images\":{\"autoResize\":false}}", .{ .allocate = .alloc_if_needed });
    try std.testing.expect(!resolveBlockImages(resize_only, null));
    try std.testing.expect(resolveBlockImages(global, resize_only));

    // The files: `core/sdk.js:165` reads the setting again for every request,
    // so pz opens the settings files again for every request.
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(iog.get(), "agent");
    try tmp.dir.createDirPath(iog.get(), "project");
    try tmp.dir.writeFile(iog.get(), .{ .sub_path = "agent/settings.json", .data = "{\"images\":{\"blockImages\":true}}" });
    try tmp.dir.writeFile(iog.get(), .{ .sub_path = "project/settings.json", .data = "{\"images\":{\"blockImages\":false}}" });
    const agent_path = try iog.realpathAlloc(alloc, tmp.dir, "agent/settings.json");
    defer alloc.free(agent_path);
    const project_path = try iog.realpathAlloc(alloc, tmp.dir, "project/settings.json");
    defer alloc.free(project_path);

    const files: Files = .{ .global = agent_path, .project = project_path };
    // The project setting wins over the global one.
    try std.testing.expect(!files.read(alloc));
    try std.testing.expect((Files{ .global = agent_path }).read(alloc));
    // A change to the file applies to the next read, as a change in
    // `/settings` applies to the next request.
    try tmp.dir.writeFile(iog.get(), .{ .sub_path = "project/settings.json", .data = "{\"images\":{\"blockImages\":true}}" });
    try std.testing.expect(files.read(alloc));
    // A file that is not there is one missing layer, not a refusal.
    const missing = try std.fs.path.join(alloc, &.{ agent_path, "no-such-settings.json" });
    defer alloc.free(missing);
    try std.testing.expect((Files{ .global = agent_path, .project = missing }).read(alloc));
}

test "R18 a relative settings path is read from the working directory" {
    // The run's directory, and so the project settings path, can be relative
    // (the C05a runtime tests run in `.`); the reader must open it, not assert
    // that it is absolute.
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(iog.get(), .{ .sub_path = "settings.json", .data = "{\"images\":{\"blockImages\":true}}" });
    const rel = try std.fs.path.join(alloc, &.{ ".zig-cache", "tmp", tmp.sub_path[0..], "settings.json" });
    defer alloc.free(rel);
    try std.testing.expect(!std.fs.path.isAbsolute(rel));
    try iog.access(std.Io.Dir.cwd(), rel);
    try std.testing.expect((Files{ .project = rel }).read(alloc));
}
