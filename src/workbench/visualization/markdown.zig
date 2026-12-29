//! Read-only preview. Local images are decoded in the background. Links
//! and pictures retain the source row as their navigation destination.
const translate = @import("../../strings.zig").tr;
const std = @import("std");
const ui = @import("../interface.zig");
const Scene = @import("scene.zig");
const Page = @import("markdown_layout.zig");
const messages = @import("../../strings.zig").catalog;
const rect = ui.rect;
pub const scrollbar = std.math.maxInt(usize);

pub const Cache = struct {
    page: Page = .{},
    images: @import("../files/image_cache.zig") = .{},
    zoom_at: ?f32 = null,

    pub fn poll(self: *Cache, now: f32) bool {
        if (!self.images.poll(now)) return false;
        self.page.revision = null;
        return true;
    }

    pub fn deinit(self: *Cache, a: std.mem.Allocator) void {
        self.page.deinit(a);
        self.images.deinit(a);
        self.* = .{};
    }
};

fn limit(scene: Scene) f32 {
    return @max(0, scene.cache.markdown.page.height - scene.view.bounds.height);
}

fn setScroll(scene: Scene, offset: f32) void {
    scene.view.pan = .{ .x = 0, .y = -std.math.clamp(offset, 0, limit(scene)) };
}

pub fn input(scene: Scene, event: Scene.Gesture) void {
    switch (event) {
        .reset => {
            scene.view.reset();
            scene.cache.markdown.zoom_at = null;
            scene.view.followed = scene.doc.rowAt(scene.doc.caret.pos);
        },
        .zoom => |z| zoom(scene, z.factor, z.point),
        .wheel => |w| if (w.control) zoom(scene, Scene.Gesture.wheelScale(w.delta), w.point) else scroll(scene, w.delta),
        .begin_drag => |d| beginDrag(scene, d.node, d.point),
        .drag => |d| drag(scene, d.node, d.dy),
    }
}

fn zoom(scene: Scene, factor: f32, p: ui.Point) void {
    scene.view.zoom = std.math.clamp(scene.view.zoom * factor, 0.65, 2.25);
    scene.cache.markdown.zoom_at = p.y - scene.view.bounds.y;
}

fn scroll(scene: Scene, delta: f32) void {
    setScroll(scene, -scene.view.pan.y + delta * 64 * scene.view.zoom);
}

const Bar = struct {
    track: ui.Rect,
    thumb: ui.Rect,
    ratio: f32,

    fn init(scene: Scene) Bar {
        const b = scene.view.bounds;
        const track = rect(ui.right(b) - 13, b.y + 2, 13, @max(1, b.height - 4));
        const h = @min(track.height, @max(24, track.height * b.height / @max(1, scene.cache.markdown.page.height)));
        const ratio = @max(1, limit(scene)) / @max(1, track.height - h);
        return .{ .track = track, .thumb = rect(track.x + 3, track.y - scene.view.pan.y / ratio, 7, h), .ratio = ratio };
    }
};

fn beginDrag(scene: Scene, node: ?usize, p: ui.Point) void {
    if (node == scrollbar) {
        const bar = Bar.init(scene);
        if (p.y < bar.thumb.y or p.y > ui.bottom(bar.thumb))
            setScroll(scene, (p.y - bar.track.y - bar.thumb.height / 2) * bar.ratio);
    }
    scene.view.beginDrag(null);
}

fn drag(scene: Scene, node: ?usize, dy: f32) void {
    const delta = if (node == scrollbar) dy * Bar.init(scene).ratio else -dy;
    setScroll(scene, -scene.view.grab.y + delta);
}

fn readingRow(scene: Scene) usize {
    const page = &scene.cache.markdown.page;
    const row = scene.doc.rowAt(scene.doc.caret.pos);
    if (page.blocks.items.len == 0) return row;
    const block = page.blocks.items[page.at(.row, row)];
    const top = -scene.view.pan.y;
    if (block.bottom() > top and block.y < top + scene.view.bounds.height) return row;
    return page.blocks.items[page.at(.y, top + 8 * page.zoom)].row;
}

pub fn locate(scene: Scene, hit: Scene.Hit, _: bool) ?Scene.Destination {
    const page = &scene.cache.markdown.page;
    if (page.file != scene.file or page.revision != scene.doc.revision) return null;
    const id = switch (hit) {
        .node => |id| if (id < page.blocks.items.len) id else return null,
        .step => |forward| blk: {
            const next = page.nextHeading(readingRow(scene));
            const headings = page.headings.items;
            if (forward and next < headings.len) break :blk headings[next];
            if (!forward and next > 1) break :blk headings[next - 2];
            return null;
        },
    };
    const block = page.blocks.items[id];
    if (hit == .step) setScroll(scene, block.y - 18 * scene.view.zoom);
    return .{ .position = scene.doc.startOf(block.row) };
}

fn reflow(scene: Scene, c: ui.Canvas, width: f32) !void {
    const cache = &scene.cache.markdown;
    const page = &cache.page;
    const view = scene.view;
    const doc = scene.doc;
    defer cache.zoom_at = null;
    if (!page.matches(doc, scene.file, width, view.zoom, c.scale)) {
        // Preserve the same source row under the pointer through a rewrap.
        const anchor = cache.zoom_at orelse 0;
        const old_scroll = -view.pan.y;
        const keep = page.file == scene.file and page.blocks.items.len != 0 and old_scroll + anchor > 0;
        const old = if (keep) page.blocks.items[page.at(.y, old_scroll + anchor)] else undefined;
        try page.layoutPage(scene.allocator, doc, scene.file, c, width, view.zoom, .{ .cache = &cache.images, .ws = scene.ws });
        if (keep and page.blocks.items.len != 0) {
            const new = page.blocks.items[page.at(.row, old.row)];
            const fraction = (old_scroll + anchor - old.y) / old.height;
            setScroll(scene, new.y + new.height * fraction - anchor);
        }
    }
    setScroll(scene, -view.pan.y);
    const row = doc.rowAt(doc.caret.pos);
    if (view.followed != row and page.blocks.items.len != 0) {
        view.followed = row;
        const b = page.blocks.items[page.at(.row, row)];
        const height = view.bounds.height;
        if (b.bottom() + view.pan.y < 0 or b.y + view.pan.y > height - b.leading)
            setScroll(scene, b.y - height * 0.32);
    }
}

pub fn paint(scene: Scene, c: ui.Canvas, region: ui.Rect) !Scene.Caption {
    const view = scene.view;
    view.begin(region, scene.file, 1);
    const z = view.zoom;
    const width = @max(1, @min(724 * z, region.width - std.math.clamp(region.width * 0.12, 30, 64)));
    try reflow(scene, c, width);
    const page = &scene.cache.markdown.page;
    const section = page.nextHeading(readingRow(scene));
    const count = page.headings.items.len;
    const bg = c.tone(0x19191b, 0xfdfdfe);
    try c.fill(region, bg, 0);
    const x = @round(ui.cx(region) - width / 2);
    const y = region.y + view.pan.y;
    const start = page.firstVisible(-view.pan.y);
    const draw = Drawing{ .c = c, .scene = scene, .z = z, .bg = bg };
    for (page.blocks.items[start..], start..) |block, i| {
        const area = rect(x, y + block.y, width, block.height);
        if (area.y >= ui.bottom(region)) break;
        if (ui.bottom(area) > region.y) try draw.blockAt(area, block, i);
    }
    if (limit(scene) > 0) {
        const bar = Bar.init(scene);
        const action = ui.Action{ .graph_node = scrollbar };
        const hover = try c.hit(bar.track, action, "");
        try c.fill(bar.thumb, c.scrollThumb(hover, action.same(c.controls.pressed)), 4);
    }
    return .{
        .icon = .markdown,
        .reset_tip = translate(.reset_preview_zoom_and_scroll_to_top),
        .step_tips = .{ .previous = translate(.previous_section), .next = translate(.next_section) },
        .title = if (region.width < 380) scene.doc.name() else try c.format("{s}   ·   {s}", .{ translate(.markdown_preview), scene.doc.name() }),
        .empty = if (page.blocks.items.len == 0) translate(.no_content) else null,
        .detail = if (page.truncated)
            translate(.document_preview_limit_reached)
        else if (count > 1 and section > 0)
            try c.formatText(messages.message(.section_progress), .{ section, count })
        else
            "",
        .warning = page.truncated,
        .previous = section > 1,
        .next = section < count,
    };
}

const Drawing = struct {
    scene: Scene,
    c: ui.Canvas,
    z: f32,
    bg: ui.Color,

    fn blockAt(self: Drawing, b: ui.Rect, block: Page.Block, id: usize) !void {
        const c = self.c;
        const doc = self.scene.doc;
        const page = &self.scene.cache.markdown.page;
        const z = self.z;
        const colors = c.colors();
        const action = ui.Action{ .graph_node = id };
        const tip = try c.formatText(messages.message(.click_to_go_to_line), .{block.row + 1});
        const hot = if (block.continuation == 0) try c.hit(b, action, tip) else blk: {
            const x = block.continuation;
            const h = block.leading;
            const heat = try c.hit(rect(b.x + x, b.y, b.width - x, h), action, tip);
            if (b.height > h) _ = try c.hit(rect(b.x, b.y + h, b.width, b.height - h), action, tip);
            break :blk heat;
        };
        const marker = rect(b.x + block.inset - 22 * z, b.y, 16 * z, block.leading);
        switch (block.kind) {
            .paragraph => {},
            .heading => if (block.level <= 2) try c.hline(b.x, ui.bottom(b) - 1, b.width, colors.line),
            .quote => {
                try c.fill(b, ui.mix(self.bg, colors.gold, 0.075), 3);
                try c.fill(rect(b.x, b.y, 3 * z, b.height), ui.alpha(colors.gold, 0.77), 1);
            },
            .rule => try c.hline(b.x, ui.cy(b), b.width, colors.edge),
            .ordered => try c.text(rect(b.x, b.y, @max(1, block.inset - 7 * z), block.leading), .{
                .value = block.marker.bytes(doc),
                .color = colors.sub,
                .size = 13 * z,
                .right = true,
            }),
            .bullet => try c.fill(ui.mid(marker, 4.5 * z, 4.5 * z), colors.sub, 3 * z),
            .task => {
                const box = ui.mid(marker, 13 * z, 13 * z);
                if (block.checked) {
                    try c.fill(box, colors.aqua, 3 * z);
                    try c.icon(box, .check, 11 * z, self.bg);
                } else try c.border(box, colors.muted, 3 * z, self.bg);
            },
            .table => {
                const fill = if (block.header) colors.bar else ui.mix(self.bg, colors.bar, if (block.row % 2 == 0) 0.14 else 0.4);
                try c.fill(b, fill, 0);
                try c.hline(b.x, ui.bottom(b) - 1, b.width, colors.line);
                if (block.header) try c.hline(b.x, b.y, b.width, colors.line);
                for (0..block.columns + 1) |col| try c.vline(b.x + (b.width - 1) * ui.f(col) / ui.f(block.columns), b.y, b.height, colors.line);
            },
            .code => {
                const bg = c.tone(0x101113, 0xeff2f6);
                const blocks = page.blocks.items;
                const last = id + 1 == blocks.len or blocks[id + 1].kind != .code or blocks[id + 1].header;
                const r = 5 * z;
                const top = if (block.header) 0 else r;
                const bottom = if (last) 0 else r;
                try c.clipped(b).fill(rect(b.x, b.y - top, b.width, b.height + top + bottom), bg, r);
                if (block.header and block.marker.len != 0) {
                    const name = if (block.lang == .plain) block.marker.bytes(doc) else block.lang.label();
                    try c.fittedTitle(rect(b.x + 13 * z, b.y, b.width - 26 * z, b.height), name, 11.5 * z, .ui, colors.muted);
                }
            },
        }
        if (hot > 0) try c.fill(rect(b.x - 8, b.y + 2, 2, @max(1, b.height - 4)), ui.alpha(colors.sub, 0.55 * hot), 1);
        const area = c.clipped(b);
        for (page.runs.items[block.first..][0..block.count]) |run| {
            if (run.image) |picture| {
                const dest = rect(b.x + run.x, b.y + run.y, run.width, run.image_height);
                if (dest.intersect(area.clip).empty()) continue;
                try area.image(dest, picture, .{});
                _ = try area.hit(dest, action, try c.format("{s}  ·  {d} × {d}\n{s}", .{ run.text.bytes(doc), picture.source_width, picture.source_height, tip }));
                continue;
            }
            const box = rect(b.x + run.x, b.y + run.y, run.width + 2, block.leading);
            if (box.intersect(area.clip).empty()) continue;
            const code = block.kind == .code;
            const link = run.link.len != 0;
            const style = run.style;
            var color = if (link) colors.sky else if (style.code) colors.aqua else if (block.kind == .quote or block.checked) colors.sub else colors.ink;
            var font = @import("zide_ui").Draw.FontStyle{ .bold = style.bold, .italic = style.italic };
            if (code) if (self.scene.scheme) |scheme| {
                color = ui.rgb(scheme.resolve(c.list.theme, block.lang, run.role));
                font = scheme.fontStyle(c.list.theme, block.lang, run.role);
            };
            if (style.code) {
                const h = run.size + 6 * z;
                try area.fill(rect(box.x - 3 * z, ui.cy(box) - h / 2, run.width + 6 * z, h), ui.alpha(colors.aqua, 0.093), 4 * z);
            }
            if (style.image) try area.icon(rect(box.x - run.size - 4 * z, box.y, run.size, box.height), .image, run.size, colors.sky);
            try area.text(box, .{
                .value = run.text.bytes(doc),
                .face = if (code or style.code) .code else .ui,
                .font_style = font,
                .size = run.size,
                .color = color,
            });
            if (style.strike) try area.hline(box.x, ui.cy(box), run.width, color);
            if (link) {
                try area.hline(box.x, ui.cy(box) + run.size * 0.56, run.width, ui.alpha(color, 0.60));
                _ = try area.hit(box, action, try c.format("{s}\n{s}", .{ run.link.bytes(doc), tip }));
            }
        }
    }
};
