//! Thin Win32 adapter for a retained form. The form owns editing and focus.
const std = @import("std");
const win = @import("win");
const keyCode = @import("keys.zig").keyCode;
const ui = @import("controls.zig");
const Form = @import("form.zig");
const Key = @import("context.zig").Key;

fn point(mouse: anytype, scale: f32) ui.Point {
    return .{ .x = ui.f(mouse.position.x) / scale, .y = ui.f(mouse.position.y) / scale };
}

pub fn handle(form: *Form, window: *win.Window, event: win.Event, scale: f32) !Form.Result {
    switch (event) {
        .focus_lost => return form.dispatch(.focus_lost),
        .capture_lost => return form.dispatch(.capture_lost),
        .pointer_left => return form.dispatch(.pointer_leave),
        .mouse_move => |m| return form.dispatch(.{ .pointer_move = point(m, scale) }),
        .mouse_wheel => |w| if (w.axis == .vertical and form.viewport.contains(point(w.mouse, scale))) return form.dispatch(.{ .wheel = w.delta }),
        .mouse_button => |b| {
            if (b.button != .left) return .{};
            const captured = form.tree.hasCapture();
            const result = form.dispatch(.{ .pointer_button = .{ .position = point(b.mouse, scale), .pressed = b.pressed, .shift = b.mouse.modifiers.shift } });
            if (!captured and form.tree.hasCapture() and !window.capturePointer()) _ = form.dispatch(.capture_lost);
            if (captured and !form.tree.hasCapture()) window.releasePointer();
            return result;
        },
        .key => |key| {
            if (key.modifiers.control) {
                if (key.action == .release) return .{};
                const input = form.tree.focusedInput() orelse return .{};
                const a = form.tree.allocator;
                switch (key.virtual_key) {
                    'A' => return form.dispatch(.{ .key = .{ .code = .select_all } }),
                    'V' => {
                        const clip = try win.desktop.getText(window, a);
                        defer a.free(clip);
                        return form.typeText(clip);
                    },
                    'C', 'X' => {
                        if (input.selection().len == 0) return .{};
                        try win.desktop.putText(window, a, input.selection());
                        if (key.virtual_key == 'X') return form.typeText("");
                    },
                    else => {},
                }
                return .{};
            }
            return form.dispatch(.{ .key = .{
                .code = keyCode(Key, key.virtual_key) orelse return .{},
                .action = switch (key.action) {
                    .press => .press,
                    .repeat => .repeat,
                    .release => .release,
                },
                .shift = key.modifiers.shift,
                .shortcut = key.modifiers.alt,
            } });
        },
        .text_input => |input| {
            if (input.codepoint < 32 or input.codepoint == 127) return .{};
            var buffer: [4]u8 = undefined;
            const n = try std.unicode.utf8Encode(input.codepoint, &buffer);
            var result: Form.Result = .{};
            for (0..@min(64, input.repeat_count)) |_| {
                const change = try form.typeText(buffer[0..n]);
                if (change.changed != null) result = change;
            }
            return result;
        },
        else => {},
    }
    return .{};
}
