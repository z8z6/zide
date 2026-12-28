//! Exercise real dock hits, an isolated two-root workspace and a local Zig
//! build. The application and all generated fixtures stay inside .zig-cache.
const std = @import("std");
const App = @import("../workbench/app.zig");
const Storage = @import("../storage/paths.zig");
const Cache = @import("../workbench/preferences/cache_actions.zig");
const ui = @import("../workbench/interface.zig");
const api = @import("win").api;
const input = @import("input.zig");
const capture = @import("frame_capture.zig");
const cwd = std.Io.Dir.cwd;
const scenario = @import("scenario.zig").spec(.cache);
const base = scenario.base;
const data = scenario.state;
const second = base ++ "/工作 数据";
const bad = base ++ "/bad";

pub fn prepare(proc: std.process.Init) !void {
    if (!std.mem.eql(u8, proc.environ_map.get("ZIDE_STATE") orelse "", data)) return error.BadTestState;
    const io = proc.io;
    const tmp = proc.arena.allocator();
    for ([_][]const u8{
        data ++ "/config",     data ++ "/cache/atlas",        data ++ "/logs",        data ++ "/temp",  data ++ "/recovery",
        base ++ "/studio/src", base ++ "/studio/.zide/index", base ++ "/tools/.zide", bad ++ "/config", second ++ "/config",
    }) |dir| try cwd().createDirPath(io, dir);
    try cwd().writeFile(io, .{ .sub_path = scenario.entry.?, .data =
        \\{"version":1,"folders":["studio","tools"]}
    });
    const current = try cwd().realPathFileAlloc(io, data, tmp);
    const record = try std.json.Stringify.valueAlloc(tmp, .{ .root = current }, .{});
    try cwd().writeFile(io, .{ .sub_path = data ++ "/config/storage.json", .data = record });
    try cwd().writeFile(io, .{ .sub_path = data ++ "/config/preferences.json", .data = "{\"theme\":\"dark\",\"sound\":false}" });
    try cwd().writeFile(io, .{ .sub_path = second ++ "/config/preferences.json", .data = "{\"theme\":\"light\",\"sound\":false}" });
    try cwd().writeFile(io, .{ .sub_path = bad ++ "/config/preferences.json", .data = "broken" });
    try cwd().writeFile(io, .{ .sub_path = data ++ "/remotes.json", .data =
        \\{"connections":[{"name":"legacy","host":"fixture.invalid"}]}
    });
    const sample = try cwd().readFileAlloc(io, "src/main.zig", tmp, .limited(1024 * 1024));
    try cwd().writeFile(io, .{ .sub_path = base ++ "/studio/src/main.zig", .data = sample });
    try cwd().writeFile(io, .{ .sub_path = base ++ "/studio/build.zig", .data =
        \\const std = @import("std");
        \\pub fn build(b: *std.Build) void { _ = b; }
    });
    try cwd().createDirPath(io, base ++ "/tools/src");
    try cwd().writeFile(io, .{ .sub_path = base ++ "/tools/src/root.zig", .data = "pub const Tools = struct {};" });
    const bytes = try tmp.alloc(u8, 32768);
    @memset(bytes, 's');
    for ([_]struct { []const u8, usize }{
        .{ data ++ "/cache/atlas/preview", 32768 },
        .{ data ++ "/logs/session.log", 8800 },
        .{ data ++ "/temp/check", 4096 },
        .{ data ++ "/recovery/file", 12400 },
        .{ base ++ "/studio/.zide/index/local", 18000 },
        .{ base ++ "/tools/.zide/layout.json", 3000 },
    }) |file| try cwd().writeFile(io, .{ .sub_path = file[0], .data = bytes[0..file[1]] });
}

var stage: usize = 0;
var linked = false;
var next: f32 = 0;
var limit: f32 = 30;

fn snapshot(app: *App, name: []const u8) !void {
    try capture.save(app.process.io, app.allocator, app.desk.main.renderer, name);
}
fn idle(app: *App) bool {
    const usage = &app.layer.cache.usage;
    return usage.report != null and !usage.dirty and usage.future == null;
}

pub fn exercise(app: *App, comptime resize: anytype) !void {
    if (app.time() < next) return;
    if (app.time() > limit) return error.CacheTestTimeout;
    const io = app.process.io;
    const s = &app.desk.main;
    const storage = app.layers.storage;
    const layer = app.layer;
    const history = &app.overlay.notifications;
    var arena = std.heap.ArenaAllocator.init(app.allocator);
    defer arena.deinit();
    const tmp = arena.allocator();
    switch (stage) {
        0 => {
            if (!storage.isDefault() or storage.problem != null or layer.ws.folders.paths.len != 2) return error.BadInitialStorage;
            if (app.remotes.settings.connections.len != 1 or !std.mem.eql(u8, app.remotes.settings.connections[0].name, "legacy") or app.remotes.original.len != 0) return error.MissingLegacyProfile;
            app.sound.enabled = false;
            try app.command(.layout_reset);
            try input.send(s, .pointer_left);
        },
        1 => {
            for (s.controls.hits.items) |hit| {
                if (ui.Action.cmd(.panel).same(hit.action) or ui.Action.cmd(.settings).same(hit.action)) return error.OldStatusButton;
            }
            _ = try input.target(s, .cmd(.notifications));
            try input.click(s, try input.target(s, .{ .status = .cache }));
            if (!layer.frame.dock.isActive(.cache)) return error.CacheNotSelected;
            try app.command(.layout_save);
            if (!std.ascii.eqlIgnoreCase(std.fs.path.dirname(layer.session.workspace).?, try cwd().realPathFileAlloc(io, base ++ "/studio/.zide", tmp))) return error.BadProjectLayout;
            try cwd().access(io, layer.session.workspace, .{});
        },
        2 => {
            if (!idle(app)) return;
            const report = layer.cache.usage.report.?;
            if (report.global.len != 5 or report.global[1].size.bytes != 32768 or report.global[4].size.bytes != 12400 or report.global_size.partial) return error.BadDataTotals;
            if (report.projects.len != 2 or report.projects[0].size.bytes <= 18000 or report.projects[1].size.bytes != 3000) return error.BadProjectTotals;
            _ = try input.target(s, .cmd(.cache_change));
            _ = try input.target(s, .{ .data_path = .{ .project = 1 } });
            try snapshot(app, "cache-dark");
            try cwd().writeFile(io, .{ .sub_path = data ++ "/temp/check", .data = "1234" });
            try input.click(s, try input.target(s, .cmd(.cache_refresh)));
        },
        3 => {
            if (!idle(app)) return;
            if (layer.cache.usage.report.?.global[3].size.bytes != 4) return error.CacheNotRefreshed;
            Cache.change(app, try cwd().realPathFileAlloc(io, bad, tmp)) catch |err| {
                if (err != error.InvalidTargetPreferences) return err;
            };
            if (!storage.isDefault() or app.theme != .dark) return error.ChangedAfterFailure;
            const selected = try cwd().realPathFileAlloc(io, second, tmp);
            try Cache.change(app, selected);
            if (storage.isDefault() or storage.temporary or app.theme != .light) return error.RootChangeFailed;
            var restarted = try Storage.open(app.allocator, io, tmp, storage.default_root, true);
            defer restarted.deinit(app.allocator);
            if (!std.mem.eql(u8, restarted.location.root, selected)) return error.RootNotPersisted;
            if (!std.mem.startsWith(u8, app.remotes.file, selected) or app.remotes.settings.connections.len != 0) return error.OldRemoteConfig;
            try cwd().access(io, data ++ "/recovery/file", .{});
            try input.send(s, .pointer_left);
        },
        4 => {
            if (!idle(app)) return;
            try snapshot(app, "cache-light");
            try input.click(s, try input.target(s, .cmd(.cache_default)));
            if (app.theme != .dark or !storage.isDefault() or history.unread == 0) return error.RestoreFailed;
            if (app.remotes.settings.connections.len != 1 or app.remotes.original.len != 0) return error.MissingLegacyProfile;
        },
        5 => {
            app.put_text = input.Clipboard.write;
            app.tell(true, "测试通知", .{});
            try input.click(s, try input.target(s, .cmd(.notifications)));
            if (app.overlay.mode != .notifications) return error.NoNotifications;
        },
        6 => {
            if (history.unread != 0 or history.count == 0) return error.BadReadState;
            try snapshot(app, "cache-notifications");
            const count = history.count;
            try input.click(s, try input.target(s, .{ .copy_notification = 0 }));
            try input.Clipboard.expect(history.at(0).text());
            if (history.count != count or app.overlay.mode != .notifications) return error.NotificationCopyChangedHistory;
            try input.click(s, try input.target(s, .cmd(.notifications_clear)));
            if (history.count != 0 or app.overlay.mode != .notifications) return error.ClearFailed;
            try input.key(s, api.VK_ESCAPE, .{});
            try app.command(.explorer);
            try input.key(s, api.VK_OEM_COMMA, input.ctrl);
        },
        7 => {
            if (!app.settingsFocused()) return error.NoSettings;
            if (!linked) {
                try input.click(s, try input.target(s, .{ .setting = .{ .category = 4 } }));
                linked = true;
                next = app.time() + 0.18;
                return;
            }
            try input.click(s, try input.target(s, .cmd(.cache)));
            if (app.overlay.mode != .none or !layer.frame.dock.isActive(.cache)) return error.BadSettingsLink;
            try app.command(.group_zoom);
            try resize(s, 473, 398);
        },
        8 => {
            if (!idle(app)) return;
            try snapshot(app, "cache-small");
            const b = layer.frame.body(.cache);
            try input.wheel(s, .{ .x = b.x + 70, .y = b.y + 86 }, -600);
        },
        9 => {
            if (layer.cache.offset == 0) return error.ScrollFailed;
            _ = try input.target(s, .{ .data_path = .{ .project = 1 } });
            try input.click(s, try input.target(s, .cmd(.notifications)));
            try resize(s, 1170, 790);
        },
        10 => {
            if (app.overlay.mode != .notifications) return error.BellMissing;
            try input.key(s, api.VK_ESCAPE, .{});
            try app.command(.layout_load);
            try Cache.change(app, try cwd().realPathFileAlloc(io, second, tmp));
            try app.command(.build);
        },
        11 => {
            if (layer.tasksRunning() or layer.builds.queued != null) return;
            if (!(layer.output.build.success orelse false)) {
                for (layer.output.build.lines.items) |line| std.debug.print("{s}\n", .{line});
                return error.CacheBuildFailed;
            }
            try cwd().access(io, second ++ "/cache/zig", .{});
            try cwd().access(io, base ++ "/studio/.zide/cache/zig", .{});
            const all = try std.mem.join(tmp, "\r\n", layer.output.build.lines.items);
            if (layer.output.build.lines.items.len < 2) return error.MissingOutput;
            try input.click(s, try input.target(s, .copy_output));
            try input.Clipboard.expect(all);
            try input.key(s, 'C', input.ctrl);
            try input.Clipboard.expect(all);
            try layer.output.build.log("src/main.zig:4:2: error: example diagnostic");
            try layer.output.build.log("    ^");
        },
        12 => {
            const last = layer.output.build.lines.items.len - 1;
            try input.click(s, try input.target(s, .{ .jump_output = last }));
            try input.Clipboard.expectNoWrite();
            const doc = layer.ws.doc();
            if (!std.mem.eql(u8, doc.name(), "main.zig") or doc.location().row != 3 or doc.location().col != 1) return error.WrongOutputLocation;
            try app.command(.cache);
        },
        13 => {
            if (!idle(app)) return;
            const report = layer.cache.usage.report.?;
            if (report.global[1].size.files == 0 or report.projects[0].size.bytes <= 18000) return error.EmptyBuildCaches;
            try snapshot(app, "cache-build");
            try app.command(.cache_default);
            std.debug.print("Data roots, actual Zig caches, multi-root sizes, notifications, narrow panel and settings link OK\n", .{});
            try app.command(.quit);
        },
        else => return error.TestDidNotExit,
    }
    std.debug.print("Storage window stage {d} OK\n", .{stage});
    stage += 1;
    next = app.time() + @as(f32, if (stage == 1) 1.7 else 0.38);
    // A cold global cache compiles Zig’s build runner before the project.
    limit = app.time() + @as(f32, if (stage == 11) 480 else 30);
    app.desk.startAnimation(app.time(), 0.41);
    app.desk.invalidate();
}
