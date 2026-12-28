//! Real Win32 hit testing and cross-window drops, using only our disposable windows.
const std = @import("std");
const api = @import("win").api;
const App = @import("../workbench/app.zig");
const ui = @import("../workbench/interface.zig");
const input = @import("input.zig");
const preview = @import("dock_preview.zig");
const capture = @import("frame_capture.zig");

var stage: usize = 0;
var next: f32 = 0;
var redocking = false;

// The empty start page contains almost no high-frequency detail. Give
// the blur comparison a reproducible text background on every launch.
pub fn prepare(init: std.process.Init) !void {
    const spec = @import("scenario.zig").spec(.dock);
    const file = spec.entry.?;
    try std.Io.Dir.cwd().createDirPath(init.io, std.fs.path.dirname(file).?);
    try std.Io.Dir.cwd().writeFile(init.io, .{ .sub_path = file, .data = @embedFile("../workbench/commands/keymap.zig") });
}

fn snapshot(app: *App, window: *App.Surface, name: []const u8) !void {
    try capture.save(app.process.io, app.allocator, window.renderer, name);
}

const menuItem = input.menuItem;

fn more(s: *App.Surface) !void {
    try input.click(s, try input.target(s, .{ .dock = .{ .menu = s.group.? } }));
}

fn checkHeaderCursor(s: *App.Surface, p: ui.Point) !void {
    try input.move(s, p);
    s.request();
    if (api.UpdateWindow(s.window.hwnd) == 0) return error.NoHeaderRedraw;
    if (s.window.cursor != .arrow) return error.UnexpectedHeaderCursor;
}

fn checkFrame(app: *App, tool: *App.Surface) !ui.Point {
    const id = tool.group.?;
    const frame = &app.layer.frame;
    const node = &frame.dock.nodes[id];
    if (api.GetWindow(tool.window.hwnd, api.GW_OWNER) != null or
        api.GetWindowLongPtrW(tool.window.hwnd, api.GWL_EXSTYLE) & api.WS_EX_TOOLWINDOW != 0)
        return error.OwnedToolWindow;
    if (node.bounds.y != 0 or tool.window.title_height != 0) return error.ExtraTitleBar;
    const strip = frame.dock.regions(id, frame.tab_height).strip;
    const top = node.kind.tabs.position == .top;
    const length: usize = @intFromFloat(if (top) strip.width else strip.height);
    const caption = for (8..length - 8) |offset| {
        const p = if (top)
            ui.Point{ .x = strip.x + ui.f(offset), .y = ui.cy(strip) }
        else
            ui.Point{ .x = ui.cx(strip), .y = strip.y + ui.f(offset) };
        const h = tool.controls.hit(p) orelse continue;
        if (h.action == .dock and h.action.dock == .move and input.frameHit(tool, p) == api.HTCAPTION) break p;
    } else return error.NoNativeDragArea;
    if (!tool.window.maximized() and input.frameHit(tool, .{ .x = 1, .y = 1 }) != api.HTTOPLEFT) return error.NoResizeBorder;
    for ([_]ui.Action{
        .{ .dock = .{ .group = id } },
        .{ .dock = .{ .tab = .outline } },
        .{ .dock = .{ .menu = id } },
        .{ .dock = .{ .close_group = id } },
    }) |action| {
        const point = try input.target(tool, action);
        if (input.frameHit(tool, point) != api.HTCLIENT) return error.CaptionCoversControl;
    }
    return caption;
}

pub fn exercise(app: *App) !void {
    if (app.time() < next) return;
    if (app.time() > 60) return error.DockTestTimeout;
    const s = &app.desk.main;
    const frame = &app.layer.frame;
    const dock = &frame.dock;
    const id = dock.find(.outline) orelse return error.MissingOutline;
    if (stage == 1 and !try preview.exercise(app, id)) return;
    const surface = if (stage >= 4 and stage <= 18) app.desk.group(id) orelse return error.NoDetachedGroup else s;
    switch (stage) {
        0 => {
            app.sound.enabled = false;
            app.layer.view.reduced = true;
            app.setLanguage(.zh);
            try app.command(.style_matte);
            try app.command(.theme_dark);
            try app.command(.layout_reset);
            app.selectItem(.bookmarks);
            app.selectItem(.outline);
        },
        1 => try input.click(s, try input.target(s, .{ .dock = .{ .menu = id } })),
        2 => {
            if (app.overlay.mode != .dock) return error.NoDockMenu;
            for (app.overlay.toolbar.pages[0].items) |item| if (item.cmd == .pin_window) return error.PinOnDockedPanel;
            try input.key(s, api.VK_ESCAPE, .{});
        },
        3 => {
            const start = try input.target(s, .{ .dock = .{ .group = id } });
            try checkHeaderCursor(s, start);
            try preview.detach(s, app, start);
            if (dock.n_floating != 1 or dock.find(.bookmarks) != id or dock.find(.search_panel) != id) return error.IncompleteGroupDrop;
        },
        4 => {
            try preview.checkPlacement(surface);
            try checkHeaderCursor(surface, try checkFrame(app, surface));
            try checkHeaderCursor(surface, try input.target(surface, .{ .dock = .{ .group = id } }));
            if (surface.window.topmost() or dock.nodes[id].pinned) return error.DefaultTopmost;
            if (dock.nodes[id].kind.tabs.current != .outline or dock.visible(.search_panel)) return error.ChangedGroupSelection;
            _ = try input.tab(surface, .bookmarks);
            try snapshot(app, surface, "dock-group");
            try more(surface);
        },
        5 => try input.click(surface, try menuItem(app, surface, .pin_window)),
        6 => {
            if (!surface.window.topmost() or !dock.nodes[id].pinned or s.window.topmost()) return error.NotPinnedIndependently;
            try more(surface);
        },
        7 => {
            try snapshot(app, surface, "dock-pinned");
            try input.click(surface, try menuItem(app, surface, .pin_window));
        },
        8 => {
            if (surface.window.topmost() or dock.nodes[id].pinned) return error.PinNotReleased;
            // Resize below the default width of a newly detached group.
            if (api.SetWindowPos(surface.window.hwnd, null, 0, 0, @intFromFloat(350 * surface.scale), @intFromFloat(510 * surface.scale), api.SWP_NOMOVE | api.SWP_NOZORDER | api.SWP_NOACTIVATE) == 0) return error.ResizeFailed;
        },
        9 => {
            const start = try input.target(surface, .{ .dock = .{ .group = id } });
            const before = dock.nodes[id].floating.?;
            try input.drag(surface, start, .{ .x = start.x + 52, .y = start.y + 13 }, true);
            const after = dock.nodes[id].floating.?;
            if (before.width > 352 or after.width != before.width or after.height != before.height or after.x == before.x)
                return error.ResizedOnReposition;
        },
        10 => input.doubleClickCaption(surface, try checkFrame(app, surface)),
        11 => {
            if (!surface.window.maximized()) return error.FloatZoomFailed;
            _ = try checkFrame(app, surface);
            try input.click(surface, try input.target(surface, .{ .dock = .{ .zoom = id } }));
        },
        12 => {
            if (surface.window.maximized()) return error.FloatRestoreFailed;
            try more(surface);
        },
        13 => try input.click(surface, try menuItem(app, surface, .tabs_right)),
        14 => {
            if (dock.nodes[id].kind.tabs.position != .right) return error.NotVertical;
            try checkHeaderCursor(surface, try checkFrame(app, surface));
            try snapshot(app, surface, "dock-side");
            app.setLanguage(.en);
        },
        15 => try more(surface),
        16 => {
            try snapshot(app, surface, "dock-side-menu");
            try input.click(surface, try menuItem(app, surface, .pin_window));
        },
        17 => {
            if (!surface.window.topmost()) return error.NotPinned;
            // Recreate the HWND as the layer switcher does. Pinning belongs to the group.
            app.desk.closeTools();
        },
        18 => {
            if (!surface.window.topmost()) return error.PinLostOnRecreate;
            const editor = frame.body(.doc(app.layer.ws.active));
            const target = s.screenPoint(.{ .x = editor.x + 26, .y = ui.cy(editor) });
            const covered = api.WindowFromPoint(target) != s.window.hwnd;
            if (covered) try s.window.setTopmost(true);
            defer if (covered) s.window.setTopmost(false) catch {};
            if (api.WindowFromPoint(target) != s.window.hwnd) return error.DockTargetCovered;
            if (!redocking) {
                const start = try input.target(surface, .{ .dock = .{ .group = id } });
                try input.mouseLeft(surface, start, true);
                try input.dragTo(surface, surface.logical(target), false);
                redocking = true;
                next = app.time() + 0.28;
                return;
            }
            if (app.desk.preview.visible or app.layer.host.drag.?.target_window != null) return error.MisplacedDockPreview;
            try preview.verifyGlass(app, "dock-from-window");
            try input.mouseLeft(surface, surface.logical(target), false);
            if (dock.n_floating != 0 or dock.nodes[id].pinned or dock.find(.bookmarks) != id) return error.GroupDidNotDock;
            app.setLanguage(.zh);
        },
        19 => {
            if (app.desk.group(id) != null or dock.nodes[id].kind.tabs.position != .right) return error.LeakedFloatingGroup;
            try snapshot(app, s, "dock-edge");
            const from = try input.target(s, .{ .dock = .{ .group = id } });
            const target = try input.tab(s, .browser);
            const covered = api.WindowFromPoint(s.screenPoint(target)) != s.window.hwnd;
            if (covered) try s.window.setTopmost(true);
            defer if (covered) s.window.setTopmost(false) catch {};
            try input.drag(s, from, target, false);
        },
        20 => {
            if (dock.find(.browser) != id or dock.find(.bookmarks) != id or dock.find(.search_panel) != id or
                dock.nodes[id].kind.tabs.current != .outline or dock.visible(.search_panel)) return error.GroupMergeFailed;
            try snapshot(app, s, "dock-merged");
            std.debug.print("Native pin/unpin, single strip, frame, maximize, detach, vertical redock and merge OK\n", .{});
            try app.command(.quit);
        },
        else => return error.TestDidNotExit,
    }
    std.debug.print("Dock stage {d} OK\n", .{stage});
    stage += 1;
    next = app.time() + 0.29;
    app.desk.startAnimation(app.time(), 0.32);
    app.desk.invalidate();
}
