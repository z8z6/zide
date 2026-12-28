//! A native, independently resizable tool window. The owner and its Renderer
//! must outlive this object. All three members require a stable address.
const std = @import("std");
const Win = @import("win");
const Vulkan = @import("vulkan");
const Renderer = @import("renderer.zig");
const Rect = @import("zide_ui").layout.Rect;
const api = Win.api;
const Viewport = @This();

window: Win.Window,
gpu: Vulkan.Context,
renderer: Renderer,

pub fn init(self: *Viewport, owner: *Win.Window, primary: *const Renderer, title: [:0]const u16, bounds: Rect) !void {
    self.window = try Win.Window.initTool(owner, title, integer(bounds.x), integer(bounds.y), 420, 320);
    try self.attach(primary, bounds);
}

pub fn initPopup(self: *Viewport, owner: *Win.Window, primary: *const Renderer, title: [:0]const u16, kind: Win.Window.Popup, bounds: Rect) !void {
    self.window = try Win.Window.initPopup(owner, title, kind, integer(bounds.x), integer(bounds.y));
    try self.attach(primary, bounds);
}

fn attach(self: *Viewport, primary: *const Renderer, bounds: Rect) !void {
    errdefer self.window.deinit();
    self.place(bounds);
    self.gpu = try primary.gpu.forWindow(self.window.instance, self.window.hwnd);
    errdefer self.gpu.deinit();
    self.renderer = try primary.forWindow(&self.gpu);
}
pub fn deinit(self: *Viewport) void {
    self.renderer.deinit();
    self.gpu.deinit();
    self.window.deinit();
}
fn integer(value: f32) i32 {
    return @intFromFloat(@round(std.math.clamp(value, -1000000, 1000000)));
}
/// Screen positions are native pixels. Client dimensions are logical units.
pub fn place(self: *Viewport, bounds: Rect) void {
    const s = self.window.logicalScale();
    self.window.place(integer(bounds.x), integer(bounds.y), integer(bounds.width * s), integer(bounds.height * s));
}
pub fn boundsOnScreen(self: *Viewport) ?Rect {
    if (api.IsIconic(self.window.hwnd) != 0) return null;
    var b: api.RECT = undefined;
    if (api.GetWindowRect(self.window.hwnd, &b) == 0) return null;
    const s = self.window.logicalScale();
    return .{ .x = @floatFromInt(b.left), .y = @floatFromInt(b.top), .width = @as(f32, @floatFromInt(b.right - b.left)) / s, .height = @as(f32, @floatFromInt(b.bottom - b.top)) / s };
}
