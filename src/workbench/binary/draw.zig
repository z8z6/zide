//! File coordinates are shared by the two panes. The map uses on-disk byte
//! ranges. Virtual addresses and memory-only sizes are labelled separately.
const std = @import("std");
const ui = @import("../interface.zig");
const panel = @import("panel.zig");
const PanelInfo = @import("../panel_info.zig");
const Model = @import("../../editor/binary/model.zig");
const Info = Model.Info;
const Section = Info.Section;
const ranges = @import("ranges.zig");
const rect = ui.rect;
const right = ui.right;
const bottom = ui.bottom;
const f = ui.f;
const alpha = ui.alpha;
const action = panel.action;

fn tr(zh: []const u8, en: []const u8) []const u8 {
    return if (ui.i18n.language() == .zh) zh else en;
}

fn category(info: *const Info) []const u8 {
    return switch (info.kind) {
        .executable => tr("可执行文件", "Executable"),
        .shared => if (info.image_base != null) "DLL" else tr("共享库", "Shared library"),
        .object => tr("目标文件", "Object"),
        .library => if (info.thin_archive) tr("薄归档", "Thin archive") else tr("静态库", "Archive"),
        .core => tr("核心转储", "Core"),
        .unknown => tr("原始字节", "Raw bytes"),
    };
}

fn sectionTitle(info: *const Info) []const u8 {
    return if (info.format == .archive) tr("库成员", "Members") else if (info.segments) tr("加载段", "Segments") else tr("节区", "Sections");
}

fn sectionName(s: *const Section, info: *const Info) []const u8 {
    if (!s.metadata or info.format != .archive) return s.name();
    if (std.mem.eql(u8, s.name(), "//")) return tr("长文件名表", "Long names");
    return tr("符号索引", "Symbol index");
}

fn sectionColor(c: ui.Canvas, s: *const Section, idx: usize) ui.Color {
    const p = c.colors();
    if (s.metadata) return p.muted;
    if (s.member != null) return switch (idx % 4) {
        0 => p.aqua,
        1 => p.sky,
        2 => p.lilac,
        else => p.gold,
    };
    if (s.size == 0) return p.dim;
    if (s.executable) return p.sky;
    if (s.writable) return p.gold;
    return p.aqua;
}

fn role(s: *const Section) []const u8 {
    if (s.external_size != null) return tr("外部成员", "External member");
    if (s.import_record) return tr("导入对象", "Import object");
    if (s.metadata) return tr("元数据", "Metadata");
    if (s.member) |format| return format.label();
    if (s.size == 0 and s.virtual_size != 0) return tr("仅内存", "Memory only");
    if (s.executable) return tr("代码", "Code");
    if (s.writable) return tr("数据", "Data");
    return tr("只读数据", "Read-only data");
}

fn address(c: ui.Canvas, info: *const Info, s: *const Section) ![]const u8 {
    const base = s.address orelse return "";
    return c.format("{s} 0x{X}", .{ if (info.image_base != null) "RVA" else "VA", base });
}

fn tip(c: ui.Canvas, info: *const Info, s: *const Section) ![]const u8 {
    if (s.size == 0) return c.format("{s}   ·   {s} {d} B   ·   {s} 0x{X:0>8}", .{
        s.name(),
        if (s.external_size != null) tr("外部文件", "External file") else tr("内存", "Memory"),
        s.external_size orelse s.virtual_size,
        tr("跳至头部", "Go to header"),
        s.header,
    });
    return c.format("{s}   ·   {s}   ·   0x{X:0>8} – 0x{X:0>8}   ·   {d} B   {s}", .{
        s.name(), role(s), s.offset, s.offset + s.size - 1, s.size, try address(c, info, s),
    });
}

fn summary(c: ui.Canvas, model: *const Model) ![]const u8 {
    const info = &model.info;
    const arch = if (info.machine != null and info.architecture().len == 0)
        try c.format("0x{X:0>4}", .{info.machine.?})
    else
        info.architecture();
    const order = if (info.machine == null) "" else if (info.endian == .little) " LE" else " BE";
    const base = if (info.image_base) |n| try c.format("   ·   {s} 0x{X}", .{ tr("基址", "Base"), n }) else "";
    const entry = if (info.entry) |n| try c.format("   ·   {s} {s} 0x{X}", .{
        tr("入口", "Entry"),
        if (info.image_base != null) "RVA" else "VA",
        n,
    }) else "";
    return c.format("{s}{s}{s}{s}   ·   {d} B{s}{s}", .{
        arch,           order,
        if (arch.len == 0) "" else "   ·   ",
        category(info), model.bytes.len,
        base,           entry,
    });
}

fn top(model: *Model, c: ui.Canvas, bar: ui.Rect, visible: bool, show_info: bool) !void {
    const p = c.colors();
    const info = &model.info;
    try c.coat(bar, p.bar, 0, 0.65);
    try c.hline(bar.x, bottom(bar) - 1, bar.width, p.line);
    var x = bar.x + 10;
    var end = right(bar) - 8;
    if (model.read_only) {
        const region = rect(x, bar.y, 18, bar.height);
        try c.icon(region, .lock, 15, p.gold);
        _ = try c.hit(region, .block, tr("只读", "Read-only"));
        x += 23;
    }
    if (info.sections.items.len > 0 and bar.width >= 160) {
        try c.flatTool(rect(x - 3, bar.y + 5, 24, 24), action(.{ .toggle_list = !visible }), .sidebar, if (visible) tr("隐藏节区列表", "Hide section list") else tr("显示节区列表", "Show section list"), visible);
        x += 28;
    }
    if (bar.width >= 190 or model.go != null) {
        end -= 112;
        const r = rect(end, bar.y + 5, 112, 24);
        const edits = model.go != null;
        const tone = if (model.invalid_offset) p.red else if (edits) p.aqua else p.sub;
        const a = action(if (edits) .confirm else .go);
        const heat = try c.protectedHit(r, a, tr("跳至十六进制文件偏移  ·  Ctrl+G", "Go to hex file offset  ·  Ctrl+G"));
        try c.border(r, if (edits) tone else ui.mix(p.edge, p.muted, heat), 4, p.field);
        const value = if (model.go) |len|
            try c.format("0x{s}_", .{model.digits[0..len]})
        else
            try c.format("0x{X:0>8}", .{model.cursor});
        try c.code(rect(r.x + 8, r.y, r.width - 26, r.height), value, 12.5, tone);
        try c.icon(rect(right(r) - 24, r.y, 20, r.height), if (edits) .enter else .crosshair, 14, tone);
        end -= 9;
    } else {
        end -= 24;
        try c.flatTool(rect(end, bar.y + 5, 24, 24), action(.go), .crosshair, tr("跳至偏移", "Go to offset"), false);
    }
    if (model.dirty() and end - x >= 124) {
        const label = try c.format("{s} {d} B", .{ tr("已改", "Edited"), model.modified_count });
        const w = c.font(.ui, 11.5).width(label) + 17;
        end -= w;
        const r = rect(end, bar.y + 6, w, 22);
        const heat = try c.protectedHit(r, action(.next_change), tr("查看下一处修改", "Go to next changed byte"));
        try c.fill(r, alpha(p.gold, 0.13 + heat * 0.13), 4);
        try c.center(r, label, 11.5, p.gold);
        end -= 8;
    }
    if (end - x < 22) return;
    const warning = if (model.invalid_offset)
        tr("偏移超出文件范围", "Offset outside file")
    else if (info.malformed)
        tr("部分文件头或范围无效，已跳过无法解析的区域", "Some headers or ranges are invalid. Unreadable regions were skipped.")
    else if (info.limited)
        tr("节区预览已达到上限", "Section preview limit reached")
    else
        null;
    try PanelInfo.button(c, rect(x - 3, bar.y + 5, 24, 24), .hex, show_info, warning);
    x += 27;
    if (end - x >= 24) {
        try c.flatTool(rect(x - 3, bar.y + 5, 24, 24), action(.{ .byte = 0 }), .file_start, tr("跳至文件开头", "Go to file start"), false);
        x += 27;
    }
    if (info.entryOffset()) |off| {
        if (end - x >= 24) try c.flatTool(rect(x - 3, bar.y + 5, 24, 24), action(.{ .code = off }), .entry_point, tr("跳至程序入口", "Go to entry point"), false);
    }
}

fn map(model: *const Model, c: ui.Canvas, region: ui.Rect) !void {
    const p = c.colors();
    const b = rect(region.x + 10, region.y + 6, region.width - 20, region.height - 12);
    if (b.empty() or model.bytes.len == 0) return;
    try c.fill(b, alpha(p.muted, 0.12), 3);
    const track = panel.Track{ .x = b.x, .width = b.width };
    const pointer = c.controls.pointer;
    const hit = rect(b.x - 3, b.y - 4, b.width + 6, b.height + 8);
    const hovered = c.interactive and hit.contains(pointer);
    const pos = track.offset(pointer.x, model.bytes.len);
    const under = if (hovered) model.info.sectionAt(pos) else null;
    const scrub = action(.{ .scrub = track });
    const dragging = scrub.same(c.controls.pressed);
    const hint = if (!hovered or dragging) "" else if (under) |i| try tip(c, &model.info, &model.info.sections.items[i]) else try c.format("0x{X}", .{pos});
    _ = try c.hit(hit, scrub, hint);
    const scale = b.width / f(model.bytes.len);
    const area = c.clipped(b);
    var last: f32 = -1;
    for (model.info.sections.items, 0..) |*s, idx| {
        if (s.size == 0) continue;
        const x = @round(f(s.offset) * scale);
        const w = @max(1, @round(f(s.offset + s.size) * scale) - x);
        const selected = idx == model.selected_section;
        if (!selected and w <= 1 and x == last) continue;
        last = x;
        const r = rect(b.x + x, b.y, w - @as(f32, if (w >= 4) 1 else 0), b.height);
        const color = sectionColor(c, s, idx);
        try area.fill(r, alpha(color, if (selected) 0.48 else if (under == idx) 0.4 else 0.24), @min(3, r.width / 4));
        try area.hline(r.x, bottom(r) - 1, r.width, alpha(color, if (selected) 1 else 0.64));
        if (r.width > 46) try area.fittedTitle(rect(r.x + 6, r.y, r.width - 12, r.height), sectionName(s, &model.info), 11, .code, p.ink);
    }
    const cursor = track.position(model.cursor, model.bytes.len);
    const ink = if (dragging) p.aqua else p.ink;
    try c.fill(rect(cursor - 1, b.y - 2, 2, b.height + 4), ink, 1);
    const radius: f32 = if (dragging or hovered) 4 else 3;
    try c.fill(rect(cursor - radius, b.y - radius, 2 * radius, 2 * radius), ink, radius);
}

fn textRight(c: ui.Canvas, b: ui.Rect, text: []const u8, size: f32, color: ui.Color) !void {
    try c.text(b, .{ .value = text, .size = size, .color = color, .right = true, .face = .code });
}

fn sections(model: *Model, canvas: ui.Canvas, b: ui.Rect, area: panel.Area) !void {
    const c = canvas.clipped(b);
    const p = c.colors();
    const info = &model.info;
    const count = info.sections.items.len;
    const heading = rect(b.x, b.y, b.width, 26);
    try c.fill(heading, alpha(p.sub, 0.053), 0);
    const displayed = if (info.format == .archive) info.member_count else count;
    const label = try c.format("{s}  {d}{s}", .{ sectionTitle(info), displayed, if (info.limited) "+" else "" });
    try c.strong(rect(heading.x + 11, heading.y, @min(132, b.width - 12), heading.height), label, 11.5, p.sub);
    const wide = b.width >= 365;
    const show_address = b.width >= 550;
    if (wide) {
        try c.label(rect(right(b) - 188, b.y, 94, 26), tr("文件偏移", "File offset"), 11, p.muted);
        try c.label(rect(right(b) - 95, b.y, 82, 26), tr("大小 (B)", "Size (B)"), 11, p.muted);
        if (show_address) try c.label(rect(right(b) - 345, b.y, 143, 26), tr("地址 / 类型", "Address / type"), 11, p.muted);
    }
    const view = rect(b.x, bottom(heading), b.width, b.height - heading.height);
    const content = c.clipped(view);
    const line_height: f32 = if (wide) 31 else 43;
    const state = panel.begin(model, area, view, line_height);
    if (count == 0) {
        try content.center(view, tr("没有可用的节区", "No sections available"), 12, p.muted);
        return;
    }
    for (state.first..@min(count, state.first + state.visible + 1)) |i| {
        const s = &info.sections.items[i];
        const row = rect(view.x + 3, view.y + f(i - state.first) * line_height, view.width - 13, line_height);
        const color = sectionColor(c, s, i);
        const selected = model.selected_section == i;
        const heat = try content.hit(row, action(.{ .section = i }), try tip(c, info, s));
        if (selected or heat > 0) try content.fill(row.inset(1), alpha(color, if (selected) 0.15 else 0.07 * heat), 4);
        const mark = rect(row.x + 8, row.y + (if (wide) @as(f32, 11) else 8), 7, 7);
        if (info.codeRange(s) != null)
            try content.icon(rect(mark.x - 4, mark.y - 4, 15, 15), .instructions, 13, color)
        else
            try content.fill(mark, color, 2);
        const start = row.x + 23;
        const end = if (show_address) right(b) - 350 else if (wide) right(b) - 194 else right(row) - 3;
        const width = end - start;
        const title = rect(start, row.y, width, if (wide) 28 else 22);
        try content.fittedTitle(title, sectionName(s, info), 12, .code, if (selected) p.ink else p.sub);
        const offset = if (s.size != 0) try c.format("0x{X:0>8}", .{s.offset}) else "—";
        const size = try c.format("{d}", .{s.size});
        if (wide) {
            try content.code(rect(right(b) - 188, row.y, 94, 28), offset, 11.5, p.muted);
            try textRight(content, rect(right(b) - 103, row.y, 81, 28), size, 11.5, p.sub);
            if (show_address) {
                const detail = if (s.address != null) try address(c, info, s) else role(s);
                try content.fittedTitle(rect(right(b) - 345, row.y, 145, 28), detail, 11, .code, p.muted);
            }
        } else {
            const detail = if (s.external_size) |len|
                try c.format("{s}  {d} B", .{ tr("外部文件", "External file"), len })
            else if (s.size == 0)
                try c.format("{s}  {d} B", .{ tr("内存", "Memory"), s.virtual_size })
            else
                try c.format("{s}   {s} B", .{ offset, size });
            try content.fittedTitle(rect(start, row.y + 20, width, 16), detail, 10.5, .code, p.muted);
        }
        // Each miniature bar uses the same origin and scale as the file map.
        if (width > 0 and s.size != 0) {
            const ratio = width / f(@max(1, model.bytes.len));
            const y = bottom(row) - 4;
            try content.hline(start, y, width, alpha(p.muted, 0.13));
            try content.fill(rect(start + f(s.offset) * ratio, y - 1, @max(1, f(s.size) * ratio), 2), alpha(color, 0.78), 1);
        }
    }
    try panel.scrollbar(model, area, content);
}

const glyphs = "0123456789ABCDEF";
const byte_text = blk: {
    @setEvalBranchQuota(4000);
    var result: [256][3]u8 = undefined;
    for (&result, 0..) |*s, n| s.* = .{ glyphs[n >> 4], glyphs[n & 15], if (n >= 32 and n < 127) @intCast(n) else '.' };
    break :blk result;
};

const Grid = struct {
    cell: f32,
    pitch: f32,
    height: f32,
    columns: usize,
    offset_width: f32,
    hex_x: f32,
    ascii_x: ?f32,

    fn hexAt(g: Grid, col: usize) f32 {
        return g.hex_x + g.pitch * f(col) + g.cell * f(col / 8);
    }

    fn layout(b: ui.Rect, font: f32) Grid {
        const cell = @import("zide_ui").columns.cellWidth(font);
        const offset_width = if (b.width < 14 * cell + 24) 0 else 8 * cell + 20;
        const room = b.width - offset_width - 19;
        var columns: usize = 16;
        // Narrow the gaps a little before halving the number of columns.
        // Keeping a pair of hex digits on the same cell is the hard limit.
        while (columns > 1 and (3.5 * f(columns) + 3) * cell > room) columns /= 2;
        const gap = if (columns == 16) cell else 0;
        const ascii_width = (f(columns) + 2) * cell;
        const pitch = std.math.clamp((room - gap - ascii_width) / f(columns), 2.5 * cell, 3.25 * cell);
        const hex_width = f(columns) * pitch + gap;
        const x = b.x + offset_width + 6;
        return .{
            .cell = cell,
            .pitch = pitch,
            .height = @ceil(font * 1.52),
            .columns = columns,
            .offset_width = offset_width,
            .hex_x = x,
            .ascii_x = if (room + 0.01 >= hex_width + ascii_width) x + hex_width + 2 * cell else null,
        };
    }
};

fn codeCell(c: ui.Canvas, r: ui.Rect, text: []const u8, size: f32, color: ui.Color) !void {
    try c.text(r, .{ .value = text, .face = .editor, .centered = true, .size = size, .color = color });
}

fn grid(model: *Model, canvas: ui.Canvas, b: ui.Rect, size: f32, span: ?panel.InstructionSpan) !void {
    const p = canvas.colors();
    const g = Grid.layout(b, size);
    if (model.columns != g.columns) {
        const old_row = model.cursor / model.columns;
        const was_visible = old_row >= model.grid.first and old_row < model.grid.first + model.grid.visible;
        model.grid.first = model.grid.first * model.columns / g.columns;
        model.columns = g.columns;
        model.grid.reveal = model.grid.reveal or was_visible;
    }
    const head = rect(b.x, b.y, b.width, 26);
    const frame = canvas.clipped(b);
    try frame.fill(head, alpha(p.sub, 0.053), 0);
    if (g.offset_width > 0) try frame.label(rect(b.x + 10, b.y, g.offset_width - 12, head.height), tr("文件偏移", "Offset"), 11, p.muted);
    for (0..g.columns) |col| {
        const r = rect(g.hexAt(col), b.y, g.pitch, head.height);
        try codeCell(frame, r, byte_text[col][0..2], @min(12, size), if (col == model.cursor % g.columns) p.sky else p.muted);
    }
    if (g.ascii_x) |x| {
        if (g.columns >= 4) try frame.code(rect(x, b.y, g.cell * f(g.columns) + 6, head.height), "ASCII", 11, p.muted);
        try frame.vline(x - g.cell, b.y, b.height, p.line);
    }
    if (g.offset_width > 0) try frame.vline(b.x + g.offset_width, b.y, b.height, p.line);
    const view = rect(b.x, bottom(head), b.width, b.height - head.height);
    const c = frame.clipped(view);
    const state = panel.begin(model, .grid, view, g.height);
    const total = (model.bytes.len + g.columns - 1) / g.columns;
    for (state.first..@min(total, state.first + state.visible + 1)) |i| {
        const off = i * g.columns;
        const y = view.y + f(i - state.first) * g.height;
        const here = model.cursor / g.columns == i;
        if (here) try c.fill(rect(view.x, y, view.width, g.height), alpha(p.sky, 0.055), 0);
        if (g.offset_width > 0) {
            const label = rect(b.x + 10, y, g.offset_width - 16, g.height);
            try c.code(label, try c.format("{X:0>8}", .{off}), size * 0.87, if (here) p.sky else p.muted);
            _ = try c.hit(label, action(.{ .byte = off }), "");
        }
        // Draw one unbroken band per row. A multi-byte instruction can
        // cross both the group-of-eight gap and the line break.
        if (span) |inst| {
            const lo = @max(off, inst.first);
            const hi = @min(off + g.columns, inst.end);
            if (lo < hi) {
                const x = g.hexAt(lo - off);
                const width = g.hexAt(hi - off - 1) + g.pitch - x;
                const fill = alpha(p.gold, 0.20);
                try c.fill(rect(x, y, width, g.height).inset(1), fill, 3);
                if (g.ascii_x) |ascii| try c.fill(rect(ascii + f(lo - off) * g.cell, y + 1, f(hi - lo) * g.cell, g.height - 2), fill, 2);
            }
        }
        for (off..@min(off + g.columns, model.bytes.len)) |idx| {
            const col = idx - off;
            const value = model.bytes[idx];
            const row = &byte_text[value];
            const changed = value != model.original[idx];
            const selected = model.cursor == idx;
            const linked = if (span) |inst| idx >= inst.first and idx < inst.end else false;
            const a = action(.{ .byte = idx });
            const hex = rect(g.hexAt(col), y, g.pitch, g.height);
            const hint = if (changed) try c.format("0x{X:0>8}    {s} → {s}", .{
                idx, byte_text[model.original[idx]][0..2], row[0..2],
            }) else if (linked) try c.format("0x{X:0>8}   ·   PC 0x{X}   ·   {d}/{d}", .{
                idx, span.?.pc, idx - span.?.first + 1, span.?.end - span.?.first,
            }) else "";
            const heat = try c.hit(hex, a, hint);
            const tone = if (changed or linked) p.gold else p.sky;
            const lit = selected or heat > 0 or changed;
            const wash = alpha(tone, if (selected) 0.34 else if (changed) 0.12 else heat * 0.085);
            if (lit) try c.fill(hex.inset(1), wash, 3);
            if (selected) try c.hline(hex.x + 3, bottom(hex) - 2, hex.width - 6, tone);
            const str = if (selected and model.pending != null)
                try c.format("{c}_", .{glyphs[model.pending.?]})
            else
                row[0..2];
            const color = if (changed) p.gold else if (value == 0 and !selected and !linked) p.dim else p.ink;
            try codeCell(c, hex, str, size, color);
            if (g.ascii_x) |x| {
                const ascii = rect(x + f(col) * g.cell, y, g.cell, g.height);
                _ = try c.hit(ascii, a, hint);
                if (lit) try c.fill(ascii, wash, 1);
                try codeCell(c, ascii, row[2..], size, if (changed or selected or linked) color else if (value < 32 or value >= 127) p.dim else p.sub);
            }
        }
    }
    try panel.scrollbar(model, .grid, c);
}

fn footer(model: *const Model, c: ui.Canvas, b: ui.Rect) !void {
    const p = c.colors();
    try c.hline(b.x, b.y, b.width, p.line);
    if (model.bytes.len == 0) return;
    const pos = model.cursor;
    const byte = model.bytes[pos];
    const changed = byte != model.original[pos];
    const value = if (changed)
        try c.format("{s} → {s}", .{ byte_text[model.original[pos]][0..2], byte_text[byte][0..2] })
    else
        try c.format("0x{s}", .{byte_text[byte][0..2]});
    const details = try c.format("{s}   ·   {d}   ·   {b:0>8}", .{ value, byte, byte });
    const w = c.font(.code, 11.5).width(details);
    const status = if (model.invalid_offset) tr("偏移超出文件范围", "Offset outside file") else if (model.read_only) tr("只读", "Read-only") else "";
    const reserve = if (status.len != 0) c.font(.ui, 11.5).width(status) + 19 else 0;
    const end = right(b) - 8 - reserve;
    const start = b.x + 10 + w + 18;
    if (end > b.x + w + 10) try c.code(rect(b.x + 10, b.y, w + 1, b.height), details, 11.5, if (changed) p.gold else p.sub);
    if (model.selected_section) |index| {
        if (end - start > 52 and index < model.info.sections.items.len) {
            const s = &model.info.sections.items[index];
            const text = if (s.size == 0)
                try c.format("{s} · {s}", .{ sectionName(s, &model.info), role(s) })
            else
                try c.format("{s} + 0x{X}", .{ sectionName(s, &model.info), pos -| s.offset });
            const width = @min(200, end - start, c.font(.code, 11.5).width(text) + 4);
            const area = rect(start, b.y, width, b.height);
            _ = try c.hit(area, action(.{ .section = index }), try tip(c, &model.info, s));
            try c.fittedTitle(area, text, 11.5, .code, sectionColor(c, s, index));
        }
    }
    if (status.len != 0) try c.fittedTitle(rect(@max(b.x, end), b.y, @min(b.width, reserve), b.height), status, 11.5, .ui, if (model.invalid_offset) p.red else p.muted);
}

pub fn editor(model: *Model, c: ui.Canvas, b: ui.Rect, font: f32, span: ?panel.InstructionSpan, show_info: bool) !void {
    if (b.empty()) return;
    _ = try c.hit(b, action(.cancel), "");
    const have_sections = model.info.sections.items.len > 0;
    const list = have_sections and (model.show_list orelse (b.width >= 900));
    const bar = rect(b.x, b.y, b.width, 34);
    try top(model, c, bar, list, show_info);
    const area = PanelInfo.split(rect(b.x, bottom(bar), b.width, @max(0, b.height - bar.height)), show_info);
    if (area.info) |r| try PanelInfo.line(c, r, model.info.format.label(), try summary(c, model));
    const map_height: f32 = if (have_sections and area.body.height > 95) 32 else 0;
    if (map_height > 0) try map(model, c, rect(b.x, area.body.y, b.width, map_height));
    const foot_height: f32 = if (show_info and area.body.height - map_height > 72) 27 else 0;
    const body = rect(b.x, area.body.y + map_height, b.width, area.body.height - map_height - foot_height);
    const side_by_side = b.width >= 570;
    const list_width = if (list and side_by_side) std.math.clamp(b.width * 0.23, 192, 270) else 0;
    const list_height = if (list and !side_by_side) @min(150, body.height * 0.4) else 0;
    if (list) {
        const sidebar = rect(body.x, body.y, if (side_by_side) list_width else body.width, if (side_by_side) body.height else list_height);
        try sections(model, c, sidebar, .list);
        if (side_by_side) try c.vline(right(sidebar) - 1, sidebar.y, sidebar.height, c.colors().line);
    } else model.list.width = 0;
    try grid(model, c, rect(body.x + list_width, body.y + list_height, body.width - list_width, body.height - list_height), font, span);
    if (foot_height > 0) try footer(model, c, rect(b.x, bottom(b) - foot_height, b.width, foot_height));
}

pub fn graph(model: *Model, c: ui.Canvas, b: ui.Rect, show_info: bool) !void {
    if (b.empty()) return;
    _ = try c.hit(b, action(.cancel), "");
    const map_height: f32 = if (b.height > 80) 40 else 0;
    if (map_height > 0) try map(model, c, rect(b.x, b.y, b.width, map_height));
    const y = b.y + map_height;
    const info = &model.info;
    const available = bottom(b) - y;
    const detail_height: f32 = if (show_info and info.sections.items.len != 0 and info.format != .archive and available >= 204)
        (if (b.width < 425) @as(f32, 100) else 82)
    else
        0;
    try sections(model, c, rect(b.x, y, b.width, available - detail_height), .graph);
    if (detail_height == 0) return;
    var current = model.selected_section orelse 0;
    if (c.controls.hover) |hover| if (hover == .binary and hover.binary == .section) {
        current = hover.binary.section;
    };
    if (current < info.sections.items.len)
        try ranges.detail(c, rect(b.x, bottom(b) - detail_height, b.width, detail_height), info, &info.sections.items[current], .section);
}
