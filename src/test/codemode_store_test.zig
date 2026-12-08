//! CM-4: Pi 1.4.0's `codemode-store` entries and the `store()`/`load()` value store.
//!
//! Pi to read: `.pi-ref/1.4.0/pi-coding-agent/dist/extensions/codemode/execute.js`
//! (`CODEMODE_STORE_ENTRY_TYPE` in `tool.js:34`, `isStoreEntryData` :227-233,
//! `readCodemodeStore` :234-246, the entry `executeCodemode` appends :546-550),
//! `.pi-ref/1.4.0/pi-codemode/dist/runtime/execution.js` (`serializeStore` :45-52,
//! `parseStoreWrites` :66-84) and `.pi-ref/1.4.0/pi-codemode/dist/runtime/prelude-source.js`
//! (`serializeWrites` :325-329: `[key]` is a delete, `[key, json]` a set).
//!
//! Expected text: every string compared below is Pi's own output, not a transcription.
//! `node tools/codemode_result_oracle.mjs <pi-ref-dir>` writes `codemode_store_140.json` with its
//! `.provenance.json` sibling. `parseStoreWrites`, `readCodemodeStore` and `serializeStore` are
//! called directly, and the `storeScripts` section runs the real `executeCodemode` with a fake
//! session context, so the branch replay, the entry Pi appends through `options.appendEntry`
//! (serialised as the session writer would) and the store text the VM starts with are all Pi's.

const std = @import("std");
const testing = std.testing;

const store = @import("../core/codemode/store.zig");
const types = @import("../core/codemode/types.zig");

const fixture_text = @embedFile("codemode_store_140.json");

const FixtureError = error{ NotAString, NotAnInteger, NotAnArray };

fn field(value: std.json.Value, name: []const u8) std.json.Value {
    return switch (value) {
        .object => |object| object.get(name) orelse std.json.Value.null,
        else => std.json.Value.null,
    };
}

fn text(value: std.json.Value, name: []const u8) FixtureError![]const u8 {
    return switch (field(value, name)) {
        .string => |s| s,
        else => error.NotAString,
    };
}

fn array(value: std.json.Value, name: []const u8) FixtureError![]std.json.Value {
    return switch (field(value, name)) {
        .array => |items| items.items,
        else => error.NotAnArray,
    };
}

fn stringValue(value: std.json.Value) FixtureError![]const u8 {
    return switch (value) {
        .string => |s| s,
        else => error.NotAString,
    };
}

/// The fixture's `{ "key": "json text" }` object as the store entries it stands for.
fn storeEntries(a: std.mem.Allocator, value: std.json.Value) ![]types.StoreEntry {
    var out: std.ArrayList(types.StoreEntry) = .empty;
    switch (value) {
        .object => |object| {
            var it = object.iterator();
            while (it.next()) |entry| {
                const json = switch (entry.value_ptr.*) {
                    .string => |s| s,
                    else => return error.NotAString,
                };
                try out.append(a, .{ .key = try a.dupe(u8, entry.key_ptr.*), .value_json = try a.dupe(u8, json) });
            }
        },
        else => {},
    }
    return out.toOwnedSlice(a);
}

/// The fixture's `{set, delete}` object as the writes the store appends.
fn storeWrites(a: std.mem.Allocator, value: std.json.Value) !types.StoreWrites {
    var deletes: std.ArrayList([]const u8) = .empty;
    for (try array(value, "delete")) |key| try deletes.append(a, try a.dupe(u8, try stringValue(key)));
    return .{
        .set = switch (field(value, "set")) {
            .null => &.{},
            else => try storeEntries(a, field(value, "set")),
        },
        .delete = deletes.items,
    };
}

/// The fixture's branch entries: the custom `codemode-store` entries and the messages between them.
fn branch(a: std.mem.Allocator, value: std.json.Value) ![]store.Entry {
    var out: std.ArrayList(store.Entry) = .empty;
    for (try array(value, "branch")) |entry| {
        const data = field(entry, "data");
        try out.append(a, .{
            .custom_type = if (field(entry, "customType") == .null) "" else try text(entry, "customType"),
            .data_json = if (data == .null) "" else try std.json.Stringify.valueAlloc(a, data, .{}),
        });
    }
    return out.toOwnedSlice(a);
}

test "CM4 store: a successful script's writes encode as one codemode-store entry" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var parsed = try std.json.parseFromSlice(std.json.Value, a, fixture_text, .{});
    defer parsed.deinit();
    const root = parsed.value;

    // Pi's entry type (`tool.js:34`), the one the session's custom entry carries.
    try testing.expectEqualStrings(try text(root, "entryType"), store.CODEMODE_STORE_ENTRY_TYPE);
    try testing.expectEqualStrings("codemode-store", store.CODEMODE_STORE_ENTRY_TYPE);

    // `parseStoreWrites` (`execution.js:66-84`).
    for (try array(root, "writes")) |entry| {
        const label = try text(entry, "label");
        const outcome = try store.parseWrites(a, try text(entry, "json"));
        switch (outcome) {
            .writes => |writes| {
                try testing.expect(field(entry, "error") == .null);
                try testing.expectEqualStrings(
                    try std.json.Stringify.valueAlloc(a, field(entry, "writes"), .{}),
                    try store.encodeWrites(a, writes),
                );
            },
            .invalid => |invalid| {
                try testing.expect(field(entry, "error") != .null);
                testing.expectEqualStrings(try text(entry, "error"), try store.describe(a, invalid)) catch |err| {
                    std.debug.print("CM4 store writes {s} differs from Pi\n", .{label});
                    return err;
                };
            },
        }
    }

    // The entry Pi appends after a successful run: `{ set, delete }`, `set` first, and one entry for
    // a whole script's writes (`execute.js:546-550`).
    for (try array(root, "storeScripts")) |entry| {
        const label = try text(entry, "label");
        const writes_json = field(entry, "writesJson");
        const outcome = try store.parseWrites(a, if (writes_json == .null) "[]" else try text(entry, "writesJson"));
        const writes = switch (outcome) {
            .writes => |value| value,
            .invalid => return error.InvalidFixtureWrites,
        };
        const appended = field(entry, "appendEntry");
        if (appended == .null) {
            // Pi appends nothing when the script wrote nothing.
            try testing.expectEqual(@as(usize, 0), writes.set.len);
            try testing.expectEqual(@as(usize, 0), writes.delete.len);
            continue;
        }
        try testing.expectEqualStrings(store.CODEMODE_STORE_ENTRY_TYPE, try text(appended, "customType"));
        const encoded = try store.encodeWrites(a, writes);
        testing.expectEqualStrings(try text(appended, "data"), encoded) catch |err| {
            std.debug.print("CM4 store entry {s} differs from Pi\n", .{label});
            return err;
        };
    }
}

test "CM4 store: replay applies deletes and sets in branch order" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var parsed = try std.json.parseFromSlice(std.json.Value, a, fixture_text, .{});
    defer parsed.deinit();
    const root = parsed.value;

    for (try array(root, "replays")) |entry| {
        const label = try text(entry, "label");
        const store_text = try store.replay(a, try branch(a, entry));
        testing.expectEqualStrings(try std.json.Stringify.valueAlloc(a, field(entry, "store"), .{}), store_text) catch |err| {
            std.debug.print("CM4 store replay {s} differs from Pi: got {s}\n", .{ label, store_text });
            return err;
        };
    }

    // Root then child: the child's delete removes the root's set, and the surviving value keeps the
    // JSON text the engine hands the prelude (`serializeStore`, `execution.js:45-52`).
    const entries = [_]store.Entry{
        .{ .custom_type = store.CODEMODE_STORE_ENTRY_TYPE, .data_json = "{\"set\":{\"a\":\"1\",\"b\":\"2\"},\"delete\":[]}" },
        .{ .custom_type = "message", .data_json = "{\"set\":{\"c\":\"3\"},\"delete\":[]}" },
        .{ .custom_type = store.CODEMODE_STORE_ENTRY_TYPE, .data_json = "{\"set\":{\"c\":\"4\"},\"delete\":[\"a\"]}" },
    };
    try testing.expectEqualStrings("{\"b\":\"\\\"2\\\"\",\"c\":\"\\\"4\\\"\"}", try store.replay(a, &entries));
}

test "CM4 store: a malformed entry is a sandbox failure, not a crash" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    // Pi's two messages, the ones that become `Script sandbox failed: <message>`
    // (`execution.js:243-249` wraps them as a broken bridge).
    try testing.expectEqualStrings(
        "store writes are not an array",
        try store.describe(a, .{ .problem = .not_an_array }),
    );
    try testing.expectEqualStrings(
        "store writes contain a malformed entry",
        try store.describe(a, .{ .problem = .malformed_entry }),
    );
    try testing.expectEqualStrings(
        "store writes is not valid JSON",
        try store.describe(a, .{ .problem = .not_json }),
    );
    try testing.expectEqualStrings(
        "store value for \"a\" is not valid JSON",
        try store.describe(a, .{ .problem = .value_not_json, .key = "a" }),
    );

    // A payload the schema rejects is an `invalid` outcome, never a panic or a partial store.
    const cases = [_]struct { json: []const u8, problem: store.Problem }{
        .{ .json = "{", .problem = .not_json },
        .{ .json = "{\"a\":1}", .problem = .not_an_array },
        .{ .json = "[[\"a\",\"1\",3]]", .problem = .malformed_entry },
        .{ .json = "[[1,\"1\"]]", .problem = .malformed_entry },
        .{ .json = "[[\"a\",{\"b\":1}]]", .problem = .malformed_entry },
        .{ .json = "[[\"a\",\"{\"]]", .problem = .value_not_json },
    };
    for (cases) |case| {
        const outcome = try store.parseWrites(a, case.json);
        switch (outcome) {
            .writes => return error.UnexpectedWrites,
            .invalid => |invalid| try testing.expectEqual(case.problem, invalid.problem),
        }
    }

    // A malformed branch entry is skipped by the replay, as `readCodemodeStore` does
    // (`execute.js:238-242`), so a broken entry cannot lose the store.
    const entries = [_]store.Entry{
        .{ .custom_type = store.CODEMODE_STORE_ENTRY_TYPE, .data_json = "{\"set\":\"nope\",\"delete\":[]}" },
        .{ .custom_type = store.CODEMODE_STORE_ENTRY_TYPE, .data_json = "not json at all" },
        .{ .custom_type = store.CODEMODE_STORE_ENTRY_TYPE, .data_json = "{\"set\":{\"ok\":\"1\"},\"delete\":[]}" },
    };
    try testing.expectEqualStrings("{\"ok\":\"\\\"1\\\"\"}", try store.replay(a, &entries));
}
