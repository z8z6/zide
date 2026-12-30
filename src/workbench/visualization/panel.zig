//! The dock item and layout key stay stable across provider changes. The
//! visualization itself is selected from the active document's language.
const translate = @import("../../strings.zig").tr;
const sharedText = @import("zide_ui").i18n.shared.tr;
const std = @import("std");
const ui = @import("../interface.zig");
const Modes = @import("modes.zig");
const Info = @import("../panel_info.zig");
const Kind = Modes.Kind;
const Binary = @import("../binary/panel.zig");
const Memory = @import("class_layout.zig");
const Scene = @import("scene.zig");
const imports = @import("imports.zig");
const blocks = @import("blocks.zig");
const classes = @import("classes.zig");
const markdown = @import("markdown.zig");
const Group = @import("zide_ui").ToggleGroup(ui.Action);
pub const View = Scene.View;
pub const Cache = Scene.Cache;
pub const Hit = Scene.Hit;
const rect = ui.rect;

/// Modes advertises the options. Painting, gestures and hit-testing must
/// always dispatch to the very same view, even when two share a language.
pub fn provider(mode: ?Kind) ?Scene.Provider {
    return switch (mode orelse return null) {
        .hierarchy => .{ .paint = classes.paint, .locate = classes.locate },
        .dependencies => .{ .paint = imports.paint, .locate = imports.locate },
        .markdown => .{ .paint = markdown.paint, .locate = markdown.locate, .input = markdown.input },
        .blocks => .{ .paint = blocks.paint, .locate = blocks.locate },
        .class_layout => .{ .paint = Memory.paint, .locate = Memory.locate, .input = Memory.input },
        .sections, .segments, .directories, .symbols, .libraries, .distribution => null,
    };
}

pub fn locate(layer: anytype, hit: Hit, double: bool) ?Scene.Destination {
    const scene = Scene.init(layer);
    if (scene.cache.presented != scene.file or scene.cache.revision != scene.doc.revision) return null;
    const impl = provider(scene.cache.modes.active) orelse return null;
    const dst = impl.locate(scene, hit, double) orelse return null;
    if (hit == .node) scene.view.selected = hit.node;
    return dst;
}

pub fn input(layer: anytype, event: Scene.Gesture) void {
    const scene = Scene.init(layer);
    if (scene.cache.modes.uid != scene.doc.uid) return;
    if (scene.doc.binary) |*model| {
        if (scene.cache.modes.active != .distribution and event == .wheel) Binary.wheelArea(model, .graph, event.wheel.delta);
        return;
    }
    const view = scene.view;
    if (event == .wheel and !view.bounds.contains(event.wheel.point)) return;
    if (provider(scene.cache.modes.active)) |impl| {
        if (impl.input) |handle| return handle(scene, event);
    }
    switch (event) {
        .zoom => |z| view.magnify(z.factor, z.point),
        .wheel => |w| view.magnify(Scene.Gesture.wheelScale(w.delta), w.point),
        .begin_drag => |d| if (d.node == null or d.node.? < view.offsets.len) view.beginDrag(d.node),
        .drag => |d| if (d.node == null or d.node.? < view.offsets.len) view.drag(d.node, d.dx, d.dy),
        .reset => view.reset(),
    }
}

pub fn paint(layer: anytype, canvas: ui.Canvas, b: ui.Rect, app: anytype) !void {
    try layer.ws.prepare();
    var scene = Scene.init(layer);
    scene.scheme = &app.code_colors;
    scene.tools = &app.language_settings.values;
    scene.env = app.process.environ_map;
    const doc = scene.doc;
    const cache = scene.cache;
    const lang = doc.index.lang;
    const has_types = doc.isText() and (lang == .c or @import("../../editor/inheritance.zig").supports(lang));
    if (has_types) try cache.classes.updateSelection(scene.allocator, scene.ws, doc, scene.file);
    const choices = Modes.available(lang, if (doc.binary) |*bfile| bfile.info.format else null, has_types and cache.classes.current != null, scene.ws.remote() == null);
    const kind = try cache.modes.enter(scene.allocator, scene.ws, doc.uid, choices, scene.view);
    if (kind != .markdown and cache.markdown.images.file != null) cache.markdown.deinit(scene.allocator);
    const c = canvas.clipped(b);
    const colors = c.colors();
    const show_info = layer.panel_info.contains(.graph);
    const bar = rect(b.x, b.y, b.width, if (kind == null) 0 else @min(31, b.height));
    const area = Info.split(rect(b.x, ui.bottom(bar), b.width, b.height - bar.height), show_info and kind != null);
    const region = area.body;
    const graph = c.clipped(region);
    if (doc.binary == null) _ = try graph.hit(region, .graph_pan, "");
    const caption: Scene.Caption = if (doc.binary) |*model| blk: {
        if (c.interactive) cache.binary.enter(doc.uid, model, kind.?);
        if (kind == .distribution) {
            try Binary.distribution(model, graph, region, show_info);
            if (c.interactive and !region.empty() and model.distributionPending()) app.surface.live_until = @max(app.surface.live_until, c.time + 0.06);
        } else if (kind == .sections) {
            try Binary.visualize(model, graph, region, show_info);
        } else try cache.binary.paint(scene.allocator, doc.uid, model, graph, region, kind.?, show_info);
        break :blk .{ .title = doc.name(), .detail = model.info.format.label() };
    } else if (provider(kind)) |impl|
        try impl.paint(scene, graph, region)
    else blk: {
        try scene.grid(graph, region, 0, 1);
        break :blk .{
            .title = translate(.visualization),
            .empty = if (scene.doc.start_page) translate(.no_file_open) else translate(.no_visualization_for_this_file_type),
        };
    };
    if (c.interactive) {
        scene.cache.presented = scene.file;
        scene.cache.revision = scene.doc.revision;
    }
    if (caption.empty) |message| {
        try graph.icon(rect(region.x, ui.cy(region) - 37, region.width, 28), caption.icon orelse if (kind) |mode| mode.icon() else .visualization, 24, colors.dim);
        try graph.center(rect(region.x, ui.cy(region), region.width, 23), message, 12, colors.muted);
    }
    if (area.info) |r| try Info.line(c, r, caption.title, caption.detail);
    if (!bar.empty()) try toolbar(c, bar, scene.view, caption, &cache.modes, show_info);
}

fn toolbar(c: ui.Canvas, b: ui.Rect, view: *const View, caption: Scene.Caption, modes: *const Modes, show_info: bool) !void {
    const colors = c.colors();
    try c.coat(b, colors.bar, 0, 0.73);
    try c.hline(b.x, ui.bottom(b) - 1, b.width, colors.field);
    var left = b.x + 8;
    var end = ui.right(b) - 4;
    const camera = if (modes.active) |kind| kind.camera() else false;
    if (end - left >= 23) {
        end -= 24;
        try Info.button(c, rect(end, b.y + 4, 23, 23), .graph, show_info, if (caption.warning) caption.empty orelse caption.detail else null);
    }
    if (modes.options.len > 1) {
        var items: [std.meta.tags(Kind).len]Group.Item = undefined;
        var selected: usize = 0;
        var size: f32 = 0;
        for (modes.options, 0..) |kind, i| {
            const name = kind.title();
            items[i] = .{ .action = .{ .graph_mode = kind }, .icon = kind.icon(), .tip = name };
            if (modes.active == kind) selected = i;
            size = @max(size, c.font(.ui, 12.5).width(name) + 36);
        }
        const count = ui.f(modes.options.len);
        const space = end - left - @as(f32, if (camera) 160 else 2);
        const labels = space >= size * count;
        if (labels) for (items[0..modes.options.len]) |*item| {
            item.label = item.tip;
        };
        const width = @min(@max(0, end - left), count * (if (labels) size else @as(f32, 27)));
        try Group.paintSingle(c, rect(left - 4, b.y + 3, width, 24), items[0..modes.options.len], selected);
        left += width + 6;
    }
    if (camera and end - left >= 28) {
        end -= 24;
        try c.flatToolGroup(rect(end, b.y + 4, 23, 23), .cmd(.graph_reset), .crosshair, caption.reset_tip orelse translate(.reset_zoom_and_node_positions), false, .search);
    }
    if (camera and end - left >= (if (caption.next or caption.previous) @as(f32, 138) else 90)) {
        end -= 25;
        try c.flatTool(rect(end, b.y + 4, 23, 23), .cmd(.graph_in), .plus, sharedText(.zoom_in), false);
        end -= 41;
        try c.center(rect(end, b.y, 41, 30), try c.format("{d}%", .{ui.index(view.zoom * 100 + 0.5)}), 11, colors.sub);
        end -= 23;
        try c.flatTool(rect(end, b.y + 4, 23, 23), .cmd(.graph_out), .minimize, sharedText(.zoom_out), false);
    }
    if ((caption.previous or caption.next) and end - left >= 44) {
        for ([_]bool{ false, true }) |forward| {
            const r = rect(left - 4, b.y + 4, 21, 23);
            const glyph: ui.Icon = if (forward) .right else .left;
            if (if (forward) caption.next else caption.previous) {
                const tip = if (caption.step_tips) |tips|
                    if (forward) tips.next else tips.previous
                else if (forward) translate(.next_function_or_region) else translate(.previous_function_or_region);
                try c.flatTool(r, .{ .graph_step = forward }, glyph, tip, false);
            } else try c.icon(r, glyph, 14, colors.dim);
            left += 22;
        }
        left += 2;
    }
    if (caption.expanded) |expanded| if (end - left >= 25) {
        end -= 25;
        try c.flatTool(rect(end, b.y + 4, 23, 23), .{ .graph_expand = !expanded }, .inheritance, if (expanded) translate(.show_direct_subclasses_only) else translate(.expand_all_subclasses), expanded);
    };
}
