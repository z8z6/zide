//! Workbench-facing contract for a language visualization. A provider owns
//! its content, drawing and hit mapping. The host owns the camera, toolbar,
//! document navigation and the lifetime of cached analyses.
const std = @import("std");
const ui = @import("../interface.zig");
const kit = @import("zide_ui");
const Doc = @import("../../editor/document.zig");
const Scene = @This();

pub const View = kit.GraphCanvas(@import("../../editor/flow/blocks.zig").max_blocks);
pub const Cache = struct {
    flow: @import("flow_cache.zig") = .{},
    markdown: @import("markdown.zig").Cache = .{},
    memory: @import("class_layout_cache.zig") = .{},
    classes: @import("type_cache.zig") = .{},
    modes: @import("modes.zig") = .{},
    binary: @import("../binary/tables.zig") = .{},
    presented: ?u64 = null,
    revision: ?u64 = null,

    pub fn deinit(self: *Cache, a: std.mem.Allocator) void {
        self.binary.deinit(a);
        self.modes.deinit(a);
        self.flow.deinit(a);
        self.markdown.deinit(a);
        self.memory.deinit(a);
        self.classes.deinit(a);
    }
};

pub const Hit = union(enum) { node: usize, step: bool };
pub const Destination = union(enum) {
    document,
    import: usize,
    position: usize,
    source: struct { path: []const u8, row: usize, column: usize },
};
pub const Caption = struct {
    title: []const u8,
    icon: ?ui.Icon = null,
    reset_tip: ?[]const u8 = null,
    step_tips: ?struct { previous: []const u8, next: []const u8 } = null,
    expanded: ?bool = null,
    detail: []const u8 = "",
    empty: ?[]const u8 = null,
    previous: bool = false,
    next: bool = false,
    warning: bool = false,
};
pub const Gesture = union(enum) {
    zoom: struct { factor: f32, point: ui.Point },
    wheel: struct { delta: f32, point: ui.Point, control: bool },
    begin_drag: struct { node: ?usize, point: ui.Point },
    drag: struct { node: ?usize, dx: f32, dy: f32 },
    reset,

    pub fn wheelScale(delta: f32) f32 {
        return if (delta > 0) 1.0 / 1.12 else 1.12;
    }
};
pub const Provider = struct {
    paint: *const fn (Scene, ui.Canvas, ui.Rect) anyerror!Caption,
    locate: *const fn (Scene, Hit, bool) ?Destination,
    /// Graphs share the camera by default. Other providers may use the
    /// same controls for scrolling a document or a custom viewport.
    input: ?*const fn (Scene, Gesture) void = null,
};

allocator: std.mem.Allocator,
view: *View,
cache: *Cache,
doc: *Doc,
ws: *@import("../../editor/workspace.zig"),
file: u64,
scheme: ?*const @import("../../editor/colors.zig") = null,
tools: ?*const @import("../../lsp/settings.zig").Values = null,
env: ?*const std.process.Environ.Map = null,

pub fn init(layer: anytype) Scene {
    const doc = layer.ws.doc();
    return .{
        .allocator = layer.allocator,
        .view = &layer.graph,
        .cache = &layer.visuals,
        .doc = doc,
        .ws = &layer.ws,
        .file = std.hash.Wyhash.hash(doc.uid, doc.path),
    };
}

pub fn grid(self: Scene, c: ui.Canvas, region: ui.Rect, scope: usize, fit: f32) !void {
    self.view.begin(region, std.hash.Wyhash.hash(self.file, std.mem.asBytes(&scope)), fit);
    try kit.GraphNode.grid(c, region, self.view.origin(), 18 * self.view.scale);
}

pub fn topNode(self: Scene, c: ui.Canvas) ?usize {
    if (c.controls.pressed) |action| if (action == .graph_node) return action.graph_node;
    return self.view.selected;
}
