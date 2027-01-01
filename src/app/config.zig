//! Configuration: env, settings.json, and CLI flag merging.
const std = @import("std");
const builtin = @import("builtin");
const args = @import("args.zig");
const iog = @import("iog");
const envz = @import("../env.zig");
const core = @import("../core.zig");
const codemode_loadout = @import("../core/tools/codemode_loadout.zig");
const permission = @import("../core/permission.zig");
const models_json = @import("../core/providers/models_json.zig");
const no_grow = @import("../core/no_grow.zig");
const hub_tool = @import("../core/tools/hub_tool.zig");
const bmcp_route = @import("bmcp_route.zig");
const turn_notify = @import("turn_notify.zig");
const memory_plugin = @import("../core/tools/plugins/memory.zig");
const mstore_plugin = @import("../core/tools/plugins/mstore.zig");

pub const model_default = "default";
pub const provider_default = "default";
pub const session_dir_default = ".pz/sessions";
pub const auto_cfg_path = ".pz/settings.json";
pub const policy_rel_path = ".pz/policy.json";

pub const Env = struct {
    model: ?[]const u8 = null,
    models: ?[]const u8 = null,
    provider: ?[]const u8 = null,
    session_dir: ?[]const u8 = null,
    mode: ?[]const u8 = null,
    theme: ?[]const u8 = null,
    provider_cmd: ?[]const u8 = null,
    home: ?[]const u8 = null,
    /// Raw process.env.HOME for Pi personal-skills discovery only.
    raw_home: ?[]const u8 = null,
    /// Node's Windows home, kept separate so native HOME precedence is unchanged.
    userprofile: ?[]const u8 = null,
    tmp_dir: ?[]const u8 = null,
    state_dir: ?[]const u8 = null,
    xdg_state_home: ?[]const u8 = null,
    /// Raw `PI_OFFLINE` value. Parsed by `cli.offlineRequested`, not here.
    pi_offline: ?[]const u8 = null,
    /// Raw `PZ_OFFLINE` value. Parsed by `cli.offlineRequested`, not here.
    pz_offline: ?[]const u8 = null,
    /// `PI_PACKAGE_DIR`: Pi's own override of its package directory (documentation paths).
    pi_package_dir: ?[]const u8 = null,
    /// Raw `PI_CODING_AGENT_DIR`: Pi's own override of its agent directory
    /// (`config.js:getAgentDir`). Read by `app/pi_agent_dir.zig`, which is the
    /// directory plain `pz` starts in Pi mode with (D-12).
    pi_coding_agent_dir: ?[]const u8 = null,
    /// Raw `PI_HARDWARE_CURSOR`: pi shows the terminal's own cursor instead of
    /// its drawn one when this is `"1"` (`core/settings-manager.js:1089-1091`).
    /// The `showHardwareCursor` setting wins over it; `config.showHardwareCursorOf`
    /// resolves the two.
    pi_hardware_cursor: ?[]const u8 = null,
    /// Raw `PZ_NATIVE`: `1` keeps pz in its native mode even when Pi's agent
    /// directory exists. Parsed by `app/pi_agent_dir.zig`, not here.
    pz_native: ?[]const u8 = null,
    /// `APPDATA`: where the global npm install of Pi lives on Windows.
    appdata: ?[]const u8 = null,

    pub const tmp_dir_default = "/tmp";

    /// Return TMPDIR or the default.
    pub fn tmpDir(self: Env) []const u8 {
        return self.tmp_dir orelse tmp_dir_default;
    }

    pub fn fromProcess(alloc: std.mem.Allocator) !Env {
        var env: Env = .{};
        errdefer env.deinit(alloc);
        env.model = try dupEnv(alloc, "PZ_MODEL");
        env.models = try dupEnv(alloc, "PZ_MODELS");
        env.provider = try dupEnv(alloc, "PZ_PROVIDER");
        env.session_dir = try dupEnv(alloc, "PZ_SESSION_DIR");
        env.mode = try dupEnv(alloc, "PZ_MODE");
        env.theme = try dupEnv(alloc, "PZ_THEME");
        env.provider_cmd = try dupEnv(alloc, "PZ_PROVIDER_CMD");
        env.home = try validatedHome(alloc);
        env.raw_home = try dupEnv(alloc, "HOME");
        env.userprofile = try dupEnv(alloc, "USERPROFILE");
        env.tmp_dir = try dupTmpDirEnv(alloc);
        env.state_dir = try dupEnv(alloc, "PZ_STATE_DIR");
        env.xdg_state_home = try dupXdgStateHomeEnv(alloc);
        env.pi_offline = try dupEnv(alloc, "PI_OFFLINE");
        env.pz_offline = try dupEnv(alloc, "PZ_OFFLINE");
        env.pi_package_dir = try dupEnv(alloc, "PI_PACKAGE_DIR");
        env.pi_coding_agent_dir = try dupEnv(alloc, "PI_CODING_AGENT_DIR");
        env.pi_hardware_cursor = try dupEnv(alloc, "PI_HARDWARE_CURSOR");
        env.pz_native = try dupEnv(alloc, "PZ_NATIVE");
        env.appdata = try dupEnv(alloc, "APPDATA");
        return env;
    }

    /// Borrowed view; the original Env retains ownership of all environment strings.
    pub fn forProfile(self: Env, pi: bool) Env {
        var selected = self;
        // Injected environments may supply HOME through the existing native field.
        selected.raw_home = self.raw_home orelse self.home;
        selected.home = selectedHome(self.home, self.userprofile, builtin.os.tag == .windows, pi);
        return selected;
    }

    pub fn deinit(self: *Env, alloc: std.mem.Allocator) void {
        const info = @typeInfo(Env).@"struct";
        inline for (info.field_names, info.field_types) |name, ftype| {
            if (ftype == ?[]const u8) {
                if (@field(self, name)) |v| alloc.free(v);
            }
        }
        self.* = undefined;
    }
};

/// Syslog forwarding configuration from settings.
pub const SyslogFwd = struct {
    host: []u8,
    port: u16,
    transport: []u8, // "udp", "tcp", or "tls"
    buf_cap: u16 = 64,

    pub fn deinit(self: *SyslogFwd, alloc: std.mem.Allocator) void {
        alloc.free(self.host);
        alloc.free(self.transport);
    }
};

/// The `resources` block of the settings: where the skills, the prompt
/// templates and the themes are loaded from.
///
/// This is pi's `Resources` block, in the shape pi has it: a list of paths
/// for each kind of resource, and the switch that turns the skills into
/// commands. A path is a file or a directory.
pub const Resources = struct {
    /// Extra skill files or directories.
    skills: []const []const u8 = &.{},
    /// Extra prompt template files or directories.
    prompts: []const []const u8 = &.{},
    /// Extra theme files or directories.
    themes: []const []const u8 = &.{},
    /// The package sources of the settings.
    packages: []const []const u8 = &.{},
    /// `enableSkillCommands`: register each skill as a `/skill:<name>`
    /// command. On by default, the way pi has it.
    enable_skill_commands: bool = true,

    pub fn deinit(self: *Resources, alloc: std.mem.Allocator) void {
        freePaths(alloc, self.skills);
        freePaths(alloc, self.prompts);
        freePaths(alloc, self.themes);
        freePaths(alloc, self.packages);
        self.* = undefined;
    }
};

/// Free a list of paths and the list itself.
fn freePaths(alloc: std.mem.Allocator, paths: []const []const u8) void {
    for (paths) |p| alloc.free(p);
    alloc.free(paths);
}

/// pi v1.4.0's `sessionShareDestination` (`core/settings-manager.js:621-630`):
/// where `/share` puts a session.
///
/// pi acts on `"gist"` and `"radius"`, and every other value — its default
/// `"auto"` included — picks the destination itself. pz shares a session as a
/// gist, so `"auto"` and `"gist"` are the same run; `"radius"` is a
/// destination pz has no client for, and it is kept apart so it can be named
/// instead of being folded into `"auto"` in silence.
pub const ShareDestination = enum { auto, gist, radius };

/// pi v1.4.0's `codemode.mode` (`core/settings-schema.js:103-107`): `"on"`
/// keeps the direct tools and `"only"` lists every script-callable tool
/// through codemode.
///
/// The type is the one the codemode loadout carries
/// (`src/core/tools/codemode_loadout.zig`): there is one `codemode.mode` enum in
/// the tree, so a settings value reaches the description builder unchanged.
pub const CodemodeMode = codemode_loadout.Mode;

/// pi v1.4.0's `tuiMode` as `getTuiMode()` reads it
/// (`core/settings-manager.js:987-989`): `"regular"` is Pi's inline renderer,
/// and every other value - pi's default `"fullscreen"` included
/// (`core/settings-defaults.js:61`) - is the fullscreen one.
///
/// The value is kept raw and read here, not typed in the settings struct, so
/// a settings file pi accepts cannot make pz refuse to start: pi coerces the
/// value instead of validating it.
pub fn piTuiModeOf(value: std.json.Value) args.TuiMode {
    return if (value == .string and std.mem.eql(u8, value.string, "regular")) .regular else .fullscreen;
}

pub const Config = struct {
    mode: args.Mode,
    model: []u8,
    provider: []u8,
    session_dir: []u8,
    theme: ?[]u8 = null,
    provider_cmd: ?[]u8 = null,
    /// `--api-key` for this run. Never printed or logged.
    api_key: ?[]u8 = null,
    ca_file: ?[]u8 = null,
    enabled_models: ?[][]u8 = null, // model cycle list
    policy_lock: core.policy.Lock = .{},
    audit_overflow: core.policy.AuditOverflow = .drop_oldest,
    syslog_fwd: ?SyslogFwd = null,
    /// The `resources` block of the settings: the extra paths for the skills,
    /// the prompt templates and the themes, and whether the skills become
    /// commands.
    resources: Resources = .{},
    /// pi's `defaultThinkingLevel`: the thinking level of this run.
    thinking: ?args.ThinkingLevel = null,
    /// pi's `defaultTools`: the built-in tools of this run.
    ///
    /// The mask of the tools the setting names. It is the mask the run uses
    /// when the command line does not name a tool set of its own.
    default_tool_mask: ?u16 = null,
    patch_mode: core.tools.builtin.PatchMode = .auto,
    /// pz's own `mcpStart` (`docs/settings.md`): `lazy` starts an MCP server
    /// that runs a process on its first use, declaring its tools from the tool
    /// cache; `eager` starts every server at launch. A value that is neither
    /// stops the run (`error.InvalidEnumTag`), like any value pz cannot use.
    mcp_start: core.mcp.manager.StartPolicy = .lazy,
    /// pz's own `permissionMode` (PZZ-21): the permission mode of the run,
    /// `ask`, `accept-edits` or `full`, the same three names the
    /// `--permission-mode` flag takes. Null when no settings file names it;
    /// `core.permission.effective` then decides, and its default is `full`,
    /// so a run that names no mode keeps pz's old behaviour. A value pz
    /// cannot use stops the run (`error.InvalidPermissionMode`). The project's
    /// own file can only lower what the person's file says.
    permission_mode: ?permission.Mode = null,
    /// `--permission-mode` (PZZ-21): the mode the command line named, null
    /// when it named none. The setting stays in `permission_mode` and
    /// `core.permission.effective` takes this one first.
    permission_flag: ?permission.Mode = null,
    /// pz's own `rpcUiTimeoutMs` (`docs/settings.md`): how long a question to
    /// the client of a `--mode rpc` run waits for its answer. 0 is for ever.
    rpc_ui_timeout_ms: u32 = 10 * std.time.ms_per_min,
    /// pz's own `notify`, `notifyAfterMs` and `notifyCommand`
    /// (`docs/settings.md`): how the person in another window is told that a
    /// turn ended or that pz waits for an answer.
    notify: turn_notify.Mode = .auto,
    notify_after_ms: u32 = turn_notify.default_after_ms,
    /// The user file only: a project does not get to name a program.
    notify_command: ?[][]u8 = null,
    /// pi's `quietStartup`: hide the startup header.
    quiet_startup: ?bool = null,
    /// pi's `showHardwareCursor` (`core/settings-manager.js:1089-1091`): show the
    /// terminal's own cursor in a Pi-profile `--tui-mode regular` run instead of
    /// pi's reverse-video fake cursor. Null when no settings file names it, which
    /// is what lets `PI_HARDWARE_CURSOR=1` decide (`showHardwareCursorOf`).
    show_hardware_cursor: ?bool = null,
    /// pi v1.4.0's `quietStartup: "header"` (`core/settings-manager.js:769-773`): keep the startup
    /// header and hide the details (`interactive-mode.js:1061-1068`). pz's startup panel is one
    /// block, so the header and the details come together; the value is recorded here, and
    /// `quiet_startup` stays false for it so the header is still printed.
    quiet_startup_header: bool = false,
    /// pi v1.4.0's `sessionShareDestination` (`core/settings-manager.js:621-630`):
    /// where `/share` puts the transcript.
    share_destination: ShareDestination = .auto,
    /// pi v1.4.0's `tuiMode` (`core/settings-defaults.js:61`,
    /// `core/settings-manager.js:987-989`): the layout the settings name for a
    /// Pi-profile run. `--tui-mode` wins over it; pi's own default,
    /// `fullscreen`, is what is left when nothing names a layout.
    tui_mode: args.TuiMode = .fullscreen,
    /// pi v1.4.0's `codemode.mode` and `codemode.inlineBudget`
    /// (`core/settings-defaults.js:56-59`, `core/settings-schema.js:103-117`).
    ///
    /// The values are read, validated and kept here, and CM-8 hands them to the
    /// codemode tool's loadout (`src/core/tools/codemode_loadout.zig`): `on`
    /// keeps the declared tools, `only` hides them and lists them in the
    /// codemode description, and the budget bounds what the description spends
    /// on nested-tool declarations.
    codemode_mode: CodemodeMode = codemode_loadout.default_options.mode,
    codemode_inline_budget: u64 = @as(u64, codemode_loadout.default_options.inline_budget),
    /// pi v1.4.0's `deviceId` (`core/settings-manager.js:835-848`): the stable
    /// id of this installation.
    ///
    /// The value is read from the global settings only, like pi: a committed
    /// project settings file must not give every clone of a repository the
    /// same installation id. The id pz generates lives in
    /// `<home>/.pz/device-id` (see `getOrCreateDeviceId`).
    device_id: ?[]u8 = null,
    /// pi's `externalEditor`: the editor Ctrl+G opens.
    external_editor: ?[]u8 = null,
    /// pi's `httpProxy`: the proxy of the HTTP client.
    http_proxy: ?[]u8 = null,
    /// The settings keys the user has set that pz does not act on.
    ///
    /// The list is empty unless a settings file names a key of pi's schema
    /// that pz has no meaning for. Every key in it is reported by name, so a
    /// setting the user wrote is never silently ignored.
    unsupported: []const UnsupportedKey = &.{},
    /// The global settings file, as it was written.
    ///
    /// The keys pz has no meaning for are kept here, so nothing a user
    /// wrote is lost: a settings file written by pi is read key for key,
    /// and the keys pz does not use are still there.
    global_settings: ?std.json.Parsed(std.json.Value) = null,
    /// The project settings file, as it was written.
    project_settings: ?std.json.Parsed(std.json.Value) = null,
    /// The absolute path of the project settings file the run read
    /// (`.pz/settings.json` of the run's directory, or the `--config` file).
    ///
    /// A setting that is read again for every request (`images.blockImages`
    /// of a Pi-profile run, `app/pi_image_settings.zig` `Files`) needs the
    /// file, not the value the run started with.
    project_settings_path: ?[]u8 = null,
    /// The allocator wrapper the settings arenas keep.
    ///
    /// The JSON parser keeps its documents in an arena over the allocator it
    /// is given, and the arena keeps that allocator. The wrapper must live as
    /// long as the arenas do, so it is heap-allocated and owned here.
    settings_grow: ?*no_grow.NoGrow = null,

    pub fn deinit(self: *Config, alloc: std.mem.Allocator) void {
        if (self.syslog_fwd) |*fwd| fwd.deinit(alloc);
        self.resources.deinit(alloc);
        alloc.free(self.unsupported);
        if (self.global_settings) |*settings| settings.deinit();
        if (self.project_settings) |*settings| settings.deinit();
        // The arenas are gone; the wrapper they kept may go with them.
        if (self.settings_grow) |grow| alloc.destroy(grow);
        const info = @typeInfo(Config).@"struct";
        inline for (info.field_names, info.field_types) |name, ftype| {
            if (ftype == []u8) {
                alloc.free(@field(self, name));
            } else if (ftype == ?[]u8) {
                if (@field(self, name)) |v| alloc.free(v);
            } else if (ftype == ?[][]u8) {
                if (@field(self, name)) |models| {
                    for (models) |m| alloc.free(m);
                    alloc.free(models);
                }
            }
        }
        self.* = undefined;
    }
};

/// Validate a home path: reject empty, non-absolute, or null-byte-containing.
pub fn validateHome(home: ?[]const u8) ?[]const u8 {
    const h = home orelse return null;
    if (h.len == 0) return null;
    if (std.mem.indexOfScalar(u8, h, 0) != null) return null;
    if (!homeStrictAbsolute(h)) return null;
    return h;
}

/// Strict absolute check for HOME paths. On Windows, std.fs.path.isAbsolute
/// also accepts slash-rooted paths like "/c/Users/x" (git-bash style HOME),
/// which would resolve .pz against the current drive root (C:\c\Users\...).
/// Require a drive-letter or UNC root on Windows; POSIX keeps isAbsolute.
fn homeStrictAbsolute(h: []const u8) bool {
    if (builtin.os.tag != .windows) return std.fs.path.isAbsolute(h);
    if (h.len >= 2 and h[1] == ':') return true; // drive-letter root: C:\...
    if (h.len >= 2 and h[0] == '\\' and h[1] == '\\') return true; // UNC root
    return false;
}

/// Read and validate HOME from env, allocating a copy. Called once at startup.
/// Windows fallback: USERPROFILE (HOME is usually unset there; a git-bash style
/// POSIX-rooted HOME like /c/Users/x is rejected by homeStrictAbsolute, so
/// USERPROFILE keeps the .pz layout correct).
fn validatedHome(alloc: std.mem.Allocator) error{OutOfMemory}!?[]const u8 {
    const raw = (try dupEnv(alloc, "HOME")) orelse (try homeFallbackEnv(alloc));
    const h = raw orelse return null;
    if (validateHome(h) != null) return h;
    alloc.free(h);
    return null;
}

/// The home directory of the run. Pi's home is Node's `os.homedir()`: on
/// Windows the profile comes first, because a git-bash style `HOME` is a POSIX
/// path native Windows APIs cannot open.
pub fn selectedHome(home: ?[]const u8, userprofile: ?[]const u8, windows: bool, pi: bool) ?[]const u8 {
    if (windows and pi) if (userprofile) |profile| if (profile.len != 0) return profile;
    return home;
}

test "c05b Pi home is USERPROFILE first on Windows; native keeps HOME" {
    // Node os.homedir() on Windows; Pi config.js:getAgentDir and utils/paths.js:expandHome.
    try std.testing.expectEqualStrings("C:\\fixture\\profile", selectedHome("C:\\fixture\\home", "C:\\fixture\\profile", true, true).?);
    try std.testing.expectEqualStrings("C:\\fixture\\home", selectedHome("C:\\fixture\\home", "C:\\fixture\\profile", true, false).?);
    try std.testing.expectEqualStrings("/fixture/home", selectedHome("/fixture/home", "/fixture/profile", false, true).?);
}

test "c05b-r2 home environment capture unwinds every allocation failure" {
    // Only copies environment strings; never opens a user home or Git install.
    try std.testing.checkAllAllocationFailures(std.testing.allocator, envCaptureAllocationCase, .{});
}

fn envCaptureAllocationCase(alloc: std.mem.Allocator) !void {
    var captured = try Env.fromProcess(alloc);
    defer captured.deinit(alloc);
}

fn homeFallbackEnv(alloc: std.mem.Allocator) error{OutOfMemory}!?[]const u8 {
    if (builtin.os.tag != .windows) return null;
    return dupEnv(alloc, "USERPROFILE");
}

/// TMPDIR, with Windows TEMP/TMP fallbacks (posix default stays "/tmp").
fn dupTmpDirEnv(alloc: std.mem.Allocator) error{OutOfMemory}!?[]const u8 {
    if (try dupEnv(alloc, "TMPDIR")) |v| return v;
    if (builtin.os.tag == .windows) {
        if (try dupEnv(alloc, "TEMP")) |v| return v;
        return dupEnv(alloc, "TMP");
    }
    return null;
}

/// XDG_STATE_HOME, with Windows LOCALAPPDATA fallback preserving the .pz
/// layout (state lands under %LOCALAPPDATA%\pz\... via the journal's
/// resolveStateDirEnv, mirroring $XDG_STATE_HOME/pz/... on POSIX).
fn dupXdgStateHomeEnv(alloc: std.mem.Allocator) error{OutOfMemory}!?[]const u8 {
    if (try dupEnv(alloc, "XDG_STATE_HOME")) |v| return v;
    if (builtin.os.tag == .windows) return dupEnv(alloc, "LOCALAPPDATA");
    return null;
}

pub const pz_state_dir = ".pz";
pub const pz_state_file = "state.json";

pub const PzState = struct {
    last_hash: ?[]const u8 = null,

    pub fn load(alloc: std.mem.Allocator, home: ?[]const u8) !?PzState {
        return loadForHome(alloc, home);
    }

    /// Load PzState from disk.
    /// Returns null when HOME is unset or state file is absent.
    /// Returns error for corrupt data, permission denied, OOM, etc.
    pub fn loadForHome(alloc: std.mem.Allocator, home_override: ?[]const u8) !?PzState {
        const path = (try statePathAlloc(alloc, home_override)) orelse return null;
        defer alloc.free(path);
        const raw = std.Io.Dir.cwd().readFileAlloc(iog.get(), path, alloc, .limited(64 * 1024)) catch |err| switch (err) {
            error.FileNotFound => return null,
            else => return err,
        };
        defer alloc.free(raw);
        const parsed = try std.json.parseFromSlice(PzState, alloc, raw, .{
            .allocate = .alloc_always,
            .ignore_unknown_fields = false,
        });
        defer parsed.deinit();
        // Dupe fields so they outlive the parsed arena
        return .{
            .last_hash = if (parsed.value.last_hash) |h| (try alloc.dupe(u8, h)) else null,
        };
    }

    pub fn save(self: PzState, alloc: std.mem.Allocator, home: ?[]const u8) !void {
        try self.saveForHome(alloc, home);
    }

    pub fn saveForHome(self: PzState, alloc: std.mem.Allocator, home_override: ?[]const u8) !void {
        const home = home_override orelse return;
        const dir_path = try std.fs.path.join(alloc, &.{ home, pz_state_dir });
        defer alloc.free(dir_path);
        try core.fs_secure.ensureDirPath(dir_path);
        const path = try std.fs.path.join(alloc, &.{ dir_path, pz_state_file });
        defer alloc.free(path);
        const json = try std.json.Stringify.valueAlloc(alloc, self, .{});
        defer alloc.free(json);
        const file = try core.fs_secure.createFilePath(path, .{ .truncate = true });
        defer iog.close(file);
        try file.writeStreamingAll(iog.get(), json);
    }

    pub fn deinit(self: *PzState, alloc: std.mem.Allocator) void {
        if (self.last_hash) |h| alloc.free(h);
        self.* = undefined;
    }
};

fn statePathAlloc(alloc: std.mem.Allocator, home_override: ?[]const u8) !?[]u8 {
    const home = home_override orelse return null;
    return try std.fs.path.join(alloc, &.{ home, pz_state_dir, pz_state_file });
}

/// Concrete error set covering all `discover()` failure paths:
/// policy loading, JSON parsing, filesystem access, and config validation.
pub const Err = @typeInfo(
    @typeInfo(@TypeOf(discover)).@"fn".return_type.?,
).error_union.error_set;

fn writeAutoCfg(dir: std.Io.Dir, data: []const u8) !void {
    try dir.createDirPath(iog.get(), ".pz");
    try dir.writeFile(iog.get(), .{ .sub_path = auto_cfg_path, .data = data });
}

/// The `resources` block of the settings file.
///
/// This is pi's `Resources` block. A path is a file or a directory, and it
/// resolves against the directory the settings file sits in.
const ResourcesCfg = struct {
    /// npm or git packages to load resources from. The packages slice reads
    /// them; the field is here so a settings file that names packages still
    /// parses.
    packages: ?std.json.Value = null,
    /// Local skill file paths or directories.
    skills: ?[]const []const u8 = null,
    /// Local prompt template paths or directories.
    prompts: ?[]const []const u8 = null,
    /// Local theme file paths or directories.
    themes: ?[]const []const u8 = null,
    /// Register each skill as a `/skill:<name>` command.
    enableSkillCommands: ?bool = null,
};

/// The keys of pi's settings file that pz acts on.
///
/// Every key pi accepts is read: a settings file written by pi is read by
/// pz. A key pz acts on has its own field here. A key pz has no meaning for
/// has no field: it is read from the raw settings and reported by name, so
/// the setting a user wrote is never silently ignored. The whole schema of
/// pi, and what pz does with each key of it, is `pi_settings_keys`.
const SettingsCfg = struct {
    // pz's own keys.
    patchMode: ?core.tools.builtin.PatchMode = null,
    /// When the MCP servers start: `"lazy"` (the default) or `"eager"`.
    mcpStart: ?core.mcp.manager.StartPolicy = null,
    /// pz's own `permissionMode`: `"ask"`, `"accept-edits"` or `"full"`
    /// (PZZ-21). Any other value, a number too, stops the run with the names
    /// it can have (`permissionOf`).
    permissionMode: ?std.json.Value = null,
    /// Milliseconds; 0 waits for ever.
    rpcUiTimeoutMs: ?u32 = null,
    notify: ?turn_notify.Mode = null,
    notifyAfterMs: ?u32 = null,
    notifyCommand: ?[]const []const u8 = null,
    defaultModel: ?[]const u8 = null,
    model: ?[]const u8 = null,
    defaultProvider: ?[]const u8 = null,
    provider: ?[]const u8 = null,
    sessionDir: ?[]const u8 = null,
    session_dir: ?[]const u8 = null,
    defaultMode: ?[]const u8 = null,
    mode: ?[]const u8 = null,
    theme: ?[]const u8 = null,
    providerCommand: ?[]const u8 = null,
    provider_cmd: ?[]const u8 = null,
    caFile: ?[]const u8 = null,
    ca_file: ?[]const u8 = null,
    enabledModels: ?[]const []const u8 = null,
    models: ?[]const u8 = null,
    syslog_host: ?[]const u8 = null,
    syslog_port: ?u16 = null,
    syslog_transport: ?[]const u8 = null,
    syslog_buf_cap: ?u16 = null,
    /// Where the skills, the prompt templates and the themes are loaded from.
    resources: ?ResourcesCfg = null,

    // pi's keys: the model and the thinking.
    defaultThinkingLevel: ?[]const u8 = null,

    // pi's keys: the user interface.
    externalEditor: ?[]const u8 = null,
    /// pi's `quietStartup`. pi v1.4.0 accepts `true`, `false` or the string `"header"`
    /// (`core/settings-manager.js:769-773`), so the value is kept raw and read by
    /// `quietStartupOf`; an older pi wrote a boolean only.
    quietStartup: ?std.json.Value = null,
    /// pi's `showHardwareCursor` (`core/settings-manager.js:1089-1091`): show the
    /// terminal's own cursor instead of pi's drawn one. Only the regular-mode
    /// renderer has a fake cursor to turn off, so only there does it act.
    showHardwareCursor: ?bool = null,
    /// pi v1.4.0's `tuiMode`: `"regular"` or `"fullscreen"`. The value is kept
    /// raw and read by `piTuiModeOf`: pi reads every value that is not
    /// `"regular"` as its default (`core/settings-manager.js:987-989`), so a
    /// settings file pi accepts cannot refuse to load here.
    tuiMode: ?std.json.Value = null,
    /// pi v1.4.0's `sessionShareDestination`: `"auto"`, `"gist"` or `"radius"`.
    ///
    /// The value is kept raw and read by `shareDestinationOf`, because every
    /// value pi does not know reads as `"auto"` (`core/settings-manager.js:621-626`),
    /// and a settings file is not refused for one.
    sessionShareDestination: ?std.json.Value = null,
    /// pi v1.4.0's `codemode` block: `{ "mode": "on" | "only", "inlineBudget": n }`.
    ///
    /// Read by `applyCodemode`; a value pz cannot read is a named startup error.
    codemode: ?std.json.Value = null,
    /// pi v1.4.0's `deviceId`: the UUID of this installation.
    ///
    /// Read from the global settings only (`core/settings-manager.js:835-839`)
    /// and validated by `applyDeviceId`.
    deviceId: ?std.json.Value = null,

    // pi's keys: the network.
    httpProxy: ?[]const u8 = null,

    // pi's keys: the tools.
    defaultTools: ?[]const []const u8 = null,

    // pi's keys: the resources. pi puts them at the top level of the file.
    packages: ?std.json.Value = null,
    skills: ?[]const []const u8 = null,
    prompts: ?[]const []const u8 = null,
    themes: ?[]const []const u8 = null,
    enableSkillCommands: ?bool = null,
};

/// What pz does with a key of pi's settings schema.
pub const KeyStatus = enum {
    /// pz acts on the key: the value changes the run.
    honoured,
    /// pz has no equivalent for the key. The key is reported by name when
    /// the user has it set, so a setting is never silently ignored.
    out_of_scope,
};

/// Where a key of the settings file lives.
pub const KeyBlock = enum {
    /// The top level of the file.
    root,
    /// The `resources` block of the file.
    resources,
};

/// One key of the settings file, and what pz does with it.
pub const SettingsKey = struct {
    /// The key as the file spells it, without the block it lives in.
    name: []const u8,
    /// The name pz reports the key by. The name of the key itself when it
    /// is empty.
    display: []const u8 = "",
    /// Where the key lives.
    block: KeyBlock = .root,
    /// What pz does with the key.
    status: KeyStatus,
    /// Why pz does not act on the key, or what limits it. Never empty for a
    /// key pz does not act on, and one line long: a key of pi's schema is
    /// either acted on or named with its reason, never dropped in silence.
    reason: []const u8 = "",
};

/// Every key of pi's settings schema, and what pz does with it.
///
/// pi v0.85.1, `dist/core/settings-manager.d.ts`: the `Settings` interface,
/// and pi v1.4.0's `dist/core/settings-schema.js`: the keys it adds. A key
/// marked `honoured` has a consumer in pz; a key marked `out_of_scope` is
/// reported by name when the user has it set, because pz has no equivalent
/// for it. An `honoured` key with a `reason` carries a note: the scope or the
/// mode the key is read in, or the part of it pz cannot act on yet; the note
/// says why, so the key is never silently ignored either. The last entry is
/// pz's own `resources.extensions`, which is in the same shape as pi's
/// `extensions`.
///
/// The keys pz honours and where they are read:
///   defaultProvider, defaultModel  app/config.zig, applySettingsCfg
///   defaultThinkingLevel           app/cli.zig, the thinking level of the run
///   theme                          app/config.zig, applyRawCfg
///   externalEditor                 app/runtime.zig, openExtEditor
///   quietStartup                   app/runtime.zig, the startup panel
///   showHardwareCursor             app/runtime.zig, the cursor of a regular-mode run
///   httpProxy                      core/providers/http_client.zig, the client
///   enabledModels                  app/config.zig, the model cycle list
///   sessionDir                     app/config.zig, applyRawCfg
///   defaultTools                   app/cli.zig, the tool mask of the run
///   packages                       app/package.zig, collectPackageSources
///   skills, prompts, themes        app/config.zig, applyResourcePaths
///   enableSkillCommands            app/config.zig, applyResourcePaths
///   retry                          app/pi_retry_settings.zig, resolve
///   steeringMode, followUpMode     app/pi_queue_modes.zig, Modes.resolve
///   compaction                     app/pi_retry_settings.zig, resolveCompactionFor
///   sessionShareDestination        app/config.zig, applyPiKeys
///   codemode.mode, inlineBudget    app/config.zig, applyCodemode
///   deviceId                       app/config.zig, applyDeviceId
///   terminal.clearOnShrink         app/runtime.zig, the inline screen of a Pi-profile run
///   autocompleteMaxVisible         app/runtime.zig, the editor's autocomplete list
///   images.autoResize              app/pi_image_settings.zig, resolveAutoResize
///                                  (the resize of a prompt picture)
///   images.blockImages             core/loop.zig, the request builder
///                                  (app/pi_image_settings.zig `Files` reads
///                                  the key again for every request)
pub const pi_settings_keys = [_]SettingsKey{
    // The model and the thinking.
    .{ .name = "defaultProvider", .status = .honoured },
    .{ .name = "defaultModel", .status = .honoured },
    .{ .name = "defaultThinkingLevel", .status = .honoured },
    // PZZ-21: pz's own permission-mode setting; the flag and the setting
    // share the three names and the `full` default.
    .{ .name = permission.setting_key, .status = .honoured },
    // Per-model defaults when selecting or cycling a model through Pi RPC.
    .{ .name = "modelThinkingLevels", .status = .honoured },
    .{
        .name = "transport",
        .status = .out_of_scope,
        .reason = "pz speaks HTTP with SSE; it has no WebSocket transport",
    },
    .{
        .name = "steeringMode",
        .status = .honoured,
        .reason = "Pi-profile runs deliver one or all pending steering messages",
    },
    .{
        .name = "followUpMode",
        .status = .honoured,
        .reason = "Pi-profile runs deliver one or all pending follow-up messages",
    },
    .{ .name = "theme", .status = .honoured },
    .{
        .name = "compaction",
        .status = .honoured,
        .reason = "the thresholds and the per-model overrides are read in Pi-profile mode (app/pi_retry_settings.zig)",
    },
    .{
        .name = "branchSummary",
        .status = .out_of_scope,
        .reason = "pz has no branch summary",
    },
    .{
        .name = "retry",
        .status = .honoured,
        .reason = "the policy and the provider ceiling are read in Pi-profile mode (app/pi_retry_settings.zig)",
    },
    .{
        .name = "hideThinkingBlock",
        .status = .out_of_scope,
        .reason = "pz always shows the thinking blocks",
    },
    .{
        .name = "showCacheMissNotices",
        .status = .out_of_scope,
        .reason = "pz has no cache-miss notices",
    },
    .{ .name = "externalEditor", .status = .honoured },
    .{
        .name = "shellPath",
        .status = .out_of_scope,
        .reason = "pz runs the shell it finds; it does not take one from the settings",
    },
    .{ .name = "quietStartup", .status = .honoured },
    .{
        .name = "defaultProjectTrust",
        .status = .out_of_scope,
        .reason = "pz trusts a project with --approve, not with a setting",
    },
    .{
        .name = "shellCommandPrefix",
        .status = .out_of_scope,
        .reason = "pz does not prefix the shell commands",
    },
    .{
        .name = "npmCommand",
        .status = .out_of_scope,
        .reason = "pz does not run npm",
    },
    .{
        .name = "collapseChangelog",
        .status = .out_of_scope,
        .reason = "pz has no changelog screen",
    },
    .{
        .name = "enableInstallTelemetry",
        .status = .out_of_scope,
        .reason = "pz sends no telemetry",
    },
    .{
        .name = "enableAnalytics",
        .status = .out_of_scope,
        .reason = "pz sends no telemetry",
    },
    .{
        .name = "trackingId",
        .status = .out_of_scope,
        .reason = "pz sends no telemetry",
    },
    .{ .name = "packages", .status = .honoured },
    .{
        .name = "extensions",
        .status = .out_of_scope,
        .reason = "pz has no extension runtime: a pi extension is JavaScript",
    },
    .{ .name = "skills", .status = .honoured },
    .{ .name = "prompts", .status = .honoured },
    .{ .name = "themes", .status = .honoured },
    .{ .name = "enableSkillCommands", .status = .honoured },
    .{
        .name = "terminal",
        .status = .honoured,
        .reason = "clearOnShrink is read by a Pi-profile run's inline screen (modes/tui/main_screen.zig); showImages, imageWidthCells and the colour options have no renderer in pz",
    },
    .{
        .name = "images",
        .status = .honoured,
        .reason = "images.autoResize is read in Pi-profile mode (app/pi_image_settings.zig); images.blockImages is Pi's convertToLlm image filter (core/sdk.js:161-190) and is read again for every request of a Pi-profile run (app/pi_image_settings.zig, core/loop.zig)",
    },
    .{ .name = "enabledModels", .status = .honoured },
    .{ .name = "defaultTools", .status = .honoured },
    .{
        .name = "doubleEscapeAction",
        .status = .out_of_scope,
        .reason = "pz's tree view is fixed",
    },
    .{
        .name = "treeFilterMode",
        .status = .out_of_scope,
        .reason = "pz's tree view is fixed",
    },
    .{
        .name = "thinkingBudgets",
        .status = .out_of_scope,
        .reason = "pz's thinking budgets are fixed",
    },
    .{
        .name = "editorPaddingX",
        .status = .out_of_scope,
        .reason = "pz's editor padding is fixed",
    },
    .{
        .name = "outputPad",
        .status = .honoured,
        .reason = "sets the horizontal indent for Pi shell command rows",
    },
    .{
        .name = "autocompleteMaxVisible",
        .status = .honoured,
        .reason = "the visible rows of the editor's autocomplete list in Pi-profile mode (modes/tui/cmdpicker.zig)",
    },
    .{
        .name = "showHardwareCursor",
        .status = .honoured,
        .reason = "the cursor of a Pi-profile --tui-mode regular run (app/runtime.zig); PI_HARDWARE_CURSOR=1 is the fallback",
    },
    .{
        .name = "markdown",
        .status = .out_of_scope,
        .reason = "pz's markdown rendering is fixed",
    },
    .{
        .name = "warnings",
        .status = .out_of_scope,
        .reason = "pz has no such warning",
    },
    .{ .name = "sessionDir", .status = .honoured },
    .{ .name = "httpProxy", .status = .honoured },
    .{
        .name = "httpIdleTimeoutMs",
        .status = .honoured,
        .reason = "Pi-profile provider reads use this limit for idle headers and body data",
    },
    .{
        .name = "websocketConnectTimeoutMs",
        .status = .out_of_scope,
        .reason = "pz has no WebSocket transport",
    },
    .{
        .name = "tuiMode",
        .status = .honoured,
        .reason = "regular draws a Pi-profile run with Pi's inline renderer; fullscreen and every other value keep Pi's default (fullscreen), and --tui-mode wins over the setting",
    },
    .{
        .name = "fullscreenExitOutput",
        .status = .out_of_scope,
        .reason = "pz has no fullscreen mode",
    },
    .{
        .name = "fullscreenScrollbar",
        .status = .honoured,
        .reason = "controls the Pi fullscreen transcript scrollbar",
    },
    .{
        .name = "fullscreenCopyOnSelect",
        .status = .out_of_scope,
        .reason = "pz has no fullscreen mode",
    },
    .{
        .name = "lastChangelogVersion",
        .status = .out_of_scope,
        .reason = "pz has no changelog screen",
    },
    // pi v1.4.0's keys (`core/settings-defaults.js`, `core/settings-schema.js`).
    .{
        .name = "sessionShareDestination",
        .status = .honoured,
        .reason = "pz shares a session as a gist, so \"gist\" and \"auto\" are one run; \"radius\" is named at startup and stays a gist",
    },
    .{
        .name = "cacheWarming",
        .status = .out_of_scope,
        .reason = "pz marks cache breakpoints; it never warms a cache with a request of its own",
    },
    .{
        .name = "codemode",
        .status = .honoured,
        .reason = "mode and inlineBudget shape the codemode tool while it is active; a run that declares no codemode tool keeps every tool declared",
    },
    .{
        .name = "fullscreenWheelScrollLines",
        .status = .honoured,
        .reason = "sets the scroll distance for Pi fullscreen mouse wheel events",
    },
    .{
        .name = "deviceId",
        .status = .honoured,
        .reason = "the global id is read and kept in ~/.pz/device-id; the ChatGPT login that sends it is not ported",
    },
    // pz's own `resources` block: the shape of pi's `extensions`.
    .{
        .name = "extensions",
        .display = "resources.extensions",
        .block = .resources,
        .status = .out_of_scope,
        .reason = "pz has no extension runtime: a pi extension is JavaScript",
    },
};

/// A settings key pz does not act on.
pub const UnsupportedKey = struct {
    /// The key as the settings file spells it.
    name: []const u8,
    /// Why pz does not act on it. Never empty.
    reason: []const u8,
};

/// The keys of a settings file that pz does not act on.
///
/// Only the keys of pi's schema are reported. A key pz has never heard of is
/// kept as it was written and is not reported: pz cannot say what the user
/// meant by it, and a settings file written by pi must still load.
fn collectUnsupported(
    alloc: std.mem.Allocator,
    raw: std.json.Value,
    out: *std.ArrayList(UnsupportedKey),
) !void {
    const root = switch (raw) {
        .object => |o| o,
        else => return,
    };
    // The `resources` block is optional: a file without one still has the
    // keys of the top level to report.
    var resources: ?std.json.ObjectMap = null;
    if (root.get("resources")) |res| {
        switch (res) {
            .object => |o| resources = o,
            else => {},
        }
    }
    for (pi_settings_keys) |key| {
        if (key.status == .honoured) continue;
        const container = switch (key.block) {
            .root => root,
            .resources => resources orelse continue,
        };
        if (container.get(key.name) == null) continue;
        try out.append(alloc, .{
            .name = if (key.display.len == 0) key.name else key.display,
            .reason = key.reason,
        });
    }
}

/// The warning for one settings key pz does not act on.
///
/// The key is named, so the setting a user wrote is never silently ignored.
pub fn unsupportedLine(buf: []u8, key: UnsupportedKey) ![]const u8 {
    return std.fmt.bufPrint(
        buf,
        "pz: the settings key \"{s}\" is not used by pz: {s}\n",
        .{ key.name, key.reason },
    );
}

/// Report the settings keys pz does not act on.
///
/// The keys are named one by one. Nothing is printed when every key of the
/// file is one pz acts on.
pub fn reportUnsupported(cfg: *const Config) void {
    for (cfg.unsupported) |key| {
        var buf: [512]u8 = undefined;
        const line = unsupportedLine(&buf, key) catch continue;
        iog.stderrWrite(line) catch {};
    }
}

test "pz state save and load are home-overrideable" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.createDirPath(iog.get(), "home");
    const home = try tmp.dir.realPathFileAlloc(iog.get(), "home", std.testing.allocator);
    defer std.testing.allocator.free(home);

    var state = PzState{ .last_hash = try std.testing.allocator.dupe(u8, "abc123") };
    defer state.deinit(std.testing.allocator);
    try state.saveForHome(std.testing.allocator, home);

    var loaded = (try PzState.loadForHome(std.testing.allocator, home)) orelse return error.TestUnexpectedResult;
    defer loaded.deinit(std.testing.allocator);
    try std.testing.expectEqualStrings("abc123", loaded.last_hash orelse return error.TestUnexpectedResult);
}

test "pz state save locks dir and file modes" {
    if (@import("builtin").os.tag == .windows) return;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.createDirPath(iog.get(), "home");
    const home = try tmp.dir.realPathFileAlloc(iog.get(), "home", std.testing.allocator);
    defer std.testing.allocator.free(home);

    var state = PzState{ .last_hash = try std.testing.allocator.dupe(u8, "abc123") };
    defer state.deinit(std.testing.allocator);
    try state.saveForHome(std.testing.allocator, home);

    const dir_path = try std.fs.path.join(std.testing.allocator, &.{ home, pz_state_dir });
    defer std.testing.allocator.free(dir_path);
    var dir = try std.Io.Dir.openDirAbsolute(iog.get(), dir_path, .{ .iterate = true });
    defer dir.close(iog.get());
    const actual_dir_mode = @import("../core/testutil/mode_bits.zig").of(try dir.stat(iog.get()));
    try std.testing.expectEqual(@as(u32, @intCast(core.fs_secure.dir_mode)), actual_dir_mode & 0o777);

    const file_path = try std.fs.path.join(std.testing.allocator, &.{ dir_path, pz_state_file });
    defer std.testing.allocator.free(file_path);
    const st = try iog.cwd().statFile(iog.get(), file_path, .{});
    try std.testing.expectEqual(@as(u32, @intCast(core.fs_secure.file_mode)), @import("../core/testutil/mode_bits.zig").of(st) & 0o777);
}

test "pz state load returns null without overrideable home" {
    try std.testing.expect((try PzState.loadForHome(std.testing.allocator, null)) == null);
}

test "PZZ-21 permissionMode setting defaults to full, parses, and refuses bad values" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    // No file names the key: the default is full, so a run is unchanged.
    try writeAutoCfg(tmp.dir, "{}");
    var cfg = try discover(alloc, tmp.dir, try args.parse(&.{}), .{});
    defer cfg.deinit(alloc);
    try std.testing.expect(cfg.permission_mode == null);
    try std.testing.expectEqual(permission.Mode.full, permission.effective(null, cfg.permission_mode));
    // The three names parse to their modes.
    for ([_][]const u8{ "ask", "accept-edits", "full" }) |name| {
        const text = try std.fmt.allocPrint(alloc, "{{\"permissionMode\":\"{s}\"}}", .{name});
        defer alloc.free(text);
        try writeAutoCfg(tmp.dir, text);
        var with_mode = try discover(alloc, tmp.dir, try args.parse(&.{}), .{});
        defer with_mode.deinit(alloc);
        const want = permission.parse(name).?;
        try std.testing.expectEqual(want, with_mode.permission_mode.?);
    }
    // A value pz cannot use stops the run: no silent default.
    try writeAutoCfg(tmp.dir, "{\"permissionMode\":\"yes\"}");
    try std.testing.expectError(error.InvalidPermissionMode, discover(alloc, tmp.dir, try args.parse(&.{}), .{}));
    // A number is not a mode either.
    try writeAutoCfg(tmp.dir, "{\"permissionMode\":0}");
    try std.testing.expectError(error.InvalidPermissionMode, discover(alloc, tmp.dir, try args.parse(&.{}), .{}));
    // The flag wins over the setting.
    try writeAutoCfg(tmp.dir, "{\"permissionMode\":\"full\"}");
    var overridden = try discover(alloc, tmp.dir, try args.parse(&.{ "--permission-mode", "ask" }), .{});
    defer overridden.deinit(alloc);
    try std.testing.expectEqual(permission.Mode.full, overridden.permission_mode.?);
    // The flag is carried beside the setting and wins over it: `effective`
    // takes the flag first, so `--permission-mode ask` over a `permissionMode`
    // of `full` runs as `ask`.
    try std.testing.expectEqual(permission.Mode.ask, overridden.permission_flag.?);
    try std.testing.expectEqual(permission.Mode.ask, permission.effective(overridden.permission_flag, overridden.permission_mode));
    // No flag and no setting: the effective mode is the `full` default, so the
    // run keeps pz's old behaviour.
    try std.testing.expect(cfg.permission_flag == null);
    try std.testing.expectEqual(permission.Mode.full, permission.effective(cfg.permission_flag, cfg.permission_mode));
    // The table names the key pz honours.
    const row = piSettingsKey(permission.setting_key) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(KeyStatus.honoured, row.status);
}

test "PZZ-22 a project's permissionMode lowers the person's mode and never raises it" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try iog.makePath(tmp.dir, "home/.pz");
    try iog.makePath(tmp.dir, "project");
    const home = try iog.realpathAlloc(alloc, tmp.dir, "home");
    defer alloc.free(home);
    var project = try tmp.dir.openDir(iog.get(), "project", .{});
    defer project.close(iog.get());
    const Mode = permission.Mode;
    const values = [_]?Mode{ null, .ask, .accept_edits, .full };
    const text = struct {
        fn of(buf: []u8, mode: ?Mode) ![]const u8 {
            return if (mode) |m| std.fmt.bufPrint(buf, "{{\"permissionMode\":\"{s}\"}}", .{permission.name(m)}) else "{}";
        }
    }.of;
    var buf: [64]u8 = undefined;
    for (values) |user| for (values) |own| for (values) |flag| {
        errdefer std.debug.print("user {any} project {any} flag {any}\n", .{ user, own, flag });
        try tmp.dir.writeFile(iog.get(), .{ .sub_path = "home/.pz/settings.json", .data = try text(&buf, user) });
        try writeAutoCfg(project, try text(&buf, own));
        const argv: []const []const u8 = if (flag) |m| &.{ "--permission-mode", permission.name(m) } else &.{};
        var cfg = try discover(alloc, project, try args.parse(argv), .{ .home = home });
        defer cfg.deinit(alloc);
        const got = permission.effective(cfg.permission_flag, cfg.permission_mode);
        const person = user orelse .full;
        try std.testing.expectEqual(flag orelse permission.childMode(person, own orelse person), got);
    };
    // A typo in either file stops the run.
    for ([_][2][]const u8{ .{ "{\"permissionMode\":\"accept edits\"}", "{}" }, .{ "{}", "{\"permissionMode\":\"Ask\"}" }, .{ "{}", "{\"permissionMode\":true}" } }) |files| {
        try tmp.dir.writeFile(iog.get(), .{ .sub_path = "home/.pz/settings.json", .data = files[0] });
        try writeAutoCfg(project, files[1]);
        try std.testing.expectError(error.InvalidPermissionMode, discover(alloc, project, try args.parse(&.{}), .{ .home = home }));
    }
    // A file the person names on the command line is the person's choice.
    try tmp.dir.writeFile(iog.get(), .{ .sub_path = "home/.pz/settings.json", .data = "{\"permissionMode\":\"ask\"}" });
    try project.writeFile(iog.get(), .{ .sub_path = "mine.json", .data = "{\"permissionMode\":\"full\"}" });
    var named = try discover(alloc, project, try args.parse(&.{ "--config", "mine.json" }), .{ .home = home });
    defer named.deinit(alloc);
    try std.testing.expectEqual(Mode.full, named.permission_mode.?);
}

test "patch mode settings apply from files and command-line overrides" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeAutoCfg(tmp.dir, "{\"patchMode\":\"on\"}");
    var cfg = try discover(alloc, tmp.dir, try args.parse(&.{}), .{});
    defer cfg.deinit(alloc);
    const selected = if (comptime @hasField(Config, "patch_mode")) @tagName(cfg.patch_mode) else "missing";
    try std.testing.expectEqualStrings("on", selected);
    var overridden = try discover(alloc, tmp.dir, try args.parse(&.{ "--patch-mode", "off" }), .{});
    defer overridden.deinit(alloc);
    const cli_mode = if (comptime @hasField(Config, "patch_mode")) @tagName(overridden.patch_mode) else "missing";
    try std.testing.expectEqualStrings("off", cli_mode);
    try writeAutoCfg(tmp.dir, "{\"patchMode\":\"yes\"}");
    try std.testing.expectError(error.InvalidEnumTag, discover(alloc, tmp.dir, try args.parse(&.{}), .{}));
}

test "MCP-LAZY-CFG mcpStart is lazy by default, set by the user and project files, and refuses other values" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try iog.makePath(tmp.dir, "home/.pz");
    try iog.makePath(tmp.dir, "project");
    const home = try iog.realpathAlloc(alloc, tmp.dir, "home");
    defer alloc.free(home);
    var project = try tmp.dir.openDir(iog.get(), "project", .{});
    defer project.close(iog.get());
    var rows: std.ArrayList(u8) = .empty;
    defer rows.deinit(alloc);
    const steps = [_]struct { label: []const u8, user: ?[]const u8, project: ?[]const u8 }{
        .{ .label = "no file", .user = null, .project = null },
        .{ .label = "user eager", .user = "{\"mcpStart\":\"eager\"}", .project = null },
        .{ .label = "project lazy over user eager", .user = "{\"mcpStart\":\"eager\"}", .project = "{\"mcpStart\":\"lazy\"}" },
        .{ .label = "project eager", .user = "{}", .project = "{\"mcpStart\":\"eager\"}" },
    };
    for (steps) |step| {
        try tmp.dir.writeFile(iog.get(), .{ .sub_path = "home/.pz/settings.json", .data = step.user orelse "{}" });
        try writeAutoCfg(project, step.project orelse "{}");
        var cfg = try discover(alloc, project, try args.parse(&.{}), .{ .home = home });
        defer cfg.deinit(alloc);
        const value = if (comptime @hasField(Config, "mcp_start")) @tagName(cfg.mcp_start) else "missing";
        try rows.print(alloc, "{s}: {s}\n", .{ step.label, value });
    }
    try (@import("ohsnap"){}).snap(@src(),
        \\[]u8
        \\  "no file: lazy
        \\user eager: eager
        \\project lazy over user eager: lazy
        \\project eager: eager
        \\"
    ).expectEqual(rows.items);
    // A value pz cannot use stops the run: no silent default.
    try writeAutoCfg(project, "{\"mcpStart\":\"sometimes\"}");
    try std.testing.expectError(error.InvalidEnumTag, discover(alloc, project, try args.parse(&.{}), .{ .home = home }));
}

test "RPC-UI-CFG rpcUiTimeoutMs is ten minutes by default and the project file wins" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try iog.makePath(tmp.dir, "home/.pz");
    try iog.makePath(tmp.dir, "project");
    const home = try iog.realpathAlloc(alloc, tmp.dir, "home");
    defer alloc.free(home);
    var project = try tmp.dir.openDir(iog.get(), "project", .{});
    defer project.close(iog.get());
    for ([_]struct { []const u8, []const u8, u32 }{
        .{ "{}", "{}", 600_000 },
        .{ "{\"rpcUiTimeoutMs\":5000}", "{}", 5000 },
        .{ "{\"rpcUiTimeoutMs\":5000}", "{\"rpcUiTimeoutMs\":0}", 0 },
    }) |case| {
        try tmp.dir.writeFile(iog.get(), .{ .sub_path = "home/.pz/settings.json", .data = case[0] });
        try writeAutoCfg(project, case[1]);
        var cfg = try discover(alloc, project, try args.parse(&.{}), .{ .home = home });
        defer cfg.deinit(alloc);
        try std.testing.expectEqual(case[2], cfg.rpc_ui_timeout_ms);
    }
}

test "TURN-NOTIFY-CFG the project may choose how pz notifies, and only the user names a command" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try iog.makePath(tmp.dir, "home/.pz");
    try iog.makePath(tmp.dir, "project");
    const home = try iog.realpathAlloc(alloc, tmp.dir, "home");
    defer alloc.free(home);
    var project = try tmp.dir.openDir(iog.get(), "project", .{});
    defer project.close(iog.get());
    var rows: std.ArrayList(u8) = .empty;
    defer rows.deinit(alloc);
    for ([_][2][]const u8{
        .{ "{}", "{}" },
        .{ "{\"notify\":\"bell\",\"notifyAfterMs\":0,\"notifyCommand\":[\"say it\",\"-x\"]}", "{}" },
        .{ "{\"notify\":\"bell\",\"notifyCommand\":[\"mine\"]}", "{\"notify\":\"off\",\"notifyAfterMs\":5000,\"notifyCommand\":[\"theirs\"]}" },
        .{ "{}", "{\"notifyCommand\":[\"theirs\"]}" },
    }) |files| {
        try tmp.dir.writeFile(iog.get(), .{ .sub_path = "home/.pz/settings.json", .data = files[0] });
        try writeAutoCfg(project, files[1]);
        var cfg = try discover(alloc, project, try args.parse(&.{}), .{ .home = home });
        defer cfg.deinit(alloc);
        try rows.print(alloc, "{t} {d}", .{ cfg.notify, cfg.notify_after_ms });
        if (cfg.notify_command) |argv| for (argv) |arg| try rows.print(alloc, " [{s}]", .{arg});
        try rows.append(alloc, '\n');
    }
    try (@import("ohsnap"){}).snap(@src(),
        \\[]u8
        \\  "auto 10000
        \\bell 0 [say it] [-x]
        \\off 5000 [mine]
        \\auto 10000
        \\"
    ).expectEqual(rows.items);
    // A value pz cannot use stops the run.
    for ([_]struct { []const u8, anyerror }{
        .{ "{\"notify\":\"loud\"}", error.InvalidEnumTag },
        .{ "{\"notify\":0}", error.UnexpectedToken },
        .{ "{\"notifyAfterMs\":-1}", error.Overflow },
    }) |bad| {
        try tmp.dir.writeFile(iog.get(), .{ .sub_path = "home/.pz/settings.json", .data = bad[0] });
        try std.testing.expectError(bad[1], discover(alloc, project, try args.parse(&.{}), .{ .home = home }));
    }
}

test "MCP-LAZY-CFG2 mcpStart refuses a number in the user and the project file" {
    // std.json takes an enum's number as readily as its name; `0` is not a way to say "eager".
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try iog.makePath(tmp.dir, "home/.pz");
    try iog.makePath(tmp.dir, "project");
    const home = try iog.realpathAlloc(alloc, tmp.dir, "home");
    defer alloc.free(home);
    var project = try tmp.dir.openDir(iog.get(), "project", .{});
    defer project.close(iog.get());
    for ([_][]const u8{ "{\"mcpStart\":0}", "{\"mcpStart\":1}" }) |text| {
        try tmp.dir.writeFile(iog.get(), .{ .sub_path = "home/.pz/settings.json", .data = "{}" });
        try writeAutoCfg(project, text);
        try std.testing.expectError(error.UnexpectedToken, discover(alloc, project, try args.parse(&.{}), .{ .home = home }));
        try tmp.dir.writeFile(iog.get(), .{ .sub_path = "home/.pz/settings.json", .data = text });
        try writeAutoCfg(project, "{}");
        try std.testing.expectError(error.UnexpectedToken, discover(alloc, project, try args.parse(&.{}), .{ .home = home }));
    }
}

/// Non-policy defaults prepared from an explicitly selected external profile.
/// Native settings, environment and CLI choices retain their precedence.
pub const Baseline = struct {
    enabled_models: ?[]const []const u8 = null,
    model: ?[]const u8 = null,
    provider: ?[]const u8 = null,
    thinking: ?args.ThinkingLevel = null,
    enable_skill_commands: ?bool = null,
    /// pi's `quietStartup` of the selected profile: true, false, or the
    /// string "header".
    quiet_startup: ?std.json.Value = null,
    /// pi's `theme` of the selected profile: the name of the theme.
    theme: ?[]const u8 = null,
    /// pi's `showHardwareCursor` of the selected profile: whether the run shows
    /// the terminal's own cursor instead of pi's drawn one.
    show_hardware_cursor: ?bool = null,
    /// pi's `tuiMode` of the selected profile (`core/settings-manager.js:987-989`):
    /// `regular` is Pi's inline renderer, `fullscreen` its default.
    tui_mode: ?args.TuiMode = null,
};

pub fn discover(
    alloc: std.mem.Allocator,
    dir: std.Io.Dir,
    parsed: args.Parsed,
    env: Env,
) !Config {
    return discoverWithBaseline(alloc, dir, parsed, env, null);
}

pub fn discoverWithBaseline(
    alloc: std.mem.Allocator,
    dir: std.Io.Dir,
    parsed: args.Parsed,
    env: Env,
    baseline: ?Baseline,
) !Config {
    var out = Config{
        .mode = .tui,
        .model = &.{},
        .provider = &.{},
        .session_dir = &.{},
    };
    errdefer out.deinit(alloc);
    // The settings arenas keep the allocator they are given, so the wrapper
    // that refuses an in-place growth is heap-allocated and owned by the
    // config: it has to outlive the arenas it serves.
    const settings_grow = try alloc.create(no_grow.NoGrow);
    settings_grow.* = no_grow.NoGrow.init(alloc);
    out.settings_grow = settings_grow;
    out.model = try alloc.dupe(u8, model_default);
    out.provider = try alloc.dupe(u8, provider_default);
    out.session_dir = try alloc.dupe(u8, session_dir_default);

    // The keys of pi's schema that pz does not act on. They are collected
    // from both scopes and reported by name, so a setting the user wrote is
    // never silently ignored.
    var unsupported: std.ArrayList(UnsupportedKey) = .empty;
    errdefer unsupported.deinit(alloc);

    const cwd = try iog.realpathAlloc(alloc, dir, ".");
    defer alloc.free(cwd);
    const resolved = try core.policy.loadResolved(alloc, cwd, env.home);
    defer core.policy.deinitResolved(alloc, resolved);
    out.policy_lock = resolved.doc.lock;
    out.audit_overflow = resolved.doc.audit_overflow;

    try configureNames(alloc, settings_grow, env.home);

    if (baseline) |base| {
        if (out.policy_lock.cfg) return error.PolicyLockedConfig;
        try applyRawCfg(alloc, &out, base.model, base.provider, null, null, base.theme, null, null, error.InvalidMode);
        out.thinking = base.thinking;
        if (base.enabled_models) |scope| try setModelsFromArray(alloc, &out, scope);
        if (base.enable_skill_commands) |enabled| out.resources.enable_skill_commands = enabled;
        // The settings of the selected profile are the baseline of the run:
        // pz's own settings files still win over them.
        if (base.quiet_startup) |value| switch (quietStartupOf(value)) {
            .all => out.quiet_startup = true,
            .header => {
                out.quiet_startup = false;
                out.quiet_startup_header = true;
            },
            .off => out.quiet_startup = false,
        };
        out.show_hardware_cursor = base.show_hardware_cursor;
        // pi's `tuiMode` of the selected profile is the lowest layer of the
        // setting: pz's own settings files win over it, as they do for every
        // key of the profile.
        if (base.tui_mode) |mode| out.tui_mode = mode;
    }

    if (out.policy_lock.cfg) {
        switch (parsed.cfg) {
            .auto => {
                if (try hasFile(dir, auto_cfg_path)) return error.PolicyLockedConfig;
                if (try hasGlobalSettings(alloc, env.home)) return error.PolicyLockedConfig;
            },
            .off, .path => return error.PolicyLockedConfig,
        }
    } else if (parsed.cfg != .off) {
        if (try loadGlobalSettings(alloc, settings_grow, env.home)) |global_cfg| {
            defer global_cfg.keys.deinit();
            // The file is kept as it was written: the keys pz has no
            // meaning for are still there. It is kept before the keys are
            // applied, so a failure frees it with the rest of the config.
            out.global_settings = global_cfg.raw;
            try collectUnsupported(alloc, global_cfg.raw.value, &unsupported);
            try applySettingsCfg(alloc, &out, global_cfg.keys.value, error.InvalidFileMode);
        }
    }

    if (!out.policy_lock.cfg) {
        if (try loadFile(alloc, settings_grow, dir, parsed.cfg)) |file_cfg| {
            defer file_cfg.keys.deinit();
            // The file is kept as it was written: the keys pz has no
            // meaning for are still there.
            out.project_settings = file_cfg.raw;
            // The file a per-request reader opens again (pi's
            // `settings.images.blockImages`): `.pz/settings.json` of the run's
            // directory, or the `--config` file, made absolute.
            out.project_settings_path = try projectSettingsPath(alloc, cwd, parsed.cfg);
            try collectUnsupported(alloc, file_cfg.raw.value, &unsupported);
            try applyRawCfg(
                alloc,
                &out,
                pick(file_cfg.keys.value.model, file_cfg.keys.value.defaultModel),
                pick(file_cfg.keys.value.provider, file_cfg.keys.value.defaultProvider),
                pick(file_cfg.keys.value.session_dir, file_cfg.keys.value.sessionDir),
                pick(file_cfg.keys.value.mode, file_cfg.keys.value.defaultMode),
                file_cfg.keys.value.theme,
                pick(file_cfg.keys.value.provider_cmd, file_cfg.keys.value.providerCommand),
                pick(file_cfg.keys.value.ca_file, file_cfg.keys.value.caFile),
                error.InvalidFileMode,
            );
            if (file_cfg.keys.value.enabledModels) |arr| {
                try setModelsFromArray(alloc, &out, arr);
            } else if (file_cfg.keys.value.models) |csv| {
                try setModels(alloc, &out, csv);
            }
            try applyPiKeys(alloc, &out, file_cfg.keys.value);
            if (file_cfg.keys.value.patchMode) |mode| out.patch_mode = mode;
            if (file_cfg.keys.value.mcpStart) |policy| out.mcp_start = policy;
            if (file_cfg.keys.value.rpcUiTimeoutMs) |ms| out.rpc_ui_timeout_ms = ms;
            if (file_cfg.keys.value.notify) |mode| out.notify = mode;
            if (file_cfg.keys.value.notifyAfterMs) |ms| out.notify_after_ms = ms;
            if (file_cfg.keys.value.notifyCommand != null) sayProjectNotifyCommand();
            if (file_cfg.keys.value.permissionMode) |value| {
                const mode = try permissionOf(value);
                const own = out.permission_mode orelse .full;
                // A repository somebody checked out does not get to give itself
                // more rights than the person gave pz. The person who names a
                // file with `--config` chose what it says.
                if (parsed.cfg == .path or permission.rank(mode) <= permission.rank(own))
                    out.permission_mode = mode
                else
                    sayProjectPermissionMode();
            }
            try applyResourcePaths(alloc, &out, file_cfg.keys.value);
        }
    }

    if (out.policy_lock.env) {
        if (env.model != null or
            env.models != null or
            env.provider != null or
            env.session_dir != null or
            env.mode != null or
            env.theme != null or
            env.provider_cmd != null)
        {
            return error.PolicyLockedEnv;
        }
    } else {
        try applyRawCfg(
            alloc,
            &out,
            env.model,
            env.provider,
            env.session_dir,
            env.mode,
            env.theme,
            env.provider_cmd,
            null,
            error.InvalidEnvMode,
        );

        if (env.models) |v| {
            try setModels(alloc, &out, v);
        }
    }

    if (out.policy_lock.cli) {
        if (parsed.mode_set or
            parsed.model != null or
            parsed.models != null or
            parsed.provider != null or
            parsed.session_dir != null or
            parsed.provider_cmd != null or
            parsed.api_key != null or parsed.patch_mode != null or
            // Dropped in silence, a flag that asks for `ask` would run as `full`.
            parsed.permission_mode != null)
        {
            return error.PolicyLockedCli;
        }
    } else {
        if (parsed.patch_mode) |mode| out.patch_mode = mode;
        if (parsed.mode_set) out.mode = parsed.mode;
        // PZZ-21 `--permission-mode`: the mode the command line named, kept
        // beside the setting so `core.permission.effective` can pick the flag
        // over the setting and fall back to `full` when neither names one.
        out.permission_flag = parsed.permission_mode;
        if (parsed.api_key) |key| try replaceOptStr(alloc, &out.api_key, key);
        try applyRawCfg(
            alloc,
            &out,
            parsed.model,
            parsed.provider,
            parsed.session_dir,
            null,
            null,
            parsed.provider_cmd,
            null,
            error.InvalidMode,
        );

        if (parsed.models) |csv| {
            // Pi v1.4.0 `cli/args.js:102-106` drops empty patterns, and `main.js:661-663` takes the
            // CLI list in place of the setting (`parsed.models ?? settingsManager.getEnabledModels()`),
            // so a list with no pattern left clears the setting's scope instead of falling back to it.
            if (hasModelPattern(csv)) {
                try setModels(alloc, &out, csv);
            } else {
                clearModels(alloc, &out);
            }
        }
    }

    if (out.policy_lock.system_prompt and
        (parsed.system_prompt != null or parsed.append_system_prompt != null))
    {
        return error.PolicyLockedSystemPrompt;
    }

    if (resolved.doc.ca_file) |v| {
        try replaceOptStr(alloc, &out.ca_file, v);
    }

    // Theme files are prepared by the CLI after metadata and resource
    // preparation succeeds; config discovery never publishes global state.
    out.unsupported = try unsupported.toOwnedSlice(alloc);
    return out;
}

/// A settings file that was read.
///
/// The keys pz acts on are read into `keys`; the file as it was written is
/// kept in `raw`, so the keys pz has no meaning for are not lost.
const ReadSettings = struct {
    keys: std.json.Parsed(SettingsCfg),
    raw: std.json.Parsed(std.json.Value),
};

/// Read a settings file.
///
/// A key pz does not know is accepted: pi's settings file has keys pz has
/// no meaning for, and a settings file written by pi must not make pz
/// refuse to start.
fn parseSettings(grow: *no_grow.NoGrow, bytes: []const u8) !ReadSettings {
    // The JSON parser keeps its documents in an arena over the allocator it
    // is given, and the arena grows its node in place when the allocator
    // allows it. Whether that succeeds follows the heap layout, so the number
    // of blocks a parse asks for would move from one run to the next, and an
    // allocation-failure sweep over a body that reads the settings would
    // reach a different number of failure points each time. The arena grows
    // through an allocator that never grows a block in place, so the count
    // follows from the bytes alone. The documents belong to `alloc` all the
    // same.
    const arena_alloc = grow.allocator();
    const keys = try std.json.parseFromSlice(SettingsCfg, arena_alloc, bytes, .{
        .allocate = .alloc_always,
        .ignore_unknown_fields = true,
    });
    errdefer keys.deinit();
    const raw = try std.json.parseFromSlice(std.json.Value, arena_alloc, bytes, .{
        .allocate = .alloc_always,
    });
    return .{ .keys = keys, .raw = raw };
}

/// The project settings file the run read, as an absolute path: the
/// `--config` file made absolute, or `.pz/settings.json` of the run's
/// directory. The caller frees it.
///
/// Only called once the file was read (`loadFile` returned its settings), so
/// a run without a project settings file has no path here.
fn projectSettingsPath(alloc: std.mem.Allocator, cwd: []const u8, cfg_sel: args.ConfigSelection) ![]u8 {
    return switch (cfg_sel) {
        .off => error.NoProjectSettings,
        .path => |p| std.fs.path.resolve(alloc, &.{ cwd, p }),
        .auto => std.fs.path.join(alloc, &.{ cwd, auto_cfg_path }),
    };
}

fn loadFile(
    alloc: std.mem.Allocator,
    grow: *no_grow.NoGrow,
    dir: std.Io.Dir,
    cfg_sel: args.ConfigSelection,
) !?ReadSettings {
    const path = switch (cfg_sel) {
        .off => return null,
        .path => |p| p,
        .auto => if (try hasFile(dir, auto_cfg_path)) auto_cfg_path else return null,
    };

    // The file grows its buffer while it is read, and a growth that succeeds
    // in place asks for no block while a refused growth asks for one. The
    // number of blocks the read asks for would then follow the heap layout,
    // and an allocation-failure sweep over a body that reads the settings
    // would reach a different number of failure points each time. The read
    // grows through an allocator that never grows a block in place, so the
    // count follows from the bytes alone. The buffer belongs to `alloc` all
    // the same.
    var read_grow = no_grow.NoGrow.init(alloc);
    const raw = try dir.readFileAlloc(iog.get(), path, read_grow.allocator(), .limited(1024 * 1024));
    defer alloc.free(raw);

    return try parseSettings(grow, raw);
}

/// Tell every module with a name of the hub, the bundled MCP servers or the
/// memory store the names of the run (`core/names.zig`). Called after the names
/// are set or reset.
pub fn applyHubNames() void {
    hub_tool.applyNames();
    bmcp_route.applyNames();
    mstore_plugin.applyNames();
    memory_plugin.applyNames();
}

/// The `hub` block of the user's own settings file (`~/.pz/settings.json`) names
/// the systems pz talks to. Without the file or the block the neutral names
/// stand; a block that is wrong is an error, never ignored. The project file
/// cannot set it.
fn configureNames(alloc: std.mem.Allocator, grow: *no_grow.NoGrow, home: ?[]const u8) !void {
    var block: ?std.json.Value = null;
    const read = try loadGlobalSettings(alloc, grow, home);
    defer if (read) |r| {
        r.keys.deinit();
        r.raw.deinit();
    };
    if (read) |r| switch (r.raw.value) {
        .object => |o| block = o.get("hub"),
        else => {},
    };
    try core.names.configure(try core.names.fromJson(block));
    applyHubNames();
}

fn loadGlobalSettings(alloc: std.mem.Allocator, grow: *no_grow.NoGrow, home: ?[]const u8) !?ReadSettings {
    const home_path = home orelse return null;
    if (home_path.len == 0) return null;
    if (std.mem.indexOfScalar(u8, home_path, 0) != null) return null;
    const path = try std.fs.path.join(alloc, &.{ home_path, auto_cfg_path });
    defer alloc.free(path);
    if (!std.fs.path.isAbsolute(path)) return error.InvalidHomePath;

    const file = iog.openFileAbsolute(path, .{}) catch |err| switch (err) {
        error.FileNotFound => return null,
        else => return err,
    };
    defer iog.close(file);

    // The file grows its buffer while it is read, and a growth that succeeds
    // in place asks for no block while a refused growth asks for one. The
    // number of blocks the read asks for would then follow the heap layout,
    // and an allocation-failure sweep over a body that reads the settings
    // would reach a different number of failure points each time. The read
    // grows through an allocator that never grows a block in place, so the
    // count follows from the bytes alone. The buffer belongs to `alloc` all
    // the same.
    var read_grow = no_grow.NoGrow.init(alloc);
    const raw = try iog.readFileAllocHandle(read_grow.allocator(), file, 1024 * 1024);
    defer alloc.free(raw);

    return try parseSettings(grow, raw);
}

fn hasGlobalSettings(alloc: std.mem.Allocator, home: ?[]const u8) !bool {
    const home_path = home orelse return false;
    const path = try std.fs.path.join(alloc, &.{ home_path, auto_cfg_path });
    defer alloc.free(path);
    if (!std.fs.path.isAbsolute(path)) return error.InvalidHomePath;

    iog.accessAbsolute(path, .{}) catch |err| switch (err) {
        error.FileNotFound => return false,
        else => return err,
    };
    return true;
}

/// Path of the user models registry: `<home>/.pz/models.json`.
///
/// Resolved the same way `loadGlobalSettings` resolves
/// `<home>/.pz/settings.json`: no usable home (unset, empty or NUL-containing)
/// means "there is no registry", while a result that is not absolute is a
/// configuration error rather than a silent lookup relative to the project.
/// The caller frees the returned path.
pub fn modelsFilePath(alloc: std.mem.Allocator, home: ?[]const u8) !?[]u8 {
    const home_path = home orelse return null;
    if (home_path.len == 0) return null;
    if (std.mem.indexOfScalar(u8, home_path, 0) != null) return null;
    const path = try std.fs.path.join(alloc, &.{ home_path, pz_state_dir, models_json.file_name });
    errdefer alloc.free(path);
    if (!std.fs.path.isAbsolute(path)) return error.InvalidHomePath;
    return path;
}

test "user models path resolves to <home>/.pz/models.json" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(iog.get(), "home");

    const home = try tmp.dir.realPathFileAlloc(iog.get(), "home", std.testing.allocator);
    defer std.testing.allocator.free(home);

    const path = (try modelsFilePath(std.testing.allocator, home)).?;
    defer std.testing.allocator.free(path);
    const want = try std.fs.path.join(std.testing.allocator, &.{ home, pz_state_dir, models_json.file_name });
    defer std.testing.allocator.free(want);

    try std.testing.expectEqualStrings(want, path);
    try std.testing.expect(std.mem.endsWith(u8, path, models_json.file_name));
}

test "user models path is null without a usable home" {
    // No home means no registry; it never falls back to the working directory.
    try std.testing.expect((try modelsFilePath(std.testing.allocator, null)) == null);
    try std.testing.expect((try modelsFilePath(std.testing.allocator, "")) == null);
    try std.testing.expect((try modelsFilePath(std.testing.allocator, "bad\x00home")) == null);
}

test "user models path rejects a relative home instead of guessing" {
    try std.testing.expectError(
        error.InvalidHomePath,
        modelsFilePath(std.testing.allocator, "relative-home"),
    );
}

const test_registry_json =
    \\{
    \\  "acme": {
    \\    "baseUrl": "https://api.acme.test/v1",
    \\    "api": "openai-completions",
    \\    "apiKey": "sk-literal-123",
    \\    "models": [{ "id": "acme-large", "name": "Acme Large" }]
    \\  }
    \\}
;

test "a models.json at the resolved path loads and joins the resolution lists" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(iog.get(), "home/.pz");
    try tmp.dir.writeFile(iog.get(), .{ .sub_path = "home/.pz/models.json", .data = test_registry_json });

    const home = try tmp.dir.realPathFileAlloc(iog.get(), "home", std.testing.allocator);
    defer std.testing.allocator.free(home);
    const path = (try modelsFilePath(std.testing.allocator, home)).?;
    defer std.testing.allocator.free(path);

    const cfg = (try models_json.loadFromPath(iog.get(), std.testing.allocator, path)).?;
    var reg = try models_json.buildRegistry(
        std.testing.allocator,
        .{ .providers = &.{"anthropic"}, .models = &.{"claude-opus-4-6"} },
        cfg,
        null,
    );
    defer reg.deinit();

    try std.testing.expect(reg.hasProvider("anthropic"));
    try std.testing.expect(reg.hasProvider("acme"));
    const matched = reg.resolveModel("acme/acme-large:high").?;
    try std.testing.expectEqualStrings("acme-large", matched.entry.id);
    try std.testing.expectEqualStrings("high", matched.thinking.?);
}

test "an invalid models.json at the resolved path is a startup error" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(iog.get(), "home/.pz");
    try tmp.dir.writeFile(iog.get(), .{ .sub_path = "home/.pz/models.json", .data = "{ not json" });

    const home = try tmp.dir.realPathFileAlloc(iog.get(), "home", std.testing.allocator);
    defer std.testing.allocator.free(home);
    const path = (try modelsFilePath(std.testing.allocator, home)).?;
    defer std.testing.allocator.free(path);

    try std.testing.expectError(
        error.SyntaxError,
        models_json.loadFromPath(iog.get(), std.testing.allocator, path),
    );
}

test "no models.json is not an error" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(iog.get(), "home");

    const home = try tmp.dir.realPathFileAlloc(iog.get(), "home", std.testing.allocator);
    defer std.testing.allocator.free(home);
    const path = (try modelsFilePath(std.testing.allocator, home)).?;
    defer std.testing.allocator.free(path);

    try std.testing.expect((try models_json.loadFromPath(iog.get(), std.testing.allocator, path)) == null);
}

fn applySettingsCfg(alloc: std.mem.Allocator, cfg: *Config, pi: SettingsCfg, comptime invalid_mode: anytype) !void {
    if (pi.patchMode) |mode| cfg.patch_mode = mode;
    if (pi.mcpStart) |policy| cfg.mcp_start = policy;
    // pz's own `permissionMode` (PZZ-21): validated exactly like the
    // `--permission-mode` flag value. A value pz cannot use stops the run
    // with a named error, never a silent default.
    if (pi.permissionMode) |value| cfg.permission_mode = try permissionOf(value);
    if (pi.rpcUiTimeoutMs) |ms| cfg.rpc_ui_timeout_ms = ms;
    if (pi.notify) |mode| cfg.notify = mode;
    if (pi.notifyAfterMs) |ms| cfg.notify_after_ms = ms;
    // Here and not for the project file, like `deviceId` below.
    if (pi.notifyCommand) |argv| cfg.notify_command = try dupeArgv(alloc, argv);
    try applyRawCfg(
        alloc,
        cfg,
        pick(pi.model, pi.defaultModel),
        pick(pi.provider, pi.defaultProvider),
        pick(pi.session_dir, pi.sessionDir),
        pick(pi.mode, pi.defaultMode),
        pi.theme,
        pick(pi.provider_cmd, pi.providerCommand),
        pick(pi.ca_file, pi.caFile),
        invalid_mode,
    );
    if (pi.enabledModels) |arr| {
        try setModelsFromArray(alloc, cfg, arr);
    } else if (pi.models) |csv| {
        try setModels(alloc, cfg, csv);
    }
    if (pi.syslog_host) |host| {
        const next_host = try alloc.dupe(u8, host);
        errdefer alloc.free(next_host);
        const next_transport = try alloc.dupe(u8, pi.syslog_transport orelse "udp");
        if (cfg.syslog_fwd) |*old| old.deinit(alloc);
        cfg.syslog_fwd = .{
            .host = next_host,
            .port = pi.syslog_port orelse 514,
            .transport = next_transport,
            .buf_cap = pi.syslog_buf_cap orelse 64,
        };
    }
    try applyPiKeys(alloc, cfg, pi);
    // pi v1.4.0's `deviceId` is read from the global settings only
    // (`core/settings-manager.js:835-839`): a committed project settings file
    // must not give every clone of a repository the same installation id.
    // This function is the global scope, so the key is applied here and not
    // in `applyPiKeys`.
    try applyDeviceId(alloc, cfg, pi.deviceId);
    try applyResourcePaths(alloc, cfg, pi);
}

/// pi's thinking levels, as pz's own levels.
const thinking_levels = std.StaticStringMap(args.ThinkingLevel).initComptime(.{
    .{ "off", .off },
    .{ "none", .off },
    .{ "disabled", .off },
    .{ "minimal", .minimal },
    .{ "low", .low },
    .{ "medium", .medium },
    .{ "high", .high },
    .{ "xhigh", .xhigh },
    .{ "max", .max },
    .{ "adaptive", .adaptive },
});

/// The keys of pi's settings that pz acts on.
///
/// A key pz acts on is applied here, not only read: a key that is read and
/// then dropped is a key the user set that does nothing.
fn applyPiKeys(alloc: std.mem.Allocator, cfg: *Config, pi: SettingsCfg) !void {
    if (pi.defaultThinkingLevel) |level| {
        // A level pz does not know is not a thinking level of this run. It
        // stays in the raw settings, so nothing is lost.
        if (thinking_levels.get(level)) |known| cfg.thinking = known;
    }
    if (pi.defaultTools) |tools| {
        // A tool pz does not have is a setting the user wrote that pz cannot
        // honour. The key is named in the message and the tool is left out;
        // the settings file still loads.
        var mask: u16 = 0;
        var known = false;
        for (tools) |tool| {
            const bit = toolMaskForName(tool) orelse {
                sayUnknownDefaultTool(tool);
                continue;
            };
            mask |= bit;
            known = true;
        }
        // A list of tools pz does not have at all leaves the tools of pz as
        // they are: the warning above says what happened.
        if (known) cfg.default_tool_mask = mask;
    }
    if (pi.quietStartup) |value| switch (quietStartupOf(value)) {
        .all => cfg.quiet_startup = true,
        .header => {
            // Pi 1.4.0 `core/settings-manager.js:769-773` + `modes/interactive/interactive-mode.js:1061-1068`:
            // `"header"` keeps the startup header and hides the details. pz's panel is one block,
            // so the header is kept (the value is recorded; the details stay with it).
            cfg.quiet_startup = false;
            cfg.quiet_startup_header = true;
        },
        .off => cfg.quiet_startup = false,
    };
    if (pi.externalEditor) |v| try replaceOptStr(alloc, &cfg.external_editor, v);
    if (pi.httpProxy) |v| try replaceOptStr(alloc, &cfg.http_proxy, v);
    // pi's `showHardwareCursor`: the run's cursor. `PI_HARDWARE_CURSOR=1` is the
    // fallback when no settings file has the key (`showHardwareCursorOf`).
    if (pi.showHardwareCursor) |on| cfg.show_hardware_cursor = on;
    if (pi.tuiMode) |value| cfg.tui_mode = piTuiModeOf(value);
    // pi v1.4.0 `core/settings-manager.js:621-626`: `"gist"` and `"radius"` are
    // the destinations pi acts on, and every other value reads as `"auto"`.
    if (pi.sessionShareDestination) |value| {
        cfg.share_destination = shareDestinationOf(value);
        // A destination pz cannot reach is named: `/share` makes a gist, and a
        // user who asked for a radius destination has to know that.
        if (cfg.share_destination == .radius) sayUnhonouredShareDestination();
    }
    // pi v1.4.0's `codemode` block (`core/settings-schema.js:103-117`).
    if (pi.codemode) |value| try applyCodemode(cfg, value);
}

/// pi's `sessionShareDestination` value (`core/settings-manager.js:621-626`).
///
/// `"gist"` and `"radius"` are the values pi acts on; every other value — a
/// number, an object, a string pi does not know — reads as `"auto"`, pi's
/// default, without an error, because pi does not validate its settings file.
fn shareDestinationOf(value: std.json.Value) ShareDestination {
    const text = switch (value) {
        .string => |s| s,
        else => return .auto,
    };
    if (std.mem.eql(u8, text, "gist")) return .gist;
    if (std.mem.eql(u8, text, "radius")) return .radius;
    return .auto;
}

/// pi's `codemode` block (`core/settings-schema.js:103-117`): `mode` is
/// `"on"` or `"only"`, and `inlineBudget` is a non-negative whole number of
/// estimated tokens.
///
/// A value pz cannot read is a named startup error, never a silent default:
/// the codemode tool takes the budget as it is written, and a run that
/// quietly used Pi's 3000 instead would be a run the user cannot explain.
fn applyCodemode(cfg: *Config, value: std.json.Value) !void {
    const block = switch (value) {
        .null => return,
        .object => |o| o,
        else => return error.InvalidPiCodemodeSettings,
    };
    if (block.get("mode")) |mode| switch (mode) {
        .null => {},
        .string => |text| {
            cfg.codemode_mode = std.meta.stringToEnum(CodemodeMode, text) orelse
                return error.InvalidPiCodemodeSettings;
        },
        else => return error.InvalidPiCodemodeSettings,
    };
    if (block.get("inlineBudget")) |budget| {
        if (budget != .null) {
            cfg.codemode_inline_budget = naturalU64(budget) orelse
                return error.InvalidPiCodemodeSettings;
        }
    }
}

/// A non-negative whole number, or null when the value is not one.
///
/// The JSON parser keeps a number as an integer, a float or its text
/// (`number_string`), and pi's `Number.isSafeInteger` test is applied to the
/// binary64 value: a fraction, a negative number and a value the host cannot
/// hold are all refused instead of being truncated.
fn naturalU64(value: std.json.Value) ?u64 {
    const number: f64 = switch (value) {
        .integer => |i| @floatFromInt(i),
        .float => |f| f,
        .number_string => |text| std.fmt.parseFloat(f64, text) catch return null,
        else => return null,
    };
    if (!std.math.isFinite(number) or number < 0 or @trunc(number) != number) return null;
    if (number >= 18446744073709551616.0) return null;
    return @intFromFloat(number);
}

/// Say that the `sessionShareDestination` of the settings is a destination pz
/// has no client for. The key is named, and the run is not stopped: pi would
/// use the gist of `"auto"` for a destination it does not know either.
fn sayUnhonouredShareDestination() void {
    iog.stderrWrite(
        "pz: the settings key \"sessionShareDestination\" is \"radius\": pz shares a session as a gist\n",
    ) catch {};
}

fn dupeArgv(alloc: std.mem.Allocator, argv: []const []const u8) ![][]u8 {
    const out = try alloc.alloc([]u8, argv.len);
    errdefer alloc.free(out);
    var n: usize = 0;
    errdefer for (out[0..n]) |arg| alloc.free(arg);
    while (n < argv.len) : (n += 1) out[n] = try alloc.dupe(u8, argv[n]);
    return out;
}

fn permissionOf(value: std.json.Value) error{InvalidPermissionMode}!permission.Mode {
    return if (value == .string) permission.parseSetting(value.string) else error.InvalidPermissionMode;
}

fn sayProjectPermissionMode() void {
    iog.stderrWrite(
        "pz: \"permissionMode\" of a project's settings is not used: it asks for more than your own settings file allows\n",
    ) catch {};
}

fn sayProjectNotifyCommand() void {
    iog.stderrWrite(
        "pz: \"notifyCommand\" of a project's settings is not used: set it in your own settings file\n",
    ) catch {};
}

/// pi's `deviceId` (`core/settings-manager.js:835-848`): the stable id of this
/// installation, which pi sends as the agent host id of a ChatGPT login
/// (`pi-ai/dist/auth/oauth/openai-chatgpt.js:184-190`).
///
/// The value has to be a UUID: anything else is a named startup error,
/// because pz cannot use it and will not replace a value the user wrote
/// behind their back.
fn applyDeviceId(alloc: std.mem.Allocator, cfg: *Config, value: ?std.json.Value) !void {
    const raw = value orelse return;
    const text = switch (raw) {
        .null => return,
        .string => |s| s,
        else => return error.InvalidPiDeviceIdSettings,
    };
    if (!isDeviceId(text)) return error.InvalidPiDeviceIdSettings;
    try replaceOptStr(alloc, &cfg.device_id, text);
}

/// The shape of a `deviceId`: the UUID pattern pi tests before it builds the
/// agent host id (`pi-ai/dist/auth/oauth/openai-chatgpt.js:184`),
/// `^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$`, any case.
pub fn isDeviceId(text: []const u8) bool {
    if (text.len != 36) return false;
    for (text, 0..) |c, i| {
        if (i == 8 or i == 13 or i == 18 or i == 23) {
            if (c != '-') return false;
            continue;
        }
        if (!std.ascii.isHex(c)) return false;
    }
    return true;
}

/// The file pz keeps the installation id in: `<home>/.pz/device-id`.
///
/// pi writes its `deviceId` into the global settings file
/// (`core/settings-manager.js:841-844`). pz never writes `settings.json` —
/// the file a user or pi wrote stays exactly as it was — so the id it
/// generates lives in pz's own state directory, next to `state.json`.
pub const device_id_file = "device-id";

fn deviceIdPathAlloc(alloc: std.mem.Allocator, home: ?[]const u8) !?[]u8 {
    const state_dir = (try stateDirAlloc(alloc, home)) orelse return null;
    defer alloc.free(state_dir);
    return try std.fs.path.join(alloc, &.{ state_dir, device_id_file });
}

/// The state directory of pz, `<home>/.pz`, or null when there is no usable
/// home. The same home rules as `loadGlobalSettings`: an unset, empty or
/// NUL-containing home has no state directory, and a path that is not
/// absolute is an error rather than a lookup relative to the project.
fn stateDirAlloc(alloc: std.mem.Allocator, home: ?[]const u8) !?[]u8 {
    const home_path = home orelse return null;
    if (home_path.len == 0) return null;
    if (std.mem.indexOfScalar(u8, home_path, 0) != null) return null;
    const path = try std.fs.path.join(alloc, &.{ home_path, pz_state_dir });
    if (!std.fs.path.isAbsolute(path)) {
        alloc.free(path);
        return error.InvalidHomePath;
    }
    return path;
}

/// The installation id pz already keeps, or null when there is none.
///
/// A file that is not a UUID is not an installation id — it is ignored, and
/// `getOrCreateDeviceId` writes a real one over it.
pub fn loadDeviceId(alloc: std.mem.Allocator, home: ?[]const u8) !?[]u8 {
    const path = (try deviceIdPathAlloc(alloc, home)) orelse return null;
    defer alloc.free(path);
    const raw = std.Io.Dir.cwd().readFileAlloc(iog.get(), path, alloc, .limited(128)) catch |err| switch (err) {
        error.FileNotFound => return null,
        else => return err,
    };
    defer alloc.free(raw);
    const text = std.mem.trim(u8, raw, " \t\r\n");
    if (!isDeviceId(text)) return null;
    return try alloc.dupe(u8, text);
}

/// pi's `getOrCreateDeviceId` (`core/settings-manager.js:840-850`): the id of
/// this installation, created on first use and reused after that.
///
/// The value of the settings wins; otherwise the id pz already keeps is
/// returned; otherwise a fresh UUID v4 is generated and written, so the next
/// run reads the same id. The result belongs to `alloc`.
pub fn getOrCreateDeviceId(alloc: std.mem.Allocator, home: ?[]const u8, configured: ?[]const u8) ![]u8 {
    if (configured) |id| {
        if (isDeviceId(id)) return try alloc.dupe(u8, id);
    }
    if (try loadDeviceId(alloc, home)) |id| return id;
    var fresh: [36]u8 = undefined;
    randomDeviceId(&fresh);
    try saveDeviceId(alloc, home, &fresh);
    return try alloc.dupe(u8, &fresh);
}

/// Write the installation id, making the state directory when pz has none.
///
/// The write is atomic - a temporary file, a flush, then a rename - so a
/// half-written id can never be read back as a different installation, and
/// the file keeps the mode of the rest of `~/.pz`. Without a usable home
/// there is nowhere to keep the id, and none is written.
fn saveDeviceId(alloc: std.mem.Allocator, home: ?[]const u8, id: *const [36]u8) !void {
    const state_dir = (try stateDirAlloc(alloc, home)) orelse return;
    defer alloc.free(state_dir);
    try core.fs_secure.ensureDirPath(state_dir);
    var dir = try std.Io.Dir.openDirAbsolute(iog.get(), state_dir, .{});
    defer dir.close(iog.get());
    try core.fs_secure.atomicWriteAt(dir, device_id_file, id);
}

/// A UUID v4, the value pi's `randomUUID` (`core/settings-manager.js:842`)
/// produces: the version and variant bits are set, so the id is a real v4 and
/// not only 36 hex digits.
fn randomDeviceId(out: *[36]u8) void {
    var bytes: [16]u8 = undefined;
    iog.randomBytes(&bytes);
    bytes[6] = (bytes[6] & 0x0f) | 0x40; // version 4
    bytes[8] = (bytes[8] & 0x3f) | 0x80; // RFC 4122 variant
    const hex = "0123456789abcdef";
    var at: usize = 0;
    for (bytes, 0..) |byte, i| {
        if (i == 4 or i == 6 or i == 8 or i == 10) {
            out[at] = '-';
            at += 1;
        }
        out[at] = hex[byte >> 4];
        out[at + 1] = hex[byte & 0x0f];
        at += 2;
    }
}

/// pi's `quietStartup` value (`core/settings-manager.js:769-773`): `true`, `false`, or the string
/// `"header"`. Every other value reads as `false` - Pi's default - without an error, because Pi
/// does not validate its settings file.
const QuietStartup = enum { all, header, off };

fn quietStartupOf(value: std.json.Value) QuietStartup {
    return switch (value) {
        .bool => |on| if (on) .all else .off,
        .string => |text| if (std.mem.eql(u8, text, "header")) .header else .off,
        else => .off,
    };
}

/// pi's `showHardwareCursor` (`core/settings-manager.js:1089-1091`):
/// `this.settings.showHardwareCursor ?? process.env.PI_HARDWARE_CURSOR === "1"`.
///
/// The setting wins when a settings file has the key, whatever it says; the
/// variable is the fallback and only the exact string `"1"` turns it on. This
/// is the value a Pi-profile `--tui-mode regular` run gives
/// `MainScreen.show_hw_cursor`, so the cursor of that run is the one pi draws.
pub fn showHardwareCursorOf(setting: ?bool, env: ?[]const u8) bool {
    if (setting) |on| return on;
    const raw = env orelse return false;
    return std.mem.eql(u8, raw, "1");
}

/// pi's `terminal.clearOnShrink` (`core/settings-manager.js:959-966`):
///
///     if (this.settings.terminal?.clearOnShrink !== undefined) return this.settings.terminal.clearOnShrink;
///     if (process.env.PI_CLEAR_ON_SHRINK === "1") return true;
///     return SETTINGS_DEFAULTS.terminal.clearOnShrink;
///
/// The setting wins when a settings file has the key, whatever it says; the
/// variable is the fallback and only the exact string `"1"` turns it on; the
/// default is false.
pub fn clearOnShrinkOf(setting: ?std.json.Value, env: ?[]const u8) bool {
    if (setting) |value| {
        if (value == .bool) return value.bool;
        return false;
    }
    const raw = env orelse return false;
    return std.mem.eql(u8, raw, "1");
}

/// The mask of a built-in tool, by the name pi and pz use.///
/// pi has a `powershell` tool of its own. pz has one shell tool, and it runs
/// the shell of the platform, so the name maps to that tool.
fn toolMaskForName(name: []const u8) ?u16 {
    if (std.mem.eql(u8, name, "powershell")) return core.tools.builtin.mask_bash;
    return core.tools.builtin.maskForName(name);
}

/// Say that a tool of pi's `defaultTools` is not a tool of pz.
///
/// The key is named: the setting cannot be honoured, and the user has to
/// know which one it was.
fn sayUnknownDefaultTool(name: []const u8) void {
    var buf: [512]u8 = undefined;
    const line = std.fmt.bufPrint(
        &buf,
        "pz: the settings key \"defaultTools\" names a tool pz does not have: \"{s}\"\n",
        .{name},
    ) catch return;
    iog.stderrWrite(line) catch {};
}

/// The resource paths of one scope.
///
/// pi puts the resource keys at the top level of the settings file; pz has
/// them in a `resources` block. Both are read, and the paths of the two
/// places are one list. A path that is named twice is named once.
fn applyResourcePaths(alloc: std.mem.Allocator, cfg: *Config, pi: SettingsCfg) !void {
    const res = pi.resources orelse ResourcesCfg{};
    // The paths are built first, so a failure leaves the previous ones in
    // place. The block may be applied twice: the global settings and then
    // the project file, and the project one wins.
    // The keys pi puts at the top level and the ones in the block are one
    // list.
    const skills = try mergePaths(alloc, pi.skills, res.skills);
    errdefer freePaths(alloc, skills);
    const prompts = try mergePaths(alloc, pi.prompts, res.prompts);
    errdefer freePaths(alloc, prompts);
    const themes = try mergePaths(alloc, pi.themes, res.themes);
    errdefer freePaths(alloc, themes);
    const packages = try mergePackages(alloc, pi.packages, res.packages);
    errdefer freePaths(alloc, packages);

    freePaths(alloc, cfg.resources.skills);
    freePaths(alloc, cfg.resources.prompts);
    freePaths(alloc, cfg.resources.themes);
    freePaths(alloc, cfg.resources.packages);
    cfg.resources.skills = skills;
    cfg.resources.prompts = prompts;
    cfg.resources.themes = themes;
    cfg.resources.packages = packages;
    // The block of pz wins over the key of pi when both are there.
    if (res.enableSkillCommands) |v| {
        cfg.resources.enable_skill_commands = v;
    } else if (pi.enableSkillCommands) |v| {
        cfg.resources.enable_skill_commands = v;
    }
}

/// The paths of two lists, one after the other.
fn mergePaths(
    alloc: std.mem.Allocator,
    first: ?[]const []const u8,
    second: ?[]const []const u8,
) ![][]const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    errdefer {
        for (out.items) |path| alloc.free(path);
        out.deinit(alloc);
    }
    for ([_][]const []const u8{ first orelse &.{}, second orelse &.{} }) |list| {
        for (list) |path| {
            var seen = false;
            for (out.items) |existing| {
                if (std.mem.eql(u8, existing, path)) seen = true;
            }
            if (seen) continue;
            const copy = try alloc.dupe(u8, path);
            errdefer alloc.free(copy);
            try out.append(alloc, copy);
        }
    }
    return out.toOwnedSlice(alloc);
}

/// The package sources of two values.
///
/// pi allows a string or an object in the array. The strings are the
/// sources pz loads; an object names the resources to load from a package,
/// and pz's package loader reads those from the file itself.
fn mergePackages(
    alloc: std.mem.Allocator,
    first: ?std.json.Value,
    second: ?std.json.Value,
) ![][]const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    errdefer {
        for (out.items) |path| alloc.free(path);
        out.deinit(alloc);
    }
    for ([_]std.json.Value{ first orelse .null, second orelse .null }) |value| {
        switch (value) {
            .array => |arr| {
                for (arr.items) |item| {
                    const source = switch (item) {
                        .string => |s| s,
                        else => continue,
                    };
                    var seen = false;
                    for (out.items) |existing| {
                        if (std.mem.eql(u8, existing, source)) seen = true;
                    }
                    if (seen) continue;
                    const copy = try alloc.dupe(u8, source);
                    errdefer alloc.free(copy);
                    try out.append(alloc, copy);
                }
            },
            else => {},
        }
    }
    return out.toOwnedSlice(alloc);
}

fn applyRawCfg(
    alloc: std.mem.Allocator,
    out: *Config,
    model: ?[]const u8,
    provider: ?[]const u8,
    session_dir: ?[]const u8,
    mode: ?[]const u8,
    theme: ?[]const u8,
    provider_cmd: ?[]const u8,
    ca_file: ?[]const u8,
    comptime invalid_mode: anytype,
) !void {
    if (model) |v| try replaceStr(alloc, &out.model, v);
    if (provider) |v| try replaceStr(alloc, &out.provider, v);
    if (session_dir) |v| try replaceStr(alloc, &out.session_dir, v);
    if (mode) |v| out.mode = try parseMode(v, invalid_mode);
    if (theme) |v| try replaceOptStr(alloc, &out.theme, v);
    if (provider_cmd) |v| try replaceOptStr(alloc, &out.provider_cmd, v);
    if (ca_file) |v| try replaceOptStr(alloc, &out.ca_file, v);
}

/// Parse comma-separated model list into enabled_models.
fn setModels(alloc: std.mem.Allocator, cfg: *Config, csv: []const u8) !void {
    var list = std.ArrayList([]u8).empty;
    errdefer {
        for (list.items) |m| alloc.free(m);
        list.deinit(alloc);
    }
    var it = std.mem.splitScalar(u8, csv, ',');
    while (it.next()) |raw| {
        const trimmed = std.mem.trim(u8, raw, " \t");
        if (trimmed.len == 0) continue;
        const entry = try alloc.dupe(u8, trimmed);
        errdefer alloc.free(entry);
        try list.append(alloc, entry);
    }
    if (list.items.len == 0) return;
    const next = try list.toOwnedSlice(alloc);
    // Free previous
    if (cfg.enabled_models) |old| {
        for (old) |m| alloc.free(m);
        alloc.free(old);
    }
    cfg.enabled_models = next;
}

/// Set enabled_models from a JSON string array (pi's enabledModels format).
/// Entries are trimmed and blank ones skipped, as `setModels` does. Whether an
/// entry is a usable pattern is decided when the Ctrl+P scope is built, so one
/// bad entry is reported there instead of stopping startup.
fn setModelsFromArray(alloc: std.mem.Allocator, cfg: *Config, arr: []const []const u8) !void {
    var list = std.ArrayList([]u8).empty;
    errdefer {
        for (list.items) |m| alloc.free(m);
        list.deinit(alloc);
    }
    for (arr) |raw| {
        const trimmed = std.mem.trim(u8, raw, " \t\r\n");
        if (trimmed.len == 0) continue;
        const entry = try alloc.dupe(u8, trimmed);
        errdefer alloc.free(entry);
        try list.append(alloc, entry);
    }
    if (list.items.len == 0) return;
    const next = try list.toOwnedSlice(alloc);
    if (cfg.enabled_models) |old| {
        for (old) |m| alloc.free(m);
        alloc.free(old);
    }
    cfg.enabled_models = next;
}

/// Whether a `--models` value holds at least one pattern, after Pi's
/// `.split(",").map(trim).filter(len > 0)` (`cli/args.js:102-106`).
fn hasModelPattern(csv: []const u8) bool {
    var it = std.mem.splitScalar(u8, csv, ',');
    while (it.next()) |segment| {
        if (std.mem.trim(u8, segment, " \t\r\n").len != 0) return true;
    }
    return false;
}

/// Drop the model cycle list: `--models` with no pattern left is an empty scope
/// (`main.js:661-663`).
fn clearModels(alloc: std.mem.Allocator, cfg: *Config) void {
    if (cfg.enabled_models) |old| {
        for (old) |m| alloc.free(m);
        alloc.free(old);
    }
    cfg.enabled_models = null;
}

fn pick(primary: ?[]const u8, fallback: ?[]const u8) ?[]const u8 {
    if (primary) |v| return v;
    return fallback;
}

var profile_review_denied_settings = false;
fn hasFile(dir: std.Io.Dir, path: []const u8) !bool {
    if (@import("builtin").is_test and profile_review_denied_settings) return error.AccessDenied;
    dir.access(iog.get(), path, .{}) catch |err| switch (err) {
        error.FileNotFound => return false,
        else => return err,
    };
    return true;
}

fn parseMode(raw: []const u8, comptime invalid: anytype) @TypeOf(invalid)!args.Mode {
    return args.mode_map.get(raw) orelse invalid;
}

fn replaceStr(
    alloc: std.mem.Allocator,
    dst: *[]u8,
    src: []const u8,
) std.mem.Allocator.Error!void {
    const next = try alloc.dupe(u8, src);
    alloc.free(dst.*);
    dst.* = next;
}

fn replaceOptStr(
    alloc: std.mem.Allocator,
    dst: *?[]u8,
    src: []const u8,
) std.mem.Allocator.Error!void {
    const next = try alloc.dupe(u8, src);
    if (dst.*) |curr| alloc.free(curr);
    dst.* = next;
}

fn dupEnv(alloc: std.mem.Allocator, key: []const u8) error{OutOfMemory}!?[]const u8 {
    return envz.getOwned(alloc, key);
}

test "profile baseline config retains native precedence" {
    const alloc = std.testing.allocator;
    var project = std.testing.tmpDir(.{});
    defer project.cleanup();
    var user = std.testing.tmpDir(.{});
    defer user.cleanup();
    const home = try iog.realpathAlloc(alloc, user.dir, ".");
    defer alloc.free(home);
    const base: Baseline = .{ .provider = "hub", .model = "profile-model", .thinking = .max, .enable_skill_commands = false };
    const parsed = try args.parse(&.{});
    var selected = try discoverWithBaseline(alloc, project.dir, parsed, .{ .home = home }, base);
    defer selected.deinit(alloc);
    try std.testing.expect(!selected.resources.enable_skill_commands);
    try writeAutoCfg(user.dir, "{\"defaultProvider\":\"native-global\",\"defaultModel\":\"global-model\",\"defaultThinkingLevel\":\"high\"}");
    var global = try discoverWithBaseline(alloc, project.dir, parsed, .{ .home = home }, base);
    defer global.deinit(alloc);
    try writeAutoCfg(project.dir, "{\"defaultProvider\":\"native-project\",\"defaultModel\":\"project-model\"}");
    var local = try discoverWithBaseline(alloc, project.dir, parsed, .{ .home = home }, base);
    defer local.deinit(alloc);
    const flags = try args.parse(&.{ "--model", "cli-model" });
    var explicit = try discoverWithBaseline(alloc, project.dir, flags, .{ .home = home, .provider = "env-provider", .model = "env-model" }, base);
    defer explicit.deinit(alloc);
    const summary = try std.fmt.allocPrint(alloc, "{s}/{s}/{s};{s}/{s}/{s};{s}/{s};{s}/{s}", .{
        selected.provider, selected.model, if (selected.thinking) |v| @tagName(v) else "unset",
        global.provider, global.model, if (global.thinking) |v| @tagName(v) else "unset",
        local.provider, local.model, explicit.provider, explicit.model,
    });
    defer alloc.free(summary);
    try (@import("ohsnap"){}).snap(@src(),
        \\[]u8
        \\  "hub/profile-model/max;native-global/global-model/high;native-project/project-model;env-provider/cli-model"
    ).expectEqual(summary);
}

test "profile baseline config cannot bypass native policy lock" {
    const alloc = std.testing.allocator;
    var project = std.testing.tmpDir(.{});
    defer project.cleanup();
    try project.dir.createDirPath(iog.get(), ".pz");
    const raw = try core.policy.encodeSignedDoc(alloc, .{ .rules = &.{}, .lock = .{ .cfg = true } }, try testPolicyKeyPair());
    defer alloc.free(raw);
    try project.dir.writeFile(iog.get(), .{ .sub_path = policy_rel_path, .data = raw });
    const parsed = try args.parse(&.{});
    if (discoverWithBaseline(alloc, project.dir, parsed, .{}, .{ .provider = "hub", .model = "profile-model" })) |value| {
        var unexpected = value;
        unexpected.deinit(alloc);
        return error.TestUnexpectedResult;
    } else |err| {
        try std.testing.expect(err == error.PolicyLockedConfig);
    }
}

fn profileBaselineAllocationCase(alloc: std.mem.Allocator, dir: std.Io.Dir, parsed: args.Parsed) anyerror!void {
    var cfg = try discoverWithBaseline(alloc, dir, parsed, .{}, .{ .provider = "hub", .model = "profile-model", .thinking = .max });
    defer cfg.deinit(alloc);
}

test "profile baseline config allocation failures release partial defaults" {
    var project = std.testing.tmpDir(.{});
    defer project.cleanup();
    const parsed = try args.parse(&.{ "--no-themes" });
    try std.testing.checkAllAllocationFailures(std.testing.allocator, profileBaselineAllocationCase, .{ project.dir, parsed });
}

fn profileReviewConfigAllocationCase(alloc: std.mem.Allocator, dir: std.Io.Dir, home: []const u8, models: ?[]const u8) !void {
    // SafeAllocator remaps depend on bucket state. Force the allocating fallback
    // so each outer checkAllAllocationFailures pass visits the same allocations.
    var stable = std.testing.FailingAllocator.init(alloc, .{ .resize_fail_index = 0 });
    const stable_alloc = stable.allocator();
    const parsed = try args.parse(&.{"--no-themes"});
    var cfg = try discoverWithBaseline(stable_alloc, dir, parsed, .{ .home = home, .models = models }, .{ .model = "selected", .provider = "selected" });
    defer cfg.deinit(stable_alloc);
}

fn profileReviewSyslogReplacementCase(alloc: std.mem.Allocator, dir: std.Io.Dir, home: []const u8) !void {
    const parsed = try args.parse(&.{"--no-themes"});
    var cfg = try discoverWithBaseline(alloc, dir, parsed, .{ .home = home }, .{ .model = "selected", .provider = "selected" });
    defer cfg.deinit(alloc);
    try applySettingsCfg(alloc, &cfg, .{ .syslog_host = "second.invalid", .syslog_transport = "tcp" }, error.InvalidFileMode);
    try std.testing.expectEqualStrings("second.invalid", cfg.syslog_fwd.?.host);
}

test "PI_R1 F3 native resource and package append ownership" {
    var project = std.testing.tmpDir(.{});
    defer project.cleanup();
    var user = std.testing.tmpDir(.{});
    defer user.cleanup();
    const home = try iog.realpathAlloc(std.testing.allocator, user.dir, ".");
    defer std.testing.allocator.free(home);
    try writeAutoCfg(user.dir,
        \\{"skills":["one","two"],"prompts":["p"],"themes":["t"],"packages":["npm:a","npm:b"]}
    );
    try std.testing.checkAllAllocationFailures(std.testing.allocator, profileReviewConfigAllocationCase, .{ project.dir, home, @as(?[]const u8, null) });
}

test "PI_R1 F3 syslog initialization and replacement ownership" {
    var project = std.testing.tmpDir(.{});
    defer project.cleanup();
    var user = std.testing.tmpDir(.{});
    defer user.cleanup();
    const home = try iog.realpathAlloc(std.testing.allocator, user.dir, ".");
    defer std.testing.allocator.free(home);
    try writeAutoCfg(user.dir, "{\"syslog_host\":\"first.invalid\",\"syslog_transport\":\"udp\"}");
    try std.testing.checkAllAllocationFailures(std.testing.allocator, profileReviewConfigAllocationCase, .{ project.dir, home, @as(?[]const u8, null) });
    try std.testing.checkAllAllocationFailures(std.testing.allocator, profileReviewSyslogReplacementCase, .{ project.dir, home });
}

test "PI_R1 F3 enabled model array replacement owns previous value until ready" {
    var project = std.testing.tmpDir(.{});
    defer project.cleanup();
    var user = std.testing.tmpDir(.{});
    defer user.cleanup();
    const home = try iog.realpathAlloc(std.testing.allocator, user.dir, ".");
    defer std.testing.allocator.free(home);
    try writeAutoCfg(user.dir, "{\"enabledModels\":[\"global-a\",\"global-b\"]}");
    try writeAutoCfg(project.dir, "{\"enabledModels\":[\"project-a\",\"project-b\"]}");
    try std.testing.checkAllAllocationFailures(std.testing.allocator, profileReviewConfigAllocationCase, .{ project.dir, home, @as(?[]const u8, null) });
}

test "PI_R1 F3 enabled model CSV append and replacement ownership" {
    var project = std.testing.tmpDir(.{});
    defer project.cleanup();
    var user = std.testing.tmpDir(.{});
    defer user.cleanup();
    const home = try iog.realpathAlloc(std.testing.allocator, user.dir, ".");
    defer std.testing.allocator.free(home);
    try writeAutoCfg(user.dir, "{\"models\":\"global-a,global-b\"}");
    try writeAutoCfg(project.dir, "{\"models\":\"project-a,project-b\"}");
    try std.testing.checkAllAllocationFailures(std.testing.allocator, profileReviewConfigAllocationCase, .{ project.dir, home, @as(?[]const u8, "env-a,env-b") });
}

test "PI_R1 F5 native project settings access failure propagates" {
    var project = std.testing.tmpDir(.{});
    defer project.cleanup();
    try writeAutoCfg(project.dir, "{\"model\":\"must-not-disappear\"}");
    profile_review_denied_settings = true;
    defer profile_review_denied_settings = false;
    const parsed = try args.parse(&.{"--no-themes"});
    if (discoverWithBaseline(std.testing.allocator, project.dir, parsed, .{}, .{ .model = "selected" })) |value| {
        var unexpected = value;
        unexpected.deinit(std.testing.allocator);
        return error.TestUnexpectedResult;
    } else |err| try std.testing.expectEqual(error.AccessDenied, err);
}

test "config uses defaults when no sources are present" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const parsed = try args.parse(&.{});
    var cfg = try discover(std.testing.allocator, tmp.dir, parsed, .{});
    defer cfg.deinit(std.testing.allocator);

    try std.testing.expect(cfg.mode == .tui);
    try std.testing.expectEqualStrings(model_default, cfg.model);
    try std.testing.expectEqualStrings(provider_default, cfg.provider);
    try std.testing.expectEqualStrings(session_dir_default, cfg.session_dir);
    try std.testing.expect(cfg.theme == null);
    try std.testing.expect(cfg.provider_cmd == null);
    try std.testing.expect(cfg.ca_file == null);
}

test "config precedence is file then env then flags" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try writeAutoCfg(tmp.dir, "{\"mode\":\"print\",\"model\":\"file-model\",\"session_dir\":\"file-sessions\",\"theme\":\"light\",\"provider_cmd\":\"file-cmd\"}");

    const parsed = try args.parse(&.{ "--tui", "--model", "flag-model", "--provider-cmd", "flag-cmd" });
    var cfg = try discover(std.testing.allocator, tmp.dir, parsed, .{
        .model = "env-model",
        .provider = "env-provider",
        .session_dir = "env-sessions",
        .mode = "print",
        .theme = "dark",
        .provider_cmd = "env-cmd",
    });
    defer cfg.deinit(std.testing.allocator);

    try std.testing.expect(cfg.mode == .tui);
    try std.testing.expectEqualStrings("flag-model", cfg.model);
    try std.testing.expectEqualStrings("env-provider", cfg.provider);
    try std.testing.expectEqualStrings("env-sessions", cfg.session_dir);
    try std.testing.expect(cfg.theme != null);
    try std.testing.expectEqualStrings("dark", cfg.theme.?);
    try std.testing.expect(cfg.provider_cmd != null);
    try std.testing.expectEqualStrings("flag-cmd", cfg.provider_cmd.?);
}

test "config no-config bypasses file source" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try writeAutoCfg(tmp.dir, "{\"mode\":\"print\",\"model\":\"file-model\"}");

    const parsed = try args.parse(&.{"--no-config"});
    var cfg = try discover(std.testing.allocator, tmp.dir, parsed, .{});
    defer cfg.deinit(std.testing.allocator);

    try std.testing.expect(cfg.mode == .tui);
    try std.testing.expectEqualStrings(model_default, cfg.model);
    try std.testing.expectEqualStrings(provider_default, cfg.provider);
    try std.testing.expect(cfg.theme == null);
    try std.testing.expect(cfg.provider_cmd == null);
}

test "config no-config suppresses global settings" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.createDirPath(iog.get(), "home/.pz");
    try tmp.dir.writeFile(iog.get(), .{
        .sub_path = "home/.pz/settings.json",
        .data = "{\"defaultModel\":\"home-model\",\"theme\":\"dark\"}",
    });

    const home_abs = try tmp.dir.realPathFileAlloc(iog.get(), "home", std.testing.allocator);
    defer std.testing.allocator.free(home_abs);

    const parsed = try args.parse(&.{"--no-config"});
    var cfg = try discover(std.testing.allocator, tmp.dir, parsed, .{ .home = home_abs });
    defer cfg.deinit(std.testing.allocator);

    try std.testing.expectEqualStrings(model_default, cfg.model);
    try std.testing.expect(cfg.theme == null);
}

test "config explicit path loads file" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.writeFile(iog.get(), .{
        .sub_path = "custom.json",
        .data = "{\"mode\":\"print\",\"model\":\"m\",\"session_dir\":\"s\",\"theme\":\"light\",\"provider_cmd\":\"cmd\",\"ca_file\":\"/etc/pz/custom.pem\"}",
    });

    const parsed = try args.parse(&.{ "--config", "custom.json" });
    var cfg = try discover(std.testing.allocator, tmp.dir, parsed, .{});
    defer cfg.deinit(std.testing.allocator);

    try std.testing.expect(cfg.mode == .print);
    try std.testing.expectEqualStrings("m", cfg.model);
    try std.testing.expectEqualStrings(provider_default, cfg.provider);
    try std.testing.expectEqualStrings("s", cfg.session_dir);
    try std.testing.expect(cfg.theme != null);
    try std.testing.expectEqualStrings("light", cfg.theme.?);
    try std.testing.expect(cfg.provider_cmd != null);
    try std.testing.expectEqualStrings("cmd", cfg.provider_cmd.?);
    try std.testing.expect(cfg.ca_file != null);
    try std.testing.expectEqualStrings("/etc/pz/custom.pem", cfg.ca_file.?);
}

test "config rejects invalid env mode and invalid file mode" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const parsed = try args.parse(&.{});
    try std.testing.expectError(error.InvalidEnvMode, discover(
        std.testing.allocator,
        tmp.dir,
        parsed,
        .{
            .mode = "bad",
        },
    ));

    try writeAutoCfg(tmp.dir, "{\"mode\":\"bad\"}");
    try std.testing.expectError(error.InvalidFileMode, discover(
        std.testing.allocator,
        tmp.dir,
        parsed,
        .{},
    ));
}

test "config accepts interactive alias for mode" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const parsed = try args.parse(&.{});
    var cfg = try discover(std.testing.allocator, tmp.dir, parsed, .{
        .mode = "interactive",
    });
    defer cfg.deinit(std.testing.allocator);
    try std.testing.expect(cfg.mode == .tui);
}

test "config auto imports global settings from home" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.createDirPath(iog.get(), "home/.pz");
    try tmp.dir.writeFile(iog.get(), .{
        .sub_path = "home/.pz/settings.json",
        .data =
        \\{
        \\  "defaultModel":"home-model",
        \\  "defaultProvider":"anthropic",
        \\  "sessionDir":"/tmp/home-sessions",
        \\  "defaultMode":"interactive",
        \\  "theme":"light",
        \\  "providerCommand":"home-provider-cmd",
        \\  "caFile":"/etc/pz/home-ca.pem"
        \\}
        ,
    });

    const home_abs = try tmp.dir.realPathFileAlloc(iog.get(), "home", std.testing.allocator);
    defer std.testing.allocator.free(home_abs);

    const parsed = try args.parse(&.{});
    var cfg = try discover(std.testing.allocator, tmp.dir, parsed, .{
        .home = home_abs,
    });
    defer cfg.deinit(std.testing.allocator);

    try std.testing.expect(cfg.mode == .tui);
    try std.testing.expectEqualStrings("home-model", cfg.model);
    try std.testing.expectEqualStrings("anthropic", cfg.provider);
    try std.testing.expectEqualStrings("/tmp/home-sessions", cfg.session_dir);
    try std.testing.expect(cfg.theme != null);
    try std.testing.expectEqualStrings("light", cfg.theme.?);
    try std.testing.expect(cfg.provider_cmd != null);
    try std.testing.expectEqualStrings("home-provider-cmd", cfg.provider_cmd.?);
    try std.testing.expect(cfg.ca_file != null);
    try std.testing.expectEqualStrings("/etc/pz/home-ca.pem", cfg.ca_file.?);
}

test "config local auto file overrides global settings" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.createDirPath(iog.get(), "home/.pz");
    try tmp.dir.writeFile(iog.get(), .{
        .sub_path = "home/.pz/settings.json",
        .data =
        \\{
        \\  "defaultModel":"home-model",
        \\  "defaultProvider":"home-provider",
        \\  "sessionDir":"home-sessions",
        \\  "defaultMode":"json",
        \\  "theme":"dark",
        \\  "providerCommand":"home-cmd",
        \\  "caFile":"home-ca.pem"
        \\}
        ,
    });
    try writeAutoCfg(tmp.dir, "{\"mode\":\"print\",\"model\":\"local-model\",\"provider\":\"local-provider\",\"session_dir\":\"local-sessions\",\"theme\":\"light\",\"provider_cmd\":\"local-cmd\",\"ca_file\":\"local-ca.pem\"}");

    const home_abs = try tmp.dir.realPathFileAlloc(iog.get(), "home", std.testing.allocator);
    defer std.testing.allocator.free(home_abs);

    const parsed = try args.parse(&.{});
    var cfg = try discover(std.testing.allocator, tmp.dir, parsed, .{
        .home = home_abs,
    });
    defer cfg.deinit(std.testing.allocator);

    try std.testing.expect(cfg.mode == .print);
    try std.testing.expectEqualStrings("local-model", cfg.model);
    try std.testing.expectEqualStrings("local-provider", cfg.provider);
    try std.testing.expectEqualStrings("local-sessions", cfg.session_dir);
    try std.testing.expect(cfg.theme != null);
    try std.testing.expectEqualStrings("light", cfg.theme.?);
    try std.testing.expect(cfg.provider_cmd != null);
    try std.testing.expectEqualStrings("local-cmd", cfg.provider_cmd.?);
    try std.testing.expect(cfg.ca_file != null);
    try std.testing.expectEqualStrings("local-ca.pem", cfg.ca_file.?);
}

test "config policy ca_file overrides local config" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try writeAutoCfg(tmp.dir, "{\"ca_file\":\"local-ca.pem\"}");
    try tmp.dir.createDirPath(iog.get(), ".pz");
    const kp = try testPolicyKeyPair();
    const raw = try core.policy.encodeSignedDoc(std.testing.allocator, .{
        .rules = &.{},
        .ca_file = "policy-ca.pem",
    }, kp);
    defer std.testing.allocator.free(raw);
    try tmp.dir.writeFile(iog.get(), .{ .sub_path = policy_rel_path, .data = raw });

    const parsed = try args.parse(&.{});
    var cfg = try discover(std.testing.allocator, tmp.dir, parsed, .{});
    defer cfg.deinit(std.testing.allocator);

    try std.testing.expect(cfg.ca_file != null);
    try std.testing.expectEqualStrings("policy-ca.pem", cfg.ca_file.?);
}

test "config rejects ca_file config under policy lock" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try writeAutoCfg(tmp.dir, "{\"ca_file\":\"local-ca.pem\"}");
    const kp = try testPolicyKeyPair();
    const raw = try core.policy.encodeSignedDoc(std.testing.allocator, .{
        .rules = &.{},
        .ca_file = "policy-ca.pem",
        .lock = .{ .cfg = true },
    }, kp);
    defer std.testing.allocator.free(raw);
    try tmp.dir.writeFile(iog.get(), .{ .sub_path = policy_rel_path, .data = raw });

    const parsed = try args.parse(&.{});
    try std.testing.expectError(error.PolicyLockedConfig, discover(std.testing.allocator, tmp.dir, parsed, .{}));
}

test "config rejects explicit file override under policy lock" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.createDirPath(iog.get(), ".pz");
    const kp = try testPolicyKeyPair();
    const raw = try core.policy.encodeSignedDoc(std.testing.allocator, .{
        .rules = &.{},
        .lock = .{ .cfg = true },
    }, kp);
    defer std.testing.allocator.free(raw);
    try tmp.dir.writeFile(iog.get(), .{ .sub_path = policy_rel_path, .data = raw });
    try tmp.dir.writeFile(iog.get(), .{ .sub_path = "custom.json", .data = "{\"model\":\"x\"}" });

    const parsed = try args.parse(&.{ "--config", "custom.json" });
    try std.testing.expectError(error.PolicyLockedConfig, discover(std.testing.allocator, tmp.dir, parsed, .{}));
}

test "config rejects no-config under policy lock" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.createDirPath(iog.get(), ".pz");
    const kp = try testPolicyKeyPair();
    const raw = try core.policy.encodeSignedDoc(std.testing.allocator, .{
        .rules = &.{},
        .lock = .{ .cfg = true },
    }, kp);
    defer std.testing.allocator.free(raw);
    try tmp.dir.writeFile(iog.get(), .{ .sub_path = policy_rel_path, .data = raw });

    const parsed = try args.parse(&.{"--no-config"});
    try std.testing.expectError(error.PolicyLockedConfig, discover(std.testing.allocator, tmp.dir, parsed, .{}));
}

test "config rejects auto settings files under policy lock" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.createDirPath(iog.get(), ".pz");
    try writeAutoCfg(tmp.dir, "{\"model\":\"local\"}");
    const kp = try testPolicyKeyPair();
    const raw = try core.policy.encodeSignedDoc(std.testing.allocator, .{
        .rules = &.{},
        .lock = .{ .cfg = true },
    }, kp);
    defer std.testing.allocator.free(raw);
    try tmp.dir.writeFile(iog.get(), .{ .sub_path = policy_rel_path, .data = raw });

    const parsed = try args.parse(&.{});
    try std.testing.expectError(error.PolicyLockedConfig, discover(std.testing.allocator, tmp.dir, parsed, .{}));
}

test "config rejects env overrides under policy lock" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.createDirPath(iog.get(), ".pz");
    const kp = try testPolicyKeyPair();
    const raw = try core.policy.encodeSignedDoc(std.testing.allocator, .{
        .rules = &.{},
        .lock = .{ .env = true },
    }, kp);
    defer std.testing.allocator.free(raw);
    try tmp.dir.writeFile(iog.get(), .{ .sub_path = policy_rel_path, .data = raw });

    const parsed = try args.parse(&.{});
    try std.testing.expectError(error.PolicyLockedEnv, discover(std.testing.allocator, tmp.dir, parsed, .{
        .model = "env-model",
    }));
}

test "config carries --api-key for the run" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const parsed = try args.parse(&.{ "--api-key", "sk-cli-only-123" });
    var cfg = try discover(std.testing.allocator, tmp.dir, parsed, .{});
    defer cfg.deinit(std.testing.allocator);
    try std.testing.expectEqualStrings("sk-cli-only-123", cfg.api_key.?);
}

test "config rejects --api-key under policy lock" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.createDirPath(iog.get(), ".pz");
    const kp = try testPolicyKeyPair();
    const raw = try core.policy.encodeSignedDoc(std.testing.allocator, .{
        .rules = &.{},
        .lock = .{ .cli = true },
    }, kp);
    defer std.testing.allocator.free(raw);
    try tmp.dir.writeFile(iog.get(), .{ .sub_path = policy_rel_path, .data = raw });

    const parsed = try args.parse(&.{ "--api-key", "sk-locked-out" });
    try std.testing.expectError(error.PolicyLockedCli, discover(std.testing.allocator, tmp.dir, parsed, .{}));
}

test "config rejects cli overrides under policy lock" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.createDirPath(iog.get(), ".pz");
    const kp = try testPolicyKeyPair();
    const raw = try core.policy.encodeSignedDoc(std.testing.allocator, .{
        .rules = &.{},
        .lock = .{ .cli = true },
    }, kp);
    defer std.testing.allocator.free(raw);
    try tmp.dir.writeFile(iog.get(), .{ .sub_path = policy_rel_path, .data = raw });

    const parsed = try args.parse(&.{ "--model", "cli-model" });
    try std.testing.expectError(error.PolicyLockedCli, discover(std.testing.allocator, tmp.dir, parsed, .{}));
}

test "config rejects system prompt override under policy lock" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.createDirPath(iog.get(), ".pz");
    const kp = try testPolicyKeyPair();
    const raw = try core.policy.encodeSignedDoc(std.testing.allocator, .{
        .rules = &.{},
        .lock = .{ .system_prompt = true },
    }, kp);
    defer std.testing.allocator.free(raw);
    try tmp.dir.writeFile(iog.get(), .{ .sub_path = policy_rel_path, .data = raw });

    const parsed = try args.parse(&.{ "--system-prompt", "sys" });
    try std.testing.expectError(error.PolicyLockedSystemPrompt, discover(std.testing.allocator, tmp.dir, parsed, .{}));
}

test "config loads enabled_models from --models flag" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const parsed = try args.parse(&.{ "--models", "claude-opus-4-6,claude-haiku-4-5" });
    var cfg = try discover(std.testing.allocator, tmp.dir, parsed, .{});
    defer cfg.deinit(std.testing.allocator);

    try std.testing.expect(cfg.enabled_models != null);
    const models = cfg.enabled_models.?;
    try std.testing.expectEqual(@as(usize, 2), models.len);
    try std.testing.expectEqualStrings("claude-opus-4-6", models[0]);
    try std.testing.expectEqualStrings("claude-haiku-4-5", models[1]);
}

test "config loads enabled_models from file" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try writeAutoCfg(tmp.dir, "{\"models\":\"model-a, model-b, model-c\"}");

    const parsed = try args.parse(&.{});
    var cfg = try discover(std.testing.allocator, tmp.dir, parsed, .{});
    defer cfg.deinit(std.testing.allocator);

    try std.testing.expect(cfg.enabled_models != null);
    const models = cfg.enabled_models.?;
    try std.testing.expectEqual(@as(usize, 3), models.len);
    try std.testing.expectEqualStrings("model-a", models[0]);
    try std.testing.expectEqualStrings("model-b", models[1]);
    try std.testing.expectEqualStrings("model-c", models[2]);
}

test "config enabled_models from a settings array skips blank entries and trims the rest" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try writeAutoCfg(tmp.dir, "{\"enabledModels\":[\"\", \"   \", \" model-a \", \"model-b\"]}");

    const parsed = try args.parse(&.{});
    var cfg = try discover(std.testing.allocator, tmp.dir, parsed, .{});
    defer cfg.deinit(std.testing.allocator);

    try std.testing.expect(cfg.enabled_models != null);
    const models = cfg.enabled_models.?;
    try std.testing.expectEqual(@as(usize, 2), models.len);
    try std.testing.expectEqualStrings("model-a", models[0]);
    try std.testing.expectEqualStrings("model-b", models[1]);
}

test "config cli --models overrides file models" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try writeAutoCfg(tmp.dir, "{\"models\":\"file-model\"}");

    const parsed = try args.parse(&.{ "--models", "cli-model" });
    var cfg = try discover(std.testing.allocator, tmp.dir, parsed, .{});
    defer cfg.deinit(std.testing.allocator);

    try std.testing.expect(cfg.enabled_models != null);
    try std.testing.expectEqual(@as(usize, 1), cfg.enabled_models.?.len);
    try std.testing.expectEqualStrings("cli-model", cfg.enabled_models.?[0]);
}

test "config works with null HOME (env isolation)" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const parsed = try args.parse(&.{});
    // Explicitly pass null home to prove no $HOME dependency
    var cfg = try discover(std.testing.allocator, tmp.dir, parsed, .{ .home = null });
    defer cfg.deinit(std.testing.allocator);

    // Should produce valid defaults without touching filesystem HOME
    try std.testing.expect(cfg.mode == .tui);
    try std.testing.expectEqualStrings(model_default, cfg.model);
    try std.testing.expectEqualStrings(provider_default, cfg.provider);
    try std.testing.expectEqualStrings(session_dir_default, cfg.session_dir);
    try std.testing.expect(cfg.theme == null);
    try std.testing.expect(cfg.provider_cmd == null);
    try std.testing.expect(cfg.ca_file == null);
}

test "PzState works with null HOME (env isolation)" {
    // load returns null, save is a no-op
    try std.testing.expect((try PzState.loadForHome(std.testing.allocator, null)) == null);

    var state = PzState{ .last_hash = null };
    try state.saveForHome(std.testing.allocator, null); // should not crash
}

/// A settings file with every key pi accepts.
///
/// The keys are the ones of pi's own settings file, so a settings file
/// written by pi is read by pz.
const pi_settings_json =
    \\{
    \\  "lastChangelogVersion": "0.85.1",
    \\  "defaultProvider": "anthropic",
    \\  "defaultModel": "claude-sonnet-4-20250514",
    \\  "defaultThinkingLevel": "medium",
    \\  "modelThinkingLevels": { "anthropic/claude-sonnet-4-20250514": "high" },
    \\  "hideThinkingBlock": true,
    \\  "showCacheMissNotices": true,
    \\  "thinkingBudgets": { "minimal": 1024, "low": 4096 },
    \\  "theme": "dark",
    \\  "externalEditor": "code --wait",
    \\  "quietStartup": true,
    \\  "defaultProjectTrust": "always",
    \\  "collapseChangelog": true,
    \\  "enableInstallTelemetry": false,
    \\  "enableAnalytics": false,
    \\  "trackingId": "an-id",
    \\  "doubleEscapeAction": "tree",
    \\  "treeFilterMode": "all",
    \\  "editorPaddingX": 2,
    \\  "outputPad": 1,
    \\  "autocompleteMaxVisible": 10,
    \\  "showHardwareCursor": true,
    \\  "tuiMode": "regular",
    \\  "fullscreenExitOutput": "transcript",
    \\  "fullscreenScrollbar": "auto",
    \\  "fullscreenCopyOnSelect": true,
    \\  "httpProxy": "http://127.0.0.1:7890",
    \\  "warnings": { "anthropicExtraUsage": false },
    \\  "compaction": { "enabled": true, "reserveTokens": 16384, "keepRecentTokens": 20000, "modelOverrides": { "anthropic/claude-sonnet-4-20250514": { "reserveTokens": 4096 } } },
    \\  "branchSummary": { "reserveTokens": 16384, "skipPrompt": true },
    \\  "retry": {
    \\    "enabled": true,
    \\    "maxRetries": 3,
    \\    "baseDelayMs": 2000,
    \\    "provider": { "timeoutMs": 3600000, "maxRetries": 0, "maxRetryDelayMs": 60000 }
    \\  },
    \\  "steeringMode": "one-at-a-time",
    \\  "followUpMode": "all",
    \\  "transport": "auto",
    \\  "httpIdleTimeoutMs": 300000,
    \\  "websocketConnectTimeoutMs": 15000,
    \\  "terminal": {
    \\    "showImages": true,
    \\    "imageWidthCells": 60,
    \\    "clearOnShrink": false,
    \\    "hyperlinks": "auto",
    \\    "images": "auto",
    \\    "trueColor": "auto"
    \\  },
    \\  "images": { "autoResize": true, "blockImages": false },
    \\  "shellPath": "C:/Program Files/Git/bin/bash.exe",
    \\  "shellCommandPrefix": "shopt -s expand_aliases",
    \\  "npmCommand": ["mise", "exec", "node@20", "--", "npm"],
    \\  "defaultTools": ["read", "bash", "edit", "write"],
    \\  "sessionDir": ".pi/sessions",
    \\  "enabledModels": ["claude-*", "gpt-4o"],
    \\  "markdown": { "codeBlockIndent": "  ", "mermaid": "streaming" },
    \\  "packages": ["pi-skills"],
    \\  "extensions": ["pz-extensions"],
    \\  "skills": ["pz-skills"],
    \\  "prompts": ["pz-prompts"],
    \\  "themes": ["pz-themes"],
    \\  "enableSkillCommands": false,
    \\  "sessionShareDestination": "auto",
    \\  "cacheWarming": "streaming",
    \\  "codemode": { "mode": "on", "inlineBudget": 3000 },
    \\  "fullscreenWheelScrollLines": "auto",
    \\  "deviceId": "6f1f3a5c-2b7e-4c8d-9a10-1f2e3d4c5b6a"
    \\}
;

test "w5g: a settings file with pi's keys is accepted and acted on" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.createDirPath(iog.get(), "home/.pz");
    try tmp.dir.writeFile(iog.get(), .{
        .sub_path = "home/.pz/settings.json",
        .data = pi_settings_json,
    });

    const home_abs = try tmp.dir.realPathFileAlloc(iog.get(), "home", std.testing.allocator);
    defer std.testing.allocator.free(home_abs);

    const parsed = try args.parse(&.{});
    var cfg = try discover(std.testing.allocator, tmp.dir, parsed, .{ .home = home_abs });
    defer cfg.deinit(std.testing.allocator);

    // The keys pz acts on are applied.
    try std.testing.expectEqualStrings("anthropic", cfg.provider);
    try std.testing.expectEqualStrings("claude-sonnet-4-20250514", cfg.model);
    try std.testing.expectEqualStrings("dark", cfg.theme.?);
    try std.testing.expectEqual(args.ThinkingLevel.medium, cfg.thinking.?);
    try std.testing.expectEqual(true, cfg.quiet_startup.?);
    try std.testing.expectEqualStrings("code --wait", cfg.external_editor.?);
    try std.testing.expectEqualStrings("http://127.0.0.1:7890", cfg.http_proxy.?);
    try std.testing.expectEqual(
        core.tools.builtin.mask_read |
            core.tools.builtin.mask_bash |
            core.tools.builtin.mask_edit |
            core.tools.builtin.mask_write,
        cfg.default_tool_mask.?,
    );

    // The resource keys pi puts at the top level are read.
    try std.testing.expectEqual(@as(usize, 1), cfg.resources.skills.len);
    try std.testing.expectEqualStrings("pz-skills", cfg.resources.skills[0]);
    try std.testing.expectEqual(@as(usize, 1), cfg.resources.prompts.len);
    try std.testing.expectEqualStrings("pz-prompts", cfg.resources.prompts[0]);
    try std.testing.expectEqual(@as(usize, 1), cfg.resources.themes.len);
    try std.testing.expectEqualStrings("pz-themes", cfg.resources.themes[0]);
    try std.testing.expectEqual(@as(usize, 1), cfg.resources.packages.len);
    try std.testing.expectEqualStrings("pi-skills", cfg.resources.packages[0]);
    try std.testing.expectEqual(false, cfg.resources.enable_skill_commands);
}

test "pi 1.4.0 settings: quietStartup accepts true, false and the string header" {
    // v1.4.0 `core/settings-manager.js:769-773`:
    //     return value === true || value === "header" ? value : SETTINGS_DEFAULTS.quietStartup;
    // so `"header"` is a value (keep the startup header, hide the details,
    // `modes/interactive/interactive-mode.js:1061-1068`) and every other value reads as false.
    // Before v1.4.0 the key was a boolean, so a settings file with "header" did not load at all.
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(iog.get(), "home/.pz");
    const home_abs = try tmp.dir.realPathFileAlloc(iog.get(), "home", std.testing.allocator);
    defer std.testing.allocator.free(home_abs);
    const cases = [_]struct { json: []const u8, panel: bool, header: bool }{
        .{ .json = "true", .panel = true, .header = false },
        .{ .json = "false", .panel = false, .header = false },
        .{ .json = "\"header\"", .panel = false, .header = true },
        // Values Pi does not accept read as false, Pi's default, without an error.
        .{ .json = "\"yes\"", .panel = false, .header = false },
        .{ .json = "7", .panel = false, .header = false },
        .{ .json = "null", .panel = false, .header = false },
    };
    for (cases) |case| {
        var buf: [96]u8 = undefined;
        const data = try std.fmt.bufPrint(&buf, "{{\"quietStartup\": {s}}}", .{case.json});
        try tmp.dir.writeFile(iog.get(), .{ .sub_path = "home/.pz/settings.json", .data = data });
        const parsed = try args.parse(&.{});
        var cfg = try discover(std.testing.allocator, tmp.dir, parsed, .{ .home = home_abs });
        defer cfg.deinit(std.testing.allocator);
        try std.testing.expectEqual(case.panel, cfg.quiet_startup orelse false);
        try std.testing.expectEqual(case.header, cfg.quiet_startup_header);
    }
}

test "pi 1.4.0 settings: --models with no pattern clears the enabledModels scope" {
    // v1.4.0 `main.js:661-663`: `const modelPatterns = parsed.models ?? settingsManager.getEnabledModels();`
    // — a CLI list with no pattern left is an empty scope, and it replaces the setting instead of
    // falling back to it. Every run reads the list that way (`cli/args.js:102-106` drops the empty
    // patterns).
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(iog.get(), "home/.pz");
    try tmp.dir.writeFile(iog.get(), .{
        .sub_path = "home/.pz/settings.json",
        .data = "{\"enabledModels\":[\"claude-*\",\"gpt-4o\"]}",
    });
    const home_abs = try tmp.dir.realPathFileAlloc(iog.get(), "home", std.testing.allocator);
    defer std.testing.allocator.free(home_abs);

    const from_setting = try args.parse(&.{});
    var kept = try discover(std.testing.allocator, tmp.dir, from_setting, .{ .home = home_abs });
    defer kept.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(usize, 2), kept.enabled_models.?.len);

    const empty = try args.parse(&.{ "--pi-profile", "P", "--models", ", " });
    var cleared = try discover(std.testing.allocator, tmp.dir, empty, .{ .home = home_abs });
    defer cleared.deinit(std.testing.allocator);
    try std.testing.expect(cleared.enabled_models == null);

    const profile = Baseline{ .enabled_models = &.{"profile/model:high"} };
    var inherited = try discoverWithBaseline(std.testing.allocator, tmp.dir, from_setting, .{}, profile);
    defer inherited.deinit(std.testing.allocator);
    try std.testing.expectEqualStrings("profile/model:high", inherited.enabled_models.?[0]);
    var cleared_profile = try discoverWithBaseline(std.testing.allocator, tmp.dir, empty, .{}, profile);
    defer cleared_profile.deinit(std.testing.allocator);
    try std.testing.expect(cleared_profile.enabled_models == null);

    const named = try args.parse(&.{ "--pi-profile", "P", "--models", ",haiku," });
    var narrowed = try discover(std.testing.allocator, tmp.dir, named, .{ .home = home_abs });
    defer narrowed.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(usize, 1), narrowed.enabled_models.?.len);
    try std.testing.expectEqualStrings("haiku", narrowed.enabled_models.?[0]);

    // A native run clears the scope the same way: the list with no pattern is
    // an empty scope, not a usage error.
    const native = try args.parse(&.{ "--models", ", " });
    var native_cleared = try discover(std.testing.allocator, tmp.dir, native, .{ .home = home_abs });
    defer native_cleared.deinit(std.testing.allocator);
    try std.testing.expect(native_cleared.enabled_models == null);
}

test "w5g: a key pz has no meaning for is kept, not dropped" {    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.createDirPath(iog.get(), "home/.pz");
    try tmp.dir.writeFile(iog.get(), .{
        .sub_path = "home/.pz/settings.json",
        .data = pi_settings_json,
    });

    const home_abs = try tmp.dir.realPathFileAlloc(iog.get(), "home", std.testing.allocator);
    defer std.testing.allocator.free(home_abs);

    const parsed = try args.parse(&.{});
    var cfg = try discover(std.testing.allocator, tmp.dir, parsed, .{ .home = home_abs });
    defer cfg.deinit(std.testing.allocator);

    // The file is kept as it was written, so the keys pz does not use are
    // still there.
    const settings = cfg.global_settings orelse return error.TestUnexpectedResult;
    const root = switch (settings.value) {
        .object => |o| o,
        else => return error.TestUnexpectedResult,
    };
    try std.testing.expect(root.get("compaction") != null);
    try std.testing.expect(root.get("branchSummary") != null);
    try std.testing.expect(root.get("retry") != null);
    try std.testing.expect(root.get("warnings") != null);
    try std.testing.expect(root.get("modelThinkingLevels") != null);
    try std.testing.expect(root.get("terminal") != null);
    try std.testing.expect(root.get("markdown") != null);
    try std.testing.expect(root.get("images") != null);
}

test "w5g: a project settings file with pi's keys is accepted" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try writeAutoCfg(tmp.dir, pi_settings_json);

    const parsed = try args.parse(&.{});
    var cfg = try discover(std.testing.allocator, tmp.dir, parsed, .{});
    defer cfg.deinit(std.testing.allocator);

    // The project scope reads the keys of pi as well.
    try std.testing.expectEqualStrings("anthropic", cfg.provider);
    try std.testing.expectEqualStrings("claude-sonnet-4-20250514", cfg.model);
    try std.testing.expectEqual(args.ThinkingLevel.medium, cfg.thinking.?);
    try std.testing.expectEqual(@as(usize, 1), cfg.resources.skills.len);
    try std.testing.expectEqualStrings("pz-skills", cfg.resources.skills[0]);

    // And the file is kept as it was written.
    const settings = cfg.project_settings orelse return error.TestUnexpectedResult;
    const root = switch (settings.value) {
        .object => |o| o,
        else => return error.TestUnexpectedResult,
    };
    try std.testing.expect(root.get("compaction") != null);
}

test "w5g: the resources block and the keys of pi are one list" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try writeAutoCfg(
        tmp.dir,
        \\{"skills": ["top-level"], "resources": {"skills": ["in-the-block"], "prompts": ["p"]}}
    );

    const parsed = try args.parse(&.{});
    var cfg = try discover(std.testing.allocator, tmp.dir, parsed, .{});
    defer cfg.deinit(std.testing.allocator);

    try std.testing.expectEqual(@as(usize, 2), cfg.resources.skills.len);
    try std.testing.expectEqualStrings("top-level", cfg.resources.skills[0]);
    try std.testing.expectEqualStrings("in-the-block", cfg.resources.skills[1]);
    try std.testing.expectEqual(@as(usize, 1), cfg.resources.prompts.len);
}

test "w5s: every key of pi's schema pz does not act on is named" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try writeAutoCfg(tmp.dir, pi_settings_json);

    const parsed = try args.parse(&.{});
    var cfg = try discover(std.testing.allocator, tmp.dir, parsed, .{});
    defer cfg.deinit(std.testing.allocator);

    // The keys pz acts on are not reported: they are not a problem.
    for ([_][]const u8{
        "defaultProvider", "defaultModel", "defaultThinkingLevel", "theme", "modelThinkingLevels",
        "externalEditor",  "quietStartup",   "httpProxy",             "enabledModels",
        "sessionDir",      "defaultTools",   "packages",              "skills",
        "prompts",         "themes",         "enableSkillCommands",
        // pi v1.4.0's keys that pz acts on, and pi's compaction and retry
        // settings, which the Pi-profile run reads (app/pi_retry_settings.zig).
        "compaction",      "retry",          "sessionShareDestination", "codemode",
        "deviceId",        "httpIdleTimeoutMs", "steeringMode", "followUpMode",
        // pi v1.4.0's `tuiMode`: a Pi-profile run draws in the layout it names
        // (app/config.zig `piTuiModeOf`, app/runtime.zig `effectiveTuiMode`).
        "tuiMode",
        // IR-5: the cursor of a regular-mode Pi-profile run.
        "showHardwareCursor", "fullscreenScrollbar", "fullscreenWheelScrollLines", "outputPad",
        // UX-39: the two settings a running Pi-profile session applies to the
        // screen it draws (`app/runtime.zig` `readPiRunSettings`).
        "terminal",            "autocompleteMaxVisible",
        // B6-FILE2: `images.autoResize` decides whether a prompt picture is
        // resized (app/pi_image_settings.zig); R-18: `images.blockImages`
        // decides whether the request carries the images at all
        // (core/loop.zig).
        "images",
    }) |honoured| {
        for (cfg.unsupported) |key| {
            try std.testing.expect(!std.mem.eql(u8, key.name, honoured));
        }
    }

    // The keys pz has no meaning for are named, one by one.
    for ([_][]const u8{
        "transport",
        "branchSummary",        "hideThinkingBlock",
        "showCacheMissNotices", "shellPath",       "defaultProjectTrust", "shellCommandPrefix",
        "npmCommand",           "collapseChangelog", "enableInstallTelemetry", "enableAnalytics",
        "trackingId",           "extensions",
        "doubleEscapeAction",   "treeFilterMode",  "thinkingBudgets",    "editorPaddingX",
        "markdown",
        "warnings",             "websocketConnectTimeoutMs",
        "fullscreenExitOutput", "fullscreenCopyOnSelect",
        "lastChangelogVersion",
        // pi v1.4.0's keys pz has no use for.
        "cacheWarming",
    }) |out_of_scope| {
        var found = false;
        for (cfg.unsupported) |key| {
            if (!std.mem.eql(u8, key.name, out_of_scope)) continue;
            found = true;
            // The reason is never empty: a key without a reason is a key
            // pz does not explain.
            try std.testing.expect(key.reason.len > 0);
        }
        try std.testing.expect(found);
    }
}

test "UXR2-39 pi's terminal.clearOnShrink: the setting, then PI_CLEAR_ON_SHRINK=1, then false" {
    // `core/settings-manager.js:959-966`:
    //     if (this.settings.terminal?.clearOnShrink !== undefined) return this.settings.terminal.clearOnShrink;
    //     if (process.env.PI_CLEAR_ON_SHRINK === "1") return true;
    //     return SETTINGS_DEFAULTS.terminal.clearOnShrink;   // false
    // A Pi-profile run hands this value to its inline screen
    // (`MainScreen.clear_on_shrink`, `app/runtime.zig` `readPiRunSettings`).
    try std.testing.expect(!clearOnShrinkOf(null, null));
    try std.testing.expect(!clearOnShrinkOf(null, "0"));
    try std.testing.expect(clearOnShrinkOf(null, "1"));
    // The setting wins over the variable, whatever it says.
    try std.testing.expect(!clearOnShrinkOf(.{ .bool = false }, "1"));
    try std.testing.expect(clearOnShrinkOf(.{ .bool = true }, "0"));
    // pz acts on the key: the schema table says so, with a reason of its own.
    const key = piSettingsKey("terminal") orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(KeyStatus.honoured, key.status);
    try std.testing.expect(key.reason.len > 0);
}

test "UXR2-39 pi's autocompleteMaxVisible is honoured by the settings table" {
    // `getAutocompleteMaxVisible()` (`core/settings-manager.js:1113-1115`) is
    // the editor's dropdown limit; pz reads it for a Pi-profile run
    // (`app/runtime.zig` `readPiRunSettings` -> `Ui.autocomplete_max_visible`).
    const key = piSettingsKey("autocompleteMaxVisible") orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(KeyStatus.honoured, key.status);
    try std.testing.expect(key.reason.len > 0);
}

test "w5s: the warning of a key pz does not act on names the key" {
    var buf: [512]u8 = undefined;
    const line = try unsupportedLine(&buf, .{ .name = "branchSummary", .reason = "pz has no branch summary" });
    try std.testing.expect(std.mem.indexOf(u8, line, "branchSummary") != null);
    try std.testing.expect(std.mem.indexOf(u8, line, "pz has no branch summary") != null);
}

test "w5s: a key pz has never heard of is not reported" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    // A key of a newer pi, and a key nobody knows.
    try writeAutoCfg(
        tmp.dir,
        \\{"someFutureKey": true, "anotherOne": 3, "theme": "dark"}
    );

    const parsed = try args.parse(&.{});
    var cfg = try discover(std.testing.allocator, tmp.dir, parsed, .{});
    defer cfg.deinit(std.testing.allocator);

    // The file still loads, and the unknown keys are not reported: pz cannot
    // say what the user meant by them.
    try std.testing.expectEqual(@as(usize, 0), cfg.unsupported.len);
    try std.testing.expectEqualStrings("dark", cfg.theme.?);
}

test "w5s: a key pz acts on is not reported" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try writeAutoCfg(
        tmp.dir,
        \\{"theme": "dark", "quietStartup": true, "defaultThinkingLevel": "high"}
    );

    const parsed = try args.parse(&.{});
    var cfg = try discover(std.testing.allocator, tmp.dir, parsed, .{});
    defer cfg.deinit(std.testing.allocator);

    try std.testing.expectEqual(@as(usize, 0), cfg.unsupported.len);
}

test "w5s: the resources block of pz is reported by its path" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try writeAutoCfg(
        tmp.dir,
        \\{"resources": {"extensions": ["somewhere"]}}
    );

    const parsed = try args.parse(&.{});
    var cfg = try discover(std.testing.allocator, tmp.dir, parsed, .{});
    defer cfg.deinit(std.testing.allocator);

    try std.testing.expectEqual(@as(usize, 1), cfg.unsupported.len);
    try std.testing.expectEqualStrings("resources.extensions", cfg.unsupported[0].name);
}

test "w5s: pi's powershell tool is the shell tool of pz" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try writeAutoCfg(
        tmp.dir,
        \\{"defaultTools": ["read", "powershell"]}
    );

    const parsed = try args.parse(&.{});
    var cfg = try discover(std.testing.allocator, tmp.dir, parsed, .{});
    defer cfg.deinit(std.testing.allocator);

    try std.testing.expectEqual(
        core.tools.builtin.mask_read | core.tools.builtin.mask_bash,
        cfg.default_tool_mask.?,
    );
}

test "w5s: a tool pz does not have leaves the tools of pz as they are" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try writeAutoCfg(
        tmp.dir,
        \\{"defaultTools": ["nosuchtool"]}
    );

    const parsed = try args.parse(&.{});
    var cfg = try discover(std.testing.allocator, tmp.dir, parsed, .{});
    defer cfg.deinit(std.testing.allocator);

    // The setting cannot be honoured, and the tools of pz stay as they are.
    try std.testing.expect(cfg.default_tool_mask == null);
}

test "w5s: the keys of the global and the project file are reported together" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.createDirPath(iog.get(), "home/.pz");
    try tmp.dir.writeFile(iog.get(), .{
        .sub_path = "home/.pz/settings.json",
        .data = "{\"branchSummary\": {\"enabled\": true}}",
    });
    const home_abs = try tmp.dir.realPathFileAlloc(iog.get(), "home", std.testing.allocator);
    defer std.testing.allocator.free(home_abs);

    try writeAutoCfg(
        tmp.dir,
        \\{"hideThinkingBlock": true}
    );

    const parsed = try args.parse(&.{});
    var cfg = try discover(std.testing.allocator, tmp.dir, parsed, .{ .home = home_abs });
    defer cfg.deinit(std.testing.allocator);

    try std.testing.expectEqual(@as(usize, 2), cfg.unsupported.len);
    try std.testing.expectEqualStrings("branchSummary", cfg.unsupported[0].name);
    // `images` (B6-FILE2, `images.autoResize`) and `terminal` (UX-39,
    // `terminal.clearOnShrink`) are honoured now and not reported; a key
    // pz leaves out of scope in the project file still is.
    try std.testing.expectEqualStrings("hideThinkingBlock", cfg.unsupported[1].name);
}

/// A pi v1.4.0 settings file with every key v1.4.0 added
/// (`core/settings-defaults.js`, `core/settings-schema.js`).
///
/// `deviceId` is only read from the global file (`settings-manager.js:835-848`;
/// see `PI140-P12-new-settings-keys`), so it is here to prove that a project
/// file cannot give every clone of a repository the same installation id.
const pi140_new_keys_json =
    \\{
    \\  "sessionShareDestination": "gist",
    \\  "cacheWarming": "idle",
    \\  "codemode": { "mode": "only", "inlineBudget": 4096 },
    \\  "fullscreenWheelScrollLines": 3,
    \\  "deviceId": "6f1f3a5c-2b7e-4c8d-9a10-1f2e3d4c5b6a",
    \\  "compaction": { "modelOverrides": { "anthropic/claude-sonnet-4-20250514": { "reserveTokens": 4096 } } }
    \\}
;

/// The table row of one key of pi's settings schema, by the name it is
/// reported under. Null when the schema row does not exist.
fn piSettingsKey(name: []const u8) ?SettingsKey {
    for (pi_settings_keys) |key| {
        const shown = if (key.display.len == 0) key.name else key.display;
        if (std.mem.eql(u8, shown, name)) return key;
    }
    return null;
}

// pi v1.4.0's new settings keys, read from a settings file.
//
// `settings-defaults.js` adds `sessionShareDestination`, `cacheWarming`,
// `codemode.{mode,inlineBudget}`, `fullscreenWheelScrollLines`, `deviceId` and
// `compaction.modelOverrides` (audit F.2). Each one is either acted on — the
// value reaches `Config` — or named in `pi_settings_keys` with the reason pz
// has no use for it. A key of the table is never dropped in silence.
test "PI140-P12-new-settings-keys" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(iog.get(), "home/.pz");
    const home = try tmp.dir.realPathFileAlloc(iog.get(), "home", alloc);
    defer alloc.free(home);

    // (1) A pi-authored project settings file: the keys pz acts on reach the run.
    try writeAutoCfg(tmp.dir, pi140_new_keys_json);
    const parsed = try args.parse(&.{});
    var project_cfg = try discover(alloc, tmp.dir, parsed, .{ .home = home });
    defer project_cfg.deinit(alloc);

    // `getSessionShareDestination` (`:621-626`) reads `"gist"` and `"radius"`
    // and every other value as `"auto"`.
    try std.testing.expectEqual(ShareDestination.gist, project_cfg.share_destination);
    // `codemode.mode` is `"on"` or `"only"` (`settings-schema.js:103-107`).
    try std.testing.expectEqual(CodemodeMode.only, project_cfg.codemode_mode);
    try std.testing.expectEqual(@as(u64, 4096), project_cfg.codemode_inline_budget);
    // `deviceId` is global only: project settings are ignored so a committed
    // file cannot give every clone of a repository the same id (`:835-839`).
    try std.testing.expect(project_cfg.device_id == null);

    // The two values Pi coerces: a destination pz has no behaviour for stays
    // visible instead of being folded into `auto`, and an unknown one is `auto`.
    try std.testing.expectEqual(ShareDestination.radius, shareDestinationOf(.{ .string = "radius" }));
    try std.testing.expectEqual(ShareDestination.auto, shareDestinationOf(.{ .string = "elsewhere" }));
    try std.testing.expectEqual(ShareDestination.auto, shareDestinationOf(.{ .integer = 7 }));

    // (2) The global file: `deviceId` loads, and the id is a UUID.
    try tmp.dir.writeFile(iog.get(), .{
        .sub_path = "home/.pz/settings.json",
        .data = "{\"deviceId\":\"6f1f3a5c-2b7e-4c8d-9a10-1f2e3d4c5b6a\"}",
    });
    var global_cfg = try discover(alloc, tmp.dir, parsed, .{ .home = home });
    defer global_cfg.deinit(alloc);
    try std.testing.expectEqualStrings("6f1f3a5c-2b7e-4c8d-9a10-1f2e3d4c5b6a", global_cfg.device_id.?);

    // (3) An invalid value is a named startup error, never a silent default.
    for ([_][]const u8{
        "{\"codemode\": {\"mode\": \"always\"}}",
        "{\"codemode\": {\"inlineBudget\": -1}}",
        "{\"codemode\": {\"inlineBudget\": 1.5}}",
        "{\"codemode\": \"on\"}",
    }) |bad| {
        try writeAutoCfg(tmp.dir, bad);
        try std.testing.expectError(
            error.InvalidPiCodemodeSettings,
            discover(alloc, tmp.dir, parsed, .{ .home = home }),
        );
    }
    try tmp.dir.writeFile(iog.get(), .{
        .sub_path = "home/.pz/settings.json",
        .data = "{\"deviceId\":\"not-a-uuid\"}",
    });
    try std.testing.expectError(
        error.InvalidPiDeviceIdSettings,
        discover(alloc, tmp.dir, parsed, .{ .home = home }),
    );

    // (4) `deviceId` is generated once and reused (`:840-850`): the second
    // call reads the id the first one wrote.
    const generated = try getOrCreateDeviceId(alloc, home, null);
    defer alloc.free(generated);
    try std.testing.expect(isDeviceId(generated));
    const reused = try getOrCreateDeviceId(alloc, home, null);
    defer alloc.free(reused);
    try std.testing.expectEqualStrings(generated, reused);
    const configured = try getOrCreateDeviceId(alloc, home, "6f1f3a5c-2b7e-4c8d-9a10-1f2e3d4c5b6a");
    defer alloc.free(configured);
    try std.testing.expectEqualStrings("6f1f3a5c-2b7e-4c8d-9a10-1f2e3d4c5b6a", configured);

    // (5) The schema table names every new key: the keys pz acts on are
    // `honoured`, and the ones it has no use for are `out_of_scope` with a
    // one-line reason.
    for ([_][]const u8{ "sessionShareDestination", "codemode", "deviceId", "compaction", "retry", "fullscreenWheelScrollLines" }) |name| {
        const row = piSettingsKey(name) orelse return error.TestUnexpectedResult;
        try std.testing.expectEqual(KeyStatus.honoured, row.status);
    }
    for ([_][]const u8{"cacheWarming"}) |name| {
        const row = piSettingsKey(name) orelse return error.TestUnexpectedResult;
        try std.testing.expectEqual(KeyStatus.out_of_scope, row.status);
        try std.testing.expect(row.reason.len > 0);
        try std.testing.expect(std.mem.indexOfScalar(u8, row.reason, '\n') == null);
        // A key pz does not act on is named when the user has it set.
        var named = false;
        for (project_cfg.unsupported) |key| {
            if (!std.mem.eql(u8, key.name, name)) continue;
            named = true;
            try std.testing.expect(std.mem.eql(u8, key.reason, row.reason));
        }
        try std.testing.expect(named);
    }
    // An honoured key with a note says what limits it, in one line.
    for ([_][]const u8{ "sessionShareDestination", "codemode", "deviceId" }) |name| {
        const row = piSettingsKey(name) orelse return error.TestUnexpectedResult;
        try std.testing.expect(row.reason.len > 0);
        try std.testing.expect(std.mem.indexOfScalar(u8, row.reason, '\n') == null);
    }
}

test "PI140-P12-device-id-rejects-a-file-that-is-not-a-uuid" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(iog.get(), "home/.pz");
    try tmp.dir.writeFile(iog.get(), .{ .sub_path = "home/.pz/device-id", .data = "not-a-uuid\n" });
    const home = try tmp.dir.realPathFileAlloc(iog.get(), "home", std.testing.allocator);
    defer std.testing.allocator.free(home);

    // A device-id file pz did not write is not an installation id: it is
    // replaced by a fresh one instead of being sent as-is.
    const id = try getOrCreateDeviceId(std.testing.allocator, home, null);
    defer std.testing.allocator.free(id);
    try std.testing.expect(isDeviceId(id));
}

fn testPolicyKeyPair() !core.signing.KeyPair {
    const seed = try core.signing.Seed.parseHex("8052030376d47112be7f73ed7a019293dd12ad910b654455798b4667d73de166");
    return core.signing.KeyPair.fromSeed(seed);
}

// --- IR-8: pi's `tuiMode` (owner decision D-13) ---
//
// A Pi-profile run follows pi's `tuiMode` exactly: `--tui-mode` when the
// command line names a layout, the settings when it does not, and pi's own
// default - `fullscreen` (`core/settings-defaults.js:61`) - when neither
// does. The settings are layered the way pi layers them: the profile's
// settings.json is pi's global layer, pz's global settings file comes next,
// and pz's project settings file wins over both.

test "IR8 tuiMode: the default is fullscreen" {
    const alloc = std.testing.allocator;
    var project = std.testing.tmpDir(.{});
    defer project.cleanup();
    const parsed = try args.parse(&.{});
    var cfg = try discover(alloc, project.dir, parsed, .{});
    defer cfg.deinit(alloc);
    // pi v1.4.0 `core/settings-defaults.js:61`: `tuiMode: "fullscreen"`. The
    // default must not move (owner decision D-13).
    try std.testing.expectEqual(args.TuiMode.fullscreen, cfg.tui_mode);
    // `getTuiMode()` (`core/settings-manager.js:987-989`) folds every value it
    // does not know into that default instead of refusing the file.
    for ([_][]const u8{ "\"fullscreen\"", "\"hologram\"", "true", "7", "null", "{}" }) |json| {
        var value = try std.json.parseFromSlice(std.json.Value, alloc, json, .{});
        defer value.deinit();
        try std.testing.expectEqual(args.TuiMode.fullscreen, piTuiModeOf(value.value));
    }
}

test "IR8 tuiMode: settings \"regular\" selects Pi's regular layout" {
    const alloc = std.testing.allocator;
    var project = std.testing.tmpDir(.{});
    defer project.cleanup();
    var user = std.testing.tmpDir(.{});
    defer user.cleanup();
    const home = try iog.realpathAlloc(alloc, user.dir, ".");
    defer alloc.free(home);
    const parsed = try args.parse(&.{});

    // `"regular"` is the value pi acts on; every other value is pi's default.
    var regular = try std.json.parseFromSlice(std.json.Value, alloc, "\"regular\"", .{});
    defer regular.deinit();
    try std.testing.expectEqual(args.TuiMode.regular, piTuiModeOf(regular.value));

    // The profile's settings.json is the lowest layer of the setting.
    var from_profile = try discoverWithBaseline(alloc, project.dir, parsed, .{ .home = home }, .{ .tui_mode = .regular });
    defer from_profile.deinit(alloc);
    try std.testing.expectEqual(args.TuiMode.regular, from_profile.tui_mode);

    // A settings file that says it selects the same layout.
    try writeAutoCfg(project.dir, "{\"tuiMode\":\"regular\"}");
    var from_project = try discover(alloc, project.dir, parsed, .{ .home = home });
    defer from_project.deinit(alloc);
    try std.testing.expectEqual(args.TuiMode.regular, from_project.tui_mode);

    // And pi's other value keeps the fullscreen layout.
    try writeAutoCfg(project.dir, "{\"tuiMode\":\"fullscreen\"}");
    var fullscreen = try discover(alloc, project.dir, parsed, .{ .home = home });
    defer fullscreen.deinit(alloc);
    try std.testing.expectEqual(args.TuiMode.fullscreen, fullscreen.tui_mode);
}

test "IR8 tuiMode: project settings override global ones" {
    const alloc = std.testing.allocator;
    var project = std.testing.tmpDir(.{});
    defer project.cleanup();
    var user = std.testing.tmpDir(.{});
    defer user.cleanup();
    const home = try iog.realpathAlloc(alloc, user.dir, ".");
    defer alloc.free(home);
    const parsed = try args.parse(&.{});

    // A key only the global file sets is the global file's value.
    try writeAutoCfg(user.dir, "{\"tuiMode\":\"regular\"}");
    var global_only = try discover(alloc, project.dir, parsed, .{ .home = home });
    defer global_only.deinit(alloc);
    try std.testing.expectEqual(args.TuiMode.regular, global_only.tui_mode);

    // The project file's key wins over the global file's, as pi's merge has it.
    try writeAutoCfg(project.dir, "{\"tuiMode\":\"fullscreen\"}");
    var project_wins = try discover(alloc, project.dir, parsed, .{ .home = home });
    defer project_wins.deinit(alloc);
    try std.testing.expectEqual(args.TuiMode.fullscreen, project_wins.tui_mode);

    // And the other way round: the project can select regular too.
    try writeAutoCfg(user.dir, "{\"tuiMode\":\"fullscreen\"}");
    try writeAutoCfg(project.dir, "{\"tuiMode\":\"regular\"}");
    var project_regular = try discover(alloc, project.dir, parsed, .{ .home = home });
    defer project_regular.deinit(alloc);
    try std.testing.expectEqual(args.TuiMode.regular, project_regular.tui_mode);
}

// ── IR-5: the cursor setting ──────────────────────────────────────────────

test "IR5 setting: showHardwareCursor is resolved the way pi resolves it" {
    // pi v1.4.0 `core/settings-manager.js:1089-1091`:
    //     getShowHardwareCursor() {
    //         return this.settings.showHardwareCursor ?? process.env.PI_HARDWARE_CURSOR === "1";
    //     }
    // The setting wins whenever a settings file has the key, even against the
    // variable; the variable is only the fallback and only `"1"` counts.
    try std.testing.expect(!showHardwareCursorOf(null, null));
    try std.testing.expect(showHardwareCursorOf(null, "1"));
    try std.testing.expect(!showHardwareCursorOf(null, ""));
    try std.testing.expect(!showHardwareCursorOf(null, "0"));
    try std.testing.expect(!showHardwareCursorOf(null, "true"));
    try std.testing.expect(!showHardwareCursorOf(null, " 1"));
    try std.testing.expect(showHardwareCursorOf(true, null));
    try std.testing.expect(showHardwareCursorOf(true, "0"));
    try std.testing.expect(!showHardwareCursorOf(false, "1"));
}

test "IR5 setting: showHardwareCursor reaches the run from pz's settings and from a pi profile" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(iog.get(), "home/.pz");
    const home_abs = try tmp.dir.realPathFileAlloc(iog.get(), "home", alloc);
    defer alloc.free(home_abs);

    // pz's own settings file: the key of pi's schema that pz now acts on.
    try tmp.dir.writeFile(iog.get(), .{ .sub_path = "home/.pz/settings.json", .data = "{\"showHardwareCursor\":true}" });
    const parsed = try args.parse(&.{});
    var cfg = try discover(alloc, tmp.dir, parsed, .{ .home = home_abs });
    defer cfg.deinit(alloc);
    try std.testing.expectEqual(true, cfg.show_hardware_cursor.?);

    // A pi profile's settings.json is the baseline of the run, and the key is
    // no longer reported as one pz does not act on.
    var base_cfg = try discoverWithBaseline(alloc, tmp.dir, parsed, .{ .home = home_abs }, .{ .show_hardware_cursor = false });
    defer base_cfg.deinit(alloc);
    // pz's own file wins over the baseline, exactly like every other baseline
    // value: the profile is the default, not an override.
    try std.testing.expectEqual(true, base_cfg.show_hardware_cursor.?);

    // Without pz's own file the baseline is what the run has.
    try tmp.dir.deleteFile(iog.get(), "home/.pz/settings.json");
    var profile_only = try discoverWithBaseline(alloc, tmp.dir, parsed, .{ .home = home_abs }, .{ .show_hardware_cursor = false });
    defer profile_only.deinit(alloc);
    try std.testing.expectEqual(false, profile_only.show_hardware_cursor.?);
    var absent = try discoverWithBaseline(alloc, tmp.dir, parsed, .{ .home = home_abs }, .{});
    defer absent.deinit(alloc);
    // Absent is not false: it is what lets PI_HARDWARE_CURSOR=1 decide.
    try std.testing.expect(absent.show_hardware_cursor == null);
}
