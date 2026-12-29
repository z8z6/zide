//! Clang's bit offsets drive both the proportional strip and the field table.
//! Gaps without a safe interpretation are shown separately from padding.
const translate = @import("../../strings.zig").tr;
const std = @import("std");
const ui = @import("../interface.zig");
const Scene = @import("scene.zig");
const Layout = @import("../../editor/record_layout/root.zig");
const rect = ui.rect;
const Str = []const u8;
const row_height = 26;
const header_height = 103;

pub fn locate(scene: Scene, hit: Scene.Hit, _: bool) ?Scene.Destination {
    if (hit == .step) return .{ .position = scene.cache.classes.neighbor(hit.step) orelse return null };
    const layout = scene.cache.memory.value() orelse return null;
    if (hit.node >= layout.rows.len) return null;
    const pos = layout.rows[hit.node].source orelse return null;
    if (pos > scene.doc.text().len) return null;
    return .{ .position = pos };
}

fn limit(scene: Scene, count: usize) f32 {
    return @max(0, ui.f(count) * row_height - @max(0, scene.view.bounds.height - header_height));
}

pub fn input(scene: Scene, event: Scene.Gesture) void {
    const layout = scene.cache.memory.value() orelse return;
    const y = &scene.view.pan.y;
    const offset = switch (event) {
        .wheel => |w| y.* - w.delta * row_height * 3,
        .begin_drag => {
            scene.view.grab.y = y.*;
            return;
        },
        .drag => |d| scene.view.grab.y + d.dy,
        .reset => 0,
        .zoom => return,
    };
    y.* = std.math.clamp(offset, -limit(scene, layout.rows.len), 0);
}

fn reason(err: anyerror) Str {
    return switch (err) {
        error.LayoutToolMissing, error.LayoutToolIncompatible => translate(.compatible_clang_layout_tools_were_not_found),
        error.IncompleteRecord => translate(.a_complete_instantiated_type_definition_is_required),
        error.RecordTooLarge => translate(.too_many_fields_in_this_type),
        else => translate(.cannot_determine_layout_check_compiler_flags_and_include),
    };
}

pub fn paint(scene: Scene, c: ui.Canvas, region: ui.Rect) !Scene.Caption {
    const types = &scene.cache.classes;
    const ty = types.selected() orelse return .{ .title = translate(.class_layout) };
    const cache = &scene.cache.memory;
    try cache.update(scene, ty, c.time);
    scene.view.begin(region, std.hash.Wyhash.hash(scene.file, std.mem.asBytes(&ty.start)), 1);
    var caption = Scene.Caption{
        .title = ty.display orelse ty.name,
        .previous = types.neighbor(false) != null,
        .next = types.neighbor(true) != null,
        .step_tips = .{ .previous = translate(.previous_type), .next = translate(.next_type) },
    };
    const result = cache.value();
    if (cache.failure) |err| {
        caption.warning = true;
        caption.empty = reason(err);
        if (result) |layout| if (layout.diagnostic.len != 0) {
            const box = rect(region.x + 15, ui.cy(region) + 27, @max(0, region.width - 30), 22);
            try c.fittedTitle(box, layout.diagnostic, 12, .code, c.colors().gold);
            _ = try c.hit(box, .block, layout.diagnostic);
        };
        return caption;
    }
    const layout = result orelse {
        caption.empty = translate(.analyzing_memory_layout);
        return caption;
    };
    caption.detail = layout.target;
    try draw(scene, c, region, layout);
    return caption;
}

fn amount(c: ui.Canvas, bits: u64) !Str {
    if (bits % 8 == 0) return c.format("{d} B", .{bits / 8});
    if (bits < 8) return c.format("{d} bit", .{bits});
    return c.format("{d} B + {d} bit", .{ bits / 8, bits % 8 });
}

fn rowName(row: Layout.Row) Str {
    return switch (row.kind) {
        .implicit => translate(.implicit_unclassified),
        .padding => translate(.padding),
        .base => translate(.base_class),
        .virtual_base => translate(.virtual_base),
        .field, .bit_field => if (row.name.len == 0) translate(.unnamed_field) else row.name,
    };
}

fn tint(c: ui.Canvas, row: Layout.Row, i: usize) ui.Color {
    const colors = c.colors();
    return switch (row.kind) {
        .implicit => colors.muted,
        .padding => c.tone(0x50525a, 0xbabdc6),
        .base, .virtual_base => colors.lilac,
        .field, .bit_field => switch (i % 4) {
            0 => colors.sky,
            1 => colors.gold,
            2 => colors.aqua,
            else => colors.lilac,
        },
    };
}

fn badge(c: ui.Canvas, b: ui.Rect, title: Str, value: Str) !void {
    const w = @min(b.width * 0.48, c.font(.ui, 11.5).width(title) + 6);
    try c.fittedTitle(rect(b.x, b.y, w, b.height), title, 11.5, .ui, c.colors().muted);
    try c.fittedTitle(rect(b.x + w, b.y, b.width - w - 3, b.height), value, 12.5, .code, c.colors().ink);
}

fn draw(scene: Scene, c: ui.Canvas, region: ui.Rect, layout: *const Layout) !void {
    if (region.width < 80 or region.height < 8) return;
    const colors = c.colors();
    const x = region.x + 12;
    const width = region.width - 24;
    const w = width / 3;
    try badge(c, rect(x, region.y + 2, w, 28), translate(.size), try amount(c, layout.size * 8));
    try badge(c, rect(x + w, region.y + 2, w, 28), translate(.align_label), try amount(c, @as(u64, layout.alignment) * 8));
    const unknown = layout.has_bases or layout.has_implicit or (layout.rows.len == 1 and layout.rows[0].kind == .implicit);
    try badge(c, rect(x + 2 * w, region.y + 2, w, 28), translate(.padding), if (unknown) "—" else try amount(c, layout.padding));
    const strip = rect(x, region.y + 34, width, 24);
    try c.fill(strip, colors.field, 3);
    const unit = width / ui.f(layout.size * 8);
    const view = scene.view;
    const position = scene.doc.caret.pos;
    const line_start = scene.doc.startOf(scene.doc.rowAt(position));
    var active: ?usize = null;
    for (layout.rows, 0..) |row, i| {
        if (row.source) |pos| {
            if (pos >= line_start and pos <= position) active = i;
        }
        if (row.bits == 0) continue;
        const start = x + unit * ui.f(row.offset);
        const end = @min(x + width, x + unit * ui.f(row.end()));
        const b = rect(start, strip.y, @max(0, end - start - 0.8), strip.height);
        if (b.width <= 0) continue;
        const name = rowName(row);
        // Link the strip and the table by row, including distinct padding
        // ranges. Non-source rows can be panned but have no jump target.
        const hot = try c.hit(b, .{ .graph_node = i }, name);
        const color = tint(c, row, i);
        try c.fill(b, ui.alpha(color, 0.32 + hot * 0.2), 2);
        try c.fill(rect(b.x, b.y, b.width, 2), color, 1);
        if (b.width > c.font(.ui, 11).width(name) + 8) try c.center(b, name, 11, colors.ink);
    }
    const rule_y = region.y + 60;
    try c.label(rect(x, rule_y, 36, 15), "0", 10, colors.muted);
    const end_label = try c.format("+0x{X}", .{layout.size});
    const end_w = c.font(.ui, 10).width(end_label) + 1;
    try c.label(rect(x + width - end_w, rule_y, end_w, 15), end_label, 10, colors.muted);
    const table = rect(region.x, region.y + header_height, region.width, @max(0, region.height - header_height));
    const narrow = width < 360;
    const offset_w = @min(82, width * 0.23);
    const size_w = @min(91, width * 0.21);
    const align_w = @min(84, width * 0.19);
    const name_w = (width - offset_w - size_w - align_w) * (if (narrow) @as(f32, 1) else 0.53);
    const xs = [_]f32{ x, x + offset_w, x + offset_w + name_w, x + width - align_w - size_w, x + width - align_w, x + width };
    const labels = [_]Str{ translate(.offset), translate(.fields), translate(.types), translate(.size), translate(.type_align) };
    for (labels, 0..) |label, i| {
        if (narrow and i == 2) continue;
        const cell = rect(xs[i], table.y - 25, xs[i + 1] - xs[i] - 3, 23);
        try c.fittedTitle(cell, label, 11.5, .ui, colors.muted);
        if (i == 4) _ = try c.hit(cell, .block, translate(.natural_alignment_of_the_field_type_the_offset));
    }
    try c.hline(region.x, table.y - 1, region.width, colors.line);
    if (table.empty()) return;
    const area = c.clipped(table);
    const overflow = limit(scene, layout.rows.len);
    if (active != view.followed) {
        view.followed = active;
        if (active) |i| {
            const y = ui.f(i) * row_height;
            if (y + view.pan.y < 0 or y + view.pan.y + row_height > table.height) view.pan.y = -y + table.height * 0.4;
        }
    }
    view.pan.y = std.math.clamp(view.pan.y, -overflow, 0);
    var highlight = area.listHighlight(@src(), .{ .radius = 4 });
    for (layout.rows, 0..) |row, i| {
        const y = table.y + view.pan.y + ui.f(i) * row_height;
        if (y >= ui.bottom(table)) break;
        if (y + row_height <= table.y) continue;
        const b = rect(region.x + 4, y + 1, region.width - 8, row_height - 2);
        const name = rowName(row);
        const is_gap = row.kind == .padding or row.kind == .implicit;
        const size = try amount(c, row.bits);
        const offset = if (row.offset % 8 == 0) try c.format("+0x{X:0>2}", .{row.offset / 8}) else try c.format("+0x{X:0>2}:{d}", .{ row.offset / 8, row.offset % 8 });
        const align_value = if (row.alignment == 0) "—" else try c.format("{d} B", .{row.alignment});
        const info = if (row.kind == .implicit) translate(.may_contain_abi_data_or_base_storage_excluded) else if (row.kind == .base or row.kind == .virtual_base) translate(.standalone_base_size_subobjects_can_overlap) else row.type_name;
        const tip = try c.format("{s}  {s}  ·  {s}  {s}", .{ name, info, offset, size });
        _ = try area.listItem(&highlight, b, .{ .graph_node = i }, tip);
        if (active == i) try area.fill(b, ui.alpha(colors.ink, 0.075), 4);
        const mark = tint(c, row, i);
        try area.fill(rect(xs[1], y + 9, 7, 8), mark, 2);
        const values = [_]Str{ offset, name, row.type_name, size, align_value };
        for (values, 0..) |value, col| {
            if (narrow and col == 2) continue;
            const pad: f32 = if (col == 1) 12 else 0;
            const cell = rect(xs[col] + pad, y, xs[col + 1] - xs[col] - pad - 3, row_height);
            if (cell.width > 4) try area.fittedTitle(cell, value, 12, if (col == 1 and row.kind != .field) .ui else .code, if (is_gap) colors.muted else if (col == 1) colors.ink else colors.sub);
        }
    }
    try highlight.paint();
    if (overflow > 0) {
        const h = @min(table.height, @max(22, table.height * table.height / (table.height + overflow)));
        try area.fill(rect(ui.right(region) - 6, table.y - view.pan.y / overflow * (table.height - h), 4, h), c.scrollThumb(0, false), 2);
    }
}
