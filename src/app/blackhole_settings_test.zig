//! Row P17, part D: the settings of the owner's `pi-blackhole` 0.5.3 overlay,
//! replayed against the package's own `ConfigManager` (`blackhole-settings.ts`
//! over `config-manager.ts`), run under Node on temporary config directories
//! (`blackhole_settings_oracle.json`).
const std = @import("std");
const iog = @import("iog");
const st = @import("blackhole_settings.zig");

const oracle_json = @embedFile("blackhole_settings_oracle.json");
const Value = std.json.Value;
const ObjectMap = std.json.ObjectMap;
const Allocator = std.mem.Allocator;

fn get(v: Value, key: []const u8) Value {
    return v.object.get(key) orelse std.debug.panic("oracle lacks {s}", .{key});
}

fn num(v: Value) f64 {
    return switch (v) {
        .integer => |n| @floatFromInt(n),
        .float => |f| f,
        else => std.debug.panic("not a number", .{}),
    };
}

fn expectStringList(want: []const Value, got: []const []const u8) !void {
    try std.testing.expectEqual(want.len, got.len);
    for (want, got) |w, g| try std.testing.expectEqualStrings(w.string, g);
}

/// Two JSON values equal the way the package compares them: numbers by value,
/// objects without regard to key order.
fn jsonEqual(a: Value, b: Value) bool {
    const na: ?f64 = switch (a) {
        .integer => |n| @floatFromInt(n),
        .float => |f| f,
        else => null,
    };
    if (na) |x| {
        return switch (b) {
            .integer => |n| x == @as(f64, @floatFromInt(n)),
            .float => |f| x == f,
            else => false,
        };
    }
    if (std.meta.activeTag(a) != std.meta.activeTag(b)) return false;
    return switch (a) {
        .null => true,
        .bool => |v| v == b.bool,
        .string => |v| std.mem.eql(u8, v, b.string),
        .array => |v| blk: {
            if (v.items.len != b.array.items.len) break :blk false;
            for (v.items, b.array.items) |p, q| if (!jsonEqual(p, q)) break :blk false;
            break :blk true;
        },
        .object => |v| blk: {
            if (v.count() != b.object.count()) break :blk false;
            var it = v.iterator();
            while (it.next()) |entry| {
                const other = b.object.get(entry.key_ptr.*) orelse break :blk false;
                if (!jsonEqual(entry.value_ptr.*, other)) break :blk false;
            }
            break :blk true;
        },
        else => false,
    };
}

fn expectObjects(want: Value, got: ObjectMap, what: []const u8) !void {
    if (!jsonEqual(want, .{ .object = got })) {
        const text = std.json.Stringify.valueAlloc(std.testing.allocator, Value{ .object = got }, .{ .whitespace = .indent_2 }) catch "?";
        defer if (!std.mem.eql(u8, text, "?")) std.testing.allocator.free(text);
        const expected = std.json.Stringify.valueAlloc(std.testing.allocator, want, .{ .whitespace = .indent_2 }) catch "?";
        defer if (!std.mem.eql(u8, expected, "?")) std.testing.allocator.free(expected);
        std.debug.print("{s} differs\nexpected {s}\n     got {s}\n", .{ what, expected, text });
        return error.TestExpectedEqual;
    }
}

test "P17-D settings: the fields, their labels, ranges and defaults are the package's" {
    var parsed = try std.json.parseFromSlice(Value, std.testing.allocator, oracle_json, .{});
    defer parsed.deinit();
    const want = get(parsed.value, "catalogue").array.items;
    try std.testing.expectEqual(want.len, st.fields.len);
    var has_default: usize = 0;
    for (want, st.fields) |w, f| {
        try std.testing.expectEqualStrings(get(w, "key").string, f.key);
        const type_name = get(w, "type").string;
        const kind: st.Kind = if (std.mem.eql(u8, type_name, "enum")) .choice else if (std.mem.eql(u8, type_name, "boolean")) .toggle else .number;
        try std.testing.expectEqual(kind, f.kind);
        try std.testing.expectEqualStrings(get(w, "label").string, f.label);
        try std.testing.expectEqualStrings(get(w, "description").string, f.description);
        if (w.object.get("options")) |options| {
            try expectStringList(options.array.items, f.options);
            const labels = get(w, "optionLabels");
            for (f.options, f.option_labels) |o, label| try std.testing.expectEqualStrings(labels.object.get(o).?.string, label);
        } else {
            try std.testing.expectEqual(@as(usize, 0), f.options.len);
        }
        if (w.object.get("valueDescriptions")) |vd| {
            try std.testing.expectEqualStrings(get(vd, "on").string, f.on_description);
            try std.testing.expectEqualStrings(get(vd, "off").string, f.off_description);
        }
        inline for (.{ .{ "min", "min" }, .{ "max", "max" }, .{ "step", "step" } }) |pair| {
            if (w.object.get(pair[0])) |v| {
                try std.testing.expectEqual(num(v), @field(f, pair[1]).?);
            } else {
                try std.testing.expect(@field(f, pair[1]) == null);
            }
        }
        try std.testing.expectEqual(w.object.get("integer") != null, f.integer);
        const value = get(w, "value");
        switch (f.initial) {
            .string => |s| try std.testing.expectEqualStrings(value.string, s),
            .number => |n| try std.testing.expectEqual(num(value), n),
            .boolean => |b| try std.testing.expectEqual(value.bool, b),
        }
        if (f.has_default) has_default += 1;
    }
    try std.testing.expectEqual(@as(usize, 24), has_default);

    // The defaults and the environment map.
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    try expectObjects(get(parsed.value, "defaults"), try st.defaults(arena_state.allocator()), "defaults");
    try expectStringList(get(parsed.value, "defaultsKeys").array.items, &st.defaults_keys);
    const env_map = get(parsed.value, "envMap").object;
    try std.testing.expectEqual(env_map.count(), st.env_vars.len);
    for (st.env_vars) |pair| try std.testing.expectEqualStrings(env_map.get(pair[0]).?.string, pair[1]);

    // The preset field lists the user's presets after the built-in one.
    const arena = arena_state.allocator();
    const preset_field = st.fieldOf("compactAfterPreset").?;
    var cfg: ObjectMap = .empty;
    const presets = try std.json.parseFromSliceLeaky(Value, arena, "{\"fast\":[],\"aaa\":[]}", .{});
    try cfg.put(arena, "compactAfterPresets", presets);
    const options = try st.optionsOf(arena, preset_field, cfg);
    try expectStringList(get(get(parsed.value, "presetOptions"), "options").array.items, options);
    const labels = get(get(parsed.value, "presetOptions"), "optionLabels");
    for (options) |o| try std.testing.expectEqualStrings(labels.object.get(o).?.string, try st.optionLabel(arena, preset_field, o));
}

fn layerOf(name: []const u8) st.Layer {
    return std.meta.stringToEnum(st.Layer, name).?;
}

fn scopeOf(name: []const u8) st.Scope {
    return std.meta.stringToEnum(st.Scope, name).?;
}

fn readFileText(arena: Allocator, dir: []const u8) !?[]const u8 {
    const path = try std.fs.path.join(arena, &.{ dir, st.config_file });
    const file = iog.openFileAbsolute(path, .{}) catch return null;
    defer iog.close(file);
    return try iog.readFileAllocHandle(arena, file, 1 << 20);
}

fn expectFile(want: Value, got: ?[]const u8, what: []const u8) !void {
    if (want == .null) {
        if (got != null) std.debug.print("{s}: expected no file, got:\n{s}\n", .{ what, got.? });
        try std.testing.expect(got == null);
        return;
    }
    try std.testing.expect(got != null);
    std.testing.expectEqualStrings(want.string, got.?) catch |err| {
        std.debug.print("{s} file differs\n", .{what});
        return err;
    };
}

test "P17-D settings: the layers, the validation, the save, reset and delete are the package's" {
    const alloc = std.testing.allocator;
    var parsed = try std.json.parseFromSlice(Value, alloc, oracle_json, .{});
    defer parsed.deinit();

    var steps_run: usize = 0;
    for (get(parsed.value, "scenarios").array.items) |scenario| {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        var arena_state = std.heap.ArenaAllocator.init(alloc);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        try iog.makePath(tmp.dir, "agent/pi-blackhole");
        try iog.makePath(tmp.dir, "cwd/.pi");
        const gdir = try iog.realpathAlloc(arena, tmp.dir, "agent/pi-blackhole");
        const pdir = try iog.realpathAlloc(arena, tmp.dir, "cwd/.pi");
        if (get(scenario, "global") != .null) try iog.writeFile(tmp.dir, "agent/pi-blackhole/" ++ st.config_file, get(scenario, "global").string);
        if (get(scenario, "project") != .null) {
            try iog.writeFile(tmp.dir, "cwd/.pi/" ++ st.config_file, get(scenario, "project").string);
        } else {
            // The package creates `.pi` on the first project save only.
            try tmp.dir.deleteDir(iog.get(), "cwd/.pi");
        }
        var env_map = std.process.Environ.Map.init(arena);
        var env_it = get(scenario, "env").object.iterator();
        while (env_it.next()) |entry| try env_map.put(entry.key_ptr.*, entry.value_ptr.*.string);
        const env: st.Env = .{ .map = &env_map };
        const paths: st.Paths = .{ .global_dir = gdir, .project_dir = pdir };
        const name = get(scenario, "name").string;

        // Deliberate safety divergence from the frozen package: never
        // replace malformed files with defaults on save or reset.
        if (std.mem.eql(u8, name, "malformed and empty files")) {
            const loaded = try st.loadWithWarnings(arena, paths, env);
            try std.testing.expectEqual(@as(usize, 2), loaded.warnings.len);
            try std.testing.expectError(error.ConfigMalformed, st.inspect(arena, paths, env));
            try std.testing.expectError(error.ConfigMalformed, st.save(arena, paths, .global, loaded.config));
            try std.testing.expectError(error.ConfigMalformed, st.resetScope(arena, paths, .project));
            try expectFile(get(scenario, "global"), try readFileText(arena, gdir), name);
            try expectFile(get(scenario, "project"), try readFileText(arena, pdir), name);
            continue;
        }

        for (get(scenario, "steps").array.items) |step| {
            steps_run += 1;
            const op = get(step, "op").string;
            if (std.mem.eql(u8, op, "load")) {
                const loaded = try st.loadWithWarnings(arena, paths, env);
                try expectObjects(get(step, "config"), loaded.config, name);
                const warnings = get(step, "warnings").array.items;
                try std.testing.expectEqual(warnings.len, loaded.warnings.len);
                for (warnings, loaded.warnings) |w, got| {
                    try std.testing.expectEqualStrings(get(w, "key").string, got.key);
                    try std.testing.expectEqualStrings(get(w, "message").string, got.message);
                }
            } else if (std.mem.eql(u8, op, "layer")) {
                const values = try st.layerValues(arena, paths, env, layerOf(get(step, "scope").string));
                try expectObjects(get(step, "values"), values, name);
            } else if (std.mem.eql(u8, op, "inspect")) {
                const inspection = try st.inspect(arena, paths, env);
                const winners = get(step, "winners").object;
                try std.testing.expectEqual(winners.count(), inspection.winners.count());
                var it = winners.iterator();
                while (it.next()) |entry| {
                    const got = inspection.winner(entry.key_ptr.*) orelse {
                        std.debug.print("{s}: no winner for {s}\n", .{ name, entry.key_ptr.* });
                        return error.TestExpectedEqual;
                    };
                    try std.testing.expectEqualStrings(entry.value_ptr.*.string, @tagName(got));
                }
                const layers = get(step, "layers").object;
                const env_keys = layers.get("env").?.array.items;
                try std.testing.expectEqual(env_keys.len, inspection.env_keys.len);
                for (env_keys) |k| {
                    var found = false;
                    for (inspection.env_keys) |g| if (std.mem.eql(u8, g, k.string)) {
                        found = true;
                    };
                    try std.testing.expect(found);
                }
            } else if (std.mem.eql(u8, op, "save")) {
                const scope = scopeOf(get(step, "scope").string);
                var values = try st.layerValues(arena, paths, env, if (scope == .global) .global else .project);
                var edits = get(step, "edits").object.iterator();
                while (edits.next()) |entry| try values.put(arena, entry.key_ptr.*, entry.value_ptr.*);
                const validated = try st.validate(arena, values, env);
                const dir = if (scope == .project) pdir else gdir;
                const existed = (try readFileText(arena, dir)) != null;
                try std.testing.expectEqual(get(step, "existed").bool, existed);
                const result = st.save(arena, paths, scope, validated) catch |err| {
                    std.debug.print("{s}: save failed with {s}\n", .{ name, @errorName(err) });
                    return err;
                };
                const want = get(step, "result");
                try std.testing.expectEqual(get(want, "created").bool, result.created);
                try std.testing.expectEqual(get(want, "changed").bool, result.changed);
                try expectFile(get(step, "file"), try readFileText(arena, dir), name);
            } else if (std.mem.eql(u8, op, "reset")) {
                const scope = scopeOf(get(step, "scope").string);
                try st.resetScope(arena, paths, scope);
                try expectFile(get(step, "file"), try readFileText(arena, if (scope == .project) pdir else gdir), name);
            } else if (std.mem.eql(u8, op, "delete")) {
                const scope = scopeOf(get(step, "scope").string);
                try st.deleteScope(arena, paths, scope);
                try expectFile(get(step, "file"), try readFileText(arena, if (scope == .project) pdir else gdir), name);
            } else unreachable;
        }
    }
    try std.testing.expect(steps_run >= 30);
}
