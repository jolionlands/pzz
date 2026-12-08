//! Which native plugin tools a selected Pi profile enables.
//!
//! A native plugin is active exactly when Pi would load the extension that
//! registers its tool: a direct extension file (listed explicitly, or found in a
//! listed extension directory) whose bytes are the source this port was written
//! against, or an npm package that declares an extension resource. Nothing is
//! enabled without a selected profile. `--no-extensions` disables loading and
//! `--offline` disables tools that open connections. Pi's separate tool selection
//! controls which loaded tools are active; it does not control extension loading.
const std = @import("std");
const hubnames = @import("../core/names.zig");
const iog = @import("iog");
const plugin = @import("../core/tools/plugin.zig");
const pi_profile = @import("pi_profile.zig");
const ext_providers = @import("../core/providers/pi_ext_providers.zig");
/// P20 part B: the availability the package's slash commands follow.
const subagents_cmds = @import("subagents_cmds.zig");
/// D1: the record of the mirrored Pi-side files and the shape of a drift entry.
const pi_drift = @import("pi_drift.zig");
const pi_context = @import("../core/pi_context.zig");

const Allocator = std.mem.Allocator;

pub const PathKind = enum { none, file, dir };

/// The lowercase hex sha256 of a file, or why it gave none.
pub const Hashed = union(enum) { digest: [64]u8, unread: pi_drift.Unread };

/// The bytes of a file, which the caller frees, or why it gave none.
pub const Loaded = union(enum) { bytes: []u8, unread: pi_drift.Unread };

pub const Fs = struct {
    context: *anyopaque,
    kind_fn: *const fn (context: *anyopaque, path: []const u8) PathKind,
    /// Entry names of a directory, allocated with `alloc`.
    list_fn: *const fn (context: *anyopaque, alloc: Allocator, path: []const u8) Allocator.Error![][]u8,
    hash_fn: *const fn (context: *anyopaque, path: []const u8) Hashed,
    /// A file of at most `max` bytes; a larger one is `too_large`.
    read_fn: *const fn (context: *anyopaque, alloc: Allocator, path: []const u8, max: usize) Allocator.Error!Loaded,
};

pub const Flags = struct {
    no_extensions: bool = false,
    offline: bool = false,
};

pub const Resolved = struct {
    alloc: Allocator,
    set: plugin.Set = .{},
    /// Extension resource paths (borrowed from the profile) that are wholly
    /// native: every extension Pi would load from them has a native port.
    /// Only these stop being pending.
    activated: std.ArrayList([]const u8) = .empty,
    /// Extension files (owned) that enabled a native tool, including files in
    /// a directory that still holds unported extensions.
    native_files: std.ArrayList([]u8) = .empty,
    /// The profile loads a `todo.ts`: pz publishes its `todo_write` and `todo_read`
    /// built-ins in a Pi-profile run (they are extension tools in Pi, not default ones).
    todo: bool = false,
    /// The profile loads the `sleep_time.ts` extension (row P13): its tool is
    /// published, and the Mstore consolidation daemon it owns is started with
    /// the run, the way the extension starts it when Pi loads it.
    sleep_time: bool = false,
    /// The profile loads the `memory.ts` extension (row P05): its `memory`
    /// tool is published, in both its local and its shared mode.
    memory: bool = false,
    /// The profile loads the `laguna-sampling.ts` extension (row P04): the
    /// Laguna sampling rule applies to this run's requests.
    laguna_sampling: bool = false,
    /// The profile loads the `pi-apply-patch` package: its extension registers `apply_patch`,
    /// which pz implements natively (P22). The extension's own gate decides whether the tool
    /// is active (`patch` of `PiMode`).
    apply_patch: bool = false,
    /// The profile loads the `pi-plan` package: Pi's `/plan` and `/plan:status` commands exist
    /// in the run, so the Pi-profile picker lists them (CMD-PICKER, P24).
    plan: bool = false,
    /// The profile loads the `pi-undo` package: Pi's `/undo` command exists in the run, so the
    /// Pi-profile picker lists it (CMD-PICKER, P26).
    undo: bool = false,
    /// The profile loads the `pi-simplify` package: Pi's `/simplify` command exists in the run
    /// (P25), so the Pi-profile picker lists it and the slash dispatcher answers it.
    simplify: bool = false,
    /// The profile loads the owner's `pi-files-widget-overlay` package (P19): its
    /// extension registers `/readfiles`, which pz implements natively. The
    /// extension resource itself stays pending: a TypeScript extension is not
    /// something pz can run.
    files: bool = false,
    /// The profile loads the `pi-advisor-flow` package (row P21): its two tools are
    /// enabled with it, its five `advisor*` commands exist, and the Pi-profile
    /// picker lists them. The extension resource itself stays pending: a
    /// TypeScript extension is not something pz can run.
    advisor: bool = false,
    /// The profile loads the `pi-blackhole` package (row P17): its extension registers the
    /// `recall` tool and the four `blackhole*` commands, which pz runs natively.
    blackhole: bool = false,
    /// Row P18: the profile loads the `pi-spark` package. Its extension
    /// registers the `preset` flag, the two preset shortcuts and the `/preset`
    /// command, and it replaces the editor, the footer and the `write`
    /// presentation. pz runs those natively.
    spark: bool = false,
    /// The profile loads the `pi-web-access` package (row P23 part B): its four
    /// commands and two shortcuts exist in the run
    /// (`app/web_access_cmds.zig`), whether or not `--offline` keeps its
    /// network tools. A command exists as soon as its extension is loaded.
    web: bool = false,
    /// The provider ids of the extension-provided providers the profile loads
    /// (rows P10 and P11). pz cannot run a TypeScript extension, so the
    /// provider itself is pz's native one
    /// (`core/providers/pi_ext_providers.zig`); this says whether the profile
    /// would have loaded the extension that registers it.
    ext_providers: std.ArrayList([]const u8) = .empty,
    /// The profile loads the `pi-subagents` package (row P20): its extension
    /// registers the `subagent` and `bg_wait` tools, which pz runs natively.
    /// The profile loads the `pi-subagents` package (row P20): its extension
    /// registers the `subagent` and `bg_wait` tools, which pz runs natively,
    /// and the package's nineteen slash commands, which pz answers natively
    /// too (`app/subagents_cmds.zig`). The extension resource itself stays
    /// pending: a TypeScript extension is not something pz can run.
    subagents: bool = false,
    /// The profile loads the owner's `provider-hub.ts` extension (row P09):
    /// its twenty `hub_*` tools and its two `hub-*` commands exist in
    /// the run. The captured inventory (the Pi profile inventory, row P09)
    /// names the extension and what it registers, never its bytes, so pz
    /// matches the file by name, the way PROV-CFG matches `provider-*.ts`.
    hub: bool = false,
    /// The first `provider-hub.ts` the profile loads (owned): where D1 starts from.
    hub_file: ?[]u8 = null,
    /// D1: the mirrored Pi-side files whose digest on disk is not the recorded one, by path.
    /// Reported by `--inspect-pi-profile` and named in one line at the start of a run. It
    /// changes nothing else: a pinned extension with other bytes keeps its native tools.
    drift: std.ArrayList(pi_drift.Drift) = .empty,

    pub fn deinit(self: *Resolved) void {
        if (self.hub_file) |path| self.alloc.free(path);
        for (self.drift.items) |*item| item.deinit(self.alloc);
        self.drift.deinit(self.alloc);
        self.activated.deinit(self.alloc);
        for (self.native_files.items) |path| self.alloc.free(path);
        self.native_files.deinit(self.alloc);
        self.ext_providers.deinit(self.alloc);
    }

    pub fn isActivated(self: *const Resolved, path: []const u8) bool {
        for (self.activated.items) |p| if (std.mem.eql(u8, p, path)) return true;
        return false;
    }

    /// True when the profile loads the extension that registers `provider_id`.
    pub fn hasExtProvider(self: *const Resolved, provider_id: []const u8) bool {
        for (self.ext_providers.items) |id| if (std.mem.eql(u8, id, provider_id)) return true;
        return false;
    }
};

/// Installed Pi extensions that pz implements as built-in tools instead of plugin entries:
/// `todo.ts` registers `todo_write` and `todo_read`, which are pz built-ins. They sit in the
/// same matching pass as `plugin.table`, so a directory that holds both kinds of file is
/// native when every file in it is.
///
/// The digest is the one of the `todo.ts` pz was last reviewed against
/// (`todo_installed_source.txt`, read from the owner's profile on 2026-12-02). A `todo.ts` with
/// other bytes enables the same tools and is listed as drift (`matchFile`).
pub const builtin_ext = [_]plugin.Spec{.{
    .name = "todo_write",
    .label = "Todo",
    .description = "todo_write and todo_read of the installed todo.ts.",
    .schema_json = "{}",
    .ext = .{ .file = .{ .name = "todo.ts", .sha256_hex = "0870ba79a9383f96563d8fc91989da2f050de58ccd54a7bd02be636f4ec58c23" } },
    .plan = false,
    .network = false,
    .handler = notAPlugin,
}};

/// The `todo.ts` the oracle observations were taken from (`core/tools/todo_args_reference.json`
/// and the `todoCases` of `core/tools/patch/reference.json` name it in their provenance). The
/// pinned file is that source with the scope of its two package imports renamed,
/// `@mariozechner/` to `@earendil-works/`: Pi's packages moved, and the owner's extensions were
/// rewritten in place on 2026-10-29. No statement of either tool changed, so the observations
/// hold for the pinned file (the test "P15 oracle provenance" puts the old scope back).
pub const todo_oracle_source_sha256 = "a504e18ac5b9fae6b87c07f54996a4b29363fef80549090d398f78e13beaff37";

fn notAPlugin(_: *const plugin.Ctx, _: std.json.Value) anyerror!plugin.Outcome {
    return error.NotAPlugin;
}

const all_specs = plugin.table ++ builtin_ext;

/// The installed npm packages that pz implements natively without a `plugin.table` entry.
/// The row names are the Pi profile inventory: P22 `pi-apply-patch`, P24 `pi-plan`,
/// P26 `pi-undo`, P25 `pi-simplify`. Pi registers their tool or command only when the
/// profile's selection leaves the package an extension resource after filters
/// (`extensions: []` removes it).
pub const apply_patch_package = "pi-apply-patch";
pub const plan_package = "pi-plan";
pub const undo_package = "pi-undo";
/// Row P25: the package whose extension registers the `/simplify` command.
pub const simplify_package = "pi-simplify";
/// Row P17: the package whose extension registers the `recall` tool and the
/// four `blackhole*` commands.
pub const blackhole_package = "pi-blackhole";
/// Row P20: the package whose extension registers the `subagent` and
/// `bg_wait` tools.
pub const subagents_package = "pi-subagents";
/// Row P09: the owner's own extension file that registers the twenty
/// `hub_*` tools, the `hub-activity-status` and `hub-refresh`
/// commands and the eight lifecycle events of the capture.
///
/// The captured inventory (the Pi profile inventory, row P09) gives the
/// file's path (`<profile>/extensions/provider-hub.ts`) and what it
/// registers, and no bytes of the file: the owner's own extension is not
/// something this tree carries. pz matches the name, the way it matches the
/// pinned `todo.ts` by name and digest and PROV-CFG's `provider-*.ts` files by
/// name alone.
pub const hub_extension = "provider-hub.ts";

/// The extension file of the hub as the user names it (`names.zig`).
fn hubExtension() []const u8 {
    return hubnames.real(hub_extension);
}
/// Row P19: the package whose extension registers the `/readfiles` command.
pub const files_package = "pi-files-widget-overlay";
/// Row P21: the package whose extension registers `ask_advisor`,
/// `record_advisor_outcome` and the five `advisor*` commands.
pub const advisor_package = "pi-advisor-flow";
/// Row P18: the package whose extension registers the `preset` flag, the
/// `ctrl+super+p` and `ctrl+shift+super+p` shortcuts, the `/preset` command
/// and the spark editor, footer and `write` presentation.
pub const spark_package = "pi-spark";

pub fn resolve(alloc: Allocator, profile: *const pi_profile.Profile, fs: Fs, flags: Flags) Allocator.Error!Resolved {
    var out: Resolved = .{ .alloc = alloc };
    errdefer out.deinit();
    var enabled: [all_specs.len]bool = @splat(false);
    if (!flags.no_extensions) {
        // P20: the `pi-subagents` package's tools and commands. The package is
        // loaded the way `packageExtensionLoaded` says, and its two tools are
        // enabled with it; the same flag publishes the package's nineteen slash
        // commands (`app/subagents_cmds.zig`). The extension resource itself
        // stays pending: pz cannot run a TypeScript extension.
        out.subagents = packageExtensionLoaded(profile, subagents_package);
        if (out.subagents) {
            for (all_specs, 0..) |spec, index| {
                if (!plugin.matchesPackageTool(spec, subagents_package)) continue;
                if (spec.internal) continue;
                if (flags.offline and spec.network) continue;
                enabled[index] = true;
            }
        }
        // P17: the `pi-blackhole` package's `recall` tool. The package's four
        // commands are gated by the same flag (`app/blackhole.zig`).
        out.blackhole = packageExtensionLoaded(profile, blackhole_package);
        if (out.blackhole) {
            for (all_specs, 0..) |spec, index| {
                if (!plugin.matchesPackageTool(spec, blackhole_package)) continue;
                if (flags.offline and spec.network) continue;
                enabled[index] = true;
            }
        }
    }
    try resolveInto(alloc, &all_specs, &enabled, &out, profile, fs, flags);
    out.set.enabled = enabled[0..plugin.table.len].*;
    out.todo = enabled[plugin.table.len];
    // P13: the `sleep_time.ts` extension's tool, when the profile loads it.
    out.sleep_time = enabled[plugin.indexOf(plugin.mstore.name).?];
    // P05: the `memory.ts` extension's tool, when the profile loads it. The
    // extension's local-vs-shared choice is the run's environment; the tool is
    // published either way.
    out.memory = enabled[plugin.indexOf(plugin.memory.name).?];
    if (!flags.no_extensions) {
        out.apply_patch = packageExtensionLoaded(profile, apply_patch_package);
        out.plan = packageExtensionLoaded(profile, plan_package);
        out.undo = packageExtensionLoaded(profile, undo_package);
        out.simplify = packageExtensionLoaded(profile, simplify_package);
        out.files = packageExtensionLoaded(profile, files_package);
        // P21: `pi-advisor-flow`'s two tools are `plugin.table` entries matched by
        // package name inside `resolveInto`; this flag is what the picker and the
        // slash dispatcher read, and it answers exactly when those entries do.
        out.advisor = packageExtensionLoaded(profile, advisor_package);
        // P18: the `pi-spark` package. Its extension registers the `preset`
        // flag, the two preset shortcuts and the `/preset` command, and it
        // replaces the editor, the footer and the `write` presentation. The
        // extension resource itself stays pending: pz cannot run a
        // TypeScript extension.
        out.spark = packageExtensionLoaded(profile, spark_package);
        // P23 part B: the package's four commands and two shortcuts. The
        // extension is loaded even when `--offline` keeps its four network
        // tools out (`plugin.table` entries carry `network`), because Pi's
        // `--offline` does not unload an extension.
        out.web = packageExtensionLoaded(profile, plugin.web_access.package_name);
    }
    try resolveExtProviders(alloc, &out, profile, fs, flags);
    try hubDrift(alloc, &out, fs, &pi_drift.hub_sources, pi_drift.hub_schema);
    std.mem.sort(pi_drift.Drift, out.drift.items, {}, pi_drift.before);
    return out;
}

/// The second tool the pinned `todo.ts` registers; `builtin_ext` names the first.
const todo_read_tool = "todo_read";

/// What a mirrored file gave: a digest that is not the recorded one, or the reason for none.
const Found = union(enum) { digest: []const u8, unread: pi_drift.Unread };

fn appendDrift(
    alloc: Allocator,
    out: *Resolved,
    path: []const u8,
    mirrors: []const u8,
    digest_of: []const u8,
    expected: []const u8,
    found: Found,
    tools: []const []const u8,
) Allocator.Error!void {
    var item: pi_drift.Drift = .{ .path = try alloc.dupe(u8, path), .mirrors = mirrors, .digest_of = digest_of, .expected = &.{}, .actual = null, .tools = &.{} };
    errdefer item.deinit(alloc);
    item.expected = try alloc.dupe(u8, expected);
    switch (found) {
        .digest => |digest| item.actual = try alloc.dupe(u8, digest),
        .unread => |why| item.unread = why,
    }
    item.tools = try alloc.dupe([]const u8, tools);
    try out.drift.append(alloc, item);
}

/// D1: a pinned extension file whose bytes are not the pinned ones, or that gave no bytes.
/// One entry per file and pin; a second spec of the same file adds its tool.
fn noteStalePin(alloc: Allocator, out: *Resolved, path: []const u8, expected: []const u8, found: Found, spec: plugin.Spec) Allocator.Error!void {
    const both = [_][]const u8{ spec.name, todo_read_tool };
    const tools: []const []const u8 = if (std.mem.eql(u8, spec.name, builtin_ext[0].name)) &both else both[0..1];
    for (out.drift.items) |*item| {
        if (!std.mem.eql(u8, item.path, path) or !std.mem.eql(u8, item.expected, expected)) continue;
        for (tools) |tool| {
            var listed = false;
            for (item.tools) |have| {
                if (std.mem.eql(u8, have, tool)) listed = true;
            }
            if (listed) continue;
            const grown = try alloc.alloc([]const u8, item.tools.len + 1);
            @memcpy(grown[0..item.tools.len], item.tools);
            grown[item.tools.len] = tool;
            alloc.free(item.tools);
            item.tools = grown;
        }
        return;
    }
    try appendDrift(alloc, out, path, pi_drift.pinned_extension, "bytes", expected, found, tools);
}

/// The file a re-exporting stub at `entry` names, when `entry` is such a stub and names a file:
/// a path relative to the stub (`./`, `../`) or an absolute one. Null otherwise, and then
/// `entry` itself is the source.
fn reexportTarget(alloc: Allocator, fs: Fs, entry: []const u8) Allocator.Error!?[]u8 {
    const text = switch (try fs.read_fn(fs.context, alloc, entry, pi_drift.max_stub_bytes)) {
        .bytes => |bytes| bytes,
        // Not a stub that can be read: the entry itself is compared, and listed with the reason.
        .unread => return null,
    };
    defer alloc.free(text);
    const spec = pi_drift.reexportSpec(text) orelse return null;
    if (std.mem.startsWith(u8, spec, "./") or std.mem.startsWith(u8, spec, "../")) {
        // Read against the stub's folder, the way the module loader does. `.` and `..` are
        // folded here because the result is reported, and compared, as a path.
        var dir: []const u8 = std.fs.path.dirname(entry) orelse return null;
        var tail: std.ArrayList(u8) = .empty;
        defer tail.deinit(alloc);
        var parts = std.mem.splitScalar(u8, spec, '/');
        while (parts.next()) |part| {
            if (part.len == 0 or std.mem.eql(u8, part, ".")) continue;
            if (!std.mem.eql(u8, part, "..")) {
                try tail.append(alloc, '/');
                try tail.appendSlice(alloc, part);
            } else if (std.mem.lastIndexOfScalar(u8, tail.items, '/')) |at| {
                tail.shrinkRetainingCapacity(at);
            } else {
                dir = std.fs.path.dirname(dir) orelse return null;
            }
        }
        return try std.fmt.allocPrint(alloc, "{s}{s}", .{ std.mem.trimEnd(u8, dir, "/\\"), tail.items });
    }
    if (!std.fs.path.isAbsolute(spec)) return null;
    return try alloc.dupe(u8, spec);
}

/// D1: one mirrored text file against its recorded text digest.
fn noteText(alloc: Allocator, out: *Resolved, fs: Fs, path: []const u8, expected: []const u8) Allocator.Error!void {
    switch (try fs.read_fn(fs.context, alloc, path, pi_drift.max_source_bytes)) {
        .bytes => |bytes| {
            defer alloc.free(bytes);
            const digest = pi_drift.textDigest(bytes);
            if (std.mem.eql(u8, &digest, expected)) return;
            return appendDrift(alloc, out, path, pi_drift.hub_extension, "text", expected, .{ .digest = &digest }, &.{});
        },
        .unread => |why| return appendDrift(alloc, out, path, pi_drift.hub_extension, "text", expected, .{ .unread = why }, &.{}),
    }
}

/// D1 for the owner's Hub extension. The profile's `provider-hub.ts` is a stub that
/// re-exports the real entry, so the files that are compared are the entry the stub names,
/// the sources next to it (`sources`), and the workflow schema `workflow-tools.ts` reads from
/// two folders up (`schema`, pz's own copy of it). A profile that holds the real entry instead
/// of a stub is compared where it is. The digests are of text: the files are a checkout's.
fn hubDrift(alloc: Allocator, out: *Resolved, fs: Fs, sources: []const pi_drift.Pin, schema: []const u8) Allocator.Error!void {
    const entry = out.hub_file orelse return;
    const target = try reexportTarget(alloc, fs, entry);
    defer if (target) |path| alloc.free(path);
    const dir = std.fs.path.dirname(target orelse entry) orelse ".";
    for (sources) |pin| {
        const path = try std.fmt.allocPrint(alloc, "{s}/{s}", .{ dir, hubnames.real(pin.name) });
        defer alloc.free(path);
        try noteText(alloc, out, fs, path, pin.sha256_hex);
    }
    const root = if (std.fs.path.dirname(dir)) |up| std.fs.path.dirname(up) else null;
    const schema_path = if (root) |found|
        try std.fmt.allocPrint(alloc, "{s}/{s}", .{ std.mem.trimEnd(u8, found, "/\\"), hubnames.real(pi_drift.hub_schema_path) })
    else
        try std.fmt.allocPrint(alloc, "{s}/../../{s}", .{ dir, hubnames.real(pi_drift.hub_schema_path) });
    defer alloc.free(schema_path);
    const embedded = pi_drift.textDigest(schema);
    try noteText(alloc, out, fs, schema_path, &embedded);
}

/// Whether the selected profile loads some extension of the named package: the package is
/// listed and one of its extension resources survived the selection's filters. This is the
/// same test `resolveInto` makes before it enables a `plugin.table` entry, for the packages
/// whose tool or command pz runs natively.
fn packageExtensionLoaded(profile: *const pi_profile.Profile, name: []const u8) bool {
    for (profile.packages) |package| {
        if (!std.mem.eql(u8, package.name, name)) continue;
        for (profile.resources) |resource| {
            if (resource.kind == .extensions and std.mem.eql(u8, resource.root, package.root)) return true;
        }
    }
    return false;
}


/// The extension-provided providers the profile loads.
///
/// The profile's extensions decide which of the providers exist, the way they
/// decide which of pi's extension tools pz publishes: the file that registers
/// the provider has to be there.
///
/// The match is on the file's name, not on a pinned digest: the pinned
/// `todo.ts` and `web.ts` carry a digest because pz was written against those
/// exact bytes. The owner's `provider-nvidia-nim.ts` and
/// `provider-ollama-cloud.ts` are the owner's own files, and neither the
/// captured inventory nor any other record in this tree carries their bytes
/// or a digest of them, so pz matches the name pi would load the file by.
pub fn extProviders(alloc: Allocator, profile: *const pi_profile.Profile, fs: Fs, flags: Flags) Allocator.Error!Resolved {
    var out: Resolved = .{ .alloc = alloc };
    errdefer out.deinit();
    try resolveExtProviders(alloc, &out, profile, fs, flags);
    return out;
}

/// Whether the selected profile loads `provider-hub.ts`: the `hub` of `resolve`, from the
/// names of the extension files alone (`extProviders`). No file is read or hashed, so a caller
/// that asks only this (the command line's Hub preparation, the run's MCP route) leaves the
/// files to the one resolve of the run.
pub fn loadsHub(alloc: Allocator, profile: *const pi_profile.Profile, fs: Fs, flags: Flags) Allocator.Error!bool {
    var out = try extProviders(alloc, profile, fs, flags);
    defer out.deinit();
    return out.hub;
}

/// The extension-provided providers the profile whose `models.json` is at
/// `models_path` loads.
///
/// The profile's agent directory holds its `extensions` folder, and pi loads
/// every `*.ts`/`*.js` file in it: the captured inventory's `source_path` for
/// the owner's two provider extensions is
/// `<profile>/extensions/provider-nvidia-nim.ts` and
/// `<profile>/extensions/provider-ollama-cloud.ts`.
pub fn extProvidersForModelsPath(alloc: Allocator, models_path: []const u8, fs: Fs, flags: Flags) Allocator.Error!Resolved {
    var out: Resolved = .{ .alloc = alloc };
    errdefer out.deinit();
    if (flags.no_extensions) return out;
    const dir = std.fs.path.dirname(models_path) orelse return out;
    const extensions = try std.fs.path.join(alloc, &.{ dir, "extensions" });
    defer alloc.free(extensions);
    try scanExtProviders(alloc, &out, extensions, fs);
    return out;
}

fn resolveExtProviders(alloc: Allocator, out: *Resolved, profile: *const pi_profile.Profile, fs: Fs, flags: Flags) Allocator.Error!void {
    if (flags.no_extensions) return;
    const extensions = try std.fs.path.join(alloc, &.{ profile.profile_dir, "extensions" });
    defer alloc.free(extensions);
    try scanExtProviders(alloc, out, extensions, fs);
    for (profile.resources) |resource| {
        if (resource.kind != .extensions) continue;
        try scanExtProviders(alloc, out, resource.path, fs);
    }
}

/// The extension facts the files in `path` carry: the providers they register
/// and, for P04, the Laguna sampling rule.
fn scanExtProviders(alloc: Allocator, out: *Resolved, path: []const u8, fs: Fs) Allocator.Error!void {
    switch (fs.kind_fn(fs.context, path)) {
        .none => {},
        .file => {
            const base = std.fs.path.basename(path);
            try markExtProvider(alloc, out, base);
            if (isLagunaExtension(base)) out.laguna_sampling = true;
            if (out.hub_file == null and std.mem.eql(u8, base, hubExtension())) out.hub_file = try alloc.dupe(u8, path);
        },
        .dir => {
            const entry_names = try fs.list_fn(fs.context, alloc, path);
            defer {
                for (entry_names) |name| alloc.free(name);
                alloc.free(entry_names);
            }
            for (entry_names) |name| {
                try markExtProvider(alloc, out, name);
                if (isLagunaExtension(name)) out.laguna_sampling = true;
                if (out.hub_file == null and std.mem.eql(u8, name, hubExtension())) {
                    out.hub_file = try std.fmt.allocPrint(alloc, "{s}/{s}", .{ std.mem.trimEnd(u8, path, "/"), name });
                }
            }
        },
    }
}

/// P04: the extension file that registers the Laguna sampling rule.
///
/// The match is on the file's name, the way the owner's provider extensions
/// match (`provider-nvidia-nim.ts`, `provider-ollama-cloud.ts`): the captured
/// inventory records the name and never the file's bytes.
fn isLagunaExtension(name: []const u8) bool {
    return std.mem.eql(u8, name, "laguna-sampling.ts");
}

/// The provider the extension file `name` registers, when pz ships one.
fn markExtProvider(alloc: Allocator, out: *Resolved, name: []const u8) Allocator.Error!void {
    if (!isExtensionFile(name)) return;
    // Row P09: the owner's `provider-hub.ts` registers the twenty
    // `hub_*` tools, the `hub-activity-status` and `hub-refresh`
    // commands and eight lifecycle events. The file is the owner's own and the
    // inventory carries no bytes of it, so the name is the whole match, the
    // way PROV-CFG's two `provider-*.ts` files are matched.
    if (std.mem.eql(u8, name, hubExtension())) out.hub = true;
    const provider = ext_providers.byExtension(name) orelse return;
    if (out.hasExtProvider(provider.id)) return;
    try out.ext_providers.append(alloc, provider.id);
}

/// The matching rule over any spec table; `enabled` has one slot per spec.
pub fn resolveInto(
    alloc: Allocator,
    specs: []const plugin.Spec,
    enabled: []bool,
    out: *Resolved,
    profile: *const pi_profile.Profile,
    fs: Fs,
    flags: Flags,
) Allocator.Error!void {
    if (flags.no_extensions) return;
    for (profile.resources) |resource| {
        if (resource.kind != .extensions) continue;
        switch (fs.kind_fn(fs.context, resource.path)) {
            .none => {},
            .file => if (try matchFile(alloc, specs, enabled, out, flags, fs, resource.path)) {
                try activate(alloc, out, resource.path);
            },
            .dir => {
                const entry_names = try fs.list_fn(fs.context, alloc, resource.path);
                defer {
                    for (entry_names) |name| alloc.free(name);
                    alloc.free(entry_names);
                }
                // Pi loads every *.ts/*.js file here and every subdirectory
                // with an entry point (`discoverExtensionsInDir`). The
                // directory is native only when all of them are.
                var matched = false;
                var unported = false;
                for (entry_names) |name| {
                    const full = try std.fmt.allocPrint(alloc, "{s}/{s}", .{ std.mem.trimEnd(u8, resource.path, "/"), name });
                    defer alloc.free(full);
                    switch (fs.kind_fn(fs.context, full)) {
                        .none => {},
                        .file => if (isExtensionFile(name)) {
                            if (try matchFile(alloc, specs, enabled, out, flags, fs, full)) matched = true else unported = true;
                        },
                        .dir => if (try hasEntryPoint(alloc, fs, full)) {
                            unported = true;
                        },
                    }
                }
                if (matched and !unported) try activate(alloc, out, resource.path);
            },
        }
    }
    for (profile.packages) |package| {
        // The package must still contribute an extension resource after filters.
        var contributes = false;
        for (profile.resources) |resource| {
            if (resource.kind == .extensions and std.mem.eql(u8, resource.root, package.root)) contributes = true;
        }
        if (!contributes) continue;
        var matched = false;
        for (specs, enabled) |spec, *on| {
            if (!plugin.matchesPackage(spec, package.name)) continue;
            if (flags.offline and spec.network) continue;
            on.* = true;
            matched = true;
        }
        if (!matched) continue;
        for (profile.resources) |resource| {
            if (resource.kind == .extensions and std.mem.eql(u8, resource.root, package.root)) try activate(alloc, out, resource.path);
        }
    }
}

fn activate(alloc: Allocator, out: *Resolved, resource_path: []const u8) Allocator.Error!void {
    if (!out.isActivated(resource_path)) try out.activated.append(alloc, resource_path);
}
pub fn isExtensionFile(name: []const u8) bool {
    return std.mem.endsWith(u8, name, ".ts") or std.mem.endsWith(u8, name, ".js");
}

/// True when Pi would load an extension of the package `name` for this profile:
/// the profile selects the package and the package contributes an `extensions`
/// resource (the same two facts `resolveInto` needs for a native plugin tool).
///
/// The owner's `pi-worktree` registers only commands, so it has no `plugin.Spec`
/// to match; `--no-extensions` is Pi's switch for loading none of them, and the
/// four commands go with the extension (`core/worktree.zig`).
pub fn commandPackageEnabled(profile: *const pi_profile.Profile, name: []const u8, flags: Flags) bool {
    if (flags.no_extensions) return false;
    for (profile.packages) |package| {
        if (!std.mem.eql(u8, package.name, name)) continue;
        for (profile.resources) |resource| {
            if (resource.kind == .extensions and std.mem.eql(u8, resource.root, package.root)) return true;
        }
    }
    return false;
}

/// True when Pi would load a local extension file with this basename for the
/// selected profile.
///
/// This is the same gate `resolveInto` applies before it enables a native
/// tool: every `extensions` resource the profile still selects is scanned —
/// the profile's own `extensions` directory, the settings' `extensions`
/// entries, and the extension resources of a package whose filters keep them
/// — and `--no-extensions` loads none of them. The match is on the file's
/// name, not on its bytes: the owner's local extensions are not pinned here.
///
/// The BMCP route (`app/bmcp_route.zig`) uses this to decide whether the
/// profile loads `datetime.ts`, `gh.ts`, `hn.ts`, `reddit.ts` or `mmx.ts`,
/// and therefore whether the matching `bmcp-*` server starts.
pub fn loadsLocalExtension(
    alloc: Allocator,
    profile: *const pi_profile.Profile,
    fs: Fs,
    flags: Flags,
    name: []const u8,
) Allocator.Error!bool {
    if (flags.no_extensions) return false;
    for (profile.resources) |resource| {
        if (resource.kind != .extensions) continue;
        switch (fs.kind_fn(fs.context, resource.path)) {
            .none => {},
            .file => if (std.mem.eql(u8, std.fs.path.basename(resource.path), name)) return true,
            .dir => {
                const names = try fs.list_fn(fs.context, alloc, resource.path);
                defer {
                    for (names) |entry| alloc.free(entry);
                    alloc.free(names);
                }
                for (names) |entry| {
                    if (!isExtensionFile(entry)) continue;
                    if (!std.mem.eql(u8, entry, name)) continue;
                    // A directory can carry the extension's name (it is then an
                    // extension of its own with an entry point); Pi loads that
                    // as a directory, not as this file.
                    const full = try std.fs.path.join(alloc, &.{ resource.path, entry });
                    defer alloc.free(full);
                    if (fs.kind_fn(fs.context, full) == .file) return true;
                }
            },
        }
    }
    return false;
}

/// True when Pi would load a directory extension with this basename (having
/// `package.json`, `index.ts` or `index.js`) for the selected profile.
pub fn loadsLocalExtensionDir(
    alloc: Allocator,
    profile: *const pi_profile.Profile,
    fs: Fs,
    flags: Flags,
    name: []const u8,
) Allocator.Error!bool {
    if (flags.no_extensions) return false;
    for (profile.resources) |resource| {
        if (resource.kind != .extensions) continue;
        switch (fs.kind_fn(fs.context, resource.path)) {
            .none, .file => {},
            .dir => {
                if (std.mem.eql(u8, std.fs.path.basename(resource.path), name) and try hasEntryPoint(alloc, fs, resource.path)) {
                    return true;
                }
                const names = try fs.list_fn(fs.context, alloc, resource.path);
                defer {
                    for (names) |entry| alloc.free(entry);
                    alloc.free(names);
                }
                for (names) |entry| {
                    if (!std.mem.eql(u8, entry, name)) continue;
                    const full = try std.fmt.allocPrint(alloc, "{s}/{s}", .{ resource.path, entry });
                    defer alloc.free(full);
                    if (fs.kind_fn(fs.context, full) == .dir and try hasEntryPoint(alloc, fs, full)) return true;
                }
            },
        }
    }
    return false;
}

/// Pi's `resolveExtensionEntries`: a subdirectory is an extension when it has
/// a package.json (counted even without a `pi` field: unported either way) or
/// an index.ts / index.js.
fn hasEntryPoint(alloc: Allocator, fs: Fs, dir: []const u8) Allocator.Error!bool {
    for ([_][]const u8{ "package.json", "index.ts", "index.js" }) |entry| {
        const full = try std.fmt.allocPrint(alloc, "{s}/{s}", .{ dir, entry });
        defer alloc.free(full);
        if (fs.kind_fn(fs.context, full) == .file) return true;
    }
    return false;
}

/// Enable every spec that `path` satisfies; true when one did. The file is
/// recorded as native then.
fn matchFile(
    alloc: Allocator,
    specs: []const plugin.Spec,
    enabled: []bool,
    out: *Resolved,
    flags: Flags,
    fs: Fs,
    path: []const u8,
) Allocator.Error!bool {
    const base = std.fs.path.basename(path);
    var hashed: ?Hashed = null;
    var matched = false;
    for (specs, enabled) |spec, *on| {
        // The basename a spec is written against: a pinned file, a file the
        // inventory never captured the bytes of, or nothing for a package.
        const wanted: []const u8 = switch (spec.ext) {
            .file => |file| file.name,
            .unpinned => |file| file.name,
            .package, .package_tool => continue,
        };
        if (!std.mem.eql(u8, wanted, base)) continue;
        switch (spec.ext) {
            .file => |file| {
                const found = hashed orelse first: {
                    const now = fs.hash_fn(fs.context, path);
                    hashed = now;
                    break :first now;
                };
                // The name is the owner's switch for the native tool; the digest says which
                // bytes pz was last reviewed against. A file that holds other bytes, or cannot
                // be read, is recorded (D1) and enables its spec like any other.
                switch (found) {
                    .digest => |digest| if (!plugin.matchesFile(spec, base, &digest)) try noteStalePin(alloc, out, path, file.sha256_hex, .{ .digest = &digest }, spec),
                    .unread => |why| try noteStalePin(alloc, out, path, file.sha256_hex, .{ .unread = why }, spec),
                }
            },
            // The name is the whole identity: there is no captured source to
            // compare against, and the file need not even be readable.
            .unpinned => {},
            .package, .package_tool => unreachable,
        }
        if (flags.offline and spec.network) continue;
        on.* = true;
        matched = true;
    }
    if (matched) {
        const copy = try alloc.dupe(u8, path);
        errdefer alloc.free(copy);
        try out.native_files.append(alloc, copy);
    }
    return matched;
}

// ---------------------------------------------------------------------------
// The real file system.
// ---------------------------------------------------------------------------

pub const SysFs = struct {
    var marker: u8 = 0;

    pub fn fs() Fs {
        return .{ .context = &marker, .kind_fn = kind, .list_fn = list, .hash_fn = hash, .read_fn = read };
    }

    /// The path of a mirrored source can come from the text of a stub, so it is checked before
    /// it reaches the std file calls: they take a relative path, or a name the kernel refuses,
    /// for a bug and panic in a debug build.
    fn read(_: *anyopaque, alloc: Allocator, path: []const u8, max: usize) Allocator.Error!Loaded {
        if (!std.fs.path.isAbsolute(path) or !pi_context.canNameFile(path)) return .{ .unread = .other };
        const file = iog.openFileAbsolute(path, .{}) catch |err| return .{ .unread = pi_drift.unreadOf(err) };
        defer iog.close(file);
        const bytes = iog.readFileAllocHandle(alloc, file, max) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return .{ .unread = pi_drift.unreadOf(err) },
        };
        return .{ .bytes = bytes };
    }

    fn kind(_: *anyopaque, path: []const u8) PathKind {
        if (std.Io.Dir.openDirAbsolute(iog.get(), path, .{})) |dir| {
            var d = dir;
            d.close(iog.get());
            return .dir;
        } else |_| {}
        const file = iog.openFileAbsolute(path, .{}) catch return .none;
        iog.close(file);
        return .file;
    }

    fn list(_: *anyopaque, alloc: Allocator, path: []const u8) Allocator.Error![][]u8 {
        var names: std.ArrayList([]u8) = .empty;
        errdefer {
            for (names.items) |n| alloc.free(n);
            names.deinit(alloc);
        }
        var dir = std.Io.Dir.openDirAbsolute(iog.get(), path, .{ .iterate = true }) catch return names.toOwnedSlice(alloc);
        defer dir.close(iog.get());
        var it = dir.iterate();
        while (it.next(iog.get()) catch null) |entry| {
            const copy = try alloc.dupe(u8, entry.name);
            errdefer alloc.free(copy);
            try names.append(alloc, copy);
        }
        return names.toOwnedSlice(alloc);
    }

    fn hash(_: *anyopaque, path: []const u8) Hashed {
        const file = iog.openFileAbsolute(path, .{}) catch |err| return .{ .unread = pi_drift.unreadOf(err) };
        defer iog.close(file);
        var gpa = std.heap.page_allocator;
        const bytes = iog.readFileAllocHandle(gpa, file, 4 * 1024 * 1024) catch |err| return .{ .unread = pi_drift.unreadOf(err) };
        defer gpa.free(bytes);
        var digest: [32]u8 = undefined;
        std.crypto.hash.sha2.Sha256.hash(bytes, &digest, .{});
        return .{ .digest = std.fmt.bytesToHex(digest, .lower) };
    }
};

// ---------------------------------------------------------------------------
// Tests: synthetic profiles over an in-memory file system.
// ---------------------------------------------------------------------------

const MemFs = struct {
    const Entry = struct { path: []const u8, dir: bool = false, content: []const u8 = "", unreadable: bool = false };
    entries: []const Entry,
    /// Calls of the three hooks that touch a file or a folder, for the tests that count them.
    hashes: usize = 0,
    reads: usize = 0,
    lists: usize = 0,

    fn fs(self: *MemFs) Fs {
        return .{ .context = self, .kind_fn = kind, .list_fn = list, .hash_fn = hash, .read_fn = read };
    }

    fn read(context: *anyopaque, alloc: Allocator, path: []const u8, max: usize) Allocator.Error!Loaded {
        const self: *MemFs = @ptrCast(@alignCast(context));
        self.reads += 1;
        const e = self.find(path) orelse return .{ .unread = .not_found };
        if (e.unreadable) return .{ .unread = .access_denied };
        if (e.dir) return .{ .unread = .other };
        if (e.content.len > max) return .{ .unread = .too_large };
        return .{ .bytes = try alloc.dupe(u8, e.content) };
    }

    /// True when the two paths name the same entry. The in-memory file
    /// system spells its paths with `/`, but the product builds a path with
    /// `std.fs.path.join`, which uses `\` on Windows: a backslash is a
    /// separator there just as it is on the real file system.
    fn samePath(a: []const u8, b: []const u8) bool {
        if (a.len != b.len) return false;
        for (a, b) |x, y| {
            const nx = if (x == '\\') '/' else x;
            const ny = if (y == '\\') '/' else y;
            if (nx != ny) return false;
        }
        return true;
    }

    fn find(self: *MemFs, path: []const u8) ?Entry {
        for (self.entries) |e| if (samePath(e.path, path)) return e;
        return null;
    }

    fn kind(context: *anyopaque, path: []const u8) PathKind {
        const self: *MemFs = @ptrCast(@alignCast(context));
        const e = self.find(path) orelse return .none;
        return if (e.dir) .dir else .file;
    }

    fn list(context: *anyopaque, alloc: Allocator, path: []const u8) Allocator.Error![][]u8 {
        const self: *MemFs = @ptrCast(@alignCast(context));
        self.lists += 1;
        var names: std.ArrayList([]u8) = .empty;
        errdefer {
            for (names.items) |n| alloc.free(n);
            names.deinit(alloc);
        }
        for (self.entries) |e| {
            if (e.path.len <= path.len + 1) continue;
            if (!samePath(e.path[0..path.len], path)) continue;
            const sep = e.path[path.len];
            if (sep != '/' and sep != '\\') continue;
            const rest = e.path[path.len + 1 ..];
            if (std.mem.indexOfScalar(u8, rest, '/') != null) continue;
            if (std.mem.indexOfScalar(u8, rest, '\\') != null) continue;
            const copy = try alloc.dupe(u8, rest);
            errdefer alloc.free(copy);
            try names.append(alloc, copy);
        }
        return names.toOwnedSlice(alloc);
    }

    fn hash(context: *anyopaque, path: []const u8) Hashed {
        const self: *MemFs = @ptrCast(@alignCast(context));
        self.hashes += 1;
        const e = self.find(path) orelse return .{ .unread = .not_found };
        if (e.unreadable) return .{ .unread = .access_denied };
        var digest: [32]u8 = undefined;
        std.crypto.hash.sha2.Sha256.hash(e.content, &digest, .{});
        return .{ .digest = std.fmt.bytesToHex(digest, .lower) };
    }
};

test "P27 a profile installs the owner's pi-worktree package when its extension would load" {
    const alloc = std.testing.allocator;
    // The captured manifest of the installed package (`pi_profile.zig`'s
    // all-twelve fixture): an extension and a skills directory.
    const manifest = "{\"name\":\"pi-worktree\",\"version\":\"1.3.3\",\"pi\":{\"extensions\":[\"./extensions/worktree.ts\"],\"skills\":[\"./skills\"]}}";
    const entries = [_]MemFs.Entry{
        .{ .path = "/p/npm", .dir = true },
        .{ .path = "/p/npm/node_modules", .dir = true },
        .{ .path = "/p/npm/node_modules/pi-worktree", .dir = true },
        .{ .path = "/p/npm/node_modules/pi-worktree/package.json", .content = manifest },
    };
    var mem: MemFs = .{ .entries = &entries };
    var profile = try loadProfile(alloc, "{\"packages\":[\"npm:pi-worktree\"]}", &mem);
    defer profile.deinit();
    try std.testing.expectEqual(@as(usize, 1), profile.packages.len);
    try std.testing.expect(commandPackageEnabled(&profile, "pi-worktree", .{}));
    // A package that is not selected is not installed, and neither is a name
    // that only looks like it.
    try std.testing.expect(!commandPackageEnabled(&profile, "pi-web-access", .{}));
    try std.testing.expect(!commandPackageEnabled(&profile, "pi-worktrees", .{}));
    // `--no-extensions` is Pi's switch for loading none of them: the four
    // commands go with the extension.
    try std.testing.expect(!commandPackageEnabled(&profile, "pi-worktree", .{ .no_extensions = true }));

    var empty = try loadProfile(alloc, "{}", &mem);
    defer empty.deinit();
    try std.testing.expectEqual(@as(usize, 0), empty.packages.len);
    try std.testing.expect(!commandPackageEnabled(&empty, "pi-worktree", .{}));

    // A package with no `pi.extensions` registers no command either.
    const bare = "{\"name\":\"pi-worktree\",\"version\":\"1.3.3\"}";
    const bare_entries = [_]MemFs.Entry{
        .{ .path = "/p/npm", .dir = true },
        .{ .path = "/p/npm/node_modules", .dir = true },
        .{ .path = "/p/npm/node_modules/pi-worktree", .dir = true },
        .{ .path = "/p/npm/node_modules/pi-worktree/package.json", .content = bare },
    };
    var bare_mem: MemFs = .{ .entries = &bare_entries };
    var bare_profile = try loadProfile(alloc, "{\"packages\":[\"npm:pi-worktree\"]}", &bare_mem);
    defer bare_profile.deinit();
    try std.testing.expect(!commandPackageEnabled(&bare_profile, "pi-worktree", .{}));
}

test "P17 a profile installs the owner's pi-blackhole package when its extension would load" {
    const alloc = std.testing.allocator;
    // The captured manifest of the installed package (`package.json`): one
    // extension, `./index.ts`.
    const manifest = "{\"name\":\"pi-blackhole\",\"version\":\"0.5.3\",\"pi\":{\"extensions\":[\"./index.ts\"]}}";
    const entries = [_]MemFs.Entry{
        .{ .path = "/p/npm", .dir = true },
        .{ .path = "/p/npm/node_modules", .dir = true },
        .{ .path = "/p/npm/node_modules/pi-blackhole", .dir = true },
        .{ .path = "/p/npm/node_modules/pi-blackhole/package.json", .content = manifest },
    };
    var mem: MemFs = .{ .entries = &entries };
    var profile = try loadProfile(alloc, "{\"packages\":[\"npm:pi-blackhole\"]}", &mem);
    defer profile.deinit();
    try std.testing.expectEqual(@as(usize, 1), profile.packages.len);

    // The extension registers `recall` (`src/tools/recall.ts:414`) and the four
    // commands (`index.ts:61-64`); the profile that loads it publishes both.
    var resolved = try resolve(alloc, &profile, mem.fs(), .{});
    defer resolved.deinit();
    try std.testing.expect(resolved.blackhole);
    try std.testing.expect(!resolved.simplify);
    try std.testing.expect(!resolved.subagents);
    const index = plugin.indexOf("recall") orelse return error.TestUnexpectedResult;
    try std.testing.expect(resolved.set.enabled[index]);

    // `--no-extensions` loads none of them: the tool and the commands go with
    // the extension.
    var off = try resolve(alloc, &profile, mem.fs(), .{ .no_extensions = true });
    defer off.deinit();
    try std.testing.expect(!off.blackhole);
    try std.testing.expect(!off.set.enabled[index]);

    // A profile that does not select the package has neither.
    var empty = try loadProfile(alloc, "{}", &mem);
    defer empty.deinit();
    var none = try resolve(alloc, &empty, mem.fs(), .{});
    defer none.deinit();
    try std.testing.expect(!none.blackhole);
    try std.testing.expect(!none.set.enabled[index]);

    // A package that is selected but declares no `pi.extensions` registers
    // nothing.
    const bare = "{\"name\":\"pi-blackhole\",\"version\":\"0.5.3\"}";
    const bare_entries = [_]MemFs.Entry{
        .{ .path = "/p/npm", .dir = true },
        .{ .path = "/p/npm/node_modules", .dir = true },
        .{ .path = "/p/npm/node_modules/pi-blackhole", .dir = true },
        .{ .path = "/p/npm/node_modules/pi-blackhole/package.json", .content = bare },
    };
    var bare_mem: MemFs = .{ .entries = &bare_entries };
    var bare_profile = try loadProfile(alloc, "{\"packages\":[\"npm:pi-blackhole\"]}", &bare_mem);
    defer bare_profile.deinit();
    var bare_resolved = try resolve(alloc, &bare_profile, bare_mem.fs(), .{});
    defer bare_resolved.deinit();
    try std.testing.expect(!bare_resolved.blackhole);
    try std.testing.expect(!bare_resolved.set.enabled[index]);
}

test "P25 a profile installs the owner's pi-simplify package when its extension would load" {
    const alloc = std.testing.allocator;
    // The captured manifest of the installed package (`pi_profile.zig`'s
    // all-twelve fixture): one extension, `dist/index.js`.
    const manifest = "{\"name\":\"pi-simplify\",\"version\":\"0.2.3\",\"pi\":{\"extensions\":[\"dist/index.js\"]}}";
    const entries = [_]MemFs.Entry{
        .{ .path = "/p/npm", .dir = true },
        .{ .path = "/p/npm/node_modules", .dir = true },
        .{ .path = "/p/npm/node_modules/pi-simplify", .dir = true },
        .{ .path = "/p/npm/node_modules/pi-simplify/package.json", .content = manifest },
    };
    var mem: MemFs = .{ .entries = &entries };
    var profile = try loadProfile(alloc, "{\"packages\":[\"npm:pi-simplify\"]}", &mem);
    defer profile.deinit();
    try std.testing.expectEqual(@as(usize, 1), profile.packages.len);

    // The profile loads the package that registers `/simplify` (`src/index.ts:8-13`), and only
    // that one of the owner's command packages.
    var resolved = try resolve(alloc, &profile, mem.fs(), .{});
    defer resolved.deinit();
    try std.testing.expect(resolved.simplify);
    try std.testing.expect(!resolved.plan);
    try std.testing.expect(!resolved.undo);
    try std.testing.expect(!resolved.apply_patch);

    // `--no-extensions` is Pi's switch for loading none of them: the command goes with the
    // extension.
    var off = try resolve(alloc, &profile, mem.fs(), .{ .no_extensions = true });
    defer off.deinit();
    try std.testing.expect(!off.simplify);

    // A profile that does not select the package has no such command.
    var empty = try loadProfile(alloc, "{}", &mem);
    defer empty.deinit();
    var none = try resolve(alloc, &empty, mem.fs(), .{});
    defer none.deinit();
    try std.testing.expect(!none.simplify);

    // A package that is selected but declares no `pi.extensions` registers nothing.
    const bare = "{\"name\":\"pi-simplify\",\"version\":\"0.2.3\"}";
    const bare_entries = [_]MemFs.Entry{
        .{ .path = "/p/npm", .dir = true },
        .{ .path = "/p/npm/node_modules", .dir = true },
        .{ .path = "/p/npm/node_modules/pi-simplify", .dir = true },
        .{ .path = "/p/npm/node_modules/pi-simplify/package.json", .content = bare },
    };
    var bare_mem: MemFs = .{ .entries = &bare_entries };
    var bare_profile = try loadProfile(alloc, "{\"packages\":[\"npm:pi-simplify\"]}", &bare_mem);
    defer bare_profile.deinit();
    var bare_resolved = try resolve(alloc, &bare_profile, bare_mem.fs(), .{});
    defer bare_resolved.deinit();
    try std.testing.expect(!bare_resolved.simplify);
}

const test_handler = plugin.table[0].handler;
const test_content = "// synthetic extension source\n";

fn testSpecs(sha_hex: []const u8) [2]plugin.Spec {
    return .{
        .{ .name = "direct_tool", .label = "D", .description = "d", .schema_json = "{}", .ext = .{ .file = .{ .name = "web.ts", .sha256_hex = sha_hex } }, .plan = false, .network = true, .handler = test_handler },
        .{ .name = "package_tool", .label = "P", .description = "p", .schema_json = "{}", .ext = .{ .package = "pi-web-access" }, .plan = false, .network = false, .handler = test_handler },
    };
}

fn loadProfile(alloc: Allocator, settings: []const u8, mem: *MemFs) !pi_profile.Profile {
    const Reader = struct {
        mem: *MemFs,
        fn read(context: *anyopaque, a: Allocator, path: []const u8, max: usize) pi_profile.ReadError!?[]u8 {
            const self: *@This() = @ptrCast(@alignCast(context));
            const e = self.mem.find(path) orelse return null;
            if (e.content.len > max) return error.TooLarge;
            return try a.dupe(u8, e.content);
        }
    };
    var reader: Reader = .{ .mem = mem };
    return pi_profile.prepare(alloc, .{ .profile_dir = "/p", .home_dir = "/h", .project_dir = "/w", .settings_json = settings }, .{ .context = &reader, .readFn = Reader.read });
}

fn digestOf(content: []const u8) [64]u8 {
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(content, &digest, .{});
    return std.fmt.bytesToHex(digest, .lower);
}

test "PROVCFG the profile's provider extension registers the provider pz ships natively" {
    const alloc = std.testing.allocator;
    var mem: MemFs = .{ .entries = &.{
        .{ .path = "/p/extensions", .dir = true },
        .{ .path = "/p/extensions/provider-nvidia-nim.ts", .content = "// the owner's extension\n" },
        .{ .path = "/p/extensions/todo.ts", .content = test_content },
    } };
    var profile = try loadProfile(alloc, "{}", &mem);
    defer profile.deinit();

    var resolved = try extProviders(alloc, &profile, mem.fs(), .{});
    defer resolved.deinit();
    // The provider the extension registers, and only that one.
    try std.testing.expectEqual(@as(usize, 1), resolved.ext_providers.items.len);
    try std.testing.expectEqualStrings("nvidia", resolved.ext_providers.items[0]);
    try std.testing.expect(resolved.hasExtProvider("nvidia"));
    try std.testing.expect(!resolved.hasExtProvider("ollama-cloud"));
}

test "P23 publication: the pi-web-access package publishes its four tools, and nothing else does" {
    const alloc = std.testing.allocator;
    var mem: MemFs = .{ .entries = &.{
        .{ .path = "/p/npm/node_modules/pi-web-access/package.json", .content = "{\"name\":\"pi-web-access\",\"version\":\"0.33.0\",\"pi\":{\"extensions\":[\"./dist\"]}}" },
        .{ .path = "/p/npm/node_modules/pi-web-access/dist/index.ts", .content = "pkg" },
    } };
    const package_settings = "{\"packages\":[\"npm:pi-web-access\"]}";

    // The profile loads the package: its four tools are enabled, in the
    // inventory's order, and no other native tool is.
    {
        var profile = try loadProfile(alloc, package_settings, &mem);
        defer profile.deinit();
        var resolved = try resolve(alloc, &profile, mem.fs(), .{});
        defer resolved.deinit();
        for (plugin.web_access.tool_names) |name| {
            const at = plugin.indexOf(name) orelse return error.TestUnexpectedResult;
            try std.testing.expect(resolved.set.enabled[at]);
        }
        for (plugin.table, resolved.set.enabled) |spec, on| {
            if (plugin.matchesPackage(spec, plugin.web_access.package_name)) continue;
            try std.testing.expect(!on);
        }
    }
    // A profile without the package publishes none of them.
    {
        var profile = try loadProfile(alloc, "{}", &mem);
        defer profile.deinit();
        var resolved = try resolve(alloc, &profile, mem.fs(), .{});
        defer resolved.deinit();
        for (plugin.web_access.tool_names) |name| {
            const at = plugin.indexOf(name) orelse return error.TestUnexpectedResult;
            try std.testing.expect(!resolved.set.enabled[at]);
        }
    }
    // `--no-extensions` switches the package off as well.
    {
        var profile = try loadProfile(alloc, package_settings, &mem);
        defer profile.deinit();
        var resolved = try resolve(alloc, &profile, mem.fs(), .{ .no_extensions = true });
        defer resolved.deinit();
        for (plugin.web_access.tool_names) |name| {
            const at = plugin.indexOf(name) orelse return error.TestUnexpectedResult;
            try std.testing.expect(!resolved.set.enabled[at]);
        }
    }
    // `--offline` keeps the tool that reads the session and drops the three
    // that would open a connection.
    {
        var profile = try loadProfile(alloc, package_settings, &mem);
        defer profile.deinit();
        var resolved = try resolve(alloc, &profile, mem.fs(), .{ .offline = true });
        defer resolved.deinit();
        for (plugin.web_access.tool_names) |name| {
            const at = plugin.indexOf(name) orelse return error.TestUnexpectedResult;
            const spec = plugin.table[at];
            try std.testing.expectEqual(!spec.network, resolved.set.enabled[at]);
        }
    }
}

test "P05-MEMORY the memory.ts extension publishes the memory tool, and only when it loads" {
    const alloc = std.testing.allocator;
    {
        var mem: MemFs = .{ .entries = &.{
            .{ .path = "/p/extensions", .dir = true },
            .{ .path = "/p/extensions/memory.ts", .content = "// the owner's memory extension\n" },
        } };
        var profile = try loadProfile(alloc, "{}", &mem);
        defer profile.deinit();
        var resolved = try resolve(alloc, &profile, mem.fs(), .{});
        defer resolved.deinit();
        try std.testing.expect(resolved.memory);
        const at = plugin.indexOf(plugin.memory.name) orelse return error.TestUnexpectedResult;
        try std.testing.expect(resolved.set.enabled[at]);
        // The extension registers one tool; no other native tool rides on it.
        for (plugin.table, resolved.set.enabled) |spec, on| {
            if (!std.mem.eql(u8, spec.name, plugin.memory.name)) try std.testing.expect(!on);
        }
        // `--no-extensions` switches the file off with every other extension.
        var off = try resolve(alloc, &profile, mem.fs(), .{ .no_extensions = true });
        defer off.deinit();
        try std.testing.expect(!off.memory);
        try std.testing.expect(!off.set.enabled[at]);
    }
    {
        // A different file is not the extension: the captured identity is the
        // basename, the way `sleep_time.ts` is matched.
        var other: MemFs = .{ .entries = &.{
            .{ .path = "/p/extensions", .dir = true },
            .{ .path = "/p/extensions/memory2.ts", .content = "x" },
        } };
        var profile = try loadProfile(alloc, "{}", &other);
        defer profile.deinit();
        var resolved = try resolve(alloc, &profile, other.fs(), .{});
        defer resolved.deinit();
        try std.testing.expect(!resolved.memory);
        try std.testing.expect(!resolved.set.enabled[plugin.indexOf(plugin.memory.name).?]);
    }
}

test "P04 a profile with the laguna-sampling.ts extension activates the rule, and only then" {
    const alloc = std.testing.allocator;
    var mem: MemFs = .{ .entries = &.{
        .{ .path = "/p/extensions", .dir = true },
        .{ .path = "/p/extensions/laguna-sampling.ts", .content = "// the owner's extension\n" },
    } };
    var profile = try loadProfile(alloc, "{}", &mem);
    defer profile.deinit();
    var resolved = try extProviders(alloc, &profile, mem.fs(), .{});
    defer resolved.deinit();
    try std.testing.expect(resolved.laguna_sampling);

    // Pi's switch loads no extension at all.
    var off = try extProviders(alloc, &profile, mem.fs(), .{ .no_extensions = true });
    defer off.deinit();
    try std.testing.expect(!off.laguna_sampling);

    // Another extension file is not the rule: the captured inventory names the
    // file, so the name is the whole identity.
    var other: MemFs = .{ .entries = &.{
        .{ .path = "/p/extensions", .dir = true },
        .{ .path = "/p/extensions/other.ts", .content = "x" },
    } };
    var other_profile = try loadProfile(alloc, "{}", &other);
    defer other_profile.deinit();
    var none = try extProviders(alloc, &other_profile, other.fs(), .{});
    defer none.deinit();
    try std.testing.expect(!none.laguna_sampling);
}

test "PROVCFG a profile without the provider extension registers no provider" {
    const alloc = std.testing.allocator;
    var mem: MemFs = .{ .entries = &.{
        .{ .path = "/p/extensions", .dir = true },
        .{ .path = "/p/extensions/todo.ts", .content = test_content },
    } };
    var profile = try loadProfile(alloc, "{}", &mem);
    defer profile.deinit();

    var resolved = try extProviders(alloc, &profile, mem.fs(), .{});
    defer resolved.deinit();
    try std.testing.expectEqual(@as(usize, 0), resolved.ext_providers.items.len);

    // `--no-extensions` disables loading, so no provider either.
    var off = try extProviders(alloc, &profile, mem.fs(), .{ .no_extensions = true });
    defer off.deinit();
    try std.testing.expectEqual(@as(usize, 0), off.ext_providers.items.len);
}

test "P16 profile enables a direct extension file found in the profile extensions directory" {    const alloc = std.testing.allocator;
    const sha = digestOf(test_content);
    var mem: MemFs = .{ .entries = &.{ .{ .path = "/p/extensions", .dir = true }, .{ .path = "/p/extensions/web.ts", .content = test_content }, .{ .path = "/p/extensions/other.ts", .content = "x" } } };
    var profile = try loadProfile(alloc, "{}", &mem);
    defer profile.deinit();
    const specs = testSpecs(&sha);
    var enabled: [2]bool = @splat(false);
    var out: Resolved = .{ .alloc = alloc };
    defer out.deinit();
    try resolveInto(alloc, &specs, &enabled, &out, &profile, mem.fs(), .{});
    try std.testing.expectEqualSlices(bool, &.{ true, false }, &enabled);
    // other.ts has no native port, so the directory stays pending; the
    // matched file is reported on its own.
    try std.testing.expect(!out.isActivated("/p/extensions"));
    try std.testing.expectEqual(@as(usize, 1), out.native_files.items.len);
    try std.testing.expectEqualStrings("/p/extensions/web.ts", out.native_files.items[0]);
}

test "P16 an extensions directory is native only when every extension Pi would load from it is" {
    const alloc = std.testing.allocator;
    const sha = digestOf(test_content);
    const specs = testSpecs(&sha);
    const Case = struct { entries: []const MemFs.Entry, native: bool };
    const cases = [_]Case{
        .{ .native = true, .entries = &.{ .{ .path = "/p/extensions", .dir = true }, .{ .path = "/p/extensions/web.ts", .content = test_content } } },
        // Pi loads only *.ts and *.js files: a README does not count.
        .{ .native = true, .entries = &.{ .{ .path = "/p/extensions", .dir = true }, .{ .path = "/p/extensions/web.ts", .content = test_content }, .{ .path = "/p/extensions/README.md", .content = "x" } } },
        .{ .native = false, .entries = &.{ .{ .path = "/p/extensions", .dir = true }, .{ .path = "/p/extensions/web.ts", .content = test_content }, .{ .path = "/p/extensions/gh.js", .content = "x" } } },
        // A subdirectory with an entry point is an extension of its own.
        .{ .native = false, .entries = &.{ .{ .path = "/p/extensions", .dir = true }, .{ .path = "/p/extensions/web.ts", .content = test_content }, .{ .path = "/p/extensions/memory", .dir = true }, .{ .path = "/p/extensions/memory/index.ts", .content = "x" } } },
        .{ .native = false, .entries = &.{ .{ .path = "/p/extensions", .dir = true }, .{ .path = "/p/extensions/web.ts", .content = test_content }, .{ .path = "/p/extensions/sub", .dir = true }, .{ .path = "/p/extensions/sub/package.json", .content = "{}" } } },
        // A subdirectory without an entry point is not loaded.
        .{ .native = true, .entries = &.{ .{ .path = "/p/extensions", .dir = true }, .{ .path = "/p/extensions/web.ts", .content = test_content }, .{ .path = "/p/extensions/notes", .dir = true }, .{ .path = "/p/extensions/notes/a.md", .content = "x" } } },
    };
    for (cases) |case| {
        var mem: MemFs = .{ .entries = case.entries };
        var profile = try loadProfile(alloc, "{}", &mem);
        defer profile.deinit();
        var enabled: [2]bool = @splat(false);
        var out: Resolved = .{ .alloc = alloc };
        defer out.deinit();
        try resolveInto(alloc, &specs, &enabled, &out, &profile, mem.fs(), .{});
        try std.testing.expect(enabled[0]);
        try std.testing.expectEqual(case.native, out.isActivated("/p/extensions"));
    }
}

test "P16 a package without a native port stays pending" {
    const alloc = std.testing.allocator;
    const sha = digestOf(test_content);
    var mem: MemFs = .{ .entries = &.{
        .{ .path = "/p/npm/node_modules/pi-plan/package.json", .content = "{\"name\":\"pi-plan\",\"version\":\"1.0.0\",\"pi\":{\"extensions\":[\"./ext/index.ts\"]}}" },
        .{ .path = "/p/npm/node_modules/pi-plan/ext/index.ts", .content = "plan" },
        .{ .path = "/p/npm/node_modules/pi-web-access/package.json", .content = "{\"name\":\"pi-web-access\",\"version\":\"1.0.0\",\"pi\":{\"extensions\":[\"./ext/index.ts\"]}}" },
        .{ .path = "/p/npm/node_modules/pi-web-access/ext/index.ts", .content = "pkg" },
    } };
    var profile = try loadProfile(alloc, "{\"packages\":[\"npm:pi-plan\",\"npm:pi-web-access\"]}", &mem);
    defer profile.deinit();
    const specs = testSpecs(&sha);
    var enabled: [2]bool = @splat(false);
    var out: Resolved = .{ .alloc = alloc };
    defer out.deinit();
    try resolveInto(alloc, &specs, &enabled, &out, &profile, mem.fs(), .{});
    try std.testing.expectEqualSlices(bool, &.{ false, true }, &enabled);
    var plan_seen = false;
    var web_seen = false;
    for (profile.resources) |resource| {
        if (resource.kind != .extensions) continue;
        if (std.mem.indexOf(u8, resource.root, "pi-plan") != null) {
            plan_seen = true;
            try std.testing.expect(!out.isActivated(resource.path));
        }
        if (std.mem.indexOf(u8, resource.root, "pi-web-access") != null) {
            web_seen = true;
            try std.testing.expect(out.isActivated(resource.path));
        }
    }
    try std.testing.expect(plan_seen and web_seen);
}

test "P20 a profile with the pi-subagents package enables the subagent and bg_wait tools" {
    const alloc = std.testing.allocator;
    var mem: MemFs = .{ .entries = &.{
        .{ .path = "/p/npm/node_modules/pi-subagents/package.json", .content = "{\"name\":\"pi-subagents\",\"version\":\"0.73.1\",\"pi\":{\"extensions\":[\"./index.js\"]}}" },
        .{ .path = "/p/npm/node_modules/pi-subagents/index.js", .content = "subagents" },
    } };
    var profile = try loadProfile(alloc, "{\"packages\":[\"npm:pi-subagents\"]}", &mem);
    defer profile.deinit();

    var resolved = try resolve(alloc, &profile, mem.fs(), .{});
    defer resolved.deinit();
    // The package is loaded, so its two tools are enabled.
    try std.testing.expect(resolved.subagents);
    const subagent_at = plugin.indexOf("subagent") orelse return error.TestUnexpectedResult;
    const bg_wait_at = plugin.indexOf("bg_wait") orelse return error.TestUnexpectedResult;
    try std.testing.expect(resolved.set.enabled[subagent_at]);
    try std.testing.expect(resolved.set.enabled[bg_wait_at]);
    // The package's extension resource stays pending: pz cannot run a
    // TypeScript extension, even though both its tools and its nineteen
    // commands are native (`app/subagents_cmds.zig`).
    var seen = false;
    for (profile.resources) |resource| {
        if (resource.kind != .extensions) continue;
        if (std.mem.indexOf(u8, resource.root, "pi-subagents") == null) continue;
        seen = true;
        try std.testing.expect(!resolved.isActivated(resource.path));
    }
    try std.testing.expect(seen);
}

test "P20 a profile without the pi-subagents package publishes no subagent tool" {
    const alloc = std.testing.allocator;
    const subagent_at = plugin.indexOf("subagent") orelse return error.TestUnexpectedResult;
    const bg_wait_at = plugin.indexOf("bg_wait") orelse return error.TestUnexpectedResult;
    var mem: MemFs = .{ .entries = &.{
        .{ .path = "/p/npm/node_modules/pi-web-access/package.json", .content = "{\"name\":\"pi-web-access\",\"version\":\"1.0.0\",\"pi\":{\"extensions\":[\"./ext/index.ts\"]}}" },
        .{ .path = "/p/npm/node_modules/pi-web-access/ext/index.ts", .content = "pkg" },
    } };
    var profile = try loadProfile(alloc, "{\"packages\":[\"npm:pi-web-access\"]}", &mem);
    defer profile.deinit();

    var resolved = try resolve(alloc, &profile, mem.fs(), .{});
    defer resolved.deinit();
    try std.testing.expect(!resolved.subagents);
    try std.testing.expect(!resolved.set.enabled[subagent_at]);
    try std.testing.expect(!resolved.set.enabled[bg_wait_at]);

    // `--no-extensions` switches the tools off as well.
    var off = try resolve(alloc, &profile, mem.fs(), .{ .no_extensions = true });
    defer off.deinit();
    try std.testing.expect(!off.subagents);
    try std.testing.expect(!off.set.enabled[subagent_at]);
    try std.testing.expect(!off.set.enabled[bg_wait_at]);
}

// P20 part B: the nineteen commands of the package come from the same
// extension as its two tools, so they exist exactly when the package would
// load, and a run outside Pi has none of them.
test "P20B the package's commands are published exactly when its extension would load" {
    const alloc = std.testing.allocator;
    var mem: MemFs = .{ .entries = &.{
        .{ .path = "/p/npm/node_modules/pi-subagents/package.json", .content = "{\"name\":\"pi-subagents\",\"version\":\"0.73.1\",\"pi\":{\"extensions\":[\"./index.js\"]}}" },
        .{ .path = "/p/npm/node_modules/pi-subagents/index.js", .content = "subagents" },
    } };
    var profile = try loadProfile(alloc, "{\"packages\":[\"npm:pi-subagents\"]}", &mem);
    defer profile.deinit();

    var resolved = try resolve(alloc, &profile, mem.fs(), .{});
    defer resolved.deinit();
    try std.testing.expect(resolved.subagents);
    try std.testing.expectEqual(
        subagents_cmds.Availability.native,
        subagents_cmds.availabilityFor(true, resolved.subagents),
    );

    // `--no-extensions` loads no extension, so the commands go with the tools.
    var off = try resolve(alloc, &profile, mem.fs(), .{ .no_extensions = true });
    defer off.deinit();
    try std.testing.expect(!off.subagents);
    try std.testing.expectEqual(
        subagents_cmds.Availability.absent,
        subagents_cmds.availabilityFor(true, off.subagents),
    );

    // A run outside Pi has no profile and no extension commands.
    try std.testing.expectEqual(subagents_cmds.Availability.absent, subagents_cmds.availabilityFor(false, true));
    try std.testing.expectEqual(subagents_cmds.Availability.absent, subagents_cmds.availabilityFor(false, false));

    // A profile that installs another package publishes none of them.
    var other: MemFs = .{ .entries = &.{
        .{ .path = "/p/npm/node_modules/pi-web-access/package.json", .content = "{\"name\":\"pi-web-access\",\"version\":\"1.0.0\",\"pi\":{\"extensions\":[\"./ext/index.ts\"]}}" },
        .{ .path = "/p/npm/node_modules/pi-web-access/ext/index.ts", .content = "pkg" },
    } };
    var other_profile = try loadProfile(alloc, "{\"packages\":[\"npm:pi-web-access\"]}", &other);
    defer other_profile.deinit();
    var other_resolved = try resolve(alloc, &other_profile, other.fs(), .{});
    defer other_resolved.deinit();
    try std.testing.expect(!other_resolved.subagents);
    try std.testing.expectEqual(
        subagents_cmds.Availability.absent,
        subagents_cmds.availabilityFor(true, other_resolved.subagents),
    );
}

test "P16 profile takes a same-named extension file with other bytes for the extension, and lists it" {
    const alloc = std.testing.allocator;
    var mem: MemFs = .{ .entries = &.{ .{ .path = "/p/extensions", .dir = true }, .{ .path = "/p/extensions/web.ts", .content = "different source" } } };
    var profile = try loadProfile(alloc, "{}", &mem);
    defer profile.deinit();
    const sha = digestOf(test_content);
    const specs = testSpecs(&sha);
    var enabled: [2]bool = @splat(false);
    var out: Resolved = .{ .alloc = alloc };
    defer out.deinit();
    try resolveInto(alloc, &specs, &enabled, &out, &profile, mem.fs(), .{});
    // The tool of the file is on; the second spec belongs to a package the profile does not load.
    try std.testing.expectEqualSlices(bool, &.{ true, false }, &enabled);
    try std.testing.expect(out.isActivated("/p/extensions"));
    try std.testing.expectEqual(@as(usize, 1), out.drift.items.len);
}

test "P16 profile enables an explicitly listed extension file and a declared package" {
    const alloc = std.testing.allocator;
    const sha = digestOf(test_content);
    var mem: MemFs = .{ .entries = &.{
        .{ .path = "/p/custom", .dir = true },
        .{ .path = "/p/custom/web.ts", .content = test_content },
        .{ .path = "/p/npm/node_modules/pi-web-access/package.json", .content = "{\"name\":\"pi-web-access\",\"version\":\"1.0.0\",\"pi\":{\"extensions\":[\"./ext/index.ts\"]}}" },
        .{ .path = "/p/npm/node_modules/pi-web-access/ext/index.ts", .content = "pkg" },
    } };
    const specs = testSpecs(&sha);
    {
        var profile = try loadProfile(alloc, "{\"extensions\":[\"custom/web.ts\"]}", &mem);
        defer profile.deinit();
        var enabled: [2]bool = @splat(false);
        var out: Resolved = .{ .alloc = alloc };
        defer out.deinit();
        try resolveInto(alloc, &specs, &enabled, &out, &profile, mem.fs(), .{});
        try std.testing.expectEqualSlices(bool, &.{ true, false }, &enabled);
        try std.testing.expect(out.isActivated("/p/custom/web.ts"));
    }
    {
        var profile = try loadProfile(alloc, "{\"packages\":[\"npm:pi-web-access@1.0.0\"]}", &mem);
        defer profile.deinit();
        var enabled: [2]bool = @splat(false);
        var out: Resolved = .{ .alloc = alloc };
        defer out.deinit();
        try resolveInto(alloc, &specs, &enabled, &out, &profile, mem.fs(), .{});
        try std.testing.expectEqualSlices(bool, &.{ false, true }, &enabled);
    }
    {
        // A package filtered to no extensions contributes nothing.
        var profile = try loadProfile(alloc, "{\"packages\":[{\"source\":\"npm:pi-web-access\",\"extensions\":[]}]}", &mem);
        defer profile.deinit();
        var enabled: [2]bool = @splat(false);
        var out: Resolved = .{ .alloc = alloc };
        defer out.deinit();
        try resolveInto(alloc, &specs, &enabled, &out, &profile, mem.fs(), .{});
        try std.testing.expectEqualSlices(bool, &.{ false, false }, &enabled);
    }
}

test "P16 profile flags turn plugin tools off" {
    const alloc = std.testing.allocator;
    const sha = digestOf(test_content);
    var mem: MemFs = .{ .entries = &.{
        .{ .path = "/p/extensions", .dir = true },
        .{ .path = "/p/extensions/web.ts", .content = test_content },
        .{ .path = "/p/npm/node_modules/pi-web-access/package.json", .content = "{\"name\":\"pi-web-access\",\"version\":\"1.0.0\",\"pi\":{\"extensions\":[\"ext\"]}}" },
    } };
    var profile = try loadProfile(alloc, "{\"packages\":[\"npm:pi-web-access\"]}", &mem);
    defer profile.deinit();
    const specs = testSpecs(&sha);
    const cases = [_]struct { flags: Flags, want: [2]bool }{
        .{ .flags = .{}, .want = .{ true, true } },
        .{ .flags = .{ .no_extensions = true }, .want = .{ false, false } },
        // Offline removes the tool that opens connections, not the offline-safe one.
        .{ .flags = .{ .offline = true }, .want = .{ false, true } },
    };
    for (cases) |case| {
        var enabled: [2]bool = @splat(false);
        var out: Resolved = .{ .alloc = alloc };
        defer out.deinit();
        try resolveInto(alloc, &specs, &enabled, &out, &profile, mem.fs(), case.flags);
        try std.testing.expectEqualSlices(bool, &case.want, &enabled);
    }
}

test "BMCP the loaded local extension files follow the profile's extension selection" {
    const alloc = std.testing.allocator;
    var mem: MemFs = .{ .entries = &.{
        .{ .path = "/p/extensions", .dir = true },
        .{ .path = "/p/extensions/datetime.ts", .content = "// datetime\n" },
        .{ .path = "/p/extensions/gh.ts", .content = "// gh\n" },
        .{ .path = "/p/custom", .dir = true },
        .{ .path = "/p/custom/hn.ts", .content = "// hn, selected by settings\n" },
        .{ .path = "/p/npm/node_modules/local-ext/package.json", .content = "{\"name\":\"local-ext\",\"version\":\"1.0.0\",\"pi\":{\"extensions\":[\"extensions\"]}}" },
        .{ .path = "/p/npm/node_modules/local-ext/extensions", .dir = true },
        .{ .path = "/p/npm/node_modules/local-ext/extensions/mmx.ts", .content = "// mmx, package extension\n" },
        .{ .path = "/p/npm/node_modules/filtered-ext/package.json", .content = "{\"name\":\"filtered-ext\",\"version\":\"1.0.0\",\"pi\":{\"extensions\":[\"extensions\"]}}" },
        .{ .path = "/p/npm/node_modules/filtered-ext/extensions", .dir = true },
        .{ .path = "/p/npm/node_modules/filtered-ext/extensions/reddit.ts", .content = "// reddit, filtered out by settings\n" },
    } };
    {
        var profile = try loadProfile(alloc, "{\"extensions\":[\"custom/hn.ts\"],\"packages\":[\"npm:local-ext\",{\"source\":\"npm:filtered-ext\",\"extensions\":[]}]}", &mem);
        defer profile.deinit();
        // The profile's own extensions directory.
        try std.testing.expect(try loadsLocalExtension(alloc, &profile, mem.fs(), .{}, "datetime.ts"));
        try std.testing.expect(try loadsLocalExtension(alloc, &profile, mem.fs(), .{}, "gh.ts"));
        // A file the settings' `extensions` list selects.
        try std.testing.expect(try loadsLocalExtension(alloc, &profile, mem.fs(), .{}, "hn.ts"));
        // A package's extension that survived its filters.
        try std.testing.expect(try loadsLocalExtension(alloc, &profile, mem.fs(), .{}, "mmx.ts"));
        // A package extension filtered out by `extensions: []` is not loaded.
        try std.testing.expect(!try loadsLocalExtension(alloc, &profile, mem.fs(), .{}, "reddit.ts"));
        // A file nobody selected is not loaded.
        try std.testing.expect(!try loadsLocalExtension(alloc, &profile, mem.fs(), .{}, "mmx.ts.bak"));
        // `--no-extensions` loads nothing, whatever the selection says.
        try std.testing.expect(!try loadsLocalExtension(alloc, &profile, mem.fs(), .{ .no_extensions = true }, "datetime.ts"));
    }
    {
        // Without the settings entry, the file outside the profile's
        // `extensions` directory is not loaded.
        var profile = try loadProfile(alloc, "{}", &mem);
        defer profile.deinit();
        try std.testing.expect(!try loadsLocalExtension(alloc, &profile, mem.fs(), .{}, "hn.ts"));
        try std.testing.expect(try loadsLocalExtension(alloc, &profile, mem.fs(), .{}, "datetime.ts"));
    }
    {
        // A directory that carries the name is a directory extension of its
        // own, not the file the row maps.
        var dir_mem: MemFs = .{ .entries = &.{
            .{ .path = "/p/extensions", .dir = true },
            .{ .path = "/p/extensions/datetime.ts", .dir = true },
            .{ .path = "/p/extensions/datetime.ts/index.ts", .content = "// a directory extension\n" },
        } };
        var profile = try loadProfile(alloc, "{}", &dir_mem);
        defer profile.deinit();
        try std.testing.expect(!try loadsLocalExtension(alloc, &profile, dir_mem.fs(), .{}, "datetime.ts"));
    }
    {
        // Directory extensions match only when they carry an entry point
        // (`package.json`, `index.ts` or `index.js`) and respect `--no-extensions`.
        var dir_mem: MemFs = .{ .entries = &.{
            .{ .path = "/p/extensions", .dir = true },
            .{ .path = "/p/extensions/currency", .dir = true },
            .{ .path = "/p/extensions/currency/index.ts", .content = "// currency extension\n" },
            .{ .path = "/p/extensions/empty_ext", .dir = true },
            .{ .path = "/p/extensions/plain_file", .content = "// not a directory\n" },
        } };
        var profile = try loadProfile(alloc, "{}", &dir_mem);
        defer profile.deinit();
        try std.testing.expect(try loadsLocalExtensionDir(alloc, &profile, dir_mem.fs(), .{}, "currency"));
        try std.testing.expect(!try loadsLocalExtensionDir(alloc, &profile, dir_mem.fs(), .{ .no_extensions = true }, "currency"));
        try std.testing.expect(!try loadsLocalExtensionDir(alloc, &profile, dir_mem.fs(), .{}, "empty_ext"));
        try std.testing.expect(!try loadsLocalExtensionDir(alloc, &profile, dir_mem.fs(), .{}, "plain_file"));
    }
}

test "P16 profile resolution releases memory on allocation failure" {
    const alloc = std.testing.allocator;
    const sha = digestOf(test_content);
    var mem: MemFs = .{ .entries = &.{ .{ .path = "/p/extensions", .dir = true }, .{ .path = "/p/extensions/web.ts", .content = test_content } } };
    var profile = try loadProfile(alloc, "{}", &mem);
    defer profile.deinit();
    const specs = testSpecs(&sha);
    var index: usize = 0;
    while (index < 200) : (index += 1) {
        var failing = std.testing.FailingAllocator.init(alloc, .{ .fail_index = index });
        var enabled: [2]bool = @splat(false);
        var out: Resolved = .{ .alloc = failing.allocator() };
        defer out.deinit();
        if (resolveInto(failing.allocator(), &specs, &enabled, &out, &profile, mem.fs(), .{})) |_| {
            try std.testing.expect(!failing.has_induced_failure);
            return;
        } else |err| try std.testing.expectEqual(error.OutOfMemory, err);
    }
    return error.TestUnexpectedResult;
}

test "P16 real file system adapter classifies, lists and hashes" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try iog.makePath(tmp.dir, "extensions");
    try tmp.dir.writeFile(iog.get(), .{ .sub_path = "extensions/web.ts", .data = test_content });
    const root = try iog.realpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(root);
    const dir_path = try std.fmt.allocPrint(alloc, "{s}/extensions", .{root});
    defer alloc.free(dir_path);
    const file_path = try std.fmt.allocPrint(alloc, "{s}/extensions/web.ts", .{root});
    defer alloc.free(file_path);
    const missing = try std.fmt.allocPrint(alloc, "{s}/nope", .{root});
    defer alloc.free(missing);
    const real = SysFs.fs();
    try std.testing.expectEqual(PathKind.dir, real.kind_fn(real.context, dir_path));
    try std.testing.expectEqual(PathKind.file, real.kind_fn(real.context, file_path));
    try std.testing.expectEqual(PathKind.none, real.kind_fn(real.context, missing));
    const names = try real.list_fn(real.context, alloc, dir_path);
    defer {
        for (names) |n| alloc.free(n);
        alloc.free(names);
    }
    try std.testing.expectEqual(@as(usize, 1), names.len);
    try std.testing.expectEqualStrings("web.ts", names[0]);
    const expected = digestOf(test_content);
    try std.testing.expectEqualStrings(&expected, &real.hash_fn(real.context, file_path).digest);

    // D1: a file that gives no bytes says why. (A file the process may not open is not made
    // here: the gate hosts run the suite as an administrator, who may open anything.)
    var rows: std.ArrayList(u8) = .empty;
    defer rows.deinit(alloc);
    const Probe = struct { name: []const u8, path: []const u8, max: usize };
    for ([_]Probe{
        .{ .name = "read", .path = file_path, .max = 1024 },
        .{ .name = "missing", .path = missing, .max = 1024 },
        .{ .name = "larger than the limit", .path = file_path, .max = 4 },
        .{ .name = "relative", .path = "extensions/web.ts", .max = 1024 },
    }) |probe| {
        const loaded = try real.read_fn(real.context, alloc, probe.path, probe.max);
        const what: []const u8 = switch (loaded) {
            .bytes => |bytes| held: {
                alloc.free(bytes);
                break :held "bytes";
            },
            .unread => |why| @tagName(why),
        };
        const row = try std.fmt.allocPrint(alloc, "{s}: {s}\n", .{ probe.name, what });
        defer alloc.free(row);
        try rows.appendSlice(alloc, row);
    }
    const unhashed: []const u8 = switch (real.hash_fn(real.context, missing)) {
        .digest => "digest",
        .unread => |why| @tagName(why),
    };
    try rows.appendSlice(alloc, "hash of the missing file: ");
    try rows.appendSlice(alloc, unhashed);
    try (@import("ohsnap"){}).snap(@src(),
        \\[]u8
        \\  "read: bytes
        \\missing: not_found
        \\larger than the limit: too_large
        \\relative: other
        \\hash of the missing file: not_found"
    ).expectEqual(rows.items);
}

test "D1 unread: a mirrored file that is gone or may not be read is listed with that reason" {
    const alloc = std.testing.allocator;
    const entry_digest = pi_drift.textDigest("entry\n");
    const sources = [_]pi_drift.Pin{
        .{ .name = "provider-hub.ts", .sha256_hex = &entry_digest },
        .{ .name = "catalog.ts", .sha256_hex = &entry_digest },
        .{ .name = "client.ts", .sha256_hex = &entry_digest },
        .{ .name = "activity.ts", .sha256_hex = &entry_digest },
    };
    var mem: MemFs = .{ .entries = &.{
        .{ .path = "/p/extensions", .dir = true },
        // A pinned extension the process may not read.
        .{ .path = "/p/extensions/todo.ts", .content = "x", .unreadable = true },
        // The real Hub entry, in the profile: its sources are read next to it.
        .{ .path = "/p/extensions/provider-hub.ts", .content = "entry\n" },
        .{ .path = "/p/extensions/catalog.ts", .content = "catalog, edited\n" },
        .{ .path = "/p/extensions/client.ts", .content = "client\n", .unreadable = true },
        .{ .path = "/p/extensions/activity.ts", .dir = true },
    } };
    var profile = try loadProfile(alloc, "{}", &mem);
    defer profile.deinit();
    var out: Resolved = .{ .alloc = alloc };
    defer out.deinit();
    var enabled: [builtin_ext.len]bool = @splat(false);
    try resolveInto(alloc, &builtin_ext, &enabled, &out, &profile, mem.fs(), .{});
    out.hub_file = try alloc.dupe(u8, "/p/extensions/provider-hub.ts");
    try hubDrift(alloc, &out, mem.fs(), &sources, "{}");
    std.mem.sort(pi_drift.Drift, out.drift.items, {}, pi_drift.before);
    var rows: std.ArrayList(u8) = .empty;
    defer rows.deinit(alloc);
    for (out.drift.items) |item| {
        // An entry has a digest or a reason, never both and never neither.
        try std.testing.expect((item.actual == null) != (item.unread == null));
        for (item.path) |byte| try rows.append(alloc, if (byte == '\\') '/' else byte);
        try rows.appendSlice(alloc, ": ");
        try rows.appendSlice(alloc, if (item.unread) |why| @tagName(why) else "digest");
        try rows.append(alloc, '\n');
    }
    try (@import("ohsnap"){}).snap(@src(),
        \\[]u8
        \\  "/p/extensions/activity.ts: other
        \\/p/extensions/catalog.ts: digest
        \\/p/extensions/client.ts: access_denied
        \\/p/extensions/todo.ts: access_denied
        \\/src/hub/src/protocol/workflow_schemas.json: not_found
        \\"
    ).expectEqual(rows.items);
}

const todo_source = @embedFile("../core/tools/plugins/todo_installed_source.txt");
const web_source = @embedFile("../core/tools/plugins/web_fetch_installed_source.txt");

test "A3-hub-probe: asking only whether the profile loads the Hub extension reads and hashes no file" {
    // A startup asks this twice before the run resolves the profile (the command line, to
    // prepare the Hub route; the MCP start, when nothing was prepared). The whole resolve
    // reads and hashes every mirrored file each time; the answer is in the file names. (The
    // extension folder is listed twice: as the profile's own, and as one of its resources.)
    const alloc = std.testing.allocator;
    const probe = loadsHub;
    const with = [_]MemFs.Entry{
        .{ .path = "/p/extensions", .dir = true },
        .{ .path = "/p/extensions/todo.ts", .content = todo_source },
        .{ .path = "/p/extensions/provider-hub.ts", .content = "entry\n" },
    };
    const without = [_]MemFs.Entry{
        .{ .path = "/p/extensions", .dir = true },
        .{ .path = "/p/extensions/todo.ts", .content = todo_source },
    };
    const Case = struct { name: []const u8, entries: []const MemFs.Entry, flags: Flags = .{} };
    var rows: std.ArrayList(u8) = .empty;
    defer rows.deinit(alloc);
    for ([_]Case{
        .{ .name = "the Hub extension and todo.ts", .entries = &with },
        .{ .name = "the same, --no-extensions", .entries = &with, .flags = .{ .no_extensions = true } },
        .{ .name = "todo.ts alone", .entries = &without },
    }) |case| {
        var mem: MemFs = .{ .entries = case.entries };
        var profile = try loadProfile(alloc, "{}", &mem);
        defer profile.deinit();
        var whole = try resolve(alloc, &profile, mem.fs(), case.flags);
        const whole_hub = whole.hub;
        whole.deinit();
        const whole_hashes = mem.hashes;
        const whole_reads = mem.reads;
        mem.hashes = 0;
        mem.reads = 0;
        mem.lists = 0;
        const answer = try probe(alloc, &profile, mem.fs(), case.flags);
        const row = try std.fmt.allocPrint(alloc, "{s}: resolve: hub={} hashed={d} read={d}; probe: hub={} hashed={d} read={d} folders listed={d}\n", .{
            case.name, whole_hub, whole_hashes, whole_reads, answer, mem.hashes, mem.reads, mem.lists,
        });
        defer alloc.free(row);
        try rows.appendSlice(alloc, row);
    }
    try (@import("ohsnap"){}).snap(@src(),
        \\[]u8
        \\  "the Hub extension and todo.ts: resolve: hub=true hashed=1 read=9; probe: hub=true hashed=0 read=0 folders listed=2
        \\the same, --no-extensions: resolve: hub=false hashed=0 read=0; probe: hub=false hashed=0 read=0 folders listed=0
        \\todo.ts alone: resolve: hub=false hashed=1 read=0; probe: hub=false hashed=0 read=0 folders listed=2
        \\"
    ).expectEqual(rows.items);
}

test "CA1E todo.ts is pinned by the sha256 of the installed source" {
    const digest = digestOf(todo_source);
    try std.testing.expectEqualStrings(builtin_ext[0].ext.file.sha256_hex, &digest);
}

test "P15 oracle provenance: each pinned source is the one its oracle ran, with the package scope renamed" {
    // The oracles ran `todo.ts` and `web.ts` when they imported from `@mariozechner/`. Pi's
    // packages moved to `@earendil-works/`, and that is the whole difference: two import lines
    // in each file. Putting the old scope back has to give the digest the oracle recorded.
    const alloc = std.testing.allocator;
    const Row = struct { source: []const u8, pin: []const u8, oracle: []const u8 };
    for ([_]Row{
        .{ .source = todo_source, .pin = builtin_ext[0].ext.file.sha256_hex, .oracle = todo_oracle_source_sha256 },
        .{ .source = web_source, .pin = plugin.web_fetch.spec.ext.file.sha256_hex, .oracle = plugin.web_fetch.oracle_source_sha256 },
    }) |row| {
        try std.testing.expectEqualStrings(row.pin, &digestOf(row.source));
        try std.testing.expectEqual(@as(usize, 2), std.mem.count(u8, row.source, "@earendil-works/"));
        const before = try std.mem.replaceOwned(u8, alloc, row.source, "@earendil-works/", "@mariozechner/");
        defer alloc.free(before);
        try std.testing.expectEqualStrings(row.oracle, &digestOf(before));
    }
}

test "P15-oracle-fixtures: both todo oracle fixtures name the todo.ts digest pz records for them" {
    // `todo_oracle_source_sha256` says which `todo.ts` the observations were taken from. The two
    // fixtures say it themselves, so a fixture regenerated from another source has to move the
    // constant with it (`web_fetch_test.zig` holds `web.ts` to the same).
    const alloc = std.testing.allocator;
    var rows: std.ArrayList(u8) = .empty;
    defer rows.deinit(alloc);

    const ArgsFixture = struct { provenance: struct { sources: []const struct { name: []const u8, sha256: []const u8 } } };
    const args_fixture = try std.json.parseFromSlice(ArgsFixture, alloc, @embedFile("../core/tools/todo_args_reference.json"), .{ .ignore_unknown_fields = true });
    defer args_fixture.deinit();
    for (args_fixture.value.provenance.sources) |source| {
        if (!std.mem.eql(u8, source.name, "todo.ts")) continue;
        try rows.appendSlice(alloc, "todo_args_reference.json, provenance.sources: ");
        try rows.appendSlice(alloc, if (std.mem.eql(u8, source.sha256, todo_oracle_source_sha256)) "the recorded digest\n" else "another digest\n");
    }

    const patch_fixture = try std.json.parseFromSlice(std.json.Value, alloc, @embedFile("../core/tools/patch/reference.json"), .{});
    defer patch_fixture.deinit();
    var hashes = patch_fixture.value.object.get("sourceHashes").?.object.iterator();
    while (hashes.next()) |entry| {
        if (!std.mem.endsWith(u8, entry.key_ptr.*, "/extensions/todo.ts")) continue;
        try rows.appendSlice(alloc, "patch/reference.json, sourceHashes: ");
        try rows.appendSlice(alloc, if (std.mem.eql(u8, entry.value_ptr.string, todo_oracle_source_sha256)) "the recorded digest\n" else "another digest\n");
    }

    // One row per fixture: a fixture that stops naming `todo.ts` fails here too.
    try (@import("ohsnap"){}).snap(@src(),
        \\[]u8
        \\  "todo_args_reference.json, provenance.sources: the recorded digest
        \\patch/reference.json, sourceHashes: the recorded digest
        \\"
    ).expectEqual(rows.items);
}

test "CA1E todo.ts enables the todo tools, with the reviewed bytes or with others" {
    const alloc = std.testing.allocator;
    var mem: MemFs = .{ .entries = &.{ .{ .path = "/p/extensions", .dir = true }, .{ .path = "/p/extensions/todo.ts", .content = todo_source } } };
    var profile = try loadProfile(alloc, "{}", &mem);
    defer profile.deinit();
    var resolved = try resolve(alloc, &profile, mem.fs(), .{});
    defer resolved.deinit();
    try std.testing.expect(resolved.todo);
    try std.testing.expect(!resolved.set.any());
    try std.testing.expect(resolved.isActivated("/p/extensions"));
    try std.testing.expectEqual(@as(usize, 1), resolved.native_files.items.len);
    try std.testing.expectEqualStrings("/p/extensions/todo.ts", resolved.native_files.items[0]);
    try std.testing.expectEqual(@as(usize, 0), resolved.drift.items.len);

    var other_mem: MemFs = .{ .entries = &.{ .{ .path = "/p/extensions", .dir = true }, .{ .path = "/p/extensions/todo.ts", .content = "// a different todo extension\n" } } };
    var other_profile = try loadProfile(alloc, "{}", &other_mem);
    defer other_profile.deinit();
    var other = try resolve(alloc, &other_profile, other_mem.fs(), .{});
    defer other.deinit();
    try std.testing.expect(other.todo);
    try std.testing.expect(other.isActivated("/p/extensions"));
    try std.testing.expectEqual(@as(usize, 1), other.drift.items.len);
}

test "CA1E todo.ts and web.ts together make their directory native" {
    const alloc = std.testing.allocator;
    var mem: MemFs = .{ .entries = &.{
        .{ .path = "/p/extensions", .dir = true },
        .{ .path = "/p/extensions/todo.ts", .content = todo_source },
        .{ .path = "/p/extensions/web.ts", .content = web_source },
    } };
    var profile = try loadProfile(alloc, "{}", &mem);
    defer profile.deinit();
    var resolved = try resolve(alloc, &profile, mem.fs(), .{});
    defer resolved.deinit();
    try std.testing.expect(resolved.todo);
    try std.testing.expect(resolved.set.enabled[0]);
    try std.testing.expect(resolved.isActivated("/p/extensions"));
    try std.testing.expectEqual(@as(usize, 2), resolved.native_files.items.len);
}

test "CA1E profile flags decide whether the todo extension counts" {
    const alloc = std.testing.allocator;
    var mem: MemFs = .{ .entries = &.{ .{ .path = "/p/extensions", .dir = true }, .{ .path = "/p/extensions/todo.ts", .content = todo_source } } };
    var profile = try loadProfile(alloc, "{}", &mem);
    defer profile.deinit();
    const Case = struct { flags: Flags, want: bool };
    const cases = [_]Case{
        .{ .flags = .{}, .want = true },
        .{ .flags = .{ .no_extensions = true }, .want = false },
        // The todo tools open no connection: --offline keeps them.
        .{ .flags = .{ .offline = true }, .want = true },
    };
    for (cases) |case| {
        var resolved = try resolve(alloc, &profile, mem.fs(), case.flags);
        defer resolved.deinit();
        try std.testing.expectEqual(case.want, resolved.todo);
    }
}

// P14: `ssh_run.ts`. The inventory never captured the extension's bytes, so the
// spec matches the file by name (`plugin.Spec.Ext.unpinned`).
const ssh_source = "// the owner's ssh_run extension\n";

test "P14-SSH a profile holding ssh_run.ts publishes ssh_run, one without it does not" {
    const alloc = std.testing.allocator;
    const at = plugin.indexOf("ssh_run").?;
    var mem: MemFs = .{ .entries = &.{
        .{ .path = "/p/extensions", .dir = true },
        .{ .path = "/p/extensions/ssh_run.ts", .content = ssh_source },
    } };
    var profile = try loadProfile(alloc, "{}", &mem);
    defer profile.deinit();
    var resolved = try resolve(alloc, &profile, mem.fs(), .{});
    defer resolved.deinit();
    try std.testing.expect(resolved.set.enabled[at]);
    // The only extension the directory holds is native, so the directory is.
    try std.testing.expect(resolved.isActivated("/p/extensions"));
    try std.testing.expectEqual(@as(usize, 1), resolved.native_files.items.len);
    try std.testing.expectEqualStrings("/p/extensions/ssh_run.ts", resolved.native_files.items[0]);

    // Without the extension the tool is not published, and nothing is native.
    var bare: MemFs = .{ .entries = &.{.{ .path = "/p/extensions", .dir = true }} };
    var bare_profile = try loadProfile(alloc, "{}", &bare);
    defer bare_profile.deinit();
    var bare_resolved = try resolve(alloc, &bare_profile, bare.fs(), .{});
    defer bare_resolved.deinit();
    try std.testing.expect(!bare_resolved.set.any());
    try std.testing.expect(!bare_resolved.set.enabled[at]);

    // Another extension next to it keeps the directory pending, the tool published.
    var mixed: MemFs = .{ .entries = &.{
        .{ .path = "/p/extensions", .dir = true },
        .{ .path = "/p/extensions/ssh_run.ts", .content = ssh_source },
        .{ .path = "/p/extensions/unported.ts", .content = "// no native port\n" },
    } };
    var mixed_profile = try loadProfile(alloc, "{}", &mixed);
    defer mixed_profile.deinit();
    var mixed_resolved = try resolve(alloc, &mixed_profile, mixed.fs(), .{});
    defer mixed_resolved.deinit();
    try std.testing.expect(mixed_resolved.set.enabled[at]);
    try std.testing.expect(!mixed_resolved.isActivated("/p/extensions"));
}

test "P14-SSH --no-extensions and --offline decide whether ssh_run counts" {
    const alloc = std.testing.allocator;
    const at = plugin.indexOf("ssh_run").?;
    var mem: MemFs = .{ .entries = &.{
        .{ .path = "/p/extensions", .dir = true },
        .{ .path = "/p/extensions/ssh_run.ts", .content = ssh_source },
    } };
    var profile = try loadProfile(alloc, "{}", &mem);
    defer profile.deinit();
    const Case = struct { flags: Flags, want: bool };
    const cases = [_]Case{
        .{ .flags = .{}, .want = true },
        // Pi loads no extension at all.
        .{ .flags = .{ .no_extensions = true }, .want = false },
        // The tool opens a connection to another host: --offline removes it.
        .{ .flags = .{ .offline = true }, .want = false },
    };
    for (cases) |case| {
        var resolved = try resolve(alloc, &profile, mem.fs(), case.flags);
        defer resolved.deinit();
        try std.testing.expectEqual(case.want, resolved.set.enabled[at]);
    }
}

// P19: the owner's `pi-files-widget-overlay` 0.6.2 registers exactly one
// command, `/readfiles` (`src/index.ts:119-121`). Pi knows it only while the
// package's extension is loaded, so pz's run must publish the native overlay
// under the same condition.
test "P19 a profile with pi-files-widget-overlay publishes /readfiles" {
    const alloc = std.testing.allocator;
    var mem: MemFs = .{ .entries = &.{
        .{ .path = "/p/npm/node_modules/pi-files-widget-overlay/package.json", .content = "{\"name\":\"pi-files-widget-overlay\",\"version\":\"0.6.2\",\"pi\":{\"extensions\":[\"src/index.ts\"]}}" },
        .{ .path = "/p/npm/node_modules/pi-files-widget-overlay/src/index.ts", .content = "files" },
    } };
    var profile = try loadProfile(alloc, "{\"packages\":[\"npm:pi-files-widget-overlay\"]}", &mem);
    defer profile.deinit();

    var resolved = try resolve(alloc, &profile, mem.fs(), .{});
    defer resolved.deinit();
    try std.testing.expect(resolved.files);
    // The extension resource stays pending: pz cannot run a TypeScript
    // extension, but the one command it registers is native.
    var seen = false;
    for (profile.resources) |resource| {
        if (resource.kind != .extensions) continue;
        if (std.mem.indexOf(u8, resource.root, "pi-files-widget-overlay") == null) continue;
        seen = true;
        try std.testing.expect(!resolved.isActivated(resource.path));
    }
    try std.testing.expect(seen);

    // `--no-extensions` loads no extension, so the command goes with it.
    var off = try resolve(alloc, &profile, mem.fs(), .{ .no_extensions = true });
    defer off.deinit();
    try std.testing.expect(!off.files);

    // A profile that installs another package publishes none of it.
    var other: MemFs = .{ .entries = &.{
        .{ .path = "/p/npm/node_modules/pi-web-access/package.json", .content = "{\"name\":\"pi-web-access\",\"version\":\"1.0.0\",\"pi\":{\"extensions\":[\"./ext/index.ts\"]}}" },
        .{ .path = "/p/npm/node_modules/pi-web-access/ext/index.ts", .content = "pkg" },
    } };
    var other_profile = try loadProfile(alloc, "{\"packages\":[\"npm:pi-web-access\"]}", &other);
    defer other_profile.deinit();
    var other_resolved = try resolve(alloc, &other_profile, other.fs(), .{});
    defer other_resolved.deinit();
    try std.testing.expect(!other_resolved.files);
}

// ---------------------------------------------------------------------------
// D1: drift of the mirrored Pi-side files.
// ---------------------------------------------------------------------------

/// One line per drift entry, in the order it is reported: the path, what was hashed, whether a
/// digest was read at all, and the native tools that go with the file.
fn driftRows(alloc: Allocator, drift: []const pi_drift.Drift) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(alloc);
    for (drift) |item| {
        // The in-memory file system spells paths with `/`; `std.fs.path.join` uses `\` on Windows.
        for (item.path) |byte| try out.append(alloc, if (byte == '\\') '/' else byte);
        try out.appendSlice(alloc, " | ");
        try out.appendSlice(alloc, item.mirrors);
        try out.appendSlice(alloc, " | ");
        try out.appendSlice(alloc, item.digest_of);
        try out.appendSlice(alloc, if (item.actual == null) " | not read |" else " | read |");
        for (item.tools) |tool| {
            try out.append(alloc, ' ');
            try out.appendSlice(alloc, tool);
        }
        try out.append(alloc, '\n');
    }
    if (drift.len == 0) try out.appendSlice(alloc, "(no drift)\n");
    return out.toOwnedSlice(alloc);
}

test "D1 pinned extension: other bytes or an unreadable file are listed with their tools, which stay published" {
    const alloc = std.testing.allocator;
    const sha = digestOf(test_content);
    // Two specs pinned on the same file and digest, as two tools of one extension would be.
    const specs = [_]plugin.Spec{
        .{ .name = "direct_tool", .label = "D", .description = "d", .schema_json = "{}", .ext = .{ .file = .{ .name = "web.ts", .sha256_hex = &sha } }, .plan = false, .network = false, .handler = test_handler },
        .{ .name = "second_tool", .label = "S", .description = "s", .schema_json = "{}", .ext = .{ .file = .{ .name = "web.ts", .sha256_hex = &sha } }, .plan = false, .network = false, .handler = test_handler },
    };
    const Case = struct { name: []const u8, entry: MemFs.Entry };
    var rows: std.ArrayList(u8) = .empty;
    defer rows.deinit(alloc);
    for ([_]Case{
        .{ .name = "pinned bytes", .entry = .{ .path = "/p/extensions/web.ts", .content = test_content } },
        .{ .name = "other bytes", .entry = .{ .path = "/p/extensions/web.ts", .content = "different source" } },
        .{ .name = "unreadable", .entry = .{ .path = "/p/extensions/web.ts", .content = test_content, .unreadable = true } },
    }) |case| {
        var mem: MemFs = .{ .entries = &.{ .{ .path = "/p/extensions", .dir = true }, case.entry } };
        var profile = try loadProfile(alloc, "{}", &mem);
        defer profile.deinit();
        var enabled: [2]bool = @splat(false);
        var out: Resolved = .{ .alloc = alloc };
        defer out.deinit();
        try resolveInto(alloc, &specs, &enabled, &out, &profile, mem.fs(), .{});
        const listed = try driftRows(alloc, out.drift.items);
        defer alloc.free(listed);
        const head = try std.fmt.allocPrint(alloc, "{s}: published={},{}\n", .{ case.name, enabled[0], enabled[1] });
        defer alloc.free(head);
        try rows.appendSlice(alloc, head);
        try rows.appendSlice(alloc, listed);
        for (out.drift.items) |item| {
            try std.testing.expectEqualStrings(&sha, item.expected);
            if (item.actual) |actual| try std.testing.expectEqualStrings(&digestOf("different source"), actual);
        }
    }
    try (@import("ohsnap"){}).snap(@src(),
        \\[]u8
        \\  "pinned bytes: published=true,true
        \\(no drift)
        \\other bytes: published=true,true
        \\/p/extensions/web.ts | pinned Pi extension | bytes | read | direct_tool second_tool
        \\unreadable: published=true,true
        \\/p/extensions/web.ts | pinned Pi extension | bytes | not read | direct_tool second_tool
        \\"
    ).expectEqual(rows.items);
}

test "D1 pinned todo.ts: a changed file keeps and names both of its tools, and --no-extensions lists nothing" {
    const alloc = std.testing.allocator;
    var mem: MemFs = .{ .entries = &.{
        .{ .path = "/p/extensions", .dir = true },
        .{ .path = "/p/extensions/todo.ts", .content = "// not the todo.ts pz was written against\n" },
    } };
    var profile = try loadProfile(alloc, "{}", &mem);
    defer profile.deinit();
    var on = try resolve(alloc, &profile, mem.fs(), .{});
    defer on.deinit();
    var off = try resolve(alloc, &profile, mem.fs(), .{ .no_extensions = true });
    defer off.deinit();
    const listed = try driftRows(alloc, on.drift.items);
    defer alloc.free(listed);
    const unlisted = try driftRows(alloc, off.drift.items);
    defer alloc.free(unlisted);
    const summary = try std.fmt.allocPrint(alloc, "todo={}\n{s}--no-extensions: {s}", .{ on.todo, listed, unlisted });
    defer alloc.free(summary);
    try (@import("ohsnap"){}).snap(@src(),
        \\[]u8
        \\  "todo=true
        \\/p/extensions/todo.ts | pinned Pi extension | bytes | read | todo_write todo_read
        \\--no-extensions: (no drift)
        \\"
    ).expectEqual(summary);
    try std.testing.expectEqualStrings(builtin_ext[0].ext.file.sha256_hex, on.drift.items[0].expected);
}

test "Q8 warn and keep: a todo.ts and a web.ts with other bytes keep their native tools, and a run names them in one line" {
    // pz owns its native tools. The digest of an extension file says which bytes pz was last
    // reviewed against: a file with other bytes is reported, and nothing is turned off for it.
    const alloc = std.testing.allocator;
    var mem: MemFs = .{ .entries = &.{
        .{ .path = "/p/extensions", .dir = true },
        .{ .path = "/p/extensions/todo.ts", .content = "// a todo.ts pz was not reviewed against\n" },
        .{ .path = "/p/extensions/web.ts", .content = "// a web.ts pz was not reviewed against\n" },
    } };
    var profile = try loadProfile(alloc, "{}", &mem);
    defer profile.deinit();
    const web = plugin.indexOf("web_fetch") orelse return error.TestUnexpectedResult;
    var rows: std.ArrayList(u8) = .empty;
    defer rows.deinit(alloc);
    const Case = struct { name: []const u8, flags: Flags };
    for ([_]Case{
        .{ .name = "default", .flags = .{} },
        // `--offline` is the owner's switch for the network tools; the file is listed all the same.
        .{ .name = "--offline", .flags = .{ .offline = true } },
        .{ .name = "--no-extensions", .flags = .{ .no_extensions = true } },
    }) |case| {
        var resolved = try resolve(alloc, &profile, mem.fs(), case.flags);
        defer resolved.deinit();
        const head = try std.fmt.allocPrint(alloc, "{s}: todo={}; web_fetch={}; native directory={}; native files={d}\n", .{
            case.name,
            resolved.todo,
            resolved.set.enabled[web],
            resolved.isActivated("/p/extensions"),
            resolved.native_files.items.len,
        });
        defer alloc.free(head);
        try rows.appendSlice(alloc, head);
        const listed = try driftRows(alloc, resolved.drift.items);
        defer alloc.free(listed);
        try rows.appendSlice(alloc, listed);
        // The line a run prints for this profile (`runtime.zig` writes it once, before the first turn).
        var buf: [512]u8 = undefined;
        var line = std.Io.Writer.fixed(&buf);
        try pi_drift.writeLine(&line, resolved.drift.items);
        try rows.appendSlice(alloc, if (line.buffered().len == 0) "(no line)\n" else line.buffered());
    }
    try (@import("ohsnap"){}).snap(@src(),
        \\[]u8
        \\  "default: todo=true; web_fetch=true; native directory=true; native files=2
        \\/p/extensions/todo.ts | pinned Pi extension | bytes | read | todo_write todo_read
        \\/p/extensions/web.ts | pinned Pi extension | bytes | read | web_fetch
        \\Warning: 2 Pi files differ from what pz was reviewed against: todo.ts, web.ts. No tool is turned off for that. Details: "drift" in pz --inspect-pi-profile
        \\--offline: todo=true; web_fetch=false; native directory=false; native files=1
        \\/p/extensions/todo.ts | pinned Pi extension | bytes | read | todo_write todo_read
        \\/p/extensions/web.ts | pinned Pi extension | bytes | read | web_fetch
        \\Warning: 2 Pi files differ from what pz was reviewed against: todo.ts, web.ts. No tool is turned off for that. Details: "drift" in pz --inspect-pi-profile
        \\--no-extensions: todo=false; web_fetch=false; native directory=false; native files=0
        \\(no drift)
        \\(no line)
        \\"
    ).expectEqual(rows.items);
}

/// The Hub drift of a synthetic profile at `/p`, against synthetic records.
fn hubRows(alloc: Allocator, mem: *MemFs, sources: []const pi_drift.Pin, schema: []const u8) ![]u8 {
    var profile = try loadProfile(alloc, "{}", mem);
    defer profile.deinit();
    var out = try extProviders(alloc, &profile, mem.fs(), .{});
    defer out.deinit();
    try hubDrift(alloc, &out, mem.fs(), sources, schema);
    std.mem.sort(pi_drift.Drift, out.drift.items, {}, pi_drift.before);
    return driftRows(alloc, out.drift.items);
}

test "D1 Hub extension: the file a stub re-exports is compared, with its sources and the schema, as text" {
    const alloc = std.testing.allocator;
    const entry_digest = pi_drift.textDigest("entry\n");
    const catalog_digest = pi_drift.textDigest("catalog\n");
    const sources = [_]pi_drift.Pin{
        .{ .name = "provider-hub.ts", .sha256_hex = &entry_digest },
        .{ .name = "catalog.ts", .sha256_hex = &catalog_digest },
    };
    const schema = "{\n}\n";
    const stub = "// managed\nexport { default } from \"/port/integrations/pi/provider-hub.ts\";\n";
    const Case = struct { name: []const u8, entries: []const MemFs.Entry };
    var rows: std.ArrayList(u8) = .empty;
    defer rows.deinit(alloc);
    for ([_]Case{
        // CRLF on disk is the same text. The stub's own bytes are never compared.
        .{ .name = "recorded text", .entries = &.{
            .{ .path = "/p/extensions", .dir = true },
            .{ .path = "/p/extensions/provider-hub.ts", .content = stub },
            .{ .path = "/port/integrations/pi/provider-hub.ts", .content = "entry\r\n" },
            .{ .path = "/port/integrations/pi/catalog.ts", .content = "catalog\n" },
            .{ .path = "/port/src/hub/src/protocol/workflow_schemas.json", .content = "{\r\n}\r\n" },
        } },
        .{ .name = "changed, missing, unreadable", .entries = &.{
            .{ .path = "/p/extensions", .dir = true },
            .{ .path = "/p/extensions/provider-hub.ts", .content = stub },
            .{ .path = "/port/integrations/pi/provider-hub.ts", .content = "entry, edited\n" },
            .{ .path = "/port/src/hub/src/protocol/workflow_schemas.json", .content = "{}\n", .unreadable = true },
        } },
        // A stub may name its target relative to itself.
        .{ .name = "relative stub", .entries = &.{
            .{ .path = "/p/extensions", .dir = true },
            .{ .path = "/p/extensions/provider-hub.ts", .content = "export { default } from '../../port/./integrations/skip/../pi/provider-hub.ts'\n" },
            .{ .path = "/port/integrations/pi/provider-hub.ts", .content = "entry\n" },
            .{ .path = "/port/integrations/pi/catalog.ts", .content = "catalog, edited\n" },
            .{ .path = "/port/src/hub/src/protocol/workflow_schemas.json", .content = schema },
        } },
        // A stub that re-exports a package is not a file to hash: the stub is the source, and
        // it is not the recorded entry.
        .{ .name = "package stub", .entries = &.{
            .{ .path = "/p/extensions", .dir = true },
            .{ .path = "/p/extensions/provider-hub.ts", .content = "export { default } from \"some-package\";\n" },
            .{ .path = "/p/extensions/catalog.ts", .content = "catalog\n" },
        } },
        // The real entry in the profile, no stub: compared where it is.
        .{ .name = "no stub", .entries = &.{
            .{ .path = "/p/extensions", .dir = true },
            .{ .path = "/p/extensions/provider-hub.ts", .content = "entry\n" },
            .{ .path = "/p/extensions/catalog.ts", .content = "catalog\n" },
        } },
        // No Hub extension: nothing is compared.
        .{ .name = "no extension", .entries = &.{
            .{ .path = "/p/extensions", .dir = true },
            .{ .path = "/p/extensions/other.ts", .content = "x" },
        } },
    }) |case| {
        var mem: MemFs = .{ .entries = case.entries };
        const listed = try hubRows(alloc, &mem, &sources, schema);
        defer alloc.free(listed);
        try rows.appendSlice(alloc, case.name);
        try rows.appendSlice(alloc, ":\n");
        try rows.appendSlice(alloc, listed);
    }
    try (@import("ohsnap"){}).snap(@src(),
        \\[]u8
        \\  "recorded text:
        \\(no drift)
        \\changed, missing, unreadable:
        \\/port/integrations/pi/catalog.ts | Hub extension for Pi | text | not read |
        \\/port/integrations/pi/provider-hub.ts | Hub extension for Pi | text | read |
        \\/port/src/hub/src/protocol/workflow_schemas.json | Hub extension for Pi | text | not read |
        \\relative stub:
        \\/port/integrations/pi/catalog.ts | Hub extension for Pi | text | read |
        \\package stub:
        \\/p/extensions/provider-hub.ts | Hub extension for Pi | text | read |
        \\/src/hub/src/protocol/workflow_schemas.json | Hub extension for Pi | text | not read |
        \\no stub:
        \\/src/hub/src/protocol/workflow_schemas.json | Hub extension for Pi | text | not read |
        \\no extension:
        \\(no drift)
        \\"
    ).expectEqual(rows.items);
}

test "D1 Hub extension: the digests of an entry are the record and the text on disk" {
    const alloc = std.testing.allocator;
    const recorded = pi_drift.textDigest("entry\n");
    const sources = [_]pi_drift.Pin{.{ .name = "provider-hub.ts", .sha256_hex = &recorded }};
    var mem: MemFs = .{ .entries = &.{
        .{ .path = "/p/extensions", .dir = true },
        .{ .path = "/p/extensions/provider-hub.ts", .content = "export { default } from \"/port/integrations/pi/provider-hub.ts\";\n" },
        .{ .path = "/port/integrations/pi/provider-hub.ts", .content = "entry, edited\r\n" },
        .{ .path = "/port/src/hub/src/protocol/workflow_schemas.json", .content = "{}" },
    } };
    var profile = try loadProfile(alloc, "{}", &mem);
    defer profile.deinit();
    var out = try extProviders(alloc, &profile, mem.fs(), .{});
    defer out.deinit();
    try hubDrift(alloc, &out, mem.fs(), &sources, "{}");
    try std.testing.expectEqual(@as(usize, 1), out.drift.items.len);
    try std.testing.expectEqualStrings(&recorded, out.drift.items[0].expected);
    try std.testing.expectEqualStrings(&pi_drift.textDigest("entry, edited\n"), out.drift.items[0].actual.?);
}

fn driftSweep(alloc: Allocator, profile: *const pi_profile.Profile, mem: *MemFs) !void {
    var out = try resolve(alloc, profile, mem.fs(), .{});
    defer out.deinit();
    // The pinned todo.ts, the seven Hub sources and the schema: none is the recorded one.
    try std.testing.expectEqual(@as(usize, 9), out.drift.items.len);
}

test "D1 drift: a failed allocation while it is collected unwinds and is reported" {
    var mem: MemFs = .{ .entries = &.{
        .{ .path = "/p/extensions", .dir = true },
        .{ .path = "/p/extensions/todo.ts", .content = "// other bytes\n" },
        .{ .path = "/p/extensions/provider-hub.ts", .content = "export { default } from \"./real/provider-hub.ts\";\n" },
        .{ .path = "/p/extensions/real/provider-hub.ts", .content = "entry\n" },
        .{ .path = "/p/extensions/real/catalog.ts", .content = "catalog\n" },
    } };
    var profile = try loadProfile(std.testing.allocator, "{}", &mem);
    defer profile.deinit();
    try std.testing.checkAllAllocationFailures(std.testing.allocator, driftSweep, .{ &profile, &mem });
}
