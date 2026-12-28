//! Only the demo's own windows receive messages. The clipboard is left alone.
const std = @import("std");
const UI = @import("zide_ui");
const Win = @import("win");
const Renderer = @import("zide_renderer");
const Desktop = @import("main.zig").Desktop;
const ui = UI.controls;
const api = Win.api;
const Probe = @This();
const Action = @import("types.zig").Action;

step: usize = 0,
page_step: usize = 0,
gesture_time: f32 = 0,
saw_summary: bool = false,
passed: bool = false,

fn post(window: *Win.Window, msg: u32, w: usize, l: isize) !void {
    if (api.PostMessageW(window.hwnd, msg, w, l) == 0) return error.CannotPostInput;
}

fn key(window: *Win.Window, code: usize) !void {
    try post(window, api.WM_KEYDOWN, code, 1);
    try post(window, api.WM_KEYUP, code, 1);
}

fn point(s: *Desktop.Surface, box: ui.Rect, fraction: f32) isize {
    const x: isize = @intFromFloat((box.x + box.width * fraction) * s.scale);
    const y: isize = @intFromFloat(ui.cy(box) * s.scale);
    return x | (y << 16);
}

fn click(s: *Desktop.Surface, box: ui.Rect, fraction: f32) !void {
    if (box.empty()) return error.MissingControl;
    const pos = point(s, box, fraction);
    try post(s.window, api.WM_LBUTTONDOWN, 1, pos);
    try post(s.window, api.WM_LBUTTONUP, 0, pos);
}

pub fn dialog(ctx: *anyopaque, popup: *Desktop.Popup) anyerror!void {
    const self: *Probe = @ptrCast(@alignCast(ctx));
    self.saw_summary = true;
    try post(&popup.native.window, api.WM_CLOSE, 0, 0);
}

fn target(s: *Desktop.Surface, action: Action) !ui.Rect {
    for (s.controls.hits.items) |hit| if (std.meta.eql(hit.action, action)) return hit.bounds;
    std.debug.print("Missing gallery action {s}\n", .{@tagName(action)});
    return error.MissingControl;
}

/// Win32 may deliver the real pointer when the scripted window captures
/// the mouse. The probe sends hovers directly and posts drags with MK_LBUTTON.
pub fn outsidePointer(event: Win.Event) bool {
    return switch (event) {
        .pointer_left => true,
        .mouse_move => |move| !move.buttons.left,
        else => false,
    };
}

// Exercise the window's own input adapter. Posting WM_MOUSEMOVE to a
// background window would also enqueue WM_MOUSELEAVE at the real cursor.
fn hover(app: anytype, box: ui.Rect, fraction: f32) !void {
    const s = &app.desk.main;
    var move = std.mem.zeroes(@FieldType(Win.Event, "mouse_move"));
    move.position = .{
        .x = @intFromFloat((box.x + box.width * fraction) * s.scale),
        .y = @intFromFloat(ui.cy(box) * s.scale),
    };
    try @import("input.zig").dispatch(app, s.window, .{ .mouse_move = move }, s.last_frame);
}

fn press(s: *Desktop.Surface, action: Action) !void {
    try click(s, try target(s, action), 0.5);
}

fn shown(s: *const Desktop.Surface, expected: []const u8) bool {
    for (s.list.commands.items) |draw| {
        if (draw.paint == .text and std.mem.eql(u8, draw.paint.text.value, expected)) return true;
    }
    return false;
}

fn buttonDepth(s: *Desktop.Surface, box: ui.Rect) !f32 {
    for (s.list.commands.items) |draw| {
        if (draw.paint != .rectangle or draw.paint.rectangle.material != .button_cap) continue;
        if (std.meta.eql(draw.bounds, box)) return draw.paint.rectangle.detail[1];
    }
    return error.ButtonSurfaceMissing;
}

/// Check what reached the native renderer. A style switch on the main
/// canvas also needs to reach the retained form tree and open menus.
fn checkFinishes(s: *Desktop.Surface, form: bool, menu: bool) !void {
    var grain = false;
    var well: ?ui.Rect = null;
    var selected = false;
    var button = false;
    var knob = false;
    var popup = false;
    for (s.list.commands.items) |draw| {
        if (draw.paint != .rectangle) continue;
        switch (draw.paint.rectangle.material) {
            .matte => grain = true,
            .matte_control => {
                const face = draw.paint.rectangle;
                if (face.detail[0] < 0) well = draw.bounds;
            },
            .button_cap => {
                // A selected segment now uses the same relief as a button.
                // It must still occupy just one cell of a recessed track.
                const r = draw.bounds;
                if (well) |track| {
                    if (r.width < track.width and r.x >= track.x and r.y >= track.y and
                        r.x + r.width <= track.x + track.width and r.y + r.height <= track.y + track.height)
                    {
                        selected = true;
                        continue;
                    }
                }
                button = true;
            },
            .control_knob => knob = true,
            .popup => popup = true,
            else => {},
        }
    }
    if (grain != (s.list.render_style == .matte)) return error.StaleSurfaceFinish;
    if (form and !(grain and well != null and selected and button and knob)) return error.MissingFormFinish;
    if (menu and !popup) return error.MissingMenuSurface;
}

fn pages(self: *Probe, gallery: anytype) !void {
    const desk = &gallery.desk;
    const s = &desk.main;
    const w = s.window;
    const tools = &gallery.tools;
    switch (self.page_step) {
        0 => {
            if (s.last_frame - gallery.charts.since < 0.78) return;
            for (0..6) |i| _ = try target(s, .{ .chart = i });
            try Renderer.saveFrame(desk.io, desk.allocator, s.renderer, ".zig-cache/proofs/charts-dark.bmp");
            const box = try target(s, .{ .chart = 0 });
            try hover(gallery, box, 0.6);
        },
        1 => {
            const hit = gallery.charts.hits[0] orelse return error.NoChartHover;
            if (hit != .point) return error.BadPoint;
            try Renderer.saveFrame(desk.io, desk.allocator, s.renderer, ".zig-cache/proofs/chart-hover.bmp");
            const box = try target(s, .{ .chart = 0 });
            const legend = ui.rect(ui.cx(box) - 34, ui.bottom(box) - 18, 14, 14);
            try hover(gallery, legend, 0.5);
        },
        2 => {
            const hit = gallery.charts.hits[0] orelse return error.NoLegend;
            if (hit != .legend or hit.legend != 0) return error.BadLegend;
            const box = try target(s, .{ .chart = 0 });
            try click(s, ui.rect(ui.cx(box) - 34, ui.bottom(box) - 18, 14, 14), 0.5);
        },
        3 => {
            if (!gallery.charts.hidden[0][0]) return error.SeriesWasNotHidden;
            const box = try target(s, .{ .chart = 0 });
            try click(s, ui.rect(ui.cx(box) - 34, ui.bottom(box) - 18, 14, 14), 0.5);
            try press(s, .{ .theme = .light });
            try press(s, .{ .variant = true });
            try hover(gallery, .{}, 0);
        },
        4 => {
            if (s.last_frame - gallery.charts.since < 0.78) return;
            if (!gallery.charts.variant or gallery.charts.hidden[0][0] or s.list.theme != .light) return error.BadChartVariant;
            try Renderer.saveFrame(desk.io, desk.allocator, s.renderer, ".zig-cache/proofs/charts-light.bmp");
            try press(s, .{ .theme = .dark });
            try press(s, .{ .page = .browser });
        },
        5 => {
            if (gallery.page != .browser or tools.local.source.items.len == 0) return error.EmptyTree;
            var src: ?usize = null;
            for (tools.local.source.items, 0..) |entry, i| {
                if (entry.parent == null and entry.folder and std.mem.eql(u8, std.fs.path.basename(entry.path), "src")) src = i;
            }
            try press(s, .{ .browser = .{ .folder = src orelse return error.NoSourceRoot } });
        },
        6 => {
            if (tools.browser.dir == null or tools.browser.total == 0) return error.FailedFolderNavigation;
            try Renderer.saveFrame(desk.io, desk.allocator, s.renderer, ".zig-cache/proofs/gallery-browser.bmp");
            try press(s, .{ .browser = .{ .navigate = .view } });
            try press(s, .{ .browser = .{ .navigate = .filter } });
            for ("form.zig") |char| try post(w, api.WM_CHAR, char, 1);
        },
        7 => {
            if (tools.browser.grid or tools.browser.total == 0 or tools.browser.len != 8) return error.FilterOrListFailed;
            try key(w, api.VK_ESCAPE);
            const folder = try std.fs.path.join(desk.allocator, &.{ tools.root, "src", "win", "test-data" });
            defer desk.allocator.free(folder);
            try tools.load(desk.allocator, desk.io, folder);
        },
        8 => {
            for (tools.local.source.items, 0..) |file, i| {
                if (!std.mem.endsWith(u8, file.path, "solid.jpg")) continue;
                try press(s, .{ .browser = .{ .select = i } });
                try press(s, .{ .browser = .{ .select = i } });
                break;
            } else return error.NoGalleryImage;
        },
        9 => {
            const image = &(tools.image orelse return error.PreviewNotShown);
            if (image.source_width != 4 or image.source_height != 3 or !tools.image_view.fitting) return error.WrongGalleryImage;
            _ = try target(s, .image_canvas);
            try press(s, .{ .image_action = .zoom_in });
        },
        10 => {
            if (tools.image_view.fitting or tools.image_view.zoom <= 1) return error.GalleryZoom;
            if (!tools.image_view.handleKey(api.VK_HOME) or !tools.image_view.fitting) return error.GalleryFit;
            if (tools.image_view.handleKey(api.VK_ESCAPE)) return error.ImageCapturesBack;
            try key(w, api.VK_ESCAPE);
        },
        11 => {
            if (tools.image != null or tools.browser.selected == null) return error.GalleryFileSelection;
            try press(s, .{ .page = .performance });
        },
        12 => {
            if (tools.monitor.live.process.len < 2 or tools.monitor.live.summary.samples == 0) return;
            if (tools.monitor.live.process.latest().working_set == null) return error.NoProcessCounters;
            try Renderer.saveFrame(desk.io, desk.allocator, s.renderer, ".zig-cache/proofs/gallery-performance.bmp");
            try press(s, .spectrum);
        },
        13 => {
            if (!tools.spectrum_demo) return error.DemoNotActivated;
            if (tools.monitor.spectrum.opacity() < 1) return;
            try Renderer.saveFrame(desk.io, desk.allocator, s.renderer, ".zig-cache/proofs/gallery-spectrum.bmp");
            try press(s, .spectrum);
        },
        14 => {
            if (tools.spectrum_demo) return error.DemoNotStopped;
            if (tools.monitor.spectrum.opacity() > 0) return;
            std.debug.print("Independent image preview, toolbar, Escape and spectrum demo OK\n", .{});
            try press(s, .pause);
        },
        15 => {
            if (tools.monitor.held == null) return error.PauseFailed;
            try press(s, .reset);
            try press(s, .{ .page = .terminal });
        },
        16 => {
            if (tools.monitor.held != null or tools.terminal.hasSession()) return error.ResetFailed;
            try press(s, .{ .terminal = .{ .open = .cmd } });
        },
        17 => {
            if (tools.terminal.count() != 1) return error.TerminalLaunchFailed;
            try tools.terminal.input("echo Gallery_%COMSPEC%\r");
        },
        18 => {
            const session = tools.terminal.current() orelse return error.NoSession;
            const grid = &session.screen.grid;
            const output = try grid.text(desk.allocator, 0, grid.cols * grid.rows);
            defer desk.allocator.free(output);
            if (std.mem.find(u8, output, "Gallery_") == null or std.ascii.findIgnoreCase(output, "cmd.exe") == null) return;
            try press(s, .{ .terminal = .split });
        },
        19 => {
            if (tools.terminal.count() != 2 or tools.terminal.visible != 2) return error.SplitFailed;
            try press(s, .{ .terminal = .{ .choose = 0 } });
        },
        20 => {
            if (tools.terminal.current().?.number != 1) return error.TerminalSwitchFailed;
            try Renderer.saveFrame(desk.io, desk.allocator, s.renderer, ".zig-cache/proofs/gallery-terminal.bmp");
            try press(s, .{ .page = .dialogs });
        },
        21 => {
            try Renderer.saveFrame(desk.io, desk.allocator, s.renderer, ".zig-cache/proofs/gallery-dialogs.bmp");
            try press(s, .message);
            try press(s, .history);
        },
        22 => {
            if (!tools.history_open or tools.history.count != 1) return error.NoHistory;
            try press(s, .clear);
            try key(w, api.VK_ESCAPE);
        },
        23 => {
            if (tools.history_open or tools.history.count != 0) return error.HistoryResetFailed;
            try press(s, .{ .page = .toolbar });
        },
        24 => {
            if (gallery.toolbar.menu.search_bounds.empty()) return error.NoSearchBox;
            try Renderer.saveFrame(desk.io, desk.allocator, s.renderer, ".zig-cache/proofs/gallery-toolbar.bmp");
            try press(s, .menu_search);
        },
        25 => {
            if (!gallery.toolbar.menu.search_bounds.empty()) return error.HiddenSearchBox;
            try Renderer.saveFrame(desk.io, desk.allocator, s.renderer, ".zig-cache/proofs/gallery-menu-plain.bmp");
            try press(s, .menu_search);
            for (std.unicode.utf8ToUtf16LeStringLiteral("折线")) |unit| try post(w, api.WM_CHAR, unit, 1);
        },
        26 => {
            if (gallery.toolbar.menu.current() == null or gallery.toolbar.menu.current().?.cmd != .line) return error.MenuSearch;
            try key(w, api.VK_RETURN);
        },
        27 => {
            if (gallery.toolbar.menu.isOpen() or gallery.toolbar.preview.kind != .line) return error.MenuChoice;
            const box = gallery.toolbar.form.tree.node(gallery.toolbar.query).bounds;
            try click(s, box, 0.5);
            for (std.unicode.utf8ToUtf16LeStringLiteral("表单")) |unit| try post(w, api.WM_CHAR, unit, 1);
        },
        28 => {
            if (gallery.toolbar.firstMatch() != .forms) return error.FormSearch;
            try Renderer.saveFrame(desk.io, desk.allocator, s.renderer, ".zig-cache/proofs/gallery-search.bmp");
            try key(w, api.VK_RETURN);
        },
        29 => {
            if (gallery.page != .forms) return error.FormNavigation;
            try press(s, .{ .page = .settings });
        },
        30 => {
            if (gallery.page != .settings or gallery.settings.panel.matches != 14) return error.MissingSettings;
            try Renderer.saveFrame(desk.io, desk.allocator, s.renderer, ".zig-cache/proofs/gallery-settings.bmp");
            try press(s, .{ .option = .side });
            try press(s, .{ .setting = .{ .category = 2 } });
        },
        31 => {
            const panel = &gallery.settings.panel;
            if (!gallery.settings.side or panel.active != 2 or panel.scroll == 0) return error.CategoryJump;
            try Renderer.saveFrame(desk.io, desk.allocator, s.renderer, ".zig-cache/proofs/gallery-settings-side.bmp");
            try press(s, .{ .setting = .search });
            for (std.unicode.utf8ToUtf16LeStringLiteral("菜单搜索")) |unit| try post(w, api.WM_CHAR, unit, 1);
        },
        32 => {
            if (gallery.settings.panel.matches != 1) return error.SettingsQuery;
            try press(s, .{ .option = .search });
            try press(s, .{ .setting = .clear });
        },
        33 => {
            if (gallery.toolbar.search_toggle.checked or gallery.settings.panel.matches != 14) return error.SettingsBinding;
            try press(s, .{ .page = .nodes });
        },
        34 => {
            if (gallery.page != .nodes) return error.NoGraph;
            try Renderer.saveFrame(desk.io, desk.allocator, s.renderer, ".zig-cache/proofs/gallery-nodes.bmp");
            const box = try target(s, .{ .node = 0 });
            try post(w, api.WM_LBUTTONDOWN, 1, point(s, box, 0.25));
            try post(w, api.WM_MOUSEMOVE, 1, point(s, box, 0.55));
            try post(w, api.WM_LBUTTONUP, 0, point(s, box, 0.55));
        },
        35 => {
            if (gallery.nodes.offsets[0].x < 12 or gallery.nodes.selected != 0) return error.GraphNodeDrag;
            try press(s, .{ .theme = .light });
        },
        36 => {
            if (s.list.theme != .light) return error.GraphTheme;
            try Renderer.saveFrame(desk.io, desk.allocator, s.renderer, ".zig-cache/proofs/gallery-nodes-light.bmp");
            try key(w, api.VK_HOME);
            try press(s, .{ .theme = .dark });
            try press(s, .{ .page = .settings });
            gallery.settings.panel.scrollTo(0);
        },
        37 => {
            try press(s, .{ .language = .en });
        },
        38 => {
            if (UI.i18n.language() != .en or !shown(s, "Display language") or !shown(s, "Search settings")) return error.EnglishSettings;
            try Renderer.saveFrame(desk.io, desk.allocator, s.renderer, ".zig-cache/proofs/gallery-settings-en.bmp");
            try press(s, .{ .page = .forms });
        },
        39 => {
            if (!shown(s, "Preset name") or !shown(s, "Glacier")) return error.EnglishForm;
            try Renderer.saveFrame(desk.io, desk.allocator, s.renderer, ".zig-cache/proofs/gallery-form-en.bmp");
            try press(s, .{ .page = .charts });
        },
        40 => {
            if (s.last_frame - gallery.charts.since < 0.78) return;
            if (!shown(s, "Radar")) return error.EnglishCharts;
            try Renderer.saveFrame(desk.io, desk.allocator, s.renderer, ".zig-cache/proofs/gallery-charts-en.bmp");
            try press(s, .{ .page = .settings });
            gallery.settings.panel.scrollTo(0);
        },
        41 => {
            try press(s, .{ .language = .zh });
            try press(s, .{ .shortcut = .record });
        },
        42 => {
            if (!gallery.settings.recorder.recording) return error.NotRecording;
            try key(w, api.VK_F7);
        },
        43 => {
            if (gallery.settings.binding.key != api.VK_F7 or s.list.theme != .dark) return error.BindingNotEdited;
            try key(w, api.VK_F7);
        },
        44 => {
            if (s.list.theme != .light) return error.BindingNotApplied;
            try Renderer.saveFrame(desk.io, desk.allocator, s.renderer, ".zig-cache/proofs/gallery-shortcut.bmp");
            try press(s, .{ .shortcut = .clear });
        },
        45 => {
            if (gallery.settings.binding.key != 0) return error.BindingNotCleared;
            try key(w, api.VK_F7);
            try press(s, .{ .shortcut = .reset });
        },
        46 => {
            if (gallery.settings.binding.key != api.VK_F8 or s.list.theme != .light) return error.BindingNotRestored;
            try key(w, api.VK_F8);
            try press(s, .{ .page = .dialogs });
        },
        47 => {
            const box = try target(s, .message);
            if (s.list.theme != .dark or try buttonDepth(s, box) != 0) return error.ButtonNotRaised;
            try post(w, api.WM_LBUTTONDOWN, 1, point(s, box, 0.5));
            self.gesture_time = s.last_frame;
        },
        48 => {
            const box = try target(s, .message);
            if (s.controls.pressed == null or s.controls.pressed.? != .message) {
                if (s.last_frame - self.gesture_time > 0.5) return error.ButtonNotCaptured;
                return;
            }
            // SetCapture can deliver the desktop cursor's actual position
            // after the synthetic down. Keep the probe pointer on its own
            // target without moving the user's cursor or overriding capture.
            if (s.controls.hover == null or s.controls.hover.? != .message) {
                try hover(gallery, box, 0.5);
                self.gesture_time = s.last_frame;
                return;
            }
            if (s.last_frame - self.gesture_time < 0.10) return;
            if (try buttonDepth(s, box) != 1) return error.ButtonNotDepressed;
            try Renderer.saveFrame(desk.io, desk.allocator, s.renderer, ".zig-cache/proofs/gallery-down.bmp");
            // Release outside the button. The surface springs back without
            // activating an action or changing its original hit bounds.
            try post(w, api.WM_LBUTTONUP, 0, point(s, box, -0.25));
            self.gesture_time = s.last_frame;
        },
        49 => {
            if (s.last_frame - self.gesture_time < 0.18) return;
            if (tools.history.count != 0 or s.controls.pressed != null or try buttonDepth(s, try target(s, .message)) != 0) return error.ButtonRelease;
            try Renderer.saveFrame(desk.io, desk.allocator, s.renderer, ".zig-cache/proofs/gallery-up.bmp");
            try press(s, .{ .theme = .light });
        },
        50 => {
            if (s.list.theme != .light) return error.ButtonLightMode;
            try Renderer.saveFrame(desk.io, desk.allocator, s.renderer, ".zig-cache/proofs/gallery-dialogs-light.bmp");
            try press(s, .{ .theme = .dark });
            try press(s, .{ .page = .colors });
        },
        51 => {
            if (gallery.page != .colors) return error.NoColorPicker;
            try press(s, .{ .picker = .field });
        },
        52 => {
            if (!std.math.approxEqAbs(f32, gallery.colors.picker.saturation, 0.5, 0.02)) return error.NoSaturation;
            try press(s, .{ .picker = .hex });
            for ("#5EE1B5") |ch| try post(w, api.WM_CHAR, ch, 1);
            try key(w, api.VK_RETURN);
        },
        53 => {
            if (gallery.colors.picker.value() != 0x5ee1b5) return error.BadHex;
            try press(s, .{ .preview = .outline });
            try key(w, api.VK_RIGHT);
            try key(w, api.VK_SPACE);
        },
        54 => {
            const group = gallery.colors.group();
            if (!group.selected(.{ .preview = .letters }) or !group.selected(.{ .preview = .outline }) or group.selected(.{ .preview = .tones })) return error.BadToggleGroup;
            try press(s, .{ .preview = .tones });
        },
        55 => {
            if (!gallery.colors.group().selected(.{ .preview = .tones })) return error.BadToggle;
            try Renderer.saveFrame(desk.io, desk.allocator, s.renderer, ".zig-cache/proofs/gallery-color.bmp");
            try press(s, .{ .page = .toolbar });
        },
        56 => {
            try key(w, api.VK_ESCAPE);
        },
        57 => {
            if (gallery.toolbar.menu.isOpen()) return error.MenuStillOpen;
            try press(s, .{ .pad = .reset });
            self.gesture_time = s.last_frame;
        },
        58 => {
            if (s.last_frame - self.gesture_time < 0.2) return;
            if (s.list.theme != .dark or gallery.toolbar.preview.kind != .area) return error.PadReset;
            try Renderer.saveFrame(desk.io, desk.allocator, s.renderer, ".zig-cache/proofs/gallery-matte.bmp");
            const next = try target(s, .{ .pad = .next });
            try post(w, api.WM_LBUTTONDOWN, 1, point(s, next, 0.5));
            self.gesture_time = s.last_frame;
        },
        59 => {
            if (s.last_frame - self.gesture_time < 0.15) return;
            const next = try target(s, .{ .pad = .next });
            if (try buttonDepth(s, next) != 1) return error.PadNotPressed;
            try Renderer.saveFrame(desk.io, desk.allocator, s.renderer, ".zig-cache/proofs/gallery-matte-pressed.bmp");
            try post(w, api.WM_LBUTTONUP, 0, point(s, next, 0.5));
        },
        60 => {
            if (gallery.toolbar.preview.kind != .line) return error.PadNext;
            try press(s, .{ .pad = .previous });
            try press(s, .{ .pad = .theme });
            self.gesture_time = s.last_frame;
        },
        61 => {
            if (s.last_frame - self.gesture_time < 0.2) return;
            if (s.list.theme != .light or gallery.toolbar.preview.kind != .area) return error.PadTheme;
            try Renderer.saveFrame(desk.io, desk.allocator, s.renderer, ".zig-cache/proofs/gallery-matte-light.bmp");
            try press(s, .{ .pad = .theme });
            try press(s, .{ .pad = .commands });
        },
        62 => {
            if (!gallery.toolbar.menu.isOpen() or s.list.theme != .dark) return error.PadCommands;
            try key(w, api.VK_ESCAPE);
        },
        63 => {
            try press(s, .{ .render_style = .mica });
        },
        64 => {
            if (s.list.render_style != .mica or s.list.theme != .dark) return error.GalleryMica;
            try checkFinishes(s, false, false);
            try Renderer.saveFrame(desk.io, desk.allocator, s.renderer, ".zig-cache/proofs/gallery-mica.bmp");
            try press(s, .{ .render_style = .minimal });
        },
        65 => {
            if (s.list.render_style != .minimal or s.list.buttonStyle() != .flat) return error.GalleryMinimal;
            try checkFinishes(s, false, false);
            try Renderer.saveFrame(desk.io, desk.allocator, s.renderer, ".zig-cache/proofs/gallery-minimal.bmp");
            try press(s, .{ .render_style = .matte });
        },
        66 => {
            if (s.list.render_style != .matte or s.list.buttonStyle() != .tactile) return error.GalleryMatte;
            try checkFinishes(s, false, false);
            try press(s, .{ .pad = .search });
        },
        67 => {
            if (gallery.toolbar.form.tree.focused() != gallery.toolbar.query) return error.PadSearch;
            // The query typed earlier still points to Forms.
            try press(s, .{ .pad = .enter });
        },
        else => unreachable,
    }
    std.debug.print("Gallery stage {d} OK\n", .{self.page_step});
    self.page_step += 1;
}

pub fn frame(self: *Probe, gallery: anytype) !void {
    const desk = &gallery.desk;
    const app = &gallery.fields;
    const s = &desk.main;
    const w = s.window;
    if (api.IsWindowEnabled(w.hwnd) == 0 or self.passed) return;
    if (self.page_step < 68) return self.pages(gallery);
    if (self.step <= 8 and gallery.page != .forms) return error.FormNavigation;
    const f = &app.form;
    const tree = &f.tree;
    switch (self.step) {
        0 => {
            try checkFinishes(s, true, false);
            try Renderer.saveFrame(desk.io, desk.allocator, s.renderer, ".zig-cache/proofs/form-dark.bmp");
            const slider = tree.node(app.amplitude).bounds;
            try post(w, api.WM_LBUTTONDOWN, 1, point(s, slider, 0.3));
            try post(w, api.WM_MOUSEMOVE, 1, point(s, slider, 1));
            try post(w, api.WM_LBUTTONUP, 0, point(s, slider, 1));
            try key(w, api.VK_LEFT);
        },
        1 => {
            if (tree.hasCapture() or f.control(app.amplitude).fader.value != 99) {
                std.debug.print("Gallery slider capture={}, value={d}\n", .{ tree.hasCapture(), f.control(app.amplitude).fader.value });
                return error.DragAndArrow;
            }
            const knob = tree.node(app.cycles).bounds;
            try post(w, api.WM_LBUTTONDOWN, 1, point(s, knob, 0.2));
            try post(w, api.WM_MOUSEMOVE, 1, point(s, knob, 0.52));
            try post(w, api.WM_LBUTTONUP, 0, point(s, knob, 0.52));
            try key(w, api.VK_RIGHT);
            try click(s, tree.node(app.palette).bounds, 0.5);
        },
        2 => {
            if (f.control(app.cycles).knob.value < 4 or tree.hasCapture()) return error.KnobAndKey;
            if (!tree.menuOpen()) return error.SelectNotExpanded;
            try checkFinishes(s, true, true);
            try Renderer.saveFrame(desk.io, desk.allocator, s.renderer, ".zig-cache/proofs/form-menu.bmp");
            // A real pointer over the popup may highlight any row on open.
            try key(w, api.VK_HOME);
            try key(w, api.VK_DOWN);
            try key(w, api.VK_RETURN);
            try click(s, tree.node(app.shape).bounds, 0.12);
            try click(s, tree.node(app.appearance).bounds, 0.75);
            try click(s, tree.node(app.grid).bounds, 0.12);
            try click(s, tree.node(app.animate).bounds, 0.91);
        },
        3 => {
            if (tree.menuOpen() or f.control(app.palette).select.selected != 1 or f.control(app.shape).radio.selected != 0 or
                s.list.theme != .light or f.control(app.grid).checkbox.checked or f.control(app.animate).toggle.checked)
            {
                std.debug.print("Options menu={} palette={d} shape={d} theme={s} grid={} animation={}\n", .{
                    tree.menuOpen(),        f.control(app.palette).select.selected, f.control(app.shape).radio.selected,
                    @tagName(s.list.theme), f.control(app.grid).checkbox.checked,   f.control(app.animate).toggle.checked,
                });
                return error.OptionChange;
            }
            if ((f.control(app.animate).toggle.position orelse 1) > 0.03) return;
            try checkFinishes(s, true, false);
            try Renderer.saveFrame(desk.io, desk.allocator, s.renderer, ".zig-cache/proofs/form-light.bmp");
            tree.focus(app.name);
            f.control(app.name).input.selectAll();
            try key(w, api.VK_BACK);
            try key(w, api.VK_RETURN);
        },
        4 => {
            if (!tree.node(app.name).invalid or tree.focused() != app.name) return error.MissedRequiredField;
            try Renderer.saveFrame(desk.io, desk.allocator, s.renderer, ".zig-cache/proofs/form-invalid.bmp");
            for (std.unicode.utf8ToUtf16LeStringLiteral("晨光")) |unit| try post(w, api.WM_CHAR, unit, 1);
        },
        5 => {
            if (tree.node(app.name).invalid or !std.mem.eql(u8, f.control(app.name).input.value(), "晨光")) return error.InvalidTextEdit;
            try click(s, tree.node(app.summary).bounds, 0.5);
        },
        6 => {
            if (!self.saw_summary) return error.NoSummary;
            if (api.SetWindowPos(w.hwnd, null, 0, 0, @intFromFloat(350 * s.scale), @intFromFloat(480 * s.scale), api.SWP_NOZORDER | api.SWP_NOACTIVATE | api.SWP_NOMOVE) == 0) return error.ResizeFailed;
        },
        7 => {
            if (f.viewport.width >= f.options.stack_below) return;
            tree.focus(null);
            for (0..f.fields.items.len + 2) |_| try key(w, api.VK_TAB);
        },
        8 => {
            if (tree.focused() != app.summary or f.scroll <= 0 or tree.node(app.summary).clip.empty()) return error.TabScroll;
            try Renderer.saveFrame(desk.io, desk.allocator, s.renderer, ".zig-cache/proofs/form-small.bmp");
            std.debug.print("Form pointer, keyboard, Unicode, validation, themes, modal and responsive scrolling OK\n", .{});
            try press(s, .{ .page = .charts });
        },
        9 => {
            if (gallery.page != .charts or gallery.charts.max_scroll <= 0) return error.CompactChartLayout;
            try key(w, api.VK_END);
            try key(w, api.VK_RIGHT);
        },
        10 => {
            if (s.last_frame - gallery.charts.since < 0.78) return;
            _ = try target(s, .{ .chart = 5 });
            if (gallery.charts.scroll != gallery.charts.max_scroll or gallery.charts.selected[5] != 0) return error.ChartEnd;
            try Renderer.saveFrame(desk.io, desk.allocator, s.renderer, ".zig-cache/proofs/charts-small.bmp");
            try key(w, api.VK_ESCAPE);
            try key(w, api.VK_HOME);
            try key(w, api.VK_LEFT);
        },
        11 => {
            _ = try target(s, .{ .chart = 0 });
            if (gallery.charts.scroll != 0 or gallery.charts.selected[5] != null or gallery.charts.selected[0] != 5) return error.ChartHome;
            try Renderer.saveFrame(desk.io, desk.allocator, s.renderer, ".zig-cache/proofs/chart-selected.bmp");
            self.passed = true;
            std.debug.print("Compact chart layout, keyboard navigation, point selection and dismissal OK\n", .{});
            try post(w, api.WM_CLOSE, 0, 0);
        },
        else => return error.UnexpectedStep,
    }
    self.step += 1;
}
