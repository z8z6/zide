//! Non-activating, independently presented notifications. Keep at most three
//! visible above the bottom-right of the owner. Keep this value at a stable
//! address until deinit. Messages are copied on push.
const translate = @import("../messages.zig").tr;
const std = @import("std");
const win = @import("win");
const api = win.api;
const Message = @import("notifications.zig").Message;
const Theme = @import("../theme.zig").Theme;
const RenderStyle = @import("../draw_list.zig").RenderStyle;
const Popup = @import("popup.zig");
const ui = @import("controls.zig");
const rect = ui.rect;
const capacity = 3;
const i18n = @import("../i18n.zig");

pub fn Toasts(comptime Desktop: type) type {
    return struct {
        const Self = @This();
        pub const Options = struct {
            /// Modal windows have their own event loop and sit above the main
            /// window. Keep the stack in its usual location and own it there.
            modal_owner: ?*win.Window = null,
            theme: Theme = .dark,
            render_style: RenderStyle = .default,
            light_mode: ui.Appearance.Light.Mode = .dynamic,
            reduced: bool = false,
            bottom_inset: f32 = 0,
            put_text: win.desktop.TextWriter = win.desktop.putText,
            dialog: ?ui.Appearance.Style = null,
        };
        title: []const u8 = "通知",
        window_title: ?[:0]const u16 = null,
        duration_ms: u64 = 2000,
        error_duration_ms: u64 = 5000,
        slots: [capacity]Slot = @splat(.{}),
        next: usize = 0,

        pub fn push(self: *Self, message: []const u8, failed: bool) void {
            var item: Message = .{};
            item.format(failed, "{s}", .{message});
            self.pushMessage(&item);
        }

        pub fn pushMessage(self: *Self, message: *const Message) void {
            const slot = &self.slots[self.next];
            self.next = (self.next + 1) % capacity;
            if (slot.popup != null) slot.dismiss();
            slot.message = message.*;
            slot.copy_result = null;
            slot.deadline = 0;
        }

        pub fn invalidate(self: *Self) void {
            for (&self.slots) |*slot| if (slot.popup) |p| p.surface.request();
        }

        pub fn dismissAll(self: *Self) void {
            for (&self.slots) |*slot| slot.dismiss();
        }

        pub fn deinit(self: *Self, a: std.mem.Allocator) void {
            for (&self.slots) |*slot| slot.release(a);
        }

        pub fn latest(self: *Self) *Slot {
            return &self.slots[(self.next + capacity - 1) % capacity];
        }

        /// Call from the active desktop or dialog pump, never inside a toast's
        /// own event handler. Keep notifications above an active modal dialog.
        pub fn sync(self: *Self, desk: *Desktop, options: Options) void {
            for (&self.slots) |*slot| {
                if (slot.message != null or slot.popup != null) break;
            } else return;
            var area: api.RECT = undefined;
            const owner = &desk.main;
            if (api.GetClientRect(owner.window.hwnd, &area) == 0) return;
            const scale = owner.window.logicalScale();
            const width = @min(372, @max(200, ui.f(area.right) / scale - 24));
            var corner = api.POINT{ .x = area.right, .y = area.bottom };
            _ = api.ClientToScreen(owner.window.hwnd, &corner);
            const x = ui.f(corner.x) - (width + 12) * scale;
            var y = ui.f(corner.y) - (options.bottom_inset + 10) * scale;
            if (options.modal_owner) |dialog| {
                // A small main window can put the stack over the dialog's
                // buttons. Leave its bottom action row clickable.
                var box: api.RECT = undefined;
                if (api.GetWindowRect(dialog.hwnd, &box) != 0 and ui.f(box.right) > x and
                    y > ui.f(box.bottom) - 58 * scale and y < ui.f(box.bottom) + 82 * scale)
                    y = ui.f(box.bottom) - 58 * scale;
            }
            const min_y = ui.f(corner.y - area.bottom) + 6 * scale;
            for (0..capacity) |age| {
                const slot = &self.slots[(self.next + capacity - 1 - age) % capacity];
                if (slot.message == null or (slot.deadline != 0 and api.GetTickCount64() >= slot.deadline)) {
                    slot.release(desk.allocator);
                    continue;
                }
                if (!owner.visible) continue;
                const height = slot.height(width);
                if (age > 0 and y - height * scale < min_y) {
                    slot.release(desk.allocator);
                    continue;
                }
                y -= height * scale;
                slot.show(self, desk, options, rect(x, y, width, height)) catch |err| {
                    // Never let a secondary surface error take down the editor.
                    std.log.warn("Notification window unavailable: {s}", .{@errorName(err)});
                    slot.release(desk.allocator);
                };
                y -= 8 * scale;
            }
        }

        pub const Slot = struct {
            popup: ?*Desktop.Popup = null,
            message: ?Message = null,
            copy_result: ?bool = null,
            put_text: win.desktop.TextWriter = win.desktop.putText,
            title: []const u8 = "",
            duration: u64 = 0,
            // A notification may outlive the layer that supplied its rules.
            dialog: ?ui.Appearance.Style = null,
            theme: Theme = .dark,
            render_style: RenderStyle = .default,
            light_mode: ui.Appearance.Light.Mode = .dynamic,
            deadline: u64 = 0,
            bounds: ui.Rect = .{},
            reduced: bool = false,

            fn height(self: *const Slot, width: f32) f32 {
                var rows: [6][]const u8 = undefined;
                return 50 + 19 * ui.f(Popup.wrap(self.message.?.text(), width - 65, 12.7, &rows));
            }

            fn dismiss(self: *Slot) void {
                self.message = null;
                if (self.popup) |p| _ = api.ShowWindow(p.native.window.hwnd, api.SW_HIDE);
            }
            fn release(self: *Slot, a: std.mem.Allocator) void {
                if (self.popup) |p| p.destroy(a);
                self.* = .{};
            }

            fn show(self: *Slot, parent: *Self, desk: *Desktop, options: Options, box: ui.Rect) !void {
                const fresh = self.deadline == 0;
                const changed = !std.meta.eql(options.dialog, self.dialog);
                self.dialog = options.dialog;
                self.put_text = options.put_text;
                if (fresh) {
                    if (self.popup) |old| old.destroy(desk.allocator);
                    self.popup = null;
                    const caption = parent.window_title orelse i18n.wide(i18n.shared.message(.notifications));
                    const p = try desk.createPopup(options.modal_owner orelse desk.main.window, .notification, caption, box);
                    self.popup = p;
                    self.bounds = box;
                    self.theme = options.theme;
                    self.render_style = options.render_style;
                    self.light_mode = options.light_mode;
                    self.reduced = options.reduced;
                    self.title = parent.title;
                    self.duration = @max(1, if (self.message.?.failed) parent.error_duration_ms else parent.duration_ms);
                    self.deadline = api.GetTickCount64() +| self.duration;
                    try p.native.window.show(self, onEvent);
                    try p.native.window.startTimer(1, 40);
                }
                const p = self.popup.?;
                if (p.native.window.stopping) return error.NotificationClosed;
                if (!std.meta.eql(self.bounds, box) or p.surface.scale != p.native.window.logicalScale()) {
                    self.bounds = box;
                    p.native.place(box);
                }
                if (changed or self.theme != options.theme or self.render_style != options.render_style or self.light_mode != options.light_mode or self.reduced != options.reduced) {
                    self.theme = options.theme;
                    self.render_style = options.render_style;
                    self.light_mode = options.light_mode;
                    self.reduced = options.reduced;
                    p.surface.request();
                }
            }

            fn onEvent(ctx: *anyopaque, _: *win.Window, event: win.Event) !win.Action {
                const self: *Slot = @ptrCast(@alignCast(ctx));
                const p = self.popup orelse return .keep_open;
                const s = &p.surface;
                const ms = api.GetTickCount64();
                const now = (ui.f(ms % 3600000)) / 1000;
                // A new message can reuse this slot between a timer and the next
                // main tick. A queued event from the old HWND must not dismiss it.
                if (self.message == null or self.deadline == 0) return .keep_open;
                if (ms >= self.deadline or event == .close_requested) {
                    self.dismiss();
                    return .keep_open;
                }
                switch (event) {
                    .timer => if (self.reduced) return .keep_open,
                    .redraw => |size| {
                        s.list.theme = self.theme;
                        s.list.render_style = self.render_style;
                        s.list.light_mode = self.light_mode;
                        const c = s.begin(size.width, size.height, now, self.reduced);
                        try self.paint(c, ms);
                        try p.present(size.width, size.height, now, c.colors().popup);
                        return .keep_open;
                    },
                    .mouse_move => |mouse| s.controls.update(Popup.point(mouse, s), now),
                    .pointer_left => s.controls.update(ui.none, now),
                    .capture_lost => s.controls.pressed = null,
                    .mouse_button => |btn| if (Popup.click(s, btn, now)) |item| {
                        if (item == .close) self.dismiss();
                        if (item == .copy_message and self.message != null and self.message.?.failed) {
                            self.copy_result = if (self.put_text(s.window, s.list.allocator, self.message.?.text())) true else |_| false;
                            self.deadline = @max(self.deadline, ms + 1200);
                        }
                    },
                    else => {},
                }
                s.request();
                return .keep_open;
            }

            fn paint(self: *const Slot, c: Popup.Canvas, ms: u64) !void {
                const b = c.clip;
                const colors = c.colors();
                const accent = if (self.message.?.failed) colors.red else colors.sky;
                try ui.Surface.frameStyle(c, b, self.dialog orelse c.style(.dialog), 5);
                try c.fill(rect(13, 11, 23, 23), ui.alpha(accent, 0.12), 6);
                try c.icon(rect(13, 11, 23, 23), if (self.message.?.failed) .error_circle else .bell, 15, accent);
                if (self.message.?.failed) {
                    const hot = try c.hit(b, .copy_message, translate(.click_to_copy));
                    try c.icon(rect(b.width - 65, 8, 25, 24), if (self.copy_result == true) .check_circle else .copy, 14, ui.mix(colors.sub, colors.ink, hot));
                }
                const title_text = if (self.copy_result == false) translate(.copy_failed) else if (self.message.?.failed) translate(.error_label) else c.tr(self.title);
                try c.strong(rect(45, 9, b.width - 116, 24), title_text, 13, if (self.message.?.failed) accent else colors.ink);
                try c.flatTool(rect(b.width - 34, 8, 25, 24), .close, .close, translate(.dismiss_notification), false);
                var lines: [6][]const u8 = undefined;
                const count = Popup.wrap(self.message.?.text(), b.width - 65, 12.7, &lines);
                for (lines[0..count], 0..) |line, i| {
                    try c.label(rect(45, 33 + 19 * ui.f(i), b.width - 57, 19), line, 12.7, colors.sub);
                }
                if (!self.reduced) {
                    const progress = @min(1, ui.f(self.deadline -| ms) / ui.f(self.duration));
                    try c.fill(rect(9, b.height - 4, (b.width - 18) * progress, 2), ui.alpha(accent, 0.66), 1);
                }
            }
        };
    };
}
