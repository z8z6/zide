const std = @import("std");
const Win = @import("win");
const Vulkan = @import("vulkan");
const Workbench = @import("workbench/app.zig");

const Window = Win.Window;
const wide = std.unicode.utf8ToUtf16LeStringLiteral;

pub fn main(init: std.process.Init) u8 {
    launch(init) catch |err| {
        const message = switch (err) {
            error.WindowFailed => Win.diagnostics.lastError(),
            error.VulkanFailed => Vulkan.lastError(),
            else => null,
        };
        const i18n = @import("zide_ui").i18n;
        const captions = @import("strings.zig").catalog;
        Win.diagnostics.showErrorWithLabels(message orelse @errorName(err).ptr, .{
            .heading = i18n.wide(captions.message(.zide_could_not_start_or_render_the_window)),
            .close = i18n.wide(i18n.shared.message(.close)),
        });
        return 1;
    };
    return 0;
}

// 窗口和渲染设备的生命周期覆盖整个工作区。
fn launch(init: std.process.Init) !void {
    var window = try Window.initWithIcon(wide("Zide"), 1360, 854, @import("app_options").icon_resource);
    defer window.deinit();
    window.custom_frame = true;

    var gpu = try Vulkan.Context.init(
        "Zide",
        window.instance,
        window.hwnd,
    );
    defer gpu.deinit();

    try Workbench.run(init, &window, &gpu);
}
