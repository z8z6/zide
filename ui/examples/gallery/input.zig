//! Route host events to the active example only.
const translate = @import("strings.zig").tr;
const std = @import("std");
const UI = @import("zide_ui");
const Win = @import("win");
const api = Win.api;
const types = @import("types.zig");
const ui = UI.controls;

fn point(m: anytype, scale: f32) ui.Point {
    return .{ .x = ui.f(m.position.x) / scale, .y = ui.f(m.position.y) / scale };
}

fn confirmPaste(context: *anyopaque) anyerror!bool {
    const host: *@import("main.zig").Desktop.Dialogs = @ptrCast(@alignCast(context));
    return host.confirm(.{
        .title = "粘贴多行内容到终端？",
        .detail = translate(.line_breaks_may_run_commands_immediately_check_the),
        .accept = "继续粘贴",
        .danger = true,
    });
}

fn chartKey(app: anytype, code: u16) bool {
    const ctl = &app.desk.main.controls;
    const charts = &app.charts;
    const current: ?usize = if (ctl.keyboard) |a| (if (a == .chart) a.chart else null) else null;
    const last = charts.hits.len - 1;
    const index = switch (code) {
        api.VK_HOME => 0,
        api.VK_END => last,
        api.VK_UP, api.VK_PRIOR => if (current) |i| i -| 1 else last,
        api.VK_DOWN, api.VK_NEXT => if (current) |i| @min(i + 1, last) else 0,
        api.VK_LEFT, api.VK_RIGHT => blk: {
            const i = current orelse 0;
            charts.select(i, code == api.VK_RIGHT);
            break :blk i;
        },
        api.VK_RETURN, api.VK_SPACE => blk: {
            const i = current orelse return false;
            if (charts.selected[i] == null) charts.select(i, true) else charts.selected[i] = null;
            break :blk i;
        },
        api.VK_ESCAPE => {
            charts.selected = @splat(null);
            ctl.keyboard = null;
            return true;
        },
        else => return false,
    };
    ctl.keyboard = .{ .chart = index };
    return true;
}

fn keyboard(app: anytype, window: *Win.Window, k: Win.KeyEvent, now: f32) !bool {
    const code = k.virtual_key;
    const ctl = &app.desk.main.controls;
    const tools = &app.tools;
    if (app.page == .settings and app.settings.recorder.recording) {
        if (app.settings.recorder.input(k)) |candidate| {
            const page_key = candidate.control and types.pageForKey(code) != null;
            if (candidate.key != 0 and (page_key or (!candidate.control and !candidate.alt and (code < api.VK_F1 or code > api.VK_F24)))) {
                app.settings.recorder.reject(.reserved);
            } else app.settings.binding = candidate;
        }
        return true;
    }
    if (k.modifiers.control) if (types.pageForKey(code)) |page| {
        if (k.action == .press) try app.activate(.{ .page = page }, now);
        return true;
    };
    if (app.page == .forms) return false;
    if (app.page == .toolbar) {
        const demo = &app.toolbar;
        if (demo.menu.isOpen()) {
            if (try demo.menu.handleKey(app.desk.allocator, window, k)) |cmd| try demo.apply(app, cmd, now);
            return true;
        }
        if (k.modifiers.control and code == 'F') {
            demo.focusQuery();
            return true;
        }
        if (demo.form.tree.focused() != null) {
            if (code != api.VK_TAB) return false;
            demo.form.tree.focus(null);
        }
    }
    if (k.action == .release) return true;
    if (app.page == .colors) {
        const picker = &app.colors.picker;
        if (picker.editing) {
            switch (code) {
                api.VK_ESCAPE => picker.cancel(),
                api.VK_BACK, api.VK_DELETE => picker.backspace(),
                api.VK_RETURN => if (!picker.commit()) app.notifyCaption(true, .enter_three_or_six_hex_digits),
                api.VK_TAB => {
                    picker.cancel();
                    ctl.focusNext(k.modifiers.shift);
                },
                'A' => if (k.modifiers.control) {
                    picker.select_all = true;
                },
                'V' => if (k.modifiers.control) {
                    const bytes = try Win.desktop.getText(window, app.desk.allocator);
                    defer app.desk.allocator.free(bytes);
                    _ = picker.typeHex(std.mem.trim(u8, bytes, " \t\n\r"));
                },
                else => {},
            }
            return true;
        }
        if (ctl.keyboard) |action| if (action == .preview and (code == api.VK_LEFT or code == api.VK_RIGHT)) {
            ctl.keyboard = app.colors.group().adjacent(action, code == api.VK_RIGHT);
            return true;
        };
        if (ctl.keyboard) |action| if (action == .picker) {
            if (UI.keyCode(UI.ColorPicker.Key, code)) |operation| {
                _ = picker.key(action.picker, operation, k.modifiers.shift);
                return true;
            }
        };
    }
    if (app.page == .nodes and code == api.VK_HOME) {
        app.nodes.reset();
        return true;
    }
    if (app.page == .settings) {
        const panel = &app.settings.panel;
        if (!panel.searching and app.settings.binding.key != 0 and app.settings.binding.eql(.fromKey(k))) {
            if (k.action == .press) try app.activate(.{ .theme = if (app.desk.main.list.theme == .dark) .light else .dark }, now);
            return true;
        }
        if (code == api.VK_TAB) {
            panel.focusNext(ctl, k.modifiers.shift, @import("settings.zig").map);
            return true;
        }
        if (try panel.handleKey(app.desk.allocator, window, k)) {
            ctl.keyboard = null;
            return true;
        }
    }
    if (app.page == .charts and chartKey(app, code)) return true;
    if (app.page == .terminal and tools.terminal.hasFocus()) {
        var host = app.desk.dialogs(window);
        try tools.terminal.keyWithPrompt(window, app.desk.allocator, k, .{ .context = &host, .confirm = confirmPaste });
        return true;
    }
    if (app.page == .browser and tools.image != null) {
        if (code == api.VK_ESCAPE or code == api.VK_BACK) {
            try app.activate(.close_image, now);
            return true;
        }
        if (tools.image_view.handleKey(code)) return true;
    } else if (app.page == .browser) {
        if (k.modifiers.control and code == 'F') {
            tools.browser.navigate(tools.local.source.items, .filter);
            return true;
        }
        if (ctl.keyboard == null) if (UI.FileBrowser.keyCode(code)) |key| {
            if (tools.browser.key(tools.local.source.items, key)) |i| tools.openFile(app, tools.local.source.items[i].path);
            return true;
        };
    }
    switch (code) {
        api.VK_ESCAPE => {
            ctl.keyboard = null;
            tools.history_open = false;
        },
        api.VK_TAB => ctl.focusNext(k.modifiers.shift),
        api.VK_RETURN, api.VK_SPACE => if (k.action == .press) {
            if (ctl.keyboard) |action| try app.activate(action, now);
        },
        else => {},
    }
    return true;
}

pub fn dispatch(app: anytype, window: *Win.Window, event: Win.Event, now: f32) !void {
    const s = &app.desk.main;
    const ctl = &s.controls;
    const tools = &app.tools;
    const fields = &app.fields;
    switch (event) {
        .focus_lost => {
            app.settings.recorder.cancel();
            ctl.pressed = null;
        },
        .capture_lost => ctl.pressed = null,
        .pointer_left => ctl.update(ui.none, now),
        .mouse_move => |m| {
            const p = point(m, s.scale);
            if (ctl.keyboard) |a| if (a == .chart and !std.meta.eql(ctl.pointer, p)) {
                ctl.keyboard = null;
            };
            ctl.update(p, now);
            if (ctl.pressed) |held| switch (held) {
                .picker => |part| app.colors.drag(part, p),
                .node => |id| app.nodes.drag(id, app.origin, p),
                .canvas => app.nodes.drag(null, app.origin, p),
                .image_canvas => {
                    const dx = p.x - app.origin.x;
                    const dy = p.y - app.origin.y;
                    if (tools.image_drag or @abs(dx) + @abs(dy) > 3) {
                        tools.image_drag = true;
                        tools.image_view.panBy(dx, dy);
                        app.origin = p;
                    }
                },
                .setting => |target| app.settings.panel.drag(target, p),
                .menu_option => |hit| if (hit == .search) app.toolbar.menu.place(p, true),
                .terminal => |action| tools.terminal.drag(action, app.grab, app.origin, p),
                .browser => |action| tools.browser.drag(action, app.grab, app.origin, p),
                else => {},
            };
            if (app.page == .toolbar and app.toolbar.menu.isOpen() and ctl.pressed == null) {
                if (ctl.hover) |hit| {
                    if (hit == .menu_title and hit.menu_title != app.toolbar.title) app.toolbar.open(hit.menu_title);
                }
            }
            window.cursor = if (ctl.hover) |hover| switch (hover) {
                .setting => |target| if (target == .search) .text else if (target == .body) .arrow else .hand,
                .canvas, .node, .image_canvas => .move,
                .picker => |part| if (part == .hex) .text else .hand,
                .menu_option => |hit| if (hit == .search) .text else if (hit == .block) .arrow else .hand,
                .browser => |a| if (a == .divider) .horizontal else if (a == .navigate and a.navigate == .filter) .text else .hand,
                .terminal => |a| switch (a) {
                    .pane => .text,
                    .rail => .horizontal,
                    .divider => .vertical,
                    else => .hand,
                },
                .chart => |i| if (app.charts.hits[i] != null) .hand else .arrow,
                else => .hand,
            } else .arrow;
        },
        .mouse_wheel => |w| {
            const delta = -ui.f(w.delta) / 120;
            const p = point(w.mouse, s.scale);
            switch (app.page) {
                .browser => if (tools.image != null) {
                    if (w.axis == .vertical and tools.image_view.bounds.contains(p)) tools.image_view.zoomAt(p, -delta);
                } else tools.browser.wheelWithControl(p, delta, w.mouse.modifiers.control and w.axis == .vertical),
                .toolbar => app.toolbar.menu.wheel(p, delta),
                .nodes => app.nodes.wheel(p, delta),
                .settings => {
                    ctl.keyboard = null;
                    app.settings.recorder.cancel();
                    app.settings.panel.wheel(p, delta);
                },
                .charts => {
                    ctl.keyboard = null;
                    app.charts.wheel(delta);
                },
                .terminal => tools.terminal.wheel(p, delta),
                .dialogs => if (tools.history_open) tools.history.scroll(delta < 0),
                .performance => {
                    if (delta < 0) tools.monitor.scroll -|= 3 else tools.monitor.scroll += 3;
                },
                else => {},
            }
        },
        .mouse_button => |b| {
            if (b.button != .left) return;
            const p = point(b.mouse, s.scale);
            ctl.update(p, now);
            ctl.keyboard = null;
            if (b.pressed) {
                app.settings.recorder.cancel();
                if (app.page == .toolbar) {
                    const hovered: types.Action = ctl.hover orelse .block;
                    if (hovered != .menu_option and hovered != .menu_title and hovered != .menu_search) app.toolbar.menu.close();
                    if (hovered == .menu_option and hovered.menu_option == .search) app.toolbar.menu.place(p, b.mouse.modifiers.shift);
                    if (ctl.hover != null) _ = app.toolbar.form.dispatch(.focus_lost);
                }
                if (ctl.hover) |hit| {
                    if (app.page == .colors) app.colors.picker.cancel();
                    if (hit == .image_canvas) tools.image_drag = false;
                    if (hit == .picker) app.colors.drag(hit.picker, p);
                    if (hit == .node or hit == .canvas) app.nodes.press(if (hit == .node) hit.node else null);
                    if (app.page == .settings) {
                        app.settings.panel.searching = false;
                        if (hit == .setting) app.settings.panel.press(hit.setting, p, b.mouse.modifiers.shift);
                    }
                    if (app.page == .forms) _ = fields.form.dispatch(.focus_lost);
                    if (app.page == .browser) tools.browser.filtering = false;
                    ctl.press(hit, now);
                    app.origin = p;
                    app.grab = switch (hit) {
                        .terminal => |a| tools.terminal.press(a, p),
                        .browser => |a| tools.browser.press(a, p),
                        else => 0,
                    };
                    if (!window.capturePointer()) ctl.pressed = null;
                    return;
                }
            } else if (ctl.pressed) |pressed| {
                ctl.pressed = null;
                window.releasePointer();
                if (pressed == .image_canvas and tools.image_drag) {
                    app.last_click = null;
                    return;
                }
                if (ctl.hover) |hit| if (std.meta.eql(pressed, hit)) try app.activate(hit, now);
                return;
            }
        },
        .key => |k| if (try keyboard(app, window, k, now)) return,
        .text_input => |input| {
            if (app.settings.recorder.recording) return;
            if (input.codepoint < 32 or input.codepoint == 127) return;
            if (app.page == .colors and input.codepoint <= 127) {
                _ = app.colors.picker.typeHex(&.{@intCast(input.codepoint)});
                return;
            }
            if (app.page == .browser or app.page == .terminal or app.page == .toolbar or app.page == .settings) {
                var buf: [4]u8 = undefined;
                const n = try std.unicode.utf8Encode(input.codepoint, &buf);
                for (0..@min(64, input.repeat_count)) |_| {
                    if (app.page == .settings) _ = try app.settings.panel.typeText(app.desk.allocator, buf[0..n]);
                    if (app.page == .toolbar and app.toolbar.menu.isOpen()) try app.toolbar.menu.typeText(app.desk.allocator, buf[0..n]);
                    if (app.page == .browser and tools.browser.filtering) tools.browser.append(buf[0..n]);
                    if (app.page == .terminal and tools.terminal.hasFocus()) try tools.terminal.input(buf[0..n]);
                }
            }
        },
        else => {},
    }
    if (app.page == .toolbar and !app.toolbar.menu.isOpen()) {
        const form = &app.toolbar.form;
        const result = try form.handleWindow(window, event, s.scale);
        if (event == .mouse_move and form.tree.hovered() != null) window.cursor = .text;
        if (result.committed != null) if (app.toolbar.firstMatch()) |page| try app.activate(.{ .page = page }, now);
        return;
    }
    if (app.page != .forms) return;
    const result = try fields.form.handleWindow(window, event, s.scale);
    if (event == .mouse_move) if (fields.form.tree.hovered()) |id| {
        window.cursor = if (fields.form.tree.widgetKind(id) == .input) .text else .hand;
    };
    if (result.activated == fields.summary or result.committed == fields.name) try fields.submit(app);
}
