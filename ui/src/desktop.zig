//! The main message pump owns creation/destruction of native docking viewports.
//! Each owns a hit map, GPU presentation chain and frame arena. Never destroy a
//! viewport while handling one of its messages; reconcile from the main timer.
const std = @import("std");
const Win = @import("win");
const api = Win.api;
const Vulkan = @import("vulkan");
const Renderer = @import("renderer.zig");
const Viewport = @import("viewport.zig");
const Core = @import("zide_ui");
const ui = Core.controls;
const wide = std.unicode.utf8ToUtf16LeStringLiteral;
const SurfaceFor = @import("surface.zig").Surface;

/// A single main window with optional owned dialogs. No dock actions required.
pub fn SimpleDesktop(comptime Action: type) type {
    return Desktop(Core.Dock(enum { main }, 1), Action);
}

pub fn Desktop(comptime Model: type, comptime AppAction: type) type {
    return struct {
        const Self = @This();
        const Id = Model.Id;
        pub const Surface = SurfaceFor(Model, AppAction);
        pub const PopupSurface = SurfaceFor(Model, Core.components.popup.Action);
        pub const Dialogs = Core.components.popup.Host(Self);
        pub const Toasts = Core.components.Toasts(Self);

        pub fn dialogs(self: *Self, owner: *Win.Window) Dialogs {
            return .{
                .desk = self,
                .owner = owner,
                .appearance = self.main.list.appearance(),
                .reduced = self.main.controls.reduce_motion,
            };
        }

        /// Transient windows have an independent swapchain and controls. They
        /// are owned by the caller and never consume a docking slot.
        pub const Popup = struct {
            native: Viewport,
            surface: PopupSurface,

            pub fn destroy(self: *Popup, a: std.mem.Allocator) void {
                self.surface.deinit();
                self.native.deinit();
                a.destroy(self);
            }
            pub fn present(self: *Popup, width: u32, height: u32, now: f32, background: ui.Color) !void {
                const s = &self.surface;
                s.controls.update(s.controls.pointer, now);
                if (try s.renderer.draw(width, height, s.scale, now, background, s.list.commands.items)) s.request();
            }
        };

        pub fn createPopup(self: *Self, owner: *Win.Window, kind: Win.Window.Popup, title: [:0]const u16, bounds: ui.Rect) !*Popup {
            const popup = try self.allocator.create(Popup);
            errdefer self.allocator.destroy(popup);
            try popup.native.initPopup(owner, &self.primary, title, kind, bounds);
            popup.surface = PopupSurface.init(self.allocator, &popup.native.window, &popup.native.renderer, null);
            return popup;
        }

        /// The native loop manages the immediate owner (possibly another
        /// dialog). Block the remaining editor windows for the same interval.
        pub fn runDialog(self: *Self, dialog: *Popup, context: *anyopaque, handler: Win.Window.Handler) !void {
            var disabled: [Model.max_floats + 1]api.HWND = undefined;
            var count: usize = 0;
            const owner = dialog.native.window.owner.?;
            // A pinned sibling must not cover a blocking save or path dialog.
            for (self.tools) |slot| if (slot) |tool| {
                if (tool.pinned) {
                    try dialog.native.window.setTopmost(true);
                    break;
                }
            };
            defer {
                for (disabled[0..count]) |hwnd| _ = api.EnableWindow(hwnd, 1);
            }
            for (0..self.tools.len + 1) |i| {
                const hwnd = if (i == 0) self.main.window.hwnd else if (self.tools[i - 1]) |tool| tool.native.window.hwnd else continue;
                if (hwnd == owner.hwnd or api.IsWindowEnabled(hwnd) == 0) continue;
                disabled[count] = hwnd;
                count += 1;
                _ = api.EnableWindow(hwnd, 0);
            }
            try dialog.native.window.runDialog(context, handler);
        }

        const Tool = struct {
            native: Viewport,
            surface: Surface,
            last_bounds: ui.Rect,
            pinned: bool = false,
            fn applyPin(self: *Tool, pinned: bool) !void {
                if (self.pinned == pinned) return;
                try self.native.window.setTopmost(pinned);
                self.pinned = pinned;
            }
            fn destroy(self: *Tool, a: std.mem.Allocator) void {
                self.surface.deinit();
                self.native.deinit();
                a.destroy(self);
            }
        };

        allocator: std.mem.Allocator,
        io: std.Io,
        primary: Renderer,
        main: Surface,
        tools: [Model.max_floats]?*Tool = @splat(null),
        preview: Win.DockPreview = .{},
        pub fn init(self: *Self, process: std.process.Init, window: *Win.Window, gpu: *const Vulkan.Context) !void {
            self.* = .{ .allocator = process.gpa, .io = process.io, .primary = try Renderer.init(gpu, process), .main = undefined };
            self.main = Surface.init(process.gpa, window, &self.primary, null);
            self.main.focused = true;
        }
        pub fn deinit(self: *Self) void {
            self.closeTools();
            self.preview.deinit();
            self.main.deinit();
            self.primary.deinit();
        }
        pub fn closeTools(self: *Self) void {
            self.preview.hide();
            for (&self.tools) |*slot| if (slot.*) |t| {
                slot.* = null;
                t.destroy(self.allocator);
            };
        }
        pub fn lookup(self: *Self, w: *Win.Window) ?*Surface {
            if (w == self.main.window) return &self.main;
            for (self.tools) |tool| if (tool) |t| if (t.surface.window == w) return &t.surface;
            return null;
        }
        pub fn group(self: *Self, id: Id) ?*Surface {
            for (self.tools) |tool| if (tool) |t| if (t.surface.group == id) return &t.surface;
            return null;
        }
        fn at(self: *Self, p: api.POINT) ?*Surface {
            const hwnd = api.WindowFromPoint(p);
            if (hwnd == self.main.window.hwnd) return &self.main;
            for (self.tools) |tool| if (tool) |t| if (t.native.window.hwnd == hwnd) return &t.surface;
            return null;
        }
        pub fn invalidate(self: *Self) void {
            self.main.request();
            for (self.tools) |tool| if (tool) |t| t.surface.request();
        }
        pub fn startAnimation(self: *Self, now: f32, seconds: f32) void {
            self.main.live_until = @max(self.main.live_until, now + seconds);
            for (self.tools) |tool| if (tool) |t| {
                t.surface.live_until = @max(t.surface.live_until, now + seconds);
            };
        }
        /// Tab strips merge, edges split. The content center, the desktop
        /// and Shift all use the same native window placement.
        pub fn aim(self: *Self, host: *Core.DockView(Model), m: *Model, source: *Surface, p: ui.Point, force: bool, share: f32) void {
            host.motion(m, p);
            if (!host.dragging() or !host.isDockDrag()) return;
            const pt = source.screenPoint(p);
            if (!force) {
                if (self.at(pt)) |target| {
                    const dest = target.logical(pt);
                    const inside = if (target.group) |id| m.nodes[id].bounds.contains(dest) else m.bounds.contains(dest);
                    if (inside and host.tryDock(m, dest, target.group, share)) {
                        self.preview.hide();
                        self.invalidate();
                        return;
                    }
                }
            }
            const box = host.floatingBounds(m, .{ .x = ui.f(pt.x), .y = ui.f(pt.y) }, source.scale);
            host.aim(m, p, source.group, box, share);
            if (host.drag.?.drop != null) {
                self.preview.show(source.window, @intFromFloat(box.x), @intFromFloat(box.y), box.width, box.height, source.list.theme == .dark);
            } else self.preview.hide();
            self.invalidate();
        }
        pub fn sync(self: *Self, m: *Model, context: *anyopaque, handler: Win.Window.Handler) !void {
            for (&self.tools) |*slot| if (slot.*) |t| {
                const id = t.surface.group.?;
                const n = &m.nodes[id];
                if (n.floating == null or m.visibleCount(id) == 0) {
                    slot.* = null;
                    t.destroy(self.allocator);
                    continue;
                }
                t.applyPin(n.pinned) catch |err| {
                    n.pinned = t.pinned;
                    return err;
                };
                if (!std.meta.eql(t.last_bounds, n.floating.?)) {
                    if (t.native.window.maximized()) t.native.window.toggleMaximize();
                    t.native.place(n.floating.?);
                    t.last_bounds = n.floating.?;
                } else if (!t.native.window.maximized()) {
                    if (t.native.boundsOnScreen()) |r| {
                        n.floating = r;
                        t.last_bounds = r;
                    }
                }
            };
            for (m.floating[0..m.n_floating]) |id| {
                if (self.group(id) != null or m.visibleCount(id) == 0) continue;
                self.open(m, id, context, handler) catch |err| {
                    _ = m.redock(id);
                    self.invalidate();
                    return err;
                };
            }
        }
        fn open(self: *Self, m: *Model, id: Id, context: *anyopaque, handler: Win.Window.Handler) !void {
            for (&self.tools) |*slot| {
                if (slot.* != null) continue;
                const t = try self.allocator.create(Tool);
                errdefer self.allocator.destroy(t);
                t.pinned = false;
                t.last_bounds = m.nodes[id].floating.?;
                try t.native.init(self.main.window, &self.primary, wide("Dock"), t.last_bounds);
                errdefer t.native.deinit();
                t.surface = Surface.init(self.allocator, &t.native.window, &t.native.renderer, id);
                errdefer t.surface.deinit();
                slot.* = t;
                errdefer slot.* = null;
                try t.applyPin(m.nodes[id].pinned);
                try t.native.window.show(context, handler);
                return;
            }
            return error.TooManyWindows;
        }
    };
}
