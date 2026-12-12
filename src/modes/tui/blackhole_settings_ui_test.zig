//! Row P17, part D: the settings flow of the owner's `pi-blackhole` 0.5.3
//! package (`src/pi-base/settings/config-flow.ts`, `body.ts`, `scope-selector.ts`,
//! `confirm.ts`), driven key by key. The model under it is replayed against the
//! package's own `ConfigManager` (`app/blackhole_settings_test.zig`); these tests
//! check the flow: what each screen shows, what each key does, what lands on disk.
const std = @import("std");
const iog = @import("iog");
const ui = @import("blackhole_settings_ui.zig");
const box = @import("blackhole_box.zig");
const st = @import("../../app/blackhole_settings.zig");

const Allocator = std.mem.Allocator;

const Fixture = struct {
    tmp: std.testing.TmpDir,
    arena: std.heap.ArenaAllocator,
    env: std.process.Environ.Map,
    flow: ui.Flow,
    global_dir: []const u8,
    project_dir: []const u8,

    fn init(self: *Fixture, alloc: Allocator) !void {
        self.tmp = std.testing.tmpDir(.{});
        self.arena = std.heap.ArenaAllocator.init(alloc);
        const a = self.arena.allocator();
        try iog.makePath(self.tmp.dir, "agent/pi-blackhole");
        try iog.makePath(self.tmp.dir, "cwd");
        self.global_dir = try iog.realpathAlloc(a, self.tmp.dir, "agent/pi-blackhole");
        const cwd = try iog.realpathAlloc(a, self.tmp.dir, "cwd");
        self.project_dir = try std.fs.path.join(a, &.{ cwd, ".pi" });
        self.env = std.process.Environ.Map.init(a);
        self.flow = try ui.Flow.init(a, .{ .global_dir = self.global_dir, .project_dir = self.project_dir }, .{ .map = &self.env });
        self.flow.terminal_rows = 40;
    }

    fn deinit(self: *Fixture) void {
        self.arena.deinit();
        self.tmp.cleanup();
    }

    fn key(self: *Fixture, k: ui.Key) !ui.Outcome {
        var scratch = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer scratch.deinit();
        return self.flow.handleKey(scratch.allocator(), k);
    }

    fn type_(self: *Fixture, text: []const u8) !void {
        for (text) |c| _ = try self.key(.{ .char = c });
    }

    /// The text of every row of the framed screen at `width`.
    fn rows(self: *Fixture, scratch: Allocator, width: usize) ![]const []const u8 {
        const frame_rows = try self.flow.render(scratch, width);
        const out = try scratch.alloc([]const u8, frame_rows.len);
        for (frame_rows, out) |row, *slot| slot.* = try box.rowText(scratch, row);
        return out;
    }

    fn has(self: *Fixture, needle: []const u8) !bool {
        var scratch = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer scratch.deinit();
        for (try self.rows(scratch.allocator(), 100)) |row| {
            if (std.mem.indexOf(u8, row, needle) != null) return true;
        }
        return false;
    }

    fn globalFile(self: *Fixture) ?[]const u8 {
        const a = self.arena.allocator();
        const path = std.fs.path.join(a, &.{ self.global_dir, st.config_file }) catch return null;
        const file = iog.openFileAbsolute(path, .{}) catch return null;
        defer iog.close(file);
        return iog.readFileAllocHandle(a, file, 1 << 20) catch null;
    }
};

test "P17-D settings flow: the selector lists the package's entries and takes its keys" {
    var f: Fixture = undefined;
    try f.init(std.testing.allocator);
    defer f.deinit();
    var scratch_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer scratch_state.deinit();
    const rows = try f.rows(scratch_state.allocator(), 100);
    // The frame: the title pill, the subtitle, then the entries (`scope-selector.ts:33-83`).
    try std.testing.expect(std.mem.startsWith(u8, rows[0], "╭── pi-blackhole ─"));
    try std.testing.expect(std.mem.indexOf(u8, rows[1], "Configure settings for pi-blackhole") != null);
    const wanted = [_][]const u8{
        "▌ 1. Display all settings",
        "  2. Configure Global settings",
        "  3. Configure Project local settings",
        "  Configure Session settings (session not initialized)",
        "  4. Display Changelog",
        "↑↓ select · 1-4 choose · home/end top/bottom · enter/space confirm · esc cancel",
    };
    for (wanted) |needle| {
        var found = false;
        for (rows) |row| if (std.mem.indexOf(u8, row, needle) != null) {
            found = true;
        };
        if (!found) std.debug.print("missing: {s}\n", .{needle});
        try std.testing.expect(found);
    }
    // ↑ wraps to the last available entry, ↓ back; the number keys choose.
    _ = try f.key(.up);
    try std.testing.expect(try f.has("▌ 4. Display Changelog"));
    _ = try f.key(.down);
    try std.testing.expect(try f.has("▌ 1. Display all settings"));
    try std.testing.expect(try f.key(.{ .char = '4' }) == .changelog);
    try std.testing.expect(try f.key(.esc) == .close);
    try std.testing.expect(try f.key(.{ .char = '2' }) == .keep);
    try std.testing.expect(f.flow.screen == .edit);
}

test "P17-D settings flow: edit mode shows the fields, cycles an enum and marks the unsaved change" {
    var f: Fixture = undefined;
    try f.init(std.testing.allocator);
    defer f.deinit();
    _ = try f.key(.{ .char = '2' });
    var scratch_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer scratch_state.deinit();
    var rows = try f.rows(scratch_state.allocator(), 100);
    try std.testing.expect(std.mem.indexOf(u8, rows[0], "pi-blackhole — Global") != null);
    try std.testing.expect(try f.has("Search settings..."));
    try std.testing.expect(try f.has("(nonexistent — will be created on save)"));
    try std.testing.expect(try f.has("▌ Compaction mode"));
    try std.testing.expect(try f.has("auto — trigger on threshold"));
    // The focused row's description and its key hints.
    try std.testing.expect(try f.has("auto=trigger on threshold, manual=only /blackhole"));
    try std.testing.expect(try f.has("enter/space cycle · ←/→ prev/next"));
    try std.testing.expect(try f.has("Save"));
    try std.testing.expect(try f.has("Delete"));
    try std.testing.expect(!(try f.has("Unsaved")));

    _ = try f.key(.enter);
    try std.testing.expect(try f.has("manual — only /blackhole"));
    try std.testing.expect(try f.has("● Unsaved"));
    // ← goes back one option.
    _ = try f.key(.left);
    try std.testing.expect(try f.has("auto — trigger on threshold"));
    try std.testing.expect(!(try f.has("● Unsaved")));
    // ← from the first option wraps to the last (`prevCycleValue`).
    _ = try f.key(.left);
    // The row is cut at the frame, as the package's `truncateToWidth` cuts it.
    try std.testing.expect(try f.has("off — auto:Pi handles"));
    rows = try f.rows(scratch_state.allocator(), 100);
    try std.testing.expect(rows.len > 10);
}

test "P17-D settings flow: a boolean toggles, a number steps and is edited inline with the package's errors" {
    var f: Fixture = undefined;
    try f.init(std.testing.allocator);
    defer f.deinit();
    _ = try f.key(.{ .char = '2' });

    // The search line narrows the rows (a fuzzy match over label, description and key).
    try f.type_("observeaftertokens");
    try std.testing.expect(try f.has("Observer threshold"));
    try std.testing.expect(!(try f.has("Compaction mode")));
    _ = try f.key(.ctrl_u);
    try std.testing.expect(try f.has("Compaction mode"));

    // The eleventh row is the boolean "Observational memory": Enter toggles it.
    for (0..10) |_| _ = try f.key(.down);
    try std.testing.expect(try f.has("▌ Observational memory"));
    try std.testing.expect(try f.has("[✓] on"));
    try std.testing.expect(try f.has("Enable OM workers (observer, reflector, dropper) and content injection"));
    _ = try f.key(.enter);
    try std.testing.expect(try f.has("[ ] off"));
    try std.testing.expect(try f.has("● Unsaved"));
    // ← does nothing when it is already off, → turns it back on.
    _ = try f.key(.left);
    try std.testing.expect(try f.has("[ ] off"));
    _ = try f.key(.right);
    try std.testing.expect(try f.has("[✓] on"));
    try std.testing.expect(!(try f.has("● Unsaved")));

    // The thirteenth row, a number with a step: → steps up by the step.
    _ = try f.key(.down);
    _ = try f.key(.down);
    try std.testing.expect(try f.has("▌ Observer threshold"));
    try std.testing.expect(try f.has("15000"));
    _ = try f.key(.right);
    try std.testing.expect(try f.has("16000"));
    try std.testing.expect(try f.has("range: 1000"));

    // Enter starts an inline edit; a bad entry keeps the editor open with the package's message.
    _ = try f.key(.enter);
    try std.testing.expect(try f.has("enter save · esc cancel"));
    _ = try f.key(.ctrl_u);
    try f.type_("abc");
    _ = try f.key(.enter);
    try std.testing.expect(try f.has("Not a number: 'abc'"));
    _ = try f.key(.ctrl_u);
    try f.type_("999");
    _ = try f.key(.enter);
    try std.testing.expect(try f.has("Must be ≥ 1000"));
    _ = try f.key(.ctrl_u);
    _ = try f.key(.enter);
    try std.testing.expect(try f.has("Expected a number"));
    _ = try f.key(.ctrl_u);
    try f.type_("25000");
    _ = try f.key(.enter);
    try std.testing.expect(try f.has("25000"));
    try std.testing.expect(!(try f.has("enter save · esc cancel")));
    // Esc cancels an edit without touching the value.
    _ = try f.key(.enter);
    try f.type_("9");
    _ = try f.key(.esc);
    try std.testing.expect(try f.has("25000"));
    // A step past the maximum wraps to the minimum (`stepUp`).
    _ = try f.key(.enter);
    _ = try f.key(.ctrl_u);
    try f.type_("200000");
    _ = try f.key(.enter);
    _ = try f.key(.right);
    try std.testing.expect(try f.has("1000"));
}

test "P17-D settings flow: a space on a boolean toggles it and lands in the search line, as body.ts does" {
    var f: Fixture = undefined;
    try f.init(std.testing.allocator);
    defer f.deinit();
    _ = try f.key(.{ .char = '2' });
    for (0..10) |_| _ = try f.key(.down);
    _ = try f.key(.{ .char = ' ' });
    // The search is " " (the query trims to nothing) and the selection went back to the top.
    try std.testing.expect(try f.has("▌ Compaction mode"));
    try std.testing.expect(!(try f.has("Search settings...")));
    for (0..10) |_| _ = try f.key(.down);
    try std.testing.expect(try f.has("[ ] off"));
}

test "PZZ Blackhole idle picker labels only an applicable source" {
    var f: Fixture = undefined;
    try f.init(std.testing.allocator);
    defer f.deinit();
    const a = f.arena.allocator();
    const global = try std.json.parseFromSliceLeaky(std.json.Value, a, "{\"providerIdleTimeoutMs\":7000}", .{});
    const project = try std.json.parseFromSliceLeaky(std.json.Value, a, "{\"providerIdleTimeoutMs\":-1}", .{});
    try st.writeConfig(a, f.global_dir, global.object);
    try st.writeConfig(a, f.project_dir, project.object);
    try f.env.put("PI_BLACKHOLE_PROVIDER_IDLE_TIMEOUT_MS", "1e22");
    _ = try f.key(.{ .char = '3' });
    try f.type_("provideridletimeoutms");
    try std.testing.expect(try f.has("Inherit"));
    try std.testing.expect(try f.has("(from Global)"));
    try f.env.put("PI_BLACKHOLE_PROVIDER_IDLE_TIMEOUT_MS", "0");
    try std.testing.expect(try f.has("(from env)"));
}

test "PZZ Blackhole idle picker distinguishes inherited, disabled and a value" {
    var f: Fixture = undefined;
    try f.init(std.testing.allocator);
    defer f.deinit();
    _ = try f.key(.{ .char = '2' });
    try f.type_("provideridletimeoutms");
    try std.testing.expect(try f.has("Inherit"));
    _ = try f.key(.enter);
    _ = try f.key(.enter);
    try std.testing.expect(try f.has("Inherit"));
    _ = try f.key(.right);
    try std.testing.expect(try f.has("1000"));
    _ = try f.key(.left);
    try std.testing.expect(try f.has("Disabled"));
    _ = try f.key(.enter);
    _ = try f.key(.ctrl_u);
    _ = try f.key(.enter);
    try std.testing.expect(try f.has("Inherit"));
    try std.testing.expect(!(try f.has("Unsaved")));
}

test "PZZ Blackhole reset and resave keeps the project idle timeout inherited" {
    var f: Fixture = undefined;
    try f.init(std.testing.allocator);
    defer f.deinit();
    const a = f.arena.allocator();
    const global = try std.json.parseFromSliceLeaky(std.json.Value, a, "{\"providerIdleTimeoutMs\":250}", .{});
    const project = try std.json.parseFromSliceLeaky(std.json.Value, a, "{\"providerIdleTimeoutMs\":0}", .{});
    try st.writeConfig(a, f.global_dir, global.object);
    try st.writeConfig(a, f.project_dir, project.object);
    _ = try f.key(.{ .char = '3' });
    _ = try f.key(.ctrl_r);
    _ = try f.key(.{ .char = 'y' });
    _ = try f.key(.enter);
    _ = try f.key(.ctrl_s);
    try std.testing.expect(try f.key(.{ .char = 'y' }) == .close);
    const saved = (try st.readConfig(a, f.project_dir)).?;
    try std.testing.expect(!saved.contains(st.idle_key));
    const effective = try st.layerValues(a, f.flow.paths, f.flow.env, .project);
    try std.testing.expectEqual(@as(i64, 250), effective.get(st.idle_key).?.integer);
}

test "PZZ Blackhole idle picker saves custom milliseconds and clears only its own override" {
    var f: Fixture = undefined;
    try f.init(std.testing.allocator);
    defer f.deinit();
    const a = f.arena.allocator();
    const keep = try std.json.parseFromSliceLeaky(std.json.Value, a, "{\"future\":\"keep\"}", .{});
    try st.writeConfig(a, f.global_dir, keep.object);
    _ = try f.key(.{ .char = '2' });
    try f.type_("provideridletimeoutms");
    _ = try f.key(.enter);
    _ = try f.key(.ctrl_u);
    try f.type_("1.5");
    _ = try f.key(.enter);
    try std.testing.expect(try f.has("Expected an integer"));
    _ = try f.key(.ctrl_u);
    try f.type_("250");
    _ = try f.key(.enter);
    _ = try f.key(.ctrl_s);
    try std.testing.expect(try f.key(.{ .char = 'y' }) == .close);
    const first = (try st.readConfig(a, f.global_dir)).?;
    try std.testing.expectEqual(@as(i64, 250), (first.get("providerIdleTimeoutMs") orelse return error.MissingIdle).integer);

    f.flow = try ui.Flow.init(a, f.flow.paths, f.flow.env);
    _ = try f.key(.{ .char = '3' });
    _ = try f.key(.enter);
    _ = try f.key(.ctrl_s);
    try std.testing.expect(try f.key(.{ .char = 'y' }) == .close);
    const project = (try st.readConfig(a, f.project_dir)).?;
    try std.testing.expect(!project.contains("providerIdleTimeoutMs"));

    f.flow = try ui.Flow.init(a, f.flow.paths, f.flow.env);
    _ = try f.key(.{ .char = '2' });
    try f.type_("provideridletimeoutms");
    try std.testing.expect(try f.has("250"));
    _ = try f.key(.enter);
    _ = try f.key(.ctrl_u);
    _ = try f.key(.enter);
    _ = try f.key(.ctrl_s);
    try std.testing.expect(try f.key(.{ .char = 'y' }) == .close);
    const last = (try st.readConfig(a, f.global_dir)).?;
    try std.testing.expect(!last.contains("providerIdleTimeoutMs"));
    try std.testing.expectEqualStrings("keep", last.get("future").?.string);

    // Reset removes this optional key without claiming a default value.
    try st.writeConfig(a, f.global_dir, first);
    try st.resetScope(a, f.flow.paths, .global);
    const reset = (try st.readConfig(a, f.global_dir)).?;
    try std.testing.expect(!reset.contains("providerIdleTimeoutMs"));
    try std.testing.expectEqualStrings("keep", reset.get("future").?.string);
}

test "P17-D settings flow: Save asks, writes the package's file and closes; a project save says where" {
    var f: Fixture = undefined;
    try f.init(std.testing.allocator);
    defer f.deinit();
    _ = try f.key(.{ .char = '2' });
    _ = try f.key(.enter); // compaction: manual

    // Tab walks to the actions (Save first); Enter asks.
    _ = try f.key(.tab);
    try std.testing.expect(try f.has("enter trigger action"));
    _ = try f.key(.enter);
    try std.testing.expect(try f.has("Really save to Global?"));
    try std.testing.expect(try f.has("▌ 1. Save"));
    // Cancel keeps the flow open and the file absent.
    try std.testing.expect(try f.key(.{ .char = 'n' }) == .keep);
    try std.testing.expect(f.globalFile() == null);
    _ = try f.key(.enter);
    try std.testing.expect(try f.key(.{ .char = 'y' }) == .close);

    const text = f.globalFile().?;
    try std.testing.expect(std.mem.indexOf(u8, text, "\"compaction\": \"manual\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "\"memory\": true") != null);
    try std.testing.expect(std.mem.endsWith(u8, text, "}\n"));
    try std.testing.expect(f.flow.takeNotice() == null);

    // The project scope: the first save creates `.pi/` and says so.
    var g: Fixture = undefined;
    try g.init(std.testing.allocator);
    defer g.deinit();
    _ = try g.key(.{ .char = '3' });
    try std.testing.expect(try g.has("pi-blackhole — Project Local"));
    _ = try g.key(.enter);
    _ = try g.key(.tab);
    _ = try g.key(.enter);
    try std.testing.expect(try g.key(.enter) == .close);
    const notice = g.flow.takeNotice().?;
    try std.testing.expect(std.mem.startsWith(u8, notice, "Project config written to "));
    try std.testing.expect(std.mem.endsWith(u8, notice, "pi-blackhole-config.json"));
}

test "P17-D settings flow: Esc clears the search, then asks before discarding a change" {
    var f: Fixture = undefined;
    try f.init(std.testing.allocator);
    defer f.deinit();
    _ = try f.key(.{ .char = '2' });
    try f.type_("debug");
    try std.testing.expect(!(try f.has("Compaction mode")));
    _ = try f.key(.esc);
    try std.testing.expect(try f.has("Compaction mode"));
    // Nothing changed: Esc closes.
    var g: Fixture = undefined;
    try g.init(std.testing.allocator);
    defer g.deinit();
    _ = try g.key(.{ .char = '2' });
    try std.testing.expect(try g.key(.esc) == .close);

    // A change: Esc asks; a danger confirm starts on Cancel.
    _ = try f.key(.enter);
    try std.testing.expect(try f.key(.esc) == .keep);
    try std.testing.expect(try f.has("Discard changes?"));
    try std.testing.expect(try f.has("▌ 1. Cancel"));
    try std.testing.expect(try f.key(.enter) == .keep);
    try std.testing.expect(!(try f.has("Discard changes?")));
    _ = try f.key(.esc);
    try std.testing.expect(try f.key(.{ .char = '2' }) == .close);
}

test "P17-D settings flow: Delete and Reset act on the scope's file behind a confirm" {
    var f: Fixture = undefined;
    try f.init(std.testing.allocator);
    defer f.deinit();
    try iog.writeFile(f.tmp.dir, "agent/pi-blackhole/" ++ st.config_file, "{\"compaction\":\"manual\",\"keep\":1}");
    _ = try f.key(.{ .char = '2' });
    try std.testing.expect(try f.has("manual — only /blackhole"));
    // Reset is the third action: Tab, →, →.
    _ = try f.key(.tab);
    _ = try f.key(.right);
    _ = try f.key(.right);
    _ = try f.key(.enter);
    try std.testing.expect(try f.has("Really reset Global to defaults?"));
    try std.testing.expect(try f.key(.{ .char = '2' }) == .keep);
    // The known keys left the file, the unknown one stayed, and the rows show the defaults.
    const text = f.globalFile().?;
    try std.testing.expect(std.mem.indexOf(u8, text, "compaction") == null);
    try std.testing.expect(std.mem.indexOf(u8, text, "\"keep\": 1") != null);
    try std.testing.expect(try f.has("auto — trigger on threshold"));
    // Delete removes the file whole.
    _ = try f.key(.right);
    _ = try f.key(.enter);
    try std.testing.expect(try f.has("Really delete the Global config file?"));
    _ = try f.key(.{ .char = '2' });
    try std.testing.expect(f.globalFile() == null);
}

test "P17-D settings flow: display-all shows a tab per layer and which layer wins" {
    var f: Fixture = undefined;
    try f.init(std.testing.allocator);
    defer f.deinit();
    try iog.writeFile(f.tmp.dir, "agent/pi-blackhole/" ++ st.config_file, "{\"observeAfterTokens\":20000}");
    _ = try f.key(.{ .char = '1' });
    try std.testing.expect(f.flow.screen == .display);
    try std.testing.expect(try f.has("▸ Global"));
    try std.testing.expect(try f.has("Project Local"));
    try std.testing.expect(try f.has("Env"));
    try std.testing.expect(try f.has("Defaults"));
    try std.testing.expect(try f.has("Edit"));
    try std.testing.expect(try f.has("Cancel"));
    // The Global tab: the key the file sets is effective, a default is "from default".
    try std.testing.expect(try f.has("(from default)"));
    for (0..12) |_| _ = try f.key(.down);
    try std.testing.expect(try f.has("▌ Observer threshold"));
    try std.testing.expect(try f.has("▸ effective"));
    // Tab moves to the next tab; the Defaults tab marks every row effective.
    _ = try f.key(.tab);
    try std.testing.expect(try f.has("▶ Project Local"));
    _ = try f.key(.tab);
    _ = try f.key(.tab);
    try std.testing.expect(try f.has("▶ Defaults"));
    try std.testing.expect(try f.has("built-in defaults"));
    // Esc leaves the tab ring first, then closes a display-all modal.
    try std.testing.expect(try f.key(.esc) == .keep);
    try std.testing.expect(try f.key(.esc) == .close);
}

test "P17-D settings keys: ctrl+s saves the buffered edit and ctrl+r / alt+r reset the scope, both inert behind a confirm" {
    // `body.ts:371-376`: ctrl+s on a buffered flow runs `onSave` and the flow
    // closes; `body.ts:378-392`: ctrl+r and alt+r reset the focused row, and a
    // read-only screen answers neither. pz's own save and reset actions are
    // behind a confirm, and the confirm takes every key first (`body.ts:368-370`),
    // so the two keys are inert while one is open.
    var f: Fixture = undefined;
    try f.init(std.testing.allocator);
    defer f.deinit();
    _ = try f.key(.{ .char = '2' });
    _ = try f.key(.enter); // compaction: manual
    try std.testing.expect(try f.has("● Unsaved"));
    _ = try f.key(.ctrl_s);
    try std.testing.expect(try f.has("Really save to Global?"));
    // Both keys are inert behind the confirm: no second confirm, no reset, no save.
    _ = try f.key(.ctrl_s);
    _ = try f.key(.ctrl_r);
    _ = try f.key(.alt_r);
    try std.testing.expect(try f.has("Really save to Global?"));
    try std.testing.expect(!(try f.has("Really reset Global to defaults?")));
    try std.testing.expect(f.globalFile() == null);
    try std.testing.expect(try f.key(.{ .char = 'y' }) == .close);
    const saved = f.globalFile().?;
    try std.testing.expect(std.mem.indexOf(u8, saved, "\"compaction\": \"manual\"") != null);

    // ctrl+r asks before resetting the scope, exactly as the Reset action does.
    var g: Fixture = undefined;
    try g.init(std.testing.allocator);
    defer g.deinit();
    try iog.writeFile(g.tmp.dir, "agent/pi-blackhole/" ++ st.config_file, "{\"compaction\":\"manual\",\"keep\":1}");
    _ = try g.key(.{ .char = '2' });
    try std.testing.expect(try g.has("manual — only /blackhole"));
    _ = try g.key(.ctrl_r);
    try std.testing.expect(try g.has("Really reset Global to defaults?"));
    // Behind that confirm ctrl+s neither saves nor stacks a confirm: the reset
    // dialog (a danger one, so Cancel first) is still the only one open.
    _ = try g.key(.ctrl_s);
    try std.testing.expect(try g.has("▌ 1. Cancel"));
    try std.testing.expect(try g.has("Really reset Global to defaults?"));
    try std.testing.expect(try g.key(.{ .char = 'y' }) == .keep);
    const reset = g.globalFile().?;
    try std.testing.expect(std.mem.indexOf(u8, reset, "compaction") == null);
    try std.testing.expect(std.mem.indexOf(u8, reset, "\"keep\": 1") != null);

    // alt+r is ctrl+r.
    var h: Fixture = undefined;
    try h.init(std.testing.allocator);
    defer h.deinit();
    try iog.writeFile(h.tmp.dir, "agent/pi-blackhole/" ++ st.config_file, "{\"compaction\":\"manual\"}");
    _ = try h.key(.{ .char = '2' });
    _ = try h.key(.alt_r);
    try std.testing.expect(try h.has("Really reset Global to defaults?"));
    try std.testing.expect(try h.key(.{ .char = 'y' }) == .keep);

    // A read-only screen answers neither key (`body.ts:379`: `if (readOnly) return`,
    // and pz's display-all has no save action to run).
    var d: Fixture = undefined;
    try d.init(std.testing.allocator);
    defer d.deinit();
    _ = try d.key(.{ .char = '1' });
    try std.testing.expect(d.flow.screen == .display);
    _ = try d.key(.ctrl_s);
    _ = try d.key(.ctrl_r);
    try std.testing.expect(!(try d.has("Really save to Global?")));
    try std.testing.expect(!(try d.has("Really reset Global to defaults?")));
    try std.testing.expect(d.flow.screen == .display);
}

test "P17 session settings: keyboard selects and saves the live session scope" {
    const Memory = struct {
        saved: std.json.ObjectMap = .empty,
        calls: usize = 0,
        fn available(_: *anyopaque) bool { return true; }
        fn read(_: *anyopaque, _: std.mem.Allocator) anyerror!std.json.ObjectMap { return .empty; }
        fn save(raw: *anyopaque, config: std.json.ObjectMap) anyerror!void {
            const self: *@This() = @ptrCast(@alignCast(raw));
            self.saved = config;
            self.calls += 1;
        }
    };
    var memory: Memory = .{};
    var f: Fixture = undefined;
    try f.init(std.testing.allocator);
    defer f.deinit();
    f.flow.paths.session = .{ .context = &memory, .available_fn = Memory.available, .read_fn = Memory.read, .save_fn = Memory.save };
    _ = try f.key(.{ .char = '4' });
    try std.testing.expectEqual(st.Scope.session, f.flow.scope);
    f.flow = try ui.Flow.init(f.arena.allocator(), f.flow.paths, f.flow.env);
    _ = try f.key(.{ .char = '1' });
    for (0..3) |_| _ = try f.key(.tab);
    _ = try f.key(.right);
    _ = try f.key(.enter);
    try std.testing.expectEqual(st.Scope.session, f.flow.scope);
    try std.testing.expect(try f.has("Session"));
    _ = try f.key(.enter);
    _ = try f.key(.tab);
    _ = try f.key(.enter);
    try std.testing.expect(try f.has("Really save to Session?"));
    try std.testing.expect(try f.key(.{ .char = 'y' }) == .close);
    try std.testing.expectEqual(@as(usize, 1), memory.calls);
    try std.testing.expectEqualStrings("manual", memory.saved.get("compaction").?.string);
    const arena = f.arena.allocator();
    const saved = memory.saved;
    try st.resetScope(arena, f.flow.paths, .session);
    try std.testing.expectEqual(@as(usize, 0), memory.saved.count());
    memory.saved = saved;
    try st.deleteScope(arena, f.flow.paths, .session);
    try std.testing.expectEqual(@as(usize, 0), memory.saved.count());
    try std.testing.expectEqual(@as(usize, 3), memory.calls);
    try std.testing.expect(f.globalFile() == null);
}

test "P17 session settings: reset propagates session persistence errors" {
    const Broken = struct {
        fn available(_: *anyopaque) bool { return true; }
        fn read(_: *anyopaque, _: std.mem.Allocator) anyerror!std.json.ObjectMap { return .empty; }
        fn save(_: *anyopaque, _: std.json.ObjectMap) anyerror!void { return error.SessionStorageFailed; }
    };
    var context: u8 = 0;
    var f: Fixture = undefined;
    try f.init(std.testing.allocator);
    defer f.deinit();
    f.flow.paths.session = .{ .context = &context, .available_fn = Broken.available, .read_fn = Broken.read, .save_fn = Broken.save };
    _ = try f.key(.{ .char = '4' });
    _ = try f.key(.tab);
    _ = try f.key(.right);
    _ = try f.key(.right);
    _ = try f.key(.enter);
    try std.testing.expect(try f.has("Really reset Session to defaults?"));
    try std.testing.expectError(error.SessionStorageFailed, f.key(.{ .char = '2' }));
}

test "PZZ-4 file failures keep original bytes and the editable draft" {
    for (0..5) |case| {
        var f: Fixture = undefined;
        try f.init(std.testing.allocator);
        defer f.deinit();
        _ = try f.key(.{ .char = '2' });
        _ = try f.key(.enter);
        const original = if (case == 0) "{" else "{\"compaction\":\"auto\"}";
        try iog.writeFile(f.tmp.dir, "agent/pi-blackhole/" ++ st.config_file, original);
        st.test_fault = switch (case) {
            0 => .none,
            1 => .read,
            2 => .before_replace,
            else => .delete,
        };
        defer st.test_fault = .none;
        if (case == 4) {
            _ = try f.key(.tab);
            for (0..3) |_| _ = try f.key(.right);
            _ = try f.key(.enter);
        } else {
            _ = try f.key(if (case == 3) .ctrl_r else .ctrl_s);
        }
        try std.testing.expect(try f.key(.{ .char = if (case < 3) 'y' else '2' }) == .keep);
        try std.testing.expect(try f.has("Unsaved"));
        try std.testing.expect(try f.has(switch (case) {
            0 => "Invalid",
            1 => "Cannot read",
            2 => "Cannot save",
            else => "Cannot delete",
        }));
        try std.testing.expectEqualStrings(original, f.globalFile().?);
        try std.testing.expectEqualStrings("manual", f.flow.values.get("compaction").?.string);
    }
}

test "PZZ-4 a broken layer cannot seed an editable draft" {
    var f: Fixture = undefined;
    try f.init(std.testing.allocator);
    defer f.deinit();
    try iog.writeFile(f.tmp.dir, "agent/pi-blackhole/" ++ st.config_file, "");
    _ = try f.key(.{ .char = '2' });
    try std.testing.expect(f.flow.screen == .selector);
    try std.testing.expect(try f.has("Invalid"));
    try std.testing.expectEqualStrings("", f.globalFile().?);
}

test "PZZ-4 project reset preserves extensions until explicit deletion" {
    var f: Fixture = undefined;
    try f.init(std.testing.allocator);
    defer f.deinit();
    const a = f.arena.allocator();
    const paths = f.flow.paths;
    var values = try st.defaults(a);
    try values.put(a, "extra", .{ .integer = 17 });
    try st.writeConfig(a, f.project_dir, values);
    try st.resetScope(a, paths, .project);
    const kept = (try st.readConfig(a, f.project_dir)).?;
    try std.testing.expectEqual(@as(usize, 1), kept.count());
    try std.testing.expectEqual(@as(i64, 17), kept.get("extra").?.integer);
    try st.deleteScope(a, paths, .project);
    try std.testing.expect(try st.readConfig(a, f.project_dir) == null);
}
