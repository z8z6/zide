//! Small vector marks live between the line number and the fold handle.
//! Draw the letters as strokes so their weight does not depend on the font.
const translate = @import("../../strings.zig").tr;
const std = @import("std");
const ui = @import("../interface.zig");
const Mark = @import("../../editor/definition_marks.zig").Mark;

pub const width: f32 = 20;

fn hint(symbol: Mark) []const u8 {
    if (symbol.kind == .forward) return translate(.go_to_definition);
    if (symbol.template == .specialization) return translate(.go_to_primary_template);
    if (symbol.template == .primary) return translate(.go_to_specialization_or_implementation);
    if (symbol.isType()) return translate(.go_to_subclass_implementation_or_base_class);
    if (symbol.overrides) return translate(.go_to_base_method_or_declaration);
    if (symbol.virtual) return translate(.go_to_overriding_method_or_implementation);
    return if (symbol.kind == .body) translate(.go_to_declaration) else translate(.go_to_implementation);
}

const Glyph = struct {
    canvas: ui.Canvas,
    center: ui.Point,
    scale: f32,
    ink: ui.Color,

    fn at(g: Glyph, x: f32, y: f32) ui.Point {
        return .{ .x = g.center.x + x * g.scale, .y = g.center.y + y * g.scale };
    }
    fn stroke(g: Glyph, x0: f32, y0: f32, x1: f32, y1: f32, weight: f32) !void {
        try g.canvas.line(g.at(x0, y0), g.at(x1, y1), weight * g.scale, g.ink);
    }

    // A small terminal stroke anchors the direction. Virtual methods
    // start at a node, ordinary declaration pairs start at a straight tail.
    fn arrow(g: Glyph, back: bool, method: bool) !void {
        const d: f32 = if (back) -1 else 1;
        try g.stroke(d * 6.25, -4.7, d * 6.25, 4.7, 1.55);
        try g.stroke(d * -5.6, 0, d * 2.6, 0, 1.85);
        try g.stroke(d * -1.0, -3.7, d * 2.7, 0, 1.85);
        try g.stroke(d * -1.0, 3.7, d * 2.7, 0, 1.85);
        if (method) try g.canvas.sector(g.at(d * -5.6, 0), 0, 2.1 * g.scale, 0, std.math.tau, g.ink);
    }

    fn badge(g: Glyph, symbol: Mark) !void {
        const c = g.canvas;
        const template = symbol.template != .none;
        const r = g.scale * 7.35;
        const corner = if (template) 3.9 * g.scale else r;
        const box = ui.rect(g.center.x - r, g.center.y - r, 2 * r, 2 * r);
        try c.fill(box, g.ink, corner);
        var letter = g;
        letter.ink = c.tone(0x171921, 0xffffff);
        if (template) {
            try letter.stroke(-3.25, -3.25, 3.25, -3.25, 1.7);
            try letter.stroke(0, -3.25, 0, 3.4, 1.75);
            if (symbol.template == .specialization) try c.sector(g.at(3.9, 3.9), 0, g.scale * 1.05, 0, std.math.tau, letter.ink);
        } else if (symbol.kind == .interface) {
            try letter.stroke(-2.15, -3.2, 2.15, -3.2, 1.6);
            try letter.stroke(0, -3.2, 0, 3.2, 1.7);
            try letter.stroke(-2.15, 3.2, 2.15, 3.2, 1.6);
        } else {
            try c.sector(g.at(0.28, 0), g.scale * 2.65, g.scale * 4.35, 2.31, std.math.tau - 1.48, letter.ink);
        }
    }
};

pub fn paint(c: ui.Canvas, box: ui.Rect, symbol: Mark) !void {
    const hot = try c.hit(box, .{ .related = symbol.row }, try c.format("{s}  ·  {s}", .{ hint(symbol), symbol.name }));
    const fill = if (symbol.template != .none)
        (if (symbol.template == .primary) c.tone(0xe4b876, 0xa56c27) else c.tone(0x7ccbc0, 0x207d73))
    else switch (symbol.kind) {
        .class => c.tone(0xb0a3e5, 0x7761b7),
        .interface => c.tone(0x87c8ac, 0x348260),
        .prototype, .forward => c.tone(0x72c7a5, 0x237e62),
        .body => c.tone(0x85b1e0, 0x366cae),
    };
    const size = @min(box.height - 1, 16 + hot * 1.1);
    const glyph = Glyph{
        .canvas = c,
        .center = .{ .x = @round(ui.cx(box) * c.scale) / c.scale, .y = @round(ui.cy(box) * c.scale) / c.scale },
        .scale = size / 16,
        .ink = ui.mix(fill, c.colors().ink, hot * 0.22),
    };
    if (symbol.template != .none or symbol.isType()) return glyph.badge(symbol);
    if (hot > 0) try c.fill(ui.mid(box, size + 2, size + 2), ui.alpha(fill, hot * 0.12), 5);
    try glyph.arrow(symbol.kind == .body, symbol.virtual or symbol.overrides);
}
