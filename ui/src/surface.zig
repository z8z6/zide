//! Per-window canvas and hit state. Dialogs have their own action type.
const std = @import("std");
const Win = @import("win");
const api = Win.api;
const Core = @import("zide_ui");
const ui = Core.controls;
const Renderer = @import("renderer.zig");

fn pixelCaret(caret: ?ui.Rect, scale: f32) ?api.RECT {
    const r = caret orelse return null;
    const left: i32 = @intFromFloat(@round(r.x * scale));
    const top: i32 = @intFromFloat(@round(r.y * scale));
    const bottom: i32 = @intFromFloat(@round(ui.bottom(r) * scale));
    return .{ .left = left, .top = top, .right = left + 1, .bottom = @max(top + 1, bottom) };
}

pub fn Surface(comptime Model: type, comptime Action: type) type {
    const Kit = ui.Toolkit(Action);
    const Id = Model.Id;
    return struct {
        const Self = @This();
        window: *Win.Window,
        renderer: *Renderer,
        group: ?Id,
        controls: Kit.Controls,
        scratch: std.heap.ArenaAllocator,
        previous_ime_allocator: std.mem.Allocator,
        frame_probe: Core.Memory.Probe = .{},
        list: Core.Draw.List,
        scale: f32 = 1,
        last_frame: f32 = 0,
        visible: bool = true,
        focused: bool = false,
        live_until: f32 = 0,
        last_title: ?u64 = null,
        pub fn init(a: std.mem.Allocator, w: *Win.Window, r: *Renderer, id: ?Id) Self {
            const frame = Core.Memory.select(a, .frame);
            const previous = w.ime.allocator;
            if (Core.Memory.owner(a)) |manager| {
                w.ime.finish();
                w.ime.allocator = manager.allocator(.scratch);
            }
            return .{ .window = w, .renderer = r, .group = id, .controls = .{ .allocator = frame }, .scratch = .init(frame), .list = .{ .allocator = frame }, .previous_ime_allocator = previous };
        }
        pub fn deinit(self: *Self) void {
            if (self.group != null) self.window.caption_hit = null;
            self.window.ime.finish();
            self.window.ime.allocator = self.previous_ime_allocator;
            self.controls.deinit();
            self.scratch.deinit();
            self.list.deinit();
        }
        pub fn begin(self: *Self, width: u32, height: u32, now: f32, reduced: bool) Kit.Canvas {
            self.frame_probe = Core.Memory.probe(self.list.allocator, .frame);
            if (!self.scratch.reset(.{ .retain_with_limit = 8 * 1024 * 1024 })) _ = self.scratch.reset(.free_all);
            self.list.clear();
            self.renderer.appearance = self.window.appearance;
            self.renderer.theme = self.list.theme;
            self.renderer.render_style = self.list.render_style;
            self.renderer.light_mode = self.list.light_mode;
            self.renderer.reduce_motion = reduced;
            self.renderer.activation = if (self.focused) 1 else 0.26;
            self.controls.reduce_motion = reduced;
            self.controls.begin(now);
            const next_scale = self.window.logicalScale();
            if (self.scale != next_scale) {
                const ratio = self.scale / next_scale;
                self.controls.pointer.x *= ratio;
                self.controls.pointer.y *= ratio;
                self.scale = next_scale;
            }
            return .{
                .list = &self.list,
                .controls = &self.controls,
                .scratch = self.scratch.allocator(),
                .scale = self.scale,
                .time = now,
                .clip = ui.rect(0, 0, ui.f(width) / self.scale, ui.f(height) / self.scale),
                .font_metrics = .{ .context = &self.renderer.text, .advance = @import("text_cache.zig").glyphAdvance },
            };
        }
        /// Submit the final focused widget after all panels and overlays
        /// have painted. Each native surface has its own scale and HWND.
        pub fn present(self: *Self, width: u32, height: u32, now: f32, background: ui.Color) !bool {
            defer self.frame_probe.end();
            const device = Core.Memory.probe(self.list.allocator, .gpu);
            defer device.end();
            self.window.setTextCaret(pixelCaret(self.controls.text_caret, self.scale));
            if (self.renderer.stats.frames == 0) self.list.reserveRuns();
            return self.renderer.draw(width, height, self.scale, now, background, self.list.commands.items);
        }
        pub fn screenPoint(self: *const Self, local: ui.Point) api.POINT {
            var pt = api.POINT{ .x = @intFromFloat(@round(local.x * self.scale)), .y = @intFromFloat(@round(local.y * self.scale)) };
            _ = api.ClientToScreen(self.window.hwnd, &pt);
            return pt;
        }
        pub fn logical(self: *const Self, screen: api.POINT) ui.Point {
            var pt = screen;
            _ = api.ScreenToClient(self.window.hwnd, &pt);
            return .{ .x = ui.f(pt.x) / self.scale, .y = ui.f(pt.y) / self.scale };
        }
        pub fn request(self: *Self) void {
            if (self.visible) self.window.requestRedraw();
        }
        fn captionContains(context: *const anyopaque, x: f32, y: f32) bool {
            const self: *const Self = @ptrCast(@alignCast(context));
            const hit = self.controls.hit(.{ .x = x, .y = y }) orelse return false;
            return hit.action == .dock and hit.action.dock == .move;
        }

        /// The dock strip is the only title bar. Its empty space supports
        /// native dragging and double-click. Tabs, buttons and menus stay live.
        pub fn prepareTool(self: *Self, c: Kit.Canvas, m: *Model, title: []const u8) !void {
            const id = self.group orelse return;
            m.nodes[id].bounds = c.clip;
            m.nodes[id].native_client = c.clip;
            self.window.caption_hit = .{ .context = self, .contains = captionContains };
            const hash = std.hash.Wyhash.hash(0, title);
            if (hash != self.last_title) {
                const w = try std.unicode.utf8ToUtf16LeAllocZ(c.scratch, title);
                if (api.SetWindowTextW(self.window.hwnd, w.ptr) != 0) self.last_title = hash;
            }
        }
    };
}
