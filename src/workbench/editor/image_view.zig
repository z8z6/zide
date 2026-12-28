//! Zide adapter. Image data and all viewport math live in the UI library.
const ui = @import("../interface.zig");
const Picture = @import("../../editor/document.zig").Picture;
const ImageView = @import("zide_ui").ImageView;
const Info = @import("../panel_info.zig");

fn map(action: ImageView.Action) ui.Action {
    return .{ .image_action = action };
}

pub fn paint(picture: *Picture, c: ui.Canvas, b: ui.Rect, show_info: bool) !void {
    try picture.view.paintViewer(c, b, &picture.bitmap, .{
        .canvas = .image_canvas,
        .map = map,
        .info = Info.control(c, .image, show_info, null),
    });
}
