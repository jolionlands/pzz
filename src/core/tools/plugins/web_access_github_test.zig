//! Source-backed GitHub dispatch/API regressions, pi-web-access@0.33.0.
const std = @import("std");
const oh = @import("ohsnap"){};
const iog = @import("iog");
const plugin = @import("../plugin.zig");
const proc_mod = @import("../pi_proc.zig");
const tools = @import("../../tools.zig");
const fetch = @import("web_access_fetch.zig");
const Store = @import("web_access.zig").Store;
const github = @import("web_access_github.zig");
comptime {
    _ = @import("web_access_unicode.zig");
}

const public_sha = "0123456789abcdef0123456789abcdef01234567";
const PublicProc = struct {
    calls: usize = 0,
    clone_calls: usize = 0,
    policy_ok: bool = true,
    file_path_ok: bool = false,

    fn runner(self: *PublicProc) proc_mod.Runner {
        return .{ .ctx = self, .run_fn = forbiddenRun, .request_fn = request };
    }
    fn forbiddenRun(_: ?*anyopaque, _: std.mem.Allocator, _: []const []const u8) proc_mod.RunError!proc_mod.RunResult {
        return error.SpawnFailed;
    }
    fn result(alloc: std.mem.Allocator, stdout: []const u8, code: i32) proc_mod.RequestError!proc_mod.RunResult {
        const out = try alloc.dupe(u8, stdout);
        errdefer alloc.free(out);
        return .{ .stdout = out, .stderr = try alloc.dupe(u8, ""), .code = code };
    }
    fn request(raw: ?*anyopaque, alloc: std.mem.Allocator, req: proc_mod.Request) proc_mod.RequestError!proc_mod.RunResult {
        const self: *PublicProc = @ptrCast(@alignCast(raw.?));
        self.calls += 1;
        const argv = req.argv;
        if (argv.len == 2 and std.mem.eql(u8, argv[0], "gh") and std.mem.eql(u8, argv[1], "--version")) {
            self.policy_ok = self.policy_ok and req.timeout_ms == 5000;
            return result(alloc, "gh version public-fixture", 0);
        }
        if (argv.len != 5 or !std.mem.eql(u8, argv[0], "gh") or !std.mem.eql(u8, argv[1], "api") or !std.mem.eql(u8, argv[3], "--jq")) {
            self.clone_calls += 1;
            return result(alloc, "", 1);
        }
        self.policy_ok = self.policy_ok and req.env_map == null;
        if (std.mem.eql(u8, argv[2], "repos/public-owner/public-repo")) {
            self.policy_ok = self.policy_ok and req.timeout_ms == 10_000;
            if (std.mem.eql(u8, argv[4], ".size")) return result(alloc, "2048\n", 0);
            if (std.mem.eql(u8, argv[4], ".default_branch")) return result(alloc, "main\n", 0);
        }
        if (std.mem.eql(u8, argv[2], "repos/public-owner/public-repo/git/trees/main?recursive=1")) {
            self.policy_ok = self.policy_ok and req.timeout_ms == 15_000 and req.stdout_limit == 5 * 1024 * 1024;
            return result(alloc, "README.md\nsrc/main.zig\n", 0);
        }
        if (std.mem.eql(u8, argv[2], "repos/public-owner/public-repo/readme?ref=main")) {
            self.policy_ok = self.policy_ok and req.timeout_ms == 10_000;
            return result(alloc, "IyBQdWJsaWMgcmVwbw==\n", 0);
        }
        if (std.mem.eql(u8, argv[2], "repos/public-owner/public-repo/contents/docs/hello world.md?ref=" ++ public_sha)) {
            self.file_path_ok = true;
            self.policy_ok = self.policy_ok and req.timeout_ms == 10_000 and req.stdout_limit == 2 * 1024 * 1024;
            return result(alloc, "UHVibGljIGhlbGxvLg==\n", 0);
        }
        self.policy_ok = false;
        return result(alloc, "", 1);
    }
};

const PublicHttp = struct {
    const Bind = plugin.Http.Bind(PublicHttp, request);
    http: plugin.Http = .{ .vt = &Bind.vt },
    calls: usize = 0,
    body: []const u8 = "public ordinary page",
    mime: []const u8 = "text/plain",

    fn request(self: *PublicHttp, alloc: std.mem.Allocator, _: plugin.Http.Request, _: ?*tools.CancelSrc) error{OutOfMemory}!plugin.Http.Reply {
        self.calls += 1;
        const ct = try alloc.dupe(u8, self.mime);
        errdefer alloc.free(ct);
        return .{ .response = .{ .status = 200, .final_url = null, .content_type = ct, .body = try alloc.dupe(u8, self.body) } };
    }
};

fn publicEnv(alloc: std.mem.Allocator, dir: anytype) !plugin.WindowsEnv {
    const root = try iog.realpathAlloc(alloc, dir, ".");
    const config = try std.json.Stringify.valueAlloc(alloc, .{ .githubClone = .{ .maxRepoSizeMB = 1, .clonePath = root }, .pdf = .{ .provider = "unpdf" } }, .{});
    try iog.writeFile(dir, "web-search.json", config);
    const entries = try alloc.alloc(plugin.WindowsEnv.Entry, 2);
    entries[0] = .{ .key = "PI_CODING_AGENT_DIR", .value = root };
    entries[1] = .{ .key = "TMPDIR", .value = root };
    return .{ .entries = entries };
}

// github-extract.ts:935-959 selects the API-only path for an oversized repo.
test "P23-GH oversized repository reads source tree and readme through gh API" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var env = try publicEnv(a, tmp.dir);
    var child: PublicProc = .{};
    const ctx: plugin.Ctx = .{ .alloc = a, .env = env.env(), .proc = child.runner() };
    const page = try fetch.extract(&ctx, a, "https://github.com/public-owner/public-repo", .{});
    defer page.deinit(a);
    try std.testing.expect(page.@"error" == null);
    try std.testing.expect(child.policy_ok);
    try std.testing.expectEqual(@as(usize, 0), child.clone_calls);
    try oh.snap(@src(),
        \\[]u8
        \\  "Note: Repository is 2MB (threshold: 1MB). Showing API-fetched content instead of full clone. Ask the user if they'd like to clone the full repo -- if yes, call fetch_content again with the same URL and add forceClone: true to the params.
        \\
        \\## Structure
        \\README.md
        \\src/main.zig
        \\
        \\## README.md
        \\# Public repo
        \\
        \\This is an API-only view. Clone the repo or use `read`/`bash` for deeper exploration."
    ).expectEqual(page.content);
}

// Full lowercase forty-hex refs use API content, never a branch clone.
test "P23-GH immutable blob route decodes the path and preserves the source API note" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var env = try publicEnv(a, tmp.dir);
    var child: PublicProc = .{};
    const ctx: plugin.Ctx = .{ .alloc = a, .env = env.env(), .proc = child.runner() };
    const page = try fetch.extract(&ctx, a, "https://github.com/public-owner/public-repo/blob/" ++ public_sha ++ "/docs/hello%20world.md", .{});
    defer page.deinit(a);
    try std.testing.expect(page.@"error" == null);
    try std.testing.expect(child.policy_ok and child.file_path_ok);
    try std.testing.expectEqual(@as(usize, 0), child.clone_calls);
    try oh.snap(@src(),
        \\[]u8
        \\  "public-owner/public-repo - docs/hello world.md"
    ).expectEqual(page.title);
    try oh.snap(@src(),
        \\[]u8
        \\  "Note: Commit SHA URLs use the GitHub API instead of cloning.
        \\
        \\## docs/hello world.md
        \\Public hello."
    ).expectEqual(page.content);
}

test "P23-GH invalid repository owner remains an ordinary HTTP target" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var env = try publicEnv(a, tmp.dir);
    var child: PublicProc = .{};
    var http: PublicHttp = .{};
    const ctx: plugin.Ctx = .{ .alloc = a, .env = env.env(), .proc = child.runner(), .http = &http.http };
    const page = try fetch.extract(&ctx, a, "https://github.com/public--owner/public-repo", .{});
    defer page.deinit(a);
    try std.testing.expect(page.@"error" == null);
    try std.testing.expectEqual(@as(usize, 0), child.calls);
    try std.testing.expectEqual(@as(usize, 1), http.calls);
    try oh.snap(@src(),
        \\[]u8
        \\  "public ordinary page"
    ).expectEqual(page.content);
}

// extract.ts performs raw extraction before repository/video special routes.
test "P23-GH raw mode bypasses repository dispatch and preserves the HTTP body" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var env = try publicEnv(a, tmp.dir);
    var child: PublicProc = .{};
    var http: PublicHttp = .{ .body = "<h1>public raw</h1>", .mime = "text/html" };
    const ctx: plugin.Ctx = .{ .alloc = a, .env = env.env(), .proc = child.runner(), .http = &http.http };
    const page = try fetch.extract(&ctx, a, "https://github.com/public-owner/public-repo", .{ .mode = .raw });
    defer page.deinit(a);
    try std.testing.expect(page.@"error" == null);
    try std.testing.expectEqual(@as(usize, 0), child.calls);
    try std.testing.expectEqual(@as(usize, 1), http.calls);
    try oh.snap(@src(),
        \\[]u8
        \\  "<h1>public raw</h1>"
    ).expectEqual(page.content);
}

const Stopped = struct {
    cancel_src: tools.CancelSrc = .{ .vt = &tools.CancelSrc.Bind(Stopped, canceled).vt },
    fn canceled(_: *Stopped) bool {
        return true;
    }
};

test "P23-GH canceled extraction performs no repository or HTTP work" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var env = try publicEnv(a, tmp.dir);
    var child: PublicProc = .{};
    var http: PublicHttp = .{};
    var stopped: Stopped = .{};
    const ctx: plugin.Ctx = .{ .alloc = a, .env = env.env(), .proc = child.runner(), .http = &http.http, .cancel = &stopped.cancel_src };
    const page = try fetch.extract(&ctx, a, "https://github.com/public-owner/public-repo", .{});
    defer page.deinit(a);
    try std.testing.expectEqual(@as(usize, 0), child.calls);
    try std.testing.expectEqual(@as(usize, 0), http.calls);
    try oh.snap(@src(),
        \\[]u8
        \\  "Aborted"
    ).expectEqual(page.@"error".?);
}

fn pageErrorOom(alloc: std.mem.Allocator, prototype: *const plugin.Ctx) !void {
    var ctx = prototype.*;
    ctx.alloc = alloc;
    const page = try fetch.extract(&ctx, alloc, "https://github.com/public--owner/public-repo", .{});
    defer page.deinit(alloc);
    try std.testing.expect(page.@"error" != null);
}

test "P23-GH failed fallback frees partially allocated page strings" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var env = try publicEnv(a, tmp.dir);
    var child: PublicProc = .{};
    const ctx: plugin.Ctx = .{ .alloc = a, .env = env.env(), .proc = child.runner() };
    try std.testing.checkAllAllocationFailures(std.testing.allocator, pageErrorOom, .{&ctx});
}

const PublicClone = struct {
    alloc: std.mem.Allocator,
    api: PublicProc = .{},
    clone_calls: usize = 0,
    destination: ?[]const u8 = null,
    policy_ok: bool = true,
    fail: bool = false,
    gh_available: bool = true,
    outside: ?[]const u8 = null,

    fn runner(self: *PublicClone) proc_mod.Runner {
        return .{ .ctx = self, .run_fn = PublicProc.forbiddenRun, .request_fn = request };
    }
    fn request(raw: ?*anyopaque, alloc: std.mem.Allocator, req: proc_mod.Request) proc_mod.RequestError!proc_mod.RunResult {
        const self: *PublicClone = @ptrCast(@alignCast(raw.?));
        const argv = req.argv;
        if (argv.len == 2 and std.mem.eql(u8, argv[0], "gh") and std.mem.eql(u8, argv[1], "--version")) return PublicProc.result(alloc, "public gh fixture", if (self.gh_available) 0 else 1);
        const is_gh = argv.len >= 9 and std.mem.eql(u8, argv[0], "gh") and std.mem.eql(u8, argv[1], "repo") and std.mem.eql(u8, argv[2], "clone");
        const is_git = argv.len >= 7 and std.mem.eql(u8, argv[0], "git") and std.mem.eql(u8, argv[1], "clone");
        if (!is_gh and !is_git) return PublicProc.request(&self.api, alloc, req);
        self.clone_calls += 1;
        const dest = if (is_gh) argv[4] else argv[argv.len - 1];
        self.destination = try self.alloc.dupe(u8, dest);
        self.policy_ok = self.policy_ok and req.timeout_ms == 30_000;
        self.policy_ok = self.policy_ok and if (@hasField(proc_mod.Request, "tree")) req.tree else false;
        self.policy_ok = self.policy_ok and if (@hasField(proc_mod.Request, "discard_output")) req.discard_output else false;
        if (req.env_map) |env| {
            self.policy_ok = self.policy_ok and std.mem.eql(u8, env.get("GIT_TERMINAL_PROMPT") orelse "", "0") and std.mem.eql(u8, env.get("GCM_INTERACTIVE") orelse "", "Never") and std.mem.eql(u8, env.get("GH_PROMPT_DISABLED") orelse "", "1");
        } else self.policy_ok = false;
        const branch = if (is_gh) argv.len == 11 else argv.len == 9;
        const expected: []const []const u8 = if (is_gh)
            (if (branch) &.{ "gh", "repo", "clone", "public-owner/public-repo", dest, "--", "--depth", "1", "--single-branch", "--branch", "main" } else &.{ "gh", "repo", "clone", "public-owner/public-repo", dest, "--", "--depth", "1", "--single-branch" })
        else
            (if (branch) &.{ "git", "clone", "--depth", "1", "--single-branch", "--branch", "main", "https://github.com/public-owner/public-repo.git", dest } else &.{ "git", "clone", "--depth", "1", "--single-branch", "https://github.com/public-owner/public-repo.git", dest });
        self.policy_ok = self.policy_ok and argv.len == expected.len;
        for (argv[0..@min(argv.len, expected.len)], expected[0..@min(argv.len, expected.len)]) |got, want| self.policy_ok = self.policy_ok and std.mem.eql(u8, got, want);
        iog.makePath(iog.cwd(), dest) catch return error.SpawnFailed;
        const dir = std.Io.Dir.openDirAbsolute(iog.get(), dest, .{}) catch return error.SpawnFailed;
        defer dir.close(iog.get());
        iog.writeFile(dir, "README.md", "# Public checkout\n") catch return error.SpawnFailed;
        iog.makePath(dir, "src") catch return error.SpawnFailed;
        iog.writeFile(dir, "src/main.zig", "pub fn main() void {}\n") catch return error.SpawnFailed;
        iog.makePath(dir, "node_modules") catch return error.SpawnFailed;
        iog.writeFile(dir, "node_modules/noise.txt", "public noise") catch return error.SpawnFailed;
        if (self.outside) |outside| dir.symLink(iog.get(), outside, "outside.txt", .{}) catch return error.SpawnFailed;
        return PublicProc.result(alloc, "", if (self.fail) 1 else 0);
    }
};

test "P23-GH forced clone owns its checkout and reuses the session cache" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var env = try publicEnv(a, tmp.dir);
    var child: PublicClone = .{ .alloc = a };
    var store = Store.init(std.testing.allocator);
    var live = true;
    defer if (live) store.deinit();
    const ctx: plugin.Ctx = .{ .alloc = a, .env = env.env(), .proc = child.runner(), .web_access = &store };
    const page = try fetch.extract(&ctx, a, "https://github.com/public-owner/public-repo", .{ .force_clone = true });
    defer page.deinit(a);
    try std.testing.expect(page.@"error" == null);
    try std.testing.expect(child.policy_ok);
    try std.testing.expectEqual(@as(usize, 1), child.clone_calls);
    const dest = child.destination orelse return error.CloneMissing;
    const normalized = try std.mem.replaceOwned(u8, a, page.content, dest, "<clone>");
    try oh.snap(@src(),
        \\[]u8
        \\  "Repository cloned to: <clone>
        \\
        \\## Structure
        \\README.md
        \\node_modules/  [skipped]
        \\src/
        \\src/main.zig
        \\
        \\## README.md
        \\# Public checkout
        \\
        \\
        \\Use `read` and `bash` tools at the path above to explore further."
    ).expectEqual(normalized);
    const file = try fetch.extract(&ctx, a, "https://github.com/public-owner/public-repo/blob/main/src/main.zig", .{ .force_clone = true });
    defer file.deinit(a);
    // A ref has a distinct cache key from the repository's default branch.
    try std.testing.expectEqual(@as(usize, 2), child.clone_calls);
    try std.testing.expect(child.policy_ok);
    const again = try fetch.extract(&ctx, a, "https://github.com/public-owner/public-repo/blob/main/src/main.zig", .{ .force_clone = true });
    defer again.deinit(a);
    try std.testing.expectEqual(@as(usize, 2), child.clone_calls);
    try std.testing.expect(std.mem.indexOf(u8, again.content, "pub fn main() void {}") != null);
    const last = child.destination.?;
    store.deinit();
    live = false;
    try std.testing.expect(!iog.pathExistsAbsolute(dest));
    try std.testing.expect(!iog.pathExistsAbsolute(last));
}

test "P23-GH failed clone cleans partial files and evicts the failed cache entry" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var env = try publicEnv(a, tmp.dir);
    var child: PublicClone = .{ .alloc = a, .fail = true };
    var store = Store.init(std.testing.allocator);
    defer store.deinit();
    const ctx: plugin.Ctx = .{ .alloc = a, .env = env.env(), .proc = child.runner(), .web_access = &store };
    for (0..2) |_| {
        const page = try fetch.extract(&ctx, a, "https://github.com/public-owner/public-repo", .{ .force_clone = true });
        defer page.deinit(a);
        try std.testing.expect(page.@"error" == null);
        try std.testing.expect(std.mem.indexOf(u8, page.content, "This is an API-only view.") != null);
        try std.testing.expect(!iog.pathExistsAbsolute(child.destination orelse return error.CloneMissing));
    }
    try std.testing.expectEqual(@as(usize, 2), child.clone_calls);
}

test "P23-GH checkout rendering rejects an outside symlink and decoded traversal" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var env = try publicEnv(a, tmp.dir);
    try iog.writeFile(tmp.dir, "public-secret.txt", "PUBLIC OUTSIDE SENTINEL");
    const outside = try iog.realpathAlloc(a, tmp.dir, "public-secret.txt");
    var child: PublicClone = .{ .alloc = a, .outside = outside };
    var store = Store.init(std.testing.allocator);
    defer store.deinit();
    const ctx: plugin.Ctx = .{ .alloc = a, .env = env.env(), .proc = child.runner(), .web_access = &store };
    const page = try fetch.extract(&ctx, a, "https://github.com/public-owner/public-repo/blob/main/outside.txt", .{ .force_clone = true });
    defer page.deinit(a);
    try std.testing.expect(page.@"error" == null);
    try std.testing.expect(std.mem.indexOf(u8, page.content, "[outside repo skipped]") != null);
    try std.testing.expect(std.mem.indexOf(u8, page.content, "PUBLIC OUTSIDE SENTINEL") == null);
    const traversal = try fetch.extract(&ctx, a, "https://github.com/public-owner/public-repo/blob/main/..%2Fpublic-secret.txt", .{ .force_clone = true });
    defer traversal.deinit(a);
    try std.testing.expect(std.mem.indexOf(u8, traversal.content, "not found in clone") != null);
    try std.testing.expect(std.mem.indexOf(u8, traversal.content, "PUBLIC OUTSIDE SENTINEL") == null);
}

test "P23-GH URL parsing uses WHATWG hosts decoded segments and exact source validation" {
    const a = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const scratch = arena.allocator();
    const info = (try github.parse(scratch, " HTTPS://user:public@WWW.GITHUB.COM:443/public-owner/public-repo.git/blob/main/docs/hello%20world.md?ignored#ignored ")).?;
    const json = try std.json.Stringify.valueAlloc(a, info, .{});
    defer a.free(json);
    try oh.snap(@src(),
        \\[]u8
        \\  "{"owner":"public-owner","repo":"public-repo","ref":"main","ref_is_full_sha":false,"path":"docs/hello world.md","kind":"blob"}"
    ).expectEqual(json);
    for ([_][]const u8{
        "https://example.com/public-owner/public-repo",
        "https://github.com/public--owner/public-repo",
        "https://github.com/-owner/public-repo",
        "https://github.com/public-owner/.git",
        "https://github.com/public-owner/public-repo/ISSUES/1",
        "https://github.com/public-owner/public-repo/Blob/main/a",
        "https://github.com/public-owner/public-repo/blob/%00/a",
        "https://github.com/public-owner/public-repo/blob/%GG/a",
        "https://github.com/public-owner/public-repo/blob/%F0%9F/a",
    }) |url| try std.testing.expect((try github.parse(scratch, url)) == null);
    var ref: std.ArrayList(u8) = .empty;
    for (0..512) |_| try ref.appendSlice(scratch, "😀");
    const max = try std.fmt.allocPrint(scratch, "https://github.com/public-owner/public-repo/tree/{s}", .{ref.items});
    try std.testing.expect((try github.parse(scratch, max)) != null);
    const over = try std.fmt.allocPrint(scratch, "{s}😀", .{max});
    try std.testing.expect((try github.parse(scratch, over)) == null);
}

fn apiPageOom(alloc: std.mem.Allocator, prototype: *const plugin.Ctx) !void {
    var child: PublicProc = .{};
    var store = Store.init(alloc);
    defer store.deinit();
    var ctx = prototype.*;
    ctx.alloc = alloc;
    ctx.proc = child.runner();
    ctx.web_access = &store;
    const page = try fetch.extract(&ctx, alloc, "https://github.com/public-owner/public-repo", .{});
    defer page.deinit(alloc);
    try std.testing.expect(page.@"error" == null);
}
test "P23-GH API success releases every page and cache allocation on failure" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var env = try publicEnv(arena.allocator(), tmp.dir);
    const ctx: plugin.Ctx = .{ .alloc = std.testing.allocator, .env = env.env() };
    try std.testing.checkAllAllocationFailures(std.testing.allocator, apiPageOom, .{&ctx});
}

test "P23-GH git clone fallback preserves the source noninteractive tree policy" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var env = try publicEnv(a, tmp.dir);
    var child: PublicClone = .{ .alloc = a, .gh_available = false };
    var store = Store.init(std.testing.allocator);
    defer store.deinit();
    const ctx: plugin.Ctx = .{ .alloc = a, .env = env.env(), .proc = child.runner(), .web_access = &store };
    const page = try fetch.extract(&ctx, a, "https://github.com/public-owner/public-repo", .{ .force_clone = true });
    defer page.deinit(a);
    try std.testing.expect(page.@"error" == null);
    try std.testing.expect(child.policy_ok);
    try std.testing.expectEqual(@as(usize, 1), child.clone_calls);
    try std.testing.expect(std.mem.indexOf(u8, page.content, "Repository cloned to:") != null);
}

const NativeTrace = struct {
    ambient: plugin.Env,
    clone_seen: bool = false,
    clone_error: ?proc_mod.RequestError = null,
    clone_outputs_empty: bool = false,
    fn runner(self: *NativeTrace) proc_mod.Runner {
        return .{ .ctx = self, .run_fn = PublicProc.forbiddenRun, .request_fn = request };
    }
    fn request(raw: ?*anyopaque, a: std.mem.Allocator, req: proc_mod.Request) proc_mod.RequestError!proc_mod.RunResult {
        const self: *NativeTrace = @ptrCast(@alignCast(raw.?));
        const is_clone = req.argv.len >= 3 and std.mem.eql(u8, req.argv[1], "repo") and std.mem.eql(u8, req.argv[2], "clone");
        if (is_clone) self.clone_seen = true;
        var owned_env = if (req.env_map == null) try self.ambient.snapshot(a) else null;
        defer if (owned_env) |*map| map.deinit();
        var native_req = req;
        if (owned_env) |*map| native_req.env_map = map;
        // Zig resolves argv[0] against the real parent PATH, never env_map.PATH.
        // Bind only the public gh fixture; the native runner still owns its actual I/O.
        const native_argv = try a.dupe([]const u8, req.argv);
        defer a.free(native_argv);
        const executable = try std.fs.path.join(a, &.{ self.ambient.get("PATH").?, req.argv[0] });
        defer a.free(executable);
        native_argv[0] = executable;
        native_req.argv = native_argv;
        const result = proc_mod.std_runner.request(a, native_req) catch |err| {
            std.debug.print("public fixture command {s} {s} error: {s}\n", .{ req.argv[0], req.argv[1], @errorName(err) });
            if (is_clone) self.clone_error = err;
            return err;
        };
        if (is_clone) self.clone_outputs_empty = result.stdout.len == 0 and result.stderr.len == 0;
        return result;
    }
};

test "P23-GH native chatty clone uses null streams with a fresh public PATH and HOME" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const base_env = try publicEnv(a, tmp.dir);
    try iog.makePath(tmp.dir, "bin");
    const root = try iog.realpathAlloc(a, tmp.dir, ".");
    const bin = try iog.realpathAlloc(a, tmp.dir, "bin");
    const script =
        \\#!/bin/sh
        \\if [ "$1" = "--version" ]; then printf 'gh public native fixture\n'; exit 0; fi
        \\if [ "$1" != "repo" ] || [ "$2" != "clone" ] || [ "$3" != "public-owner/public-repo" ]; then exit 81; fi
        \\/bin/mkdir -p "$4"
        \\printf '# Native public checkout\n' > "$4/README.md"
        \\i=0
        \\while [ "$i" -lt 4096 ]; do
        \\  printf 'public stdout traffic\n'
        \\  printf 'public stderr traffic\n' >&2
        \\  i=$((i+1))
        \\done
        \\exit 0
        \\
    ;
    {
        const path = try std.fs.path.join(a, &.{ bin, "gh" });
        const file = try iog.createFileAbsolute(path, .{ .permissions = if (@import("builtin").os.tag == .windows) .default_file else .fromMode(0o700) });
        defer iog.close(file);
        try iog.fileWriteAll(file, script);
    }
    const entries = try a.alloc(plugin.WindowsEnv.Entry, 4);
    @memcpy(entries[0..2], base_env.entries);
    entries[2] = .{ .key = "PATH", .value = bin };
    entries[3] = .{ .key = "HOME", .value = root };
    var env: plugin.WindowsEnv = .{ .entries = entries };
    var trace: NativeTrace = .{ .ambient = env.env() };
    var store = Store.init(std.testing.allocator);
    defer store.deinit();
    const ctx: plugin.Ctx = .{ .alloc = a, .env = env.env(), .proc = trace.runner(), .web_access = &store };
    const page = try fetch.extract(&ctx, a, "https://github.com/public-owner/public-repo", .{ .force_clone = true });
    defer page.deinit(a);
    if (page.@"error") |message| std.debug.print("public fixture page error: {s}\n", .{message});
    try std.testing.expect(trace.clone_seen);
    if (trace.clone_error) |err| std.debug.print("public native clone failure: {s}\n", .{@errorName(err)});
    try std.testing.expect(page.@"error" == null);
    try std.testing.expect(trace.clone_outputs_empty);
    const end = std.mem.indexOfScalar(u8, page.content, '\n') orelse return error.CloneContentMissing;
    const path = page.content["Repository cloned to: ".len..end];
    const normalized = try std.mem.replaceOwned(u8, a, page.content, path, "<clone>");
    try oh.snap(@src(),
        \\[]u8
        \\  "Repository cloned to: <clone>
        \\
        \\## Structure
        \\README.md
        \\
        \\## README.md
        \\# Native public checkout
        \\
        \\
        \\Use `read` and `bash` tools at the path above to explore further."
    ).expectEqual(normalized);
}
