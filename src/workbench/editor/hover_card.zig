//! Shared layout for Ctrl+I and the non-modal code tooltip. Only the caller
//! of the explicit popup installs a hit region.
const std = @import("std");
const ui = @import("../interface.zig");
const Preview = @import("../../editor/inspection.zig");
const Scheme = @import("../../editor/colors.zig");
const Runs = @import("../../editor/syntax_runs.zig");
const columns = @import("zide_ui").columns;
const rect = ui.rect;

pub const Style = struct {
    scheme: *const Scheme,
    background: @import("zide_ui").Draw.Rectangle,
    font_size: f32,
};

const Row = struct {
    // Wrapped fragments refer to the full physical line for lexing.
    line: []const u8,
    base: usize,
    start: usize,
    end: usize,
    y: f32,
    code: bool,
    indent: f32,

    fn value(self: Row) []const u8 {
        return self.line[self.start..self.end];
    }
};

const pad_x = 9;
const pad_y = 5;
const gap = 11;

// Prefer an argument or base-class boundary to leaving punctuation such as
// "*>," alone on the next line of a long C++ declaration.
fn codeBreak(line: []const u8, fit: usize) usize {
    if (fit == line.len) return fit;
    const prefix = line[0..fit];
    if (std.mem.find(u8, prefix, " : ")) |i| {
        if (i > fit / 3) return i + 2;
    }
    if (std.mem.findLast(u8, prefix, ", ")) |i| {
        if (i > fit / 2) return i + 1;
    }
    return fit;
}

const Layout = struct {
    rows: [16]Row = undefined,
    count: usize = 0,
    height: f32 = pad_y,
    width: f32 = 0,
    clipped: bool = false,

    fn add(self: *Layout, text: []const u8, code: bool, font: anytype, line_height: f32, room: f32, space: f32) void {
        if (self.clipped or text.len == 0) return;
        var lines = std.mem.splitScalar(u8, text, '\n');
        var section: f32 = if (self.count > 0) 6 else 0;
        var base: usize = 0;
        while (lines.next()) |raw| {
            defer base += raw.len + 1;
            const line = std.mem.trimEnd(u8, raw, " \t\r");
            if (line.len == 0) {
                section = 5;
                continue;
            }
            const leading = line.len - std.mem.trimStart(u8, line, " \t").len;
            var start = leading;
            const inset = @min(room * 0.18, font.width("    "));
            while (start < line.len) {
                if (self.count == self.rows.len or self.height + section + line_height + pad_y > space) {
                    self.clipped = true;
                    return;
                }
                const indent = if (start != leading) inset else @min(inset, font.width(line[0..leading]));
                const fit = font.lineEnd(line[start..], room - indent);
                const n = if (code) codeBreak(line[start..], fit) else fit;
                if (n == 0) {
                    self.clipped = true;
                    return;
                }
                const visible = std.mem.trimEnd(u8, line[start..][0..n], " \t");
                if (visible.len > 0) {
                    self.height += section;
                    section = 0;
                    self.rows[self.count] = .{ .line = line, .base = base, .start = start, .end = start + visible.len, .y = self.height, .code = code, .indent = indent };
                    self.width = @max(self.width, indent + font.width(visible));
                    self.height += line_height;
                    self.count += 1;
                }
                start += n;
                while (start < line.len and std.ascii.isWhitespace(line[start])) start += 1;
            }
        }
    }
};

pub fn draw(c: ui.Canvas, anchor: ui.Rect, preview: *const Preview, style: Style) !ui.Rect {
    const area = c.clip.inset(6);
    const below = ui.bottom(area) - ui.bottom(anchor) - gap;
    const above = anchor.y - area.y - gap;
    const space = @max(above, below);
    const size = std.math.clamp(style.font_size, 11, 32);
    const note_size = std.math.clamp(size * 0.87, 11.8, 19);
    const line_height = @ceil(size * 1.38);
    const note_height = @ceil(note_size * 1.44);
    const room = @min(@max(550, size * 43), area.width - 2 * pad_x);
    if (room < 18 or space < @min(note_height, line_height) + 2 * pad_y) return .{};

    const code_font = c.font(.editor, size);
    const note_font = c.font(.ui, note_size);
    var layout = Layout{};
    layout.add(preview.signature(), true, code_font, line_height, room, space);
    layout.add(preview.notes(), false, note_font, note_height, room, space);
    if (layout.count == 0) return .{};
    if (layout.clipped) {
        const last = &layout.rows[layout.count - 1];
        const font = if (last.code) code_font else note_font;
        const dots = font.width("…");
        last.end = last.start + font.lineEnd(last.value(), room - dots - last.indent);
        layout.width = @max(layout.width, last.indent + font.width(last.value()) + dots);
    }

    const h = layout.height + pad_y;
    const w = @min(area.width, @ceil(layout.width) + 2 * pad_x);
    const x = std.math.clamp(anchor.x - pad_x, area.x, @max(area.x, ui.right(area) - w));
    const top = if (below >= h) ui.bottom(anchor) + gap else anchor.y - h - gap;
    const bounds = rect(x, top, w, h);

    // Match the ZSS panel and grain. Only the outside of the opaque text
    // area feathers into the document, without an outline or drop shadow.
    const panel = style.background;
    const tint = ui.mix(panel.color, c.tone(0x686972, 0xc9d4e6), if (c.list.theme == .light) 0.13 else 0.095);
    try c.softFill(bounds, ui.alpha(tint, 1), .{ .x = 32, .y = gap }, if (panel.material == .matte) panel.intensity else 0);
    const body = c.clipped(bounds);
    const palette = style.scheme.palette(c.list.theme, preview.lang);
    var runs = Runs{};
    for (layout.rows[0..layout.count], 0..) |row, i| {
        const height = if (row.code) line_height else note_height;
        const r = rect(x + pad_x + row.indent, top + row.y, w - 2 * pad_x - row.indent, height);
        if (row.code) {
            runs.snippet(preview.lang, preview.signature(), row.base, row.line, row.start, row.end);
            const cell = columns.cellWidth(size);
            while (runs.next()) |piece| {
                const dx = ui.f(piece.column) * cell;
                try body.text(rect(r.x + dx, r.y, r.width - dx, r.height), .{
                    .value = piece.value,
                    .face = .editor,
                    .size = size,
                    .color = palette.color(piece.role),
                    .font_style = palette.font(piece.role),
                });
            }
        } else {
            const color = if (std.mem.startsWith(u8, row.value(), "//")) palette.color(.comment) else ui.mix(c.colors().sub, c.colors().ink, 0.42);
            try body.label(r, row.value(), note_size, color);
        }
        if (layout.clipped and i + 1 == layout.count) {
            const font = if (row.code) code_font else note_font;
            try body.label(rect(r.x + font.width(row.value()), r.y, 2 * size, r.height), "…", note_size, c.colors().sub);
        }
    }
    return bounds;
}
