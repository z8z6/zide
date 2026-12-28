//! Native workspace commands. The editor model only sees absolute paths.
const std = @import("std");
const i18n = @import("zide_ui").i18n;
const messages = @import("../../strings.zig").catalog;
const App = @import("../app.zig");
const Layer = @import("../layers.zig").Layer;
const Dialogs = @import("../dialogs.zig");
const Confirm = @import("../confirmation.zig");
const Folders = @import("../../editor/folders.zig");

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
    const suggestion = if (folders.file) |file| path.basename(file) else i18n.text("工作区.zide-workspace");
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
    const name = try i18n.format(app.allocator, messages.message("工作区 {s} 的文件夹列表"), .{layer.name()});
    defer app.allocator.free(name);
    return switch (try Confirm.close(app, name)) {
        .accept => try saveAs(app, layer),
        .discard => true,
        .cancel => false,
    };
}
