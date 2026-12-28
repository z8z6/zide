//! End-to-end desktop test for the disposable SSH fixture. No global input
//! injection. Only the generated name below is created or removed remotely.
const std = @import("std");
const api = @import("win").api;
const App = @import("../workbench/app.zig");
const ui = @import("../workbench/interface.zig");
const Remote = @import("../workspace/remote.zig");
const events = @import("input.zig");
const key = events.key;
const ctrl = events.ctrl;
const profiles = @import("../remote/profile.zig");
const draft = "const Fruit = struct { apples: u32, bananas: u32 };\nfn demo(f: Fruit) void { _ = f.ap; }\n";
const value = "const Value = u32;\npub fn demo(f: Value) Value { return f; }\n";
const suffix = "// WSL 保存";
var test_name: []const u8 = undefined;
var stage: usize = 0;
var next: f32 = 0;
var started: f32 = 0;

pub fn prepare(proc: std.process.Init) !void {
    const root = try @import("ssh_fixture.zig").rootPath(proc);
    const a = proc.arena.allocator();
    const state = comptime @import("scenario.zig").spec(.remote).state;
    if (!std.mem.eql(u8, proc.environ_map.get("ZIDE_STATE") orelse "", state)) return error.BadTestState;
    const cwd = std.Io.Dir.cwd();
    try cwd.createDirPath(proc.io, state ++ "/config");
    const cfg = profiles.Settings{ .connections = &.{
        .{ .name = "WSL Agent", .host = "probe", .workspace = root, .mode = .agent },
        .{ .name = "WSL SFTP", .host = "probe", .workspace = root },
    } };
    const json = try std.json.Stringify.valueAlloc(a, cfg, .{});
    try cwd.writeFile(proc.io, .{ .sub_path = state ++ "/config/remotes.json", .data = json });
    var id: [8]u8 = undefined;
    proc.io.random(&id);
    test_name = try std.fmt.allocPrint(a, "src/window-{x}.zig", .{&id});
}

fn snapshot(app: *App, name: []const u8) !void {
    try @import("frame_capture.zig").save(app.layer.ws.io, app.allocator, app.desk.main.renderer, name);
}
fn click(s: *App.Surface, action: ui.Action) !void {
    const p = events.target(s, action) catch |err| {
        std.debug.print("control not found {any}\n", .{action});
        return err;
    };
    try events.click(s, p);
}
fn input(app: *App, value_text: []const u8) !void {
    if (app.overlay.mode != .remote_input) return error.InputMissing;
    const surface = &app.desk.main;
    try events.typeText(surface, value_text);
    try key(surface, api.VK_RETURN, .{});
    if (app.overlay.mode == .remote_input) return error.InputRejected;
}
fn shellContains(app: *App, text: []const u8) !bool {
    const t = app.layer.terminal.sessions.current() orelse return error.NoShell;
    const grid = &t.screen.grid;
    const output = try grid.text(app.allocator, 0, grid.rows * grid.cols);
    defer app.allocator.free(output);
    if (t.exit_code != null) return error.ShellExited;
    return std.mem.find(u8, output, text) != null;
}
fn connected(app: *App) !bool {
    const r = app.layer.ws.remote() orelse return false;
    if (r.state == .offline) return r.failure orelse error.RemoteOffline;
    return r.state == .online;
}

pub fn exercise(app: *App) !void {
    const now = app.time();
    if (now < next) return;
    next = now + 0.04;
    const s = &app.desk.main;
    const layer = app.layer;
    const ws = &layer.ws;
    const doc = ws.doc();
    const remote = ws.remote();
    errdefer std.debug.print("remote window stage {d} failed, notice {s}\n", .{ stage, app.overlay.notifications.latest() orelse "—" });
    if (stage != 0 and now - started > 32) return error.RemoteWindowTimeout;
    switch (stage) {
        0 => {
            app.sound.enabled = false;
            try app.command(.layout_reset);
            layer.view.reduced = true;
            app.controls.update(ui.none, now);
            try key(s, 'R', events.ctrl_alt);
        },
        1 => {
            if (!layer.frame.dock.isActive(.remote)) return error.RemotePanelMissing;
            try snapshot(app, "remote-hub");
            try click(s, .cmd(.remote_proxies));
        },
        2 => {
            try click(s, .cmd(.remote_proxy_add));
            try input(app, "test socks5 127.0.0.1:28324");
            if (app.remotes.settings.proxies.len != 1) return error.ProxyNotAdded;
        },
        3 => {
            try snapshot(app, "remote-proxies");
            try click(s, .{ .remote_proxy = 1 });
            if (!std.mem.eql(u8, app.remotes.settings.default_proxy orelse "", "direct")) return error.RouteUnchanged;
            try click(s, .cmd(.remote_servers));
        },
        4 => {
            try click(s, .{ .remote_open = 0 });
        },
        5 => {
            if (!try connected(app)) return;
            if (remote.?.connection.profile.mode != .agent or ws.entries().len == 0) return error.MissingRemoteFiles;
            try app.command(.layout_reset);
            try key(s, 'R', events.ctrl_alt);
            try key(s, 'P', ctrl);
            try events.typeText(s, "src/main.zig");
            try key(s, api.VK_RETURN, .{});
        },
        6 => {
            if (doc.untitled) return;
            if (!std.mem.eql(u8, doc.name(), "main.zig") or !std.mem.startsWith(u8, doc.text(), "const")) {
                std.debug.print("selected {s}\n", .{doc.path});
                return error.UnexpectedDocument;
            }
            try key(s, 'O', ctrl);
            try input(app, "src/main.zig");
        },
        7 => {
            if (!std.mem.eql(u8, doc.name(), "main.zig")) return;
            try app.command(.check);
        },
        8 => {
            if (layer.output.build.future != null) return;
            if (!(layer.output.build.success orelse false)) return error.RemoteCheckFailed;
            try app.command(.build);
            try key(s, 'R', events.ctrl_alt);
        },
        9 => {
            if (layer.output.build.future != null or layer.hub.samples.len < 2) return;
            if (!(layer.output.build.success orelse false)) return error.RemoteBuildFailed;
            try app.command(.remote_metrics);
            if (!layer.hub.use_metrics) return error.RemoteHistoryMissing;
        },
        10 => {
            try snapshot(app, "remote-agent");
            try click(s, .cmd(.remote_ports));
        },
        11 => {
            try click(s, .cmd(.remote_forward));
            try input(app, "L 28323 127.0.0.1:48222");
        },
        12 => {
            try click(s, .{ .remote_tunnel = 0 });
        },
        13 => {
            const t = &remote.?.tunnels[0];
            if (t.state == .starting) return;
            if (t.state != .running) return error.PortNotStarted;
            try snapshot(app, "remote-ports");
            try click(s, .{ .remote_tunnel = 0 });
            if (t.state != .off) return error.PortStillRunning;
            try key(s, 'N', ctrl);
            try events.typeText(s, value);
            try key(s, 'S', ctrl);
            try input(app, test_name);
            // Edit again before the UI polls the first acknowledgement.
            try events.typeText(s, suffix);
            try std.testing.expectError(error.RemoteSavePending, app.command(.remote_disconnect));
        },
        14 => {
            if (remote.?.writing()) return;
            if (doc.untitled or !doc.dirty() or !std.mem.eql(u8, doc.text(), value ++ suffix)) return error.LostDraft;
            try key(s, 'S', ctrl);
            try app.act(.{ .tab = 0 });
        },
        15 => {
            if (remote.?.writing()) return;
            const id = ws.tabs.items.len - 1;
            if (ws.active != 0 or ws.tabs.items[id].dirty()) return error.IncorrectSaveTab;
            try app.act(.{ .tab = id });
            try key(s, 'W', ctrl);
            try key(s, 'O', ctrl);
            try input(app, test_name);
        },
        16 => {
            if (!std.mem.eql(u8, ws.relative(doc.path), test_name)) return;
            if (!std.mem.eql(u8, doc.text(), value ++ suffix)) return error.SaveMismatch;
            try doc.replace(.{ .start = 0, .end = doc.text().len }, draft, null);
            doc.move(std.mem.find(u8, draft, "f.ap").? + 4, false);
            try key(s, api.VK_SPACE, ctrl);
        },
        17 => {
            if (app.overlay.mode != .completion) return;
            if (app.overlay.count == 0) return error.CompletionMissing;
            if (now - app.overlay.opened < 0.25) return;
            try snapshot(app, "remote-completion");
            try key(s, api.VK_TAB, .{});
            if (std.mem.find(u8, doc.text(), "f.apples") == null) return error.CompletionNotInserted;
            try doc.replace(.{ .start = 0, .end = doc.text().len }, value, null);
            doc.move(std.mem.findLast(u8, value, "Value").? + 1, false);
            try key(s, api.VK_F12, .{});
        },
        18 => {
            if (doc.location().row != 0 or remote.?.len != 0) return;
            try app.command(.remote_disconnect);
            if (!doc.dirty() or remote.?.state != .offline) return error.DraftAtDisconnect;
            try std.testing.expectError(error.RemoteOffline, app.command(.save));
            try app.command(.remote_reconnect);
        },
        19 => {
            if (!try connected(app)) return;
            if (!doc.dirty() or !std.mem.eql(u8, doc.text(), value)) return error.DraftAtReconnect;
            try key(s, 'S', ctrl);
            try key(s, 'F', .{ .control = true, .shift = true });
            try input(app, "pub fn demo(f: Value)");
        },
        20 => {
            if (layer.hub.results == null) return;
            if (doc.dirty()) return error.SaveAtReconnect;
        },
        21 => {
            try snapshot(app, "remote-search");
            try click(s, .{ .remote_hit = 0 });
            if (ws.doc().location().row != 1) return error.SearchNavigation;
            try app.command(.new_terminal);
        },
        22 => {
            try events.typeText(s, "printf 'zide-shell-%d\\n' $((6*7))");
            try key(s, api.VK_RETURN, .{});
        },
        23 => {
            if (!try shellContains(app, "zide-shell-42")) return;
            try snapshot(app, "remote-terminal");
            try app.command(.close_terminal);
            if (doc.dirty()) return error.RemoteNotSaved;
            try app.command(.close_layer);
        },
        24 => {
            if (remote != null or app.layers.len != 1) return;
            try app.act(.{ .remote_open = 1 });
        },
        25 => {
            if (!try connected(app)) return;
            if (remote.?.connection.profile.mode != .sftp) return error.WrongBackend;
            try key(s, 'O', ctrl);
            try input(app, test_name);
        },
        26 => {
            if (doc.untitled) return;
            if (!std.mem.eql(u8, doc.text(), value)) return error.AgentSftpMismatch;
            doc.move(doc.text().len, false);
            try events.typeText(s, suffix);
            try key(s, 'S', ctrl);
        },
        27 => {
            if (remote.?.writing()) return;
            if (doc.dirty()) return error.SftpSaveFailed;
            try key(s, 'W', ctrl);
            try remote.?.submit(.{ .delete = test_name });
        },
        28 => {
            if (remote.?.len != 0) return;
            for (ws.entries()) |entry| if (std.mem.eql(u8, ws.relative(entry.path), test_name)) return error.FixtureLeftover;
            try app.command(.close_layer);
        },
        29 => {
            if (remote != null or app.layers.len != 1) return;
            std.debug.print("Remote hub, proxy settings, SSH terminal, Agent/SFTP, search, in-flight edits, save/reopen, reconnect, ZLS, build, forwards, metrics and layer cleanup OK\n", .{});
            try app.command(.quit);
        },
        else => return error.RemoteTestDidNotExit,
    }
    std.debug.print("Remote window step {d} OK\n", .{stage});
    stage += 1;
    started = app.time();
    next = started + 0.24;
    app.desk.startAnimation(started, 0.36);
    app.desk.invalidate();
}
