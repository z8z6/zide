const translate = @import("../messages.zig").tr;
const std = @import("std");
const layout = @import("../layout.zig");
const Draw = @import("../draw_list.zig");
const TextMeasure = @import("../text_measure.zig");
const State = @import("state.zig");
const Button = @import("button.zig");
pub const Keycap = @import("keycap.zig");
pub const Surface = @import("surface.zig");
const Toggle = @import("toggle.zig");
const Range = @import("slider.zig");
const ToggleGroup = @import("toggle_group.zig").For;
pub const ListHighlight = @import("list_highlight.zig");
pub const Rect = layout.Rect;
pub const Point = layout.Point;
pub const Color = Draw.Color;
const Image = @import("image/bitmap.zig");
pub const Icon = Draw.Icon;

const i18n = @import("../i18n.zig");
const theme_mod = @import("../theme.zig");
pub const Appearance = Draw.Appearance;
pub const rgb = theme_mod.rgb;
pub const onColor = theme_mod.onColor;
pub fn alpha(c: Color, a: f32) Color {
    var out = c;
    out[3] = std.math.clamp(a, 0, 1);
    return out;
}
pub fn mix(a: Color, b: Color, t: f32) Color {
    var c: Color = undefined;
    for (&c, a, b) |*out, x, y| out.* = x + (y - x) * t;
    return c;
}
// Keep the original dark constants for clients with a fixed palette.
pub const ink = theme_mod.Theme.dark.colors().ink;
pub const sub = theme_mod.Theme.dark.colors().sub;
pub const muted = theme_mod.Theme.dark.colors().muted;
pub const line = theme_mod.Theme.dark.colors().line;
pub const gold = theme_mod.Theme.dark.colors().gold;
pub const primary = theme_mod.Theme.dark.colors().primary;
pub const accent = theme_mod.Theme.dark.colors().accent;
pub const success = theme_mod.Theme.dark.colors().success;
pub const aqua = theme_mod.Theme.dark.colors().aqua;
pub const sky = theme_mod.Theme.dark.colors().sky;
pub const lilac = theme_mod.Theme.dark.colors().lilac;
pub const red = theme_mod.Theme.dark.colors().red;
pub const surface = theme_mod.Theme.dark.colors().surface;
pub const field = theme_mod.Theme.dark.colors().field;
pub const edge = theme_mod.Theme.dark.colors().edge;
pub const dim = theme_mod.Theme.dark.colors().dim;
pub const none = Point{ .x = -1000, .y = -1000 };
pub fn rect(x: f32, y: f32, w: f32, h: f32) Rect {
    return .{ .x = x, .y = y, .width = @max(0, w), .height = @max(0, h) };
}
pub fn right(r: Rect) f32 {
    return r.x + r.width;
}
pub fn bottom(r: Rect) f32 {
    return r.y + r.height;
}
pub fn cx(r: Rect) f32 {
    return r.x + r.width * 0.5;
}
pub fn cy(r: Rect) f32 {
    return r.y + r.height * 0.5;
}
pub fn f(n: anytype) f32 {
    return @floatFromInt(n);
}
pub fn index(value: f32) usize {
    return @intFromFloat(@max(0, value));
}
pub fn mid(r: Rect, w: f32, h: f32) Rect {
    return rect(cx(r) - w * 0.5, cy(r) - h * 0.5, w, h);
}
pub fn ease(v: f32) f32 {
    const p = std.math.clamp(v, 0, 1);
    return p * p * (3 - 2 * p);
}
pub fn damp(from: f32, to: f32, dt: f32, rate: f32) f32 {
    if (@abs(to - from) < 0.05) return to;
    return to + (from - to) * @exp2(-dt * rate);
}

pub fn Toolkit(comptime Action: type) type {
    return struct {
        fn sameAction(left: Action, right_action: ?Action) bool {
            return right_action != null and std.meta.eql(left, right_action.?);
        }
        pub const Hit = struct {
            bounds: Rect,
            action: Action,
            tip: []const u8,
            resize: ?layout.Axis = null,
            // Scroll tracks and small controls retain their original edges
            // even if a nearby divider's extra pointer area reaches them.
            protect: bool = false,
        };

        /// Stable actions survive layout changes. The hit map contains only visible, clipped parts.
        pub const Controls = struct {
            pub const ActionType = Action;
            allocator: std.mem.Allocator,
            hits: std.ArrayList(Hit) = .empty,
            highlights: ListHighlight.State = .{},
            pointer: Point = none,
            hover: ?Action = null,
            previous: ?Action = null,
            pressed: ?Action = null,
            travel: State.Travel(Action) = .{},
            keyboard: ?Action = null,
            /// Insertion point of the active editor in this surface's logical units.
            text_caret: ?Rect = null,
            hover_at: f32 = 0,
            now: f32 = 0,
            tip: []const u8 = "",
            tip_visible: bool = false,
            reduce_motion: bool = false,

            pub fn deinit(self: *Controls) void {
                self.hits.deinit(self.allocator);
                self.highlights.deinit(self.allocator);
            }
            /// Start visual travel at input time, even if the release arrives
            /// before the next paint. Direct callers can still set pressed.
            pub fn press(self: *Controls, action: ?Action, now: f32) void {
                self.pressed = action;
                self.travel.update(action, now, self.reduce_motion);
            }
            pub fn begin(self: *Controls, now: f32) void {
                const held = if (std.meta.eql(self.pressed, self.hover)) self.pressed else null;
                self.travel.update(held, now, self.reduce_motion);
                self.hits.clearRetainingCapacity();
                self.text_caret = null;
                self.highlights.begin();
                self.now = now;
                self.tip = "";
            }
            pub fn modal(self: *Controls) void {
                // Keep Tab and pointer navigation inside the frontmost overlay.
                self.hits.clearRetainingCapacity();
                self.text_caret = null;
            }
            pub fn hit(self: *const Controls, p: Point) ?Hit {
                var i = self.hits.items.len;
                var divider: ?Hit = null;
                var distance = std.math.inf(f32);
                while (i > 0) {
                    i -= 1;
                    const h = self.hits.items[i];
                    if (!h.bounds.contains(p)) continue;
                    const axis = h.resize orelse return if (h.protect) h else divider orelse h;
                    // At a T junction, use the nearest line, independent of
                    // the ordering of the nodes in the docking tree.
                    const d = if (axis == .horizontal) @abs(p.x - cx(h.bounds)) else @abs(p.y - cy(h.bounds));
                    if (d < distance) {
                        divider = h;
                        distance = d;
                    }
                }
                return divider;
            }
            /// Keep resize feedback on the grabbed divider when a minimum size
            /// stops the seam, or the pointer crosses a neighbouring control.
            pub fn pointerHit(self: *const Controls) ?Hit {
                if (self.pressed) |pressed| {
                    for (self.hits.items) |h| {
                        if (h.resize != null and sameAction(pressed, h.action)) return h;
                    }
                }
                return self.hit(self.pointer);
            }
            pub fn update(self: *Controls, p: Point, now: f32) void {
                self.pointer = p;
                const under = self.pointerHit();
                const current = if (under) |h| h.action else null;
                if (!std.meta.eql(self.hover, current)) {
                    self.previous = self.hover;
                    self.hover = current;
                    self.hover_at = now;
                    self.tip_visible = false;
                }
            }
            pub fn focusNext(self: *Controls, reverse: bool) void {
                const n = self.hits.items.len;
                if (n == 0) return;
                var i = if (reverse) @as(usize, 0) else n - 1;
                if (self.keyboard) |active| {
                    for (self.hits.items, 0..) |h, j| {
                        if (sameAction(active, h.action)) {
                            i = j;
                            break;
                        }
                    }
                }
                for (0..n) |_| {
                    i = if (reverse) (i + n - 1) % n else (i + 1) % n;
                    const action = self.hits.items[i].action;
                    if (@hasDecl(Action, "focusable") and !action.focusable()) continue;
                    self.keyboard = action;
                    return;
                }
            }
            pub fn heat(self: *const Controls, a: Action) f32 {
                if (sameAction(a, self.keyboard)) return 1;
                const phase = if (self.reduce_motion) 1 else ease((self.now - self.hover_at) / 0.145);
                if (sameAction(a, self.hover)) return 0.26 + 0.74 * phase;
                return if (sameAction(a, self.previous)) (1 - phase) * 0.54 else 0;
            }
        };

        pub const Canvas = struct {
            pub const ActionType = Action;
            list: *Draw.List,
            scratch: std.mem.Allocator,
            controls: *Controls,
            clip: Rect,
            scale: f32,
            time: f32,
            interactive: bool = true,
            list_hover: bool = true,
            font_metrics: ?TextMeasure.Metrics = null,
            text_size: ?f32 = null,
            text_color: ?Color = null,
            button_style: ?Draw.ButtonStyle = null,
            local_style: ?*const Appearance.Rule = null,

            pub fn font(c: Canvas, face_kind: Draw.Face, size: f32) TextMeasure {
                return .{ .metrics = c.font_metrics, .face = face_kind, .size = size, .scale = c.scale };
            }

            pub fn colors(c: Canvas) *const theme_mod.Palette {
                return c.appearance().colors();
            }
            pub fn appearance(c: Canvas) Appearance {
                var value = c.list.appearance();
                value.button_style = c.button_style orelse value.button_style;
                value.local = c.local_style orelse value.local;
                value.text_color = c.text_color orelse value.text_color;
                value.text_size = c.text_size orelse value.text_size;
                return value;
            }
            pub fn style(c: Canvas, role: Appearance.Role) Appearance.Style {
                return c.appearance().style(role);
            }
            pub fn resolve(c: Canvas, role: Appearance.Role, interaction: State) Appearance.Style {
                return c.appearance().resolve(role, interaction);
            }
            pub fn paintStyle(c: Canvas, b: Rect, value: Appearance.Style, radius: f32) !void {
                if (value.background[3] <= 0.001 or b.empty()) return;
                try c.paintRectangle(b, .{
                    .color = value.background,
                    .radius = value.corner(radius),
                    .material = value.material,
                    .intensity = value.intensity,
                    .light_response = value.light_response,
                });
            }
            pub fn tone(c: Canvas, comptime dark_rgb: u24, comptime light_rgb: u24) Color {
                return c.list.theme.tone(dark_rgb, light_rgb);
            }

            /// Project a run of text, icons, plots and material surfaces. Passing null
            /// restores the normal projection for subsequent draw commands.
            pub fn face(c: Canvas, projection: ?@import("roller.zig").Face) !void {
                try c.list.append(.{ .bounds = c.clip, .clip = c.clip, .paint = .{ .face = projection } });
            }
            pub fn roller(c: Canvas, color: Color, turns: @import("roller.zig").Turns) !void {
                try c.list.append(.{ .bounds = c.clip, .clip = c.clip, .paint = .{ .rectangle = .{ .color = color, .material = .roller, .detail = .{ turns.front.cosine, turns.front.sine, turns.seam, 0 } } } });
            }
            pub fn clipped(c: Canvas, r: Rect) Canvas {
                var copy = c;
                copy.clip = c.clip.intersect(r);
                return copy;
            }
            /// Report the insertion point even while the painted caret blinks
            /// or eases into place. Keep it inside the visible editing area.
            pub fn textCaret(c: Canvas, x: f32, y: f32, height: f32) void {
                if (!c.interactive or c.clip.empty() or height <= 0) return;
                const w = @min(1 / c.scale, c.clip.width);
                const h = @min(height, c.clip.height);
                c.controls.text_caret = rect(
                    std.math.clamp(x, c.clip.x, c.clip.x + (c.clip.width - w)),
                    std.math.clamp(y, c.clip.y, c.clip.y + (c.clip.height - h)),
                    w,
                    h,
                );
            }
            pub fn tr(_: Canvas, source: []const u8) []const u8 {
                return i18n.text(source);
            }
            pub fn formatBytes(c: Canvas, n: u64) ![]const u8 {
                if (n < 1024) return c.format("{d} B", .{n});
                var value = f(n);
                for ([_][]const u8{ "KiB", "MiB", "GiB", "TiB", "PiB", "EiB" }) |unit| {
                    value /= 1024;
                    if (value < 1024) return c.format("{d:.1} {s}", .{ value, unit });
                }
                unreachable;
            }

            pub fn formatText(c: Canvas, comptime pattern: i18n.Message, args: anytype) ![]const u8 {
                return i18n.format(c.scratch, pattern, args);
            }
            pub fn format(c: Canvas, comptime fmt: []const u8, args: anytype) ![]const u8 {
                return std.fmt.allocPrint(c.scratch, fmt, args);
            }
            pub fn fill(c: Canvas, b: Rect, color: Color, radius: f32) !void {
                if (color[3] <= 0.001) return;
                try c.list.append(.{ .bounds = b, .clip = c.clip, .paint = .{ .rectangle = .{ .color = color, .radius = radius } } });
            }
            pub fn fillBatch(c: Canvas, b: Rect, batch: Draw.RectBatch) !void {
                if (batch.items.len == 0 or batch.colors.len == 0 or batch.opacity <= 0) return;
                try c.list.append(.{ .bounds = b, .clip = c.clip, .paint = .{ .rect_batch = batch } });
            }
            pub fn frostedBackdrop(c: Canvas, bounds: Rect, effect: @import("../draw_list.zig").Backdrop) !void {
                if (effect.opacity <= 0 or bounds.intersect(c.clip).empty()) return;
                try c.list.append(.{ .bounds = bounds, .clip = c.clip, .paint = .{ .backdrop = effect } });
            }
            /// The supplied bounds stay solid. Only the region outside them
            /// fades, so a backing under text will not reduce its contrast.
            pub fn softFill(c: Canvas, b: Rect, color: Color, fade: Point, grain: f32) !void {
                if (b.empty() or color[3] <= 0.001) return;
                if (fade.x <= 0 or fade.y <= 0) return c.fill(b, color, 0);
                const outer = rect(b.x - fade.x, b.y - fade.y, b.width + fade.x * 2, b.height + fade.y * 2);
                try c.list.append(.{ .bounds = outer, .clip = c.clip, .paint = .{ .rectangle = .{
                    .color = color,
                    .material = .soft_fill,
                    .intensity = grain,
                    .detail = .{ fade.x, fade.y, 0, 0 },
                } } });
            }
            pub fn fadeY(c: Canvas, b: Rect, color: Color, fade: f32) !void {
                if (color[3] <= 0.001) return;
                try c.list.append(.{ .bounds = b, .clip = c.clip, .paint = .{ .rectangle = .{ .color = color, .fade_y = fade } } });
            }
            pub fn plot(c: Canvas, b: Rect, series: Draw.Plot) !void {
                if (series.data.len == 0) return;
                try c.list.append(.{ .bounds = b, .clip = c.clip, .paint = .{ .plot = series } });
            }
            /// A round-ended straight line. Coordinates and width use logical pixels.
            pub fn line(c: Canvas, a: Point, b: Point, thickness: f32, color: Color) !void {
                if (thickness <= 0 or color[3] <= 0) return;
                const pad = thickness * 0.5 + 1;
                const bounds = rect(@min(a.x, b.x) - pad, @min(a.y, b.y) - pad, @abs(a.x - b.x) + 2 * pad, @abs(a.y - b.y) + 2 * pad);
                try c.list.append(.{ .bounds = bounds, .clip = c.clip, .paint = .{ .rectangle = .{
                    .color = color,
                    .material = .segment,
                    .intensity = thickness,
                    .detail = .{ a.x, a.y, b.x, b.y },
                } } });
            }
            /// Sweep clockwise from twelve o'clock, in radians. Inner radius
            /// zero draws a pie slice. A full turn draws a disk or a ring.
            pub fn sector(c: Canvas, origin: Point, inner: f32, outer: f32, start: f32, sweep: f32, color: Color) !void {
                if (outer <= 0 or inner >= outer or sweep <= 0 or color[3] <= 0) return;
                const pad = outer + 1;
                const end = start + sweep;
                const half_planes: f32 = if (sweep >= std.math.tau) 0 else if (sweep > std.math.pi) -1 else 1;
                try c.list.append(.{ .bounds = rect(origin.x - pad, origin.y - pad, pad * 2, pad * 2), .clip = c.clip, .paint = .{ .rectangle = .{
                    .color = color,
                    .material = .sector,
                    .radius = @max(0, inner),
                    .intensity = half_planes,
                    .detail = .{ @sin(start), -@cos(start), @sin(end), -@cos(end) },
                } } });
            }
            /// A filled triangle from the center of bounds to two clockwise
            /// rim points. Adjacent triangles share their internal edges.
            pub fn fan(c: Canvas, bounds: Rect, a: Point, b: Point, color: Color) !void {
                if (bounds.empty() or color[3] <= 0) return;
                try c.list.append(.{ .bounds = bounds, .clip = c.clip, .paint = .{ .rectangle = .{
                    .color = color,
                    .material = .fan,
                    .detail = .{ a.x, a.y, b.x, b.y },
                } } });
            }
            pub fn plane(c: Canvas, p: Draw.Plane) !void {
                if (p.opacity <= 0.001 or p.transform.box.empty()) return;
                try c.list.append(.{ .bounds = c.clip, .clip = c.clip, .paint = .{ .plane = p } });
            }
            pub fn material(c: Canvas, b: Rect, color: Color, radius: f32, mat: Draw.Material, intensity: f32) !void {
                try c.paintRectangle(b, .{ .color = color, .radius = radius, .material = mat, .intensity = intensity });
            }
            pub fn paintRectangle(c: Canvas, b: Rect, value: Draw.Rectangle) !void {
                try c.list.append(.{ .bounds = b, .clip = c.clip, .paint = .{ .rectangle = value } });
            }
            /// Cut out the four corners of a filled container after its
            /// descendants have been drawn, including a child with its own
            /// background. The four small scissors avoid a full-window pass.
            pub fn roundCorners(c: Canvas, b: Rect, radius: f32, backdrop: Color) !void {
                const r = @min(radius, 0.5 * @min(b.width, b.height));
                if (r <= 0) return;
                const extent = @min(@ceil(r) + 1, 0.5 * @min(b.width, b.height));
                for ([_]f32{ b.x, right(b) - extent }) |x| {
                    for ([_]f32{ b.y, bottom(b) - extent }) |y| {
                        try c.clipped(rect(x, y, extent, extent)).material(b, backdrop, r, .corner_mask, 1);
                    }
                }
            }
            /// Opaque, stationary fine grain for control panels.
            pub fn matte(c: Canvas, b: Rect, radius: f32) !void {
                try c.paintRectangle(b, .{ .color = Draw.RenderStyle.matteColor(c.list.theme), .radius = radius, .material = .matte, .light_response = 1 });
            }
            /// Keep the caller's color. Matte adds screen-space grain,
            /// Mica and Minimal retain the original solid panel interiors.
            pub fn coat(c: Canvas, b: Rect, color: Color, radius: f32, grain: f32) !void {
                try Surface.coat(c, b, color, radius, grain);
            }
            pub fn fieldSurface(c: Canvas, b: Rect, interaction: State, radius: f32, color: Color) !void {
                try Surface.field(c, b, interaction, radius, color);
            }
            pub fn dialogSurface(c: Canvas, b: Rect, radius: f32) !void {
                try Surface.dialog(c, b, radius);
            }
            pub fn rowSelection(c: Canvas, b: Rect, radius: f32) !void {
                try c.paintStyle(b, c.resolve(.selection, .{ .selected = true }), radius);
            }
            /// Interior toolbars are always opaque, even in the Mica style.
            pub fn toolbarSurface(c: Canvas, b: Rect, radius: f32) !void {
                try c.paintStyle(b, c.style(.toolbar), radius);
            }
            pub fn grid(c: Canvas, b: Rect, pan: Point, step: f32, color: Color) !void {
                try c.list.append(.{ .bounds = b, .clip = c.clip, .paint = .{ .rectangle = .{ .color = color, .material = .grid, .detail = .{ pan.x, pan.y, step, 0 } } } });
            }
            pub fn cable(c: Canvas, start: Point, end: Point, color: Color, heat: f32) !void {
                try c.cablePath(start, end, color, heat, false);
            }
            pub fn verticalCable(c: Canvas, start: Point, end: Point, color: Color, heat: f32) !void {
                try c.cablePath(start, end, color, heat, true);
            }
            fn cablePath(c: Canvas, start: Point, end: Point, color: Color, heat: f32, vertical: bool) !void {
                const b = rect(@min(start.x, end.x) - 6, @min(start.y, end.y) - 6, @abs(end.x - start.x) + 12, @abs(end.y - start.y) + 12);
                try c.list.append(.{ .bounds = b, .clip = c.clip, .paint = .{ .rectangle = .{ .color = color, .material = if (vertical) .vertical_cable else .cable, .detail = .{ start.x - b.x, start.y - b.y, end.x - b.x, end.y - b.y }, .intensity = heat } } });
            }
            pub fn hline(c: Canvas, x: f32, y: f32, w: f32, color: Color) !void {
                try c.fill(rect(x, y, w, 1 / c.scale), color, 0);
            }
            pub fn vline(c: Canvas, x: f32, y: f32, h: f32, color: Color) !void {
                try c.fill(rect(x, y, 1 / c.scale, h), color, 0);
            }
            /// Thin frame for a translucent drop target. Leave the contents visible.
            pub fn outline(c: Canvas, b: Rect, color: Color) !void {
                if (b.empty()) return;
                const t = @min(1.5, b.width * 0.5, b.height * 0.5);
                try c.fill(rect(b.x, b.y, b.width, t), color, 0);
                try c.fill(rect(b.x, bottom(b) - t, b.width, t), color, 0);
                try c.fill(rect(b.x, b.y + t, t, b.height - 2 * t), color, 0);
                try c.fill(rect(right(b) - t, b.y + t, t, b.height - 2 * t), color, 0);
            }
            pub fn border(c: Canvas, b: Rect, color: Color, radius: f32, bg: Color) !void {
                try c.fill(b, color, radius);
                try c.fill(b.inset(1 / c.scale), bg, @max(0, radius - 1 / c.scale));
            }
            /// The bitmap is borrowed until the frame has been submitted.
            pub fn image(c: Canvas, r: Rect, source: *const Image, options: Image.PaintOptions) !void {
                const clip = c.clip.intersect(r);
                if (clip.empty() or options.opacity <= 0) return;
                try c.list.append(.{ .bounds = r, .clip = clip, .paint = .{ .image = .{ .source = source, .options = options } } });
            }
            pub fn icon(c: Canvas, r: Rect, kind: Icon, size: f32, color: Color) !void {
                try c.list.append(.{ .bounds = mid(r, size, size), .clip = c.clip.intersect(r), .paint = .{ .icon = .{ .kind = kind, .color = color } } });
            }
            /// Use a static full-color asset without adding it to the library's Icon enum.
            pub fn artwork(c: Canvas, r: Rect, comptime source: Draw.Artwork.Source, size: f32, opacity: f32) !void {
                try c.list.append(.{ .bounds = mid(r, size, size), .clip = c.clip.intersect(r), .paint = .{ .artwork = .{
                    .source = source,
                    .opacity = std.math.clamp(opacity, 0, 1),
                } } });
            }
            pub fn text(c: Canvas, r: Rect, t: Draw.Text) !void {
                try c.list.append(.{ .bounds = r, .clip = c.clip, .paint = .{ .text = t } });
            }
            pub fn label(c: Canvas, r: Rect, value: []const u8, size: f32, color: Color) !void {
                try c.text(r, .{ .value = value, .size = size, .color = color });
            }
            /// Titles keep both ends visible when clipped by a narrow header.
            pub fn fittedTitle(c: Canvas, r: Rect, value: []const u8, size: f32, kind: Draw.Face, color: Color) !void {
                if (r.empty()) return;
                const fitted = try c.font(kind, size).fit(c.scratch, value, r.width - 2);
                try c.text(r, .{ .value = fitted, .size = size, .face = kind, .color = color });
            }
            /// Size the tooltip to its actual text and keep all lines inside
            /// the surface, even for a tab in a narrow detached window.
            pub fn tooltip(c: Canvas, p: Point, value: []const u8) !void {
                const area = c.clip.inset(8);
                const line_height = 18;
                const max_lines = index((area.height - 10) / line_height);
                const room = @min(area.width - 20, 560);
                if (value.len == 0 or room < 16 or max_lines == 0) return;
                const size = 11.8;
                const metrics = c.font(.ui, size);
                const lines = try c.scratch.alloc([]const u8, @min(value.len, max_lines));
                var count: usize = 0;
                var width: f32 = 0;
                var rest = value;
                while (rest.len != 0 and count < lines.len) {
                    const part = metrics.takeLine(&rest, room);
                    lines[count] = part;
                    if (count + 1 == lines.len and rest.len != 0) {
                        const prefix = metrics.lineEnd(part, room - metrics.width("…"));
                        lines[count] = try c.format("{s}…", .{part[0..prefix]});
                    }
                    width = @max(width, metrics.width(lines[count]));
                    count += 1;
                }
                const w = @min(area.width, @ceil(width) + 20);
                const h = f(count) * line_height + 10;
                const x = std.math.clamp(p.x + 11, area.x, right(area) - w);
                const y = if (p.y + 20 + h <= bottom(area)) p.y + 20 else @max(area.y, p.y - h - 8);
                const radius: f32 = c.style(.hint).corner(4);
                try Surface.framed(c, rect(x, y, w, h), c.tone(0x515151, 0xbac3d1), radius, c.tone(0x161616, 0xffffff), 0.6);
                for (lines[0..count], 0..) |line_text, i| {
                    try c.label(rect(x + 9, y + 5 + f(i) * line_height, w - 18, line_height), line_text, size, c.colors().ink);
                }
            }
            pub fn strong(c: Canvas, r: Rect, value: []const u8, size: f32, color: Color) !void {
                try c.text(r, .{ .value = value, .size = size, .face = .strong, .color = color });
            }
            pub fn center(c: Canvas, r: Rect, value: []const u8, size: f32, color: Color) !void {
                try c.text(r, .{ .value = value, .size = size, .color = color, .centered = true });
            }
            pub fn code(c: Canvas, r: Rect, value: []const u8, size: f32, color: Color) !void {
                try c.text(r, .{ .value = value, .size = size, .color = color, .face = .code });
            }
            pub fn listHighlight(c: Canvas, comptime site: std.builtin.SourceLocation, options: ListHighlight.Options) ListHighlight {
                return ListHighlight.init(c, site, options);
            }
            fn register(c: Canvas, r: Rect, action: Action, tip: []const u8, axis: ?layout.Axis, protect: bool) !f32 {
                if (!c.interactive) return 0;
                const bounds = r.intersect(c.clip);
                if (bounds.empty()) return 0;
                const controls = c.controls;
                try controls.hits.append(controls.allocator, .{ .bounds = bounds, .action = action, .tip = tip, .resize = axis, .protect = protect });
                return controls.heat(action);
            }
            pub fn hit(c: Canvas, r: Rect, action: Action, tip: []const u8) !f32 {
                return c.register(r, action, tip, null, false);
            }
            pub fn protectedHit(c: Canvas, r: Rect, action: Action, tip: []const u8) !f32 {
                return c.register(r, action, tip, null, true);
            }
            /// Axis is the direction of motion. Expand only across the seam.
            pub fn divider(c: Canvas, seam: Rect, axis: layout.Axis, action: Action, tip: []const u8) !f32 {
                const handle = if (axis == .horizontal)
                    mid(seam, @max(13, seam.width), seam.height)
                else
                    mid(seam, seam.width, @max(13, seam.height));
                return c.register(handle, action, tip, axis, false);
            }
            pub fn listItem(c: Canvas, highlight: *ListHighlight, r: Rect, action: Action, tip: []const u8) !f32 {
                if (!c.interactive) return 0;
                highlight.track(r);
                const heat = try c.hit(r, action, tip);
                if (sameAction(action, c.controls.pressed) and sameAction(action, c.controls.hover))
                    try c.fill(r, alpha(c.colors().ink, 0.08), highlight.options.radius);
                if (sameAction(action, c.controls.keyboard)) try c.hline(r.x + 3, bottom(r) - 1, r.width - 6, c.colors().focus);
                return heat;
            }
            /// A directly painted menu can keep its keyboard candidate while
            /// the pointer previews another row. Only one highlight travels.
            pub fn menuCandidate(c: Canvas, highlight: *ListHighlight, r: Rect, action: Action, tip: []const u8, selected: bool, flat_selection: ?Color) !Appearance.Style {
                if (c.list.render_style != .matte) {
                    const heat = try c.listItem(highlight, r, action, tip);
                    if (selected) {
                        if (flat_selection) |color| try c.fill(r, color, highlight.options.radius) else try c.rowSelection(r, highlight.options.radius);
                    }
                    return c.resolve(.menu_item, .{ .selected = selected, .hovered = heat > 0 });
                }
                _ = try c.hit(r, action, tip);
                const over = highlight.over(r);
                return highlight.menuItemState(r, .{
                    .selected = selected,
                    .hovered = over or (selected and highlight.target == null),
                    .pressed = over and sameAction(action, c.controls.pressed),
                    .depression = if (over) c.controls.travel.amount(action, c.time) else 0,
                });
            }
            pub fn button(c: Canvas, r: Rect, action: Action, tip: []const u8) !f32 {
                if (!c.interactive) return 0;
                const heat = try c.protectedHit(r, action, tip);
                const down = sameAction(action, c.controls.pressed) and sameAction(action, c.controls.hover);
                if (down or heat > 0) {
                    var wash = c.resolve(.tool_hover, .{ .pressed = down, .hovered = true });
                    wash.background[3] *= if (down) 0.12 else 0.083 * heat;
                    if (wash.material == .metal) wash.intensity *= heat;
                    try c.paintStyle(r, wash, 4);
                }
                if (sameAction(action, c.controls.keyboard)) try c.hline(r.x + 3, bottom(r) - 1, r.width - 6, c.colors().focus);
                return heat;
            }
            pub fn scrollThumb(c: Canvas, heat: f32, held: bool) Color {
                return c.list.theme.scrollThumb(heat, held);
            }
            pub fn state(c: Canvas, r: Rect, action: Action, tip: []const u8) !State {
                if (!c.interactive) return .{};
                _ = try c.protectedHit(r, action, tip);
                return State.from(c, action);
            }
            /// Register the full hit area and return the moving face for a
            /// custom icon, value or caption. Hover-only rows use button().
            pub fn buttonFace(c: Canvas, r: Rect, action: Action, tip: []const u8, options: Keycap.Surface) !Rect {
                return Keycap.surface(c, r, options, try c.state(r, action, tip));
            }
            pub fn textButton(c: Canvas, r: Rect, action: Action, options: Button) !void {
                try options.paint(c, r, try c.state(r, action, options.label));
            }
            pub fn toggle(c: Canvas, r: Rect, action: Action, control: *Toggle) !void {
                try control.paint(c, r, try c.state(r, action, ""));
            }
            pub fn checkbox(c: Canvas, r: Rect, action: Action, control: Toggle) !void {
                try control.paintCheckbox(c, r, try c.state(r, action, ""));
            }
            pub fn slider(c: Canvas, r: Rect, action: Action, control: Range.Slider, tip: []const u8) !void {
                try control.paint(c, r, try c.state(r, action, tip));
            }
            pub fn fader(c: Canvas, r: Rect, action: Action, control: Range.Fader, tip: []const u8) !void {
                try control.paint(c, r, try c.state(r, action, tip));
            }
            pub fn knob(c: Canvas, r: Rect, action: Action, control: Range.Knob, tip: []const u8) !void {
                try control.paint(c, r, try c.state(r, action, tip));
            }
            pub const Segment = ToggleGroup(Action).Item;
            pub fn segments(c: Canvas, track: Rect, items: []const Segment, selected: usize) !void {
                try ToggleGroup(Action).paintSingle(c, track, items, selected);
            }
            /// Hosts own persistence and choose how each style maps to an action.
            pub fn renderStylePicker(c: Canvas, track: Rect, comptime map: fn (Draw.RenderStyle) Action) !void {
                try c.segments(track, &.{
                    .{ .action = map(.mica), .label = translate(.mica), .icon = .layers, .tip = translate(.tinted_mica_bars_and_rounded_buttons) },
                    .{ .action = map(.matte), .label = translate(.matte), .icon = .grip, .tip = translate(.fine_grain_and_dished_buttons) },
                    .{ .action = map(.minimal), .label = translate(.minimal), .icon = .panel, .tip = translate(.solid_bars_and_flat_controls) },
                }, @backingInt(c.list.render_style));
            }
            pub fn tool(c: Canvas, b: Rect, a: Action, kind: Icon, tip: []const u8, active: bool) !void {
                return c.paintTool(b, a, kind, tip, active, c.appearance().buttonStyle(), c.list.theme.iconColor(kind));
            }
            /// Panel chrome stays quiet until hovered or keyboard focused.
            pub fn flatTool(c: Canvas, b: Rect, a: Action, kind: Icon, tip: []const u8, active: bool) !void {
                return c.paintTool(b, a, kind, tip, active, .flat, c.list.theme.iconColor(kind));
            }
            /// For icons reused across features, e.g. a crosshair to find a commit.
            pub fn flatToolGroup(c: Canvas, b: Rect, a: Action, kind: Icon, tip: []const u8, active: bool, group: theme_mod.IconGroup) !void {
                return c.paintTool(b, a, kind, tip, active, .flat, c.list.theme.iconGroupColor(group));
            }
            fn paintTool(c: Canvas, b: Rect, a: Action, kind: Icon, tip: []const u8, active: bool, button_style: Draw.ButtonStyle, icon_ink: Color) !void {
                const interaction = try c.state(b, a, tip);
                var options = Keycap.Surface.tool(c, active);
                options.appearance = button_style;
                options.quiet = !active and (button_style == .flat or kind == .close);
                if (button_style == .flat and !active) options.color = alpha(c.colors().ink, 0.14);
                const side = @min(b.width, b.height);
                const cap_box = if (button_style == .tactile and c.style(.tool_button).material == .button_cap) mid(b, side, side) else b;
                const top = try Keycap.surface(c, cap_box.inset(0.5), options, interaction);
                const tint = if (interaction.disabled) c.colors().dim else mix(icon_ink, c.colors().ink, interaction.hoverAmount() * 0.22);
                const size = if (button_style == .tactile) @min(19, @max(14, side * 0.54)) else @as(f32, 16);
                try c.icon(top, kind, @min(size, top.width, top.height), tint);
            }
            pub fn menuSurface(c: Canvas, b: Rect, radius: f32) !void {
                try Surface.popup(c, b, radius, true);
            }
            pub fn popup(c: Canvas, b: Rect) !void {
                try Surface.popup(c, b, 6, false);
            }
        };
    };
}
test "topmost hit, keyboard focus and hover use the same clipped controls" {
    const Action = enum { save, undo };
    const Kit = Toolkit(Action);
    var controls: Kit.Controls = .{ .allocator = std.testing.allocator };
    defer controls.deinit();
    var list: Draw.List = .{ .allocator = std.testing.allocator };
    defer list.deinit();
    const c: Kit.Canvas = .{ .list = &list, .controls = &controls, .scratch = std.testing.allocator, .clip = rect(0, 0, 40, 20), .time = 0, .scale = 1 };
    _ = try c.hit(rect(0, 0, 99, 20), .save, "");
    _ = try c.hit(rect(20, 0, 40, 20), .undo, "");
    try std.testing.expect(controls.hit(.{ .x = 50, .y = 12 }) == null);
    controls.update(.{ .x = 32, .y = 1 }, 0);
    try std.testing.expect(controls.hover == .undo);
    controls.focusNext(false);
    try std.testing.expect(controls.keyboard == .save);
}

test "only visible interactive text targets own the input caret for the current frame" {
    const t = std.testing;
    const Kit = Toolkit(enum { input });
    var controls: Kit.Controls = .{ .allocator = t.allocator };
    defer controls.deinit();
    var list: Draw.List = .{ .allocator = t.allocator };
    defer list.deinit();
    const c: Kit.Canvas = .{ .list = &list, .controls = &controls, .scratch = t.allocator, .clip = rect(10, 20, 80, 30), .time = 0, .scale = 2 };
    c.textCaret(42, 22, 16);
    var preview = c;
    preview.interactive = false;
    preview.textCaret(11, 20, 12);
    c.clipped(rect(200, 200, 10, 10)).textCaret(202, 203, 8);
    try t.expectEqual(rect(42, 22, 0.5, 16), controls.text_caret.?);
    controls.modal();
    try t.expect(controls.text_caret == null);
    c.clipped(rect(40, 25, 20, 18)).textCaret(99, -5, 14);
    try t.expectEqual(rect(59.5, 25, 0.5, 14), controls.text_caret.?);
    controls.begin(1);
    try t.expect(controls.text_caret == null);
}

test "a virtual menu follows the pointer on either side of the keyboard candidate" {
    const t = std.testing;
    const Action = enum { first, current, last };
    const Kit = Toolkit(Action);
    var controls: Kit.Controls = .{ .allocator = t.allocator, .reduce_motion = true };
    defer controls.deinit();
    var list = Draw.List{ .allocator = t.allocator };
    defer list.deinit();
    const c = Kit.Canvas{ .list = &list, .controls = &controls, .scratch = t.allocator, .clip = rect(0, 0, 200, 90), .time = 1, .scale = 1.5 };
    for ([_]Point{ .{ .x = 80, .y = 10 }, .{ .x = 80, .y = 76 }, none }, [_]Action{ .first, .last, .current }) |pointer, expected| {
        controls.pointer = pointer;
        controls.begin(c.time);
        list.clear();
        var highlight = c.listHighlight(@src(), .{ .gap = 1 });
        for (std.meta.tags(Action), 0..) |action, i| {
            const box = rect(4, 3 + f(i) * 28, 192, 27);
            _ = try c.menuCandidate(&highlight, box, action, "", action == .current, null);
        }
        try highlight.paint();
        try t.expectEqual(@as(usize, 2), list.commands.items.len);
        const seat = list.commands.items[0];
        const cap = list.commands.items[1];
        try t.expectEqual(controls.hits.items[1].bounds, seat.bounds);
        try t.expectEqual(controls.hits.items[@backingInt(expected)].bounds, cap.bounds);
        try t.expectEqual(expected, controls.hit(.{ .x = cx(cap.bounds), .y = cy(cap.bounds) }).?.action);
        try t.expectEqual(.matte_control, cap.paint.rectangle.material);
    }
}

test "host artwork uses the canvas clip and does not replace a built-in icon" {
    const t = std.testing;
    const Kit = Toolkit(enum { item });
    var controls: Kit.Controls = .{ .allocator = t.allocator };
    defer controls.deinit();
    var list: Draw.List = .{ .allocator = t.allocator };
    defer list.deinit();
    const c = Kit.Canvas{ .list = &list, .controls = &controls, .scratch = t.allocator, .clip = rect(10, 0, 50, 30), .time = 0, .scale = 1 };
    const source = @embedFile("languages/zig.bgra");
    const area = rect(0, 0, 40, 30);
    try c.artwork(area, source, 24, 1.5);
    try c.icon(area, .mark, 24, ink);
    const mark = list.commands.items[0];
    try t.expect(mark.batched() and mark.paint == .artwork);
    try t.expectEqual(rect(8, 3, 24, 24), mark.bounds);
    try t.expectEqual(rect(10, 0, 30, 30), mark.clip);
    try t.expectEqual(@as(f32, 1), mark.paint.artwork.opacity);
    try t.expectEqualSlices(u8, source, mark.paint.artwork.source);
    try t.expectEqual(Icon.mark, list.commands.items[1].paint.icon.kind);
}

test "a long tab path wraps inside a narrow surface without losing any bytes" {
    const t = std.testing;
    const Kit = Toolkit(enum { tab });
    var controls: Kit.Controls = .{ .allocator = t.allocator };
    defer controls.deinit();
    var list: Draw.List = .{ .allocator = t.allocator };
    defer list.deinit();
    var scratch = std.heap.ArenaAllocator.init(t.allocator);
    defer scratch.deinit();
    const path = "E:\\project\\测试工作区\\src\\ViewportWindowManagement_跨窗口拖动与布局_ReleaseCoordinator.zig";
    const bounds = rect(0, 0, 248, 220);
    const c = Kit.Canvas{ .list = &list, .controls = &controls, .scratch = scratch.allocator(), .clip = bounds, .time = 0, .scale = 1.25 };
    try c.tooltip(.{ .x = right(bounds) - 1, .y = bottom(bounds) - 1 }, path);
    var lines: usize = 0;
    var rest: []const u8 = path;
    for (list.commands.items) |cmd| {
        try t.expect(cmd.bounds.x >= 8 and cmd.bounds.y >= 8);
        try t.expect(right(cmd.bounds) <= right(bounds) - 8 and bottom(cmd.bounds) <= bottom(bounds) - 8);
        if (cmd.paint != .text) continue;
        const run = cmd.paint.text;
        try t.expect(std.unicode.utf8ValidateSlice(run.value));
        try t.expect(c.font(run.face, run.size).width(run.value) <= cmd.bounds.width);
        try t.expect(std.mem.startsWith(u8, rest, run.value));
        rest = rest[run.value.len..];
        lines += 1;
    }
    try t.expect(lines > 1 and rest.len == 0);
}

test "expanded divider targets choose the nearest seam and protect controls at the edge" {
    const t = std.testing;
    const Kit = Toolkit(enum { content, x, y, scrollbar, close });
    var ctl: Kit.Controls = .{ .allocator = t.allocator };
    defer ctl.deinit();
    var list: Draw.List = .{ .allocator = t.allocator };
    defer list.deinit();
    const c: Kit.Canvas = .{ .list = &list, .controls = &ctl, .scratch = t.allocator, .clip = rect(0, 0, 200, 120), .time = 0, .scale = 1.5 };
    _ = try c.hit(c.clip, .content, "");
    _ = try c.protectedHit(rect(90, 10, 8, 20), .scrollbar, "");
    _ = try c.button(rect(102, 8, 24, 24), .close, "");
    _ = try c.state(rect(22, 55, 42, 4), .close, "");
    _ = try c.divider(rect(0, 59, 99, 3), .vertical, .y, "");
    _ = try c.divider(rect(99, 0, 3, 120), .horizontal, .x, "");
    try t.expectEqual(.scrollbar, ctl.hit(.{ .x = 96, .y = 20 }).?.action);
    try t.expectEqual(.close, ctl.hit(.{ .x = 105, .y = 20 }).?.action);
    try t.expectEqual(.content, ctl.hit(.{ .x = 93, .y = 38 }).?.action);
    try t.expectEqual(.x, ctl.hit(.{ .x = 94.5, .y = 38 }).?.action);
    try t.expectEqual(.x, ctl.hit(.{ .x = 106.5, .y = 38 }).?.action);
    try t.expectEqual(.y, ctl.hit(.{ .x = 95, .y = 60 }).?.action);
    try t.expectEqual(.x, ctl.hit(.{ .x = 98, .y = 55 }).?.action);
    try t.expectEqual(.y, ctl.hit(.{ .x = 44, .y = 66 }).?.action);
    try t.expectEqual(.close, ctl.hit(.{ .x = 44, .y = 57 }).?.action);
    try t.expect(ctl.hit(.{ .x = 100, .y = 121 }) == null);

    ctl.pressed = .x;
    ctl.update(.{ .x = 44, .y = 66 }, 0.2);
    try t.expectEqual(.horizontal, ctl.pointerHit().?.resize.?);
    try t.expectEqual(.x, ctl.hover.?);
    try t.expectEqual(.y, ctl.hit(ctl.pointer).?.action);
    ctl.pressed = null;
    ctl.update(ctl.pointer, 0.3);
    try t.expectEqual(.vertical, ctl.pointerHit().?.resize.?);
    try t.expectEqual(.y, ctl.hover.?);
}

test "a single list backdrop slides under labels, follows reversals and leaves hit testing immediate" {
    const t = std.testing;
    const Kit = Toolkit(enum { one, two, three });
    const Fixture = struct {
        fn paint(canvas: Kit.Canvas, y: f32, time: f32) !void {
            var c = canvas;
            c.list.clear();
            c.controls.begin(time);
            c.controls.pointer = .{ .x = 15, .y = y };
            c.time = time;
            var marker = c.listHighlight(@src(), .{ .gap = 2 });
            for ([_]Kit.Controls.ActionType{ .one, .two, .three }, 0..) |a, i| {
                const row = rect(4, f(i) * 28, 90, 26);
                _ = try c.listItem(&marker, row, a, "");
                try c.label(row, @tagName(a), 12, c.colors().ink);
            }
            try marker.paint();
        }
    };
    var ctl: Kit.Controls = .{ .allocator = t.allocator };
    defer ctl.deinit();
    var list: Draw.List = .{ .allocator = t.allocator };
    defer list.deinit();
    const c: Kit.Canvas = .{ .list = &list, .controls = &ctl, .scratch = t.allocator, .clip = rect(0, 0, 100, 80), .time = 0, .scale = 1.5 };
    try Fixture.paint(c, 10, 0);
    try Fixture.paint(c, 68, 0.2);
    try t.expectEqual(.three, ctl.hit(ctl.pointer).?.action);
    try t.expectEqual(@as(f32, 0), list.commands.items[0].bounds.y);
    try Fixture.paint(c, 68, 0.24);
    const moving = list.commands.items[0];
    try t.expect(moving.paint == .rectangle and moving.bounds.y > 0 and moving.bounds.y < 56);
    try t.expectEqual(c.clip, moving.clip);
    try t.expectEqual(4, list.commands.items.len);
    try Fixture.paint(c, 10, 0.24);
    try t.expectEqual(moving.bounds, list.commands.items[0].bounds);
    try Fixture.paint(c, 10, 0.27);
    try t.expect(list.commands.items[0].bounds.y < moving.bounds.y);
    try Fixture.paint(c, 27, 0.34);
    try t.expectEqual(1, ctl.highlights.tracks.items.len);
    try Fixture.paint(c, 88, 0.45);
    try Fixture.paint(c, 88, 0.58);
    try t.expectEqual(3, list.commands.items.len);
    ctl.reduce_motion = true;
    try Fixture.paint(c, 70, 0.60);
    try t.expectEqual(@as(f32, 56), list.commands.items[0].bounds.y);
    try Fixture.paint(c, 10, 0.61);
    try t.expectEqual(@as(f32, 0), list.commands.items[0].bounds.y);
    try t.expectEqual(0, ctl.highlights.tracks.items.len);
}

test "the sliding sheen remains above opaque switches without covering their labels" {
    const t = std.testing;
    const Kit = Toolkit(enum { first, second });
    var ctl = Kit.Controls{ .allocator = t.allocator, .pointer = .{ .x = 10, .y = 10 } };
    defer ctl.deinit();
    var list = Draw.List{ .allocator = t.allocator };
    defer list.deinit();
    const track = rect(0, 0, 180, 30);
    var c = Kit.Canvas{ .list = &list, .controls = &ctl, .scratch = t.allocator, .clip = track, .time = 0, .scale = 1.25 };
    for ([_]f32{ 0, 0.2, 0.245 }) |now| {
        c.time = now;
        ctl.begin(now);
        list.clear();
        if (now != 0) ctl.pointer.x = 128;
        try c.segments(track, &.{ .{ .label = "A", .action = .first }, .{ .label = "B", .action = .second } }, 0);
    }
    const items = list.commands.items;
    var track_seen = false;
    var cap_seen = false;
    for (items) |item| {
        if (item.paint != .rectangle) continue;
        const face = item.paint.rectangle;
        if (face.material == .matte_control and face.detail[0] < 0) {
            try t.expectEqual(track, item.bounds);
            track_seen = true;
        } else if (face.material == .button_cap) {
            try t.expect(track_seen and item.bounds.width < track.width);
            cap_seen = true;
        }
    }
    try t.expect(cap_seen);
    const marker = items[items.len - 1];
    try t.expectEqual(.flat, marker.paint.rectangle.material);
    try t.expect(marker.bounds.x > 2 and marker.bounds.x < 90);
    try t.expect(marker.paint.rectangle.color[3] > 0 and marker.paint.rectangle.color[3] < 0.1);
    try t.expectEqual(.second, ctl.hit(ctl.pointer).?.action);
}
