//! A retained form built from ordinary Context nodes. Rows own no application
//! data beyond their control values. All captions, options and hints are borrowed.
const std = @import("std");
const widget = @import("widget.zig");
const ui = @import("controls.zig");
const Context = @import("context.zig");
const Form = @This();
pub const Id = Context.Id;
pub const Result = Context.Result;
pub const Options = struct {
    label_width: f32 = 118,
    height: f32 = 32,
    gap: f32 = 12,
    stack_below: f32 = 330,
};
pub const FieldOptions = struct {
    /// Controls such as a rotary dial can request a taller row.
    height: ?f32 = null,
    hint: []const u8 = "",
    required: bool = false,
    required_message: []const u8 = "此项为必填项",
    /// Return null on success. Error messages must outlive the next paint.
    validate: ?*const fn (*const widget.Kind) ?[]const u8 = null,
    disabled: bool = false,
};

const Field = struct {
    container: Id,
    line: Id,
    caption: Id,
    id: Id,
    note: Id,
    options: FieldOptions,
    problem: ?[]const u8 = null,
};

tree: Context,
options: Options,
fields: std.ArrayList(Field) = .empty,
viewport: ui.Rect = .{},
scroll: f32 = 0,
content_height: f32 = 0,
pending_focus: ?Id = null,

pub fn init(a: std.mem.Allocator, options: Options) !Form {
    return .{
        .tree = try Context.init(a, .{ .axis = .vertical, .gap = options.gap }),
        .options = options,
    };
}

pub fn deinit(self: *Form) void {
    self.fields.deinit(self.tree.allocator);
    self.tree.deinit();
}

/// Use the returned ID to access the field after adding other rows. A pointer
/// into the tree may be invalidated by a later append.
pub fn add(self: *Form, label: []const u8, kind: widget.Kind, options: FieldOptions) !Id {
    const tree = &self.tree;
    // Reserve first. A failed allocation cannot leave half a row in the tree.
    try self.fields.ensureUnusedCapacity(tree.allocator, 1);
    try tree.nodes.ensureUnusedCapacity(tree.allocator, 5);
    const container = try tree.append(Context.root, .fill, .{ .panel = .{ .axis = .vertical } });
    const line = try tree.append(container, .fill, .{ .panel = .{ .axis = .horizontal } });
    const caption = try tree.append(line, .fill, .{ .label = .{ .value = label, .size = 12.6 } });
    const id = try tree.append(line, .fill, kind);
    const note = try tree.append(container, .{ .fixed = 20 }, .{ .label = .{ .value = options.hint, .size = 11.5 } });
    tree.node(caption).label_for = id;
    tree.node(caption).localize_label = true;
    tree.node(note).localize_label = true;
    tree.node(id).disabled = options.disabled;
    self.fields.appendAssumeCapacity(.{ .container = container, .line = line, .caption = caption, .id = id, .note = note, .options = options });
    return id;
}

pub fn control(self: *Form, id: Id) *widget.Kind {
    return &self.tree.node(id).kind;
}

pub fn setText(self: *Form, id: Id, value: []const u8) !void {
    const input = self.control(id).textField() orelse return error.NotATextField;
    try input.set(self.tree.allocator, value);
    if (self.tree.node(id).invalid) {
        self.recheck(id);
        self.arrange(self.viewport);
    }
}

pub fn setDisabled(self: *Form, id: Id, disabled: bool) void {
    self.tree.node(id).disabled = disabled;
    self.recheck(id);
    self.arrange(self.viewport);
}

pub fn setHidden(self: *Form, id: Id, hidden: bool) void {
    self.tree.node(id).hidden = hidden;
    self.recheck(id);
    self.arrange(self.viewport);
}

/// Once validation has exposed an error, keep it in sync with programmatic
/// changes as well as user edits. Untouched fields remain quiet until submit.
fn recheck(self: *Form, id: Id) void {
    if (!self.tree.node(id).invalid) return;
    for (self.fields.items) |*field| {
        if (field.id != id) continue;
        self.checkField(field);
        if (self.pending_focus == id and field.problem == null) self.pending_focus = null;
        break;
    }
}

fn problem(self: *Form, field: Field) ?[]const u8 {
    const node = self.tree.node(field.id);
    if (node.disabled or node.hidden) return null;
    if (field.options.required) {
        const empty = switch (node.kind) {
            .input, .search => std.mem.trim(u8, node.kind.textField().?.value(), " \t").len == 0,
            .toggle, .checkbox => |check| !check.checked,
            .select, .segments, .radio => |choice| choice.current() == null,
            else => false,
        };
        if (empty) return field.options.required_message;
    }
    return if (field.options.validate) |check| check(&node.kind) else null;
}

fn checkField(self: *Form, field: *Field) void {
    field.problem = self.problem(field.*);
    self.tree.node(field.id).invalid = field.problem != null;
}

pub fn validate(self: *Form) bool {
    var first: ?Id = null;
    for (self.fields.items) |*field| {
        self.checkField(field);
        if (first == null and field.problem != null) first = field.id;
    }
    self.pending_focus = first;
    self.arrange(self.viewport);
    return first == null;
}

pub fn arrange(self: *Form, viewport: ui.Rect) void {
    const tree = &self.tree;
    self.viewport = viewport;
    const opts = self.options;
    const stacked = viewport.width < opts.stack_below;
    const label_width = @min(opts.label_width, viewport.width * 0.45);
    var height: f32 = 0;
    for (self.fields.items) |field| {
        const node = tree.node(field.id);
        const container = tree.node(field.container);
        container.hidden = node.hidden;
        if (container.hidden) continue;
        const caption = tree.node(field.caption);
        caption.hidden = caption.kind.label.value.len == 0;
        caption.length = .{ .fixed = if (stacked) 22 else label_width };
        const line = tree.node(field.line);
        line.kind.panel.axis = if (stacked) .vertical else .horizontal;
        line.kind.panel.gap = if (stacked) 2 else 10;
        const line_h = (field.options.height orelse opts.height) + @as(f32, if (stacked and !caption.hidden) 24 else 0);
        line.length = .{ .fixed = line_h };
        const note = tree.node(field.note);
        note.kind.label.value = field.problem orelse field.options.hint;
        note.hidden = note.kind.label.value.len == 0;
        const row_h = line_h + @as(f32, if (note.hidden) 0 else 20);
        container.length = .{ .fixed = row_h };
        if (height > 0) height += opts.gap;
        height += row_h;
    }
    self.content_height = height;
    self.scroll = std.math.clamp(self.scroll, 0, @max(0, height - viewport.height));
    const gutter: f32 = if (height > viewport.height) 10 else 0;
    const width = @max(0, viewport.width - gutter);
    tree.arrangeClipped(ui.rect(viewport.x, viewport.y - self.scroll, width, @max(height, viewport.height)), viewport);
    for (self.fields.items) |field| {
        const note = tree.node(field.note);
        if (note.hidden or note.inert) continue;
        const input = tree.node(field.id).bounds;
        note.bounds.x = input.x;
        note.bounds.width = input.width;
        note.clip = note.bounds.intersect(note.clip);
    }
    if (self.pending_focus) |id| {
        if (viewport.empty()) return;
        self.pending_focus = null;
        tree.focus(id);
        self.reveal(id);
    }
}

fn reveal(self: *Form, id: Id) void {
    var b = self.tree.node(id).bounds;
    for (self.fields.items) |field| {
        if (field.id != id) continue;
        const row = self.tree.node(field.container).bounds;
        if (row.height <= self.viewport.height) b = row;
        break;
    }
    const old = self.scroll;
    if (b.y < self.viewport.y) self.scroll -= self.viewport.y - b.y;
    if (ui.bottom(b) > ui.bottom(self.viewport)) self.scroll += ui.bottom(b) - ui.bottom(self.viewport);
    if (old != self.scroll) self.arrange(self.viewport);
}

pub fn paint(self: *Form, canvas: anytype, viewport: ui.Rect) !void {
    self.arrange(viewport);
    const c = canvas.clipped(viewport);
    const colors = c.colors();
    for (self.fields.items) |field| {
        const node = self.tree.node(field.id);
        self.control(field.caption).label.color = if (node.disabled) colors.dim else colors.sub;
        self.control(field.note).label.color = if (field.problem != null) colors.red else colors.muted;
    }
    try self.tree.paint(c);
    if (self.content_height > viewport.height and !self.tree.menuOpen()) {
        const thumb = @max(12, viewport.height * viewport.height / self.content_height);
        const offset = self.scroll / (self.content_height - viewport.height) * (viewport.height - thumb);
        try c.fill(ui.rect(ui.right(viewport) - 3, viewport.y + offset, 3, thumb), c.scrollThumb(0, false), 2);
    }
}

fn updated(self: *Form, result: Result) Result {
    if (result.changed) |id| {
        if (self.tree.node(id).invalid) {
            self.recheck(id);
            self.arrange(self.viewport);
        }
    }
    return result;
}

pub fn typeText(self: *Form, utf8: []const u8) !Result {
    return self.updated(try self.tree.typeText(utf8));
}

pub fn dispatch(self: *Form, event: Context.Event) Result {
    if (event == .wheel and !self.tree.menuOpen()) {
        const old = self.scroll;
        self.scroll -= ui.f(event.wheel) / 120 * (self.options.height + self.options.gap);
        self.arrange(self.viewport);
        return .{ .redraw = self.scroll != old };
    }
    const result = self.updated(self.tree.dispatch(event));
    if (event == .key) if (self.tree.focused()) |id| self.reveal(id);
    return result;
}

/// Optional Win32 adapter. Core layout, painting, keyboard and UTF-8 editing
/// are also usable in a -Dnative=false build.
pub fn handleWindow(self: *Form, window: *@import("win").Window, event: @import("win").Event, scale: f32) !Result {
    return @import("form_input.zig").handle(self, window, event, scale);
}

/// Rows for applications which bind existing actions directly to a Canvas.
pub const Rows = struct {
    bounds: ui.Rect,
    count: usize,
    label_width: f32 = 112,

    pub fn row(self: Rows, i: usize) ui.Rect {
        const height = self.bounds.height / ui.f(@max(1, self.count));
        return ui.rect(self.bounds.x, self.bounds.y + ui.f(i) * height, self.bounds.width, height);
    }

    pub fn field(self: Rows, c: anytype, i: usize, title: []const u8) !ui.Rect {
        const r = self.row(i);
        const label = @min(self.label_width, r.width * 0.43);
        try c.fittedTitle(ui.rect(r.x, r.y, label - 6, r.height), title, 12.8, .ui, c.colors().sub);
        return ui.rect(r.x + label, r.y, r.width - label, r.height);
    }
};
