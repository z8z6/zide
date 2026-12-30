//! SSH argument construction. Local invocation always passes an argv vector.
//! Only predefined operations go through the remote command interpreter.
const std = @import("std");
const profiles = @import("profile.zig");
const path = @import("path.zig");
const net = @import("../net/proxy.zig");
const Allocator = std.mem.Allocator;
const fmt = std.fmt.allocPrint;

pub const Tools = struct {
    ssh: []const u8 = "ssh.exe",
    wsl: []const u8 = "wsl.exe",
    bin: []const u8 = "",
    config: ?[]const u8 = null,
    bridge: []const u8 = "",
    cwd: []const u8 = "",
};

pub const Operation = union(enum) {
    terminal,
    sftp,
    agent,
    zls,
    build,
    check: []const u8,
    forward: profiles.Forward,
};

pub const Connection = struct {
    profile: profiles.Profile,
    tools: Tools,
    proxy: ?net.Proxy = null,

    /// Freeze the resolved configuration for a layer or terminal. Config
    /// reloads must not redirect a pending save to a different server.
    pub fn copy(self: Connection, arena: Allocator) !Connection {
        const bytes = try std.json.Stringify.valueAlloc(arena, self, .{});
        return std.json.parseFromSliceLeaky(Connection, arena, bytes, .{});
    }

    pub fn argv(self: Connection, arena: Allocator, op: Operation) ![]const []const u8 {
        const p = self.profile;
        try p.validate();
        if (p.wsl) return self.wslArgs(arena, op);
        var args: std.ArrayList([]const u8) = .empty;
        try args.append(arena, self.tools.ssh);
        if (self.tools.config) |file| try args.appendSlice(arena, &.{ "-F", file });
        try args.appendSlice(arena, &.{ "-oConnectTimeout=12", "-oConnectionAttempts=1", "-oServerAliveInterval=15", "-oServerAliveCountMax=3", "-oPermitLocalCommand=no", "-oForwardAgent=no", "-oUpdateHostKeys=no" });
        if (op == .terminal) {
            try args.appendSlice(arena, &.{ "-tt", "-oStrictHostKeyChecking=ask" });
        } else {
            try args.appendSlice(arena, &.{ "-T", "-oBatchMode=yes", "-oStrictHostKeyChecking=yes" });
        }
        if (op != .forward) try args.append(arena, "-oClearAllForwardings=yes");
        if (p.port) |port| try args.appendSlice(arena, &.{ "-p", try fmt(arena, "{d}", .{port}) });
        if (p.user) |user| try args.appendSlice(arena, &.{ "-l", user });
        if (p.identity) |id| try args.appendSlice(arena, &.{ "-i", id, "-oIdentitiesOnly=yes" });
        if (p.jump) |jump| try args.appendSlice(arena, &.{ "-J", jump });
        if (self.proxy) |route| {
            if (p.jump != null) return error.ConflictingProxies;
            if (route.type == .direct) {
                try args.append(arena, "-oProxyCommand=none");
            } else {
                if (route.type != .system) try route.validate();
                const exe = self.tools.bridge;
                if (!std.fs.path.isAbsoluteWindows(exe) or std.mem.findAny(u8, exe, "\r\n\"%&|<>^") != null) return error.InvalidProxyExecutable;
                const portable = try std.mem.replaceOwned(u8, arena, exe, "\\", "/");
                const proxy_cmd = try fmt(arena, "ProxyCommand=\"{s}\" {t} {s} {d} {s} %h %p", .{ portable, route.type, if (route.type == .system) "-" else route.host, route.port, if (route.credentials) "credential" else "none" });
                try args.appendSlice(arena, &.{ "-o", proxy_cmd });
            }
        }
        switch (op) {
            .sftp => try args.append(arena, "-s"),
            .forward => |f| {
                try f.validate();
                const listen = try fmt(arena, "127.0.0.1:{d}", .{f.port});
                const dest = if (std.mem.findScalar(u8, f.host, ':') != null) try fmt(arena, "[{s}]", .{f.host}) else f.host;
                const flag: []const u8 = switch (f.type) {
                    .local => "-L",
                    .remote => "-R",
                    .dynamic => "-D",
                };
                const rule = if (f.type == .dynamic) listen else try fmt(arena, "{s}:{s}:{d}", .{ listen, dest, f.target });
                try args.appendSlice(arena, &.{ "-N", "-oExitOnForwardFailure=yes", flag, rule });
            },
            else => {},
        }
        try args.append(arena, p.host);
        if (try self.command(arena, op)) |cmd| try args.append(arena, cmd);
        return args.items;
    }

    fn wslArgs(self: Connection, a: Allocator, op: Operation) ![]const []const u8 {
        const p = self.profile;
        const root = p.workspace orelse "~";
        var args: std.ArrayList([]const u8) = .empty;
        try args.appendSlice(a, &.{ self.tools.wsl, "--distribution", p.host, "--cd", if (op == .agent) self.tools.bin else root });
        // WSL translates the Windows executable directory with its own mount
        // settings. No shell interpolation, SSH server or remote install.
        switch (op) {
            .terminal => {},
            .agent => {
                if (!std.fs.path.isAbsoluteWindows(self.tools.bin)) return error.MissingWslAgent;
                try args.appendSlice(a, &.{ "--exec", "./zide-agent-linux-x86_64", "--stdio" });
            },
            .zls => try args.appendSlice(a, &.{ "--exec", p.zls }),
            .build => try args.appendSlice(a, &.{ "--exec", "zig", "build", "--summary", "all" }),
            .check => |rel| try args.appendSlice(a, &.{ "--exec", "zig", "ast-check", try path.join(a, root, rel) }),
            .sftp, .forward => return error.UnsupportedWslOperation,
        }
        return args.items;
    }

    fn command(self: Connection, a: Allocator, op: Operation) !?[]const u8 {
        const p = self.profile;
        switch (op) {
            .sftp => return "sftp",
            .forward => return null,
            .agent => return try fmt(a, "{s} --stdio", .{p.agent}),
            .zls => return p.zls,
            else => {},
        }
        const root = p.workspace orelse if (op == .terminal) return null else return error.MissingRemoteRoot;
        if (p.platform == .windows) {
            const dir = try windowsPath(a, root);
            const script = switch (op) {
                .terminal => "",
                .build => "zig build --summary all; exit $LASTEXITCODE",
                .check => |rel| try fmt(a, "zig ast-check {s}; exit $LASTEXITCODE", .{try windowsPath(a, try path.join(a, root, rel))}),
                else => unreachable,
            };
            return try fmt(a, "powershell.exe -NoLogo -NoProfile {s} -Command \"Set-Location -ErrorAction Stop -LiteralPath {s}; {s}\"", .{ if (op == .terminal) "-NoExit" else "-NonInteractive", dir, script });
        }
        const script = switch (op) {
            .terminal => "exec \"${SHELL:-/bin/sh}\" -l",
            .build => "exec zig build --summary all",
            .check => |rel| try fmt(a, "exec zig ast-check {s}", .{try path.quote(a, try path.join(a, root, rel))}),
            else => unreachable,
        };
        return try fmt(a, "cd {s} && {s}", .{ try path.quote(a, root), script });
    }

    fn windowsPath(a: Allocator, value: []const u8) ![]const u8 {
        if (std.mem.findAny(u8, value, "%!$&^" ++ "\x60" ++ "\"") != null) return error.InvalidRemotePath;
        return try fmt(a, "'{s}'", .{try std.mem.replaceOwned(u8, a, value, "'", "''")});
    }
};

test "WSL commands preserve Linux paths and bypass SSH configuration" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const c = Connection{ .profile = try profiles.quick("wsl://My Linux/home/开发 project"), .tools = .{ .bin = "E:\\My IDE" } };
    try t.expect(try (profiles.Settings{ .default_proxy = "system" }).route(c.profile) == null);
    const terminal = try c.argv(a, .terminal);
    try t.expectEqualStrings("wsl.exe", terminal[0]);
    try t.expectEqualStrings("My Linux", terminal[2]);
    try t.expectEqualStrings("/home/开发 project", terminal[4]);
    const agent = try c.argv(a, .agent);
    try t.expectEqualStrings(c.tools.bin, agent[4]);
    try t.expectEqualStrings("./zide-agent-linux-x86_64", agent[6]);
    const check = try c.argv(a, .{ .check = "src/a b.zig" });
    try t.expectEqualStrings("/home/开发 project/src/a b.zig", check[8]);
    try t.expectError(error.UnsupportedWslOperation, c.argv(a, .sftp));
    try t.expectError(error.InvalidProfile, profiles.quick("wsl://--help/project"));
    try t.expectError(error.InvalidRemotePath, profiles.quick("wsl://Ubuntu/home/../tmp"));
}

test "argv keeps terminal interactive, file transport noninteractive and forwarding explicit" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const c = Connection{ .profile = try profiles.quick("dev@box /work/fred's folder"), .tools = .{ .bridge = "C:\\My IDE\\zide-proxy.exe" }, .proxy = .{ .id = "edge", .type = .http, .host = "localhost", .port = 3128 } };
    const batch = try c.argv(a, .sftp);
    try t.expectEqualStrings("sftp", batch[batch.len - 1]);
    try t.expectEqualStrings("box", batch[batch.len - 2]);
    try t.expect(std.mem.find(u8, try std.mem.join(a, " ", batch), "-oBatchMode=yes") != null);
    const interactive = try c.argv(a, .terminal);
    try t.expect(std.mem.find(u8, interactive[interactive.len - 1], "fred'\\''s folder") != null);
    const args = try c.argv(a, .{ .forward = .{ .type = .local, .port = 10022, .host = "::1", .target = 22 } });
    try t.expectEqualStrings("127.0.0.1:10022:[::1]:22", args[args.len - 2]);
    try t.expectError(error.InvalidRemotePath, c.argv(a, .{ .check = "../other.zig" }));
}
