//! Credential resolver behind `pz auth print-api-key|print-bearer-token`: the
//! `auth_cmd.Resolver` seam wired to the real stores.
//!
//! Lookup order for a provider:
//! - The stored credential in ~/.pz/auth.json, read through auth_load. A stored
//!   OAuth token is printed only while it is unexpired. An expired token is an
//!   error: this command does no network work, and pz refreshes an expired token
//!   before its next request, so the user runs pz once and retries.
//! - Then the apiKey of a provider the user declares in ~/.pz/models.json: a
//!   literal, a `$VAR` environment reference, or a `!command`.
//!
//! Decisions made on purpose:
//! - models.json is parsed before any lookup. A malformed file fails the command
//!   even when auth.json holds the key, so a broken user config is reported and
//!   never silently skipped. Stored-first precedence holds whenever both files load.
//! - A `!command` runs the user's own program: argv split on whitespace, no shell,
//!   no approval gate. It runs only from this explicit `pz auth` run. Nothing at
//!   startup may call it without a gate.
//! - Only a missing auth.json means "no stored credential". An unreadable or
//!   oversized file is an error, so the models.json key is never printed in its place.
//!
//! Errors name the provider and the reason. No error text carries a key.
const std = @import("std");
const iog = @import("iog");
const auth = @import("../core/providers/auth.zig");
const auth_load = @import("../core/providers/auth_load.zig");
const models_json = @import("../core/providers/models_json.zig");
const core_models = @import("../core/providers/models.zig");
const auth_cmd = @import("auth_cmd.zig");
const config = @import("config.zig");
const report = @import("report.zig");

/// What the resolver reads from. `home` is the directory that holds `.pz/`.
pub const Inputs = struct {
    home: ?[]const u8,
    env: models_json.EnvLookup,
    runner: models_json.CommandRunner,
};

/// The state behind the injected `auth_cmd.Resolver` for one run.
const Store = struct {
    /// Owns every string the lookups return; the run frees it at the end.
    arena: std.mem.Allocator,
    home: ?[]const u8,
    registry: models_json.Registry,
    env: models_json.EnvLookup,

    fn fetch(ctx: ?*anyopaque, provider: []const u8, kind: auth_cmd.Kind) anyerror!auth_cmd.Outcome {
        const self: *Store = @ptrCast(@alignCast(ctx.?));
        return self.lookup(provider, kind);
    }

    fn resolver(self: *Store) auth_cmd.Resolver {
        return .{ .ctx = self, .fetch = fetch };
    }

    fn lookup(self: *const Store, provider: []const u8, kind: auth_cmd.Kind) anyerror!auth_cmd.Outcome {
        // Stored credentials first. Only the auth file is read, never the environment.
        if (std.meta.stringToEnum(auth.Provider, provider)) |p| {
            if (self.home) |home| {
                const stored = auth_load.loadFileAuthForProvider(self.arena, home, p) catch |err| switch (err) {
                    error.AuthNotFound => null,
                    else => return err,
                };
                if (stored) |a| switch (a) {
                    .api_key => |k| {
                        if (kind == .api_key and k.len > 0) return .{ .key = k };
                        if (kind == .check and k.len > 0) {
                            return .{ .credential = .{ .kind = .api_key, .value = k } };
                        }
                    },
                    .oauth => |o| {
                        if (kind == .bearer_token and o.access.len > 0) {
                            // Expiry is unix milliseconds. A token with no expiry field is
                            // stored as 0, so it is refused too.
                            if (iog.unixMilli() >= o.expires) return error.BearerExpired;
                            return .{ .key = o.access };
                        }
                        if (kind == .check) {
                            // A check never refreshes: pz does no network work here.
                            // An expired token means the provider is not ready right
                            // now; it is not a broken state.
                            if (o.access.len == 0) return .no_key;
                            if (iog.unixMilli() >= o.expires) return .credential_unavailable;
                            return .{ .credential = .{ .kind = .oauth, .value = o.access } };
                        }
                    },
                };
            }
        }

        // Then the apiKey of a provider the user declared in models.json.
        if (!self.registry.hasProvider(provider)) return .unknown_provider;
        if (kind == .api_key or kind == .check) {
            if (try self.registry.providerKey(self.arena, provider, self.env)) |k| {
                if (kind == .check) return .{ .credential = .{ .kind = .api_key, .value = k } };
                return .{ .key = k };
            }
        }
        return .no_key;
    }
};

/// The provider a `--model` names, when no `--provider` was given.
///
/// A `provider/id` spec names its provider. A bare id belongs to the
/// provider that hosts it: a models.json provider first, then the built-in
/// table.
fn providerForModel(reg: *const models_json.Registry, model: []const u8) ?[]const u8 {
    const spec = models_json.parseModelSpec(model);
    if (spec.provider) |p| return p;
    for (reg.models) |row| {
        const name = row.provider orelse continue;
        if (std.mem.eql(u8, row.id, spec.id)) return name;
    }
    if (core_models.findModel(spec.id)) |m| return @tagName(m.provider);
    return null;
}

/// The report `pz auth check` prints, and the status it ends with.
pub const CheckReport = struct {
    /// The exact stdout payload.
    text: []u8,
    /// 0 ready, 1 not ready, 2 invalid.
    code: u8,
};

/// The check for `argv`, without writing it and without ending the process.
/// The caller owns `text`.
pub fn checkReport(alloc: std.mem.Allocator, inputs: Inputs, argv: []const []const u8) !CheckReport {
    const req = try auth_cmd.parse(argv);

    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();

    var reg = try loadRegistry(alloc, inputs);
    defer reg.deinit();

    var store = Store{
        .arena = arena.allocator(),
        .home = inputs.home,
        .registry = reg,
        .env = inputs.env,
    };

    const provider = resolveCheckProvider(req, &store);
    if (provider == null) {
        // The model names no provider pz knows: the report says so, and the
        // status is "not ready".
        const result: auth_cmd.CheckResult = .{
            .status = .not_ready,
            .provider = req.model orelse "",
            .reason = .provider_not_found,
        };
        const text = try auth_cmd.renderCheck(alloc, result, req.check);
        return .{ .text = text, .code = result.status.exitCode() };
    }

    const result = try auth_cmd.runCheck(.{
        .kind = req.kind,
        .provider = provider.?,
        .model = req.model,
        .check = req.check,
    }, store.resolver());
    const text = try auth_cmd.renderCheck(alloc, result, req.check);
    return .{ .text = text, .code = result.status.exitCode() };
}

/// The provider a check runs against: the one named with `--provider`, or the
/// one the `--model` belongs to.
fn resolveCheckProvider(req: auth_cmd.Request, store: *const Store) ?[]const u8 {
    if (req.provider.len > 0) return req.provider;
    const model = req.model orelse return null;
    return providerForModel(&store.registry, model);
}

/// The bytes `pz auth ...` prints for `argv`: the credential and one newline,
/// nothing else. The caller owns the result.
///
/// `pz auth check` is the one exception: it owns its exit status, so it
/// writes the report and ends the process itself. The caller would
/// otherwise end it with 0, which would hide a provider that is not ready.
pub fn print(alloc: std.mem.Allocator, inputs: Inputs, argv: []const []const u8) anyerror![]u8 {
    const req = try auth_cmd.parse(argv);

    if (req.kind == .check) {
        const outcome = checkReport(alloc, inputs, argv) catch |err| {
            const msg = failureText(alloc, argv, err) catch "error: pz auth check failed\n";
            iog.stderrWrite(msg) catch {};
            std.process.exit(2);
        };
        iog.stdoutWrite(outcome.text) catch {
            iog.stderrWrite("error: pz could not write the auth check report\n") catch {};
            std.process.exit(2);
        };
        std.process.exit(outcome.code);
    }

    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();

    var reg = try loadRegistry(alloc, inputs);
    defer reg.deinit();

    var store = Store{
        .arena = arena.allocator(),
        .home = inputs.home,
        .registry = reg,
        .env = inputs.env,
    };

    // `--model` names the provider when `--provider` did not: the credential
    // belongs to the provider that hosts the model.
    const provider = if (req.provider.len > 0) req.provider else blk: {
        const model = req.model orelse return error.MissingProvider;
        break :blk providerForModel(&store.registry, model) orelse return error.UnknownProvider;
    };

    const key = try auth_cmd.resolve(.{
        .kind = req.kind,
        .provider = provider,
        .model = req.model,
        .check = req.check,
    }, store.resolver());

    const out = try alloc.alloc(u8, key.len + 1);
    errdefer alloc.free(out);
    _ = try auth_cmd.render(out, key);
    return out;
}

/// The registry `--provider` resolves against: the providers auth knows, plus
/// the user's ~/.pz/models.json when there is one. A file that exists but does
/// not parse is an error, never an empty registry.
fn loadRegistry(alloc: std.mem.Allocator, inputs: Inputs) !models_json.Registry {
    var cfg: ?models_json.Config = null;
    errdefer if (cfg) |*c| c.deinit();
    if (try config.modelsFilePath(alloc, inputs.home)) |path| {
        defer alloc.free(path);
        cfg = try models_json.loadFromPath(iog.get(), alloc, path);
    }
    return models_json.buildRegistry(alloc, .{ .providers = &auth.provider_names }, cfg, inputs.runner);
}

/// Exit status for a failed `pz auth`: 2 for a malformed command line, 1 otherwise.
pub fn exitCode(err: anyerror) u8 {
    return switch (err) {
        error.MissingAction,
        error.UnknownAction,
        error.MissingProvider,
        error.MissingProviderValue,
        error.DuplicateProvider,
        error.MissingModelValue,
        error.DuplicateModel,
        error.UnexpectedArg,
        => 2,
        else => 1,
    };
}

/// The stderr text for a failed `pz auth`. It names the provider the user typed
/// and the reason, and it never carries a credential.
pub fn failureText(alloc: std.mem.Allocator, argv: []const []const u8, err: anyerror) ![]u8 {
    const provider = if (auth_cmd.parse(argv)) |req| req.provider else |_| "";
    return switch (err) {
        error.MissingAction => usageText(alloc, "expected print-api-key, print-bearer-token or check"),
        error.UnknownAction => usageText(alloc, "unknown action; expected print-api-key, print-bearer-token or check"),
        error.MissingProvider => usageText(alloc, "--provider <name> or --model <name> is required"),
        error.MissingProviderValue => usageText(alloc, "--provider needs a non-empty value"),
        error.DuplicateProvider => usageText(alloc, "--provider was given more than once"),
        error.MissingModelValue => usageText(alloc, "--model needs a non-empty value"),
        error.DuplicateModel => usageText(alloc, "--model was given more than once"),
        error.UnexpectedArg => usageText(alloc, "unexpected argument"),
        error.UnknownProvider => std.fmt.allocPrint(
            alloc,
            "error: unknown provider \"{s}\"\nnext: use anthropic, openai or google, or declare the provider in ~/.pz/models.json\n",
            .{provider},
        ),
        error.NoApiKey => std.fmt.allocPrint(
            alloc,
            "error: no API key stored for \"{s}\"\nnext: log in with /login in pz, or set apiKey for \"{s}\" in ~/.pz/models.json\n",
            .{ provider, provider },
        ),
        error.NoBearerToken => std.fmt.allocPrint(
            alloc,
            "error: no OAuth token stored for \"{s}\"\nnext: log in with /login in pz; an API key has no bearer token\n",
            .{provider},
        ),
        error.BearerExpired => std.fmt.allocPrint(
            alloc,
            "error: the stored OAuth token for \"{s}\" has expired\nnext: use pz once so it refreshes the token before its next request, then retry; or log in again with /login\n",
            .{provider},
        ),
        error.KeyUnset => std.fmt.allocPrint(
            alloc,
            "error: the apiKey for \"{s}\" in ~/.pz/models.json names an environment variable that is unset or empty, or whose value pz cannot read (too long)\nnext: export the variable with a shorter value, or put the key in the file\n",
            .{provider},
        ),
        error.CommandEmpty => std.fmt.allocPrint(
            alloc,
            "error: the apiKey for \"{s}\" in ~/.pz/models.json is a bare '!' with no command after it\nnext: write the command after the '!', or put the key in the file\n",
            .{provider},
        ),
        error.CommandNoOutput => std.fmt.allocPrint(
            alloc,
            "error: the !command apiKey for \"{s}\" in ~/.pz/models.json printed no key\nnext: run the command by hand and check that it prints the key\n",
            .{provider},
        ),
        error.CommandFailed => std.fmt.allocPrint(
            alloc,
            "error: the !command apiKey for \"{s}\" in ~/.pz/models.json did not run, exited non-zero, or printed more than 4096 bytes\nnext: run the command by hand and check that it prints only the key\n",
            .{provider},
        ),
        error.AuthCorrupt => std.fmt.allocPrint(
            alloc,
            "error: ~/.pz/auth.json is not valid, or has unknown fields\nnext: fix the file; pz will not pick a credential from it\n",
            .{},
        ),
        else => report.cli(alloc, "print credential", err),
    };
}

fn usageText(alloc: std.mem.Allocator, reason: []const u8) ![]u8 {
    return std.fmt.allocPrint(
        alloc,
        "error: {s}\nusage: pz auth print-api-key|print-bearer-token|check --provider <name> [--model <name>]\n",
        .{reason},
    );
}

// ── Tests ──────────────────────────────────────────────────────────────

/// Writes `data` to `<tmp>/.pz/<name>`, creating `.pz/` on first use.
fn writePz(tmp: std.testing.TmpDir, name: []const u8, data: []const u8) !void {
    try tmp.dir.createDirPath(iog.get(), ".pz");
    var buf: [64]u8 = undefined;
    const sub = try std.fmt.bufPrint(&buf, ".pz/{s}", .{name});
    try tmp.dir.writeFile(iog.get(), .{ .sub_path = sub, .data = data });
}

/// Environment for the tests: one variable is set, the rest are unset. No test
/// reads the real environment.
fn fakeEnv(name: []const u8) ?[]const u8 {
    if (std.mem.eql(u8, name, "ACME_KEY")) return "sk-from-env";
    return null;
}

/// `!command` runner for the tests: `key-helper` prints a key, `silent-helper`
/// prints nothing, and any other command fails. Output is owned by `alloc`, as
/// the runner contract requires.
fn fakeRunner(alloc: std.mem.Allocator, argv: []const []const u8, max_bytes: usize) error{OutOfMemory}!?[]u8 {
    _ = max_bytes;
    if (argv.len == 0) return null;
    if (std.mem.eql(u8, argv[0], "silent-helper")) return try alloc.dupe(u8, "");
    if (!std.mem.eql(u8, argv[0], "key-helper")) return null;
    return try alloc.dupe(u8, "sk-from-command");
}

fn printFor(alloc: std.mem.Allocator, home: ?[]const u8, argv: []const []const u8) anyerror![]u8 {
    return print(alloc, .{ .home = home, .env = &fakeEnv, .runner = &fakeRunner }, argv);
}

fn checkFor(alloc: std.mem.Allocator, home: ?[]const u8, argv: []const []const u8) !CheckReport {
    return checkReport(alloc, .{ .home = home, .env = &fakeEnv, .runner = &fakeRunner }, argv);
}

test "print-api-key prints the stored api key and nothing else" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try writePz(tmp, "auth.json", "{\"openai\":{\"type\":\"api_key\",\"key\":\"sk-stored-openai\"}}");
    const home = try iog.realpathAlloc(std.testing.allocator, tmp.dir, ".");
    defer std.testing.allocator.free(home);

    const out = try printFor(std.testing.allocator, home, &.{ "auth", "print-api-key", "--provider", "openai" });
    defer std.testing.allocator.free(out);
    try std.testing.expectEqualStrings("sk-stored-openai\n", out);
}

test "print-bearer-token prints the stored OAuth access token and nothing else" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    // Expiry is far in the future (unix ms, year 2286), so the token is live.
    try writePz(tmp, "auth.json", "{\"anthropic\":{\"type\":\"oauth\",\"access\":\"oa-stored-access\",\"refresh\":\"oa-refresh\",\"expires\":9999999999999}}");
    const home = try iog.realpathAlloc(std.testing.allocator, tmp.dir, ".");
    defer std.testing.allocator.free(home);

    const out = try printFor(std.testing.allocator, home, &.{ "auth", "print-bearer-token", "--provider", "anthropic" });
    defer std.testing.allocator.free(out);
    try std.testing.expectEqualStrings("oa-stored-access\n", out);
}

test "an expired OAuth token is refused, not printed" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    // expires 123 is 1970: long past.
    try writePz(tmp, "auth.json", "{\"anthropic\":{\"type\":\"oauth\",\"access\":\"oa-stale-access\",\"refresh\":\"r\",\"expires\":123}}");
    const home = try iog.realpathAlloc(std.testing.allocator, tmp.dir, ".");
    defer std.testing.allocator.free(home);

    try std.testing.expectError(
        error.BearerExpired,
        printFor(std.testing.allocator, home, &.{ "auth", "print-bearer-token", "--provider", "anthropic" }),
    );
}

test "an API key is not a bearer token and an OAuth token is not an API key" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try writePz(tmp, "auth.json", "{\"openai\":{\"type\":\"api_key\",\"key\":\"sk-stored-openai\"}," ++
        "\"anthropic\":{\"type\":\"oauth\",\"access\":\"oa-stored-access\",\"refresh\":\"r\",\"expires\":123}}");
    const home = try iog.realpathAlloc(std.testing.allocator, tmp.dir, ".");
    defer std.testing.allocator.free(home);

    try std.testing.expectError(
        error.NoBearerToken,
        printFor(std.testing.allocator, home, &.{ "auth", "print-bearer-token", "--provider", "openai" }),
    );
    try std.testing.expectError(
        error.NoApiKey,
        printFor(std.testing.allocator, home, &.{ "auth", "print-api-key", "--provider", "anthropic" }),
    );
}

test "an unknown provider is an error and prints nothing" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try iog.realpathAlloc(std.testing.allocator, tmp.dir, ".");
    defer std.testing.allocator.free(home);

    try std.testing.expectError(
        error.UnknownProvider,
        printFor(std.testing.allocator, home, &.{ "auth", "print-api-key", "--provider", "nope" }),
    );
}

// ── The check ──────────────────────────────────────────────────────────

test "print-api-key takes the provider from --model" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try writePz(tmp, "auth.json", "{\"openai\":{\"type\":\"api_key\",\"key\":\"sk-stored-openai\"}}");
    const home = try iog.realpathAlloc(std.testing.allocator, tmp.dir, ".");
    defer std.testing.allocator.free(home);

    const out = try printFor(std.testing.allocator, home, &.{ "auth", "print-api-key", "--model", "openai/gpt-4o" });
    defer std.testing.allocator.free(out);
    try std.testing.expectEqualStrings("sk-stored-openai\n", out);
}

test "the provider's own env block resolves the key before the process environment" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try writePz(tmp, "auth.json",
        \\{"openai":{"type":"api_key","key":"$ACME_KEY","env":{"ACME_KEY":"sk-from-the-block"}}}
    );
    const home = try iog.realpathAlloc(std.testing.allocator, tmp.dir, ".");
    defer std.testing.allocator.free(home);

    const out = try printFor(std.testing.allocator, home, &.{ "auth", "print-api-key", "--provider", "openai" });
    defer std.testing.allocator.free(out);
    try std.testing.expectEqualStrings("sk-from-the-block\n", out);
}

test "a stored key that names no env block is used as it stands" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try writePz(tmp, "auth.json", "{\"openai\":{\"type\":\"api_key\",\"key\":\"sk-stored-openai\"}}");
    const home = try iog.realpathAlloc(std.testing.allocator, tmp.dir, ".");
    defer std.testing.allocator.free(home);

    const out = try printFor(std.testing.allocator, home, &.{ "auth", "print-api-key", "--provider", "openai" });
    defer std.testing.allocator.free(out);
    try std.testing.expectEqualStrings("sk-stored-openai\n", out);
}

test "auth check reports a ready provider and never prints the key" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try writePz(tmp, "auth.json", "{\"openai\":{\"type\":\"api_key\",\"key\":\"sk-stored-openai\"}}");
    const home = try iog.realpathAlloc(std.testing.allocator, tmp.dir, ".");
    defer std.testing.allocator.free(home);

    const outcome = try checkFor(std.testing.allocator, home, &.{ "auth", "check", "--provider", "openai" });
    defer std.testing.allocator.free(outcome.text);
    try std.testing.expectEqual(@as(u8, 0), outcome.code);
    try std.testing.expectEqualStrings("ready\n", outcome.text);
    // The key never reaches the report.
    try std.testing.expect(std.mem.indexOf(u8, outcome.text, "sk-stored-openai") == null);
}

test "auth check reports a provider with no credential as not ready" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try iog.realpathAlloc(std.testing.allocator, tmp.dir, ".");
    defer std.testing.allocator.free(home);

    const outcome = try checkFor(std.testing.allocator, home, &.{ "auth", "check", "--provider", "openai" });
    defer std.testing.allocator.free(outcome.text);
    try std.testing.expectEqual(@as(u8, 1), outcome.code);
    try std.testing.expectEqualStrings("not_ready\n", outcome.text);
}

test "auth check takes the provider from --model" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try writePz(tmp, "auth.json", "{\"openai\":{\"type\":\"api_key\",\"key\":\"sk-stored-openai\"}}");
    const home = try iog.realpathAlloc(std.testing.allocator, tmp.dir, ".");
    defer std.testing.allocator.free(home);

    // A `provider/id` spec names its provider.
    const qualified = try checkFor(std.testing.allocator, home, &.{ "auth", "check", "--model", "openai/gpt-4o" });
    defer std.testing.allocator.free(qualified.text);
    try std.testing.expectEqual(@as(u8, 0), qualified.code);
    try std.testing.expectEqualStrings("ready\n", qualified.text);

    // A bare built-in id belongs to the provider that hosts it.
    const bare = try checkFor(std.testing.allocator, home, &.{ "auth", "check", "--model", "claude-opus-4-6" });
    defer std.testing.allocator.free(bare.text);
    try std.testing.expectEqual(@as(u8, 1), bare.code);
}

test "auth check prints the credential only when the user asks for it" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try writePz(tmp, "auth.json", "{\"openai\":{\"type\":\"api_key\",\"key\":\"sk-stored-openai\"}}");
    const home = try iog.realpathAlloc(std.testing.allocator, tmp.dir, ".");
    defer std.testing.allocator.free(home);

    const plain = try checkFor(std.testing.allocator, home, &.{ "auth", "check", "--provider", "openai" });
    defer std.testing.allocator.free(plain.text);
    try std.testing.expect(std.mem.indexOf(u8, plain.text, "sk-stored-openai") == null);

    const asked = try checkFor(std.testing.allocator, home, &.{ "auth", "check", "--provider", "openai", "--credentials" });
    defer std.testing.allocator.free(asked.text);
    try std.testing.expectEqual(@as(u8, 0), asked.code);
    try std.testing.expectEqualStrings("sk-stored-openai\n", asked.text);
}

test "auth check in json names the status, the provider and the reason" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try iog.realpathAlloc(std.testing.allocator, tmp.dir, ".");
    defer std.testing.allocator.free(home);

    const outcome = try checkFor(std.testing.allocator, home, &.{ "auth", "check", "--provider", "openai", "--json" });
    defer std.testing.allocator.free(outcome.text);
    try std.testing.expectEqual(@as(u8, 1), outcome.code);
    try std.testing.expectEqualStrings(
        "{\"status\":\"not_ready\",\"provider\":\"openai\",\"reason\":\"credentials_not_configured\"}\n",
        outcome.text,
    );
}

test "auth check reports an expired OAuth token as not ready, not as broken" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    // expires 123 is 1970: long past.
    try writePz(tmp, "auth.json", "{\"anthropic\":{\"type\":\"oauth\",\"access\":\"oa-stale-access\",\"refresh\":\"r\",\"expires\":123}}");
    const home = try iog.realpathAlloc(std.testing.allocator, tmp.dir, ".");
    defer std.testing.allocator.free(home);

    const outcome = try checkFor(std.testing.allocator, home, &.{ "auth", "check", "--provider", "anthropic", "--json" });
    defer std.testing.allocator.free(outcome.text);
    try std.testing.expectEqual(@as(u8, 1), outcome.code);
    try std.testing.expectEqualStrings(
        "{\"status\":\"not_ready\",\"provider\":\"anthropic\",\"reason\":\"credential_not_available\"}\n",
        outcome.text,
    );
    // The stale token never reaches the report.
    try std.testing.expect(std.mem.indexOf(u8, outcome.text, "oa-stale-access") == null);
}

test "no HOME means no stored credential and no models.json" {
    try std.testing.expectError(
        error.NoApiKey,
        printFor(std.testing.allocator, null, &.{ "auth", "print-api-key", "--provider", "openai" }),
    );
}

test "a custom provider prints the literal models.json apiKey, never as a bearer token" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try writePz(tmp, "models.json",
        \\{"acme": {"baseUrl": "https://api.acme.test/v1", "api": "openai-completions",
        \\  "apiKey": "sk-literal-acme", "models": [{"id": "acme-large", "name": "Acme Large"}]}}
    );
    const home = try iog.realpathAlloc(std.testing.allocator, tmp.dir, ".");
    defer std.testing.allocator.free(home);

    const out = try printFor(std.testing.allocator, home, &.{ "auth", "print-api-key", "--provider", "acme" });
    defer std.testing.allocator.free(out);
    try std.testing.expectEqualStrings("sk-literal-acme\n", out);

    try std.testing.expectError(
        error.NoBearerToken,
        printFor(std.testing.allocator, home, &.{ "auth", "print-bearer-token", "--provider", "acme" }),
    );
}

test "an apiKey that names an env var reads it through the injected lookup, and an unset one fails" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try writePz(tmp, "models.json",
        \\{"acme": {"baseUrl": "https://api.acme.test/v1", "api": "openai-completions", "apiKey": "$ACME_KEY"},
        \\ "other": {"baseUrl": "https://other.test/v1", "api": "openai-completions", "apiKey": "$OTHER_KEY"}}
    );
    const home = try iog.realpathAlloc(std.testing.allocator, tmp.dir, ".");
    defer std.testing.allocator.free(home);

    const out = try printFor(std.testing.allocator, home, &.{ "auth", "print-api-key", "--provider", "acme" });
    defer std.testing.allocator.free(out);
    try std.testing.expectEqualStrings("sk-from-env\n", out);

    try std.testing.expectError(
        error.KeyUnset,
        printFor(std.testing.allocator, home, &.{ "auth", "print-api-key", "--provider", "other" }),
    );
}

test "a !command apiKey runs through the runner, and a failing command is an error" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try writePz(tmp, "models.json",
        \\{"acme": {"baseUrl": "https://api.acme.test/v1", "api": "openai-completions", "apiKey": "!key-helper --print"},
        \\ "bad": {"baseUrl": "https://bad.test/v1", "api": "openai-completions", "apiKey": "!other-tool"}}
    );
    const home = try iog.realpathAlloc(std.testing.allocator, tmp.dir, ".");
    defer std.testing.allocator.free(home);

    const out = try printFor(std.testing.allocator, home, &.{ "auth", "print-api-key", "--provider", "acme" });
    defer std.testing.allocator.free(out);
    try std.testing.expectEqualStrings("sk-from-command\n", out);

    try std.testing.expectError(
        error.CommandFailed,
        printFor(std.testing.allocator, home, &.{ "auth", "print-api-key", "--provider", "bad" }),
    );
}

test "a bare ! apiKey and a !command that prints nothing each fail with their own error" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try writePz(tmp, "models.json",
        \\{"bare": {"baseUrl": "https://bare.test/v1", "api": "openai-completions", "apiKey": "!"},
        \\ "blank": {"baseUrl": "https://blank.test/v1", "api": "openai-completions", "apiKey": "!   "},
        \\ "silent": {"baseUrl": "https://silent.test/v1", "api": "openai-completions", "apiKey": "!silent-helper"}}
    );
    const home = try iog.realpathAlloc(std.testing.allocator, tmp.dir, ".");
    defer std.testing.allocator.free(home);

    try std.testing.expectError(
        error.CommandEmpty,
        printFor(std.testing.allocator, home, &.{ "auth", "print-api-key", "--provider", "bare" }),
    );
    try std.testing.expectError(
        error.CommandEmpty,
        printFor(std.testing.allocator, home, &.{ "auth", "print-api-key", "--provider", "blank" }),
    );
    try std.testing.expectError(
        error.CommandNoOutput,
        printFor(std.testing.allocator, home, &.{ "auth", "print-api-key", "--provider", "silent" }),
    );
}

test "a stored credential wins over the models.json apiKey for the same name" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try writePz(tmp, "auth.json", "{\"openai\":{\"type\":\"api_key\",\"key\":\"sk-stored-openai\"}}");
    try writePz(tmp, "models.json",
        \\{"openai": {"baseUrl": "https://proxy.test/v1", "api": "openai-completions", "apiKey": "sk-models-openai"}}
    );
    const home = try iog.realpathAlloc(std.testing.allocator, tmp.dir, ".");
    defer std.testing.allocator.free(home);

    const out = try printFor(std.testing.allocator, home, &.{ "auth", "print-api-key", "--provider", "openai" });
    defer std.testing.allocator.free(out);
    try std.testing.expectEqualStrings("sk-stored-openai\n", out);
}

test "a corrupt auth file fails closed instead of printing a guess" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try writePz(tmp, "auth.json", "{ not json");
    const home = try iog.realpathAlloc(std.testing.allocator, tmp.dir, ".");
    defer std.testing.allocator.free(home);

    try std.testing.expectError(
        error.AuthCorrupt,
        printFor(std.testing.allocator, home, &.{ "auth", "print-api-key", "--provider", "openai" }),
    );
}

test "an oversized auth file is an error, not a fall-through to models.json" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    // One byte past the 1 MiB cap that auth_load reads. The file exists, so it
    // is not missing, and the models.json key below must not be printed for it.
    const pad = try std.testing.allocator.alloc(u8, (1 << 20) + 1);
    defer std.testing.allocator.free(pad);
    @memset(pad, 'x');
    const body = try std.fmt.allocPrint(std.testing.allocator, "{{\"openai\":{{\"type\":\"api_key\",\"key\":\"{s}\"}}}}", .{pad});
    defer std.testing.allocator.free(body);
    try writePz(tmp, "auth.json", body);
    try writePz(tmp, "models.json",
        \\{"openai": {"baseUrl": "https://proxy.test/v1", "api": "openai-completions", "apiKey": "sk-models-openai"}}
    );
    const home = try iog.realpathAlloc(std.testing.allocator, tmp.dir, ".");
    defer std.testing.allocator.free(home);

    try std.testing.expectError(
        error.StreamTooLong,
        printFor(std.testing.allocator, home, &.{ "auth", "print-api-key", "--provider", "openai" }),
    );
}

test "a malformed models.json is an error, not an empty registry" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try writePz(tmp, "models.json", "{ not json");
    const home = try iog.realpathAlloc(std.testing.allocator, tmp.dir, ".");
    defer std.testing.allocator.free(home);

    try std.testing.expectError(
        error.SyntaxError,
        printFor(std.testing.allocator, home, &.{ "auth", "print-api-key", "--provider", "openai" }),
    );
}

test "failure text names the provider and the reason, and exit codes separate usage from runtime" {
    const alloc = std.testing.allocator;

    const unknown = try failureText(alloc, &.{ "auth", "print-api-key", "--provider", "nope" }, error.UnknownProvider);
    defer alloc.free(unknown);
    try std.testing.expect(std.mem.indexOf(u8, unknown, "unknown provider \"nope\"") != null);

    const usage = try failureText(alloc, &.{ "auth", "print-api-key" }, error.MissingProvider);
    defer alloc.free(usage);
    try std.testing.expect(std.mem.indexOf(u8, usage, "--provider <name> or --model <name> is required") != null);

    try std.testing.expectEqual(@as(u8, 1), exitCode(error.UnknownProvider));
    try std.testing.expectEqual(@as(u8, 2), exitCode(error.MissingProvider));
}

test "failure text for the command and expiry cases names its own cause, not an unset variable" {
    const alloc = std.testing.allocator;

    const bare = try failureText(alloc, &.{ "auth", "print-api-key", "--provider", "bare" }, error.CommandEmpty);
    defer alloc.free(bare);
    try std.testing.expect(std.mem.indexOf(u8, bare, "bare '!'") != null);
    try std.testing.expect(std.mem.indexOf(u8, bare, "unset") == null);

    const silent = try failureText(alloc, &.{ "auth", "print-api-key", "--provider", "silent" }, error.CommandNoOutput);
    defer alloc.free(silent);
    try std.testing.expect(std.mem.indexOf(u8, silent, "printed no key") != null);
    try std.testing.expect(std.mem.indexOf(u8, silent, "unset") == null);

    const expired = try failureText(alloc, &.{ "auth", "print-bearer-token", "--provider", "anthropic" }, error.BearerExpired);
    defer alloc.free(expired);
    try std.testing.expect(std.mem.indexOf(u8, expired, "has expired") != null);
}
