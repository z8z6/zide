//! RFC 1928 CONNECT with optional RFC 1929 credentials. Name resolution
//! belongs to the proxy. Read exactly the reply, never consume SSH bytes.
const std = @import("std");
const proxy = @import("proxy.zig");

pub fn connect(link: anytype, target: proxy.Endpoint, auth: ?proxy.Auth) !void {
    try target.validate();
    const method: u8 = if (auth != null) 2 else 0;
    try link.write(&.{ 5, 1, method });
    var reply: [4]u8 = undefined;
    try link.exact(reply[0..2]);
    if (reply[0] != 5 or reply[1] != method) return error.ProxyAuthRejected;
    if (auth) |secret| {
        const user = secret.username;
        const pass = secret.password;
        if (user.len == 0 or user.len > 255 or pass.len == 0 or pass.len > 255) return error.InvalidCredential;
        try link.write(&.{ 1, @intCast(user.len) });
        try link.write(user);
        try link.write(&.{@intCast(pass.len)});
        try link.write(pass);
        try link.exact(reply[0..2]);
        if (reply[0] != 1 or reply[1] != 0) return error.ProxyAuthRejected;
    }
    if (std.Io.net.IpAddress.parse(target.host, target.port)) |ip| {
        switch (ip) {
            .ip4 => |addr| {
                try link.write(&.{ 5, 1, 0, 1 });
                try link.write(&addr.bytes);
            },
            .ip6 => |addr| {
                try link.write(&.{ 5, 1, 0, 4 });
                try link.write(&addr.bytes);
            },
        }
    } else |_| {
        try link.write(&.{ 5, 1, 0, 3, @intCast(target.host.len) });
        try link.write(target.host);
    }
    try link.write(&.{ @intCast(target.port >> 8), @truncate(target.port) });
    try link.exact(&reply);
    if (reply[0] != 5 or reply[2] != 0) return error.InvalidProxyReply;
    if (reply[1] != 0) return error.ProxyConnectFailed;
    var scratch: [257]u8 = undefined;
    const n: usize = switch (reply[3]) {
        1 => 4,
        4 => 16,
        3 => blk: {
            try link.exact(scratch[0..1]);
            break :blk scratch[0];
        },
        else => return error.InvalidProxyReply,
    };
    try link.exact(scratch[0 .. n + 2]);
}

test "SOCKS5 uses remote DNS and consumes only the SOCKS response" {
    var link = proxy.TestLink{ .input = "\x05\x02\x01\x00\x05\x00\x00\x03\x03abc\x00\x16SSH" };
    try connect(&link, .{ .host = "alias", .port = 2222 }, .{ .username = "u", .password = "p" });
    try std.testing.expectEqualStrings("\x05\x01\x02\x01\x01u\x01p\x05\x01\x00\x03\x05alias\x08\xae", link.output[0..link.used]);
    try std.testing.expectEqualStrings("SSH", link.input);
    link = .{ .input = "\x05\x00" };
    try std.testing.expectError(error.ProxyAuthRejected, connect(&link, .{ .host = "localhost", .port = 22 }, .{ .username = "u", .password = "p" }));
}
