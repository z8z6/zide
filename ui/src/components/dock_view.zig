//! Reusable tab strips, docking targets, drag previews, and divider handling.
//! The caller provides tab labels, content, and a native window policy.
const translate = @import("../messages.zig").tr;
const std = @import("std");
const ui = @import("controls.zig");
const Rect = ui.Rect;
const Point = ui.Point;
const rect = ui.rect;
const f = ui.f;
const alpha = ui.alpha;
const rgb = ui.rgb;

pub fn View(comptime Model: type) type {
    return struct {
        const Self = @This();
        const Item = Model.Item;
        const Id = Model.Id;

        /// Embed as the 'dock' field of the application's action union.
        pub const Action = union(enum) {
            tab: Item,
            group: Id,
            close: Item,
            close_group: Id,
            zoom: Id,
            menu: Id,
            divider: Id,
            move: Id,
            resize: Id,
            return_group: Id,
            inactive,

            pub fn focusable(a: Action) bool {
                return switch (a) {
                    .tab, .close, .close_group, .zoom, .menu, .return_group => true,
                    else => false,
                };
            }
        };
        pub const Label = struct {
            title: []const u8,
            short_title: ?[]const u8 = null,
            tip: []const u8 = "",
            icon: ui.Icon,
            tint: ui.Color = ui.sub,
            dirty: bool = false,
            pinned: bool = false,
            closeable: bool = true,
            /// Null lets the strip measure proportional text and share room.
            width: ?f32 = 122,
        };
        pub const Style = struct {
            height: f32 = 34,
            /// A limit, not a fixed height. Side strips always use one column.
            max_rows: u8 = 1,
            radius: f32 = 4,
            tabs: ui.Color = rgb(0x191919),
            tabs_material: @import("../draw_list.zig").Material = .flat,
            body_material: @import("../draw_list.zig").Material = .flat,
            tabs_intensity: f32 = 0.64,
            body_intensity: f32 = 0.6,
            tabs_light_response: f32 = 1,
            body_light_response: f32 = ui.Appearance.panel_response,
            body: ui.Color = rgb(0x262626),
            menu: bool = true,
            /// Never offer to close a group containing a protected visible tab.
            close_group: bool = true,
            zoom: bool = true,
            native_maximized: bool = false,
        };
        pub const Release = union(enum) { click: Action, moved: Item, resized, cancel };
        const Slot = struct { rect: Rect, id: Id, item: Item };
        const Drag = struct {
            action: Action,
            start: Point,
            initial: Rect,
            offset: f32 = 0,
            moving: bool = false,
            drop: ?Model.Drop = null,
            target_window: ?Id = null,
            marker: ?f32 = null,
            marker_row: ?Rect = null,
            preview_since: ?f32 = null,
        };
        drag: ?Drag = null,
        slots: [Model.max_tabs]?Slot = @splat(null),
        current: [Model.max_nodes]?Item = @splat(null),
        previous: [Model.max_nodes]?Item = @splat(null),
        changed_at: [Model.max_nodes]f32 = @splat(0),
        heights: [Model.max_nodes]f32 = @splat(34),
        close_tip: []const u8 = "关闭",
        close_group_tip: []const u8 = "关闭页面组",
        zoom_tip: []const u8 = "最大化或还原   双击标签",
        menu_tip: []const u8 = "面板选项",

        pub fn dragging(self: *const Self) bool {
            return self.drag != null and self.drag.?.moving;
        }
        pub fn isTabDrag(self: *const Self) bool {
            return self.drag != null and self.drag.?.action == .tab;
        }
        pub fn isDockDrag(self: *const Self) bool {
            const state = self.drag orelse return false;
            return state.action == .tab or state.action == .group;
        }
        pub fn dragItem(self: *const Self, m: *const Model) ?Item {
            const state = self.drag orelse return null;
            return switch (state.action) {
                .tab => |it| it,
                .group => |id| if (id < Model.max_nodes and m.nodes[id].kind == .tabs) m.nodes[id].kind.tabs.current else null,
                else => null,
            };
        }
        pub fn cancel(self: *Self) void {
            self.drag = null;
        }
        pub fn press(self: *Self, m: *Model, a: Action, p: Point) void {
            var state: Drag = .{ .action = a, .start = p, .initial = .{} };
            switch (a) {
                .tab => |it| {
                    const id = m.find(it) orelse return;
                    state.initial = m.nodes[id].bounds;
                },
                .group => |id| {
                    if (id >= Model.max_nodes or m.nodes[id].kind != .tabs) return;
                    state.initial = m.nodes[id].bounds;
                },
                .divider => |id| {
                    const n = &m.nodes[id];
                    if (n.kind != .split) return;
                    state.initial = n.grip;
                    state.offset = if (n.kind.split.axis == .horizontal) p.x - n.grip.x else p.y - n.grip.y;
                },
                .move, .resize => |id| {
                    if (m.native_windows) return;
                    state.initial = m.nodes[id].bounds;
                },
                else => {},
            }
            self.drag = state;
        }
        pub fn motion(self: *Self, m: *Model, p: Point) void {
            const state = if (self.drag) |*s| s else return;
            const dx = p.x - state.start.x;
            const dy = p.y - state.start.y;
            if (!state.moving and @abs(dx) + @abs(dy) < 4) return;
            switch (state.action) {
                .divider => |id| m.resize(id, p, state.offset),
                .move, .resize => |id| {
                    var r = state.initial;
                    if (state.action == .move) {
                        r.x += dx;
                        r.y += dy;
                    } else {
                        r.width += dx;
                        r.height += dy;
                    }
                    m.nodes[id].floating = m.fitFloat(r);
                    m.custom = true;
                },
                .tab, .group => {},
                else => return,
            }
            state.moving = true;
        }
        pub fn release(self: *Self, m: *Model) Release {
            const state = self.drag orelse return .cancel;
            defer self.drag = null;
            if (!state.moving) return .{ .click = state.action };
            const item = self.dragItem(m) orelse return .resized;
            if (state.drop) |dest| if (applyDrop(m, state.action, dest)) return .{ .moved = item };
            return .cancel;
        }
        fn applyDrop(m: *Model, action: Action, dest: Model.Drop) bool {
            return switch (action) {
                .tab => |it| m.move(it, dest),
                .group => |id| m.moveGroup(id, dest),
                else => false,
            };
        }

        /// A supplied rectangle forces a float. Otherwise test strips and
        /// edges first and float in the center of the panel.
        pub fn aim(self: *Self, m: *const Model, p: Point, window: ?Id, external: ?Rect, share: f32) void {
            if (!self.dragging() or !self.isDockDrag()) return;
            if (external == null and self.tryDock(m, p, window, share)) return;
            const box = external orelse self.floatingBounds(m, p, 1);
            const dest = Model.Drop{
                .target = Model.invalid,
                .side = .floating,
                .preview = if (m.native_windows) box else m.fitFloat(box),
            };
            const state = &self.drag.?;
            var copy = m.*;
            self.setTarget(window, if (applyDrop(&copy, state.action, dest)) dest else null);
            state.marker = null;
            state.marker_row = null;
        }

        /// A native host passes a desktop point in pixels, while an embedded
        /// host uses logical coordinates. Width and height stay in UI units.
        pub fn floatingBounds(self: *const Self, m: *const Model, p: Point, scale: f32) Rect {
            const d = self.drag.?;
            const size = d.initial;
            const existing = if (d.action == .group) m.nodes[d.action.group].floating else null;
            const width = if (existing) |r| r.width else std.math.clamp(size.width, 388, 830);
            const height = if (existing) |r| r.height else std.math.clamp(size.height, 278, 625);
            // Keep the pointer over the dragged strip, including vertical rails.
            const x = std.math.clamp(d.start.x - size.x, 8, @max(8, size.width - 8));
            const y = std.math.clamp(d.start.y - size.y, 8, @max(8, size.height - 8));
            const offset_x = if (d.action == .group) width * x / @max(1, size.width) else 64;
            const offset_y = if (d.action == .group) height * y / @max(1, size.height) else 17;
            return rect(p.x - @round(offset_x * scale), p.y - @round(offset_y * scale), width, height);
        }

        fn setTarget(self: *Self, window: ?Id, drop: ?Model.Drop) void {
            const state = &self.drag.?;
            const previous = state.drop;
            // Do not restart the fade while sliding between tab gaps.
            if (drop == null or previous == null or window != state.target_window or
                previous.?.target != drop.?.target or previous.?.side != drop.?.side)
                state.preview_since = null;
            state.target_window = window;
            state.drop = drop;
        }

        /// Returns false when the host should use its floating placement.
        /// A no-op over a tab strip still consumes the drop to avoid detaching
        /// a page when its tab is dragged just a few pixels.
        pub fn tryDock(self: *Self, m: *const Model, p: Point, window: ?Id, share: f32) bool {
            if (!self.dragging()) return false;
            const state = &self.drag.?;
            const item = self.dragItem(m) orelse return false;
            const src = m.find(item) orelse return false;
            state.marker = null;
            state.marker_row = null;
            const from_floating = m.nodes[src].floating != null;
            const ignore = if (from_floating and (state.action == .group or m.visibleCount(src) == 1)) src else null;
            const id = window orelse panelAt(m, p, ignore) orelse return false;
            const regions = m.regions(id, self.heights[id]);
            const on_header = regions.strip.contains(p);
            var dest: Model.Drop = .{ .target = id, .side = .center, .share = share };
            if (on_header) {
                const strip = regions.strip;
                const vertical = m.nodes[id].kind.tabs.position != .top;
                const rows = m.nodes[id].kind.tabs.rows;
                if (!vertical and rows > 1) {
                    const row_height = strip.height / f(rows);
                    const row = @min(rows - 1, ui.index((p.y - strip.y) / row_height));
                    state.marker_row = rect(strip.x, strip.y + f(row) * row_height, strip.width, row_height);
                }
                var end: f32 = if (vertical) strip.y else strip.x;
                var closest: f32 = std.math.inf(f32);
                var following: ?Item = null;
                for (self.slots) |slot| {
                    const s = slot orelse continue;
                    if (s.id != id) continue;
                    if (state.marker_row) |row| {
                        if (ui.cy(s.rect) < row.y) continue;
                        if (ui.cy(s.rect) >= ui.bottom(row)) {
                            if (following == null) following = s.item;
                            continue;
                        }
                    }
                    const start = if (vertical) s.rect.y else s.rect.x;
                    const before = if (vertical) p.y < ui.cy(s.rect) else p.x < ui.cx(s.rect);
                    if (before and start < closest) {
                        closest = start;
                        dest.before = s.item;
                        state.marker = closest;
                    }
                    end = @max(end, if (vertical) ui.bottom(s.rect) else ui.right(s.rect));
                }
                if (state.marker == null) {
                    state.marker = end;
                    dest.before = following;
                }
            } else {
                if (m.nodes[id].floating != null or m.compact or m.zoom != null) return false;
                dest.side = zone(regions.body, p);
                if (dest.side == .center) return false;
                if (outerEdge(m.bounds, m.nodes[id].bounds, regions.body, p, dest.side)) {
                    dest.target = m.root;
                    dest.global = true;
                    dest.share = @min(0.35, share);
                }
            }
            // Preview the exact post-pruning layout, including minimum sizes.
            var preview = m.*;
            if (applyDrop(&preview, state.action, dest)) {
                preview.arrange(m.bounds, m.metrics, item);
                dest.preview = preview.nodes[preview.find(item).?].bounds;
                if (!dest.preview.empty()) {
                    self.setTarget(window, dest);
                    return true;
                }
            }
            self.setTarget(window, null);
            return on_header;
        }
        fn panelAt(m: *const Model, p: Point, ignore: ?Id) ?Id {
            if (m.at(p, ignore)) |id| return id;
            if (!m.bounds.contains(p)) return null;
            // Split the divider gap between its neighbors. Crossing it should
            // never flash an independent window for a few pixels.
            for (&m.nodes, 0..) |*n, i| {
                if (n.kind != .tabs or n.floating != null or n.bounds.empty()) continue;
                if (n.bounds.inset(-m.metrics.gap * 0.5).contains(p)) return @intCast(i);
            }
            return null;
        }

        fn outerEdge(work: Rect, panel: Rect, body: Rect, p: Point, side: Model.Side) bool {
            // Start just beyond the tab strip even when it is vertical or
            // occupies several rows. Reserve half the edge for a local split.
            const x = @min(32, body.width * 0.15);
            const y = @min(32, body.height * 0.15);
            return switch (side) {
                .left => panel.x <= work.x and p.x < body.x + x,
                .right => ui.right(panel) >= ui.right(work) and p.x >= ui.right(body) - x,
                .top => panel.y <= work.y and p.y < body.y + y,
                .bottom => ui.bottom(panel) >= ui.bottom(work) and p.y >= ui.bottom(body) - y,
                else => false,
            };
        }

        fn zone(b: Rect, p: Point) Model.Side {
            // Measure from the content edge, so a wide side strip or a stack
            // of tab rows never consumes the split target. Keep a free center.
            const x = @min(b.width * 0.30, 260);
            const y = @min(b.height * 0.30, 200);
            const u = @min(p.x - b.x, ui.right(b) - p.x);
            const v = @min(p.y - b.y, ui.bottom(b) - p.y);
            if (u < x and u * y < v * x) return if (p.x < ui.cx(b)) .left else .right;
            if (v < y) return if (p.y < ui.cy(b)) .top else .bottom;
            return .center;
        }

        pub fn paintPreview(self: *Self, c: anytype, m: *const Model, window: ?Id) !void {
            const state = if (self.drag) |*s| s else return;
            if (!state.moving or !self.isDockDrag() or state.target_window != window) return;
            const dest = state.drop orelse return;
            if (dest.side == .floating and m.native_windows) return;
            if (state.preview_since == null) state.preview_since = c.time;
            const opacity = if (c.controls.reduce_motion) 1 else 0.5 + 0.5 * ui.ease((c.time - state.preview_since.?) / 0.105);
            // Keep neighboring labels readable while targeting a tab gap.
            // A reorder leaves the pane in place, so only mark the insertion.
            if (state.marker) |at| {
                const regions = m.regions(dest.target, self.heights[dest.target]);
                if (state.action != .tab or m.find(state.action.tab) != dest.target) {
                    try paintGlass(c.clipped(regions.body), dest.preview, opacity);
                }
                const row = state.marker_row orelse regions.strip;
                const bar = if (m.nodes[dest.target].kind.tabs.position == .top)
                    rect(at - 1, row.y + 2, 2.5, row.height - 4)
                else
                    rect(row.x + 3, at - 1, row.width - 6, 2.5);
                try c.fill(bar, c.colors().ink, 1);
            } else try paintGlass(c, dest.preview, opacity);
        }

        fn paintGlass(c: anytype, box: Rect, opacity: f32) !void {
            const tint = c.tone(0x595b5e, 0xd0d5df);
            try c.frostedBackdrop(box.inset(2), .{
                .tint = alpha(tint, 0.24),
                .radius = 8,
                .softness = 0.88,
                .opacity = opacity * 0.93,
            });
        }
        pub fn paintDividers(_: *Self, c: anytype, m: *const Model) !void {
            for (&m.nodes, 0..) |*n, i| {
                if (n.kind != .split or n.grip.empty()) continue;
                const axis = n.kind.split.axis;
                const area = c.clipped(n.bounds);
                const heat = try area.divider(n.grip, axis, .{ .dock = .{ .divider = @intCast(i) } }, "");
                if (heat > 0) {
                    const mark = if (axis == .horizontal)
                        ui.mid(n.grip, @min(3, n.grip.width), n.grip.height)
                    else
                        ui.mid(n.grip, n.grip.width, @min(3, n.grip.height));
                    try area.fill(mark, alpha(c.colors().focus, heat * 0.78), 1.5);
                }
            }
        }

        const tab_font = 13.2;
        const title_left = 32;
        const title_right = 27;
        const compact_left = 25;
        const compact_right = 23;
        const margin = 2;
        const Tab = struct {
            label: Label = undefined,
            text_width: f32 = 0,
            preferred: f32 = 0,
            width: f32 = 0,
            row: usize = 0,

            fn extraToFit(tab: Tab) f32 {
                if (tab.width >= tab.preferred) return 0;
                const saved: f32 = title_left - compact_left + @as(f32, if (tab.label.closeable) title_right - compact_right else 0);
                return @max(0, tab.preferred - saved - tab.width);
            }
        };

        fn rowWidth(tab: Tab, room: f32, stretch: f32) f32 {
            // One very long filename must not evict all its neighbours.
            const natural = @min(tab.preferred, @max(186, room * 0.6));
            return @min(room, tab.width + @max(0, natural - tab.width) * stretch);
        }

        fn packRows(tabs: []Tab, room: f32, stretch: f32) usize {
            var row: usize = 0;
            var x: f32 = 0;
            for (tabs) |*tab| {
                if (tab.width == 0) continue;
                const w = rowWidth(tab.*, room, stretch);
                if (x > 0 and x + w > room) {
                    x = 0;
                    row += 1;
                }
                tab.row = row;
                x += w;
            }
            return row + 1;
        }

        /// Fit titles first, then shorten them just enough to make the row
        /// budget. When even minimum widths overflow, page by complete rows
        /// so selecting another tab never moves individual neighbours around.
        fn fitRows(t: *Model.Tabs, tabs: []Tab, chosen: usize, room: f32, limit: usize) usize {
            var stretch: f32 = 1;
            if (packRows(tabs, room, 1) > limit) {
                stretch = 0;
                if (packRows(tabs, room, 0) <= limit) {
                    var high: f32 = 1;
                    for (0..7) |_| {
                        const mid = (stretch + high) * 0.5;
                        if (packRows(tabs, room, mid) <= limit) stretch = mid else high = mid;
                    }
                }
            }
            const rows = packRows(tabs, room, stretch);
            t.rows = @min(rows, limit);
            const current = tabs[chosen].row;
            const anchor = tabs[@min(t.first, tabs.len - 1)].row;
            const first = std.math.clamp(anchor, current + 1 -| t.rows, @min(current, rows - t.rows));
            t.first = tabs.len;
            var last: usize = 0;
            for (tabs, 0..) |*tab, i| {
                if (tab.width == 0 or tab.row < first or tab.row >= first + t.rows) continue;
                t.first = @min(t.first, i);
                last = i + 1;
                tab.width = rowWidth(tab.*, room, stretch);
                tab.row -= first;
            }
            // Spend unused room on the active title, without moving a tab
            // to another row as the selection changes.
            var spare = room;
            for (tabs[t.first..last]) |tab| if (tab.row == tabs[chosen].row) {
                spare -= tab.width;
            };
            tabs[chosen].width += @min(@max(0, spare), tabs[chosen].preferred - tabs[chosen].width);
            return last;
        }

        /// Keep the current tab in view. First reserve the minimum hit areas,
        /// then expand the current document and share the rest among its peers.
        fn fitTabs(t: *Model.Tabs, tabs: []Tab, chosen: usize, room: f32) usize {
            var full: f32 = 0;
            var minimum: f32 = 0;
            var fixed = true;
            for (tabs) |tab| {
                if (tab.width > 0 and tab.label.width == null) fixed = false;
                full += tab.preferred;
                minimum += tab.width;
            }
            // Fixed panel strips retain their existing compact layout.
            const fit = @min(1, room / @max(1, full));
            if (fixed and fit > 0.81) {
                for (tabs) |*tab| tab.width *= fit;
                t.first = 0;
                return tabs.len;
            }
            t.first = if (minimum <= room) 0 else @min(t.first, chosen);
            var used: f32 = 0;
            for (tabs[t.first .. chosen + 1]) |tab| used += tab.width;
            while (used > room and t.first < chosen) : (t.first += 1) used -= tabs[t.first].width;
            if (used > room) {
                tabs[chosen].width = room;
                return chosen + 1;
            }
            var last = chosen + 1;
            while (last < tabs.len and used + tabs[last].width <= room) : (last += 1) used += tabs[last].width;
            while (t.first > 0 and used + tabs[t.first - 1].width <= room) {
                t.first -= 1;
                used += tabs[t.first].width;
            }

            // Keep short names intact when they only need a few more pixels.
            // Reserve enough for the active title first. If that title must
            // still be shortened, let its neighbours share one tab's surplus.
            const active = &tabs[chosen];
            const spare = room - used;
            const needed = active.extraToFit();
            var budget = if (needed <= spare) spare - needed else spare * 0.5;
            for (tabs[t.first..last]) |*tab| {
                if (tab == active) continue;
                const gap = tab.extraToFit();
                if (gap > budget) continue;
                tab.width += gap;
                budget -= gap;
                used += gap;
            }
            const extra = @min(room - used, active.preferred - active.width);
            active.width += extra;
            used += extra;
            var wanted: f32 = 0;
            for (tabs[t.first..last]) |tab| wanted += tab.preferred - tab.width;
            if (wanted > 0 and used < room) {
                const fraction = @min(1, (room - used) / wanted);
                for (tabs[t.first..last]) |*tab| tab.width += (tab.preferred - tab.width) * fraction;
            }
            return last;
        }

        /// Call once per visible group, then paint the group's body. The
        /// supplied provider implements describe(tab) -> Label.
        pub fn paintGroup(self: *Self, c: anytype, m: *Model, id: Id, provider: anytype, style: Style) !void {
            const n = &m.nodes[id];
            const b = n.bounds;
            if (n.kind != .tabs or b.empty()) return;
            const cc = c.clipped(b);
            const t = n.tabs();
            const h = style.height;
            self.heights[id] = h;
            const vertical = t.position != .top;
            const floating = n.floating != null;
            const local_float = floating and !m.native_windows;
            const native = floating and m.native_windows;
            if (local_float) try c.popup(b);
            _ = try cc.hit(b, .{ .dock = .inactive }, "");
            const tabs_material = if (style.tabs_material == .chrome) c.style(.chrome).material else style.tabs_material;
            const mica = tabs_material == .mica_alt or tabs_material == .mica;
            const edge_color = if (floating) c.tone(0x39393c, 0xadb8c7) else if (mica) c.tone(0x303139, 0xc3cbd8) else c.tone(0x242426, 0xc2ccda);
            const chosen = t.find(t.current) orelse return;
            const font = c.font(.ui, tab_font);
            const tabs = try c.scratch.alloc(Tab, t.len);
            var count: usize = 0;
            var minimum: f32 = 0;
            var compact_width: f32 = 0;
            var close_group = style.close_group;
            for (t.slice(), tabs) |it, *tab| {
                tab.* = .{};
                if (!m.visible(it)) continue;
                const info = provider.describe(it);
                const padding = title_left + @as(f32, if (info.closeable) title_right else 6);
                const text_width = font.width(info.title);
                const preferred = info.width orelse @max(94, @ceil(text_width) + padding + margin);
                tab.* = .{
                    .label = info,
                    .text_width = text_width,
                    .preferred = if (vertical) h else preferred,
                    .width = if (vertical) h else info.width orelse @min(112, preferred),
                };
                minimum += tab.width;
                compact_width += tab.width + tab.extraToFit();
                close_group = close_group and info.closeable;
                count += 1;
            }
            // Compute the actual strip before painting either surface. The
            // model uses the same height for content, pointer input and drag.
            t.rows = 1;
            // A small dedicated grip remains usable when tabs fill the lane.
            // In a native window keep a separate patch for OS move / snap.
            const grip_size: f32 = if (id != m.root and (if (vertical) b.height > 105 else b.width > 140)) 18 else 0;
            var end = ui.right(b) - 5;
            if (close_group) end -= 24;
            if (style.menu) end -= 25;
            const move_gap: f32 = if (native and b.width > 200) 24 else 0;
            const available = end - b.x - 8 - grip_size - move_gap;
            const fits_with_zoom = minimum <= available - 24 or minimum > available;
            const clips_title = compact_width > available - 24 and compact_width <= available;
            const top_zoom = style.zoom and b.width > 236 and fits_with_zoom and !clips_title;
            const top_room = @max(0, available - @as(f32, if (top_zoom) 24 else 0));
            const max_rows = @min(@as(usize, style.max_rows), @max(1, ui.index((b.height - 82) / @max(1, h))));
            const wrapped = if (!vertical and max_rows > 1 and top_room >= 60 and compact_width > top_room)
                fitRows(t, tabs, chosen, top_room, max_rows)
            else
                null;
            const regions = m.regions(id, h);
            const body = regions.body;
            const head = regions.strip;
            const r = @max(0, style.radius - 1);
            try cc.fill(b, edge_color, style.radius);
            // Extend each material past their common edge so only the outer
            // corners are rounded. Paint and hit-test the same clipped regions.
            var strip_bg = head;
            var body_bg = body;
            switch (t.position) {
                .top => {
                    strip_bg.height += r;
                    body_bg.y -= r;
                    body_bg.height += r;
                },
                .left, .right => {
                    strip_bg.width += r;
                    body_bg.width += r;
                    if (t.position == .left) body_bg.x -= r else strip_bg.x -= r;
                },
            }
            try cc.clipped(head).paintRectangle(strip_bg, .{
                .color = style.tabs,
                .radius = r,
                .material = style.tabs_material,
                .intensity = style.tabs_intensity,
                .light_response = style.tabs_light_response,
            });
            try cc.clipped(body).paintRectangle(body_bg, .{
                .color = style.body,
                .radius = r,
                .material = style.body_material,
                .intensity = style.body_intensity,
                .light_response = style.body_light_response,
            });
            const divider = c.tone(0x0d0d0e, 0xcfd7e2);
            const tools = cc.clipped(head);
            if (floating) {
                _ = try tools.hit(head, .{ .dock = .{ .move = id } }, "");
            } else if (id != m.root) {
                _ = try tools.hit(head, .{ .dock = .{ .group = id } }, translate(.drag_the_entire_panel_group));
            }
            if (grip_size > 0) {
                const handle = if (vertical)
                    rect(head.x + 2, head.y + 3, head.width - 4, grip_size)
                else
                    rect(head.x + 3, head.y, grip_size, head.height / f(t.rows));
                const heat = try tools.protectedHit(handle, .{ .dock = .{ .group = id } }, translate(.drag_the_entire_panel_group));
                try tools.icon(handle, .grip, 15, ui.mix(c.colors().muted, c.colors().ink, heat));
            }
            const zoom_icon: ui.Icon = if (m.zoom == id or style.native_maximized) .restore else if (native) .maximize else .focus;
            var lane: Rect = undefined;
            if (vertical) {
                try cc.vline(if (t.position == .left) ui.right(head) - 1 / c.scale else head.x, head.y, head.height, divider);
                const rail = head.width < 58;
                const stack = rail and style.menu and close_group;
                const zoom = style.zoom and head.width >= 84 and head.height >= 72;
                const bar: f32 = if (stack) 58 else if (style.menu or zoom or close_group) 33 else 0;
                const y = ui.bottom(head) - bar;
                if (bar > 0) try tools.hline(head.x + 7, y, head.width - 14, c.colors().line);
                const x = if (rail) ui.cx(head) - 12 else ui.right(head) - 29;
                if (close_group) try tools.flatTool(rect(x, ui.bottom(head) - 29, 24, 24), .{ .dock = .{ .close_group = id } }, .close, c.tr(self.close_group_tip), false);
                if (style.menu) {
                    const left = if (close_group and !stack) x - 25 else x;
                    try tools.flatTool(rect(left, y + 4, 24, 24), .{ .dock = .{ .menu = id } }, .more, c.tr(self.menu_tip), false);
                }
                if (zoom) try tools.flatTool(rect(head.x + 5, y + 4, 24, 24), .{ .dock = .{ .zoom = id } }, zoom_icon, c.tr(self.zoom_tip), false);
                const gap: f32 = if (native and y - head.y > 100) 22 else 0;
                lane = rect(head.x + 3, head.y + 3 + grip_size, head.width - 6, @max(0, head.height - bar - 6 - grip_size - gap));
            } else {
                if (!mica) try cc.hline(head.x + 2, head.y, head.width - 4, alpha(c.colors().ink, 0.009));
                try cc.hline(head.x, ui.bottom(head) - 1 / c.scale, head.width, divider);
                end = ui.right(b) - 5;
                const y = head.y + head.height / f(t.rows) * 0.5 - 12;
                if (close_group) {
                    end -= 24;
                    try tools.flatTool(rect(end, y, 24, 24), .{ .dock = .{ .close_group = id } }, .close, c.tr(self.close_group_tip), false);
                }
                if (style.menu) {
                    end -= 25;
                    try tools.flatTool(rect(end, y, 24, 24), .{ .dock = .{ .menu = id } }, .more, c.tr(self.menu_tip), false);
                }
                // Double-click and the menu still offer zoom. Give its space
                // to the tabs when that keeps the whole group on screen.
                if (top_zoom) {
                    end -= 24;
                    try tools.flatTool(rect(end, y, 24, 24), .{ .dock = .{ .zoom = id } }, zoom_icon, c.tr(self.zoom_tip), false);
                }
                lane = rect(head.x + 3 + grip_size, head.y, top_room, head.height);
                for (1..t.rows) |row| try cc.hline(head.x + 4, head.y + f(row) * head.height / f(t.rows) - 0.5, head.width - 8, alpha(c.colors().line, 0.42));
            }
            const room = if (vertical) lane.height else lane.width;
            for (&self.slots) |*slot| if (slot.* != null and slot.*.?.id == id) {
                slot.* = null;
            };
            if (room < 1) return;
            const last = wrapped orelse fitTabs(t, tabs, chosen, room);
            const row_h = lane.height / f(t.rows);
            var active_row: usize = 0;
            const strip = cc.clipped(lane);
            var highlight = strip.listHighlight(@src(), .{ .id = id, .radius = 4.6 });
            var next = if (vertical) lane.y else lane.x;
            if (self.current[id] != t.current) {
                self.previous[id] = self.current[id];
                self.current[id] = t.current;
                self.changed_at[id] = c.time;
            }
            const progress = if (c.controls.reduce_motion or self.previous[id] == null) 1 else ui.ease((c.time - self.changed_at[id]) / 0.145);
            var painted: usize = 0;
            for (t.slice()[t.first..last], tabs[t.first..last]) |it, layout| {
                if (layout.width == 0) continue;
                const info = layout.label;
                if (layout.row != active_row) {
                    active_row = layout.row;
                    next = lane.x;
                }
                const tab = if (vertical) rect(lane.x, next, lane.width, layout.width) else rect(next, lane.y + f(layout.row) * row_h, layout.width, row_h);
                next += layout.width;
                const w = tab.width;
                painted += 1;
                for (&self.slots) |*slot| {
                    if (slot.* == null) {
                        slot.* = .{ .id = id, .item = it, .rect = tab };
                        break;
                    }
                }
                const active = t.current == it;
                const shortened = layout.text_width + compact_left + compact_right + margin > w;
                const tip = if ((vertical and info.tip.len == 0) or (shortened and (info.width != null or info.short_title != null))) info.title else info.tip;
                const heat = try strip.hit(tab, .{ .dock = .{ .tab = it } }, tip);
                const focus = if (active) progress else if (self.previous[id] == it) 1 - progress else 0;
                const panel = rect(tab.x + 1.0, ui.cy(tab) - @min(14.7, tab.height * 0.41), tab.width - 2, @min(29.4, tab.height * 0.82));
                if (tab.contains(highlight.pointer)) highlight.follow(panel);
                const light = focus * (if (m.selected == id) @as(f32, 1) else 0.83);
                if (light > 0) {
                    const emphasis = light;
                    if (mica) {
                        try strip.fill(rect(panel.x, panel.y + 1.3, panel.width, panel.height), alpha(rgb(0x040509), (if (c.list.theme == .light) @as(f32, 0.15) else 0.42) * emphasis), 6);
                    }
                    // The tab itself is solid so the Mica tint under the strip
                    // never changes the meaning of selection or icon colors.
                    const neutral = c.tone(0x1b1b1b, 0xf9f9f9);
                    var face = strip.style(.panel);
                    face.background = ui.mix(neutral, c.colors().selected, emphasis);
                    face.intensity *= 0.75;
                    face.light_response = 0.18 * style.tabs_light_response;
                    try strip.paintStyle(panel, face, 3.5);
                }
                const tint = if (active) info.tint else ui.mix(c.colors().muted, info.tint, 0.86 + 0.14 * heat);
                if (vertical and w < 64) {
                    try strip.icon(tab, if (info.pinned) .pin else info.icon, 16, tint);
                    if (info.dirty) try strip.fill(rect(ui.right(tab) - 8, tab.y + 5, 5, 5), c.colors().gold, 2.5);
                    continue;
                }
                const closeable = info.closeable and w > 82;
                // Compress whitespace before removing any text. The close
                // button and dirty marker share the same reserved hit area.
                const compact = layout.text_width + title_left + @as(f32, if (closeable) title_right else 6) + margin > w;
                const leading: f32 = if (compact) compact_left else title_left;
                const trailing: f32 = if (!closeable) 6 else if (compact) compact_right else title_right;
                try strip.icon(rect(tab.x + (if (compact) @as(f32, 4) else 8), tab.y, 19, tab.height), if (info.pinned and !closeable) .pin else info.icon, 15.5, tint);
                const title = rect(tab.x + leading, tab.y, tab.width - leading - trailing, tab.height);
                const text = if (active) c.colors().ink else ui.mix(c.tone(0xa8a8ad, 0x4e5b6e), c.colors().ink, heat);
                if (title.width > margin) {
                    const label = if (layout.text_width <= title.width - margin)
                        info.title
                    else
                        try font.fit(c.scratch, info.short_title orelse info.title, title.width - margin);
                    try strip.label(title, label, tab_font, text);
                }
                if (closeable) {
                    const close = rect(ui.right(tab) - 22, ui.cy(tab) - 9, 18, 18);
                    const interaction = try strip.state(close, .{ .dock = .{ .close = it } }, c.tr(self.close_tip));
                    const hover = interaction.heat orelse 0;
                    const top = try ui.Keycap.surface(strip, close, .{ .appearance = .flat, .quiet = true, .radius = 4, .color = alpha(c.colors().ink, 0.14) }, interaction);
                    if (info.pinned and hover < 0.16) {
                        try strip.icon(top, .pin, 12, c.colors().ink);
                        if (info.dirty) try strip.fill(rect(ui.right(close) - 4, close.y, 5, 5), c.colors().gold, 2.5);
                    } else if (info.dirty and hover < 0.16) try strip.fill(ui.mid(close, 6, 6), c.colors().gold, 3) else if (active or heat > 0.15 or hover > 0) try strip.icon(top, .close, 10.6, ui.mix(c.colors().muted, c.colors().ink, hover));
                }
            }
            try highlight.paint();
            if (painted < count and style.menu) {
                for (0..6) |i| {
                    const offset = 9 - f(i) * 1.5;
                    const fade = if (vertical) rect(lane.x, ui.bottom(lane) - offset, lane.width, 1.5) else rect(ui.right(lane) - offset, ui.bottom(lane) - row_h, 1.5, row_h - 1);
                    try strip.fill(fade, alpha(style.tabs, f(i) / 6), 0);
                }
            }
            if (local_float) {
                const corner = rect(ui.right(b) - 18, ui.bottom(b) - 18, 18, 18);
                _ = try cc.hit(corner, .{ .dock = .{ .resize = id } }, "");
                try cc.icon(corner, .chevrons, 12, c.colors().muted);
            }
        }
    };
}

fn expectGroupClose(ctl: anytype, id: u8) !void {
    const t = std.testing;
    for (ctl.hits.items) |hit| {
        const a = hit.action.dock;
        if (a != .close_group) continue;
        try t.expectEqual(id, a.close_group);
        try t.expect(a.focusable());
        try t.expect(hit.bounds.width >= 23 and hit.bounds.height >= 23);
        const center = Point{ .x = ui.cx(hit.bounds), .y = ui.cy(hit.bounds) };
        try t.expectEqual(id, ctl.hit(center).?.action.dock.close_group);
        for (ctl.hits.items) |other| switch (other.action.dock) {
            .menu, .zoom, .tab, .close => try t.expect(other.bounds.intersect(hit.bounds).empty()),
            else => {},
        };
        return;
    }
    return error.MissingCloseGroupButton;
}

test "document titles use available room without crossing the close and dirty targets" {
    const t = std.testing;
    const Draw = @import("../draw_list.zig");
    const M = @import("dock.zig").Tree(enum { long, one, two }, 3);
    const Host = View(M);
    const Kit = ui.Toolkit(union(enum) { dock: Host.Action });
    const names = struct {
        const path = "项目/WindowManagement_跨窗口拖动与布局配置_ReleaseCoordinator.zig";
        pub fn describe(_: @This(), it: M.Item) Host.Label {
            const title = switch (it) {
                .long => path,
                .one => "untitled-1.zig",
                .two => "untitled-2.zig",
            };
            return .{ .title = title, .tip = title, .icon = .file, .width = null, .dirty = it == .one };
        }
    };
    var m: M = .{};
    m.root = m.group(&.{ .long, .one, .two });
    var view: Host = .{};
    var controls: Kit.Controls = .{ .allocator = t.allocator };
    defer controls.deinit();
    var list: Draw.List = .{ .allocator = t.allocator };
    defer list.deinit();
    for ([_]f32{ 1200, 705, 485, 398, 300, 195, 1200 }) |width| {
        for ([_]M.Item{ .two, .long, .one }) |active| {
            var scratch = std.heap.ArenaAllocator.init(t.allocator);
            defer scratch.deinit();
            list.clear();
            controls.begin(0);
            const b = rect(0, 0, width, 460);
            _ = m.select(active);
            m.arrange(b, .{}, active);
            const c = Kit.Canvas{ .list = &list, .controls = &controls, .scratch = scratch.allocator(), .clip = b, .time = 0, .scale = 1.5 };
            try view.paintGroup(c, &m, m.root, names{}, .{});
            try expectGroupClose(&controls, m.root);
            var seen_active = false;
            var shown: usize = 0;
            var last: f32 = 0;
            var close_left: f32 = width;
            var dirty = false;
            for (controls.hits.items) |hit| switch (hit.action.dock) {
                .tab => |it| {
                    if (it == active) seen_active = true;
                    try t.expect(hit.bounds.x >= last - 0.01);
                    try t.expectEqualStrings((names{}).describe(it).title, hit.tip);
                    shown += 1;
                    last = ui.right(hit.bounds);
                },
                .zoom, .menu, .close_group => close_left = @min(close_left, hit.bounds.x),
                else => {},
            };
            try t.expect(seen_active and last <= close_left);
            // At 398 dp, zoom yields to the third minimum-width tab.
            if (width >= 398) try t.expectEqual(3, shown);
            var captions: usize = 0;
            for (list.commands.items) |cmd| {
                if (cmd.paint == .rectangle and std.meta.eql(cmd.paint.rectangle.color, c.colors().gold)) dirty = true;
                if (cmd.paint != .text) continue;
                captions += 1;
                const text = cmd.paint.text;
                try t.expect(std.mem.endsWith(u8, text.value, ".zig"));
                try t.expect(c.font(text.face, text.size).width(text.value) <= cmd.bounds.width);
                const tab = controls.hit(.{ .x = cmd.bounds.x, .y = ui.cy(cmd.bounds) }).?;
                try t.expect(tab.action.dock == .tab);
                const close = controls.hit(.{ .x = ui.right(tab.bounds) - 12, .y = ui.cy(tab.bounds) }).?;
                try t.expect(close.action.dock == .close and close.action.dock.close == tab.action.dock.tab);
                try t.expect(ui.right(cmd.bounds) < close.bounds.x);
                if (width == 1200 or (width == 705 and tab.action.dock.tab != .long)) try t.expectEqualStrings(tab.tip, text.value);
                if (tab.action.dock.tab == .one) try t.expect(std.mem.endsWith(u8, text.value, "1.zig"));
                if (tab.action.dock.tab == .two) try t.expect(std.mem.endsWith(u8, text.value, "2.zig"));
            }
            try t.expectEqual(shown, captions);
            if (width >= 398) try t.expect(dirty);
        }
    }
}

test "side strips use the group's own axis for active tabs, close hits and reordering" {
    const t = std.testing;
    const Draw = @import("../draw_list.zig");
    const M = @import("dock.zig").Tree(enum { a, hidden, b, c }, 4);
    const Host = View(M);
    const Kit = ui.Toolkit(union(enum) { dock: Host.Action });
    const names = struct {
        pub fn describe(_: @This(), it: M.Item) Host.Label {
            return .{ .title = @tagName(it), .icon = .file, .width = null, .closeable = it != .hidden };
        }
    };
    for ([_]M.TabPosition{ .left, .right }) |position| {
        var m: M = .{};
        m.root = m.group(&.{ .a, .hidden, .b, .c });
        m.hide(.hidden);
        m.setTabPosition(m.root, position);
        _ = m.select(.c);
        var view: Host = .{};
        var ctl: Kit.Controls = .{ .allocator = t.allocator };
        defer ctl.deinit();
        var list: Draw.List = .{ .allocator = t.allocator };
        defer list.deinit();
        for ([_]Rect{ rect(13, 26, 194, 95), rect(13, 26, 805, 412) }) |b| {
            var scratch = std.heap.ArenaAllocator.init(t.allocator);
            defer scratch.deinit();
            list.clear();
            ctl.begin(0);
            m.arrange(b, .{}, .c);
            const regions = m.regions(m.root, 35);
            try t.expectEqual(regions.body, m.body(.c, 35));
            try t.expectEqual(if (position == .left) ui.right(regions.strip) else ui.right(regions.body), if (position == .left) regions.body.x else regions.strip.x);
            const c = Kit.Canvas{ .list = &list, .controls = &ctl, .scratch = scratch.allocator(), .clip = b, .time = 0, .scale = 1.5 };
            try view.paintGroup(c, &m, m.root, names{}, .{ .height = 35 });
            try expectGroupClose(&ctl, m.root);
            var tabs: usize = 0;
            var active = false;
            var first: Rect = .{};
            var last = b.y;
            for (ctl.hits.items) |hit| switch (hit.action.dock) {
                .tab => |it| {
                    try t.expect(it != .hidden and hit.bounds.y >= last);
                    try t.expect(hit.bounds.intersect(regions.body).empty());
                    if (tabs == 0) first = hit.bounds;
                    last = ui.bottom(hit.bounds);
                    if (it == .c) active = true;
                    tabs += 1;
                },
                .close, .close_group, .menu, .zoom => try t.expect(hit.bounds.intersect(regions.body).empty()),
                else => {},
            };
            try t.expect(active);
            if (b.width < 256) continue;
            try t.expectEqual(3, tabs);
            const close = ctl.hit(.{ .x = ui.right(first) - 12, .y = ui.cy(first) }).?;
            try t.expectEqual(.a, close.action.dock.close);
            const p = Point{ .x = ui.cx(first), .y = first.y + 4 };
            view.press(&m, .{ .tab = .c }, .{ .x = p.x, .y = last - 15 });
            view.motion(&m, p);
            view.aim(&m, p, null, null, 0.5);
            try t.expectEqual(.a, view.drag.?.drop.?.before.?);
            try t.expectEqual(first.y, view.drag.?.marker.?);
            list.clear();
            try view.paintPreview(c, &m, null);
            try t.expectEqual(1, list.commands.items.len);
            try t.expect(list.commands.items[0].paint == .rectangle);
            try t.expectEqual(.c, view.release(&m).moved);
            try t.expectEqualSlices(M.Item, &.{ .c, .a, .hidden, .b }, m.nodes[m.root].tabs().slice());

            // A hidden, protected tab must only veto closing the group once visible.
            _ = m.select(.hidden);
            list.clear();
            ctl.begin(1);
            try view.paintGroup(c, &m, m.root, names{}, .{ .height = 35 });
            for (ctl.hits.items) |hit| try t.expect(hit.action.dock != .close_group);
            try t.expect(m.move(.c, .{ .target = M.invalid, .side = .floating, .preview = b }));
            try t.expectEqual(position, m.nodes[m.find(.c).?].tabs().position);
        }
    }
}

test "multirow tabs reflow with the window and accept drops on a specific row" {
    const t = std.testing;
    const Draw = @import("../draw_list.zig");
    const M = @import("dock.zig").Tree(enum { a, b, c, d, e, f }, 6);
    const Host = View(M);
    const Kit = ui.Toolkit(union(enum) { dock: Host.Action });
    const names = struct {
        pub fn describe(_: @This(), it: M.Item) Host.Label {
            return .{ .title = @tagName(it), .icon = .file, .width = null };
        }
    };
    var m: M = .{};
    m.root = m.group(&.{ .a, .b, .c, .d, .e, .f });
    _ = m.select(.f);
    var view: Host = .{};
    var ctl: Kit.Controls = .{ .allocator = t.allocator };
    defer ctl.deinit();
    var list: Draw.List = .{ .allocator = t.allocator };
    defer list.deinit();
    for ([_]struct { width: f32, height: f32, rows: usize, visible: usize }{
        .{ .width = 320, .height = 172, .rows = 2, .visible = 4 },
        .{ .width = 890, .height = 350, .rows = 1, .visible = 6 },
        .{ .width = 320, .height = 370, .rows = 3, .visible = 6 },
    }) |case| {
        var scratch = std.heap.ArenaAllocator.init(t.allocator);
        defer scratch.deinit();
        list.clear();
        ctl.begin(0);
        const b = rect(10, 23, case.width, case.height);
        m.arrange(b, .{}, .f);
        const c = Kit.Canvas{ .list = &list, .controls = &ctl, .scratch = scratch.allocator(), .clip = b, .time = 0, .scale = 1.5 };
        try view.paintGroup(c, &m, m.root, names{}, .{ .height = 34, .max_rows = 3 });
        try t.expectEqual(case.rows, m.nodes[m.root].tabs().rows);
        const area = m.regions(m.root, 34);
        try t.expectEqual(b.y + 34 * f(case.rows), area.body.y);
        try t.expectEqual(area.body, m.body(.f, 34));
        var count: usize = 0;
        var active = false;
        for (view.slots) |slot| if (slot) |s| {
            count += 1;
            if (s.item == .f) active = true;
            try t.expect(s.rect.intersect(area.body).empty());
            try t.expectEqual(s.item, ctl.hit(.{ .x = ui.cx(s.rect), .y = ui.cy(s.rect) }).?.action.dock.tab);
            try t.expectEqual(s.item, ctl.hit(.{ .x = ui.right(s.rect) - 12, .y = ui.cy(s.rect) }).?.action.dock.close);
        };
        try t.expect(active);
        try t.expectEqual(case.visible, count);
        try expectGroupClose(&ctl, m.root);
    }
    const start = view.slots[5].?.rect;
    const dst = view.slots[2].?.rect;
    const target_point = Point{ .x = dst.x + 6, .y = ui.cy(dst) };
    view.press(&m, .{ .tab = .f }, .{ .x = ui.cx(start), .y = ui.cy(start) });
    view.motion(&m, target_point);
    view.aim(&m, target_point, null, null, 0.5);
    try t.expect(view.drag.?.drop.?.before == .c);
    try t.expectEqual(dst.y, view.drag.?.marker_row.?.y);
    try t.expect(view.release(&m) == .moved);
    try t.expectEqualSlices(M.Item, &.{ .a, .b, .f, .c, .d, .e }, m.nodes[m.root].tabs().slice());
    m.setTabPosition(m.root, .right);
    try t.expectEqual(1, m.nodes[m.root].tabs().rows);
}

test "docking preview and actual split use identical final rectangles" {
    const M = @import("dock.zig").Tree(enum { one, two, three }, 3);
    var model: M = .{};
    model.root = model.group(&.{ .one, .two, .three });
    const space = rect(10, 86, 1140, 540);
    model.arrange(space, .{}, .one);
    var view: View(M) = .{};
    view.press(&model, .{ .tab = .two }, .{ .x = 145, .y = 95 });
    const at = Point{ .x = 1050, .y = 350 };
    view.motion(&model, at);
    view.aim(&model, at, null, null, 0.5);
    const chosen = view.drag.?.drop.?;
    try std.testing.expectEqual(M.Side.right, chosen.side);
    try std.testing.expect(view.release(&model) == .moved);
    model.arrange(space, .{}, .two);
    try std.testing.expectEqual(chosen.preview, model.nodes[model.find(.two).?].bounds);
}

test "one translucent preview follows the target, with no fade restart in the same zone" {
    const t = std.testing;
    const Draw = @import("../draw_list.zig");
    const M = @import("dock.zig").Tree(enum { one, two, three }, 3);
    const Host = View(M);
    const Kit = ui.Toolkit(union(enum) { dock: Host.Action });
    var m: M = .{ .native_windows = true };
    m.root = m.group(&.{ .one, .two, .three });
    const space = rect(0, 0, 920, 510);
    m.arrange(space, .{}, .one);
    var view: Host = .{};
    var controls: Kit.Controls = .{ .allocator = t.allocator };
    defer controls.deinit();
    var list: Draw.List = .{ .allocator = t.allocator };
    defer list.deinit();
    var c = Kit.Canvas{ .list = &list, .controls = &controls, .clip = space, .time = 2, .scale = 1.5, .scratch = t.allocator };
    const p = Point{ .x = 850, .y = 250 };
    view.press(&m, .{ .tab = .two }, .{ .x = 154, .y = 20 });
    view.motion(&m, p);
    view.aim(&m, p, null, null, 0.5);
    try view.paintPreview(c, &m, 1);
    try t.expectEqual(0, list.commands.items.len);
    try view.paintPreview(c, &m, null);
    try t.expectEqual(1, list.commands.items.len);
    const first = list.commands.items[0];
    try t.expectEqual(view.drag.?.drop.?.preview.inset(2), first.bounds);
    try t.expect(first.paint.backdrop.tint[3] <= 0.25);
    list.clear();
    c.time += 0.2;
    view.aim(&m, .{ .x = p.x + 3, .y = p.y }, null, null, 0.5);
    try view.paintPreview(c, &m, null);
    const steady = list.commands.items[0];
    try t.expectEqual(first.bounds, steady.bounds);
    try t.expect(steady.paint.backdrop.opacity > first.paint.backdrop.opacity);
    list.clear();
    controls.reduce_motion = true;
    view.aim(&m, .{ .x = 40, .y = p.y }, null, null, 0.5);
    try view.paintPreview(c, &m, null);
    try t.expect(list.commands.items[0].bounds.x < steady.bounds.x);
    try t.expectEqual(steady.paint.backdrop.opacity, list.commands.items[0].paint.backdrop.opacity);
    list.clear();
    view.aim(&m, p, null, rect(460, 231, 480, 360), 0.5);
    try view.paintPreview(c, &m, null);
    try t.expectEqual(.floating, view.drag.?.drop.?.side);
    try t.expectEqual(0, list.commands.items.len);
    view.cancel();
    try view.paintPreview(c, &m, null);
    try t.expectEqual(0, list.commands.items.len);
    try t.expectEqual(.center, Host.zone(rect(0, 0, 450, 110), .{ .x = 240, .y = 55 }));
}

test "group previews, cancellation and release use the same pruned layout" {
    const t = std.testing;
    const M = @import("dock.zig").Tree(enum { one, two, three, four }, 4);
    var m: M = .{ .native_windows = true };
    const left = m.group(&.{ .one, .two });
    const right = m.group(&.{ .three, .four });
    m.root = m.branch(left, right, .horizontal, 0.5);
    const space = rect(0, 0, 1300, 640);
    _ = m.select(.two);
    m.arrange(space, .{}, .two);
    const at = Point{ .x = 1200, .y = 620 };
    var view: View(M) = .{};
    for ([_]bool{ true, false }) |cancel| {
        view.press(&m, .{ .group = left }, .{ .x = 15, .y = 16 });
        view.motion(&m, at);
        view.aim(&m, at, null, null, 0.4);
        try t.expect(view.isDockDrag() and !view.isTabDrag());
        try t.expectEqual(M.Item.two, view.dragItem(&m).?);
        const dest = view.drag.?.drop.?;
        try t.expectEqual(M.Side.bottom, dest.side);
        try t.expectEqual(left, m.nodes[m.root].kind.split.a);
        if (cancel) {
            view.cancel();
            try t.expect(view.release(&m) == .cancel);
            try t.expectEqual(left, m.nodes[m.root].kind.split.a);
        } else {
            try t.expectEqual(M.Item.two, view.release(&m).moved);
            m.arrange(space, .{}, .two);
            try t.expectEqual(dest.preview, m.nodes[left].bounds);
            try t.expectEqual(left, m.find(.one).?);
            try t.expectEqual(left, m.find(.two).?);
        }
    }
}

test "content edges split, strips merge, and the middle floats without a modifier" {
    const t = std.testing;
    const M = @import("dock.zig").Tree(enum { a, b, c }, 3);
    for ([_]M.TabPosition{ .top, .left, .right }) |position| {
        var m: M = .{ .native_windows = true };
        const from = m.group(&.{ .a, .b });
        const to = m.group(&.{.c});
        m.root = m.branch(from, to, .horizontal, 0.35);
        m.setTabPosition(to, position);
        if (position == .top) m.nodes[to].tabs().rows = 2;
        m.arrange(rect(5, 42, 2080, 960), .{}, .b);
        const r = m.regions(to, 34);
        const b = r.body;
        const center = Point{ .x = ui.cx(b), .y = ui.cy(b) };
        var view: View(M) = .{};
        view.press(&m, .{ .tab = .b }, .{ .x = 145, .y = 61 });
        view.motion(&m, center);
        for ([_]struct { x: f32, y: f32, side: M.Side, global: bool = false }{
            .{ .x = b.x + 190, .y = center.y, .side = .left },
            .{ .x = ui.right(b) - 190, .y = center.y, .side = .right },
            .{ .x = center.x, .y = b.y + 164, .side = .top },
            .{ .x = center.x, .y = ui.bottom(b) - 164, .side = .bottom },
            .{ .x = center.x, .y = b.y + 24, .side = .top, .global = true },
            .{ .x = ui.right(b) - 24, .y = center.y, .side = .right, .global = true },
            .{ .x = center.x, .y = ui.bottom(b) - 24, .side = .bottom, .global = true },
        }) |target| {
            view.aim(&m, .{ .x = target.x, .y = target.y }, null, null, 0.5);
            const drop = view.drag.?.drop.?;
            try t.expectEqual(target.side, drop.side);
            try t.expectEqual(target.global, drop.global);
            try t.expectEqual(if (target.global) m.root else to, drop.target);
        }
        view.aim(&m, .{ .x = ui.cx(r.strip), .y = ui.cy(r.strip) }, null, null, 0.5);
        try t.expectEqual(.center, view.drag.?.drop.?.side);
        try t.expect(view.drag.?.marker != null);
        view.aim(&m, center, null, null, 0.5);
        const preview = view.drag.?.drop.?;
        try t.expectEqual(.floating, preview.side);
        try t.expect(view.drag.?.marker == null and view.drag.?.marker_row == null);
        try t.expectEqual(0, m.n_floating);
        try t.expectEqual(.b, view.release(&m).moved);
        try t.expectEqual(preview.preview, m.nodes[m.find(.b).?].floating.?);
    }
}

test "a divider has no floating gap and a tab can float over its own panel" {
    const t = std.testing;
    const M = @import("dock.zig").Tree(enum { a, b, c }, 3);
    var m: M = .{};
    const from = m.group(&.{ .a, .b });
    const to = m.group(&.{.c});
    m.root = m.branch(from, to, .horizontal, 0.5);
    m.arrange(rect(0, 0, 1240, 620), .{ .gap = 5 }, .a);
    const bar = m.nodes[m.root].grip;
    const b = m.regions(from, 34).body;
    const center = Point{ .x = ui.cx(b), .y = ui.cy(b) };
    var view: View(M) = .{};
    view.press(&m, .{ .tab = .a }, .{ .x = 70, .y = 12 });
    view.motion(&m, center);
    var x = bar.x - 1;
    while (x < ui.right(bar) + 1) : (x += 0.5) {
        view.aim(&m, .{ .x = x, .y = ui.cy(bar) }, null, null, 0.5);
        const side = view.drag.?.drop.?.side;
        try t.expect(side == .left or side == .right);
    }
    view.aim(&m, center, null, null, 0.5);
    const drop = view.drag.?.drop.?;
    try t.expectEqual(.floating, drop.side);
    try t.expectEqual(drop.preview, drop.preview.intersect(m.bounds));
    view.cancel();
    try t.expectEqual(0, m.n_floating);
    try t.expectEqual(from, m.find(.a).?);
}

test "pressing the outer part of a divider preserves the mouse offset on both axes" {
    const t = std.testing;
    const M = @import("dock.zig").Tree(enum { a, b }, 2);
    const b = rect(14, 10, 1075, 705);
    for ([_]@import("../layout.zig").Axis{ .horizontal, .vertical }) |axis| {
        var m: M = .{};
        m.root = m.branch(m.group(&.{.a}), m.group(&.{.b}), axis, 0.5);
        var view: View(M) = .{};
        const metrics: M.Metrics = .{ .gap = 3 };
        m.arrange(b, metrics, .a);
        const old = m.nodes[m.root].grip;
        const origin = Point{ .x = if (axis == .horizontal) old.x - 4 else ui.cx(old), .y = if (axis == .vertical) old.y - 4 else ui.cy(old) };
        view.press(&m, .{ .divider = m.root }, origin);
        view.motion(&m, .{ .x = origin.x + 21, .y = origin.y + 21 });
        m.arrange(b, metrics, .a);
        const next = m.nodes[m.root].grip;
        try t.expectEqual(@as(f32, 21), if (axis == .horizontal) next.x - old.x else next.y - old.y);
        try t.expectEqual(old.width, next.width);
        try t.expectEqual(old.height, next.height);
    }
}
