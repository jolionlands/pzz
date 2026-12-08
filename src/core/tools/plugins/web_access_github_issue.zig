//! github-issue-pr.ts, pi-web-access@0.33.0. Source SHA256
//! 6c902662f16f36867bb36a56c451fd4a32920f8d1851392f19f3e88f60cf717d.
const std = @import("std");
const iog = @import("iog");
const plugin = @import("../plugin.zig");
const github = @import("web_access_github.zig");
const api = @import("web_access_github_api.zig");
const whatwg = @import("../../whatwg_url.zig");
const uni = @import("web_access_unicode.zig");
const providers = @import("web_access_search.zig");
const renderer = @import("web_access_github_issue_render.zig");
const pi_json = @import("../../session/pi_json.zig");
const A = std.mem.Allocator;
const V = std.json.Value;
const get = renderer.get;
const str = renderer.str;
pub const Info = struct { owner: []const u8, repo: []const u8, kind: enum { pull, issue }, number: u64, anchor: ?[]const u8 = null };
pub const Result = struct { title: []const u8, content: []const u8, message: ?[]const u8 = null, status: u16 = 0 };
pub const Outcome = union(enum) { skipped, page: Result };
pub const RenderData = struct {
    url: []const u8,
    info: Info,
    view: V,
    threads: []const V = &.{},
    bounded: bool = false,
    unavailable: bool = false,
    notes: []const []const u8 = &.{},
};
pub fn render(a: A, data: RenderData) renderer.Error!Result {
    return renderer.render(a, data);
}
fn digits(s: []const u8) bool {
    if (s.len == 0) return false;
    for (s) |c| if (!std.ascii.isDigit(c)) return false;
    return true;
}
pub fn parse(a: A, raw: []const u8) A.Error!?Info {
    const url = whatwg.parse(a, raw) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return null,
    };
    if (!std.mem.eql(u8, url.hostname(), "github.com") and !std.mem.eql(u8, url.hostname(), "www.github.com")) return null;
    const parts = if (url.path == .list) url.path.list else return null;
    var segments: std.ArrayList([]const u8) = .empty;
    for (parts) |part| if (part.len != 0) {
        try segments.append(a, try github.decodeSegment(a, part) orelse return null);
    };
    const s = segments.items;
    if (s.len < 4) return null;
    const repo = if (std.mem.endsWith(u8, s[1], ".git")) s[1][0 .. s[1].len - 4] else s[1];
    if (!github.validOwner(s[0]) or !github.validRepo(repo)) return null;
    const pull = std.ascii.eqlIgnoreCase(s[2], "pull");
    if (!pull and !std.ascii.eqlIgnoreCase(s[2], "issues")) return null;
    if (s.len > 4) {
        if (!pull) return null;
        var allowed = false;
        for ([_][]const u8{ "files", "commits", "checks", "conversation" }) |name| if (std.ascii.eqlIgnoreCase(s[4], name)) {
            allowed = true;
        };
        if (!allowed) return null;
    }
    if (!digits(s[3])) return null;
    const number = std.fmt.parseInt(u64, s[3], 10) catch return null;
    if (number == 0 or number > 9007199254740991) return null;
    var anchor: ?[]const u8 = null;
    if (url.fragment) |fragment| if (anchorId(fragment, "issuecomment") != null or (pull and anchorId(fragment, "discussion_r") != null)) {
        anchor = fragment;
    };
    return .{ .owner = s[0], .repo = repo, .kind = if (pull) .pull else .issue, .number = number, .anchor = anchor };
}
fn anchorId(anchor: ?[]const u8, prefix: []const u8) ?[]const u8 {
    const value = anchor orelse return null;
    const separator: usize = if (std.mem.eql(u8, prefix, "issuecomment")) 1 else 0;
    const at = prefix.len + separator;
    if (value.len <= at or !std.ascii.eqlIgnoreCase(value[0..prefix.len], prefix)) return null;
    if (separator != 0 and value[prefix.len] != '-') return null;
    return if (digits(value[at..])) value[at..] else null;
}
fn hasId(a: A, comments: []const V, id: []const u8) renderer.Error!bool {
    for (comments) |comment| if (std.mem.eql(u8, try renderer.commentId(a, comment), id)) return true;
    return false;
}
fn belongs(a: A, comment: V, id: []const u8, info: Info, pull: bool) renderer.Error!bool {
    if (!std.mem.eql(u8, try renderer.commentId(a, comment), id)) return false;
    const value = str(get(comment, if (pull) "pull_request_url" else "issue_url"));
    const url = whatwg.parse(a, value) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return false,
    };
    if (!std.mem.eql(u8, url.scheme, "https") or !std.mem.eql(u8, url.hostname(), "api.github.com") or url.path != .list) return false;
    const path = try std.fmt.allocPrint(a, "/{s}", .{try std.mem.join(a, "/", url.path.list)});
    const expected = try std.fmt.allocPrint(a, "/repos/{s}/{s}/{s}/{d}", .{ info.owner, info.repo, if (pull) "pulls" else "issues", info.number });
    return std.ascii.eqlIgnoreCase(path, expected);
}
const Loaded = union(enum) { enabled: bool, failed: []const u8 };
fn config(ctx: *const plugin.Ctx, a: A, cache: *github.Cache) A.Error!Loaded {
    if (cache.issue_enabled) |enabled| return .{ .enabled = enabled };
    const path = try providers.configPath(a, ctx.env);
    const file = iog.openFile(iog.cwd(), path, .{}) catch |err| switch (err) {
        error.FileNotFound => {
            cache.issue_enabled = true;
            return .{ .enabled = true };
        },
        else => return .{ .failed = try std.fmt.allocPrint(a, "Failed to parse {s}: {s}", .{ path, @errorName(err) }) },
    };
    defer iog.close(file);
    const bytes = iog.readFileAllocHandle(a, file, std.math.maxInt(usize)) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return .{ .failed = try std.fmt.allocPrint(a, "Failed to parse {s}: {s}", .{ path, @errorName(err) }) },
    };
    const decoded = try uni.jsDecodeUtf8(a, bytes);
    const root = pi_json.parseLeaky(a, decoded, jsonLimits(decoded)) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return .{ .failed = try std.fmt.allocPrint(a, "Failed to parse {s}: {s}", .{ path, @errorName(err) }) },
    };
    var enabled = true;
    if (root == .object) if (root.object.get("githubPrIssue")) |value| {
        if (value != .object) return .{ .failed = try std.fmt.allocPrint(a, "githubPrIssue in {s} must be an object", .{path}) };
        const flag = get(value, "enabled");
        if (flag == .bool) enabled = flag.bool;
    };
    cache.issue_enabled = enabled;
    return .{ .enabled = enabled };
}
const pr_fields = "title,number,state,isDraft,author,baseRefName,headRefName,headRepositoryOwner,createdAt,mergedAt,closedAt,labels,milestone,additions,deletions,changedFiles,files,commits,reviews,statusCheckRollup,comments,body,closingIssuesReferences,url";
const pr_core = "title,number,state,isDraft,author,baseRefName,headRefName,headRepositoryOwner,createdAt,mergedAt,closedAt,labels,milestone,additions,deletions,changedFiles,files,commits,reviews,comments,body,url";
const issue_fields = "title,number,state,stateReason,author,createdAt,closedAt,labels,assignees,milestone,comments,body,closedByPullRequestsReferences,url";
const issue_core = "title,number,state,author,createdAt,closedAt,labels,assignees,milestone,comments,body,url";
const Error = renderer.Error || error{ RequestUnsupported, SnapshotUnavailable, JsonLimit, JsonNumber };
const Command = struct { ok: bool, stdout: []const u8 = "", stderr: []const u8 = "", cause: []const u8 = "" };
fn run(ctx: *const plugin.Ctx, a: A, argv: []const []const u8, deadline: i64) Error!Command {
    if (ctx.canceled()) return .{ .ok = false };
    var env = ctx.env.snapshot(a) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.SnapshotUnavailable,
    };
    defer env.deinit();
    try env.put("GH_PROMPT_DISABLED", "1");
    try env.put("GIT_TERMINAL_PROMPT", "0");
    const remaining: u64 = @intCast(@max(1, @min(10000, deadline - iog.unixMilli())));
    const result = ctx.proc.request(a, .{ .argv = argv, .env_map = &env, .timeout_ms = remaining, .stdout_limit = 10 * 1024 * 1024, .stderr_limit = 10 * 1024 * 1024, .cancel = ctx.cancel }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.RequestUnsupported => return error.RequestUnsupported,
        else => return .{ .ok = false, .cause = @errorName(err) },
    };
    defer result.deinit(a);
    return .{ .ok = result.code == 0 and !ctx.canceled(), .stdout = try uni.jsDecodeUtf8(a, result.stdout), .stderr = try uni.jsDecodeUtf8(a, result.stderr) };
}
// Lossless session JSON preserves UTF-16 units; adapt numeric lexemes to the
// binary64 Values returned by Node JSON.parse before source render helpers run.
// The depth/work guard is explicit and cannot be treated as a failed gh route.
fn jsonLimits(data: []const u8) @import("../../pi_stream_json.zig").Limits {
    return .{ .max_bytes = data.len, .max_nodes = data.len +| 1, .max_depth = 128, .max_work_bytes = data.len *| 16 +| 1024 };
}
fn jsonNumbers(value: *V) error{JsonNumber}!void {
    switch (value.*) {
        .number_string => |lexeme| value.* = .{ .float = std.fmt.parseFloat(f64, lexeme) catch return error.JsonNumber },
        .array => |*list| for (list.items) |*child| {
            try jsonNumbers(child);
        },
        .object => |*map| for (map.values()) |*child| {
            try jsonNumbers(child);
        },
        else => {},
    }
}
fn json(a: A, data: []const u8) Error!?V {
    var value = pi_json.parseLeaky(a, data, jsonLimits(data)) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.LimitExceeded => return error.JsonLimit,
        else => return null,
    };
    try jsonNumbers(&value);
    return value;
}
const Viewed = struct { view: V, notes: []const []const u8 };
fn view(ctx: *const plugin.Ctx, a: A, info: Info, deadline: i64) Error!?Viewed {
    const repo = try std.fmt.allocPrint(a, "{s}/{s}", .{ info.owner, info.repo });
    const number_text = try std.fmt.allocPrint(a, "{d}", .{info.number});
    const kind = if (info.kind == .pull) "pr" else "issue";
    var result = try run(ctx, a, &.{ "gh", kind, "view", number_text, "--repo", repo, "--json", if (info.kind == .pull) pr_fields else issue_fields }, deadline);
    var retry = false;
    var notes: std.ArrayList([]const u8) = .empty;
    if (!result.ok) {
        const message = try std.ascii.allocLowerString(a, try std.fmt.allocPrint(a, "{s}\n{s}", .{ result.stderr, result.cause }));
        if (std.mem.indexOf(u8, message, "unknown field") != null or std.mem.indexOf(u8, message, "unknown json field") != null or std.mem.indexOf(u8, message, "unknownfield") != null) {
            result = try run(ctx, a, &.{ "gh", kind, "view", number_text, "--repo", repo, "--json", if (info.kind == .pull) pr_core else issue_core }, deadline);
            try notes.append(a, "Some GitHub fields were unavailable from this gh version; retried with the core field set.");
            retry = true;
        }
    }
    if (!result.ok) return null;
    var value = try json(a, result.stdout) orelse return null;
    if (value != .object) return null;
    if (retry) try value.object.put(a, "linkedReferencesUnavailable", .{ .bool = true });
    return .{ .view = value, .notes = notes.items };
}
const Threads = struct { comments: []const V = &.{}, bounded: bool = false, unavailable: bool = false, anchor_unavailable: bool = false, note: ?[]const u8 = null };
fn reviewThreads(ctx: *const plugin.Ctx, a: A, info: Info, deadline: i64) Error!Threads {
    if (info.kind != .pull) return .{};
    var comments: std.ArrayList(V) = .empty;
    var bounded = false;
    var failed = false;
    for (1..4) |page| {
        const path = try std.fmt.allocPrint(a, "repos/{s}/{s}/pulls/{d}/comments?per_page=100&page={d}", .{ info.owner, info.repo, info.number, page });
        const result = try run(ctx, a, &.{ "gh", "api", path }, deadline);
        if (!result.ok) {
            failed = true;
            break;
        }
        const values = try json(a, result.stdout) orelse {
            failed = true;
            break;
        };
        if (values != .array or values.array.items.len == 0) break;
        try comments.appendSlice(a, try renderer.objects(a, values));
        if (values.array.items.len < 100) break;
        if (page == 3) bounded = true;
    }
    var out: Threads = .{};
    if (anchorId(info.anchor, "discussion_r")) |id| if (!try hasId(a, comments.items, id)) {
        const path = try std.fmt.allocPrint(a, "repos/{s}/{s}/pulls/comments/{s}", .{ info.owner, info.repo, id });
        const result = try run(ctx, a, &.{ "gh", "api", path }, deadline);
        if (result.ok) {
            if (try json(a, result.stdout)) |comment| {
                if (comment == .object and try belongs(a, comment, id, info, true)) try comments.append(a, comment) else out.anchor_unavailable = true;
            } else out.note = "Anchored review thread comment unavailable from gh.";
        } else out.anchor_unavailable = true;
    };
    out.comments = comments.items;
    out.bounded = bounded or (failed and comments.items.len > 0);
    out.unavailable = failed and comments.items.len == 0;
    return out;
}
const Rest = struct { value: V, status: u16, remaining: ?[]const u8 = null, reset: ?[]const u8 = null, failure: ?[]const u8 = null };
fn restHead(_: ?*anyopaque, head: plugin.Http.Head) plugin.Http.BodyAction {
    return if (head.status >= 200 and head.status <= 299) .read else .skip;
}
fn rest(ctx: *const plugin.Ctx, a: A, url: []const u8) Error!Rest {
    const http = ctx.http orelse return .{ .value = .null, .status = 0, .failure = "fetch failed" };
    const reply = try http.fetch(a, .{ .url = url, .headers = &.{ .{ .name = "Accept", .value = "application/vnd.github+json" }, .{ .name = "User-Agent", .value = "pi-web-access" } }, .max_redirects = 5, .max_body = std.math.maxInt(usize) / 2, .head_policy = .{ .check = restHead } }, ctx.cancel);
    defer reply.deinit(a);
    return switch (reply) {
        .failed => |failure| .{ .value = .null, .status = 0, .failure = try a.dupe(u8, failure.message) },
        .response => |response| blk: {
            var result: Rest = .{ .value = .null, .status = response.status };
            if (response.header("x-ratelimit-remaining")) |value| result.remaining = try a.dupe(u8, value);
            if (response.header("x-ratelimit-reset")) |value| result.reset = try a.dupe(u8, value);
            if (response.status >= 200 and response.status <= 299) {
                if (response.body_state != .complete) {
                    result.failure = "terminated";
                    break :blk result;
                }
                const bytes = if (std.mem.startsWith(u8, response.body, "\xef\xbb\xbf")) response.body[3..] else response.body;
                result.value = try json(a, try uni.jsDecodeUtf8(a, bytes)) orelse {
                    result.failure = "Invalid JSON response";
                    break :blk result;
                };
            }
            break :blk result;
        },
    };
}
fn rate(a: A, info: Info, response: Rest) A.Error!?Result {
    if (response.status != 403 or response.remaining == null or !std.mem.eql(u8, response.remaining.?, "0")) return null;
    const note = if (response.reset) |value| if (value.len != 0) try std.fmt.allocPrint(a, " Rate limit resets at Unix time {s}.", .{value}) else "" else "";
    return .{ .title = try std.fmt.allocPrint(a, "{s}/{s}#{d}", .{ info.owner, info.repo, info.number }), .content = try std.fmt.allocPrint(a, "GitHub API rate limit reached for {s}/{s} {s} #{d}.{s}\n\nAuthenticate the gh CLI and retry:\n\n`gh auth login`\n\nThen fetch this URL again.", .{ info.owner, info.repo, @tagName(info.kind), info.number, note }), .message = "GitHub API rate limit reached; authenticate gh to fetch this PR or issue.", .status = response.status };
}
fn restError(a: A, info: Info, message: []const u8) A.Error!Outcome {
    if (std.mem.indexOf(u8, try std.ascii.allocLowerString(a, message), "abort") != null) return .{ .page = .{ .title = "", .content = "", .message = "Aborted" } };
    return .{ .page = .{ .title = try std.fmt.allocPrint(a, "{s}/{s}#{d}", .{ info.owner, info.repo, info.number }), .content = message, .message = try std.fmt.allocPrint(a, "GitHub REST fallback failed: {s}", .{message}) } };
}
fn mapRest(a: A, info: Info, source: V) A.Error!V {
    var mapped: V = .{ .object = .empty };
    const strings = .{ .{ "title", "title" }, .{ "state", "state" }, .{ "state_reason", "stateReason" }, .{ "created_at", "createdAt" }, .{ "merged_at", "mergedAt" }, .{ "closed_at", "closedAt" }, .{ "body", "body" }, .{ "html_url", "url" } };
    inline for (strings) |pair| try mapped.object.put(a, pair[1], .{ .string = str(get(source, pair[0])) });
    try mapped.object.put(a, "number", if (renderer.number(get(source, "number")) != null) get(source, "number") else .{ .integer = @intCast(info.number) });
    const draft = get(source, "draft");
    const truthy = switch (draft) {
        .null => false,
        .bool => |b| b,
        .string => |s| s.len != 0,
        .integer => |n| n != 0,
        .float => |n| n != 0 and !std.math.isNan(n),
        else => true,
    };
    try mapped.object.put(a, "isDraft", .{ .bool = truthy });
    var author: V = .{ .object = .empty };
    try author.object.put(a, "login", .{ .string = str(get(get(source, "user"), "login")) });
    try mapped.object.put(a, "author", author);
    try mapped.object.put(a, "baseRefName", .{ .string = str(get(get(source, "base"), "ref")) });
    try mapped.object.put(a, "headRefName", .{ .string = str(get(get(source, "head"), "ref")) });
    var owner: V = .{ .object = .empty };
    try owner.object.put(a, "login", .{ .string = str(get(get(get(get(source, "head"), "repo"), "owner"), "login")) });
    try mapped.object.put(a, "headRepositoryOwner", owner);
    inline for (.{ "labels", "assignees", "milestone", "additions", "deletions" }) |key| try mapped.object.put(a, key, get(source, key));
    try mapped.object.put(a, "changedFiles", get(source, "changed_files"));
    try mapped.object.put(a, "commentsCount", get(source, "comments"));
    try mapped.object.put(a, "reviewCommentsCount", get(source, "review_comments"));
    try mapped.object.put(a, "linkedReferencesUnavailable", .{ .bool = true });
    return mapped;
}
const RestOutcome = union(enum) { skipped, page: Result, data: RenderData };
fn restDataError(a: A, info: Info, message: []const u8) A.Error!RestOutcome {
    return .{ .page = (try restError(a, info, message)).page };
}
fn fallbackData(ctx: *const plugin.Ctx, a: A, url: []const u8, info: Info) Error!RestOutcome {
    const base = try std.fmt.allocPrint(a, "https://api.github.com/repos/{s}/{s}", .{ info.owner, info.repo });
    const main = try rest(ctx, a, try std.fmt.allocPrint(a, "{s}/{s}/{d}", .{ base, if (info.kind == .pull) "pulls" else "issues", info.number }));
    if (main.failure) |message| return restDataError(a, info, message);
    if (try rate(a, info, main)) |limited| return .{ .page = limited };
    if (main.status < 200 or main.status > 299) return .skipped;
    var value = try mapRest(a, info, main.value);
    const response = try rest(ctx, a, try std.fmt.allocPrint(a, "{s}/issues/{d}/comments?per_page=50", .{ base, info.number }));
    if (response.failure) |message| return restDataError(a, info, message);
    if (try rate(a, info, response)) |limited| return .{ .page = limited };
    var comments: std.ArrayList(V) = .empty;
    if (response.status >= 200 and response.status <= 299) try comments.appendSlice(a, try renderer.objects(a, response.value));
    if (anchorId(info.anchor, "issuecomment")) |id| if (!try hasId(a, comments.items, id)) {
        const anchored = try rest(ctx, a, try std.fmt.allocPrint(a, "{s}/issues/comments/{s}", .{ base, id }));
        if (anchored.failure) |message| return restDataError(a, info, message);
        if (try rate(a, info, anchored)) |limited| return .{ .page = limited };
        if (anchored.status >= 200 and anchored.status <= 299 and anchored.value == .object and try belongs(a, anchored.value, id, info, false)) try comments.append(a, anchored.value) else try value.object.put(a, "anchorUnavailable", .{ .bool = true });
    };
    try value.object.put(a, "comments", .{ .array = comments.toManaged(a) });
    var threads: std.ArrayList(V) = .empty;
    if (info.kind == .pull) {
        try value.object.put(a, "reviewsUnavailable", .{ .bool = true });
        try value.object.put(a, "commitsUnavailable", .{ .bool = true });
        const files = try rest(ctx, a, try std.fmt.allocPrint(a, "{s}/pulls/{d}/files?per_page=50", .{ base, info.number }));
        if (files.failure) |message| return restDataError(a, info, message);
        if (try rate(a, info, files)) |limited| return .{ .page = limited };
        if (files.status >= 200 and files.status <= 299 and files.value == .array) try value.object.put(a, "files", files.value);
        const reviews = try rest(ctx, a, try std.fmt.allocPrint(a, "{s}/pulls/{d}/comments?per_page=50", .{ base, info.number }));
        if (reviews.failure) |message| return restDataError(a, info, message);
        if (try rate(a, info, reviews)) |limited| return .{ .page = limited };
        if (reviews.status >= 200 and reviews.status <= 299) try threads.appendSlice(a, try renderer.objects(a, reviews.value));
        if (anchorId(info.anchor, "discussion_r")) |id| if (!try hasId(a, threads.items, id)) {
            const anchored = try rest(ctx, a, try std.fmt.allocPrint(a, "{s}/pulls/comments/{s}", .{ base, id }));
            if (anchored.failure) |message| return restDataError(a, info, message);
            if (try rate(a, info, anchored)) |limited| return .{ .page = limited };
            if (anchored.status >= 200 and anchored.status <= 299 and anchored.value == .object and try belongs(a, anchored.value, id, info, true)) try threads.append(a, anchored.value) else try value.object.put(a, "anchorUnavailable", .{ .bool = true });
        };
    }
    if (ctx.canceled()) return .{ .page = .{ .title = "", .content = "", .message = "Aborted" } };
    return .{ .data = .{ .url = url, .info = info, .view = value, .threads = threads.items, .notes = &.{if (info.kind == .pull) "Checks unavailable in REST fallback; install or authenticate gh for check status." else "REST fallback used; gh fields unavailable."} } };
}
fn fallback(ctx: *const plugin.Ctx, a: A, url: []const u8, info: Info) Error!Outcome {
    // The pin catches errors while building REST data, then renders outside
    // that catch. A renderer TypeError must reach extract.ts's HTTP fallback.
    const result = fallbackData(ctx, a, url, info) catch |err| switch (err) {
        error.CannotConvertToPrimitive => return restError(a, info, "Cannot convert object to primitive value"),
        else => return err,
    };
    return switch (result) {
        .skipped => .skipped,
        .page => |page| .{ .page = page },
        .data => |data| .{ .page = try render(a, data) },
    };
}
fn extractImpl(ctx: *const plugin.Ctx, a: A, url: []const u8, cache: *github.Cache) Error!Outcome {
    const info = try parse(a, url) orelse return .skipped;
    cache.mutex.lockUncancelable(iog.get());
    defer cache.mutex.unlock(iog.get());
    switch (try config(ctx, a, cache)) {
        .enabled => |enabled| if (!enabled) return .skipped,
        .failed => |message| return .{ .page = .{ .title = "", .content = "", .message = message } },
    }
    if (ctx.canceled()) return .{ .page = .{ .title = "", .content = "", .message = "Aborted" } };
    const available = try api.available(ctx, a, cache);
    if (ctx.canceled()) return .{ .page = .{ .title = "", .content = "", .message = "Aborted" } };
    if (available) {
        const deadline = iog.unixMilli() + 20000;
        const viewed_result = try view(ctx, a, info, deadline);
        if (ctx.canceled()) return .{ .page = .{ .title = "", .content = "", .message = "Aborted" } };
        if (viewed_result) |viewed| {
            const threads = try reviewThreads(ctx, a, info, deadline);
            if (ctx.canceled()) return .{ .page = .{ .title = "", .content = "", .message = "Aborted" } };
            var value = viewed.view;
            if (threads.anchor_unavailable) try value.object.put(a, "anchorUnavailable", .{ .bool = true });
            var notes: std.ArrayList([]const u8) = .empty;
            try notes.appendSlice(a, viewed.notes);
            if (threads.note) |note| try notes.append(a, note);
            return .{ .page = try render(a, .{ .url = url, .info = info, .view = value, .threads = threads.comments, .bounded = threads.bounded, .unavailable = threads.unavailable, .notes = notes.items }) };
        }
    } else if (!cache.gh_hint_shown) {
        std.debug.print("[pi-web-access] Install `gh` CLI for better GitHub repo access including private repos.\n", .{});
        cache.gh_hint_shown = true;
    }
    const result = try fallback(ctx, a, url, info);
    if (ctx.canceled()) return .{ .page = .{ .title = "", .content = "", .message = "Aborted" } };
    return result;
}
pub const ExtractError = A.Error || error{CannotConvertToPrimitive};
pub fn extract(ctx: *const plugin.Ctx, a: A, url: []const u8, cache: *github.Cache) ExtractError!Outcome {
    return extractImpl(ctx, a, url, cache) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.CannotConvertToPrimitive => return error.CannotConvertToPrimitive,
        error.CoercionLimit => .{ .page = .{ .title = "", .content = "", .message = "GitHub ID conversion exceeds native limits" } },
        error.InvalidIdValue => .{ .page = .{ .title = "", .content = "", .message = "GitHub ID conversion received an invalid native value" } },
        error.JsonLimit => .{ .page = .{ .title = "", .content = "", .message = "GitHub JSON response exceeds native parsing limits" } },
        error.JsonNumber => .{ .page = .{ .title = "", .content = "", .message = "GitHub JSON number cannot be represented as binary64" } },
        error.RequestUnsupported => .{ .page = .{ .title = "", .content = "", .message = "GitHub extraction requires the native process request capability" } },
        error.SnapshotUnavailable => .{ .page = .{ .title = "", .content = "", .message = "GitHub extraction requires the native environment snapshot capability" } },
    };
}
