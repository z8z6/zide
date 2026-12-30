//! One directory per request, independent from the editor's index worker.
//! The active remote workspace is a hard boundary. Only the separate
//! "open project on host" dialog may browse above that workspace.
const std = @import("std");
const FilePicker = @import("zide_ui").components.FilePicker;
pub const parent = FilePicker.parent;
const Entry = FilePicker.Entry;
const wire = @import("../../remote/path.zig");
const ssh = @import("../../remote/ssh.zig");
const Sftp = @import("../../remote/sftp.zig");
const Channel = @import("../../remote/channel.zig");
const Workspace = @import("../../editor/workspace.zig");
const Allocator = std.mem.Allocator;
const Directory = @This();

pub const Remote = struct {
    connection: ssh.Connection,
    root: []const u8,
    index: ?*const Workspace = null,

    pub fn workspace(ws: *const Workspace) Remote {
        const connection = ws.remote().?.connection;
        return .{
            .connection = connection,
            .root = ws.folders.paths[0],
            .index = if (connection.profile.mode == .agent) ws else null,
        };
    }
};

/// An explicit project choice can change the host's drive or platform.
/// Ordinary file pickers must always use resolve() with their fixed boundary.
pub fn hostPath(a: Allocator, value: []const u8) ![]const u8 {
    const drive = value.len >= 3 and value[1] == ':' and (value[2] == '/' or value[2] == '\\');
    const input = if (drive) try std.mem.replaceOwned(u8, a, value, "\\", "/") else value;
    const minimum: usize = if (drive) 3 else 1;
    var clean = input;
    while (clean.len > minimum and clean[clean.len - 1] == '/') clean = clean[0 .. clean.len - 1];
    try wire.validateRoot(clean, drive);
    return clean;
}

/// Resolve typed paths with the appropriate host semantics. Parent navigation
/// is explicit, so the wire path never contains untrusted dot components.
pub fn resolve(a: Allocator, folder: []const u8, value: []const u8, root: ?[]const u8) ![]const u8 {
    if (std.mem.findScalar(u8, value, 0) != null or value.len == 0) return error.InvalidPath;
    const boundary = root orelse return error.InvalidRemotePath;
    const windows = wire.isDrive(boundary);
    const input = if (windows) try std.mem.replaceOwned(u8, a, value, "\\", "/") else value;
    const absolute = input[0] == '/' or wire.isDrive(input);
    const minimum: usize = if (wire.isDrive(input)) 3 else 1;
    var clean = input;
    while (clean.len > minimum and clean[clean.len - 1] == '/') clean = clean[0 .. clean.len - 1];
    var result = if (absolute) clean else try wire.join(a, folder, clean);
    try wire.validateRoot(result, windows);
    // Preserve the workspace's exact spelling for the wire protocol even
    // when a Windows user types a differently cased drive or root.
    if (windows and std.ascii.startsWithIgnoreCase(result, boundary) and !std.mem.startsWith(u8, result, boundary)) {
        result = try std.mem.concat(a, u8, &.{ boundary, result[boundary.len..] });
    }
    if (!std.mem.eql(u8, result, boundary)) _ = try wire.relative(boundary, result);
    return result;
}

a: Allocator,
remote: Remote,
controller: Channel.Controller = .{},
client: ?*Sftp = null,
agent: ?*@import("../../remote/agent.zig") = null,

pub fn provider(self: *Directory, label: []const u8) FilePicker.Provider {
    return .{
        .root = self.remote.root,
        .label = label,
        .context = self,
        .read = read,
        .resolve = resolve,
        .stop = stop,
        .reset = reset,
        .describe = if (self.remote.connection.profile.wsl) describeWsl else describe,
        .timeout_ms = 45000,
    };
}

fn describeWsl(err: anyerror) ?[]const u8 {
    return switch (err) {
        error.RemoteDisconnected, error.RemoteOffline, error.DirectoryTimeout => "WSL 无法读取目录，请检查发行版和挂载路径",
        else => describe(err),
    };
}

fn describe(err: anyerror) ?[]const u8 {
    return switch (err) {
        error.OutsideRemoteRoot, error.InvalidRemotePath => "远程路径无效，请选择项目内的路径",
        error.RemoteDisconnected, error.RemoteOffline, error.DirectoryTimeout => "SSH 无法读取目录，请检查连接后刷新",
        else => null,
    };
}

pub fn deinit(self: *Directory) void {
    if (self.agent) |agent| agent.destroy();
    self.agent = null;
    if (self.client) |s| s.destroy();
    self.client = null;
}

fn stop(ctx: *anyopaque, io: std.Io) void {
    const self: *Directory = @ptrCast(@alignCast(ctx));
    self.controller.stop(io);
}

fn reset(ctx: *anyopaque) void {
    const self: *Directory = @ptrCast(@alignCast(ctx));
    self.deinit();
    self.controller = .{};
}

fn read(ctx: *anyopaque, io: std.Io, tmp: Allocator, folder: []const u8, stopped: *const std.atomic.Value(bool), entries: *std.ArrayList(Entry)) !bool {
    const self: *Directory = @ptrCast(@alignCast(ctx));
    const r = self.remote;
    var truncated = false;
    const rel = if (std.mem.eql(u8, r.root, folder)) "" else try wire.relative(r.root, folder);
    if (r.connection.profile.wsl) {
        var connection = r.connection;
        connection.profile.workspace = r.root;
        if (self.agent == null) self.agent = try @import("../../remote/agent.zig").create(self.a, io, &self.controller, connection);
        const list = self.agent.?.browse(tmp, rel) catch |err| {
            self.deinit();
            return err;
        };
        for (list.items) |entry| try entries.append(tmp, .{ .name = entry.path, .folder = entry.folder });
        truncated = list.truncated;
    } else if (r.index) |ws| {
        // An Agent connection already has a snapshot. Never substitute
        // a local drive or require a separate SFTP service for it.
        var found = rel.len == 0;
        for (ws.entries()) |entry| {
            if (stopped.load(.acquire)) return error.Canceled;
            if (entry.folder and ws.folders.equal(entry.path, folder)) found = true;
            const dir = parent(entry.path, r.root) orelse continue;
            if (!ws.folders.equal(dir, folder)) continue;
            try entries.append(tmp, .{ .name = try tmp.dupe(u8, entry.name()), .folder = entry.folder });
        }
        if (!found) return error.FileNotFound;
        truncated = ws.files.truncated;
    } else {
        var connection = r.connection;
        connection.profile.workspace = r.root;
        if (self.client == null) self.client = try Sftp.create(self.a, io, &self.controller, connection);
        const list = self.client.?.browse(tmp, rel) catch |err| {
            self.client.?.destroy();
            self.client = null;
            return err;
        };
        for (list.items) |entry| {
            const first = if (rel.len == 0) 0 else rel.len + 1;
            try entries.append(tmp, .{ .name = entry.path[first..], .folder = entry.folder });
        }
        truncated = list.truncated;
    }
    return truncated;
}

test "remote navigation is rooted and never uses Windows paths for a Linux host" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try t.expectEqualStrings("/home/user", parent("/home/user/src", "/home/user").?);
    try t.expect(parent("/home/user", "/home/user") == null);
    try t.expectEqualStrings("/", parent("/home", "/").?);
    try t.expectEqualStrings("D:/", parent("D:/work", "D:/").?);
    try t.expectEqualStrings("/home/user/源 文件.zig", try resolve(a, "/home/user", "源 文件.zig", "/home/user"));
    try t.expectEqualStrings("D:/work/src", try resolve(a, "D:/work", "d:\\WORK\\src\\", "D:/work"));
    try t.expectError(error.OutsideRemoteRoot, resolve(a, "D:/work", "D:/Workshop/src", "D:/work"));
    try t.expectEqualStrings("D:/其他项目", try hostPath(a, "D:\\其他项目\\"));
    try t.expectEqualStrings("/home/src", try hostPath(a, "/home/src/"));
    try t.expectError(error.InvalidRemotePath, hostPath(a, "/home/../etc"));
    try t.expectError(error.InvalidRemotePath, hostPath(a, "relative"));
    try t.expectError(error.InvalidRemotePath, hostPath(a, "D:wrong"));
    try t.expectError(error.OutsideRemoteRoot, resolve(a, "/home/user", "/home/user2", "/home/user"));
    try t.expectError(error.InvalidRemotePath, resolve(a, "/home/user", "../file", "/home/user"));
    try t.expectError(error.InvalidRemotePath, resolve(a, "/home/user", "C:/local", "/home/user"));
}
