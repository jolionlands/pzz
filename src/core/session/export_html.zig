//! Session HTML export: render a session transcript to one standalone HTML document.
//!
//! Pure and std-only: no I/O, no external resources (the CSS is inline), and the
//! output is deterministic (the same input always produces the same bytes). All
//! message text and tool names are HTML-escaped, and the static template never
//! emits a script element, so rendered pages contain no raw script.
const std = @import("std");

/// Speaker of a session message.
pub const Role = enum {
    user,
    assistant,
    tool,
    system,

    /// Human-readable label used in the rendered message heading.
    pub fn label(role: Role) []const u8 {
        return switch (role) {
            .user => "User",
            .assistant => "Assistant",
            .tool => "Tool",
            .system => "System",
        };
    }
};

/// One message in a session transcript. `tool_name` is set when the message
/// belongs to a specific tool invocation; it is rendered as a subtitle.
pub const Message = struct {
    role: Role,
    text: []const u8,
    tool_name: ?[]const u8 = null,
};

pub const Error = error{OutOfMemory};

/// Render `messages` as a standalone HTML document, appending to `out`.
/// Existing buffer content is preserved; the caller keeps ownership of `out`.
pub fn render(
    alloc: std.mem.Allocator,
    out: *std.ArrayListUnmanaged(u8),
    messages: []const Message,
) Error!void {
    try out.appendSlice(alloc, doc_head);
    if (messages.len == 0) {
        try out.appendSlice(alloc, "<p class=\"empty\">(empty session)</p>\n");
    } else {
        for (messages) |msg| try renderMessage(alloc, out, msg);
    }
    try out.appendSlice(alloc, doc_tail);
}

/// Render `messages` and return the HTML document as an owned slice.
/// The caller frees the result with `alloc`.
pub fn renderAlloc(alloc: std.mem.Allocator, messages: []const Message) Error![]u8 {
    var out: std.ArrayListUnmanaged(u8) = .empty;
    errdefer out.deinit(alloc);
    try render(alloc, &out, messages);
    return try out.toOwnedSlice(alloc);
}

/// Append `text` to `out` with HTML-special characters escaped
/// (`&`, `<`, `>`, `"`, `'`). The escaped output is safe to embed in HTML
/// element content and in double-quoted attribute values.
pub fn appendEscaped(
    alloc: std.mem.Allocator,
    out: *std.ArrayListUnmanaged(u8),
    text: []const u8,
) Error!void {
    var start: usize = 0;
    for (text, 0..) |c, i| {
        const entity: []const u8 = switch (c) {
            '&' => "&amp;",
            '<' => "&lt;",
            '>' => "&gt;",
            '"' => "&quot;",
            '\'' => "&#39;",
            else => continue,
        };
        try out.appendSlice(alloc, text[start..i]);
        try out.appendSlice(alloc, entity);
        start = i + 1;
    }
    try out.appendSlice(alloc, text[start..]);
}

fn renderMessage(
    alloc: std.mem.Allocator,
    out: *std.ArrayListUnmanaged(u8),
    msg: Message,
) Error!void {
    try out.appendSlice(alloc, "<section class=\"msg msg-");
    try out.appendSlice(alloc, @tagName(msg.role));
    try out.appendSlice(alloc, "\">\n<h2 class=\"role\">");
    try out.appendSlice(alloc, msg.role.label());
    try out.appendSlice(alloc, "</h2>\n");
    if (msg.tool_name) |name| {
        try out.appendSlice(alloc, "<p class=\"tool-name\">");
        try appendEscaped(alloc, out, name);
        try out.appendSlice(alloc, "</p>\n");
    }
    try out.appendSlice(alloc, "<pre class=\"body\">");
    try appendEscaped(alloc, out, msg.text);
    try out.appendSlice(alloc, "</pre>\n</section>\n");
}

// Static document head. The inline CSS contains no '<' or '>', so it cannot
// terminate the style element early; no script element appears anywhere.
const doc_head =
    \\<!DOCTYPE html>
    \\<html lang="en">
    \\<head>
    \\<meta charset="utf-8">
    \\<meta name="viewport" content="width=device-width, initial-scale=1">
    \\<title>Session Transcript</title>
    \\<style>
    \\:root{color-scheme:light dark}
    \\body{margin:0;padding:2rem;background:#f6f8fa;color:#1f2328;font-family:system-ui,-apple-system,"Segoe UI",Roboto,sans-serif;line-height:1.5}
    \\.session{max-width:52rem;margin:0 auto}
    \\.session-title{font-size:1.5rem;margin:0 0 1.5rem}
    \\.msg{background:#fff;border:1px solid #d1d9e0;border-left-width:4px;border-radius:8px;padding:1rem;margin:0 0 1rem}
    \\.msg-user{border-left-color:#0969da}
    \\.msg-assistant{border-left-color:#1a7f37}
    \\.msg-tool{border-left-color:#9a6700}
    \\.msg-system{border-left-color:#6e7781}
    \\.role{margin:0 0 .5rem;font-size:.8rem;letter-spacing:.05em;text-transform:uppercase;color:#59636e}
    \\.tool-name{margin:0 0 .5rem;font-size:.8rem;color:#9a6700;font-family:ui-monospace,SFMono-Regular,Consolas,monospace}
    \\.body{margin:0;white-space:pre-wrap;overflow-wrap:anywhere;font-family:ui-monospace,SFMono-Regular,Consolas,monospace;font-size:.9rem}
    \\.empty{color:#59636e;font-style:italic}
    \\</style>
    \\</head>
    \\<body>
    \\<main class="session">
    \\<h1 class="session-title">Session Transcript</h1>
    \\
;

const doc_tail =
    \\</main>
    \\</body>
    \\</html>
    \\
;

fn countOccurrences(haystack: []const u8, needle: []const u8) usize {
    var n: usize = 0;
    var at: usize = 0;
    while (std.mem.indexOfPos(u8, haystack, at, needle)) |i| {
        n += 1;
        at = i + needle.len;
    }
    return n;
}

test "appendEscaped escapes all special characters" {
    const alloc = std.testing.allocator;
    var out: std.ArrayListUnmanaged(u8) = .empty;
    defer out.deinit(alloc);

    try appendEscaped(alloc, &out, "a<b>c&d\"e'f");
    try std.testing.expectEqualStrings("a&lt;b&gt;c&amp;d&quot;e&#39;f", out.items);
}

test "appendEscaped passes through text without specials" {
    const alloc = std.testing.allocator;
    var out: std.ArrayListUnmanaged(u8) = .empty;
    defer out.deinit(alloc);

    try appendEscaped(alloc, &out, "plain text 123\nsecond line");
    try std.testing.expectEqualStrings("plain text 123\nsecond line", out.items);

    try appendEscaped(alloc, &out, "");
    try std.testing.expectEqualStrings("plain text 123\nsecond line", out.items);
}

test "render empty session yields a standalone document" {
    const alloc = std.testing.allocator;
    const html = try renderAlloc(alloc, &.{});
    defer alloc.free(html);

    try std.testing.expect(std.mem.startsWith(u8, html, "<!DOCTYPE html>\n"));
    try std.testing.expect(std.mem.endsWith(u8, html, "</html>\n"));
    try std.testing.expect(std.mem.indexOf(u8, html, "<meta charset=\"utf-8\">") != null);
    try std.testing.expect(std.mem.indexOf(u8, html, "<style>") != null);
    try std.testing.expect(std.mem.indexOf(u8, html, "(empty session)") != null);
    try std.testing.expect(std.mem.indexOf(u8, html, "<section") == null);
}

test "render escapes script tags, ampersands and quotes in text" {
    const alloc = std.testing.allocator;
    const msgs = [_]Message{
        .{ .role = .user, .text = "<script>alert(\"x\")</script> & 'done'" },
    };
    const html = try renderAlloc(alloc, &msgs);
    defer alloc.free(html);

    try std.testing.expect(std.mem.indexOf(u8, html, "<script>") == null);
    try std.testing.expect(std.mem.indexOf(u8, html, "</script>") == null);
    try std.testing.expect(std.mem.indexOf(
        u8,
        html,
        "&lt;script&gt;alert(&quot;x&quot;)&lt;/script&gt; &amp; &#39;done&#39;",
    ) != null);
}

test "render escapes tool name" {
    const alloc = std.testing.allocator;
    const msgs = [_]Message{
        .{ .role = .tool, .text = "ok", .tool_name = "bash\"><img src=x onerror=alert(1)>" },
    };
    const html = try renderAlloc(alloc, &msgs);
    defer alloc.free(html);

    try std.testing.expect(std.mem.indexOf(u8, html, "<img") == null);
    try std.testing.expect(std.mem.indexOf(
        u8,
        html,
        "<p class=\"tool-name\">bash&quot;&gt;&lt;img src=x onerror=alert(1)&gt;</p>",
    ) != null);
}

test "render omits the tool-name element when absent" {
    const alloc = std.testing.allocator;
    const msgs = [_]Message{
        .{ .role = .assistant, .text = "hello" },
    };
    const html = try renderAlloc(alloc, &msgs);
    defer alloc.free(html);

    // The CSS class rule remains, but no message markup uses it.
    try std.testing.expect(countOccurrences(html, "class=\"tool-name\"") == 0);
}

test "render emits one section per message, in order, with role labels" {
    const alloc = std.testing.allocator;
    const msgs = [_]Message{
        .{ .role = .user, .text = "hi" },
        .{ .role = .assistant, .text = "hello" },
        .{ .role = .tool, .text = "result", .tool_name = "read_file" },
        .{ .role = .system, .text = "note" },
    };
    const html = try renderAlloc(alloc, &msgs);
    defer alloc.free(html);

    const iu = std.mem.indexOf(u8, html, "class=\"msg msg-user\"").?;
    const ia = std.mem.indexOf(u8, html, "class=\"msg msg-assistant\"").?;
    const it = std.mem.indexOf(u8, html, "class=\"msg msg-tool\"").?;
    const is = std.mem.indexOf(u8, html, "class=\"msg msg-system\"").?;
    try std.testing.expect(iu < ia and ia < it and it < is);

    try std.testing.expect(std.mem.indexOf(u8, html, "<h2 class=\"role\">User</h2>") != null);
    try std.testing.expect(std.mem.indexOf(u8, html, "<h2 class=\"role\">Assistant</h2>") != null);
    try std.testing.expect(std.mem.indexOf(u8, html, "<pre class=\"body\">hi</pre>") != null);
    try std.testing.expect(std.mem.indexOf(u8, html, "class=\"tool-name\">read_file<") != null);
    // Multiline message text is preserved verbatim inside the pre block.
}

test "render preserves newlines inside message text" {
    const alloc = std.testing.allocator;
    const msgs = [_]Message{
        .{ .role = .assistant, .text = "line1\nline2\n" },
    };
    const html = try renderAlloc(alloc, &msgs);
    defer alloc.free(html);

    try std.testing.expect(std.mem.indexOf(u8, html, "<pre class=\"body\">line1\nline2\n</pre>") != null);
}

test "render is deterministic" {
    const alloc = std.testing.allocator;
    const msgs = [_]Message{
        .{ .role = .user, .text = "one & two" },
        .{ .role = .assistant, .text = "<reply>" },
        .{ .role = .tool, .text = "out", .tool_name = "shell" },
    };
    const a = try renderAlloc(alloc, &msgs);
    defer alloc.free(a);
    const b = try renderAlloc(alloc, &msgs);
    defer alloc.free(b);

    try std.testing.expectEqualStrings(a, b);
}

test "render appends into a caller-supplied buffer" {
    const alloc = std.testing.allocator;
    const msgs = [_]Message{
        .{ .role = .user, .text = "q" },
    };

    var out: std.ArrayListUnmanaged(u8) = .empty;
    defer out.deinit(alloc);
    try out.appendSlice(alloc, "prefix:");
    try render(alloc, &out, &msgs);

    const want = try renderAlloc(alloc, &msgs);
    defer alloc.free(want);
    try std.testing.expect(std.mem.startsWith(u8, out.items, "prefix:"));
    try std.testing.expectEqualStrings(want, out.items["prefix:".len..]);
}

test "render never emits raw script or style breakouts from hostile content" {
    const alloc = std.testing.allocator;
    const msgs = [_]Message{
        .{ .role = .assistant, .text = "</style><script>alert(1)</script><style>" },
        .{ .role = .system, .text = "<svg onload=alert(2)>" },
        .{ .role = .tool, .text = "x", .tool_name = "</title><script>alert(3)</script>" },
        .{ .role = .user, .text = "<!-- <script>alert(4)</script> -->" },
    };
    const html = try renderAlloc(alloc, &msgs);
    defer alloc.free(html);

    try std.testing.expect(countOccurrences(html, "<script") == 0);
    try std.testing.expect(countOccurrences(html, "</script>") == 0);
    try std.testing.expect(countOccurrences(html, "<svg") == 0);
    // Exactly the one static style element of the template survives.
    try std.testing.expect(countOccurrences(html, "</style>") == 1);
    try std.testing.expect(countOccurrences(html, "</title>") == 1);
}
