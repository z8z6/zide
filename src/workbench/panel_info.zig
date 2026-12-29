//! A panel's contextual information is opt-in. Opening it in one tool
//! never changes the working area of its neighbours or another layer.
const translate = @import("../strings.zig").tr;
const std = @import("std");
const ui = @import("interface.zig");
const Info = @import("zide_ui").PanelInfo;

pub const Kind = enum { graph, disassembly, hex, image, search, output };
pub const State = std.EnumSet(Kind);
pub const split = Info.split;
pub const line = Info.line;

pub fn control(kind: Kind, open: bool, warning: ?[]const u8) Info.Button(ui.Action) {
    return .{
        .action = .{ .panel_info = kind },
        .open = open,
        .tip = warning orelse if (open) translate(.hide_information) else translate(.show_information),
        .warning = warning != null,
    };
}

pub fn button(c: ui.Canvas, b: ui.Rect, kind: Kind, open: bool, warning: ?[]const u8) !void {
    try control(kind, open, warning).paint(c, b);
}
