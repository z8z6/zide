const std = @import("std");
const layout = @import("../layout.zig");
const draw = @import("../draw_list.zig");
const widget = @import("widget.zig");
const ui = @import("controls.zig");

const Context = @This();
pub const Id = widget.Id;
pub const Key = @import("keys.zig").Key;
pub const KeyEvent = struct { code: Key, action: enum { press, repeat, release } = .press, shift: bool = false, shortcut: bool = false };
pub const PointerButton = struct { position: layout.Point, pressed: bool, shift: bool = false };

pub const Event = union(enum) {
    pointer_move: layout.Point,
    pointer_button: PointerButton,
    wheel: i16,
    pointer_leave,
    capture_lost,
    focus_lost,
    key: KeyEvent,
};

pub const Result = struct {
    activated: ?Id = null,
    changed: ?Id = null,
    committed: ?Id = null,
    redraw: bool = false,
};

const Interaction = struct {
    focus: ?Id = null,
    hover: ?Id = null,
    capture: ?Id = null,
    gesture: @import("slider.zig").Gesture = .{},
    armed_key: ?Key = null,
    expanded: ?Id = null,
    menu_press: ?usize = null,
    clear_press: bool = false,
    pointer: layout.Point = ui.none,
};

allocator: std.mem.Allocator,
nodes: std.ArrayList(widget.Node),
sheet: draw.Appearance.Sheet = .{},
interaction: Interaction = .{},
travel: @import("state.zig").Travel(Id) = .{},
paint_storage: std.heap.ArenaAllocator.State = .{},

pub const root: Id = @fromBackingInt(@intCast(0));

pub fn init(allocator: std.mem.Allocator, panel: widget.Panel) !Context {
    var nodes: std.ArrayList(widget.Node) = .empty;
    try nodes.append(allocator, .{ .kind = .{ .panel = panel }, .length = .fill });
    return .{ .allocator = allocator, .nodes = nodes };
}

pub fn deinit(self: *Context) void {
    self.sheet.deinit(self.allocator);
    for (self.nodes.items) |*item| if (item.kind.textField()) |field| field.deinit(self.allocator);
    self.nodes.deinit(self.allocator);
    self.paint_storage.promote(self.allocator).deinit();
}

/// Labels and option slices are borrowed. On success the tree takes ownership
/// of a text field's buffer and releases it with the context allocator.
pub fn append(self: *Context, parent: Id, length: layout.Length, kind: widget.Kind) !Id {
    std.debug.assert(self.node(parent).kind == .panel);
    const id: Id = @fromBackingInt(@intCast(self.nodes.items.len));
    try self.nodes.append(self.allocator, .{ .kind = kind, .length = length });
    const container = self.node(parent);
    if (container.last_child) |last| {
        self.node(last).next_sibling = id;
    } else {
        container.first_child = id;
    }
    container.last_child = id;
    return id;
}

pub fn setLabel(self: *Context, id: Id, value: []const u8) void {
    self.node(id).kind.label.value = value;
}

pub fn setStyle(self: *Context, id: Id, style: widget.Style) void {
    self.node(id).style = style;
}

pub fn widgetKind(self: *Context, id: Id) std.meta.Tag(widget.Kind) {
    return std.meta.activeTag(self.node(id).kind);
}

pub fn arrange(self: *Context, bounds: layout.Rect) void {
    self.arrangeClipped(bounds, bounds);
}

pub fn arrangeClipped(self: *Context, bounds: layout.Rect, viewport: layout.Rect) void {
    self.arrangeNode(root, bounds, viewport, false);
    const state = &self.interaction;
    if (state.focus) |id| if (!self.enabled(id)) self.focus(null);
    if (state.hover) |id| if (!self.enabled(id)) {
        state.hover = null;
    };
    if (state.capture) |id| if (!self.enabled(id)) {
        state.capture = null;
    };
    if (state.expanded) |id| {
        const item = self.node(id);
        const choice = &item.kind.select;
        const highlight = choice.highlight;
        choice.open(item.bounds, viewport);
        choice.highlight = @min(highlight, choice.items.len -| 1);
        choice.reveal();
    }
}

fn arrangeNode(self: *Context, id: Id, bounds: layout.Rect, parent_clip: layout.Rect, parent_disabled: bool) void {
    const item = self.node(id);
    item.bounds = bounds;
    item.inert = parent_disabled or item.disabled or item.hidden;
    item.clip = bounds.intersect(parent_clip);
    if (item.kind != .panel) return;

    const panel = item.kind.panel;
    const axis = item.style.direction orelse panel.axis;
    var fixed_length: f32 = 0;
    var fill_count: usize = 0;
    var child_count: usize = 0;
    var child = item.first_child;
    while (child) |child_id| : (child = self.node(child_id).next_sibling) {
        if (self.node(child_id).hidden) continue;
        child_count += 1;
        switch (self.node(child_id).mainLength(axis)) {
            .fixed => |value| fixed_length += value,
            .fill => fill_count += 1,
        }
    }
    const inner = bounds.inset(item.style.padding orelse panel.padding);
    var stack = layout.Stack.init(axis, inner, item.style.gap orelse panel.gap, fixed_length, fill_count, child_count);
    child = item.first_child;
    while (child) |child_id| : (child = self.node(child_id).next_sibling) {
        const child_node = self.node(child_id);
        if (child_node.hidden) {
            self.arrangeNode(child_id, .{}, .{}, true);
            continue;
        }
        const slot = stack.place(child_node.mainLength(axis));
        self.arrangeNode(child_id, child_node.childBounds(axis, slot), item.clip, item.inert);
    }
}

/// The draw list borrows transient strings until the next build or deinit.
/// For embedding into a parent surface use paint(), which keeps that surface's
/// font metrics, DPI, pointer and scratch allocator and does not clear it.
pub fn buildDrawList(self: *Context, list: *draw.List) !void {
    list.clear();
    var scratch = self.paint_storage.promote(self.allocator);
    defer self.paint_storage = scratch.state;
    _ = scratch.reset(.retain_capacity);
    const Kit = ui.Toolkit(Id);
    var controls = Kit.Controls{ .allocator = self.allocator, .pointer = self.interaction.pointer, .reduce_motion = true };
    defer controls.deinit();
    try self.paint(Kit.Canvas{
        .list = list,
        .controls = &controls,
        .scratch = scratch.allocator(),
        .clip = self.node(root).clip,
        .scale = 1,
        .time = 0,
        .interactive = false,
    });
}

pub fn paint(self: *Context, canvas: anytype) !void {
    const previous = canvas.list.sheet;
    if (self.sheet.active) canvas.list.sheet = &self.sheet;
    defer canvas.list.sheet = previous;
    const state = self.interaction;
    const held = if (state.armed_key != null) state.focus else if (state.hover == state.capture) state.capture else null;
    self.travel.update(held, canvas.time, canvas.controls.reduce_motion);
    // Draw menus above later siblings and outside the control's clip, but
    // with the same inherited text properties as their trigger.
    var popup: ?@TypeOf(canvas) = null;
    try self.paintNode(root, canvas, &popup);
    if (popup) |styled| try self.node(state.expanded.?).kind.select.paintMenuPressed(styled.clipped(self.node(root).clip), state.menu_press);
}

fn paintNode(self: *Context, id: Id, canvas: anytype, popup: *?@TypeOf(canvas)) !void {
    const item = self.node(id);
    if (item.clip.empty() or item.hidden) return;
    const state = self.interaction;
    const styled = item.style.scope(canvas);
    if (state.expanded == id) popup.* = styled;
    try item.paint(styled, .{
        .pointer = state.pointer,
        .focused = state.focus == id,
        .hovered = state.hover == id,
        .pressed = (state.capture == id and state.hover == id) or (state.focus == id and state.armed_key != null),
        .depression = self.travel.amount(id, canvas.time),
        .disabled = item.inert,
        .invalid = item.invalid,
    }, state.expanded == id);
    var child = item.first_child;
    while (child) |child_id| : (child = self.node(child_id).next_sibling) try self.paintNode(child_id, styled, popup);
}

pub fn hasCapture(self: *const Context) bool {
    return self.interaction.capture != null;
}

pub fn menuOpen(self: *const Context) bool {
    return self.interaction.expanded != null;
}

pub fn hovered(self: *const Context) ?Id {
    return self.interaction.hover;
}

pub fn focused(self: *const Context) ?Id {
    return self.interaction.focus;
}

pub fn focus(self: *Context, id: ?Id) void {
    if (id) |target| if (!self.enabled(target)) return;
    self.interaction.focus = id;
    self.interaction.armed_key = null;
    self.interaction.expanded = null;
    self.interaction.menu_press = null;
}

pub fn focusedInput(self: *Context) ?*@import("text_field.zig") {
    const id = self.focused() orelse return null;
    if (!self.enabled(id)) return null;
    return self.node(id).kind.textField();
}

/// Text input is independent of physical key events (including IME commits).
pub fn typeText(self: *Context, utf8: []const u8) !Result {
    const input = self.focusedInput() orelse return .{};
    if (!try input.typeText(self.allocator, utf8)) return .{};
    return .{ .changed = self.focused(), .redraw = true };
}

pub fn dispatch(self: *Context, event: Event) Result {
    const before = self.interaction;
    const state = &self.interaction;
    var result: Result = .{};
    switch (event) {
        .pointer_move => |p| {
            state.pointer = p;
            state.hover = self.hitTest(root, p);
            if (state.expanded) |id| {
                const menu = &self.node(id).kind.select;
                if (menu.highlightedAt(p)) |i| menu.highlight = i;
            } else if (state.capture) |id| self.drag(id, p, &result);
        },
        .pointer_leave => {
            state.pointer = ui.none;
            state.hover = null;
        },
        .capture_lost => {
            state.capture = null;
            state.menu_press = null;
        },
        .focus_lost => state.* = .{},
        .pointer_button => |button| self.pointerButton(button, &result),
        .key => |key| self.keyEvent(key, &result),
        .wheel => |delta| if (state.expanded) |id| {
            const choice = &self.node(id).kind.select;
            choice.highlight = if (delta > 0) choice.highlight -| 1 else @min(choice.highlight + 1, choice.items.len -| 1);
            choice.reveal();
            result.redraw = true;
        },
    }
    result.redraw = result.redraw or !std.meta.eql(before, state.*) or result.changed != null or result.activated != null;
    return result;
}

fn drag(self: *Context, id: Id, point: layout.Point, result: *Result) void {
    const item = self.node(id);
    if (!self.enabled(id)) return;
    switch (item.kind) {
        inline .slider, .fader, .knob => |*slider| if (slider.dragFrom(item.bounds, point, self.interaction.gesture)) {
            result.changed = id;
        },
        .search => |*search| if (!self.interaction.clear_press) {
            search.place(item.bounds, point, true);
            result.redraw = true;
        },
        .input => |*field| {
            field.place(point.x - item.bounds.x, true);
            result.redraw = true;
        },
        else => {},
    }
}

fn pointerButton(self: *Context, button: PointerButton, result: *Result) void {
    const state = &self.interaction;
    const p = button.position;
    state.pointer = p;
    const hit = self.hitTest(root, p);
    state.hover = hit;
    if (state.expanded) |id| {
        const menu = &self.node(id).kind.select;
        const option = menu.highlightedAt(p);
        if (button.pressed) {
            state.menu_press = option;
            state.capture = if (option != null) id else null;
            if (option == null) state.expanded = null;
        } else {
            if (option != null and option == state.menu_press and menu.choose(option.?)) result.changed = id;
            state.capture = null;
            state.expanded = null;
            state.menu_press = null;
        }
        return;
    }
    if (button.pressed) {
        self.focus(hit);
        state.clear_press = false;
        state.capture = hit;
        const id = hit orelse return;
        const item = self.node(id);
        // A linked caption can focus a field. Starting a drag on the caption
        // must not move the caret or snap a slider to its minimum.
        if (!item.bounds.contains(p) and item.kind != .toggle and item.kind != .checkbox) {
            state.capture = null;
            return;
        }
        if (item.kind == .input) {
            item.kind.input.place(p.x - item.bounds.x, button.shift);
            result.redraw = true;
        } else if (item.kind == .search) {
            const search = &item.kind.search;
            state.clear_press = search.clearBounds(item.bounds).contains(p);
            if (!state.clear_press) search.place(item.bounds, p, button.shift);
            result.redraw = true;
        } else switch (item.kind) {
            inline .slider, .fader, .knob => |slider| {
                state.gesture = slider.begin(item.bounds, p, button.shift);
                if (item.kind != .knob) self.drag(id, p, result);
            },
            else => {},
        }
        return;
    }
    const id = state.capture orelse return;
    state.capture = null;
    if (!self.enabled(id)) return;
    if (self.node(id).kind == .search and state.clear_press) {
        state.clear_press = false;
        const search = &self.node(id).kind.search;
        if (hit == id and search.clearBounds(self.node(id).bounds).contains(p) and search.clear()) result.changed = id;
        return;
    }
    const kind = &self.node(id).kind;
    if (kind.* == .slider or kind.* == .fader or kind.* == .knob) {
        self.drag(id, p, result);
        result.committed = id;
    } else if (hit == id) self.activate(id, p, result);
}

fn activate(self: *Context, id: Id, p: ?layout.Point, result: *Result) void {
    const item = self.node(id);
    switch (item.kind) {
        .button, .action => result.activated = id,
        .input, .search => if (p == null) {
            result.committed = id;
        },
        .checkbox, .toggle => |*toggle| {
            toggle.flip();
            result.changed = id;
        },
        .radio, .segments => |*choice| {
            const track = if (item.kind == .segments) item.bounds.inset(2) else item.bounds;
            const i = if (p) |point| choice.at(track, point) orelse return else if (choice.selected >= choice.items.len - 1) 0 else choice.selected + 1;
            if (choice.choose(i)) result.changed = id;
        },
        .select => |*choice| {
            choice.open(item.bounds, self.node(root).clip);
            self.interaction.expanded = id;
        },
        else => {},
    }
}

fn keyEvent(self: *Context, key: KeyEvent, result: *Result) void {
    const state = &self.interaction;
    if (state.capture != null) return;
    if (key.code == .tab and key.action == .press and !key.shortcut) {
        self.focus(self.nextFocus(key.shift));
        return;
    }
    const id = state.focus orelse return;
    if (!self.enabled(id)) return;
    const item = self.node(id);
    if (key.action == .release) {
        if (state.armed_key == key.code) {
            state.armed_key = null;
            if (!key.shortcut) self.activate(id, null, result);
        }
        return;
    }
    if (key.shortcut and key.code != .select_all) return;
    if (state.expanded != null) {
        const menu = &item.kind.select;
        switch (key.code) {
            .escape => state.expanded = null,
            .enter, .space => {
                if (menu.choose(menu.highlight)) result.changed = id;
                state.expanded = null;
            },
            .up, .down, .home, .end, .page_down, .page_up => {
                menu.highlight = nextIndex(menu.highlight, menu.items.len, key.code);
                menu.reveal();
            },
            else => return,
        }
        result.redraw = true;
        return;
    }
    if (item.kind.textField()) |input| {
        if (item.kind == .search and key.code == .escape) {
            if (item.kind.search.clear()) result.changed = id;
            return;
        }
        if (key.code == .enter) {
            result.committed = id;
            return;
        }
        const edit = key.code.narrow(@import("text_field.zig").Edit) orelse return;
        if (input.edit(edit, key.shift)) result.changed = id;
        result.redraw = true;
        return;
    }
    if (key.code == .enter or key.code == .space) {
        if (key.action == .press and state.armed_key == null) state.armed_key = key.code;
        return;
    }
    switch (item.kind) {
        inline .slider, .fader, .knob => |*slider| {
            const direction = key.code.narrow(@TypeOf(slider.*).Key) orelse return;
            if (slider.key(direction)) result.changed = id;
        },
        .select, .radio, .segments => |*choice| {
            if (choice.choose(nextIndex(choice.selected, choice.items.len, key.code))) result.changed = id;
        },
        else => {},
    }
}

fn nextIndex(i: usize, len: usize, key: Key) usize {
    const last = len -| 1;
    if (i >= len) return switch (key) {
        .left, .up, .page_up, .end => last,
        .right, .down, .page_down, .home => 0,
        else => i,
    };
    return switch (key) {
        .left, .up => i -| 1,
        .right, .down => @min(last, i +| 1),
        .home => 0,
        .end => last,
        .page_up => i -| 5,
        .page_down => @min(last, i +| 5),
        else => i,
    };
}

fn enabled(self: *Context, id: Id) bool {
    const item = self.node(id);
    return !item.hidden and !item.disabled and !item.inert and !item.bounds.empty() and item.kind.focusable();
}

fn hitTest(self: *Context, id: Id, point: layout.Point) ?Id {
    const item = self.node(id);
    if (item.hidden or item.disabled or item.inert or !item.clip.contains(point)) return null;
    if (item.label_for) |target| return if (self.enabled(target)) target else null;
    if (item.kind.focusable()) return if (item.bounds.containsRounded(point, item.style.@"border-radius" orelse 0)) id else null;
    var target: ?Id = null;
    var child = item.first_child;
    while (child) |child_id| : (child = self.node(child_id).next_sibling) {
        if (self.hitTest(child_id, point)) |hit| target = hit;
    }
    return target;
}

fn nextFocus(self: *Context, reverse: bool) ?Id {
    const count = self.nodes.items.len;
    var index = if (self.interaction.focus) |id| @backingInt(id) else if (reverse) 0 else count - 1;
    for (0..count) |_| {
        index = if (reverse) (index + count - 1) % count else (index + 1) % count;
        const id: Id = @fromBackingInt(@intCast(index));
        if (self.enabled(id)) return id;
    }
    return null;
}

pub fn node(self: *Context, id: Id) *widget.Node {
    return &self.nodes.items[@backingInt(id)];
}
