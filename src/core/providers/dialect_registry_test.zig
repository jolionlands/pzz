//! The dialect registry: the ids pi 1.4.0 speaks, and the chat gate.
//!
//! The table is the registry (`models_json.dialects`): one row per dialect,
//! with the id pi names, the provider module that writes the dialect's
//! requests, and whether pi runs it as a chat dialect or as a classifier. A
//! writer is null until its package lands, so opening a dialect is one line,
//! and this test follows the registry instead of repeating it. The chat gate
//! is the row's `kind`: pi streams the chat dialects and refuses the
//! classifier ones (see the `dialects` doc comment in `models_json.zig`).
const std = @import("std");
const testing = std.testing;
const models_json = @import("models_json.zig");
const providers = @import("../providers.zig");

test "PI140-P24-dialect-registry: every pi dialect id parses, and the chat gate follows each row" {
    const a = testing.allocator;
    defer models_json.refused_dialect = null;

    for (models_json.dialects) |dialect| {
        // The id is one a models.json `api` field may name, and it selects
        // the dialect the registry says it does.
        const json = try std.fmt.allocPrint(a,
            \\{{"providers":{{"acme":{{"baseUrl":"http://127.0.0.1:1/v1","api":"{s}","models":[{{"id":"m"}}]}}}}}}
        , .{dialect.id});
        defer a.free(json);
        var cfg = try models_json.parse(a, json);
        defer cfg.deinit();
        const provider = cfg.get("acme") orelse return error.TestUnexpectedResult;
        var target = (try models_json.resolveModelTarget(a, provider, "m")) orelse return error.TestUnexpectedResult;
        defer target.deinit(a);
        try testing.expectEqual(dialect.api, target.api);
        try testing.expectEqual(dialect.api, models_json.dialectForId(dialect.id).?);

        // The chat gate: a chat row whose writer has landed is admitted,
        // anything else is refused, and the refusal carries pi's own line
        // and the dialect's id.
        if (dialect.writer != null and dialect.kind == .chat) {
            try testing.expect(dialect.api.streamsPiChat());
            try target.api.requirePi();
        } else {
            try testing.expect(!dialect.api.streamsPiChat());
            try testing.expectError(error.PiDialectNotPorted, target.api.requirePi());
            try testing.expectEqualStrings(dialect.id, models_json.lastRefusedDialect().?);
            const message = try models_json.piRefusalMessage(a, dialect.id);
            defer a.free(message);
            try testing.expect(std.mem.indexOf(u8, message, dialect.id) != null);
            try testing.expect(std.mem.indexOf(u8, message, "No API provider registered for api") != null);
        }
    }
}

test "PI140-P24-dialect-registry: the registry has a row per dialect, and every writer is in the provider registry" {
    for (models_json.dialects, 0..) |dialect, i| {
        // The dialect names its own id back.
        try testing.expectEqualStrings(dialect.id, dialect.api.dialectId());
        try testing.expectEqual(dialect.api, models_json.dialectForId(dialect.id).?);
        // No two rows name the same dialect.
        for (models_json.dialects[0..i]) |earlier| {
            try testing.expect(earlier.api != dialect.api);
        }
    }
    // Every dialect pz knows has a row: a dialect with no row would have no
    // id, and the gate could not say which dialect it refused.
    for (std.enums.values(models_json.Api)) |api| {
        var rowed = false;
        for (models_json.dialects) |dialect| {
            if (dialect.api == api) rowed = true;
        }
        try testing.expect(rowed);
    }

    // A dialect with a writer names a module the provider registry exports:
    // the writer's package adds the module and flips the row.
    inline for (models_json.dialects) |dialect| {
        if (dialect.writer) |module| {
            try testing.expect(@hasDecl(providers, module));
        }
    }
}
