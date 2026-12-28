//! A reusable two-column settings surface. Section links scroll the same list
//! that the wheel and scrollbar move. The host owns and paints each control.
const std = @import("std");
const ui = @import("../controls.zig");
const SearchBox = @import("../search_box.zig");
const layout = @import("paint.zig");
const Allocator = std.mem.Allocator;

pub const Target = union(enum) {
    search,
    clear,
    category: usize,
    body,
    track,
    thumb,

    pub fn focusable(self: Target) bool {
        return self == .search or self == .category;
    }
};

pub fn SettingsPanel(comptime Id: type) type {
    return struct {
        const Panel = @This();
        pub const Hit = Target;
        pub const Entry = struct {
            id: Id,
            title: []const u8,
            description: []const u8 = "",
            icon: ?ui.Icon = null,
            keywords: []const u8 = "",
            width: f32 = 164,
            height: f32 = 30,
        };
        pub const Section = struct {
            title: []const u8,
            icon: ui.Icon = .settings,
            items: []const Entry,
        };
        pub const Slot = struct {
            id: Id,
            bounds: ui.Rect,
            control: ui.Rect,
        };

        title: []const u8 = "设置分类",
        empty_text: []const u8 = "没有匹配的设置",
        search: SearchBox = .{ .placeholder = "搜索设置", .radius = 7 },
        searching: bool = false,
        matches: usize = 0,
        active: ?usize = null,
        scroll: f32 = 0,
        limit: f32 = 0,
        bounds: ui.Rect = .{},
        search_bounds: ui.Rect = .{},
        viewport: ui.Rect = .{},
        track: ui.Rect = .{},
        thumb: ui.Rect = .{},
        navigation: ui.Rect = .{},
        nav_offset: f32 = 0,
        nav_limit: f32 = 0,
        reveal: bool = false,
        // A short last section cannot always be aligned with the top edge.
        // Keep its link selected until the user scrolls by hand.
        pinned: ?usize = null,
        pending_entry: ?Id = null,
        drag_offset: f32 = 0,

        pub fn deinit(self: *Panel, a: Allocator) void {
            self.search.deinit(a);
            self.* = .{};
        }
        pub fn filter(self: *Panel, a: Allocator, value: []const u8) !void {
            try self.search.set(a, value);
            self.resetScroll();
        }
        pub fn clear(self: *Panel) bool {
            if (!self.search.clear()) return false;
            self.resetScroll();
            return true;
        }
        fn resetScroll(self: *Panel) void {
            self.pending_entry = null;
            self.pinned = null;
            self.scroll = 0;
            self.nav_offset = 0;
            self.active = null;
        }
        pub fn focusSearch(self: *Panel) void {
            self.searching = true;
            self.search.field.selectAll();
        }
        pub fn typeText(self: *Panel, a: Allocator, text: []const u8) !bool {
            if (!self.searching) return false;
            if (try self.search.typeText(a, text)) self.resetScroll();
            return true;
        }
        /// After a density or width change an inline row can move or wrap.
        /// Resolve the entry against the next layout, never a stale rectangle.
        pub fn keepVisible(self: *Panel, id: Id) void {
            self.pending_entry = id;
        }
        pub fn jump(self: *Panel, section: usize) void {
            self.pending_entry = null;
            self.pinned = section;
            self.reveal = true;
            self.searching = false;
        }
        pub fn scrollTo(self: *Panel, value: f32) void {
            self.pending_entry = null;
            self.pinned = null;
            self.scroll = std.math.clamp(value, 0, self.limit);
        }
        pub fn wheel(self: *Panel, p: ui.Point, steps: f32) void {
            if (self.navigation.contains(p) and self.nav_limit > 0) {
                self.nav_offset = std.math.clamp(self.nav_offset + steps * 38, 0, self.nav_limit);
            } else self.scrollTo(self.scroll + steps * 52);
        }
        pub fn press(self: *Panel, target: Target, p: ui.Point, extend: bool) void {
            self.searching = target == .search or target == .clear;
            switch (target) {
                .search => self.search.place(self.search_bounds, p, extend),
                .thumb => self.drag_offset = p.y - self.thumb.y,
                .track => {
                    self.drag_offset = self.thumb.height / 2;
                    self.drag(target, p);
                },
                else => {},
            }
        }
        pub fn drag(self: *Panel, target: Target, p: ui.Point) void {
            switch (target) {
                .search => self.search.place(self.search_bounds, p, true),
                .thumb, .track => {
                    const travel = self.track.height - self.thumb.height;
                    if (travel > 0) self.scrollTo((p.y - self.track.y - self.drag_offset) * self.limit / travel);
                },
                else => {},
            }
        }
        pub fn activate(self: *Panel, target: Target) void {
            switch (target) {
                .clear => {
                    _ = self.clear();
                    self.searching = true;
                },
                .search => self.searching = true,
                .category => |i| self.jump(i),
                else => {},
            }
        }

        /// Tab through the search field, navigation and visible host controls.
        /// Ignore commands belonging to neighbouring panes in the same window.
        pub fn focusNext(self: *Panel, controls: anytype, reverse: bool, comptime map: anytype) void {
            const hits = controls.hits.items;
            const search = map(.search);
            const start = for (hits, 0..) |hit, i| {
                if (std.meta.eql(hit.action, search)) break i;
            } else return;
            var current = start;
            var end = start;
            for (hits[start..], start..) |hit, i| {
                if (!self.bounds.contains(.{ .x = ui.cx(hit.bounds), .y = ui.cy(hit.bounds) })) break;
                if (controls.keyboard) |a| {
                    if (std.meta.eql(a, hit.action)) current = i;
                }
                end = i + 1;
            }
            if (current >= end) return;
            const initial = controls.keyboard == null and !self.searching;
            for (0..end - start) |step| {
                if (!initial or step > 0 or reverse) {
                    current = if (reverse) (if (current == start) end - 1 else current - 1) else (if (current + 1 >= end) start else current + 1);
                }
                const action = hits[current].action;
                if (std.meta.eql(action, map(.body)) or std.meta.eql(action, map(.clear)) or
                    std.meta.eql(action, map(.track)) or std.meta.eql(action, map(.thumb))) continue;
                if (@hasDecl(@TypeOf(action), "focusable") and !action.focusable()) continue;
                if (std.meta.eql(action, search)) {
                    self.focusSearch();
                    controls.keyboard = null;
                } else {
                    self.searching = false;
                    controls.keyboard = action;
                }
                return;
            }
        }

        /// The host routes keys here only while this panel has input focus.
        /// Unhandled shortcuts and control-specific keys remain with the host.
        pub fn handleKey(self: *Panel, a: Allocator, window: *@import("win").Window, k: @import("win").KeyEvent) !bool {
            const api = @import("win").api;
            if (k.action == .release) return false;
            const code = k.virtual_key;
            if (k.modifiers.control and !k.modifiers.shift and code == 'F') {
                self.focusSearch();
                return true;
            }
            if (k.modifiers.alt or (k.modifiers.control and (code == api.VK_PRIOR or code == api.VK_NEXT))) return false;
            if (code == api.VK_ESCAPE) {
                if (self.clear()) return true;
                if (!self.searching) return false;
                self.searching = false;
                return true;
            }
            if (code == api.VK_TAB) return false;
            if (self.searching and code == api.VK_RETURN) {
                self.searching = false;
                return true;
            }
            if (self.searching and (!k.modifiers.control or code == 'A' or code == 'V' or code == 'C' or code == 'X') and
                code != api.VK_PRIOR and code != api.VK_NEXT and code != api.VK_DOWN and code != api.VK_UP and code < api.VK_F1)
            {
                const len = self.search.value().len;
                try self.search.field.key(a, window, k);
                if (len != self.search.value().len or (k.modifiers.control and code == 'V')) self.resetScroll();
                return true;
            }
            const page = @max(32, self.viewport.height - 44);
            self.scrollTo(switch (code) {
                api.VK_HOME => 0,
                api.VK_END => self.limit,
                api.VK_PRIOR => self.scroll - page,
                api.VK_NEXT => self.scroll + page,
                api.VK_UP => self.scroll - 38,
                api.VK_DOWN => self.scroll + 38,
                else => return false,
            });
            return true;
        }

        /// Only visible slots are returned. The slice belongs to canvas.scratch
        /// for this frame. Draw controls with canvas.clipped(panel.viewport).
        pub fn paint(self: *Panel, canvas: anytype, b: ui.Rect, sections: []const Section, comptime map: fn (Target) @TypeOf(canvas).ActionType) ![]const Slot {
            return layout.paint(Panel, self, canvas, b, sections, map);
        }
    };
}

test {
    _ = @import("test.zig");
}
