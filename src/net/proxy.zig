//! Proxy settings contain references to Windows credentials, never secrets.
const std = @import("std");
pub const Kind = enum { direct, system, http, socks5 };
pub const Endpoint = struct {
    host: []const u8,
    port: u16,
    pub fn validate(self: Endpoint) !void {
        if (!validHost(self.host) or self.port == 0) return error.InvalidEndpoint;
    }
};

pub const Proxy = struct {
    id: []const u8,
    type: Kind,
    host: []const u8 = "",
    port: u16 = 0,
    credentials: bool = false,

    pub fn validate(self: Proxy) !void {
        if (!validId(self.id) or std.mem.eql(u8, self.id, "direct") or std.mem.eql(u8, self.id, "system")) return error.InvalidProxy;
        switch (self.type) {
            .direct, .system => if (self.credentials or self.host.len != 0 or self.port != 0) return error.InvalidProxy,
            .http, .socks5 => try (Endpoint{ .host = self.host, .port = self.port }).validate(),
        }
    }
};

pub fn validId(name: []const u8) bool {
    if (name.len == 0 or name.len > 128 or name[0] == '-') return false;
    for (name) |c| if (!(std.ascii.isAlphanumeric(c) or c == '.' or c == '_' or c == '-')) return false;
    return true;
}

/// Hostnames are also used in OpenSSH's ProxyCommand expansion.
pub fn validHost(host: []const u8) bool {
    if (host.len == 0 or host.len > 253 or host[0] == '-') return false;
    if (std.mem.findScalar(u8, host, ':') != null) {
        _ = std.Io.net.Ip6Address.parse(host, 0) catch return false;
        return true;
    }
    for (host) |c| if (!(std.ascii.isAlphanumeric(c) or c == '.' or c == '_' or c == '-')) return false;
    return true;
}

pub fn parseEndpoint(value: []const u8) !Endpoint {
    const split = std.mem.findScalarLast(u8, value, ':') orelse return error.InvalidEndpoint;
    var host = value[0..split];
    if (host.len > 2 and host[0] == '[' and host[host.len - 1] == ']') host = host[1 .. host.len - 1];
    const port = std.fmt.parseInt(u16, value[split + 1 ..], 10) catch return error.InvalidEndpoint;
    const endpoint: Endpoint = .{ .host = host, .port = port };
    try endpoint.validate();
    return endpoint;
}

pub const Auth = struct { username: []const u8, password: []const u8 };

test "reject command fragments and malformed endpoints before building a proxy command" {
    const t = std.testing;
    for ([_][]const u8{ "", "-o", "user@host", "arg x", "a;echo", "a%p", "a&b", "a\"b", "host:22" }) |name|
        try t.expect(!validHost(name));
    try t.expectEqualStrings("::1", (try parseEndpoint("[::1]:1080")).host);
    try t.expectError(error.InvalidEndpoint, parseEndpoint("localhost:0"));
    try t.expectError(error.InvalidEndpoint, parseEndpoint("localhost:65536"));
}

pub const TestLink = struct {
    input: []const u8,
    output: [8192]u8 = undefined,
    used: usize = 0,
    pub fn exact(self: *TestLink, buf: []u8) !void {
        if (buf.len > self.input.len) return error.EndOfStream;
        @memcpy(buf, self.input[0..buf.len]);
        self.input = self.input[buf.len..];
    }
    pub fn write(self: *TestLink, buf: []const u8) !void {
        @memcpy(self.output[self.used..][0..buf.len], buf);
        self.used += buf.len;
    }
};
