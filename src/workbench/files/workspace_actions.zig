//! Native workspace commands. The editor model only sees absolute paths.
const translate = @import("../../strings.zig").tr;
const std = @import("std");
const i18n = @import("zide_ui").i18n;
const messages = @import("../../strings.zig").catalog;
const App = @import("../app.zig");
const Layer = @import("../layers.zig").Layer;
const Dialogs = @import("../dialogs.zig");
const Confirm = @import("../confirmation.zig");
const Folders = @import("../../editor/folders.zig");
const Workspace = @import("../../editor/workspace.zig");

/// Re-resolve the menu's path, never the selected row. An asynchronous
/// rescan can replace every row between right-click and confirmation.
fn checkedFile(app: *App, path: []const u8) !?usize {
    const ws = &app.layer.ws;
    const id = ws.findEntry(path) orelse return error.FileNotFound;
    if (ws.entries()[id].folder) return error.IsDir;
    for (app.layers.items()) |other| {
        if (other.ws.remote() != null) continue;
        if (other.ws.findTab(path)) |i| {
            const doc = &other.ws.tabs.items[i];
            if (other != app.layer or doc.dirty() or doc.autosave.job != null) return error.FileOpenInEditor;
        }
    }
    return ws.findTab(path);
}

pub fn deleteFile(app: *App, target: []const u8) !void {
    const layer = app.layer;
    const ws = &layer.ws;
    const path = try app.allocator.dupe(u8, target);
    defer app.allocator.free(path);
    if (ws.remote() != null) return @import("../remote/actions.zig").deleteFile(app, path);
    _ = try checkedFile(app, path);
    if (!try Confirm.confirm(app, .{
        .title = "永久删除此文件？",
        .detail = path,
        .hint = "删除后无法撤销。",
        .accept = "永久删除",
        .danger = true,
    })) return;
    if (app.layer != layer) return;
    const tab = try checkedFile(app, path);
    const dir = if (layer.browser.dir) |i| try app.allocator.dupe(u8, ws.entries()[i].path) else null;
    defer if (dir) |value| app.allocator.free(value);
    try std.Io.Dir.cwd().deleteFile(ws.io, path);
    if (tab) |i| try app.act(.{ .close = i });
    Workspace.Bookmarks.forget(ws, path);
    layer.output.build.diagnostics.invalidate(ws, path);
    try layer.refreshFiles();
    if (dir) |value| layer.browser.enter(ws.findEntry(value)) else layer.browser.enter(null);
    app.desk.invalidate();
}

pub fn pick(app: *App, append: bool) !void {
    if (app.layer.ws.remote()) |r| {
        if (append) return error.RemoteLayerOnly;
        return @import("../remote/actions.zig").pickRoot(app, r.connection);
    }
    var scratch = std.heap.ArenaAllocator.init(app.allocator);
    defer scratch.deinit();
    const dirs = (try Dialogs.folders(app, scratch.allocator(), append)) orelse return;
    if (append) return add(app, dirs);
    return app.openSource(.{ .folders = dirs });
}

pub fn add(app: *App, paths: []const []const u8) !void {
    const ws = &app.layer.ws;
    const count = ws.folders.paths.len;
    try ws.addFolders(paths);
    try refresh(app);
    app.tell(false, "已添加 {d} 个文件夹，工作区共 {d} 个", .{ ws.folders.paths.len - count, ws.folders.paths.len });
}

fn refresh(app: *App) !void {
    const layer = app.layer;
    layer.resetBrowsers();
    layer.browser.enter(null);
    layer.browser.tree_first = 0;
    app.selectItem(.browser);
    app.last_title = null;
    app.desk.invalidate();
    try app.layers.bindSession(layer);
}

pub fn remove(app: *App, id: ?usize) !void {
    const ws = &app.layer.ws;
    if (!ws.multiple()) return error.LastWorkspaceFolder;
    const index = id orelse return error.SelectWorkspaceFolder;
    if (index >= ws.folders.paths.len) return error.SelectWorkspaceFolder;
    if (!try Confirm.confirm(app, .{
        .title = "从工作区移除文件夹？",
        .detail = ws.folders.paths[index],
        .hint = "磁盘文件和已打开的标签页都会保留。",
        .accept = "移除",
    })) return;
    try ws.removeFolder(index);
    try refresh(app);
    app.tell(false, "已从工作区移除文件夹", .{});
}

pub fn open(app: *App) !void {
    const ws = &app.layer.ws;
    const initial = if (ws.remote()) |r| r.connection.tools.cwd else ws.rootFor(ws.doc().path);
    const file = (try Dialogs.workspaceFile(app, initial, null)) orelse return;
    defer app.allocator.free(file);
    if (!Folders.isManifest(file)) return error.InvalidWorkspaceName;
    try app.openLayer(file);
}

pub fn saveAs(app: *App, layer: *Layer) !bool {
    if (layer.ws.remote() != null) return error.RemoteLayerOnly;
    const folders = &layer.ws.folders;
    const path = std.fs.path;
    const dir = if (folders.file) |file| path.dirname(file).? else folders.paths[0];
    const suggestion = if (folders.file) |file| path.basename(file) else translate(.workspace_zide_workspace);
    const dest = (try Dialogs.workspaceFile(app, dir, suggestion)) orelse return false;
    defer app.allocator.free(dest);
    try save(app, layer, dest);
    return true;
}

pub fn save(app: *App, layer: *Layer, dest: []const u8) !void {
    if (layer.ws.remote() != null) return error.RemoteLayerOnly;
    for (app.layers.items()) |other| for (other.ws.tabs.items) |doc| {
        if (!doc.untitled and std.ascii.eqlIgnoreCase(doc.path, dest)) return error.AlreadyOpen;
    };
    const folders = &layer.ws.folders;
    const rekey = folders.file == null or !std.ascii.eqlIgnoreCase(folders.file.?, dest);
    try folders.save(app.allocator, layer.ws.io, dest);
    if (rekey) try app.layers.bindSession(layer);
    app.desk.invalidate();
    app.tell(false, "工作区已保存   {s}", .{std.fs.path.basename(folders.file.?)});
}

pub fn confirm(app: *App, layer: *Layer) !bool {
    if (!layer.ws.folders.dirty) return true;
    const name = try i18n.format(app.allocator, messages.message(.folders_in_workspace), .{layer.name()});
    defer app.allocator.free(name);
    return switch (try Confirm.close(app, name)) {
        .accept => try saveAs(app, layer),
        .discard => true,
        .cancel => false,
    };
}
