//! Input line editor: key bindings, cursor, history.
const std = @import("std");
const grapheme = @import("grapheme.zig");
const prompt_history = @import("prompt_history.zig");

pub const Key = union(enum) {
    char: u21,
    up: void,
    down: void,
    left: void,
    right: void,
    home: void,
    end: void,
    backspace: void,
    delete: void,
    enter: void,
    ctrl_a: void,
    ctrl_c: void,
    ctrl_d: void,
    ctrl_e: void,
    ctrl_g: void,
    ctrl_j: void,
    ctrl_k: void,
    ctrl_l: void,
    ctrl_o: void,
    ctrl_p: void,
    /// pi's session-selector `app.session.toggleNamedFilter` key, `ctrl+n`
    /// (`pi-coding-agent/dist/core/keybindings.js`); its `toggleSort` and
    /// `rename` keys are the R-12 `ctrl_s` / `ctrl_r` below.
    ctrl_n: void,
    ctrl_alt_p: void,
    ctrl_q: void,
    ctrl_t: void,
    ctrl_u: void,
    ctrl_v: void,
    ctrl_w: void,
    ctrl_z: void,
    shift_ctrl_p: void,
    /// The owner's `pi-spark` shortcuts: `ctrl+super+p` and
    /// `ctrl+shift+super+p` (`src/features/presets/index.ts:69-78`).
    ctrl_super_p: void,
    ctrl_shift_super_p: void,
    esc: void,
    shift_tab: void,
    alt_enter: void,
    alt_a: void,
    alt_up: void,
    alt_down: void,
    alt_b: void,
    alt_v: void,
    alt_f: void,
    alt_m: void,
    alt_i: void,
    alt_s: void,
    ctrl_left: void,
    ctrl_right: void,
    alt_d: void,
    alt_y: void,
    ctrl_y: void,
    ctrl_close_bracket: void,
    ctrl_shift_z: void,
    alt_q: void,
    alt_z: void,
    ctrl_up: void,
    ctrl_down: void,
    ctrl_shift_up: void,
    ctrl_shift_down: void,
    ctrl_f: void,
    ctrl_x: void,
    ctrl_shift_f: void,
    /// P23 part B: the two shortcuts of the owner's `pi-web-access` package
    /// (`index.ts:254`): review the search results, toggle the activity widget.
    ctrl_shift_s: void,
    ctrl_shift_w: void,
    /// §6 R-12: the owner's `pi-blackhole` settings keys — `ctrl+s` saves and
    /// `ctrl+r` / `alt+r` reset the focused row (`body.ts:371-392`). Pi's
    /// reader reports them only through the Kitty keyboard protocol (`115;5`,
    /// `114;5`, `114;3`) or the classic ESC-prefixed Alt form; a plain
    /// terminal's `0x13` / `0x12` are decoded too.
    ctrl_s: void,
    ctrl_r: void,
    alt_r: void,
    tab: void,
    f5: void,
    f6: void,
    f7: void,
    f8: void,
    f9: void,
    page_up: void,
    page_down: void,
    ctrl_home: void,
    ctrl_end: void,
};

pub const Action = enum {
    none,
    submit,
    cancel,
    interrupt,
    cycle_thinking,
    cycle_model,
    toggle_tools,
    toggle_thinking,
    kill_to_eol,
    @"suspend",
    select_model,
    command_center,
    ext_editor,
    queue_followup,
    edit_queued,
    toggle_queue_mode,
    paste_image,
    reverse_cycle_model,
    tab_complete,
    scroll_up,
    scroll_down,
    scroll_top,
    scroll_end,
    previous_prompt,
    next_prompt,
    search,
    copy_message,
    /// Cycle the model presets of the owner's `pi-spark` package: forward
    /// (`ctrl+super+p`) and backward (`ctrl+shift+super+p`).
    cycle_preset,
    reverse_cycle_preset,
    /// P23 part B: `ctrl+shift+s`, "Review search results".
    web_curate,
    /// P23 part B: `ctrl+shift+w`, "Toggle web search activity".
    web_activity,
};

pub const EditKind = enum { none, insert, delete, kill, other };

/// A `[paste #N ...]` marker found in the buffer (pi: PASTE_MARKER_REGEX).
pub const Marker = struct {
    /// Byte offset of the opening '['.
    start: usize,
    /// Whole marker length in bytes.
    len: usize,
    id: u32,
};

pub const UndoEntry = struct {
    buf: []u8,
    cur: usize,
    fn deinit(self: UndoEntry, alloc: std.mem.Allocator) void {
        alloc.free(self.buf);
    }
};

/// Start of the word containing/before `pos` in `text` (whitespace-delimited).
pub fn wordStartIn(text: []const u8, pos: usize) usize {
    var i = pos;
    while (i > 0 and text[i - 1] != ' ' and text[i - 1] != '\n' and text[i - 1] != '\t') i -= 1;
    return i;
}

/// Parse pi's paste marker at `start`: `[paste #N]`,
/// `[paste #N +<lines> lines]` or `[paste #N <chars> chars]`.
/// The counts are not checked against the stored paste, because pi's regex
/// does not check them either.
pub fn parseMarkerAt(text: []const u8, start: usize) ?Marker {
    const prefix = "[paste #";
    if (start >= text.len) return null;
    if (!std.mem.startsWith(u8, text[start..], prefix)) return null;
    var i = start + prefix.len;
    const id_start = i;
    while (i < text.len and text[i] >= '0' and text[i] <= '9') i += 1;
    if (i == id_start) return null;
    const id = std.fmt.parseInt(u32, text[id_start..i], 10) catch return null;
    if (i < text.len and text[i] == ']') return .{ .start = start, .len = i + 1 - start, .id = id };
    if (i >= text.len or text[i] != ' ') return null;
    i += 1;
    const plus = i < text.len and text[i] == '+';
    if (plus) i += 1;
    const n_start = i;
    while (i < text.len and text[i] >= '0' and text[i] <= '9') i += 1;
    if (i == n_start) return null;
    const noun: []const u8 = if (plus) " lines]" else " chars]";
    if (!std.mem.startsWith(u8, text[i..], noun)) return null;
    i += noun.len;
    return .{ .start = start, .len = i - start, .id = id };
}

/// The same marker with a new id, keeping its line/char suffix.
fn rewriteMarker(buf: []u8, marker: []const u8, id: u32) []const u8 {
    var i: usize = "[paste #".len;
    while (i < marker.len and marker[i] >= '0' and marker[i] <= '9') i += 1;
    return std.fmt.bufPrint(buf, "[paste #{d}{s}", .{ id, marker[i..] }) catch marker;
}

fn isWordByte(b: u8) bool {
    return (b >= 'a' and b <= 'z') or (b >= 'A' and b <= 'Z') or (b >= '0' and b <= '9') or b == '_';
}

/// Pi's paste cleaning: decode the CSI-u Ctrl+<key> sequences some terminals
/// re-encode pasted control bytes as, normalize line endings and tabs, and
/// keep only newlines and printable characters.
fn cleanPaste(alloc: std.mem.Allocator, raw: []const u8, out: *std.ArrayListUnmanaged(u8)) !void {
    var decoded: std.ArrayListUnmanaged(u8) = .empty;
    defer decoded.deinit(alloc);
    var i: usize = 0;
    while (i < raw.len) {
        if (raw[i] == 0x1b and i + 2 < raw.len and raw[i + 1] == '[') {
            var j = i + 2;
            const num_start = j;
            while (j < raw.len and raw[j] >= '0' and raw[j] <= '9') j += 1;
            if (j > num_start and std.mem.startsWith(u8, raw[j..], ";5u")) {
                const cp = std.fmt.parseInt(u32, raw[num_start..j], 10) catch 0;
                // Ctrl+J arrives as "ESC [ 106 ; 5 u": it is a newline, and the
                // per-byte filter below would otherwise leak "[106;5u".
                if (cp >= 'a' and cp <= 'z') {
                    try decoded.append(alloc, @intCast(cp - 96));
                    i = j + 3;
                    continue;
                }
                if (cp >= 'A' and cp <= 'Z') {
                    try decoded.append(alloc, @intCast(cp - 64));
                    i = j + 3;
                    continue;
                }
            }
        }
        try decoded.append(alloc, raw[i]);
        i += 1;
    }
    i = 0;
    while (i < decoded.items.len) : (i += 1) {
        switch (decoded.items[i]) {
            // normalizeText: "\r\n" and a lone "\r" are newlines, a tab is
            // four spaces.
            '\r' => {
                try out.append(alloc, '\n');
                if (i + 1 < decoded.items.len and decoded.items[i + 1] == '\n') i += 1;
            },
            '\t' => try out.appendSlice(alloc, "    "),
            '\n' => try out.append(alloc, '\n'),
            // The filter: newlines and printable characters only.
            else => if (decoded.items[i] >= 32) try out.append(alloc, decoded.items[i]),
        }
    }
}

/// Pi counts UTF-16 code units. handlePaste validates the input before
/// cleanPaste rewrites ASCII controls, leaving multibyte sequences intact.
fn pasteCharCount(text: []const u8) usize {
    var n: usize = 0;
    var it = std.unicode.Utf8View.initUnchecked(text).iterator();
    while (it.nextCodepoint()) |cp| n += if (cp > 0xffff) 2 else 1;
    return n;
}

/// Match the local command token, including whitespace accepted by the
/// dispatcher. A mention in prose or a different command like /login-help
/// is an ordinary prompt.
pub fn isLoginCommand(text: []const u8) bool {
    return matchesLogin(text, null);
}

// A command can straddle Pi paste markers. Walk just its prefix using the
// same single level of expansion as expandPastes, without copying the key.
fn matchesLogin(text: []const u8, ed: ?*const Editor) bool {
    const command = "/login";
    var matched: usize = 0;
    var i: usize = 0;
    while (i < text.len) {
        const marker = if (ed) |editor| editor.markerAt(i) else null;
        const part = if (marker) |m| ed.?.pastes.items[m.id - 1] else text[i .. i + 1];
        i += if (marker) |m| m.len else 1;
        for (part) |b| {
            const space = switch (b) {
                ' ', '\t', '\r', '\n' => true,
                else => false,
            };
            if (matched == command.len) return space;
            if (space and matched <= 1) continue;
            if (b != command[matched]) return false;
            matched += 1;
        }
    }
    return matched == command.len;
}

pub const Editor = struct {
    alloc: std.mem.Allocator,
    buf: std.ArrayListUnmanaged(u8) = .empty,
    cur: usize = 0,
    hist: std.ArrayListUnmanaged([]u8) = .empty,
    hist_idx: ?usize = null, // null = editing new input
    stash: std.ArrayListUnmanaged(u8) = .empty, // saves current input when browsing history
    is_composer: bool = false,
    history_search: ?prompt_history.Search = null,
    // Kill ring (emacs-style)
    kill_ring: [8]?[]u8 = @splat(null),
    kr_head: u8 = 0,
    kr_len: u8 = 0,
    kr_yank_idx: u8 = 0,
    last_was_kill: bool = false,
    yank_mark: ?struct { pos: usize, len: usize } = null,
    jump_mode: bool = false,
    // Undo/redo
    undo_stack: std.ArrayListUnmanaged(UndoEntry) = .empty,
    redo_stack: std.ArrayListUnmanaged(UndoEntry) = .empty,
    last_edit: EditKind = .none,

    /// Pi-profile paste markers (UX-08). Off, a paste types its text in.
    pi_markers: bool = false,
    /// The pastes behind the markers in the buffer, in id order: index i is
    /// `[paste #<i+1> ...]`. Pi numbers them from 1 and renumbers on delete,
    /// so the ids are always 1..len.
    pastes: std.ArrayListUnmanaged([]u8) = .empty,

    pub fn init(alloc: std.mem.Allocator) Editor {
        return .{
            .alloc = alloc,
        };
    }

    /// Only the main prompt can display a search. Plain text fields in
    /// dialogs use init and keep their normal keyboard handling.
    pub fn initComposer(alloc: std.mem.Allocator) Editor {
        return .{ .alloc = alloc, .is_composer = true };
    }

    pub fn deinit(self: *Editor) void {
        self.scrubLogin();
        for (self.hist.items) |h| self.alloc.free(h);
        self.hist.deinit(self.alloc);
        self.stash.deinit(self.alloc);
        for (&self.kill_ring) |*e| {
            if (e.*) |s| self.alloc.free(s);
        }
        for (self.undo_stack.items) |e| e.deinit(self.alloc);
        self.undo_stack.deinit(self.alloc);
        for (self.redo_stack.items) |e| e.deinit(self.alloc);
        self.redo_stack.deinit(self.alloc);
        self.clearPastes();
        self.pastes.deinit(self.alloc);
        self.buf.deinit(self.alloc);
        self.* = undefined;
    }

    pub fn text(self: *const Editor) []const u8 {
        return self.buf.items;
    }

    pub fn cursor(self: *const Editor) usize {
        return self.cur;
    }

    /// Start of the word containing/before `pos` (whitespace-delimited).
    pub fn wordStart(self: *const Editor, pos: usize) usize {
        return wordStartIn(self.text(), pos);
    }

    pub fn setText(self: *Editor, t: []const u8) !void {
        try self.buf.ensureTotalCapacity(self.alloc, t.len);
        self.scrubLogin();
        self.history_search = null;
        self.buf.items.len = 0;
        self.buf.appendSliceAssumeCapacity(t);
        self.cur = self.buf.items.len;
        self.last_was_kill = false;
        self.yank_mark = null;
        // Pi's setText drops the pastes: a restored text is plain text.
        self.clearPastes();
    }

    pub fn clear(self: *Editor) void {
        self.scrubLogin();
        self.history_search = null;
        self.buf.items.len = 0;
        self.cur = 0;
        self.hist_idx = null;
        self.stash.items.len = 0;
        self.last_was_kill = false;
        self.yank_mark = null;
        self.clearPastes();
    }

    pub fn loginDraft(self: *const Editor) bool {
        return matchesLogin(self.text(), self);
    }

    // Never keep intermediate edits of a login around after replacement,
    // cancellation or submission, including text deleted from the draft.
    fn scrubLogin(self: *Editor) void {
        if (!self.loginDraft()) return;
        std.crypto.secureZero(u8, self.buf.allocatedSlice());
        for (self.pastes.items) |paste_text| std.crypto.secureZero(u8, paste_text);
        self.clearEdits(true);
    }

    fn clearEdits(self: *Editor, wipe: bool) void {
        for ([_]*std.ArrayListUnmanaged(UndoEntry){ &self.undo_stack, &self.redo_stack }) |stack| {
            for (stack.items) |entry| {
                if (wipe) std.crypto.secureZero(u8, entry.buf);
                entry.deinit(self.alloc);
            }
            stack.clearRetainingCapacity();
        }
        self.last_edit = .none;
    }

    pub fn pushHistory(self: *Editor, t: []const u8) !void {
        if (t.len == 0 or isLoginCommand(t)) return;
        // Dedup: skip if same as last entry
        if (self.hist.items.len > 0) {
            const last = self.hist.items[self.hist.items.len - 1];
            if (std.mem.eql(u8, last, t)) return;
        }
        // Validate once on insertion so the lookup and preview iterators can
        // use the original bytes without validating the whole list per key.
        if (!std.unicode.utf8ValidateSlice(t)) return error.InvalidUtf8;
        const dup = try self.alloc.dupe(u8, t);
        errdefer self.alloc.free(dup);
        try self.hist.append(self.alloc, dup);
    }

    pub fn searchingHistory(self: *const Editor) bool {
        return self.history_search != null;
    }

    fn startHistorySearch(self: *Editor) void {
        self.history_search = .{};
        self.history_search.?.seek(self.hist.items, .latest);
    }

    fn historyKey(self: *Editor, key: Key) !Action {
        const search = &self.history_search.?;
        switch (key) {
            .esc, .ctrl_c, .ctrl_d => self.history_search = null,
            .ctrl_r, .up => search.seek(self.hist.items, .older),
            .down => search.seek(self.hist.items, .newer),
            .ctrl_u => self.startHistorySearch(),
            .backspace => search.backspace(self.hist.items),
            .char => |cp| {
                var bytes: [4]u8 = undefined;
                const n = try std.unicode.utf8Encode(cp, &bytes);
                try search.append(self.hist.items, bytes[0..n]);
            },
            .enter => if (search.hit) |hit| {
                // History contains expanded, plain prompts. Reserve space
                // before dropping the draft, its markers or its undo state.
                try self.setText(self.hist.items[hit.index]);
                self.hist_idx = null;
                self.stash.clearRetainingCapacity();
                self.clearEdits(false);
            },
            else => {}, // never submit, queue or modify the draft while previewing
        }
        return .none;
    }

    pub fn insertSlice(self: *Editor, s: []const u8) !void {
        // Validate UTF-8 before inserting to prevent downstream panics
        _ = std.unicode.Utf8View.init(s) catch return error.InvalidUtf8;
        try self.buf.insertSlice(self.alloc, self.cur, s);
        self.cur += s.len;
    }

    /// Word motion can leave a cursor inside the text of a Pi paste.
    /// Inserting there would make the original payload disappear on submit.
    pub fn insidePasteMarker(self: *const Editor) bool {
        if (!self.hasPastes()) return false;
        const start = std.mem.lastIndexOfScalar(u8, self.text()[0..self.cur], '[') orelse return false;
        const marker = self.markerAt(start) orelse return false;
        return self.cur < start + marker.len;
    }

    fn checkDictationMarkers(self: *const Editor, words: []const u8, before: bool, after: bool) !void {
        if (self.insidePasteMarker()) return error.VoicePasteMarker;
        // Check both seams too. For example, dictating "paste #1" between
        // brackets must never introduce a reference to a hidden payload.
        const left = self.text()[0..self.cur];
        const start = std.mem.lastIndexOfScalar(u8, left, '[') orelse left.len;
        if (start == left.len and std.mem.indexOfScalar(u8, words, '[') == null) return;
        const preview = try std.mem.concat(self.alloc, u8, &.{
            left[start..],          if (before) " " else "", words,
            if (after) " " else "", self.text()[self.cur..],
        });
        defer self.alloc.free(preview);
        const gap = left.len - start;
        const end = gap + @as(usize, @intFromBool(before)) + words.len + @as(usize, @intFromBool(after));
        for (preview[0..end], 0..) |c, i| {
            if (c != '[') continue;
            const m = parseMarkerAt(preview, i) orelse continue;
            if (i + m.len > gap) return error.VoicePasteMarker;
        }
    }

    /// Dictation is one undoable insertion. Keep the words visible even in a
    /// Pi profile where a long bracketed paste would become a hidden marker.
    pub fn dictate(self: *Editor, words: []const u8) !void {
        if (words.len == 0 or !std.unicode.utf8ValidateSlice(words)) return error.InvalidTranscript;
        const left = self.text()[0..self.cur];
        const right = self.text()[self.cur..];
        const before = left.len != 0 and std.mem.indexOfScalar(u8, " \t\r\n([{", left[left.len - 1]) == null and std.mem.indexOfScalar(u8, ",.!?:;)]}", words[0]) == null;
        const after = right.len != 0 and std.mem.indexOfScalar(u8, " \t\r\n,.!?:;)]}", right[0]) == null;
        if (self.pi_markers) try self.checkDictationMarkers(words, before, after);
        const gap: usize = @intFromBool(before);
        const len = gap + words.len + @as(usize, @intFromBool(after));
        // Nothing can fail after taking the undo snapshot.
        try self.buf.ensureUnusedCapacity(self.alloc, len);
        try self.snapshot(.other);
        const dest = self.buf.addManyAtAssumeCapacity(self.cur, len);
        if (before) dest[0] = ' ';
        @memcpy(dest[gap..][0..words.len], words);
        if (after) dest[len - 1] = ' ';
        self.cur += len;
        self.yank_mark = null;
        self.last_was_kill = false;
    }

    /// Add a block of text under the message being written, as one undoable
    /// edit, with the cursor after it. Like dictation it stays visible, and it
    /// must not name a paste the message holds back.
    pub fn appendBlock(self: *Editor, block: []const u8) !void {
        if (!std.unicode.utf8ValidateSlice(block)) return error.InvalidUtf8;
        const cur = self.cur;
        errdefer self.cur = cur;
        self.cur = self.buf.items.len;
        if (self.pi_markers) try self.checkDictationMarkers(block, false, false);
        const body = std.mem.trimEnd(u8, self.text(), " \t\r\n");
        const gap: []const u8 = if (body.len == 0) "" else "\n\n";
        // Nothing can fail after taking the undo snapshot.
        try self.buf.ensureUnusedCapacity(self.alloc, gap.len + block.len);
        try self.snapshot(.other);
        self.buf.items.len = body.len;
        self.buf.appendSliceAssumeCapacity(gap);
        self.buf.appendSliceAssumeCapacity(block);
        self.cur = self.buf.items.len;
        self.yank_mark = null;
        self.last_was_kill = false;
    }

    /// Insert a bracketed paste (UX-08). A Pi-profile editor goes through pi's
    /// own handlePaste rule; native pz types the text in place.
    pub fn paste(self: *Editor, raw: []const u8) !void {
        if (self.history_search) |*search| return search.append(self.hist.items, raw);
        if (self.pi_markers) return self.handlePaste(raw);
        return self.insertSlice(raw);
    }

    /// Pi's editor.handlePaste: a paste over the marker threshold is kept out
    /// of the buffer and shown as `[paste #N +L lines]` or
    /// `[paste #N C chars]`; anything smaller is inserted as it is.
    pub fn handlePaste(self: *Editor, raw: []const u8) !void {
        if (!std.unicode.utf8ValidateSlice(raw)) return error.InvalidUtf8;
        var clean: std.ArrayListUnmanaged(u8) = .empty;
        defer clean.deinit(self.alloc);
        try cleanPaste(self.alloc, raw, &clean);
        // A pasted path reads better with a space after a word (pi does the
        // same), and the added space counts towards the paste size.
        if (clean.items.len > 0 and (clean.items[0] == '/' or clean.items[0] == '~' or clean.items[0] == '.')) {
            if (self.cur > 0 and isWordByte(self.buf.items[self.cur - 1])) {
                try clean.insert(self.alloc, 0, ' ');
            }
        }

        const lines = std.mem.count(u8, clean.items, "\n") + 1;
        const chars = pasteCharCount(clean.items);
        // Pi's threshold: over 10 lines or over 1000 characters.
        const large = lines > 10 or chars > 1000;
        var mbuf: [64]u8 = undefined;
        const display = if (large) marker: {
            if (self.pastes.items.len >= std.math.maxInt(u32)) return error.Overflow;
            const id: u32 = @intCast(self.pastes.items.len + 1);
            break :marker if (lines > 10)
                try std.fmt.bufPrint(&mbuf, "[paste #{d} +{d} lines]", .{ id, lines })
            else
                try std.fmt.bufPrint(&mbuf, "[paste #{d} {d} chars]", .{ id, chars });
        } else clean.items;

        // Reserve both destinations before recording the undo step. Nothing
        // after snapshot can fail or leave an unpaired marker and paste.
        try self.buf.ensureUnusedCapacity(self.alloc, display.len);
        if (large) try self.pastes.ensureUnusedCapacity(self.alloc, 1);
        const owned = if (large) try clean.toOwnedSlice(self.alloc) else null;
        errdefer if (owned) |p| self.alloc.free(p);
        try self.snapshot(.other);
        self.buf.replaceRangeAssumeCapacity(self.cur, 0, display);
        self.cur += display.len;
        if (owned) |p| self.pastes.appendAssumeCapacity(p);
        self.yank_mark = null;
        self.last_was_kill = false;
    }

    /// True while the buffer shows at least one `[paste #N ...]` marker.
    pub fn hasPastes(self: *const Editor) bool {
        return self.pastes.items.len != 0;
    }

    /// Forget every stored paste (pi: submitValue / setText clear the map).
    pub fn clearPastes(self: *Editor) void {
        for (self.pastes.items) |p| self.alloc.free(p);
        self.pastes.items.len = 0;
    }

    /// The buffer text with every paste marker replaced by the paste behind it
    /// (pi: editor.expandPasteMarkers). Markers with an unknown id stay.
    pub fn expandPastes(self: *const Editor, alloc: std.mem.Allocator, raw: []const u8) ![]u8 {
        if (self.pastes.items.len == 0 or std.mem.indexOf(u8, raw, "[paste #") == null) return alloc.dupe(u8, raw);
        var out: std.ArrayListUnmanaged(u8) = .empty;
        errdefer out.deinit(alloc);
        var i: usize = 0;
        while (i < raw.len) {
            if (raw[i] == '[') {
                if (parseMarkerAt(raw, i)) |m| {
                    if (self.validPasteId(m.id)) {
                        try out.appendSlice(alloc, self.pastes.items[m.id - 1]);
                        i += m.len;
                        continue;
                    }
                }
            }
            try out.append(alloc, raw[i]);
            i += 1;
        }
        return out.toOwnedSlice(alloc);
    }

    fn validPasteId(self: *const Editor, id: u32) bool {
        return id >= 1 and id <= self.pastes.items.len;
    }

    /// The marker that ends at `end`, when its id names a stored paste. Pi
    /// merges exactly those markers into one atomic segment.
    fn markerEndingAt(self: *const Editor, end: usize) ?Marker {
        if (!self.pi_markers or self.pastes.items.len == 0 or end == 0) return null;
        const items = self.buf.items;
        var i = end;
        // A marker is short: "[paste #4294967295 +4294967295 lines]" is 39.
        const floor = if (end > 48) end - 48 else 0;
        while (i > floor) {
            i -= 1;
            if (items[i] != '[') continue;
            const m = parseMarkerAt(items, i) orelse continue;
            if (i + m.len == end and self.validPasteId(m.id)) return m;
        }
        return null;
    }

    /// The marker that starts at the cursor, when its id names a paste.
    fn markerAt(self: *const Editor, start: usize) ?Marker {
        if (!self.pi_markers or self.pastes.items.len == 0) return null;
        if (start >= self.buf.items.len or self.buf.items[start] != '[') return null;
        const m = parseMarkerAt(self.buf.items, start) orelse return null;
        if (!self.validPasteId(m.id)) return null;
        return m;
    }

    /// Drop paste `id` and renumber the ones above it the way pi does: their
    /// ids shift down and their markers are rewritten wherever they sit.
    /// `cur` is expected to sit at the start of the deleted marker.
    fn dropPaste(self: *Editor, id: u32) !void {
        if (!self.validPasteId(id)) return;
        // The ids in the buffer still name the pastes of the map before the
        // hole is closed.
        const old_count: u32 = @intCast(self.pastes.items.len);
        self.alloc.free(self.pastes.items[id - 1]);
        _ = self.pastes.orderedRemove(id - 1);
        if (self.pastes.items.len == 0) return;
        var out: std.ArrayListUnmanaged(u8) = .empty;
        errdefer out.deinit(self.alloc);
        try out.ensureTotalCapacity(self.alloc, self.buf.items.len);
        var i: usize = 0;
        var new_cur = self.cur;
        while (i < self.buf.items.len) {
            if (self.buf.items[i] == '[') {
                if (parseMarkerAt(self.buf.items, i)) |m| {
                    if (m.id >= 1 and m.id <= old_count) {
                        if (m.id > id) {
                            var mbuf: [64]u8 = undefined;
                            const rewritten = rewriteMarker(&mbuf, self.buf.items[i .. i + m.len], m.id - 1);
                            try out.appendSlice(self.alloc, rewritten);
                            // A shorter id ("#10" -> "#9") moves the cursor too.
                            if (i + m.len <= self.cur) new_cur = new_cur - m.len + rewritten.len;
                        } else {
                            try out.appendSlice(self.alloc, self.buf.items[i .. i + m.len]);
                        }
                        i += m.len;
                        continue;
                    }
                }
            }
            try out.append(self.alloc, self.buf.items[i]);
            i += 1;
        }
        self.buf.deinit(self.alloc);
        self.buf = out;
        self.cur = new_cur;
    }

    pub fn apply(self: *Editor, key: Key) !Action {
        // An unbound voice key must leave jump mode and yank state intact. So
        // must the key of the permission modes, which the app answers.
        switch (key) {
            .alt_a, .alt_m, .alt_i, .alt_s, .f9 => return .none,
            else => {},
        }
        if (self.searchingHistory()) return self.historyKey(key);
        // Jump-to-char mode: next printable char jumps cursor
        if (self.jump_mode) {
            self.jump_mode = false;
            switch (key) {
                .char => |cp| self.jumpToChar(cp),
                else => {}, // non-char keys cancel jump mode without action
            }
            return .none;
        }
        // Track kill accumulation and yank-pop state
        switch (key) {
            .ctrl_r => {}, // cancelling the preview preserves the editing state
            .ctrl_k, .ctrl_u, .ctrl_w, .alt_d => {
                self.yank_mark = null;
            },
            .ctrl_y, .alt_y => {
                self.last_was_kill = false;
            },
            else => {
                self.last_was_kill = false;
                self.yank_mark = null;
            },
        }
        return switch (key) {
            .char => |cp| blk: {
                try self.snapshot(.insert);
                try insertCp(self, cp);
                break :blk .none;
            },
            .up => blk: {
                try self.histPrev();
                break :blk .none;
            },
            .down => blk: {
                try self.histNext();
                break :blk .none;
            },
            .left => blk: {
                self.moveLeft();
                break :blk .none;
            },
            .right => blk: {
                self.moveRight();
                break :blk .none;
            },
            .home => blk: {
                self.cur = 0;
                break :blk .none;
            },
            .end => blk: {
                self.cur = self.buf.items.len;
                break :blk .none;
            },
            .backspace => blk: {
                try self.snapshot(.delete);
                try self.backspace();
                break :blk .none;
            },
            .delete => blk: {
                try self.snapshot(.delete);
                self.delete();
                break :blk .none;
            },
            .enter => .submit,
            .ctrl_a => blk: {
                self.cur = 0;
                break :blk .none;
            },
            .ctrl_c => if (self.buf.items.len > 0) blk: {
                self.clear();
                break :blk .interrupt;
            } else .cancel,
            .ctrl_d => if (self.buf.items.len == 0) Action.cancel else .none,
            .ctrl_e => blk: {
                self.cur = self.buf.items.len;
                break :blk .none;
            },
            .ctrl_g => .ext_editor,
            .ctrl_j => blk: {
                try self.snapshot(.insert);
                try self.insertSlice("\n");
                break :blk .none;
            },
            .ctrl_k => blk: {
                try self.snapshot(.kill);
                try self.killToEol();
                break :blk .kill_to_eol;
            },
            .ctrl_l => .select_model,
            .ctrl_o => .toggle_tools,
            .ctrl_p => .cycle_model,
            // Pi's session selector handles Ctrl+N before the editor.
            .ctrl_n => .none,
            .ctrl_alt_p => .none, // The app handles Plan mode before editing.
            .ctrl_t => .toggle_thinking,
            .ctrl_u => blk: {
                try self.snapshot(.kill);
                try self.killLine();
                break :blk .none;
            },
            .ctrl_v => .paste_image,
            .alt_v => .paste_image,
            .ctrl_q => .queue_followup,
            .ctrl_w => blk: {
                try self.snapshot(.kill);
                try self.killWordBack();
                break :blk .none;
            },
            .ctrl_z => blk: {
                try self.undoOp();
                break :blk .none;
            },
            .ctrl_shift_z => blk: {
                try self.redoOp();
                break :blk .none;
            },
            .shift_ctrl_p => .reverse_cycle_model,
            .ctrl_super_p => .cycle_preset,
            .ctrl_shift_super_p => .reverse_cycle_preset,
            .alt_q => .edit_queued,
            .alt_z => blk: {
                try self.undoOp();
                break :blk .none;
            },
            .ctrl_up, .ctrl_shift_up => .previous_prompt,
            .ctrl_down, .ctrl_shift_down => .next_prompt,
            .ctrl_f, .ctrl_shift_f => .search,
            // The app answers the package's shortcuts before editing, the way
            // `ctrl_alt_p` is answered.
            .ctrl_shift_s => .web_curate,
            .ctrl_shift_w => .web_activity,
            // The session and Blackhole selectors have first use of Ctrl+R.
            .ctrl_r => blk: {
                if (self.is_composer) self.startHistorySearch();
                break :blk .none;
            },
            .ctrl_s, .alt_r => .none,
            .ctrl_x => .copy_message,
            .alt_enter => .queue_followup,
            .alt_up => .edit_queued,
            .alt_down => .toggle_queue_mode,
            .alt_b, .ctrl_left => blk: {
                self.wordLeft();
                break :blk .none;
            },
            .alt_d => blk: {
                try self.snapshot(.kill);
                try self.killWordFwd();
                break :blk .none;
            },
            .alt_f, .ctrl_right => blk: {
                self.wordRight();
                break :blk .none;
            },
            .ctrl_y => blk: {
                try self.yank();
                break :blk .none;
            },
            .alt_y => blk: {
                try self.yankPop();
                break :blk .none;
            },
            .ctrl_close_bracket => blk: {
                self.jump_mode = true;
                break :blk .none;
            },
            .esc => blk: {
                // Pi: Esc never discards typed text; the app restores queued
                // messages in front of it when it aborts a running turn.
                break :blk .interrupt;
            },
            .f5, .f6, .f7, .f8, .f9, .alt_a, .alt_m, .alt_i, .alt_s => .none,
            .tab => .tab_complete,
            .page_up => .scroll_up,
            .page_down => .scroll_down,
            .ctrl_home => .scroll_top,
            .ctrl_end => .scroll_end,
            .shift_tab => .cycle_thinking,
        };
    }

    fn insertCp(self: *Editor, cp: u21) !void {
        var enc: [4]u8 = undefined;
        const n = try std.unicode.utf8Encode(cp, &enc);
        try self.buf.insertSlice(self.alloc, self.cur, enc[0..n]);
        self.cur += n;
    }

    /// The cursor moves by grapheme cluster, like pi's editor: a base and its
    /// combining marks, an emoji sequence and a flag are one step.
    fn moveLeft(self: *Editor) void {
        if (self.cur == 0) return;
        // Pi moves over a paste marker as one unit.
        if (self.markerEndingAt(self.cur)) |m| {
            self.cur = m.start;
            return;
        }
        self.cur = grapheme.clusterStart(self.buf.items, self.cur);
    }

    fn moveRight(self: *Editor) void {
        if (self.cur >= self.buf.items.len) return;
        // Pi moves over a paste marker as one unit.
        if (self.markerAt(self.cur)) |m| {
            self.cur += m.len;
            return;
        }
        self.cur = grapheme.clusterAfter(self.buf.items, self.cur);
    }

    /// Backspace removes the whole cluster before the cursor. Deleting one
    /// code point of `e` + U+0301 or of an emoji sequence leaves a broken
    /// sequence or a stray mark behind, in either profile.
    fn backspace(self: *Editor) !void {
        if (self.cur == 0) return;
        // Pi: backspace over a marker drops the whole paste, deletes the marker
        // and renumbers the pastes above it.
        if (self.markerEndingAt(self.cur)) |m| {
            deleteRange(self, m.start, self.cur);
            // deleteRange leaves the cursor alone: the marker's start is where
            // the text before it ends, and the next edit inserts there.
            self.cur = m.start;
            try self.dropPaste(m.id);
            return;
        }
        const end = self.cur;
        const start = grapheme.clusterStart(self.buf.items, end);
        deleteRange(self, start, end);
        self.cur = start;
    }

    /// Forward delete removes the whole cluster at the cursor.
    fn delete(self: *Editor) void {
        if (self.cur >= self.buf.items.len) return;
        // Pi deletes a marker whole on forward delete too, but leaves the paste
        // in its map.
        if (self.markerAt(self.cur)) |m| {
            deleteRange(self, self.cur, self.cur + m.len);
            return;
        }
        const end = grapheme.clusterAfter(self.buf.items, self.cur);
        deleteRange(self, self.cur, end);
    }

    fn killToEol(self: *Editor) !void {
        if (self.cur >= self.buf.items.len) return;

        var end = std.mem.indexOfScalarPos(u8, self.buf.items, self.cur, '\n') orelse self.buf.items.len;
        // Emacs behavior: at end-of-line, kill the newline to join lines.
        if (end == self.cur and self.buf.items[self.cur] == '\n') {
            end = @min(self.buf.items.len, self.cur + 1);
        }
        if (end <= self.cur) return;

        try self.krPush(self.buf.items[self.cur..end], false);
        deleteRange(self, self.cur, end);
    }

    fn killLine(self: *Editor) !void {
        if (self.loginDraft()) return self.clear();
        if (self.buf.items.len > 0) {
            try self.krPush(self.buf.items, true);
        }
        self.buf.items.len = 0;
        self.cur = 0;
    }

    fn killWordBack(self: *Editor) !void {
        if (self.cur == 0) return;
        const end = self.cur;
        // Skip whitespace backward
        while (self.cur > 0 and isSpace(self.buf.items[self.cur - 1])) self.cur -= 1;
        // Skip word chars backward
        while (self.cur > 0 and !isSpace(self.buf.items[self.cur - 1])) self.cur -= 1;
        try self.krPush(self.buf.items[self.cur..end], true);
        deleteRange(self, self.cur, end);
    }

    fn snapshot(self: *Editor, kind: EditKind) !void {
        if (kind != self.last_edit or self.last_edit == .other) {
            if (self.loginDraft()) return;
            const snap = UndoEntry{
                .buf = try self.alloc.dupe(u8, self.buf.items),
                .cur = self.cur,
            };
            errdefer snap.deinit(self.alloc);
            try self.undo_stack.append(self.alloc, snap);
            // Clear redo stack on new edit
            for (self.redo_stack.items) |e| e.deinit(self.alloc);
            self.redo_stack.items.len = 0;
            // Limit stack size
            if (self.undo_stack.items.len > 100) {
                self.undo_stack.items[0].deinit(self.alloc);
                _ = self.undo_stack.orderedRemove(0);
            }
        }
        self.last_edit = kind;
    }

    fn undoOp(self: *Editor) !void {
        if (self.undo_stack.items.len == 0 or self.loginDraft()) return;
        const redo_snap = UndoEntry{
            .buf = try self.alloc.dupe(u8, self.buf.items),
            .cur = self.cur,
        };
        try self.redo_stack.append(self.alloc, redo_snap);
        const snap = self.undo_stack.pop().?;
        self.buf.items.len = 0;
        try self.buf.appendSlice(self.alloc, snap.buf);
        self.cur = snap.cur;
        snap.deinit(self.alloc);
        self.last_edit = .none;
    }

    fn redoOp(self: *Editor) !void {
        if (self.redo_stack.items.len == 0 or self.loginDraft()) return;
        const undo_snap = UndoEntry{
            .buf = try self.alloc.dupe(u8, self.buf.items),
            .cur = self.cur,
        };
        try self.undo_stack.append(self.alloc, undo_snap);
        const snap = self.redo_stack.pop().?;
        self.buf.items.len = 0;
        try self.buf.appendSlice(self.alloc, snap.buf);
        self.cur = snap.cur;
        snap.deinit(self.alloc);
        self.last_edit = .none;
    }

    fn jumpToChar(self: *Editor, target: u21) void {
        const items = self.buf.items;
        var i = self.cur;
        // Skip current codepoint
        if (i < items.len) {
            i += utf8SeqLen(items[i]);
        }
        // Search forward for target
        while (i < items.len) {
            const n = utf8SeqLen(items[i]);
            if (i + n <= items.len) {
                const cp = std.unicode.utf8Decode(items[i .. i + n]) catch {
                    i += n;
                    continue;
                };
                if (cp == target) {
                    self.cur = i;
                    return;
                }
            }
            i += n;
        }
    }

    fn killWordFwd(self: *Editor) !void {
        if (self.cur >= self.buf.items.len) return;
        const start = self.cur;
        var end = start;
        while (end < self.buf.items.len and isSpace(self.buf.items[end])) end += 1;
        while (end < self.buf.items.len and !isSpace(self.buf.items[end])) end += 1;
        if (end == start) return;
        try self.krPush(self.buf.items[start..end], false);
        deleteRange(self, start, end);
    }

    fn krPush(self: *Editor, killed: []const u8, prepend: bool) !void {
        if (killed.len == 0 or self.loginDraft()) return;
        if (self.last_was_kill and self.kr_len > 0) {
            const idx = (self.kr_head + 8 - 1) % 8;
            if (self.kill_ring[idx]) |prev| {
                const new = try self.alloc.alloc(u8, prev.len + killed.len);
                if (prepend) {
                    @memcpy(new[0..killed.len], killed);
                    @memcpy(new[killed.len..], prev);
                } else {
                    @memcpy(new[0..prev.len], prev);
                    @memcpy(new[prev.len..], killed);
                }
                self.alloc.free(prev);
                self.kill_ring[idx] = new;
            } else {
                self.kill_ring[idx] = try self.alloc.dupe(u8, killed);
            }
        } else {
            if (self.kill_ring[self.kr_head]) |old| self.alloc.free(old);
            self.kill_ring[self.kr_head] = try self.alloc.dupe(u8, killed);
            self.kr_head = (self.kr_head + 1) % 8;
            if (self.kr_len < 8) self.kr_len += 1;
        }
        self.last_was_kill = true;
    }

    fn yank(self: *Editor) !void {
        if (self.kr_len == 0) return;
        try self.snapshot(.other);
        self.kr_yank_idx = 0;
        const idx = (self.kr_head + 8 - 1) % 8;
        const entry = self.kill_ring[idx] orelse return;
        const pos = self.cur;
        try self.buf.insertSlice(self.alloc, self.cur, entry);
        self.cur += entry.len;
        self.yank_mark = .{ .pos = pos, .len = entry.len };
    }

    fn yankPop(self: *Editor) !void {
        const mark = self.yank_mark orelse return;
        if (self.kr_len <= 1) return;
        try self.snapshot(.other);
        deleteRange(self, mark.pos, mark.pos + mark.len);
        self.cur = mark.pos;
        self.kr_yank_idx = (self.kr_yank_idx + 1) % self.kr_len;
        const idx = (self.kr_head + 8 - 1 - @as(usize, self.kr_yank_idx)) % 8;
        const entry = self.kill_ring[idx] orelse return;
        const pos = self.cur;
        try self.buf.insertSlice(self.alloc, self.cur, entry);
        self.cur += entry.len;
        self.yank_mark = .{ .pos = pos, .len = entry.len };
    }

    fn wordLeft(self: *Editor) void {
        if (self.cur == 0) return;
        // Skip whitespace backward
        while (self.cur > 0 and isSpace(self.buf.items[self.cur - 1])) self.cur -= 1;
        // Skip word chars backward
        while (self.cur > 0 and !isSpace(self.buf.items[self.cur - 1])) self.cur -= 1;
    }

    fn wordRight(self: *Editor) void {
        const items = self.buf.items;
        // Skip word chars forward
        while (self.cur < items.len and !isSpace(items[self.cur])) self.cur += 1;
        // Skip whitespace forward
        while (self.cur < items.len and isSpace(items[self.cur])) self.cur += 1;
    }

    fn isSpace(b: u8) bool {
        return b == ' ' or b == '\t' or b == '\n';
    }

    fn deleteRange(self: *Editor, start: usize, end: usize) void {
        const tail = self.buf.items[end..];
        std.mem.copyForwards(u8, self.buf.items[start .. start + tail.len], tail);
        self.buf.items.len -= end - start;
    }

    fn histPrev(self: *Editor) !void {
        if (self.hist.items.len == 0 or self.loginDraft()) return;
        if (self.hist_idx == null) {
            // Stash current input
            self.stash.items.len = 0;
            try self.stash.appendSlice(self.alloc, self.buf.items);
            self.hist_idx = self.hist.items.len - 1;
        } else if (self.hist_idx.? > 0) {
            self.hist_idx.? -= 1;
        } else {
            return; // at oldest
        }
        try self.loadHistEntry();
    }

    fn histNext(self: *Editor) !void {
        if (self.hist_idx == null or self.loginDraft()) return;
        if (self.hist_idx.? + 1 < self.hist.items.len) {
            self.hist_idx.? += 1;
            try self.loadHistEntry();
        } else {
            // Restore stashed input
            self.hist_idx = null;
            self.buf.items.len = 0;
            try self.buf.appendSlice(self.alloc, self.stash.items);
            self.cur = self.buf.items.len;
            self.stash.items.len = 0;
        }
    }

    fn loadHistEntry(self: *Editor) !void {
        const entry = self.hist.items[self.hist_idx.?];
        self.buf.items.len = 0;
        try self.buf.appendSlice(self.alloc, entry);
        self.cur = self.buf.items.len;
    }

    fn utf8SeqLen(lead: u8) usize {
        return std.unicode.utf8ByteSequenceLength(lead) catch 1;
    }
};

fn snapAlloc(alloc: std.mem.Allocator, ed: *const Editor) ![]u8 {
    return std.fmt.allocPrint(
        alloc,
        "text={s}|cur={}|hist_len={}|hist_idx={?}|kr_len={}|jump={}",
        .{
            ed.text(),
            ed.cur,
            ed.hist.items.len,
            ed.hist_idx,
            ed.kr_len,
            ed.jump_mode,
        },
    );
}

test "editor supports utf8 insert cursor movement and deletion" {
    var ed = Editor.init(std.testing.allocator);
    defer ed.deinit();

    _ = try ed.apply(.{ .char = 'A' });
    _ = try ed.apply(.{ .char = 0x03b2 });
    _ = try ed.apply(.{ .char = 'Z' });
    try std.testing.expectEqualStrings("AβZ", ed.text());

    _ = try ed.apply(.{ .left = {} });
    _ = try ed.apply(.{ .backspace = {} });
    try std.testing.expectEqualStrings("AZ", ed.text());

    _ = try ed.apply(.{ .home = {} });
    _ = try ed.apply(.{ .delete = {} });
    try std.testing.expectEqualStrings("Z", ed.text());
}

test "editor maps enter and ctrl-c to actions" {
    var ed = Editor.init(std.testing.allocator);
    defer ed.deinit();

    try std.testing.expect((try ed.apply(.{ .enter = {} })) == .submit);
    // ctrl-c on empty → cancel (quit)
    try std.testing.expect((try ed.apply(.{ .ctrl_c = {} })) == .cancel);
}

test "esc clears editor text" {
    var ed = Editor.init(std.testing.allocator);
    defer ed.deinit();

    _ = try ed.apply(.{ .char = 'h' });
    _ = try ed.apply(.{ .char = 'i' });
    try std.testing.expectEqualStrings("hi", ed.text());

    // ESC with text → interrupt, text kept (Pi)
    try std.testing.expect((try ed.apply(.{ .esc = {} })) == .interrupt);
    try std.testing.expectEqualStrings("hi", ed.text());

    // ESC on empty → interrupt (no-op clear)
    try std.testing.expect((try ed.apply(.{ .esc = {} })) == .interrupt);
}

test "ctrl-c clears text first then cancels" {
    var ed = Editor.init(std.testing.allocator);
    defer ed.deinit();

    _ = try ed.apply(.{ .char = 'x' });
    // ctrl-c with text → interrupt + clear
    try std.testing.expect((try ed.apply(.{ .ctrl_c = {} })) == .interrupt);
    try std.testing.expectEqualStrings("", ed.text());

    // ctrl-c on empty → cancel (quit)
    try std.testing.expect((try ed.apply(.{ .ctrl_c = {} })) == .cancel);
}

test "ctrl-d exits on empty, no-op on text" {
    var ed = Editor.init(std.testing.allocator);
    defer ed.deinit();

    // empty → cancel (exit)
    try std.testing.expect((try ed.apply(.{ .ctrl_d = {} })) == .cancel);

    _ = try ed.apply(.{ .char = 'a' });
    // with text → none (no-op)
    try std.testing.expect((try ed.apply(.{ .ctrl_d = {} })) == .none);
}

test "shift-tab cycles thinking" {
    var ed = Editor.init(std.testing.allocator);
    defer ed.deinit();

    try std.testing.expect((try ed.apply(.{ .shift_tab = {} })) == .cycle_thinking);
}

test "ctrl-p cycles model" {
    var ed = Editor.init(std.testing.allocator);
    defer ed.deinit();

    try std.testing.expect((try ed.apply(.{ .ctrl_p = {} })) == .cycle_model);
}

test "ctrl-k kills to end of line" {
    var ed = Editor.init(std.testing.allocator);
    defer ed.deinit();

    _ = try ed.apply(.{ .char = 'a' });
    _ = try ed.apply(.{ .char = 'b' });
    _ = try ed.apply(.{ .char = 'c' });
    _ = try ed.apply(.{ .left = {} });
    // cursor after 'b', kill 'c'
    try std.testing.expect((try ed.apply(.{ .ctrl_k = {} })) == .kill_to_eol);
    try std.testing.expectEqualStrings("ab", ed.text());
}

test "ctrl-k at end is no-op" {
    var ed = Editor.init(std.testing.allocator);
    defer ed.deinit();

    _ = try ed.apply(.{ .char = 'x' });
    try std.testing.expect((try ed.apply(.{ .ctrl_k = {} })) == .kill_to_eol);
    try std.testing.expectEqualStrings("x", ed.text());
}

test "ctrl-j inserts newline for multiline input" {
    var ed = Editor.init(std.testing.allocator);
    defer ed.deinit();

    _ = try ed.apply(.{ .char = 'a' });
    _ = try ed.apply(.{ .ctrl_j = {} });
    _ = try ed.apply(.{ .char = 'b' });
    try std.testing.expectEqualStrings("a\nb", ed.text());
}

test "ctrl-k kills to end of current line only" {
    var ed = Editor.init(std.testing.allocator);
    defer ed.deinit();

    try ed.setText("abc\ndef");
    ed.cur = 1; // after 'a'
    try std.testing.expect((try ed.apply(.{ .ctrl_k = {} })) == .kill_to_eol);
    try std.testing.expectEqualStrings("a\ndef", ed.text());
}

test "ctrl-k at line end kills newline" {
    var ed = Editor.init(std.testing.allocator);
    defer ed.deinit();

    try ed.setText("abc\ndef");
    ed.cur = 3; // at newline
    try std.testing.expect((try ed.apply(.{ .ctrl_k = {} })) == .kill_to_eol);
    try std.testing.expectEqualStrings("abcdef", ed.text());
}

test "setText replaces editor content" {
    var ed = Editor.init(std.testing.allocator);
    defer ed.deinit();

    _ = try ed.apply(.{ .char = 'a' });
    try ed.setText("hello world");
    try std.testing.expectEqualStrings("hello world", ed.text());
    try std.testing.expectEqual(ed.buf.items.len, ed.cur);
}

test "insertSlice inserts at cursor" {
    var ed = Editor.init(std.testing.allocator);
    defer ed.deinit();

    _ = try ed.apply(.{ .char = 'a' });
    _ = try ed.apply(.{ .char = 'b' });
    _ = try ed.apply(.{ .left = {} });
    try ed.insertSlice("XY");
    try std.testing.expectEqualStrings("aXYb", ed.text());
    try std.testing.expectEqual(@as(usize, 3), ed.cur);
}

test "new keys produce correct actions" {
    var ed = Editor.init(std.testing.allocator);
    defer ed.deinit();

    try std.testing.expect((try ed.apply(.{ .ctrl_z = {} })) == .none); // undo (no-op on empty)
    try std.testing.expect((try ed.apply(.{ .ctrl_l = {} })) == .select_model);
    try std.testing.expect((try ed.apply(.{ .ctrl_g = {} })) == .ext_editor);
    try std.testing.expect((try ed.apply(.{ .ctrl_v = {} })) == .paste_image);
    try std.testing.expect((try ed.apply(.{ .alt_enter = {} })) == .queue_followup);
    try std.testing.expect((try ed.apply(.{ .alt_up = {} })) == .edit_queued);
    try std.testing.expect((try ed.apply(.{ .alt_down = {} })) == .toggle_queue_mode);
    try std.testing.expect((try ed.apply(.{ .shift_ctrl_p = {} })) == .reverse_cycle_model);
}

test "input history navigates with up/down" {
    const OhSnap = @import("ohsnap");
    const oh = OhSnap{};
    var ed = Editor.init(std.testing.allocator);
    defer ed.deinit();

    // Type and submit "hello"
    _ = try ed.apply(.{ .char = 'h' });
    _ = try ed.apply(.{ .char = 'i' });
    try ed.pushHistory(ed.text());
    ed.clear();

    // Type and submit "world"
    _ = try ed.apply(.{ .char = 'g' });
    _ = try ed.apply(.{ .char = 'o' });
    try ed.pushHistory(ed.text());
    ed.clear();

    // Up → "go" (most recent)
    _ = try ed.apply(.{ .up = {} });
    const s1 = try snapAlloc(std.testing.allocator, &ed);
    defer std.testing.allocator.free(s1);

    // Up → "hi" (older)
    _ = try ed.apply(.{ .up = {} });
    const s2 = try snapAlloc(std.testing.allocator, &ed);
    defer std.testing.allocator.free(s2);

    // Up at oldest → stays "hi"
    _ = try ed.apply(.{ .up = {} });
    const s3 = try snapAlloc(std.testing.allocator, &ed);
    defer std.testing.allocator.free(s3);

    // Down → "go"
    _ = try ed.apply(.{ .down = {} });
    const s4 = try snapAlloc(std.testing.allocator, &ed);
    defer std.testing.allocator.free(s4);

    // Down → back to empty (stashed input)
    _ = try ed.apply(.{ .down = {} });
    const s5 = try snapAlloc(std.testing.allocator, &ed);
    defer std.testing.allocator.free(s5);
    const snap = try std.fmt.allocPrint(std.testing.allocator, "{s}\n{s}\n{s}\n{s}\n{s}", .{ s1, s2, s3, s4, s5 });
    defer std.testing.allocator.free(snap);
    try oh.snap(@src(),
        \\[]u8
        \\  "text=go|cur=2|hist_len=2|hist_idx=1|kr_len=0|jump=false
        \\text=hi|cur=2|hist_len=2|hist_idx=0|kr_len=0|jump=false
        \\text=hi|cur=2|hist_len=2|hist_idx=0|kr_len=0|jump=false
        \\text=go|cur=2|hist_len=2|hist_idx=1|kr_len=0|jump=false
        \\text=|cur=0|hist_len=2|hist_idx=null|kr_len=0|jump=false"
    ).expectEqual(snap);
}

test "history stashes current input" {
    const OhSnap = @import("ohsnap");
    const oh = OhSnap{};
    var ed = Editor.init(std.testing.allocator);
    defer ed.deinit();

    try ed.pushHistory("prev");

    // Type partial input
    _ = try ed.apply(.{ .char = 'x' });
    _ = try ed.apply(.{ .char = 'y' });

    // Up → stashes "xy", shows "prev"
    _ = try ed.apply(.{ .up = {} });
    const s1 = try snapAlloc(std.testing.allocator, &ed);
    defer std.testing.allocator.free(s1);

    // Down → restores "xy"
    _ = try ed.apply(.{ .down = {} });
    const s2 = try snapAlloc(std.testing.allocator, &ed);
    defer std.testing.allocator.free(s2);
    const snap = try std.fmt.allocPrint(std.testing.allocator, "{s}\n{s}", .{ s1, s2 });
    defer std.testing.allocator.free(snap);
    try oh.snap(@src(),
        \\[]u8
        \\  "text=prev|cur=4|hist_len=1|hist_idx=0|kr_len=0|jump=false
        \\text=xy|cur=2|hist_len=1|hist_idx=null|kr_len=0|jump=false"
    ).expectEqual(snap);
}

test "history deduplicates consecutive entries" {
    var ed = Editor.init(std.testing.allocator);
    defer ed.deinit();

    try ed.pushHistory("same");
    try ed.pushHistory("same");
    try std.testing.expectEqual(@as(usize, 1), ed.hist.items.len);

    try ed.pushHistory("diff");
    try std.testing.expectEqual(@as(usize, 2), ed.hist.items.len);
}

test "ctrl-a moves to start, ctrl-e to end" {
    var ed = Editor.init(std.testing.allocator);
    defer ed.deinit();

    _ = try ed.apply(.{ .char = 'a' });
    _ = try ed.apply(.{ .char = 'b' });
    _ = try ed.apply(.{ .char = 'c' });
    try std.testing.expectEqual(@as(usize, 3), ed.cur);

    _ = try ed.apply(.{ .ctrl_a = {} });
    try std.testing.expectEqual(@as(usize, 0), ed.cur);

    _ = try ed.apply(.{ .ctrl_e = {} });
    try std.testing.expectEqual(@as(usize, 3), ed.cur);
}

test "ctrl-u kills whole line" {
    var ed = Editor.init(std.testing.allocator);
    defer ed.deinit();

    _ = try ed.apply(.{ .char = 'h' });
    _ = try ed.apply(.{ .char = 'i' });
    _ = try ed.apply(.{ .ctrl_u = {} });
    try std.testing.expectEqualStrings("", ed.text());
    try std.testing.expectEqual(@as(usize, 0), ed.cur);
}

test "ctrl-w kills word backward" {
    const OhSnap = @import("ohsnap");
    const oh = OhSnap{};
    var ed = Editor.init(std.testing.allocator);
    defer ed.deinit();

    try ed.setText("hello world foo");
    _ = try ed.apply(.{ .ctrl_w = {} });
    const s1 = try snapAlloc(std.testing.allocator, &ed);
    defer std.testing.allocator.free(s1);

    _ = try ed.apply(.{ .ctrl_w = {} });
    const s2 = try snapAlloc(std.testing.allocator, &ed);
    defer std.testing.allocator.free(s2);

    _ = try ed.apply(.{ .ctrl_w = {} });
    const s3 = try snapAlloc(std.testing.allocator, &ed);
    defer std.testing.allocator.free(s3);
    const snap = try std.fmt.allocPrint(std.testing.allocator, "{s}\n{s}\n{s}", .{ s1, s2, s3 });
    defer std.testing.allocator.free(snap);
    try oh.snap(@src(),
        \\[]u8
        \\  "text=hello world |cur=12|hist_len=0|hist_idx=null|kr_len=1|jump=false
        \\text=hello |cur=6|hist_len=0|hist_idx=null|kr_len=1|jump=false
        \\text=|cur=0|hist_len=0|hist_idx=null|kr_len=1|jump=false"
    ).expectEqual(snap);
}

test "alt-b and alt-f move by word" {
    var ed = Editor.init(std.testing.allocator);
    defer ed.deinit();

    try ed.setText("hello world foo");
    // cursor at end (15)

    _ = try ed.apply(.{ .alt_b = {} });
    try std.testing.expectEqual(@as(usize, 12), ed.cur); // before "foo"

    _ = try ed.apply(.{ .alt_b = {} });
    try std.testing.expectEqual(@as(usize, 6), ed.cur); // before "world"

    _ = try ed.apply(.{ .alt_f = {} });
    try std.testing.expectEqual(@as(usize, 12), ed.cur); // after "world "

    _ = try ed.apply(.{ .alt_f = {} });
    try std.testing.expectEqual(@as(usize, 15), ed.cur); // end
}

test "word movement with utf-8 multibyte characters" {
    var ed = Editor.init(std.testing.allocator);
    defer ed.deinit();

    // "hi 日本語 bye" — 日=\xe6\x97\xa5 本=\xe6\x9c\xac 語=\xe8\xaa\x9e
    try ed.setText("hi \xe6\x97\xa5\xe6\x9c\xac\xe8\xaa\x9e bye");

    // cursor at end (16)
    _ = try ed.apply(.{ .alt_b = {} }); // before "bye"
    try std.testing.expectEqual(@as(usize, 13), ed.cur);

    _ = try ed.apply(.{ .alt_b = {} }); // before "日本語"
    try std.testing.expectEqual(@as(usize, 3), ed.cur);
    // cur=3 is start of 日 (0xe6) — valid UTF-8 lead byte
    try std.testing.expect(ed.buf.items[ed.cur] == 0xe6);

    _ = try ed.apply(.{ .alt_b = {} }); // before "hi"
    try std.testing.expectEqual(@as(usize, 0), ed.cur);

    _ = try ed.apply(.{ .alt_f = {} }); // after "hi "
    try std.testing.expectEqual(@as(usize, 3), ed.cur);

    _ = try ed.apply(.{ .alt_f = {} }); // after "日本語 "
    try std.testing.expectEqual(@as(usize, 13), ed.cur);
}

test "alt-d deletes word forward" {
    var ed = Editor.init(std.testing.allocator);
    defer ed.deinit();

    try ed.setText("hello world foo");
    ed.cur = 0;
    _ = try ed.apply(.{ .alt_d = {} });
    // Deletes "hello" (skips word chars), leaves " world foo"
    try std.testing.expectEqualStrings(" world foo", ed.text());
    try std.testing.expectEqual(@as(usize, 0), ed.cur);

    _ = try ed.apply(.{ .alt_d = {} });
    // Deletes " world" (skips space then word), leaves " foo"
    try std.testing.expectEqualStrings(" foo", ed.text());

    _ = try ed.apply(.{ .alt_d = {} });
    try std.testing.expectEqualStrings("", ed.text());
}

test "alt-d at end is no-op" {
    var ed = Editor.init(std.testing.allocator);
    defer ed.deinit();

    try ed.setText("hi");
    // cursor at end
    _ = try ed.apply(.{ .alt_d = {} });
    try std.testing.expectEqualStrings("hi", ed.text());
}

test "kill ring: ctrl-k saves killed text for yank" {
    var ed = Editor.init(std.testing.allocator);
    defer ed.deinit();

    try ed.setText("hello world");
    ed.cur = 5; // after "hello"
    _ = try ed.apply(.{ .ctrl_k = {} });
    try std.testing.expectEqualStrings("hello", ed.text());

    // Yank should restore " world"
    ed.cur = 5;
    _ = try ed.apply(.{ .ctrl_y = {} });
    try std.testing.expectEqualStrings("hello world", ed.text());
}

test "kill ring: ctrl-w saves for yank" {
    var ed = Editor.init(std.testing.allocator);
    defer ed.deinit();

    try ed.setText("hello world");
    _ = try ed.apply(.{ .ctrl_w = {} });
    try std.testing.expectEqualStrings("hello ", ed.text());

    ed.cur = 0;
    _ = try ed.apply(.{ .ctrl_y = {} });
    try std.testing.expectEqualStrings("worldhello ", ed.text());
}

test "kill ring: consecutive kills accumulate" {
    var ed = Editor.init(std.testing.allocator);
    defer ed.deinit();

    try ed.setText("aaa bbb ccc");
    // Kill "ccc" then "bbb " — consecutive backward kills accumulate
    _ = try ed.apply(.{ .ctrl_w = {} }); // kills "ccc"
    try std.testing.expectEqualStrings("aaa bbb ", ed.text());

    _ = try ed.apply(.{ .ctrl_w = {} }); // kills "bbb " (accumulates)
    try std.testing.expectEqualStrings("aaa ", ed.text());

    // Yank should give "bbb ccc" (prepend mode for backward kills)
    _ = try ed.apply(.{ .ctrl_y = {} });
    try std.testing.expectEqualStrings("aaa bbb ccc", ed.text());
}

test "kill ring: non-kill breaks accumulation" {
    var ed = Editor.init(std.testing.allocator);
    defer ed.deinit();

    try ed.setText("aaa bbb");
    _ = try ed.apply(.{ .ctrl_w = {} }); // kills "bbb"
    _ = try ed.apply(.{ .char = 'X' }); // non-kill breaks chain
    _ = try ed.apply(.{ .ctrl_w = {} }); // kills "X" (new entry)

    // Yank should give "X" (most recent), not "Xbbb"
    ed.cur = 0;
    _ = try ed.apply(.{ .ctrl_y = {} });
    try std.testing.expectEqualStrings("Xaaa ", ed.text());
}

test "yank with empty kill ring is no-op" {
    var ed = Editor.init(std.testing.allocator);
    defer ed.deinit();

    try ed.setText("hello");
    _ = try ed.apply(.{ .ctrl_y = {} });
    try std.testing.expectEqualStrings("hello", ed.text());
}

test "yank-pop cycles through kill ring" {
    const OhSnap = @import("ohsnap");
    const oh = OhSnap{};
    var ed = Editor.init(std.testing.allocator);
    defer ed.deinit();

    // Kill two separate items
    try ed.setText("aaa");
    _ = try ed.apply(.{ .ctrl_u = {} }); // kills "aaa"

    try ed.setText("bbb");
    _ = try ed.apply(.{ .ctrl_u = {} }); // kills "bbb"

    // Yank most recent ("bbb")
    _ = try ed.apply(.{ .ctrl_y = {} });
    const s1 = try snapAlloc(std.testing.allocator, &ed);
    defer std.testing.allocator.free(s1);

    // Yank-pop to older ("aaa")
    _ = try ed.apply(.{ .alt_y = {} });
    const s2 = try snapAlloc(std.testing.allocator, &ed);
    defer std.testing.allocator.free(s2);
    const snap = try std.fmt.allocPrint(std.testing.allocator, "{s}\n{s}", .{ s1, s2 });
    defer std.testing.allocator.free(snap);
    try oh.snap(@src(),
        \\[]u8
        \\  "text=bbb|cur=3|hist_len=0|hist_idx=null|kr_len=2|jump=false
        \\text=aaa|cur=3|hist_len=0|hist_idx=null|kr_len=2|jump=false"
    ).expectEqual(snap);
}

test "yank-pop without prior yank is no-op" {
    var ed = Editor.init(std.testing.allocator);
    defer ed.deinit();

    try ed.setText("hello");
    _ = try ed.apply(.{ .alt_y = {} });
    try std.testing.expectEqualStrings("hello", ed.text());
}

test "alt-d saves to kill ring" {
    var ed = Editor.init(std.testing.allocator);
    defer ed.deinit();

    try ed.setText("hello world");
    ed.cur = 0;
    _ = try ed.apply(.{ .alt_d = {} }); // kills "hello"
    try std.testing.expectEqualStrings(" world", ed.text());

    ed.cur = ed.buf.items.len;
    _ = try ed.apply(.{ .ctrl_y = {} });
    try std.testing.expectEqualStrings(" worldhello", ed.text());
}

test "ctrl-u saves to kill ring" {
    var ed = Editor.init(std.testing.allocator);
    defer ed.deinit();

    try ed.setText("hello");
    _ = try ed.apply(.{ .ctrl_u = {} });
    try std.testing.expectEqualStrings("", ed.text());

    _ = try ed.apply(.{ .ctrl_y = {} });
    try std.testing.expectEqualStrings("hello", ed.text());
}

test "ctrl-] jump-to-char forward" {
    var ed = Editor.init(std.testing.allocator);
    defer ed.deinit();

    try ed.setText("hello world");
    ed.cur = 0;
    _ = try ed.apply(.{ .ctrl_close_bracket = {} }); // enter jump mode
    _ = try ed.apply(.{ .char = 'o' }); // jump to first 'o'
    try std.testing.expectEqual(@as(usize, 4), ed.cur); // 'o' in "hello"

    // Jump again to next 'o'
    _ = try ed.apply(.{ .ctrl_close_bracket = {} });
    _ = try ed.apply(.{ .char = 'o' });
    try std.testing.expectEqual(@as(usize, 7), ed.cur); // 'o' in "world"
}

test "ctrl-] no match stays in place" {
    var ed = Editor.init(std.testing.allocator);
    defer ed.deinit();

    try ed.setText("hello");
    ed.cur = 0;
    _ = try ed.apply(.{ .ctrl_close_bracket = {} });
    _ = try ed.apply(.{ .char = 'z' }); // no 'z' in "hello"
    try std.testing.expectEqual(@as(usize, 0), ed.cur);
}

test "ctrl-] cancel with non-char key" {
    const OhSnap = @import("ohsnap");
    const oh = OhSnap{};
    var ed = Editor.init(std.testing.allocator);
    defer ed.deinit();

    try ed.setText("hello");
    ed.cur = 0;
    _ = try ed.apply(.{ .ctrl_close_bracket = {} });
    _ = try ed.apply(.{ .esc = {} }); // cancel jump mode
    const snap = try snapAlloc(std.testing.allocator, &ed);
    defer std.testing.allocator.free(snap);
    try oh.snap(@src(),
        \\[]u8
        \\  "text=hello|cur=0|hist_len=0|hist_idx=null|kr_len=0|jump=false"
    ).expectEqual(snap);
}

test "VIEWER-COMMENT a block goes under the message as one undoable edit" {
    const alloc = std.testing.allocator;
    var ed = Editor.initComposer(alloc);
    defer ed.deinit();
    ed.pi_markers = true;
    try ed.appendBlock("a.zig:1\n> x\n\nwhy?");
    try std.testing.expectEqualStrings("a.zig:1\n> x\n\nwhy?", ed.text());
    try ed.setText("Look at this: \n");
    _ = try ed.apply(.home);
    try ed.appendBlock("a.zig:1\n> x\n\nwhy?");
    try std.testing.expectEqualStrings("Look at this:\n\na.zig:1\n> x\n\nwhy?", ed.text());
    try std.testing.expectEqual(ed.text().len, ed.cursor());
    _ = try ed.apply(.ctrl_z);
    try std.testing.expectEqualStrings("Look at this: \n", ed.text());

    // A quoted line cannot stand for a paste the message holds back.
    try ed.paste("a\nb\nc\nd\ne\nf\ng\nh\ni\nj\nk\nl\n");
    const before = try alloc.dupe(u8, ed.text());
    defer alloc.free(before);
    try std.testing.expectError(error.VoicePasteMarker, ed.appendBlock("a.zig:1\n> [paste #1 +13 lines]\n\nhm"));
    try std.testing.expectEqualStrings(before, ed.text());
    try ed.appendBlock("a.zig:1\n> [paste]\n\nhm");
    try std.testing.expect(std.mem.endsWith(u8, ed.text(), "\n\na.zig:1\n> [paste]\n\nhm"));
}

test "VOICE-EDIT cannot split, repeat or assemble a stored paste marker" {
    const a = std.testing.allocator;
    var ed = Editor.init(a);
    defer ed.deinit();
    ed.pi_markers = true;
    const payload: [1001]u8 = @splat('x');
    try ed.handlePaste(&payload);
    const marker = "[paste #1 1001 chars]";
    try std.testing.expectEqualStrings(marker, ed.text());
    ed.cur = "[paste #1 1001 ".len;
    try std.testing.expectError(error.VoicePasteMarker, ed.dictate("hello"));
    try std.testing.expectEqualStrings(marker, ed.text());
    ed.cur = ed.text().len;
    try std.testing.expectError(error.VoicePasteMarker, ed.dictate("read [paste #1]"));
    try ed.dictate("again");
    const expanded = try ed.expandPastes(a, ed.text());
    defer a.free(expanded);
    try std.testing.expectEqualStrings(&payload ++ " again", expanded);
    try ed.insertSlice(" []");
    ed.cur -= 1;
    try std.testing.expectError(error.VoicePasteMarker, ed.dictate("paste #1"));
    try std.testing.expectEqualStrings(marker ++ " again []", ed.text());
}

test "VOICE-EDIT inserts at UTF-8 cursor with one undo, no hidden paste or lost suffix" {
    for ([_]bool{ true, false }) |pi| {
        var ed = Editor.init(std.testing.allocator);
        defer ed.deinit();
        ed.pi_markers = pi;
        try ed.setText("Check π!");
        _ = try ed.apply(.left);
        try ed.dictate("again");
        try std.testing.expectEqualStrings("Check π again!", ed.text());
        _ = try ed.apply(.ctrl_z);
        try std.testing.expectEqualStrings("Check π!", ed.text());
        try std.testing.expectEqual("Check π".len, ed.cursor());
        try ed.setText("tail");
        _ = try ed.apply(.home);
        try ed.dictate("start");
        try std.testing.expectEqualStrings("start tail", ed.text());
        try ed.setText("(");
        try ed.dictate("voice");
        try std.testing.expectEqualStrings("(voice", ed.text());
        const chunk: [1024]u8 = @splat('x');
        try ed.dictate(&chunk);
        try std.testing.expectEqual("(voice ".len + 1024, ed.text().len);
        try std.testing.expect(!ed.hasPastes());
        _ = try ed.apply(.ctrl_z);
        try std.testing.expectEqualStrings("(voice", ed.text());
    }
}

test "undo restores previous state" {
    var ed = Editor.init(std.testing.allocator);
    defer ed.deinit();

    _ = try ed.apply(.{ .char = 'h' });
    _ = try ed.apply(.{ .char = 'i' });
    try std.testing.expectEqualStrings("hi", ed.text());

    // Kill triggers new undo group
    _ = try ed.apply(.{ .ctrl_k = {} }); // no-op at end, but creates snapshot
    // Type more chars (new group)
    _ = try ed.apply(.{ .char = '!' });
    try std.testing.expectEqualStrings("hi!", ed.text());

    // Undo the '!' insertion
    _ = try ed.apply(.{ .ctrl_z = {} });
    try std.testing.expectEqualStrings("hi", ed.text());
}

test "P23B the pi-web-access shortcuts are editor actions" {
    // The decoder reports the two chords as these keys (`input.zig`
    // `parseKittyKey`), and the app answers them before editing (`index.ts:1783`,
    // `:1798`).
    var ed = Editor.init(std.testing.allocator);
    defer ed.deinit();
    try std.testing.expectEqual(Action.web_curate, try ed.apply(.{ .ctrl_shift_s = {} }));
    try std.testing.expectEqual(Action.web_activity, try ed.apply(.{ .ctrl_shift_w = {} }));
    // Neither chord is a text edit.
    try std.testing.expectEqualStrings("", ed.text());
}

test "undo groups consecutive inserts" {
    var ed = Editor.init(std.testing.allocator);
    defer ed.deinit();

    _ = try ed.apply(.{ .char = 'a' });
    _ = try ed.apply(.{ .char = 'b' });
    _ = try ed.apply(.{ .char = 'c' });
    try std.testing.expectEqualStrings("abc", ed.text());

    // All chars are .insert type → one group → one undo
    _ = try ed.apply(.{ .ctrl_z = {} });
    try std.testing.expectEqualStrings("", ed.text());
}

test "redo after undo" {
    const OhSnap = @import("ohsnap");
    const oh = OhSnap{};
    var ed = Editor.init(std.testing.allocator);
    defer ed.deinit();

    _ = try ed.apply(.{ .char = 'x' });
    _ = try ed.apply(.{ .char = 'y' });

    // Backspace creates new group (delete)
    _ = try ed.apply(.{ .backspace = {} });
    const s1 = try snapAlloc(std.testing.allocator, &ed);
    defer std.testing.allocator.free(s1);

    // Undo backspace
    _ = try ed.apply(.{ .ctrl_z = {} });
    const s2 = try snapAlloc(std.testing.allocator, &ed);
    defer std.testing.allocator.free(s2);

    // Redo backspace
    _ = try ed.apply(.{ .ctrl_shift_z = {} });
    const s3 = try snapAlloc(std.testing.allocator, &ed);
    defer std.testing.allocator.free(s3);
    const snap = try std.fmt.allocPrint(std.testing.allocator, "{s}\n{s}\n{s}", .{ s1, s2, s3 });
    defer std.testing.allocator.free(snap);
    try oh.snap(@src(),
        \\[]u8
        \\  "text=x|cur=1|hist_len=0|hist_idx=null|kr_len=0|jump=false
        \\text=xy|cur=2|hist_len=0|hist_idx=null|kr_len=0|jump=false
        \\text=x|cur=1|hist_len=0|hist_idx=null|kr_len=0|jump=false"
    ).expectEqual(snap);
}

test "undo kill restores killed text" {
    var ed = Editor.init(std.testing.allocator);
    defer ed.deinit();

    try ed.setText("hello world");
    ed.cur = 5;
    _ = try ed.apply(.{ .ctrl_k = {} });
    try std.testing.expectEqualStrings("hello", ed.text());

    _ = try ed.apply(.{ .ctrl_z = {} });
    try std.testing.expectEqualStrings("hello world", ed.text());
    try std.testing.expectEqual(@as(usize, 5), ed.cur);
}

test "undo on empty stack is no-op" {
    var ed = Editor.init(std.testing.allocator);
    defer ed.deinit();

    _ = try ed.apply(.{ .ctrl_z = {} });
    try std.testing.expectEqualStrings("", ed.text());
}

test "redo on empty stack is no-op" {
    var ed = Editor.init(std.testing.allocator);
    defer ed.deinit();

    try ed.setText("hi");
    _ = try ed.apply(.{ .ctrl_shift_z = {} });
    try std.testing.expectEqualStrings("hi", ed.text());
}

test "new edit clears redo stack" {
    var ed = Editor.init(std.testing.allocator);
    defer ed.deinit();

    _ = try ed.apply(.{ .char = 'a' });
    _ = try ed.apply(.{ .backspace = {} }); // new group
    try std.testing.expectEqualStrings("", ed.text());

    _ = try ed.apply(.{ .ctrl_z = {} }); // undo backspace → "a"
    try std.testing.expectEqualStrings("a", ed.text());

    _ = try ed.apply(.{ .char = 'b' }); // new edit clears redo
    try std.testing.expectEqualStrings("ab", ed.text());

    _ = try ed.apply(.{ .ctrl_shift_z = {} }); // redo should be empty → no-op
    try std.testing.expectEqualStrings("ab", ed.text());
}

// -- UX-08: pi's paste markers --

fn ux08Lines(buf: []u8, count: usize) []const u8 {
    var w = std.Io.Writer.fixed(buf);
    for (0..count) |i| {
        // A pasted 30-line block ends on the last line, without a newline
        // after it: pi counts the lines of that text as 30.
        if (i != 0) w.writeByte('\n') catch unreachable;
        w.print("line{d:0>2}", .{i + 1}) catch unreachable;
    }
    return w.buffered();
}

test "ux08 paste: 30 pasted lines become pi's marker and expand again" {
    var ed = Editor.init(std.testing.allocator);
    defer ed.deinit();
    ed.pi_markers = true;
    var lbuf: [512]u8 = undefined;
    const thirty = ux08Lines(&lbuf, 30);

    try ed.paste(thirty);
    try std.testing.expectEqualStrings("[paste #1 +30 lines]", ed.text());
    const expanded = try ed.expandPastes(std.testing.allocator, ed.text());
    defer std.testing.allocator.free(expanded);
    try std.testing.expectEqualStrings(thirty, expanded);
    try std.testing.expect(ed.hasPastes());
}

test "ux08 paste: pi's threshold is over 10 lines or over 1000 chars" {
    var ed = Editor.init(std.testing.allocator);
    defer ed.deinit();
    ed.pi_markers = true;
    var lbuf: [4096]u8 = undefined;

    // 10 lines: pi keeps it inline. 11 lines: a marker with the line count.
    try ed.paste(ux08Lines(&lbuf, 10));
    try std.testing.expectEqualStrings(ux08Lines(&lbuf, 10), ed.text());
    ed.clear();
    try ed.paste(ux08Lines(&lbuf, 11));
    try std.testing.expectEqualStrings("[paste #1 +11 lines]", ed.text());
    ed.clear();

    // One line: 1000 chars stays inline, 1001 chars is a char marker.
    var line: [1001]u8 = undefined;
    @memset(&line, 'x');
    try ed.paste(line[0..1000]);
    try std.testing.expectEqualStrings(line[0..1000], ed.text());
    ed.clear();
    try ed.paste(line[0..1001]);
    try std.testing.expectEqualStrings("[paste #1 1001 chars]", ed.text());
}

test "ux08 paste: backspace over a marker deletes the paste and renumbers" {
    var ed = Editor.init(std.testing.allocator);
    defer ed.deinit();
    ed.pi_markers = true;
    var abuf: [512]u8 = undefined;
    var bbuf: [512]u8 = undefined;
    var cbuf: [512]u8 = undefined;
    const a = ux08Lines(&abuf, 30);
    const b = ux08Lines(&bbuf, 12);
    const c = ux08Lines(&cbuf, 20);

    try ed.paste(a);
    try ed.paste(b);
    try ed.paste(c);
    try std.testing.expectEqualStrings("[paste #1 +30 lines][paste #2 +12 lines][paste #3 +20 lines]", ed.text());

    // Backspace at the end drops paste #3 and its marker whole.
    _ = try ed.apply(.{ .backspace = {} });
    try std.testing.expectEqualStrings("[paste #1 +30 lines][paste #2 +12 lines]", ed.text());
    try std.testing.expectEqual(ed.text().len, ed.cursor());

    // Home, then a marker-atomic step right over #1, then backspace: paste #1
    // goes and the ones above it are renumbered down.
    _ = try ed.apply(.{ .home = {} });
    _ = try ed.apply(.{ .right = {} });
    try std.testing.expectEqual(@as(usize, 20), ed.cursor());
    _ = try ed.apply(.{ .backspace = {} });
    try std.testing.expectEqualStrings("[paste #1 +12 lines]", ed.text());
    try std.testing.expectEqual(@as(usize, 0), ed.cursor());
    const expanded = try ed.expandPastes(std.testing.allocator, ed.text());
    defer std.testing.allocator.free(expanded);
    try std.testing.expectEqualStrings(b, expanded);

    // A new paste at the end continues the numbering after the shift.
    _ = try ed.apply(.{ .end = {} });
    try ed.paste(a);
    try std.testing.expectEqualStrings("[paste #1 +12 lines][paste #2 +30 lines]", ed.text());
    try std.testing.expect(ed.hasPastes());
}

test "ux08 paste: native mode types the paste in and backspaces one character" {
    var ed = Editor.init(std.testing.allocator);
    defer ed.deinit();
    var lbuf: [512]u8 = undefined;
    const thirty = ux08Lines(&lbuf, 30);

    try ed.paste(thirty);
    try std.testing.expectEqualStrings(thirty, ed.text());
    _ = try ed.apply(.{ .backspace = {} });
    try std.testing.expectEqual(@as(usize, 208), ed.text().len);
    try std.testing.expect(!ed.hasPastes());
}

test "ux08 paste: a marker of an unknown paste stays as it is" {
    var ed = Editor.init(std.testing.allocator);
    defer ed.deinit();
    ed.pi_markers = true;
    var lbuf: [512]u8 = undefined;
    const thirty = ux08Lines(&lbuf, 30);
    try ed.paste(thirty);

    // A marker that names a paste which is not there is not expanded.
    const text = "[paste #7 +3 lines]";
    const expanded = try ed.expandPastes(std.testing.allocator, text);
    defer std.testing.allocator.free(expanded);
    try std.testing.expectEqualStrings(text, expanded);

    // The marker of the buffer is parsed the way pi parses it.
    const marker = parseMarkerAt(ed.text(), 0).?;
    try std.testing.expectEqual(@as(usize, 0), marker.start);
    try std.testing.expectEqual(@as(u32, 1), marker.id);
    try std.testing.expectEqual(ed.text().len, marker.len);
    try std.testing.expect(parseMarkerAt(ed.text(), 1) == null);
}

test "ux08 paste: a paste is cleaned the way pi cleans it" {
    var ed = Editor.init(std.testing.allocator);
    defer ed.deinit();
    ed.pi_markers = true;

    // A carriage return is a newline, a tab is four spaces, and the control
    // bytes go away.
    try ed.paste("a\r\nb\tc\x07");
    try std.testing.expectEqualStrings("a\nb    c", ed.text());

    // A terminal that re-encodes Ctrl+J as "ESC [ 106 ; 5 u" is decoded.
    ed.clear();
    try ed.paste("a\x1b[106;5ub");
    try std.testing.expectEqualStrings("a\nb", ed.text());
}
