//! github-issue-pr.ts rendering, pi-web-access@0.33.0, source SHA256
//! 6c902662f16f36867bb36a56c451fd4a32920f8d1851392f19f3e88f60cf717d.
const std = @import("std");
const issue = @import("web_access_github_issue.zig");
const uni = @import("web_access_unicode.zig");
const js = @import("../../jstext.zig");
const A = std.mem.Allocator;
const V = std.json.Value;
pub const Error = A.Error || error{ CannotConvertToPrimitive, CoercionLimit, InvalidIdValue };
const Rows = std.ArrayList([]const u8);
pub fn get(v: V, key: []const u8) V {
    return if (v == .object) v.object.get(key) orelse .null else .null;
}
pub fn str(v: V) []const u8 {
    return if (v == .string) v.string else "";
}
pub fn objects(a: A, v: V) Error![]const V {
    var values: std.ArrayList(V) = .empty;
    if (v == .array) for (v.array.items) |entry| if (entry == .object) {
        try values.append(a, entry);
    };
    return values.items;
}
fn either(text: []const u8, fallback: []const u8) []const u8 {
    return if (text.len == 0) fallback else text;
}
pub fn number(v: V) ?f64 {
    const n: f64 = switch (v) {
        .integer => |n| @floatFromInt(n),
        .float => |n| n,
        else => return null,
    };
    return if (std.math.isFinite(n)) n else null;
}
fn ntext(a: A, n: f64) Error![]const u8 {
    var buffer: [64]u8 = undefined;
    return a.dupe(u8, js.numberText(&buffer, n) catch unreachable);
}
fn num(a: A, v: V, fallback: []const u8) Error![]const u8 {
    return if (number(v)) |n| ntext(a, n) else fallback;
}
fn author(v: V) []const u8 {
    return either(str(get(v, "login")), "unknown");
}
fn coalesce(v: V, other: V) V {
    return if (v == .null) other else v;
}
fn yes(v: V) bool {
    return v == .bool and v.bool;
}
pub fn commentId(a: A, v: V) Error![]const u8 {
    const id = coalesce(get(v, "id"), get(v, "databaseId"));
    var output: std.Io.Writer.Allocating = .init(a);
    defer output.deinit();
    // String(id ?? databaseId ?? "") follows the shared JS primitive conversion.
    // In particular an own, non-callable toString shadows Object.prototype.
    js.toStringValue(&output.writer, if (id == .null) .{ .string = "" } else id) catch |err| switch (err) {
        error.WriteFailed => return error.OutOfMemory,
        error.CannotConvertToPrimitive => return error.CannotConvertToPrimitive,
        error.InputLimit, error.OutputLimit => return error.CoercionLimit,
        else => return error.InvalidIdValue,
    };
    return output.toOwnedSlice();
}
fn matches(a: A, anchor: ?[]const u8, comment: V) Error!bool {
    const requested = anchor orelse return false;
    const id = try commentId(a, comment);
    return std.mem.eql(u8, requested, try std.fmt.allocPrint(a, "issuecomment-{s}", .{id})) or std.mem.eql(u8, requested, try std.fmt.allocPrint(a, "discussion_r{s}", .{id}));
}
fn selected(a: A, comments: []const V, anchor: ?[]const u8, max: usize) Error![]usize {
    var indices: std.ArrayList(usize) = .empty;
    for (0..@min(max, comments.len)) |i| try indices.append(a, i);
    if (anchor != null) for (comments, 0..) |comment, i| {
        if (try matches(a, anchor, comment)) {
            if (i >= max) try indices.append(a, i);
            break;
        }
    };
    return indices.items;
}
fn replace(a: A, text: []const u8, replacement: []const u8) Error![]const u8 {
    var pieces: Rows = .empty;
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |line| try pieces.append(a, line);
    return std.mem.join(a, replacement, pieces.items);
}
const Render = struct {
    a: A,
    lines: Rows = .empty,
    appendix: Rows = .empty,
    fn push(self: *Render, text: []const u8) Error!void {
        try self.lines.append(self.a, text);
    }
    fn fmt(self: Render, comptime format: []const u8, args: anytype) Error![]const u8 {
        return std.fmt.allocPrint(self.a, format, args);
    }
    fn clip(self: *Render, text: []const u8, limit: usize, label: []const u8) Error![]const u8 {
        const prefix = try uni.jsSlice(self.a, text, limit);
        if (!prefix.truncated) return text;
        try self.appendix.append(self.a, try self.fmt("## Full {s}\n\n{s}", .{ label, text }));
        return self.fmt("{s}\n\n[{s} truncated; use get_search_content findText or offset for the full text]", .{ prefix.text, label });
    }
    fn limited(self: *Render, title: []const u8, rows: []const []const u8, max: usize, marker: []const u8) Error!void {
        try self.push(try self.fmt("## {s}", .{title}));
        if (rows.len == 0) try self.push("none") else {
            for (rows[0..@min(rows.len, max)]) |row| try self.push(row);
            if (rows.len > max) try self.push(try self.fmt("[{d} of {d} {s} shown; use get_search_content offset or the gh command below for more]", .{ max, rows.len, marker }));
        }
        try self.push("");
    }
    fn names(self: Render, values: V) Error![]const u8 {
        var collected_names: Rows = .empty;
        for (try objects(self.a, values)) |entry| {
            const name = either(str(get(entry, "name")), either(str(get(entry, "login")), str(get(entry, "title"))));
            if (name.len != 0) try collected_names.append(self.a, name);
        }
        return if (collected_names.items.len == 0) "none" else std.mem.join(self.a, ", ", collected_names.items);
    }
    fn linked(self: Render, view: V, field: []const u8, closed_by: bool) Error![]const []const u8 {
        var rows: Rows = .empty;
        for (try objects(self.a, get(view, field))) |entry| {
            const base = try self.fmt("- #{s} {s}", .{ try num(self.a, get(entry, "number"), "?"), str(get(entry, "title")) });
            try rows.append(self.a, if (closed_by) try self.fmt("{s} ({s})", .{ base, str(get(entry, "url")) }) else base);
        }
        if (rows.items.len == 0 and yes(get(view, "linkedReferencesUnavailable"))) try rows.append(self.a, "Unavailable in this GitHub fetch path; use gh for linked references.");
        return rows.items;
    }
    fn checks(self: Render, view: V) Error![]const []const u8 {
        var rows: Rows = .empty;
        const check_values = try objects(self.a, get(view, "statusCheckRollup"));
        if (check_values.len == 0) {
            try rows.append(self.a, "No check rollup data available.");
            return rows.items;
        }
        var failures: usize = 0;
        var all: Rows = .empty;
        for (check_values) |check| {
            const name = either(str(get(check, "name")), either(str(get(check, "context")), either(str(get(check, "workflowName")), "check")));
            const state = either(str(get(check, "conclusion")), either(str(get(check, "status")), either(str(get(check, "state")), "unknown")));
            const row = try self.fmt("- {s}: {s}", .{ name, state });
            var passed = false;
            for ([_][]const u8{ "success", "neutral", "skipped", "completed" }) |suffix| if (std.ascii.endsWithIgnoreCase(row, suffix)) {
                passed = true;
            };
            if (!passed) failures += 1;
            try all.append(self.a, row);
        }
        try rows.append(self.a, if (failures == 0) "Rollup: no failing checks in shown data" else try self.fmt("Rollup: {d} non-passing checks in shown data", .{failures}));
        try rows.appendSlice(self.a, all.items[0..@min(all.items.len, 15)]);
        if (all.items.len > 15) try rows.append(self.a, try self.fmt("[15 of {d} checks shown]", .{all.items.len}));
        return rows.items;
    }
    fn reviews(self: *Render, view: V) Error![]const []const u8 {
        var authors: Rows = .empty;
        var latest: std.ArrayList(V) = .empty;
        for (try objects(self.a, get(view, "reviews"))) |review| {
            const who = author(coalesce(get(review, "author"), get(review, "user")));
            var at: ?usize = null;
            for (authors.items, 0..) |old, i| if (std.mem.eql(u8, old, who)) {
                at = i;
                break;
            };
            if (at) |i| latest.items[i] = review else {
                try authors.append(self.a, who);
                try latest.append(self.a, review);
            }
        }
        var rows: Rows = .empty;
        for (authors.items, latest.items) |who, review| {
            const body = try self.clip(str(get(review, "body")), 300, try self.fmt("review by {s}", .{who}));
            try rows.append(self.a, try self.fmt("- {s}: {s}{s}", .{ who, either(str(get(review, "state")), "COMMENTED"), if (body.len != 0) try self.fmt(" — {s}", .{try replace(self.a, body, " ")}) else "" }));
        }
        if (rows.items.len == 0 and yes(get(view, "reviewsUnavailable"))) try rows.append(self.a, "Unavailable in this GitHub fetch path; use gh for review verdicts.");
        return rows.items;
    }
    fn files(self: *Render, view: V) Error!void {
        try self.push("## Files");
        const files_list = try objects(self.a, get(view, "files"));
        const total = number(get(view, "changedFiles"));
        if (files_list.len == 0) {
            if (total != null and total.? > 0) try self.push(try self.fmt("[0 files shown from at least {s}; use get_search_content offset or the gh command below for more]", .{try ntext(self.a, total.?)})) else try self.push("none");
        } else {
            for (files_list[0..@min(files_list.len, 50)]) |file| try self.push(try self.fmt("- {s} (+{s}/−{s})", .{ either(str(get(file, "path")), either(str(get(file, "filename")), "file")), try num(self.a, get(file, "additions"), "0"), try num(self.a, get(file, "deletions"), "0") }));
            if (total != null and total.? > @as(f64, @floatFromInt(files_list.len))) try self.push(try self.fmt("[{d} files shown from at least {s}; use get_search_content offset or the gh command below for more]", .{ @min(files_list.len, 50), try ntext(self.a, total.?) })) else if (files_list.len > 50) try self.push(try self.fmt("[50 of {d} files shown; use get_search_content offset or the gh command below for more]", .{files_list.len}));
        }
        try self.push("");
    }
    fn commits(self: Render, view: V) Error![]const []const u8 {
        var rows: Rows = .empty;
        for (try objects(self.a, get(view, "commits"))) |commit| {
            const oid = try uni.jsSlice(self.a, either(str(get(commit, "oid")), str(get(commit, "sha"))), 7);
            const explicit = str(get(commit, "messageHeadline"));
            const message = str(get(get(commit, "commit"), "message"));
            const headline = if (explicit.len != 0) explicit else message[0 .. std.mem.indexOfScalar(u8, message, '\n') orelse message.len];
            try rows.append(self.a, js.trim(try self.fmt("- {s} {s}", .{ oid.text, headline })));
        }
        if (rows.items.len == 0 and yes(get(view, "commitsUnavailable"))) try rows.append(self.a, "Unavailable in this GitHub fetch path; use gh for commits.");
        return rows.items;
    }
    fn conversation(self: *Render, data: issue.RenderData, comments: []const V) Error!void {
        try self.push("## Conversation comments");
        const indices = try selected(self.a, comments, data.info.anchor, 15);
        for (indices) |index| {
            const comment = comments[index];
            const id = try commentId(self.a, comment);
            const label = try self.fmt("comment {s}", .{if (id.len != 0) id else try self.fmt("{d}", .{index + 1})});
            const body = try self.clip(str(get(comment, "body")), 700, label);
            try self.push(try self.fmt("- {s} at {s}{s}:\n  {s}", .{ author(coalesce(get(comment, "author"), get(comment, "user"))), either(str(get(comment, "createdAt")), str(get(comment, "created_at"))), if (try matches(self.a, data.info.anchor, comment)) " [anchored]" else "", try replace(self.a, body, "\n  ") }));
        }
        const total = number(get(data.view, "commentsCount"));
        var has_marker = false;
        if (total != null and total.? > @as(f64, @floatFromInt(comments.len))) {
            try self.push(try self.fmt("[{d} comments shown from at least {s}; use get_search_content findText or offset, or gh issue view -c]", .{ indices.len, try ntext(self.a, total.?) }));
            has_marker = true;
        } else if (comments.len > indices.len) {
            try self.push(try self.fmt("[{d} of {d} comments shown; use get_search_content findText or offset, or gh issue view -c]", .{ indices.len, comments.len }));
            has_marker = true;
        }
        const missing = yes(get(data.view, "anchorUnavailable")) and data.info.anchor != null and std.mem.startsWith(u8, data.info.anchor.?, "issuecomment-");
        if (missing) try self.push("[anchored comment unavailable for this issue or pull request]");
        if (indices.len == 0 and !has_marker and !missing) try self.push("none");
        try self.push("");
    }
    fn threads(self: *Render, data: issue.RenderData) Error!void {
        try self.push("## Review thread comments");
        const indices = try selected(self.a, data.threads, data.info.anchor, 30);
        if (data.unavailable) try self.push("Unavailable in this GitHub fetch path; use gh for review thread comments.") else {
            for (indices) |index| {
                const comment = data.threads[index];
                const id = try commentId(self.a, comment);
                const body = try self.clip(str(get(comment, "body")), 700, try self.fmt("review thread comment {s}", .{if (id.len != 0) id else try self.fmt("{d}", .{index + 1})}));
                const line = coalesce(if (number(get(comment, "line")) != null) get(comment, "line") else .null, coalesce(if (number(get(comment, "original_line")) != null) get(comment, "original_line") else .null, get(comment, "position")));
                try self.push(try self.fmt("- {s}:{s} — {s}{s} (resolution state unknown):\n  {s}", .{ either(str(get(comment, "path")), "unknown path"), try num(self.a, line, "?"), author(coalesce(get(comment, "user"), get(comment, "author"))), if (try matches(self.a, data.info.anchor, comment)) " [anchored]" else "", try replace(self.a, body, "\n  ") }));
            }
            const total = number(get(data.view, "reviewCommentsCount"));
            if (data.bounded) try self.push(try self.fmt("[{d} review thread comments shown from at least {d}; use get_search_content offset, or gh api repos/<owner>/<repo>/pulls/<number>/comments]", .{ indices.len, data.threads.len })) else if (total != null and total.? > @as(f64, @floatFromInt(data.threads.len))) try self.push(try self.fmt("[{d} review thread comments shown from at least {s}; use get_search_content offset, or gh api repos/<owner>/<repo>/pulls/<number>/comments]", .{ indices.len, try ntext(self.a, total.?) })) else if (data.threads.len > indices.len) try self.push(try self.fmt("[{d} of {d} review thread comments shown; use get_search_content offset, or gh api repos/<owner>/<repo>/pulls/<number>/comments]", .{ indices.len, data.threads.len }));
            if (indices.len == 0 and !data.bounded and !(total != null and total.? > 0) and !(yes(get(data.view, "anchorUnavailable")) and data.info.anchor != null and std.mem.startsWith(u8, data.info.anchor.?, "discussion_r"))) try self.push("none");
        }
        if (yes(get(data.view, "anchorUnavailable")) and data.info.anchor != null and std.mem.startsWith(u8, data.info.anchor.?, "discussion_r")) try self.push("[anchored review thread comment unavailable for this pull request]");
        try self.push("");
    }
};
pub fn render(a: A, data: issue.RenderData) Error!issue.Result {
    var r: Render = .{ .a = a };
    const v = data.view;
    const title = either(str(get(v, "title")), try r.fmt("{s}/{s}#{d}", .{ data.info.owner, data.info.repo, data.info.number }));
    const number_text = try num(a, get(v, "number"), try r.fmt("{d}", .{data.info.number}));
    const kind = @tagName(data.info.kind);
    const reason = str(get(v, "stateReason"));
    try r.push(try r.fmt("#{s} {s}", .{ number_text, title }));
    try r.push("");
    try r.push(try r.fmt("- type: {s}", .{kind}));
    try r.push(try r.fmt("- state: {s}{s}{s}", .{ either(str(get(v, "state")), "unknown"), if (yes(get(v, "isDraft"))) " draft" else "", if (reason.len != 0) try r.fmt(" ({s})", .{reason}) else "" }));
    try r.push(try r.fmt("- author: {s}", .{author(get(v, "author"))}));
    const comments = try objects(a, get(v, "comments"));
    if (data.info.kind == .pull) {
        const owner = author(get(v, "headRepositoryOwner"));
        const head_ref = str(get(v, "headRefName"));
        const head = if (!std.mem.eql(u8, owner, "unknown") and !std.mem.eql(u8, owner, data.info.owner)) try r.fmt("{s}:{s}", .{ owner, head_ref }) else head_ref;
        try r.push(try r.fmt("- branch: {s} ← {s}", .{ str(get(v, "baseRefName")), head }));
        try r.push(try r.fmt("- changes: +{s} −{s}, {s} files, {s}", .{ try num(a, get(v, "additions"), "0"), try num(a, get(v, "deletions"), "0"), try num(a, get(v, "changedFiles"), try r.fmt("{d}", .{(try objects(a, get(v, "files"))).len})), if (yes(get(v, "commitsUnavailable"))) "commits unavailable" else try r.fmt("{d} commits", .{(try objects(a, get(v, "commits"))).len}) }));
    } else try r.push(try r.fmt("- assignees: {s}", .{try r.names(get(v, "assignees"))}));
    try r.push(try r.fmt("- created: {s}", .{either(str(get(v, "createdAt")), "unknown")}));
    if (str(get(v, "mergedAt")).len != 0) try r.push(try r.fmt("- merged: {s}", .{str(get(v, "mergedAt"))}));
    if (str(get(v, "closedAt")).len != 0) try r.push(try r.fmt("- closed: {s}", .{str(get(v, "closedAt"))}));
    try r.push(try r.fmt("- labels: {s}", .{try r.names(get(v, "labels"))}));
    try r.push(try r.fmt("- milestone: {s}", .{either(str(get(get(v, "milestone"), "title")), "none")}));
    const comment_total = number(get(v, "commentsCount"));
    const thread_total = number(get(v, "reviewCommentsCount"));
    const comment_count = if (comment_total != null and comment_total.? > @as(f64, @floatFromInt(comments.len))) try r.fmt("at least {s}", .{try ntext(a, comment_total.?)}) else if (comments.len != 0) try r.fmt("{d}", .{comments.len}) else try num(a, get(v, "commentsCount"), "0");
    const thread_count = if (data.unavailable) "unavailable" else if (data.bounded) try r.fmt("at least {d}", .{data.threads.len}) else if (thread_total != null and thread_total.? > @as(f64, @floatFromInt(data.threads.len))) try r.fmt("at least {s}", .{try ntext(a, thread_total.?)}) else if (data.threads.len != 0) try r.fmt("{d}", .{data.threads.len}) else try num(a, get(v, "reviewCommentsCount"), "0");
    try r.push(try r.fmt("- comments: {s}; review threads: {s}", .{ comment_count, thread_count }));
    if (data.info.anchor) |anchor| try r.push(try r.fmt("- requested anchor: #{s}", .{anchor}));
    try r.push("");
    try r.push("## Body");
    try r.push(try r.clip(either(str(get(v, "body")), "(empty)"), 4000, "body"));
    try r.push("");
    if (data.info.kind == .pull) {
        try r.push("## Checks");
        for (try r.checks(v)) |row| try r.push(row);
        try r.push("");
        try r.limited("Review verdicts", try r.reviews(v), 10, "review verdicts");
        try r.limited("Linked references", try r.linked(v, "closingIssuesReferences", false), 20, "linked references");
        try r.files(v);
        try r.limited("Commits", try r.commits(v), 20, "commits");
    } else try r.limited("Closed by pull requests", try r.linked(v, "closedByPullRequestsReferences", true), 20, "pull requests");
    try r.conversation(data, comments);
    if (data.info.kind == .pull) try r.threads(data);
    if (data.notes.len != 0) {
        try r.push("## Availability notes");
        for (data.notes) |note| try r.push(try r.fmt("- {s}", .{note}));
        try r.push("");
    }
    if (r.appendix.items.len != 0) {
        try r.push("## Appendix");
        try r.lines.appendSlice(a, r.appendix.items);
        try r.push("");
    }
    try r.push("## Escalation commands");
    try r.push(if (data.info.kind == .pull) try r.fmt("- Full view: `gh pr view {d} --repo {s}/{s}`", .{ data.info.number, data.info.owner, data.info.repo }) else try r.fmt("- Full view: `gh issue view {d} --repo {s}/{s} -c`", .{ data.info.number, data.info.owner, data.info.repo }));
    if (data.info.kind == .pull) try r.push(try r.fmt("- Complete diff: `gh pr diff {d} --repo {s}/{s}`", .{ data.info.number, data.info.owner, data.info.repo }));
    try r.push("- Stored full document: use `get_search_content` with `offset` or `findText`.");
    const full = try std.mem.join(a, "\n", r.lines.items);
    const prefix = try uni.jsSlice(a, full, 150000);
    return .{ .title = try r.fmt("{s}/{s} {s} #{d}: {s}", .{ data.info.owner, data.info.repo, kind, data.info.number, title }), .content = if (prefix.truncated) try r.fmt("{s}\n\n[GitHub document truncated at 150000 chars; use the gh escalation commands for complete data]", .{prefix.text}) else full };
}
