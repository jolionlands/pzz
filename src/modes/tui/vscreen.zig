//! Virtual screen: off-screen cell buffer for snapshot testing.
const std = @import("std");
const wc = @import("wcwidth.zig");
const frame = @import("frame.zig");

pub const Color = frame.Color;
pub const Style = frame.Style;
pub const Cell = frame.Cell;

/// A screen row holds something other than blanks.
fn rowHasContent(cells: []const Cell) bool {
    for (cells) |c| if (c.cp != ' ') return true;
    return false;
}

/// Append one row of cells as text: trailing blanks trimmed, `\n` between rows.
fn appendRowText(alloc: std.mem.Allocator, out: *std.ArrayList(u8), cells: []const Cell, first: *bool) !void {
    if (!first.*) try out.append(alloc, '\n');
    first.* = false;
    var end = cells.len;
    while (end > 0 and cells[end - 1].cp == ' ') end -= 1;
    var i: usize = 0;
    while (i < end) : (i += 1) {
        var enc: [4]u8 = undefined;
        const n = std.unicode.utf8Encode(cells[i].cp, &enc) catch 1;
        try out.appendSlice(alloc, enc[0..n]);
        try appendMarks(alloc, out, &cells[i]);
    }
}

/// The combining marks a cell carries, written after its base glyph, the way
/// the terminal composes them (UX-52).
fn appendMarks(alloc: std.mem.Allocator, out: *std.ArrayList(u8), cell: *const Cell) !void {
    for (cell.markSlice()) |mark| {
        var enc: [4]u8 = undefined;
        const n = std.unicode.utf8Encode(mark, &enc) catch 1;
        try out.appendSlice(alloc, enc[0..n]);
    }
}

/// Virtual terminal screen for testing. Feed it ANSI output, then query cells.
pub const VScreen = struct {
    alloc: std.mem.Allocator,
    w: usize,
    h: usize,
    cells: []Cell,
    row: usize = 0,
    col: usize = 0,
    style: Style = .{},
    pending: [64]u8 = undefined,
    pending_len: u8 = 0,
    /// Last printed codepoint, for REP (CSI n b).
    last_cp: u21 = ' ',
    /// DECAWM deferred wrap: the last column was just printed; col stays at
    /// w-1 and the next printable wraps to the next row first.
    wrap: bool = false,
    /// LF also returns to column 0 (newline mode), which suits the callers
    /// that feed lines joined by `\n`. A VT terminal with LNM off, which is
    /// what ConPTY drives, only moves down: ConPTY sends a bare LF as a
    /// cursor-down that keeps the column.
    lf_resets_col: bool = true,
    /// The display width of the last glyph printed: a zero-width mark that
    /// follows a wide char belongs to the cells before its continuation cell.
    prev_width: usize = 1,
    /// Rows that scrolled off the top of the screen: the terminal's own
    /// scrollback (IR-1). Each entry owns the cells of the width it had when
    /// it left the screen; `resize` keeps them, `ESC[3J` drops them.
    scrollback: std.ArrayListUnmanaged([]Cell) = .empty,

    pub fn init(alloc: std.mem.Allocator, w: usize, h: usize) !VScreen {
        const cells = try alloc.alloc(Cell, w * h);
        @memset(cells, .{});
        return .{ .alloc = alloc, .w = w, .h = h, .cells = cells };
    }

    /// Resize to w x h, keeping the top-left overlap (like a terminal that
    /// does not reflow). The cursor is clamped into the new grid.
    pub fn resize(self: *VScreen, w: usize, h: usize) !void {
        const cells = try self.alloc.alloc(Cell, w * h);
        @memset(cells, .{});
        const cr = @min(self.h, h);
        const cc = @min(self.w, w);
        var r: usize = 0;
        while (r < cr) : (r += 1) {
            @memcpy(cells[r * w ..][0..cc], self.cells[r * self.w ..][0..cc]);
        }
        self.alloc.free(self.cells);
        self.cells = cells;
        self.w = w;
        self.h = h;
        self.row = @min(self.row, h -| 1);
        if (self.col > w -| 1) self.wrap = false;
        self.col = @min(self.col, w -| 1);
    }

    pub fn deinit(self: *VScreen) void {
        self.clearScrollback();
        self.scrollback.deinit(self.alloc);
        self.alloc.free(self.cells);
        self.* = undefined;
    }

    /// Drop the rows that scrolled off the top (`ESC[3J`).
    pub fn clearScrollback(self: *VScreen) void {
        for (self.scrollback.items) |row| self.alloc.free(row);
        self.scrollback.clearRetainingCapacity();
    }

    pub fn clear(self: *VScreen) void {
        @memset(self.cells, .{});
        self.row = 0;
        self.col = 0;
        self.wrap = false;
        self.style = .{};
    }

    pub fn cellAt(self: *const VScreen, r: usize, c: usize) Cell {
        if (r >= self.h or c >= self.w) return .{};
        return self.cells[r * self.w + c];
    }

    /// Extract text from a row range as a trimmed string.
    pub fn rowText(self: *const VScreen, alloc: std.mem.Allocator, r: usize) ![]u8 {
        if (r >= self.h) return try alloc.alloc(u8, 0);
        var buf = std.ArrayListUnmanaged(u8).empty;
        errdefer buf.deinit(alloc);
        var c: usize = 0;
        while (c < self.w) : (c += 1) {
            const cp = self.cells[r * self.w + c].cp;
            var enc: [4]u8 = undefined;
            const n = std.unicode.utf8Encode(cp, &enc) catch 1;
            try buf.appendSlice(alloc, enc[0..n]);
            try appendMarks(alloc, &buf, &self.cells[r * self.w + c]);
        }
        // Trim trailing spaces.
        var end = buf.items.len;
        while (end > 0 and buf.items[end - 1] == ' ') end -= 1;
        buf.items.len = end;
        return try buf.toOwnedSlice(alloc);
    }

    /// The whole document this byte stream left in the terminal: the rows that
    /// scrolled off the top, then the rows still on screen. Trailing blanks
    /// are trimmed per row and trailing blank screen rows are dropped, so this
    /// is the text a user would select with native mouse selection (IR-1).
    pub fn docText(self: *VScreen, alloc: std.mem.Allocator) ![]u8 {
        var buf = std.ArrayList(u8).empty;
        errdefer buf.deinit(alloc);
        var first = true;
        for (self.scrollback.items) |cells| try appendRowText(alloc, &buf, cells, &first);
        var last_used: usize = 0;
        var r: usize = 0;
        while (r < self.h) : (r += 1) {
            if (rowHasContent(self.cells[r * self.w ..][0..self.w])) last_used = r + 1;
        }
        r = 0;
        while (r < last_used) : (r += 1) {
            try appendRowText(alloc, &buf, self.cells[r * self.w ..][0..self.w], &first);
        }
        return try buf.toOwnedSlice(alloc);
    }

    // ── Feeding ──

    /// Feed raw ANSI bytes (renderer output with cursor movements).
    /// Handles partial ANSI escapes and UTF-8 sequences split across calls.
    pub fn feed(self: *VScreen, data: []const u8) void {
        // Fast path: no pending bytes.
        if (self.pending_len == 0) {
            self.feedInner(data);
            return;
        }
        // Merge pending + new data into a contiguous buffer.
        const plen: usize = self.pending_len;
        // Determine how many new bytes to pull in: enough to complete the
        // sequence, but at most what fills the pending buf.
        const avail = @min(data.len, self.pending.len - plen);
        @memcpy(self.pending[plen .. plen + avail], data[0..avail]);
        const merged_len = plen + avail;
        self.pending_len = 0;
        // Process merged prefix.
        self.feedInner(self.pending[0..merged_len]);
        // If feedInner stashed new pending bytes (incomplete escape in the
        // merged buffer), the remaining data is a continuation. Use feed()
        // to merge the new pending bytes with the continuation data.
        if (avail < data.len) {
            self.feed(data[avail..]);
        }
    }

    fn feedInner(self: *VScreen, data: []const u8) void {
        var i: usize = 0;
        while (i < data.len) {
            if (data[i] == 0x1b) {
                const next = self.parseEsc(data, i);
                if (next > data.len) {
                    // Incomplete escape — stash remainder.
                    self.stashPending(data[i..]);
                    return;
                }
                i = next;
            } else if (data[i] >= 0x80) {
                // Multi-byte UTF-8: check if sequence is complete.
                const seq_len = std.unicode.utf8ByteSequenceLength(data[i]) catch {
                    i += 1;
                    continue;
                };
                if (i + seq_len > data.len) {
                    self.stashPending(data[i..]);
                    return;
                }
                self.putByte(data, &i);
            } else {
                self.putByte(data, &i);
            }
        }
    }

    fn stashPending(self: *VScreen, tail: []const u8) void {
        const n = @min(tail.len, self.pending.len);
        std.mem.copyForwards(u8, self.pending[0..n], tail[0..n]);
        self.pending_len = @intCast(n);
    }

    /// Feed component output lines (one per row, starting at row 0).
    pub fn feedLines(self: *VScreen, lines: []const []const u8) void {
        self.row = 0;
        self.col = 0;
        self.wrap = false;
        self.style = .{};
        for (lines) |line| {
            self.col = 0;
            self.wrap = false;
            self.feed(line);
            self.row += 1;
            if (self.row >= self.h) break;
        }
    }

    fn putByte(self: *VScreen, data: []const u8, i: *usize) void {
        if (data[i.*] == '\n') {
            self.lineFeed();
            if (self.lf_resets_col) self.col = 0;
            self.wrap = false;
            i.* += 1;
            return;
        }
        if (data[i.*] == '\x08') {
            // BS moves one cell to the left without erasing the old cell.
            self.col -|= 1;
            self.wrap = false;
            i.* += 1;
            return;
        }
        if (data[i.*] == '\r') {
            self.col = 0;
            self.wrap = false;
            i.* += 1;
            return;
        }
        // Decode UTF-8 codepoint.
        const n = std.unicode.utf8ByteSequenceLength(data[i.*]) catch {
            i.* += 1;
            return;
        };
        if (i.* + n > data.len) {
            i.* = data.len;
            return;
        }
        const cp = std.unicode.utf8Decode(data[i.* .. i.* + n]) catch {
            i.* += n;
            return;
        };
        self.putCp(cp);
        i.* += n;
    }

    /// LF: move down one row; on the bottom row scroll the screen up, as a
    /// terminal does (ConPTY relies on it to place rows). The row that leaves
    /// the screen goes into `scrollback`.
    fn lineFeed(self: *VScreen) void {
        if (self.row + 1 >= self.h and self.h > 0) {
            self.pushScrollback();
            std.mem.copyForwards(Cell, self.cells[0 .. (self.h - 1) * self.w], self.cells[self.w .. self.h * self.w]);
            @memset(self.cells[(self.h - 1) * self.w ..], .{});
            self.row = self.h - 1;
        } else self.row += 1;
    }

    /// Copy the top screen row into the scrollback. A terminal has no failure
    /// to report here, so an allocation failure drops the row.
    fn pushScrollback(self: *VScreen) void {
        const row = self.alloc.dupe(Cell, self.cells[0..self.w]) catch return;
        self.scrollback.append(self.alloc, row) catch self.alloc.free(row);
    }

    fn putCp(self: *VScreen, cp: u21) void {
        self.last_cp = cp;
        const cw = wc.wcwidth(cp);
        if (cw == 0) {
            // A combining mark or a variation selector: the terminal composes
            // it over the glyph of the cell before the cursor, which keeps the
            // single column its base takes (UX-52). A wide base owns the cells
            // before its continuation cell, so step over that one.
            var end = self.col;
            if (self.prev_width == 2 and end > 0) end -= 1;
            if (end > 0) {
                const cell = &self.cells[self.row * self.w + end - 1];
                if (cell.n_marks < Cell.max_marks) {
                    cell.marks[cell.n_marks] = cp;
                    cell.n_marks += 1;
                }
            }
            return;
        }
        if (cw > self.w) return;
        self.prev_width = cw;
        // DECAWM deferred wrap: a pending wrap, or a wide char that does not
        // fit in the remaining cells, moves to the next row first.
        if (self.wrap or self.col + cw > self.w) {
            self.lineFeed();
            self.col = 0;
            self.wrap = false;
        }
        if (self.row < self.h and self.col + cw <= self.w) {
            self.cells[self.row * self.w + self.col] = .{
                .cp = cp,
                .style = self.style,
            };
            // Fill trailing cells for wide chars with space placeholder
            var k: usize = 1;
            while (k < cw) : (k += 1) {
                self.cells[self.row * self.w + self.col + k] = .{
                    .cp = ' ',
                    .style = self.style,
                };
            }
            self.col += cw;
            if (self.col >= self.w) {
                self.col = self.w - 1;
                self.wrap = true;
            }
        }
    }

    /// Returns index past the consumed sequence, or data.len+1 if incomplete.
    fn parseEsc(self: *VScreen, data: []const u8, start: usize) usize {
        var i = start + 1; // skip ESC
        if (i >= data.len) return data.len + 1; // incomplete
        if (data[i] == ']') {
            // OSC (ConPTY sends a window title): swallow to BEL or ST.
            var j = i + 1;
            while (j < data.len) : (j += 1) {
                if (data[j] == 0x07) return j + 1;
                if (data[j] == 0x1b) {
                    if (j + 1 >= data.len) return data.len + 1;
                    return j + 2;
                }
            }
            return data.len + 1;
        }
        if (data[i] == '(' or data[i] == ')') {
            // Charset designation: ESC ( B
            return if (i + 1 >= data.len) data.len + 1 else i + 2;
        }
        if (data[i] != '[') return i + 1; // other two-byte escapes (ESC 7, ESC 8, ESC M ...)
        i += 1; // skip '['
        if (i >= data.len) return data.len + 1; // incomplete

        // Skip DEC private mode prefix (?  >  =)
        const is_private = i < data.len and (data[i] == '?' or data[i] == '>' or data[i] == '=');
        if (is_private) i += 1;

        // Collect params.
        var params: [16]u16 = @splat(0);
        var pc: usize = 0;
        while (i < data.len) {
            if (data[i] >= '0' and data[i] <= '9') {
                if (pc < params.len) {
                    params[pc] = params[pc] *| 10 +| @as(u16, data[i] - '0');
                }
                i += 1;
            } else if (data[i] == ';') {
                pc += 1;
                i += 1;
            } else {
                break;
            }
        }
        if (i >= data.len) return data.len + 1; // incomplete: no final byte
        pc += 1; // param count

        const final = data[i];
        i += 1;

        // Ignore DEC private mode sequences (e.g. ?25h, ?1049h, ?2026h)
        if (is_private) return i;

        switch (final) {
            'G', '`', 'd', 'E', 'F', 'H', 'f', 'A', 'B', 'C', 'D' => self.wrap = false,
            else => {},
        }
        switch (final) {
            'm' => self.applySgr(params[0..pc]),
            'G', '`' => { // CHA
                const n: usize = if (params[0] > 0) params[0] else 1;
                self.col = @min(self.w -| 1, n - 1);
            },
            'd' => { // VPA
                const n: usize = if (params[0] > 0) params[0] else 1;
                self.row = @min(self.h -| 1, n - 1);
            },
            'E', 'F' => { // CNL, CPL
                const n: usize = if (params[0] > 0) params[0] else 1;
                self.row = if (final == 'E') @min(self.h -| 1, self.row + n) else self.row -| n;
                self.col = 0;
            },
            'b' => { // REP
                const n: usize = if (params[0] > 0) params[0] else 1;
                var k: usize = 0;
                while (k < n) : (k += 1) self.putCp(self.last_cp);
            },
            'X' => { // ECH
                const n: usize = if (params[0] > 0) params[0] else 1;
                if (self.row < self.h) {
                    var c = self.col;
                    while (c < self.w and c < self.col + n) : (c += 1) self.cells[self.row * self.w + c] = .{};
                }
            },
            'P' => { // DCH
                const n: usize = if (params[0] > 0) params[0] else 1;
                if (self.row < self.h and self.col < self.w) {
                    const rw = self.cells[self.row * self.w ..][0..self.w];
                    const k = @min(n, self.w - self.col);
                    std.mem.copyForwards(Cell, rw[self.col .. self.w - k], rw[self.col + k .. self.w]);
                    @memset(rw[self.w - k ..], .{});
                }
            },
            '@' => { // ICH
                const n: usize = if (params[0] > 0) params[0] else 1;
                if (self.row < self.h and self.col < self.w) {
                    const rw = self.cells[self.row * self.w ..][0..self.w];
                    const k = @min(n, self.w - self.col);
                    std.mem.copyBackwards(Cell, rw[self.col + k .. self.w], rw[self.col .. self.w - k]);
                    @memset(rw[self.col .. self.col + k], .{});
                }
            },
            'H', 'f' => { // CUP
                self.row = if (pc >= 1 and params[0] > 0) params[0] - 1 else 0;
                self.col = if (pc >= 2 and params[1] > 0) params[1] - 1 else 0;
            },
            'A' => { // CUU
                const n: usize = if (pc >= 1 and params[0] > 0) params[0] else 1;
                self.row -|= n;
            },
            'B' => { // CUD
                const n: usize = if (pc >= 1 and params[0] > 0) params[0] else 1;
                self.row = @min(self.h -| 1, self.row + n);
            },
            'C' => { // CUF
                const n: usize = if (pc >= 1 and params[0] > 0) params[0] else 1;
                self.col = @min(self.w -| 1, self.col + n);
            },
            'D' => { // CUB
                const n: usize = if (pc >= 1 and params[0] > 0) params[0] else 1;
                self.col -|= n;
            },
            'J' => { // ED
                const mode: u16 = if (pc >= 1) params[0] else 0;
                if (mode == 2) {
                    // Screen only: the scrollback above it stays.
                    @memset(self.cells, .{});
                } else if (mode == 3) {
                    // Scrollback only: the screen stays.
                    self.clearScrollback();
                } else if (self.row < self.h) {
                    const at = @min(self.row * self.w + self.col, self.cells.len - 1);
                    if (mode == 0) @memset(self.cells[at..], .{}) else if (mode == 1) @memset(self.cells[0 .. at + 1], .{});
                }
            },
            'K' => { // EL
                const mode: u16 = if (pc >= 1) params[0] else 0;
                if (mode == 0 or mode == 2) {
                    // Clear from cursor to end of line.
                    if (self.row < self.h) {
                        var c = self.col;
                        while (c < self.w) : (c += 1) {
                            self.cells[self.row * self.w + c] = .{};
                        }
                    }
                }
                if (mode == 1 or mode == 2) {
                    // Clear from start of line to cursor.
                    if (self.row < self.h) {
                        var c: usize = 0;
                        while (c <= self.col and c < self.w) : (c += 1) {
                            self.cells[self.row * self.w + c] = .{};
                        }
                    }
                }
            },
            else => {}, // unhandled CSI sequences (scroll regions, insert/delete, cursor save/restore, etc.)
        }

        return i;
    }

    fn applySgr(self: *VScreen, params: []const u16) void {
        var i: usize = 0;
        while (i < params.len) {
            const p = params[i];
            switch (p) {
                0 => self.style = .{},
                1 => self.style.bold = true,
                2 => self.style.dim = true,
                3 => self.style.italic = true,
                4 => self.style.underline = true,
                7 => self.style.inverse = true,
                22 => {
                    self.style.bold = false;
                    self.style.dim = false;
                },
                23 => self.style.italic = false,
                24 => self.style.underline = false,
                27 => self.style.inverse = false,
                30...37 => self.style.fg = .{ .idx = @intCast(p - 30) },
                38 => {
                    i += 1;
                    self.style.fg = parseExtColor(params, &i);
                    continue; // i already advanced
                },
                39 => self.style.fg = .default,
                40...47 => self.style.bg = .{ .idx = @intCast(p - 40) },
                48 => {
                    i += 1;
                    self.style.bg = parseExtColor(params, &i);
                    continue;
                },
                49 => self.style.bg = .default,
                90...97 => self.style.fg = .{ .idx = @intCast(p - 90 + 8) },
                100...107 => self.style.bg = .{ .idx = @intCast(p - 100 + 8) },
                else => {}, // unhandled SGR codes (strikethrough, overline, fonts, etc.)
            }
            i += 1;
        }
    }

    // ── Assertions ──

    pub fn expectText(self: *const VScreen, r: usize, c: usize, expected: []const u8) !void {
        var col = c;
        var it = (std.unicode.Utf8View.init(expected) catch return error.InvalidUtf8).iterator();
        while (it.nextCodepoint()) |exp_cp| {
            if (col >= self.w) return error.TestExpectedEqual;
            const cell = self.cellAt(r, col);
            if (cell.cp != exp_cp) {
                std.debug.print("expectText({},{}) codepoint mismatch: expected 0x{x} got 0x{x}\n", .{
                    r, col, @as(u21, exp_cp), cell.cp,
                });
                return error.TestExpectedEqual;
            }
            col += wc.wcwidth(exp_cp);
        }
    }

    pub fn expectFg(self: *const VScreen, r: usize, c: usize, expected: Color) !void {
        const cell = self.cellAt(r, c);
        if (!Color.eql(cell.style.fg, expected)) {
            std.debug.print("expectFg({},{}) mismatch\n", .{ r, c });
            return error.TestExpectedEqual;
        }
    }

    pub fn expectBg(self: *const VScreen, r: usize, c: usize, expected: Color) !void {
        const cell = self.cellAt(r, c);
        if (!Color.eql(cell.style.bg, expected)) {
            std.debug.print("expectBg({},{}) mismatch\n", .{ r, c });
            return error.TestExpectedEqual;
        }
    }

    pub fn expectBold(self: *const VScreen, r: usize, c: usize, expected: bool) !void {
        const cell = self.cellAt(r, c);
        if (cell.style.bold != expected) {
            std.debug.print("expectBold({},{}) expected {} got {}\n", .{ r, c, expected, cell.style.bold });
            return error.TestExpectedEqual;
        }
    }

    pub fn expectDim(self: *const VScreen, r: usize, c: usize, expected: bool) !void {
        const cell = self.cellAt(r, c);
        if (cell.style.dim != expected) return error.TestExpectedEqual;
    }

    pub fn expectItalic(self: *const VScreen, r: usize, c: usize, expected: bool) !void {
        const cell = self.cellAt(r, c);
        if (cell.style.italic != expected) return error.TestExpectedEqual;
    }
};

fn parseExtColor(params: []const u16, i: *usize) Color {
    if (i.* >= params.len) return .default;
    const mode = params[i.*];
    i.* += 1;
    switch (mode) {
        5 => { // 256-color
            if (i.* >= params.len) return .default;
            const idx = params[i.*];
            i.* += 1;
            return .{ .idx = @intCast(idx & 0xff) };
        },
        2 => { // truecolor
            if (i.* + 2 >= params.len) {
                i.* = params.len;
                return .default;
            }
            const r: u24 = @intCast(params[i.*] & 0xff);
            const g: u24 = @intCast(params[i.* + 1] & 0xff);
            const b: u24 = @intCast(params[i.* + 2] & 0xff);
            i.* += 3;
            return .{ .rgb = (r << 16) | (g << 8) | b };
        },
        else => return .default,
    }
}

// ── Tests ──

test "vscreen basic text rendering" {
    const OhSnap = @import("ohsnap");
    const oh = OhSnap{};
    var vs = try VScreen.init(std.testing.allocator, 20, 3);
    defer vs.deinit();

    vs.feed("hello");
    try vs.expectText(0, 0, "hello");
    const Snap = struct {
        row: usize,
        col: usize,
    };
    try oh.snap(@src(),
        \\modes.tui.vscreen.test.vscreen basic text rendering.Snap
        \\  .row: usize = 0
        \\  .col: usize = 5
    ).expectEqual(Snap{
        .row = vs.row,
        .col = vs.col,
    });
}

test "vscreen resize keeps overlap and clamps cursor" {
    var vs = try VScreen.init(std.testing.allocator, 10, 4);
    defer vs.deinit();
    vs.feed("\x1b[4;9Hab");
    try vs.resize(6, 2);
    try std.testing.expectEqual(@as(usize, 6), vs.w);
    try std.testing.expectEqual(@as(usize, 1), vs.row);
    try std.testing.expectEqual(@as(usize, 5), vs.col);
    vs.feed("\x1b[1;1Hxy");
    try vs.expectText(0, 0, "xy");
}

test "vscreen autowrap deferred wrap replays conhost full-screen repaint" {
    var s = try VScreen.init(std.testing.allocator, 120, 5);
    defer s.deinit();
    // conhost repaints rows back to back: 119 cells, ESC[K, glyph at col 120,
    // no CR/LF; the terminal's autowrap moves to the next row.
    s.feed("\x1b[2J\x1b[H");
    var row: u8 = 0;
    while (row < 3) : (row += 1) {
        var i: usize = 0;
        while (i < 119) : (i += 1) s.feed(&[_]u8{'a' + row});
        s.feed("\x1b[K\u{2591}");
    }
    try std.testing.expectEqual(@as(usize, 2), s.row);
    try std.testing.expect(s.wrap);
    for (0..3) |r| {
        try std.testing.expectEqual(@as(u21, 'a' + @as(u21, @intCast(r))), s.cellAt(r, 0).cp);
        try std.testing.expectEqual(@as(u21, 'a' + @as(u21, @intCast(r))), s.cellAt(r, 118).cp);
        try std.testing.expectEqual(@as(u21, 0x2591), s.cellAt(r, 119).cp);
    }
    // CUP clears the pending wrap: next char lands on the addressed cell.
    s.feed("\x1b[5;2HX");
    try std.testing.expectEqual(@as(u21, 'X'), s.cellAt(4, 1).cp);
    // A wide char that does not fit at the edge wraps.
    s.feed("\x1b[1;120H");
    s.feed("\u{6F22}");
    try std.testing.expectEqual(@as(u21, 0x6F22), s.cellAt(1, 0).cp);
}

test "vscreen conpty-style cursor and erase sequences" {
    var vs = try VScreen.init(std.testing.allocator, 20, 6);
    defer vs.deinit();
    // OSC title must not print; VPA/CHA place text; ECH blanks; ED0 erases below.
    vs.feed("\x1b]0;pz title\x07\x1b[4dbottom\x1b[3;5Hmid\x1b[1d\x1b[1Gtop\x1b[1G\x1b[2X");
    try vs.expectText(0, 0, "  p");
    try vs.expectText(2, 4, "mid");
    try vs.expectText(3, 0, "bottom");
    vs.feed("\x1b[3;1H\x1b[J");
    try vs.expectText(3, 0, "      ");
    try vs.expectText(0, 0, "  p");
    vs.feed("\x1b[6;1H-\x1b[4b");
    try vs.expectText(5, 0, "-----");
}

test "vscreen cursor positioning" {
    var vs = try VScreen.init(std.testing.allocator, 20, 5);
    defer vs.deinit();

    vs.feed("\x1b[3;5Hxy");
    try vs.expectText(2, 4, "xy");
}

test "vscreen sgr basic colors" {
    var vs = try VScreen.init(std.testing.allocator, 20, 1);
    defer vs.deinit();

    vs.feed("\x1b[31mR\x1b[0mN");
    try vs.expectFg(0, 0, .{ .idx = 1 }); // red
    try vs.expectText(0, 0, "R");
    try vs.expectFg(0, 1, .default);
    try vs.expectText(0, 1, "N");
}

test "vscreen sgr truecolor" {
    var vs = try VScreen.init(std.testing.allocator, 20, 1);
    defer vs.deinit();

    vs.feed("\x1b[38;2;255;128;0mX\x1b[48;2;0;64;128mY");
    try vs.expectFg(0, 0, .{ .rgb = 0xff8000 });
    try vs.expectBg(0, 1, .{ .rgb = 0x004080 });
}

test "vscreen sgr 256-color" {
    var vs = try VScreen.init(std.testing.allocator, 20, 1);
    defer vs.deinit();

    vs.feed("\x1b[38;5;196mA\x1b[48;5;22mB");
    try vs.expectFg(0, 0, .{ .idx = 196 });
    try vs.expectBg(0, 1, .{ .idx = 22 });
}

test "vscreen bold and styles" {
    var vs = try VScreen.init(std.testing.allocator, 20, 1);
    defer vs.deinit();

    vs.feed("\x1b[1;3mBI\x1b[0mN");
    try vs.expectBold(0, 0, true);
    try vs.expectItalic(0, 0, true);
    try vs.expectBold(0, 2, false);
    try vs.expectItalic(0, 2, false);
}

test "vscreen compound sgr params" {
    var vs = try VScreen.init(std.testing.allocator, 20, 1);
    defer vs.deinit();

    // ESC[0;1;31m — reset then bold red
    vs.feed("\x1b[0;1;31mX");
    try vs.expectBold(0, 0, true);
    try vs.expectFg(0, 0, .{ .idx = 1 });
}

test "vscreen erase display and line" {
    var vs = try VScreen.init(std.testing.allocator, 10, 2);
    defer vs.deinit();

    vs.feed("ABCDE\x1b[2;1HFGHIJ");
    try vs.expectText(0, 0, "ABCDE");
    try vs.expectText(1, 0, "FGHIJ");

    vs.feed("\x1b[2J"); // clear all
    try vs.expectText(0, 0, "     ");
}

test "vscreen feedLines processes component output" {
    var vs = try VScreen.init(std.testing.allocator, 20, 3);
    defer vs.deinit();

    const lines = [_][]const u8{
        "line one",
        "\x1b[1mBOLD\x1b[0m normal",
        "third",
    };
    vs.feedLines(&lines);

    try vs.expectText(0, 0, "line one");
    try vs.expectText(1, 0, "BOLD");
    try vs.expectBold(1, 0, true);
    try vs.expectBold(1, 5, false);
    try vs.expectText(2, 0, "third");
}

test "vscreen rowText extracts trimmed row content" {
    var vs = try VScreen.init(std.testing.allocator, 20, 2);
    defer vs.deinit();

    vs.feed("hello world");
    const txt = try vs.rowText(std.testing.allocator, 0);
    defer std.testing.allocator.free(txt);
    try std.testing.expectEqualStrings("hello world", txt);
}

test "vscreen bright fg and bg colors" {
    var vs = try VScreen.init(std.testing.allocator, 10, 1);
    defer vs.deinit();

    vs.feed("\x1b[91mA\x1b[102mB");
    try vs.expectFg(0, 0, .{ .idx = 9 }); // bright red
    try vs.expectBg(0, 1, .{ .idx = 10 }); // bright green bg
}

test "vscreen cursor movement" {
    var vs = try VScreen.init(std.testing.allocator, 20, 5);
    defer vs.deinit();

    vs.feed("\x1b[3;10H*"); // row 3, col 10
    vs.feed("\x1b[2A^"); // up 2 -> row 1
    vs.feed("\x1b[3C>"); // right 3

    try vs.expectText(2, 9, "*");
    try vs.expectText(0, 10, "^");
    try vs.expectText(0, 14, ">");
}

test "vscreen handles newline and carriage return" {
    var vs = try VScreen.init(std.testing.allocator, 10, 3);
    defer vs.deinit();

    vs.feed("abc\ndef\r\nXY");
    try vs.expectText(0, 0, "abc");
    try vs.expectText(1, 0, "def");
    try vs.expectText(2, 0, "XY");
}

test "vscreen without newline mode: LF moves down and keeps the column, as ConPTY expects" {
    var vs = try VScreen.init(std.testing.allocator, 20, 8);
    defer vs.deinit();
    vs.lf_resets_col = false;

    // ConPTY repainting a blank row and the indented row under it (seen in
    // the stream capture's last frame): cursor to row 5 column 2, erase, then
    // a bare LF and the next row's text, which stays in column 1.
    vs.feed("\x1b[5;2H\x1b[6X\x1b[2m\nzig\x1b[22m");
    try vs.expectText(5, 1, "zig");
    try std.testing.expectEqual(@as(u21, ' '), vs.cellAt(5, 0).cp);
}

test "vscreen split ANSI escape across feeds" {
    var vs = try VScreen.init(std.testing.allocator, 20, 1);
    defer vs.deinit();

    // Feed partial CSI: ESC [ 3
    vs.feed("\x1b[3");
    // Complete: 1 m H e l l o
    vs.feed("1mHello");
    try vs.expectText(0, 0, "Hello");
    try vs.expectFg(0, 0, .{ .idx = 1 }); // red (SGR 31)
}

test "vscreen split UTF-8 across feeds" {
    var vs = try VScreen.init(std.testing.allocator, 20, 1);
    defer vs.deinit();

    // U+2603 SNOWMAN = E2 98 83 (3-byte UTF-8)
    vs.feed("\xe2"); // first byte only
    vs.feed("\x98\x83"); // remaining two
    const cp = vs.cellAt(0, 0).cp;
    try std.testing.expectEqual(@as(u21, 0x2603), cp);
}

test "IR1 vscreen: LF at the bottom row feeds scrollback, ED 3 clears only scrollback, CUD does not scroll" {
    const alloc = std.testing.allocator;
    var vs = try VScreen.init(alloc, 8, 4);
    defer vs.deinit();

    var i: usize = 0;
    while (i < 12) : (i += 1) {
        var buf: [16]u8 = undefined;
        vs.feed(try std.fmt.bufPrint(&buf, "row {d}\r\n", .{i}));
    }
    // Twelve lines through a four-row screen: the oldest nine scrolled off.
    try std.testing.expectEqual(@as(usize, 9), vs.scrollback.items.len);
    const doc = try vs.docText(alloc);
    defer alloc.free(doc);
    try std.testing.expectEqual(@as(usize, 12), std.mem.count(u8, doc, "\n") + 1);
    try std.testing.expect(std.mem.startsWith(u8, doc, "row 0\nrow 1\n"));

    // CUD stops at the last row instead of scrolling.
    vs.feed("\x1b[9B");
    try std.testing.expectEqual(@as(usize, 3), vs.row);
    try std.testing.expectEqual(@as(usize, 9), vs.scrollback.items.len);

    // ED 2 clears the screen only, the scrollback above it stays.
    vs.feed("\x1b[2J");
    try std.testing.expectEqual(@as(usize, 9), vs.scrollback.items.len);
    const after_2j = try vs.docText(alloc);
    defer alloc.free(after_2j);
    try std.testing.expectEqual(@as(usize, 9), std.mem.count(u8, after_2j, "\n") + 1);

    // ED 3 clears the scrollback only.
    vs.feed("\x1b[3J");
    try std.testing.expectEqual(@as(usize, 0), vs.scrollback.items.len);
    const after_3j = try vs.docText(alloc);
    defer alloc.free(after_3j);
    try std.testing.expectEqualStrings("", after_3j);
}

test "vscreen PZZ ConPTY backspace redraw overwrites a placeholder without moving across rows" {
    var vs = try VScreen.init(std.testing.allocator, 40, 3);
    defer vs.deinit();
    // ConPTY repaints the recalled command with a space and a cursor retreat.
    vs.feed("/rename alpha latest\x1b[1;15Holder \x08\x1b[?25h");
    vs.feed("\x1b[?2026h\x1b[?2026l!");
    try vs.expectText(0, 0, "/rename alpha older!");
    vs.feed("\x1b[2;1H\x08X");
    try vs.expectText(1, 0, "X");
    vs.feed("\x1b[2;40Hz\x08!");
    try vs.expectText(1, 38, "!z");
}
