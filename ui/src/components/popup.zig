//! Common input and rendering for owned Vulkan dialogs and non-activating
//! notifications. They have no dock identity and do not borrow editor focus.
const std = @import("std");
const win = @import("win");
const api = win.api;
const ui = @import("controls.zig");
const columns = @import("../columns.zig");
const Button = @import("button.zig");
const Notifications = @import("notifications.zig");
const i18n = @import("../i18n.zig");
const rect = ui.rect;

/// Report a failed attempt once and retain the field highlight until correction.
/// The message can be a static catalog key or a provider-owned description.
pub fn Validation(comptime Field: type) type {
    return struct {
        invalid: ?Field = null,
        pending: ?[]const u8 = null,

        pub fn reject(self: *@This(), field: Field, message: []const u8) void {
            self.* = .{ .invalid = field, .pending = message };
        }

        pub fn take(self: *@This()) ?[]const u8 {
            defer self.pending = null;
            return self.pending;
        }
    };
}

pub const Action = union(enum) {
    close,
    copy_message,
    accept,
    discard,
    cancel,
    path,
    name,
    up,
    refresh,
    new_folder,
    hidden,
    root: usize,
    entry: usize,
    toggle: usize,
    custom: usize,
};
pub const Canvas = ui.Toolkit(Action).Canvas;

pub fn center(owner: *win.Window, width: f32, height: f32) ui.Rect {
    var area: api.RECT = undefined;
    if (api.GetWindowRect(owner.hwnd, &area) == 0) return rect(0, 0, width, height);
    const scale = owner.logicalScale();
    const w = @min(width, @max(380, ui.f(area.right - area.left) / scale - 28));
    const h = @min(height, @max(270, ui.f(area.bottom - area.top) / scale - 28));
    return rect((ui.f(area.left + area.right) - w * scale) * 0.5, (ui.f(area.top + area.bottom) - h * scale) * 0.5, w, h);
}

pub fn point(mouse: anytype, s: anytype) ui.Point {
    return .{ .x = ui.f(mouse.position.x) / s.scale, .y = ui.f(mouse.position.y) / s.scale };
}

pub fn click(s: anytype, btn: anytype, now: f32) ?Action {
    if (btn.button != .left) return null;
    const ctl = &s.controls;
    const p = point(btn.mouse, s);
    ctl.update(p, now);
    const under = ctl.hit(p);
    if (btn.pressed) {
        ctl.keyboard = null;
        ctl.press(if (under) |hit| hit.action else null, now);
        if (under != null) _ = s.window.capturePointer();
        return null;
    }
    const pressed = ctl.pressed;
    ctl.pressed = null;
    s.window.releasePointer();
    const hit = under orelse return null;
    if (!std.meta.eql(hit.action, pressed orelse return null)) return null;
    return hit.action;
}

pub fn button(c: Canvas, r: ui.Rect, item: Action, label: []const u8, primary: bool, danger: bool, focused: bool) !void {
    const style: Button.Style = if (danger) .danger else if (primary) .primary else .normal;
    var state = try c.state(r, item, label);
    state.focused = focused;
    try (Button{ .label = label, .style = style }).paint(c, r, state);
}

/// Break on UTF-8 boundaries and keep explicit line breaks. One display
/// column is half of a full-width character for the editor's text rasterizer.
pub fn wrap(value: []const u8, width: f32, size: f32, lines: [][]const u8) usize {
    const cells = @max(1, ui.index(width / columns.cellWidth(size)));
    var rest = value;
    var len: usize = 0;
    while (rest.len > 0 and len < lines.len) {
        const newline = std.mem.findScalar(u8, rest, '\n') orelse rest.len;
        const text = rest[0..newline];
        var n = if (columns.width(text, 0) <= cells) text.len else columns.offsetAt(text, cells);
        if (n < text.len) {
            if (std.mem.findLastAny(u8, text[0..n], "\\/ ")) |split| {
                if (split > n / 2) n = split + 1;
            }
        }
        if (n == 0 and text.len > 0) n = columns.next(text, 0);
        lines[len] = std.mem.trimEnd(u8, text[0..n], "\r");
        len += 1;
        rest = rest[if (n == newline and newline < rest.len) n + 1 else n..];
    }
    return len;
}

/// The desktop owns the presentation chain. The model lives on the caller's
/// stack until the modal loop returns. No main-window action tags are needed.
pub fn Host(comptime Desktop: type) type {
    return struct {
        const Self = @This();
        const Confirmation = @import("confirmation.zig");
        desk: *Desktop,
        owner: *win.Window,
        title: [:0]const u16 = std.unicode.utf8ToUtf16LeStringLiteral(""),
        /// Borrowed for the duration of the synchronous modal loop.
        appearance: ui.Appearance = .{},
        reduced: bool = false,
        toasts: ?*Desktop.Toasts = null,
        history: ?*Notifications = null,
        toast_options: ?Desktop.Toasts.Options = null,
        observer: ?struct {
            context: *anyopaque,
            frame: *const fn (*anyopaque, *Desktop.Popup) anyerror!void,
        } = null,

        pub fn ask(self: Self, options: Confirmation.Options) !Confirmation.Choice {
            return Confirmation.ask(self, options);
        }

        pub fn confirm(self: Self, options: Confirmation.Options) !bool {
            return try self.ask(options) == .accept;
        }

        pub fn run(config: Self, model: anytype, width: f32, height: f32) !void {
            const Model = @TypeOf(model.*);
            const validation = @hasField(Model, "validation");
            const Runner = struct {
                config: Self,
                popup: *Desktop.Popup,
                model: *Model,
                toasts: *Desktop.Toasts,
                last_click: ?Action = null,
                click_at: u64 = 0,
                animate_until: f32 = 0,
                press: ui.Point = ui.none,
                dragging_text: bool = false,

                fn syncMessages(self: *@This(), window: *win.Window) void {
                    if (!validation or api.IsWindowEnabled(window.hwnd) == 0) return;
                    if (self.model.validation.take()) |source| {
                        if (self.config.history) |history| {
                            self.toasts.pushMessage(history.pushText(true, i18n.caption(source)));
                        } else self.toasts.push(i18n.text(source), true);
                    }
                    const appearance = self.config.appearance;
                    var options = self.config.toast_options orelse Desktop.Toasts.Options{
                        .theme = appearance.theme,
                        .render_style = appearance.render_style,
                        .light_mode = appearance.light_mode,
                        .reduced = self.config.reduced,
                        .dialog = appearance.style(.dialog),
                    };
                    options.modal_owner = window;
                    self.toasts.sync(self.config.desk, options);
                }

                fn onEvent(ctx: *anyopaque, window: *win.Window, e: win.Event) !win.Action {
                    const self: *@This() = @ptrCast(@alignCast(ctx));
                    const s = &self.popup.surface;
                    const now = ui.f(api.GetTickCount64() % 3600000) / 1000;
                    const m = self.model;
                    switch (e) {
                        .redraw => |size| {
                            s.list.setAppearance(self.config.appearance);
                            const c = s.begin(size.width, size.height, now, self.config.reduced);
                            window.title_height = 38;
                            window.drag_right = c.clip.width - 48;
                            try m.paint(c, c.clip);
                            try self.popup.present(size.width, size.height, now, c.colors().popup);
                            self.syncMessages(window);
                            if (self.config.observer) |observer| {
                                if (api.IsWindowEnabled(window.hwnd) != 0) try observer.frame(observer.context, self.popup);
                            }
                            return .keep_open;
                        },
                        .timer => {
                            const changed = if (@hasDecl(Model, "poll")) try m.poll() else false;
                            self.syncMessages(window);
                            if (changed or now < self.animate_until or self.config.observer != null) s.request();
                            return .keep_open;
                        },
                        .close_requested => return .close,
                        .key => |k| {
                            if (k.action != .release and try m.key(window, k)) return .close;
                        },
                        .text_input => |input| if (@hasDecl(Model, "textInput")) try m.textInput(input),
                        .mouse_move => |mouse| {
                            const pos = point(mouse, s);
                            s.controls.update(pos, now);
                            const hovered = s.controls.hover;
                            window.cursor = if (hovered) |action| switch (action) {
                                .name, .path => .text,
                                else => .hand,
                            } else .arrow;
                            if (@hasDecl(Model, "selectText")) if (s.controls.pressed) |pressed| {
                                if ((pressed == .name or pressed == .path) and @abs(pos.x - self.press.x) > 2) {
                                    if (s.controls.hit(self.press)) |h| {
                                        if (!self.dragging_text) m.selectText(pressed, self.press.x - h.bounds.x, false);
                                        m.selectText(pressed, pos.x - h.bounds.x, true);
                                        self.dragging_text = true;
                                    }
                                }
                            };
                            self.animate_until = now + 0.17;
                        },
                        .mouse_wheel => |w| if (@hasDecl(Model, "wheel")) m.wheel(w.delta),
                        .pointer_left => {
                            s.controls.update(ui.none, now);
                            self.animate_until = now + 0.17;
                        },
                        .capture_lost => {
                            s.controls.pressed = null;
                            self.animate_until = now + 0.17;
                        },
                        .mouse_button => |btn| {
                            self.animate_until = now + 0.17;
                            if (btn.pressed) {
                                self.press = point(btn.mouse, s);
                                self.dragging_text = false;
                            }
                            const item = click(s, btn, now) orelse {
                                s.request();
                                return .keep_open;
                            };
                            if (self.dragging_text) return .keep_open;
                            const ms = api.GetTickCount64();
                            const twice = ms -| self.click_at <= api.GetDoubleClickTime() and std.meta.eql(self.last_click, @as(?Action, item));
                            self.click_at = if (twice) 0 else ms;
                            self.last_click = item;
                            if (@hasDecl(Model, "editing") and !twice and m.editing(item)) {
                                const pos = point(btn.mouse, s);
                                if (s.controls.hit(pos)) |h| m.selectText(item, pos.x - h.bounds.x, btn.mouse.modifiers.shift);
                            } else if (try m.activate(item, btn.mouse.modifiers, twice)) return .close;
                        },
                        else => {},
                    }
                    s.request();
                    return .keep_open;
                }
            };
            const dialog = try config.desk.createPopup(config.owner, .dialog, config.title, center(config.owner, width, height));
            defer dialog.destroy(config.desk.allocator);
            // The window is borrowed only during this modal loop, for
            // models that need to open an owned child dialog.
            if (@hasDecl(Model, "bindWindow")) model.bindWindow(&dialog.native.window);
            var local: Desktop.Toasts = .{};
            var runner = Runner{ .popup = dialog, .config = config, .model = model, .toasts = config.toasts orelse &local };
            // Release owned swapchains before destroying the modal HWND.
            defer if (validation) runner.toasts.deinit(config.desk.allocator);
            try dialog.native.window.startTimer(1, 24);
            defer dialog.native.window.stopTimer(1);
            try config.desk.runDialog(dialog, &runner, Runner.onEvent);
        }
    };
}
