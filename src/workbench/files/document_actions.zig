//! File dialogs, save conflict handling and close confirmation. A close may
//! target a background layer, so always use the supplied layer and tab.
const std = @import("std");
const i18n = @import("zide_ui").i18n;
const messages = @import("../../strings.zig").catalog;
const App = @import("../app.zig");
const Layer = @import("../layers.zig").Layer;
const Dialogs = @import("../dialogs.zig");
const Confirm = @import("../confirmation.zig");
const WorkspaceActions = @import("workspace_actions.zig");
const Folders = @import("../../editor/folders.zig");
const Doc = @import("../../editor/document.zig");
const ui = @import("../interface.zig");

fn editorFocused(app: *App, layer: *Layer, i: usize) bool {
    if (layer != app.layer or i != layer.ws.active or app.deck.open or app.overlay.mode != .none or
        layer.browser.focused or layer.inspector.filtering or layer.terminal.hasFocus()) return false;
    const dock = &layer.frame.dock;
    const item = ui.Dock.Item.doc(i);
    const id = dock.find(item) orelse return false;
    if (dock.selected != id or !dock.isActive(item)) return false;
    if (dock.nodes[id].floating != null) {
        const surface = app.desk.group(id) orelse return false;
        return surface.focused;
    }
    return app.desk.main.focused;
}

fn failed(app: *App, doc: *Doc, err: anyerror) void {
    doc.autosave.blocked = true;
    if (err == error.FileChanged) {
        app.tell(true, "磁盘文件已更改，已暂停自动保存 {s}。请手动保存以确认。", .{doc.name()});
    } else app.tell(true, "自动保存已暂停   {s} · {s}", .{ doc.name(), @errorName(err) });
}

fn finishLocal(app: *App, layer: *Layer, doc: *Doc, wait: bool) void {
    if (!(doc.autosave.finish(doc, wait) catch |err| return failed(app, doc, err))) return;
    layer.builds.saved(doc.name());
    layer.output.build.diagnostics.invalidate(&layer.ws, doc.path);
    layer.problems.model.saved(&layer.ws, doc) catch |err| app.backgroundError(layer, err);
    app.last_title = null;
    layer.preview_theme = null;
    app.desk.invalidate();
    if (!doc.dirty()) layer.ws.files.indexDocument(app.allocator, doc) catch |err| {
        app.backgroundError(layer, err);
    };
}

/// Only one local writer is active across all layers. Two views of the
/// same file therefore cannot both pass the original-content check before
/// either has replaced it. Manual saves drain that writer first.
fn finishWrites(app: *App, wait: bool) bool {
    for (app.layers.items()) |layer| {
        for (layer.ws.tabs.items) |*doc| {
            if (doc.autosave.job == null) continue;
            finishLocal(app, layer, doc, wait);
            if (doc.autosave.job != null) return true;
        }
    }
    return false;
}

pub fn autoSave(app: *App, now: u64) void {
    var busy = finishWrites(app, false);
    const options = app.editor_options;
    for (app.layers.items()) |layer| {
        const remote = layer.ws.remote();
        for (layer.ws.tabs.items, 0..) |*doc, i| {
            const state = &doc.autosave;
            if (remote) |r| {
                if (r.saving(doc.uid)) continue;
                // Successful replies clear remote_pending in commitSave.
                // A lost or rejected write must not be replayed on reconnect.
                if (state.remote_pending) {
                    state.remote_pending = false;
                    state.blocked = true;
                }
            }
            if (!doc.isText() or options.auto_save == .off or doc.untitled or !doc.dirty() or (remote != null and !options.remote_save)) {
                state.observed = null;
                continue;
            }
            const focused = options.auto_save == .focus_lost and editorFocused(app, layer, i);
            if (!state.due(options, doc.revision, now, focused)) continue;
            if (remote) |r| {
                if (r.state != .online or r.writing()) continue;
                _ = layer.ws.backend.save(layer.ws.io, doc, doc.path, false) catch |err| {
                    if (err != error.RemoteBusy) failed(app, doc, err);
                    continue;
                };
                state.remote_pending = true;
            } else if (!busy) {
                state.start(doc, layer.ws.io) catch |err| {
                    failed(app, doc, err);
                    continue;
                };
                busy = true;
            }
        }
    }
}

pub fn choose(app: *App) !void {
    const layer = app.layer;
    const dir = @import("browser.zig").directory(&layer.browser, &layer.ws);
    const path = (try Dialogs.choose(app, &layer.ws, dir, null)) orelse return;
    defer app.allocator.free(path);
    if (layer.ws.remote() == null and Folders.isManifest(path)) return app.openLayer(path);
    try app.openFile(path);
}

pub fn confirmAll(app: *App) !bool {
    for (app.layers.items()) |layer| if (!try confirmLayer(app, layer)) return false;
    return true;
}

pub fn confirmLayer(app: *App, layer: *Layer) !bool {
    if (layer.ws.remote()) |r| if (r.writing()) return error.RemoteSavePending;
    for (0..layer.ws.tabs.items.len) |i| if (!try confirmClose(app, layer, i)) return false;
    return WorkspaceActions.confirm(app, layer);
}

pub fn confirmClose(app: *App, layer: *Layer, i: usize) !bool {
    const doc = &layer.ws.tabs.items[i];
    if (layer.ws.remote()) |r| if (r.saving(doc.uid)) return error.RemoteSavePending;
    if (doc.autosave.job != null) finishLocal(app, layer, doc, true);
    if (!doc.dirty()) return true;
    const name = try i18n.format(app.allocator, messages.message("{s} · {s}  /  第 {d} 层"), .{ layer.name(), doc.name(), app.layers.index(layer) + 1 });
    defer app.allocator.free(name);
    return switch (try Confirm.close(app, name)) {
        .cancel => false,
        .discard => true,
        .accept => try save(app, layer, i, false),
    };
}

pub fn save(app: *App, layer: *Layer, i: usize, save_as: bool) !bool {
    return saveDocument(app, layer, i, save_as, true);
}

/// Use normal conflict handling without an extra success toast before a task.
pub fn saveForTask(app: *App, layer: *Layer) !bool {
    const doc = layer.ws.doc();
    if (doc.untitled or !doc.isText() or !doc.dirty()) return true;
    return saveDocument(app, layer, layer.ws.active, false, false);
}
fn saveDocument(app: *App, layer: *Layer, i: usize, save_as: bool, announce: bool) !bool {
    const doc = &layer.ws.tabs.items[i];
    if (doc.start_page) return false;
    if (doc.image != null) return error.ReadOnlyImage;
    if (doc.binary != null and layer.ws.remote() != null) return error.ReadOnlyRemoteFile;
    const need_path = doc.untitled or save_as;
    if (layer.ws.remote() != null and need_path and layer != app.layer) return error.RemoteLayerInactive;
    const dir = if (doc.untitled) @import("browser.zig").directory(&layer.browser, &layer.ws) else if (layer.ws.remote() != null)
        @import("../picker/directory.zig").parent(doc.path, layer.ws.folders.paths[0]) orelse layer.ws.folders.paths[0]
    else
        std.fs.path.dirname(doc.path) orelse layer.ws.rootFor(doc.path);
    const target = if (need_path) (try Dialogs.choose(app, &layer.ws, dir, doc.name())) orelse return false else null;
    defer if (target) |p| app.allocator.free(p);
    const path = target orelse doc.path;
    if (layer.ws.remote() == null) _ = finishWrites(app, true);
    for (layer.ws.tabs.items, 0..) |other, j| {
        if (j != i and !other.untitled and layer.ws.folders.equal(other.path, path)) return error.AlreadyOpen;
    }
    const saved = layer.ws.backend.save(layer.ws.io, doc, path, false) catch |err| blk: {
        if (err != error.FileChanged or layer.ws.remote() != null) return err;
        if (!try Confirm.confirm(app, .{
            .title = "覆盖磁盘上的更改？",
            .detail = path,
            .hint = "文件已在外部修改或移除。覆盖后将使用编辑器中的版本。",
            .accept = "仍要覆盖",
            .danger = true,
        })) return false;
        break :blk try layer.ws.backend.save(layer.ws.io, doc, path, true);
    };
    if (!saved) {
        app.tell(false, "正在保存远程文件…", .{});
        return false;
    }
    if (layer.ws.remote() == null) {
        layer.builds.saved(doc.name());
        layer.output.build.diagnostics.invalidate(&layer.ws, doc.path);
        try layer.problems.model.saved(&layer.ws, doc);
    }
    if (announce) {
        app.tell(false, "已保存   {s}", .{doc.name()});
        app.cue(.confirm);
    }
    app.last_title = null;
    if (need_path) try layer.refreshFiles();
    if (doc.isText()) try layer.ws.files.indexDocument(app.allocator, doc);
    return true;
}
