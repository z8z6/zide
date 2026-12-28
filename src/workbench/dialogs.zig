//! Workbench path selection. Local paths use std.Io, remote paths remain
//! in their host namespace throughout browsing, selection and document I/O.
const std = @import("std");
const App = @import("app.zig");
const Workspace = @import("../editor/workspace.zig");
const ssh = @import("../remote/ssh.zig");
const Directory = @import("picker/directory.zig");
const Picker = @import("picker/model.zig");
const Confirm = @import("confirmation.zig");
const Allocator = std.mem.Allocator;

fn one(app: *App, options: Picker.Options) !?[]u8 {
    var arena = std.heap.ArenaAllocator.init(app.allocator);
    defer arena.deinit();
    const selected = (try Picker.pick(app, arena.allocator(), options)) orelse return null;
    const file = selected[0];
    if (options.mode.saving() and options.remote == null) {
        // File selection is complete. Ask for explicit permission before
        // handing an existing target to the atomic save implementation.
        if (std.Io.Dir.cwd().statFile(app.process.io, file, .{})) |info| {
            if (info.kind != .file) return error.InvalidPath;
            if (!try Confirm.confirm(app, .{
                .title = "替换已有文件？",
                .detail = file,
                .hint = "目标文件已存在，替换后将使用当前内容。",
                .accept = "替换",
                .danger = true,
            })) return null;
        } else |err| if (err != error.FileNotFound) return err;
    }
    return try app.allocator.dupe(u8, file);
}

pub fn choose(app: *App, ws: *const Workspace, root: []const u8, suggested: ?[]const u8) !?[]u8 {
    return one(app, .{
        .mode = if (suggested == null) .open_file else .save_file,
        .initial = root,
        .name = suggested orelse "",
        .remote = if (ws.remote() != null) Directory.Remote.workspace(ws) else null,
    });
}
pub fn debugTarget(app: *App, initial: []const u8) !?[]u8 {
    return one(app, .{ .mode = .debug_target, .initial = initial });
}
pub fn launchPath(app: *App, initial: []const u8, program: bool) !?[]u8 {
    return one(app, .{ .mode = if (program) .launch_program else .work_dir, .initial = initial });
}
pub fn workspaceFile(app: *App, root: []const u8, suggested: ?[]const u8) !?[]u8 {
    return one(app, .{
        .mode = if (suggested == null) .open_workspace else .save_workspace,
        .initial = root,
        .name = suggested orelse "",
    });
}
pub fn folders(app: *App, arena: Allocator, append: bool) !?[]const []const u8 {
    const ws = &app.layer.ws;
    if (ws.remote() != null) return error.RemoteLayerOnly;
    return Picker.pick(app, arena, .{
        .mode = if (append) .add_folders else .open_folders,
        .initial = @import("files/browser.zig").directory(&app.layer.browser, ws),
    });
}
pub fn buildRoot(app: *App, arena: Allocator, initial: []const u8) !?[]const u8 {
    if (app.layer.ws.remote() != null) return error.LocalBuildOnly;
    const paths = try Picker.pick(app, arena, .{ .mode = .build_root, .initial = initial }) orelse return null;
    return paths[0];
}
pub fn dataFolder(app: *App, arena: Allocator) !?[]const u8 {
    const data = app.layers.storage;
    const initial = if (data.problem == null) data.location.root else std.fs.path.dirname(data.default_root) orelse data.default_root;
    const paths = try Picker.pick(app, arena, .{ .mode = .data, .initial = initial }) orelse return null;
    return paths[0];
}
pub fn remoteRoot(app: *App, connection: ssh.Connection) !?[]u8 {
    const profile = connection.profile;
    const initial = profile.workspace orelse if (profile.platform == .windows) @as([]const u8, "C:/") else "/";
    const root = if (profile.platform == .windows) initial[0..3] else "/";
    return one(app, .{ .mode = .remote_root, .initial = initial, .remote = .{ .connection = connection, .root = root } });
}
