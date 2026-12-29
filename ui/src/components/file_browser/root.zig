//! Stateful directory tree and grid/list. No filesystem, editor or window
//! is retained. Copying this value creates an independent navigation history.
const std = @import("std");
const ui = @import("../controls.zig");
const columns = @import("../../columns.zig");
const data = @import("source.zig");
const drawing = @import("paint.zig");
const Browser = @This();
pub const Entry = data.Entry;
pub const SourceFor = data.SourceFor;
pub const Source = SourceFor(Entry);
pub const Local = @import("local.zig");
pub const FileIcon = drawing.FileIcon;
pub const Options = drawing.Options;
pub const Tool = drawing.Tool;
pub const Navigation = enum { back, forward, up, home, view, filter };
pub const Action = union(enum) {
    navigate: Navigation,
    select: usize,
    folder: ?usize,
    crumb: ?usize,
    scroll_path: enum { earlier, later },
    toggle: usize,
    remove_root: usize,
    divider,
    scroll,

    pub fn focusable(self: Action) bool {
        return self != .divider and self != .scroll;
    }
};
pub fn identity(action: Action) Action {
    return action;
}

dir: ?usize = null,
selected: ?usize = null,
multi_select: bool = false,
history: [48]?usize = @splat(null),
history_count: usize = 1,
history_position: usize = 0,
grid: bool = true,
thumbnail_percent: u8 = 100,
zoom_delta: f32 = 0,
first: usize = 0,
tree_first: usize = 0,
tree_follow: bool = false,
path_bounds: ui.Rect = .{},
path_offset: usize = 0,
path_max: usize = 0,
tree_width: f32 = 171,
tree: ui.Rect = .{},
view: ui.Rect = .{},
columns_per_row: usize = 1,
visible_rows: usize = 1,
total: usize = 0,
filtering: bool = false,
/// Hosts can share their text-search policy with the browser. File identity
/// and navigation always follow the source's original paths.
filter_name: ?*const fn (name: []const u8, query: []const u8) bool = null,
query: [180]u8 = undefined,
len: usize = 0,
focused: bool = false,
reveal: bool = false,
track: ui.Rect = .{},
thumb: ui.Rect = .{},
filter_rect: ui.Rect = .{},

/// The optional selection belongs to the host's view. A copied browser
/// retains no pointers to another view's allocations.
pub const Selection = struct {
    ids: std.ArrayList(usize) = .empty,
    anchor: usize = 0,
    revision: u64 = 0,

    pub fn deinit(self: *Selection, a: std.mem.Allocator) void {
        self.ids.deinit(a);
    }

    fn lowerBound(self: *const Selection, id: usize) usize {
        var lo: usize = 0;
        var hi = self.ids.items.len;
        while (lo < hi) {
            const mid = lo + (hi - lo) / 2;
            if (self.ids.items[mid] < id) lo = mid + 1 else hi = mid;
        }
        return lo;
    }

    pub fn contains(self: *const Selection, id: usize) bool {
        const i = self.lowerBound(id);
        return i < self.ids.items.len and self.ids.items[i] == id;
    }

    pub fn extend(self: *Selection, a: std.mem.Allocator, view: *Browser, items: anytype, id: usize, range: bool) !void {
        if (id >= items.len) return;
        if (!view.multi_select) {
            self.ids.clearRetainingCapacity();
            self.anchor = view.selected orelse id;
            if (view.selected) |old| try self.ids.append(a, old);
        }
        if (range) {
            const first = @min(id, self.anchor);
            const last = @max(id, self.anchor);
            var cursor = data.Range.init(items, view.dir, view.len != 0);
            var next: std.ArrayList(usize) = .empty;
            errdefer next.deinit(a);
            while (cursor.next(items)) |i| {
                if (i > last) break;
                if (i >= first and view.matches(&items[i])) try next.append(a, i);
            }
            self.ids.deinit(a);
            self.ids = next;
        } else {
            const pos = self.lowerBound(id);
            if (pos < self.ids.items.len and self.ids.items[pos] == id) {
                _ = self.ids.orderedRemove(pos);
            } else try self.ids.insert(a, pos, id);
            self.anchor = id;
        }
        view.selected = if (self.contains(id)) id else self.ids.getLastOrNull();
        view.multi_select = view.selected != null;
        view.focused = true;
        view.filtering = false;
        self.revision +%= 1;
    }
};

pub fn rootIndex(self: *const Browser, items: anytype) ?usize {
    const id = self.selected orelse self.dir orelse return null;
    return if (id < items.len) items[id].root_id else null;
}

pub fn directory(self: *const Browser, items: anytype, fallback: []const u8) []const u8 {
    if (self.dir) |id| if (id < items.len) return items[id].path;
    return fallback;
}

pub fn locate(self: *Browser, items: anytype, id: usize) void {
    if (id >= items.len) return;
    data.reveal(items, id);
    self.enter(items[id].parent);
    self.selected = id;
    self.reveal = true;
}

/// Call when the host replaces an index. Row IDs belong to that index.
pub fn reset(self: *Browser) void {
    self.* = .{ .grid = self.grid, .tree_width = self.tree_width, .thumbnail_percent = self.thumbnail_percent };
}
pub fn enter(self: *Browser, dir: ?usize) void {
    if (self.dir != dir) {
        if (self.history_position + 1 == self.history.len) {
            std.mem.copyForwards(?usize, self.history[0 .. self.history.len - 1], self.history[1..]);
            self.history_position -= 1;
        }
        self.history_position += 1;
        self.history[self.history_position] = dir;
        self.history_count = self.history_position + 1;
    }
    self.set(dir);
}
fn set(self: *Browser, dir: ?usize) void {
    self.multi_select = false;
    self.dir = dir;
    self.zoom_delta = 0;
    self.path_offset = 0;
    self.tree_follow = true;
    self.selected = null;
    self.first = 0;
    self.len = 0;
    self.filtering = false;
}
pub fn navigate(self: *Browser, items: anytype, cmd: Navigation) void {
    self.focused = true;
    switch (cmd) {
        .back, .forward => {
            if (cmd == .back) self.history_position -|= 1 else self.history_position = @min(self.history_count - 1, self.history_position + 1);
            self.set(self.history[self.history_position]);
        },
        .up => if (self.dir) |i| self.enter(if (i < items.len) items[i].parent else null),
        .home => self.enter(null),
        .view => {
            self.grid = !self.grid;
            self.zoom_delta = 0;
            self.first = 0;
            self.reveal = true;
        },
        .filter => {
            self.filtering = true;
            self.focused = true;
        },
    }
}
pub fn append(self: *Browser, bytes: []const u8) void {
    self.multi_select = false;
    if (bytes.len > self.query.len - self.len or !std.unicode.utf8ValidateSlice(bytes) or std.mem.findAny(u8, bytes, "\x00\r\n") != null) return;
    @memcpy(self.query[self.len..][0..bytes.len], bytes);
    self.len += bytes.len;
    self.first = 0;
    self.selected = null;
}
pub fn backspace(self: *Browser) void {
    self.multi_select = false;
    self.len = columns.prev(self.query[0..self.len], self.len);
    self.first = 0;
    self.selected = null;
}
pub fn matches(self: *const Browser, e: anytype) bool {
    if (self.len == 0) return e.parent == self.dir;
    const name = std.fs.path.basename(e.path);
    const query = self.query[0..self.len];
    if (self.filter_name) |filter| return filter(name, query);
    return std.ascii.findIgnoreCase(name, query) != null;
}
pub fn step(self: *Browser, items: anytype, offset: isize) void {
    self.multi_select = false;
    var chosen: usize = 0;
    var n: usize = 0;
    const range = data.Range.init(items, self.dir, self.len != 0);
    var walker = range;
    while (walker.next(items)) |i| {
        const e = &items[i];
        if (!self.matches(e)) continue;
        if (i == self.selected) chosen = n;
        n += 1;
    }
    if (n == 0) {
        self.selected = null;
        return;
    }
    const at: usize = if (self.selected == null) 0 else @intCast(std.math.clamp(@as(isize, @intCast(chosen)) + offset, 0, @as(isize, @intCast(n - 1))));
    n = 0;
    walker = range;
    while (walker.next(items)) |i| {
        const e = &items[i];
        if (!self.matches(e)) continue;
        if (n == at) {
            self.selected = i;
            self.reveal = true;
            break;
        }
        n += 1;
    }
}
pub fn maxScroll(self: *const Browser) usize {
    return (self.total + self.columns_per_row - 1) / self.columns_per_row -| self.visible_rows;
}
pub fn scrollTo(self: *Browser, y: f32, offset: f32) void {
    const ratio = std.math.clamp((y - self.track.y - offset) / @max(1, self.track.height - self.thumb.height), 0, 1);
    self.first = ui.index(@round(ratio * ui.f(self.maxScroll())));
}

/// Open folders internally. Returning a file ID asks the host to open it.
/// Root removal and custom toolbar commands always belong to the host.
pub fn activate(self: *Browser, items: anytype, action: Action, double: bool) ?usize {
    self.focused = true;
    self.filtering = false;
    switch (action) {
        .navigate => |cmd| self.navigate(items, cmd),
        .select => |i| {
            if (i >= items.len) return null;
            self.multi_select = false;
            self.selected = i;
            if (double) {
                if (!items[i].folder) return i;
                data.reveal(items, i);
                self.enter(i);
                items[i].expanded = true;
            }
        },
        .folder, .crumb => |id| {
            if (id) |i| {
                if (i >= items.len or !items[i].folder) return null;
                data.reveal(items, i);
                items[i].expanded = true;
            }
            self.enter(id);
        },
        .scroll_path => |direction| self.path_offset = if (direction == .earlier) @min(self.path_max, self.path_offset +| 1) else self.path_offset -| 1,
        .toggle => |i| {
            if (i < items.len and items[i].folder) items[i].expanded = !items[i].expanded;
        },
        .divider, .scroll, .remove_root => {},
    }
    return null;
}

pub const Key = enum { left, right, up, down, home, end, page_up, page_down, backspace, enter, escape };
pub fn keyCode(code: u16) ?Key {
    return @import("../keys.zig").keyCode(Key, code);
}
pub fn key(self: *Browser, items: anytype, code: Key) ?usize {
    const across: isize = @intCast(self.columns_per_row);
    const page = across * @as(isize, @intCast(self.visible_rows));
    switch (code) {
        .enter => {
            if (self.filtering and self.selected == null) self.step(items, 0);
            const i = self.selected orelse return null;
            return self.activate(items, .{ .select = i }, true);
        },
        .escape => {
            self.len = 0;
            self.filtering = false;
            self.focused = false;
            self.selected = null;
            self.first = 0;
        },
        .backspace => if (self.filtering) self.backspace() else self.navigate(items, .up),
        .home, .end => {
            self.selected = null;
            self.step(items, 0);
            if (code == .end) self.step(items, @intCast(items.len));
        },
        .left => self.step(items, -1),
        .right => self.step(items, 1),
        .up => self.step(items, if (self.filtering) -1 else -across),
        .down => self.step(items, if (self.filtering) 1 else across),
        .page_up => self.step(items, -page),
        .page_down => self.step(items, page),
    }
    return null;
}

pub const min_thumbnail_percent = 60;
pub const max_thumbnail_percent = 200;

/// Keep input, keyboard navigation and painting on the same cell geometry.
pub const Cells = struct {
    grid: bool,
    cols: usize,
    rows: usize,
    width: f32,
    height: f32,
    scale: f32,
};

pub fn cells(self: *const Browser, b: ui.Rect) Cells {
    const grid = self.grid and b.height >= 85 and b.width >= 64;
    const scale = ui.f(std.math.clamp(self.thumbnail_percent, min_thumbnail_percent, max_thumbnail_percent)) / 100;
    // Scale the default tile first, then decide how many fit. Dividing the
    // entire row between columns would make adjacent wheel steps look identical
    // in a shallow dock where both the row height and column count stay fixed.
    const usable = @max(1, b.width - 10);
    const base = std.math.clamp(@floor(usable / @max(1, @floor(usable / 99))), 99, 126);
    const width = if (grid) @min(usable, @round(base * scale)) else @max(0, b.width - 8);
    const cols = if (grid) @max(1, ui.index(usable / width)) else 1;
    // The filename and type keep the UI font size at every zoom level.
    const height = if (grid) @min(@round(46 + 81 * scale), @max(87, b.height - 7)) else 25;
    return .{
        .grid = grid,
        .cols = cols,
        .rows = @max(1, ui.index((b.height - 4) / height)),
        .width = width,
        .height = height,
        .scale = scale,
    };
}

/// Positive wheel detents scroll down. Ctrl over the grid zooms around the
/// pointed item, including when the column count changes. A touchpad may send
/// fractions of a detent, which do not move the grid until a step completes.
pub fn wheelWithControl(self: *Browser, p: ui.Point, delta: f32, control: bool) void {
    const before = self.cells(self.view);
    if (!control or !before.grid or !self.view.contains(p) or self.track.contains(p)) return self.wheel(p, delta);
    if (!std.math.isFinite(delta) or delta == 0) return;
    if (self.zoom_delta * delta < 0) self.zoom_delta = 0;
    self.zoom_delta += delta;
    // High-resolution wheels can send 120 one-unit events for a single notch.
    // Round off their conversion error before taking the whole detents.
    const nearest = @round(self.zoom_delta);
    if (@abs(self.zoom_delta - nearest) < 0.00001) self.zoom_delta = nearest;
    const steps = @trunc(self.zoom_delta);
    if (steps == 0) return;
    self.zoom_delta -= steps;
    const percent: u8 = @intFromFloat(std.math.clamp(ui.f(self.thumbnail_percent) - steps * 10, min_thumbnail_percent, max_thumbnail_percent));
    if (percent == self.thumbnail_percent) return;
    const y = @max(0, p.y - self.view.y - 5);
    const x = @max(0, p.x - self.view.x - 6);
    const column = @min(before.cols - 1, ui.index(x / @max(1, before.width)));
    const row = self.first +| ui.index(y / before.height);
    const anchor = @min(self.total -| 1, row *| before.cols +| column);
    self.thumbnail_percent = percent;
    const after = self.cells(self.view);
    self.columns_per_row = after.cols;
    self.visible_rows = after.rows;
    // Avoid leaving the anchor in a sliver of the last partially visible row.
    const target_row = @min(after.rows - 1, ui.index(y / after.height));
    self.first = @min(self.maxScroll(), anchor / after.cols -| target_row);
    self.reveal = false;
}

/// Logical wheel detents. Positive means scroll down.
pub fn wheel(self: *Browser, p: ui.Point, delta: f32) void {
    self.zoom_delta = 0;
    if (delta == 0) return;
    if (self.path_bounds.contains(p)) {
        self.path_offset = if (delta < 0) @min(self.path_max, self.path_offset +| 1) else self.path_offset -| 1;
        return;
    }
    const tree = self.tree.contains(p);
    const first = if (tree) &self.tree_first else &self.first;
    const n = @max(1, ui.index(@abs(delta) * (if (tree or self.columns_per_row == 1) @as(f32, 3) else 1)));
    if (delta < 0) first.* -|= n else first.* +|= n;
}

/// Return the grab offset to pass to drag for the duration of this gesture.
pub fn press(self: *Browser, action: Action, p: ui.Point) f32 {
    if (action == .divider) return self.tree.width;
    if (action != .scroll) return 0;
    const offset = if (self.thumb.contains(p)) p.y - self.thumb.y else self.thumb.height * 0.5;
    self.scrollTo(p.y, offset);
    return offset;
}
pub fn drag(self: *Browser, action: Action, initial: f32, origin: ui.Point, p: ui.Point) void {
    switch (action) {
        .divider => self.tree_width = std.math.clamp(initial + p.x - origin.x, 118, 340),
        .scroll => self.scrollTo(p.y, initial),
        else => {},
    }
}

pub fn paint(self: *Browser, canvas: anytype, bounds: ui.Rect, source: anytype, options: Options(@TypeOf(canvas).ActionType, @TypeOf(source).Item)) !void {
    if (self.dir) |i| if (i >= source.items.len or !source.items[i].folder) self.reset();
    if (self.selected) |i| if (i >= source.items.len) {
        self.selected = null;
    };
    if (self.selected == null) self.multi_select = false;
    try drawing.paint(self, canvas, bounds, source, options);
}
