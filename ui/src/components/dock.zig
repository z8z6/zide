//! Retained docking model. A group contains document and tool tabs. Splits
//! reference groups by stable slot, so pruning a group never renumbers siblings.
const std = @import("std");
const layout = @import("../layout.zig");
const Rect = layout.Rect;
const Point = layout.Point;
const Axis = layout.Axis;
/// Tab is an application-supplied comparable ID. Capacity includes hidden tabs.
pub fn Tree(comptime Tab: type, comptime capacity: usize) type {
    return struct {
        const Dock = @This();
        pub const Item = Tab;
        pub const max_tabs = capacity;

        pub const max_nodes = 63;
        pub const max_floats = 8;
        pub const Id = u8;
        pub const invalid: Id = 255;

        pub const Side = enum { center, left, right, top, bottom, floating };
        pub const Drop = struct {
            target: Id,
            side: Side,
            before: ?Item = null,
            global: bool = false,
            share: f32 = 0.5,
            preview: Rect = .{},
        };
        pub const TabPosition = enum { top, left, right };
        pub const Regions = struct { strip: Rect, body: Rect };
        pub const Tabs = struct {
            position: TabPosition = .top,
            /// Recomputed by DockView from the current titles and available
            /// width. Never serialized as part of a saved dock layout.
            rows: usize = 1,
            items: [capacity]Item = undefined,
            len: usize = 0,
            current: Item = undefined,
            first: usize = 0,
            pub fn slice(self: *const Tabs) []const Item {
                return self.items[0..self.len];
            }
            pub fn find(self: *const Tabs, item: Item) ?usize {
                return std.mem.findScalar(Item, self.slice(), item);
            }
            pub fn insert(self: *Tabs, item: Item, before: ?Item) void {
                self.insertSlice(&.{item}, before);
                self.current = item;
            }
            fn insertSlice(self: *Tabs, items: []const Item, before: ?Item) void {
                const i = if (before) |b| self.find(b) orelse self.len else self.len;
                std.mem.copyBackwards(Item, self.items[i + items.len .. self.len + items.len], self.items[i..self.len]);
                @memcpy(self.items[i..][0..items.len], items);
                self.len += items.len;
            }
            fn erase(self: *Tabs, i: usize) void {
                const was = self.items[i] == self.current;
                self.len -= 1;
                std.mem.copyForwards(Item, self.items[i..self.len], self.items[i + 1 .. self.len + 1]);
                if (was and self.len != 0) self.current = self.items[@min(i, self.len - 1)];
                self.first = @min(self.first, self.len -| 1);
            }
        };
        pub const Split = struct {
            a: Id,
            b: Id,
            axis: Axis,
            ratio: f32,
            // Untouched default splits follow dimensions set by the live style sheet.
            anchor: enum { ratio, trailing } = .ratio,
        };
        pub const Node = struct {
            kind: union(enum) { empty, tabs: Tabs, split: Split } = .empty,
            bounds: Rect = .{},
            grip: Rect = .{},
            floating: ?Rect = null,
            /// Applies only to this detached group, including across view switches.
            pinned: bool = false,
            /// Native client sizes can have fractional logical pixels and
            /// differ from the saved restore rectangle when maximized.
            native_client: ?Rect = null,
            return_to: ?Item = null,
            shown: bool = false,
            collapsed: bool = false,
            minimum: [2]f32 = .{ 0, 0 },
            pub fn tabs(self: *Node) *Tabs {
                return &self.kind.tabs;
            }
        };
        pub const Metrics = struct {
            gap: f32 = 6,
            trailing_width: f32 = 320,
            trailing_height: f32 = 224,
        };

        nodes: [max_nodes]Node = @splat(.{}),
        root: Id = invalid,
        floating: [max_floats]Id = @splat(invalid),
        n_floating: usize = 0,
        native_windows: bool = false,
        hidden: [capacity]Item = undefined,
        hidden_count: usize = 0,
        custom: bool = false,
        zoom: ?Id = null,
        selected: Id = invalid,
        compact: bool = false,
        bounds: Rect = .{},
        metrics: Metrics = .{},

        fn unused(self: *const Dock) usize {
            var count: usize = 0;
            for (&self.nodes) |*node| if (node.kind == .empty) {
                count += 1;
            };
            return count;
        }
        fn allocNode(self: *Dock) Id {
            for (&self.nodes, 0..) |*n, i| if (n.kind == .empty) return @intCast(i);
            unreachable;
        }
        pub fn group(self: *Dock, items: []const Item) Id {
            const i = self.allocNode();
            const n = &self.nodes[i];
            n.* = .{ .kind = .{ .tabs = .{} } };
            for (items) |it| n.tabs().insert(it, null);
            if (items.len != 0) n.tabs().current = items[0];
            return i;
        }
        pub fn branch(self: *Dock, a: Id, b: Id, axis: Axis, ratio: f32) Id {
            const i = self.allocNode();
            self.nodes[i] = .{ .kind = .{ .split = .{ .a = a, .b = b, .axis = axis, .ratio = ratio } } };
            return i;
        }
        pub fn find(self: *const Dock, it: Item) ?Id {
            for (&self.nodes, 0..) |*n, i| if (n.kind == .tabs and n.kind.tabs.find(it) != null) return @intCast(i);
            return null;
        }
        pub fn visible(self: *const Dock, it: Item) bool {
            return std.mem.findScalar(Item, self.hidden[0..self.hidden_count], it) == null;
        }
        pub fn visibleCount(self: *const Dock, id: Id) usize {
            if (self.nodes[id].collapsed) return 0;
            var len: usize = 0;
            for (self.nodes[id].kind.tabs.slice()) |item| if (self.visible(item)) {
                len += 1;
            };
            return len;
        }
        pub fn isActive(self: *const Dock, it: Item) bool {
            const id = self.find(it) orelse return false;
            return !self.nodes[id].collapsed and self.visible(it) and self.nodes[id].kind.tabs.current == it and !self.nodes[id].bounds.empty();
        }
        pub fn body(self: *const Dock, it: Item, header: f32) Rect {
            if (!self.isActive(it)) return .{};
            return self.regions(self.find(it).?, header).body;
        }

        /// One source of geometry for painting, pointer input and drag targets.
        /// Side strips use rows of upright titles. Very small groups keep an
        /// icon rail so that the content still has room to respond to input.
        pub fn regions(self: *const Dock, id: Id, height: f32) Regions {
            const n = &self.nodes[id];
            if (n.kind != .tabs or n.bounds.empty()) return .{ .strip = .{}, .body = .{} };
            const b = n.bounds;
            const inner = b.inset(1);
            const position = n.kind.tabs.position;
            if (position == .top) {
                const h = std.math.clamp(height * @as(f32, @floatFromInt(n.kind.tabs.rows)) - 1, 0, inner.height);
                return .{
                    .strip = .{ .x = inner.x, .y = inner.y, .width = inner.width, .height = h },
                    .body = content(b, h + 1),
                };
            }
            const w = @min(inner.width, if (inner.width < 256) @as(f32, 41) else @round(std.math.clamp(inner.width * 0.224, @min(120, inner.width * 0.37), 178)));
            const rest = inner.width - w;
            return .{
                .strip = .{ .x = inner.x + if (position == .left) 0 else rest, .y = inner.y, .width = w, .height = inner.height },
                .body = .{ .x = inner.x + if (position == .left) w else 0, .y = inner.y, .width = rest, .height = inner.height },
            };
        }

        pub fn setTabPosition(self: *Dock, id: Id, position: TabPosition) void {
            if (id >= max_nodes or self.nodes[id].kind != .tabs) return;
            const t = self.nodes[id].tabs();
            if (t.position == position) return;
            t.position = position;
            t.rows = 1;
            t.first = 0;
            self.custom = true;
        }
        pub fn content(b: Rect, header: f32) Rect {
            return .{ .x = b.x + 1, .y = b.y + header, .width = @max(0, b.width - 2), .height = @max(0, b.height - header - 1) };
        }
        fn pickVisible(self: *Dock, id: Id) ?Item {
            const tabs = self.nodes[id].tabs();
            if (tabs.len == 0) return null;
            if (self.visible(tabs.current)) return tabs.current;
            for (tabs.slice()) |it| if (self.visible(it)) {
                tabs.current = it;
                return it;
            };
            return null;
        }
        pub fn select(self: *Dock, it: Item) Id {
            const id = self.find(it) orelse return invalid;
            if (std.mem.findScalar(Item, self.hidden[0..self.hidden_count], it)) |k| {
                self.hidden_count -= 1;
                self.hidden[k] = self.hidden[self.hidden_count];
            }
            self.nodes[id].collapsed = false;
            self.nodes[id].tabs().current = it;
            self.selected = id;
            if (self.zoom != id) self.zoom = null;
            self.raise(id);
            return id;
        }
        /// Fold a whole drawer without changing the individually closed tabs.
        /// Selecting any member reopens the drawer, keeping its original order.
        pub fn collapse(self: *Dock, id: Id) void {
            if (id >= max_nodes or self.nodes[id].kind != .tabs) return;
            self.nodes[id].collapsed = true;
            if (self.zoom == id) self.zoom = null;
        }
        pub fn hide(self: *Dock, it: Item) void {
            if (!self.visible(it)) return;
            const id = self.find(it) orelse return;
            self.hidden[self.hidden_count] = it;
            self.hidden_count += 1;
            if (self.pickVisible(id) == null and self.zoom == id) self.zoom = null;
            self.custom = true;
        }
        pub fn toggleZoom(self: *Dock, id: Id) void {
            if (id >= max_nodes or self.nodes[id].kind != .tabs) return;
            self.selected = id;
            self.zoom = if (self.zoom == id) null else id;
        }
        fn parent(self: *const Dock, id: Id) ?Id {
            for (&self.nodes, 0..) |*n, i| {
                if (n.kind == .split and (n.kind.split.a == id or n.kind.split.b == id)) return @intCast(i);
            }
            return null;
        }
        fn replaceChild(self: *Dock, p: ?Id, old: Id, replacement: Id) void {
            if (p) |id| {
                const s = &self.nodes[id].kind.split;
                if (s.a == old) s.a = replacement else s.b = replacement;
            } else self.root = replacement;
        }
        fn removeFloat(self: *Dock, id: Id) void {
            const i = std.mem.findScalar(Id, self.floating[0..self.n_floating], id) orelse return;
            self.n_floating -= 1;
            std.mem.copyForwards(Id, self.floating[i..self.n_floating], self.floating[i + 1 .. self.n_floating + 1]);
        }
        pub fn raise(self: *Dock, id: Id) void {
            if (self.nodes[id].floating == null) return;
            self.removeFloat(id);
            self.floating[self.n_floating] = id;
            self.n_floating += 1;
        }

        /// Close a native viewport by joining its entire group to the original
        /// group. The caller retains all tab content and unsaved changes.
        pub fn redock(self: *Dock, id: Id) bool {
            if (id >= max_nodes or self.nodes[id].floating == null) return false;
            const n = &self.nodes[id];
            const previous = if (n.return_to) |it| self.find(it) else null;
            var target: Id = invalid;
            if (previous) |p| if (self.nodes[p].floating == null) {
                target = p;
            };
            if (target == invalid) {
                for (&self.nodes, 0..) |*node, i| if (node.kind == .tabs and node.floating == null) {
                    if (target == invalid or node.shown) target = @intCast(i);
                    if (node.shown) break;
                };
            }
            if (target == invalid) return false;
            return self.moveGroup(id, .{ .target = target, .side = .center });
        }
        pub fn extract(self: *Dock, it: Item) void {
            const id = self.find(it).?;
            const n = &self.nodes[id];
            const t = n.tabs();
            t.erase(t.find(it).?);
            if (t.len != 0) {
                _ = self.pickVisible(id);
                return;
            }
            self.unlink(id);
            n.* = .{};
        }

        /// Remove the group from its parent, retaining the tab node for reuse.
        fn unlink(self: *Dock, id: Id) void {
            if (self.zoom == id) self.zoom = null;
            if (self.nodes[id].floating != null) {
                self.removeFloat(id);
                self.clearWindow(id);
            } else if (self.parent(id)) |p| {
                const split = self.nodes[p].kind.split;
                const sibling = if (split.a == id) split.b else split.a;
                self.replaceChild(self.parent(p), p, sibling);
                self.nodes[p] = .{};
            } else {
                // Promote a floating group when no docked siblings remain.
                if (self.n_floating == 0) {
                    self.root = invalid;
                    self.zoom = null;
                    self.selected = invalid;
                    return;
                }
                self.n_floating -= 1;
                self.root = self.floating[self.n_floating];
                self.clearWindow(self.root);
            }
        }

        fn clearWindow(self: *Dock, id: Id) void {
            const n = &self.nodes[id];
            n.floating = null;
            n.pinned = false;
            n.native_client = null;
            n.return_to = null;
        }

        fn insertSplit(self: *Dock, id: Id, drop: Drop) void {
            // Pruning the old parent may have changed the root.
            const target = if (drop.global) self.root else drop.target;
            const p = self.parent(target);
            const first = drop.side == .left or drop.side == .top;
            const axis: Axis = if (drop.side == .left or drop.side == .right) .horizontal else .vertical;
            const ratio = std.math.clamp(drop.share, 0.05, 0.95);
            const split = if (first) self.branch(id, target, axis, ratio) else self.branch(target, id, axis, 1 - ratio);
            self.replaceChild(p, target, split);
        }

        /// Move a complete strip atomically. Hidden tabs travel with the other
        /// members, without changing their visibility or selecting the last one.
        pub fn moveGroup(self: *Dock, id: Id, drop: Drop) bool {
            if (id >= max_nodes or self.nodes[id].kind != .tabs or id == self.root) return false;
            const n = &self.nodes[id];
            if (n.tabs().len == 0) return false;
            const current = n.tabs().current;
            switch (drop.side) {
                .floating => {
                    if (n.floating == null) {
                        if (self.n_floating == max_floats) return false;
                        self.unlink(id);
                        self.floating[self.n_floating] = id;
                        self.n_floating += 1;
                    }
                    n.floating = drop.preview;
                },
                .center => {
                    if (drop.target >= max_nodes or drop.target == id or self.nodes[drop.target].kind != .tabs) return false;
                    const dest = self.nodes[drop.target].tabs();
                    if (dest.len + n.tabs().len > capacity) return false;
                    self.unlink(id);
                    dest.insertSlice(n.tabs().slice(), drop.before);
                    n.* = .{};
                },
                else => {
                    const target = if (drop.global) self.root else drop.target;
                    if (target >= max_nodes or target == id or self.nodes[target].floating != null) return false;
                    if (!drop.global and self.nodes[target].kind != .tabs) return false;
                    // A docked group frees its previous split when removed.
                    if (n.floating != null and self.unused() == 0) return false;
                    self.unlink(id);
                    self.insertSplit(id, drop);
                },
            }
            _ = self.select(current);
            self.custom = true;
            return true;
        }

        pub fn move(self: *Dock, it: Item, drop: Drop) bool {
            const src = self.find(it) orelse return false;
            const same = src == drop.target;
            if (drop.side != .floating and (drop.target >= max_nodes or self.nodes[drop.target].kind == .empty)) return false;
            if (drop.side == .center) {
                if (self.nodes[drop.target].kind != .tabs or drop.before == it) return false;
                if (same and self.nodes[src].kind.tabs.len == 1) return false;
            } else if (drop.side == .floating) {
                if (self.nodes[src].floating != null and self.nodes[src].kind.tabs.len == 1) {
                    self.nodes[src].floating = drop.preview;
                    return true;
                }
                if (self.n_floating == max_floats or self.unused() == 0 or (self.root == src and self.nodes[src].kind.tabs.len == 1)) return false;
            } else {
                if (self.unused() < 2 or self.nodes[drop.target].floating != null or (same and self.visibleCount(src) <= 1)) return false;
                if (!drop.global and self.nodes[drop.target].kind != .tabs) return false;
            }
            var neighbor: ?Item = null;
            for (self.nodes[src].kind.tabs.slice()) |other| {
                if (other != it and self.visible(other)) {
                    neighbor = other;
                    break;
                }
            }
            const position = self.nodes[src].kind.tabs.position;
            self.zoom = null;
            self.extract(it);
            switch (drop.side) {
                .center => self.nodes[drop.target].tabs().insert(it, drop.before),
                .floating => {
                    const id = self.group(&.{it});
                    self.nodes[id].tabs().position = position;
                    self.nodes[id].floating = drop.preview;
                    self.nodes[id].return_to = neighbor;
                    self.floating[self.n_floating] = id;
                    self.n_floating += 1;
                },
                else => {
                    const fresh = self.group(&.{it});
                    self.nodes[fresh].tabs().position = position;
                    self.insertSplit(fresh, drop);
                },
            }
            _ = self.select(it);
            self.custom = true;
            return true;
        }

        fn measure(self: *Dock, id: Id) void {
            const n = &self.nodes[id];
            switch (n.kind) {
                .tabs => {
                    const current = if (n.collapsed) null else self.pickVisible(id);
                    n.shown = current != null;
                    n.minimum = if (current == null) .{ 0, 0 } else .{ 180, 110 };
                },
                .split => |s| {
                    self.measure(s.a);
                    self.measure(s.b);
                    const a = &self.nodes[s.a];
                    const b = &self.nodes[s.b];
                    n.shown = a.shown or b.shown;
                    if (!a.shown or !b.shown) {
                        n.minimum = if (a.shown) a.minimum else b.minimum;
                    } else {
                        const k: usize = if (s.axis == .horizontal) 0 else 1;
                        n.minimum[k] = a.minimum[k] + b.minimum[k] + self.metrics.gap;
                        n.minimum[1 - k] = @max(a.minimum[1 - k], b.minimum[1 - k]);
                    }
                },
                .empty => unreachable,
            }
        }
        fn arrangeNode(self: *Dock, id: Id, b: Rect) void {
            const n = &self.nodes[id];
            if (!n.shown) return;
            n.bounds = b;
            if (n.kind != .split) return;
            const s = n.kind.split;
            const a = &self.nodes[s.a];
            const other = &self.nodes[s.b];
            if (!a.shown or !other.shown) return self.arrangeNode(if (a.shown) s.a else s.b, b);
            const horizontal = s.axis == .horizontal;
            const k: usize = if (horizontal) 0 else 1;
            const gap = self.metrics.gap;
            const span = @max(0, (if (horizontal) b.width else b.height) - gap);
            var size = switch (s.anchor) {
                .ratio => span * s.ratio,
                .trailing => span - @min(if (horizontal) self.metrics.trailing_width else self.metrics.trailing_height, span * 0.40),
            };
            const lo = a.minimum[k];
            const hi = span - other.minimum[k];
            size = if (lo > hi) span * lo / (lo + other.minimum[k]) else std.math.clamp(size, lo, hi);
            size = @round(size);
            var first = b;
            var second = b;
            n.grip = b;
            if (horizontal) {
                first.width = size;
                n.grip.x += size;
                n.grip.width = gap;
                second.x += size + gap;
                second.width = @max(0, span - size);
            } else {
                first.height = size;
                n.grip.y += size;
                n.grip.height = gap;
                second.y += size + gap;
                second.height = @max(0, span - size);
            }
            self.arrangeNode(s.a, first);
            self.arrangeNode(s.b, second);
        }
        pub fn fitFloat(self: *const Dock, r: Rect) Rect {
            const frame = self.bounds.inset(5);
            const w = @min(frame.width, @max(238, r.width));
            const h = @min(frame.height, @max(146, r.height));
            return .{ .x = std.math.clamp(r.x, frame.x, frame.x + frame.width - w), .y = std.math.clamp(r.y, frame.y, frame.y + frame.height - h), .width = w, .height = h };
        }

        pub fn arrange(self: *Dock, b: Rect, metrics: Metrics, default_tab: Item) void {
            self.bounds = b;
            self.metrics = metrics;
            for (&self.nodes) |*n| {
                n.bounds = .{};
                n.grip = .{};
            }
            if (self.root == invalid) return;
            self.measure(self.root);
            for (self.floating[0..self.n_floating]) |id| self.measure(id);
            const fallback = self.find(default_tab) orelse return;
            if (self.selected >= max_nodes or self.nodes[self.selected].kind != .tabs or !self.nodes[self.selected].shown) self.selected = fallback;
            if (self.zoom) |id| if (!self.nodes[id].shown) {
                self.zoom = null;
            };
            const demand = self.nodes[self.root].minimum;
            self.compact = b.width < @max(625, demand[0] * 0.82) or b.height < @max(254, demand[1] * 0.83);
            if (self.zoom != null or self.compact or !self.nodes[self.root].shown) {
                var id = self.zoom orelse self.selected;
                if (self.native_windows and self.nodes[id].floating != null) {
                    id = fallback;
                    if (self.nodes[id].floating != null) {
                        for (&self.nodes, 0..) |*node, i| if (node.kind == .tabs and node.floating == null and node.shown) {
                            id = @intCast(i);
                            break;
                        };
                    }
                }
                if (!self.native_windows or self.nodes[id].floating == null) self.nodes[id].bounds = b;
                if (!self.native_windows) return;
            } else self.arrangeNode(self.root, b);
            for (self.floating[0..self.n_floating]) |id| {
                const n = &self.nodes[id];
                if (!n.shown) continue;
                n.bounds = if (self.native_windows)
                    n.native_client orelse .{ .width = n.floating.?.width, .height = n.floating.?.height }
                else
                    self.fitFloat(n.floating.?);
            }
        }
        pub fn resize(self: *Dock, id: Id, pointer: Point, offset: f32) void {
            const n = &self.nodes[id];
            if (n.kind != .split) return;
            const s = &n.kind.split;
            const horizontal = s.axis == .horizontal;
            const span = (if (horizontal) n.bounds.width else n.bounds.height) - self.metrics.gap;
            if (span <= 0) return;
            const delta = if (horizontal) pointer.x - n.bounds.x else pointer.y - n.bounds.y;
            s.ratio = std.math.clamp((delta - offset) / span, 0.025, 0.975);
            s.anchor = .ratio;
            self.custom = true;
        }
        pub fn at(self: *const Dock, point: Point, ignore_float: ?Id) ?Id {
            var i = if (self.native_windows) @as(usize, 0) else self.n_floating;
            while (i > 0) {
                i -= 1;
                const id = self.floating[i];
                if (id != ignore_float and self.nodes[id].bounds.contains(point)) return id;
            }
            for (&self.nodes, 0..) |*n, id| if (n.kind == .tabs and n.floating == null and n.bounds.contains(point)) return @intCast(id);
            return null;
        }
    };
}

test "generic docking layout accepts application-defined IDs" {
    const TreeType = Tree(enum { red, blue, green }, 3);
    var d: TreeType = .{};
    d.root = d.group(&.{ .red, .blue, .green });
    try std.testing.expect(d.move(.blue, .{ .target = d.root, .side = .bottom }));
    d.arrange(.{ .width = 900, .height = 510 }, .{}, .red);
    try std.testing.expect(d.body(.red, 30).height > 190);
    try std.testing.expect(d.body(.blue, 30).y > d.body(.red, 30).y);
    d.hide(.blue);
    d.arrange(.{ .width = 900, .height = 510 }, .{}, .red);
    try std.testing.expect(d.body(.red, 30).height > 460);
    _ = d.select(.blue);
    try std.testing.expect(d.visible(.blue));
}

test "group detach, edge dock and merge retain order, selection and hidden tabs" {
    const t = std.testing;
    const Item = enum { one, two, hidden, left, right, other };
    const M = Tree(Item, 6);
    var d: M = .{ .native_windows = true };
    const src = d.group(&.{ .one, .hidden, .two });
    const dest = d.group(&.{ .left, .right });
    const other = d.group(&.{.other});
    d.root = d.branch(src, d.branch(dest, other, .horizontal, 0.5), .vertical, 0.5);
    d.hide(.hidden);
    d.setTabPosition(src, .right);
    _ = d.select(.one);
    const viewport = Rect{ .width = 1480, .height = 880 };
    const panel = Rect{ .x = -400, .y = 75, .width = 492, .height = 316 };
    try t.expect(d.moveGroup(src, .{ .side = .floating, .target = M.invalid, .preview = panel }));
    d.arrange(viewport, .{}, .left);
    try t.expectEqual(Rect{ .width = 492, .height = 316 }, d.nodes[src].bounds);
    try t.expectEqual(@as(usize, 1), d.n_floating);
    try t.expect(!d.nodes[src].pinned);
    d.nodes[src].pinned = true;
    d.nodes[src].native_client = d.nodes[src].bounds;
    try t.expect(d.moveGroup(src, .{ .target = dest, .side = .left }));
    d.arrange(viewport, .{}, .left);
    try t.expectEqual(@as(usize, 0), d.n_floating);
    try t.expect(!d.nodes[src].pinned and d.nodes[src].native_client == null);
    try t.expect(d.nodes[src].bounds.x < d.nodes[dest].bounds.x);
    try t.expectEqual(M.TabPosition.right, d.nodes[src].tabs().position);
    try t.expect(d.moveGroup(src, .{ .target = dest, .side = .center, .before = .right }));
    try t.expectEqualSlices(Item, &.{ .left, .one, .hidden, .two, .right }, d.nodes[dest].tabs().slice());
    try t.expect(!d.visible(.hidden));
    try t.expectEqual(Item.one, d.nodes[dest].tabs().current);
    try t.expectEqual(dest, d.selected);
    try t.expect(d.nodes[src].kind == .empty);
}

test "a rejected group drag never prunes its old parent or leaves an empty main tree" {
    const t = std.testing;
    const M = Tree(enum { a, b, c }, 3);
    var d: M = .{};
    const a = d.group(&.{ .a, .b });
    const b = d.group(&.{.c});
    const root = d.branch(a, b, .horizontal, 0.3);
    d.root = root;
    try t.expect(!d.moveGroup(a, .{ .target = a, .side = .center }));
    try t.expect(!d.moveGroup(a, .{ .target = a, .side = .left }));
    try t.expect(!d.moveGroup(root, .{ .target = b, .side = .top }));
    try t.expect(!d.moveGroup(M.invalid, .{ .target = b, .side = .center }));
    try t.expectEqual(root, d.root);
    try t.expectEqual(a, d.nodes[root].kind.split.a);
    try t.expectEqual(b, d.nodes[root].kind.split.b);
    try t.expect(d.moveGroup(a, .{ .target = b, .side = .center }));
    try t.expect(!d.moveGroup(b, .{ .target = M.invalid, .side = .floating }));
    try t.expectEqual(b, d.root);
    try t.expectEqual(@as(usize, 0), d.n_floating);
}
