//! TLS certificate bundle helpers.
const std = @import("std");
const iog = @import("iog");

pub fn applyCaFile(client: *std.http.Client, alloc: std.mem.Allocator, ca_file: ?[]const u8) !void {
    if (std.http.Client.disable_tls) return;

    client.ca_bundle_lock.lockUncancelable(iog.get());
    defer client.ca_bundle_lock.unlock(iog.get());

    if (ca_file) |path| {
        var bundle: std.crypto.Certificate.Bundle = .empty;
        errdefer bundle.deinit(alloc);
        try bundle.addCertsFromFilePathAbsolute(alloc, iog.get(), iog.nowTs(), path);

        client.ca_bundle.deinit(alloc);
        client.ca_bundle = bundle;
        bundle = .empty;
    } else if (client.ca_bundle.bytes.items.len == 0) {
        try client.ca_bundle.rescan(alloc, iog.get(), iog.nowTs());
    }
}
