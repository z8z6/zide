//! The manager owns a read-only snapshot. A failed reload leaves the old
//! profiles intact. Live layers own separate copies of resolved connections.
const std = @import("std");
const Atomic = @import("../storage/atomic.zig");
const profiles = @import("profile.zig");
const ssh = @import("ssh.zig");
const Registry = @This();
const Allocator = std.mem.Allocator;
const cwd = std.Io.Dir.cwd;
const max_config = 1024 * 1024;
pub const filename = "remotes.json";

arena: std.heap.ArenaAllocator.State = .{},
settings: profiles.Settings = .{},
aliases: []const []const u8 = &.{},
wsl: ?*@import("wsl.zig").Task = null,
distributions: []const []const u8 = &.{},
file: []const u8 = "",
tools: ssh.Tools = .{},
original: []const u8 = "",
loaded: bool = false,

pub fn deinit(self: *Registry, a: Allocator) void {
    if (self.wsl) |task| task.destroy();
    self.arena.promote(a).deinit();
    self.* = .{};
}
fn read(io: std.Io, a: Allocator, file: []const u8) ![]const u8 {
    return cwd().readFileAlloc(io, file, a, .limited(max_config)) catch |err| switch (err) {
        error.FileNotFound => "",
        else => return err,
    };
}

pub fn reload(self: *Registry, proc: std.process.Init, dir: ?[]const u8, legacy: ?[]const u8) !void {
    const folder = dir orelse return error.MissingStateDirectory;
    var arena = std.heap.ArenaAllocator.init(proc.gpa);
    errdefer arena.deinit();
    const a = arena.allocator();
    var next = Registry{ .loaded = true };
    next.file = try std.fs.path.join(a, &.{ folder, filename });
    const primary = cwd().readFileAlloc(proc.io, next.file, a, .limited(max_config)) catch |err| switch (err) {
        error.FileNotFound => null,
        else => return err,
    };
    // Keep conflict detection tied to the file we will actually write.
    // Even an empty file at the new path opts out of the legacy fallback.
    next.original = primary orelse "";
    const source = primary orelse if (legacy) |old|
        try read(proc.io, a, try std.fs.path.join(a, &.{ old, filename }))
    else
        "";
    if (source.len != 0) {
        next.settings = std.json.parseFromSliceLeaky(profiles.Settings, a, std.mem.trimStart(u8, source, "\xef\xbb\xbf"), .{}) catch return error.InvalidRemoteConfig;
        try next.settings.validate();
    }
    const env = proc.environ_map;
    const windows = env.get("SystemRoot") orelse "C:\\Windows";
    const home = env.get("USERPROFILE") orelse return error.MissingHome;
    const bin = try std.process.executableDirPathAlloc(proc.io, a);
    const current = try std.process.currentPathAlloc(proc.io, a);
    next.tools = .{
        .bin = bin,
        .wsl = try std.fs.path.join(a, &.{ windows, "System32", "wsl.exe" }),
        .ssh = try std.fs.path.join(a, &.{ windows, "System32", "OpenSSH", "ssh.exe" }),
        .bridge = if (env.get("ZIDE_PROXY_EXE")) |path| try std.fs.path.resolveAlloc(a, &.{ current, path }) else try std.fs.path.join(a, &.{ bin, "zide-proxy.exe" }),
        .config = if (env.get("ZIDE_SSH_CONFIG")) |path| try std.fs.path.resolveAlloc(a, &.{ current, path }) else null,
        .cwd = home,
    };
    const config = next.tools.config orelse try std.fs.path.join(a, &.{ home, ".ssh", "config" });
    next.aliases = try @import("ssh_config.zig").aliases(a, try read(proc.io, a, config));
    next.arena = arena.state;
    self.deinit(proc.gpa);
    self.* = next;
}

/// Only enumerate on demand. The completed worker owns the names until reload.
pub fn pollWsl(self: *Registry, a: Allocator, io: std.Io, visible: bool) !bool {
    if (!self.loaded) return false;
    if (self.wsl == null and visible) {
        const task = try @import("wsl.zig").Task.create(a, io);
        self.wsl = task;
        task.job = .{ .exe = self.tools.wsl };
        try task.start();
    }
    const task = self.wsl orelse return false;
    if (task.future == null or !task.ready()) return false;
    task.finish() catch return false;
    self.distributions = task.job.names;
    return self.distributions.len != 0;
}

pub fn count(self: *const Registry) usize {
    return self.settings.connections.len + self.aliases.len + self.distributions.len;
}
pub fn profile(self: *const Registry, i: usize) !profiles.Profile {
    if (i >= self.count()) return error.InvalidProfile;
    if (i < self.settings.connections.len) return self.settings.connections[i];
    const index = i - self.settings.connections.len;
    if (index >= self.aliases.len) return profiles.Profile.distribution(self.distributions[index - self.aliases.len], null);
    const alias = self.aliases[index];
    return .{ .name = alias, .host = alias };
}

pub fn resolve(self: *const Registry, p: profiles.Profile) !ssh.Connection {
    if (!self.loaded) return error.InvalidRemoteConfig;
    try p.validate();
    return .{ .profile = p, .tools = self.tools, .proxy = try self.settings.route(p) };
}

pub const Change = union(enum) {
    create,
    connection: profiles.Profile,
    proxy: @import("../net/proxy.zig").Proxy,
    default_proxy: ?[]const u8,
};
pub fn store(self: *const Registry, proc: std.process.Init, change: Change) !void {
    if (!self.loaded) return error.InvalidRemoteConfig;
    var arena = std.heap.ArenaAllocator.init(proc.gpa);
    defer arena.deinit();
    const a = arena.allocator();
    var cfg = self.settings;
    switch (change) {
        .create => {},
        .connection => |p| cfg.connections = try std.mem.concat(a, profiles.Profile, &.{ cfg.connections, &.{p} }),
        .proxy => |p| cfg.proxies = try std.mem.concat(a, @TypeOf(p), &.{ cfg.proxies, &.{p} }),
        .default_proxy => |id| cfg.default_proxy = id,
    }
    try cfg.validate();
    const bytes = try std.json.Stringify.valueAlloc(a, cfg, .{ .whitespace = .indent_2, .emit_null_optional_fields = false });
    if (bytes.len > max_config) return error.InvalidRemoteConfig;
    const dir = cwd();
    try dir.createDirPath(proc.io, std.fs.path.dirname(self.file) orelse ".");
    if (!std.mem.eql(u8, try read(proc.io, a, self.file), self.original)) return error.FileChanged;
    try Atomic.replace(proc.io, self.file, bytes, .{});
}
