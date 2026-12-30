//! Native integration test. All input stays inside this instance and all
//! written data is confined to the build cache.
const sharedText = @import("zide_ui").i18n.shared.tr;
const std = @import("std");
const Win = @import("win");
const Vulkan = @import("vulkan");
const App = @import("workbench/app.zig");
const ui = @import("workbench/interface.zig");
const capture = @import("testing/frame_capture.zig");
const api = Win.api;
const events = @import("testing/input.zig");
const key = events.key;
const ctrl = events.ctrl;
const ctrl_alt = events.ctrl_alt;
const WorkspaceActions = @import("workbench/files/workspace_actions.zig");
const Session = @import("zide_ui").Terminal.Session;
const view_draft = "const views = [_][]const u8{\n    \"工作台\",\n    \"代码\",\n";
const view_edit = "    \"终端\",\n};";
const Scenarios = @import("testing/scenario.zig");
var scenario: Scenarios.Id = .main;
const frame_bench = @import("testing/editor_frames.zig");

pub fn measurePaint(active: bool) void {
    if (scenario == .frames) frame_bench.measurePaint(active);
}

fn statePath(comptime suffix: []const u8) []const u8 {
    const normal = comptime Scenarios.spec(.main).state ++ suffix;
    const terminal = comptime Scenarios.spec(.terminal).state ++ suffix;
    return if (scenario == .terminal) terminal else normal;
}

var wait_start: f32 = 0;

fn outputContains(t: *Session, a: std.mem.Allocator, expected: []const u8) !bool {
    const g = &t.screen.grid;
    const text = try g.text(a, 0, g.rows * g.cols);
    defer a.free(text);
    if (std.mem.find(u8, text, expected) != null) return true;
    if (t.exit_code != null) return error.ShellExitedEarly;
    return false;
}
fn awaitText(app: *App, expected: []const u8) !bool {
    const t = app.layer.terminal.current() orelse return error.NoShell;
    if (try outputContains(t, app.allocator, expected)) return true;
    if (app.time() - wait_start > 10) return error.NoTerminalReply;
    next = app.time() + 0.10;
    return false;
}

fn checkTitle(app: *App, s: *App.Surface) !void {
    const bar = app.layer.frame.bounds(.title);
    for (s.controls.hits.items) |hit| {
        if (!bar.contains(.{ .x = ui.cx(hit.bounds), .y = ui.cy(hit.bounds) })) continue;
        if (hit.action != .command) return error.BadToolbar;
        switch (hit.action.command) {
            .pick_variant, .pick_target, .build, .run_target, .stop_program, .stop_tests, .debug_start, .debug_pause, .main_menu, .file_menu, .edit_menu, .panel_menu, .view_menu, .layout_menu, .build_menu, .layer_overview, .minimize, .maximize, .quit => {},
            else => return error.UnexpectedToolbarIcon,
        }
    }
    var mark = false;
    for (s.list.commands.items) |cmd| {
        if (cmd.bounds.y >= ui.bottom(bar)) continue;
        switch (cmd.paint) {
            .text => |t| if (std.mem.eql(u8, t.value, "ZIDE")) return error.WordmarkStillPresent,
            .artwork => |art| {
                if (!std.mem.eql(u8, art.source, @embedFile("app-icon.bgra")) or art.opacity != 1) return error.BadTitleArtwork;
                mark = true;
            },
            else => {},
        }
    }
    if (!mark or s.window.drag_right - s.window.drag_left < 32) return error.BadTitleSpacing;
}
const Settings = @import("workbench/preferences/settings.zig");
const wide = std.unicode.utf8ToUtf16LeStringLiteral;
var stage: usize = 0;
const dialog_probe = @import("testing/dialog_window.zig");
const project_probe = @import("testing/project_window.zig");
const build_probe = @import("testing/build_window.zig");
const cache_probe = @import("testing/cache_window.zig");

var title_stage: usize = 0;
var submenu_trigger: usize = 0;
var compact_hover = false;
var mid_captured = false;
var title_started: f32 = 0;
fn resting(app: *App, s: *App.Surface) !void {
    const b = app.layer.frame.bounds(.title);
    const Strip = @import("workbench/targets/strip.zig");
    const strip = Strip.bounds(b);
    var plots: usize = 0;
    var clock = false;
    var has_cpu = false;
    var has_percent = false;
    var graph_width: f32 = 0;
    const status = app.layer.frame.bounds(.bottom);
    for (s.list.commands.items) |item| {
        if (item.bounds.y >= status.y and item.paint == .text and std.mem.eql(u8, item.paint.text.value, "输入命令…")) return error.ObsoleteCommandField;
        if (item.bounds.y >= ui.bottom(b)) continue;
        switch (item.paint) {
            .plot => {
                if (plots > 0 and @abs(graph_width - item.bounds.width) > 0.001) return error.UnequalTitleGraphs;
                graph_width = item.bounds.width;
                plots += 1;
            },
            .icon, .artwork => if (strip.intersect(item.bounds).empty()) return error.HiddenTitleIcon,
            .text => |txt| {
                const v = txt.value;
                if (v.len == 8 and v[2] == ':' and v[5] == ':') clock = true;
                if (std.mem.eql(u8, v, "CPU")) has_cpu = true;
                if (std.mem.endsWith(u8, v, "%")) has_percent = true;
                if (std.mem.find(u8, v, "月") != null or std.mem.find(u8, v, ".zig") != null) return error.UnexpectedTitleLabel;
            },
            else => {},
        }
    }
    for (s.controls.hits.items) |h| {
        const point = ui.Point{ .x = ui.cx(h.bounds), .y = ui.cy(h.bounds) };
        if (b.contains(point) and !strip.contains(point)) return error.HiddenTitleAction;
    }
    var x = s.window.drag_right;
    for ([_]ui.Command{ .pick_variant, .pick_target, .build, .run_target, .debug_start }) |cmd| {
        if (cmd == .pick_variant and strip.width < 225) {
            if (events.findTarget(s, .cmd(cmd)) != null) return error.UnexpectedCompactVariant;
            continue;
        }
        const point = try events.target(s, .cmd(cmd));
        if (point.x <= x or !strip.contains(point)) return error.TargetOrder;
        x = point.x;
    }
    for (s.controls.hits.items) |h| {
        if (h.action.same(.cmd(.commands)) and h.bounds.y >= status.y) return error.ObsoleteCommandTarget;
    }
    if (app.chrome.roll.progress != 0 or graph_width < 1 or !clock) return error.NoTitleReadout;
    if (Strip.monitorWidth(b, strip) >= 718) {
        if (!has_cpu or plots != 2 or graph_width < 239.5) return error.MissingTitleGraph;
    } else if (has_cpu or has_percent or plots != 1) return error.UnexpectedCpuGraph;
    std.debug.print("Title {d:.2} dp: {d} plot(s) of {d:.2} dp\n", .{ b.width, plots, graph_width });
}
fn expectStartPage(app: *App) !void {
    const ws = &app.layer.ws;
    if (ws.tabs.items.len != 1 or !ws.doc().start_page or ws.doc().dirty()) return error.UnexpectedStartupDocument;
}
fn openSample(app: *App) !void {
    const file = try std.Io.Dir.cwd().realPathFileAlloc(app.process.io, "src/main.zig", app.allocator);
    defer app.allocator.free(file);
    try app.openFile(file);
}
fn exerciseTitle(app: *App, s: *App.Surface, now: f32) !void {
    const roll = app.chrome.roll;
    if (title_stage != 0 and now - title_started > 12) return error.TitleTimeout;
    switch (title_stage) {
        0 => {
            title_started = now;
            try expectStartPage(app);
            if (!events.drawnText(s, "Ctrl") or !events.drawnText(s, "Shift")) return error.MissingStartPageKeys;
            try resting(app, s);
            const frame = &app.layer.frame;
            if (frame.right_bar.empty() or !frame.left_bar.empty()) return error.DefaultRightRail;
            for ([_]ui.Dock.Item{ .targets, .graph, .details, .outline, .bookmarks, .remote, .cache, .settings }) |item| {
                if (!frame.right_bar.contains(try events.target(s, .{ .status = item }))) return error.MissingRightShortcut;
            }
            if (!frame.barBounds(.bottom).contains(try events.target(s, .{ .status = .output }))) return error.MissingOutputShortcut;
            if (!frame.barBounds(.bottom).contains(try events.target(s, .{ .status = .browser }))) return error.MissingBrowserShortcut;
            try snapshot(app, s, "studio");
            events.caption(s, .{ .x = 444, .y = 20 });
            if (!app.layer.frame.bounds(.title).contains(s.controls.pointer)) return error.CaptionNotTracked;
        },
        1 => {
            if (roll.progress != 1) {
                // TrackMouseEvent can send a real leave when the physical
                // pointer is elsewhere. Maintain the synthetic hover locally.
                try events.move(s, .{ .x = 444, .y = 20 });
                if (roll.progress > 0.34 and !mid_captured) {
                    mid_captured = true;
                    try snapshot(app, s, "turn");
                }
                return;
            }
            try checkTitle(app, s);
            try snapshot(app, s, "toolbar");
            try events.click(s, try events.target(s, .cmd(.file_menu)));
            if (app.overlay.mode != .file) return error.MenuClickFailed;
            try events.move(s, .{ .x = 147, .y = 138 });
            next = app.time() + 0.48;
        },
        2 => {
            if (roll.progress != 1 or app.overlay.mode != .file) return error.TitleNotPinned;
            try snapshot(app, s, "menu");
            try events.move(s, try events.target(s, .cmd(.panel_menu)));
        },
        3 => {
            const menu = &app.overlay.toolbar;
            if (app.overlay.mode != .panel or menu.search_bounds.empty()) return error.NoPanelMenu;
            try snapshot(app, s, "menu-window");
            try events.typeText(s, "终端");
        },
        4 => {
            const menu = &app.overlay.toolbar;
            if (!std.mem.eql(u8, menu.search.value(), "终端") or menu.current() == null or menu.current().?.cmd != .terminal) {
                std.debug.print("Filter: menu={s}, query={s}, current={s}, pointer={any}\n", .{
                    @tagName(app.overlay.mode), menu.search.value(), if (menu.current()) |item| @tagName(item.cmd) else "-", menu.pointer,
                });
                try snapshot(app, s, "menu-filter-error");
                return error.MenuFilter;
            }
            try snapshot(app, s, "menu-filtered");
            try events.click(s, try events.target(s, .{ .toolbar = .clear }));
            if (menu.search.value().len != 0) return error.MenuClear;
            try key(s, api.VK_END, .{});
            try key(s, api.VK_UP, .{});
            try key(s, api.VK_RIGHT, .{});
        },
        5 => {
            const menu = &app.overlay.toolbar;
            if (menu.depth != 2 or menu.current() == null or menu.current().?.cmd != .layout_studio) return error.LayoutSubmenu;
            try snapshot(app, s, "menu-layout");
            try key(s, api.VK_ESCAPE, .{});
            if (menu.depth != 1) return error.MenuBack;
            submenu_trigger = menu.pages[0].selected orelse return error.MenuAnchor;
            next = app.time();
        },
        6 => {
            const menu = &app.overlay.toolbar;
            if (menu.depth == 1 and now - next < 0.6) {
                // Keep the simulated pointer on the trigger during dwell.
                // A native move/leave can otherwise replace a single event.
                var p = try events.target(s, .{ .toolbar = .{ .row = .{ .level = 0, .index = submenu_trigger } } });
                p.x += if (s.controls.pointer.x > p.x) @as(f32, -1) else 1;
                try events.move(s, p);
                return;
            }
            if (menu.depth != 2) return error.MissingHoverSubmenu;
            try events.move(s, try events.target(s, .{ .toolbar = .{ .row = .{ .level = 1, .index = 1 } } }));
            next = app.time() + 0.17;
        },
        7 => {
            const menu = &app.overlay.toolbar;
            if (menu.depth != 2 or (menu.current() orelse return error.NoSubmenuSelection).cmd != .layout_code) return error.WrongSubmenuSelection;
            try snapshot(app, s, "menu-cascade");
            try events.move(s, .{ .x = 1, .y = 200 });
            next = app.time() + 0.10;
        },
        8 => {
            if (app.overlay.toolbar.depth != 1) return error.SlowSubmenuDismiss;
            for (s.controls.hits.items) |hit| {
                if (hit.action == .toolbar and hit.action.toolbar == .row and hit.action.toolbar.row.level > 0) return error.StaleSubmenuHit;
            }
            try snapshot(app, s, "menu-collapsed");
            try events.move(s, try events.target(s, .cmd(.build_menu)));
        },
        9 => {
            if (app.overlay.mode != .build or !app.overlay.toolbar.search_bounds.empty()) return error.ShortMenuSearch;
            try events.typeText(s, "隐藏");
            if (app.overlay.toolbar.search.value().len != 0) return error.HiddenMenuInput;
            try snapshot(app, s, "menu-short");
            try key(s, api.VK_ESCAPE, .{});
            try events.send(s, .pointer_left);
            next = app.time() + 0.49;
        },
        10 => {
            try resting(app, s);
            if (!mid_captured) return error.MissingTransition;
            std.debug.print("Resting clock and plots, WM_NCMOUSEMOVE, 3D turn, pinned menus and return OK\n", .{});
        },
        else => unreachable,
    }
    title_stage += 1;
    app.desk.main.request();
}
var frame_start: u64 = 0;
var measured_from: f32 = 0;
var next: f32 = 0;
const remote_probe = @import("testing/remote_window.zig");
const prefs_probe = @import("testing/preferences_window.zig");
const editor_probe = @import("testing/editor_window.zig");
const format_probe = @import("testing/format_window.zig");
const language_probe = @import("testing/language_window.zig");
const git_probe = @import("testing/git_window.zig");
const visual_probe = @import("testing/visualization_window.zig");
const asset_probe = @import("testing/asset_window.zig");
const markdown_probe = @import("testing/markdown_window.zig");
const llvm_probe = @import("testing/llvm_window.zig");
var failure_painted = false;
pub fn failureFrame(window: *Win.Window) !void {
    failure_painted = true;
    if (api.PostMessageW(window.hwnd, api.WM_KEYDOWN, api.VK_ESCAPE, 1) == 0) return error.CannotCloseFallback;
}

pub fn main(init: std.process.Init) !void {
    scenario = try Scenarios.select(init.environ_map);
    switch (scenario) {
        .dock => try @import("testing/dock_window.zig").prepare(init),
        .frames => try frame_bench.prepare(init),
        .editor => try editor_probe.prepare(init),
        .reflection => try @import("testing/reflection_window.zig").prepare(init),
        .chrome => try @import("testing/chrome_window.zig").prepare(init),
        .memory => try @import("testing/memory_window.zig").prepare(init),
        .idle => try @import("testing/idle_window.zig").prepare(init),
        .format => try format_probe.prepare(init),
        .preferences => try prefs_probe.prepare(init),
        .llvm => try llvm_probe.checkArguments(init),
        .visualization => try visual_probe.prepare(init),
        .markdown => try markdown_probe.prepare(init),
        .assets => try asset_probe.prepare(init),
        .git => try git_probe.prepare(init),
        .lsp => try language_probe.prepare(init),
        .remote => try remote_probe.prepare(init),
        .project => try project_probe.prepare(init),
        .build => try build_probe.prepare(init),
        .entries => try @import("testing/entry_window.zig").prepare(init),
        .cache => try cache_probe.prepare(init),
        .dialogs => {
            if (try dialog_probe.serveWsl(init)) return;
            try dialog_probe.prepare(init);
            Win.diagnostics.showError("测试启动错误提示 · no Vulkan device required");
            if (!failure_painted) return error.FailureCardNotShown;
        },
        .main, .terminal, .debugger, .mica, .navigation => {},
    }
    try std.Io.Dir.cwd().createDirPath(init.io, ".zig-cache/proofs");
    const icon = @import("app_options").icon_resource;
    var window = try Win.Window.initWithIcon(wide("Zide | native test"), 1360, 854, icon);
    window.custom_frame = true;
    defer window.deinit();
    if (api.GetClassLongPtrW(window.hwnd, api.GCLP_HICON) == 0 or
        api.GetClassLongPtrW(window.hwnd, api.GCLP_HICONSM) == 0) return error.MissingWindowIcon;
    var gpu = try Vulkan.Context.init("Zide test", window.instance, window.hwnd);
    defer gpu.deinit();
    var process = init;
    var meter = frame_bench.Meter{ .child = init.gpa };
    if (scenario == .frames) process.gpa = meter.allocator();
    try App.run(process, &window, &gpu);
    if (scenario == .entries) try @import("testing/entry_window.zig").cleanup(init);
}
fn snapshot(app: *App, s: *App.Surface, name: []const u8) !void {
    try capture.save(app.layer.ws.io, app.allocator, s.renderer, name);
}
pub fn dialogFrame(app: *App, popup: *App.Popup) !void {
    switch (scenario) {
        .project => try project_probe.frame(app, popup),
        .preferences => try prefs_probe.frame(app, popup),
        .dialogs => try dialog_probe.frame(app, popup),
        else => return error.UnexpectedDialog,
    }
}

pub fn exercise(app: *App) !void {
    switch (scenario) {
        .dock => return @import("testing/dock_window.zig").exercise(app),
        .debugger => return @import("testing/debug_window.zig").exercise(app),
        .git => return git_probe.exercise(app),
        .visualization => return visual_probe.exercise(app),
        .markdown => return markdown_probe.exercise(app),
        .assets => return asset_probe.exercise(app),
        .frames => return frame_bench.exercise(app),
        .editor => return editor_probe.exercise(app, resize),
        .reflection => return @import("testing/reflection_window.zig").exercise(app),
        .chrome => return @import("testing/chrome_window.zig").exercise(app),
        .memory => return @import("testing/memory_window.zig").exercise(app, resize),
        .idle => return @import("testing/idle_window.zig").exercise(app),
        .format => return format_probe.exercise(app, resize),
        .preferences => return prefs_probe.exercise(app, resize),
        .llvm => return llvm_probe.exercise(app),
        .lsp => return language_probe.exercise(app),
        .navigation => return @import("testing/navigation_window.zig").exercise(app),
        .dialogs => return dialog_probe.exercise(app, resize),
        .remote => return remote_probe.exercise(app),
        .cache => return cache_probe.exercise(app, resize),
        .build => return build_probe.exercise(app, resize),
        .entries => return @import("testing/entry_window.zig").exercise(app),
        .project => return project_probe.exercise(app),
        .main, .terminal, .mica => {},
    }
    const terminal_only = scenario == .terminal;
    const test_workspace = statePath("/studio.zide-workspace");
    const now = app.time();
    if (now < next) return;
    const s = &app.desk.main;
    if (scenario == .mica) return exerciseMica(app, s);
    if (stage == 1 and !terminal_only and title_stage < 11) return exerciseTitle(app, s, now);
    std.debug.print("Stage {d}\n", .{stage});
    switch (stage) {
        0 => {
            app.sound.enabled = false;
            app.layer.view.reduced = false;
            app.layer.view.minimap = false;
            app.layer.view.font_size = 15;
            try (ui.Typography{}).apply(app);
            app.controls.update(ui.none, now);
            try app.command(.layout_reset);
            if (terminal_only) {
                // Keep a second layer for switching and closing live sessions.
                try app.command(.new_layer);
                stage = 46;
            }
        },
        1 => {
            try openSample(app);
            try app.command(.layout_code);
        },
        2 => {
            try snapshot(app, s, "split");
            try app.command(.layout_graph);
        },
        3 => {
            try snapshot(app, s, "graph");
            const graph = &app.layer.graph;
            const node = try events.target(s, .{ .graph_node = 1 });
            try events.drag(s, node, .{ .x = node.x - 26, .y = node.y + 15 }, false);
            if (graph.offsets[1].x >= 0 or graph.offsets[1].y <= 0) return error.NodeDidNotMove;
            try events.wheel(s, node, 120);
            if (graph.zoom <= 1) return error.GraphZoomFailed;
            try app.command(.graph_reset);
            try events.click(s, node);
            if (graph.selected != 1 or app.layer.ws.doc().caret.pos != app.layer.ws.doc().index.imports.items[1].start) return error.NodeNavigation;
            try key(s, api.VK_OEM_COMMA, ctrl);
            if (app.overlay.mode != .none or !app.settingsFocused()) return error.BadSettingsShortcut;
        },
        4 => {
            try snapshot(app, s, "settings");
            const docs = app.layer.ws.tabs.items.len;
            try key(s, 'W', ctrl);
            if (app.layer.frame.dock.visible(.settings) or docs != app.layer.ws.tabs.items.len) return error.ClosedDocumentInsteadOfSettings;
            try app.command(.layout_reset);
            try key(s, api.VK_F10, .{});
        },
        5 => {
            try snapshot(app, s, "performance");
            const usage = app.monitor.live.process.latest();
            std.debug.print("frames {d}, CPU {any}, GPU ms {any}, working set {any}, committed {any}\n", .{ s.renderer.stats.frames, usage.cpu_percent, app.monitor.live.summary.gpu_ms, usage.working_set, usage.private_commit });
            if (usage.working_set == null or usage.private_commit == null or (app.monitor.gpu_available and app.monitor.live.summary.gpu_ms == null)) return error.CountersUnavailable;
            try app.command(.layout_reset);
            try app.openLayer("ui");
        },
        6 => {
            if (app.layers.len != 2 or !std.ascii.eqlIgnoreCase("ui", app.layer.name())) return error.BadProjectLayer;
            try expectStartPage(app);
            try app.command(.layout_code);
        },
        7 => try app.openLayer("src/editor/workspace.zig"),
        8 => {
            if (app.layers.len != 3 or !std.ascii.eqlIgnoreCase("editor", app.layer.name())) return error.BadFileLayer;
            if (app.layer.ws.tabs.items.len != 1 or !std.mem.eql(u8, app.layer.ws.doc().name(), "workspace.zig")) return error.WrongInitialFile;
            try app.command(.layout_graph);
        },
        9 => try key(s, api.VK_LEFT, ctrl),
        10 => {
            if (app.layers.index(app.layer) != 1 or app.layer.frame.preset != .code) return error.BadLayerRestoration;
            try key(s, api.VK_F9, .{});
        },
        11 => {
            if (!app.deck.open or app.deck.n != 3 or app.deck.selection != 1) return error.BadOverview;
            try snapshot(app, s, "layers");
            const projected = app.deck.planes[1].?.transform.project(0.5, 0.5);
            if (app.deck.pick(projected) != 1) return error.BadLayerPicking;
            try key(s, api.VK_SPACE, .{});
        },
        12 => {
            try snapshot(app, s, "front");
            if (@abs(app.deck.angle) > 0.05) return error.BadLayerRotation;
            for (0..app.layers.len) |i| {
                if (app.deck.pick(app.deck.planes[i].?.transform.project(0.5, 0.5)) != i) return error.BadGridPicking;
            }
            try events.wheel(s, app.deck.planes[1].?.transform.project(0.5, 0.5), 120);
            try events.click(s, try events.target(s, .cmd(.rotate_layers)));
        },
        13 => {
            try snapshot(app, s, "side");
            const p = app.deck.planes[0].?.transform.project(0.5, 0.5);
            if (app.deck.selection != 0 or app.deck.angle < 0.67) return error.BadLayerWheel;
            try events.drag(s, p, .{ .x = p.x - 118, .y = p.y }, false);
            if (app.deck.wanted_angle > 0.68 or app.deck.pending != null) return error.BadLayerOrbit;
            try events.click(s, p);
        },
        14 => {
            if (app.layer != app.layers.list[0] or app.layer.frame.preset != .studio or app.deck.open) return error.BadLayerRestoration;
            std.debug.print("Independent layouts, keyboard, wheel, drag and perspective picking OK\n", .{});
            try key(s, api.VK_SHIFT, .{ .shift = true });
            try key(s, api.VK_SHIFT, .{ .shift = true });
            if (app.overlay.mode != .search) return error.BadDoubleShift;
            try events.typeText(s, "render");
            if (app.overlay.count == 0) return error.BadSearch;
        },
        15 => {
            try snapshot(app, s, "search");
            try key(s, api.VK_TAB, .{});
            if (app.overlay.scope != .files) return error.BadScope;
            try key(s, api.VK_ESCAPE, .{});
            try key(s, 'N', ctrl);
            try events.typeText(s, "const _ = \"分层\"");
            if (app.layer.dirtyCount() != 1 or !app.layer.ws.doc().untitled) {
                std.debug.print("Input stage focused {}, overlay {s}, dirty {d}, untitled {}\n", .{ s.focused, @tagName(app.overlay.mode), app.layer.dirtyCount(), app.layer.ws.doc().untitled });
                return error.BadInput;
            }
            try key(s, api.VK_RIGHT, ctrl);
        },
        16 => {
            if (app.layer != app.layers.list[1] or app.layer.dirtyCount() != 0) return error.BadDirtyIsolation;
            try key(s, api.VK_LEFT, ctrl);
        },
        17 => {
            const doc = app.layer.ws.doc();
            if (!doc.untitled or !doc.dirty() or !std.mem.eql(u8, doc.content.items, "const _ = \"分层\"")) return error.BadDraftRestoration;
            while (doc.history_pos != 0) try doc.undo(false);
            if (doc.dirty()) return error.UndoNotClean;
            try key(s, 'W', ctrl);
            try app.command(.layout_reset);
            app.selectItem(.graph);
            app.selectItem(.doc(0));
            try key(s, 'N', ctrl_alt);
        },
        18 => {
            if (app.layers.len != 4 or app.layer.ordinal == 0 or !std.mem.eql(u8, app.layer.ws.folders.key, app.layers.list[0].ws.folders.key)) return error.BadSibling;
            try expectStartPage(app);
            app.layer.session.workspace = statePath("/test-sibling.json");
            try app.command(.layout_graph);
            try app.command(.layout_save);
            try app.command(.layout_code);
            try app.command(.layout_load);
            if (app.layer.frame.preset != .graph or app.layers.list[0].frame.preset != .studio) return error.BadSavedLayout;
            try key(s, 'W', ctrl_alt);
        },
        19 => {
            if (app.layers.len != 3 or app.layer != app.layers.list[2]) return error.BadLayerClose;
            try key(s, api.VK_RIGHT, ctrl);
        },
        20 => {
            if (app.layer != app.layers.list[0]) return error.BadNextLayer;
            std.debug.print("Search, UTF-8 drafts, undo, saved layouts and sibling layers OK\n", .{});
            const graph = try events.tab(s, .graph);
            try events.drag(s, graph, .{ .x = app.layer.frame.bounds(.root).width + 43, .y = 182 }, false);
            if (app.layer.frame.dock.n_floating != 1) return error.FailedDetach;
        },
        21 => {
            const tool = try floatingGraph(app);
            if (tool.renderer.stats.frames == 0 or tool.window.owner != s.window or tool.window.hwnd == s.window.hwnd) return error.BadToolWindow;
            try snapshot(app, tool, "detached");
            try key(tool, api.VK_RIGHT, ctrl);
        },
        22 => {
            if (app.layer != app.layers.list[1] or app.layer.frame.dock.n_floating != 0) return error.FloatingLeak;
            for (app.desk.tools) |t| if (t != null) return error.FloatingLeak;
            try key(s, api.VK_LEFT, ctrl);
        },
        23 => {
            const tool = try floatingGraph(app);
            try events.send(tool, .close_requested);
            if (app.layer.frame.dock.n_floating != 0) return error.FailedRejoin;
        },
        24 => {
            for (app.desk.tools) |t| if (t != null) return error.FloatingLeak;
            if (!app.layer.frame.dock.isActive(.graph)) return error.LostTool;
            std.debug.print("Detached native tool, layer isolation, return and re-dock OK\n", .{});
            const dock = &app.layer.frame.dock;
            const id = dock.find(.browser).?;
            try events.click(s, try events.target(s, .{ .status = .cache }));
            if (!dock.isActive(.cache)) return error.MissingCacheTab;
            app.selectItem(.output);
            app.selectItem(.browser);
            const before_fold = dock.visibleCount(id);
            if (dock.find(.cache) != id or !dock.visible(.cache)) return error.MissingCacheTab;
            try key(s, 'B', ctrl);
            if (!dock.nodes[id].collapsed) return error.BadDrawerFold;
            try key(s, 'J', ctrl);
            if (dock.nodes[id].collapsed or dock.visibleCount(id) != before_fold or !dock.isActive(.output)) return error.BadDrawerRestore;
            try key(s, api.VK_F10, .{});
        },
        25 => {
            try events.click(s, try events.target(s, .cmd(.pause_metrics)));
            if (app.monitor.held == null) return error.BadPause;
            try events.click(s, try events.target(s, .cmd(.reset_metrics)));
            if (app.monitor.held != null) return error.BadReset;
            try app.command(.layout_reset);
            app.selectItem(.graph);
        },
        26 => {
            // Force a second viewport over the right-hand side, then drag
            // its tab back into the main document strip using screen space.
            wait_start = now;
            try events.drag(s, try events.tab(s, .graph), .{ .x = 1100, .y = 325 }, true);
        },
        27 => {
            const tool = try floatingGraph(app);
            const destination = try events.tab(s, .doc(0));
            // A foreground app can cover the strip. Raise only the test
            // window for the synchronous drag, without taking keyboard focus.
            const covered = api.WindowFromPoint(s.screenPoint(destination)) != s.window.hwnd;
            if (covered) try s.window.setTopmost(true);
            defer if (covered) s.window.setTopmost(false) catch {};
            if (api.WindowFromPoint(s.screenPoint(destination)) != s.window.hwnd) {
                if (now - wait_start > 5) return error.MainWindowOccluded;
                next = now + 0.15;
                return;
            }
            const p = tool.logical(s.screenPoint(destination));
            try events.drag(tool, try events.tab(tool, .graph), p, false);
            const dock = &app.layer.frame.dock;
            if (dock.n_floating != 0 or dock.find(.graph) != dock.find(.doc(0))) {
                std.debug.print("Cross-window drop {any} -> {any}, floating {d}, graph {any}, doc {any}\n", .{ p, destination, dock.n_floating, dock.find(.graph), dock.find(.doc(0)) });
                return error.BadCrossWindowDrop;
            }
            try app.command(.layout_reset);
            try resize(s, 510, 380);
        },
        28 => {
            if (!compact_hover) {
                try resting(app, s);
                try snapshot(app, s, "compact-rest");
                compact_hover = true;
                title_started = app.time();
            }
            // During a resize the OS can send a leave event. Like the full
            // title test, wait for the menu face to become interactive.
            if (app.chrome.roll.progress != 1) {
                if (now - title_started > 12) return error.TitleTimeout;
                try events.move(s, .{ .x = 160, .y = 20 });
                next = app.time() + 0.04;
                return;
            }
            try checkTitle(app, s);
            if (app.layer.frame.bounds(.root).width > 530) return error.BadWindowResize;
            try snapshot(app, s, "compact");
            try events.click(s, try events.target(s, .cmd(.main_menu)));
            if (app.overlay.mode != .main) return error.NoCompactMenu;
            try key(s, api.VK_ESCAPE, .{});
            try events.send(s, .pointer_left);
            try key(s, api.VK_F9, .{});
        },
        29 => {
            try snapshot(app, s, "compact-deck");
            if (!app.deck.open or app.deck.n != 3) return error.BadCompactOverview;
            try key(s, api.VK_ESCAPE, .{});
            try resize(s, 1360, 854);
        },
        30 => {
            if (app.deck.open or app.layer != app.layers.list[0]) return error.BadCancel;
            std.debug.print("Drawer, telemetry control, cross-window drop and compact menus OK\n", .{});
            try app.openLayer("layouts/main.zss");
        },
        31 => try app.openLayer("src/workbench/layout/deck.zig"),
        32 => try app.openLayer("ui/src/shaders/plane.zig"),
        33 => try app.openLayer("ui/src/components/dock.zig"),
        34 => try app.openLayer("src/testing/frame_capture.zig"),
        35 => {
            if (app.layers.len != 8) return error.LayerStorage;
            if (app.openLayer("ui")) |_| return error.LayerOverflow else |err| if (err != error.LayerLimit) return err;
            try key(s, api.VK_F9, .{});
            try key(s, api.VK_SPACE, .{});
        },
        36 => {
            if (app.deck.n != 8 or @abs(app.deck.angle) > 0.06) return error.BadFullGrid;
            for (0..8) |i| {
                if (app.deck.pick(app.deck.planes[i].?.transform.project(0.5, 0.5)) != i) return error.BadFullPicking;
            }
            try snapshot(app, s, "grid");
            const current = app.layer;
            try key(s, '3', .{});
            try key(s, 'W', ctrl_alt);
            if (app.layers.len != 7 or app.layer != current or !app.deck.open or app.deck.selection != 2) return error.BadCloseSelection;
            try events.typeText(s, "ignore");
            if (app.layer.dirtyCount() != 0) return error.LeakedInput;
        },
        37 => {
            if (app.deck.n != 7 or app.desk.primary.planes.?.images[2] != null) return error.StalePreview;
            try key(s, '1', .{});
            try key(s, api.VK_RETURN, .{});
        },
        38 => {
            if (app.layer != app.layers.list[0] or app.deck.open) return error.BadGridReturn;
            app.layer.view.reduced = true;
            try key(s, 'N', ctrl_alt);
        },
        39 => {
            if (app.layer.slot != 2 or app.deck.flight != null) return error.BadSlotReuse;
            try key(s, api.VK_F9, .{});
        },

        40 => {
            if (app.deck.n != 8 or app.desk.primary.planes.?.images[2] == null) return error.MissingPreview;
            try key(s, api.VK_SPACE, .{});
        },
        41 => {
            if (app.deck.angle < 0.7 or !app.deck.open) return error.ReducedMotion;
            try key(s, api.VK_ESCAPE, .{});
        },
        42 => {
            if (app.deck.flight != null or app.deck.open) return error.BadReducedExit;
            std.debug.print("Eight-layer grid, capacity, slot reuse, selective close and reduced motion OK\n", .{});
            try resize(s, 1277, 540);
        },
        43 => {
            const w = app.layer.frame.bounds(.title).width;
            if (w < 1276 or w >= 1278) return error.BadNarrowBoundary;
            try resting(app, s);
            try snapshot(app, s, "memory-only");
            try resize(s, 1278, 540);
        },
        44 => {
            const w = app.layer.frame.bounds(.title).width;
            if (w < 1278 or w > 1279) return error.BadWideBoundary;
            try resting(app, s);
            try snapshot(app, s, "equal-plots");
            try resize(s, 1360, 854);
            app.layer.view.reduced = false;
        },
        45 => {
            frame_start = s.renderer.stats.frames;
            measured_from = now;
            app.desk.startAnimation(now, 2);
        },
        46 => {
            const elapsed = now - measured_from;
            const frames = s.renderer.stats.frames - frame_start;
            std.debug.print("Vulkan {s}, {d} x {d}, {d} presents in {d:.3}s = {d:.1} FPS, UI {d:.2} ms\n", .{
                s.renderer.presenter.swapchain.modeName(), app.monitor.live.resolution[0], app.monitor.live.resolution[1], frames, elapsed, ui.f(frames) / elapsed, app.monitor.live.summary.ui_ms,
            });
            if (frames < 2 or elapsed <= 0) return error.NoFrames;

            try key(s, 'P', .{ .shift = true, .control = true });
            if (app.overlay.mode != .commands) return error.NoKeyboardCommands;
            try events.typeText(s, "performance");
            const entry = app.overlay.current() orelse return error.MissingCommand;
            if (!entry.same(.cmd(.performance))) return error.IncorrectCommand;
            try key(s, api.VK_RETURN, .{});
            if (!app.layer.frame.dock.isActive(.performance)) return error.CommandNotExecuted;
            app.desk.startAnimation(now, 1.6);
        },
        47 => {
            if (!terminal_only) {
                try snapshot(app, s, "performance");
                std.debug.print("Keyboard commands and responsive telemetry OK\n", .{});
            }
            try app.command(.layout_reset);
            try WorkspaceActions.add(app, &.{ "ui", "layouts" });
            try app.command(.collapse);
            try std.Io.Dir.cwd().createDirPath(app.layer.ws.io, statePath(""));
            try WorkspaceActions.save(app, app.layer, test_workspace);
        },
        48 => {
            const ws = &app.layer.ws;
            if (ws.folders.paths.len != 3 or ws.folders.dirty or app.layer.browser.total != 3) return error.BadWorkspaceFolders;
            try snapshot(app, s, "workspace");
            try key(s, 'P', ctrl);
            const target = "ui\\src\\root.zig";
            try events.typeText(s, target);
            // Fuzzy matches include nested root.zig files. Enter must open the exact path.
            if (app.overlay.current() == null) return error.BadMultiRootQuickSearch;
            try key(s, api.VK_RETURN, .{});
            if (!std.mem.eql(u8, ws.relative(ws.doc().path), target)) return error.BadMultiRootQuickSearch;
            if (ws.folders.owner(ws.doc().path) != 1) return error.WrongWorkspaceRoot;
            try key(s, api.VK_OEM_3, ctrl);
            wait_start = now;
        },
        49 => {
            if (!try awaitText(app, "PS ")) return;
            const ws = &app.layer.ws;
            if (s.focused and app.layer.terminal.current().?.screen.cursor_visible)
                try events.checkInputCaret(s, app.layer.frame.body(.terminal));
            if (!std.ascii.eqlIgnoreCase(app.layer.terminal.current().?.cwd, ws.folders.paths[1])) return error.BadTerminalCwd;
            try events.typeText(s, "Write-Output ('Zide ' + (6 * 7))");
            try key(s, api.VK_RETURN, .{});
            wait_start = now;
        },
        50 => {
            if (!try awaitText(app, "Zide 42")) return;
            if (app.layer.ws.doc().dirty()) return error.TerminalLeakedInput;
            try openSample(app);
            try app.command(.new_cmd);
            wait_start = now;
        },
        51 => {
            if (!try awaitText(app, ">")) return;
            const terms = &app.layer.terminal.sessions;
            if (terms.list.items.len != 2 or terms.active != 1 or !std.ascii.eqlIgnoreCase(terms.current().?.cwd, app.layer.ws.folders.paths[0])) return error.BadTerminalList;
            try events.typeText(s, "echo Zide %OS%");
            try key(s, api.VK_RETURN, .{});
            wait_start = now;
        },
        52 => {
            if (!try awaitText(app, "Zide Windows_NT")) return;
            try events.click(s, try events.target(s, .{ .terminal = .{ .choose = 0 } }));
            if (app.layer.terminal.sessions.active != 0 or !try awaitText(app, "Zide 42")) return error.TerminalStateLost;
            try key(s, api.VK_DOWN, .{ .alt = true });
            if (app.layer.terminal.sessions.active != 1) return error.BadTerminalKeyboard;
            try key(s, api.VK_UP, .{ .alt = true });
        },
        53 => {
            try snapshot(app, s, "terminal");
            try key(s, '5', .{ .control = true, .shift = true });
        },
        54 => {
            const panel = &app.layer.terminal;
            if (panel.visible != 2) return error.TerminalSplit;
            try events.click(s, try events.target(s, .{ .terminal = .{ .pane = 1 } }));
            if (panel.sessions.active != 1) return error.TerminalFocus;
            var divider = try events.target(s, .{ .terminal = .divider });
            divider.y += 5;
            try events.drag(s, divider, .{ .x = divider.x, .y = divider.y - 12 }, false);
            var rail = try events.target(s, .{ .terminal = .rail });
            rail.x -= 5;
            rail.y -= 23; // Avoid the junction with the horizontal divider.
            const width = panel.rail.width;
            try events.drag(s, rail, .{ .x = rail.x - 16, .y = rail.y }, false);
            if (@abs(panel.rail_width - width - 16) > 1) return error.BadTerminalRail;
        },
        55 => {
            if (app.layer.terminal.ratio >= 0.49) return error.BadTerminalDivider;
            try snapshot(app, s, "terminal-split");
            try key(s, api.VK_LEFT, ctrl);
        },
        56 => {
            if (app.layer.terminal.current() != null) return error.CrossLayerTerminal;
            try key(s, api.VK_RIGHT, ctrl);
        },
        57 => {
            const panel = &app.layer.terminal;
            if (panel.sessions.list.items.len != 2 or panel.sessions.active != 1) return error.LostTerminal;
            try app.command(.close_terminal);
            if (panel.sessions.active != 0 or panel.sessions.partner != null or panel.sessions.current().?.exit_code != null) return error.BadTerminalClose;
            try key(s, 'W', ctrl_alt);
        },
        58 => {
            if (app.layers.len != (if (terminal_only) @as(usize, 1) else 7)) return error.BadCloseWithTerminal;
            try app.openLayer(test_workspace);
        },
        59 => {
            if (app.layer.ws.folders.paths.len != 3 or !std.mem.eql(u8, app.layer.name(), "studio")) return error.BadWorkspaceReopen;
            try expectStartPage(app);
            std.debug.print("Workspace add, save, search, reopen, two native shells, switching, split and cleanup OK\n", .{});
            // Keep the saved view collection out of the initial workspace
            // setup on the following run of the smoke suite.
            app.layer.session.workspace = statePath("/test-views.json");
            try key(s, 'N', ctrl);
            try events.typeText(s, view_draft);
            try resize(s, 510, 380);
        },
        60 => {
            if (app.layer.views.len != 3 or app.layer.views.current != 0) return error.InitialViews;
            app.layer.browser.thumbnail_percent = 140;
            try events.click(s, try events.target(s, .{ .view = 1 }));
        },
        61 => {
            const layer = app.layer;
            if (layer.browser.thumbnail_percent != 100) return error.ThumbnailSizeLeakedBetweenViews;
            if (layer.views.current != 1 or layer.frame.dock.zoom != null or !layer.frame.dock.visible(.outline) or !layer.frame.dock.isActive(.doc(layer.ws.active))) return error.SmallCodeView;
            if (!std.mem.eql(u8, layer.ws.doc().content.items, view_draft)) return error.MissingViewDraft;
            try events.typeText(s, view_edit);
            // Remove an unrelated tab while the other views are hidden.
            try key(s, 'N', ctrl);
            try key(s, 'W', ctrl);
            try key(s, api.VK_DOWN, ctrl);
            wait_start = now;
        },
        62 => {
            if (!try awaitText(app, "PS ")) return;
            const layer = app.layer;
            if (layer.views.current != 2 or layer.terminal.count() != 1 or !layer.frame.dock.isActive(.terminal)) return error.SmallTerminalView;
            try events.typeText(s, "Write-Output ('Views ' + 3)");
            try key(s, api.VK_RETURN, .{});
            wait_start = now;
        },
        63 => {
            if (!try awaitText(app, "Views 3")) return;
            if (app.layer.terminal.rail.width != 0) return error.SingleShellRail;
            try snapshot(app, s, "small-terminal");
            try app.command(.new_cmd);
            wait_start = now;
        },
        64 => {
            if (!try awaitText(app, ">")) return;
            if (app.layer.terminal.rail.width != 40) return error.CompactShellRail;
            try events.click(s, try events.target(s, .{ .terminal = .{ .choose = 0 } }));
            if (app.layer.terminal.sessions.active != 0) return error.CompactShellSwitch;
        },
        65 => {
            try snapshot(app, s, "small-sessions");
            try key(s, api.VK_DOWN, .{ .alt = true });
            try app.command(.close_terminal);
            try key(s, api.VK_UP, ctrl);
        },
        66 => {
            const layer = app.layer;
            if (layer.views.current != 1 or !std.mem.eql(u8, layer.ws.doc().content.items, view_draft ++ view_edit)) return error.MissingViewEdit;
            try snapshot(app, s, "small-code");
            try key(s, 'V', ctrl_alt);
        },
        67 => {
            if (app.layer.views.len != 4 or app.layer.views.current != 3 or app.layer.frame.preset != .editing or app.layer.frame.dock.zoom != null) return error.FailedViewClone;
            try app.command(.rename_view);
            try events.typeText(s, "调试");
            try key(s, api.VK_RETURN, .{});
            try app.command(.layout_graph);
            app.layer.browser.thumbnail_percent = 80;
            try app.command(.layout_save);
            try key(s, 'X', ctrl_alt);
        },
        68 => {
            const layer = app.layer;
            if (layer.views.len != 3 or layer.views.current != 2 or layer.terminal.count() != 1 or !try awaitText(app, "Views 3")) return error.ViewCloseLostShell;
            try app.command(.layout_load);
            if (layer.browser.thumbnail_percent != 80 or layer.views.pages[0].browser.thumbnail_percent != 140) return error.LostThumbnailLayout;
            if (layer.views.len != 4 or layer.views.current != 3 or !std.mem.eql(u8, layer.views.active().name(), "调试") or layer.frame.preset != .graph) return error.FailedViewRestore;
            try key(s, '2', ctrl_alt);
        },
        69 => {
            const layer = app.layer;
            const d = layer.ws.doc();
            if (layer.views.current != 1 or layer.frame.preset != .editing or layer.frame.dock.zoom != null or !d.dirty() or !std.mem.eql(u8, d.content.items, view_draft ++ view_edit)) return error.ViewRestoreLostDraft;
            while (d.dirty() and d.history_pos > 0) try d.undo(false);
            if (d.dirty()) return error.ViewRestoreLostUndo;
            try key(s, 'W', ctrl);
            try events.wheel(s, try events.target(s, .{ .view = 1 }), 120);
        },
        70 => {
            if (app.layer.views.current != 0 or app.layer.terminal.count() != 1) return error.ViewWheel;
            if (app.layer.browser.thumbnail_percent != 140) return error.ThumbnailSizeNotRestored;
            try resize(s, 1360, 854);
        },
        71 => {
            const d = &app.layer.frame.dock;
            if (!d.isActive(.browser) or !d.isActive(.outline) or d.isActive(.graph)) return error.BadDefaultWorkbench;
            try snapshot(app, s, "view-workbench");
            try key(s, api.VK_DOWN, ctrl);
        },
        72 => {
            const d = &app.layer.frame.dock;
            if (!d.isActive(.doc(app.layer.ws.active)) or !d.isActive(.outline) or d.visible(.browser) or d.zoom != null) return error.BadDefaultCode;
            try snapshot(app, s, "view-code");
            try key(s, api.VK_DOWN, ctrl);
        },
        73 => {
            const d = &app.layer.frame.dock;
            if (!d.isActive(.terminal) or d.isActive(.doc(app.layer.ws.active)) or d.visibleCount(d.find(.terminal).?) != 1) return error.BadDefaultTerminal;
            try snapshot(app, s, "view-terminal");
            try key(s, 'X', ctrl_alt);
        },
        74 => {
            const views = &app.layer.views;
            if (views.len != 3 or views.current != 2 or !std.mem.eql(u8, views.active().name(), "调试")) return error.CannotCloseDefaultView;
            std.debug.print("Compact multi-view navigation, shared draft, undo, shell, clone, rename, close and layout restore OK\n", .{});
            try app.command(.quit);
        },
        else => return error.TestDidNotExit,
    }
    stage += 1;
    next = app.time() + @as(f32, switch (stage) {
        1 => 0.87,
        46 => 1.60,
        47 => 1.25,
        6, 8, 10...14, 16...24, 27, 29, 30, 36, 38, 56...59 => 0.51,
        else => 0.21,
    });
    app.desk.startAnimation(app.time(), 0.36);
    app.desk.invalidate();
}

/// Inspect the actual clipped draw commands, including commands behind a
/// modal. The rounded tab rail extends a few pixels into its clip boundary.
fn checkSurfaces(app: *App, s: *App.Surface, theme: ui.Theme) !void {
    if (app.theme != theme or s.list.theme != theme or s.renderer.theme != theme) return error.StaleTheme;
    if (s.renderer.mica_pipeline == null) return error.MissingMicaSurface;
    const frame = &app.layer.frame;
    var title = false;
    var bottom = false;
    var tab_bar = false;
    var solid_panel = false;
    for (s.list.commands.items) |cmd| {
        if (cmd.paint != .rectangle) continue;
        const fill = cmd.paint.rectangle;
        const visible = cmd.bounds.intersect(cmd.clip);
        if (fill.material == .flat and fill.color[3] == 1 and visible.height > 80) solid_panel = true;
        if (fill.material != .mica_alt and fill.material != .mica) continue;
        if (fill.color[3] != 1) return error.TransparentMica;
        if (s.group == null and std.meta.eql(visible, frame.bounds(.title))) {
            title = true;
        } else if (s.group == null and std.meta.eql(visible, frame.bounds(.bottom))) {
            bottom = true;
        } else {
            for (frame.dock.nodes, 0..) |node, i| {
                if (node.kind != .tabs or node.bounds.empty()) continue;
                if (s.group) |id| {
                    if (id != i) continue;
                } else if (node.floating != null) continue;
                const strip = frame.dock.regions(@intCast(i), frame.tab_height).strip;
                if (visible.y >= strip.y - 0.01 and ui.bottom(visible) <= ui.bottom(strip) + 0.01 and
                    visible.x >= strip.x - 0.01 and ui.right(visible) <= ui.right(strip) + 0.01)
                {
                    tab_bar = true;
                    break;
                }
            } else {
                if (s.group) |id| std.debug.print("Unexpected Mica: rendered {any}, strip {any}, bounds {any}\n", .{ visible, frame.dock.regions(id, frame.tab_height).strip, frame.dock.nodes[id].bounds });
                return error.MicaInsidePanel;
            }
        }
    }
    if (s.group) |id| {
        if (frame.dock.nodes[id].bounds.y != 0 or s.window.title_height != 0) return error.DuplicateToolCaption;
    } else if (!title or !bottom) return error.MissingWindowBars;
    if (!tab_bar or !solid_panel) return error.MissingPanelSurfaces;
}

fn checkPopup(app: *App, s: *App.Surface, name: []const u8) !void {
    const renderer = s.renderer;
    var popup_count: usize = 0;
    var text_above = false;
    for (s.list.commands.items, 0..) |cmd, i| {
        if (cmd.paint == .rectangle and cmd.paint.rectangle.material == .popup) {
            if (cmd.paint.rectangle.color[3] != 1) return error.TransparentPopup;
            if (i < renderer.overlay_start or renderer.defocus <= 0.045 or !std.meta.eql(cmd.bounds, app.overlay.bounds)) return error.BadMicaOrder;
            popup_count += 1;
        }
        if (cmd.paint == .text and popup_count != 0) text_above = true;
    }
    if (popup_count != 1 or !text_above) {
        std.debug.print("{s} focused {}, overlay {s}, popups {d}, text {}\n", .{ name, s.focused, @tagName(app.overlay.mode), popup_count, text_above });
        return error.BadMicaComposition;
    }
    try snapshot(app, s, name);
}

fn reloadPreferences(app: *App) !void {
    const Prefs = @import("workbench/preferences/store.zig");
    const saved = try Prefs.read(app.process.io, app.allocator, app.layers.storage.dir(.config).?, null);
    saved.apply(app);
}

fn dragNearDivider(app: *App, s: *App.Surface, id: ui.Dock.Id) !void {
    const dock = &app.layer.frame.dock;
    const n = &dock.nodes[id];
    const r = n.grip;
    const horizontal = n.kind.split.axis == .horizontal;
    const start: ui.Point = if (horizontal)
        .{ .x = ui.cx(r) + 5, .y = ui.cy(r) }
    else
        .{ .x = ui.cx(r), .y = ui.cy(r) + 5 };
    const hit = s.controls.hit(start) orelse return error.MissingDivider;
    if (r.contains(start) or !hit.action.same(.{ .dock = .{ .divider = id } })) return error.NarrowDivider;
    const end: ui.Point = .{ .x = start.x - 24, .y = start.y - 24 };
    try events.drag(s, start, end, false);
    const span = if (horizontal) n.bounds.width - r.width else n.bounds.height - r.height;
    const before = if (horizontal) r.x - n.bounds.x else r.y - n.bounds.y;
    if (@abs(span * n.kind.split.ratio - (before - 24)) > 1.25) return error.DividerJumped;
}

var settings_stage: usize = 0;
fn menuCommand(app: *App, s: *App.Surface, cmd: ui.Command) !void {
    const menu = &app.overlay.toolbar;
    if (!menu.isOpen()) return error.MenuClosed;
    for (menu.pages[0].items, 0..) |item, i| {
        if (item.cmd == cmd) return events.click(s, try events.target(s, .{ .toolbar = .{ .row = .{ .level = 0, .index = i } } }));
    }
    return error.NoMenuCommand;
}

fn fontChoice(s: *App.Surface, choice: ui.Typography.Change) !void {
    const field: @import("workbench/preferences/selector.zig").Field = switch (choice) {
        .interface => .ui_font,
        .editor => .editor_font,
        .size => .ui_size,
    };
    const index: usize = switch (choice) {
        .interface => |v| @backingInt(v),
        .editor => |v| @backingInt(v),
        .size => |v| v - ui.Typography.minimum,
    };
    try events.click(s, try events.target(s, .{ .setting_select = field }));
    try events.key(s, api.VK_HOME, .{});
    for (0..index) |_| try events.key(s, api.VK_DOWN, .{});
    try events.key(s, api.VK_RETURN, .{});
}

fn checkEditorScale(app: *App, s: *App.Surface, size: u8) !void {
    const view = &app.layer.view;
    const doc = app.layer.ws.doc();
    const dpi = ui.f(s.window.dpi()) / 96;
    const expected = view.font_size * dpi;
    if (app.typography.size != size or view.font_size != 15 or @abs(s.scale - s.window.logicalScale()) > 0.001) return error.FontPreference;
    if (@abs(view.cell * s.scale - expected * 0.59) > 0.01) return error.WrongColumnSize;
    for (s.list.commands.items) |cmd| {
        if (cmd.paint != .text or cmd.paint.text.face != .editor or cmd.paint.text.right) continue;
        if (@abs(cmd.paint.text.size * s.scale - expected) > 0.01) return error.WrongGlyphSize;
        break;
    } else return error.MissingEditorText;
    const origin = view.content();
    const point = ui.Point{ .x = origin.x + 4 * view.cell, .y = origin.y + 10 + view.line_height * 1.5 };
    try events.click(s, point);
    const loc = doc.location();
    if (loc.row != 1 or loc.col != 4) return error.FontHitMismatch;
}

fn hasText(s: *const App.Surface, expected: []const u8) bool {
    for (s.list.commands.items) |draw| {
        if (draw.paint == .text and std.mem.eql(u8, draw.paint.text.value, expected)) return true;
    }
    return false;
}

fn hasKeycaps(s: *const App.Surface, expected: []const []const u8) bool {
    const list = s.list.commands.items;
    for (list, 0..) |cmd, i| {
        if (cmd.paint != .rectangle or cmd.paint.rectangle.material != .keycap) continue;
        if (list.len - i < 2 * expected.len) return false;
        for (expected, 0..) |label, n| {
            const cap = list[i + n * 2];
            const legend = list[i + n * 2 + 1].paint;
            if (cap.paint != .rectangle or cap.paint.rectangle.material != .keycap or cap.bounds.y != cmd.bounds.y) break;
            if (legend != .text or !std.mem.eql(u8, legend.text.value, label)) break;
        } else return true;
    }
    return false;
}

fn expectHeld(s: *App.Surface, action: ui.Action, held: usize) !void {
    const bounds = (s.controls.hit(try events.target(s, action)) orelse return error.NoSuchControl).bounds;
    var count: usize = 0;
    for (s.list.commands.items) |cmd| {
        if (cmd.paint != .rectangle or cmd.paint.rectangle.material != .keycap) continue;
        if (!bounds.contains(.{ .x = ui.cx(cmd.bounds), .y = ui.cy(cmd.bounds) })) continue;
        if (cmd.paint.rectangle.detail[1] != @as(f32, if (count < held) 1 else 0)) return error.UnexpectedKeyTravel;
        count += 1;
    }
    if (count != held + 1) return error.MissingKeycap;
}

fn exerciseSettings(app: *App, s: *App.Surface) !bool {
    const Keymap = @import("workbench/commands/keymap.zig");
    const quick = comptime Keymap.indexOf(.quick_open).?;
    const record = ui.Action{ .shortcut = .{ .index = quick, .op = .record } };
    const chord = events.Keys{ .control = true, .shift = true };
    const p = &app.layer.settings.panel;
    const m = &app.layer.frame.dock;
    const assets = m.find(.browser).?;
    const graph = m.find(.graph).?;
    const editor = m.find(.settings).?;
    const center = ui.Point{ .x = ui.cx(p.viewport), .y = ui.cy(p.viewport) };
    switch (settings_stage) {
        0 => {
            try checkSurfaces(app, s, .light);
            try snapshot(app, s, "mica-settings-light");
            try events.click(s, try events.target(s, .cmd(.menu_search_off)));
            app.menu_search = .auto;
            try reloadPreferences(app);
            if (app.menu_search != .off) return error.SettingNotPersistent;
            try app.command(.panel_menu);
            if (app.overlay.toolbar.options.show_search) return error.SearchNotHidden;
            try key(s, api.VK_ESCAPE, .{});
            try app.command(.menu_search_auto);
            try events.click(s, try events.target(s, .{ .setting = .{ .category = 1 } }));
        },
        1 => {
            if (p.active != 1 or p.scroll <= 0 or p.matches != Settings.entry_count) return error.CategoryNotLinked;
            // The font slider belongs to Text Editor and can be below the
            // fold when the appearance section is expanded.
            const track = app.layer.settings.font_track;
            const start = try events.target(s, .font_size);
            try events.drag(s, start, .{ .x = ui.right(track) + 34, .y = start.y }, false);
            if (app.layer.view.font_size != 26 or app.layer.settings.font_origin != null) return error.SliderDragFailed;
            try key(s, api.VK_HOME, .{});
            try key(s, api.VK_RIGHT, .{});
            if (app.layer.view.font_size != 12) return error.SliderKeyFailed;
            try reloadPreferences(app);
            if (app.layer.view.font_size != 12) return error.SliderNotSaved;
            try events.click(s, try events.target(s, .cmd(.reset_font)));
            if (app.layer.view.font_size != 15) return error.SliderResetFailed;
            // Verify the text editor controls after navigating to that category.
            _ = try events.target(s, .cmd(.code_colors));
            _ = try events.target(s, .cmd(.language_paths));
            const minimap = try events.target(s, .cmd(.minimap));
            const enabled = app.layer.view.minimap;
            try events.click(s, minimap);
            if (app.layer.view.minimap == enabled) return error.ToggleFailed;
            try events.click(s, minimap);
            if (app.layer.view.minimap != enabled) return error.ToggleFailed;
            std.debug.print("Settings toggle, slider drag, keyboard and persistence OK\n", .{});
            for (0..ui.index(p.limit / 520) + 1) |_| try events.wheel(s, center, -1200);
        },
        2 => {
            if (p.active != Settings.shortcuts_index or p.scroll != p.limit) return error.ScrollNotTracked;
            try snapshot(app, s, "settings-scrolled");
            try events.drag(s, try events.target(s, .{ .setting = .thumb }), .{ .x = ui.cx(p.track), .y = p.track.y }, false);
            if (p.scroll != 0) return error.ScrollbarDidNotReturn;
            try key(s, 'F', ctrl);
            const before = app.layer.ws.doc().text().len;
            try events.typeText(s, "代码字号");
            if (app.layer.ws.doc().text().len != before) return error.EditedBehindPanel;
        },
        3 => {
            if (p.matches != 1 or p.active != 1 or !p.thumb.empty()) return error.SettingsFilter;
            try snapshot(app, s, "settings-filtered");
            try events.click(s, try events.target(s, .{ .setting = .clear }));
            try key(s, api.VK_ESCAPE, .{});
            try events.click(s, try events.target(s, .{ .status = .details }));
            // The entire group starts hidden. Its bounds are assigned by
            // the next layout pass, after this click has selected the tab.
            if (!m.visible(.details) or m.nodes[graph].tabs().current != .details or m.selected != graph) return error.CannotShowDetails;
            app.selectItem(.output);
            app.selectItem(.browser);
            app.selectItem(.graph);
            try events.click(s, try events.target(s, .{ .dock = .{ .menu = assets } }));
        },
        4 => {
            try snapshot(app, s, "tabs-options");
            try menuCommand(app, s, .tabs_left);
        },
        5 => {
            if (m.nodes[assets].tabs().position != .left or m.nodes[editor].tabs().position != .top) return error.WrongDockPosition;
            try events.click(s, try events.target(s, .{ .dock = .{ .menu = graph } }));
        },
        6 => try menuCommand(app, s, .tabs_right),
        7 => {
            try checkSurfaces(app, s, .light);
            try snapshot(app, s, "tabs-sides-light");
            if (m.nodes[graph].tabs().position != .right) return error.BadSideMenu;
            try events.wheel(s, try events.tab(s, .graph), -120);
            if (!m.isActive(.details)) return error.SideWheel;
        },
        8 => {
            // The far right of a 1360 dp window can be off-screen at high DPI.
            // Drag on the left strip where WindowFromPoint can resolve the host.
            const a = try events.tab(s, .output);
            var dest = try events.tab(s, .browser);
            dest.y -= 7;
            const covered = api.WindowFromPoint(s.screenPoint(dest)) != s.window.hwnd;
            if (covered) try s.window.setTopmost(true);
            defer if (covered) s.window.setTopmost(false) catch {};
            if (api.WindowFromPoint(s.screenPoint(dest)) != s.window.hwnd) return error.SideDropOccluded;
            try events.drag(s, a, dest, false);
            if (m.nodes[assets].tabs().slice()[0] != .output) return error.SideOrder;
            app.selectItem(.browser);
            try app.command(.theme_dark);
            app.selectItem(.graph);
        },
        9 => {
            try checkSurfaces(app, s, .dark);
            try snapshot(app, s, "tabs-sides");
            try events.click(s, try events.target(s, .{ .dock = .{ .menu = assets } }));
        },
        10 => {
            try menuCommand(app, s, .tabs_top);
            if (m.nodes[assets].tabs().position != .top) return error.TopMenu;
            try app.command(.theme_light);
            app.selectItem(.settings);
            try resize(s, 481, 395);
        },
        11 => {
            if (!app.settingsFocused() or p.viewport.width >= 480) return error.CompactSettings;
            try snapshot(app, s, "settings-small");
            try resize(s, 1360, 854);
        },
        12 => try events.click(s, try events.target(s, .{ .setting = .{ .category = 5 } })),
        13 => {
            try events.click(s, try events.target(s, .{ .bar_visible = .left }));
            try events.click(s, try events.target(s, .{ .bar_visible = .right }));
            if (app.layer.frame.status.right) return error.BadRightToggle;
            try events.click(s, try events.target(s, .{ .bar_visible = .right }));
            app.layer.frame.status.place(.graph, .none);
            try events.click(s, try events.target(s, .{ .bar_visible = .bottom }));
        },
        14 => {
            const frame = &app.layer.frame;
            if (!frame.bounds(.bottom).empty() or frame.left_bar.empty() or frame.right_bar.empty()) return error.BadStatusVisibility;
            try snapshot(app, s, "settings-bars");
            try events.click(s, try events.target(s, .{ .bar_visible = .bottom }));
            try events.drag(s, try events.tab(s, .graph), .{ .x = ui.cx(frame.right_bar), .y = ui.cy(frame.right_bar) }, false);
            if (frame.status.position(.graph) != .right or m.find(.graph) != graph) return error.StatusDrop;
            try events.click(s, try events.target(s, .{ .setting = .{ .category = 6 } }));
        },
        15 => {
            const frame = &app.layer.frame;
            try events.drag(s, try events.target(s, .{ .status = .graph }), .{ .x = ui.cx(frame.left_bar), .y = ui.cy(frame.left_bar) }, false);
            if (frame.status.position(.graph) != .left) return error.StatusMove;
            try events.click(s, try events.target(s, .{ .placement = .{ .item = .browser, .place = .left } }));
            try events.click(s, try events.target(s, .{ .placement = .{ .item = .terminal, .place = .left } }));
            try key(s, api.VK_END, ctrl);
            if (p.scroll != p.limit) return error.SettingsEnd;
            // The two last pinned items now precede the shortcut section.
            p.keepVisible(.{ .placement = .settings });
        },
        16 => {
            if (app.layer.frame.status.position(.terminal) != .left) return error.BadPin;
            try events.click(s, try events.target(s, .{ .placement = .{ .item = .performance, .place = .right } }));
            try events.click(s, try events.target(s, .{ .placement = .{ .item = .settings, .place = .right } }));
        },
        17 => {
            const frame = &app.layer.frame;
            const performance = try events.target(s, .{ .status = .performance });
            if (!frame.right_bar.contains(performance)) return error.NoVerticalStatus;
            if (frame.right_bar.width != frame.left_bar.width) return error.ExpandedRail;
            var pulse = false;
            for (s.list.commands.items) |command| {
                if (command.bounds.intersect(s.controls.hit(performance).?.bounds).empty()) continue;
                if (command.paint == .text) return error.UnexpectedVerticalLabel;
                if (command.paint == .icon and command.paint.icon.kind == .pulse) pulse = true;
            }
            if (!pulse) return error.MissingPerformanceIcon;
            try snapshot(app, s, "status-three");
            try events.rightClick(s, performance);
        },
        18 => {
            try snapshot(app, s, "status-menu");
            try menuCommand(app, s, .pin_bottom);
        },
        19 => {
            const frame = &app.layer.frame;
            const counter = try events.target(s, .{ .status = .performance });
            if (!frame.bounds(.bottom).contains(counter)) return error.BadStatusReturn;
            var fps = false;
            var memory = false;
            for (s.list.commands.items) |command| {
                if (command.paint != .text or command.bounds.intersect(s.controls.hit(counter).?.bounds).empty()) continue;
                if (std.mem.endsWith(u8, command.paint.text.value, "FPS")) fps = true;
                if (std.mem.endsWith(u8, command.paint.text.value, "MiB")) memory = true;
            }
            if (!fps or !memory) return error.MissingLiveValues;
            try events.click(s, try events.target(s, .{ .status = .performance }));
            if (!m.isActive(.performance)) return error.StatusActivation;
            app.selectItem(.browser);
            app.selectItem(.settings);
            p.scrollTo(0);
            frame.status = .{};
        },
        20 => {
            try fontChoice(s, .{ .interface = .yahei });
            try fontChoice(s, .{ .editor = .consolas });
            try fontChoice(s, .{ .size = ui.Typography.minimum });
            const expected = app.typography;
            if (expected.fonts.ui != .yahei or expected.fonts.editor != .consolas) return error.FontSelection;
            try (ui.Typography{}).apply(app);
            try reloadPreferences(app);
            if (!std.meta.eql(app.typography, expected) or !std.meta.eql(s.renderer.text.fonts.current, expected.fonts)) return error.FontPersistence;
            app.selectItem(.doc(app.layer.ws.active));
        },
        21 => {
            try checkEditorScale(app, s, ui.Typography.minimum);
            try snapshot(app, s, "type-compact");
            try events.click(s, try events.target(s, .{ .status = .settings }));
        },
        22 => {
            if (!app.settingsFocused()) return error.MissingSettingsFromRail;
            try fontChoice(s, .{ .size = ui.Typography.maximum });
        },
        23 => {
            _ = try events.target(s, .{ .setting_select = .ui_size });
            try snapshot(app, s, "type-large-settings");
            try events.click(s, try events.target(s, .{ .status = .settings }));
        },
        24 => {
            try checkEditorScale(app, s, ui.Typography.maximum);
            try snapshot(app, s, "type-large");
            try key(s, api.VK_OEM_COMMA, ctrl);
        },
        25 => {
            try fontChoice(s, .{ .interface = .system });
            try fontChoice(s, .{ .size = ui.Typography.default_size });
        },
        26 => {
            try fontChoice(s, .{ .editor = .auto });
            if (!std.meta.eql(app.typography, ui.Typography{})) return error.FontReset;
            p.scrollTo(0);
            std.debug.print("Independent UI zoom and document typeface, column hit testing and persistence OK\n", .{});
        },
        27 => {
            try events.click(s, try events.target(s, .cmd(.language_en)));
            if (ui.i18n.language() != .en) return error.NoLanguageChange;
            app.setLanguage(.zh);
            try reloadPreferences(app);
            if (ui.i18n.language() != .en) return error.LanguageNotSaved;
        },
        28 => {
            if (!hasText(s, "Display language") or !hasText(s, "Search settings") or !hasText(s, "Follow focus") or hasText(s, "界面主题")) return error.LanguageNotApplied;
            try snapshot(app, s, "settings-en-light");
            try events.click(s, try events.target(s, .cmd(.theme_dark)));
            try key(s, 'F', ctrl);
            try events.typeText(s, "display language");
        },
        29 => {
            if (p.matches != 1 or !hasText(s, "Display language")) return error.LanguageFilter;
            try events.click(s, try events.target(s, .cmd(.language_zh)));
        },
        30 => {
            if (p.matches != 1 or !hasText(s, "界面语言")) return error.FilterLost;
            try events.click(s, try events.target(s, .cmd(.language_en)));
            try events.click(s, try events.target(s, .{ .setting = .clear }));
            try key(s, api.VK_ESCAPE, .{});
        },
        31 => {
            try snapshot(app, s, "settings-en-dark");
            try app.command(.panel_menu);
        },
        32 => {
            if (!hasText(s, "File Browser")) return error.MenuNotTranslated;
            try snapshot(app, s, "menu-en");
            try events.typeText(s, "visualization");
            const selected = app.overlay.toolbar.current() orelse return error.NoTranslatedMenuMatch;
            if (selected.cmd != .graph) return error.WrongTranslatedMenuMatch;
        },
        33 => {
            try key(s, api.VK_ESCAPE, .{});
            if (app.overlay.mode != .none) try key(s, api.VK_ESCAPE, .{});
            app.selectItem(.doc(app.layer.ws.active));
            try events.send(s, .pointer_left);
        },
        34 => {
            try snapshot(app, s, "studio-en");
            try key(s, api.VK_OEM_COMMA, ctrl);
            p.scrollTo(0);
        },
        35 => {
            try events.click(s, try events.target(s, .cmd(.language_zh)));
            try app.command(.theme_light);
            try reloadPreferences(app);
            if (ui.i18n.language() != .zh) return error.LanguageNotRestored;
            std.debug.print("Global language, English menus, bilingual filters and preferences OK\n", .{});
        },
        36 => {
            m.setTabPosition(assets, .left);
            m.setTabPosition(graph, .right);
            app.selectItem(.browser);
            app.zoom(assets);
        },
        37 => {
            try events.click(s, try events.target(s, .{ .dock = .{ .close_group = assets } }));
            if (m.visibleCount(assets) != 0 or m.zoom != null or !m.visible(.graph)) return error.BadToolGroupClose;
        },
        38 => {
            if (!m.nodes[assets].bounds.empty()) return error.ClosedDrawerTakesSpace;
            try snapshot(app, s, "closed-drawer");
            try events.click(s, try events.target(s, .{ .status = .browser }));
            try events.click(s, try events.target(s, .{ .dock = .{ .menu = graph } }));
        },
        39 => {
            if (m.visibleCount(assets) != 1 or !m.isActive(.browser)) return error.FailedReopen;
            try menuCommand(app, s, .close_group);
            if (m.visibleCount(graph) != 0 or !m.visible(.outline)) return error.BadMenuGroupClose;
            try app.command(.layout_reset);
            try app.command(.settings);
            std.debug.print("Tool group close, zoom release, sidebar recovery and menu action OK\n", .{});
        },
        40 => try dragNearDivider(app, s, m.root),
        41 => {
            try dragNearDivider(app, s, m.nodes[m.root].kind.split.a);
            try app.command(.layout_reset);
            try app.command(.settings);
            p.scrollTo(0);
            app.layer.view.reduced = false;
        },
        42 => try events.move(s, try events.target(s, .{ .setting = .{ .category = 1 } })),
        43 => {
            try snapshot(app, s, "hover-light");
            try app.command(.theme_dark);
            try events.move(s, try events.target(s, .{ .setting = .{ .category = 4 } }));
        },
        44 => {
            try snapshot(app, s, "hover-dark");
            try app.command(.theme_light);
            try app.command(.style_matte);
            try app.command(.panel_menu);
        },
        45 => try events.move(s, try events.target(s, .{ .toolbar = .{ .row = .{ .level = 0, .index = 1 } } })),
        46 => {
            if (s.list.theme != .light or s.list.render_style != .matte) return error.WrongMenuTheme;
            if ((app.overlay.toolbar.current() orelse return error.MissingHover).cmd != .graph) return error.WrongHover;
            try snapshot(app, s, "menu-hover");
            try events.move(s, try events.target(s, .{ .toolbar = .{ .row = .{ .level = 0, .index = 5 } } }));
        },
        47 => {
            if ((app.overlay.toolbar.current() orelse return error.MissingHover).cmd != .explorer) return error.WrongHover;
            try snapshot(app, s, "menu-hover-next");
            try key(s, api.VK_ESCAPE, .{});
            try events.send(s, .pointer_left);
            try app.command(.style_mica);
            std.debug.print("Both live dividers dragged from 5 dp off centre, menu and navigation hover OK\n", .{});
        },
        48 => try events.click(s, try events.target(s, .{ .setting = .{ .category = Settings.shortcuts_index } })),
        49 => {
            if (p.active != Settings.shortcuts_index) return error.ShortcutsNotVisible;
            try snapshot(app, s, "shortcuts-light");
            try events.click(s, try events.target(s, record));
            try key(s, 'S', ctrl);
            if (app.layer.settings.recorder.issue != .conflict or app.layer.settings.conflict != Keymap.indexOf(.save)) return error.BindingConflict;
        },
        50 => {
            const notice = app.overlay.notifications.latest() orelse return error.MissingShortcutNotification;
            if (!app.overlay.notifications.at(0).failed or std.mem.find(u8, notice, sharedText(.save)) == null) return error.WrongShortcutNotification;
            for (s.list.commands.items) |cmd| {
                if (cmd.paint == .text and std.mem.eql(u8, cmd.paint.text.value, notice)) return error.InlineShortcutNotification;
            }
            try snapshot(app, s, "shortcut-conflict");
            try key(s, api.VK_ESCAPE, .{});
            if (app.layer.settings.recorder.recording or app.keymap.get(.quick_open).key != 'P') return error.BindingCancel;
            try events.click(s, try events.target(s, record));
            try key(s, 'K', .{});
            try events.typeText(s, "k");
            if (app.layer.settings.recorder.issue != .reserved or p.search.value().len != 0) return error.RecordedText;
            try key(s, 'K', chord);
            if (app.overlay.mode != .none or app.layer.settings.recorder.recording) return error.ShortcutFiredWhileRecording;
            app.keymap = .{};
            try reloadPreferences(app);
            try key(s, 'P', ctrl);
            if (app.overlay.mode != .none) return error.StaleShortcut;
            try key(s, 'K', chord);
            if (app.overlay.mode != .quick) return error.CustomShortcutNotApplied;
            try key(s, api.VK_ESCAPE, .{});
            try app.command(.file_menu);
        },
        51 => {
            if (!hasKeycaps(s, &.{ "Ctrl", "Shift", "K" }) or hasKeycaps(s, &.{ "Ctrl", "P" })) return error.StaleMenuShortcut;
            try snapshot(app, s, "shortcut-menu");
            try key(s, api.VK_ESCAPE, .{});
            try app.command(.commands);
        },
        52 => {
            if (!hasKeycaps(s, &.{ "Ctrl", "Shift", "K" })) return error.StalePaletteShortcut;
            try events.typeText(s, "ctrl+shift+k");
            if (app.overlay.count != 1 or !app.overlay.results[0].same(.cmd(.quick_open))) return error.StalePaletteSearch;
            try key(s, api.VK_ESCAPE, .{});
            try key(s, 'F', ctrl);
            try events.typeText(s, "Ctrl+Shift+K");
        },
        53 => {
            if (p.matches != 1 or p.active != Settings.shortcuts_index) return error.ShortcutSearch;
            try events.click(s, try events.target(s, .{ .setting = .clear }));
            try app.command(.theme_dark);
            p.jump(Settings.shortcuts_index);
        },
        54 => {
            try snapshot(app, s, "shortcuts-dark");
            try events.click(s, try events.target(s, record));
            try events.keyAction(s, api.VK_CONTROL, ctrl, .press);
            try events.keyAction(s, api.VK_SHIFT, chord, .press);
        },
        55 => {
            try expectHeld(s, record, 2);
            try snapshot(app, s, "shortcut-held");
            try events.keyAction(s, api.VK_SHIFT, ctrl, .release);
        },
        56 => {
            try expectHeld(s, record, 1);
            try events.keyAction(s, api.VK_CONTROL, .{}, .release);
            try key(s, api.VK_ESCAPE, .{});
            try events.click(s, try events.target(s, .{ .shortcut = .{ .index = quick, .op = .clear } }));
            try reloadPreferences(app);
            if (app.keymap.get(.quick_open).key != 0) return error.ShortcutNotCleared;
        },
        57 => {
            try events.click(s, try events.target(s, .{ .shortcut = .{ .index = quick, .op = .reset } }));
            try reloadPreferences(app);
            if (!app.keymap.get(.quick_open).eql(Keymap.entries[quick].default)) return error.ShortcutReset;
            try key(s, 'P', ctrl);
            if (app.overlay.mode != .quick) return error.DefaultShortcutNotRestored;
            try key(s, api.VK_ESCAPE, .{});
            try app.command(.theme_light);
            p.scrollTo(0);
            std.debug.print("Recorded shortcut, conflict, cancel, persistence, menus, filtering, clearing and reset OK\n", .{});
        },
        else => {
            std.debug.print("Status bar visibility, pinning, drag, vertical icon and horizontal live readings OK\n", .{});
            std.debug.print("Docked settings, scroll, search, preferences, vertical tab menus, reorder and wheel OK\n", .{});
            return true;
        },
    }
    settings_stage += 1;
    next = app.time() + 0.29;
    app.desk.startAnimation(app.time(), 0.35);
    app.desk.invalidate();
    return false;
}

fn exerciseMica(app: *App, s: *App.Surface) !void {
    switch (stage) {
        0 => {
            try app.command(.style_mica);
            app.sound.enabled = false;
            try openSample(app);
            app.setLanguage(.zh);
            app.layer.view.reduced = false;
            app.layer.view.font_size = 15;
            app.layer.view.minimap = false;
            try (ui.Typography{}).apply(app);
            try app.command(.theme_dark);
            try app.command(.layout_reset);
            try events.send(s, .pointer_left);
        },
        1 => {
            try checkSurfaces(app, s, .dark);
            try snapshot(app, s, "mica-studio");
            try key(s, api.VK_SHIFT, .{ .shift = true });
            try key(s, api.VK_SHIFT, .{ .shift = true });
            if (app.overlay.mode != .search) return error.BadDoubleShift;
            try events.typeText(s, "render");
        },
        2 => {
            if (app.overlay.count == 0) return error.BadSearch;
            try checkPopup(app, s, "mica-search");
            const b = app.overlay.bounds;
            try events.move(s, .{ .x = ui.right(b) - 8, .y = b.y + 21 });
        },
        3 => {
            try checkPopup(app, s, "mica-results");
            try key(s, api.VK_TAB, .{});
        },
        4 => {
            if (app.overlay.scope != .files) return error.BadScope;
            try checkPopup(app, s, "mica-files");
            try events.click(s, try events.target(s, .{ .search_scope = .symbols }));
            if (app.overlay.scope != .symbols) return error.BadScopeClick;
            try resize(s, 493, 341);
        },
        5 => {
            if (app.overlay.bounds.width > 480) return error.MicaNotResized;
            try checkPopup(app, s, "mica-small");
            try key(s, api.VK_ESCAPE, .{});
            try resize(s, 1100, 730);
            try key(s, 'P', ctrl);
            if (app.overlay.mode != .quick) return error.QuickOpenShortcutIgnored;
            try events.typeText(s, "mica");
        },
        6 => {
            if (app.overlay.mode != .quick) return error.NoQuickOpen;
            try checkPopup(app, s, "mica-quick");
            try key(s, api.VK_ESCAPE, .{});
            try key(s, 'P', .{ .control = true, .shift = true });
            try events.typeText(s, "工作");
        },
        7 => {
            if (app.overlay.mode != .commands) return error.NoKeyboardCommands;
            try checkPopup(app, s, "mica-commands");
            try key(s, api.VK_ESCAPE, .{});
            app.layer.view.reduced = true;
            try key(s, 'G', ctrl);
            try events.typeText(s, "6");
        },
        8 => {
            if (app.overlay.mode != .go_to or s.renderer.motion.hover != 0) return error.BadReducedMotion;
            try checkPopup(app, s, "mica-line");
            try key(s, api.VK_ESCAPE, .{});
            try app.command(.tabs_menu);
        },
        9 => {
            if (app.overlay.mode != .tabs) return error.BadTabs;
            try checkPopup(app, s, "mica-tabs");
            try key(s, api.VK_ESCAPE, .{});
        },
        10 => {
            if (app.overlay.mode != .none or s.renderer.defocus != 0) return error.StaleMica;
            for (s.list.commands.items) |cmd| if (cmd.paint == .rectangle and cmd.paint.rectangle.material == .popup) return error.StaleMica;
            try resize(s, 1360, 854);
            try key(s, api.VK_OEM_COMMA, ctrl);
        },
        11 => {
            if (app.overlay.mode != .none or !app.settingsFocused()) return error.BadSettingsShortcut;
            if (s.renderer.defocus != 0 or app.layer.settings.panel.matches != Settings.entry_count) return error.SettingsNotDocked;
            try snapshot(app, s, "mica-settings-dark");
            try events.click(s, try events.target(s, .cmd(.theme_light)));
            if (app.theme != .light or !app.settingsFocused()) return error.ThemePickerFailed;
            // Re-read the same file used at startup, scoped to the test directory.
            app.theme = .dark;
            try reloadPreferences(app);
            if (app.theme != .light or !app.layer.view.reduced) return error.ThemeNotSaved;
        },
        12 => {
            if (!try exerciseSettings(app, s)) return;
            try key(s, 'W', ctrl);
            try events.send(s, .pointer_left);
            app.layer.view.reduced = false;
        },
        13 => {
            try checkSurfaces(app, s, .light);
            try snapshot(app, s, "mica-light");
            app.layer.view.reduced = true;
            try app.command(.search_all);
            try events.typeText(s, "render");
        },
        14 => {
            try checkPopup(app, s, "mica-light-search");
            try key(s, api.VK_ESCAPE, .{});
            app.selectItem(.graph);
        },
        15 => {
            const graph = try events.tab(s, .graph);
            try events.drag(s, graph, .{ .x = app.layer.frame.bounds(.root).width + 43, .y = 182 }, false);
        },
        16 => {
            const tool = try floatingGraph(app);
            try checkSurfaces(app, tool, .light);
            try snapshot(app, tool, "mica-light-tool");
            try key(s, api.VK_OEM_COMMA, ctrl);
        },
        17 => {
            for (0..Settings.sections.len + 1) |_| try key(s, api.VK_TAB, .{});
            if (!ui.Action.same(.cmd(.theme_dark), s.controls.keyboard)) return error.BadThemeFocus;
            try key(s, api.VK_RETURN, .{});
            if (app.theme != .dark) return error.ThemeKeyFailed;
            app.setLanguage(.en);
        },
        18 => {
            const graph_window = try floatingGraph(app);
            try checkSurfaces(app, graph_window, .dark);
            if (!hasText(graph_window, "Visualization") or !hasText(s, "Display language")) return error.WindowLanguageMismatch;
            try snapshot(app, graph_window, "tool-en");
            app.setLanguage(.zh);
            try key(s, api.VK_RIGHT, .{});
            if (app.theme != .light) return error.ThemeArrowFailed;
            try key(s, api.VK_ESCAPE, .{});
            try app.command(.style_matte);
            app.setLightMode(.focus);
        },
        19 => {
            const tool = try floatingGraph(app);
            if (tool.list.render_style != .matte or tool.list.theme != .light) return error.StaleToolStyle;
            const focus = tool.renderer.focus_target orelse return error.MissingFloatingFocusLight;
            const extent = tool.renderer.post.target.?.extent;
            const frame = &app.layer.frame;
            const strip = frame.dock.regions(tool.group.?, frame.tab_height).strip;
            if (@abs(focus[0] * ui.f(extent.width) / tool.scale - ui.cx(strip)) > 0.5 or
                @abs(focus[1] * ui.f(extent.height) / tool.scale - ui.cy(strip)) > 0.5) return error.InvalidFloatingFocusLight;
            for (tool.list.commands.items) |cmd| {
                if (cmd.paint != .rectangle or cmd.paint.rectangle.material != .matte) continue;
                const visible = cmd.bounds.intersect(cmd.clip);
                if (visible.intersect(strip).width > strip.width * 0.95 and visible.intersect(strip).height > strip.height * 0.9) break;
            } else return error.MissingMatteToolBar;
            try snapshot(app, tool, "style-matte-tool");
            try events.send(tool, .close_requested);
            try app.command(.style_mica);
            try app.command(.layout_reset);
            try app.command(.terminal);
        },
        20 => {
            try checkSurfaces(app, s, .light);
            try snapshot(app, s, "mica-light-terminal");
            try app.command(.theme_dark);
        },
        21 => {
            try checkSurfaces(app, s, .dark);
            if (app.layer.terminal.current() == null) return error.ThemeResetTerminal;
            try app.openLayer("ui");
        },
        22 => {
            if (app.layers.len != 2 or app.layers.list[0].preview_theme != .dark) return error.MissingDarkPreview;
            try key(s, 'P', .{ .control = true, .shift = true });
            try events.typeText(s, "theme_light");
        },
        23 => {
            if (!ui.Action.same(.cmd(.theme_light), app.overlay.current())) return error.MissingThemeCommand;
            try key(s, api.VK_RETURN, .{});
            if (app.theme != .light or app.overlay.mode != .none) return error.ThemeCommandFailed;
            try key(s, api.VK_F9, .{});
        },
        24 => {
            if (!app.deck.open or app.deck.n != 2 or app.layer != app.layers.list[1]) return error.ThemeChangedLayer;
            for (app.layers.items()) |layer| if (layer.preview_theme != .light) return error.StaleLayerPreview;
            try snapshot(app, s, "mica-light-layers");
            try key(s, api.VK_ESCAPE, .{});
        },
        25 => try key(s, api.VK_LEFT, ctrl),
        26 => {
            if (app.layer != app.layers.list[0] or app.layer.terminal.current() == null) return error.ThemeResetTerminal;
            try checkSurfaces(app, s, .light);
            try app.command(.theme_dark);
            std.debug.print("Dark and light themes, saved preferences, solid panels, Mica bars, 5 palettes, resize, keyboard, floating window, workspace previews and terminal OK\n", .{});
            try app.command(.quit);
        },
        else => return error.TestDidNotExit,
    }
    stage += 1;
    next = app.time() + @as(f32, if (stage == 1) 2.4 else if (stage == 20) 1.15 else 0.36);
    app.desk.startAnimation(app.time(), 0.39);
    app.desk.invalidate();
}

fn floatingGraph(app: *App) !*App.Surface {
    const id = app.layer.frame.dock.find(.graph) orelse return error.MissingDock;
    return app.desk.group(id) orelse error.MissingNativeWindow;
}

fn resize(s: *App.Surface, width: i32, height: i32) !void {
    const flags = api.SWP_NOMOVE | api.SWP_NOZORDER | api.SWP_NOACTIVATE;
    // Probe layout thresholds in the same units as the canvas, including
    // the application zoom as well as the target monitor's pixel density.
    const scale = s.window.logicalScale();
    const w: i32 = @intFromFloat(@ceil(ui.f(width) * scale));
    const h: i32 = @intFromFloat(@ceil(ui.f(height) * scale));
    if (api.SetWindowPos(s.window.hwnd, null, 0, 0, w, h, flags) == 0) return error.ResizeFailed;
}
