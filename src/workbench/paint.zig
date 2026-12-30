//! Compose a frame for the main surface, detached groups and layer previews.
//! Rendering always uses the supplied layer's style, documents and tab IDs.
const translate = @import("../strings.zig").tr;
const App = @import("app.zig");
const std = @import("std");
const Win = @import("win");
const Renderer = @import("zide_renderer");
const Layers = @import("layers.zig");
const Layer = Layers.Layer;
const Browser = @import("files/browser.zig");
const Chrome = @import("chrome.zig");
const Icons = @import("icons.zig");
const View = @import("editor/view.zig");
const Graph = @import("visualization/panel.zig");
const Terminal = @import("terminal_actions.zig");
const ui = @import("interface.zig");
const Toolbar = @import("commands/toolbar.zig");
const Action = ui.Action;
const Dock = ui.Dock;
const Item = Dock.Item;
const api = Win.api;

pub fn appearance(app: *const App, layer: *Layer) @import("zide_ui").Appearance {
    const root = &layer.frame.node(.root).style;
    return .{
        .theme = app.theme,
        .render_style = app.render_style,
        .light_mode = app.light_mode,
        .sheet = &layer.frame.ui.sheet,
        .button_style = root.@"button-style",
        .text_color = root.textColor(app.theme),
        .text_size = root.@"font-size",
    };
}

fn updateTitle(app: *App) !void {
    const doc = app.layer.ws.doc();
    if (app.last_title == app.layer.ws.active and app.last_dirty == doc.dirty()) return;
    const a = app.desk.main.scratch.allocator();
    const title = try std.fmt.allocPrint(a, "{s}{s} — Zide", .{ if (doc.dirty()) "• " else "", doc.name() });
    const wide = try std.unicode.utf8ToUtf16LeAllocZ(a, title);
    _ = api.SetWindowTextW(app.desk.main.window.hwnd, wide.ptr);
    app.last_title = app.layer.ws.active;
    app.last_dirty = doc.dirty();
}

const TabLabels = struct {
    layer: *Layer,
    theme: ui.Theme,

    pub fn describe(self: TabLabels, it: Item) ui.Host.Label {
        if (it.document()) |i| {
            const d = &self.layer.ws.tabs.items[i];
            if (d.start_page) return .{ .title = d.name(), .icon = .home, .closeable = false, .width = null };
            const glyph = Icons.document(self.theme, d);
            const ws = &self.layer.ws;
            var title = d.name();
            if (ws.multiple()) for (ws.tabs.items, 0..) |*other, j| {
                if (i != j and std.ascii.eqlIgnoreCase(title, other.name())) {
                    title = ws.relative(d.path);
                    break;
                }
            };
            return .{ .title = title, .tip = d.path, .icon = glyph.kind, .tint = glyph.color, .dirty = d.dirty(), .pinned = d.pinned, .width = null };
        }
        const def = it.definition();
        const problems = &self.layer.problems.model;
        const has_issues = it == .problems and (self.layer.ws.doc().index.issues.items.len > 0 or
            (problems.items.len > 0 and problems.current(self.layer.ws.doc())));
        return .{
            .icon = def.icon,
            .title = translate(def.label),
            .short_title = if (def.short_label) |name| translate(name) else null,
            .tip = translate(.drop_on_an_edge_to_split_in_the),
            .tint = if (has_issues) self.theme.colors().red else self.theme.iconColor(def.icon),
            .width = if (ui.i18n.language() == .en) null else def.tab_width,
        };
    }
};

fn mapGit(action: @import("zide_ui").GitPanel.Action) Action {
    return .{ .git = action };
}

fn paintGroup(app: *App, c: ui.Canvas, layer: *Layer, id: Dock.Id, dt: f32) !void {
    const frame = &layer.frame;
    const m = &frame.dock;
    const n = &m.nodes[id];
    if (n.kind != .tabs or n.bounds.empty()) return;
    const it = n.tabs().current;
    if (!m.visible(it)) return;
    const tab_style = frame.node(.tabs).style;
    const style = frame.panelStyle(it);
    const content = frame.node(.workspace).style.scope(c);
    const strip = tab_style.surface(content.appearance(), .{
        .color = c.tone(0x191919, 0xe7ebf3),
        .radius = 4,
        .intensity = 0.64,
    });
    const body = frame.panelSurface(content, it, strip.radius);
    // Tabs and content share the same outside silhouette on all four edges.
    const radius = n.bounds.cornerRadius(style.@"border-radius" orelse tab_style.@"border-radius" orelse body.radius);
    try layer.host.paintGroup(tab_style.scope(content), m, id, TabLabels{ .layer = layer, .theme = app.theme }, .{
        .height = frame.tab_height,
        .max_rows = app.editor_options.rowLimit(),
        .radius = radius,
        .tabs = strip.color,
        .tabs_material = strip.material,
        .body_material = body.material,
        .tabs_intensity = strip.intensity,
        .body_intensity = body.intensity,
        .tabs_light_response = strip.light_response,
        .body_light_response = body.light_response,
        .body = body.color,
        .native_maximized = n.floating != null and app.window.maximized(),
    });
    const b = frame.body(it);
    if (b.empty()) return;
    const area = style.scope(content.clipped(b));
    switch (it) {
        .browser => try Browser.paint(layer, area, b, &app.code_colors),
        .remote => try layer.hub.paint(area, b, &app.remotes, layer.ws.remote()),
        .terminal => try layer.terminal.paint(area, b, c.interactive and app.surface.focused and app.overlay.mode == .none, Terminal.map),
        .graph => try Graph.paint(layer, area, b, app),
        .performance => try app.monitor.paint(area, b, .{
            .pause = .cmd(.pause_metrics),
            .reset = .cmd(.reset_metrics),
            .pages = .{ .overview = .{ .metrics_page = .overview }, .memory = .{ .metrics_page = .memory } },
            .inspect = .block,
        }),
        .settings => try layer.settings.paint(area, b, layer, app),
        .code_colors => try layer.colors_panel.paint(area, b, &app.code_colors, layer.ws.doc().index.lang),
        .language_paths => try layer.language_panel.paint(area, b, &app.language_settings, &app.formatters),
        .debugger => try layer.debug_panel.paint(area, b, layer),
        .disassembly => try layer.debug_panel.assembly(area, b, layer, app),
        .git => try layer.git.paint(area, b, mapGit),
        .search_panel => try layer.search_panel.paint(area, b, &layer.ws, &app.overlay.commands, app.surface.focused and app.overlay.mode == .none, layer.panel_info.contains(.search)),
        .targets => try layer.targets.paint(area, b, layer, app.surface.focused and app.overlay.mode == .none),
        .cache => try layer.cache.paint(area, b, app.layers.storage, &layer.ws),
        .details => try layer.inspector.details(area, b, &layer.ws),
        .outline => try layer.inspector.outline(area, b, &layer.ws),
        .bookmarks => try layer.inspector.bookmarks(area, b, &layer.ws),
        .output => try layer.output.paint(area, b, &layer.ws, layer.panel_info.contains(.output)),
        .problems => try layer.problems.paint(area, b, &layer.ws, &layer.output.build),
        .refactor => try layer.refactor.paint(area, b, &layer.ws),
        _ => editor: {
            const i = it.document().?;
            const source = &layer.ws.tabs.items[i];
            if (!source.isText()) {
                if (c.interactive) {
                    layer.view.bounds = b;
                    layer.view.focused = false;
                    layer.view.viewport = .{};
                }
                if (source.image) |*picture| {
                    try @import("editor/image_view.zig").paint(picture, area, b, layer.panel_info.contains(.image));
                } else if (source.binary) |*binary| {
                    const span = if (c.interactive) try layer.debug_panel.linkedBytes(source, layer, app, c.scratch) else null;
                    try @import("binary/panel.zig").paint(binary, area, b, layer.view.font_size, span, layer.panel_info.contains(.hex));
                } else try @import("editor/start_page.zig").paint(area, b, &app.keymap);
                break :editor;
            }
            try source.index.prepare(source);
            // Preparing a view clamps its scroll offsets and consumes reveal.
            // Keep those pending changes on the real document until activation.
            const doc = if (c.interactive) source else blk: {
                // A publication can dirty the hint projection without a
                // text edit. Update the owner before borrowing its buffers
                // in a preview with a different allocator.
                source.zig_preview.enabled = app.editor_options.zig_notes and source.index.lang == .zig;
                try source.zig_preview.update(source);
                const copy = try c.scratch.create(@TypeOf(source.*));
                copy.* = source.*;
                // A layer preview may be narrower than the mounted editor.
                // Give its transient soft breaks independent storage.
                copy.allocator = c.scratch;
                copy.wrapping = .{};
                break :blk copy;
            };
            var inactive = View{ .font_size = layer.view.font_size, .minimap = layer.view.minimap, .focused = false, .reduced = layer.view.reduced };
            const current = c.interactive and i == layer.ws.active;
            const v = if (current) &layer.view else &inactive;
            if (current) {
                const code_input = app.overlay.mode == .none or app.overlay.mode == .completion or app.overlay.mode == .language_info;
                v.focused = app.surface.focused and app.controls.keyboard == null and code_input and
                    !layer.browser.focused and !layer.inspector.filtering and app.preferenceFocus() == null and
                    !Terminal.hasFocus(app) and !app.gitFocused() and !app.searchFocused() and
                    app.buildFocused() == null and app.launchFocused() == null;
                v.highlight = if (app.overlay.mode == .find) app.overlay.value() else "";
                v.matching = layer.ws.matching;
            }
            v.local_links = layer.ws.remote() == null;
            v.entry_hints = @import("targets/actions.zig").hints(layer, doc);
            try v.prepare(doc, b, dt, app.typography.zoom(), app.editor_options);
            const blame = if (current and app.editor_options.line_blame and layer.ws.remote() == null) &layer.blame else null;
            const debug: ?View.DebugInfo = if (layer.ws.remote() == null)
                .{ .session = &layer.debug_session, .values = &layer.debug_panel.inline_values }
            else
                null;
            const preedit = if (current and v.focused) app.window.ime.preview() else null;
            v.alt_preview = v.zig_notes and app.surface.focused and preedit == null and app.alt_preview_held and api.GetKeyState(api.VK_CONTROL) >= 0;
            try v.paint(area, doc, &doc.index, &app.code_colors, debug, blame, preedit);
            if (c.interactive) layer.language.hover.observe(&layer.language.manager, app.surface.group, v, doc, app.controls.pointer);
            if (current and (v.caret.moving() or @abs(doc.goal_y - doc.scroll_y) > 0.05)) app.surface.live_until = @max(app.surface.live_until, c.time + 0.06);
        },
    }
    // Descendant widgets and the graph can paint all the way to their clip.
    // Restore the outside corners last without giving up rectangular hit areas.
    if (n.floating == null) {
        const workspace = frame.node(.workspace).style;
        const bg = workspace.backgroundFor(app.theme) orelse c.tone(0x0c0c0c, 0xdfe4ed);
        try c.roundCorners(n.bounds, radius, bg);
    }
}
/// Rebuild one cached workspace per frame, only while the overview is open.
/// This reuses the GPU capture before the deck is painted, without mounting
/// another project, changing focus or showing its detached windows.
pub fn stalePreview(app: *const App) ?*Layer {
    if (!app.deck.open or app.deck.pending != null) return null;
    for (app.layers.items()) |layer| {
        if (layer != app.layer and layer.preview_theme != app.theme) return layer;
    }
    return null;
}

fn configureChrome(app: *App, chrome: *Chrome, layer: *Layer) void {
    chrome.unread = app.overlay.notifications.unread;
    chrome.sound = app.sound.enabled and !app.sound.unavailable;
    chrome.building = layer.tasksRunning();
    chrome.layer_index = app.layers.index(layer);
    chrome.layer_count = app.layers.len;
    chrome.layer_tint = layer.tint(app.theme);
    chrome.remote_history = if (layer.hub.use_metrics and layer.hub.samples.len != 0) &layer.hub.samples else null;
    chrome.remote_label = if (layer.ws.remote()) |r| r.connection.profile.transport() else "";
}

fn paintWorkspace(app: *App, c: ui.Canvas, layer: *Layer, chrome: *Chrome, dt: f32) !void {
    const frame = &layer.frame;
    const previous = c.list.appearance();
    c.list.setAppearance(appearance(app, layer));
    defer c.list.setAppearance(previous);
    try frame.ui.buildDrawList(c.list);
    try chrome.paint(c, layer, app.window);
    for (&frame.dock.nodes, 0..) |*n, i| if (n.floating == null) try paintGroup(app, c, layer, @intCast(i), dt);
    try layer.host.paintDividers(c, &frame.dock);
}

fn updateFocusLight(app: *App, viewport: ui.Rect, now: f32) void {
    const s = app.surface;
    const renderer = s.renderer;
    if (app.light_mode != .focus or app.render_style != .matte) {
        renderer.focus_target = null;
        return;
    }
    // Deck captures paint several workspaces into one renderer. Keep the
    // active window's focus intact until a workspace is actually chosen.
    if (s.group == null and app.deck.open) return;
    var keyboard: ?ui.Point = null;
    if (app.overlay.mode == .none) if (s.controls.keyboard) |action| {
        for (s.controls.hits.items) |hit| {
            if (!action.same(hit.action)) continue;
            keyboard = .{ .x = ui.cx(hit.bounds), .y = ui.cy(hit.bounds) };
            break;
        }
    };
    const target = app.layer.frame.lightTarget(viewport, s.group, keyboard);
    if (!std.meta.eql(renderer.focus_target, target)) {
        renderer.focus_target = target;
        if (!renderer.reduce_motion) s.live_until = @max(s.live_until, now + Renderer.Light.Focus.duration);
    }
}

pub fn redraw(app: *App, width: u32, height: u32, now: f32) !void {
    if (width == 0 or height == 0) return;
    const start = std.Io.Clock.awake.now(app.layer.ws.io);
    const s = app.surface;
    const dt = std.math.clamp(now - s.last_frame, 0, 0.08);
    s.last_frame = now;
    s.list.setAppearance(appearance(app, app.layer));
    // A native window can outlive the current layer and its compiled rules.
    defer s.list.sheet = null;
    const c = s.begin(width, height, now, app.layer.view.reduced);
    const selector = &app.layer.settings.selector;
    const selecting = selector.active != null and app.owns(.settings);
    var workspace = c;
    workspace.list_hover = !selecting and !app.layer.host.dragging() and (app.overlay.mode == .none or app.overlay.owner != s.group or
        (app.overlay.mode == .find and !app.overlay.bounds.contains(c.controls.pointer)));
    app.scale = s.scale;
    const b = c.clip;
    const m = &app.layer.frame.dock;
    try app.layer.ws.prepare();
    configureChrome(app, &app.chrome, app.layer);
    var captured: ?*Layer = null;
    if (s.group) |id| {
        const n = &m.nodes[id];
        if (n.kind != .tabs or n.floating == null or m.visibleCount(id) == 0) return;
        const label = (TabLabels{ .layer = app.layer, .theme = app.theme }).describe(n.tabs().current);
        try s.prepareTool(c, m, try c.format("{s}{s}", .{ if (label.dirty) "• " else "", label.title }));
        try paintGroup(app, workspace, app.layer, id, dt);
    } else {
        try updateTitle(app);
        app.layer.frame.arrange(b, app.layer.ws.active);
        app.chrome.active_menu = if (app.overlay.owner == null) Toolbar.titleCommand(app.overlay.mode) else null;
        app.chrome.active_selector = if (app.overlay.owner != null) null else switch (app.overlay.mode) {
            .target_pick => .pick_target,
            .variant_pick => .pick_variant,
            else => null,
        };
        const menu_pinned = app.chrome.active_menu != null or app.chrome.active_selector != null;
        const focused_title = if (app.controls.keyboard) |a| a == .command and switch (a.command) {
            .layer_overview, .minimize, .maximize, .quit => true,
            else => Toolbar.isButton(a.command),
        } else false;
        app.chrome.advance(c, &app.layer.frame, menu_pinned or focused_title, app.overlay.mode != .none or app.layer.host.dragging());
        if (!app.deck.open or s.renderer.capture_slot != null) {
            if (s.renderer.capture_slot != null) captured = app.layer;
            try paintWorkspace(app, workspace, app.layer, &app.chrome, dt);
        } else if (stalePreview(app)) |layer| {
            var preview = c;
            preview.interactive = false;
            layer.frame.arrange(b, layer.ws.active);
            var chrome = Chrome{ .clock = app.chrome.clock, .monitor = &app.monitor };
            configureChrome(app, &chrome, layer);
            try paintWorkspace(app, preview, layer, &chrome, 0);
            captured = layer;
            s.renderer.capture_slot = layer.slot;
        }
    }
    // A skipped swap-chain frame will be retried on the next tick.
    defer if (captured != null and captured != app.layer) {
        s.renderer.capture_slot = null;
    };
    if (app.status_drop) |edge| {
        if (s.group == null) {
            const target = app.layer.frame.barBounds(edge);
            try c.fill(target, ui.alpha(c.colors().focus, 0.15), 3);
            try c.outline(target, c.colors().focus);
        }
    } else try app.layer.host.paintPreview(c, m, s.group);
    const renderer = s.renderer;
    renderer.overlay_start = s.list.commands.items.len;
    if (s.group == null) {
        const y = ui.bottom(app.layer.frame.bounds(.title));
        const scene = c.clipped(ui.rect(b.x, y, b.width, ui.bottom(b) - y));
        if (app.deck.open) {
            app.controls.modal();
            try app.chrome.titleBar(c, &app.layer.frame, app.window, null);
            try app.deck.paint(scene, &app.layers, app.layer, b, dt);
        } else try app.deck.transition(scene, b);
    }
    const owner = app.overlay.owner == s.group;
    const blur = if (owner) app.overlay.backdropBlur() else 0;
    renderer.defocus = if (app.layer.view.reduced) blur else ui.damp(renderer.defocus, blur, dt, 30);
    const info_style = @import("editor/hover_card.zig").Style{
        .scheme = &app.code_colors,
        .background = app.layer.frame.panelSurface(c, .doc(app.layer.ws.active), 0),
        .font_size = app.layer.view.glyph_size,
    };
    if (owner) {
        if (app.overlay.targetMenu()) try app.layer.targets.picker.paint(app, c) else try app.overlay.paint(c, &app.layer.frame, &app.chrome, &app.layer.ws, &app.layer.view, app.editor_options, info_style);
    }
    if (selecting) {
        if (app.settingsFocused() and app.overlay.mode == .none and !app.deck.open) {
            const frame = &app.layer.frame;
            const content = frame.node(.workspace).style.scope(c);
            try selector.paintMenu(frame.panelStyle(.settings).scope(content));
        } else selector.close();
    }
    const mouse = app.controls.pointer;
    app.controls.update(mouse, now);
    const language = &app.layer.language;
    var inspect_code = false;
    var cursor: @TypeOf(app.window.cursor) = .arrow;
    if (app.controls.pointerHit()) |h| {
        inspect_code = h.action == .code or (h.action == .diagnostic and language.hover.control and language.hover.seen and language.hover.symbol != null);
        cursor = if (h.resize) |axis| switch (axis) {
            .horizontal => .horizontal,
            .vertical => .vertical,
        } else switch (h.action) {
            .code => .text,
            .format_setting => |a| if (a == .input) .text else .hand,
            .search_item => |a| if (a == .field) .text else if (a == .scroll) .arrow else .hand,
            .build_item => |a| if (a.op == .field) .text else if (a.scroll()) .arrow else .hand,
            .launch_item => |a| if (a.op == .field) .text else if (a.scroll()) .arrow else .hand,
            .setting => |hit| switch (hit) {
                .search => .text,
                .body, .track => .arrow,
                else => .hand,
            },
            .toolbar => |hit| if (hit == .search) .text else .hand,
            .browser => |a| switch (a) {
                .scroll => .arrow,
                .navigate => |cmd| if (cmd == .filter) .text else .hand,
                else => .hand,
            },
            .terminal => |a| switch (a) {
                .pane => .text,
                else => .hand,
            },
            .binary => |op| switch (op) {
                .scrub => .horizontal,
                .query => .text,
                .scroll, .cancel => .arrow,
                else => .hand,
            },
            .graph_pan => .move,
            .layer_surface => if (app.deck.pick(mouse) != null) .hand else .move,
            .dock => |a| switch (a) {
                .resize => .diagonal,
                .move, .group, .inactive => .arrow,
                else => .hand,
            },
            .block, .map, .vscroll, .hscroll, .output_scroll, .problems_scroll, .refactor_scroll, .dismiss_select => .arrow,
            else => .hand,
        };
        if (!inspect_code and h.tip.len > 0 and app.controls.pressed == null and !app.layer.host.dragging() and now - app.controls.hover_at >= 0.65) {
            try c.tooltip(mouse, try app.keymap.tooltip(c, h));
        }
    }
    const allow_hover = inspect_code and app.controls.pressed == null and !app.layer.host.dragging() and !app.deck.open and !selecting and app.overlay.mode == .none;
    if (try language.hover.finish(&language.manager, s.group, c, allow_hover, info_style)) cursor = .hand;
    if (app.layer.host.isDockDrag() and (app.layer.host.dragging() or app.status_drop != null)) {
        cursor = .arrow;
    } else if (app.status_drop != null) cursor = .move;
    if (app.controls.pressed) |pressed| {
        if (pressed == .binary and pressed.binary == .scrub) cursor = .horizontal;
    }
    app.window.setCursor(cursor);
    const motion = &renderer.motion;
    const tracking = b.contains(mouse) and !app.layer.view.reduced;
    const tx = if (tracking) mouse.x / b.width * 2 - 1 else 0;
    const ty = if (tracking) mouse.y / b.height * 2 - 1 else 0;
    motion.view[0] = ui.damp(motion.view[0], tx, dt, 5);
    motion.view[1] = ui.damp(motion.view[1], ty, dt, 5);
    motion.hover = if (app.layer.view.reduced) 0 else ui.damp(motion.hover, if (tracking) 1 else 0, dt, 12);
    if (tracking) motion.pointer = .{ mouse.x, mouse.y };
    motion.click = .{ app.click_point.x, app.click_point.y };
    motion.click_age = if (app.layer.view.reduced or app.click_owner != s.group) 2 else @min(2, now - app.click_time);
    updateFocusLight(app, b, now);
    const ui_ns: u64 = @intCast(start.durationTo(std.Io.Clock.awake.now(app.layer.ws.io)).toNanoseconds());
    const serial = renderer.stats.frames;
    if (try s.present(width, height, if (app.layer.view.reduced) 0 else now, c.tone(0x101010, 0xdfe4ed))) app.window.requestRedraw();
    if (s.group == null and renderer.stats.frames != serial) {
        if (captured) |layer| {
            layer.preview_aspect = b.width / @max(1, b.height);
            layer.preview_theme = app.theme;
        }
        const end_ns: u64 = @intCast(app.start_time.durationTo(std.Io.Clock.awake.now(app.layer.ws.io)).toNanoseconds());
        app.monitor.present(end_ns, ui_ns, renderer, s.list.commands.items.len, width, height);
    }
}
