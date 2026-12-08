//! Pure policy shared by the native fetch transport. Source: pi-web-access
//! 0.33.0 ssrf-protection.ts / utils.ts; credentials never enter diagnostics.
const std = @import("std");
const Http = @import("plugin.zig").Http;
const IpAddress = std.Io.net.IpAddress;
pub const Cidr = struct { address: IpAddress, prefix: u8 };

pub fn hostname(raw: []const u8) []const u8 {
    var value = raw;
    if (value.len > 0 and value[0] == '[') value = value[1..];
    if (value.len > 0 and value[value.len - 1] == ']') value = value[0 .. value.len - 1];
    if (value.len > 0 and value[value.len - 1] == '.') value = value[0 .. value.len - 1];
    return value;
}
pub fn domainMatches(host: []const u8, entry: []const u8) bool {
    const rule = hostname(std.mem.trim(u8, entry, " \t\r\n"));
    if (std.ascii.eqlIgnoreCase(host, rule)) return true;
    return host.len > rule.len and host[host.len - rule.len - 1] == '.' and std.ascii.eqlIgnoreCase(host[host.len - rule.len ..], rule);
}
fn checkDomainEntry(raw: []const u8) !void {
    const value = hostname(std.mem.trim(u8, raw, " \t\r\n"));
    if (value.len == 0 or std.mem.findAny(u8, value, " \t\r\n\\/?:#@") != null) return error.InvalidDomainPolicy;
    std.Io.net.HostName.validate(value) catch return error.InvalidDomainPolicy;
}
/// True is the pin's explicit localhost exemption, before domain/CIDR checks.
pub fn checkHostname(host: []const u8, remote: Http.RemotePolicy) !bool {
    if (host.len == 0) return error.MissingHost;
    if (std.ascii.eqlIgnoreCase(host, "localhost")) {
        if (remote.allow_loopback) return true;
        return error.BlockedInternalHostname;
    }
    if (std.ascii.endsWithIgnoreCase(host, ".localhost")) return error.BlockedInternalHostname;
    for (remote.domain_policy.deny) |entry| {
        try checkDomainEntry(entry);
        if (domainMatches(host, entry)) return error.BlockedDomain;
    }
    var allowed = remote.domain_policy.allow.len == 0;
    for (remote.domain_policy.allow) |entry| {
        try checkDomainEntry(entry);
        if (domainMatches(host, entry)) allowed = true;
    }
    if (!allowed) return error.DomainNotAllowed;
    return false;
}
fn strictIp(raw: []const u8) !IpAddress {
    if (std.mem.findScalar(u8, raw, '.')) |_| {
        const tail = if (std.mem.lastIndexOfScalar(u8, raw, ':')) |colon| raw[colon + 1 ..] else raw;
        var pieces = std.mem.splitScalar(u8, tail, '.');
        var count: usize = 0;
        while (pieces.next()) |piece| {
            if (piece.len == 0 or (piece.len > 1 and piece[0] == '0')) return error.InvalidCidr;
            for (piece) |c| if (!std.ascii.isDigit(c)) return error.InvalidCidr;
            count += 1;
        }
        if (count != 4) return error.InvalidCidr;
    }
    return IpAddress.parse(raw, 0) catch error.InvalidCidr;
}
pub fn parseCidr(raw: []const u8) !Cidr {
    const value = std.mem.trim(u8, raw, " \t\r\n");
    const slash = std.mem.lastIndexOfScalar(u8, value, '/');
    const address = try strictIp(if (slash) |index| value[0..index] else value);
    const width: u8 = if (address == .ip4) 32 else 128;
    const prefix = if (slash) |index| prefix: {
        const text = value[index + 1 ..];
        if (text.len == 0) return error.InvalidCidr;
        for (text) |c| if (!std.ascii.isDigit(c)) return error.InvalidCidr;
        break :prefix std.fmt.parseInt(u8, text, 10) catch return error.InvalidCidr;
    } else width;
    if (prefix == 0 or prefix > width) return error.InvalidCidr;
    return .{ .address = address, .prefix = prefix };
}
pub fn parseRanges(alloc: std.mem.Allocator, entries: []const []const u8) ![]Cidr {
    const out = try alloc.alloc(Cidr, entries.len);
    errdefer alloc.free(out);
    for (entries, out) |entry, *dest| dest.* = try parseCidr(entry);
    return out;
}
fn prefixMatches(address: []const u8, network: []const u8, prefix: u8) bool {
    const full = prefix / 8;
    const rest = prefix % 8;
    if (!std.mem.eql(u8, address[0..full], network[0..full])) return false;
    if (rest == 0) return true;
    const mask: u8 = @as(u8, 0xff) << @intCast(8 - rest);
    return address[full] & mask == network[full] & mask;
}
pub fn inRange(address: IpAddress, range: Cidr) bool {
    return switch (address) {
        .ip4 => |ip| range.address == .ip4 and prefixMatches(&ip.bytes, &range.address.ip4.bytes, range.prefix),
        .ip6 => |ip| range.address == .ip6 and prefixMatches(&ip.bytes, &range.address.ip6.bytes, range.prefix),
    };
}
fn blocked4(bytes: [4]u8) bool {
    const x = bytes[0];
    const y = bytes[1];
    return x == 0 or x == 10 or x == 127 or (x == 100 and y >= 64 and y <= 127) or
        (x == 169 and y == 254) or (x == 172 and y >= 16 and y <= 31) or
        (x == 192 and y == 168) or (x == 198 and (y == 18 or y == 19)) or x >= 224;
}
fn mapped(bytes: [16]u8) bool {
    return std.mem.allEqual(u8, bytes[0..10], 0) and bytes[10] == 0xff and bytes[11] == 0xff;
}
pub fn loopback(address: IpAddress) bool {
    return switch (address) {
        .ip4 => |ip| ip.bytes[0] == 127,
        .ip6 => |ip| (std.mem.allEqual(u8, ip.bytes[0..15], 0) and ip.bytes[15] == 1) or (mapped(ip.bytes) and ip.bytes[12] == 127),
    };
}
pub fn assertPublic(address: IpAddress, ranges: []const Cidr, allow_literal_loopback: bool) !void {
    for (ranges) |range| if (inRange(address, range)) return;
    if (allow_literal_loopback and loopback(address)) return;
    const blocked = switch (address) {
        .ip4 => |ip| blocked4(ip.bytes),
        .ip6 => |ip| std.mem.allEqual(u8, &ip.bytes, 0) or
            (std.mem.allEqual(u8, ip.bytes[0..15], 0) and ip.bytes[15] == 1) or
            (ip.bytes[0] & 0xfe == 0xfc) or (ip.bytes[0] == 0xfe and ip.bytes[1] & 0xc0 == 0x80) or
            (mapped(ip.bytes) and blocked4(ip.bytes[12..16].*)),
    };
    if (blocked) return error.BlockedInternalAddress;
}
pub fn validProxy(value: []const u8) bool {
    const uri = std.Uri.parse(value) catch return false;
    return (std.ascii.eqlIgnoreCase(uri.scheme, "http") or std.ascii.eqlIgnoreCase(uri.scheme, "https")) and uri.host != null and uri.host.?.percent_encoded.len > 0;
}
pub fn ambientProxy(env: *const std.process.Environ.Map, scheme: []const u8) ?[]const u8 {
    const http = [_][]const u8{ "HTTP_PROXY", "http_proxy", "ALL_PROXY", "all_proxy" };
    const https = [_][]const u8{ "HTTPS_PROXY", "https_proxy", "HTTP_PROXY", "http_proxy", "ALL_PROXY", "all_proxy" };
    const keys: []const []const u8 = if (std.ascii.eqlIgnoreCase(scheme, "http")) &http else if (std.ascii.eqlIgnoreCase(scheme, "https")) &https else return null;
    for (keys) |key| {
        const value = std.mem.trim(u8, env.get(key) orelse continue, " \t\r\n");
        if (validProxy(value)) return value;
    }
    return null;
}
fn noProxyEntries(env: *const std.process.Environ.Map) []const u8 {
    const upper = env.get("NO_PROXY") orelse "";
    return if (upper.len > 0) upper else env.get("no_proxy") orelse "";
}
fn digits(text: []const u8) bool {
    if (text.len == 0) return false;
    for (text) |c| if (!std.ascii.isDigit(c)) return false;
    return true;
}
fn noProxyMatch(host: []const u8, port: u16, raw: []const u8, port_aware: bool) bool {
    var entry = std.mem.trim(u8, raw, " \t\r\n");
    if (entry.len == 0) return false;
    if (std.mem.eql(u8, entry, "*")) return true;
    if (entry[0] == '[') {
        if (std.mem.findScalar(u8, entry, ']')) |close| {
            const suffix = entry[close + 1 ..];
            if (suffix.len > 1 and suffix[0] == ':' and digits(suffix[1..])) {
                if (port_aware and (std.fmt.parseInt(u16, suffix[1..], 10) catch return false) != port) return false;
            }
            entry = entry[0 .. close + 1];
        }
    } else if (std.mem.lastIndexOfScalar(u8, entry, ':')) |colon| {
        if (digits(entry[colon + 1 ..])) {
            if (port_aware and (std.fmt.parseInt(u16, entry[colon + 1 ..], 10) catch return false) != port) return false;
            entry = entry[0..colon];
        }
    }
    entry = hostname(entry);
    if (std.ascii.eqlIgnoreCase(host, entry)) return true;
    // The source's DNS-trust matcher also accepts *.domain; its scoped
    // curl-bypass matcher intentionally only special-cases a leading dot.
    if (port_aware and std.mem.startsWith(u8, entry, "*.")) entry = entry[1..];
    if (std.mem.startsWith(u8, entry, ".")) return std.ascii.endsWithIgnoreCase(host, entry);
    return host.len > entry.len and host[host.len - entry.len - 1] == '.' and std.ascii.endsWithIgnoreCase(host, entry);
}
pub fn ambientBypassed(env: *const std.process.Environ.Map, host: []const u8, port: u16) bool {
    var entries = std.mem.splitScalar(u8, noProxyEntries(env), ',');
    while (entries.next()) |entry| if (noProxyMatch(host, port, entry, true)) return true;
    return false;
}
pub fn scopedBypassed(env: *const std.process.Environ.Map, host: []const u8, port: u16) bool {
    if (std.ascii.eqlIgnoreCase(host, "localhost") or std.ascii.endsWithIgnoreCase(host, ".localhost") or std.mem.eql(u8, host, "127.0.0.1") or std.mem.eql(u8, host, "::1")) return true;
    var entries = std.mem.splitScalar(u8, noProxyEntries(env), ',');
    while (entries.next()) |entry| if (noProxyMatch(host, port, entry, false)) return true;
    return false;
}

test "HTTP-POLICY CIDR is strict same-family and honors partial prefixes" {
    const a = std.testing.allocator;
    const rules = try parseRanges(a, &.{ "198.18.0.0/15", "fd00::/8", "8.8.8.8" });
    defer a.free(rules);
    try std.testing.expect(inRange(try IpAddress.parse("198.19.255.254", 0), rules[0]));
    try std.testing.expect(!inRange(try IpAddress.parse("198.20.0.0", 0), rules[0]));
    try std.testing.expect(!inRange(try IpAddress.parse("::ffff:198.18.1.1", 0), rules[0]));
    for ([_][]const u8{ "1.2.3.4/0", "1.2.3.4/", "1.2.3.4/ 8", "1.2.3.4/33", "::/129", "1.02.3.4", "::/0" }) |bad| try std.testing.expectError(error.InvalidCidr, parseCidr(bad));
}
test "HTTP-POLICY exact pinned blocked ranges include mapped IPv4 but add no new ranges" {
    for ([_][]const u8{ "0.1.2.3", "10.0.0.1", "127.2.3.4", "100.64.0.1", "169.254.0.1", "172.31.0.1", "192.168.1.1", "198.19.0.1", "224.0.0.1", "::", "::1", "fd00::1", "fe80::1", "::ffff:10.0.0.1" }) |bad| try std.testing.expectError(error.BlockedInternalAddress, assertPublic(try IpAddress.parse(bad, 0), &.{}, false));
    for ([_][]const u8{ "8.8.8.8", "100.63.255.255", "100.128.0.1", "192.0.2.1", "2001:db8::1", "ff02::1" }) |good| try assertPublic(try IpAddress.parse(good, 0), &.{}, false);
    try assertPublic(try IpAddress.parse("::ffff:127.1.2.3", 0), &.{}, true);
}
test "HTTP-POLICY hostname deny wins and localhost exemption has source order" {
    const policy: Http.RemotePolicy = .{ .domain_policy = .{ .allow = &.{"example.com"}, .deny = &.{"blocked.example.com"} } };
    try std.testing.expect(!(try checkHostname("deep.example.com", policy)));
    try std.testing.expectError(error.BlockedDomain, checkHostname("blocked.example.com", policy));
    try std.testing.expectError(error.DomainNotAllowed, checkHostname("badexample.com", policy));
    try std.testing.expectError(error.BlockedInternalHostname, checkHostname("child.localhost", .{ .allow_loopback = true }));
    try std.testing.expect(try checkHostname("localhost", .{ .allow_loopback = true, .domain_policy = .{ .deny = &.{"localhost"} } }));
}
test "HTTP-POLICY ambient proxy trust ignores invalid candidates and honors port-aware NO_PROXY" {
    const a = std.testing.allocator;
    var env: std.process.Environ.Map = .init(a);
    defer env.deinit();
    try env.put("HTTPS_PROXY", "socks://invalid.test");
    try env.put("HTTP_PROXY", "http://public-proxy.test:8080");
    try std.testing.expectEqualStrings("http://public-proxy.test:8080", ambientProxy(&env, "https").?);
    try env.put("NO_PROXY", "*.example.com:443,[::1]:8443");
    try std.testing.expect(ambientBypassed(&env, "a.example.com", 443));
    try std.testing.expect(!ambientBypassed(&env, "a.example.com", 80));
    try std.testing.expect(ambientBypassed(&env, "::1", 8443));
    try std.testing.expect(!ambientBypassed(&env, "::1", 443));
}
test "HTTP-POLICY scoped proxy bypass preserves loopback and source port-insensitive suffix rule" {
    const a = std.testing.allocator;
    var env: std.process.Environ.Map = .init(a);
    defer env.deinit();
    try env.put("NO_PROXY", "example.com:123");
    try std.testing.expect(scopedBypassed(&env, "deep.example.com", 443));
    try std.testing.expect(scopedBypassed(&env, "127.0.0.1", 80));
    try std.testing.expect(!scopedBypassed(&env, "127.0.0.2", 80));
}
