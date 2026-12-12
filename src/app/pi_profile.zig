//! Read-only preparation of one explicitly selected Pi profile.
const std = @import("std");
const queues = @import("pi_queue_modes.zig");
const pi_skills = @import("../core/pi_skills.zig");
const package_skills = @import("../core/pi_package_skills.zig");
const no_grow = @import("../core/no_grow.zig");

pub const ReadError = error{ OutOfMemory, AccessDenied, ReadFailed, TooLarge };
pub const Error = ReadError || package_skills.PatternError || error{ InvalidOrigin, InvalidJson, DuplicateKey, WrongType, InvalidSelection, UnsupportedPattern, UnsupportedAutoload, MissingManifest, VersionMismatch, ManifestNameMismatch };
pub const Reader = struct {
    context: *anyopaque,
    /// Return caller-allocator-owned bytes, or null for an absent file. Never truncate.
    readFn: *const fn (*anyopaque, std.mem.Allocator, []const u8, usize) ReadError!?[]u8,
};
pub const Input = struct {
    profile_dir: []const u8,
    home_dir: []const u8,
    /// Provenance only. Project discovery/trust belongs to the consumer.
    project_dir: []const u8,
    settings_json: ?[]const u8 = null,
    max_read_bytes: usize = 4 * 1024 * 1024,
};
pub const Kind = enum { extensions, skills, prompts, themes };
const kinds = [_]Kind{ .extensions, .skills, .prompts, .themes };
pub const Origin = enum { profile, settings, package_manifest, package_filter };
pub const Filters = struct {
    extensions: ?[]const []const u8 = null,
    skills: ?[]const []const u8 = null,
    prompts: ?[]const []const u8 = null,
    themes: ?[]const []const u8 = null,
};
pub const Package = struct {
    source: []const u8,
    name: []const u8,
    version: []const u8,
    pin: ?[]const u8,
    root: []const u8,
    manifest_path: []const u8,
    filters: Filters,
};
pub const Resource = struct {
    kind: Kind,
    path: []const u8,
    root: []const u8,
    relative: []const u8,
    origin: Origin,
    source_path: []const u8,
    source_id: []const u8,
    /// A package skills descriptor is resolved to enabled/disabled FILES by consumers;
    /// its path is package provenance, never an enabled directory to scan directly.
    skill_package: ?package_skills.Plan = null,
};
pub const Diagnostic = struct {
    reason: enum { stale_setting, unsupported_setting, pending_extension, pending_spark },
    /// Fixed schema keys only; unknown user-controlled keys become "unknown".
    key: []const u8,
    source_path: []const u8,
};
pub const Preset = struct { name: []const u8, provider: ?[]const u8, model: ?[]const u8, thinking_level: ?[]const u8 };
pub const Spark = struct {
    credits: ?bool = null,
    recap: ?bool = null,
    title: ?bool = null,
    /// `editor.spinner` of `spark.json` (`src/features/editor/config.ts:3`).
    editor_spinner: ?[]const u8 = null,
    editor_thinking_level_indicator: ?[]const u8 = null,
    footer_status_position: ?[]const u8 = null,
    /// `write` of `spark.json`: `false` turns the feature off
    /// (`src/config/index.ts:33-36`).
    write: ?bool = null,
    presets: []const Preset = &.{},
};
pub const Profile = struct {
    arena: no_grow.Arena,
    profile_dir: []const u8,
    home_dir: []const u8,
    project_dir: []const u8,
    settings_path: []const u8,
    /// Missing settings is a successful explicit outcome; no other profile is read.
    settings_state: enum { present, missing },
    default_provider: ?[]const u8 = null,
    default_model: ?[]const u8 = null,
    default_thinking: ?[]const u8 = null,
    model_thinking_levels: ?Value = null,
    enabled_models: ?[]const []const u8 = null,
    /// Owned raw subtree; absence differs from an explicit null during merging.
    retry_settings: ?Value = null,
    /// Keep the raw value until higher-priority settings have been applied.
    http_idle_timeout: ?Value = null,
    queue_modes: queues.Modes = .{},
    /// Owned raw `compaction` subtree, merged like `retry_settings`.
    compaction_settings: ?Value = null,
    enable_skill_commands: ?bool = null,
    /// pi's `quietStartup` of settings.json: true, false, or the string
    /// "header". Owned raw value; absence differs from an explicit false.
    quiet_startup: ?Value = null,
    /// pi's `theme` of settings.json: the name of the theme of the run.
    theme: ?[]const u8 = null,
    /// pi's `showHardwareCursor` of settings.json: show the terminal's own
    /// cursor instead of pi's drawn one. Absent is not the same as `false`:
    /// `PI_HARDWARE_CURSOR=1` decides then (`core/settings-manager.js:1089-1091`).
    show_hardware_cursor: ?bool = null,
    /// pi's `tuiMode` of settings.json (`core/settings-manager.js:987-989`):
    /// `"regular"` is Pi's inline renderer. Owned raw value, because pi reads
    /// every other value as its default instead of refusing the file.
    tui_mode: ?Value = null,
    /// `defaultTools` of settings.json: Pi's default active tools. Null when absent, which is
    /// not the same as an empty list (no builtin tool is active by default then).
    default_tools: ?[]const []const u8 = null,
    /// Exact settings.skills overrides are filters, never resource discovery paths.
    skill_overrides: []const pi_skills.ExactOverride = &.{},
    /// Reference only; preparation never reads models/auth contents.
    models_path: []const u8,
    packages: []const Package = &.{},
    resources: []const Resource = &.{},
    diagnostics: []const Diagnostic = &.{},
    spark: Spark = .{},
    pub fn deinit(self: *Profile) void {
        self.arena.deinit();
        self.* = undefined;
    }
};

pub fn prepare(alloc: std.mem.Allocator, input: Input, reader: Reader) Error!Profile {
    // Scratch parsing/read buffers cannot escape into the published bundle.
    // Neither arena grows a block in place: whether an in-place growth
    // succeeds depends on the heap layout, so the number of allocations a
    // preparation performs could differ between two identical runs, and an
    // allocation-failure sweep would then report NondeterministicMemoryUsage.
    var scratch_grow = no_grow.NoGrow.init(alloc);
    var scratch = std.heap.ArenaAllocator.init(scratch_grow.allocator());
    defer scratch.deinit();
    var arena = try no_grow.Arena.init(alloc);
    errdefer arena.deinit();
    const a = arena.allocator();
    if (input.max_read_bytes == 0) return error.TooLarge;
    const profile_dir = try absolute(a, input.profile_dir);
    var profile: Profile = .{
        .arena = undefined,
        // Pi's agent directory is `path.join(os.homedir(), ".pi", "agent")`
        // (`config.js:getAgentDir`), so its value keeps the host's separators:
        // a Windows run shows `C:\Users\x\.pi\agent`, not a `/`-joined spelling
        // of it. The resource identity below stays in the selected-profile form
        // (`pathAt`), one spelling on every host.
        .profile_dir = try hostSpelling(a, profile_dir),
        .home_dir = try absolute(a, input.home_dir),
        .project_dir = try absolute(a, input.project_dir),
        .settings_path = try pathAt(a, profile_dir, "settings.json"),
        .models_path = try pathAt(a, profile_dir, "models.json"),
        .settings_state = .missing,
    };
    var builder: Builder = .{ .a = a, .scratch = scratch.allocator(), .reader = reader, .limit = input.max_read_bytes, .profile = &profile };
    const settings: ?[]const u8 = if (input.settings_json) |bytes| bytes else try builder.read(profile.settings_path);
    if (settings) |bytes| {
        profile.settings_state = .present;
        try builder.settings(try builder.json(bytes));
    }
    // These roots are discovery inputs, not claims that directory contents exist
    // or have been executed. Project/home discovery is a separate consumer layer.
    inline for (kinds) |kind| {
        try builder.resource(kind, profile_dir, @tagName(kind), .profile, profile.settings_path);
    }
    const spark_path = try pathAt(a, profile_dir, "spark.json");
    if (try builder.read(spark_path)) |bytes| try builder.spark(try builder.json(bytes), spark_path);
    profile.packages = try builder.packages.toOwnedSlice(a);
    profile.resources = try builder.resources.toOwnedSlice(a);
    profile.diagnostics = try builder.diagnostics.toOwnedSlice(a);
    profile.arena = arena;
    return profile;
}

const Value = std.json.Value;
const Builder = struct {
    a: std.mem.Allocator,
    scratch: std.mem.Allocator,
    reader: Reader,
    limit: usize,
    profile: *Profile,
    packages: std.ArrayList(Package) = .empty,
    resources: std.ArrayList(Resource) = .empty,
    diagnostics: std.ArrayList(Diagnostic) = .empty,

    fn read(self: *Builder, path: []const u8) Error!?[]const u8 {
        const bytes = try self.reader.readFn(self.reader.context, self.scratch, path, self.limit);
        if (bytes) |data| if (data.len > self.limit) return error.TooLarge;
        return bytes;
    }
    fn json(self: *Builder, bytes: []const u8) Error!Value {
        if (bytes.len > self.limit) return error.TooLarge;
        const parsed = std.json.parseFromSlice(Value, self.scratch, bytes, .{
            .allocate = .alloc_always,
            .duplicate_field_behavior = .@"error",
            .max_value_len = self.limit,
        }) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.DuplicateField => return error.DuplicateKey,
            else => return error.InvalidJson,
        };
        return parsed.value;
    }
    fn text(self: *Builder, value: Value) Error![]const u8 {
        if (value != .string) return error.WrongType;
        try validText(value.string);
        return try self.a.dupe(u8, value.string);
    }
    fn diagnostic(self: *Builder, reason: @FieldType(Diagnostic, "reason"), key: []const u8, source_path: []const u8) Error!void {
        try self.diagnostics.append(self.a, .{ .reason = reason, .key = key, .source_path = source_path });
    }
    fn resource(self: *Builder, kind: Kind, root: []const u8, relative: []const u8, origin: Origin, source_path: []const u8) Error!void {
        try literal(relative);
        const path = try pathAt(self.a, root, relative);
        // The agent directory keeps the host's separators (Pi's `getAgentDir`
        // value); a resource's root and identity stay in the selected-profile
        // spelling, so the same profile lists the same resources on every host.
        const root_path = try profileSpelling(self.a, root);
        // First selected identity wins; preserve that source/root/reference.
        for (self.resources.items) |existing| {
            if (existing.skill_package == null and existing.kind == kind and pathEqual(existing.path, path)) return;
        }
        const id = try std.fmt.allocPrint(self.a, "{s}:{s}", .{ @tagName(kind), path });
        if (path.len >= 3 and path[1] == ':') {
            for (id[@tagName(kind).len + 1 ..]) |*byte| byte.* = std.ascii.toLower(byte.*);
        }
        try self.resources.append(self.a, .{
            .kind = kind,
            .path = path,
            .root = root_path,
            .relative = try self.a.dupe(u8, relative),
            .origin = origin,
            .source_path = source_path,
            .source_id = id,
        });
        if (kind == .extensions) try self.diagnostic(.pending_extension, "extensions", path);
    }
    fn list(self: *Builder, value: Value) Error![]const []const u8 {
        if (value != .array) return error.WrongType;
        const out = try self.a.alloc([]const u8, value.array.items.len);
        for (value.array.items, out) |entry, *dest| {
            dest.* = try self.text(entry);
            try literal(dest.*);
        }
        return out;
    }
    /// settings-manager.js:916-919 uses truthiness and iterable spread, not array
    /// validation. Empty/unknown names survive until registry lookup. Truthy JSON
    /// non-iterables throw in Pi; pz deliberately keeps an explicit WrongType instead.
    fn names(self: *Builder, value: Value) Error!?[]const []const u8 {
        switch (value) {
            .array => |entries| {
                const out = try self.a.alloc([]const u8, entries.items.len);
                for (entries.items, out) |entry, *dest| {
                    if (entry != .string) return error.WrongType;
                    dest.* = try self.a.dupe(u8, entry.string);
                }
                return out;
            },
            .string => |text_value| {
                if (text_value.len == 0) return null;
                const utf8 = std.unicode.Utf8View.init(text_value) catch return error.InvalidSelection;
                var iterator = utf8.iterator();
                var out: std.ArrayList([]const u8) = .empty;
                while (iterator.nextCodepointSlice()) |codepoint| try out.append(self.a, try self.a.dupe(u8, codepoint));
                return try out.toOwnedSlice(self.a);
            },
            .null => return null,
            .bool => |on| return if (!on) null else error.WrongType,
            .integer => |number| return if (number == 0) null else error.WrongType,
            .float => |number| return if (number == 0) null else error.WrongType,
            else => return error.WrongType,
        }
    }
    fn skillEntries(self: *Builder, value: Value) Error!void {
        if (value != .array) return error.WrongType;
        var overrides: std.ArrayList(pi_skills.ExactOverride) = .empty;
        for (value.array.items) |entry| {
            const text_value = try self.text(entry);
            switch (text_value[0]) {
                '!' => return error.UnsupportedPattern, // No minimatch engine/subset is claimed.
                '+', '-' => try overrides.append(self.a, .{ .path = text_value[1..], .include = text_value[0] == '+' }),
                else => try self.resource(.skills, self.profile.profile_dir, text_value, .settings, self.profile.settings_path),
            }
        }
        self.profile.skill_overrides = try overrides.toOwnedSlice(self.a);
    }
    fn settings(self: *Builder, value: Value) Error!void {
        if (value != .object) return error.WrongType;
        if (value.object.get("retry")) |retry| self.profile.retry_settings = try retainValue(self.a, self.scratch, retry);
        if (value.object.get("httpIdleTimeoutMs")) |ms| self.profile.http_idle_timeout = try retainValue(self.a, self.scratch, ms);
        if (value.object.get("compaction")) |compaction| self.profile.compaction_settings = try retainValue(self.a, self.scratch, compaction);
        // Pi resolves packages before local resources regardless of settings key order.
        // Its later resource-precedence sort belongs to the skill consumer, not this pass.
        if (value.object.get("packages")) |item| {
            if (item != .array) return error.WrongType;
            for (item.array.items) |selection| try self.package(selection);
        }
        var iterator = value.object.iterator();
        while (iterator.next()) |entry| {
            const key = entry.key_ptr.*;
            const item = entry.value_ptr.*;
            switch (setting_keys.get(key) orelse .unknown) {
                .provider => self.profile.default_provider = try self.text(item),
                .model => self.profile.default_model = try self.text(item),
                .thinking => self.profile.default_thinking = try self.text(item),
                .model_thinking => self.profile.model_thinking_levels = try retainValue(self.a, self.scratch, item),
                .models => if (item == .array) {
                    var valid: std.ArrayList([]const u8) = .empty;
                    for (item.array.items) |pattern| {
                        if (pattern == .string) try valid.append(self.a, try self.a.dupe(u8, pattern.string));
                    }
                    self.profile.enabled_models = try valid.toOwnedSlice(self.a);
                },
                .skill_commands => self.profile.enable_skill_commands = try boolean(item),
                .quiet_startup => self.profile.quiet_startup = try retainValue(self.a, self.scratch, item),
                .theme => self.profile.theme = try self.text(item),
                .steering_mode => self.profile.queue_modes.steering = queues.Mode.fromJson(item),
                .follow_up_mode => self.profile.queue_modes.follow_up = queues.Mode.fromJson(item),
                .show_hardware_cursor => self.profile.show_hardware_cursor = try boolean(item),
                // pi's `getTuiMode` coerces the value instead of refusing it,
                // so the raw value is kept and read by the consumer.
                .tui_mode => self.profile.tui_mode = try retainValue(self.a, self.scratch, item),
                .default_tools => self.profile.default_tools = try self.names(item),
                .stale => try self.diagnostic(.stale_setting, try self.a.dupe(u8, key), self.profile.settings_path),
                .unknown => try self.diagnostic(.unsupported_setting, "unknown", self.profile.settings_path),
                .packages => {}, // Resolved in the fixed first pass above.
                .skills => try self.skillEntries(item),
                .extensions, .prompts, .themes => {
                    const kind = kind_keys.get(key).?;
                    for (try self.list(item)) |relative| try self.resource(kind, self.profile.profile_dir, relative, .settings, self.profile.settings_path);
                },
            }
        }
    }
    fn package(self: *Builder, selection: Value) Error!void {
        var filters: Filters = .{};
        var source: []const u8 = undefined;
        switch (selection) {
            .string => source = try self.text(selection),
            .object => {
                source = try self.text(selection.object.get("source") orelse return error.InvalidSelection);
                var fields = selection.object.iterator();
                while (fields.next()) |entry| {
                    const key = entry.key_ptr.*;
                    if (kind_keys.get(key)) |kind| {
                        const values = if (kind == .skills) try self.packageSkillPatterns(entry.value_ptr.*, false) else try self.list(entry.value_ptr.*);
                        switch (kind) {
                            .extensions => filters.extensions = values,
                            .skills => filters.skills = values,
                            .prompts => filters.prompts = values,
                            .themes => filters.themes = values,
                        }
                    } else switch (package_keys.get(key) orelse .unknown) {
                        .source => {},
                        .autoload => {
                            _ = try boolean(entry.value_ptr.*);
                            return error.UnsupportedAutoload;
                        },
                        .unknown => return error.InvalidSelection,
                    }
                }
            },
            else => return error.WrongType,
        }
        const spec = try npm(source);
        const root = try pathAt(self.a, self.profile.profile_dir, try std.fmt.allocPrint(self.a, "npm/node_modules/{s}", .{spec.name}));
        const manifest_path = try pathAt(self.a, root, "package.json");
        const manifest = try self.json((try self.read(manifest_path)) orelse return error.MissingManifest);
        if (manifest != .object) return error.WrongType;
        const name = try self.text(manifest.object.get("name") orelse return error.InvalidSelection);
        const version = try self.text(manifest.object.get("version") orelse return error.InvalidSelection);
        if (!std.mem.eql(u8, spec.name, name)) return error.ManifestNameMismatch;
        if (!versionValid(version)) return error.InvalidSelection;
        if (spec.pin) |pin| if (!std.mem.eql(u8, version, pin)) return error.VersionMismatch;
        // Repeated equal selections dedupe; contradictory selections are errors.
        for (self.packages.items) |existing| {
            if (pathEqual(existing.root, root)) {
                if (!filtersEqual(existing.filters, filters)) return error.InvalidSelection;
                return;
            }
        }
        const declarations = manifest.object.get("pi") orelse Value{ .object = .empty };
        if (declarations != .object) return error.WrongType;
        inline for (kinds) |kind| {
            if (kind == .skills) {
                const entries = if (declarations.object.get("skills")) |value| try self.packageSkillPatterns(value, true) else null;
                // package-manager.js:1801-1901 has distinct fallback branches. Empty
                // declarations fall back only under an explicit skills filter; an
                // unfiltered object falls back on absence, an unfiltered string only
                // when the entire pi manifest is absent.
                const convention = if (filters.skills != null)
                    entries == null or entries.?.len == 0
                else if (selection == .object)
                    entries == null
                else
                    manifest.object.get("pi") == null;
                try self.packageSkillPlan(root, entries orelse &.{}, filters.skills, convention, manifest_path);
                continue;
            }
            const defaults = if (declarations.object.get(@tagName(kind))) |paths| try self.list(paths) else &.{};
            if (@field(filters, @tagName(kind))) |selected| {
                for (selected) |relative| {
                    const candidate = try pathAt(self.a, root, relative);
                    var included = false;
                    for (defaults) |declared| {
                        const declared_path = try pathAt(self.a, root, declared);
                        if (within(candidate, declared_path)) {
                            included = true;
                            break;
                        }
                    }
                    if (!included) return error.InvalidSelection;
                    try self.resource(kind, root, relative, .package_filter, self.profile.settings_path);
                }
            } else {
                for (defaults) |relative| {
                    try self.resource(kind, root, relative, .package_manifest, manifest_path);
                }
            }
        }
        try self.packages.append(self.a, .{ .source = source, .name = name, .version = version, .pin = if (spec.pin) |pin| try self.a.dupe(u8, pin) else null, .root = root, .manifest_path = manifest_path, .filters = filters });
    }
    fn packageSkillPatterns(self: *Builder, value: Value, discovery: bool) Error![]const []const u8 {
        if (value != .array) return error.WrongType;
        if (value.array.items.len > 4096) return error.TooLarge;
        const out = try self.a.alloc([]const u8, value.array.items.len);
        for (value.array.items, out) |entry, *dest| {
            dest.* = try self.text(entry);
            if (dest.*[0] != '+' and dest.*[0] != '-') try resourceOrigin(dest.*);
            try package_skills.validatePattern(dest.*, discovery);
            // Classify directives before path validation; +/- operands are exact
            // comparisons, not discovery paths or approximate glob expressions.
            if (dest.*[0] != '+' and dest.*[0] != '-') try literal(dest.*);
        }
        return out;
    }
    fn packageSkillPlan(self: *Builder, root: []const u8, entries: []const []const u8, selection: ?[]const []const u8, convention: bool, manifest_path: []const u8) Error!void {
        var sources: std.ArrayList([]const u8) = .empty;
        var overrides: std.ArrayList(pi_skills.ExactOverride) = .empty;
        if (convention) {
            try sources.append(self.a, try pathAt(self.a, root, "skills"));
        } else for (entries) |entry| switch (entry[0]) {
            '+', '-' => try overrides.append(self.a, .{ .path = entry[1..], .include = entry[0] == '+' }),
            else => try sources.append(self.a, try pathAt(self.a, root, entry)),
        };
        try self.resources.append(self.a, .{
            .kind = .skills, .path = root, .root = root, .relative = ".",
            .origin = if (selection != null) .package_filter else .package_manifest,
            .source_path = if (selection != null) self.profile.settings_path else manifest_path,
            .source_id = try std.fmt.allocPrint(self.a, "skills-package:{s}", .{root}),
            .skill_package = .{
                .root = root, .sources = try sources.toOwnedSlice(self.a),
                .manifest_overrides = try overrides.toOwnedSlice(self.a), .selection = selection,
            },
        });
    }
    fn spark(self: *Builder, value: Value, source_path: []const u8) Error!void {
        if (value != .object) return error.WrongType;
        var fields = value.object.iterator();
        while (fields.next()) |entry| {
            switch (spark_keys.get(entry.key_ptr.*) orelse .unknown) {
                .credits => self.profile.spark.credits = try self.sparkFeatureFlag(entry.value_ptr.*),
                .recap => self.profile.spark.recap = try self.sparkFeatureFlag(entry.value_ptr.*),
                .title => self.profile.spark.title = try self.sparkFeatureFlag(entry.value_ptr.*),
                .write => self.profile.spark.write = try self.sparkFeatureFlag(entry.value_ptr.*),
                .editor => try self.sparkEditor(entry.value_ptr.*, source_path),
                .footer => self.profile.spark.footer_status_position = try self.sparkSelection(entry.value_ptr.*, "statusPosition", source_path),
                .presets => {
                    if (entry.value_ptr.* != .object) return error.WrongType;
                    var presets: std.ArrayList(Preset) = .empty;
                    var entries = entry.value_ptr.object.iterator();
                    while (entries.next()) |preset| {
                        if (preset.value_ptr.* != .object) return error.WrongType;
                        try validText(preset.key_ptr.*);
                        const object = preset.value_ptr.object;
                        try presets.append(self.a, .{
                            .name = try self.a.dupe(u8, preset.key_ptr.*),
                            .provider = try self.optionalText(object.get("provider")),
                            .model = try self.optionalText(object.get("model")),
                            .thinking_level = try self.optionalText(object.get("thinkingLevel")),
                        });
                        var preset_fields = object.iterator();
                        while (preset_fields.next()) |field| if (!preset_keys.has(field.key_ptr.*)) {
                            try self.diagnostic(.unsupported_setting, "spark.presets.unknown", source_path);
                        };
                    }
                    self.profile.spark.presets = try presets.toOwnedSlice(self.a);
                },
                .unknown => try self.diagnostic(.unsupported_setting, "spark.unknown", source_path),
            }
        }
        try self.diagnostic(.pending_spark, "spark", source_path);
    }
    /// A feature's own object: the selections it names, and a diagnostic for
    /// every key it does not (`src/features/editor/config.ts:6-9`).
    fn sparkEditor(self: *Builder, value: Value, source_path: []const u8) Error!void {
        if (value != .object) return error.WrongType;
        var fields = value.object.iterator();
        while (fields.next()) |field| {
            if (!std.mem.eql(u8, field.key_ptr.*, "spinner") and
                !std.mem.eql(u8, field.key_ptr.*, "thinkingLevelIndicator"))
            {
                try self.diagnostic(.unsupported_setting, "spark.selection.unknown", source_path);
            }
        }
        if (value.object.get("spinner")) |selection| {
            self.profile.spark.editor_spinner = try self.optionalText(selection);
        }
        if (value.object.get("thinkingLevelIndicator")) |selection| {
            self.profile.spark.editor_thinking_level_indicator = try self.optionalText(selection);
        }
    }
    /// A feature's enable/disable flag: `false` turns the feature off, an
    /// object turns it on, and any other value is invalid — the package then
    /// falls back to the feature's defaults (`src/config/index.ts:38-56`).
    fn sparkFeatureFlag(_: *Builder, value: Value) Error!?bool {
        return switch (value) {
            .bool => |on| if (on) null else false,
            .object => null,
            else => null,
        };
    }
    /// A text the settings may name; a value of another shape is no value at
    /// all, not a broken profile.
    fn optionalText(self: *Builder, value: ?Value) Error!?[]const u8 {
        const item = value orelse return null;
        if (item != .string) return null;
        validText(item.string) catch return null;
        return try self.a.dupe(u8, item.string);
    }
    fn sparkSelection(self: *Builder, value: Value, key: []const u8, source_path: []const u8) Error!?[]const u8 {
        if (value != .object) return error.WrongType;
        var fields = value.object.iterator();
        while (fields.next()) |field| if (!std.mem.eql(u8, field.key_ptr.*, key)) {
            try self.diagnostic(.unsupported_setting, "spark.selection.unknown", source_path);
        };
        return if (value.object.get(key)) |selection| try self.text(selection) else null;
    }
};

// Keep only the selected subtree after the scratch parser is released. Numeric
// tokens stay numeric tokens, including values outside the integer domain.
fn retainValue(a: std.mem.Allocator, scratch: std.mem.Allocator, value: Value) std.mem.Allocator.Error!Value {
    const Work = struct { dest: *Value, source: Value };
    var work: std.ArrayList(Work) = .empty;
    defer work.deinit(scratch);
    var result: Value = undefined;
    try work.append(scratch, .{ .dest = &result, .source = value });
    // The JSON parser is iterative; retaining an ignored deeply nested field
    // must not introduce recursion or a new call-stack limit.
    while (work.pop()) |item| {
        item.dest.* = item.source;
        switch (item.source) {
            .string => |s| item.dest.* = .{ .string = try a.dupe(u8, s) },
            .number_string => |s| item.dest.* = .{ .number_string = try a.dupe(u8, s) },
            .array => |items| {
                item.dest.* = .{ .array = .init(a) };
                try item.dest.array.appendSlice(items.items);
                for (items.items, item.dest.array.items) |source, *dest|
                    try work.append(scratch, .{ .dest = dest, .source = source });
            },
            .object => |object| {
                item.dest.* = .{ .object = .empty };
                for (object.keys(), object.values()) |key, source|
                    try item.dest.object.put(a, try a.dupe(u8, key), source);
                for (object.values(), item.dest.object.values()) |source, *dest|
                    try work.append(scratch, .{ .dest = dest, .source = source });
            },
            else => {},
        }
    }
    return result;
}

const SettingKey = enum { provider, model, thinking, model_thinking, models, skill_commands, quiet_startup, theme, steering_mode, follow_up_mode, show_hardware_cursor, tui_mode, default_tools, stale, packages, extensions, skills, prompts, themes, unknown };
const setting_keys = std.StaticStringMap(SettingKey).initComptime(.{
    .{ "modelThinkingLevels", .model_thinking }, .{ "enabledModels", .models },
    .{ "defaultProvider", .provider },           .{ "defaultModel", .model },  .{ "defaultThinkingLevel", .thinking },
    .{ "enableSkillCommands", .skill_commands }, .{ "defaultTools", .default_tools }, .{ "packages", .packages },   .{ "extensions", .extensions },
    .{ "skills", .skills },                      .{ "prompts", .prompts },     .{ "themes", .themes },
    .{ "quietStartup", .quiet_startup },         .{ "theme", .theme },         .{ "tuiMode", .tui_mode },
    .{ "showHardwareCursor", .show_hardware_cursor },
    .{ "steeringMode", .steering_mode }, .{ "followUpMode", .follow_up_mode },
    .{ "default_provider", .stale },             .{ "default_model", .stale }, .{ "default_thinking_level", .stale },
    .{ "thinking_level", .stale },
});
const kind_keys = std.StaticStringMap(Kind).initComptime(.{ .{ "extensions", .extensions }, .{ "skills", .skills }, .{ "prompts", .prompts }, .{ "themes", .themes } });
const package_keys = std.StaticStringMap(enum { source, autoload, unknown }).initComptime(.{ .{ "source", .source }, .{ "autoload", .autoload } });
const spark_keys = std.StaticStringMap(enum { credits, recap, title, editor, footer, presets, write, unknown }).initComptime(.{
    .{ "credits", .credits }, .{ "recap", .recap }, .{ "title", .title }, .{ "editor", .editor }, .{ "footer", .footer }, .{ "presets", .presets },
    .{ "write", .write },
});
const preset_keys = std.StaticStringMap(void).initComptime(.{ .{ "provider", {} }, .{ "model", {} }, .{ "thinkingLevel", {} } });

fn boolean(value: Value) Error!bool {
    return if (value == .bool) value.bool else error.WrongType;
}
fn validText(value: []const u8) Error!void {
    if (value.len == 0 or !std.unicode.utf8ValidateSlice(value)) return error.InvalidSelection;
    for (value) |byte| if (byte < 32 or byte == 127) return error.InvalidSelection;
}
fn resourceOrigin(value: []const u8) Error!void {
    // Classify the original reference before pattern syntax or local anchoring.
    if (value[0] == '\\' or (value.len >= 2 and value[0] == '/' and (value[1] == '/' or value[1] == '\\'))) return error.InvalidOrigin;
}
fn literal(value: []const u8) Error!void {
    try validText(value);
    try resourceOrigin(value);
    if (value[0] == '!' or std.mem.indexOfAny(u8, value, "*?[]{}") != null) return error.UnsupportedPattern;
    if (value[0] == '~' or std.mem.indexOf(u8, value, "://") != null) return error.InvalidSelection;
}
fn isAbsolute(path: []const u8) bool {
    return (path.len > 0 and path[0] == '/') or (path.len >= 3 and std.ascii.isAlphabetic(path[0]) and path[1] == ':' and (path[2] == '/' or path[2] == '\\'));
}
fn absolute(a: std.mem.Allocator, path: []const u8) Error![]const u8 {
    if (!isAbsolute(path)) return error.InvalidOrigin;
    return try pathAt(a, "", path);
}

/// `path` with the host's separator: the spelling Node's `path.join` and
/// `path.resolve` give Pi's agent directory (`config.js:getAgentDir`). The path
/// is already normalized by `absolute`; only the separator changes.
fn hostSpelling(a: std.mem.Allocator, path: []const u8) Error![]const u8 {
    // Only a drive path is a Windows path here: `/` and `/profiles/x` are POSIX
    // paths and keep their separator, as they do for Node's `path.join` and
    // `path.resolve` on Windows.
    const drive = path.len >= 2 and path[1] == ':';
    if (std.fs.path.sep == '/' or !drive or std.mem.indexOfScalar(u8, path, '/') == null) return path;
    const out = try a.dupe(u8, path);
    for (out) |*byte| if (byte.* == '/') {
        byte.* = std.fs.path.sep;
    };
    return out;
}

/// `path` in the selected-profile spelling `pathAt` writes: `/` separators, so
/// a resource identity and its root do not depend on the host's separator.
fn profileSpelling(a: std.mem.Allocator, path: []const u8) Error![]const u8 {
    if (std.mem.indexOfScalar(u8, path, '\\') == null) return path;
    const out = try a.dupe(u8, path);
    for (out) |*byte| if (byte.* == '\\') {
        byte.* = '/';
    };
    return out;
}

fn pathAt(a: std.mem.Allocator, base: []const u8, relative: []const u8) Error![]const u8 {
    try literal(relative);
    const combined = if (isAbsolute(relative)) try a.dupe(u8, relative) else try std.fmt.allocPrint(a, "{s}{s}{s}", .{ base, if (std.mem.endsWith(u8, base, "/")) "" else "/", relative });
    for (combined) |*byte| if (byte.* == '\\') {
        byte.* = '/';
    };
    if (!isAbsolute(combined)) return error.InvalidOrigin;
    // UNC/device namespaces have separate platform semantics and are not part of
    // this selected-profile format. Never reinterpret them as POSIX paths.
    if (std.mem.startsWith(u8, combined, "//")) return error.InvalidOrigin;
    const drive = combined.len >= 3 and combined[1] == ':';
    var segments: std.ArrayList([]const u8) = .empty;
    var it = std.mem.splitScalar(u8, combined[if (drive) @as(usize, 3) else 1..], '/');
    while (it.next()) |part| {
        if (part.len == 0 or std.mem.eql(u8, part, ".")) continue;
        if (std.mem.eql(u8, part, "..")) {
            if (segments.items.len == 0) return error.InvalidOrigin;
            _ = segments.pop();
        } else {
            if (std.mem.indexOfScalar(u8, part, ':') != null) return error.InvalidSelection;
            try segments.append(a, part);
        }
    }
    var out: std.ArrayList(u8) = .empty;
    if (drive) {
        // Node's path.resolve preserves the drive spelling. Identity comparison and
        // source IDs below remain case-insensitive; exact skill overrides are not.
        try out.append(a, combined[0]);
        try out.appendSlice(a, ":/");
    } else try out.append(a, '/');
    for (segments.items, 0..) |part, index| {
        if (index > 0) try out.append(a, '/');
        try out.appendSlice(a, part);
    }
    return try out.toOwnedSlice(a);
}
pub fn within(path: []const u8, root: []const u8) bool {
    return pathEqual(path, root) or (path.len > root.len and pathEqual(path[0..root.len], root) and (std.mem.endsWith(u8, root, "/") or path[root.len] == '/'));
}
fn pathEqual(a: []const u8, b: []const u8) bool {
    return if (a.len >= 3 and a[1] == ':' and b.len >= 3 and b[1] == ':') std.ascii.eqlIgnoreCase(a, b) else std.mem.eql(u8, a, b);
}
const Npm = struct { name: []const u8, pin: ?[]const u8 };
fn npm(source: []const u8) Error!Npm {
    if (!std.mem.startsWith(u8, source, "npm:")) return error.InvalidSelection;
    const body = source[4..];
    if (body.len == 0) return error.InvalidSelection;
    const at = std.mem.lastIndexOfScalar(u8, body[1..], '@');
    const split = if (at) |index| index + 1 else body.len;
    const name = body[0..split];
    var components = std.mem.splitScalar(u8, if (name[0] == '@') name[1..] else name, '/');
    var count: usize = 0;
    while (components.next()) |part| {
        if (part.len == 0 or part[0] == '.' or part[0] == '_') return error.InvalidSelection;
        for (part) |byte| if (!(std.ascii.isAlphanumeric(byte) or byte == '-' or byte == '_' or byte == '.')) return error.InvalidSelection;
        count += 1;
    }
    if (count != (if (name[0] == '@') @as(usize, 2) else 1)) return error.InvalidSelection;
    const pin = if (split < body.len) body[split + 1 ..] else null;
    if (pin) |version| if (!versionValid(version)) return error.InvalidSelection;
    return .{ .name = name, .pin = pin };
}
fn versionValid(value: []const u8) bool {
    _ = std.SemanticVersion.parse(value) catch return false;
    return true;
}
fn filtersEqual(a: Filters, b: Filters) bool {
    inline for (kinds) |kind| {
        const left = @field(a, @tagName(kind));
        const right = @field(b, @tagName(kind));
        if ((left == null) != (right == null)) return false;
        if (left) |values| {
            if (values.len != right.?.len) return false;
            for (values, right.?) |x, y| if (!std.mem.eql(u8, x, y)) return false;
        }
    }
    return true;
}

const Fixture = struct {
    const File = struct { path: []const u8, bytes: []const u8 };
    files: []const File = &.{},
    calls: usize = 0,
    fail_at: ?usize = null,
    fail_error: ReadError = error.AccessDenied,
    fn read(ctx: *anyopaque, alloc: std.mem.Allocator, path: []const u8, max: usize) ReadError!?[]u8 {
        const self: *Fixture = @ptrCast(@alignCast(ctx));
        const index = self.calls;
        self.calls += 1;
        if (self.fail_at == index) return self.fail_error;
        // The only read capability is exercised: any models/auth access fails the test.
        if (std.mem.endsWith(u8, path, "models.json") or std.mem.endsWith(u8, path, "auth.json")) return error.ReadFailed;
        for (self.files) |file| {
            if (std.mem.eql(u8, file.path, path)) {
                if (file.bytes.len > max) return error.TooLarge;
                return try alloc.dupe(u8, file.bytes);
            }
        }
        return null;
    }
    fn reader(self: *Fixture) Reader {
        return .{ .context = self, .readFn = read };
    }
};
const test_input: Input = .{ .profile_dir = "/profiles/选 定", .home_dir = "/home/user", .project_dir = "/projects/untrusted" };
const OhSnap = @import("ohsnap");
const oh = OhSnap{};

test "pi profile isolation camelCase stale keys and missing optional outcome" {
    var fixture: Fixture = .{ .files = &.{
        .{ .path = "/profiles/选 定/settings.json", .bytes = "{\"defaultProvider\":\"hub\",\"defaultModel\":\"chosen\",\"defaultThinkingLevel\":\"max\",\"default_provider\":\"SECRET_SENTINEL\"}" },
        .{ .path = "/other/settings.json", .bytes = "{\"defaultProvider\":\"other\",\"defaultModel\":\"conflict\"}" },
    } };
    var selected = try prepare(std.testing.allocator, test_input, fixture.reader());
    defer selected.deinit();
    var other_input = test_input;
    other_input.profile_dir = "/other";
    var other = try prepare(std.testing.allocator, other_input, fixture.reader());
    defer other.deinit();
    const summary = try std.fmt.allocPrint(std.testing.allocator, "{s}/{s}/{s} other={s}/{s} stale={s}:{s}", .{
        selected.default_provider.?,              selected.default_model.?,    selected.default_thinking.?, other.default_provider.?, other.default_model.?,
        @tagName(selected.diagnostics[0].reason), selected.diagnostics[0].key,
    });
    defer std.testing.allocator.free(summary);
    try oh.snap(@src(),
        \\[]u8
        \\  "hub/chosen/max other=other/conflict stale=stale_setting:default_provider"
    ).expectEqual(summary);
    var missing: Fixture = .{};
    var absent = try prepare(std.testing.allocator, test_input, missing.reader());
    defer absent.deinit();
    try std.testing.expect(absent.settings_state == .missing);
    try std.testing.expect(absent.default_provider == null);
}

const package_settings = "{\"packages\":[\"npm:@scope/pkg@1.2.3\",{\"source\":\"npm:compound\",\"extensions\":[],\"themes\":[]}],\"skills\":[\"nested/../技 能\",\"./技 能\"]}";
const package_files = [_]Fixture.File{
    .{ .path = "/profiles/选 定/npm/node_modules/@scope/pkg/package.json", .bytes = "{\"name\":\"@scope/pkg\",\"version\":\"1.2.3\",\"pi\":{\"extensions\":[\"./src/index.ts\"],\"themes\":[\"themes\"]}}" },
    .{ .path = "/profiles/选 定/npm/node_modules/compound/package.json", .bytes = "{\"name\":\"compound\",\"version\":\"0.2.4\",\"pi\":{\"extensions\":[\"extensions\"],\"skills\":[\"./nested/技 能\"],\"prompts\":[\"prompts\"],\"themes\":[\"themes\"]}}" },
    .{ .path = "/profiles/选 定/spark.json", .bytes = "{\"credits\":false,\"recap\":false,\"title\":false,\"editor\":{\"thinkingLevelIndicator\":\"full\"},\"footer\":{\"statusPosition\":\"right\"},\"presets\":{\"deepseek\":{\"provider\":\"hub\",\"model\":\"preset-model\",\"thinkingLevel\":\"high\"}}}" },
};

test "pi profile scoped pinned packages filters origins stable Unicode dedup and Spark data" {
    var fixture: Fixture = .{ .files = &package_files };
    var input = test_input;
    input.settings_json = package_settings;
    var profile = try prepare(std.testing.allocator, input, fixture.reader());
    defer profile.deinit();
    const compound = profile.packages[1];
    var compound_extensions: usize = 0;
    var compound_skills: usize = 0;
    var settings_skills: usize = 0;
    for (profile.resources) |resource| {
        if (std.mem.eql(u8, resource.root, compound.root)) switch (resource.kind) {
            .extensions => compound_extensions += 1,
            .skills => compound_skills += 1,
            else => {},
        };
        if (resource.origin == .settings and resource.kind == .skills) settings_skills += 1;
    }
    const summary = try std.fmt.allocPrint(std.testing.allocator, "{s}@{s} pin={s} compound=ext:{d},skills:{d},themes-filter:{d} settings-skills={d} spark={any}/{any}/{any} editor={s} footer={s} preset={s}/{s} default={any}", .{
        profile.packages[0].name,      profile.packages[0].version,               profile.packages[0].pin.?, compound_extensions,   compound_skills,                                 compound.filters.themes.?.len,
        settings_skills,               profile.spark.credits.?,                   profile.spark.recap.?,     profile.spark.title.?, profile.spark.editor_thinking_level_indicator.?, profile.spark.footer_status_position.?,
        profile.spark.presets[0].name, profile.spark.presets[0].thinking_level.?, profile.default_model,
    });
    defer std.testing.allocator.free(summary);
    try oh.snap(@src(),
        \\[]u8
        \\  "@scope/pkg@1.2.3 pin=1.2.3 compound=ext:0,skills:1,themes-filter:0 settings-skills=1 spark=false/false/false editor=full footer=right preset=deepseek/high default=null"
    ).expectEqual(summary);
    for (profile.resources) |resource| if (resource.origin == .package_manifest) {
        try std.testing.expect(std.mem.startsWith(u8, resource.path, resource.root));
        try std.testing.expect(std.mem.endsWith(u8, resource.source_path, "package.json"));
        try std.testing.expect(resource.source_id.len > 0);
    };
}

test "pi profile rejects malformed duplicate wrong types unsupported selections and missing manifests" {
    const Case = struct { json: []const u8, err: Error };
    const cases = [_]Case{
        .{ .json = "{", .err = error.InvalidJson },
        .{ .json = "{\"defaultModel\":\"a\",\"defaultModel\":\"b\"}", .err = error.DuplicateKey },
        .{ .json = "{\"unknown\":{\"x\":1,\"x\":2}}", .err = error.DuplicateKey },
        .{ .json = "{\"defaultProvider\":false}", .err = error.WrongType },
        .{ .json = "{\"packages\":[3]}", .err = error.WrongType },
        .{ .json = "{\"packages\":[\"npm:missing\"]}", .err = error.MissingManifest },
        .{ .json = "{\"packages\":[\"npm:pkg@^1.2\"]}", .err = error.InvalidSelection },
        .{ .json = "{\"packages\":[{\"source\":\"npm:pkg\",\"autoload\":false}]}", .err = error.UnsupportedAutoload },
        .{ .json = "{\"skills\":[\"**/SKILL.md\"]}", .err = error.UnsupportedPattern },
        .{ .json = "{\"skills\":[\"!private\"]}", .err = error.UnsupportedPattern },
    };
    for (cases) |case| {
        var fixture: Fixture = .{};
        var input = test_input;
        input.settings_json = case.json;
        try std.testing.expectError(case.err, prepare(std.testing.allocator, input, fixture.reader()));
    }
    var fixture: Fixture = .{ .files = &package_files };
    var input = test_input;
    input.settings_json = "{\"packages\":[\"npm:@scope/pkg@9.9.9\"]}";
    try std.testing.expectError(error.VersionMismatch, prepare(std.testing.allocator, input, fixture.reader()));
}

fn allocationCase(alloc: std.mem.Allocator, previous: *const Profile) !void {
    var fixture: Fixture = .{ .files = &package_files };
    var input = test_input;
    input.settings_json = package_settings;
    var profile = prepare(alloc, input, fixture.reader()) catch |err| {
        try std.testing.expectEqualStrings("old", previous.default_model.?);
        try std.testing.expectEqualStrings("default_model", previous.diagnostics[0].key);
        try std.testing.expectEqualStrings("/profiles/选 定/settings.json", previous.diagnostics[0].source_path);
        return err;
    };
    defer profile.deinit();
}
test "pi profile allocator read sweep preserves previous profile and owned diagnostics" {
    var fixture: Fixture = .{};
    var input = test_input;
    input.settings_json = "{\"defaultModel\":\"old\",\"default_model\":\"SECRET_SENTINEL\",\"SECRET_KEY\":\"SECRET_VALUE\"}";
    var previous = try prepare(std.testing.allocator, input, fixture.reader());
    defer previous.deinit();
    try std.testing.checkAllAllocationFailures(std.testing.allocator, allocationCase, .{&previous});
    const failures = [_]ReadError{ error.AccessDenied, error.ReadFailed, error.TooLarge };
    for (failures) |failure| {
        var index: usize = 0;
        while (index < 3) : (index += 1) {
            var failing: Fixture = .{ .files = &package_files, .fail_at = index, .fail_error = failure };
            input.settings_json = package_settings;
            try std.testing.expectError(failure, prepare(std.testing.allocator, input, failing.reader()));
            try std.testing.expectEqualStrings("old", previous.default_model.?);
        }
    }
    const diagnostic_text = try std.fmt.allocPrint(std.testing.allocator, "{s}:{s},{s}:{s}", .{
        @tagName(previous.diagnostics[0].reason), previous.diagnostics[0].key, @tagName(previous.diagnostics[1].reason), previous.diagnostics[1].key,
    });
    defer std.testing.allocator.free(diagnostic_text);
    try oh.snap(@src(),
        \\[]u8
        \\  "stale_setting:default_model,unsupported_setting:unknown"
    ).expectEqual(diagnostic_text);
    const serialized = try std.json.Stringify.valueAlloc(std.testing.allocator, previous.diagnostics, .{});
    defer std.testing.allocator.free(serialized);
    try std.testing.expect(std.mem.indexOf(u8, serialized, "SECRET") == null);
}

test "pi profile all twelve observed package selections retain separate resource kinds" {
    const Installed = struct { name: []const u8, version: []const u8, pi: []const u8 };
    // Nonsecret source inventory captured 2026-10-21; no live package execution.
    const installed = [_]Installed{
        .{ .name = "pi-blackhole", .version = "0.5.3", .pi = "{\"extensions\":[\"./index.ts\"]}" },
        .{ .name = "pi-spark", .version = "0.23.1", .pi = "{\"extensions\":[\"./index.ts\"],\"themes\":[\"./themes\"]}" },
        .{ .name = "pi-files-widget-overlay", .version = "0.6.2", .pi = "{\"extensions\":[\"src/index.ts\"]}" },
        .{ .name = "pi-subagents", .version = "0.73.1", .pi = "{\"extensions\":[\"./index.js\"],\"skills\":[\"./skills\"],\"prompts\":[\"./prompts\"]}" },
        .{ .name = "pi-advisor-flow", .version = "0.8.3", .pi = "{\"extensions\":[\"./dist/index.js\"]}" },
        .{ .name = "pi-apply-patch", .version = "0.1.1", .pi = "{\"extensions\":[\"./src/index.ts\"]}" },
        .{ .name = "pi-web-access", .version = "0.33.0", .pi = "{\"extensions\":[\"./dist\"]}" },
        .{ .name = "compound-engineering-pi", .version = "0.2.4", .pi = "{\"extensions\":[\"./extensions\"],\"skills\":[\"./skills\"],\"prompts\":[\"./prompts\"]}" },
        .{ .name = "pi-plan", .version = "0.1.1", .pi = "{\"extensions\":[\"./extensions/plan\"]}" },
        .{ .name = "pi-simplify", .version = "0.2.3", .pi = "{\"extensions\":[\"dist/index.js\"]}" },
        .{ .name = "pi-undo", .version = "0.1.0", .pi = "{\"extensions\":[\"./index.ts\"]}" },
        .{ .name = "pi-worktree", .version = "1.3.3", .pi = "{\"extensions\":[\"./extensions/worktree.ts\"],\"skills\":[\"./skills\"]}" },
    };
    var fixture_arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer fixture_arena.deinit();
    const a = fixture_arena.allocator();
    var files: std.ArrayList(Fixture.File) = .empty;
    for (installed) |item| try files.append(a, .{
        .path = try std.fmt.allocPrint(a, "/profiles/选 定/npm/node_modules/{s}/package.json", .{item.name}),
        .bytes = try std.fmt.allocPrint(a, "{{\"name\":\"{s}\",\"version\":\"{s}\",\"pi\":{s}}}", .{ item.name, item.version, item.pi }),
    });
    var fixture: Fixture = .{ .files = files.items };
    var input = test_input;
    input.settings_json =
        \\{"packages":["npm:pi-blackhole@0.5.3","npm:pi-spark@0.23.1","npm:pi-files-widget-overlay@0.6.2","npm:pi-subagents","npm:pi-advisor-flow","npm:pi-apply-patch","npm:pi-web-access",{"source":"npm:compound-engineering-pi","extensions":[]},"npm:pi-plan","npm:pi-simplify","npm:pi-undo","npm:pi-worktree"]}
    ;
    var profile = try prepare(std.testing.allocator, input, fixture.reader());
    defer profile.deinit();
    var counts = [_]usize{ 0, 0, 0, 0 };
    var pending: usize = 0;
    for (profile.resources) |resource| if (resource.origin != .profile) {
        counts[@backingInt(resource.kind)] += 1;
    };
    for (profile.diagnostics) |diagnostic| if (diagnostic.reason == .pending_extension) {
        pending += 1;
    };
    const summary = try std.fmt.allocPrint(std.testing.allocator, "packages={d} ext={d} skill-plans={d} prompts={d} themes={d} pending={d} compound-empty={d} compound-skills-filter={any}", .{
        profile.packages.len, counts[0], counts[1], counts[2], counts[3], pending, profile.packages[7].filters.extensions.?.len, profile.packages[7].filters.skills,
    });
    defer std.testing.allocator.free(summary);
    try oh.snap(@src(),
        \\[]u8
        \\  "packages=12 ext=11 skill-plans=12 prompts=2 themes=1 pending=12 compound-empty=0 compound-skills-filter=null"
    ).expectEqual(summary);
}

test "pi profile Windows origins absolute equivalence and first provenance are stable" {
    var fixture: Fixture = .{};
    const input: Input = .{
        .profile_dir = "c:\\Profiles\\选 定",
        .home_dir = "C:/Users/user",
        .project_dir = "C:/projects/untrusted",
        .settings_json = "{\"skills\":[\"./nested/../技 能\",\"C:/Profiles/选 定/技 能\",\"c:/profiles/选 定/技 能\"]}",
    };
    var profile = try prepare(std.testing.allocator, input, fixture.reader());
    defer profile.deinit();
    const first = profile.resources[0];
    var count: usize = 0;
    for (profile.resources) |resource| if (resource.origin == .settings) {
        count += 1;
    };
    const summary = try std.fmt.allocPrint(std.testing.allocator, "count={d} path={s} root={s} relative={s} source={s} origin={s}", .{
        count, first.path, first.root, first.relative, first.source_path, @tagName(first.origin),
    });
    defer std.testing.allocator.free(summary);
    // source-derived, oracle pending: utils/paths.js:82-85 preserves the input drive.
    // Identity still deduplicates case-insensitively, keeping the first source spelling.
    try oh.snap(@src(),
        \\[]u8
        \\  "count=1 path=c:/Profiles/选 定/技 能 root=c:/Profiles/选 定 relative=./nested/../技 能 source=c:/Profiles/选 定/settings.json origin=settings"
    ).expectEqual(summary);
}

test "pi profile invalid manifests filters origins bounds and owned input rejection" {
    const Case = struct { bytes: []const u8, err: Error };
    const cases = [_]Case{
        .{ .bytes = "{", .err = error.InvalidJson },
        .{ .bytes = "{\"name\":\"pkg\",\"version\":\"1.0.0\",\"version\":\"2.0.0\"}", .err = error.DuplicateKey },
        .{ .bytes = "{\"name\":\"other\",\"version\":\"1.0.0\"}", .err = error.ManifestNameMismatch },
        .{ .bytes = "{\"name\":\"pkg\",\"version\":false}", .err = error.WrongType },
        .{ .bytes = "{\"name\":\"pkg\",\"version\":\"bad\"}", .err = error.InvalidSelection },
        .{ .bytes = "{\"name\":\"pkg\",\"version\":\"1.0.0\",\"pi\":{\"skills\":false}}", .err = error.WrongType },
        .{ .bytes = "{\"name\":\"pkg\",\"version\":\"1.0.0\",\"pi\":{\"extensions\":[\"**/*.ts\"]}}", .err = error.UnsupportedPattern },
    };
    var input = test_input;
    input.settings_json = "{\"packages\":[\"npm:pkg\"]}";
    for (cases) |case| {
        const files = [_]Fixture.File{.{ .path = "/profiles/选 定/npm/node_modules/pkg/package.json", .bytes = case.bytes }};
        var fixture: Fixture = .{ .files = &files };
        try std.testing.expectError(case.err, prepare(std.testing.allocator, input, fixture.reader()));
    }
    var fixture: Fixture = .{ .files = &package_files };
    input.settings_json = "{\"packages\":[{\"source\":\"npm:compound\",\"skills\":[\"outside\"]}]}";
    // Plain package filters are membership tests, not contained discovery paths.
    var nonmatching = try prepare(std.testing.allocator, input, fixture.reader());
    defer nonmatching.deinit();
    try std.testing.expectEqualStrings("outside", nonmatching.packages[0].filters.skills.?[0]);
    input.settings_json = "{}";
    input.profile_dir = "relative";
    try std.testing.expectError(error.InvalidOrigin, prepare(std.testing.allocator, input, fixture.reader()));
    input = test_input;
    input.settings_json = "{}";
    input.max_read_bytes = 1;
    try std.testing.expectError(error.TooLarge, prepare(std.testing.allocator, input, fixture.reader()));
    const mutable = try std.testing.allocator.dupe(u8, "{\"defaultModel\":\"owned\",\"default_model\":\"SECRET_VALUE\"}");
    input = test_input;
    input.settings_json = mutable;
    var empty: Fixture = .{};
    var profile = try prepare(std.testing.allocator, input, empty.reader());
    defer profile.deinit();
    @memset(mutable, 'x');
    std.testing.allocator.free(mutable);
    try std.testing.expectEqualStrings("owned", profile.default_model.?);
    try std.testing.expectEqualStrings("default_model", profile.diagnostics[0].key);
}

test "pi profile literal package filters empty kinds and duplicate conflicts are explicit" {
    var fixture: Fixture = .{ .files = &package_files };
    var input = test_input;
    input.settings_json = "{\"packages\":[{\"source\":\"npm:compound\",\"extensions\":[],\"skills\":[\"nested/技 能/topic\"],\"prompts\":[],\"themes\":[]},{\"source\":\"npm:compound\",\"extensions\":[],\"skills\":[\"nested/技 能/topic\"],\"prompts\":[],\"themes\":[]}]}";
    var profile = try prepare(std.testing.allocator, input, fixture.reader());
    defer profile.deinit();
    var selected: usize = 0;
    for (profile.resources) |resource| if (resource.origin == .package_filter) {
        selected += 1;
        try std.testing.expect(resource.kind == .skills);
        const plan = resource.skill_package orelse return error.TestUnexpectedResult;
        try std.testing.expectEqualStrings("nested/技 能/topic", plan.selection.?[0]);
        try std.testing.expectEqualStrings(profile.packages[0].root, plan.root);
        try std.testing.expectEqualStrings(profile.packages[0].root, resource.root);
        try std.testing.expectEqualStrings(profile.settings_path, resource.source_path);
    };
    try std.testing.expectEqual(@as(usize, 1), profile.packages.len);
    try std.testing.expectEqual(@as(usize, 1), selected);
    input.settings_json = "{\"packages\":[\"npm:compound\",{\"source\":\"npm:compound\",\"extensions\":[]}]}";
    try std.testing.expectError(error.InvalidSelection, prepare(std.testing.allocator, input, fixture.reader()));
}

test "pi profile POSIX root origin stays distinct from rejected UNC and tilde syntax" {
    var fixture: Fixture = .{};
    var input: Input = .{ .profile_dir = "/", .home_dir = "/", .project_dir = "/", .settings_json = "{\"skills\":[\"./技 能\"]}" };
    var profile = try prepare(std.testing.allocator, input, fixture.reader());
    defer profile.deinit();
    const summary = try std.fmt.allocPrint(std.testing.allocator, "settings={s} models={s} skill={s}", .{ profile.settings_path, profile.models_path, profile.resources[0].path });
    defer std.testing.allocator.free(summary);
    try oh.snap(@src(),
        \\[]u8
        \\  "settings=/settings.json models=/models.json skill=/技 能"
    ).expectEqual(summary);
    input.profile_dir = "//server/share";
    try std.testing.expectError(error.InvalidOrigin, prepare(std.testing.allocator, input, fixture.reader()));
    input.profile_dir = "/";
    input.settings_json = "{\"skills\":[\"~/shared\"]}";
    try std.testing.expectError(error.InvalidSelection, prepare(std.testing.allocator, input, fixture.reader()));
}

fn expectInvalidResourceOrigin(input: Input, fixture: *Fixture) !void {
    var unexpected = prepare(std.testing.allocator, input, fixture.reader()) catch |err| {
        try std.testing.expectEqual(error.InvalidOrigin, err);
        return;
    };
    unexpected.deinit();
    return error.TestExpectedError;
}

const unsupported_references = [_]struct { path: []const u8, local_alias: []const u8 }{
    .{ .path = "\\\\server\\share\\skills", .local_alias = "server/share/skills" },
    .{ .path = "\\\\.\\pipe\\skills", .local_alias = "pipe/skills" },
    .{ .path = "\\rooted\\skills", .local_alias = "rooted/skills" },
    .{ .path = "\\/server/share/skills", .local_alias = "server/share/skills" },
    .{ .path = "/\\server/share/skills", .local_alias = "server/share/skills" },
    .{ .path = "//server/share/skills", .local_alias = "server/share/skills" },
    .{ .path = "\\\\?\\C:\\skills", .local_alias = "skills" },
};
const resource_test_origins = [_][]const u8{ "/profiles/selected", "C:/Profiles/selected" };

test "pi profile R1 settings resources reject original UNC device and rooted references" {
    var test_arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer test_arena.deinit();
    const a = test_arena.allocator();
    for (resource_test_origins) |origin| {
        for (unsupported_references) |reference| {
            const paths = [_][]const u8{reference.path};
            var input = test_input;
            input.profile_dir = origin;
            input.settings_json = try std.json.Stringify.valueAlloc(a, .{ .skills = &paths }, .{});
            var fixture: Fixture = .{};
            try expectInvalidResourceOrigin(input, &fixture);
        }
    }
}

test "pi profile R1 manifest and package filters reject original UNC device and rooted references" {
    const Selection = struct { source: []const u8, skills: []const []const u8 };
    var test_arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer test_arena.deinit();
    const a = test_arena.allocator();
    for (resource_test_origins) |origin| {
        for (unsupported_references) |reference| {
            const paths = [_][]const u8{reference.path};
            const manifest_path = try std.fmt.allocPrint(a, "{s}/npm/node_modules/pkg/package.json", .{origin});
            const files = [_]Fixture.File{.{
                .path = manifest_path,
                .bytes = try std.json.Stringify.valueAlloc(a, .{ .name = "pkg", .version = "1.0.0", .pi = .{ .skills = &paths } }, .{}),
            }};
            var input = test_input;
            input.profile_dir = origin;
            input.settings_json = "{\"packages\":[\"npm:pkg\"]}";
            var fixture: Fixture = .{ .files = &files };
            try expectInvalidResourceOrigin(input, &fixture);

            // The old re-anchoring would select this unrelated local alias.
            const declared = [_][]const u8{reference.local_alias};
            const filter_files = [_]Fixture.File{.{
                .path = manifest_path,
                .bytes = try std.json.Stringify.valueAlloc(a, .{ .name = "pkg", .version = "1.0.0", .pi = .{ .skills = &declared } }, .{}),
            }};
            const selections = [_]Selection{.{ .source = "npm:pkg", .skills = &paths }};
            input.settings_json = try std.json.Stringify.valueAlloc(a, .{ .packages = &selections }, .{});
            var filter_fixture: Fixture = .{ .files = &filter_files };
            try expectInvalidResourceOrigin(input, &filter_fixture);
        }
    }
}

test "pi profile R1 ordinary relative backslashes and drive absolute resources retain meaning" {
    var test_arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer test_arena.deinit();
    const a = test_arena.allocator();
    var actual: [2][]const u8 = undefined;
    for (resource_test_origins, 0..) |origin, index| {
        const paths = [_][]const u8{ "nested\\skills", "D:\\Shared\\skills" };
        var input = test_input;
        input.profile_dir = origin;
        input.settings_json = try std.json.Stringify.valueAlloc(a, .{ .skills = &paths }, .{});
        var fixture: Fixture = .{};
        var profile = try prepare(std.testing.allocator, input, fixture.reader());
        defer profile.deinit();
        actual[index] = try std.fmt.allocPrint(a, "{s}|{s}", .{ profile.resources[0].path, profile.resources[1].path });
    }
    const summary = try std.mem.join(a, ";", &actual);
    try oh.snap(@src(),
        \\[]u8
        \\  "/profiles/selected/nested/skills|D:/Shared/skills;C:/Profiles/selected/nested/skills|D:/Shared/skills"
    ).expectEqual(summary);
}

test "CA1D settings defaultTools is Pi's default active tool list, kept in order" {
    const alloc = std.testing.allocator;
    var fixture: Fixture = .{};
    var input = test_input;
    input.settings_json = "{\"defaultTools\":[\"read\",\"grep\",\"web_fetch\"],\"defaultModel\":\"m\"}";
    var profile = try prepare(alloc, input, fixture.reader());
    defer profile.deinit();
    const names = profile.default_tools orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(usize, 3), names.len);
    try std.testing.expectEqualStrings("read", names[0]);
    try std.testing.expectEqualStrings("grep", names[1]);
    try std.testing.expectEqualStrings("web_fetch", names[2]);
    // A supported setting is not reported as unsupported.
    for (profile.diagnostics) |item| try std.testing.expect(item.reason != .unsupported_setting);

    input.settings_json = "{\"defaultTools\":[]}";
    var empty = try prepare(alloc, input, fixture.reader());
    defer empty.deinit();
    try std.testing.expect(empty.default_tools != null);
    try std.testing.expectEqual(@as(usize, 0), empty.default_tools.?.len);

    input.settings_json = "{}";
    var absent = try prepare(alloc, input, fixture.reader());
    defer absent.deinit();
    try std.testing.expect(absent.default_tools == null);
}

test "IR8 tuiMode: the profile's settings.json carries pi's tuiMode" {
    // pi v1.4.0 `core/settings-manager.js:987-989` reads `tuiMode` from the
    // merged settings; the profile's settings.json is pi's global layer. The
    // value is kept raw, because `getTuiMode` coerces it (`"regular"` or the
    // default) instead of refusing the file.
    const alloc = std.testing.allocator;
    var fixture: Fixture = .{};
    var input = test_input;
    input.settings_json = "{\"tuiMode\":\"regular\"}";
    var regular = try prepare(alloc, input, fixture.reader());
    defer regular.deinit();
    try std.testing.expectEqualStrings("regular", regular.tui_mode.?.string);
    // It is a key pz knows: setting it is not an unsupported setting. (The
    // profile's extensions directory is a pending extension, which is not
    // about this key.)
    for (regular.diagnostics) |item| try std.testing.expect(item.reason != .unsupported_setting);

    // A value pi folds into its default is still read, not refused.
    input.settings_json = "{\"tuiMode\":\"hologram\"}";
    var unknown = try prepare(alloc, input, fixture.reader());
    defer unknown.deinit();
    try std.testing.expectEqualStrings("hologram", unknown.tui_mode.?.string);

    // A settings file without the key leaves it unset.
    input.settings_json = "{}";
    var absent = try prepare(alloc, input, fixture.reader());
    defer absent.deinit();
    try std.testing.expect(absent.tui_mode == null);
}

test "IR5 profile: showHardwareCursor is read, and absent stays absent" {
    // pi v1.4.0 `core/settings-manager.js:1089-1091`: `showHardwareCursor ?? PI_HARDWARE_CURSOR === "1"`,
    // so an absent key is not `false`: it is what lets the variable decide.
    const alloc = std.testing.allocator;
    var fixture: Fixture = .{};
    var input = test_input;

    input.settings_json = "{\"showHardwareCursor\":true}";
    var on = try prepare(alloc, input, fixture.reader());
    defer on.deinit();
    try std.testing.expectEqual(true, on.show_hardware_cursor.?);
    // The key is one pz acts on now, not an unsupported key of pi's schema.
    for (on.diagnostics) |item| try std.testing.expect(item.reason != .unsupported_setting);

    input.settings_json = "{\"showHardwareCursor\":false}";
    var off = try prepare(alloc, input, fixture.reader());
    defer off.deinit();
    try std.testing.expectEqual(false, off.show_hardware_cursor.?);

    input.settings_json = "{}";
    var absent = try prepare(alloc, input, fixture.reader());
    defer absent.deinit();
    try std.testing.expect(absent.show_hardware_cursor == null);

    // pi validates nothing, but pz reads the key as a boolean: a value that is
    // not one is a settings file pz refuses, by name.
    input.settings_json = "{\"showHardwareCursor\":\"yes\"}";
    try std.testing.expectError(error.WrongType, prepare(alloc, input, fixture.reader()));
}

test "CA1D settings defaultTools truthy non-iterables and non-string array names fail explicitly" {
    const alloc = std.testing.allocator;
    var fixture: Fixture = .{};
    var input = test_input;
    // source-derived, oracle pending: settings-manager.js:916-919 throws TypeError for
    // truthy non-iterables. Non-string array elements remain an explicit pz restriction.
    for ([_][]const u8{ "{\"defaultTools\":7}", "{\"defaultTools\":{}}", "{\"defaultTools\":true}", "{\"defaultTools\":[\"read\",3]}" }) |settings| {
        input.settings_json = settings;
        try std.testing.expectError(error.WrongType, prepare(alloc, input, fixture.reader()));
    }
}
