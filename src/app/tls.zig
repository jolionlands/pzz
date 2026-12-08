//! App-level TLS config: CA bundle and certificate setup.
const std = @import("std");
const core_tls = @import("../core/tls.zig");
const iog = @import("iog");

const fixtures = @import("../test/fixtures.zig");

pub fn loadCaFileAlloc(alloc: std.mem.Allocator, ca_file: ?[]const u8) !?[]u8 {
    if (ca_file) |path| return try alloc.dupe(u8, path);
    return null;
}

pub fn initClient(alloc: std.mem.Allocator, ca_file: ?[]const u8) !std.http.Client {
    var http = std.http.Client{ .allocator = alloc, .io = iog.get() };
    errdefer http.deinit();
    try applyCaFile(&http, alloc, ca_file);
    // Zig 0.17: a null `now` rescans the system root certs on the next
    // request; setting a timestamp disables that rescan (the bundle above
    // is authoritative, so no ambient cert pickup).
    http.now = iog.nowTs();
    return http;
}

pub fn initRuntimeClient(alloc: std.mem.Allocator, ca_file: ?[]const u8) !std.http.Client {
    return try initClient(alloc, ca_file);
}

pub fn applyCaFile(client: *std.http.Client, alloc: std.mem.Allocator, ca_file: ?[]const u8) !void {
    try core_tls.applyCaFile(client, alloc, ca_file);
}

pub fn writeTestCert(dir: std.Io.Dir, name: []const u8) ![]u8 {
    return fixtures.writeCert(dir, name);
}

test "loadCaFileAlloc returns duped path when set" {
    const got = try loadCaFileAlloc(std.testing.allocator, "/tmp/ca.pem");
    defer if (got) |path| std.testing.allocator.free(path);
    try std.testing.expect(got != null);
    try std.testing.expectEqualStrings("/tmp/ca.pem", got.?);
}

test "loadCaFileAlloc returns null when unset" {
    const got = try loadCaFileAlloc(std.testing.allocator, null);
    try std.testing.expect(got == null);
}

test "initClient loads custom ca bundle and disables rescan" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const cert_path = try writeTestCert(tmp.dir, "ca.pem");
    defer std.testing.allocator.free(cert_path);

    var http = try initClient(std.testing.allocator, cert_path);
    defer http.deinit();

    try std.testing.expect(http.ca_bundle.map.size != 0);
    try std.testing.expect(http.now != null);
}

test "initClient fails closed on invalid custom ca bundle" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.writeFile(iog.get(), .{ .sub_path = "bad.pem", .data = "-----BEGIN CERTIFICATE-----\nnot-base64\n" });
    const bad_path = try tmp.dir.realPathFileAlloc(iog.get(), "bad.pem", std.testing.allocator);
    defer std.testing.allocator.free(bad_path);

    try std.testing.expectError(error.MissingEndCertificateMarker, initClient(std.testing.allocator, bad_path));
}

test "initClient preloads default ca bundle and disables rescan" {
    if (std.http.Client.disable_tls) return error.SkipZigTest;

    var http = try initClient(std.testing.allocator, null);
    defer http.deinit();

    try std.testing.expect(http.ca_bundle.map.size != 0);
    try std.testing.expect(http.now != null);
}
