//! A single sliding backdrop per visible list. Rows retain their real hit
//! rectangles, including while the backdrop is moving between two of them.
const std = @import("std");
const layout = @import("../layout.zig");
const Draw = @import("../draw_list.zig");
const Rect = layout.Rect;
const Highlight = @This();

pub const Options = struct {
    /// Distinguishes lists produced by the same painter, e.g. submenu levels.
    id: usize = 0,
    radius: f32 = 4,
    color: ?Draw.Color = null,
    role: ?Draw.Appearance.Role = null,
    intensity: f32 = 1,
    /// Extend pointer tracking halfway into the gutters between rows.
    gap: f32 = 0,
};

const Key = struct { site: u64, id: usize, clip: Rect };
const Sample = struct { box: Rect, opacity: f32 };
const Track = struct {
    key: Key,
    from: Rect,
    to: Rect,
    moved: f32,
    opacity: f32,
    faded: f32,
    visible: bool = true,
    seen: bool = true,

    fn sample(t: Track, now: f32) Sample {
        const remaining = 1 - std.math.clamp((now - t.moved) / 0.135, 0, 1);
        const u = remaining * remaining * remaining;
        const fade = std.math.clamp((now - t.faded) / 0.090, 0, 1);
        const goal: f32 = if (t.visible) 1 else 0;
        return .{
            .box = .{
                .x = t.to.x + (t.from.x - t.to.x) * u,
                .y = t.to.y + (t.from.y - t.to.y) * u,
                .width = t.to.width + (t.from.width - t.to.width) * u,
                .height = t.to.height + (t.from.height - t.to.height) * u,
            },
            .opacity = t.opacity + (goal - t.opacity) * fade,
        };
    }
};

/// Owned by one Controls instance. Storage is proportional to currently
/// hovered or fading lists, independent of the number of files or results.
pub const State = struct {
    tracks: std.ArrayList(Track) = .empty,

    pub fn deinit(state: *State, allocator: std.mem.Allocator) void {
        state.tracks.deinit(allocator);
    }

    pub fn begin(state: *State) void {
        var i = state.tracks.items.len;
        while (i > 0) {
            i -= 1;
            const entry = &state.tracks.items[i];
            if (!entry.seen) {
                _ = state.tracks.swapRemove(i);
            } else entry.seen = false;
        }
    }

    fn update(state: *State, allocator: std.mem.Allocator, key: Key, target: ?Rect, now: f32) !?Sample {
        for (state.tracks.items) |*t| {
            if (!std.meta.eql(t.key, key)) continue;
            if (now < t.moved or now < t.faded) break;
            const at = t.sample(now);
            if (!t.visible and at.opacity <= 0.001) break;
            t.seen = true;
            if (target) |dest| {
                if (!std.meta.eql(t.to, dest)) {
                    // Retarget from the interpolated position, even when the
                    // mouse crosses several rows in a single frame.
                    t.from = at.box;
                    t.to = dest;
                    t.moved = now;
                }
            }
            if (t.visible != (target != null)) {
                t.opacity = at.opacity;
                t.faded = now;
                t.visible = target != null;
            }
            return at;
        }
        const box = target orelse return null;
        // Allow the persistent selection and simultaneous fading/hovering
        // lists to coexist without growing the buffer mid-animation.
        if (state.tracks.capacity == 0) state.tracks.ensureTotalCapacityPrecise(allocator, 8) catch {};
        try state.tracks.append(allocator, .{
            .key = key,
            .from = box,
            .to = box,
            .moved = now,
            .opacity = 0.48,
            .faded = now,
        });
        return .{ .box = box, .opacity = 0.48 };
    }
};

state: *State,
allocator: std.mem.Allocator,
list: *Draw.List,
view: Draw.Appearance,
key: Key,
options: Options,
pointer: layout.Point,
now: f32,
scale: f32,
instant: bool,
start: usize,
target: ?Rect = null,
sheen: bool = false,
menu_state: Draw.Appearance.State = .{},

pub fn init(canvas: anytype, comptime site: std.builtin.SourceLocation, options: Options) Highlight {
    const controls = canvas.controls;
    return .{
        .state = &controls.highlights,
        .allocator = controls.allocator,
        .list = canvas.list,
        .view = canvas.appearance(),
        .key = .{ .site = comptime std.hash.Wyhash.hash(site.line, site.file), .id = options.id, .clip = canvas.clip },
        .options = options,
        .pointer = if (canvas.interactive and canvas.list_hover) controls.pointer else .{ .x = -std.math.inf(f32), .y = -std.math.inf(f32) },
        .now = canvas.time,
        .scale = canvas.scale,
        .instant = controls.reduce_motion or !canvas.interactive,
        .start = canvas.list.commands.items.len,
    };
}

/// Use for ordinary rows, including rows with nested buttons or checkboxes.
pub fn track(self: *Highlight, row: Rect) void {
    if (self.over(row)) self.follow(row);
}

pub fn over(self: *const Highlight, row: Rect) bool {
    return self.key.clip.contains(self.pointer) and row.inset(-self.options.gap * 0.5).contains(self.pointer);
}

/// Move a persistent selection independently of hover. The caller paints
/// the thumb with its own material, and only the geometry is interpolated.
pub fn slide(self: Highlight, destination: Rect) !Rect {
    if (self.instant or self.key.clip.empty()) return destination;
    const sample = try self.state.update(self.allocator, self.key, destination, self.now);
    return if (sample) |at| at.box else destination;
}

/// Menus have their own pointer, keyboard and submenu selection policy.
pub fn follow(self: *Highlight, row: Rect) void {
    if (!row.intersect(self.key.clip).empty()) self.target = row;
}

/// Place static row backgrounds below the one animated highlight. The
/// actual checkmark stays with the chosen value while focus travels.
pub fn menuItem(self: *Highlight, row: Rect, selected: bool, hot: bool, disabled: bool) !Draw.Appearance.Style {
    return self.menuItemState(row, .{ .selected = selected, .hovered = hot, .disabled = disabled });
}

pub fn menuItemState(self: *Highlight, row: Rect, state: Draw.Appearance.State) !Draw.Appearance.Style {
    self.options.role = .menu_item;
    const base = self.view.resolve(.menu_item, .{ .selected = state.selected, .disabled = state.disabled });
    if (base.background[3] > 0.001)
        try self.insert(row, base.background, base.corner(self.options.radius), 1, base, .seat);
    if (!state.hovered or state.disabled) return base;
    self.menu_state = state;
    self.follow(row);
    return self.view.resolve(.menu_item, state);
}

const Layer = enum { seat, highlight };

fn insert(self: *Highlight, box: Rect, color: Draw.Color, radius: f32, opacity: f32, value: Draw.Appearance.Style, layer: Layer) !void {
    if (box.intersect(self.key.clip).empty()) return;
    var tint = color;
    tint[3] *= opacity;
    try self.list.commands.insert(self.list.allocator, self.start, .{
        .bounds = box,
        .clip = self.key.clip,
        .paint = .{
            .rectangle = .{
                .color = tint,
                .radius = radius,
                .material = if (self.sheen) .flat else value.material,
                .intensity = value.intensity,
                .light_response = value.light_response,
                // A checked value sits in a shallow recess. Only the bright
                // travelling cap receives the press, never the row underneath.
                .detail = if (self.options.role == .menu_item and value.material == .matte_control)
                    (if (layer == .seat) .{ -1, 0, 0, 0 } else .{ 0.87, self.menu_state.pressAmount(), 1, 0 })
                else
                    .{ 0.42, 0, 1, 0 },
            },
        },
    });
    self.start += 1;
}

/// Opaque switches would hide a backdrop. Let the same sliding region
/// catch a little light across their faces without obscuring the legends.
pub fn paintSheen(self: *Highlight) !void {
    self.start = self.list.commands.items.len;
    self.sheen = true;
    self.options.color = .{ 1, 1, 1, if (self.list.theme == .light) 0.075 else 0.028 };
    try self.paint();
}

/// Insert the backdrop behind the list's content after discovering the
/// target. This works in either direction without a second row layout pass.
pub fn paint(self: *Highlight) !void {
    const at = if (self.instant)
        Sample{ .box = self.target orelse return, .opacity = 1 }
    else
        (try self.state.update(self.allocator, self.key, self.target, self.now)) orelse return;
    const opacity = at.opacity * self.options.intensity;
    var state = self.menu_state;
    state.hovered = true;
    const value = self.view.resolve(self.options.role orelse .list_item, state);
    const radius = value.corner(self.options.radius);
    if (self.options.color) |color| {
        try self.insert(at.box, color, radius, opacity, value, .highlight);
    } else if (self.options.role == null and self.list.theme == .light) {
        // A thin neutral edge keeps the white surface visible on pale lists.
        try self.insert(at.box, value.border, radius, opacity, value, .highlight);
        try self.insert(at.box.inset(1 / self.scale), value.background, @max(0, radius - 1 / self.scale), opacity, value, .highlight);
    } else {
        try self.insert(at.box, value.background, radius, opacity, value, .highlight);
    }
}
