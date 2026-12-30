//! End-to-end editor interaction with a disposable project. All input goes
//! to this window's listener. No user settings, clipboard or files are used.
const std = @import("std");
const api = @import("win").api;
const App = @import("../workbench/app.zig");
const ui = @import("../workbench/interface.zig");
const Options = @import("../editor/options.zig");
const Preferences = @import("../workbench/preferences/store.zig");
const events = @import("input.zig");
const capture = @import("frame_capture.zig");
const ctrl = events.ctrl;
const scenario = @import("scenario.zig").spec(.editor);
const base = scenario.base;
const style_path = scenario.style;
var original_style: []const u8 = "";
const project = base ++ "/project";
const main = scenario.entry.?;
const names = [_][]const u8{
    "exposure.c",   "renderer.cpp", "geometry.py", "Buffers.java", "palette.zon",     "viewport.zss", "color_space.h",
    "material.zig", "commands.hpp", "shadows.cxx", "histogram.py", "ImageCache.java", "pipeline.zig", "workspace.zon",
};
const source =
    \\const std = @import("std");
    \\
    \\pub const Spectrum = struct {
    \\    const Color = @Vector(3, f32);
    \\
    \\    /// 将线性空间中的亮度映射到显示器的动态范围。Preserve the original white point when a bright highlight crosses the threshold, and keep the midtones stable as the camera moves between rooms.
    \\    pub fn toneMap(linear: Color, exposure: f32) Color {
    \\        const scaled = linear * @as(Color, @splat(exposure));
    \\        const white = @as(Color, @splat(1.0));
    \\        return scaled / (white + scaled);
    \\    }
    \\
    \\    pub fn preview() Color {
    \\        return toneMap(sample(&dusk, 0.68), 1.25);
    \\    }
    \\
    \\    pub fn sample(colors: []const Color, position: f32) Color {
    \\        const t = std.math.clamp(position, 0.0, 1.0);
    \\        const index = t * @as(f32, @floatFromInt(colors.len - 1));
    \\        const low: usize = @intFromFloat(index);
    \\        const high = @min(low + 1, colors.len - 1);
    \\        return colors[low] + (colors[high] - colors[low]) * @as(Color, @splat(index - @floor(index)));
    \\    }
    \\
    \\    pub const dusk = [_]Color{
    \\
++ blk: {
    var lines: []const u8 = "";
    for (0..12) |_| lines = lines ++
        "        .{ 0.043, 0.072, 0.128 },\n        .{ 0.224, 0.305, 0.482 },\n" ++
        "        .{ 0.853, 0.632, 0.413 },\n        .{ 0.972, 0.886, 0.751 },\n";
    break :blk lines;
} ++ "    };\n};\n";

var stage: usize = 0;
var focus_step: u8 = 0;
var ime_step: u8 = 0;
var next: f32 = 0;
var last: f32 = 0;
var original_width: usize = 0;
var thumbnail_before: ?ui.Rect = null;
var saved_at: u64 = 0;
var paths: [names.len][]const u8 = undefined;

pub fn prepare(proc: std.process.Init) !void {
    const cwd = std.Io.Dir.cwd();
    const io = proc.io;
    const a = proc.arena.allocator();
    try cwd.createDirPath(io, project);
    try cwd.createDirPath(io, project ++ "/render/materials/表面");
    for ([_][]const u8{ "brass.zig", "matte.zig", "ceramic.zig" }) |name|
        try cwd.writeFile(io, .{ .sub_path = try std.fs.path.join(a, &.{ project, "render/materials/表面", name }), .data = source });
    original_style = try cwd.readFileAlloc(io, "layouts/main.zss", a, .limited(64 * 1024));
    try cwd.writeFile(io, .{ .sub_path = style_path, .data = original_style });
    try cwd.createDirPath(io, scenario.state ++ "/config");
    try cwd.writeFile(io, .{ .sub_path = main, .data = source });
    for (names, &paths) |name, *out| {
        const path = try std.fs.path.join(a, &.{ project, name });
        try cwd.writeFile(io, .{ .sub_path = path, .data = "" });
        out.* = try cwd.realPathFileAlloc(io, path, a);
    }
    try cwd.writeFile(io, .{ .sub_path = scenario.state ++ "/config/preferences.json", .data = "{}" });
}
fn checkDisk(app: *App, expected: []const u8) !void {
    const data = try std.Io.Dir.cwd().readFileAlloc(app.process.io, main, app.allocator, .limited(32 * 1024));
    defer app.allocator.free(data);
    if (!std.mem.eql(u8, expected, data)) return error.DiskContentsChanged;
}
fn option(s: *App.Surface, change: Options.Change) !void {
    try events.click(s, try events.target(s, .{ .editor_option = change }));
}
fn snapshot(app: *App, name: []const u8) !void {
    try capture.save(app.process.io, app.allocator, app.desk.main.renderer, name);
}
fn checkTarget(s: *App.Surface, p: ui.Point, expected: ui.Action) !void {
    const hit = s.controls.hit(p) orelse return error.NoHit;
    if (!expected.same(hit.action)) {
        std.debug.print("At {any} found {any} wanted {any}\n", .{ p, hit.action, expected });
        return error.WrongHit;
    }
}
fn checkThumb(s: *App.Surface, bounds: ui.Rect, heat: f32, held: bool) !void {
    const expected = s.list.theme.scrollThumb(heat, held);
    for (s.list.commands.items) |cmd| {
        if (cmd.paint != .rectangle or !std.meta.eql(cmd.bounds, bounds.inset(1))) continue;
        if (!std.meta.eql(cmd.paint.rectangle.color, expected)) {
            std.debug.print("Scrollbar at {any}: expected {any}, got {any}, hover {any}, pressed {any}\n", .{ bounds, expected, cmd.paint.rectangle.color, s.controls.hover, s.controls.pressed });
            return error.BadThumbColor;
        }
        return;
    }
    return error.MissingThumb;
}
fn checkArrows(app: *App, visible: bool) !void {
    const lane = app.layer.view.foldColumn();
    var count: usize = 0;
    for (app.desk.main.list.commands.items) |cmd| {
        if (cmd.bounds.x < lane.x or ui.right(cmd.bounds) > ui.right(lane) or cmd.bounds.intersect(lane).empty()) continue;
        if (cmd.paint == .rectangle) return error.FoldBackground;
        if (cmd.paint == .icon and (cmd.paint.icon.kind == .down or cmd.paint.icon.kind == .right)) {
            if (cmd.bounds.width < 16) return error.SmallFoldIcon;
            count += 1;
        }
    }
    if (visible and count < 2) {
        const s = &app.desk.main;
        std.debug.print("Fold lane {any}, pointer {any}, focused {}, overlay {s}, arrows {d}\n", .{ lane, s.controls.pointer, s.focused, @tagName(app.overlay.mode), count });
        return error.MissingColumnArrows;
    }
    if (!visible and count != 0) return error.StuckArrow;
}
fn writeRules(app: *App, rules: []const u8) !void {
    const bytes = try std.mem.concat(app.allocator, u8, &.{ original_style, "\n", rules });
    defer app.allocator.free(bytes);
    try std.Io.Dir.cwd().writeFile(app.process.io, .{ .sub_path = style_path, .data = bytes });
}

fn customSegment(app: *App) bool {
    for (app.desk.main.list.commands.items) |draw| {
        if (draw.paint != .rectangle) continue;
        const face = draw.paint.rectangle;
        if (face.material == .button_cap and face.radius == 2 and face.intensity == 0.67 and
            std.meta.eql(face.color, ui.rgb(0xcedacf))) return true;
    }
    return false;
}

fn customPanel(app: *App) bool {
    var surface = false;
    var label = false;
    for (app.desk.main.list.commands.items) |draw| switch (draw.paint) {
        .rectangle => |r| {
            // The dock reserves one pixel inside the shared 3dp outline.
            if (r.material == .matte and r.radius == 2 and std.meta.eql(r.color, ui.rgb(0xf4f7f3))) surface = true;
        },
        .text => |t| {
            if (t.size == 13.5 and std.meta.eql(t.color, ui.rgb(0x263e2f))) label = true;
        },
        else => {},
    };
    return surface and label;
}

fn checkStyle(app: *App, style: ui.RenderStyle, theme: ui.Theme) !void {
    const list = &app.desk.main.list;
    if (list.render_style != style or app.render_style != style or list.theme != theme) return error.WrongRenderStyle;
    const frame = &app.layer.frame;
    var title = false;
    var footer = false;
    var button = false;
    for (list.commands.items) |draw| {
        if (draw.paint == .rect_batch) {
            const expected = app.code_colors.palette(theme, app.layer.ws.doc().index.lang);
            const palette = draw.paint.rect_batch.colors;
            if (palette.len != expected.rgb.len) return error.MissingMinimapPalette;
            for (palette, expected.rgb) |got, want| if (!std.meta.eql(got, want)) return error.StaleMinimapPalette;
            continue;
        }
        if (draw.paint != .rectangle) continue;
        const mat = draw.paint.rectangle.material;
        const r = draw.bounds.intersect(draw.clip);
        if (mat == .chrome or mat == .panel) return error.UnresolvedChrome;
        if (style != .mica and (mat == .mica or mat == .mica_alt)) return error.LeakedMica;
        if (style != .matte and (mat == .matte or mat == .button_cap or mat == .matte_control)) return error.LeakedMatte;
        if (style == .minimal and (mat == .control_knob or mat == .keycap)) return error.LeakedRelief;
        if (mat == .button_cap) button = true;
        if (mat != style.chrome()) continue;
        if (std.meta.eql(r, frame.bounds(.title))) title = true;
        if (std.meta.eql(r, frame.bounds(.bottom))) footer = true;
    }
    if (!title or !footer or (style == .matte and !button)) return error.MissingStyledSurface;
}

/// Refuse writes in this window only. Command handlers must leave the
/// live theme, device, editor behaviour and font preview untouched.
fn checkFailedPreferences(app: *App) !void {
    const session = &app.layer.session;
    const saved = session.storage;
    var unavailable = saved.*;
    unavailable.problem = error.AccessDenied;
    session.storage = &unavailable;
    defer session.storage = saved;
    const before = Preferences.snapshot(app);
    const changes = [_]ui.Command{
        if (before.language == .zh) .language_en else .language_zh,
        if (before.theme == .dark) .theme_light else .theme_dark,
        .style_minimal,
        .menu_search_on,
        .animation,
        .minimap,
        .sound,
        .word_wrap,
        .larger,
    };
    for (changes) |change| {
        if (app.command(change)) |_| return error.ExpectedSettingsFailure else |err| {
            if (err != error.MissingStateDirectory) return err;
        }
        if (!std.meta.eql(before, Preferences.snapshot(app))) return error.UnsavedPreferenceApplied;
    }
}

/// Exercise the native composition lifecycle on this HWND only. Inject the
/// transient string and result without changing the user's keyboard layout.
fn checkPreedit(app: *App) !bool {
    const s = &app.desk.main;
    const hwnd = s.window.hwnd;
    const ime = &s.window.ime;
    const doc = app.layer.ws.doc();
    const view = &app.layer.view;
    const start = doc.at(7, 14);
    switch (ime_step) {
        0 => {
            doc.select(start, start + "scaled".len);
            _ = api.SendMessageW(hwnd, api.WM_IME_STARTCOMPOSITION, 0, 0);
            if (!ime.active) return error.InlineImeNotClaimed;
            try ime.setPreedit(std.unicode.utf8ToUtf16LeStringLiteral("zhongwen"), 5);
        },
        1 => {
            if (!events.drawnText(s, "zhongwen")) return error.PreeditNotDrawn;
            if (doc.dirty() or !std.mem.eql(u8, doc.selection(), "scaled") or
                !std.mem.eql(u8, doc.text(), source)) return error.PreeditModifiedSource;
            const at = events.codePoint(app, start);
            const x = at.x + (5 - 0.82) * view.cell;
            const y = at.y - view.line_height * 0.5;
            try events.checkInputCaret(s, ui.rect(x - 1, y - 1, 2, 2));
            _ = api.SendMessageW(hwnd, api.WM_IME_ENDCOMPOSITION, 0, 0);
            if (ime.active or ime.preview() != null or doc.dirty() or
                !std.mem.eql(u8, doc.selection(), "scaled")) return error.PreeditCancel;
            _ = api.SendMessageW(hwnd, api.WM_IME_STARTCOMPOSITION, 0, 0);
            try events.send(s, .{ .ime_commit = "中文" });
            _ = api.SendMessageW(hwnd, api.WM_IME_ENDCOMPOSITION, 0, 0);
            if (!std.mem.eql(u8, doc.line(7), "        const 中文 = linear * @as(Color, @splat(exposure));"))
                return error.PreeditCommit;
            try doc.undo(false);
            if (doc.dirty() or !std.mem.eql(u8, doc.text(), source)) return error.PreeditUndo;
            doc.move(start, false);
        },
        else => {
            if (events.drawnText(s, "zhongwen")) return error.StalePreedit;
            std.debug.print("Inline IME preview, cursor, cancel, commit and single undo OK\n", .{});
            return true;
        },
    }
    ime_step += 1;
    s.request();
    return false;
}

pub fn exercise(app: *App, resize: anytype) !void {
    const now = app.time();
    if (now < next) return;
    next = now + 0.03;
    const s = &app.desk.main;
    const layer = app.layer;
    const ws = &layer.ws;
    const view = &layer.view;
    const doc = ws.doc();
    const options = app.editor_options;
    const dock = &layer.frame.dock;
    const group = dock.find(.doc(0)).?;
    const body = view.content();
    const point = ui.Point{ .x = ui.cx(body), .y = ui.cy(body) };
    const panel = &layer.settings.panel;
    const config = app.layers.storage.dir(.config).?;
    errdefer std.debug.print("Editor stage {d} error. Current file {s}, {s}\n", .{ stage, ws.doc().name(), app.overlay.notifications.latest() orelse "-" });
    if (stage != 0 and now - last > 18) return error.EditorTimeout;
    switch (stage) {
        0 => {
            if (app.render_style != .matte or s.list.render_style != .matte) return error.ExpectedDefaultMatte;
            if (app.light_mode != .focus or s.list.light_mode != .focus) return error.ExpectedDefaultFocusLight;
            app.sound.enabled = false;
            view.reduced = true;
            try checkFailedPreferences(app);
            try app.command(.layout_reset);
            view.minimap = false;
            app.selectItem(.doc(0));
            if (!std.mem.eql(u8, doc.text(), source) or options.auto_save != .off or options.wrap != .viewport or options.rowLimit() != 2 or !options.parameter_hints or !options.type_hints or options.line_blame) return error.EditorDefaults;
            if (dock.nodes[group].tabs().rows != 1) return error.UnneededTabRow;
            // The scrollbar checks need a long unwrapped document. Turn
            // the defaults off, then exercise re-enabling each preference.
            try app.command(.word_wrap);
            try app.act(.{ .editor_option = .parameter_hints });
            try app.act(.{ .editor_option = .type_hints });
            try events.send(s, .focus_gained);
            try events.send(s, .pointer_left);
        },
        1 => {
            try checkThumb(s, view.bar, 0, false);
            try checkThumb(s, view.hbar, 0, false);
            try snapshot(app, "editor-scrollbars-idle");
            if (view.max_x <= 0 or view.max_y <= 0 or view.bar.width < 16 or view.hbar.height < 16) return error.NarrowScrollbars;
            const v = view.verticalTrack();
            const h = view.horizontalTrack();
            const edge = ui.Point{ .x = v.x + 1.5, .y = v.y + v.height * 0.85 };
            const bottom = ui.Point{ .x = ui.right(h) - 6, .y = h.y + 1.5 };
            try checkTarget(s, edge, .vscroll);
            try checkTarget(s, bottom, .hscroll);
            try events.click(s, edge);
            try events.click(s, bottom);
            if (doc.scroll_y < view.max_y * 0.65 or doc.scroll_x < view.max_x * 0.8) return error.TrackClick;
        },
        2 => {
            try events.drag(s, .{ .x = ui.right(view.bar) - 2, .y = ui.cy(view.bar) }, .{ .x = view.bar.x, .y = view.bounds.y }, false);
            try events.drag(s, .{ .x = ui.cx(view.hbar), .y = ui.bottom(view.hbar) - 2 }, .{ .x = body.x, .y = view.hbar.y }, false);
            if (doc.scroll_x > 1 or doc.scroll_y > 1) return error.ThumbDrag;
            try events.move(s, .{ .x = view.bar.x + 2, .y = view.bar.y + 3 });
        },
        3 => {
            // A native move can supersede injected input between frames.
            // Re-enter the hit area and wait for a paint before reading it.
            if (!view.bar.contains(s.controls.pointer)) {
                try events.move(s, .{ .x = view.bar.x + 2, .y = view.bar.y + 3 });
                return;
            }
            try checkThumb(s, view.bar, 1, false);
            try snapshot(app, "editor-scrollbars");
            try events.mouseLeft(s, .{ .x = ui.cx(view.bar), .y = ui.cy(view.bar) }, true);
        },
        4 => {
            try checkThumb(s, view.bar, 1, true);
            try snapshot(app, "editor-scrollbars-held");
            try events.mouseLeft(s, .{ .x = ui.cx(view.bar), .y = ui.cy(view.bar) }, false);
            try events.key(s, 0xbb, ctrl);
            try events.key(s, 0xbd, ctrl);
            try events.key(s, 0x6b, ctrl);
            if (view.font_size != 15) return error.OldFontKeys;
            try events.wheelWith(s, point, 60, ctrl);
            if (view.font_size != 15) return error.PartialWheelStep;
            try events.wheelWith(s, point, 60, ctrl);
            if (view.font_size != 16) return error.ZoomIn;
            try events.wheelWith(s, point, -240, ctrl);
            if (view.font_size != 14) return error.ZoomOut;
            const p = try Preferences.read(app.process.io, app.allocator, config, null);
            if (p.font_size != 14) return error.LostFontSize;
            try events.key(s, '0', ctrl);
            if (view.font_size != 15) return error.ZoomReset;
            try events.key(s, 'Z', .{ .alt = true });
            try app.command(.minimap);
            for (paths) |path| try app.openFile(path);
            app.selectItem(.doc(0));
        },
        5 => {
            if (options.wrap != .viewport or view.max_x != 0 or doc.visibleLines() <= doc.lineCount() or view.map.width == 0) return error.NoWrap;
            if (dock.nodes[group].tabs().rows != 2) return error.MissingRows;
            for ([_]ui.Icon{ .zig, .c, .cpp, .python, .java }) |kind| {
                for (s.list.commands.items) |cmd| {
                    if (cmd.paint == .icon and cmd.paint.icon.kind == kind and cmd.bounds.y < view.bounds.y and !cmd.bounds.intersect(cmd.clip).empty()) break;
                } else return error.MissingLanguageIcon;
            }
            if (@abs(layer.frame.body(.doc(0)).y - view.bounds.y) > 1) return error.Overlap;
            try checkTarget(s, .{ .x = view.bar.x + 1.5, .y = ui.cy(view.bar) }, .vscroll);
            try checkTarget(s, .{ .x = view.bar.x - 2, .y = ui.cy(view.bar) }, .map);
            var batches: usize = 0;
            for (s.list.commands.items) |cmd| {
                if (cmd.paint != .rect_batch) continue;
                if (!cmd.batched() or cmd.paint.rect_batch.items.len == 0) return error.EmptyMinimap;
                batches += 1;
            }
            if (batches != 1) return error.ExpectedSingleMinimapBatch;
            const map_x = ui.cx(view.map);
            const caret_before = doc.caret.pos;
            try events.drag(s, .{ .x = map_x, .y = ui.cy(view.viewport) }, .{ .x = map_x, .y = ui.bottom(view.map) - 1 }, false);
            if (view.max_y <= 0 or doc.scroll_y != view.max_y or doc.caret.pos != caret_before) return error.MinimapDrag;
            try events.click(s, .{ .x = map_x, .y = view.map.y + 1 });
            if (doc.scroll_y != 0 or doc.caret.pos != caret_before) return error.MinimapJump;
            original_width = doc.wrapping.width;
            const v = doc.wrapping.visual(doc, 5, 0) + 1;
            const dest = ui.Point{ .x = body.x + view.cell * 12, .y = body.y + 10 + (ui.f(v) + 0.5) * view.line_height };
            for (s.controls.hits.items) |hit| {
                if (hit.action == .fold and hit.action.fold == 6 and hit.bounds.x < body.x) {
                    if (hit.bounds.width < 24) return error.SmallFoldTarget;
                    try checkTarget(s, .{ .x = hit.bounds.x + 1, .y = ui.cy(hit.bounds) }, .{ .fold = 6 });
                    try checkTarget(s, .{ .x = hit.bounds.x - 2, .y = ui.cy(hit.bounds) }, .{ .gutter = 6 });
                    break;
                }
            } else return error.NoFoldTarget;
            for (s.list.commands.items) |cmd| {
                if (cmd.bounds.x >= body.x or cmd.bounds.x < view.bounds.x) continue;
                if (cmd.paint == .icon and cmd.bounds.y <= dest.y and ui.bottom(cmd.bounds) > dest.y) return error.SoftWrapIcon;
                if (cmd.paint == .rectangle and cmd.bounds.width <= 1.2 and cmd.bounds.height >= view.bounds.height) return error.GutterDivider;
            }
            try events.click(s, dest);
            if (doc.location().row != 5 or doc.displayLocation().row != v or doc.displayLocation().col != 12) return error.WrappedClick;
            try events.key(s, api.VK_HOME, .{});
            if (doc.displayLocation().row != v) return error.WrappedHome;
            try events.key(s, api.VK_UP, .{});
            try events.key(s, api.VK_END, .{});
            if (doc.displayLocation().row != v - 1 or !doc.caret.trailing) return error.WrappedEnd;
            try events.key(s, api.VK_DOWN, .{ .shift = true });
            if (!doc.caret.selected() or doc.displayLocation().row != v) return error.WrappedShiftDown;
            try events.click(s, dest);
            doc.move(doc.at(5, original_width + 10), false);
            const pos = doc.location();
            try events.key(s, 'D', ctrl);
            if (doc.lineCount() != std.mem.countScalar(u8, source, '\n') + 2 or !std.mem.eql(u8, doc.line(5), doc.line(6)) or doc.location().row != 6 or doc.location().col != pos.col) return error.NoDuplicate;
            try events.key(s, 'Z', ctrl);
            if (doc.dirty() or !std.mem.eql(u8, doc.text(), source)) return error.BadUndo;
            doc.move(doc.at(7, 14), false);
            try events.send(s, .pointer_left);
        },
        6 => {
            if (!try checkPreedit(app)) return;
            try checkArrows(app, false);
            const at = view.popupOrigin(doc);
            try events.checkInputCaret(s, ui.rect(at.x - 1, at.y - view.line_height - 1, 2, 2));
            try snapshot(app, "editor-wrapped-tabs");
            const lane = view.foldColumn();
            // Enter over an ordinary line, not over an existing arrow.
            try events.move(s, .{ .x = ui.cx(lane), .y = lane.y + 10 + view.line_height * 0.5 });
        },
        7 => {
            const lane = view.foldColumn();
            if (!lane.contains(s.controls.pointer)) {
                try events.move(s, .{ .x = ui.cx(lane), .y = lane.y + 10 + view.line_height * 0.5 });
                return;
            }
            try checkArrows(app, true);
            try events.move(s, try events.target(s, .{ .fold = 6 }));
        },
        8 => {
            if (!view.foldColumn().contains(s.controls.pointer)) {
                try events.move(s, try events.target(s, .{ .fold = 6 }));
                return;
            }
            try checkArrows(app, true);
            try snapshot(app, "editor-fold-hover");
            try events.move(s, .{ .x = body.x + 2, .y = ui.cy(body) });
        },
        9 => {
            try checkArrows(app, false);
            const top = try events.tab(s, .doc(0));
            for (s.controls.hits.items) |hit| {
                if (hit.action != .dock or hit.action.dock != .tab or hit.bounds.y <= top.y) continue;
                const index = hit.action.dock.tab.document() orelse continue;
                try events.click(s, try events.tab(s, .doc(index)));
                if (ws.active != index) return error.WrongTab;
                break;
            } else return error.MissingSecondRow;
            try resize(s, 850, 690);
        },
        10 => {
            _ = try events.tab(s, .doc(ws.active));
            app.selectItem(.doc(0));
        },
        11 => {
            if (doc.wrapping.width >= original_width or view.max_x != 0 or doc.location().row != 7) return error.BadResize;
            const at = view.popupOrigin(doc);
            try events.checkInputCaret(s, ui.rect(at.x - 1, at.y - view.line_height - 1, 2, 2));
            try events.key(s, 0xdb, .{ .control = true, .shift = true });
        },
        12 => {
            if (!doc.index.folds.at(6).?.closed) return error.WrappedFold;
            try checkArrows(app, false);
            try snapshot(app, "editor-narrow");
            try events.key(s, 0xdd, .{ .control = true, .shift = true });
            try resize(s, 1360, 854);
            try events.key(s, api.VK_OEM_COMMA, ctrl);
        },
        13 => {
            if (!app.settingsFocused()) return error.NoSettings;
            try events.click(s, try events.target(s, .{ .setting = .{ .category = 1 } }));
            panel.keepVisible(.type_hints);
        },
        14 => {
            try snapshot(app, "editor-inlay-settings");
            try option(s, .{ .save = .after_delay });
            try events.click(s, try events.target(s, .{ .setting_select = .delay }));
        },
        15 => {
            if (layer.settings.selector.active != .delay) return error.ClosedDropdown;
            try snapshot(app, "editor-dropdown");
            try events.key(s, api.VK_DOWN, .{});
        },
        16 => {
            if (layer.settings.selector.choice.selected == layer.settings.selector.choice.highlight) return error.SelectionMovedWithHighlight;
            try snapshot(app, "editor-dropdown-hover");
            try events.click(s, try events.target(s, .{ .select_row = 0 }));
            if (layer.settings.selector.active != null or app.editor_options.delay_ms != 500) return error.NoMouseChoice;
            panel.keepVisible(.wrap_column);
        },
        17 => {
            // Repaint after dismissing the menu so the controls behind
            // it have registered their hit rectangles again.
            try option(s, .parameter_hints);
            if (!app.editor_options.parameter_hints or app.editor_options.type_hints) return error.NoParameterHints;
            try option(s, .type_hints);
            if (!app.editor_options.parameter_hints or !app.editor_options.type_hints) return error.NoTypeHints;
            if (!ws.matching.ignore_case) return error.SearchDefault;
            try option(s, .ignore_case);
            if (app.editor_options.ignore_case or ws.matching.ignore_case) return error.SearchCaseNotApplied;
            try option(s, .line_blame);
            if (!app.editor_options.line_blame) return error.NoLineBlame;
            try option(s, .remote);
            if (!app.editor_options.remote_save) return error.RemoteOptIn;
            try option(s, .remote);
            try option(s, .{ .wrap = .column });
            try events.click(s, try events.target(s, .{ .setting_select = .wrap_column }));
            try events.key(s, api.VK_END, .{});
            try events.key(s, api.VK_ESCAPE, .{});
            if (layer.settings.selector.active != null or app.editor_options.wrap_column != 100) return error.EscapeCommitted;
            try events.key(s, api.VK_DOWN, .{});
        },
        18 => {
            if (layer.settings.selector.active != .wrap_column) return error.KeyboardSelect;
            try events.key(s, api.VK_HOME, .{});
            try events.key(s, api.VK_RETURN, .{});
            if (layer.settings.selector.active != null or app.editor_options.wrap_column != 80) return error.NoKeyboardChoice;
            panel.keepVisible(.tab_rows);
        },
        19 => {
            try option(s, .{ .rows = 2 });
            layer.frame.status.place(.git, .left);
            layer.frame.status.place(.graph, .left);
            layer.frame.status.place(.bookmarks, .left);
            for (ws.entries(), 0..) |entry, id| {
                if (entry.folder and std.mem.eql(u8, std.fs.path.basename(entry.path), "表面")) {
                    layer.browser.enter(id);
                    break;
                }
            } else return error.MissingBrowserFolder;
            try events.send(s, .pointer_left);
        },
        20 => {
            if (options.auto_save != .after_delay or options.delay_ms != 500 or options.remote_save or options.wrap != .column or options.wrap_column != 80 or options.rowLimit() != 2) return error.BadSelections;
            for ([_]ui.Rect{ layer.frame.left_bar, layer.frame.right_bar }) |rail| {
                var grain = false;
                var caps: usize = 0;
                for (s.list.commands.items) |cmd| {
                    if (cmd.paint != .rectangle or cmd.bounds.intersect(rail).empty()) continue;
                    if (std.meta.eql(cmd.bounds, rail) and cmd.paint.rectangle.material == .matte) grain = true;
                    if (cmd.paint.rectangle.material == .button_cap) caps += 1;
                }
                if (!grain or caps < 3) return error.RailSurface;
            }
            for (s.list.commands.items) |cmd| {
                if (cmd.paint != .text or cmd.bounds.intersect(layer.frame.bounds(.bottom)).empty()) continue;
                if (std.mem.startsWith(u8, cmd.paint.text.value, "1  ")) return error.NumberedView;
                if (std.mem.endsWith(u8, cmd.paint.text.value, " px")) return error.FooterFontSize;
            }
            const files = &layer.browser;
            const tile = for (s.controls.hits.items) |hit| {
                if (hit.action == .browser and hit.action.browser == .select) break hit;
            } else return error.NoThumbnailHit;
            const at = ui.Point{ .x = ui.cx(tile.bounds), .y = ui.cy(tile.bounds) };
            try checkTarget(s, at, tile.action);
            const original_font = view.font_size;
            if (!files.cells(files.view).grid) return error.NoThumbnailGrid;
            if (thumbnail_before == null) {
                try snapshot(app, "editor-options");
                thumbnail_before = tile.bounds;
                try events.wheelWith(s, at, 60, ctrl);
                if (files.thumbnail_percent != 100) return error.FractionalThumbnailZoom;
                try events.wheelWith(s, at, 300, ctrl);
                if (files.thumbnail_percent != 130 or original_font != view.font_size) return error.NoThumbnailZoom;
                last = app.time();
                next = last + 0.21;
                app.desk.startAnimation(last, 0.36);
                return;
            }
            if (files.thumbnail_percent != 130 or tile.bounds.width <= thumbnail_before.?.width or tile.bounds.height < thumbnail_before.?.height) return error.ThumbnailNotRepainted;
            try snapshot(app, "browser-130");
            try events.wheelWith(s, at, -360, ctrl);
            if (files.thumbnail_percent != 100 or original_font != view.font_size) return error.BrowserChangedEditorFont;
            const leaf = layer.browser.dir orelse return error.NoBreadcrumb;
            const ancestor = ws.entries()[ws.entries()[leaf].parent.?].parent.?;
            try events.click(s, try events.target(s, .{ .browser = .{ .crumb = ancestor } }));
            if (layer.browser.dir != ancestor or layer.browser.selected != null) return error.BreadcrumbDidNotNavigate;
            layer.browser.navigate(ws.mutableEntries(), .back);
            if (layer.browser.dir != leaf) return error.BreadcrumbHistory;
            app.selectItem(.settings);
            layer.frame.status = .{};
            const p = try Preferences.read(app.process.io, app.allocator, config, null);
            if (!p.editor.parameter_hints or !p.editor.type_hints or p.editor.ignore_case or !p.editor.line_blame or !std.meta.eql(options, p.editor)) return error.LostSettings;
            app.editor_options = .{};
            ws.matching.ignore_case = app.editor_options.ignore_case;
            p.apply(app);
            if (ws.matching.ignore_case != p.editor.ignore_case) return error.StaleSearchMode;
            try events.key(s, 'W', ctrl);
            app.selectItem(.doc(0));
        },
        21 => {
            if (doc.wrapping.width > 80 or doc.wrapping.width == 0 or dock.nodes[group].tabs().rows != 2) return error.WrongColumn;
            if (layer.language.manager.forDoc(ws, doc)) |slot| {
                if (slot.state == .starting) return;
                if (slot.state != .ready or !slot.inlay) std.debug.print("No Zig parameter provider available for this fixture.\n", .{});
                if (slot.state == .ready and slot.inlay) {
                    for (s.list.commands.items) |cmd| {
                        if (cmd.paint != .text or !std.mem.eql(u8, cmd.paint.text.value, "position:")) continue;
                        try snapshot(app, "editor-parameters");
                        try events.click(s, .{ .x = ui.cx(cmd.bounds), .y = ui.cy(cmd.bounds) });
                        if (doc.caret.pos != std.mem.find(u8, source, "0.68").?) return error.WrongParameterHit;
                        break;
                    } else return;
                }
            }
            if (doc.dirty() or !std.mem.eql(u8, doc.text(), source)) return error.ParameterSourceChanged;
            try events.key(s, 'Z', .{ .alt = true });
            if (app.editor_options.wrap != .off) return error.StuckWrap;
            try events.key(s, 'Z', .{ .alt = true });
            if (app.editor_options.wrap != .column) return error.LostColumnMode;
            try app.command(.multi_row_tabs);
            if (app.editor_options.rowLimit() != 1) return error.TabsStuck;
            try app.command(.multi_row_tabs);
            if (app.editor_options.rowLimit() != 2) return error.LostRowLimit;
            doc.move(0, false);
            try events.typeText(s, "// saved");
            if (!doc.dirty()) return error.NoEdit;
        },
        22 => {
            try checkDisk(app, source);
            try events.typeText(s, " by timer");
            saved_at = api.GetTickCount64();
        },
        23 => {
            if (doc.dirty()) return;
            if (api.GetTickCount64() - saved_at < 500) return error.SavedTooSoon;
            try checkDisk(app, "// saved by timer" ++ source);
            try app.act(.{ .editor_option = .{ .save = .focus_lost } });
            try events.send(s, .focus_gained);
            doc.move(0, false);
            try events.typeText(s, "// focus ");
        },
        24 => {
            if (!doc.dirty() or doc.autosave.job != null) return error.SavedWhileFocused;
            app.selectItem(.doc(1));
        },
        25 => {
            if (ws.tabs.items[0].dirty()) return;
            try checkDisk(app, "// focus // saved by timer" ++ source);
            app.selectItem(.doc(0));
            try events.typeText(s, "!");
            try events.send(s, .focus_lost);
        },
        26 => {
            if (doc.dirty()) return;
            try events.send(s, .focus_gained);
            try checkDisk(app, "// focus !// saved by timer" ++ source);
            try app.command(.new_file);
            try events.typeText(s, "untitled");
            app.selectItem(.doc(0));
        },
        27 => {
            const draft = &ws.tabs.items[ws.tabs.items.len - 1];
            if (!draft.untitled or !draft.dirty() or draft.autosave.job != null or draft.autosave.observed != null) return error.DraftSaved;
            while (draft.dirty()) try draft.undo(false);
            try std.Io.Dir.cwd().writeFile(app.process.io, .{ .sub_path = main, .data = "external\n" });
            try events.typeText(s, "?");
            app.selectItem(.doc(1));
        },
        28 => {
            const conflict = &ws.tabs.items[0];
            if (!conflict.autosave.blocked) return;
            if (!conflict.dirty() or conflict.autosave.job != null) return error.WrongConflictState;
            try checkDisk(app, "external\n");
            try conflict.undo(false);
            if (conflict.dirty()) return error.ConflictUndo;
            app.selectItem(.doc(0));
            try app.command(.auto_save);
            if (app.editor_options.auto_save != .off) return error.AutoSaveToggle;
            try app.command(.auto_save);
            if (app.editor_options.auto_save != .focus_lost) return error.PreferenceLost;
            try app.command(.auto_save);
            try app.command(.language_en);
            try app.command(.theme_light);
            try app.command(.settings);
            panel.keepVisible(.tab_rows);
        },
        29 => {
            try snapshot(app, "editor-options-light");
            try events.key(s, 'W', ctrl);
            app.selectItem(.doc(0));
            if (app.editor_options.wrap != .off) try app.command(.word_wrap);
            doc.move(0, false);
            try events.send(s, .pointer_left);
        },
        30 => {
            if (s.list.theme != .light) return error.ExpectedLight;
            try checkThumb(s, view.bar, 0, false);
            try checkThumb(s, view.hbar, 0, false);
            try snapshot(app, "editor-scrollbars-light");
            try checkStyle(app, .matte, .light);
            try app.command(.style_mica);
            try app.command(.settings);
            panel.jump(0);
        },
        31 => {
            try checkStyle(app, .mica, .light);
            try snapshot(app, "style-mica-settings-light");
            try events.click(s, try events.target(s, .cmd(.style_matte)));
            if (!app.settingsFocused()) return error.StyleLostFocus;
            try events.send(s, .pointer_left);
        },
        32 => {
            try checkStyle(app, .matte, .light);
            try snapshot(app, "style-matte-settings-light");
            try events.click(s, try events.target(s, .{ .light_mode = .off }));
            if (!app.settingsFocused() or app.light_mode != .off) return error.MissingLightSwitch;
            s.controls.keyboard = .{ .light_mode = .off };
            try events.key(s, api.VK_RIGHT, .{});
            if (app.light_mode != .fixed) return error.ExpectedFixedLighting;
            const prefs = try Preferences.read(app.process.io, app.allocator, config, null);
            if (prefs.render_style != .matte or prefs.theme != .light or prefs.light_mode != .fixed) return error.StyleNotSaved;
            app.setRenderStyle(.mica);
            app.setLightMode(.dynamic);
            prefs.apply(app);
            if (app.render_style != .matte or app.light_mode != .fixed) return error.StyleNotRestored;
            s.controls.keyboard = .{ .light_mode = .fixed };
            try events.key(s, api.VK_RIGHT, .{});
            if (app.light_mode != .dynamic) return error.ExpectedMovingLighting;
            try events.key(s, api.VK_RIGHT, .{});
            if (app.light_mode != .focus) return error.MissingFocusLighting;
            const focused = try Preferences.read(app.process.io, app.allocator, config, null);
            if (focused.light_mode != .focus) return error.FocusLightingNotSaved;
            try events.key(s, api.VK_LEFT, .{});
            if (app.light_mode != .dynamic) return error.CannotLeaveFocusLighting;
            try events.click(s, try events.target(s, .{ .light_mode = .focus }));
            if (app.light_mode != .focus) return error.CannotClickFocusLighting;
            s.controls.keyboard = .cmd(.style_matte);
            try events.key(s, api.VK_RIGHT, .{});
        },
        33 => {
            try checkStyle(app, .minimal, .light);
            try snapshot(app, "style-minimal-settings-light");
            try events.key(s, api.VK_LEFT, .{});
            try app.command(.language_zh);
            try app.command(.theme_dark);
        },
        34 => {
            try checkStyle(app, .matte, .dark);
            try snapshot(app, "style-matte-settings");
            try events.key(s, 'W', ctrl);
            app.selectItem(.doc(0));
        },
        35 => {
            try checkStyle(app, .matte, .dark);
            if (!try @import("lighting.zig").checkInput(app, &focus_step)) return;
            try snapshot(app, "style-matte");
            try @import("lighting.zig").verify(app, "dark");
            try events.key(s, 'P', .{ .control = true, .shift = true });
            try events.typeText(s, "style_minimal");
        },
        36 => {
            if (!ui.Action.same(.cmd(.style_minimal), app.overlay.current())) return error.StyleNotSearchable;
            try events.key(s, api.VK_RETURN, .{});
        },
        37 => {
            try checkStyle(app, .minimal, .dark);
            try snapshot(app, "style-minimal");
            try app.command(.style_mica);
        },
        38 => {
            try checkStyle(app, .mica, .dark);
            try snapshot(app, "style-mica");
            try app.command(.style_matte);
            try app.command(.theme_light);
        },
        39 => {
            try checkStyle(app, .matte, .light);
            try snapshot(app, "style-matte-light");
            try @import("lighting.zig").verify(app, "light");
            try app.command(.style_minimal);
        },
        40 => {
            try checkStyle(app, .minimal, .light);
            try snapshot(app, "style-minimal-light");
            try app.command(.style_matte);
            try app.command(.settings);
            panel.jump(0);
            try events.send(s, .pointer_left);
        },
        41 => {
            if (layer.style_error != null or !layer.frame.ui.sheet.active or customSegment(app)) return error.BadStyleBaseline;
            try writeRules(app,
                \\@panel { background-light: #eef0ed; }
                \\#editor { background-light: #f4f7f3; border-radius: 3dp; color-light: #263e2f; font-size: 13.5dp; }
                \\@segment.matte:selected { background-light: #cedacf; border-radius: 2dp; intensity: 0.67; }
                \\@dropdown.matte { border-radius: 2dp; }
            );
        },
        42 => {
            if (layer.style_error != null) return error.InvalidLiveStyle;
            if (!customSegment(app)) return;
            if (!customPanel(app)) return error.BadPanelCascade;
            try snapshot(app, "style-live-override");
            try writeRules(app, "@button {extends: @dropdown;} #dock-tabs {height: 48dp;}");
        },
        43 => {
            if (layer.style_error == null) return;
            if (!customSegment(app) or !customPanel(app) or layer.frame.tab_height != 30) return error.PartialStyleUpdate;
            try writeRules(app, "");
        },
        44 => {
            if (layer.style_error != null or customSegment(app)) return;
            if (customPanel(app)) return error.StalePanelStyle;
            if (!app.settingsFocused()) return error.StyleLostFocus;
            try events.click(s, try events.target(s, .{ .setting_select = .ui_font }));
        },
        45 => {
            if (layer.settings.selector.active == null) return error.ClosedDropdown;
            try snapshot(app, "style-matte-dropdown-light");
            try events.key(s, api.VK_ESCAPE, .{});
            try events.key(s, 'W', ctrl);
            app.selectItem(.doc(0));
            try app.command(.theme_dark);
            try events.key(s, api.VK_SHIFT, .{ .shift = true });
            try events.key(s, api.VK_SHIFT, .{ .shift = true });
            try events.key(s, api.VK_TAB, .{});
            try events.typeText(s, ".");
            try events.key(s, api.VK_DOWN, .{});
            try events.send(s, .pointer_left);
        },
        46 => {
            const o = &app.overlay;
            if (o.mode != .search or o.scope != .files or o.count <= 10 or o.selected != 1) {
                std.debug.print("Global search: {s} {s} [{s}], {d} results, selection {d}\n", .{ @tagName(o.mode), @tagName(o.scope), o.value(), o.count, o.selected });
                return error.BadGlobalSearch;
            }
            if (o.bounds.width < 740 or o.bounds.height < 510) return error.SearchTooSmall;
            try events.checkInputCaret(s, o.bounds);
            try snapshot(app, "search-everywhere");
            const count = o.count;
            try events.click(s, try events.target(s, .cmd(.search_panel)));
            const search = &layer.search_panel;
            if (o.mode != .none or !search.focused or search.scope != .files or search.results.len != count or search.selected != 1 or !std.mem.eql(u8, search.box.value(), ".")) return error.SearchTransfer;
        },
        47 => {
            const search = &layer.search_panel;
            if (!dock.isActive(.search_panel) or !app.searchFocused() or search.scroll.excess <= 0) return error.SearchNotDocked;
            try events.checkInputCaret(s, layer.frame.body(.search_panel));
            try snapshot(app, "search-panel");
            try events.wheel(s, .{ .x = ui.cx(search.scroll.view), .y = ui.cy(search.scroll.view) }, -120);
            if (search.scroll.offset <= 0) return error.SearchWheel;
            try events.key(s, 'A', ctrl);
            try events.typeText(s, "ceramic.zig");
            if (search.results.len != 1) return error.SearchRefine;
        },
        48 => {
            try events.click(s, try events.target(s, .{ .search_item = .{ .result = 0 } }));
            if (!std.mem.eql(u8, ws.doc().name(), "ceramic.zig") or app.searchFocused() or layer.search_panel.results.len != 1) return error.SearchResultActivation;
            try events.key(s, api.VK_SHIFT, .{ .shift = true });
            try events.key(s, api.VK_SHIFT, .{ .shift = true });
            try events.typeText(s, "spectrum.zig");
            try events.key(s, api.VK_RETURN, ctrl);
        },
        49 => {
            const search = &layer.search_panel;
            if (!app.searchFocused() or search.scope != .all or !std.mem.eql(u8, search.box.value(), "spectrum.zig")) return error.SearchKeyTransfer;
            try events.key(s, api.VK_TAB, .{});
            try events.key(s, api.VK_RETURN, .{});
            if (ws.active != 0 or search.scope != .files or !dock.isActive(.search_panel)) return error.SearchDidNotPersist;
            try events.click(s, try events.target(s, .{ .status = .search_panel }));
        },
        50 => {
            if (dock.isActive(.search_panel)) return error.SearchDidNotClose;
            try events.click(s, try events.target(s, .{ .status = .search_panel }));
        },
        51 => {
            if (!app.searchFocused() or !std.mem.eql(u8, layer.search_panel.box.value(), "spectrum.zig")) {
                std.debug.print("Reopened search: active {}, focused {}, window {}, query [{s}]\n", .{ dock.isActive(.search_panel), layer.search_panel.focused, s.focused, layer.search_panel.box.value() });
                return error.SearchLostOnReopen;
            }
            try events.checkInputCaret(s, layer.frame.body(.search_panel));
            try events.click(s, try events.target(s, .{ .search_item = .clear }));
            if (layer.search_panel.box.value().len != 0 or layer.search_panel.results.len < 10) return error.SearchDidNotClear;
            // Deliver committed IME text through the real Unicode window
            // procedure, without changing the user's keyboard layout.
            _ = api.SendMessageW(s.window.hwnd, api.WM_IME_CHAR, '中', 1);
            _ = api.SendMessageW(s.window.hwnd, api.WM_IME_CHAR, '文', 1);
        },
        52 => {
            // Check after the message queue has drained so duplicates count too.
            if (!std.mem.eql(u8, layer.search_panel.box.value(), "中文")) {
                std.debug.print("IME commit yielded [{s}], search focus {}\n", .{ layer.search_panel.box.value(), app.searchFocused() });
                return error.WrongImeCommit;
            }
            try events.checkInputCaret(s, layer.frame.body(.search_panel));
            std.debug.print("WM_IME_CHAR committed Chinese text exactly once OK\n", .{});
            try events.key(s, api.VK_ESCAPE, .{});
            if (app.searchFocused()) return error.SearchFocus;
            const details = try events.target(s, .{ .panel_info = .search });
            try events.click(s, details);
            if (!layer.panel_info.contains(.search)) return error.SearchDetailsMissing;
            try events.click(s, details);
            std.debug.print("Double Shift, larger palette, panel handoff, refinement, result navigation and reopen passed.\n", .{});
            try app.command(.style_mica);
            try checkDisk(app, "external\n");
            std.debug.print("All six style and color combinations, settings, keyboard, command search and transactional ZSS reload passed.\n", .{});
            std.debug.print("Native autosave, conflicts, drafts, settings, tabs, zoom, duplicate line, folding, soft wrap and both scrollbars passed.\n", .{});
            return app.command(.quit);
        },
        else => unreachable,
    }
    std.debug.print("Editor stage {d} OK\n", .{stage});
    stage += 1;
    // Capturing and comparing several full-size Vulkan frames can outlast
    // the next input interval. Start it after this stage has finished.
    last = app.time();
    next = last + 0.21;
    app.desk.startAnimation(last, 0.36);
    app.desk.invalidate();
}
