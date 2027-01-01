//! User-facing error reports: map error codes to summaries and next steps.
const std = @import("std");
const models_json = @import("../core/providers/models_json.zig");

const Rule = struct {
    summary: []const u8,
    next: []const u8,
};

const rule_map = std.StaticStringMap(Rule).initComptime(.{
    .{ "UnsupportedPiProviderRetries", Rule{
        .summary = "retry.provider.maxRetries exceeds the 32-bit provider retry budget",
        .next = "set retry.provider.maxRetries to 0 or remove it",
    } },
    .{ "InvalidPiProviderRetrySettings", Rule{
        .summary = "retry.provider.maxRetries must be an integral number or null in Pi mode; retry and provider must be objects or null",
        .next = "set retry.provider.maxRetries to 0 or remove it",
    } },
    .{ "InvalidPiHttpIdleTimeout", Rule{
        .summary = "httpIdleTimeoutMs must be a non-negative number of milliseconds or \"disabled\" in Pi mode",
        .next = "set httpIdleTimeoutMs to 300000 or remove it",
    } },
    .{ "InvalidPiRetrySettings", Rule{
        .summary = "retry.enabled must be a boolean and retry.maxRetries and retry.baseDelayMs non-negative integral numbers in Pi mode",
        .next = "fix the retry settings or remove them",
    } },
    .{ "InvalidPiCompactionSettings", Rule{
        .summary = "compaction.{enabled,reserveTokens,keepRecentTokens} and compaction.modelOverrides[\"<provider>/<model>\"] must hold a boolean and non-negative integral token counts in Pi mode",
        .next = "fix the compaction settings or remove them",
    } },
    .{ "InvalidPiCodemodeSettings", Rule{
        .summary = "codemode.mode must be \"on\" or \"only\" and codemode.inlineBudget a non-negative integral number in Pi mode",
        .next = "fix the codemode settings or remove them",
    } },
    .{ "InvalidPiDeviceIdSettings", Rule{
        .summary = "deviceId must be the UUID of this installation in Pi mode",
        .next = "remove deviceId, or set it to a UUID such as 6f1f3a5c-2b7e-4c8d-9a10-1f2e3d4c5b6a",
    } },
    .{ "PiDialectNotPorted", Rule{
        .summary = "pi has no API provider that streams the selected models.json dialect",
        .next = "select a model whose api is one of pi's chat dialects, or run without --pi-profile to use pz's native provider",
    } },
    .{ "InvalidLagunaTemperature", Rule{
        .summary = "PI_LAGUNA_TEMPERATURE must be a number between 0 and 2",
        .next = "set PI_LAGUNA_TEMPERATURE to a number between 0 and 2, or unset it",
    } },
    .{ "LagunaTraceFailed", Rule{
        .summary = "the laguna-sampling.ts rule could not write its trace file",
        .next = "check that PI_LAGUNA_TRACE_FILE names a writable file in an existing directory, or unset it",
    } },
    .{ "NoProfileModel", Rule{
        .summary = "the selected Pi profile names no model",
        .next = "add a provider with its models to the profile's models.json, or pass --model provider/id",
    } },
    .{ "ModelNotFound", Rule{
        .summary = "the selected model is not in the model list",
        .next = "run --list-models to see the available models, or pass --model provider/id",
    } },
    .{ "MissingModelValue", Rule{
        .summary = "missing value for --model",
        .next = "pass a model id after the flag, for example --model provider/id",
    } },
    .{ "MissingThinkingValue", Rule{
        .summary = "missing value for --thinking",
        .next = "pass a level after the flag: off, minimal, low, medium, high, xhigh or max",
    } },
    .{ "MissingProviderValue", Rule{
        .summary = "missing value for --provider",
        .next = "pass the name of a provider after the flag",
    } },
    .{ "MissingApiKeyValue", Rule{
        .summary = "missing value for --api-key",
        .next = "pass the key after the flag; it is never printed or logged",
    } },
    .{ "MissingToolsValue", Rule{
        .summary = "missing value for --tools",
        .next = "pass a comma-separated list of tool names after the flag",
    } },
    .{ "MissingConfigValue", Rule{
        .summary = "missing value for --config",
        .next = "pass the path of the settings file after the flag",
    } },
    .{ "LegacySessionFormat", Rule{
        .summary = "this session uses the retired pz-v1 event format",
        .next = "run pz session import --from pz-v1 <source.jsonl> <new-destination.jsonl>, then resume the new file",
    } },
    .{ "InvalidUndoCount", Rule{
        .summary = "undo requires a positive number of user turns",
        .next = "use /undo or /undo 2",
    } },
    .{ "NothingToUndo", Rule{
        .summary = "there are no user turns to undo on this branch",
        .next = "use /tree to select another retained branch",
    } },
    .{ "SessionBusy", Rule{
        .summary = "the session is busy",
        .next = "wait for the running turn to finish or cancel it before navigating history",
    } },
    .{ "SessionChanged", Rule{
        .summary = "another writer changed the session",
        .next = "reload the session before retrying the operation",
    } },
    .{ "SessionFlushFailed", Rule{
        .summary = "the session file could not be written",
        .next = "check the session directory for free space and permissions, then resume the session",
    } },
    .{
        "SessionDisabled",
        Rule{
            .summary = "session persistence is disabled",
            .next = "rerun without --no-session and ensure a writable session directory",
        },
    },
    .{
        "ForkSessionConflict",
        Rule{
            .summary = "--fork cannot be combined with --session, --continue, --resume or --no-session",
            .next = "drop one of the two session flags and retry",
        },
    },
    .{
        "SessionIdConflict",
        Rule{
            .summary = "--session-id cannot be combined with --session, --continue or --resume",
            .next = "drop one of the two session flags and retry",
        },
    },
    .{
        "SessionAlreadyExists",
        Rule{
            .summary = "a session with this id already exists",
            .next = "pick another --session-id, or drop --session-id to let the fork name the new session",
        },
    },
    .{
        "InvalidSessionId",
        Rule{
            .summary = "session id must be non-empty, contain only alphanumeric characters, '-', '_', and '.', and start and end with an alphanumeric character",
            .next = "pass a session id like the ones the session list shows",
        },
    },
    .{
        "SessionPickerNeedsTty",
        Rule{
            .summary = "the session picker needs an interactive terminal",
            .next = "run pz in a terminal to pick a session, or use --continue for the most recent one",
        },
    },
    .{
        "SessionNotFound",
        Rule{
            .summary = "session was not found",
            .next = "run /tree (or rpc tree) to list sessions and retry with an exact id",
        },
    },
    .{
        "AmbiguousSession",
        Rule{
            .summary = "session id prefix matches multiple sessions",
            .next = "use a longer id prefix or an exact session id",
        },
    },
    .{
        "InvalidSessionPath",
        Rule{
            .summary = "session path is invalid",
            .next = "pass a .jsonl session file path or valid session id",
        },
    },
    .{
        "FileNotFound",
        Rule{
            .summary = "file or directory was not found",
            .next = "verify the path exists and retry",
        },
    },
    .{
        "AccessDenied",
        Rule{
            .summary = "permission denied",
            .next = "grant access to the target path and retry",
        },
    },
    .{
        "ReadOnlyFileSystem",
        Rule{
            .summary = "target filesystem is read-only",
            .next = "choose a writable location or remount with write access",
        },
    },
    .{
        "ConnectionRefused",
        Rule{
            .summary = "remote endpoint refused the connection",
            .next = "check network/proxy/firewall settings and retry",
        },
    },
    .{
        "NetworkUnreachable",
        Rule{
            .summary = "network is unreachable",
            .next = "check internet connectivity and retry",
        },
    },
    .{
        "HostUnreachable",
        Rule{
            .summary = "host is unreachable",
            .next = "check DNS/network reachability and retry",
        },
    },
    .{
        "ConnectionTimedOut",
        Rule{
            .summary = "network request timed out",
            .next = "retry after network stabilizes",
        },
    },
    .{
        "BrowserOpenFailed",
        Rule{
            .summary = "failed to launch browser",
            .next = "open the printed URL manually and retry",
        },
    },
    .{
        "UnsupportedPlatform",
        Rule{
            .summary = "automatic browser launch is unsupported on this platform",
            .next = "open the printed URL manually and retry",
        },
    },
    .{
        "InvalidOAuthInput",
        Rule{
            .summary = "invalid OAuth callback payload",
            .next = "rerun /login <provider> and paste the callback URL or code#state exactly",
        },
    },
    .{
        "MissingOAuthState",
        Rule{
            .summary = "OAuth state/verifier is missing",
            .next = "rerun /login <provider> and paste full callback URL or code#state",
        },
    },
    .{
        "TokenExchangeFailed",
        Rule{
            .summary = "OAuth token exchange failed",
            .next = "rerun /login <provider> and complete authorization again",
        },
    },
    .{
        "OAuthCallbackTimeout",
        Rule{
            .summary = "timed out waiting for OAuth callback",
            .next = "rerun /login <provider> and complete browser authorization within the timeout",
        },
    },
    .{
        "InvalidOAuthCallbackRequest",
        Rule{
            .summary = "received invalid OAuth callback request",
            .next = "rerun /login <provider> and complete authorization again",
        },
    },
    .{
        "OAuthStateMismatch",
        Rule{
            .summary = "OAuth callback state did not match the login request",
            .next = "rerun /login <provider> and complete authorization in the same browser session",
        },
    },
    .{
        "TemporaryNameServerFailure",
        Rule{
            .summary = "DNS lookup failed",
            .next = "check DNS settings and retry",
        },
    },
    .{
        "UnknownArg",
        Rule{
            .summary = "unknown command-line argument",
            .next = "run pz --help and fix the command",
        },
    },
    .{
        "EmptyPattern",
        Rule{
            .summary = "a --models pattern is empty",
            .next = "give every --models pattern a model id, for example --models sonnet,anthropic/claude-*",
        },
    },
    .{
        "EmptySearch",
        Rule{
            .summary = "the --list-models search is not a usable pattern",
            .next = "give a model id or part of one, for example: pz --list-models sonnet",
        },
    },
    .{
        "EmptyList",
        Rule{
            .summary = "--models lists no usable pattern",
            .next = "pass at least one pattern, or drop --models",
        },
    },
    .{
        "MissingModelsValue",
        Rule{
            .summary = "missing value for --models",
            .next = "use --models <patterns>",
        },
    },
    .{
        "InvalidThinking",
        Rule{
            .summary = "unknown --thinking level",
            .next = "use off, minimal, low, medium, high, xhigh or max",
        },
    },
    .{
        "ModelThinkingConflict",
        Rule{
            .summary = "--thinking and a :thinking suffix on --model both set the level",
            .next = "keep one of them: --thinking <level> or --model <id>:<level>",
        },
    },
    .{
        "InvalidOfflineEnv",
        Rule{
            .summary = "PI_OFFLINE or PZ_OFFLINE is not 1, 0 or empty",
            .next = "set it to 1 to run offline, or to 0 or unset it",
        },
    },
    .{
        "InvalidNativeEnv",
        Rule{
            .summary = "PZ_NATIVE is not 1, 0 or empty",
            .next = "set it to 1 to run pz's native mode, or to 0 or unset it",
        },
    },
    .{
        "OfflineUpgradeRefused",
        Rule{
            .summary = "--upgrade downloads a release, which offline mode forbids",
            .next = "run pz --upgrade without --offline, PI_OFFLINE and PZ_OFFLINE",
        },
    },
    .{
        "OfflineSyslogConflict",
        Rule{
            .summary = "syslog forwarding is configured, which offline mode forbids",
            .next = "remove the syslog setting, or run without --offline",
        },
    },
    .{
        "MissingPrintPrompt",
        Rule{
            .summary = "print mode requires a prompt",
            .next = "pass text after --print or use --prompt <text>",
        },
    },
    .{
        "MissingPromptValue",
        Rule{
            .summary = "missing value for --prompt",
            .next = "use --prompt <text>",
        },
    },
    .{
        "MissingSessionValue",
        Rule{
            .summary = "missing value for --session/--resume",
            .next = "use --session <id|path> or plain -r for latest",
        },
    },
    .{
        "MissingModeValue",
        Rule{
            .summary = "missing value for --mode",
            .next = "use --mode <tui|print|json|rpc>",
        },
    },
    .{
        "PromptInAcpMode",
        Rule{
            .summary = "--mode acp takes no message and no @file: the client sends the prompts",
            .next = "start pz --mode acp with options only",
        },
    },
    .{
        "SessionFlagInAcpMode",
        Rule{
            .summary = "--mode acp takes no --session, --session-id, --continue, --resume, --fork or --worktree: the client starts the sessions and names their folders",
            .next = "start pz --mode acp without them",
        },
    },
    .{
        "RelativePathInAcpMode",
        Rule{
            .summary = "an option, PZ_SESSION_DIR or PI_PACKAGE_DIR names a relative path, and an ACP session works in another folder than the one pz was started in",
            .next = "give the path as an absolute one",
        },
    },
    .{
        "InvalidMode",
        Rule{
            .summary = "invalid mode value",
            .next = "use one of: tui, print, json, rpc",
        },
    },
    .{
        "InvalidTool",
        Rule{
            .summary = "invalid tools list",
            .next = "use --tools read,write,bash,edit,grep,find,ls,ask or --no-tools",
        },
    },
    .{
        "PiToolUnavailable",
        Rule{
            .summary = "a requested Pi tool has no pz executor",
            .next = "remove grep, find, ls or powershell from --tools and from defaultTools in the Pi profile",
        },
    },
    .{
        "PiPackageDirInvalid",
        Rule{
            .summary = "the Pi documentation root is not a path pz can read",
            .next = "check PI_PACKAGE_DIR (use a valid path or file:// URL), APPDATA and the working directory",
        },
    },
    .{
        "PromptFileUnreadable",
        Rule{
            .summary = "a system prompt file exists but cannot be read",
            .next = "check the file named by --system-prompt, --append-system-prompt, SYSTEM.md or APPEND_SYSTEM.md",
        },
    },
    .{
        "InvalidUtf8",
        Rule{
            .summary = "invalid UTF-8 in display text",
            .next = "check AGENTS.md, config files, and VCS history for non-UTF-8 characters",
        },
    },
    .{
        "OutOfMemory",
        Rule{
            .summary = "allocator ran out of memory",
            .next = "reduce context size or close other applications and retry",
        },
    },
    .{
        "TornReplayLine",
        Rule{
            .summary = "session file has an incomplete trailing line",
            .next = "the session was interrupted mid-write; replay will skip the torn line",
        },
    },
    .{
        "MalformedReplayLine",
        Rule{
            .summary = "session file contains a malformed event line",
            .next = "the session file may be corrupt; start a new session or edit the .jsonl file",
        },
    },
    .{
        "UnsupportedVersion",
        Rule{
            .summary = "session file uses an unsupported event version",
            .next = "upgrade pz to a version that supports this session format",
        },
    },
    .{
        "InvalidFileMode",
        Rule{
            .summary = "invalid mode value in config file",
            .next = "use one of: tui, print, json, rpc in your settings.json",
        },
    },
    .{
        "InvalidPermissionMode",
        Rule{
            .summary = "invalid permission mode in --permission-mode or the permissionMode setting",
            .next = "use one of: " ++ @import("../core/permission.zig").valid_names,
        },
    },
    .{
        "InvalidEnvMode",
        Rule{
            .summary = "invalid mode value in PZ_MODE environment variable",
            .next = "set PZ_MODE to one of: tui, print, json, rpc",
        },
    },
    .{
        "PolicyLockedConfig",
        Rule{
            .summary = "policy prevents config file overrides",
            .next = "remove local config files or contact the policy administrator",
        },
    },
    .{
        "PolicyLockedEnv",
        Rule{
            .summary = "policy prevents environment variable overrides",
            .next = "unset PZ_* environment variables or contact the policy administrator",
        },
    },
    .{
        "PolicyLockedCli",
        Rule{
            .summary = "policy prevents CLI flag overrides",
            .next = "remove conflicting CLI flags or contact the policy administrator",
        },
    },
    .{
        "GoalNeedsScreen",
        Rule{
            .summary = "a goal works on the screen only",
            .next = "run pz \"/goal ...\" without -p, or give the task as a prompt",
        },
    },
    .{
        "PolicyLockedSystemPrompt",
        Rule{
            .summary = "policy prevents system prompt overrides",
            .next = "remove --system-prompt/--append-system-prompt or contact the policy administrator",
        },
    },
    .{
        "TerminalSetupFailed",
        Rule{
            .summary = "failed to enable terminal raw mode",
            .next = "ensure stdout is a terminal; use print/json mode for non-TTY environments",
        },
    },
    .{
        "Overflow",
        Rule{
            .summary = "context window exceeded",
            .next = "reduce prompt size or use /compact to shrink the conversation",
        },
    },
    .{
        "RefreshFailed",
        Rule{
            .summary = "OAuth token refresh failed",
            .next = "run /login to re-authenticate",
        },
    },
    .{
        "RefreshInvalidGrant",
        Rule{
            .summary = "OAuth refresh token expired or revoked",
            .next = "run /login to re-authenticate",
        },
    },
    .{
        "AuthNotFound",
        Rule{
            .summary = "no credentials found",
            .next = "run /login or set ANTHROPIC_API_KEY",
        },
    },
    .{
        "AuthCorrupt",
        Rule{
            .summary = "credentials file is corrupt",
            .next = "delete ~/.pz/auth.json and run /login",
        },
    },
    .{
        "ConnectionRefused",
        Rule{
            .summary = "could not connect to API server",
            .next = "check your network connection and try again",
        },
    },
    .{
        "ConnectionResetByPeer",
        Rule{
            .summary = "connection dropped by server",
            .next = "try again; if it persists, the API may be experiencing issues",
        },
    },
    .{
        "NetworkUnreachable",
        Rule{
            .summary = "network is unreachable",
            .next = "check your internet connection",
        },
    },
    .{
        "HostUnreachable",
        Rule{
            .summary = "API server is unreachable",
            .next = "check your internet connection and DNS",
        },
    },
    .{
        "TlsAlertHandshakeFailure",
        Rule{
            .summary = "TLS handshake failed",
            .next = "check if a firewall or proxy is blocking HTTPS connections",
        },
    },
    .{
        "CertificateAuthorityBundleMissing",
        Rule{
            .summary = "CA certificate bundle not found",
            .next = "install system CA certificates or set PZ_CA_FILE",
        },
    },
    .{
        "Canceled",
        Rule{
            .summary = "request was canceled",
            .next = "press Enter to send a new prompt",
        },
    },
    .{
        "TransportTransient",
        Rule{
            .summary = "temporary API error",
            .next = "try again; the API may be under heavy load",
        },
    },
    .{
        "UnexpectedStatus",
        Rule{
            .summary = "unexpected HTTP status from API",
            .next = "try again; if it persists, the API may have changed",
        },
    },
    .{
        "OutOfMemory",
        Rule{
            .summary = "out of memory",
            .next = "reduce conversation size with /compact or start a new session",
        },
    },
    .{
        "ProviderNotConfigured",
        Rule{
            .summary = "no provider configured",
            .next = "run /login or set ANTHROPIC_API_KEY to configure a provider",
        },
    },
    .{
        "MissingProviderStream",
        Rule{
            .summary = "no provider available",
            .next = "run /login to authenticate or set an API key",
        },
    },
    .{
        "TokenExchangeFailed",
        Rule{
            .summary = "OAuth authorization failed",
            .next = "try /login again; if it persists, check console.anthropic.com for account issues",
        },
    },
    .{
        "HubBlockNotObject",
        Rule{
            .summary = "the \"hub\" setting is not an object",
            .next = "write it as {\"name\": \"...\", \"mcp\": \"...\", \"memory\": \"...\"} in ~/.pz/settings.json",
        },
    },
    .{
        "HubBlockUnknownKey",
        Rule{
            .summary = "the \"hub\" setting has a key pz does not know",
            .next = "the keys are name, mcp and memory",
        },
    },
    .{
        "HubBlockWrongType",
        Rule{
            .summary = "a value of the \"hub\" setting is not a string",
            .next = "name, mcp and memory are each one lowercase word in quotes",
        },
    },
    .{
        "HubBlockBadName",
        Rule{
            .summary = "a value of the \"hub\" setting is not one lowercase word",
            .next = "use 2 to 32 lowercase letters or digits, starting with a letter",
        },
    },
    .{
        "HubHomeEmpty",
        Rule{
            .summary = "the HUB_HOME variable is empty",
            .next = "unset HUB_HOME to use the checkout root, or set it to the Hub instance directory",
        },
    },
    .{
        "HubTokenRequired",
        Rule{
            .summary = "this Hub endpoint requires HUB_MCP_TOKEN or HUB_MCP_TOKEN_FILE",
            .next = "export HUB_MCP_TOKEN, or name the token file with HUB_MCP_TOKEN_FILE",
        },
    },
});

fn lookup(err: anyerror) Rule {
    const name = @errorName(err);
    if (rule_map.get(name)) |rule| return rule;
    // A flag that was given without the value it needs: the error name says
    // which flag, but the message a user reads has to say it too.
    if (std.mem.startsWith(u8, name, "Missing") and std.mem.endsWith(u8, name, "Value")) {
        return .{
            .summary = "a flag was given without the value it needs",
            .next = "pass the value after the flag; run pz --help for the flags that take one",
        };
    }
    return .{
        .summary = name,
        .next = "retry; if it persists, report this error with context",
    };
}

pub fn short(err: anyerror) []const u8 {
    return lookup(err).summary;
}

/// Look up a user-friendly message from a raw error name string.
/// Returns summary + actionable next step.
pub fn fromName(alloc: std.mem.Allocator, name: []const u8) ![]u8 {
    const r = rule_map.get(name) orelse return std.fmt.allocPrint(alloc, "{s}", .{name});
    return std.fmt.allocPrint(alloc, "{s} — {s}", .{ r.summary, r.next });
}

pub fn inlineMsg(alloc: std.mem.Allocator, err: anyerror) ![]u8 {
    const r = lookup(err);
    return std.fmt.allocPrint(alloc, "{s}", .{r.summary});
}

/// The reason line of a report.
///
/// The Pi gate refuses a dialect by name, and the report says which one:
/// the error code alone does not tell the user what to change. Every other
/// error uses the rule's summary. The caller owns the memory.
fn reason(alloc: std.mem.Allocator, err: anyerror, fallback: []const u8) ![]u8 {
    if (err == error.PiDialectNotPorted) {
        if (models_json.lastRefusedDialect()) |dialect| {
            return models_json.piRefusalMessage(alloc, dialect);
        }
    }
    return alloc.dupe(u8, fallback);
}

pub fn cli(alloc: std.mem.Allocator, op: []const u8, err: anyerror) ![]u8 {
    const name = @errorName(err);
    const r = lookup(err);
    const why = try reason(alloc, err, r.summary);
    defer alloc.free(why);
    return std.fmt.allocPrint(
        alloc,
        "error: {s} failed\nreason: {s}\nerror code: {s}\nnext: {s}\n",
        .{ op, why, name, r.next },
    );
}

pub fn rpc(alloc: std.mem.Allocator, op: []const u8, err: anyerror) ![]u8 {
    const name = @errorName(err);
    const r = lookup(err);
    const why = try reason(alloc, err, r.summary);
    defer alloc.free(why);
    return std.fmt.allocPrint(
        alloc,
        "{s} failed: {s} (error: {s}). next: {s}",
        .{ op, why, name, r.next },
    );
}

test "CD OD2 CLI reports the refused Pi dialect by name with a supported alternative" {
    const a = std.testing.allocator;
    // The gate names the dialect it refused; a report that has no refused
    // dialect to name falls back to the rule's summary.
    models_json.refused_dialect = null;
    const message = try cli(a, "run command", error.PiDialectNotPorted);
    defer a.free(message);
    try (@import("ohsnap"){}).snap(@src(),
        \\[]u8
        \\  "error: run command failed
        \\reason: pi has no API provider that streams the selected models.json dialect
        \\error code: PiDialectNotPorted
        \\next: select a model whose api is one of pi's chat dialects, or run without --pi-profile to use pz's native provider
        \\"
    ).expectEqual(message);
}

test "PI140-P24-dialect-registry: the report names the dialect the Pi gate refused" {
    const a = std.testing.allocator;
    defer models_json.refused_dialect = null;
    // The gate refuses a dialect and leaves its name for the report. The
    // dialect is a classifier one: every row has a writer now, so what the
    // chat gate refuses is the kind, and the report prints pi's own line for
    // it (`pi-ai/dist/compat.js:166`).
    try std.testing.expectError(error.PiDialectNotPorted, models_json.Api.openai_decisions.requirePi());
    try std.testing.expectEqualStrings("openai-decisions", models_json.lastRefusedDialect().?);
    const message = try cli(a, "run command", error.PiDialectNotPorted);
    defer a.free(message);
    try (@import("ohsnap"){}).snap(@src(),
        \\[]u8
        \\  "error: run command failed
        \\reason: No API provider registered for api: openai-decisions
        \\error code: PiDialectNotPorted
        \\next: select a model whose api is one of pi's chat dialects, or run without --pi-profile to use pz's native provider
        \\"
    ).expectEqual(message);
}

test "CA1F report scopes the Pi docs-root hint to its dedicated error" {
    const alloc = std.testing.allocator;
    const generic = try cli(alloc, "read activity config", error.InvalidPath);
    defer alloc.free(generic);
    try (@import("ohsnap"){}).snap(@src(),
        \\[]u8
        \\  "error: read activity config failed
        \\reason: InvalidPath
        \\error code: InvalidPath
        \\next: retry; if it persists, report this error with context
        \\"
    ).expectEqual(generic);
    const docs = try cli(alloc, "inspect Pi profile", error.PiPackageDirInvalid);
    defer alloc.free(docs);
    try (@import("ohsnap"){}).snap(@src(),
        \\[]u8
        \\  "error: inspect Pi profile failed
        \\reason: the Pi documentation root is not a path pz can read
        \\error code: PiPackageDirInvalid
        \\next: check PI_PACKAGE_DIR (use a valid path or file:// URL), APPDATA and the working directory
        \\"
    ).expectEqual(docs);
}

test "report maps session disabled to actionable text" {
    const msg = try cli(std.testing.allocator, "resume session", error.SessionDisabled);
    defer std.testing.allocator.free(msg);
    try std.testing.expect(std.mem.indexOf(u8, msg, "session persistence is disabled") != null);
    try std.testing.expect(std.mem.indexOf(u8, msg, "without --no-session") != null);
}

test "report falls back to error name when unknown" {
    const msg = try rpc(std.testing.allocator, "do thing", error.TestUnexpectedResult);
    defer std.testing.allocator.free(msg);
    try std.testing.expect(std.mem.indexOf(u8, msg, "TestUnexpectedResult") != null);
}

test "report explains a --models pattern error with the flag and a next step" {    const msg = try cli(std.testing.allocator, "parse arguments", error.EmptyPattern);
    defer std.testing.allocator.free(msg);
    try std.testing.expect(std.mem.indexOf(u8, msg, "--models") != null);
    try std.testing.expect(std.mem.indexOf(u8, msg, "error code: EmptyPattern") != null);
    // A named rule, not the generic "retry" fallback for unknown errors.
    try std.testing.expect(std.mem.indexOf(u8, msg, "retry; if it persists") == null);
}

test "report names --list-models, not --models, for an empty search" {
    const msg = try cli(std.testing.allocator, "list models", error.EmptySearch);
    defer std.testing.allocator.free(msg);
    try std.testing.expect(std.mem.indexOf(u8, msg, "--list-models") != null);
    try std.testing.expect(std.mem.indexOf(u8, msg, "--models") == null);
    try std.testing.expect(std.mem.indexOf(u8, msg, "error code: EmptySearch") != null);
}

test "report inline shows friendly summary" {
    const msg = try inlineMsg(std.testing.allocator, error.SessionDisabled);
    defer std.testing.allocator.free(msg);
    try std.testing.expect(std.mem.indexOf(u8, msg, "session persistence is disabled") != null);
}
