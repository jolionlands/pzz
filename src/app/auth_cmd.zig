//! `pz auth print-api-key|print-bearer-token --provider <name>` (pi parity).
//!
//! Pure module: it parses argv, asks an injected resolver for the credential,
//! and renders the exact stdout payload (the key plus one newline). It performs
//! no IO, reads no environment and touches no global state; the caller owns
//! the buffer and supplies the resolver.
const std = @import("std");

/// Subcommand word that selects this command.
pub const name = "auth";

/// Which stored credential `pz auth` prints, or which check it runs.
pub const Kind = enum {
    api_key,
    bearer_token,
    /// `pz auth check`: report whether a provider is ready, without printing
    /// a credential unless the user asks for one.
    check,

    /// The argv action word for this kind.
    pub fn action(self: Kind) []const u8 {
        return switch (self) {
            .api_key => "print-api-key",
            .bearer_token => "print-bearer-token",
            .check => "check",
        };
    }

    /// Error raised when the provider exists but holds no credential.
    pub fn noKeyError(self: Kind) Error {
        return switch (self) {
            .api_key => error.NoApiKey,
            .bearer_token => error.NoBearerToken,
            // The check never raises this: a provider without a credential is
            // a report, not an error.
            .check => error.NoApiKey,
        };
    }
};

const kind_map = std.StaticStringMap(Kind).initComptime(.{
    .{ "print-api-key", .api_key },
    .{ "print-bearer-token", .bearer_token },
    .{ "check", .check },
});

/// The flags `pz auth check` accepts. They mean nothing to the print
/// actions, which take no flags at all.
pub const CheckOptions = struct {
    /// `--json`: the report is JSON.
    json: bool = false,
    /// `--credentials`: the report carries the credential.
    credentials: bool = false,
    /// `--no-refresh`: do not refresh an expired OAuth token.
    no_refresh: bool = false,
};

/// A validated `auth <action> --provider|--model <name>` request. Borrowed
/// from argv.
pub const Request = struct {
    kind: Kind,
    /// The provider named with `--provider`. Empty when only `--model` was
    /// given: the provider then comes from the model.
    provider: []const u8,
    /// The model named with `--model`.
    model: ?[]const u8 = null,
    /// The check flags. Meaningless for the print actions.
    check: CheckOptions = .{},
};

pub const Error = error{
    /// No action word after `auth`.
    MissingAction,
    /// Action word that is neither print-api-key nor print-bearer-token.
    UnknownAction,
    /// `--provider` was not given at all.
    MissingProvider,
    /// `--provider` was given with an empty or absent value.
    MissingProviderValue,
    /// `--provider` was given more than once.
    DuplicateProvider,
    /// `--model` was given with an empty or absent value.
    MissingModelValue,
    /// `--model` was given more than once.
    DuplicateModel,
    /// The provider name is not one pz knows about.
    UnknownProvider,
    /// The provider is known but has no stored API key.
    NoApiKey,
    /// The provider is known but has no stored OAuth bearer token.
    NoBearerToken,
    /// A token that is neither the action word nor a flag of this action.
    UnexpectedArg,
    /// Caller-owned output buffer cannot hold the key plus its newline.
    NoOutputSpace,
    /// The provider's stored state is broken.
    InvalidState,
};

/// The kind of credential a provider holds.
pub const AuthType = enum {
    api_key,
    oauth,

    /// The name pi's report uses.
    pub fn word(self: AuthType) []const u8 {
        return @tagName(self);
    }
};

/// A credential the resolver found.
pub const Credential = struct {
    /// The kind of credential it is.
    kind: AuthType,
    /// The credential text. Empty when the resolver does not hand it out.
    value: []const u8 = "",
};

/// What the resolver found for a provider. Unknown-provider and no-credential
/// are distinct so auth_cmd can raise the exact error instead of guessing.
pub const Outcome = union(enum) {
    key: []const u8,
    unknown_provider,
    no_key,
    /// The provider holds a credential. The check reports its kind; the
    /// credential itself is only printed when the user asked for it.
    credential: Credential,
    /// The provider holds a credential, but it cannot be used right now.
    credential_unavailable,
    /// The provider's stored state is broken.
    invalid,
};

/// Injected credential lookup. `ctx` carries whatever the caller needs; this
/// module never reads the environment or the auth file itself.
pub const Resolver = struct {
    ctx: ?*anyopaque = null,
    fetch: *const fn (ctx: ?*anyopaque, provider: []const u8, kind: Kind) anyerror!Outcome,
};

/// True when `argv` opens the `auth` subcommand.
pub fn isSubcommand(argv: []const []const u8) bool {
    return argv.len != 0 and std.mem.eql(u8, argv[0], name);
}

/// Parses the full `auth ...` argv, including the leading `auth` token.
/// Borrowed slices point into `argv`; nothing is allocated.
pub fn parse(argv: []const []const u8) Error!Request {
    if (!isSubcommand(argv) or argv.len < 2) return error.MissingAction;
    const kind = kind_map.get(argv[1]) orelse return error.UnknownAction;

    var provider: ?[]const u8 = null;
    var model: ?[]const u8 = null;
    var check: CheckOptions = .{};
    var i: usize = 2;
    while (i < argv.len) : (i += 1) {
        const tok = argv[i];

        // Accept both `--provider X` and `--provider=X`.
        if (std.mem.eql(u8, tok, "--provider") or std.mem.startsWith(u8, tok, "--provider=")) {
            if (provider != null) return error.DuplicateProvider;
            provider = try flagValue(argv, &i, tok, "--provider=", error.MissingProviderValue);
            continue;
        }
        if (std.mem.eql(u8, tok, "--model") or std.mem.startsWith(u8, tok, "--model=")) {
            if (model != null) return error.DuplicateModel;
            model = try flagValue(argv, &i, tok, "--model=", error.MissingModelValue);
            continue;
        }
        if (std.mem.eql(u8, tok, "--json")) {
            if (kind != .check) return error.UnexpectedArg;
            check.json = true;
            continue;
        }
        if (std.mem.eql(u8, tok, "--credentials")) {
            if (kind != .check) return error.UnexpectedArg;
            check.credentials = true;
            continue;
        }
        if (std.mem.eql(u8, tok, "--no-refresh")) {
            if (kind != .check) return error.UnexpectedArg;
            check.no_refresh = true;
            continue;
        }
        return error.UnexpectedArg;
    }

    // pi's rule: an auth command needs a provider or a model to act on.
    if (provider == null and model == null) return error.MissingProvider;

    return .{
        .kind = kind,
        .provider = provider orelse "",
        .model = model,
        .check = check,
    };
}

/// The value of a flag, from `--flag value` or from the inlined
/// `--flag=value` form. `i` moves past a separate value.
fn flagValue(
    argv: []const []const u8,
    i: *usize,
    tok: []const u8,
    prefix: []const u8,
    missing_value: Error,
) Error![]const u8 {
    const val: []const u8 = if (std.mem.startsWith(u8, tok, prefix)) blk: {
        break :blk tok[prefix.len..];
    } else blk: {
        if (i.* + 1 >= argv.len) return missing_value;
        i.* += 1;
        break :blk argv[i.*];
    };
    if (val.len == 0) return missing_value;
    return val;
}

/// Resolves the credential `req` asks for through the injected resolver.
/// Resolver failures propagate unchanged; this module never masks them.
pub fn resolve(req: Request, r: Resolver) anyerror![]const u8 {
    if (req.kind == .check) return error.UnknownAction;
    const out = try r.fetch(r.ctx, req.provider, req.kind);
    return switch (out) {
        .key => |k| if (k.len == 0) req.kind.noKeyError() else k,
        .unknown_provider => error.UnknownProvider,
        .no_key => req.kind.noKeyError(),
        .credential => |c| if (c.value.len == 0) req.kind.noKeyError() else c.value,
        .credential_unavailable => req.kind.noKeyError(),
        .invalid => error.InvalidState,
    };
}

// ── The check ──────────────────────────────────────────────────────────

/// The state a check found for a provider.
pub const CheckStatus = enum {
    /// The provider holds a usable credential.
    ready,
    /// The provider is known, but it holds no usable credential.
    not_ready,
    /// The provider's stored state is broken.
    invalid,

    /// The status word the report uses.
    pub fn word(self: CheckStatus) []const u8 {
        return switch (self) {
            .ready => "ready",
            .not_ready => "not_ready",
            .invalid => "invalid",
        };
    }

    /// The status `pz auth check` ends with: 0 ready, 1 not ready, 2 invalid.
    pub fn exitCode(self: CheckStatus) u8 {
        return switch (self) {
            .ready => 0,
            .not_ready => 1,
            .invalid => 2,
        };
    }
};

/// Why a check is not ready.
pub const CheckReason = enum {
    provider_not_found,
    credentials_not_configured,
    credential_not_available,
    invalid_state,

    /// The reason word the report uses.
    pub fn word(self: CheckReason) []const u8 {
        return @tagName(self);
    }
};

/// What a check found.
pub const CheckResult = struct {
    status: CheckStatus,
    /// The provider the check ran against.
    provider: []const u8,
    /// Why the check is not ready.
    reason: ?CheckReason = null,
    /// The kind of credential the provider holds.
    auth_type: ?AuthType = null,
    /// The credential, when the user asked for it and the resolver has it.
    credential: ?[]const u8 = null,
};

/// Runs the check `req` asks for through the injected resolver.
///
/// The credential is only taken from the resolver when the user asked for
/// it: an ordinary check never touches the secret.
pub fn runCheck(req: Request, r: Resolver) anyerror!CheckResult {
    const out = try r.fetch(r.ctx, req.provider, .check);
    return switch (out) {
        .credential => |c| blk: {
            var res: CheckResult = .{
                .status = .ready,
                .provider = req.provider,
                .auth_type = c.kind,
            };
            if (req.check.credentials) {
                if (c.value.len == 0) {
                    res.status = .not_ready;
                    res.reason = .credential_not_available;
                } else {
                    res.credential = c.value;
                }
            }
            break :blk res;
        },
        .unknown_provider => .{
            .status = .not_ready,
            .provider = req.provider,
            .reason = .provider_not_found,
        },
        .no_key => .{
            .status = .not_ready,
            .provider = req.provider,
            .reason = .credentials_not_configured,
        },
        .credential_unavailable => .{
            .status = .not_ready,
            .provider = req.provider,
            .reason = .credential_not_available,
        },
        .invalid => .{
            .status = .invalid,
            .provider = req.provider,
            .reason = .invalid_state,
        },
        .key => |k| .{
            .status = .ready,
            .provider = req.provider,
            .credential = k,
        },
    };
}

/// The exact stdout payload of `pz auth check`.
///
/// With `--json` the report is one JSON object; without it, the report is
/// the credential when the user asked for one, and the status word
/// otherwise. The caller owns the buffer.
pub fn renderCheck(alloc: std.mem.Allocator, result: CheckResult, opts: CheckOptions) ![]u8 {
    if (opts.json) {
        var out: std.Io.Writer.Allocating = .init(alloc);
        errdefer out.deinit();
        var js: std.json.Stringify = .{ .writer = &out.writer, .options = .{} };
        try js.beginObject();
        try js.objectField("status");
        try js.write(result.status.word());
        try js.objectField("provider");
        try js.write(result.provider);
        if (result.reason) |reason| {
            try js.objectField("reason");
            try js.write(reason.word());
        }
        if (result.auth_type) |t| {
            try js.objectField("authType");
            try js.write(t.word());
        }
        if (result.credential) |c| {
            try js.objectField("credentials");
            try js.write(c);
        }
        try js.endObject();
        try out.writer.writeByte('\n');
        return out.toOwnedSlice();
    }
    if (result.credential) |c| {
        return std.fmt.allocPrint(alloc, "{s}\n", .{c});
    }
    return std.fmt.allocPrint(alloc, "{s}\n", .{result.status.word()});
}

/// Renders the exact stdout payload: the key plus a single newline, nothing else.
pub fn render(buf: []u8, key: []const u8) Error![]const u8 {
    if (buf.len < key.len + 1) return error.NoOutputSpace;
    @memcpy(buf[0..key.len], key);
    buf[key.len] = '\n';
    return buf[0 .. key.len + 1];
}

/// Full pure pipeline: `auth ...` argv to exact stdout bytes.
pub fn run(argv: []const []const u8, r: Resolver, buf: []u8) anyerror![]const u8 {
    return render(buf, try resolve(try parse(argv), r));
}

// ── Tests ──────────────────────────────────────────────────────────────

const Entry = struct {
    provider: []const u8,
    api_key: ?[]const u8 = null,
    bearer: ?[]const u8 = null,
};

/// Fake resolver: a static table, no filesystem, no environment.
const Fake = struct {
    entries: []const Entry,
    calls: usize = 0,
    last_provider: []const u8 = "",
    last_kind: ?Kind = null,

    fn fetch(ctx: ?*anyopaque, provider: []const u8, kind: Kind) anyerror!Outcome {
        const self: *Fake = @ptrCast(@alignCast(ctx.?));
        self.calls += 1;
        self.last_provider = provider;
        self.last_kind = kind;
        for (self.entries) |e| {
            if (!std.mem.eql(u8, e.provider, provider)) continue;
            return switch (kind) {
                .api_key => if (e.api_key) |k| .{ .key = k } else .no_key,
                .bearer_token => if (e.bearer) |b| .{ .key = b } else .no_key,
                .check => if (e.api_key) |k|
                    .{ .credential = .{ .kind = .api_key, .value = k } }
                else if (e.bearer) |b|
                    .{ .credential = .{ .kind = .oauth, .value = b } }
                else
                    .no_key,
            };
        }
        return .unknown_provider;
    }

    fn resolver(self: *Fake) Resolver {
        return .{ .ctx = self, .fetch = fetch };
    }
};

const openai_key = "sk-openai-secret";
const anthropic_bearer = "oauth-anthropic-token";

test "isSubcommand only matches a leading auth token" {
    try std.testing.expect(isSubcommand(&.{"auth"}));
    try std.testing.expect(isSubcommand(&.{ "auth", "print-api-key" }));
    try std.testing.expect(!isSubcommand(&.{}));
    try std.testing.expect(!isSubcommand(&.{"print-api-key"}));
    try std.testing.expect(!isSubcommand(&.{"--provider", "openai"}));
    try std.testing.expect(!isSubcommand(&.{"authtokens"}));
}

test "parse reads the print-api-key action and its provider" {
    const req = try parse(&.{ "auth", "print-api-key", "--provider", "openai" });
    try std.testing.expect(req.kind == .api_key);
    try std.testing.expectEqualStrings("openai", req.provider);
}

test "parse reads the print-bearer-token action" {
    const req = try parse(&.{ "auth", "print-bearer-token", "--provider", "anthropic" });
    try std.testing.expect(req.kind == .bearer_token);
    try std.testing.expectEqualStrings("anthropic", req.provider);
}

test "parse accepts the inlined --provider=VALUE form" {
    const req = try parse(&.{ "auth", "print-api-key", "--provider=google" });
    try std.testing.expect(req.kind == .api_key);
    try std.testing.expectEqualStrings("google", req.provider);
}

test "parse rejects a bare auth subcommand" {
    try std.testing.expectError(error.MissingAction, parse(&.{"auth"}));
    try std.testing.expectError(error.MissingAction, parse(&.{}));
    try std.testing.expectError(error.MissingAction, parse(&.{"install"}));
}

test "parse rejects an unknown auth action" {
    try std.testing.expectError(
        error.UnknownAction,
        parse(&.{ "auth", "logout", "--provider", "openai" }),
    );
    try std.testing.expectError(error.UnknownAction, parse(&.{ "auth", "print-api_key" }));
}

test "parse reports a missing provider distinctly from an empty one" {
    try std.testing.expectError(
        error.MissingProvider,
        parse(&.{ "auth", "print-api-key" }),
    );
    try std.testing.expectError(
        error.MissingProviderValue,
        parse(&.{ "auth", "print-api-key", "--provider" }),
    );
    try std.testing.expectError(
        error.MissingProviderValue,
        parse(&.{ "auth", "print-api-key", "--provider=" }),
    );
}

test "parse rejects duplicate providers and stray tokens" {
    try std.testing.expectError(
        error.DuplicateProvider,
        parse(&.{ "auth", "print-api-key", "--provider", "openai", "--provider", "google" }),
    );
    try std.testing.expectError(
        error.UnexpectedArg,
        parse(&.{ "auth", "print-api-key", "openai" }),
    );
    try std.testing.expectError(
        error.UnexpectedArg,
        parse(&.{ "auth", "print-api-key", "--verbose", "--provider", "openai" }),
    );
}

test "run prints exactly the api key plus one newline" {
    var fake = Fake{ .entries = &.{.{ .provider = "openai", .api_key = openai_key }} };
    var buf: [128]u8 = undefined;

    const out = try run(&.{ "auth", "print-api-key", "--provider", "openai" }, fake.resolver(), &buf);

    try std.testing.expectEqualStrings(openai_key ++ "\n", out);
    try std.testing.expectEqual(@as(usize, 1), fake.calls);
    try std.testing.expectEqualStrings("openai", fake.last_provider);
    try std.testing.expect(fake.last_kind.? == .api_key);
}

test "run prints exactly the bearer token plus one newline" {
    var fake = Fake{ .entries = &.{.{ .provider = "anthropic", .bearer = anthropic_bearer }} };
    var buf: [128]u8 = undefined;

    const out = try run(
        &.{ "auth", "print-bearer-token", "--provider", "anthropic" },
        fake.resolver(),
        &buf,
    );

    try std.testing.expectEqualStrings(anthropic_bearer ++ "\n", out);
    try std.testing.expect(fake.last_kind.? == .bearer_token);
}

test "run emits no trailing bytes past the newline" {
    var fake = Fake{ .entries = &.{.{ .provider = "openai", .api_key = "k" }} };
    var buf: [128]u8 = @splat('~');
    const out = try run(&.{ "auth", "print-api-key", "--provider", "openai" }, fake.resolver(), &buf);

    try std.testing.expectEqual(@as(usize, 2), out.len);
    try std.testing.expectEqual(@as(u8, 'k'), out[0]);
    try std.testing.expectEqual(@as(u8, '\n'), out[1]);
    try std.testing.expectEqual(@as(u8, '~'), buf[2]);
}

test "run reports an unknown provider before anything is resolved" {
    var fake = Fake{ .entries = &.{.{ .provider = "openai", .api_key = openai_key }} };
    var buf: [128]u8 = undefined;

    try std.testing.expectError(
        error.UnknownProvider,
        run(&.{ "auth", "print-api-key", "--provider", "nope" }, fake.resolver(), &buf),
    );
}

test "run distinguishes a missing api key from a missing bearer token" {
    var fake = Fake{ .entries = &.{
        .{ .provider = "openai", .bearer = anthropic_bearer },
        .{ .provider = "google" },
    } };
    var buf: [128]u8 = undefined;

    try std.testing.expectError(
        error.NoApiKey,
        run(&.{ "auth", "print-api-key", "--provider", "openai" }, fake.resolver(), &buf),
    );
    try std.testing.expectError(
        error.NoBearerToken,
        run(&.{ "auth", "print-bearer-token", "--provider", "google" }, fake.resolver(), &buf),
    );
}

test "run treats a resolver empty key as no key" {
    var fake = Fake{ .entries = &.{.{ .provider = "openai", .api_key = "" }} };
    var buf: [128]u8 = undefined;

    try std.testing.expectError(
        error.NoApiKey,
        run(&.{ "auth", "print-api-key", "--provider", "openai" }, fake.resolver(), &buf),
    );
}

test "run never resolves when the provider argument is missing" {
    var fake = Fake{ .entries = &.{.{ .provider = "openai", .api_key = openai_key }} };
    var buf: [128]u8 = undefined;

    try std.testing.expectError(
        error.MissingProvider,
        run(&.{ "auth", "print-api-key" }, fake.resolver(), &buf),
    );
    try std.testing.expectEqual(@as(usize, 0), fake.calls);
}

test "render refuses a buffer that cannot hold the key and its newline" {
    var exact: [2]u8 = undefined;
    try std.testing.expectEqualStrings("k\n", try render(&exact, "k"));

    var tiny: [1]u8 = undefined;
    try std.testing.expectError(error.NoOutputSpace, render(&tiny, "k"));

    var none: [0]u8 = undefined;
    try std.testing.expectError(error.NoOutputSpace, render(&none, ""));
}

test "Kind action words round-trip through the parser" {
    inline for ([_]Kind{ .api_key, .bearer_token, .check }) |k| {
        const argv = [_][]const u8{ name, k.action(), "--provider", "p" };
        const req = try parse(&argv);
        try std.testing.expect(req.kind == k);
        try std.testing.expectEqualStrings("p", req.provider);
    }
}

// ── The check ──────────────────────────────────────────────────────────

test "parse reads the check action and its flags" {
    const req = try parse(&.{ "auth", "check", "--provider", "openai", "--json", "--credentials", "--no-refresh" });
    try std.testing.expect(req.kind == .check);
    try std.testing.expectEqualStrings("openai", req.provider);
    try std.testing.expect(req.check.json);
    try std.testing.expect(req.check.credentials);
    try std.testing.expect(req.check.no_refresh);
}

test "parse accepts --model as an alternative to --provider" {
    const req = try parse(&.{ "auth", "print-api-key", "--model", "openai/gpt-4o" });
    try std.testing.expect(req.kind == .api_key);
    try std.testing.expectEqualStrings("", req.provider);
    try std.testing.expectEqualStrings("openai/gpt-4o", req.model.?);

    const check = try parse(&.{ "auth", "check", "--model=anthropic/claude-opus-4" });
    try std.testing.expect(check.kind == .check);
    try std.testing.expectEqualStrings("anthropic/claude-opus-4", check.model.?);
}

test "parse refuses a model or provider that is missing, empty or repeated" {
    try std.testing.expectError(
        error.MissingProvider,
        parse(&.{ "auth", "check" }),
    );
    try std.testing.expectError(
        error.MissingModelValue,
        parse(&.{ "auth", "check", "--model" }),
    );
    try std.testing.expectError(
        error.MissingModelValue,
        parse(&.{ "auth", "check", "--model=" }),
    );
    try std.testing.expectError(
        error.DuplicateModel,
        parse(&.{ "auth", "check", "--model", "a", "--model", "b" }),
    );
}

test "parse refuses a check flag on a print action" {
    try std.testing.expectError(
        error.UnexpectedArg,
        parse(&.{ "auth", "print-api-key", "--provider", "openai", "--json" }),
    );
    try std.testing.expectError(
        error.UnexpectedArg,
        parse(&.{ "auth", "print-bearer-token", "--provider", "openai", "--credentials" }),
    );
}

test "the check reports a ready provider without printing the credential" {
    var fake = Fake{ .entries = &.{.{ .provider = "openai", .api_key = openai_key }} };
    const req = try parse(&.{ "auth", "check", "--provider", "openai" });
    const result = try runCheck(req, fake.resolver());

    try std.testing.expect(result.status == .ready);
    try std.testing.expectEqual(@as(u8, 0), result.status.exitCode());
    try std.testing.expectEqualStrings("openai", result.provider);
    try std.testing.expect(result.auth_type.? == .api_key);
    // The credential is not taken: the user did not ask for it.
    try std.testing.expect(result.credential == null);

    const text = try renderCheck(std.testing.allocator, result, req.check);
    defer std.testing.allocator.free(text);
    try std.testing.expectEqualStrings("ready\n", text);
    // The key never reaches the output.
    try std.testing.expect(std.mem.indexOf(u8, text, openai_key) == null);
}

test "the check prints the credential only when the user asks for it" {
    var fake = Fake{ .entries = &.{.{ .provider = "openai", .api_key = openai_key }} };
    const req = try parse(&.{ "auth", "check", "--provider", "openai", "--credentials" });
    const result = try runCheck(req, fake.resolver());
    try std.testing.expect(result.status == .ready);
    try std.testing.expectEqualStrings(openai_key, result.credential.?);

    const text = try renderCheck(std.testing.allocator, result, req.check);
    defer std.testing.allocator.free(text);
    try std.testing.expectEqualStrings(openai_key ++ "\n", text);
}

test "the check reports a provider with no credential as not ready" {
    var fake = Fake{ .entries = &.{.{ .provider = "google" }} };
    const req = try parse(&.{ "auth", "check", "--provider", "google" });
    const result = try runCheck(req, fake.resolver());

    try std.testing.expect(result.status == .not_ready);
    try std.testing.expectEqual(@as(u8, 1), result.status.exitCode());
    try std.testing.expect(result.reason.? == .credentials_not_configured);

    const text = try renderCheck(std.testing.allocator, result, req.check);
    defer std.testing.allocator.free(text);
    try std.testing.expectEqualStrings("not_ready\n", text);
}

test "the check reports an unknown provider as not ready" {
    var fake = Fake{ .entries = &.{} };
    const req = try parse(&.{ "auth", "check", "--provider", "nope" });
    const result = try runCheck(req, fake.resolver());

    try std.testing.expect(result.status == .not_ready);
    try std.testing.expect(result.reason.? == .provider_not_found);
}

test "the check in json names the status, the provider and the reason" {
    var fake = Fake{ .entries = &.{.{ .provider = "google" }} };
    const req = try parse(&.{ "auth", "check", "--provider", "google", "--json" });
    const result = try runCheck(req, fake.resolver());

    const text = try renderCheck(std.testing.allocator, result, req.check);
    defer std.testing.allocator.free(text);
    try std.testing.expectEqualStrings(
        "{\"status\":\"not_ready\",\"provider\":\"google\",\"reason\":\"credentials_not_configured\"}\n",
        text,
    );
}

test "the check in json carries the credential only when the user asked for it" {
    var fake = Fake{ .entries = &.{.{ .provider = "openai", .api_key = openai_key }} };

    const plain = try parse(&.{ "auth", "check", "--provider", "openai", "--json" });
    const without = try runCheck(plain, fake.resolver());
    const without_text = try renderCheck(std.testing.allocator, without, plain.check);
    defer std.testing.allocator.free(without_text);
    try std.testing.expect(std.mem.indexOf(u8, without_text, openai_key) == null);
    try std.testing.expectEqualStrings(
        "{\"status\":\"ready\",\"provider\":\"openai\",\"authType\":\"api_key\"}\n",
        without_text,
    );

    const with = try parse(&.{ "auth", "check", "--provider", "openai", "--json", "--credentials" });
    const with_cred = try runCheck(with, fake.resolver());
    const with_text = try renderCheck(std.testing.allocator, with_cred, with.check);
    defer std.testing.allocator.free(with_text);
    try std.testing.expect(std.mem.indexOf(u8, with_text, openai_key) != null);
}

test "an invalid provider state is reported as invalid, with status 2" {
    const result: CheckResult = .{
        .status = .invalid,
        .provider = "openai",
        .reason = .invalid_state,
    };
    try std.testing.expectEqual(@as(u8, 2), result.status.exitCode());
    const text = try renderCheck(std.testing.allocator, result, .{});
    defer std.testing.allocator.free(text);
    try std.testing.expectEqualStrings("invalid\n", text);
}

test "the print actions never run the check path" {
    var fake = Fake{ .entries = &.{.{ .provider = "openai", .api_key = openai_key }} };
    var buf: [128]u8 = undefined;
    try std.testing.expectError(
        error.UnknownAction,
        run(&.{ "auth", "check", "--provider", "openai" }, fake.resolver(), &buf),
    );
}