//! An open toolbar popup borrows its item tree. The only owned data is the
//! search field. Menu actions are mapped to the host's own command type.
const std = @import("std");
const ui = @import("../controls.zig");
const SearchBox = @import("../search_box.zig");
const view = @import("paint.zig");
const theme = @import("../../theme.zig");

pub const Hit = union(enum) {
    dismiss,
    block,
    search,
    clear,
    back,
    row: struct { level: usize, index: usize },
};

pub const Options = struct {
    show_search: bool = false,
    placeholder: []const u8 = "开始输入以搜索",
    width: f32 = 310,
    row_height: f32 = 28,
    max_height: ?f32 = null,
};

pub const Key = enum { up, down, home, end, page_up, page_down, left, right, enter, escape, backspace, delete, select_all };

pub fn ToolbarMenu(comptime Command: type) type {
    return struct {
        const Menu = @This();
        pub const Target = Hit;
        pub const Config = Options;
        pub const Item = struct {
            cmd: Command,
            name: []const u8,
            icon: ui.Icon,
            icon_group: ?theme.IconGroup = null,
            shortcut: []const u8 = "",
            /// A non-empty title starts a group. The heading stays with the
            /// first visible result even if the original first row is filtered.
            group: []const u8 = "",
            separator: bool = false,
            checked: bool = false,
            checkbox: bool = false,
            disabled: bool = false,
            children: []const @This() = &.{},

            pub fn iconColor(self: @This(), palette: theme.Theme) ui.Color {
                return if (self.icon_group) |group| palette.iconGroupColor(group) else palette.iconColor(self.icon);
            }
        };
        pub const Shortcut = struct { cmd: Command, label: []const u8 };
        pub const Check = struct { cmd: Command, checked: bool };
        pub const Page = struct {
            items: []const Item,
            title: []const u8 = "",
            selected: ?usize = null,
            scroll: f32 = 0,
            limit: f32 = 0,
            bounds: ui.Rect = .{},
            viewport: ui.Rect = .{},
            anchor: ui.Rect = .{},
            reveal: bool = false,
            inline_page: bool = false,
            /// An inline child replaces this entire page. Only a click or a
            /// keyboard action should navigate away from the current items.
            child_side: enum { left, right, replace } = .right,
        };
        pub const max_depth = 8;
        pub const button = view.button;
        pub const barButton = view.barButton;
        /// Borrowed overrides apply to every level, including text search.
        shortcuts: []const Shortcut = &.{},
        options: Options = .{},
        search: SearchBox = .{},
        search_bounds: ui.Rect = .{},
        pages: [max_depth]Page = undefined,
        depth: usize = 0,
        pointer: ui.Point = ui.none,
        keyboard_selection: bool = false,
        pending: ?Hit = null,
        pending_since: f32 = 0,
        closing: ?struct { depth: usize, deadline: f32 } = null,

        const open_delay = 0.16;
        const close_delay = 0.055;
        const crossing_delay = 0.15;

        fn resetHover(self: *Menu) void {
            self.pending = null;
            self.closing = null;
        }

        pub fn deinit(self: *Menu, a: std.mem.Allocator) void {
            self.search.deinit(a);
            self.* = .{};
        }

        pub fn isOpen(self: *const Menu) bool {
            return self.depth != 0;
        }

        pub fn open(self: *Menu, items: []const Item, options: Options) void {
            self.close();
            self.options = options;
            self.options.row_height = std.math.clamp(options.row_height, 22, 64);
            self.search.placeholder = options.placeholder;
            self.depth = 1;
            self.pages[0] = .{ .items = items };
        }

        pub fn close(self: *Menu) void {
            self.depth = 0;
            self.search_bounds = .{};
            _ = self.search.clear();
            self.pointer = ui.none;
            self.keyboard_selection = false;
            self.resetHover();
        }

        pub fn showSearch(self: *Menu, show: bool) void {
            if (self.options.show_search == show) return;
            self.options.show_search = show;
            _ = self.search.clear();
            self.search_bounds = .{};
            self.filtered();
        }

        pub fn typeText(self: *Menu, a: std.mem.Allocator, bytes: []const u8) !void {
            if (!self.isOpen() or !self.options.show_search) return;
            if (try self.search.typeText(a, bytes)) self.filtered();
        }

        pub fn shortcut(self: *const Menu, item: Item) []const u8 {
            for (self.shortcuts) |entry| {
                if (std.meta.eql(entry.cmd, item.cmd)) return entry.label;
            }
            return item.shortcut;
        }

        pub fn matches(self: *const Menu, level: usize, item: Item) bool {
            if (level != 0 or !self.options.show_search) return true;
            const query = std.mem.trim(u8, self.search.value(), " \t");
            return query.len == 0 or @import("../../i18n.zig").matches(item.name, query) or
                @import("../key_binding.zig").matches(self.shortcut(item), query);
        }

        fn filtered(self: *Menu) void {
            if (!self.isOpen()) return;
            self.depth = 1;
            self.resetHover();
            self.pages[0].scroll = 0;
            self.pages[0].selected = null;
            self.keyboard_selection = false;
            if (self.search.value().len > 0) self.move(false, 1);
        }

        fn move(self: *Menu, reverse: bool, steps: usize) void {
            const level = self.depth - 1;
            const page = &self.pages[level];
            const n = page.items.len;
            if (n == 0) return;
            var index = page.selected orelse if (reverse) 0 else n - 1;
            var remaining = steps;
            for (0..n) |_| {
                index = if (reverse) (index + n - 1) % n else (index + 1) % n;
                const item = page.items[index];
                if (item.disabled or !self.matches(level, item)) continue;
                page.selected = index;
                page.reveal = true;
                self.keyboard_selection = true;
                remaining -= 1;
                if (remaining == 0) break;
            }
        }

        pub fn current(self: *const Menu) ?Item {
            if (!self.isOpen()) return null;
            const page = &self.pages[self.depth - 1];
            const i = page.selected orelse return null;
            if (i >= page.items.len) return null;
            var item = page.items[i];
            item.shortcut = self.shortcut(item);
            return item;
        }

        fn enter(self: *Menu, level: usize, index: usize, keyboard: bool) ?Command {
            if (level >= self.depth) return null;
            const page = &self.pages[level];
            if (index >= page.items.len) return null;
            const item = page.items[index];
            if (item.disabled or !self.matches(level, item)) return null;
            self.resetHover();
            if (item.children.len > 0) {
                if (level + 1 == max_depth) return null;
                self.keyboard_selection = keyboard;
                page.selected = index;
                self.depth = level + 2;
                self.pages[level + 1] = .{ .items = item.children, .title = item.name };
                if (keyboard) self.move(false, 1);
                return null;
            }
            self.close();
            return item.cmd;
        }

        pub fn activate(self: *Menu, hit: Hit) ?Command {
            if (!self.isOpen()) return null;
            switch (hit) {
                .dismiss => self.close(),
                .block, .search => {},
                .clear => if (self.search.clear()) self.filtered(),
                .back => if (self.depth > 1) {
                    self.depth -= 1;
                    self.resetHover();
                },
                .row => |r| return self.enter(r.level, r.index, false),
            }
            return null;
        }

        pub fn key(self: *Menu, code: Key) ?Command {
            if (!self.isOpen()) return null;
            self.resetHover();
            const level = self.depth - 1;
            const page = &self.pages[level];
            switch (code) {
                .escape => if (level != 0) {
                    self.depth -= 1;
                } else self.close(),
                .left => if (level != 0) {
                    self.depth -= 1;
                } else if (self.options.show_search) {
                    _ = self.search.field.edit(.left, false);
                },
                .right => {
                    if (self.current()) |item| if (item.children.len > 0) return self.enter(level, page.selected.?, true);
                    if (self.options.show_search) _ = self.search.field.edit(.right, false);
                },
                .up, .down => self.move(code == .up, 1),
                .home, .end => {
                    page.selected = null;
                    self.move(code == .end, 1);
                },
                .page_up, .page_down => self.move(code == .page_up, @max(1, ui.index(page.viewport.height / self.options.row_height) -| 1)),
                .enter => {
                    if (page.selected == null) self.move(false, 1);
                    if (page.selected) |i| return self.enter(level, i, true);
                },
                .select_all => if (self.options.show_search) self.search.field.selectAll(),
                .backspace, .delete => if (self.options.show_search) {
                    if (self.search.field.edit(if (code == .backspace) .backspace else .delete, false)) self.filtered();
                },
            }
            return null;
        }

        /// Optional Win32 adapter. Text commits remain separate from key events.
        pub fn handleKey(self: *Menu, a: std.mem.Allocator, window: *@import("win").Window, k: @import("win").KeyEvent) !?Command {
            const api = @import("win").api;
            if (!self.isOpen() or k.action == .release) return null;
            const code = k.virtual_key;
            if (k.modifiers.control) {
                if (self.options.show_search) switch (code) {
                    'A', 'C', 'X', 'V' => {
                        try self.search.field.key(a, window, k);
                        if (code == 'V' or code == 'X') self.filtered();
                    },
                    else => {},
                };
                return null;
            }
            if (self.options.show_search and self.depth == 1 and self.search.value().len > 0) switch (code) {
                api.VK_HOME, api.VK_END, api.VK_LEFT, api.VK_RIGHT => {
                    try self.search.field.key(a, window, k);
                    return null;
                },
                else => {},
            };
            if (code == api.VK_TAB) return self.key(if (k.modifiers.shift) .up else .down);
            return self.key(@import("../keys.zig").keyCode(Key, code) orelse return null);
        }

        pub fn place(self: *Menu, p: ui.Point, extend: bool) void {
            if (!self.options.show_search or self.search_bounds.empty()) return;
            self.depth = 1;
            self.resetHover();
            self.search.place(self.search_bounds, p, extend);
        }

        pub fn wheel(self: *Menu, p: ui.Point, lines: f32) void {
            var level = self.depth;
            while (level > 0) {
                level -= 1;
                const page = &self.pages[level];
                if (!page.bounds.contains(p)) continue;
                if (page.limit <= 0) return;
                self.resetHover();
                self.depth = level + 1;
                page.scroll = std.math.clamp(page.scroll + lines * self.options.row_height * 2.5, 0, page.limit);
                page.reveal = false;
                page.selected = null;
                self.keyboard_selection = false;
                self.pointer = ui.none;
                return;
            }
        }

        // Padding and disabled rows still belong to their page. In a narrow
        // window the inline page replaces its parent and has its own Back row.
        fn pageAt(self: *const Menu, p: ui.Point) usize {
            var i = self.depth;
            while (i > 0) {
                i -= 1;
                const page = &self.pages[i];
                if (page.inline_page or page.bounds.contains(p)) return i;
                // The narrow gap from the trigger to its popup is traversable
                // even at low pointer speeds and with motion disabled.
                if (i == 0 or page.bounds.empty()) continue;
                const anchor = self.pages[i - 1].anchor;
                if (p.y < anchor.y or p.y >= ui.bottom(anchor)) continue;
                if ((p.x >= ui.right(anchor) and p.x < page.bounds.x) or
                    (p.x >= ui.right(page.bounds) and p.x < anchor.x)) return i;
            }
            return 0;
        }

        /// Allow diagonal travel across a neighboring row only when this
        /// trajectory intersects the near edge of the actual child popup.
        fn towardChild(self: *const Menu, depth: usize, from: ui.Point, p: ui.Point) bool {
            const parent = self.pages[depth - 1].bounds;
            const child = self.pages[depth].bounds;
            if (child.empty() or !parent.contains(from)) return false;
            const edge = if (child.x >= ui.right(parent)) child.x else ui.right(child);
            const dx = p.x - from.x;
            if (dx * (edge - p.x) <= 0) return false;
            const y = p.y + (p.y - from.y) * (edge - p.x) / dx;
            return y >= child.y - 4 and y <= ui.bottom(child) + 4;
        }

        /// Timers belong to a row or a branch, not a screen coordinate.
        /// Keeping the pointer moving must never postpone an existing close.
        pub fn hover(self: *Menu, under: ?Hit, p: ui.Point, now: f32, instant: bool) void {
            if (!self.isOpen()) return;
            const from = self.pointer;
            const moved = !std.meta.eql(from, p);
            self.pointer = p;
            if (!moved and self.pending == null and self.closing == null) return;
            const hit = if (under != null and under.? == .row) under.?.row else null;
            const level = if (hit) |r| r.level else self.pageAt(p);
            if (level >= self.depth) return self.resetHover();
            const page = &self.pages[level];
            const row = if (hit != null and hit.?.index < page.items.len and !page.items[hit.?.index].disabled) hit else null;
            // Pointer motion outside the rows (including over the text field)
            // should not discard keyboard focus or a newly filtered result.
            if (self.keyboard_selection and row == null) return;
            self.keyboard_selection = false;
            const anchor = if (row) |r| self.depth > level + 1 and page.selected == r.index else false;
            const keep = level + 1 + @as(usize, @intFromBool(anchor));
            const opening = if (row) |r| !anchor and page.child_side != .replace and page.items[r.index].children.len != 0 else false;
            if (!opening) {
                self.pending = null;
            } else if (!std.meta.eql(self.pending, under)) {
                self.pending = under;
                self.pending_since = now;
            }
            if (keep < self.depth) {
                if (!instant and !std.meta.eql(p, ui.none)) {
                    const crossing = moved and self.towardChild(keep, from, p);
                    const deadline = now + (if (crossing) @as(f32, crossing_delay) else close_delay);
                    if (self.closing == null or self.closing.?.depth != keep) {
                        self.closing = .{ .depth = keep, .deadline = deadline };
                    } else if (moved) {
                        self.closing.?.deadline = @min(self.closing.?.deadline, deadline);
                    }
                    if (now < self.closing.?.deadline) return;
                }
                self.depth = keep;
            }
            self.closing = null;
            if (anchor) return;
            page.selected = if (row) |r| r.index else null;
            if (opening and (instant or now - self.pending_since >= open_delay))
                _ = self.enter(level, row.?.index, false);
        }

        pub fn Actions(comptime A: type) type {
            return struct {
                map: *const fn (Hit) A,
                /// Optional live state for a menu built from constant items.
                checks: []const Check = &.{},
            };
        }

        /// The host owns modal dismissal and can keep its title buttons live.
        /// Returns the root bounds. Only visible rows are registered as hits.
        pub fn paint(self: *Menu, canvas: anytype, origin: ui.Point, actions: Actions(@TypeOf(canvas).ActionType)) !ui.Rect {
            if (!self.isOpen() or canvas.clip.empty()) return .{};
            return view.paint(self, canvas, origin, actions);
        }
    };
}

test {
    _ = @import("test.zig");
}
