//! User-owned connection settings. Project files are never interpreted as
//! SSH options, executables, credentials or proxy commands.
const std = @import("std");
const net = @import("../net/proxy.zig");
const path = @import("path.zig");
const Allocator = std.mem.Allocator;
pub const Platform = enum { linux, windows };
pub const Mode = enum { sftp, agent };
pub const Forward = struct {
    type: enum { local, remote, dynamic },
    port: u16,
    host: []const u8 = "127.0.0.1",
    target: u16 = 0,

    pub fn validate(self: Forward) !void {
        if (self.port == 0 or !net.validHost(self.host)) return error.InvalidTunnel;
        if ((self.type == .dynamic) != (self.target == 0)) return error.InvalidTunnel;
    }

    pub fn parse(input: []const u8) !Forward {
        var fields = std.mem.tokenizeAny(u8, input, " \t");
        const kind = fields.next() orelse return error.InvalidTunnel;
        const port = std.fmt.parseInt(u16, fields.next() orelse return error.InvalidTunnel, 10) catch return error.InvalidTunnel;
        var rule: Forward = .{ .type = if (std.ascii.eqlIgnoreCase(kind, "L")) .local else if (std.ascii.eqlIgnoreCase(kind, "R")) .remote else if (std.ascii.eqlIgnoreCase(kind, "D")) .dynamic else return error.InvalidTunnel, .port = port };
        if (rule.type != .dynamic) {
            const target = net.parseEndpoint(fields.next() orelse return error.InvalidTunnel) catch return error.InvalidTunnel;
            rule.host = target.host;
            rule.target = target.port;
        }
        if (fields.next() != null) return error.InvalidTunnel;
        try rule.validate();
        return rule;
    }
};

pub const Profile = struct {
    name: []const u8,
    host: []const u8,
    wsl: bool = false,
    user: ?[]const u8 = null,
    port: ?u16 = null,
    identity: ?[]const u8 = null,
    workspace: ?[]const u8 = null,
    platform: Platform = .linux,
    proxy: ?[]const u8 = null,
    jump: ?[]const u8 = null,
    mode: Mode = .sftp,
    agent: []const u8 = "zide-agent",
    zls: []const u8 = "zls",
    forwards: []const Forward = &.{},

    pub fn distribution(name: []const u8, workspace: ?[]const u8) Profile {
        return .{ .name = name, .host = name, .workspace = workspace, .wsl = true, .mode = .agent };
    }

    pub fn transport(self: Profile) []const u8 {
        return if (self.wsl) "WSL" else "SSH";
    }

    pub fn validate(self: Profile) !void {
        if (self.name.len == 0 or self.name.len > 128 or !path.printable(self.name)) return error.InvalidProfile;
        if (self.wsl) {
            if (!@import("wsl.zig").valid(self.host) or self.platform != .linux or self.mode != .agent or
                self.port != null or self.user != null or self.identity != null or self.proxy != null or
                self.jump != null or self.forwards.len != 0) return error.InvalidProfile;
        } else if (!net.validHost(self.host) or self.port == 0) return error.InvalidProfile;
        if (self.user) |user| if (!net.validId(user)) return error.InvalidProfile;
        if (self.identity) |id| if (!path.printable(id) or !std.fs.path.isAbsoluteWindows(id) or
            std.mem.findAny(u8, id, "\"%") != null) return error.InvalidIdentity;
        if (self.jump) |jump| {
            var chain = std.mem.splitScalar(u8, jump, ',');
            while (chain.next()) |node| _ = try destination(node);
            if (self.proxy != null) return error.ConflictingProxies;
        }
        if (self.workspace) |root| try path.validateRoot(root, self.platform == .windows);
        try path.validateExecutable(self.agent);
        try path.validateExecutable(self.zls);
        if (self.forwards.len > 32) return error.InvalidTunnel;
        for (self.forwards, 0..) |forward, i| {
            try forward.validate();
            for (self.forwards[0..i]) |previous| {
                if (previous.port == forward.port and (previous.type == .remote) == (forward.type == .remote)) return error.DuplicateTunnel;
            }
        }
    }
};

const Destination = struct { user: ?[]const u8 = null, host: []const u8, port: ?u16 = null };
fn destination(raw: []const u8) !Destination {
    const at = std.mem.findScalar(u8, raw, '@');
    const user = if (at) |i| raw[0..i] else null;
    if (user) |s| if (!net.validId(s)) return error.InvalidProfile;
    const address = if (at) |i| raw[i + 1 ..] else raw;
    if (address.len == 0) return error.InvalidProfile;
    if (address[0] == '[' and address[address.len - 1] == ']' and net.validHost(address[1 .. address.len - 1]))
        return .{ .user = user, .host = address[1 .. address.len - 1] };
    if (net.validHost(address)) return .{ .user = user, .host = address };
    const endpoint = net.parseEndpoint(address) catch return error.InvalidProfile;
    return .{ .user = user, .host = endpoint.host, .port = endpoint.port };
}

/// The path is a literal suffix, not shell syntax. Spaces in it are allowed.
pub fn quick(raw: []const u8) !Profile {
    const input = std.mem.trim(u8, raw, " \t");
    if (std.ascii.startsWithIgnoreCase(input, "wsl://")) {
        const uri = input[6..];
        const split = std.mem.findScalar(u8, uri, '/') orelse uri.len;
        const p = Profile.distribution(uri[0..split], if (split == uri.len) null else uri[split..]);
        try p.validate();
        return p;
    }
    const stop = std.mem.findAny(u8, input, " \t") orelse input.len;
    const dest = try destination(input[0..stop]);
    const root = std.mem.trim(u8, input[stop..], " \t");
    const profile: Profile = .{ .name = input[0..stop], .user = dest.user, .host = dest.host, .port = dest.port, .platform = if (path.isDrive(root)) .windows else .linux, .workspace = if (root.len != 0) root else null };
    try profile.validate();
    return profile;
}

/// Only endpoint and nonsecret options may be stored. Authentication uses
/// the user's Generic Credential for the selected proxy address.
pub fn parseProxy(input: []const u8) !net.Proxy {
    var fields = std.mem.tokenizeAny(u8, input, " \t");
    const id = fields.next() orelse return error.InvalidProxy;
    const kind = fields.next() orelse return error.InvalidProxy;
    const endpoint = net.parseEndpoint(fields.next() orelse return error.InvalidProxy) catch return error.InvalidProxy;
    const credentials = if (fields.next()) |option| if (std.mem.eql(u8, option, "cred")) true else return error.InvalidProxy else false;
    if (fields.next() != null) return error.InvalidProxy;
    const p: net.Proxy = .{
        .id = id,
        .type = if (std.ascii.eqlIgnoreCase(kind, "socks5")) .socks5 else if (std.ascii.eqlIgnoreCase(kind, "http")) .http else return error.InvalidProxy,
        .host = endpoint.host,
        .port = endpoint.port,
        .credentials = credentials,
    };
    try p.validate();
    return p;
}

test "quick proxy and port controls reject secrets and additional arguments" {
    const t = std.testing;
    const p = try parseProxy("office socks5 [::1]:1080 cred");
    try t.expect(p.credentials);
    try t.expectEqualStrings("::1", p.host);
    try t.expectError(error.InvalidProxy, parseProxy("office http user:pass@example.org:8000"));
    try t.expectError(error.InvalidProxy, parseProxy("office http localhost:8080 pass"));
    try t.expectEqual(3000, (try Forward.parse("L 8888 localhost:3000")).target);
    try t.expectEqual(9999, (try Forward.parse("D 9999")).port);
    try t.expectError(error.InvalidTunnel, Forward.parse("R 0 localhost:9999"));
    try t.expectError(error.InvalidTunnel, Forward.parse("D 9999 -g"));
}

pub const Settings = struct {
    version: u32 = 1,
    default_proxy: ?[]const u8 = null,
    workspace_proxies: []const struct { workspace: []const u8, proxy: []const u8 } = &.{},
    proxies: []const net.Proxy = &.{},
    connections: []const Profile = &.{},

    pub fn resolve(self: Settings, id: []const u8) !net.Proxy {
        if (std.mem.eql(u8, id, "direct")) return .{ .id = "direct", .type = .direct };
        if (std.mem.eql(u8, id, "system")) return .{ .id = "system", .type = .system };
        for (self.proxies) |proxy| if (std.mem.eql(u8, id, proxy.id)) return proxy;
        return error.UnknownProxy;
    }

    pub fn route(self: Settings, p: Profile) !?net.Proxy {
        if (p.wsl) return null;
        // An explicit jump chain wins over inherited defaults. With no
        // override, OpenSSH may apply an alias's existing ProxyJump.
        if (p.jump != null) return null;
        if (p.proxy) |id| return try self.resolve(id);
        if (p.workspace) |root| for (self.workspace_proxies) |item| {
            if (std.mem.eql(u8, item.workspace, root)) return try self.resolve(item.proxy);
        };
        return if (self.default_proxy) |id| try self.resolve(id) else null;
    }
    pub fn validate(self: Settings) !void {
        if (self.version != 1 or self.connections.len > 512 or self.proxies.len > 128 or self.workspace_proxies.len > 512) return error.InvalidRemoteConfig;
        for (self.proxies, 0..) |p, i| {
            try p.validate();
            for (self.proxies[0..i]) |prev| if (std.mem.eql(u8, p.id, prev.id)) return error.DuplicateProxy;
        }
        if (self.default_proxy) |id| _ = try self.resolve(id);
        for (self.workspace_proxies, 0..) |item, i| {
            try path.validateRoot(item.workspace, path.isDrive(item.workspace));
            _ = try self.resolve(item.proxy);
            for (self.workspace_proxies[0..i]) |prev| if (std.mem.eql(u8, prev.workspace, item.workspace)) return error.DuplicateProxy;
        }
        for (self.connections, 0..) |p, i| {
            try p.validate();
            _ = try self.route(p);
            for (self.connections[0..i]) |prev| if (std.mem.eql(u8, p.name, prev.name)) return error.DuplicateProfile;
        }
    }
};

test "connection route overrides workspace and global defaults, jump is exclusive" {
    const t = std.testing;
    const cfg = Settings{ .default_proxy = "system", .workspace_proxies = &.{.{ .workspace = "/work", .proxy = "office" }}, .proxies = &.{.{ .id = "office", .type = .socks5, .host = "localhost", .port = 1080 }} };
    try cfg.validate();
    var p = try quick("dev@[::1]:2200 /work");
    try t.expectEqualStrings("::1", p.host);
    try t.expectEqual(2200, p.port.?);
    try t.expectEqual(net.Kind.socks5, (try cfg.route(p)).?.type);
    p.workspace = "/other";
    try t.expectEqual(net.Kind.system, (try cfg.route(p)).?.type);
    p.proxy = "direct";
    try t.expectEqual(net.Kind.direct, (try cfg.route(p)).?.type);
    p.jump = "dev@gate:22";
    try t.expectError(error.ConflictingProxies, p.validate());
    p.proxy = null;
    try t.expect((try cfg.route(p)) == null);
    try t.expectError(error.InvalidProfile, quick("-oProxyCommand=x"));
    try t.expectError(error.InvalidProfile, quick("a@b&cmd"));
}
