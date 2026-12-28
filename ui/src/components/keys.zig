//! Common non-text input for retained and directly painted controls.
//! Application gestures, modifier shortcuts and IME input stay with the host.
const std = @import("std");
const api = @import("win").api;

pub const Key = enum {
    tab,
    enter,
    space,
    escape,
    left,
    right,
    up,
    down,
    home,
    end,
    page_up,
    page_down,
    backspace,
    delete,
    select_all,

    /// Convert by tag name, never by enum ordinal. Each control keeps its
    /// own exhaustive set of operations and can decline unrelated keys.
    pub fn narrow(self: Key, comptime Target: type) ?Target {
        return switch (self) {
            inline else => |tag| if (@hasField(Target, @tagName(tag))) @field(Target, @tagName(tag)) else null,
        };
    }
};

fn fromVirtual(code: u16) ?Key {
    return switch (code) {
        api.VK_TAB => .tab,
        api.VK_ESCAPE => .escape,
        api.VK_RETURN => .enter,
        api.VK_SPACE => .space,
        api.VK_RIGHT => .right,
        api.VK_LEFT => .left,
        api.VK_UP => .up,
        api.VK_DOWN => .down,
        api.VK_BACK => .backspace,
        api.VK_DELETE => .delete,
        api.VK_HOME => .home,
        api.VK_END => .end,
        api.VK_PRIOR => .page_up,
        api.VK_NEXT => .page_down,
        else => null,
    };
}

pub fn keyCode(comptime Target: type, code: u16) ?Target {
    const key = fromVirtual(code) orelse return null;
    return key.narrow(Target);
}

test "a key only maps to operations supported by the focused component" {
    const t = std.testing;
    const Browser = @import("file_browser/root.zig");
    const Slider = @import("slider.zig").Slider;
    const Picker = @import("color_picker.zig");
    const Edit = @import("text_field.zig").Edit;
    try t.expectEqual(.left, Key.left.narrow(Picker.Key).?);
    try t.expectEqual(.page_up, Key.page_up.narrow(Slider.Key).?);
    try t.expectEqual(.page_down, Key.page_down.narrow(Browser.Key).?);
    try t.expectEqual(.delete, Key.delete.narrow(Edit).?);
    try t.expectEqual(.select_all, Key.select_all.narrow(Edit).?);
    try t.expect(Key.page_up.narrow(Picker.Key) == null);
    try t.expect(Key.escape.narrow(Slider.Key) == null);
    try t.expect(Key.tab.narrow(Browser.Key) == null);
}
