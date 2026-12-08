//! Horizontal text-item positions for PDFjs's descriptor-absent compatibility
//! font branch. Source: unpdf@1.6.2 PDFjs ada343803945d977b9a1be8e72184b0422f8e5d1,
//! evaluator.js2574-2665,2735-2958,2970-3110,3117-3190.
//! A zero-advance glyph never replaces prevTransform; flush/beginText/endText
//! do not clear that last visible position. The caller still joins item strings
//! with spaces, exactly as pdf-extract.ts does before whitespace collapse.
const std = @import("std");
const credential = @import("web_access_credential.zig");
const Allocator = std.mem.Allocator;
pub const Matrix = [6]f64;
const identity: Matrix = .{ 1, 0, 0, 1, 0, 0 };
fn mul(a: Matrix, b: Matrix) Matrix {
    return .{ a[0] * b[0] + a[2] * b[1], a[1] * b[0] + a[3] * b[1], a[0] * b[2] + a[2] * b[3], a[1] * b[2] + a[3] * b[3], a[0] * b[4] + a[2] * b[5] + a[4], a[1] * b[4] + a[3] * b[5] + a[5] };
}
fn translate(m: *Matrix, x: f64, y: f64) void {
    m[4] += x * m[0] + y * m[2];
    m[5] += x * m[1] + y * m[3];
}
pub const State = struct {
    matrix: Matrix = identity,
    line: Matrix = identity,
    ctm: Matrix = identity,
    size: f64 = 0,
    leading: f64 = 0,
    hscale: f64 = 1,
    char_spacing: f64 = 0,
    word_spacing: f64 = 0,
    rise: f64 = 0,
    pub fn begin(self: *State) void {
        self.matrix = identity;
        self.line = identity;
    }
    pub fn move(self: *State, x: f64, y: f64) void {
        translate(&self.line, x, y);
        self.matrix = self.line;
    }
    pub fn next(self: *State) void {
        self.move(0, -self.leading);
    }
    pub fn setMatrix(self: *State, matrix: Matrix) void {
        self.matrix = matrix;
        self.line = matrix;
    }
    pub fn concat(self: *State, matrix: Matrix) void {
        self.ctm = mul(self.ctm, matrix);
    }
    pub fn adjust(self: *State, width: f64) void {
        translate(&self.matrix, -width * 0.001 * self.size * self.hscale, 0);
    }
    fn transform(self: State) Matrix {
        return mul(self.ctm, mul(self.matrix, .{ self.size * self.hscale, 0, 0, self.size, 0, self.rise }));
    }
};
pub const Items = struct {
    prev: ?Matrix = null,
    prev_rise: f64 = 0,
    initialized: bool = false,
    width: f64 = 0,
    height: f64 = 0,
    advance_scale: f64 = 1,
    pending_space: bool = false,

    pub fn flush(self: *Items, a: Allocator, out: *std.ArrayList(u8)) Allocator.Error!void {
        if (self.initialized) try out.append(a, ' ');
        self.initialized = false;
        self.pending_space = false;
    }
    fn ensure(self: *Items, state: State, transform: Matrix) void {
        if (self.initialized) return;
        self.initialized = true;
        self.width = 0;
        self.height = @sqrt(transform[2] * transform[2] + transform[3] * transform[3]);
        self.advance_scale = @sqrt(state.line[0] * state.line[0] + state.line[1] * state.line[1]) * @sqrt(state.ctm[0] * state.ctm[0] + state.ctm[1] * state.ctm[1]);
    }
    fn rotatePosition(transform: Matrix) [2]f64 {
        const scale = @sqrt(transform[0] * transform[0] + transform[1] * transform[1]);
        if (scale == 0) return .{ transform[4], transform[5] };
        return .{ (transform[0] * transform[4] + transform[1] * transform[5]) / scale, (transform[2] * transform[4] + transform[3] * transform[5]) / scale };
    }
    fn compare(self: *Items, a: Allocator, out: *std.ArrayList(u8), state: State, trm: Matrix) Allocator.Error!void {
        const previous = self.prev orelse return;
        if (previous[4] == trm[4] and previous[5] == trm[5]) return;
        const current_pos = rotatePosition(trm);
        const previous_pos = rotatePosition(previous);
        const dx = (current_pos[0] - previous_pos[0]) / self.advance_scale;
        const dy = current_pos[1] - previous_pos[1];
        const orientation: f64 = std.math.sign(self.width);
        if (dx < orientation * state.size * -0.2) {
            try self.flush(a, out);
            return;
        }
        const rise_delta = state.rise - self.prev_rise;
        const corrected_dy = if (rise_delta == 0) dy else dy - trm[3] / state.size * rise_delta;
        if (@abs(corrected_dy) > self.height) {
            try self.flush(a, out);
            return;
        }
        if (dx <= orientation * state.size * 0.03) self.pending_space = false;
        if (dx <= orientation * state.size * 0.102) {
            if (self.pending_space) {
                try self.flush(a, out);
            } else self.width += dx;
        } else {
            if (orientation * state.size * 0.102 <= dx and dx <= orientation * state.size * 0.6) {
                if (self.initialized) try out.append(a, ' ');
                self.pending_space = false;
                self.width += dx;
            } else {
                try self.flush(a, out);
                try out.append(a, ' ');
            }
        }
        if (@abs(dy) > self.height * 0.25) try self.flush(a, out);
    }
    pub fn glyph(self: *Items, a: Allocator, out: *std.ArrayList(u8), state: *State, text: []const u8, width: f64, byte: u8) Allocator.Error!void {
        const scaled = width * 0.001 * state.size * state.hscale;
        const spacing = (state.char_spacing + (if (byte == 0x20) state.word_spacing else @as(f64, 0))) * state.hscale;
        const view = std.unicode.Wtf8View.init(text) catch unreachable;
        var iterator = view.iterator();
        const cp = iterator.nextCodepoint();
        if (cp != null and iterator.nextCodepoint() == null and credential.jsWhitespace(cp.?)) {
            translate(&state.matrix, scaled + spacing, 0);
            self.pending_space = true;
            return;
        }
        const trm = state.transform();
        try self.compare(a, out, state.*, trm);
        self.ensure(state.*, trm);
        translate(&state.matrix, scaled, 0);
        self.width += scaled;
        if (scaled != 0) {
            self.prev = state.transform();
            self.prev_rise = state.rise;
        }
        if (self.pending_space) try out.append(a, ' ');
        self.pending_space = false;
        try out.appendSlice(a, text);
        translate(&state.matrix, spacing, 0);
    }
};
