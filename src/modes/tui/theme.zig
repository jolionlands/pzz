//! Color theme definitions for light and dark terminals.
const std = @import("std");
const builtin = @import("builtin");
const envz = @import("../../env.zig");
const iog = @import("iog");
const Color = @import("frame.zig").Color;
const frame = @import("frame.zig");

/// The errors the theme file loader raises.
///
/// `UnknownTheme` is a theme name that names no theme this build knows. It is
/// an error and never a silent fall back to the dark theme.
pub const Error = error{InvalidThemeFile, UnknownTheme};

/// The reason a theme file was refused.
///
/// The loader has no way to return a sentence with its error, so the reason
/// is written here: the message names the colour tokens that are missing,
/// the token that is unknown, or the value that could not be read. The
/// buffer belongs to the caller, so the reason never allocates.
pub const Problem = struct {
    buffer: [2048]u8 = undefined,
    len: usize = 0,

    /// The reason, as text.
    pub fn message(self: *const Problem) []const u8 {
        return self.buffer[0..self.len];
    }

    fn set(self: *Problem, comptime fmt: []const u8, args: anytype) void {
        const written = std.fmt.bufPrint(&self.buffer, fmt, args) catch {
            // The reason does not fit: keep the part that does.
            self.len = self.buffer.len;
            return;
        };
        self.len = written.len;
    }
};

/// The colour tokens a theme file has to define.
///
/// The list is the required set of pi's own schema: pi refuses a theme file
/// that leaves one of them out, so pz refuses it too. A theme file that is
/// missing one of them is never patched with the dark theme's colour.
const required_tokens = [_][]const u8{
    // Core UI
    "accent",
    "border",
    "borderAccent",
    "borderMuted",
    "success",
    "error",
    "warning",
    "muted",
    "dim",
    "text",
    "thinkingText",
    // Backgrounds and content text
    "selectedBg",
    "userMessageBg",
    "userMessageText",
    "customMessageBg",
    "customMessageText",
    "customMessageLabel",
    "toolPendingBg",
    "toolSuccessBg",
    "toolErrorBg",
    "toolTitle",
    "toolOutput",
    // Markdown
    "mdHeading",
    "mdLink",
    "mdLinkUrl",
    "mdCode",
    "mdCodeBlock",
    "mdCodeBlockBorder",
    "mdQuote",
    "mdQuoteBorder",
    "mdHr",
    "mdListBullet",
    // Tool diffs
    "toolDiffAdded",
    "toolDiffRemoved",
    "toolDiffContext",
    // Syntax
    "syntaxComment",
    "syntaxKeyword",
    "syntaxFunction",
    "syntaxVariable",
    "syntaxString",
    "syntaxNumber",
    "syntaxType",
    "syntaxOperator",
    "syntaxPunctuation",
    // Thinking levels
    "thinkingOff",
    "thinkingMinimal",
    "thinkingLow",
    "thinkingMedium",
    "thinkingHigh",
    "thinkingXhigh",
    // Bash
    "bashMode",
};

/// The colour tokens pi fills from a fallback when a theme file leaves them
/// out.
///
/// The fallbacks are the ones of pi's own palette loader: the scrollbar
/// track follows the muted colour, the scrollbar thumb the text colour,
/// `thinkingMax` the `thinkingXhigh` colour, and the two search highlight
/// tokens the selected background and the text colour.
const optional_tokens = [_][]const u8{
    "scrollbarTrack",
    "scrollbarThumb",
    "searchMatchBg",
    "searchMatchText",
    "thinkingMax",
};

/// True when the name is a colour token pi knows.
fn isKnownToken(name: []const u8) bool {
    for (required_tokens) |token| {
        if (std.mem.eql(u8, token, name)) return true;
    }
    for (optional_tokens) |token| {
        if (std.mem.eql(u8, token, name)) return true;
    }
    return false;
}

/// A light and a dark theme, as one `--use-theme` value: `light/dark`.
///
/// The name before the slash is used on a light terminal, the name after it on
/// a dark one, so the theme follows the appearance of the terminal.
pub const Pair = struct {
    light: []const u8,
    dark: []const u8,
};

/// A colour token of pi's theme schema (`theme-tokens.js`) that pz draws with.
///
/// The names are pz's field names; `tokenInfo` gives pi's spelling of the same
/// token. The list is what the Pi-profile palette pins (UX-37).
pub const Token = enum {
    // UI
    accent,
    border,
    border_accent,
    border_muted,
    success,
    err,
    warning,
    muted,
    dim,
    text,
    thinking_text,
    scrollbar_track,
    scrollbar_thumb,
    // Backgrounds and content text
    selected_bg,
    search_match_bg,
    search_match_text,
    user_message_bg,
    user_message_text,
    custom_message_bg,
    custom_message_text,
    custom_message_label,
    tool_pending_bg,
    tool_success_bg,
    tool_error_bg,
    // Tools
    tool_title,
    tool_output,
    tool_diff_added,
    tool_diff_removed,
    tool_diff_context,
    // Markdown
    md_heading,
    md_link,
    md_link_url,
    md_code,
    md_code_block,
    md_code_block_border,
    md_quote,
    md_quote_border,
    md_hr,
    md_list_bullet,
    // Syntax
    syntax_comment,
    syntax_keyword,
    syntax_function,
    syntax_variable,
    syntax_string,
    syntax_number,
    syntax_type,
    syntax_operator,
    syntax_punctuation,
    // Thinking levels
    thinking_off,
    thinking_minimal,
    thinking_low,
    thinking_medium,
    thinking_high,
    thinking_xhigh,
    thinking_max,
    // Bash
    bash_mode,
};

/// The token's spelling in pi's theme schema, and what kind of surface it is.
///
/// `background` marks the tokens pi fills a panel with; `neutral` and
/// `foreground` are the classification of pi's `system` theme
/// (system-theme.js `TOKEN_FAMILIES` and `FOREGROUND_TOKENS`) that decides
/// which tokens are drawn faint when the theme has no colours of its own.
pub const TokenInfo = struct {
    pi_name: []const u8,
    background: bool = false,
    neutral: bool = false,
    foreground: bool = false,
};

pub fn tokenInfo(tok: Token) TokenInfo {
    return switch (tok) {
        .accent => .{ .pi_name = "accent" },
        .border => .{ .pi_name = "border" },
        .border_accent => .{ .pi_name = "borderAccent" },
        .border_muted => .{ .pi_name = "borderMuted", .neutral = true },
        .success => .{ .pi_name = "success" },
        .err => .{ .pi_name = "error" },
        .warning => .{ .pi_name = "warning" },
        .muted => .{ .pi_name = "muted", .neutral = true },
        .dim => .{ .pi_name = "dim", .neutral = true },
        .text => .{ .pi_name = "text", .neutral = true, .foreground = true },
        .thinking_text => .{ .pi_name = "thinkingText", .neutral = true },
        .scrollbar_track => .{ .pi_name = "scrollbarTrack", .neutral = true },
        .scrollbar_thumb => .{ .pi_name = "scrollbarThumb", .neutral = true },
        .selected_bg => .{ .pi_name = "selectedBg", .background = true },
        .search_match_bg => .{ .pi_name = "searchMatchBg", .background = true },
        .search_match_text => .{ .pi_name = "searchMatchText", .neutral = true },
        .user_message_bg => .{ .pi_name = "userMessageBg", .background = true },
        .user_message_text => .{ .pi_name = "userMessageText", .neutral = true, .foreground = true },
        .custom_message_bg => .{ .pi_name = "customMessageBg", .background = true },
        .custom_message_text => .{ .pi_name = "customMessageText", .neutral = true },
        .custom_message_label => .{ .pi_name = "customMessageLabel" },
        .tool_pending_bg => .{ .pi_name = "toolPendingBg", .background = true },
        .tool_success_bg => .{ .pi_name = "toolSuccessBg", .background = true },
        .tool_error_bg => .{ .pi_name = "toolErrorBg", .background = true },
        .tool_title => .{ .pi_name = "toolTitle", .neutral = true, .foreground = true },
        .tool_output => .{ .pi_name = "toolOutput", .neutral = true },
        .tool_diff_added => .{ .pi_name = "toolDiffAdded" },
        .tool_diff_removed => .{ .pi_name = "toolDiffRemoved" },
        .tool_diff_context => .{ .pi_name = "toolDiffContext", .neutral = true },
        .md_heading => .{ .pi_name = "mdHeading" },
        .md_link => .{ .pi_name = "mdLink" },
        .md_link_url => .{ .pi_name = "mdLinkUrl", .neutral = true },
        .md_code => .{ .pi_name = "mdCode" },
        .md_code_block => .{ .pi_name = "mdCodeBlock" },
        .md_code_block_border => .{ .pi_name = "mdCodeBlockBorder", .neutral = true },
        .md_quote => .{ .pi_name = "mdQuote", .neutral = true },
        .md_quote_border => .{ .pi_name = "mdQuoteBorder", .neutral = true },
        .md_hr => .{ .pi_name = "mdHr", .neutral = true },
        .md_list_bullet => .{ .pi_name = "mdListBullet" },
        .syntax_comment => .{ .pi_name = "syntaxComment", .neutral = true },
        .syntax_keyword => .{ .pi_name = "syntaxKeyword" },
        .syntax_function => .{ .pi_name = "syntaxFunction" },
        .syntax_variable => .{ .pi_name = "syntaxVariable" },
        .syntax_string => .{ .pi_name = "syntaxString" },
        .syntax_number => .{ .pi_name = "syntaxNumber" },
        .syntax_type => .{ .pi_name = "syntaxType" },
        .syntax_operator => .{ .pi_name = "syntaxOperator", .neutral = true },
        .syntax_punctuation => .{ .pi_name = "syntaxPunctuation", .neutral = true },
        .thinking_off => .{ .pi_name = "thinkingOff", .neutral = true },
        .thinking_minimal => .{ .pi_name = "thinkingMinimal" },
        .thinking_low => .{ .pi_name = "thinkingLow" },
        .thinking_medium => .{ .pi_name = "thinkingMedium" },
        .thinking_high => .{ .pi_name = "thinkingHigh" },
        .thinking_xhigh => .{ .pi_name = "thinkingXhigh" },
        .thinking_max => .{ .pi_name = "thinkingMax" },
        .bash_mode => .{ .pi_name = "bashMode" },
    };
}

/// The parts of a style a token is drawn in besides its colour.
pub const StyleOpts = struct {
    /// The token behind the text, when it has one.
    bg: ?Token = null,
};

pub const Theme = struct {
    // UI
    accent: Color,
    border_c: Color,
    border_accent: Color,
    border_muted: Color,
    success: Color,
    err: Color,
    warn: Color,
    muted: Color,
    dim: Color,
    text: Color,
    thinking_fg: Color,
    /// pi's `scrollbarTrack`: the colour of the scrollbar track.
    scrollbar_track: Color,
    /// pi's `scrollbarThumb`: the colour of the scrollbar thumb.
    scrollbar_thumb: Color,
    // Backgrounds
    sel_bg: Color,
    /// pi's `searchMatchBg`: the background of a search hit.
    search_match_bg: Color,
    /// pi's `searchMatchText`: the text colour of a search hit.
    search_match_text: Color,
    user_msg_bg: Color,
    /// pi's `userMessageText`: the text colour on the user message ground.
    user_msg_text: Color,
    custom_msg_bg: Color,
    /// pi's `customMessageText`: the text colour on the custom message ground.
    custom_msg_text: Color,
    tool_pending_bg: Color,
    tool_success_bg: Color,
    tool_error_bg: Color,
    // Tools
    tool_title: Color,
    tool_output: Color,
    tool_diff_add: Color,
    tool_diff_rm: Color,
    tool_diff_ctx: Color,
    // Markdown
    md_heading: Color,
    md_link: Color,
    md_link_url: Color,
    md_code: Color,
    md_code_block: Color,
    md_code_border: Color,
    md_quote: Color,
    /// pi's `mdQuoteBorder`: the border of a quote block.
    md_quote_border: Color,
    md_hr: Color,
    md_list_bullet: Color,
    // Thinking levels
    thinking_off: Color,
    thinking_min: Color,
    thinking_low: Color,
    thinking_med: Color,
    thinking_high: Color,
    thinking_xhigh: Color,
    /// pi's `thinkingMax`, the seventh thinking level.
    thinking_max: Color,
    // Messages
    custom_msg_label: Color,
    // Syntax
    syn_keyword: Color,
    syn_string: Color,
    syn_comment: Color,
    syn_number: Color,
    syn_func: Color,
    syn_variable: Color,
    syn_type: Color,
    syn_operator: Color,
    syn_punct: Color,
    // Bash
    bash_mode: Color,
    /// pi's generated `system` theme, for a terminal that reported no colours,
    /// has no colour for its neutral tokens: it draws the terminal's own
    /// foreground, faint (SGR 2) for every neutral token below body text
    /// (system-theme.js `indexedColors`, `Theme.fg`). The Pi-profile palette
    /// sets this; a palette with colours of its own leaves it false.
    faint_neutrals: bool = false,
    /// The colour of a token.
    ///
    /// The palettes below set the fields; this maps pi's token names onto them
    /// so a renderer can draw the token pi names without repeating the mapping,
    /// and so the Pi-profile palette can give a token the terminal's own colour
    /// without a colour of its own.
    pub fn color(self: *const Theme, tok: Token) Color {
        return switch (tok) {
            .accent => self.accent,
            .border => self.border_c,
            .border_accent => self.border_accent,
            .border_muted => self.border_muted,
            .success => self.success,
            .err => self.err,
            .warning => self.warn,
            .muted => self.muted,
            .dim => self.dim,
            .text => self.text,
            .thinking_text => self.thinking_fg,
            .scrollbar_track => self.scrollbar_track,
            .scrollbar_thumb => self.scrollbar_thumb,
            .selected_bg => self.sel_bg,
            .search_match_bg => self.search_match_bg,
            .search_match_text => self.search_match_text,
            .user_message_bg => self.user_msg_bg,
            .user_message_text => self.user_msg_text,
            .custom_message_bg => self.custom_msg_bg,
            .custom_message_text => self.custom_msg_text,
            .custom_message_label => self.custom_msg_label,
            .tool_pending_bg => self.tool_pending_bg,
            .tool_success_bg => self.tool_success_bg,
            .tool_error_bg => self.tool_error_bg,
            .tool_title => self.tool_title,
            .tool_output => self.tool_output,
            .tool_diff_added => self.tool_diff_add,
            .tool_diff_removed => self.tool_diff_rm,
            .tool_diff_context => self.tool_diff_ctx,
            .md_heading => self.md_heading,
            .md_link => self.md_link,
            .md_link_url => self.md_link_url,
            .md_code => self.md_code,
            .md_code_block => self.md_code_block,
            .md_code_block_border => self.md_code_border,
            .md_quote => self.md_quote,
            .md_quote_border => self.md_quote_border,
            .md_hr => self.md_hr,
            .md_list_bullet => self.md_list_bullet,
            .syntax_comment => self.syn_comment,
            .syntax_keyword => self.syn_keyword,
            .syntax_function => self.syn_func,
            .syntax_variable => self.syn_variable,
            .syntax_string => self.syn_string,
            .syntax_number => self.syn_number,
            .syntax_type => self.syn_type,
            .syntax_operator => self.syn_operator,
            .syntax_punctuation => self.syn_punct,
            .thinking_off => self.thinking_off,
            .thinking_minimal => self.thinking_min,
            .thinking_low => self.thinking_low,
            .thinking_medium => self.thinking_med,
            .thinking_high => self.thinking_high,
            .thinking_xhigh => self.thinking_xhigh,
            .thinking_max => self.thinking_max,
            .bash_mode => self.bash_mode,
        };
    }

    /// Whether pi draws the token faint (SGR 2) on top of its colour.
    pub fn isFaint(self: *const Theme, tok: Token) bool {
        if (!self.faint_neutrals) return false;
        const info = tokenInfo(tok);
        return info.neutral and !info.foreground;
    }

    /// The style a token is drawn in: its colour, SGR 2 for a faint token, and
    /// the token behind the text when it has one.
    pub fn style(self: *const Theme, tok: Token, opts: StyleOpts) frame.Style {
        var st = frame.Style{ .fg = self.color(tok), .dim = self.isFaint(tok) };
        if (opts.bg) |bg| st.bg = self.color(bg);
        return st;
    }

    /// Draw `tok` on an existing style: its colour, and SGR 2 when pi draws the
    /// token faint, leaving the rest of the style (bold, italic, a background)
    /// as it was.
    pub fn applyFg(self: *const Theme, st: frame.Style, tok: Token) frame.Style {
        var out = st;
        out.fg = self.color(tok);
        out.dim = out.dim or self.isFaint(tok);
        return out;
    }
};

pub const dark = Theme{
    // UI
    .accent = .{ .rgb = 0x8abeb7 },
    .border_c = .{ .rgb = 0x5f87ff },
    .border_accent = .{ .rgb = 0x00d7ff },
    .border_muted = .{ .rgb = 0x505050 },
    .success = .{ .rgb = 0xb5bd68 },
    .err = .{ .rgb = 0xcc6666 },
    .warn = .{ .rgb = 0xffff00 },
    .muted = .{ .rgb = 0x808080 },
    .dim = .{ .rgb = 0x666666 },
    .text = .{ .default = {} },
    .thinking_fg = .{ .rgb = 0x808080 },
    .scrollbar_track = .{ .rgb = 0x505050 },
    .scrollbar_thumb = .{ .default = {} },
    // Backgrounds
    .sel_bg = .{ .rgb = 0x3a3a4a },
    .search_match_bg = .{ .rgb = 0x3a3a4a },
    .search_match_text = .{ .default = {} },
    .user_msg_bg = .{ .rgb = 0x343541 },
    .user_msg_text = .{ .default = {} },
    .custom_msg_bg = .{ .rgb = 0x2d2838 },
    .custom_msg_text = .{ .default = {} },
    .tool_pending_bg = .{ .rgb = 0x282832 },
    .tool_success_bg = .{ .rgb = 0x283228 },
    .tool_error_bg = .{ .rgb = 0x3c2828 },
    // Tools
    .tool_title = .{ .default = {} },
    .tool_output = .{ .default = {} },
    .tool_diff_add = .{ .rgb = 0xb5bd68 },
    .tool_diff_rm = .{ .rgb = 0xcc6666 },
    .tool_diff_ctx = .{ .rgb = 0x808080 },
    // Markdown
    .md_heading = .{ .rgb = 0xf0c674 },
    .md_link = .{ .rgb = 0x81a2be },
    .md_link_url = .{ .rgb = 0x666666 },
    .md_code = .{ .rgb = 0x8abeb7 },
    .md_code_block = .{ .rgb = 0xb5bd68 },
    .md_code_border = .{ .rgb = 0x808080 },
    .md_quote = .{ .rgb = 0x808080 },
    .md_quote_border = .{ .rgb = 0x808080 },
    .md_hr = .{ .rgb = 0x808080 },
    .md_list_bullet = .{ .rgb = 0x8abeb7 },
    // Thinking levels
    .thinking_off = .{ .rgb = 0x505050 },
    .thinking_min = .{ .rgb = 0x6e6e6e },
    .thinking_low = .{ .rgb = 0x5f87af },
    .thinking_med = .{ .rgb = 0x81a2be },
    .thinking_high = .{ .rgb = 0xb294bb },
    .thinking_xhigh = .{ .rgb = 0xd183e8 },
    .thinking_max = .{ .rgb = 0xff5fff },
    // Messages
    .custom_msg_label = .{ .rgb = 0x9575cd },
    // Syntax (match pi dark.json exactly)
    .syn_keyword = .{ .rgb = 0x569CD6 },
    .syn_string = .{ .rgb = 0xCE9178 },
    .syn_comment = .{ .rgb = 0x6A9955 },
    .syn_number = .{ .rgb = 0xB5CEA8 },
    .syn_func = .{ .rgb = 0xDCDCAA },
    .syn_variable = .{ .rgb = 0x9CDCFE },
    .syn_type = .{ .rgb = 0x4EC9B0 },
    .syn_operator = .{ .rgb = 0xD4D4D4 },
    .syn_punct = .{ .rgb = 0xD4D4D4 },
    // Bash
    .bash_mode = .{ .rgb = 0xb5bd68 },
};

pub const light = Theme{
    // UI
    .accent = .{ .rgb = 0x2aa198 },
    .border_c = .{ .rgb = 0x268bd2 },
    .border_accent = .{ .rgb = 0x0087d7 },
    .border_muted = .{ .rgb = 0xb0b0b0 },
    .success = .{ .rgb = 0x859900 },
    .err = .{ .rgb = 0xdc322f },
    .warn = .{ .rgb = 0xb58900 },
    .muted = .{ .rgb = 0x93a1a1 },
    .dim = .{ .rgb = 0xb0b0b0 },
    .text = .{ .default = {} },
    .thinking_fg = .{ .rgb = 0x93a1a1 },
    .scrollbar_track = .{ .rgb = 0xb0b0b0 },
    .scrollbar_thumb = .{ .default = {} },
    // Backgrounds
    .sel_bg = .{ .rgb = 0xe8e8e8 },
    .search_match_bg = .{ .rgb = 0xe8e8e8 },
    .search_match_text = .{ .default = {} },
    .user_msg_bg = .{ .rgb = 0xeee8d5 },
    .user_msg_text = .{ .default = {} },
    .custom_msg_bg = .{ .rgb = 0xf0e8f0 },
    .custom_msg_text = .{ .default = {} },
    .tool_pending_bg = .{ .rgb = 0xe8e8f0 },
    .tool_success_bg = .{ .rgb = 0xe8f0e8 },
    .tool_error_bg = .{ .rgb = 0xf0e8e8 },
    // Tools
    .tool_title = .{ .default = {} },
    .tool_output = .{ .default = {} },
    .tool_diff_add = .{ .rgb = 0x859900 },
    .tool_diff_rm = .{ .rgb = 0xdc322f },
    .tool_diff_ctx = .{ .rgb = 0x93a1a1 },
    // Markdown
    .md_heading = .{ .rgb = 0xb58900 },
    .md_link = .{ .rgb = 0x268bd2 },
    .md_link_url = .{ .rgb = 0x93a1a1 },
    .md_code = .{ .rgb = 0x2aa198 },
    .md_code_block = .{ .rgb = 0x586e75 },
    .md_code_border = .{ .rgb = 0x93a1a1 },
    .md_quote = .{ .rgb = 0x93a1a1 },
    .md_quote_border = .{ .rgb = 0x93a1a1 },
    .md_hr = .{ .rgb = 0x93a1a1 },
    .md_list_bullet = .{ .rgb = 0x2aa198 },
    // Thinking levels
    .thinking_off = .{ .rgb = 0xb0b0b0 },
    .thinking_min = .{ .rgb = 0x93a1a1 },
    .thinking_low = .{ .rgb = 0x268bd2 },
    .thinking_med = .{ .rgb = 0x6c71c4 },
    .thinking_high = .{ .rgb = 0xd33682 },
    .thinking_xhigh = .{ .rgb = 0xd33682 },
    .thinking_max = .{ .rgb = 0xd33682 },
    // Messages
    .custom_msg_label = .{ .rgb = 0x7e57c2 },
    // Syntax (light palette)
    .syn_keyword = .{ .rgb = 0x0000FF },
    .syn_string = .{ .rgb = 0xA31515 },
    .syn_comment = .{ .rgb = 0x008000 },
    .syn_number = .{ .rgb = 0x098658 },
    .syn_func = .{ .rgb = 0x795E26 },
    .syn_variable = .{ .rgb = 0x001080 },
    .syn_type = .{ .rgb = 0x267f99 },
    .syn_operator = .{ .rgb = 0x000000 },
    .syn_punct = .{ .rgb = 0x000000 },
    // Bash
    .bash_mode = .{ .rgb = 0x859900 },
};

/// pi 1.4.0's default theme for a terminal that reported no colours.
///
/// pi's default theme is `system` (`docs/themes.md`, `theme.js`): it builds its
/// colours from the terminal's palette. `system-theme.js` `indexedColors` is
/// the tier the audit saw — the terminal reported nothing, so pi renders ANSI
/// palette indices 0-15 and the terminal's default colours itself:
///
/// - every non-neutral token takes its family's ANSI slot (accent and the
///   other violet tokens 5, border and the other blue tokens 4, success 2,
///   error 1, warning 3, syntaxVariable 6, ...), with the `TOKEN_SLOTS`
///   overrides (syntaxString 2, syntaxNumber 5);
/// - every neutral token is the terminal's default foreground, and every
///   neutral token below body text is faint (SGR 2);
/// - the panels (the backgrounds) have no colour at all, so the terminal's
///   default background shows through.
///
/// `pi-tui`'s `colorAnsi` renders an index as ESC[38;5;Nm whatever the colour
/// depth, and `Theme.fg` appends ESC[2m for a faint token. The built-in dark
/// and light theme files pi ships are not part of the 1.4.0 reference tree, so
/// the tier above is the one that can be pinned token for token; the test
/// "UX37" in src/modes/tui/test.zig does exactly that.
pub const pi = Theme{
    // UI
    .accent = .{ .idx = 5 }, // violet
    .border_c = .{ .idx = 4 }, // blue
    .border_accent = .{ .idx = 5 },
    .border_muted = .{ .default = {} },
    .success = .{ .idx = 2 }, // green
    .err = .{ .idx = 1 }, // red
    .warn = .{ .idx = 3 }, // yellow
    .muted = .{ .default = {} },
    .dim = .{ .default = {} },
    .text = .{ .default = {} },
    .thinking_fg = .{ .default = {} },
    .scrollbar_track = .{ .default = {} },
    .scrollbar_thumb = .{ .default = {} },
    // Backgrounds
    .sel_bg = .{ .default = {} },
    .search_match_bg = .{ .default = {} },
    .search_match_text = .{ .default = {} },
    .user_msg_bg = .{ .default = {} },
    .user_msg_text = .{ .default = {} },
    .custom_msg_bg = .{ .default = {} },
    .custom_msg_text = .{ .default = {} },
    .tool_pending_bg = .{ .default = {} },
    .tool_success_bg = .{ .default = {} },
    .tool_error_bg = .{ .default = {} },
    // Tools
    .tool_title = .{ .default = {} },
    .tool_output = .{ .default = {} },
    .tool_diff_add = .{ .idx = 2 },
    .tool_diff_rm = .{ .idx = 1 },
    .tool_diff_ctx = .{ .default = {} },
    // Markdown
    .md_heading = .{ .idx = 3 }, // yellow
    .md_link = .{ .idx = 4 }, // blue
    .md_link_url = .{ .default = {} },
    .md_code = .{ .idx = 5 }, // violet
    .md_code_block = .{ .idx = 2 }, // green
    .md_code_border = .{ .default = {} },
    .md_quote = .{ .default = {} },
    .md_quote_border = .{ .default = {} },
    .md_hr = .{ .default = {} },
    .md_list_bullet = .{ .idx = 5 },
    // Thinking levels
    .thinking_off = .{ .default = {} },
    .thinking_min = .{ .idx = 4 }, // thinkingSlate
    .thinking_low = .{ .idx = 4 }, // thinkingBlue
    .thinking_med = .{ .idx = 6 }, // thinkingPeriwinkle
    .thinking_high = .{ .idx = 5 }, // thinkingViolet
    .thinking_xhigh = .{ .idx = 13 }, // thinkingMagenta
    .thinking_max = .{ .idx = 1 }, // thinkingRed
    // Messages
    .custom_msg_label = .{ .idx = 5 },
    // Syntax
    .syn_keyword = .{ .idx = 4 }, // blue
    .syn_string = .{ .idx = 2 }, // orange family, slot 2 (TOKEN_SLOTS)
    .syn_comment = .{ .default = {} },
    .syn_number = .{ .idx = 5 }, // green family, slot 5 (TOKEN_SLOTS)
    .syn_func = .{ .idx = 3 }, // yellow
    .syn_variable = .{ .idx = 6 }, // calamine
    .syn_type = .{ .idx = 5 }, // violet
    .syn_operator = .{ .default = {} },
    .syn_punct = .{ .default = {} },
    // Bash
    .bash_mode = .{ .idx = 2 },
    // The neutrals above are drawn in the terminal's own foreground, faint
    // for the ones below body text.
    .faint_neutrals = true,
};

var active: std.atomic.Value(*const Theme) = std.atomic.Value(*const Theme).init(&dark);

/// The file a theme was read from, and what the file looked like then.
///
/// The path is owned by the registry: it lives as long as the process, so a
/// reader that holds it never reads freed memory.
const Source = struct {
    path: []const u8,
    /// The size of the file when it was read.
    size: u64,
    /// The modification time of the file when it was read, in nanoseconds
    /// since the epoch.
    mtime_ns: i96,
};

/// A theme that was loaded from a file, registered under its name.
pub const Loaded = struct {
    name: []const u8,
    /// The theme. It is a pointer to a theme that is never written again, so
    /// a reader that holds it never reads half of a theme: a reload puts a
    /// new theme in its place instead of writing over the old one.
    theme: *const Theme,
    /// The file the theme was read from, when it came from one.
    source: ?Source = null,
};

/// The themes that were loaded from files, in load order. `--use-theme` picks
/// from these first and from the built-in themes after them.
var loaded_themes: std.ArrayListUnmanaged(Loaded) = .empty;

/// The reason of the last refusal.
///
/// The loader returns `InvalidThemeFile` and this is the sentence that says
/// why: the colour tokens that are missing, the token that is unknown, or
/// the value that could not be read.
var last_problem: Problem = .{};

/// The reason the last theme file was refused.
///
/// The loader has no way to return a sentence with its error, so the reason
/// of the last refusal is kept here. It is the reason of the *last* refusal:
/// a caller that wants the reason of one particular file reads it right after
/// the load that failed.
pub fn lastProblem() []const u8 {
    lockRegistry();
    defer unlockRegistry();
    return last_problem.message();
}

/// Keep the reason of a refusal, so `lastProblem` can hand it out.
fn recordProblem(problem: *const Problem) void {
    lockRegistry();
    defer unlockRegistry();
    last_problem.set("{s}", .{problem.message()});
}

/// The registry is global and the tests run in parallel, so the mutations
/// are locked. A spin lock keeps the module free of any Io dependency.
var registry_locked = std.atomic.Value(bool).init(false);

fn lockRegistry() void {
    while (registry_locked.cmpxchgStrong(false, true, .acquire, .monotonic) != null) {
        std.atomic.spinLoopHint();
    }
}

fn unlockRegistry() void {
    registry_locked.store(false, .release);
}

/// The themes that were loaded from files.
pub fn loaded() []const Loaded {
    return loaded_themes.items;
}

/// Forget the themes that were loaded from files.
///
/// The registry lives as long as the process: its memory is never freed, so
/// a reader that holds a pointer into it can never read freed memory. A test
/// that empties the list only empties it.
pub fn resetLoaded() void {
    lockRegistry();
    defer unlockRegistry();
    loaded_themes.clearRetainingCapacity();
}

/// Register a theme under `name`, so `--use-theme <name>` can pick it.
///
/// The name and the theme live as long as the process: the registry hands
/// out pointers into them, so they must not be freed while a reader may
/// still hold one.
pub fn register(name: []const u8, t: Theme) !void {
    _ = try put(name, t, null);
}

/// Register a theme under `name`, with the file it came from.
///
/// The returned pointer is the theme in its new home: the caller stores it
/// as the theme in use.
fn put(name: []const u8, t: Theme, source: ?Source) !*const Theme {
    const owned = try std.heap.page_allocator.dupe(u8, name);
    errdefer std.heap.page_allocator.free(owned);
    // The theme is copied into memory that is never freed, so a reader that
    // holds the pointer never reads a theme that is written over.
    const kept = try std.heap.page_allocator.create(Theme);
    errdefer std.heap.page_allocator.destroy(kept);
    kept.* = t;
    lockRegistry();
    defer unlockRegistry();
    for (loaded_themes.items) |*entry| {
        if (std.ascii.eqlIgnoreCase(entry.name, name)) {
            // A later load of the same name replaces the earlier one.
            entry.* = .{ .name = owned, .theme = kept, .source = source };
            return kept;
        }
    }
    try loaded_themes.append(std.heap.page_allocator, .{ .name = owned, .theme = kept, .source = source });
    return kept;
}

/// Load the themes in `paths`.
///
/// A path is a theme file or a directory of theme files. A file that does not
/// parse is an error: a theme file the user asked for by name is never
/// ignored.
pub fn loadPaths(alloc: std.mem.Allocator, paths: []const []const u8) !void {
    var candidate = Candidate{ .alloc = alloc };
    defer candidate.deinit();
    try candidate.loadPaths(paths);
    try candidate.commit(true);
}

/// Load the themes of the user theme directory and of the project one.
///
/// The user directory is `~/.pz/themes`; the project directory is `.pz/themes`
/// in the working directory. A project that is not trusted contributes no
/// theme of its own. A theme file that does not parse is an error: a theme
/// directory is not a place for files that are quietly ignored.
pub fn loadUserDirs(alloc: std.mem.Allocator, home: ?[]const u8, project_trusted: ?bool) !void {
    var candidate = Candidate{ .alloc = alloc };
    defer candidate.deinit();
    if (home) |h| try candidate.loadHome(h);
    if (project_trusted == true) try candidate.loadProject(std.Io.Dir.cwd());
    try candidate.commit(true);
}

/// A private preparation transaction. Every staged byte belongs to `alloc`;
/// publishing makes independent process-lifetime copies before changing the
/// registry. Discarding a candidate never changes the previously loaded themes.
pub const Candidate = struct {
    alloc: std.mem.Allocator,
    entries: std.ArrayList(Entry) = .empty,

    const Entry = struct { name: []u8, theme: Theme, source: Source };

    pub fn deinit(self: *Candidate) void {
        for (self.entries.items) |entry| {
            self.alloc.free(entry.name);
            self.alloc.free(entry.source.path);
        }
        self.entries.deinit(self.alloc);
        self.* = undefined;
    }

    pub fn loadPaths(self: *Candidate, paths: []const []const u8) !void {
        for (paths) |path| {
            const stat = std.Io.Dir.cwd().statFile(iog.get(), path, .{}) catch |err| switch (err) {
                error.FileNotFound, error.NotDir, error.BadPathName => continue,
                else => return err,
            };
            const absolute = try iog.realpathAlloc(self.alloc, std.Io.Dir.cwd(), path);
            defer self.alloc.free(absolute);
            if (stat.kind == .directory) {
                try self.loadDir(absolute);
            } else {
                try self.loadFile(absolute);
            }
        }
    }

    pub fn loadHome(self: *Candidate, home: []const u8) !void {
        if (home.len == 0) return;
        const path = try std.fs.path.join(self.alloc, &.{ home, ".pz", "themes" });
        defer self.alloc.free(path);
        try self.loadPaths(&.{path});
    }

    pub fn loadProject(self: *Candidate, dir: std.Io.Dir) !void {
        const cwd = try iog.realpathAlloc(self.alloc, dir, ".");
        defer self.alloc.free(cwd);
        const path = try std.fs.path.join(self.alloc, &.{ cwd, ".pz", "themes" });
        defer self.alloc.free(path);
        try self.loadPaths(&.{path});
    }

    fn loadDir(self: *Candidate, path: []const u8) !void {
        var dir = try std.Io.Dir.openDirAbsolute(iog.get(), path, .{ .iterate = true });
        defer dir.close(iog.get());
        var names: std.ArrayList([]u8) = .empty;
        defer {
            for (names.items) |name| self.alloc.free(name);
            names.deinit(self.alloc);
        }
        var iter = dir.iterate();
        while (try iter.next(iog.get())) |entry| {
            if (entry.kind != .file or !std.mem.endsWith(u8, entry.name, ".json")) continue;
            const name = try self.alloc.dupe(u8, entry.name);
            errdefer self.alloc.free(name);
            try names.append(self.alloc, name);
        }
        std.mem.sort([]u8, names.items, {}, struct {
            fn less(_: void, a: []u8, b: []u8) bool {
                return std.mem.lessThan(u8, a, b);
            }
        }.less);
        for (names.items) |name| {
            const full = try std.fs.path.join(self.alloc, &.{ path, name });
            defer self.alloc.free(full);
            try self.loadFile(full);
        }
    }

    fn loadFile(self: *Candidate, path: []const u8) !void {
        const raw = try readThemeFile(self.alloc, path);
        defer self.alloc.free(raw);
        var problem: Problem = .{};
        const parsed = parseTheme(self.alloc, raw, &problem) catch |err| {
            recordProblem(&problem);
            return err;
        };
        defer parsed.deinit(self.alloc);
        const stat = try std.Io.Dir.cwd().statFile(iog.get(), path, .{});
        const name = try self.alloc.dupe(u8, parsed.name orelse basenameOf(path));
        errdefer self.alloc.free(name);
        const owned_path = try self.alloc.dupe(u8, path);
        errdefer self.alloc.free(owned_path);
        const next = Entry{ .name = name, .theme = parsed.theme, .source = .{ .path = owned_path, .size = stat.size, .mtime_ns = stat.mtime.nanoseconds } };
        for (self.entries.items) |*entry| {
            if (std.ascii.eqlIgnoreCase(entry.name, name)) {
                self.alloc.free(entry.name);
                self.alloc.free(entry.source.path);
                entry.* = next;
                return;
            }
        }
        try self.entries.append(self.alloc, next);
    }

    pub fn resolves(self: *const Candidate, name: []const u8) bool {
        if (parsePair(name)) |pair| return self.hasName(pair.light) and self.hasName(pair.dark);
        return self.hasName(name);
    }

    fn hasName(self: *const Candidate, name: []const u8) bool {
        for (self.entries.items) |entry| {
            if (std.ascii.eqlIgnoreCase(entry.name, name)) return true;
        }
        return std.ascii.eqlIgnoreCase(name, "dark") or std.ascii.eqlIgnoreCase(name, "light");
    }

    /// Replace the registry in one nonfallible swap after every durable copy
    /// succeeds. Published data never references the preparation allocator.
    pub fn publish(self: *const Candidate) !void {
        try self.commit(false);
    }

    fn commit(self: *const Candidate, keep_previous: bool) !void {
        try self.commitWith(keep_previous, std.heap.page_allocator);
    }

    // The allocator parameter lets module tests fail either durable allocation
    // before publication. Every production caller supplies page_allocator.
    fn commitWith(self: *const Candidate, keep_previous: bool, storage: std.mem.Allocator) !void {
        lockRegistry();
        defer unlockRegistry();
        const previous = if (keep_previous) loaded_themes.items else &.{};
        const entries = try storage.alloc(Loaded, previous.len + self.entries.items.len);
        errdefer storage.free(entries);
        // The arena is rollback storage until the swap. After publication its
        // pages are deliberately process-lifetime, like register/put payloads.
        var arena = std.heap.ArenaAllocator.init(storage);
        errdefer arena.deinit();
        const durable = arena.allocator();
        @memcpy(entries[0..previous.len], previous);
        var count = previous.len;
        for (self.entries.items) |entry| {
            const name = try durable.dupe(u8, entry.name);
            const kept = try durable.create(Theme);
            kept.* = entry.theme;
            const path = try durable.dupe(u8, entry.source.path);
            const next = Loaded{ .name = name, .theme = kept, .source = .{ .path = path, .size = entry.source.size, .mtime_ns = entry.source.mtime_ns } };
            var index: usize = 0;
            while (index < count) : (index += 1) {
                if (std.ascii.eqlIgnoreCase(entries[index].name, name)) break;
            }
            entries[index] = next;
            if (index == count) count += 1;
        }
        // Prior payloads and descriptor storage remain alive for readers.
        var registry: @TypeOf(loaded_themes) = .empty;
        registry.items = entries[0..count];
        registry.capacity = entries.len;
        loaded_themes = registry;
    }
};

test "PI_R1 F4 durable publication allocation failures retain prior registry" {
    const alloc = std.testing.allocator;
    resetLoaded();
    defer resetLoaded();
    try register("pi-r1-publication-prior", light);
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const raw = try completeThemeJson(alloc, "pi-r1-publication-candidate", &.{.{ "accent", "\"#112233\"" }});
    defer alloc.free(raw);
    try iog.writeFile(tmp.dir, "candidate.json", raw);
    const path = try iog.realpathAlloc(alloc, tmp.dir, "candidate.json");
    defer alloc.free(path);
    var candidate = Candidate{ .alloc = alloc };
    defer candidate.deinit();
    try candidate.loadPaths(&.{path});
    // One allocation creates the replacement descriptor table; the next
    // creates the first arena page for durable names/themes/source paths.
    for (0..2) |index| {
        var failing = std.testing.FailingAllocator.init(alloc, .{ .fail_index = index });
        try std.testing.expectError(error.OutOfMemory, candidate.commitWith(false, failing.allocator()));
        const summary = try std.fmt.allocPrint(alloc, "{}/{}/{d}", .{ resolves("pi-r1-publication-prior"), resolves("pi-r1-publication-candidate"), loaded().len });
        defer alloc.free(summary);
        try (@import("ohsnap"){}).snap(@src(),
            \\[]u8
            \\  "true/false/1"
        ).expectEqual(summary);
    }
}

test "PI_R1 F4 durable publication later clone failures roll back all pages" {
    const alloc = std.testing.allocator;
    resetLoaded();
    defer resetLoaded();
    try register("pi-r1-publication-prior", light);
    const previous = loaded_themes.items;
    var candidate = Candidate{ .alloc = alloc };
    defer candidate.deinit();
    // These synthetic source strings exercise cloning only, without filesystem
    // path limits. Each exceeds the preceding arena page's remaining capacity.
    for ([_]usize{ 4096, 32768, 262144 }, 0..) |path_len, index| {
        const name = try std.fmt.allocPrint(alloc, "pi-r1-later-clone-{d}", .{index});
        errdefer alloc.free(name);
        const path = try alloc.alloc(u8, path_len);
        errdefer alloc.free(path);
        @memset(path, 'p');
        try candidate.entries.append(alloc, .{ .name = name, .theme = dark, .source = .{ .path = path, .size = path_len, .mtime_ns = 0 } });
    }
    // Disable arena backing-page growth in place, guaranteeing distinct later
    // allocations. Every requested index fails before the final registry swap;
    // this test never publishes storage owned by a temporary test allocator.
    for (2..5) |index| {
        var failing = std.testing.FailingAllocator.init(alloc, .{ .fail_index = index, .resize_fail_index = 0 });
        try std.testing.expectError(error.OutOfMemory, candidate.commitWith(false, failing.allocator()));
        try std.testing.expect(failing.has_induced_failure);
        try std.testing.expectEqual(index, failing.alloc_index);
        try std.testing.expectEqual(failing.allocated_bytes, failing.freed_bytes);
        try std.testing.expect(loaded_themes.items.ptr == previous.ptr);
        const summary = try std.fmt.allocPrint(alloc, "{}/{}/{}/{}/{d}", .{ resolves("pi-r1-publication-prior"), resolves("pi-r1-later-clone-0"), resolves("pi-r1-later-clone-1"), resolves("pi-r1-later-clone-2"), loaded().len });
        defer alloc.free(summary);
        try (@import("ohsnap"){}).snap(@src(),
            \\[]u8
            \\  "true/false/false/false/1"
        ).expectEqual(summary);
    }
}

/// Read a theme file into memory.
fn readThemeFile(alloc: std.mem.Allocator, path: []const u8) ![]u8 {
    const file = std.Io.Dir.openFileAbsolute(iog.get(), path, .{}) catch |err| switch (err) {
        error.FileNotFound, error.NotDir => return error.FileNotFound,
        else => return err,
    };
    defer file.close(iog.get());

    var read_buf: [8192]u8 = undefined;
    var reader = file.reader(iog.get(), &read_buf);
    return reader.interface.allocRemaining(alloc, .limited(max_theme_bytes)) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return err,
    };
}

/// The maximum size of a theme file.
const max_theme_bytes: usize = 256 * 1024;

/// A theme file that was parsed.
const ParsedTheme = struct {
    /// The name the file declares. It is owned: the JSON value it came from
    /// is freed when the parse ends.
    name: ?[]u8,
    theme: Theme,

    fn deinit(self: ParsedTheme, alloc: std.mem.Allocator) void {
        if (self.name) |n| alloc.free(n);
    }
};

/// Parse a theme file in pi's format.
///
/// The file has a `name`, an optional `vars` map of colour variables, and a
/// `colors` map. A colour is a `#rrggbb` value, an empty string (the
/// terminal default), a 256-colour index, or the name of a variable.
///
/// The file is refused when it leaves out a colour token pi requires, when
/// it names a colour token pi does not know, or when a colour cannot be
/// read. The reason is written into `problem`. A theme file is never
/// patched with the colours of the dark theme.
fn parseTheme(alloc: std.mem.Allocator, raw: []const u8, problem: *Problem) !ParsedTheme {
    var parsed = std.json.parseFromSlice(std.json.Value, alloc, raw, .{}) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => {
            problem.set("the file is not JSON", .{});
            return error.InvalidThemeFile;
        },
    };
    defer parsed.deinit();

    const root = switch (parsed.value) {
        .object => |o| o,
        else => {
            problem.set("the file is not a JSON object", .{});
            return error.InvalidThemeFile;
        },
    };

    const vars: ?std.json.ObjectMap = if (root.get("vars")) |v| switch (v) {
        .object => |o| o,
        else => {
            problem.set("the `vars` block is not an object", .{});
            return error.InvalidThemeFile;
        },
    } else null;

    const colors = switch (root.get("colors") orelse {
        problem.set("the file has no `colors` block", .{});
        return error.InvalidThemeFile;
    }) {
        .object => |o| o,
        else => {
            problem.set("the `colors` block is not an object", .{});
            return error.InvalidThemeFile;
        },
    };

    // A colour token pi does not know is a typo, and a typo must not be a
    // silent default: the theme would show a colour the file never asked
    // for.
    var token_it = colors.iterator();
    while (token_it.next()) |entry| {
        if (isKnownToken(entry.key_ptr.*)) continue;
        problem.set("unknown colour token `{s}`", .{entry.key_ptr.*});
        return error.InvalidThemeFile;
    }

    // Every colour token pi requires has to be there.
    var missing_buf: [1024]u8 = undefined;
    var missing_len: usize = 0;
    var missing_count: usize = 0;
    for (required_tokens) |token| {
        if (colors.get(token) != null) continue;
        missing_count += 1;
        const written = std.fmt.bufPrint(missing_buf[missing_len..], "{s}{s}", .{
            if (missing_len == 0) "" else ", ",
            token,
        }) catch break;
        missing_len += written.len;
    }
    if (missing_count > 0) {
        problem.set("missing required colour tokens: {s}", .{missing_buf[0..missing_len]});
        return error.InvalidThemeFile;
    }

    var theme = Theme{
        .accent = try colorOf(colors, vars, "accent", problem),
        .border_c = try colorOf(colors, vars, "border", problem),
        .border_accent = try colorOf(colors, vars, "borderAccent", problem),
        .border_muted = try colorOf(colors, vars, "borderMuted", problem),
        .success = try colorOf(colors, vars, "success", problem),
        .err = try colorOf(colors, vars, "error", problem),
        .warn = try colorOf(colors, vars, "warning", problem),
        .muted = try colorOf(colors, vars, "muted", problem),
        .dim = try colorOf(colors, vars, "dim", problem),
        .text = try colorOf(colors, vars, "text", problem),
        .thinking_fg = try colorOf(colors, vars, "thinkingText", problem),
        .scrollbar_track = .{ .default = {} },
        .scrollbar_thumb = .{ .default = {} },
        .sel_bg = try colorOf(colors, vars, "selectedBg", problem),
        .search_match_bg = .{ .default = {} },
        .search_match_text = .{ .default = {} },
        .user_msg_bg = try colorOf(colors, vars, "userMessageBg", problem),
        .user_msg_text = try colorOf(colors, vars, "userMessageText", problem),
        .custom_msg_bg = try colorOf(colors, vars, "customMessageBg", problem),
        .custom_msg_text = try colorOf(colors, vars, "customMessageText", problem),
        .custom_msg_label = try colorOf(colors, vars, "customMessageLabel", problem),
        .tool_pending_bg = try colorOf(colors, vars, "toolPendingBg", problem),
        .tool_success_bg = try colorOf(colors, vars, "toolSuccessBg", problem),
        .tool_error_bg = try colorOf(colors, vars, "toolErrorBg", problem),
        .tool_title = try colorOf(colors, vars, "toolTitle", problem),
        .tool_output = try colorOf(colors, vars, "toolOutput", problem),
        .md_heading = try colorOf(colors, vars, "mdHeading", problem),
        .md_link = try colorOf(colors, vars, "mdLink", problem),
        .md_link_url = try colorOf(colors, vars, "mdLinkUrl", problem),
        .md_code = try colorOf(colors, vars, "mdCode", problem),
        .md_code_block = try colorOf(colors, vars, "mdCodeBlock", problem),
        .md_code_border = try colorOf(colors, vars, "mdCodeBlockBorder", problem),
        .md_quote = try colorOf(colors, vars, "mdQuote", problem),
        .md_quote_border = try colorOf(colors, vars, "mdQuoteBorder", problem),
        .md_hr = try colorOf(colors, vars, "mdHr", problem),
        .md_list_bullet = try colorOf(colors, vars, "mdListBullet", problem),
        .tool_diff_add = try colorOf(colors, vars, "toolDiffAdded", problem),
        .tool_diff_rm = try colorOf(colors, vars, "toolDiffRemoved", problem),
        .tool_diff_ctx = try colorOf(colors, vars, "toolDiffContext", problem),
        .syn_comment = try colorOf(colors, vars, "syntaxComment", problem),
        .syn_keyword = try colorOf(colors, vars, "syntaxKeyword", problem),
        .syn_func = try colorOf(colors, vars, "syntaxFunction", problem),
        .syn_variable = try colorOf(colors, vars, "syntaxVariable", problem),
        .syn_string = try colorOf(colors, vars, "syntaxString", problem),
        .syn_number = try colorOf(colors, vars, "syntaxNumber", problem),
        .syn_type = try colorOf(colors, vars, "syntaxType", problem),
        .syn_operator = try colorOf(colors, vars, "syntaxOperator", problem),
        .syn_punct = try colorOf(colors, vars, "syntaxPunctuation", problem),
        .thinking_off = try colorOf(colors, vars, "thinkingOff", problem),
        .thinking_min = try colorOf(colors, vars, "thinkingMinimal", problem),
        .thinking_low = try colorOf(colors, vars, "thinkingLow", problem),
        .thinking_med = try colorOf(colors, vars, "thinkingMedium", problem),
        .thinking_high = try colorOf(colors, vars, "thinkingHigh", problem),
        .thinking_xhigh = try colorOf(colors, vars, "thinkingXhigh", problem),
        .thinking_max = .{ .default = {} },
        .bash_mode = try colorOf(colors, vars, "bashMode", problem),
    };

    // The tokens pi fills from a fallback when the file leaves them out.
    theme.scrollbar_track = try optionalColor(colors, vars, "scrollbarTrack", theme.muted, problem);
    theme.scrollbar_thumb = try optionalColor(colors, vars, "scrollbarThumb", theme.text, problem);
    theme.search_match_bg = try optionalColor(colors, vars, "searchMatchBg", theme.sel_bg, problem);
    theme.search_match_text = try optionalColor(colors, vars, "searchMatchText", theme.text, problem);
    theme.thinking_max = try optionalColor(colors, vars, "thinkingMax", theme.thinking_xhigh, problem);

    // The name is copied out of the JSON value before it is freed.
    const name: ?[]u8 = if (root.get("name")) |value| switch (value) {
        .string => |s| try alloc.dupe(u8, s),
        else => {
            problem.set("the `name` is not a string", .{});
            return error.InvalidThemeFile;
        },
    } else null;
    errdefer if (name) |n| alloc.free(n);
    return .{ .name = name, .theme = theme };
}

/// Read one colour of the `colors` block.
///
/// The value is a `#rrggbb` colour, an empty string (the terminal default),
/// a 256-colour index, or the name of a variable.
fn colorOf(
    colors: std.json.ObjectMap,
    vars: ?std.json.ObjectMap,
    key: []const u8,
    problem: *Problem,
) !Color {
    const value = colors.get(key) orelse {
        problem.set("the colour `{s}` is missing", .{key});
        return error.InvalidThemeFile;
    };
    return resolveColor(value, vars, key, problem, &.{});
}

/// Read a colour the file may leave out.
///
/// A token that is not in the file falls back to the colour pi falls back
/// to.
fn optionalColor(
    colors: std.json.ObjectMap,
    vars: ?std.json.ObjectMap,
    key: []const u8,
    fallback: Color,
    problem: *Problem,
) !Color {
    const value = colors.get(key) orelse return fallback;
    return resolveColor(value, vars, key, problem, &.{});
}

/// How deep a chain of variable references may go before it is called a
/// circular reference.
const max_var_depth = 16;

/// Turn one colour value into a colour.
///
/// A number is a 256-colour index, an empty string is the terminal default,
/// a `#rrggbb` value is a colour, and anything else names a variable. A
/// variable is resolved the way pi resolves it: recursively, and a variable
/// that refers to itself is refused.
fn resolveColor(
    value: std.json.Value,
    vars: ?std.json.ObjectMap,
    key: []const u8,
    problem: *Problem,
    visited: []const []const u8,
) !Color {
    switch (value) {
        .integer => |n| {
            if (n < 0 or n > 255) {
                problem.set("the colour `{s}` is the index {d}, which is not a 256-colour index", .{ key, n });
                return error.InvalidThemeFile;
            }
            return .{ .idx = @intCast(n) };
        },
        .string => |s| {
            if (s.len == 0) return .{ .default = {} };
            if (s[0] == '#') {
                return parseHexColor(s) orelse {
                    problem.set("the colour `{s}` is not a `#rrggbb` value", .{key});
                    return error.InvalidThemeFile;
                };
            }
            // The value names a variable.
            for (visited) |seen| {
                if (!std.mem.eql(u8, seen, s)) continue;
                problem.set("the colour `{s}` names the variable `{s}`, which refers to itself", .{ key, s });
                return error.InvalidThemeFile;
            }
            if (visited.len >= max_var_depth) {
                problem.set("the colour `{s}` names the variable `{s}`, which refers to itself", .{ key, s });
                return error.InvalidThemeFile;
            }
            const named = if (vars) |v| v.get(s) else null;
            const var_value = named orelse {
                problem.set("the colour `{s}` names the variable `{s}`, which the file does not define", .{ key, s });
                return error.InvalidThemeFile;
            };
            var deeper: [max_var_depth][]const u8 = undefined;
            @memcpy(deeper[0..visited.len], visited);
            deeper[visited.len] = s;
            return resolveColor(var_value, vars, key, problem, deeper[0 .. visited.len + 1]);
        },
        else => {
            problem.set("the colour `{s}` is not a colour value", .{key});
            return error.InvalidThemeFile;
        },
    }
}

/// Parse a `#rrggbb` colour. Null when the text is not one.
fn parseHexColor(text: []const u8) ?Color {
    if (text.len != 7 or text[0] != '#') return null;
    const value = std.fmt.parseInt(u24, text[1..], 16) catch return null;
    return .{ .rgb = value };
}

/// The last path component of a path, without its extension.
fn basenameOf(path: []const u8) []const u8 {
    var base = path;
    if (std.mem.lastIndexOfScalar(u8, base, '/')) |sep| base = base[sep + 1 ..];
    if (std.mem.lastIndexOfScalar(u8, base, '\\')) |sep| base = base[sep + 1 ..];
    if (std.mem.lastIndexOfScalar(u8, base, '.')) |dot| {
        if (dot > 0) base = base[0..dot];
    }
    return base;
}

/// The pair a `--use-theme` value names, or null when it names one theme.
///
/// A value is a pair when it has exactly one slash and both sides name
/// something: `light/dark`. A value with no slash names one theme. A value
/// with two slashes, or with an empty side, names nothing at all: it is a
/// mistake, and the caller must say so rather than guess.
pub fn parsePair(value: []const u8) ?Pair {
    const slash = std.mem.indexOfScalar(u8, value, '/') orelse return null;
    if (std.mem.indexOfScalarPos(u8, value, slash + 1, '/') != null) return null;
    const light_name = std.mem.trim(u8, value[0..slash], " \t");
    const dark_name = std.mem.trim(u8, value[slash + 1 ..], " \t");
    if (light_name.len == 0 or dark_name.len == 0) return null;
    return .{ .light = light_name, .dark = dark_name };
}

/// True when the terminal has a light background.
///
/// COLORFGBG holds "fg;bg"; a background of 8 or more is a light one.
pub fn terminalIsLight() bool {
    const val = envz.getenv("COLORFGBG") orelse return false;
    const sep = std.mem.lastIndexOfScalar(u8, val, ';') orelse return false;
    const bg = std.fmt.parseInt(u8, val[sep + 1 ..], 10) catch return false;
    return bg >= 8;
}

pub fn init(name: ?[]const u8) !void {
    active.store(try resolveTheme(name), .release);
    // A theme file that changes on disk is picked up by the watcher, so an
    // edit shows up in the running session without a restart.
    startWatcher();
}

/// The theme this run uses: the name the caller gave, the one the
/// environment names, or the one the terminal asks for.
fn resolveTheme(name: ?[]const u8) !*const Theme {
    if (name) |raw| return resolveForTerminal(raw);
    if (envz.getenv("PZ_THEME")) |val| return resolveForTerminal(val);
    if (envz.getenv("PI_THEME")) |val| return resolveForTerminal(val);
    // A Pi-profile run that named no theme uses pi's own default, the
    // generated `system` theme, instead of pz's rgb palette (UX-37).
    if (pi_profile.load(.acquire)) return &pi;
    return if (terminalIsLight()) &light else &dark;
}

/// True when this run reproduces Pi (a `--pi-profile` run, `pi_mode.zig`).
///
/// It decides the default palette only: a theme the user named with
/// `--use-theme`, `PZ_THEME` or `PI_THEME` still has the last word.
var pi_profile = std.atomic.Value(bool).init(false);

/// Record whether this run is a Pi-profile run. Called once, at startup.
pub fn setPiProfile(on: bool) void {
    pi_profile.store(on, .release);
}

/// The recorded answer of `setPiProfile`, so a caller can put it back: the
/// palette a run chose is that run's, not the process's.
pub fn piProfile() bool {
    return pi_profile.load(.acquire);
}

/// The file the theme in use was read from, and the name it was registered
/// under. Null for a built-in theme: a built-in theme is not a file, so there
/// is nothing to reload.
const ActiveSource = struct {
    path: []const u8,
    name: []const u8,
    size: u64,
    mtime_ns: i96,
};

fn activeSource() ?ActiveSource {
    const current = active.load(.acquire);

    lockRegistry();
    var found: ?ActiveSource = null;
    for (loaded_themes.items) |*entry| {
        if (entry.theme != current) continue;
        const src = entry.source orelse break;
        found = .{
            .path = src.path,
            .name = entry.name,
            .size = src.size,
            .mtime_ns = src.mtime_ns,
        };
        break;
    }
    unlockRegistry();
    return found;
}

/// Reload the theme in use when the file it was read from changed on disk.
///
/// Returns true when the theme was reloaded. A file that does not parse
/// leaves the theme in use alone: the last good theme stays, the reason of
/// the refusal is in `lastProblem`, and the error is returned.
pub fn reloadIfChanged(alloc: std.mem.Allocator) !bool {
    const src = activeSource() orelse return false;

    const stat = std.Io.Dir.cwd().statFile(iog.get(), src.path, .{}) catch return false;
    if (stat.size == src.size and stat.mtime.nanoseconds == src.mtime_ns) return false;

    // The file changed: read it again and put the new theme in its place.
    return try reloadFrom(alloc, src.path, src.name, stat.size, stat.mtime.nanoseconds);
}

/// Reload the theme in use, whether or not the file changed.
///
/// `/reload` uses this: the user asked for the theme to be read again, so the
/// file is read even when it did not change. A file that does not parse
/// leaves the theme in use alone: the last good theme stays, the reason of
/// the refusal is in `lastProblem`, and the error is returned. Fail closed.
pub fn reload(alloc: std.mem.Allocator) !bool {
    const src = activeSource() orelse return false;
    const stat = std.Io.Dir.cwd().statFile(iog.get(), src.path, .{}) catch |err| return err;
    return try reloadFrom(alloc, src.path, src.name, stat.size, stat.mtime.nanoseconds);
}

/// Read the theme file again and put the new theme in its place.
fn reloadFrom(
    alloc: std.mem.Allocator,
    path: []const u8,
    name: []const u8,
    size: u64,
    mtime_ns: i96,
) !bool {
    const raw = readThemeFile(alloc, path) catch |err| return err;
    defer alloc.free(raw);

    var problem: Problem = .{};
    const parsed = parseTheme(alloc, raw, &problem) catch |err| {
        recordProblem(&problem);
        return err;
    };
    defer parsed.deinit(alloc);

    const kept = try put(name, parsed.theme, .{
        .path = path,
        .size = size,
        .mtime_ns = mtime_ns,
    });
    active.store(kept, .release);
    return true;
}

/// How often the theme file is looked at.
const watch_interval_ns: u64 = 250 * std.time.ns_per_ms;

/// Look at the theme file now and then, so an edit shows up without a
/// restart.
///
/// A file that does not parse leaves the theme in use alone: the last good
/// theme stays.
fn watchLoop() void {
    while (true) {
        iog.sleepNs(watch_interval_ns) catch return;
        _ = reloadIfChanged(std.heap.page_allocator) catch {};
    }
}

/// Whether the watcher is already running.
var watcher_started = std.atomic.Value(bool).init(false);

/// Start the watcher, once per process.
///
/// The watcher is not started in a test build: a test that writes a theme
/// file would see the theme change under it.
fn startWatcher() void {
    if (builtin.is_test) return;
    if (watcher_started.swap(true, .acq_rel)) return;
    const thread = std.Thread.spawn(.{}, watchLoop, .{}) catch {
        watcher_started.store(false, .release);
        return;
    };
    thread.detach();
}

/// The theme a `--use-theme` value names, for the terminal at hand.
///
/// A value that names no theme is an error: the user asked for a theme and
/// there is none, so the run says so rather than showing a different theme
/// than the one that was asked for.
fn resolveForTerminal(name: []const u8) !*const Theme {
    if (parsePair(name)) |pair| {
        const chosen = if (terminalIsLight()) pair.light else pair.dark;
        return themeByName(chosen) orelse error.UnknownTheme;
    }
    return themeByName(name) orelse error.UnknownTheme;
}

pub fn get() *const Theme {
    return active.load(.acquire);
}

// For tests: override active theme temporarily
pub fn setActive(t: *const Theme) void {
    active.store(t, .release);
}

/// True when `name` names a theme this build knows: one that was loaded
/// from a file, or one of the built-in themes.
///
/// A name that does not resolve is an error for the caller, never a silent
/// fall back to the dark theme. A pair names a theme only when both of its
/// sides name one.
pub fn resolves(name: []const u8) bool {
    lockRegistry();
    defer unlockRegistry();
    if (parsePair(name)) |pair| {
        return themeByName(pair.light) != null and themeByName(pair.dark) != null;
    }
    return themeByName(name) != null;
}

/// The theme registered under `name`, or null when no theme has that name.
///
/// A pair names the theme of the terminal at hand: the light one on a light
/// terminal, the dark one on a dark one.
///
/// The theme is returned by value, so the caller holds a copy and not a
/// pointer into the registry.
pub fn find(name: []const u8) ?Theme {
    lockRegistry();
    defer unlockRegistry();
    if (parsePair(name)) |pair| {
        const chosen = if (terminalIsLight()) pair.light else pair.dark;
        const t = themeByName(chosen) orelse return null;
        return t.*;
    }
    const t = themeByName(name) orelse return null;
    return t.*;
}

fn themeByName(name: []const u8) ?*const Theme {
    // A theme that was loaded from a file wins over the built-in names: the
    // user asked for it by name.
    for (loaded_themes.items) |*entry| {
        if (std.ascii.eqlIgnoreCase(entry.name, name)) return entry.theme;
    }
    if (std.ascii.eqlIgnoreCase(name, "dark")) return &dark;
    if (std.ascii.eqlIgnoreCase(name, "light")) return &light;
    return null;
}

test "dark and light differ" {
    const d = &dark;
    const l = &light;
    // At least accent must differ
    try std.testing.expect(!Color.eql(d.accent, l.accent));
    try std.testing.expect(!Color.eql(d.border_muted, l.border_muted));
    try std.testing.expect(!Color.eql(d.sel_bg, l.sel_bg));
}

test "init selects dark by default" {
    // Save and restore
    const prev = active.load(.acquire);
    defer active.store(prev, .release);
    active.store(&light, .release);
    // With no env vars set in test, init should leave dark or detect
    // Just verify get() returns a valid pointer
    try init(null);
    const t = get();
    try std.testing.expect(t == &dark or t == &light);
}

test "init honors explicit theme name" {
    const prev = active.load(.acquire);
    defer active.store(prev, .release);

    try init("light");
    try std.testing.expect(get() == &light);
    try init("dark");
    try std.testing.expect(get() == &dark);
}

test "init refuses an unknown theme instead of falling back to dark" {
    const prev = active.load(.acquire);
    defer active.store(prev, .release);

    try std.testing.expectError(error.UnknownTheme, init("custom-unknown"));
    // The theme in use is the one that was in use before the refusal.
    try std.testing.expect(get() == prev);
}

test "a light and dark pair names one theme for the terminal at hand" {
    const prev = active.load(.acquire);
    defer active.store(prev, .release);

    // The pair is a value, not a name: it must not resolve to a theme by
    // itself, and each of its sides must name a theme.
    try std.testing.expectEqualStrings("light", parsePair("light/dark").?.light);
    try std.testing.expectEqualStrings("dark", parsePair("light/dark").?.dark);
    try std.testing.expect(parsePair("dark") == null);
    try std.testing.expect(parsePair("a/b/c") == null);
    try std.testing.expect(parsePair("/dark") == null);
    try std.testing.expect(parsePair("light/") == null);

    try std.testing.expect(resolves("light/dark"));
    try std.testing.expect(!resolves("light/nonsense"));
}

test "the user theme directory holds a theme that --use-theme can name" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const home = try iog.realpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(home);

    try tmp.dir.createDirPath(iog.get(), ".pz/themes");
    const json = try completeThemeJson(alloc, "mine", &.{.{ "accent", "\"#112233\"" }});
    defer alloc.free(json);
    try tmp.dir.writeFile(iog.get(), .{
        .sub_path = ".pz/themes/mine.json",
        .data = json,
    });

    try loadUserDirs(alloc, home, false);
    try std.testing.expect(resolves("mine"));
    const found = find("mine") orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(u24, 0x112233), found.accent.rgb);
}

/// The colour tokens of pi's schema, written out.
///
/// The list belongs to the tests, not to the loader: a theme file is built
/// from it, and a theme file that leaves one of them out has to be
/// refused.
const test_pi_tokens = [_][]const u8{
    "accent",
    "border",
    "borderAccent",
    "borderMuted",
    "success",
    "error",
    "warning",
    "muted",
    "dim",
    "text",
    "thinkingText",
    "selectedBg",
    "userMessageBg",
    "userMessageText",
    "customMessageBg",
    "customMessageText",
    "customMessageLabel",
    "toolPendingBg",
    "toolSuccessBg",
    "toolErrorBg",
    "toolTitle",
    "toolOutput",
    "mdHeading",
    "mdLink",
    "mdLinkUrl",
    "mdCode",
    "mdCodeBlock",
    "mdCodeBlockBorder",
    "mdQuote",
    "mdQuoteBorder",
    "mdHr",
    "mdListBullet",
    "toolDiffAdded",
    "toolDiffRemoved",
    "toolDiffContext",
    "syntaxComment",
    "syntaxKeyword",
    "syntaxFunction",
    "syntaxVariable",
    "syntaxString",
    "syntaxNumber",
    "syntaxType",
    "syntaxOperator",
    "syntaxPunctuation",
    "thinkingOff",
    "thinkingMinimal",
    "thinkingLow",
    "thinkingMedium",
    "thinkingHigh",
    "thinkingXhigh",
    "bashMode",
};

/// The colour tokens of a theme file, as JSON.
///
/// An override is the raw JSON of a colour value: `"#010203"`, `42` or `""`.
fn themeTokensJson(alloc: std.mem.Allocator, overrides: []const [2][]const u8) ![]u8 {
    var buf: std.ArrayList(u8) = .empty;
    errdefer buf.deinit(alloc);
    var first = true;
    for (test_pi_tokens) |token| {
        var value: []const u8 = "\"#010203\"";
        for (overrides) |over| {
            if (std.mem.eql(u8, over[0], token)) value = over[1];
        }
        if (!first) try buf.appendSlice(alloc, ",");
        first = false;
        try buf.print(alloc, "\"{s}\":{s}", .{ token, value });
    }
    return buf.toOwnedSlice(alloc);
}

/// A theme file that has every colour token pi requires.
///
/// An override is the raw JSON of the value of a colour: `"#010203"`, `42`
/// or `""`. A token that is not overridden has the colour `#010203`.
pub fn completeThemeJson(
    alloc: std.mem.Allocator,
    name: []const u8,
    overrides: []const [2][]const u8,
) ![]u8 {
    const tokens = try themeTokensJson(alloc, overrides);
    defer alloc.free(tokens);
    return std.fmt.allocPrint(alloc, "{{\"name\":\"{s}\",\"colors\":{{{s}}}}}", .{ name, tokens });
}

/// A theme file that has every colour token but `missing`.
fn themeJsonWithout(alloc: std.mem.Allocator, name: []const u8, missing: []const u8) ![]u8 {
    var buf: std.ArrayList(u8) = .empty;
    errdefer buf.deinit(alloc);
    try buf.print(alloc, "{{\"name\":\"{s}\",\"colors\":{{", .{name});
    var first = true;
    for (test_pi_tokens) |token| {
        if (std.mem.eql(u8, token, missing)) continue;
        if (!first) try buf.appendSlice(alloc, ",");
        first = false;
        try buf.print(alloc, "\"{s}\":\"#010203\"", .{token});
    }
    try buf.appendSlice(alloc, "}}");
    return buf.toOwnedSlice(alloc);
}

/// Write a theme file in a temporary directory and return its path.
fn writeThemeFile(alloc: std.mem.Allocator, tmp: *std.testing.TmpDir, data: []const u8) ![]u8 {
    try tmp.dir.writeFile(iog.get(), .{ .sub_path = "theme.json", .data = data });
    const base = try iog.realpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(base);
    return try std.fmt.allocPrint(alloc, "{s}{c}{s}", .{ base, std.fs.path.sep, "theme.json" });
}

test "w5g: every colour token pi requires has to be there" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    // A theme file that leaves out any one of the tokens pi requires is
    // refused, and the reason names the token.
    for (test_pi_tokens) |token| {
        const json = try themeJsonWithout(alloc, "w5g-tokens", token);
        defer alloc.free(json);
        const path = try writeThemeFile(alloc, &tmp, json);
        defer alloc.free(path);

        try std.testing.expectError(error.InvalidThemeFile, loadPaths(alloc, &.{path}));
        try std.testing.expect(std.mem.indexOf(u8, lastProblem(), token) != null);
    }
}

test "w5g: a theme file that leaves out a colour token is refused" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const json = try themeJsonWithout(alloc, "w5g-missing", "accent");
    defer alloc.free(json);
    const path = try writeThemeFile(alloc, &tmp, json);
    defer alloc.free(path);

    try std.testing.expectError(error.InvalidThemeFile, loadPaths(alloc, &.{path}));
    // The reason names the token that is missing.
    try std.testing.expect(std.mem.indexOf(u8, lastProblem(), "accent") != null);
    // And the theme is not registered: a refused theme is not a theme.
    try std.testing.expect(!resolves("w5g-missing"));
}

test "w5g: a theme file with every colour token is loaded" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const json = try completeThemeJson(alloc, "w5g-loaded", &.{.{ "accent", "\"#112233\"" }});
    defer alloc.free(json);
    const path = try writeThemeFile(alloc, &tmp, json);
    defer alloc.free(path);

    try loadPaths(alloc, &.{path});
    const found = find("w5g-loaded") orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(u24, 0x112233), found.accent.rgb);
    // A colour that is not the accent is the colour of the file too, not
    // the colour of the dark theme.
    try std.testing.expectEqual(@as(u24, 0x010203), found.border_c.rgb);
}

test "w5g: a colour token that pi does not know is refused" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const json = try completeThemeJson(alloc, "w5g-unknown", &.{.{ "accent", "\"#112233\"" }});
    defer alloc.free(json);
    // A typo in a token name must not be a colour of the dark theme.
    const typo = try std.fmt.allocPrint(alloc, "{s},\"accennt\":\"#010203\"}}}}", .{json[0 .. json.len - 2]});
    defer alloc.free(typo);
    const path = try writeThemeFile(alloc, &tmp, typo);
    defer alloc.free(path);

    try std.testing.expectError(error.InvalidThemeFile, loadPaths(alloc, &.{path}));
    // The reason names the token that is not one of pi's.
    try std.testing.expect(std.mem.indexOf(u8, lastProblem(), "accennt") != null);
}

test "w5g: the colour tokens pi leaves optional fall back the way pi falls back" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const json = try completeThemeJson(alloc, "w5g-optional", &.{.{ "accent", "\"#112233\"" }});
    defer alloc.free(json);
    const path = try writeThemeFile(alloc, &tmp, json);
    defer alloc.free(path);

    try loadPaths(alloc, &.{path});
    const found = find("w5g-optional") orelse return error.TestUnexpectedResult;
    // The scrollbar track follows the muted colour, the thumb the text
    // colour, the search highlight the selected background and the text
    // colour, and `thinkingMax` the `thinkingXhigh` colour.
    try std.testing.expect(Color.eql(found.muted, found.scrollbar_track));
    try std.testing.expect(Color.eql(found.text, found.scrollbar_thumb));
    try std.testing.expect(Color.eql(found.sel_bg, found.search_match_bg));
    try std.testing.expect(Color.eql(found.text, found.search_match_text));
    try std.testing.expect(Color.eql(found.thinking_xhigh, found.thinking_max));
}

test "w5g: a colour is a hex value, a 256-colour index, the terminal default, or a variable" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const tokens = try themeTokensJson(alloc, &.{
        .{ "text", "\"ink\"" },
        .{ "warning", "42" },
        .{ "error", "\"\"" },
    });
    defer alloc.free(tokens);
    const with_values = try std.fmt.allocPrint(
        alloc,
        "{{\"name\":\"w5g-values\",\"vars\":{{\"ink\":\"#0a0b0c\"}},\"colors\":{{{s}}}}}",
        .{tokens},
    );
    defer alloc.free(with_values);
    const path = try writeThemeFile(alloc, &tmp, with_values);
    defer alloc.free(path);

    try loadPaths(alloc, &.{path});
    const found = find("w5g-values") orelse return error.TestUnexpectedResult;
    // A variable is resolved.
    try std.testing.expectEqual(@as(u24, 0x0a0b0c), found.text.rgb);
    // A number is a 256-colour index.
    try std.testing.expectEqual(@as(u8, 42), found.warn.idx);
    // An empty string is the colour of the terminal.
    try std.testing.expectEqual(Color.default, found.err);
}

test "w5g: the theme in use is reloaded when its file changes" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const prev = active.load(.acquire);
    defer active.store(prev, .release);

    const json = try completeThemeJson(alloc, "w5g-reload", &.{.{ "accent", "\"#112233\"" }});
    defer alloc.free(json);
    const path = try writeThemeFile(alloc, &tmp, json);
    defer alloc.free(path);

    try loadPaths(alloc, &.{path});
    try init("w5g-reload");
    try std.testing.expectEqual(@as(u24, 0x112233), get().accent.rgb);

    // The file changes on disk.
    const changed = try completeThemeJson(alloc, "w5g-reload", &.{ .{ "accent", "\"#445566\"" }, .{ "text", "\"\"" } });
    defer alloc.free(changed);
    try tmp.dir.writeFile(iog.get(), .{ .sub_path = "theme.json", .data = changed });

    try std.testing.expect(try reloadIfChanged(alloc));
    try std.testing.expectEqual(@as(u24, 0x445566), get().accent.rgb);
}

test "w5g: a theme file that does not parse leaves the theme in use alone" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const prev = active.load(.acquire);
    defer active.store(prev, .release);

    const json = try completeThemeJson(alloc, "w5g-broken", &.{.{ "accent", "\"#112233\"" }});
    defer alloc.free(json);
    const path = try writeThemeFile(alloc, &tmp, json);
    defer alloc.free(path);

    try loadPaths(alloc, &.{path});
    try init("w5g-broken");

    // The file is broken now.
    try tmp.dir.writeFile(iog.get(), .{ .sub_path = "theme.json", .data = "{ not json" });
    try std.testing.expectError(error.InvalidThemeFile, reloadIfChanged(alloc));
    // The last good theme stays in use.
    try std.testing.expectEqual(@as(u24, 0x112233), get().accent.rgb);
}

test "w5u: reload reads the theme file again even when it did not change" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const prev = active.load(.acquire);
    defer active.store(prev, .release);

    const json = try completeThemeJson(alloc, "w5u-reload", &.{.{ "accent", "\"#112233\"" }});
    defer alloc.free(json);
    const path = try writeThemeFile(alloc, &tmp, json);
    defer alloc.free(path);

    try loadPaths(alloc, &.{path});
    try init("w5u-reload");
    try std.testing.expectEqual(@as(u24, 0x112233), get().accent.rgb);

    // The file did not change, but `/reload` reads it again.
    try std.testing.expect(try reload(alloc));
    try std.testing.expectEqual(@as(u24, 0x112233), get().accent.rgb);
}

test "w5u: a theme file that does not parse refuses the reload and keeps the theme" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const prev = active.load(.acquire);
    defer active.store(prev, .release);

    const json = try completeThemeJson(alloc, "w5u-broken", &.{.{ "accent", "\"#112233\"" }});
    defer alloc.free(json);
    const path = try writeThemeFile(alloc, &tmp, json);
    defer alloc.free(path);

    try loadPaths(alloc, &.{path});
    try init("w5u-broken");

    // The file is broken now: the reload is refused, not half done.
    try tmp.dir.writeFile(iog.get(), .{ .sub_path = "theme.json", .data = "{ not json" });
    try std.testing.expectError(error.InvalidThemeFile, reload(alloc));
    // The last good theme stays in use.
    try std.testing.expectEqual(@as(u24, 0x112233), get().accent.rgb);
}
