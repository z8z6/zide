//! HTTP CONNECT, bounded response headers, no redirects or auth fallback.
const std = @import("std");
const proxy = @import("proxy.zig");

pub fn connect(link: anytype, target: proxy.Endpoint, auth: ?proxy.Auth) !void {
    try target.validate();
    var address: [272]u8 = undefined;
    const ipv6 = std.mem.findScalar(u8, target.host, ':') != null;
    const host = try std.fmt.bufPrint(&address, "{s}{s}{s}:{d}", .{ if (ipv6) "[" else "", target.host, if (ipv6) "]" else "", target.port });
    var line: [640]u8 = undefined;
    try link.write(try std.fmt.bufPrint(&line, "CONNECT {s} HTTP/1.1\r\nHost: {s}\r\n", .{ host, host }));
    if (auth) |secret| {
        if (std.mem.findScalar(u8, secret.username, ':') != null) return error.InvalidCredential;
        var raw: [4096]u8 = undefined;
        defer std.crypto.secureZero(u8, &raw);
        var encoded: [5500]u8 = undefined;
        defer std.crypto.secureZero(u8, &encoded);
        const pair = try std.fmt.bufPrint(&raw, "{s}:{s}", .{ secret.username, secret.password });
        try link.write("Proxy-Authorization: Basic ");
        try link.write(std.base64.standard.Encoder.encode(&encoded, pair));
        try link.write("\r\n");
    }
    try link.write("\r\n");
    var header: [16384]u8 = undefined;
    for (0..header.len) |i| {
        try link.exact(header[i..][0..1]);
        if (i < 3 or !std.mem.eql(u8, header[i - 3 ..][0..4], "\r\n\r\n")) continue;
        var fields = std.mem.tokenizeAny(u8, header[0 .. i + 1], " \r\n");
        const version = fields.next() orelse return error.InvalidProxyReply;
        if (!std.mem.eql(u8, version, "HTTP/1.1") and !std.mem.eql(u8, version, "HTTP/1.0")) return error.InvalidProxyReply;
        const status = fields.next() orelse return error.InvalidProxyReply;
        if (std.mem.eql(u8, status, "407")) return error.ProxyAuthRejected;
        if (status.len != 3 or status[0] != '2' or !std.ascii.isDigit(status[1]) or !std.ascii.isDigit(status[2])) return error.ProxyConnectFailed;
        return;
    }
    return error.InvalidProxyReply;
}

test "CONNECT brackets IPv6 and does not lose a pipelined SSH banner" {
    const t = std.testing;
    var link = proxy.TestLink{ .input = "HTTP/1.1 200 OK\r\n\r\nSSH-2.0" };
    const target = proxy.Endpoint{ .host = "::1", .port = 22 };
    try connect(&link, target, .{ .username = "a", .password = "b" });
    try t.expectEqualStrings("CONNECT [::1]:22 HTTP/1.1\r\nHost: [::1]:22\r\nProxy-Authorization: Basic YTpi\r\n\r\n", link.output[0..link.used]);
    try t.expectEqualStrings("SSH-2.0", link.input);
    link = .{ .input = "HTTP/1.1 407 Required\r\n\r\n" };
    try t.expectError(error.ProxyAuthRejected, connect(&link, target, null));
}
