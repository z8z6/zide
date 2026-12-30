const std = @import("std");
const Win = @import("win");
const UI = @import("zide_ui");
const ui = @import("interface.zig");
const App = @import("app.zig");
const Command = ui.Command;
const Action = ui.Action;
const api = Win.api;

const Item = ui.Dock.Item;
const Panels = @import("layout/panels.zig");
const Terminal = @import("terminal_actions.zig");
const Toolbar = @import("commands/toolbar.zig");
const Keymap = @import("commands/keymap.zig");
const Graph = @import("visualization/panel.zig");
const BinaryPanel = @import("binary/panel.zig");

fn browserKey(app: *App, code: u16) !void {
    const key = UI.FileBrowser.keyCode(code) orelse return;
    const layer = app.layer;
    if (layer.browser.key(layer.ws.mutableEntries(), key)) |index| {
        app.clearFilters();
        try app.act(.{ .entry = index });
    }
}

fn editing(app: *App) bool {
    if (app.layer.ws.doc().start_page) return false;
    const it = Item.doc(app.layer.ws.active);
    return !Terminal.hasFocus(app) and !app.gitFocused() and !app.searchFocused() and app.preferenceFocus() == null and !app.layer.browser.focused and !app.layer.inspector.filtering and app.owns(it) and app.layer.frame.dock.isActive(it);
}

pub fn imeTarget(app: *App) ?Win.Window.TextTarget {
    if (!app.surface.focused or app.controls.keyboard != null or app.deck.open or app.deck.pending != null) return null;
    if (app.overlay.mode != .none and app.overlay.mode != .completion and app.overlay.mode != .language_info) return null;
    if (app.launchFocused() != null or app.buildFocused() != null or !editing(app)) return null;
    const doc = app.layer.ws.doc();
    if (!doc.isText()) return null;
    return .{
        .context = @intFromPtr(app.layer),
        .document = doc.uid,
        .revision = doc.revision,
        .caret = doc.caret.pos,
        .anchor = doc.caret.anchor,
    };
}

fn insertText(app: *App, text: []const u8) !void {
    const doc = app.layer.ws.doc();
    const revision = doc.revision;
    const offset = doc.caret.pos;
    try doc.insert(text);
    if (app.layer.ws.remote() == null) app.layer.language.typed(doc, revision, offset, api.GetTickCount64());
}

pub fn handle(app: *App, event: Win.Event) !void {
    if (event == .key and event.key.virtual_key == api.VK_MENU) {
        app.alt_preview_held = event.key.action != .release and !event.key.modifiers.control;
        if (app.editor_options.zig_notes) app.desk.invalidate();
    }
    const ctl = app.controls;
    if (app.deck.pending != null and event != .capture_lost) return;

    const language = &app.layer.language;
    switch (event) {
        .ime_begin => {
            const ime = &app.window.ime;
            ime.setTarget(app.window.hwnd, imeTarget(app));
            if (!ime.begin()) return;
            app.shift_tap.cancel();
            app.suppress_space = false;
            language.cancel();
            if (app.overlay.mode == .completion or app.overlay.mode == .language_info) app.overlay.close();
            app.layer.view.last_move = app.time();
            return;
        },
        .ime_commit => |text| {
            const ime = &app.window.ime;
            if (!ime.active or ime.target == null or !std.meta.eql(ime.target, imeTarget(app))) return;
            if (text.len != 0) try insertText(app, text);
            // Some IMEs start another clause in the same message.
            ime.target = imeTarget(app);
            app.layer.view.last_move = app.time();
            app.layer.view.caret.valid = false;
            return;
        },
        .mouse_move => |mouse| {
            if (ctl.pressed == null and !mouse.buttons.left) language.hover.arm(app.surface.group, linkModifier(mouse.modifiers));
        },
        .key => |k| {
            if (k.virtual_key == api.VK_CONTROL or k.virtual_key == api.VK_LCONTROL or k.virtual_key == api.VK_RCONTROL) {
                if (k.action == .release) {
                    language.hover.control = false;
                } else if (k.action == .press and ctl.pressed == null and !k.modifiers.alt and !k.modifiers.shift) {
                    language.hover.arm(app.surface.group, true);
                }
            } else if (k.action != .release) {
                const dismiss = k.virtual_key == api.VK_ESCAPE and language.hover.visible(app.surface.group);
                language.dismissHover(app.surface.group);
                if (dismiss) return;
            }
        },
        .pointer_left, .mouse_button, .mouse_wheel, .text_input, .capture_lost => language.dismissHover(app.surface.group),
        else => {},
    }

    if (app.recorded_key) |key| switch (event) {
        .text_input => return,
        .key => |k| {
            if (k.virtual_key == key and k.action == .repeat) return;
            if (k.virtual_key == key or k.action == .press) app.recorded_key = null;
        },
        else => {},
    };

    // A recorded chord must not also execute the previous binding, type into
    // search, or complete the double-Shift gesture.
    const settings = &app.layer.settings;
    const selector = &settings.selector;
    if (selector.active != null and app.owns(.settings)) {
        if (!app.settingsFocused() or app.overlay.mode != .none or app.deck.open) {
            selector.close();
        } else switch (event) {
            .key => |k| {
                app.shift_tap.cancel();
                if (k.action != .release) try selector.key(app, k.virtual_key);
                return;
            },
            .text_input => return,
            .mouse_move => |mouse| {
                if (selector.choice.highlightedAt(point(mouse.position, app.scale))) |i| selector.choice.highlight = i;
            },
            .mouse_wheel => |wheel| {
                if (wheel.delta != 0) selector.step(wheel.delta < 0);
                return;
            },
            .mouse_button => |btn| if (btn.pressed and (btn.button != .left or !selector.choice.menu.contains(point(btn.mouse.position, app.scale)))) {
                selector.close();
                app.controls.keyboard = null;
                return;
            },
            else => {},
        }
    }
    if (settings.recorder.recording and app.owns(.settings)) {
        if (!app.settingsFocused() or app.overlay.mode != .none) {
            settings.recorder.cancel();
        } else switch (event) {
            .key => |k| {
                app.shift_tap.cancel();
                if (settings.recorder.input(k)) |candidate| {
                    app.recorded_key = k.virtual_key;
                    try settings.commitShortcut(app, candidate);
                } else if (k.action == .press and settings.recorder.issue == .unsupported) {
                    app.tellText(true, ui.i18n.shared.message(.unsupported_key));
                }
                return;
            },
            .text_input => return,
            .mouse_button => |button| if (button.pressed) settings.recorder.cancel(),
            .mouse_wheel => |wheel| {
                app.shift_tap.cancel();
                if (wheel.mouse.modifiers.control or wheel.mouse.modifiers.alt) {
                    if (settings.recorder.inputWheel(wheel)) |candidate| try settings.commitShortcut(app, candidate);
                    return;
                }
                settings.recorder.cancel();
            },
            else => {},
        }
    }
    if (event == .mouse_button or event == .text_input or (event == .key and event.key.action != .release)) app.deck.flight = null;
    if (app.deck.open) switch (event) {
        .text_input => return,
        .key => |k| {
            if (k.action == .release) return;
            const code = k.virtual_key;
            if (app.keymap.lookup(.fromKey(k))) |cmd| {
                if (cmd == .layer_overview or cmd == .prev_layer or cmd == .next_layer or (k.modifiers.control and k.modifiers.alt)) {
                    if (k.action == .press) try app.command(cmd);
                    return;
                }
            }
            if (k.modifiers.control and k.modifiers.alt) return;
            switch (code) {
                api.VK_ESCAPE => if (k.action == .press) try app.command(.layer_overview),
                api.VK_RETURN => if (k.action == .press) try app.command(.enter_layer),
                api.VK_LEFT, api.VK_UP, api.VK_PRIOR => app.deck.step(app.layers.len, true),
                api.VK_RIGHT, api.VK_DOWN, api.VK_NEXT => app.deck.step(app.layers.len, false),
                api.VK_TAB => app.deck.step(app.layers.len, k.modifiers.shift),
                api.VK_SPACE => if (k.action == .press) try app.command(.rotate_layers),
                '1'...'8' => if (code - '1' < app.layers.len) {
                    app.deck.selection = code - '1';
                },
                else => {},
            }
            return;
        },
        .mouse_wheel => |wheel| {
            app.deck.step(app.layers.len, wheel.delta > 0);
            return;
        },
        .mouse_button => |button| if (button.button != .left) return,
        else => {},
    };
    switch (event) {
        .key => |key| {
            const is_shift = key.virtual_key == api.VK_SHIFT or key.virtual_key == api.VK_LSHIFT or key.virtual_key == api.VK_RSHIFT;
            if (is_shift and app.dragged and ctl.pressed != null and app.layer.host.isDockDrag()) {
                app.shift_tap.cancel();
                if (key.action != .repeat and !std.meta.eql(ctl.pointer, ui.none))
                    drag(app, ctl.pointer, ctl.pressed.?, key.action != .release);
                return;
            }
            if (is_shift and !key.modifiers.control and !key.modifiers.alt and ctl.pressed == null) {
                const now = api.GetTickCount64();
                switch (key.action) {
                    .press => app.shift_tap.down(now),
                    .repeat => app.shift_tap.cancel(),
                    .release => if (app.shift_tap.up(now)) try app.command(.search_all),
                }
                return;
            }
            app.shift_tap.cancel();
            if (key.virtual_key == api.VK_SPACE and key.action == .release) app.suppress_space = false;
            if (key.action != .release) try keydown(app, key);
        },
        .text_input => |input| {
            app.shift_tap.cancel();
            if (ctl.keyboard != null or (app.suppress_space and input.codepoint == ' ')) return;
            const refine = app.overlay.mode == .completion and app.layer.ws.remote() == null and app.layer.ws.doc().selection().len == 0;
            const before = app.layer.ws.doc().revision;
            const from = app.layer.ws.doc().caret.pos;
            if (app.overlay.mode == .completion or app.overlay.mode == .language_info) app.overlay.close();
            var bytes: [4]u8 = undefined;
            const n = try std.unicode.utf8Encode(input.codepoint, &bytes);
            for (0..@min(64, input.repeat_count)) |_| {
                const text = bytes[0..n];
                if (app.overlay.toolbar.isOpen()) {
                    try app.overlay.toolbar.typeText(app.allocator, text);
                } else if (app.overlay.targetMenu()) {
                    try app.layer.targets.picker.typeAhead(app, text);
                } else if (app.overlay.mode == .format_input) {
                    try app.overlay.format_prompt.field.insert(app.allocator, text);
                } else if (app.overlay.input()) app.overlay.append(&app.layer.ws, text) else if (app.overlay.mode == .none) {
                    if (app.launchFocused()) |panel| {
                        try panel.typeText(app, text);
                        continue;
                    }
                    if (app.buildFocused()) |panel| {
                        try panel.typeText(app, text);
                        continue;
                    }
                    if (app.layer.visuals.binary.captures(app)) {
                        try app.layer.visuals.binary.typeText(app.allocator, text);
                        continue;
                    }
                    if (app.searchFocused()) {
                        try app.layer.search_panel.typeText(app, text);
                        continue;
                    }
                    if (app.gitFocused()) {
                        try app.layer.git.typeText(app.allocator, text);
                        continue;
                    }
                    if (app.preferenceFocus() == .code_colors) {
                        _ = app.layer.colors_panel.picker.typeHex(text);
                        continue;
                    }
                    if (app.settingsFocused()) {
                        _ = try app.layer.settings.panel.typeText(app.allocator, text);
                        continue;
                    }
                    if (Terminal.hasFocus(app)) {
                        try app.layer.terminal.input(text);
                        continue;
                    }
                    if (app.layer.browser.filtering) app.layer.browser.append(text) else if (app.layer.inspector.filtering) app.layer.inspector.append(text) else if (editing(app)) {
                        const doc = app.layer.ws.doc();
                        if (doc.binary) |*model| {
                            try BinaryPanel.input(model, input.codepoint);
                            doc.syncBinary();
                            continue;
                        }
                        if (!doc.isText()) continue;
                        try insertText(app, text);
                    }
                }
            }
            if (refine) @import("editor/language.zig").refine(app, app.layer.ws.doc(), before, from);
            app.layer.view.last_move = app.time();
        },
        .pointer_left => ctl.update(ui.none, app.time()),
        .capture_lost => {
            app.link_press = null;
            app.layer.git.canvas.grab = null;
            app.status_drop = null;
            if (Action.same(.font_size, ctl.pressed)) app.layer.settings.cancelFont(&app.layer.view);
            if (ctl.pressed != null) app.layer.host.cancel();
            if (ctl.pressed) |pressed| if (pressed == .color_part or pressed == .color_opacity) app.layer.colors_panel.cancel(app);
            ctl.pressed = null;
        },
        .mouse_move => |mouse| {
            // Showing or hiding a popup may synthesize a hover without a
            // pressed button. A captured dock gesture ends on up/capture_lost.
            if (!mouse.buttons.left and ctl.pressed != null and app.layer.host.isDockDrag()) return;
            const p = point(mouse.position, app.scale);
            ctl.update(p, app.time());
            if (ctl.pressed) |a| {
                drag(app, p, a, mouse.modifiers.shift);
            } else if (Toolbar.titleCommand(app.overlay.mode)) |active| {
                if (ctl.hover) |hit| {
                    if (hit == .command and Toolbar.isButton(hit.command) and hit.command != active and app.overlay.owner == app.surface.group) {
                        try app.command(hit.command);
                    }
                }
            }
        },
        .mouse_button => |btn| {
            app.shift_tap.cancel();
            const p = point(btn.mouse.position, app.scale);
            ctl.update(p, app.time());
            const shift = btn.mouse.modifiers.shift;
            if (btn.pressed and app.layer.git.canvas.palette.menu != null) {
                const menu_item = if (ctl.hit(p)) |hit| hit.action == .git and hit.action.git == .menu_node else false;
                if (!menu_item or btn.button != .left) app.layer.git.closeMenu();
            }
            switch (btn.button) {
                .left => if (btn.pressed) try down(app, p, shift, linkModifier(btn.mouse.modifiers)) else try up(app, p, shift, btn.mouse.modifiers.control),
                .right => if (btn.pressed) {
                    if (app.overlay.mode != .none) {
                        app.overlay.close();
                        return;
                    }
                    const h = ctl.hit(p) orelse return;
                    app.clearFilters();
                    if (h.action == .git and app.layer.git.contextMenu(h.action.git, p)) {
                        app.layer.terminal.setFocus(false);
                        ctl.keyboard = null;
                    } else if (h.action == .browser or h.action == .entry) {
                        try app.browserMenu(h.action, p);
                    } else if (h.action == .dock and h.action.dock == .tab) {
                        const it = h.action.dock.tab;
                        app.selectItem(it);
                        app.dockMenu(app.layer.frame.dock.find(it).?, p);
                    } else if (h.action == .status) {
                        app.statusMenu(h.action.status, p);
                    } else if (h.action == .code) {
                        try pickView(app, p);
                        const doc = app.layer.ws.doc();
                        const target = app.layer.view.hitTest(doc, p);
                        const range = doc.caret.range();
                        if (target.pos < range.start or target.pos > range.end or !doc.caret.selected()) doc.moveToHit(target, false);
                        app.openOverlay(.context, p);
                    }
                },
                .middle => if (btn.pressed) {
                    const hit = ctl.hit(p) orelse return;
                    if (hit.action == .dock and hit.action.dock == .tab) try app.act(.{ .dock = .{ .close = hit.action.dock.tab } });
                },
                .x1, .x2 => if (btn.pressed) {
                    if (ctl.pressed != null) return;
                    const cmd: Command = if (app.itemAt(p) == .browser)
                        (if (btn.button == .x1) .nav_back else .nav_forward)
                    else if (btn.button == .x1) .jump_back else .jump_forward;
                    try app.command(cmd);
                },
            }
        },
        .mouse_wheel => |wheel| {
            app.shift_tap.cancel();
            try wheelAt(app, wheel);
        },
        else => {},
    }
}
fn wheelAt(app: *App, wheel: anytype) !void {
    const p = point(wheel.mouse.position, app.scale);
    const delta = -ui.f(wheel.delta) / 120;
    if (delta == 0) return;
    if (app.overlay.toolbar.isOpen()) return app.overlay.toolbar.wheel(p, delta);
    if (app.overlay.mode != .none and app.overlay.mode != .find) {
        if (app.overlay.targetMenu()) app.overlay.len = 0;
        app.overlay.navigate(delta < 0);
        return;
    }
    if (app.controls.hit(p)) |h| if (h.action == .view) {
        app.layer.views.step(delta < 0);
        return;
    };
    const it = app.itemAt(p) orelse return;
    const b = app.layer.frame.body(it);
    const dock = &app.layer.frame.dock;
    const id = dock.find(it).?;
    if (dock.regions(id, app.layer.frame.tab_height).strip.contains(p)) {
        const group = dock.nodes[id].tabs();
        var i = group.find(it).?;
        for (0..group.len) |_| {
            i = if (delta > 0) (i + 1) % group.len else (i + group.len - 1) % group.len;
            if (dock.visible(group.items[i])) {
                app.selectItem(group.items[i]);
                break;
            }
        }
        return;
    }
    switch (it) {
        .remote => scroll(&app.layer.hub.first, delta),
        .graph => Graph.input(app.layer, .{ .wheel = .{ .delta = delta, .point = p, .control = wheel.mouse.modifiers.control } }),
        .browser => app.layer.browser.wheelWithControl(p, delta, wheel.mouse.modifiers.control and wheel.axis == .vertical),
        .outline => scroll(&app.layer.inspector.symbol_first, delta),
        .bookmarks => scroll(&app.layer.inspector.mark_first, delta),
        .details => scroll(&app.layer.inspector.details_first, delta),
        .output => app.layer.output.wheel(if (wheel.axis == .horizontal) -delta else delta, wheel.axis == .horizontal or wheel.mouse.modifiers.shift),
        .problems => app.layer.problems.scroll.wheel(delta),
        .refactor => app.layer.refactor.scroll.wheel(delta),
        .performance => scroll(&app.monitor.scroll, delta),
        .cache => app.layer.cache.wheel(delta),
        .code_colors => app.layer.colors_panel.wheel(p, delta),
        .language_paths => {
            const panel = &app.layer.language_panel;
            if (panel.nav.scroll.view.contains(p)) panel.nav.scroll.wheel(delta) else panel.scroll.wheel(delta);
        },
        .debugger, .disassembly => app.layer.debug_panel.wheel(it, p, delta),
        .git => app.layer.git.wheel(p, delta),
        .search_panel => app.layer.search_panel.scroll.wheel(delta),
        .targets => app.layer.targets.wheel(p, delta),
        .settings => {
            app.layer.settings.panel.wheel(p, delta);
            if (app.settingsFocused()) app.controls.keyboard = null;
        },
        .terminal => app.layer.terminal.wheel(p, delta),
        _ => {
            const doc = &app.layer.ws.tabs.items[it.document().?];
            if (doc.start_page) return;
            if (doc.image) |*picture| {
                if (wheel.axis == .vertical) picture.view.zoomAt(p, -delta) else picture.view.panBy(-delta * 32, 0);
                return;
            }
            if (doc.binary) |*model| return BinaryPanel.wheel(model, p, delta);
            const view = &app.layer.view;
            if (Keymap.Chord.fromWheel(wheel)) |chord| {
                if (app.keymap.lookup(chord)) |cmd| {
                    // High-resolution wheels can send several fractions of a
                    // notch, or combine multiple notches in a single event.
                    const direction: i32 = if (cmd == .smaller) -1 else 1;
                    const amount: i32 = @intCast(@abs(wheel.delta));
                    if (direction * view.wheel_remainder < 0) view.wheel_remainder = 0;
                    view.wheel_remainder += direction * amount;
                    const steps = @divTrunc(view.wheel_remainder, 120);
                    view.wheel_remainder = @rem(view.wheel_remainder, 120);
                    if (steps == 0) return;
                    if (cmd == .larger or cmd == .smaller) return app.adjustFont(steps);
                    if (it.document().? == app.layer.ws.active and editing(app)) try app.command(cmd);
                    return;
                }
            }
            view.wheel_remainder = 0;
            const audit = UI.Memory.audit(doc.allocator, .scroll, it.document().? == app.layer.ws.active);
            defer audit.end();
            var local: @import("editor/view.zig") = .{ .font_size = view.font_size, .minimap = view.minimap, .focused = false };
            const v = if (it.document().? == app.layer.ws.active) view else &local;
            if (v == &local) try v.prepare(doc, b, 0, app.typography.zoom(), app.editor_options);
            doc.reveal = false;
            doc.center_on_jump = false;
            if (wheel.axis == .horizontal or wheel.mouse.modifiers.shift) {
                doc.scroll_x = std.math.clamp(doc.scroll_x + (if (wheel.axis == .horizontal) -delta else delta) * v.cell * 5, 0, v.max_x);
            } else doc.goal_y = std.math.clamp(doc.goal_y + delta * v.line_height * 3, 0, v.max_y);
        },
    }
}
fn pickView(app: *App, p: ui.Point) !void {
    const it = app.itemAt(p) orelse return;
    const i = it.document() orelse return;
    if (app.layer.ws.active == i and app.layer.frame.dock.selected == app.layer.frame.dock.find(it)) return;
    app.activate(i);
    try app.layer.ws.update();
    const doc = app.layer.ws.doc();
    if (!doc.isText()) return;
    app.layer.view.focused = true;
    try app.layer.view.prepare(doc, app.layer.frame.body(it), 0, app.typography.zoom(), app.editor_options);
}
fn point(pos: anytype, scale: f32) ui.Point {
    return .{ .x = ui.f(pos.x) / scale, .y = ui.f(pos.y) / scale };
}
fn scroll(first: *usize, delta: f32) void {
    const n = @max(1, ui.index(@abs(delta) * 3));
    if (delta < 0) first.* -|= n else first.* += n;
}
fn linkModifier(keys: @FieldType(Win.KeyEvent, "modifiers")) bool {
    return keys.control and !keys.alt and !keys.shift;
}

fn down(app: *App, p: ui.Point, shift: bool, link: bool) !void {
    const ctl = app.controls;
    app.link_press = null;
    app.clearFilters();
    const hit = ctl.hit(p) orelse {
        app.overlay.close();
        return;
    };
    // Ctrl+click still follows a definition when the pointer is on an underline.
    const action: Action = if (link and hit.action == .diagnostic) .code else hit.action;
    if (action != .binary or action.binary != .query) app.layer.visuals.binary.focused = false;
    const in_editor = switch (action) {
        .image_canvas, .image_action, .binary, .code, .diagnostic, .map, .vscroll, .gutter, .related, .run_entry, .breakpoint, .fold, .hscroll => true,
        else => false,
    };
    // Blank panel space and controls also select their group. Do not activate
    // another tab or select through a popup. pickView handles editor focus.
    const frame = &app.layer.frame;
    if (!in_editor and app.overlay.mode == .none and !app.deck.open and app.layer.settings.selector.active == null and hit.resize == null) {
        if (app.itemAt(p)) |item| {
            if (frame.body(item).contains(p)) frame.dock.selected = frame.dock.find(item).?;
        }
    }
    switch (action) {
        .view, .terminal => {},
        else => if (!action.same(.cmd(.new_view))) app.layer.terminal.setFocus(false),
    }
    if (action == .layer_surface) app.deck.grab = app.deck.angle;
    if (app.overlay.mode == .find and !app.overlay.bounds.contains(p)) app.overlay.close();
    ctl.keyboard = null;
    ctl.press(action, app.time());
    app.drag_origin = p;
    app.drag_word = null;
    app.dragged = false;
    app.status_drop = null;
    if (in_editor) try pickView(app, p);
    const now = app.time();
    const twice = app.click_owner == app.surface.group and now - app.click_time < ui.f(api.GetDoubleClickTime()) / 1000 and @abs(app.click_point.x - p.x) < 4 and @abs(app.click_point.y - p.y) < 4;
    app.click_count = if (twice) app.click_count % 3 + 1 else 1;
    app.click_time = now;
    app.click_owner = app.surface.group;
    app.click_point = p;
    const doc = app.layer.ws.doc();
    switch (action) {
        .code => {
            const point_hit = app.layer.view.hitTest(doc, p);
            const pos = point_hit.pos;
            const symbol = if (link) app.layer.view.symbolAt(doc, p) else null;
            if (symbol) |target| {
                // Wait for mouse-up so a drag can still select text.
                app.link_press = .{ .uid = doc.uid, .revision = doc.revision, .offset = target.offset };
                app.click_count = 1;
                app.click_time = -5;
                doc.move(target.offset, false);
            } else if (app.click_count == 2) {
                const r = doc.word(pos);
                doc.select(r.start, r.end);
                app.drag_word = r;
            } else if (app.click_count == 3) {
                const row = doc.rowAt(pos);
                doc.select(doc.startOf(row), doc.startOf(row + 1));
            } else doc.moveToHit(point_hit, shift);
            app.layer.view.last_move = now;
        },
        .map, .vscroll => {
            const bar = if (action == .map) app.layer.view.viewport else app.layer.view.bar;
            app.drag_offset = if (bar.contains(p)) p.y - bar.y else bar.height * 0.5;
            drag(app, p, action, shift);
        },
        .dock => |d| app.layer.host.press(&app.layer.frame.dock, d, p),
        .font_size => app.layer.settings.dragFont(&app.layer.view, p.x),
        .setting => |target| app.layer.settings.panel.press(target, p, shift),
        .color_part, .color_opacity => app.layer.colors_panel.drag(app, action, p),
        .pref_scroll => |area| app.preferenceScroll(area).press(p),
        .output_scroll => |axis| app.layer.output.scrollTo(axis, p, true),
        .problems_scroll => app.layer.problems.scroll.press(p),
        .refactor_scroll => app.layer.refactor.scroll.press(p),
        .toolbar => |hit_menu| if (hit_menu == .search) app.overlay.toolbar.place(p, shift),
        .format_setting => |op| if (op == .input) app.overlay.format_prompt.place(p, shift),
        .binary => |hit_binary| if (doc.binary) |*model| BinaryPanel.scroll(model, hit_binary, p, true),
        .browser => |item| app.drag_offset = app.layer.browser.press(item, p),
        .terminal => |item| app.drag_offset = app.layer.terminal.press(item, p),
        .git => |item| app.layer.git.press(item, p, shift),
        .search_item => |item| app.layer.search_panel.press(item, p, shift),
        .build_item => |item| app.layer.targets.browser.press(item.op, p, shift),
        .launch_item => |item| app.layer.targets.editor.press(item.op, p, shift),
        .graph_pan => Graph.input(app.layer, .{ .begin_drag = .{ .node = null, .point = p } }),
        .graph_node => |idx| Graph.input(app.layer, .{ .begin_drag = .{ .node = idx, .point = p } }),
        .hscroll => {
            const thumb = app.layer.view.hbar;
            app.drag_offset = if (thumb.contains(p)) p.x - thumb.x else thumb.width * 0.5;
            drag(app, p, action, shift);
        },
        else => {},
    }
    if (!app.window.capturePointer()) {
        if (action == .font_size) app.layer.settings.cancelFont(&app.layer.view);
        if (action == .color_part or action == .color_opacity) app.layer.colors_panel.cancel(app);
        ctl.pressed = null;
        app.layer.host.cancel();
    }
}
fn statusItem(action: Action) ?Item {
    if (action == .status) return action.status;
    if (action == .dock and action.dock == .tab and action.dock.tab.document() == null) return action.dock.tab;
    return null;
}
fn barUnderPointer(app: *App, p: ui.Point) ?ui.Status.Edge {
    var target = p;
    if (app.surface.group != null) {
        const screen = app.surface.screenPoint(p);
        if (api.WindowFromPoint(screen) != app.desk.main.window.hwnd) return null;
        target = app.desk.main.logical(screen);
    }
    for ([_]ui.Status.Edge{ .left, .right, .bottom }) |edge| {
        if (app.layer.frame.barBounds(edge).contains(target)) return edge;
    }
    return null;
}
fn drag(app: *App, p: ui.Point, a: Action, shift: bool) void {
    const dx = p.x - app.drag_origin.x;
    const dy = p.y - app.drag_origin.y;
    if (@abs(dx) + @abs(dy) > 3) app.dragged = true;
    if (app.dragged and statusItem(a) != null) {
        const target = if (shift) null else barUnderPointer(app, p);
        if (target != app.status_drop) app.desk.invalidate();
        app.status_drop = target;
        if (target != null) return;
    }
    const doc = app.layer.ws.doc();
    switch (a) {
        .image_canvas => if (app.dragged) {
            if (doc.image) |*picture| picture.view.panBy(dx, dy);
            app.drag_origin = p;
        },
        .binary => |op| if (doc.binary) |*model| {
            if (op == .scrub) {
                if (app.dragged) {
                    const at = op.scrub.offset(p.x, model.bytes.len);
                    if (model.cursor != at) model.jump(at);
                }
            } else BinaryPanel.scroll(model, op, p, false);
        },
        .layer_surface => if (app.dragged) app.deck.orbit(dx),
        .font_size => app.layer.settings.dragFont(&app.layer.view, p.x),
        .setting => |target| app.layer.settings.panel.drag(target, p),
        .color_part, .color_opacity => app.layer.colors_panel.drag(app, a, p),
        .pref_scroll => |area| app.preferenceScroll(area).drag(p),
        .output_scroll => |axis| app.layer.output.scrollTo(axis, p, false),
        .problems_scroll => app.layer.problems.scroll.drag(p),
        .refactor_scroll => app.layer.refactor.scroll.drag(p),
        .toolbar => |hit_menu| if (hit_menu == .search) app.overlay.toolbar.place(p, true),
        .format_setting => |op| if (op == .input) app.overlay.format_prompt.place(p, true),
        .terminal => |item| app.layer.terminal.drag(item, app.drag_offset, app.drag_origin, p),
        .git => app.layer.git.drag(p),
        .search_item => |item| app.layer.search_panel.drag(item, p),
        .build_item => |item| app.layer.targets.browser.drag(item.op, p),
        .launch_item => |item| app.layer.targets.editor.drag(item.op, p),
        .code => {
            if (@abs(p.x - app.drag_origin.x) + @abs(p.y - app.drag_origin.y) < 2) return;
            if (app.link_press != null and !app.dragged) return;
            const point_hit = app.layer.view.hitTest(doc, p);
            const pos = point_hit.pos;
            if (app.drag_word) |r| {
                const target = doc.word(pos);
                if (pos < r.start) doc.select(r.end, target.start) else doc.select(r.start, target.end);
            } else doc.moveToHit(point_hit, true);
            app.layer.view.last_move = app.time();
        },
        .map, .vscroll => app.layer.view.mapTo(doc, p.y, app.drag_offset, a == .map),
        .dock => |d| app.desk.aim(&app.layer.host, &app.layer.frame.dock, app.surface, p, shift, if (d == .tab) Panels.fraction(d.tab, false) else 0.5),
        .graph_node, .graph_pan => if (app.dragged) Graph.input(app.layer, .{ .drag = .{ .node = if (a == .graph_node) a.graph_node else null, .dx = dx, .dy = dy } }),
        .browser => |item| app.layer.browser.drag(item, app.drag_offset, app.drag_origin, p),
        .hscroll => {
            const track = app.layer.view.horizontalTrack();
            doc.scroll_x = std.math.clamp((p.x - track.x - app.drag_offset) / @max(1, track.width - app.layer.view.hbar.width), 0, 1) * app.layer.view.max_x;
            doc.reveal = false;
            doc.center_on_jump = false;
        },
        else => {},
    }
}
fn up(app: *App, p: ui.Point, shift: bool, control: bool) !void {
    const ctl = app.controls;
    const link = app.link_press;
    app.link_press = null;
    const pressed = ctl.pressed orelse return;
    if (pressed == .git and try app.layer.git.release(app.allocator, p)) {
        ctl.pressed = null;
        app.window.releasePointer();
        return;
    }
    if (pressed == .color_opacity or (pressed == .color_part and pressed.color_part != .hex)) {
        app.layer.colors_panel.drag(app, pressed, p);
        ctl.pressed = null;
        app.window.releasePointer();
        ctl.keyboard = pressed;
        return app.layer.colors_panel.release(app);
    }
    if (pressed == .font_size) {
        app.layer.settings.dragFont(&app.layer.view, p.x);
        ctl.pressed = null;
        app.window.releasePointer();
        const previous = app.layer.settings.font_origin orelse return;
        app.layer.settings.font_origin = null;
        ctl.keyboard = .font_size;
        return app.commitFont(previous);
    }
    // A captured strip stays in its original coordinate system even if the
    // pointer leaves the panel. A scrub never also activates a code section.
    const scrubbing = pressed == .binary and pressed.binary == .scrub;
    if (scrubbing or pressed == .dock or pressed == .status or pressed == .graph_node or pressed == .graph_pan) drag(app, p, pressed, shift);
    if (app.status_drop) |edge| {
        const item = statusItem(pressed).?;
        app.status_drop = null;
        app.layer.host.cancel();
        ctl.pressed = null;
        app.window.releasePointer();
        return app.act(.{ .placement = .{ .item = item, .place = .from(edge) } });
    }
    const result = app.layer.host.release(&app.layer.frame.dock);
    ctl.pressed = null;
    app.window.releasePointer();
    if (pressed == .dock) switch (result) {
        .moved => |it| {
            app.selectItem(it);
            app.layoutChanged();
            app.cue(.slide);
            return;
        },
        .click => {},
        .resized, .cancel => return,
    };
    if (app.dragged and (scrubbing or pressed == .graph_node or pressed == .status or pressed == .start_page or pressed == .image_canvas)) return;
    if (pressed == .layer_surface) {
        if (!app.dragged) if (app.deck.pick(p)) |index| try app.act(.{ .layer = index });
        return;
    }
    const hit = ctl.hit(p) orelse return;
    if (pressed == .code and link != null) {
        if (app.dragged or (hit.action != .code and hit.action != .diagnostic) or
            @abs(p.x - app.drag_origin.x) + @abs(p.y - app.drag_origin.y) > 3) return;
        const doc = app.layer.ws.doc();
        const target = link.?;
        if (doc.uid != target.uid or doc.revision != target.revision or doc.caret.pos != target.offset) return;
        return app.command(.remote_definition);
    }
    if (!pressed.same(hit.action)) return;
    if (scrubbing) {
        const model = &(app.layer.ws.doc().binary orelse return);
        const op = pressed.binary.scrub.click(model, p.x) orelse return;
        return app.act(.{ .binary = op });
    }
    if ((control or shift) and pressed == .browser and pressed.browser == .select) {
        const layer = app.layer;
        try layer.views.active().browser_selection.extend(app.allocator, &layer.browser, layer.ws.entries(), pressed.browser.select, shift);
        return;
    }
    try app.act(pressed);
    if (pressed == .dock and app.click_count == 2) switch (pressed.dock) {
        .tab => |it| app.zoom(app.layer.frame.dock.find(it).?),
        .group => |id| app.zoom(id),
        else => {},
    };
}

fn overlayKey(app: *App, k: Win.KeyEvent) !void {
    const o = &app.overlay;
    const code = k.virtual_key;
    const shift = k.modifiers.shift;
    if (o.toolbar.isOpen()) {
        const command = try o.toolbar.handleKey(app.allocator, app.window, k);
        if (!o.toolbar.isOpen()) o.close();
        if (command) |item| try app.command(item);
        return;
    }
    if (o.mode == .completion and code == api.VK_TAB) {
        const choice = o.current() orelse return;
        o.close();
        return app.act(choice);
    }
    if (code == api.VK_ESCAPE) {
        o.close();
        app.controls.keyboard = null;
        return;
    }
    if (o.mode == .format_input) {
        if (code == api.VK_RETURN) return app.act(.{ .format_setting = .commit });
        return o.format_prompt.field.key(app.allocator, app.window, k);
    }
    if (o.mode == .rename_wait) return;
    if (o.mode == .search and code == api.VK_RETURN and k.modifiers.control) return app.command(.search_panel);
    if (o.mode == .search and code == api.VK_TAB) return app.act(.{ .search_scope = @import("search/query.zig").nextScope(o.scope, shift) });
    if (o.input() and k.modifiers.control) {
        if (code == 'A') o.select_all = true;
        if (code == 'V') {
            const text = try Win.desktop.getText(app.window, app.allocator);
            defer app.allocator.free(text);
            o.append(&app.layer.ws, text);
        }
        if (code == 'C' and o.len > 0) try Win.desktop.putText(app.window, app.allocator, o.value());
        if (code == 'F') app.openOverlay(.find, ui.none);
        if (code == 'P') app.openOverlay(if (shift) .commands else .quick, ui.none);
        return;
    }
    if (o.targetMenu()) {
        const picker = &app.layer.targets.picker;
        try picker.sync(app);
        if (o.count == 0 or k.modifiers.control) return;
        switch (code) {
            api.VK_RETURN => return picker.pick(app, o.selected),
            api.VK_HOME => o.selected = 0,
            api.VK_END => o.selected = o.count - 1,
            api.VK_PRIOR => o.selected -|= picker.page_size,
            api.VK_NEXT => o.selected = @min(o.count - 1, o.selected + picker.page_size),
            api.VK_UP, api.VK_DOWN, api.VK_TAB => o.navigate(code == api.VK_UP or (code == api.VK_TAB and shift)),
            api.VK_BACK => {},
            else => return,
        }
        o.len = 0;
        return;
    }
    if (o.mode == .notifications and (code == api.VK_UP or code == api.VK_DOWN)) return o.navigate(code == api.VK_UP);
    if (o.mode == .notifications) {
        if (code == api.VK_TAB) app.controls.focusNext(shift);
        if (code == api.VK_RETURN or code == api.VK_SPACE) try app.act(app.controls.keyboard orelse return);
        return;
    }
    switch (code) {
        api.VK_BACK => if (o.input()) o.backspace(&app.layer.ws),
        api.VK_UP, api.VK_DOWN, api.VK_TAB => o.navigate(code == api.VK_UP or (code == api.VK_TAB and shift)),
        api.VK_RETURN, api.VK_F3 => {
            if (o.mode == .remote_input) return @import("remote/actions.zig").submitPrompt(app);
            if (o.mode == .rename_symbol) return @import("editor/rename.zig").submit(app);
            if (o.mode == .rename_view) {
                try app.layer.views.active().rename(o.value());
                o.close();
                app.desk.invalidate();
                return;
            }
            if (o.mode == .find) return app.command(if (shift) .find_prev else .find_next);
            if (o.mode == .go_to) {
                const number = std.fmt.parseInt(usize, o.value(), 10) catch return;
                const doc = app.layer.ws.doc();
                try app.layer.jumpTo(doc.startOf(@min(number -| 1, doc.lineCount() - 1)));
                o.close();
                app.selectItem(.doc(app.layer.ws.active));
                app.layer.view.last_move = app.time();
            } else if (o.current()) |choice| {
                o.close();
                try app.act(choice);
            }
        },
        else => {},
    }
}

fn settingsKey(app: *App, k: Win.KeyEvent) !bool {
    const s = &app.layer.settings;
    const ctl = app.controls;
    const code = k.virtual_key;
    if (code == api.VK_TAB and !k.modifiers.control) {
        s.panel.focusNext(ctl, k.modifiers.shift, @import("preferences/settings.zig").map);
        return true;
    }
    if (ctl.keyboard) |focus| {
        if (focus == .font_size and !k.modifiers.control) {
            const view = &app.layer.view;
            const previous = view.font_size;
            s.font_slider.value = previous;
            const changed = switch (code) {
                api.VK_RETURN, api.VK_SPACE => s.font_slider.set(ui.Typography.EditorSize.initial),
                else => s.font_slider.key(UI.keyCode(UI.Fader.Key, code) orelse return false),
            };
            if (changed) {
                view.font_size = s.font_slider.value;
                try app.commitFont(previous);
            }
            return true;
        }
        if (focus == .light_mode and (code == api.VK_LEFT or code == api.VK_RIGHT)) {
            const old = @backingInt(focus.light_mode);
            const index = if (code == api.VK_LEFT) old -| 1 else @min(old +| 1, @backingInt(ui.LightMode.focus));
            const action = Action{ .light_mode = @fromBackingInt(index) };
            try app.act(action);
            ctl.keyboard = action;
            return true;
        }
        if (focus == .editor_option and (code == api.VK_LEFT or code == api.VK_RIGHT)) {
            const action = Action{ .editor_option = focus.editor_option.adjacent(code == api.VK_RIGHT) orelse return false };
            try app.act(action);
            ctl.keyboard = action;
            return true;
        }
        if (focus == .setting_select and (code == api.VK_LEFT or code == api.VK_RIGHT or code == api.VK_DOWN or code == api.VK_UP)) {
            if (code == api.VK_DOWN or code == api.VK_UP) {
                s.selector.open(app, focus.setting_select);
            } else try focus.setting_select.step(app, code == api.VK_RIGHT);
            return true;
        }
        if (focus == .placement and (code == api.VK_LEFT or code == api.VK_RIGHT)) {
            var option = focus.placement;
            const old = @backingInt(option.place);
            option.place = @fromBackingInt(if (code == api.VK_LEFT) old -| 1 else old +| 1);
            const action = Action{ .placement = option };
            try app.act(action);
            ctl.keyboard = action;
            return true;
        }
        if (focus == .command and (code == api.VK_LEFT or code == api.VK_RIGHT)) {
            const dir = code == api.VK_LEFT;
            const cmd: Command = switch (focus.command) {
                .theme_dark, .theme_light => if (dir) .theme_dark else .theme_light,
                .style_mica => if (dir) .style_mica else .style_matte,
                .style_matte => if (dir) .style_mica else .style_minimal,
                .style_minimal => if (dir) .style_matte else .style_minimal,
                .language_zh, .language_en => if (dir) .language_zh else .language_en,
                .menu_search_auto => if (dir) .menu_search_auto else .menu_search_on,
                .menu_search_on => if (dir) .menu_search_auto else .menu_search_off,
                .menu_search_off => if (dir) .menu_search_on else .menu_search_off,
                else => return false,
            };
            try app.command(cmd);
            ctl.keyboard = .cmd(cmd);
            return true;
        }
        if (code == api.VK_RETURN or code == api.VK_SPACE) {
            try app.act(focus);
            if (focus != .shortcut and app.settingsFocused() and app.overlay.mode == .none) ctl.keyboard = focus;
            return true;
        }
    }
    if (try s.panel.handleKey(app.allocator, app.window, k)) {
        ctl.keyboard = null;
        return true;
    }
    if (code == api.VK_ESCAPE) {
        ctl.keyboard = null;
        app.selectItem(.doc(app.layer.ws.active));
        return true;
    }
    return false;
}

fn keydown(app: *App, k: Win.KeyEvent) !void {
    if (k.virtual_key == api.VK_ESCAPE) app.layer.language.cancel();
    if (k.virtual_key == api.VK_SPACE and app.controls.keyboard != null) app.suppress_space = true;
    if (app.controls.pressed != null) {
        if (k.virtual_key == api.VK_ESCAPE) {
            if (Action.same(.font_size, app.controls.pressed)) app.layer.settings.cancelFont(&app.layer.view);
            app.layer.colors_panel.cancel(app);
            app.layer.git.canvas.grab = null;
            app.layer.host.cancel();
            app.controls.pressed = null;
            app.status_drop = null;
            app.window.releasePointer();
        }
        return;
    }
    const shortcut = app.keymap.lookup(.fromKey(k));
    const code_popup = app.overlay.mode == .completion or app.overlay.mode == .language_info;
    // Handle workspace navigation before arrow-driven lists, completion
    // choices and sliders. Modal prompts still own their keyboard input.
    if (app.overlay.mode == .none or code_popup) {
        if (shortcut) |cmd| switch (cmd) {
            .debug_over, .debug_into, .debug_out => if (app.layer.debug_session.state == .paused) {
                if (code_popup) app.overlay.close();
                if (k.action == .press) try app.command(cmd);
                return;
            },
            .prev_view, .next_view, .prev_layer, .next_layer, .rename_symbol => {
                if (k.virtual_key == api.VK_SPACE) app.suppress_space = true;
                if (k.action == .press) try app.command(cmd);
                return;
            },
            else => {},
        };
    }
    if (code_popup) {
        switch (k.virtual_key) {
            api.VK_ESCAPE, api.VK_UP, api.VK_DOWN, api.VK_TAB, api.VK_RETURN => {},
            api.VK_LEFT, api.VK_RIGHT, api.VK_BACK, api.VK_DELETE, api.VK_HOME, api.VK_END => app.overlay.close(),
            else => if (k.modifiers.control and k.virtual_key != api.VK_CONTROL) app.overlay.close(),
        }
    }
    if (app.overlay.mode != .none) return overlayKey(app, k);
    if (app.launchFocused()) |panel| if (try panel.key(app, k)) return;
    if (app.buildFocused()) |panel| if (try panel.key(app, k)) return;
    if (app.layer.visuals.binary.captures(app) and try app.layer.visuals.binary.key(app, k)) return;
    if (app.searchFocused() and try app.layer.search_panel.key(app, k)) return;
    if (app.gitFocused() and try app.layer.git.key(app.allocator, app.window, k)) return;
    if (k.virtual_key == api.VK_ESCAPE and app.owns(.git) and app.layer.frame.dock.isActive(.git) and app.layer.git.escape()) return;
    const code = k.virtual_key;
    const shift = k.modifiers.shift;
    const ctrl = k.modifiers.control;
    if (ctrl and k.modifiers.alt and code >= '1' and code <= '9') {
        if (k.action == .press) try app.layer.views.request(.{ .select = code - '1' });
        return;
    }
    if (Terminal.hasFocus(app)) {
        // The command, not its previous physical key, determines whether
        // it works in a terminal. Ctrl+C and Ctrl+Z still belong to the shell.
        if (shortcut == null or !Keymap.terminalGlobal(shortcut.?))
            return app.layer.terminal.keyWithPrompt(app.window, app.allocator, k, .{ .context = app, .confirm = Terminal.confirmPaste });
    }
    if (k.modifiers.alt and !ctrl and shortcut == null) return;
    if (app.layer.browser.filtering) {
        if (ctrl and code == 'V') {
            const bytes = try Win.desktop.getText(app.window, app.allocator);
            defer app.allocator.free(bytes);
            app.layer.browser.append(bytes);
        } else try browserKey(app, code);
        return;
    }
    if (app.layer.inspector.filtering) {
        if (ctrl and code == 'V') {
            const bytes = try Win.desktop.getText(app.window, app.allocator);
            defer app.allocator.free(bytes);
            app.layer.inspector.append(bytes);
            return;
        }
        switch (code) {
            api.VK_ESCAPE => {
                app.layer.inspector.len = 0;
                app.clearFilters();
            },
            api.VK_BACK => app.layer.inspector.backspace(),
            api.VK_RETURN => {
                try app.layer.ws.update();
                for (0..app.layer.ws.doc().index.symbols.items.len) |i| {
                    if (app.layer.inspector.matches(&app.layer.ws, i)) {
                        app.clearFilters();
                        try app.act(.{ .symbol = i });
                        break;
                    }
                }
            },
            else => {},
        }
        return;
    }
    if (app.settingsFocused() and try settingsKey(app, k)) return;
    if (app.preferenceFocus() == .code_colors and try app.layer.colors_panel.key(app, k)) return;
    if (app.preferenceFocus()) |it| if (it != .settings and !ctrl and (code == api.VK_PRIOR or code == api.VK_NEXT)) {
        const scroll_area = if (it == .language_paths) &app.layer.language_panel.scroll else &app.layer.colors_panel.picker_scroll;
        scroll_area.wheel(if (code == api.VK_PRIOR) -3 else 3);
        return;
    };
    if (shortcut) |cmd| {
        if (code == api.VK_SPACE) app.suppress_space = true;
        const dock = &app.layer.frame.dock;
        if (cmd == .copy and app.owns(.output) and dock.isActive(.output) and dock.selected == dock.find(.output)) {
            if (k.action == .press) try app.act(.copy_output);
            return;
        }
        switch (cmd) {
            .undo, .redo, .cut, .paste, .copy, .select_all, .comment, .duplicate_line, .format_document, .fold_block, .unfold_block, .fold_all, .unfold_all => if (!editing(app)) return,
            else => {},
        }
        if (k.action == .press or cmd == .undo or cmd == .redo or cmd == .larger or cmd == .smaller) try app.command(cmd);
        return;
    }
    if (k.modifiers.alt) return;
    if (code == api.VK_F6 or (code == api.VK_TAB and app.controls.keyboard != null)) {
        app.controls.focusNext(shift);
        return;
    }
    if (app.controls.keyboard) |a| {
        if (code == api.VK_RETURN or code == api.VK_SPACE) {
            try app.act(a);
            return;
        }
        if (code == api.VK_ESCAPE) app.controls.keyboard = null;
        return;
    }
    if (app.layer.browser.focused) return browserKey(app, code);
    if (!editing(app)) {
        if (code == api.VK_ESCAPE) app.selectItem(.doc(app.layer.ws.active));
        return;
    }
    const doc = app.layer.ws.doc();
    if (doc.binary) |*model| {
        _ = BinaryPanel.key(model, code, k.modifiers.control);
        doc.syncBinary();
        return;
    }
    if (doc.image) |*picture| {
        _ = picture.view.handleKey(code);
        return;
    }
    app.layer.view.last_move = app.time();
    const page: isize = @intFromFloat(@max(1, app.layer.view.bounds.height / app.layer.view.line_height - 2));
    switch (code) {
        api.VK_UP, api.VK_DOWN, api.VK_PRIOR, api.VK_NEXT, api.VK_HOME, api.VK_END => if (app.editor_options.wrap != .off)
            try doc.reflow(app.layer.view.wrapWidth(app.editor_options)),
        else => {},
    }
    switch (code) {
        api.VK_LEFT, api.VK_RIGHT => doc.horizontal(code == api.VK_RIGHT, ctrl, shift),
        api.VK_UP => doc.vertical(-1, shift),
        api.VK_DOWN => doc.vertical(1, shift),
        api.VK_PRIOR => doc.vertical(-page, shift),
        api.VK_NEXT => doc.vertical(page, shift),
        api.VK_HOME, api.VK_END => if (ctrl) doc.move(if (code == api.VK_HOME) 0 else doc.text().len, shift) else doc.lineEdge(code == api.VK_END, shift),
        api.VK_RETURN => try doc.newline(),
        api.VK_TAB => try doc.indentLines(shift, false),
        api.VK_BACK, api.VK_DELETE => try doc.erase(code == api.VK_DELETE, ctrl),
        api.VK_ESCAPE => {
            if (doc.caret.selected()) doc.move(doc.caret.pos, false) else app.layer.frame.dock.zoom = null;
        },
        else => {},
    }
}
