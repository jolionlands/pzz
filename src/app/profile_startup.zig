//! Filesystem and reporting adapter for an explicitly selected Pi profile.
const std = @import("std");
const iog = @import("iog");
const pi = @import("pi_profile.zig");
const config = @import("config.zig");
const args = @import("args.zig");
const builtin = @import("builtin");
const plugin = @import("../core/tools/plugin.zig");
const plugin_enable = @import("plugin_enable.zig");
const pi_drift = @import("pi_drift.zig");
const tool_surface = @import("tool_surface.zig");

pub const Error = pi.Error || error{ ProfileHomeRequired, InvalidProfileThinking, ProfileHostUnavailable };

extern "kernel32" fn GetComputerNameW(buffer: [*]u16, size: *u32) callconv(.winapi) c_int;
extern "c" fn gethostname(buffer: [*]u8, length: usize) c_int;

/// The OS host name for outgoing pz identity, independent of context JSON.
pub fn hostName(alloc: std.mem.Allocator) Error![]u8 {
    if (builtin.os.tag == .windows) {
        var buffer: [256]u16 = undefined;
        var length: u32 = buffer.len;
        if (GetComputerNameW(&buffer, &length) == 0 or length == 0 or length > buffer.len) return error.ProfileHostUnavailable;
        return std.unicode.utf16LeToUtf8Alloc(alloc, buffer[0..length]) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return error.ProfileHostUnavailable,
        };
    }
    var buffer: [256]u8 = @splat(0);
    if (gethostname(&buffer, buffer.len) != 0) return error.ProfileHostUnavailable;
    const length = std.mem.indexOfScalar(u8, &buffer, 0) orelse return error.ProfileHostUnavailable;
    if (length == 0) return error.ProfileHostUnavailable;
    return alloc.dupe(u8, buffer[0..length]);
}

pub fn load(alloc: std.mem.Allocator, dir: std.Io.Dir, path: []const u8, home: ?[]const u8) Error!pi.Profile {
    const selected_home = home orelse return error.ProfileHomeRequired;
    const project = iog.realpathAlloc(alloc, dir, ".") catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.AccessDenied => return error.AccessDenied,
        else => return error.ReadFailed,
    };
    defer alloc.free(project);
    var context: u8 = 0;
    return pi.prepare(alloc, .{ .profile_dir = path, .home_dir = selected_home, .project_dir = project }, .{
        .context = &context,
        .readFn = readFile,
    });
}

pub fn baseline(profile: *const pi.Profile) Error!config.Baseline {
    const thinking = if (profile.default_thinking) |name|
        std.meta.stringToEnum(args.ThinkingLevel, name) orelse return error.InvalidProfileThinking
    else
        null;
    return .{
        .provider = profile.default_provider,
        .model = profile.default_model,
        .enabled_models = profile.enabled_models,
        .thinking = thinking,
        .enable_skill_commands = profile.enable_skill_commands,
        .quiet_startup = profile.quiet_startup,
        .theme = profile.theme,
        // pi's `showHardwareCursor` of the profile's settings.json: the cursor
        // of a `--tui-mode regular` run, unless a native settings file or
        // `PI_HARDWARE_CURSOR` decides (`config.showHardwareCursorOf`).
        .show_hardware_cursor = profile.show_hardware_cursor,
        // pi v1.4.0's `tuiMode` of the profile's settings.json
        // (`core/settings-manager.js:987-989`): the layout the run draws in
        // unless the command line or a native settings file says otherwise.
        .tui_mode = if (profile.tui_mode) |value| config.piTuiModeOf(value) else null,
    };
}

pub fn inspect(alloc: std.mem.Allocator, profile: *const pi.Profile) Error![]u8 {
    return inspectResolved(alloc, profile, null);
}

/// What `--inspect-pi-profile` says about the system prompt and the tools of a Pi profile run.
pub const PiInfo = struct {
    /// The installed Pi package that the prompt's documentation paths point into.
    docs_root: ?[]const u8,
    /// `PI_PACKAGE_DIR` or `APPDATA`.
    docs_source: ?[]const u8,
    /// Set when no package was found: the prompt then has no documentation block.
    docs_note: ?[]const u8,
    /// The version the installed Pi package names; null when it names none.
    pi_version: ?[]const u8,
    /// The Pi version pz was checked against.
    pi_version_checked: []const u8,
    /// The warning line a run prints when the two differ; null when they do not.
    pi_version_note: ?[]const u8,
    /// The tools the run publishes, in order, before pz drops the ones it cannot run.
    active_tools: []const []const u8,
    /// Names asked for with `--tools` or `defaultTools` that Pi does not register.
    ignored_tools: []const []const u8,
    /// The first active tool pz has no exact executor for; the run is refused for it.
    unavailable_tool: ?[]const u8,
    /// Every tool the run registers, whether a request declares it, and what it weighs.
    tool_surface: tool_surface.Report,
};

/// Like `inspect`, with the native plugin tools the profile enables: an extension
/// resource that enabled a tool is native, not pending.
pub fn inspectResolved(alloc: std.mem.Allocator, profile: *const pi.Profile, resolved: ?*const plugin_enable.Resolved) Error![]u8 {
    return inspectWith(alloc, profile, resolved, null);
}

/// `inspectResolved` plus the Pi prompt and tool fields of a run.
pub fn inspectWith(alloc: std.mem.Allocator, profile: *const pi.Profile, resolved: ?*const plugin_enable.Resolved, info: ?PiInfo) Error![]u8 {
    var diagnostics: std.ArrayList(pi.Diagnostic) = .empty;
    defer diagnostics.deinit(alloc);
    var pending: usize = 0;
    for (profile.diagnostics) |item| {
        if (item.reason == .pending_extension) {
            if (resolved) |r| if (r.isActivated(item.source_path)) continue;
            pending += 1;
        }
        try diagnostics.append(alloc, item);
    }
    var native: std.ArrayList([]const u8) = .empty;
    defer native.deinit(alloc);
    if (resolved) |r| for (plugin.table, r.set.enabled) |spec, on| if (on) try native.append(alloc, spec.name);
    // `todo.ts` registers two tools that pz implements as built-ins.
    if (resolved) |r| if (r.todo) {
        try native.append(alloc, "todo_write");
        try native.append(alloc, "todo_read");
    };
    const native_files: []const []u8 = if (resolved) |r| r.native_files.items else &.{};
    // D1: the mirrored Pi-side files that changed since pz recorded them.
    const drift: []const pi_drift.Drift = if (resolved) |r| r.drift.items else &.{};
    return std.json.Stringify.valueAlloc(alloc, .{
        .profile_dir = profile.profile_dir,
        .settings_state = profile.settings_state,
        .default_provider = profile.default_provider,
        .default_model = profile.default_model,
        .default_thinking = profile.default_thinking,
        .models_path = profile.models_path,
        .packages = profile.packages,
        .resources = profile.resources,
        .diagnostics = diagnostics.items,
        .spark = .{
            .credits = profile.spark.credits,
            .recap = profile.spark.recap,
            .title = profile.spark.title,
            .preset_count = profile.spark.presets.len,
        },
        // Native tools beside extensions that still have no port: partial.
        .extension_behavior = if (native.items.len == 0) "pending" else if (pending != 0) "partial" else "native",
        .native_plugin_tools = native.items,
        .native_extension_files = native_files,
        .drift = drift,
        .pi_prompt = info,
    }, .{ .whitespace = .indent_2 });
}

fn readFile(_: *anyopaque, alloc: std.mem.Allocator, path: []const u8, max: usize) pi.ReadError!?[]u8 {
    const file = iog.openFileAbsolute(path, .{}) catch |err| switch (err) {
        error.FileNotFound, error.NotDir => return null,
        error.AccessDenied => return error.AccessDenied,
        else => return error.ReadFailed,
    };
    defer iog.close(file);
    return iog.readFileAllocHandle(alloc, file, max) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.StreamTooLong => return error.TooLarge,
        else => return error.ReadFailed,
    };
}

test "profile startup loads selected files and reports defaults without unknown values" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try iog.makePath(tmp.dir, "chosen");
    try iog.makePath(tmp.dir, ".pi/agent");
    try tmp.dir.writeFile(iog.get(), .{ .sub_path = "chosen/settings.json", .data =
        \\{"defaultProvider":"hub","defaultModel":"chosen","defaultThinkingLevel":"max","enableSkillCommands":false,"apiKey":"FAKE_PRIVATE_VALUE","default_model":"STALE_PRIVATE_VALUE"}
    });
    try tmp.dir.writeFile(iog.get(), .{ .sub_path = "chosen/spark.json", .data =
        \\{"credits":false,"recap":false,"title":false}
    });
    try tmp.dir.writeFile(iog.get(), .{ .sub_path = ".pi/agent/settings.json", .data = "{bad default profile" });
    try tmp.dir.writeFile(iog.get(), .{ .sub_path = "chosen/auth.json", .data = "AUTH_MUST_NOT_BE_READ" });
    const root = try iog.realpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(root);
    const path = try std.fs.path.join(alloc, &.{ root, "chosen" });
    defer alloc.free(path);
    var profile = try load(alloc, tmp.dir, path, root);
    defer profile.deinit();
    const defaults = try baseline(&profile);
    try std.testing.expect(defaults.enable_skill_commands == false);
    const report = try inspect(alloc, &profile);
    defer alloc.free(report);
    try std.testing.expect(std.mem.indexOf(u8, report, "FAKE_PRIVATE_VALUE") == null);
    try std.testing.expect(std.mem.indexOf(u8, report, "STALE_PRIVATE_VALUE") == null);
    try std.testing.expect(std.mem.indexOf(u8, report, "AUTH_MUST_NOT_BE_READ") == null);
    const summary = try std.fmt.allocPrint(alloc, "{s}/{s}/{s};{};{s}", .{
        defaults.provider.?, defaults.model.?, @tagName(defaults.thinking.?), profile.spark.credits.?,
        if (std.mem.indexOf(u8, report, "\"extension_behavior\": \"pending\"") != null) "pending" else "missing",
    });
    defer alloc.free(summary);
    try (@import("ohsnap"){}).snap(@src(),
        \\[]u8
        \\  "hub/chosen/max;false;pending"
    ).expectEqual(summary);
}

test "profile startup rejects invalid thinking home and malformed selected settings" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try iog.realpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(root);
    try std.testing.expectError(error.ProfileHomeRequired, load(alloc, tmp.dir, root, null));
    try tmp.dir.writeFile(iog.get(), .{ .sub_path = "settings.json", .data =
        \\{"defaultThinkingLevel":"guess"}
    });
    var profile = try load(alloc, tmp.dir, root, root);
    defer profile.deinit();
    try std.testing.expectError(error.InvalidProfileThinking, baseline(&profile));
    try tmp.dir.writeFile(iog.get(), .{ .sub_path = "settings.json", .data = "{" });
    try std.testing.expectError(error.InvalidJson, load(alloc, tmp.dir, root, root));
}

fn allocationCase(alloc: std.mem.Allocator, dir: std.Io.Dir, root: []const u8) !void {
    // The loader and the report grow their buffers in place when the heap lets
    // them, so the number of allocations the sweep sees would follow the layout
    // rather than the input (`core/no_grow.zig`). They run on an allocator that
    // declines in-place growth; every block still belongs to `alloc`, so a
    // sweep failure is still one of theirs.
    var grow = @import("../core/no_grow.zig").NoGrow.init(alloc);
    const case_alloc = grow.allocator();
    var profile = try load(case_alloc, dir, root, root);
    defer profile.deinit();
    _ = try baseline(&profile);
    const report = try inspect(case_alloc, &profile);
    defer alloc.free(report);
}

test "profile startup read inspection allocation failures release the candidate" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(iog.get(), .{ .sub_path = "settings.json", .data =
        \\{"defaultModel":"selected"}
    });
    const root = try iog.realpathAlloc(std.testing.allocator, tmp.dir, ".");
    defer std.testing.allocator.free(root);
    try std.testing.checkAllAllocationFailures(std.testing.allocator, allocationCase, .{ tmp.dir, root });
}

test "P16 inspect keeps an extensions directory with unported extensions pending" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try iog.makePath(tmp.dir, "chosen/extensions");
    try tmp.dir.writeFile(iog.get(), .{ .sub_path = "chosen/extensions/web.ts", .data = @embedFile("../core/tools/plugins/web_fetch_installed_source.txt") });
    try tmp.dir.writeFile(iog.get(), .{ .sub_path = "chosen/extensions/other.ts", .data = "export default function () {}\n" });
    const root = try iog.realpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(root);
    const path = try std.fs.path.join(alloc, &.{ root, "chosen" });
    defer alloc.free(path);
    var profile = try load(alloc, tmp.dir, path, root);
    defer profile.deinit();
    var resolved = try plugin_enable.resolve(alloc, &profile, plugin_enable.SysFs.fs(), .{});
    defer resolved.deinit();
    try std.testing.expect(resolved.set.enabled[0]);
    const report = try inspectResolved(alloc, &profile, &resolved);
    defer alloc.free(report);
    try std.testing.expect(std.mem.indexOf(u8, report, "\"extension_behavior\": \"partial\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, report, "pending_extension") != null);
    try std.testing.expect(std.mem.indexOf(u8, report, "\"native_plugin_tools\": [\n    \"web_fetch\"\n  ]") != null);
    try std.testing.expect(std.mem.indexOf(u8, report, "extensions/web.ts\"") != null);
}

test "CA1E inspect reports the pinned todo.ts as native and its tools by name" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try iog.makePath(tmp.dir, "chosen/extensions");
    try tmp.dir.writeFile(iog.get(), .{ .sub_path = "chosen/extensions/todo.ts", .data = @embedFile("../core/tools/plugins/todo_installed_source.txt") });
    const root = try iog.realpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(root);
    const path = try std.fs.path.join(alloc, &.{ root, "chosen" });
    defer alloc.free(path);
    var profile = try load(alloc, tmp.dir, path, root);
    defer profile.deinit();
    var resolved = try plugin_enable.resolve(alloc, &profile, plugin_enable.SysFs.fs(), .{});
    defer resolved.deinit();
    try std.testing.expect(resolved.todo);
    const report = try inspectResolved(alloc, &profile, &resolved);
    defer alloc.free(report);
    try std.testing.expect(std.mem.indexOf(u8, report, "\"extension_behavior\": \"native\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, report, "pending_extension") == null);
    try std.testing.expect(std.mem.indexOf(u8, report, "\"native_plugin_tools\": [\n    \"todo_write\",\n    \"todo_read\"\n  ]") != null);
    try std.testing.expect(std.mem.indexOf(u8, report, "extensions/todo.ts\"") != null);
}
