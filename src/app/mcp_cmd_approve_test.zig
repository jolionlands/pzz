//! MCP-APPROVE: `pz mcp approve` and `pz mcp import-approvals` resolve the
//! servers of the selected Pi profile.
//!
//! `add` writes the profile's `<agent-dir>/mcp.json` and `list` reads it, so
//! the two approval commands have to read the same document: the bug this
//! file pins is an `approve` that answered `UnknownServer` for a server `add`
//! had just written and `list` had just reported.
//!
//! Every test runs against a temp home, a temp profile and a temp project:
//! no real `~/.pi` and no real `~/.pz` is read or written. The record the
//! approval writes is checked against `config.trustRecord` of the server the
//! run would start, which is the record `core/mcp/manager.zig` reads
//! (`isApproved`).
//!
//! The profile's trust store is written the way Pi writes it: as JSON. A
//! Windows path is full of `\`, which JSON escapes, and a store that does not
//! parse is "not trusted" -- so a store written with the raw separators makes
//! the project invisible to `list` and unknown to `approve`.

const std = @import("std");
const builtin = @import("builtin");
const iog = @import("iog");
const mcp_cmd = @import("mcp_cmd.zig");
const config = @import("../core/mcp/config.zig");
const trust = @import("../core/mcp/trust.zig");

const testing = std.testing;

/// The profile's `mcp.json`: a stdio server in the `mcpServers` shape `add`
/// writes. The command is the server's identity string.
const profile_mcp_json =
    \\{"mcpServers":{"datetime":{"command":"bmcp-datetime.exe","args":["serve"]}}}
;

/// A native-layout global configuration: `<home>/.pi/agent/mcp.json`.
const native_mcp_json =
    \\{"mcpServers":{"native-datetime":{"command":"bmcp-native.exe"}}}
;

/// A server that is only in the project's `.pi/mcp.json`.
const project_mcp_json =
    \\{"mcpServers":{"local-datetime":{"command":"bmcp-local.exe"}}}
;

/// The fixture: a temp home with pz's own `~/.pz`, a Pi profile directory
/// that is *not* `~/.pi/agent`, a native `~/.pi/agent`, and a project.
const Fixture = struct {
    alloc: std.mem.Allocator,
    tmp: testing.TmpDir,
    root: []u8,
    home: []u8,
    /// `--pi-profile <dir>`: Pi's agent directory.
    agent: []u8,
    /// The project `.pi/mcp.json` is under.
    project: []u8,

    fn init(alloc: std.mem.Allocator) !Fixture {
        var tmp = testing.tmpDir(.{});
        errdefer tmp.cleanup();
        try iog.makePath(tmp.dir, "home/.pz");
        try iog.makePath(tmp.dir, "home/.pi/agent");
        try iog.makePath(tmp.dir, "agent");
        try iog.makePath(tmp.dir, "project/.pi");
        const root = try iog.realpathAlloc(alloc, tmp.dir, ".");
        errdefer alloc.free(root);
        const home = try std.fs.path.join(alloc, &.{ root, "home" });
        errdefer alloc.free(home);
        const agent = try std.fs.path.join(alloc, &.{ root, "agent" });
        errdefer alloc.free(agent);
        const project = try std.fs.path.join(alloc, &.{ root, "project" });
        return .{ .alloc = alloc, .tmp = tmp, .root = root, .home = home, .agent = agent, .project = project };
    }

    fn deinit(self: *Fixture) void {
        self.alloc.free(self.project);
        self.alloc.free(self.agent);
        self.alloc.free(self.home);
        self.alloc.free(self.root);
        self.tmp.cleanup();
    }

    /// The profile the bug names: `pz --pi-profile <dir> mcp ...`.
    fn pi(self: *const Fixture) mcp_cmd.Options {
        return .{ .home = self.home, .agent_dir = self.agent, .cwd = self.project };
    }

    /// A native pz run: no agent directory, so pz's own locations decide.
    fn native(self: *const Fixture) mcp_cmd.Options {
        return .{ .home = self.home, .cwd = self.project };
    }

    fn path(self: *const Fixture, parts: []const []const u8) ![]u8 {
        var all: std.ArrayList([]const u8) = .empty;
        defer all.deinit(self.alloc);
        try all.append(self.alloc, self.root);
        try all.appendSlice(self.alloc, parts);
        return std.fs.path.join(self.alloc, all.items);
    }

    fn write(self: *const Fixture, sub_path: []const u8, data: []const u8) !void {
        try iog.writeFile(self.tmp.dir, sub_path, data);
    }

    fn read(self: *const Fixture, file_path: []const u8) ![]u8 {
        const file = try iog.openFileAbsolute(file_path, .{});
        defer iog.close(file);
        return iog.readFileAllocHandle(self.alloc, file, 256 * 1024);
    }

    fn run(self: *const Fixture, options: mcp_cmd.Options, argv: []const []const u8) mcp_cmd.Error![]u8 {
        return mcp_cmd.run(self.alloc, options, argv);
    }
};

/// Reads the server `config_path` names, computes the record the run checks
/// for it (`config.trustRecord`), and asserts that `<home>/.pz/mcp-trust.json`
/// approves `tool` under that record. The raw file must carry that identity
/// hash, so a record bound to another identity fails too.
fn expectApproved(
    f: *const Fixture,
    config_path: []const u8,
    server_name: []const u8,
    tool: []const u8,
) !void {
    const alloc = f.alloc;
    const json = try f.read(config_path);
    defer alloc.free(json);
    var parsed = try config.parseDocument(alloc, json, null);
    defer parsed.deinit();
    const srv = parsed.find(server_name) orelse {
        std.debug.print("MCP-APPROVE: {s} is not in {s}\n", .{ server_name, config_path });
        return error.TestUnexpectedResult;
    };
    const rec = config.trustRecord(srv);

    // The store is `<home>/.pz/mcp-trust.json`, the one the run reads -- not
    // a file of the profile.
    const trust_path = try std.fs.path.join(alloc, &.{ f.home, trust.trust_rel_path });
    defer alloc.free(trust_path);
    const raw = try f.read(trust_path);
    defer alloc.free(raw);
    var store = trust.Store.load(alloc, trust_path);
    defer store.deinit();
    if (!store.isApproved(rec, tool)) {
        std.debug.print("MCP-APPROVE: {s}/{s} is not approved in {s}: {s}\n", .{ server_name, tool, trust_path, raw });
        return error.TestUnexpectedResult;
    }
    var hex: [config.identity_hash_len * 2]u8 = undefined;
    _ = try std.fmt.bufPrint(&hex, "{x}", .{&rec.identity_hash});
    try testing.expect(std.mem.indexOf(u8, raw, &hex) != null);
    try testing.expect(std.mem.indexOf(u8, raw, tool) != null);
}

fn expectNoApproval(f: *const Fixture) !void {
    const trust_path = try std.fs.path.join(f.alloc, &.{ f.home, trust.trust_rel_path });
    defer f.alloc.free(trust_path);
    iog.accessAbsolute(trust_path, .{}) catch return;
    const raw = try f.read(trust_path);
    defer f.alloc.free(raw);
    std.debug.print("MCP-APPROVE: an approval was written for an unknown server: {s}\n", .{raw});
    return error.TestUnexpectedResult;
}

test "MCP-APPROVE-pi-profile-add-then-approve-finds-the-server" {
    const alloc = testing.allocator;
    var f = try Fixture.init(alloc);
    defer f.deinit();
    const options = f.pi();

    // `add` writes the server where `list` reads it: the profile's mcp.json.
    const added = try f.run(options, &.{ "add", "datetime", "--", "bmcp-datetime.exe", "serve" });
    defer alloc.free(added);
    const global_path = try f.path(&.{ "agent", "mcp.json" });
    defer alloc.free(global_path);
    try testing.expect(std.mem.indexOf(u8, added, "Added global MCP server \"datetime\" in ") != null);
    try testing.expect(std.mem.indexOf(u8, added, global_path) != null);

    // `list` reports it, so the document is the one the profile commands use.
    const listed = try f.run(options, &.{"list"});
    defer alloc.free(listed);
    try testing.expect(std.mem.indexOf(u8, listed, "datetime: configured (codemode, global)") != null);

    // `approve` finds the same server. Before the fix it answered
    // `error.UnknownServer`, because it searched pz's native locations only.
    const approved = try f.run(options, &.{ "approve", "datetime", "now_iso" });
    defer alloc.free(approved);
    try testing.expectEqualStrings("approved datetime now_iso\n", approved);

    // The approval is the record the run checks for that server.
    try expectApproved(&f, global_path, "datetime", "now_iso");
}

test "MCP-APPROVE-pi-profile-import-approvals-rebinds-the-profile-server" {
    const alloc = testing.allocator;
    var f = try Fixture.init(alloc);
    defer f.deinit();
    try f.write("agent/mcp.json", profile_mcp_json);

    // The foreign store: one rule for the profile's server, one for a server
    // the profile does not name.
    try f.write("foreign.json",
        \\{"version":1,"rules":[
        \\{"tool":"mcp:datetime/now_iso","target":"","decision":"allow_always"},
        \\{"tool":"mcp:unknown/now","target":"","decision":"allow_always"}]}
    );
    const foreign = try f.path(&.{"foreign.json"});
    defer alloc.free(foreign);

    const text = try f.run(f.pi(), &.{ "import-approvals", foreign });
    defer alloc.free(text);
    // Before the fix the profile's server was unknown to the importer, so the
    // count was `imported 0 ... unknown servers 2`.
    try testing.expectEqualStrings("imported 1 rules, skipped 0, unknown servers 1\n", text);

    const global_path = try f.path(&.{ "agent", "mcp.json" });
    defer alloc.free(global_path);
    try expectApproved(&f, global_path, "datetime", "now_iso");
}

test "MCP-APPROVE-pi-profile-unknown-server-still-errors" {
    const alloc = testing.allocator;
    var f = try Fixture.init(alloc);
    defer f.deinit();
    try f.write("agent/mcp.json", profile_mcp_json);

    try testing.expectError(error.UnknownServer, f.run(f.pi(), &.{ "approve", "nope", "now_iso" }));
    // The message names the file the profile's servers come from.
    const global_path = try f.path(&.{ "agent", "mcp.json" });
    defer alloc.free(global_path);
    try testing.expect(std.mem.indexOf(u8, mcp_cmd.lastErrorText(), global_path) != null);
    // A failed approve writes nothing.
    try expectNoApproval(&f);
}

test "MCP-APPROVE-pi-profile-project-server-follows-project-trust" {
    const alloc = testing.allocator;
    var f = try Fixture.init(alloc);
    defer f.deinit();
    try f.write("project/.pi/mcp.json", project_mcp_json);
    const project_path = try f.path(&.{ "project", ".pi", "mcp.json" });
    defer alloc.free(project_path);

    // The profile does not trust the project: `list` ignores the document and
    // `approve` does not find the server in it.
    const listed = try f.run(f.pi(), &.{"list"});
    defer alloc.free(listed);
    try testing.expect(std.mem.indexOf(u8, listed, "local-datetime") == null);
    try testing.expectError(error.UnknownServer, f.run(f.pi(), &.{ "approve", "local-datetime", "now" }));

    // `<agent-dir>/trust.json` trusts the project, so the project's servers
    // are the profile's servers, exactly as `list` reports them. The store is
    // written as JSON, the way Pi writes it: a Windows path is full of `\`,
    // which has to be escaped, and a store that does not parse is "not
    // trusted".
    const trust_json = try mcp_cmd.trustStoreJson(alloc, &.{.{ .dir = f.project, .decision = true }});
    defer alloc.free(trust_json);
    try f.write("agent/trust.json", trust_json);

    const trusted = try f.run(f.pi(), &.{"list"});
    defer alloc.free(trusted);
    try testing.expect(std.mem.indexOf(u8, trusted, "local-datetime: configured (codemode, project)") != null);

    const approved = try f.run(f.pi(), &.{ "approve", "local-datetime", "now" });
    defer alloc.free(approved);
    try testing.expectEqualStrings("approved local-datetime now\n", approved);
    // The record is the run's record for that server. For a project-scoped
    // server the run still asks every time (`core/mcp/manager.zig`,
    // `isApproved`: a server that comes from the working directory is never
    // taken on trust from the store), so the record documents the decision
    // without removing the prompt.
    try expectApproved(&f, project_path, "local-datetime", "now");
}

test "MCP-APPROVE-pi-profile-project-trust-store-is-json" {
    const alloc = testing.allocator;
    var f = try Fixture.init(alloc);
    defer f.deinit();
    try f.write("project/.pi/mcp.json", project_mcp_json);

    // Pi's trust store is JSON: `JSON.stringify` of one entry per canonical
    // directory. A Windows path is full of `\`, which JSON escapes, and a
    // store that does not parse is "not trusted" -- so a store written with
    // the raw separators makes the project invisible to `list` and unknown to
    // `approve`. This is the Windows spelling of the store, pinned here.
    const store = try mcp_cmd.trustStoreJson(alloc, &.{.{ .dir = f.project, .decision = true }});
    defer alloc.free(store);
    try f.write("agent/trust.json", store);

    // The file on disk is the JSON Pi writes: it parses, and its one key is
    // the project, spelled exactly as the path spells it.
    const store_path = try f.path(&.{ "agent", "trust.json" });
    defer alloc.free(store_path);
    const on_disk = try f.read(store_path);
    defer alloc.free(on_disk);
    var parsed = try std.json.parseFromSlice(std.json.Value, alloc, on_disk, .{});
    defer parsed.deinit();
    try testing.expect(parsed.value == .object);
    try testing.expect(parsed.value.object.count() == 1);
    try testing.expect(parsed.value.object.get(f.project) != null);
    if (builtin.os.tag == .windows) {
        // The separators are escaped in the file, not raw.
        try testing.expect(std.mem.indexOf(u8, on_disk, "\\\\") != null);
    }

    // The trusted project is the profile's project: `list` reports its
    // server and `approve` finds it.
    const listed = try f.run(f.pi(), &.{"list"});
    defer alloc.free(listed);
    try testing.expect(std.mem.indexOf(u8, listed, "local-datetime: configured (codemode, project)") != null);
    const approved = try f.run(f.pi(), &.{ "approve", "local-datetime", "now" });
    defer alloc.free(approved);
    try testing.expectEqualStrings("approved local-datetime now\n", approved);
}

test "MCP-APPROVE-pi-profile-project-trust-keeps-the-drive-letter-case" {
    // Pi keys its trust store by `path.resolve(cwd)`, and Node keeps the
    // drive letter in the case it was given: a cwd of `c:\work` is keyed
    // `c:\work`. The OS answers `std.fs.path.resolve` with the drive letter
    // in upper case, so pz looked up `C:\work` and missed the entry Pi had
    // written -- a trusted project that pz then treated as untrusted.
    if (builtin.os.tag != .windows) return error.SkipZigTest;
    const alloc = testing.allocator;
    var f = try Fixture.init(alloc);
    defer f.deinit();
    try f.write("project/.pi/mcp.json", project_mcp_json);

    // The cwd with its drive letter in lower case, the way a shell that
    // spells the drive that way reports it.
    const lower = try alloc.dupe(u8, f.project);
    defer alloc.free(lower);
    try testing.expect(lower.len > 1 and lower[1] == ':');
    lower[0] = std.ascii.toLower(lower[0]);
    if (lower[0] == f.project[0]) return error.SkipZigTest; // nothing to pin

    // The store Pi writes for that cwd keys it the way Node spells it.
    const store = try mcp_cmd.trustStoreJson(alloc, &.{.{ .dir = lower, .decision = true }});
    defer alloc.free(store);
    try f.write("agent/trust.json", store);

    const options: mcp_cmd.Options = .{ .home = f.home, .agent_dir = f.agent, .cwd = lower };
    const listed = try f.run(options, &.{"list"});
    defer alloc.free(listed);
    try testing.expect(std.mem.indexOf(u8, listed, "local-datetime: configured (codemode, project)") != null);
    const approved = try f.run(options, &.{ "approve", "local-datetime", "now" });
    defer alloc.free(approved);
    try testing.expectEqualStrings("approved local-datetime now\n", approved);
}

test "MCP-APPROVE-native-mode-keeps-its-own-locations" {
    const alloc = testing.allocator;
    var f = try Fixture.init(alloc);
    defer f.deinit();
    try f.write("home/.pi/agent/mcp.json", native_mcp_json);
    try f.write("agent/mcp.json", profile_mcp_json);

    // Native pz reads `~/.pi/agent`, not a `--pi-profile` directory, so the
    // profile's server stays unknown and the native one is approved.
    try testing.expectError(error.UnknownServer, f.run(f.native(), &.{ "approve", "datetime", "now_iso" }));
    const approved = try f.run(f.native(), &.{ "approve", "native-datetime", "now" });
    defer alloc.free(approved);
    try testing.expectEqualStrings("approved native-datetime now\n", approved);
    const native_path = try f.path(&.{ "home", ".pi", "agent", "mcp.json" });
    defer alloc.free(native_path);
    try expectApproved(&f, native_path, "native-datetime", "now");

    // Native `list` keeps its own tab-shaped report, and its `-e` reader.
    const listed = try f.run(f.native(), &.{"list"});
    defer alloc.free(listed);
    try testing.expectEqualStrings("native-datetime\tbmcp-native.exe\n", listed);
    const dir = try f.path(&.{"agent"});
    defer alloc.free(dir);
    const listed_e = try f.run(f.native(), &.{ "list", "-e", dir });
    defer alloc.free(listed_e);
    try testing.expectEqualStrings("datetime\tbmcp-datetime.exe\n", listed_e);
}
