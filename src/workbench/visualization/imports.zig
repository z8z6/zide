//! A source-level import view. Nodes refer to token offsets in the current
//! document revision. Navigation is resolved by the workspace, never by the UI.
const translate = @import("../../strings.zig").tr;
const messages = @import("../../strings.zig").catalog;
const std = @import("std");
const ui = @import("../interface.zig");
const Scene = @import("scene.zig");
const languageIcon = @import("../icons.zig").language;
const Language = @import("../../languages/registry.zig").Language;
const rect = ui.rect;
const rgb = ui.rgb;
const f = ui.f;
const right = ui.right;
const bottom = ui.bottom;
const Graph = Scene.View;
pub const max_links = 128;
pub const source = max_links;
const Node = @import("zide_ui").GraphNode;
const row_height: f32 = 82;
const fan_out = 8;

const Kind = struct { icon: ui.Icon, title: []const u8, accent: ui.Color, wire: ui.Color };
fn kind(theme: ui.Theme, lang: Language, name: []const u8) Kind {
    const colors = theme.colors();
    if (lang == .c or lang == .cpp) return .{ .icon = languageIcon(lang), .title = translate(.header), .accent = rgb(0x196abb), .wire = colors.sky };
    if (lang != .zig and lang != .zon) return .{ .icon = languageIcon(lang), .title = translate(.module), .accent = rgb(0x8247bd), .wire = colors.lilac };
    if (std.mem.endsWith(u8, name, ".zig")) return .{ .icon = .zig, .title = translate(.local_file), .accent = rgb(0xb96918), .wire = colors.gold };
    if (std.mem.eql(u8, name, "std")) return .{ .icon = .library, .title = translate(.stdlib), .accent = rgb(0x8247bd), .wire = colors.lilac };
    return .{ .icon = .cube, .title = translate(.module), .accent = rgb(0x196abb), .wire = colors.sky };
}

const Card = struct {
    id: usize,
    node: Node,
    bounds: ui.Rect,
    tip: []const u8,
    active: bool = false,

    fn draw(self: Card, c: ui.Canvas) !void {
        const hot = try c.hit(self.bounds, .{ .graph_node = self.id }, self.tip);
        try self.node.paint(c, self.bounds, .{
            .selected = self.active,
            .hover = hot,
            .hot_pin = self.node.hitPin(self.bounds, c.controls.pointer),
        });
    }
};

fn place(self: *const Graph, node: Node, id: usize, x: f32, y: f32, width: f32) ui.Rect {
    const height = node.height() / self.scale;
    return self.place(id, rect(x, y - height * 0.5, width, height));
}

fn connections(scene: Scene, g: ui.Canvas, n: usize) !void {
    const self = scene.view;
    const doc = scene.doc;
    const s = self.scale;
    const links = doc.index.imports.items[0..n];
    const current = doc.rowAt(doc.caret.pos);
    // Use the unzoomed span so the pointer stays over the same point while zooming.
    const span = std.math.clamp((self.bounds.width - 28) * self.zoom / s, 336, 620);
    const root_width = std.math.clamp(span * 0.36, 124, 184);
    const leaf_width = std.math.clamp(span * 0.42, 152, 205);
    var outputs: [fan_out]Node.Pin = undefined;
    const many = n > fan_out;
    const keyword: []const u8 = switch (doc.index.lang) {
        .c, .cpp => "#include",
        .rust => "use",
        .csharp => "using",
        .java, .python, .go, .typescript, .gradle => "import",
        else => "@import",
    };
    if (many) outputs[0] = .{ .label = try g.format("{s}  ×  {d}", .{ keyword, n }), .shape = .flow, .connected = true };
    const root = Node{
        .title = doc.name(),
        .icon = languageIcon(doc.index.lang),
        .accent = rgb(0xc0212e),
        .badge = if (doc.dirty()) ui.gold else rgb(0xff4346),
        .scale = s,
        .outputs = outputs[0..if (many) 1 else n],
    };
    const start = place(self, root, source, -span / 2, 0, root_width);
    const cards = try g.scratch.alloc(Card, n);
    const inputs = try g.scratch.alloc(Node.Pin, n);
    var count: usize = 0;
    var symbol: usize = 0;
    const symbols = doc.index.symbols.items;
    for (links, 0..) |link, i| {
        const name = link.name(doc);
        const style = kind(g.list.theme, if (link.c_include) .c else doc.index.lang, name);
        const title = std.fs.path.basename(name);
        if (!many) {
            while (symbol < symbols.len and symbols[symbol].row < link.row) symbol += 1;
            const label = if (symbol < symbols.len and symbols[symbol].row == link.row and symbols[symbol].end <= link.start)
                symbols[symbol].name(doc)
            else
                title;
            outputs[i] = .{ .label = label, .color = style.wire, .connected = true };
        }
        const node = Node{
            .title = title,
            .icon = style.icon,
            .accent = style.accent,
            .scale = s,
            .inputs = inputs[i..][0..1],
        };
        const r = place(self, node, i, span / 2 - leaf_width, (f(i) - 0.5 * f(n - 1)) * row_height, leaf_width);
        if (r.y > bottom(self.bounds) + 16 * s or bottom(r) < self.bounds.y - 16 * s) continue;
        inputs[i] = .{
            .label = try g.formatText(messages.message(.file_at_line), .{ style.title, link.row + 1 }),
            .color = style.wire,
            .connected = true,
        };
        const from = root.anchor(start, .{ .side = .output, .index = if (many) 0 else i }).?;
        const to = node.anchor(r, .{ .side = .input, .index = 0 }).?;
        const active = link.row == current;
        const heat = g.controls.heat(.{ .graph_node = i });
        try g.cable(from, to, style.wire, if (active) 0.94 else heat);
        if (r.intersect(g.clip).empty()) continue;
        cards[count] = .{
            .node = node,
            .bounds = r,
            .id = i,
            .active = active,
            .tip = try g.formatText(messages.message(.line_click_to_locate_double_click_to_go), .{ name, link.row + 1 }),
        };
        count += 1;
    }
    const main = Card{ .node = root, .bounds = start, .id = source, .tip = doc.name() };
    const raised = scene.topNode(g);
    if (raised != source) try main.draw(g);
    var last: ?Card = null;
    for (cards[0..count]) |card| {
        if (raised == card.id) last = card else try card.draw(g);
    }
    if (last) |card| try card.draw(g);
    if (raised == source) try main.draw(g);
}

pub fn paint(scene: Scene, c: ui.Canvas, region: ui.Rect) !Scene.Caption {
    const doc = scene.doc;
    const links = doc.index.imports.items;
    const count = @min(links.len, max_links);
    const span = f(@min(count, 6)) * row_height + 12;
    const fit = @min((region.width - 22) / 336, region.height / @max(90, span));
    try scene.grid(c, region, 0, std.math.clamp(fit, 0.57, 1.28));
    if (count != 0) try connections(scene, c, count);
    return .{
        .title = try c.formatText(messages.message(.direct_import_count), .{ count, if (links.len > max_links) "+" else "" }),
        .detail = translate(.dependency_graph),
        .empty = if (count != 0) null else if ((doc.index.lang == .zig or doc.index.lang == .zon) and doc.text().len > @import("../../editor/syntax.zig").max_zig_analysis_bytes)
            translate(.only_zig_sources_up_to_512_kib_are)
        else
            translate(.no_direct_imports),
    };
}

pub fn locate(scene: Scene, hit: Scene.Hit, double: bool) ?Scene.Destination {
    if (hit != .node) return null;
    if (hit.node == source) return .document;
    if (hit.node >= scene.doc.index.imports.items.len or hit.node >= max_links) return null;
    if (double) return .{ .import = hit.node };
    return .{ .position = scene.doc.index.imports.items[hit.node].start };
}
