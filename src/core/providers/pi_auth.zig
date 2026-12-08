//! Pi 1.4.0's `auth.json`: the credential store a Pi profile carries.
//!
//! Port of pi-coding-agent 1.4.0 `core/auth-storage.js`
//! (`ReadOnlyAuthStorage.load`): the file is one JSON object keyed by provider
//! id, and every entry is one of two shapes,
//!
//!   {"type":"api_key","key":"<spec>","env":{"NAME":"value"}}
//!   {"type":"oauth","access":"…","refresh":"…","expires":<ms-since-epoch>}
//!
//! A `key` is a pi config value: a literal, a `$VAR`/`${VAR}` template, or a
//! `!command` (pi's `resolveConfigValue`), and the entry's own `env` block is
//! read before the process environment.
//!
//! A missing file is an empty store. A file that exists but does not describe
//! a credential of that shape is an error, never a silent empty store: pi
//! throws `Invalid auth.json credential for provider "<id>"` and so does this
//! module.
//!
//! Writing is pi's `AuthStorage.modify`/`delete`: the file is read and written
//! under pi's lock (`proper-lockfile`'s `<auth.json>.lock` directory), one
//! provider entry at a time, and every other entry is kept. The written shape
//! is pi's `JSON.stringify(data, null, 2)`, so an entry pz does not know about
//! survives a write the way it survives one in pi.
//!
//! What this module deliberately does not do: refresh an expired token or start
//! a login. A refresh is a request to a provider's token endpoint, which is
//! `pi_oauth.zig`'s job; this module owns the file and the lock it is written
//! under.
const std = @import("std");
const iog = @import("iog");
const fs_secure = @import("../fs_secure.zig");
const models_json = @import("models_json.zig");

const Allocator = std.mem.Allocator;

/// Errors raised while reading a profile's auth.json. `error.OutOfMemory` and
/// the `std.json` parse errors are also part of every fallible entry point.
pub const Error = error{
    /// The file exists but is not an object of provider entries.
    InvalidAuthFile,
    /// An entry is neither an `api_key` nor an `oauth` credential.
    InvalidCredential,
    /// The file is larger than pi's own read allows.
    AuthFileTooLarge,
};

/// The bytes a profile's auth.json may reach, the cap pz's own auth store uses.
pub const max_bytes = 1024 * 1024;

/// A stored OAuth credential (pi `type: "oauth"`).
pub const OAuth = struct {
    access: []const u8,
    refresh: []const u8,
    /// Milliseconds since the epoch, pi's `expires`.
    expires: i64,
    /// pi's `accountId`: the ChatGPT account the token belongs to. pi's codex
    /// flow derives it from the token and stores it beside the credential; an
    /// Anthropic credential carries none.
    account_id: ?[]const u8 = null,
    /// pi's `projectId`: the Cloud Code Assist project a Gemini CLI or
    /// Antigravity credential discovered. The run reuses it instead of
    /// calling `loadCodeAssist` on every start; a credential without one
    /// runs discovery.
    project_id: ?[]const u8 = null,
};

/// One provider's stored credential, as the file gives it.
pub const Credential = union(enum) {
    /// pi `type: "api_key"`: the key spec (literal, `$VAR` template or
    /// `!command`) and the entry's own environment block.
    api_key: struct {
        spec: []const u8,
        env: []const models_json.EnvScope.EnvValue = &.{},
    },
    oauth: OAuth,
};

/// A credential whose key has been resolved to the string the wire carries.
pub const Resolved = union(enum) {
    api_key: []const u8,
    oauth: OAuth,

    pub fn deinit(self: Resolved, alloc: Allocator) void {
        switch (self) {
            // The key is a secret: it is wiped, not just freed, so the bytes
            // are not left for the next allocation to read.
            .api_key => |key| models_json.freeResolvedKey(alloc, @constCast(key)),
            .oauth => {},
        }
    }
};

pub const Entry = struct {
    provider: []const u8,
    credential: Credential,
};

/// A loaded auth.json. An empty store (no file, or `{}`) has no entries.
pub const File = struct {
    arena: std.heap.ArenaAllocator,
    entries: []Entry = &.{},

    pub fn deinit(self: *File) void {
        self.arena.deinit();
        self.* = undefined;
    }

    /// The provider's entry, or null when the store does not name it.
    pub fn get(self: File, provider: []const u8) ?Credential {
        for (self.entries) |entry| {
            if (std.mem.eql(u8, entry.provider, provider)) return entry.credential;
        }
        return null;
    }

    /// Replace (or add) one provider's credential in this snapshot.
    ///
    /// pi's `AuthStorage` keeps the parsed file in memory next to the file it
    /// writes, so a refreshed token is visible to the next selection without a
    /// second read (and without a second trip to the token endpoint).
    pub fn put(self: *File, provider: []const u8, credential: Credential) Allocator.Error!void {
        const ar = self.arena.allocator();
        for (self.entries) |*entry| {
            if (std.mem.eql(u8, entry.provider, provider)) {
                entry.credential = try copyCredential(ar, credential);
                return;
            }
        }
        const grown = try ar.alloc(Entry, self.entries.len + 1);
        @memcpy(grown[0..self.entries.len], self.entries);
        grown[self.entries.len] = .{
            .provider = try ar.dupe(u8, provider),
            .credential = try copyCredential(ar, credential),
        };
        self.entries = grown;
    }

    /// The provider ids the store holds, in file order. pi's availability rule
    /// reads this list (`AuthStorage.list`).
    pub fn providers(self: File, alloc: Allocator) Allocator.Error![]const []const u8 {
        const names = try alloc.alloc([]const u8, self.entries.len);
        for (self.entries, names) |entry, *name| name.* = entry.provider;
        return names;
    }
};

/// A credential with its slices copied into `ar`.
fn copyCredential(ar: Allocator, credential: Credential) Allocator.Error!Credential {
    return switch (credential) {
        .oauth => |oauth| .{ .oauth = .{
            .access = try ar.dupe(u8, oauth.access),
            .refresh = try ar.dupe(u8, oauth.refresh),
            .expires = oauth.expires,
            .account_id = if (oauth.account_id) |id| try ar.dupe(u8, id) else null,
            .project_id = if (oauth.project_id) |id| try ar.dupe(u8, id) else null,
        } },
        .api_key => |plain| blk: {
            const values = try ar.alloc(models_json.EnvScope.EnvValue, plain.env.len);
            for (plain.env, values) |v, *dst| dst.* = .{
                .name = try ar.dupe(u8, v.name),
                .value = try ar.dupe(u8, v.value),
            };
            break :blk .{ .api_key = .{ .spec = try ar.dupe(u8, plain.spec), .env = values } };
        },
    };
}

/// Load the auth.json at `path`. A file that is not there is an empty store.
pub fn load(alloc: Allocator, path: []const u8) !File {
    const file = iog.openFileAbsolute(path, .{}) catch |err| switch (err) {
        error.FileNotFound => return empty(alloc),
        else => return err,
    };
    defer iog.close(file);
    const bytes = iog.readFileAllocHandle(alloc, file, max_bytes) catch |err| switch (err) {
        error.StreamTooLong => return error.AuthFileTooLarge,
        else => return err,
    };
    defer alloc.free(bytes);
    return parse(alloc, bytes);
}

/// An empty credential store: the answer for a profile with no auth.json.
pub fn empty(alloc: Allocator) Allocator.Error!File {
    return .{ .arena = std.heap.ArenaAllocator.init(alloc) };
}

/// Parse the bytes of an auth.json.
pub fn parse(alloc: Allocator, bytes: []const u8) (Error || std.json.ParseError(std.json.Scanner) || Allocator.Error)!File {
    var arena = std.heap.ArenaAllocator.init(alloc);
    errdefer arena.deinit();
    const ar = arena.allocator();

    // pi strips a byte-order mark before parsing (`stripBom`).
    const body = if (std.mem.startsWith(u8, bytes, "\xef\xbb\xbf")) bytes[3..] else bytes;
    var parsed = try std.json.parseFromSliceLeaky(std.json.Value, ar, body, .{});
    if (parsed != .object) return error.InvalidAuthFile;

    var entries: std.ArrayListUnmanaged(Entry) = .empty;
    var it = parsed.object.iterator();
    while (it.next()) |row| {
        const provider = try ar.dupe(u8, row.key_ptr.*);
        const cred = try parseCredential(ar, row.value_ptr.*);
        try entries.append(ar, .{ .provider = provider, .credential = cred });
    }
    return .{ .arena = arena, .entries = try entries.toOwnedSlice(ar) };
}

fn parseCredential(ar: Allocator, value: std.json.Value) (Error || Allocator.Error)!Credential {
    if (value != .object) return error.InvalidCredential;
    const obj = value.object;
    const kind = obj.get("type") orelse return error.InvalidCredential;
    if (kind != .string) return error.InvalidCredential;
    if (std.mem.eql(u8, kind.string, "oauth")) {
        const access = stringField(obj, "access") orelse return error.InvalidCredential;
        const refresh = stringField(obj, "refresh") orelse return error.InvalidCredential;
        const expires = obj.get("expires") orelse return error.InvalidCredential;
        const millis = switch (expires) {
            .integer => |v| v,
            .float => |v| @as(i64, @intFromFloat(v)),
            else => return error.InvalidCredential,
        };
        // pi's codex flow stores the account id beside the credential. It is
        // not part of pi's own validation, so an entry without it is valid.
        const account = stringField(obj, "accountId");
        const project = stringField(obj, "projectId");
        return .{ .oauth = .{
            .access = try ar.dupe(u8, access),
            .refresh = try ar.dupe(u8, refresh),
            .expires = millis,
            .account_id = if (account) |id| try ar.dupe(u8, id) else null,
            .project_id = if (project) |id| try ar.dupe(u8, id) else null,
        } };
    }
    if (std.mem.eql(u8, kind.string, "api_key")) {
        // pi allows a key-less entry (`key` is optional) and a key that is a
        // command; only a non-string key is invalid.
        const spec = stringField(obj, "key") orelse "";
        var env: []const models_json.EnvScope.EnvValue = &.{};
        if (obj.get("env")) |block| {
            if (block != .object) return error.InvalidCredential;
            const list = try ar.alloc(models_json.EnvScope.EnvValue, block.object.count());
            var i: usize = 0;
            var it = block.object.iterator();
            while (it.next()) |row| : (i += 1) {
                const name = try ar.dupe(u8, row.key_ptr.*);
                const val = switch (row.value_ptr.*) {
                    .string => |s| s,
                    else => return error.InvalidCredential,
                };
                list[i] = .{ .name = name, .value = try ar.dupe(u8, val) };
            }
            env = list;
        }
        return .{ .api_key = .{ .spec = try ar.dupe(u8, spec), .env = env } };
    }
    return error.InvalidCredential;
}

fn stringField(obj: std.json.ObjectMap, name: []const u8) ?[]const u8 {
    const value = obj.get(name) orelse return null;
    return switch (value) {
        .string => |s| s,
        else => null,
    };
}

/// Resolve a stored credential to the value the wire carries.
///
/// An `api_key` entry's spec is pi's config value: a literal, a `$VAR`
/// template with the entry's own `env` block read first, or a `!command` the
/// caller runs (`runner`). An `oauth` entry is returned as it is stored: pz
/// does not refresh it.
///
/// The caller owns the returned key (`Resolved.deinit`).
pub fn resolve(
    alloc: Allocator,
    stored: Credential,
    env: models_json.EnvLookup,
    runner: ?models_json.CommandRunner,
) anyerror!Resolved {
    return switch (stored) {
        .oauth => |oauth| .{ .oauth = oauth },
        .api_key => |plain| blk: {
            if (plain.spec.len == 0) return error.InvalidCredential;
            const scope: models_json.EnvScope = .{ .values = plain.env };
            switch (try models_json.resolveKey(alloc, plain.spec, env, scope)) {
                .literal => |key| break :blk .{ .api_key = key },
                .command => |cmd| {
                    // The command text and the runner's output are both
                    // secret-adjacent: wipe each before it is freed.
                    defer models_json.freeResolvedKey(alloc, cmd);
                    const run = runner orelse return error.CommandFailed;
                    const argv = try splitArgv(alloc, cmd);
                    defer alloc.free(argv);
                    if (argv.len == 0) return error.CommandEmpty;
                    const out = (try run(alloc, argv, models_json.max_key_command_bytes)) orelse
                        return error.CommandFailed;
                    defer models_json.freeResolvedKey(alloc, out);
                    if (out.len == 0) return error.CommandNoOutput;
                    break :blk .{ .api_key = try alloc.dupe(u8, out) };
                },
            }
        },
    };
}

/// pi's `isCommandConfigValue` split: the words of a `!command` (no shell).
fn splitArgv(alloc: Allocator, cmd: []const u8) Allocator.Error![][]const u8 {
    var list: std.ArrayListUnmanaged([]const u8) = .empty;
    errdefer list.deinit(alloc);
    var it = std.mem.tokenizeAny(u8, cmd, " \t\r\n");
    while (it.next()) |word| try list.append(alloc, word);
    return list.toOwnedSlice(alloc);
}

// ── Writing: pi's lock and pi's file format ────────────────────────────

/// pi waits up to 30 s for another holder of auth.json's lock (`proper-
/// lockfile`'s stale window) and backs off from 10 ms to 1 s between attempts.
pub const LockOpts = struct {
    wait_ms: u32 = 30_000,
    retry_ms: u32 = 10,
};

/// The directory pi's `proper-lockfile` creates to hold the file:
/// `<auth.json>.lock`.
pub fn lockPath(alloc: Allocator, path: []const u8) Allocator.Error![]u8 {
    return std.fmt.allocPrint(alloc, "{s}.lock", .{path});
}

/// The lock a read-modify-write of auth.json holds.
///
/// pi's lock is a directory next to the file (`mkdir` is the atomic
/// primitive), so a second holder gets `ELOCKED` and retries. It is held
/// across the read, the refresh and the write: two pz/pi processes refresh a
/// credential once, not twice, and neither loses the other's entries.
pub const Lock = struct {
    alloc: Allocator,
    path: []u8,

    pub fn acquire(alloc: Allocator, path: []const u8, opts: LockOpts) !Lock {
        const owned = try alloc.dupe(u8, path);
        errdefer alloc.free(owned);
        const deadline = iog.unixMilli() + @as(i64, opts.wait_ms);
        var retry_ms: u32 = @max(1, opts.retry_ms);
        while (true) {
            iog.makeDirAbsolute(owned) catch |err| switch (err) {
                error.PathAlreadyExists => {
                    if (iog.unixMilli() >= deadline) return error.AuthStoreBusy;
                    try iog.sleepNs(@as(u64, retry_ms) * std.time.ns_per_ms);
                    retry_ms = @min(retry_ms * 2, 1000);
                    continue;
                },
                else => return err,
            };
            return .{ .alloc = alloc, .path = owned };
        }
    }

    pub fn release(self: *Lock) void {
        // Best effort: a lock its holder cannot remove is pi's stale lock, and
        // the next holder's wait is what closes it.
        if (std.fs.path.dirname(self.path)) |dir_path| {
            if (std.Io.Dir.openDirAbsolute(iog.get(), dir_path, .{})) |opened| {
                var dir = opened;
                dir.deleteDir(iog.get(), std.fs.path.basename(self.path)) catch {};
                dir.close(iog.get());
            } else |_| {}
        }
        self.alloc.free(self.path);
        self.* = undefined;
    }
};

/// Read the file's bytes, or null when it is not there.
fn readRaw(ar: Allocator, path: []const u8) !?[]u8 {
    const file = iog.openFileAbsolute(path, .{}) catch |err| switch (err) {
        error.FileNotFound => return null,
        else => return err,
    };
    defer iog.close(file);
    return iog.readFileAllocHandle(ar, file, max_bytes) catch |err| switch (err) {
        error.StreamTooLong => return error.AuthFileTooLarge,
        else => return err,
    };
}

/// The parent directory of `path`, created the way pi creates the agent
/// directory (0700).
fn ensureParentDir(ar: Allocator, path: []const u8) !void {
    const dir_path = std.fs.path.dirname(path) orelse return;
    const owned = try ar.dupe(u8, dir_path);
    try fs_secure.ensureDirPath(owned);
}

/// Write one provider's credential into the file, keeping every other entry.
///
/// `null` removes the entry, which is pi's `/logout`. The file is written in
/// pi's `JSON.stringify(data, null, 2)` shape, so an entry pz does not model
/// (an `env` block, a field pi added later) survives the write.
///
/// The caller holds the file's lock (`Lock.acquire`): pi writes the new
/// credential before it releases the lock, so a concurrent reader never sees
/// the old one. `write` is this function under a lock of its own.
pub fn writeLocked(alloc: Allocator, path: []const u8, provider: []const u8, credential: ?Credential) !void {
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    const ar = arena.allocator();

    try ensureParentDir(ar, path);

    // pi's `parseStorageData`: the whole file is one object of entries; a file
    // that is not one is refused, never overwritten.
    var value: std.json.Value = blk: {
        const raw = (try readRaw(ar, path)) orelse break :blk .{ .object = .empty };
        const body = if (std.mem.startsWith(u8, raw, "\xef\xbb\xbf")) raw[3..] else raw;
        break :blk std.json.parseFromSliceLeaky(std.json.Value, ar, body, .{}) catch
            return error.InvalidAuthFile;
    };
    if (value != .object) return error.InvalidAuthFile;

    if (credential) |cred| {
        try value.object.put(ar, provider, try credentialValue(ar, cred));
    } else {
        _ = value.object.orderedRemove(provider);
    }

    const text = try std.json.Stringify.valueAlloc(ar, value, .{ .whitespace = .indent_2 });
    try atomicWrite(ar, path, text);
}

/// `writeLocked` under the file's lock.
///
/// The parent directory exists before the lock is taken, the way pi's
/// `withLock` creates it first: `mkdir` of the lock needs somewhere to land.
pub fn write(alloc: Allocator, path: []const u8, provider: []const u8, credential: ?Credential, opts: LockOpts) !void {
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    try ensureParentDir(arena.allocator(), path);
    const lock_path = try lockPath(alloc, path);
    defer alloc.free(lock_path);
    var held = try Lock.acquire(alloc, lock_path, opts);
    defer held.release();
    return writeLocked(alloc, path, provider, credential);
}

/// One credential as pi's `auth.json` stores it. Field order is pi's:
/// `{type, access, refresh, expires, accountId}` for OAuth (the account id
/// only where pi's flow derives one) and `{type, key, env}` for an API key.
fn credentialValue(ar: Allocator, credential: Credential) Allocator.Error!std.json.Value {
    var obj: std.json.ObjectMap = .empty;
    switch (credential) {
        .oauth => |oauth| {
            try obj.put(ar, "type", .{ .string = "oauth" });
            try obj.put(ar, "access", .{ .string = try ar.dupe(u8, oauth.access) });
            try obj.put(ar, "refresh", .{ .string = try ar.dupe(u8, oauth.refresh) });
            try obj.put(ar, "expires", .{ .integer = oauth.expires });
            if (oauth.account_id) |id| try obj.put(ar, "accountId", .{ .string = try ar.dupe(u8, id) });
            if (oauth.project_id) |id| try obj.put(ar, "projectId", .{ .string = try ar.dupe(u8, id) });
        },
        .api_key => |plain| {
            try obj.put(ar, "type", .{ .string = "api_key" });
            try obj.put(ar, "key", .{ .string = try ar.dupe(u8, plain.spec) });
            if (plain.env.len > 0) {
                var env: std.json.ObjectMap = .empty;
                for (plain.env) |value| {
                    try env.put(ar, try ar.dupe(u8, value.name), .{ .string = try ar.dupe(u8, value.value) });
                }
                try obj.put(ar, "env", .{ .object = env });
            }
        },
    }
    return .{ .object = obj };
}

/// pi's write: temp file, fsync, rename, 0600.
fn atomicWrite(ar: Allocator, path: []const u8, text: []const u8) !void {
    const dir_path = std.fs.path.dirname(path) orelse return error.InvalidAuthFile;
    const owned = try ar.dupe(u8, dir_path);
    var dir = if (std.fs.path.isAbsolute(owned))
        try std.Io.Dir.openDirAbsolute(iog.get(), owned, .{})
    else
        try iog.cwd().openDir(iog.get(), owned, .{});
    defer dir.close(iog.get());
    try fs_secure.atomicWriteAt(dir, std.fs.path.basename(path), text);
}

// ── Tests ──────────────────────────────────────────────────────────────

const testing = std.testing;

fn testEnv(name: []const u8) ?[]const u8 {
    if (std.mem.eql(u8, name, "PI_PROFILE_KEY")) return "key-from-env";
    return null;
}

test "PI140-PROFILE-AUTH a missing auth.json is an empty store, not an error" {
    const a = testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try iog.realpathAlloc(a, tmp.dir, ".");
    defer a.free(root);
    const path = try std.fs.path.join(a, &.{ root, "absent.json" });
    defer a.free(path);
    var file = try load(a, path);
    defer file.deinit();
    try testing.expectEqual(@as(usize, 0), file.entries.len);
    try testing.expect(file.get("anthropic") == null);
}

test "PI140-PROFILE-AUTH pi's two credential shapes, and pi's order" {
    const a = testing.allocator;
    var file = try parse(a,
        \\{"anthropic":{"type":"oauth","access":"sk-ant-oat01-access","refresh":"refresh-1","expires":1770000000000},
        \\ "openai-codex":{"type":"oauth","access":"codex-access","refresh":"refresh-2","expires":1770000000000},
        \\ "acme":{"type":"api_key","key":"$PI_PROFILE_KEY","env":{"PI_PROFILE_KEY":"key-from-entry-env"}}}
    );
    defer file.deinit();
    try testing.expectEqual(@as(usize, 3), file.entries.len);
    const anthropic = file.get("anthropic").?;
    try testing.expectEqualStrings("sk-ant-oat01-access", anthropic.oauth.access);
    try testing.expectEqualStrings("refresh-1", anthropic.oauth.refresh);
    try testing.expectEqual(@as(i64, 1770000000000), anthropic.oauth.expires);
    // The entry's own env block wins over the process environment.
    const resolved = try resolve(a, file.get("acme").?, &testEnv, null);
    defer resolved.deinit(a);
    try testing.expectEqualStrings("key-from-entry-env", resolved.api_key);
    // Every provider id is listed, which is pi's availability rule.
    const names = try file.providers(a);
    defer a.free(names);
    try testing.expectEqual(@as(usize, 3), names.len);
}

test "PI140-PROFILE-AUTH a literal key and a command key" {
    const a = testing.allocator;
    var file = try parse(a,
        \\{"literal":{"type":"api_key","key":"sk-literal"},
        \\ "commanded":{"type":"api_key","key":"!print-key"},
        \\ "empty":{"type":"api_key"}}
    );
    defer file.deinit();
    const literal = try resolve(a, file.get("literal").?, &testEnv, null);
    defer literal.deinit(a);
    try testing.expectEqualStrings("sk-literal", literal.api_key);

    const Runner = struct {
        fn run(alloc: Allocator, argv: []const []const u8, _: usize) error{OutOfMemory}!?[]u8 {
            if (argv.len != 1 or !std.mem.eql(u8, argv[0], "print-key")) return null;
            return try alloc.dupe(u8, "sk-from-command");
        }
    };
    const commanded = try resolve(a, file.get("commanded").?, &testEnv, &Runner.run);
    defer commanded.deinit(a);
    try testing.expectEqualStrings("sk-from-command", commanded.api_key);

    // pi allows a key-less entry in the file, but it resolves to nothing: a
    // provider with no usable key is not credentialed.
    try testing.expectError(error.InvalidCredential, resolve(a, file.get("empty").?, &testEnv, null));
}

test "PI140-PROFILE-AUTH an entry that is not pi's shape is an error, never a silent skip" {
    const a = testing.allocator;
    // pi: `Invalid auth.json credential for provider "<id>"`.
    try testing.expectError(error.InvalidCredential, parse(a,
        \\{"broken":{"type":"oauth","access":"x"}}
    ));
    try testing.expectError(error.InvalidCredential, parse(a,
        \\{"broken":{"type":"weird"}}
    ));
    try testing.expectError(error.InvalidCredential, parse(a,
        \\{"broken":"a string"}
    ));
    try testing.expectError(error.InvalidAuthFile, parse(a,
        \\[{"type":"api_key","key":"k"}]
    ));
}

test "PI140-P28-auth-write-is-pis-format-and-keeps-every-entry" {
    const a = testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try iog.makePath(tmp.dir, "profile");
    const root = try iog.realpathAlloc(a, tmp.dir, "profile");
    defer a.free(root);
    const path = try std.fs.path.join(a, &.{ root, "auth.json" });
    defer a.free(path);
    try iog.writeFile(tmp.dir, "profile/auth.json",
        \\{"acme":{"type":"api_key","key":"$ACME_KEY","env":{"ACME_KEY":"from-env"}},"openai-codex":{"type":"oauth","access":"codex-access","refresh":"codex-refresh","expires":4102444800000}}
    );

    // pi's `/login anthropic <key>`: one entry replaced, the rest as they were.
    try write(a, path, "anthropic", .{ .api_key = .{ .spec = "sk-ant-api03-fixture" } }, .{});
    var file = try load(a, path);
    defer file.deinit();
    try testing.expectEqualStrings("sk-ant-api03-fixture", file.get("anthropic").?.api_key.spec);
    try testing.expectEqualStrings("$ACME_KEY", file.get("acme").?.api_key.spec);
    try testing.expectEqualStrings("from-env", file.get("acme").?.api_key.env[0].value);
    try testing.expectEqualStrings("codex-refresh", file.get("openai-codex").?.oauth.refresh);

    // The text is pi's `JSON.stringify(data, null, 2)`.
    const bytes = blk: {
        const opened = try iog.openFileAbsolute(path, .{});
        defer iog.close(opened);
        break :blk try iog.readFileAllocHandle(a, opened, 1024 * 1024);
    };
    defer a.free(bytes);
    try testing.expectEqualStrings(
        \\{
        \\  "acme": {
        \\    "type": "api_key",
        \\    "key": "$ACME_KEY",
        \\    "env": {
        \\      "ACME_KEY": "from-env"
        \\    }
        \\  },
        \\  "openai-codex": {
        \\    "type": "oauth",
        \\    "access": "codex-access",
        \\    "refresh": "codex-refresh",
        \\    "expires": 4102444800000
        \\  },
        \\  "anthropic": {
        \\    "type": "api_key",
        \\    "key": "sk-ant-api03-fixture"
        \\  }
        \\}
    , bytes);

    // pi's `/logout`: the entry goes, its neighbours stay.
    try write(a, path, "openai-codex", null, .{});
    var after = try load(a, path);
    defer after.deinit();
    try testing.expect(after.get("openai-codex") == null);
    try testing.expectEqualStrings("sk-ant-api03-fixture", after.get("anthropic").?.api_key.spec);
    try testing.expectEqualStrings("$ACME_KEY", after.get("acme").?.api_key.spec);
}

test "PI140-P28-auth-write-creates-a-missing-store" {
    const a = testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try iog.realpathAlloc(a, tmp.dir, ".");
    defer a.free(root);
    // A profile with no auth.json yet: pi creates the file with the entry.
    const path = try std.fs.path.join(a, &.{ root, "profile", "auth.json" });
    defer a.free(path);
    try write(a, path, "anthropic", .{ .oauth = .{
        .access = "sk-ant-oat01-fixture",
        .refresh = "refresh-fixture",
        .expires = 4102444800000,
    } }, .{});
    var file = try load(a, path);
    defer file.deinit();
    try testing.expectEqualStrings("sk-ant-oat01-fixture", file.get("anthropic").?.oauth.access);
    try testing.expect(file.get("anthropic").?.oauth.account_id == null);
}

test "PI140-P28-auth-lock-is-pis-directory-and-a-second-holder-waits" {
    const a = testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try iog.realpathAlloc(a, tmp.dir, ".");
    defer a.free(root);
    const path = try std.fs.path.join(a, &.{ root, "auth.json" });
    defer a.free(path);
    const lock_path = try lockPath(a, path);
    defer a.free(lock_path);

    var held = try Lock.acquire(a, lock_path, .{});
    // pi's lock is `<auth.json>.lock`, a directory: `mkdir` is the atomic
    // primitive, and a second holder sees the file already there.
    try testing.expect(std.mem.endsWith(u8, lock_path, ".lock"));
    try testing.expectError(error.PathAlreadyExists, iog.makeDirAbsolute(lock_path));
    // Bounded: a holder that never releases makes the waiter give up.
    try testing.expectError(error.AuthStoreBusy, Lock.acquire(a, lock_path, .{ .wait_ms = 50, .retry_ms = 1 }));
    held.release();
    try testing.expectError(error.FileNotFound, iog.accessAbsolute(lock_path, .{}));

    // Nobody holds it now.
    var again = try Lock.acquire(a, lock_path, .{});
    again.release();
}
