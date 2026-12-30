//! Apply worker results on the UI thread. A late language reply must not
//! mutate another file, and a write acknowledges only the submitted version.
const translate = @import("../../strings.zig").tr;
const std = @import("std");
const Remote = @import("../../workspace/remote.zig");
const App = @import("../app.zig");
const Layer = @import("../layers.zig").Layer;
const Doc = @import("../../editor/document.zig");
const JumpPoint = @import("../editor/jump_history.zig").Point;
const paths = @import("../../remote/path.zig");
const actions = @import("actions.zig");
const lsp = @import("../../remote/lsp.zig");
const ui = @import("../interface.zig");

pub fn locate(layer: *Layer, location: Remote.Location, from: ?JumpPoint) !void {
    const doc = layer.ws.doc();
    switch (location) {
        .start => return,
        .replay => |replay| return layer.restoreJump(replay.forward),
        .definition => |pos| doc.jump(try lsp.byteOffset(doc.text(), pos)),
        .match => |m| {
            const row = @min(doc.lineCount() - 1, m.row);
            const bom: usize = if (!m.from_buffer and doc.has_bom and row == 0) 3 else 0;
            var at = @min(doc.endOf(row), doc.startOf(row) +| (m.col -| bom));
            // Search offsets refer to disk. A newer draft can have a
            // multi-byte character spanning the requested byte position.
            while (at > 0 and at < doc.text().len and doc.text()[at] & 0xc0 == 0x80) at -= 1;
            doc.jump(at);
        },
    }
    try layer.rememberJump(from);
}

pub fn poll(app: *App, layer: *Layer, now: u64) !void {
    const remote = layer.ws.remote() orelse return;
    for (remote.tunnels[0..remote.rules.len]) |*t| if (t.poll(remote.io)) {
        if (layer == app.layer and t.state == .failed) app.tell(true, "SSH 端口转发已退出，请检查端口及授权", .{});
        app.desk.invalidate();
    };
    const previous = remote.state;
    defer if (remote.state != previous) {
        if (remote.state != .online) layer.hub.samples = .{};
        app.desk.invalidate();
    };
    const task = remote.poll(now) catch |err| {
        if (remote.discarded_write) return error.RemoteWriteInterrupted;
        return err;
    } orelse return;
    var retained = false;
    defer if (!retained) remote.release(task);
    const visible = layer == app.layer;
    defer if (visible) app.desk.invalidate();
    const ws = &layer.ws;
    const root = ws.folders.paths[0];
    const hub = &layer.hub;
    if (task.request == .open and !remote.discarded_write) {
        const q = task.request.open;
        const history = &layer.views.active().jumps;
        const current = q.matches(ws.doc(), history.pending);
        if (q.location == .replay and history.pending == q.location.replay.ticket) history.pending = null;
        if (!current or (q.origin != null and visible and (app.overlay.mode != .none or layer.terminal.hasFocus()))) return;
        for (remote.queue[0..remote.len]) |queued| if (queued.request == .open) return;
    }
    const result = task.result catch |err| {
        if (remote.discarded_write or (task.request.mutating() and remote.state != .online)) return error.RemoteWriteInterrupted;
        if (task.request == .open and task.request.open.location == .replay and @import("../editor/jump_history.zig").unavailable(err)) {
            const forward = task.request.open.location.replay.forward;
            layer.views.active().jumps.advance(forward);
            if (visible) try app.replayJump(forward);
            return;
        }
        if (task.request == .open and err == error.NotUtf8Text) return error.UnsupportedFileFormat;
        if (task.request == .language and err == error.RemoteDisconnected) return error.LanguageServerUnavailable;
        if (remote.connection.profile.wsl and (err == error.RemoteDisconnected or err == error.RemoteTimeout)) return error.WslDisconnected;
        if (task.request == .stats) remote.next_sample = now + 10000;
        if (task.request == .index) remote.next_scan = now + 30000;
        return err;
    };
    if (result == .stats or task.stats != null) {
        if (remote.last_stats) |sample| hub.samples.push(.{
            .time_ms = now,
            .cpu_percent = remote.cpu,
            .working_set = @intCast(sample.total_memory -| sample.available_memory),
        });
    }
    switch (result) {
        .tree => |tree| {
            // Refresh only the affected browser state. Save the directory
            // before releasing the old index, never retain a borrowed path.
            const old = if (layer.browser.dir != null) try app.allocator.dupe(u8, @import("../files/browser.zig").directory(&layer.browser, ws)) else null;
            defer if (old) |value| app.allocator.free(value);
            const selection = if (layer.browser.selected) |i| if (i < ws.entries().len) try app.allocator.dupe(u8, ws.entries()[i].path) else null else null;
            defer if (selection) |path| app.allocator.free(path);
            try ws.files.mount(app.allocator, root, ws.folders.context.sensitive, tree);
            ws.tree_version +%= 1;
            layer.resetBrowsers();
            if (old) |path| if (ws.findEntry(path)) |id| {
                if (ws.entries()[id].folder) layer.browser.enter(id);
            };
            if (selection) |path| layer.browser.selected = ws.findEntry(path);
            if (visible) {
                if (app.overlay.mode == .search or app.overlay.mode == .quick) app.overlay.filter(ws);
                const partial = if (tree.truncated) translate(.partial) else "";
                if (task.request.index == .connect) app.tell(false, "{s} 已连接   {s}   ·   {d} 项{s}", .{ remote.connection.profile.transport(), remote.connection.profile.name, tree.items.len, partial });
                if (task.request.index == .refresh) app.tell(false, "远程目录已刷新   {d} 项{s}", .{ tree.items.len, partial });
            }
        },
        .text => |bytes| {
            const q = task.request.open;
            const file = try paths.join(app.allocator, root, q.path);
            defer app.allocator.free(file);
            const previous_tab = ws.active;
            const from = JumpPoint.capture(ws.doc());
            if (ws.findTab(file)) |i| {
                ws.activate(i);
            } else {
                var tab = try Doc.fromFileBytes(ws.documentAllocator(), file, bytes);
                if (tab.binary) |*model| model.read_only = true;
                try ws.adopt(tab);
            }
            layer.showDocument(previous_tab);
            if (visible) {
                app.changedTab();
                app.selectItem(.doc(ws.active));
            }
            try locate(layer, q.location, from);
        },
        .saved => {
            var refresh = true;
            switch (task.request) {
                .save => |q| {
                    const id = ws.findUid(q.uid) orelse return error.RemoteFileClosed;
                    const doc = &ws.tabs.items[id];
                    const file = try paths.join(doc.allocator, root, q.path);
                    const bytes = doc.allocator.dupe(u8, q.data) catch |err| {
                        doc.allocator.free(file);
                        return err;
                    };
                    refresh = doc.untitled or !ws.folders.equal(file, doc.path);
                    const automatic = doc.autosave.remote_pending;
                    doc.commitSave(file, bytes, q.revision);
                    if (ws.findEntry(file)) |i| ws.mutableEntries()[i].remote_size = bytes.len;
                    ws.files.source_version +%= 1;
                    layer.preview_theme = null;
                    if (visible) app.last_title = null;
                    if (visible and !automatic) {
                        if (doc.dirty()) app.tell(false, "已保存之前的版本，仍有新修改", .{}) else app.tell(false, "已保存远程文件", .{});
                        app.cue(.confirm);
                    }
                },
                .delete, .rename, .mkdir => {
                    if (task.request == .delete) {
                        const file = try paths.join(app.allocator, root, task.request.delete);
                        defer app.allocator.free(file);
                        @import("../../editor/bookmarks.zig").forget(ws, file);
                    }
                    if (visible) app.tell(false, "远程文件操作完成", .{});
                },
                else => unreachable,
            }
            if (refresh) try remote.submit(.{ .index = .refresh });
        },
        .search => {
            if (hub.results) |old| old.destroy(app.allocator);
            hub.results = task;
            retained = true;
            hub.show(.matches);
            if (visible and app.overlay.mode == .none) app.selectItem(.remote);
        },
        .language => |answer| {
            const q = task.request.language;
            const doc = ws.doc();
            if (!visible or app.overlay.mode != .none or doc.uid != q.uid or doc.revision != q.doc.revision or doc.caret.pos != q.doc.offset) return;
            switch (answer) {
                .definition => |jump| try actions.openRelative(app, jump.relative, .{ .definition = jump.position }),
                .completion => |items| {
                    if (items.len == 0) return app.tell(false, "ZLS 没有匹配的补全项", .{});
                    if (hub.completion) |old| old.destroy(app.allocator);
                    hub.completion = task;
                    retained = true;
                    app.overlay.choices = items;
                    app.openOverlay(.completion, layer.view.popupOrigin(doc));
                    const dock = &layer.frame.dock;
                    const id = dock.find(.doc(ws.active)).?;
                    app.overlay.owner = if (dock.nodes[id].floating != null) id else null;
                },
            }
        },
        .semantic => |result_tokens| {
            const q = task.request.semantic;
            const doc = &ws.tabs.items[ws.findUid(q.uid) orelse return];
            if (doc.applySemantic(&task.arena, if (result_tokens) |tokens| tokens.spans else null, q.revision)) layer.preview_theme = null;
        },
        .stats, .unchanged => {},
    }
}
