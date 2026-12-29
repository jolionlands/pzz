const std = @import("std");
const iog = @import("iog");
const core = @import("../core.zig");
const st = @import("blackhole_settings.zig");
const source_mod = @import("blackhole_settings_session.zig");

test "P17 session settings: pending save flushes once and survives restart without touching global config" {
    const a = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const temp = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try tmp.dir.realPathFileAlloc(iog.get(), ".", temp);
    const store_dir = try tmp.dir.openDir(iog.get(), ".", .{});
    var fs = core.session.fs_store.Store.init(.{ .alloc = a, .dir = store_dir }) catch |err| {
        store_dir.close(iog.get());
        return err;
    };
    defer fs.deinit();
    var sid: []u8 = try a.dupe(u8, "p17-config-a");
    defer a.free(sid);
    var source: source_mod.Source = .{ .alloc = a, .store = fs.sessionStore(), .dir_path = dir, .sid = &sid };
    defer source.deinit();
    const paths: st.Paths = .{ .global_dir = dir, .session = source.session() };
    var config: std.json.ObjectMap = .empty;
    try config.put(temp, "observeAfterTokens", .{ .integer = 2345 });
    const saved = try st.save(temp, paths, .session, config);
    try std.testing.expect(saved.changed and !saved.created);
    try std.testing.expectEqualStrings("", saved.path);
    try std.testing.expectError(error.FileNotFound, core.session.document.load(a, tmp.dir, sid));
    try fs.sessionStore().append(sid, .{ .data = .{ .prompt = .{ .text = "hello" } } });
    try fs.flushAll();
    _ = try source.read(temp);
    _ = try source.read(temp);
    var doc = try core.session.document.load(a, tmp.dir, sid);
    defer doc.deinit();
    var records: usize = 0;
    for (doc.entries.items) |entry| {
        if (std.mem.eql(u8, entry.customType() orelse "", "session-config-pi-blackhole")) records += 1;
    }
    try std.testing.expectEqual(@as(usize, 1), records);
    var restarted: source_mod.Source = .{ .alloc = a, .store = fs.sessionStore(), .dir_path = dir, .sid = &sid };
    defer restarted.deinit();
    const loaded = try restarted.read(temp);
    try std.testing.expectEqual(@as(i64, 2345), loaded.get("observeAfterTokens").?.integer);
    try std.testing.expect(!st.fileExists(temp, dir));
    const layer = try st.layerValues(temp, paths, .{}, .session);
    try std.testing.expectEqual(@as(f64, 2345), st.numberOf(layer.get("observeAfterTokens")).?);
    const inspection = try st.inspect(temp, paths, .{});
    try std.testing.expectEqual(st.Layer.session, inspection.winner("observeAfterTokens").?);
    a.free(sid);
    sid = try a.dupe(u8, "p17-config-b");
    try std.testing.expectEqual(@as(usize, 0), (try restarted.read(temp)).count());
}

test "P17 session settings: in-memory sessions cannot save a durable scope" {
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var null_store = core.session.NullStore.init();
    var sid: []u8 = try a.dupe(u8, "p17-memory");
    defer a.free(sid);
    var source: source_mod.Source = .{ .alloc = a, .store = &null_store.session_store, .dir_path = "", .sid = &sid, .enabled = false };
    defer source.deinit();
    try std.testing.expect(!source.session().available_fn(source.session().context));
    try std.testing.expectError(error.SessionNotAvailable, source.save(.empty));
}

test "P17 session settings: nearest config shadows ancestors and reset clears inherited values" {
    const a = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const temp = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try tmp.dir.realPathFileAlloc(iog.get(), ".", temp);
    const store_dir = try tmp.dir.openDir(iog.get(), ".", .{});
    var fs = try core.session.fs_store.Store.init(.{ .alloc = a, .dir = store_dir });
    defer fs.deinit();
    var sid = try a.dupe(u8, "nearest-config");
    defer a.free(sid);
    var source: source_mod.Source = .{ .alloc = a, .store = fs.sessionStore(), .dir_path = dir, .sid = &sid };
    defer source.deinit();
    try fs.sessionStore().append(sid, .{ .data = .{ .prompt = .{ .text = "parent" } } });
    try fs.flushAll();
    var parent: std.json.ObjectMap = .empty;
    try parent.put(temp, "observeAfterTokens", .{ .integer = 2345 });
    try source.save(parent);
    try fs.sessionStore().append(sid, .{ .data = .{ .prompt = .{ .text = "child" } } });
    try fs.flushAll();
    var child: std.json.ObjectMap = .empty;
    try child.put(temp, "compaction", .{ .string = "manual" });
    try source.save(child);
    const nearest = try source.read(temp);
    try std.testing.expect(nearest.get("observeAfterTokens") == null);
    try std.testing.expectEqualStrings("manual", nearest.get("compaction").?.string);
    try source.save(.empty);
    try std.testing.expectEqual(@as(usize, 0), (try source.read(temp)).count());
    var doc = try core.session.document.load(a, tmp.dir, sid);
    defer doc.deinit();
    try std.testing.expectEqualStrings(core.session.document.leaf(&doc).?, source_mod.Source.leaf(&doc).?);
}

test "P17 session settings: long chain without overrides needs no lookup allocation" {
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try tmp.dir.realPathFileAlloc(iog.get(), ".", a);
    defer a.free(dir);
    var raw = std.Io.Writer.Allocating.init(a);
    defer raw.deinit();
    try raw.writer.writeAll(
        \\{"type":"session","version":3,"id":"chain","timestamp":"2026-01-02T03:04:05.000Z","cwd":"/test"}
        \\{"type":"custom","id":"0","parentId":null,"customType":"fixture"}
        \\
    );
    for (1..2048) |i| {
        try raw.writer.print("{{\"type\":\"custom\",\"id\":\"{d}\",\"parentId\":\"{d}\",\"customType\":\"fixture\"}}\n", .{ i, i - 1 });
    }
    try tmp.dir.writeFile(iog.get(), .{ .sub_path = "chain.jsonl", .data = raw.written() });
    var ns = core.session.NullStore.init();
    var sid = try a.dupe(u8, "chain");
    defer a.free(sid);
    var source: source_mod.Source = .{ .alloc = a, .store = &ns.session_store, .dir_path = dir, .sid = &sid };
    defer source.deinit();
    var no_scratch = std.testing.FailingAllocator.init(a, .{ .fail_index = 0 });
    const config = try source.read(no_scratch.allocator());
    try std.testing.expectEqual(@as(usize, 0), config.count());
    // Deny allocations from the document's owner as well as the result arena.
    var backing = std.testing.FailingAllocator.init(a, .{});
    var doc = try core.session.pi_format.parseSession(backing.allocator(), raw.written());
    defer doc.deinit();
    backing.fail_index = backing.alloc_index;
    const direct = try source_mod.configForLeaf(no_scratch.allocator(), &doc);
    try std.testing.expectEqual(@as(usize, 0), direct.count());
    try std.testing.expect(!backing.has_induced_failure);
    try std.testing.expect(!no_scratch.has_induced_failure);
}

test "P17 session settings: latest value at the closest target with strict validation" {
    const a = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try tmp.dir.realPathFileAlloc(iog.get(), ".", arena.allocator());
    var ns = core.session.NullStore.init();
    var sid = try a.dupe(u8, "config");
    defer a.free(sid);
    var source: source_mod.Source = .{ .alloc = a, .store = &ns.session_store, .dir_path = dir, .sid = &sid };
    defer source.deinit();
    const head =
        \\{"type":"session","version":3,"id":"config","timestamp":"2026-01-02T03:04:05.000Z","cwd":"/test"}
        \\{"type":"message","id":"a","parentId":null,"message":{"role":"user","content":"root"}}
        \\{"type":"message","id":"b","parentId":"a","message":{"role":"user","content":"selected"}}
        \\{"type":"message","id":"c","parentId":"a","message":{"role":"user","content":"sibling"}}
        \\{"type":"custom","id":"d","parentId":"b","customType":"session-config-pi-blackhole","data":{"leafId":"b","config":{"compaction":"old"}}}
        \\
    ;
    const tail =
        \\{"type":"custom","id":"f","parentId":"b","customType":"session-config-pi-blackhole","data":{"leafId":"b","config":{"compaction":"manual","providerIdleTimeoutMs":4500}}}
        \\{"type":"custom","id":"g","parentId":"c","customType":"session-config-pi-blackhole","data":{"leafId":"c","config":{"compaction":"other"}}}
        \\{"type":"custom","id":"h","parentId":"a","customType":"session-config-pi-blackhole","data":{"leafId":"a","config":{"compaction":"parent"}}}
        \\{"type":"custom","id":"i","parentId":"b","customType":"pz.cursor","data":{"targetId":"b"}}
        \\
    ;
    const missing =
        \\{"type":"custom","id":"e","parentId":"b","customType":"session-config-pi-blackhole","data":{}}
        \\
    ;
    const broken =
        \\{"type":"custom","id":"e","parentId":"b","customType":"session-config-pi-blackhole","data":{"leafId":"b","config":null}}
        \\
    ;
    const shadowed =
        \\{"type":"custom","id":"e","parentId":"a","customType":"session-config-pi-blackhole","data":{"leafId":"a","config":null}}
        \\
    ;
    try tmp.dir.writeFile(iog.get(), .{ .sub_path = "config.jsonl", .data = head ++ shadowed ++ tail });
    const selected = try source.read(arena.allocator());
    try std.testing.expectEqualStrings("manual", selected.get("compaction").?.string);
    try std.testing.expectEqual(@as(i64, 4500), selected.get("providerIdleTimeoutMs").?.integer);
    for ([_][]const u8{ head ++ missing ++ tail, head ++ broken ++ tail }) |raw| {
        try tmp.dir.writeFile(iog.get(), .{ .sub_path = "config.jsonl", .data = raw });
        try std.testing.expectError(error.InvalidSessionConfig, source.read(arena.allocator()));
    }
}
