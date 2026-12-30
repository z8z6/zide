//! Remote workbench commands. Paths entered here stay in the remote
//! namespace. Explicit settings edits are the sole local-file exception.
const std = @import("std");
const App = @import("../app.zig");
const Layer = @import("../layers.zig").Layer;
const Remote = @import("../../workspace/remote.zig");
const Overlay = @import("../overlay.zig");
const terminal = @import("../terminal_actions.zig");
const profiles = @import("../../remote/profile.zig");
const Registry = @import("../../remote/registry.zig");
const paths = @import("../../remote/path.zig");
const Hub = @import("hub.zig");
const ui = @import("../interface.zig");
const Confirm = @import("../confirmation.zig");

pub fn reload(app: *App) !void {
    const storage = app.layers.storage;
    try app.remotes.reload(app.process, storage.dir(.config), storage.legacyFor(storage.location.root));
    resetSelection(app);
}
pub fn resetSelection(app: *App) void {
    for (app.layers.items()) |layer| {
        layer.hub.first = 0;
        layer.hub.selected = null;
    }
    app.desk.invalidate();
}
pub fn checkConfigClosed(app: *App) !void {
    if (!app.remotes.loaded) return;
    const file = std.Io.Dir.cwd().realPathFileAlloc(app.process.io, app.remotes.file, app.allocator) catch |err| switch (err) {
        error.FileNotFound => null,
        else => return err,
    };
    if (file) |absolute| {
        defer app.allocator.free(absolute);
        for (app.layers.items()) |layer| {
            if (layer.ws.remote() == null and layer.ws.findTab(absolute) != null) return error.ConfigOpen;
        }
    }
}
fn store(app: *App, change: Registry.Change) !void {
    if (!app.remotes.loaded) return error.InvalidRemoteConfig;
    try checkConfigClosed(app);
    try app.remotes.store(app.process, change);
    app.layer.cache.usage.refresh();
    try reload(app);
}

fn config(app: *App) !void {
    const dir = app.layers.storage.dir(.config) orelse return error.MissingStateDirectory;
    var arena = std.heap.ArenaAllocator.init(app.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const file = try std.fs.path.join(a, &.{ dir, Registry.filename });
    const cwd = std.Io.Dir.cwd();
    cwd.access(app.process.io, file, .{}) catch |err| {
        if (err != error.FileNotFound) return err;
        try reload(app);
        try store(app, .create);
    };
    const local = try cwd.realPathFileAlloc(app.process.io, file, a);
    if (app.layer.ws.remote() != null) return app.openLayer(local);
    try app.openFile(local);
    app.tell(false, "修改后保存，使用「重新载入 SSH 配置」生效", .{});
}

fn prompt(app: *App, kind: Overlay.Prompt, initial: []const u8) void {
    app.openOverlay(.remote_input, ui.none);
    const o = &app.overlay;
    o.prompt = kind;
    if (kind == .rename) {
        o.rename_len = initial.len;
        @memcpy(o.rename_from[0..initial.len], initial);
    }
    if (initial.len != 0) {
        o.append(&app.layer.ws, initial);
        o.select_all = true;
    }
}

fn connect(app: *App, p: profiles.Profile) !void {
    const c = try app.remotes.resolve(p);
    if (p.workspace == null) return terminal.connect(app, c);
    try app.openSource(.{ .remote = c });
}

pub fn pickRoot(app: *App, connection: @import("../../remote/ssh.zig").Connection) !void {
    const root = try @import("../dialogs.zig").remoteRoot(app, connection) orelse return;
    defer app.allocator.free(root);
    var profile = connection.profile;
    profile.workspace = root;
    profile.platform = if (paths.isDrive(root)) .windows else .linux;
    try connect(app, profile);
}

fn show(app: *App, page: Hub.Page) void {
    app.layer.hub.show(page);
    app.selectItem(.remote);
    app.desk.invalidate();
}

fn selectedFile(layer: *Layer) ![]const u8 {
    const ws = &layer.ws;
    const selected = layer.browser.selected orelse return error.SelectRemoteFile;
    if (selected >= ws.entries().len) return error.SelectRemoteFile;
    const entry = ws.entries()[selected];
    if (entry.folder) return error.SelectRemoteFile;
    if (ws.findTab(entry.path) != null) return error.RemoteFileOpen;
    return ws.relative(entry.path);
}

pub fn deleteFile(app: *App, path: []const u8) !void {
    const ws = &app.layer.ws;
    const remote = ws.remote() orelse return error.RemoteDisconnected;
    const index = ws.findEntry(path) orelse return error.SelectRemoteFile;
    if (ws.entries()[index].folder) return error.SelectRemoteFile;
    if (ws.findTab(path) != null) return error.RemoteFileOpen;
    const file = ws.relative(path);
    const detail = try std.fmt.allocPrint(app.allocator, "{s}   /   {s}", .{ remote.connection.profile.name, file });
    defer app.allocator.free(detail);
    if (try Confirm.confirm(app, .{
        .title = "永久删除远程文件？",
        .detail = detail,
        .hint = "删除后无法撤销。",
        .accept = "永久删除",
        .danger = true,
    })) try remote.submit(.{ .delete = file });
}

pub fn submitPrompt(app: *App) !void {
    const o = &app.overlay;
    const layer = app.layer;
    const ws = &layer.ws;
    const input = o.value();
    const kind = o.prompt;
    if (input.len == 0) return;
    switch (kind) {
        .proxy => {
            try store(app, .{ .proxy = try profiles.parseProxy(input) });
            show(app, .proxies);
            app.tell(false, "已添加代理，单击列表项设为默认", .{});
        },
        .forward => {
            const r = ws.remote() orelse return error.RemoteRequired;
            if (r.connection.profile.wsl) return error.UnsupportedWslOperation;
            try r.addForward(try profiles.Forward.parse(input));
            show(app, .ports);
            layer.hub.first = r.rules.len - 1;
            app.tell(false, "转发规则已添加到本层，单击启动", .{});
        },
        .quick, .add => {
            const p = try profiles.quick(input);
            if (kind == .add) {
                try store(app, .{ .connection = p });
                show(app, .servers);
                app.tell(false, "已保存远程连接", .{});
            } else try connect(app, p);
        },
        else => {
            const remote = ws.remote() orelse return error.RemoteRequired;
            if (kind != .search) try paths.validateRelative(input, remote.connection.profile.platform == .windows);
            switch (kind) {
                .search => try remote.submit(.{ .search = input }),
                .mkdir => try remote.submit(.{ .mkdir = input }),
                .rename => {
                    const from = o.rename_from[0..o.rename_len];
                    if (!std.mem.eql(u8, from, try selectedFile(layer))) return error.SelectRemoteFile;
                    try remote.submit(.{ .rename = .{ .from = from, .to = input } });
                },
                else => unreachable,
            }
        },
    }
    o.close();
    app.desk.invalidate();
}

pub fn openRelative(app: *App, rel: []const u8, location: Remote.Location) !void {
    const ws = &app.layer.ws;
    if (ws.remote() == null) return error.RemoteRequired;
    const file = try paths.join(app.allocator, ws.folders.paths[0], rel);
    defer app.allocator.free(file);
    try app.openFileAt(file, location);
}

pub fn action(app: *App, op: ui.Action) !void {
    const layer = app.layer;
    const hub = &layer.hub;
    switch (op) {
        .remote_select => |i| {
            hub.selected = i;
            if (app.click_count == 2) try action(app, .{ .remote_open = i });
        },
        .remote_open => |i| {
            const p = try app.remotes.profile(i);
            if (p.workspace == null) try pickRoot(app, try app.remotes.resolve(p)) else try connect(app, p);
        },
        .remote_shell => |i| try terminal.connect(app, try app.remotes.resolve(try app.remotes.profile(i))),
        .remote_proxy => |i| {
            try store(app, .{ .default_proxy = try Hub.proxyId(&app.remotes, i) });
            app.tell(false, "默认代理已更新，对新连接生效", .{});
        },
        .remote_tunnel => |i| {
            const r = layer.ws.remote() orelse return error.RemoteRequired;
            const rules = r.rules;
            if (i >= rules.len) return;
            const t = &r.tunnels[i];
            if (t.child != null) t.stop(r.io) else {
                if (r.state != .online) return error.RemoteOffline;
                try t.start(r.a, r.io, r.connection, rules[i]);
            }
        },
        .remote_hit => |i| {
            const task = hub.results orelse return;
            const hits = (try task.result).search.items;
            if (i >= hits.len) return;
            const hit = hits[i];
            try openRelative(app, hit.path, .{ .match = .{ .row = hit.row, .col = hit.offset } });
        },
        .complete => |i| {
            const task = hub.completion orelse return;
            const q = task.request.language;
            const doc = layer.ws.doc();
            if (doc.uid != q.uid or doc.revision != q.doc.revision or doc.caret.pos != q.doc.offset) return error.StaleLanguageResult;
            const items = (try task.result).language.completion;
            if (i >= items.len) return;
            const edit = items[i];
            try doc.replace(.{ .start = edit.from, .end = edit.to }, edit.insert, null);
            doc.reveal = true;
        },
        else => unreachable,
    }
}

pub fn execute(app: *App, cmd: ui.Command) !void {
    const layer = app.layer;
    const ws = &layer.ws;
    switch (cmd) {
        .remote_hub, .remote_servers => return show(app, .servers),
        .remote_quick => return prompt(app, .quick, ""),
        .remote_add => return prompt(app, .add, ""),
        .remote_proxy_add => return prompt(app, .proxy, ""),
        .remote_proxies => return show(app, .proxies),
        .remote_config => return config(app),
        .remote_reload => {
            try reload(app);
            app.tell(false, "已载入 {d} 个连接和 {d} 个代理", .{ app.remotes.count(), app.remotes.settings.proxies.len });
            return;
        },
        else => {},
    }
    const remote = ws.remote() orelse return error.RemoteRequired;
    const doc = ws.doc();
    if (remote.connection.profile.wsl and (cmd == .remote_ports or cmd == .remote_forward)) return error.UnsupportedWslOperation;
    switch (cmd) {
        .remote_ports => show(app, .ports),
        .remote_forward => prompt(app, .forward, ""),
        .remote_metrics => {
            if (remote.last_stats == null) return error.AgentRequired;
            layer.hub.use_metrics = !layer.hub.use_metrics;
            if (layer.hub.use_metrics)
                app.tell(false, "标题栏显示远程主机内存与 CPU", .{})
            else
                app.tell(false, "标题栏显示本机进程内存与 CPU", .{});
            app.desk.invalidate();
        },
        .remote_matches => show(app, .matches),
        .remote_search => prompt(app, .search, if (doc.selection().len < 512) doc.selection() else ""),
        .remote_files => try @import("../files/document_actions.zig").choose(app),
        .remote_folder => prompt(app, .mkdir, ""),
        .remote_rename => prompt(app, .rename, try selectedFile(layer)),
        .remote_delete => {
            const index = layer.browser.selected orelse return error.SelectRemoteFile;
            if (index >= ws.entries().len) return error.SelectRemoteFile;
            const file = try app.allocator.dupe(u8, ws.entries()[index].path);
            defer app.allocator.free(file);
            try deleteFile(app, file);
        },
        .remote_disconnect => {
            try remote.disconnect();
            layer.hub.samples = .{};
            layer.output.build.stopRemote();
            app.tell(false, "文件连接和转发已断开，草稿与交互终端保留", .{});
        },
        .remote_reconnect => try remote.reconnect(),
        .remote_abort => layer.output.build.stopRemote(),
        .remote_completion, .remote_definition => {
            if (doc.untitled or !std.mem.endsWith(u8, doc.path, ".zig")) return error.RemoteZigRequired;
            try remote.submit(.{ .language = .{ .uid = doc.uid, .definition = cmd == .remote_definition, .doc = .{ .path = ws.relative(doc.path), .text = doc.text(), .offset = doc.caret.pos, .revision = doc.revision, .matching = ws.matching } } });
        },
        else => unreachable,
    }
}
