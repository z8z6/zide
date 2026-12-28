//! Resolve the signed-in user's HTTPS tunnel route. Never silently bypass
//! an explicit proxy that is malformed or not supported.
const std = @import("std");
const Allocator = std.mem.Allocator;
const win = @import("net_win");
const proxy = @import("proxy.zig");
const wide = std.unicode.utf8ToUtf16LeStringLiteral;

pub const Route = struct {
    kind: proxy.Kind,
    endpoint: proxy.Endpoint,
};

fn utf8(a: Allocator, ptr: [*c]const u16) ![]const u8 {
    return if (ptr == null) "" else std.unicode.utf16LeToUtf8Alloc(a, std.mem.span(ptr));
}

pub fn resolve(a: Allocator, target: proxy.Endpoint) !Route {
    var cfg: win.WINHTTP_CURRENT_USER_IE_PROXY_CONFIG = .{};
    if (win.WinHttpGetIEProxyConfigForCurrentUser(&cfg) == 0) return error.SystemProxyUnavailable;
    defer {
        _ = win.GlobalFree(cfg.lpszProxy);
        _ = win.GlobalFree(cfg.lpszProxyBypass);
        _ = win.GlobalFree(cfg.lpszAutoConfigUrl);
    }
    var settings = try utf8(a, cfg.lpszProxy);
    var bypass = try utf8(a, cfg.lpszProxyBypass);
    if (cfg.lpszAutoConfigUrl != null or cfg.fAutoDetect != 0) {
        const session = win.WinHttpOpen(wide("Zide"), win.WINHTTP_ACCESS_TYPE_NO_PROXY, null, null, 0) orelse return error.SystemProxyUnavailable;
        defer _ = win.WinHttpCloseHandle(session);
        _ = win.WinHttpSetTimeouts(session, 3500, 3500, 3500, 3500);
        var options: win.WINHTTP_AUTOPROXY_OPTIONS = .{};
        if (cfg.lpszAutoConfigUrl != null) {
            options.dwFlags = win.WINHTTP_AUTOPROXY_CONFIG_URL;
            options.lpszAutoConfigUrl = cfg.lpszAutoConfigUrl;
        } else {
            options.dwFlags = win.WINHTTP_AUTOPROXY_AUTO_DETECT;
            options.dwAutoDetectFlags = win.WINHTTP_AUTO_DETECT_TYPE_DHCP | win.WINHTTP_AUTO_DETECT_TYPE_DNS_A;
        }
        const url = if (std.mem.findScalar(u8, target.host, ':') != null)
            try std.fmt.allocPrint(a, "https://[{s}]:{d}/", .{ target.host, target.port })
        else
            try std.fmt.allocPrint(a, "https://{s}:{d}/", .{ target.host, target.port });
        const wurl = try std.unicode.utf8ToUtf16LeAllocZ(a, url);
        var result: win.WINHTTP_PROXY_INFO = .{};
        if (win.WinHttpGetProxyForUrl(session, wurl, &options, &result) != 0) {
            defer _ = win.GlobalFree(result.lpszProxy);
            defer _ = win.GlobalFree(result.lpszProxyBypass);
            settings = try utf8(a, result.lpszProxy);
            bypass = try utf8(a, result.lpszProxyBypass);
        } else if (cfg.lpszAutoConfigUrl != null and settings.len == 0) return error.SystemProxyUnavailable;
    }
    return choose(settings, bypass, target);
}

fn match(pattern: []const u8, host: []const u8) bool {
    var p: usize = 0;
    var i: usize = 0;
    var star: ?usize = null;
    var after: usize = 0;
    while (i < host.len) {
        if (p < pattern.len and (pattern[p] == '?' or std.ascii.toLower(pattern[p]) == std.ascii.toLower(host[i]))) {
            i += 1;
            p += 1;
        } else if (p < pattern.len and pattern[p] == '*') {
            star = p;
            after = i;
            p += 1;
        } else if (star) |s| {
            after += 1;
            i = after;
            p = s + 1;
        } else return false;
    }
    return std.mem.trim(u8, pattern[p..], "*").len == 0;
}

fn choose(settings: []const u8, bypass: []const u8, target: proxy.Endpoint) !Route {
    const direct = Route{ .kind = .direct, .endpoint = target };
    if (settings.len == 0) return direct;
    var skip = std.mem.tokenizeAny(u8, bypass, "; ,");
    while (skip.next()) |pattern| {
        if (std.ascii.eqlIgnoreCase(pattern, "<local>") and std.mem.findAny(u8, target.host, ".:") == null) return direct;
        if (match(pattern, target.host)) return direct;
    }
    var it = std.mem.tokenizeAny(u8, settings, "; ");
    var http: ?[]const u8 = null;
    var socks: ?[]const u8 = null;
    while (it.next()) |entry| {
        if (std.mem.startsWith(u8, entry, "https=")) {
            http = entry[6..];
            break;
        } else if (std.mem.startsWith(u8, entry, "http=")) http = entry[5..] else if (std.mem.startsWith(u8, entry, "socks=")) socks = entry[6..] else if (std.mem.findScalar(u8, entry, '=') == null and http == null) http = entry;
    }
    if (http) |value| {
        if (std.mem.startsWith(u8, value, "socks5://")) return .{ .kind = .socks5, .endpoint = try proxy.parseEndpoint(value[9..]) };
        const raw = if (std.mem.startsWith(u8, value, "http://")) value[7..] else value;
        return .{ .kind = .http, .endpoint = try proxy.parseEndpoint(raw) };
    }
    if (socks) |value| return .{ .kind = .socks5, .endpoint = try proxy.parseEndpoint(value) };
    return error.UnsupportedSystemProxy;
}

/// Explicit opt-in. Credential targets are bound to the protocol and endpoint.
pub fn credentials(a: Allocator, route: Route) !proxy.Auth {
    const key = try std.fmt.allocPrint(a, "Zide/proxy/{t}/{s}:{d}", .{ route.kind, route.endpoint.host, route.endpoint.port });
    const name = try std.unicode.utf8ToUtf16LeAllocZ(a, key);
    var record: win.PCREDENTIALW = null;
    if (win.CredReadW(name, win.CRED_TYPE_GENERIC, 0, &record) == 0) return error.CredentialNotFound;
    defer win.CredFree(record);
    if (record.*.CredentialBlobSize == 0 or record.*.CredentialBlobSize % 2 != 0 or record.*.UserName == null) return error.InvalidCredential;
    const bytes = record.*.CredentialBlob[0..record.*.CredentialBlobSize];
    defer std.crypto.secureZero(u8, bytes);
    const text = std.mem.bytesAsSlice(u16, bytes);
    const user = try utf8(a, record.*.UserName);
    const password = try std.unicode.utf16LeToUtf8Alloc(a, @alignCast(text));
    return .{ .username = user, .password = password };
}

test "system route prefers HTTPS and respects the Windows bypass list" {
    const target = proxy.Endpoint{ .host = "build.corp", .port = 22 };
    const servers = "http=one:3128;https=two:3129;socks=three:1080";
    try std.testing.expectEqualStrings("two", (try choose(servers, "", target)).endpoint.host);
    try std.testing.expectEqual(proxy.Kind.direct, (try choose(servers, "*.CORP;<local>", target)).kind);
    try std.testing.expectEqual(proxy.Kind.socks5, (try choose("socks=three:1080", "", target)).kind);
    try std.testing.expectError(error.UnsupportedSystemProxy, choose("ftp=invalid:8000", "", target));
}
