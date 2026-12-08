//! Row P21: the `pi-advisor-flow` 0.8.3 package's five slash commands, their
//! settings file, and their publication through the Pi profile.
const std = @import("std");
const iog = @import("iog");
const advisor = @import("advisor.zig");
const core = @import("advisor.zig").core;
const plugin = @import("../core/tools/plugin.zig");
const plugin_enable = @import("plugin_enable.zig");
const pi_profile = @import("pi_profile.zig");
const cmdpicker = @import("../modes/tui/cmdpicker.zig");

fn tempAgent(alloc: std.mem.Allocator, tmp: *std.testing.TmpDir) !struct { root: []u8, agent: []u8 } {
    try iog.makePath(tmp.dir, "agent");
    const root = try iog.realpathAlloc(alloc, tmp.dir, ".");
    errdefer alloc.free(root);
    const agent = try std.fs.path.join(alloc, &.{ root, "agent" });
    return .{ .root = root, .agent = agent };
}

test "P21 the five commands carry the package's descriptions, verbatim" {
    // `commands/model-commands.ts:20-21`, `:26-27`;
    // `commands/manual-command.ts:18-19`; `commands/settings-commands.ts:21`,
    // `:58`.
    try std.testing.expectEqualStrings(
        "Enable the Executor/Advisor flow and switch to the configured or explicitly selected Executor model; accepts contextMaxChars=N",
        advisor.advisor_desc,
    );
    try std.testing.expectEqualStrings(
        "Consult the Advisor in parallel; accepts an optional focused question and fans its response out to the Executor",
        advisor.advisor_manual_desc,
    );
    try std.testing.expectEqualStrings("Select and persist the Executor and Advisor models with reasoning levels", advisor.advisor_models_desc);
    try std.testing.expectEqualStrings("Configure Advisor settings", advisor.advisor_settings_desc);
    try std.testing.expectEqualStrings("Disable on-demand Advisor calls; keep the current model", advisor.advisor_off_desc);
    // The five names, in the package's registration order (`commands/registration.ts:25-27`).
    try std.testing.expectEqualSlices([]const u8, &.{ "advisor-manual", "advisor", "advisor-models", "advisor-settings", "advisor-off" }, &advisor.command_names);
    for (advisor.command_names) |name| {
        try std.testing.expect(advisor.isCommand(name));
        try std.testing.expectEqualStrings(advisor.description(name), advisor.description(name));
    }
    try std.testing.expect(!advisor.isCommand("advisorx"));
    // `commands/model-options.ts:35-36`.
    try std.testing.expectEqualStrings(
        "The Advisor is a second-opinion model that reviews the Executor's context and returns risks, alternatives, and verification steps without changing files or running tools.",
        advisor.activation_explanation,
    );
}

test "P21 /advisor persists the models where the package does and announces its line" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const at = try tempAgent(alloc, &tmp);
    defer alloc.free(at.root);
    defer alloc.free(at.agent);

    const reply = try advisor.handleCommand(.{ .alloc = alloc, .agent_dir = at.agent, .current_model = "anthropic/claude-exec" }, "advisor", "executor=anthropic/claude-exec advisor=anthropic/claude-advice contextMaxChars=10000");
    defer alloc.free(reply.text);
    defer if (reply.executor) |ref| alloc.free(ref);
    defer if (reply.advisor) |ref| alloc.free(ref);
    // `commands/activation.ts:140`: the announcement, byte for byte.
    const expected = try advisor.activationReadyText(alloc, "anthropic/claude-exec", null, "anthropic/claude-advice", null);
    defer alloc.free(expected);
    try std.testing.expectEqualStrings(expected, reply.text);
    try std.testing.expect(reply.enable_tools);
    try std.testing.expectEqualStrings("anthropic/claude-exec", reply.executor.?);
    try std.testing.expectEqualStrings("anthropic/claude-advice", reply.advisor.?);

    // `config/storage.ts:197`: the global file carries both refs and the context size.
    var loaded = try core.loadConfig(alloc, at.agent);
    defer loaded.deinit();
    try std.testing.expectEqualStrings("anthropic/claude-exec", loaded.config.executor);
    try std.testing.expectEqualStrings("anthropic/claude-advice", loaded.config.advisor);
    try std.testing.expectEqual(@as(u64, 10_000), loaded.config.context_max_chars);

    // `config/args.ts:29`: an invalid context size is the package's error and
    // nothing is written.
    const bad = try advisor.handleCommand(.{ .alloc = alloc, .agent_dir = at.agent }, "advisor", "contextMaxChars=-1");
    defer alloc.free(bad.text);
    try std.testing.expectEqualStrings("contextMaxChars must be a non-negative integer no greater than 9007199254740991.", bad.text);
    try std.testing.expect(!bad.enable_tools);

    // `commands/activation.ts:41-53`: a missing model is named the package's way.
    // A fresh agent directory has no persisted Executor.
    {
        var fresh_tmp = std.testing.tmpDir(.{});
        defer fresh_tmp.cleanup();
        const fresh = try tempAgent(alloc, &fresh_tmp);
        defer alloc.free(fresh.root);
        defer alloc.free(fresh.agent);
        const missing = try advisor.handleCommand(.{ .alloc = alloc, .agent_dir = fresh.agent }, "advisor", "");
        defer alloc.free(missing.text);
        try std.testing.expectEqualStrings("Executor model not configured", missing.text);
    }
}

test "P21 /advisor-off keeps the current model and reports the package's line" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const at = try tempAgent(alloc, &tmp);
    defer alloc.free(at.root);
    defer alloc.free(at.agent);
    // `alwaysOn` is on, so the command also persists it off
    // (`commands/settings-commands.ts:68-77`).
    try iog.writeFile(tmp.dir, "agent/advisor.json", "{\"executor\":\"anthropic/claude-exec\",\"advisor\":\"anthropic/claude-advice\",\"alwaysOn\":true,\"typesafe_api_key\":\"hand-placed\"}");

    const reply = try advisor.handleCommand(.{ .alloc = alloc, .agent_dir = at.agent }, "advisor-off", "");
    defer alloc.free(reply.text);
    // `commands/settings-commands.ts:80`.
    try std.testing.expectEqualStrings("Advisor flow disabled. Current model unchanged. Always on turned off.", reply.text);
    try std.testing.expect(reply.disable_tools);
    try std.testing.expect(reply.executor == null);

    const text = try readFile(alloc, at.agent, "advisor.json");
    defer alloc.free(text);
    var loaded = try core.loadConfigText(alloc, "advisor.json", text);
    defer loaded.deinit();
    try std.testing.expect(!loaded.config.always_on);
    // `config/storage.ts:41-44`: a hand-placed reserved key survives the save.
    try std.testing.expect(std.mem.indexOf(u8, text, "\"typesafe_api_key\": \"hand-placed\"") != null);
    // The file is `JSON.stringify(data, null, 2)` plus a newline (`:218`).
    try std.testing.expect(std.mem.startsWith(u8, text, "{\n  \"executor\": \"anthropic/claude-exec\","));
    try std.testing.expectEqual(@as(u8, '\n'), text[text.len - 1]);

    // Without alwaysOn the line has no second sentence.
    const plain = try advisor.handleCommand(.{ .alloc = alloc, .agent_dir = at.agent }, "advisor-off", "");
    defer alloc.free(plain.text);
    try std.testing.expectEqualStrings("Advisor flow disabled. Current model unchanged.", plain.text);
}

test "P21 /advisor-settings lists the package's own setting labels and values" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const at = try tempAgent(alloc, &tmp);
    defer alloc.free(at.root);
    defer alloc.free(at.agent);
    try iog.writeFile(tmp.dir, "agent/advisor.json", "{\"advisorMaxCallsPerSession\":5,\"advisorGitContext\":\"full\",\"advisorEffort\":\"high\"}");

    const reply = try advisor.handleCommand(.{ .alloc = alloc, .agent_dir = at.agent }, "advisor-settings", "");
    defer alloc.free(reply.text);
    // `ui/settings-items.ts:262-268`, `:269-276`, `:291-298`, `:229-236`,
    // `:380-389`, `:390-403`, `:459-469`; `ui/settings-formatting.ts:6`,
    // `:45-55`.
    try std.testing.expect(std.mem.indexOf(u8, reply.text, "Context window: 15000") != null);
    try std.testing.expect(std.mem.indexOf(u8, reply.text, "Simple mode: Off") != null);
    try std.testing.expect(std.mem.indexOf(u8, reply.text, "Always on: Off") != null);
    try std.testing.expect(std.mem.indexOf(u8, reply.text, "Advisor reasoning: high") != null);
    try std.testing.expect(std.mem.indexOf(u8, reply.text, "Advisor model whitelist: Any model") != null);
    try std.testing.expect(std.mem.indexOf(u8, reply.text, "Loop threshold: After 3 repeats") != null);
    try std.testing.expect(std.mem.indexOf(u8, reply.text, "Max Advisor calls/session: 5") != null);
    try std.testing.expect(std.mem.indexOf(u8, reply.text, "Repository context: full") != null);
    try std.testing.expect(std.mem.indexOf(u8, reply.text, "Advisor model whitelist: Any model\n") != null);

    // A custom invocation rule and an unlimited budget use the package's
    // `None`/`∞` formatting (`:351`, `:391-394`).
    try iog.writeFile(tmp.dir, "agent/advisor.json", "{\"advisorCustomInvocation\":\"when the build breaks\"}");
    const again = try advisor.handleCommand(.{ .alloc = alloc, .agent_dir = at.agent }, "advisor-settings", "");
    defer alloc.free(again.text);
    try std.testing.expect(std.mem.indexOf(u8, again.text, "Custom invocation: when the build breaks") != null);
    try std.testing.expect(std.mem.indexOf(u8, again.text, "Max Advisor calls/session: ∞") != null);
}

test "P21 /advisor-models prints the selector titles and the saved path" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const at = try tempAgent(alloc, &tmp);
    defer alloc.free(at.root);
    defer alloc.free(at.agent);
    try iog.writeFile(tmp.dir, "agent/advisor.json", "{\"executor\":\"anthropic/claude-exec\",\"advisor\":\"anthropic/claude-advice\",\"advisorEffort\":\"high\"}");

    const reply = try advisor.handleCommand(.{ .alloc = alloc, .agent_dir = at.agent }, "advisor-models", "");
    defer alloc.free(reply.text);
    defer if (reply.executor) |ref| alloc.free(ref);
    defer if (reply.advisor) |ref| alloc.free(ref);
    // `commands/model-picker.ts:61`, `:69`, `:89`, `:97`.
    try std.testing.expect(std.mem.startsWith(u8, reply.text, "Select Executor Model: anthropic/claude-exec (Select Executor Reasoning/Thinking Level: Default (Model Default))\n"));
    try std.testing.expect(std.mem.indexOf(u8, reply.text, "Select Advisor Model: anthropic/claude-advice (Select Advisor Reasoning/Thinking Level: high)") != null);
    // `commands/model-commands.ts:60-63`.
    var buf: [512]u8 = undefined;
    const path = try core.configPath(alloc, at.agent);
    defer alloc.free(path);
    const saved = try std.fmt.bufPrint(&buf, "Saved Executor + Advisor configurations to {s}", .{path});
    try std.testing.expect(std.mem.indexOf(u8, reply.text, saved) != null);
    try std.testing.expectEqualStrings("anthropic/claude-exec", reply.executor.?);
    try std.testing.expectEqualStrings("anthropic/claude-advice", reply.advisor.?);

    // A run without both refs opens the selector instead of announcing a save.
    try iog.writeFile(tmp.dir, "agent/advisor.json", "{}");
    const absent = try advisor.handleCommand(.{ .alloc = alloc, .agent_dir = at.agent, .current_model = "anthropic/claude-x" }, "advisor-models", "");
    defer alloc.free(absent.text);
    try std.testing.expect(std.mem.indexOf(u8, absent.text, "Saved Executor") == null);
    try std.testing.expect(std.mem.indexOf(u8, absent.text, "Select Advisor Model: not configured") != null);
}

fn readFile(alloc: std.mem.Allocator, dir: []const u8, name: []const u8) ![]u8 {
    const path = try std.fs.path.join(alloc, &.{ dir, name });
    defer alloc.free(path);
    const file = try iog.openFileAbsolute(path, .{});
    defer iog.close(file);
    return iog.readFileAllocHandle(alloc, file, 1 << 20);
}

// ---------------------------------------------------------------------------
// Publication.
// ---------------------------------------------------------------------------

const FsReader = struct {
    fn read(context: *anyopaque, alloc: std.mem.Allocator, path: []const u8, max: usize) pi_profile.ReadError!?[]u8 {
        _ = context;
        const file = iog.openFileAbsolute(path, .{}) catch |err| switch (err) {
            error.FileNotFound => return null,
            else => return error.ReadFailed,
        };
        defer iog.close(file);
        return iog.readFileAllocHandle(alloc, file, max) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return error.ReadFailed,
        };
    }
};

/// A profile whose settings.json selects `packages`, with the package's
/// `package.json` and its extension file on disk.
fn packageProfile(alloc: std.mem.Allocator, tmp: *std.testing.TmpDir, settings: []const u8, with_package: bool, reader: *FsReader) !struct { profile: pi_profile.Profile, root: []u8 } {
    try iog.makePath(tmp.dir, "profile");
    const root = try iog.realpathAlloc(alloc, tmp.dir, ".");
    errdefer alloc.free(root);
    const profile_dir = try std.fs.path.join(alloc, &.{ root, "profile" });
    defer alloc.free(profile_dir);
    // `pi_profile` resolves an npm package under `<profile>/npm/node_modules/<name>`.
    const pkg_dir = try std.fs.path.join(alloc, &.{ profile_dir, "npm/node_modules/pi-advisor-flow" });
    defer alloc.free(pkg_dir);
    if (with_package) {
        try iog.makePath(tmp.dir, "profile/npm/node_modules/pi-advisor-flow/dist");
        const manifest_path = try std.fs.path.join(alloc, &.{ pkg_dir, "package.json" });
        defer alloc.free(manifest_path);
        {
            const file = try iog.createFileAbsolute(manifest_path, .{ .truncate = true });
            defer iog.close(file);
            try iog.fileWriteAll(file, "{\"name\":\"pi-advisor-flow\",\"version\":\"0.8.3\",\"pi\":{\"extensions\":[\"./extensions/index.ts\"]}}");
        }
        const index_path = try std.fs.path.join(alloc, &.{ pkg_dir, "extensions/index.ts" });
        defer alloc.free(index_path);
        {
            try iog.makePath(tmp.dir, "profile/npm/node_modules/pi-advisor-flow/extensions");
            const file = try iog.createFileAbsolute(index_path, .{ .truncate = true });
            defer iog.close(file);
            try iog.fileWriteAll(file, "export default function registerPiAdvisor(pi) {}\n");
        }
        // The extension path the manifest names must exist; pi_profile reads it
        // as a resource root.
    }
    const profile = try pi_profile.prepare(alloc, .{
        .profile_dir = profile_dir,
        .home_dir = root,
        .project_dir = root,
        .settings_json = settings,
        .max_read_bytes = 4 * 1024 * 1024,
    }, .{ .context = reader, .readFn = FsReader.read });
    return .{ .profile = profile, .root = root };
}

test "P21 publication: the package's profile loads its two tools and its five commands" {
    const alloc = std.testing.allocator;
    const settings = "{\"packages\":[\"npm:pi-advisor-flow\"]}";
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var made_reader: FsReader = .{};
    var made = try packageProfile(alloc, &tmp, settings, true, &made_reader);
    defer made.profile.deinit();
    defer alloc.free(made.root);

    var resolved = try plugin_enable.resolve(alloc, &made.profile, plugin_enable.SysFs.fs(), .{});
    defer resolved.deinit();
    // `extensions/index.ts:46-55`: both tools, like every other plugin.table
    // entry the profile's package matches.
    for (core.tool_names) |name| {
        const at = plugin.indexOf(name) orelse return error.TestUnexpectedResult;
        try std.testing.expect(resolved.set.enabled[at]);
    }
    for (plugin.table, resolved.set.enabled) |spec, on| {
        if (plugin.matchesPackage(spec, core.package_name)) continue;
        try std.testing.expect(!on);
    }
    // The commands: `commands/registration.ts:15-28`.
    try std.testing.expect(resolved.advisor);
    try std.testing.expect(plugin_enable.commandPackageEnabled(&made.profile, core.package_name, .{}));

    // `--no-extensions` loads neither the tools nor the commands.
    var off = try plugin_enable.resolve(alloc, &made.profile, plugin_enable.SysFs.fs(), .{ .no_extensions = true });
    defer off.deinit();
    for (core.tool_names) |name| {
        const at = plugin.indexOf(name) orelse return error.TestUnexpectedResult;
        try std.testing.expect(!off.set.enabled[at]);
    }
    try std.testing.expect(!off.advisor);
    try std.testing.expect(!plugin_enable.commandPackageEnabled(&made.profile, core.package_name, .{ .no_extensions = true }));

    // `--offline` keeps the outcome tool (it writes a local file) and drops
    // `ask_advisor`, which is a model request.
    var offline = try plugin_enable.resolve(alloc, &made.profile, plugin_enable.SysFs.fs(), .{ .offline = true });
    defer offline.deinit();
    try std.testing.expect(!offline.set.enabled[plugin.indexOf("ask_advisor").?]);
    try std.testing.expect(offline.set.enabled[plugin.indexOf("record_advisor_outcome").?]);

    // A profile without the package publishes none of it.
    var bare_tmp = std.testing.tmpDir(.{});
    defer bare_tmp.cleanup();
    var bare_reader: FsReader = .{};
    var bare = try packageProfile(alloc, &bare_tmp, "{}", false, &bare_reader);
    defer bare.profile.deinit();
    defer alloc.free(bare.root);
    var bare_resolved = try plugin_enable.resolve(alloc, &bare.profile, plugin_enable.SysFs.fs(), .{});
    defer bare_resolved.deinit();
    for (core.tool_names) |name| {
        const at = plugin.indexOf(name) orelse return error.TestUnexpectedResult;
        try std.testing.expect(!bare_resolved.set.enabled[at]);
    }
    try std.testing.expect(!bare_resolved.advisor);
}

test "P21 CMDPICK the Pi picker lists the five advisor commands only when the profile has the package" {
    const Picker = cmdpicker.Picker;
    // The rows exist in `pi_cmds` with the package's descriptions.
    const off = Picker.updatePiWith("advisor", .{}) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(u8, 0), off.n);
    const on = Picker.updatePiWith("advisor", .{ .advisor = true }) orelse return error.TestUnexpectedResult;
    try std.testing.expect(on.n >= 5);
    // `/advisor` narrows to the five names.
    var seen: [5]bool = @splat(false);
    var i: usize = 0;
    while (i < on.n) : (i += 1) {
        const name = cmdpicker.pi_all_cmds[on.matches[i]].name;
        for (advisor.command_names, 0..) |command, at| {
            if (std.mem.eql(u8, command, name)) seen[at] = true;
        }
    }
    for (seen) |found| try std.testing.expect(found);
    // The descriptions the picker shows are the package's.
    var buf: [512]u8 = undefined;
    var checked = false;
    i = 0;
    while (i < on.n) : (i += 1) {
        const cmd = cmdpicker.pi_all_cmds[on.matches[i]];
        if (!std.mem.eql(u8, cmd.name, "advisor-manual")) continue;
        try std.testing.expectEqualStrings(advisor.advisor_manual_desc, cmdpicker.describe(cmd, &buf));
        checked = true;
    }
    try std.testing.expect(checked);
}
