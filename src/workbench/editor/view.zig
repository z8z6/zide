const translate = @import("../../strings.zig").tr;
const std = @import("std");
const ui = @import("../interface.zig");
const Icons = @import("../icons.zig");
const Doc = @import("../../editor/document.zig");
const Inlay = @import("../../lsp/inlay.zig");
const Options = @import("../../editor/options.zig");
const Wrapping = @import("../../editor/wrapping.zig");
const Scheme = @import("../../editor/colors.zig");
const Preedit = @import("preedit.zig");
const Runs = @import("../../editor/syntax_runs.zig");
const syntax = @import("../../editor/syntax.zig");
const columns = @import("zide_ui").columns;
const Canvas = ui.Canvas;
const Rect = ui.Rect;
const rect = ui.rect;
const f = ui.f;
const alpha = ui.alpha;
const View = @This();
const messages = @import("../../strings.zig").catalog;
const DebugSession = @import("../../debugger/session.zig");
pub const DebugInfo = struct {
    session: *const DebugSession,
    values: *const @import("../debug/values.zig"),
};
const Blame = @import("../../editor/blame.zig");
const Definitions = @import("../../editor/definition_marks.zig");
const ZigNotes = @import("../../editor/zig_notes.zig");

bounds: Rect = .{},
font_size: f32 = ui.Typography.EditorSize.initial,
wheel_remainder: i32 = 0,
/// Size in the canvas coordinate system, including the inverse UI zoom.
glyph_size: f32 = ui.Typography.EditorSize.initial,
minimap: bool = false,
line_height: f32 = 21,
cell: f32 = 8.85,
map_width: f32 = 0,
gutter: f32 = 68,
local_links: bool = true,
zig_notes: bool = false,
alt_preview: bool = false,
entry_hints: @import("../../editor/entry_points.zig").Hints = .{},
link_width: f32 = 0,
max_y: f32 = 0,
max_x: f32 = 0,
bar: Rect = .{},
hbar: Rect = .{},
caret: @import("caret.zig") = .{},
map: Rect = .{},
viewport: Rect = .{},
last_move: f32 = 0,
highlight: []const u8 = "",
matching: @import("../../matching.zig") = .{},
focused: bool = true,
reduced: bool = false,

const pad = 10;
const fold_lane: f32 = 21;
const change_lane: f32 = 9;
const DefinitionIcon = @import("definition_icon.zig");
const link_lane = DefinitionIcon.width;
const scrollbar_size: f32 = 16;
const minimum_thumb: f32 = 32;
fn badgeWidth(hidden: usize) f32 {
    return 32 + f(1 + std.math.log10_int(hidden)) * 7;
}

const FoldHint = struct {
    tip: []const u8,
    mark: ?ui.Color = null,
};

fn foldHint(c: Canvas, doc: *const Doc, idx: *const syntax.Index, first: usize, last: usize) !FoldHint {
    const colors = c.colors();
    const hidden = last - first;
    var count: usize = 0;
    var marks: usize = 0;
    var severity: @FieldType(syntax.Issue, "severity") = .info;
    for (idx.issues.items) |*issue| {
        if (issue.row <= first or issue.row > last) continue;
        count += 1;
        if (issue.severity == .err or severity == .info) severity = issue.severity;
    }
    for (doc.bookmarks.items) |row| {
        if (row > last) break;
        if (row > first) marks += 1;
    }
    if (count == 0 and marks == 0) return .{ .tip = try c.formatText(messages.message(.show_hidden_lines), .{hidden}) };
    return .{
        .tip = try c.formatText(messages.message(.show_hidden_lines_problems_bookmarks), .{ hidden, count, marks }),
        .mark = if (count == 0) colors.gold else switch (severity) {
            .err => colors.red,
            .warning => colors.gold,
            .info => colors.sky,
        },
    };
}

pub fn wrapWidth(self: *const View, options: Options) usize {
    if (options.wrap == .off) return 0;
    const available = @max(6, ui.index((self.content().width - 4) / self.cell));
    return if (options.wrap == .column) @min(available, options.wrap_column) else available;
}

/// Reflow without pulling a reader back to the caret when labels arrive.
pub fn applyHints(self: *View, doc: *Doc, page: Inlay.Page, items: []const Inlay.Hint) !bool {
    const line_height = @max(1, self.line_height);
    const top = @min(doc.visibleLines() - 1, ui.index(doc.scroll_y / line_height));
    const part = doc.wrapping.line(doc, top);
    const anchor = doc.startOf(part.row) + part.start;
    if (!try doc.inlay_hints.apply(doc, doc.revision, page, items)) return false;
    doc.desired_col = null;
    self.caret.valid = false;
    try doc.reflow(doc.wrapping.width);
    const shift = (f(doc.wrapping.visualAt(doc, anchor, false)) - f(top)) * line_height;
    doc.scroll_y = @max(0, doc.scroll_y + shift);
    doc.goal_y = @max(0, doc.goal_y + shift);
    return true;
}

fn reflow(self: *View, doc: *Doc, width: usize, old_height: f32) !void {
    if (width == doc.wrapping.width) return doc.reflow(width);
    self.caret.valid = false;
    // While reading away from the caret, keep the first visible piece of
    // source in place through a pane resize or a change of font metrics.
    if (!doc.reveal and doc.wrapping.valid(doc)) {
        const old_row = @min(doc.visibleLines() - 1, ui.index(doc.goal_y / old_height));
        const part = doc.wrapping.line(doc, old_row);
        const target = doc.startOf(part.row) + part.start;
        const fraction = doc.goal_y / old_height - f(old_row);
        const cursor_y = f(doc.displayLocation().row) * old_height - doc.goal_y;
        doc.reveal = cursor_y >= 0 and cursor_y + old_height <= self.bounds.height;
        try doc.reflow(width);
        doc.goal_y = (f(doc.wrapping.visualAt(doc, target, false)) + fraction) * self.line_height;
        doc.scroll_y = doc.goal_y;
    } else try doc.reflow(width);
}

/// Measure once per layout and font size, not once per scroll frame. A
/// document can retain several thousand annotations outside the viewport.
fn unwrappedExtent(self: *const View, doc: *Doc) f32 {
    if (doc.wrapping.unwrapped_extent) |extent| {
        if (extent.cell == self.cell) return extent.width;
    }
    const idx = &doc.index;
    const widths = idx.folds.visibleWidths(idx.mini.items, idx.max_columns);
    const folded = if (widths.hidden == 0) 0 else f(widths.header) * self.cell + 6 + badgeWidth(widths.hidden);
    var widest = @max(f(widths.columns) * self.cell, folded);
    var pending = doc.visualHints().active(doc.revision);
    while (pending.len > 0) {
        const row = pending[0].row;
        var extra: usize = 0;
        while (pending.len > 0 and pending[0].row == row) : (pending = pending[1..]) extra += pending[0].cells;
        if (idx.folds.hidden(row)) continue;
        const m = idx.mini.items[row];
        var width = f(extra + m.indent + m.width) * self.cell;
        if (idx.folds.at(row)) |r| {
            if (r.closed) width += 6 + badgeWidth(r.last - row);
        }
        widest = @max(widest, width);
    }
    doc.wrapping.unwrapped_extent = .{ .cell = self.cell, .width = widest };
    return widest;
}

pub fn prepare(self: *View, doc: *Doc, b: Rect, dt: f32, ui_zoom: f32, options: Options) !void {
    try doc.index.prepare(doc);
    self.zig_notes = options.zig_notes and doc.index.lang == .zig;
    doc.zig_preview.enabled = self.zig_notes;
    const idx = &doc.index;
    const old_height = self.line_height;
    self.bounds = b;
    self.hbar = .{};
    self.glyph_size = self.font_size / ui_zoom;
    self.cell = columns.cellWidth(self.glyph_size);
    self.line_height = @round(self.font_size * 1.42) / ui_zoom;
    const digits: f32 = @floatFromInt(1 + std.math.log10_int(@max(doc.lineCount(), 1)));
    self.gutter = @max(if (b.width < 540) @as(f32, 61) else 77, 36 + fold_lane + change_lane + @ceil(digits * self.cell * 0.84));
    self.link_width = if (self.local_links and !doc.untitled and (Definitions.supports(idx.lang) or self.entry_hints.program or self.entry_hints.tests)) link_lane else 0;
    self.gutter += self.link_width;
    self.map_width = scrollbar_size;
    if (self.minimap and b.width >= 680) self.map_width += @min(88, @round(b.width * 0.081));
    try self.reflow(doc, self.wrapWidth(options), old_height);
    self.max_x = if (options.wrap == .off) @max(0, self.unwrappedExtent(doc) + 3 * self.cell - self.content().width) else 0;
    if (self.max_x > 0) self.bounds.height = @max(0, b.height - scrollbar_size);
    const loc = doc.displayLocation();
    const visual = loc.row;
    self.max_y = @max(0, f(doc.visibleLines()) * self.line_height + pad * 2 - self.bounds.height);
    self.caret.advance(.{ .x = f(loc.col), .y = f(visual) }, doc.revision, dt, self.reduced or !self.focused or doc.caret.selected());
    if (doc.reveal) {
        const y = f(visual) * self.line_height;
        const x = f(loc.col) * self.cell;
        const page = @max(self.line_height, self.bounds.height - pad * 2);
        if (doc.center_on_jump) {
            doc.goal_y = std.math.clamp(y - (page - self.line_height) * 0.5, 0, self.max_y);
            doc.center_on_jump = false;
        } else {
            if (y < doc.goal_y) doc.goal_y = y;
            if (y + self.line_height > doc.goal_y + page) doc.goal_y = y + self.line_height - page;
        }
        const w = self.content().width;
        if (x < doc.scroll_x) doc.scroll_x = @max(0, x - self.cell * 3);
        if (x > doc.scroll_x + w - self.cell * 2) doc.scroll_x = x - w + 3 * self.cell;
        if (@abs(doc.goal_y - doc.scroll_y) > b.height * 1.4 or dt == 0) doc.scroll_y = doc.goal_y;
        doc.reveal = false;
    }
    doc.scroll_x = std.math.clamp(doc.scroll_x, 0, self.max_x);
    doc.goal_y = std.math.clamp(doc.goal_y, 0, self.max_y);
    doc.scroll_y = if (self.reduced) doc.goal_y else std.math.clamp(ui.damp(doc.scroll_y, doc.goal_y, dt, 26), 0, self.max_y);
    const track = self.verticalTrack();
    const ratio = self.bounds.height / @max(1, self.bounds.height + self.max_y);
    const position_y = doc.scroll_y / @max(1, self.max_y);
    const h = @min(track.height, @max(minimum_thumb, track.height * ratio));
    self.bar = rect(track.x, track.y + (track.height - h) * position_y, track.width, h);
    const mini = self.minimapTrack();
    self.map = rect(mini.x, mini.y + 9, mini.width, @max(0, @min(f(doc.visibleLines()) * 3.1, mini.height - 18)));
    const shown = @min(self.map.height, @max(5, self.map.height * ratio));
    self.viewport = rect(self.map.x, self.map.y + (self.map.height - shown) * position_y, self.map.width, shown);
    if (self.max_x > 0) {
        const code = self.horizontalTrack();
        const thumb = @min(code.width, @max(minimum_thumb, code.width * code.width / (self.max_x + code.width)));
        self.hbar = rect(code.x + (code.width - thumb) * doc.scroll_x / self.max_x, code.y, thumb, code.height);
    }
}
pub fn verticalTrack(self: *const View) Rect {
    const b = self.bounds;
    return rect(ui.right(b) - scrollbar_size, b.y, scrollbar_size, b.height);
}
pub fn horizontalTrack(self: *const View) Rect {
    const code = self.content();
    return rect(code.x, ui.bottom(code), code.width, scrollbar_size);
}
fn minimapTrack(self: *const View) Rect {
    const b = self.bounds;
    return rect(ui.right(b) - self.map_width, b.y, self.map_width - scrollbar_size, b.height);
}
pub fn content(self: *const View) Rect {
    const b = self.bounds;
    return rect(b.x + self.gutter, b.y, b.width - self.gutter - self.map_width, b.height);
}
pub fn foldColumn(self: *const View) Rect {
    const code = self.content();
    return rect(code.x - change_lane - fold_lane, code.y, fold_lane, code.height);
}

// Anchor every Git mark to the fixed edge of the editor, including wrapped
// continuations. A deletion belongs to a source line boundary, only once.
fn paintChange(c: Canvas, doc: *const Doc, part: Wrapping.Line, lane: Rect) !void {
    if (part.row >= doc.git_lines.marks.len) return;
    const mark = doc.git_lines.marks[part.row];
    if (mark.kind != .none) {
        const tint = if (mark.kind == .added) c.tone(0x65ba88, 0x299456) else c.tone(0x699fe6, 0x397ac4);
        try c.fill(rect(lane.x + 2, lane.y, 3, lane.height), tint, 0);
    }
    if (mark.above and part.start == 0) try c.fill(rect(lane.x, lane.y, 7, 3), c.colors().red, 1);
    if (mark.below and !part.continues) try c.fill(rect(lane.x, ui.bottom(lane) - 3, 7, 3), c.colors().red, 1);
}

pub fn popupOrigin(self: *const View, doc: *const Doc) ui.Point {
    const loc = doc.displayLocation();
    return .{ .x = self.content().x + f(loc.col) * self.cell - doc.scroll_x, .y = self.bounds.y + pad + f(loc.row + 1) * self.line_height - doc.scroll_y };
}
pub fn textCaret(self: *const View, c: Canvas, doc: *const Doc) void {
    // Use the prepared visual row and column, including wraps and inlay
    // hints. The painted caret can still be travelling from another line.
    const target = self.caret.target;
    const code = self.content();
    c.clipped(code).textCaret(code.x + target.x * self.cell - doc.scroll_x, code.y + pad + target.y * self.line_height - doc.scroll_y, self.line_height);
}
pub fn mapTo(self: *const View, doc: *Doc, y: f32, grab: f32, mini: bool) void {
    const track = if (mini) self.map else self.verticalTrack();
    const thumb = if (mini) self.viewport else self.bar;
    doc.goal_y = std.math.clamp((y - track.y - grab) / @max(1, track.height - thumb.height), 0, 1) * self.max_y;
    doc.scroll_y = doc.goal_y;
    doc.reveal = false;
    doc.center_on_jump = false;
}
pub fn hitTest(self: *const View, doc: *const Doc, p: ui.Point) Wrapping.Hit {
    const b = self.content();
    const visual = @min(doc.visibleLines() - 1, ui.index((p.y - b.y - pad + doc.scroll_y) / self.line_height));
    const col = ui.index((p.x - b.x + doc.scroll_x) / self.cell + 0.5);
    return doc.wrapping.hit(doc, visual, col);
}

pub const SymbolHit = struct {
    range: Doc.Range,
    offset: usize,
    bounds: Rect,
};

/// Use the rendered projection, not the nearest insertion point. Clicks and
/// passive inspection must agree even on a folded or continued line.
pub fn symbolAt(self: *const View, doc: *const Doc, p: ui.Point) ?SymbolHit {
    const code = self.content();
    if (!code.contains(p) or !doc.wrapping.valid(doc) or doc.index.revision != doc.revision or doc.index.lang == .plain) return null;
    const y0 = code.y + pad - doc.scroll_y;
    const x0 = code.x - doc.scroll_x;
    if (p.y < y0) return null;
    const visual = ui.index((p.y - y0) / self.line_height);
    if (visual >= doc.visibleLines()) return null;
    const part = doc.wrapping.line(doc, visual);
    const bytes = doc.line(part.row);
    const at = part.byteAtCell(bytes, ui.index((p.x - x0) / self.cell)) orelse return null;
    if (std.ascii.isWhitespace(bytes[at])) return null;
    const span = tokenAt(doc, part.row, at) orelse return null;
    const left = part.screenColumn(part.columnAt(bytes, @max(part.start, span.start)));
    const right = part.beforeColumn(part.columnAt(bytes, @min(part.end, span.end)));
    const x = @max(code.x, x0 + f(left) * self.cell);
    const end = @min(ui.right(code), x0 + f(right) * self.cell);
    const base = doc.startOf(part.row);
    return .{
        .range = .{ .start = base + span.start, .end = base + span.end },
        .offset = base + at,
        .bounds = rect(x, y0 + f(visual) * self.line_height, end - x, self.line_height),
    };
}

fn tokenAt(doc: *const Doc, row: usize, at: usize) ?Doc.Range {
    const lang = doc.index.lang;
    var lexer = syntax.Lexer.forLine(lang, doc, row, doc.index.mini.items[row].state);
    while (lexer.next()) |token| {
        if (token.end <= at) continue;
        if (token.start > at or token.kind == .comment) return null;
        if (token.kind == .literal or token.kind == .punctuation) {
            const base = doc.startOf(row);
            for (doc.index.imports.items) |item| {
                if (item.row == row and base + at >= item.start and base + at < item.end)
                    return .{ .start = item.start - base, .end = item.end - base };
            }
            // Structured languages use string values for references and links.
            if (token.kind == .punctuation or !lang.structuredSyntax()) return null;
        }
        if (token.kind == .number or (token.kind == .keyword and !lang.structuredSyntax())) return null;
        return .{ .start = token.start, .end = token.end };
    }
    return null;
}

test "reflection Alt previews the UI catalog's nested loops without a language server" {
    const t = std.testing;
    const path = "ui/src/i18n.zig";
    const code = try std.Io.Dir.cwd().readFileAlloc(t.io, path, t.allocator, .limited(Doc.max_bytes));
    defer t.allocator.free(code);
    var doc = try Doc.init(t.allocator, path, code);
    defer doc.deinit();
    var view = View{ .zig_notes = true };
    doc.zig_preview.enabled = true;
    try doc.reflow(120);
    const src = doc.text();
    const original = try t.allocator.dupe(u8, src);
    defer t.allocator.free(original);
    const cases = [_]struct { expr: []const u8, contains: []const u8, example: bool }{
        .{ .expr = "@tagName(lang)", .contains = "\"zh\" | \"en\"", .example = false },
        .{ .expr = "@hasField(@TypeOf(locales), tag)", .contains = "true", .example = true },
        .{ .expr = "@field(locales, tag)", .contains = "locales.zh | locales.en", .example = false },
        .{ .expr = "@tagName(id)", .contains = "\"save\"", .example = true },
        .{ .expr = "@hasField(@TypeOf(fields), name)", .contains = "true", .example = true },
        .{ .expr = "@field(fields, name)", .contains = "\"保存\"", .example = true },
        .{ .expr = "std.meta.fieldNames(@TypeOf(fields))", .contains = "\"save\", \"canvas\", \"save_game\"", .example = true },
    };
    for (cases) |case| {
        const at = std.mem.find(u8, src, case.expr) orelse return error.MissingCatalogExpression;
        const part = doc.wrapping.line(&doc, doc.wrapping.visualAt(&doc, at, false));
        try t.expect(view.replacement(&doc, part) == null);
        view.alt_preview = true;
        const preview = view.replacement(&doc, part) orelse return error.MissingAltPreview;
        try t.expectEqualStrings(case.expr, doc.line(part.row)[preview.start..preview.end]);
        try t.expect(std.mem.find(u8, preview.value, case.contains) != null);
        const sample = preview.evaluation.sample.?;
        try t.expectEqual(case.example, sample.example_line != null);
        if (sample.example_line) |line| try t.expect(std.mem.find(u8, doc.line(line - 1), "Catalog(.{") != null);
        var info = @import("../../editor/inspection.zig"){};
        info.reflection(case.expr, sample.details, sample.example_line);
        try t.expect(std.mem.find(u8, info.notes(), sample.values.items[0]) != null);
        var buf: [128]u8 = undefined;
        const label = preview.evaluation.fit(&buf, case.expr.len);
        try t.expect(label.len > 0 and columns.width(label, 0) <= case.expr.len);
        view.alt_preview = false;
    }
    try t.expectEqualStrings(original, doc.text());
}

test "reflection Alt preview spans soft wraps without editing source or duplicating hints" {
    const t = std.testing;
    const src = "const bytes = @sizeOf([100]u32);";
    var doc = try Doc.init(t.allocator, "hint.zig", src);
    defer doc.deinit();
    var view = View{ .zig_notes = true, .alt_preview = true };
    doc.zig_preview.enabled = true;
    try doc.reflow(20);
    const hints = [_]Inlay.Hint{.{ .position = .{ .line = 0, .character = 11 }, .kind = .type_hint, .name = ": comptime_int" }};
    try t.expect(try view.applyHints(&doc, .at(0, false), &hints));
    try doc.zig_preview.store(&doc, 6, "const bytes: comptime_int = 400", 0);
    try doc.reflow(20);
    const items = doc.visualHints().line(doc.revision, 0);
    try t.expectEqual(1, items.len);
    try t.expectEqualStrings("400", items[0].text());
    var covered: usize = 0;
    var labels: usize = 0;
    for (0..doc.visibleLines()) |i| {
        const part = doc.wrapping.line(&doc, i);
        if (view.replacement(&doc, part)) |piece| {
            covered += piece.end - piece.start;
            if (piece.value.len != 0) labels += 1;
        }
    }
    try t.expectEqual(1, labels);
    try t.expectEqual("@sizeOf([100]u32)".len, covered);
    view.alt_preview = false;
    try t.expect(view.replacement(&doc, doc.wrapping.line(&doc, 1)) == null);
    try t.expectEqualStrings(src, doc.text());
    doc.zig_preview.enabled = false;
    try doc.reflow(20);
    try t.expectEqualStrings(": comptime_int", doc.visualHints().line(doc.revision, 0)[0].text());
}

test "hint pages above the viewport preserve the source anchor and smooth scroll target" {
    const t = std.testing;
    const row = "const item = fetch(120);\n";
    const source: [260][row.len]u8 = @splat(row.*);
    var doc = try Doc.init(t.allocator, "test.zig", std.mem.asBytes(&source));
    defer doc.deinit();
    var view = View{ .line_height = 20 };
    try doc.reflow(row.len - 1);
    const top = doc.startOf(150);
    doc.scroll_y = 150 * 20 + 7;
    doc.goal_y = doc.scroll_y + 40;
    const note = [_]Inlay.Hint{.{ .position = .{ .line = 0, .character = 10 }, .kind = .type_hint, .name = ": u32" }};
    try t.expect(try view.applyHints(&doc, .at(0, false), &note));
    try t.expectEqual(151, doc.wrapping.visualAt(&doc, top, false));
    try t.expectEqual(151 * 20 + 7, doc.scroll_y);
    try t.expectEqual(doc.scroll_y + 40, doc.goal_y);
    try t.expect(!try view.applyHints(&doc, .at(0, false), &note));
    try t.expectEqual(151 * 20 + 7, doc.scroll_y);
    try t.expect(try view.applyHints(&doc, .at(0, false), &.{}));
    try t.expectEqual(150 * 20 + 7, doc.scroll_y);
    try t.expectEqual(doc.scroll_y + 40, doc.goal_y);
}

test "unwrapped width follows annotations, zoom and removing the widest label" {
    const t = std.testing;
    var doc = try Doc.init(t.allocator, "sample.cpp", "auto value = make();\n");
    defer doc.deinit();
    var view = View{};
    const bounds = rect(0, 0, 224, 320);
    try view.prepare(&doc, bounds, 0, 1, .{ .wrap = .off });
    const initial = view.max_x;
    const note = [_]Inlay.Hint{.{ .position = .{ .line = 0, .character = 10 }, .kind = .type_hint, .name = ": std::vector<int>" }};
    try t.expect(try view.applyHints(&doc, .at(0, false), &note));
    try t.expect(doc.wrapping.unwrapped_extent == null);
    try view.prepare(&doc, bounds, 0, 1, .{ .wrap = .off });
    const expanded = view.max_x;
    try t.expect(expanded > initial);
    try view.prepare(&doc, bounds, 0, 1, .{ .wrap = .off });
    try t.expectEqual(expanded, view.max_x);
    view.font_size += 4;
    try view.prepare(&doc, bounds, 0, 1, .{ .wrap = .off });
    try t.expect(view.max_x > expanded);
    view.font_size -= 4;
    try t.expect(try view.applyHints(&doc, .at(0, false), &.{}));
    try view.prepare(&doc, bounds, 0, 1, .{ .wrap = .off });
    try t.expectEqual(initial, view.max_x);
}

test "navigation centers a wrapped visual row once and clamps at both ends" {
    const t = std.testing;
    const rows = "a\nb\nc\nd\ne\nf\ng\nh\ni\nj\n";
    const before = rows ++ rows ++ rows ++ rows;
    const long = "0123456789abcdefghijklmnopqrstuvwxyz0123456789";
    var doc = try Doc.init(t.allocator, "test.txt", before ++ long ++ long ++ long ++ long ++ "\n" ++ before);
    defer doc.deinit();
    var view = View{ .reduced = true };
    const b = rect(15, 22, 340, 225);
    doc.jump(doc.startOf(40) + 120);
    try view.prepare(&doc, b, 0, 1, .{ .wrap = .viewport });
    try t.expect(doc.displayLocation().row > 40);
    try t.expectApproxEqAbs(ui.cy(b), view.popupOrigin(&doc).y - view.line_height * 0.5, 0.01);
    const centered = doc.scroll_y;
    doc.move(doc.startOf(40) + 130, false);
    try view.prepare(&doc, b, 0, 1, .{ .wrap = .viewport });
    try t.expectEqual(centered, doc.scroll_y);
    doc.jump(0);
    try view.prepare(&doc, b, 0, 1, .{});
    try t.expectEqual(@as(f32, 0), doc.scroll_y);
    doc.jump(doc.text().len);
    try view.prepare(&doc, b, 0, 1, .{});
    try t.expectEqual(view.max_y, doc.scroll_y);
}

test "symbol hit testing ignores insertion rounding, gutter, comments and empty rows" {
    const t = std.testing;
    var doc = try Doc.init(t.allocator, "hit.cpp", "\treadValue(); // note\n");
    defer doc.deinit();
    try doc.index.update(&doc);
    try doc.reflow(0);
    const view = View{ .bounds = rect(0, 0, 840, 380), .cell = 10, .gutter = 72 };
    const x = view.content().x + f(doc.tabs.size) * view.cell;
    const y = pad + view.line_height / 2;
    const hit = view.symbolAt(&doc, .{ .x = x + 89, .y = y }).?;
    try t.expectEqualStrings("readValue", doc.text()[hit.range.start..hit.range.end]);
    try t.expectEqual(@as(usize, 9), hit.offset);
    for ([_]f32{ 30, x - 1, x + 92, x + 176, x + 600 }) |empty|
        try t.expect(view.symbolAt(&doc, .{ .x = empty, .y = y }) == null);
    try t.expect(view.symbolAt(&doc, .{ .x = x, .y = 4 }) == null);
    try t.expect(view.symbolAt(&doc, .{ .x = x, .y = 290 }) == null);
}

fn paintMatches(self: *const View, c: Canvas, part: Wrapping.Line, bytes: []const u8, origin: f32, y: f32) !void {
    if (self.highlight.len == 0) return;
    // Look back far enough for a match straddling the visual break.
    const window = bytes[0..@min(bytes.len, part.end +| (self.highlight.len - 1))];
    var p = part.start -| (self.highlight.len - 1);
    var offset = part.start;
    var col = part.left;
    var seen: usize = 0;
    while (self.matching.findFrom(window, p, self.highlight)) |match| {
        const a = @max(match, part.start);
        const z = @min(match + self.highlight.len, part.end);
        col += part.tabs.width(bytes[offset..a], col);
        const n = part.tabs.width(bytes[a..z], col);
        const x = origin + f(part.screenColumn(col)) * self.cell;
        if (x >= ui.right(c.clip) or seen >= 512) break;
        const width = part.beforeColumn(col + n) -| part.screenColumn(col);
        try c.fill(rect(x, y + 1, f(width) * self.cell, self.line_height - 2), alpha(c.colors().gold, 0.23), 2);
        p = match + self.highlight.len;
        offset = z;
        col += n;
        seen += 1;
    }
}

fn paintZigNote(self: *const View, c: Canvas, edge: f32, y: f32, note: ZigNotes.Line) !f32 {
    if (note.end > note.start or (note.in_block and note.phase == .compile)) return edge;
    const label = switch (note.phase) {
        .compile => translate(.zig_ct),
        .unroll => translate(.zig_unroll),
        else => return edge,
    };
    const size = std.math.clamp(self.glyph_size * 0.76, 10, 15);
    const width = @ceil(c.font(.ui, size).width(label)) + 2;
    const x = edge + self.cell * 1.7;
    if (x + width > ui.right(c.clip) - 5) return edge;
    try c.label(rect(x, y, width, self.line_height), label, size, c.colors().lilac);
    return x + width;
}

// Keep glyph and hit-test geometry unchanged while Alt is held.
fn replacement(self: *const View, doc: *const Doc, part: Wrapping.Line) ?struct { start: usize, end: usize, value: []const u8, evaluation: @import("../../editor/zig_preview.zig").Evaluation } {
    if (!self.alt_preview or !self.zig_notes) return null;
    const result = doc.zig_preview.get(doc, part.row) orelse return null;
    const base = doc.startOf(part.row);
    if (result.start < base or result.end > base + doc.line(part.row).len or result.start >= result.end) return null;
    const start = result.start - base;
    const end = result.end - base;
    if (end <= part.start or start >= part.end) return null;
    return .{ .start = @max(part.start, start), .end = @min(part.end, end), .value = if (start >= part.start) result.value else "", .evaluation = result };
}

fn paintBlame(self: *const View, c: Canvas, end_x: f32, y: f32, line: Blame.Line) !void {
    const size = self.glyph_size * 0.83;
    const x = end_x + self.cell * 3;
    const room = ui.right(c.clip) - x - 4;
    if (x < c.clip.x or room <= 0) return;
    const font = c.font(.ui, size);
    const suffix = if (line.uncommitted()) translate(.uncommitted) else line.hash;
    const suffix_width = @ceil(font.width(suffix)) + 2;
    if (room < suffix_width) return;
    const separator = "  ·  ";
    const author_room = room - suffix_width - font.width(separator);
    const value = if (line.author.len != 0 and author_room > size * 2.5) blk: {
        const name = try font.fit(c.scratch, line.author, author_room);
        break :blk try c.format("{s}" ++ separator ++ "{s}", .{ name, suffix });
    } else try c.scratch.dupe(u8, suffix);
    try c.label(rect(x, y, room, self.line_height), value, size, c.tone(0x858a90, 0x6a7480));
}

pub fn paint(self: *View, canvas: Canvas, doc: *Doc, idx: *const syntax.Index, scheme: *const Scheme, debug: ?DebugInfo, blame: ?*const Blame, input: ?Preedit.Input) !void {
    const palette = scheme.palette(canvas.list.theme, idx.lang);
    const b = self.bounds;
    if (b.empty()) return;
    const c = canvas.clipped(b);
    const colors = c.colors();
    const code = self.content();
    const body = c.clipped(rect(code.x - 2, b.y, code.width + 2, b.height));
    const lane = self.foldColumn();
    // The pointer can extend into the passive margin. The visual column
    // still ends before the Git marks, even on very narrow views.
    const fold_hit = rect(lane.x, lane.y, @max(24, lane.width), lane.height);
    const show_folds = c.interactive and c.list_hover and fold_hit.contains(c.controls.pointer);
    const origin = code.x - doc.scroll_x;
    const cursor = doc.location();
    const count = doc.visibleLines();
    const first = ui.index((doc.scroll_y - pad) / self.line_height);
    const last = @min(count, first + ui.index(b.height / self.line_height) + 3);
    const y0 = b.y + pad - doc.scroll_y;
    _ = try c.hit(b, .code, "");
    const preedit = if (input) |p| Preedit.init(doc, p, origin, self.cell, code.x, ui.right(code)) else null;
    const caret_y = y0 + (if (preedit) |p| f(p.visual) else self.caret.point.y) * self.line_height;
    const emphasis = if (self.reduced) @as(f32, 0) else @exp2(-@max(0, c.time - self.last_move) * 7);
    const caret_row = rect(b.x, caret_y, b.width - self.map_width, self.line_height);
    const block_color = palette.color(.zig_comptime_background);
    const file_session = if (doc.untitled or debug == null) null else debug.?.session;
    const stopped_line = if (file_session) |session| blk: {
        if (session.state != .paused) break :blk 0;
        const frame = session.frame() orelse break :blk 0;
        break :blk if (DebugSession.model.samePath(frame.source.file, doc.path)) frame.source.line else 0;
    } else 0;
    var runs: Runs = .{};
    for (first..last) |visual| {
        const part = doc.wrapping.line(doc, visual);
        const row = part.row;
        const y = y0 + f(visual) * self.line_height;
        if (y >= ui.bottom(b) or y + self.line_height <= b.y) continue;
        const active = cursor.row == row;
        const execution = stopped_line == row + 1;
        // The index records zero content width for both empty and indented blank lines.
        const mini = idx.mini.items[row];
        const note = if (self.zig_notes and mini.width != 0) idx.zig_notes.at(doc, row) else null;
        if (note) |info| if (info.in_block and block_color[3] > 0) {
            try c.fill(rect(code.x, y, code.width, self.line_height), block_color, 0);
        };
        // The animated current line may straddle two rows. Keep it above even an opaque block.
        if (!doc.caret.selected() and y < ui.bottom(caret_row) and y + self.line_height > caret_y) {
            const strip = c.clipped(rect(b.x, y, caret_row.width, self.line_height));
            try strip.material(caret_row, alpha(c.tone(0x656565, 0x777777), if (self.focused) 0.082 + 0.039 * emphasis else 0.033), 0, .scrim, 1);
        }
        if (execution) try c.fill(rect(b.x + 1, y, b.width - self.map_width - 2, self.line_height), alpha(colors.gold, 0.15), 3);
        const fold = idx.folds.at(row);
        const hint: ?FoldHint = if ((part.start == 0 or !part.continues) and fold != null and fold.?.closed) try foldHint(c, doc, idx, row, fold.?.last) else null;
        if (part.start == 0) {
            const bp_width: f32 = if (file_session == null) 0 else 17;
            const links = self.link_width;
            if (links != 0) {
                const cell = rect(lane.x - links, y, links, self.line_height);
                if (idx.entries.at(row)) |entry| {
                    if (self.entry_hints.enabled(entry)) {
                        const step = entry.kind == .zig_test and (!self.entry_hints.filter or entry.len == 0);
                        const tip = if (step) "运行测试步骤" else if (entry.testing()) "运行测试" else "运行";
                        const name = if (entry.kind == .main) self.entry_hints.program_name else if (step) self.entry_hints.test_step else entry.name(doc.text());
                        const caption = if (name.len == 0 or name.len > 150) c.tr(tip) else try c.format("{s}  ·  {s}", .{ c.tr(tip), name });
                        const hovered = try c.hit(cell, .{ .run_entry = row }, caption);
                        const ink = c.list.theme.iconGroupColor(.execution);
                        if (hovered > 0) try c.fill(cell.inset(1), ui.alpha(ink, 0.16 * hovered), 4);
                        try c.icon(cell, .play_outline, @min(14 + hovered * 2, self.line_height - 1), ink);
                    }
                } else if (idx.definitions.at(row)) |symbol| try DefinitionIcon.paint(c, cell, symbol);
            }
            const gutter = rect(b.x + bp_width, y, lane.x - links - b.x - bp_width, self.line_height);
            const heat = try c.hit(gutter, .{ .gutter = row }, translate(.toggle_bookmark));
            const marked = std.mem.findScalar(usize, doc.bookmarks.items, row) != null;
            if (file_session) |session| {
                const location = rect(b.x, y, bp_width, self.line_height);
                const hover = try c.hit(location, .{ .breakpoint = row }, translate(.toggle_breakpoint));
                const dot = rect(b.x + 3.5, y + (self.line_height - 10) * 0.5, 10, 10);
                if (session.breakpoint(doc.path, row + 1)) |i| {
                    const bp = session.breakpoints.items[i];
                    if (session.adapter != null and !bp.verified)
                        try c.border(dot, colors.red, 5, alpha(colors.red, 0.14))
                    else
                        try c.fill(dot, colors.red, 5);
                } else if (hover > 0) try c.fill(dot, alpha(colors.red, 0.48 * hover), 5);
            }
            const marker = rect(gutter.x, y, 14, self.line_height);
            if (execution) {
                try c.icon(marker, .play, 11.5, colors.gold);
            } else if (marked or heat > 0) try c.icon(marker, if (marked) .flag else .bookmark, 12, if (marked) c.list.theme.iconColor(.bookmark) else colors.muted);
            try c.text(rect(gutter.x + 14, y, gutter.width - 18, self.line_height), .{
                .value = try c.format("{d}", .{row + 1}),
                .size = self.glyph_size * 0.84,
                .face = .editor,
                .right = true,
                .color = if (active) colors.ink else c.tone(0x858585, 0x647186),
            });
            if (fold) |r| {
                const target = rect(fold_hit.x, y, fold_hit.width, self.line_height);
                // Keep the hit map live even before the first hover frame.
                _ = try c.hit(target, .{ .fold = row }, if (hint) |h| h.tip else translate(.fold_block));
                if (show_folds) {
                    const arrow = rect(lane.x, y, lane.width - 1, self.line_height);
                    const normal = if (hint) |h| h.mark orelse colors.sub else colors.muted;
                    const tint = if (target.contains(c.controls.pointer)) colors.ink else normal;
                    try c.icon(arrow, if (r.closed) .right else .down, std.math.clamp(self.glyph_size, 16, 19), tint);
                }
            }
        }
        try paintChange(c, doc, part, rect(code.x - change_lane, y, change_lane, self.line_height));
        const start = doc.startOf(row);
        const bytes = doc.line(row);
        const extent = start + part.end;
        const indent = if (part.start == 0) mini.indent else @min(part.indent, mini.indent);
        var guide: usize = 0;
        while (guide < indent and guide < 256) : (guide += doc.tabs.size) {
            const x = origin + f(guide) * self.cell;
            const shade = if (cursor.col >= guide and cursor.col < guide + doc.tabs.size) c.tone(0x39393a, 0xbcc7d6) else c.tone(0x2a2a2c, 0xdfe4ec);
            try body.vline(x, y, self.line_height, alpha(shade, 0.74));
        }
        if (preedit) |p| {
            if (visual == p.visual) {
                // Split syntax runs at UTF-8 boundaries, even inside a token.
                try self.paintCode(body, doc, &palette, &runs, part, part.start, p.start, p.prefix_origin, y, false);
                try self.paintCode(body, doc, &palette, &runs, part, p.end, part.end, p.suffix_origin, y, true);
                try self.run(body, p.x, y, 0, try c.scratch.dupe(u8, p.text), colors.ink, .{});
                try body.hline(p.x, y + self.line_height - 2, p.width, alpha(colors.ink, 0.72));
                continue;
            }
        }
        try self.paintMatches(body, part, bytes, origin, y);
        const range = doc.caret.range();
        if (range.end > start + part.start and range.start <= extent and range.start != range.end) {
            const left = part.columnAt(bytes, @max(part.start, range.start -| start));
            const right = part.columnAt(bytes, @min(extent, range.end) - start) + @as(usize, @intFromBool(!part.continues and range.end > extent));
            const width = part.beforeColumn(right) -| part.screenColumn(left);
            if (width != 0) try body.fill(rect(origin + f(part.screenColumn(left)) * self.cell, y, f(width) * self.cell, self.line_height), colors.selected, 0);
        }
        if (self.replacement(doc, part)) |preview| {
            try self.paintCode(body, doc, &palette, &runs, part, part.start, preview.start, origin, y, false);
            const left = part.screenColumn(part.columnAt(bytes, preview.start));
            const right = part.beforeColumn(part.columnAt(bytes, preview.end));
            const box = rect(origin + f(left) * self.cell, y, f(right -| left) * self.cell, self.line_height);
            if (preview.value.len != 0) {
                const tint = body.tone(0xf4c783, 0x824b08);
                var buf: [320]u8 = undefined;
                const cells = right -| left;
                const fitted = preview.evaluation.fit(&buf, cells * 6 / 5);
                const label_cells = f(@max(1, columns.width(fitted, 0)));
                const scale = @min(@as(f32, 0.95), f(cells) / label_cells);
                const bounds = rect(box.x, y, @min(box.width, (label_cells * scale + 0.6) * self.cell), self.line_height);
                const heat = try body.hit(bounds, .{ .zig_detail = .{ .uid = doc.uid, .row = part.row } }, "");
                try body.fill(bounds.inset(1), alpha(tint, 0.08 + heat * 0.09), 3);
                try body.clipped(bounds).text(bounds, .{ .value = try body.scratch.dupe(u8, fitted), .face = .editor, .size = self.glyph_size * scale, .color = tint, .centered = true });
            }
            try self.paintCode(body, doc, &palette, &runs, part, preview.end, part.end, origin, y, true);
        } else try self.paintCode(body, doc, &palette, &runs, part, part.start, part.end, origin, y, false);
        if (!part.continues) if (hint) |summary| {
            const hidden = fold.?.last - row;
            const w = badgeWidth(hidden);
            const badge = rect(origin + f(part.screenColumn(part.right)) * self.cell + 6, y + 1.5, w, self.line_height - 3);
            const heat_badge = try body.hit(badge, .{ .fold = row }, summary.tip);
            try body.fill(badge, alpha(if (range.end > extent and range.start <= extent) colors.sky else colors.sub, 0.13 + heat_badge * 0.12), 4);
            var label = badge;
            if (summary.mark) |color| {
                try body.fill(rect(badge.x + 5, ui.cy(badge) - 2.5, 5, 5), color, 2.5);
                label.x += 8;
                label.width -= 8;
            }
            try body.text(label, .{ .value = try c.format("… {d}", .{hidden}), .centered = true, .size = @min(12, self.glyph_size), .color = colors.sub });
        };
        if (!part.continues and (note != null or execution or (active and blame != null))) {
            const edge = origin + f(part.screenColumn(part.right)) * self.cell;
            const end_x = edge + if (hint != null) 6 + badgeWidth(fold.?.last - row) else 0;
            const x = end_x + self.cell * 2;
            const room = rect(x, y, @max(0, ui.right(body.clip) - x - 4), self.line_height);
            const values = execution and try debug.?.values.paint(body, room, self.glyph_size * 0.84, debug.?.session, doc, row);
            if (!values) {
                const tail = if (note) |info| try self.paintZigNote(body, end_x, y, info) else end_x;
                if (active) if (blame) |cache| {
                    if (cache.get(doc, row)) |line| try self.paintBlame(body, tail, y, line);
                };
            }
        }
        for (idx.issues.items, 0..) |issue, i| {
            if (issue.row != row) continue;
            const start_col = @max(issue.col, part.left);
            const end_col = @min(issue.col +| @max(1, issue.width), part.right + @as(usize, @intFromBool(!part.continues)));
            if (start_col >= end_col) continue;
            const x = origin + f(part.screenColumn(start_col)) * self.cell;
            const shade = switch (issue.severity) {
                .err => colors.red,
                .warning => colors.gold,
                .info => colors.sky,
            };
            const span = self.cell * f(part.beforeColumn(end_col) -| part.screenColumn(start_col));
            try body.fill(rect(x, y + self.line_height - 3, span, 1.6), shade, 0);
            try c.fill(rect(b.x + 1, y + 4, 2.5, self.line_height - 8), shade, 0);
            _ = try body.hit(rect(x, y + self.line_height - 6, span, 6), .{ .diagnostic = i }, idx.issueMessage(i));
        }
    }
    if (self.focused) {
        const x = if (preedit) |p| p.cursor_x else origin + self.caret.point.x * self.cell;
        if (preedit != null) {
            c.clipped(code).textCaret(x, caret_y, self.line_height);
        } else self.textCaret(c, doc);
        const opacity = if (preedit != null or self.reduced or self.caret.moving()) 1 else caretOpacity(c.time - self.last_move);
        const width = if (preedit != null) 1.45 else 1.45 + @min(1.3, @abs(self.caret.target.x - self.caret.point.x) * 0.2);
        try body.fill(rect(x - width * 0.5, caret_y + 1.7, width, self.line_height - 3.4), alpha(c.tone(0xf4f4f4, 0x0d2340), opacity), 0);
    }
    try self.paintMap(c, doc, idx, &palette);
    if (self.max_x > 0) try self.scrollbar(canvas, self.horizontalTrack(), self.hbar, .hscroll);
}

/// Continuous fade with a nonzero minimum and no fully transparent interval.
fn caretOpacity(age: f32) f32 {
    const phase = @max(0, age - 0.6) * (2 * std.math.pi / 1.8);
    return 0.77 + 0.23 * @cos(phase);
}

test "idle caret breathes continuously without disappearing" {
    const t = std.testing;
    try t.expectEqual(@as(f32, 1), caretOpacity(0.5));
    try t.expectApproxEqAbs(@as(f32, 0.54), caretOpacity(1.5), 0.001);
    try t.expectApproxEqAbs(@as(f32, 1), caretOpacity(2.4), 0.001);
}

fn paintCode(self: *const View, body: Canvas, doc: *const Doc, palette: *const Scheme.Palette, runs: *Runs, part: Wrapping.Line, from: usize, to: usize, origin: f32, y: f32, after_preedit: bool) !void {
    for (part.hints) |*inlay| {
        if (inlay.byte < from or inlay.byte > to or (after_preedit and inlay.byte == from)) continue;
        const cells = inlay.width(part.wrap_width);
        if (cells == 0) continue;
        const x = origin + f(part.beforeColumn(inlay.column)) * self.cell;
        if (x > ui.right(body.clip)) break;
        const w = f(cells) * self.cell;
        if (x + w < body.clip.x) continue;
        const h = @min(self.line_height - 2, self.glyph_size * 1.07);
        const badge = rect(x + self.cell * 0.12, y + (self.line_height - h) * 0.5, w - self.cell * 0.41, h);
        if (inlay.zig_note) {
            const note = doc.index.zig_notes.at(doc, part.row) orelse continue;
            const result = doc.zig_preview.get(doc, part.row);
            const is_type = if (result) |res| res.is_type else note.kind == .type_value or note.kind == .type_function;
            const known = is_type or note.kind == .value or result != null;
            const glyph = Icons.symbol(body.list.theme, if (is_type) .type_name else .constant);
            const color = if (known) glyph.color else body.colors().lilac;
            const tip = if (is_type) (if (note.kind == .type_function) translate(.zig_factory) else translate(.zig_type)) else if (known) try body.format("{s} · {s}", .{ translate(.zig_ct), translate(.zig_value) }) else translate(.zig_ct);
            const heat = try body.hit(badge, .{ .zig_detail = .{ .uid = doc.uid, .row = part.row } }, tip);
            try body.fill(badge, alpha(color, 0.09 + heat * 0.13), 3);
            const pad_x = @min(badge.width, self.cell * 2.4);
            const icon = rect(badge.x, y, pad_x, self.line_height);
            if (known) {
                try body.icon(icon, glyph.kind, @min(h - 1, pad_x - 2), glyph.color);
            } else {
                try body.fill(ui.mid(icon, 3, 3), color, 1.5);
            }
            if (inlay.len != 0 and badge.width > pad_x) {
                try body.clipped(badge).text(rect(badge.x + pad_x, badge.y, badge.width - pad_x, h), .{ .value = try body.scratch.dupe(u8, inlay.text()), .face = .editor, .size = self.glyph_size * 0.78, .color = color });
            }
            continue;
        }
        try body.fill(badge, body.tone(0x292d33, 0xe3e8ee), 3);
        try body.text(badge, .{
            // A server reply may resize or reorder the document's cache
            // before the next paint. Keep visible text with this frame.
            .value = try body.scratch.dupe(u8, inlay.text()),
            .face = .editor,
            .centered = true,
            .size = self.glyph_size * 0.78,
            .color = switch (inlay.kind) {
                .parameter => body.tone(0xa9b7c6, 0x506073),
                .type_hint => ui.mix(body.tone(0xa9b7c6, 0x506073), palette.color(.type_name), 0.68),
            },
        });
    }
    if (from == to) return;
    runs.begin(doc, part);
    runs.end = to;
    if (from != part.start) {
        runs.offset = from;
        runs.column = part.columnAt(doc.line(part.row), from);
    }
    while (runs.next()) |piece| {
        const x = origin + f(part.screenColumn(piece.column)) * self.cell;
        if (x > ui.right(body.clip)) break;
        if (x + f(piece.width) * self.cell < body.clip.x) continue;
        const shade = palette.color(piece.role);
        const font = palette.font(piece.role);
        // Preserve logical tab stops in strings and comments.
        var begin: usize = 0;
        var column = piece.column;
        while (std.mem.findScalarPos(u8, piece.value, begin, '\t')) |tab| {
            if (tab > begin) try self.run(body, origin, y, part.screenColumn(column), piece.value[begin..tab], shade, font);
            column += part.tabs.width(piece.value[begin .. tab + 1], column);
            begin = tab + 1;
        }
        if (begin < piece.value.len) try self.run(body, origin, y, part.screenColumn(column), piece.value[begin..], shade, font);
    }
}

fn scrollbar(self: *const View, c: Canvas, track: Rect, thumb: Rect, action: ui.Action) !void {
    if (track.empty()) return;
    const heat = try c.protectedHit(track, action, "");
    const held = ui.Action.same(action, c.controls.pressed) and self.focused;
    if (heat > 0) try c.fill(track, alpha(c.colors().line, heat * 0.13), 0);
    const edge = alpha(c.colors().line, 0.22);
    if (action == .vscroll) try c.vline(track.x, track.y, track.height, edge) else try c.hline(track.x, track.y, track.width, edge);
    try c.fill(thumb.inset(1), c.scrollThumb(heat, held), 2);
}

fn run(self: *const View, body: Canvas, origin: f32, y: f32, col: usize, bytes: []const u8, shade: ui.Color, font: Scheme.FontStyle) !void {
    const x = origin + f(col) * self.cell;
    const w = ui.right(body.clip) - x + 2;
    if (w <= 0) return;
    try body.text(rect(x - 0.15, y, w, self.line_height), .{
        .value = bytes,
        .size = self.glyph_size,
        .face = .editor,
        .font_style = font,
        .color = shade,
    });
}

fn paintMap(self: *const View, c: Canvas, doc: *Doc, idx: *const syntax.Index, palette: *const Scheme.Palette) !void {
    const colors = c.colors();
    const track = self.minimapTrack();
    const visible = doc.visibleLines();
    if (!track.empty()) {
        const heat = try c.hit(track, .map, "");
        const map = c.clipped(track);
        try map.fill(track, alpha(c.tone(0x121212, 0xedf0f7), 0.56 + heat * 0.18), 0);
        try map.vline(track.x, track.y, track.height, alpha(colors.line, 0.64));
        const step = self.map.height / f(visible);
        const blocks = try doc.wrapping.minimap.rectangles(doc, track.width, self.map.height);
        try map.fillBatch(track, .{
            .items = blocks,
            .colors = try c.scratch.dupe(ui.Color, &palette.rgb),
            .opacity = 0.48 + heat * 0.2,
        });
        try map.fill(self.viewport, alpha(colors.sky, 0.065 + heat * 0.07), 1);
        try map.fill(rect(track.x + 2, track.y + 9 + step * f(doc.displayLocation().row), track.width - 7, 1.3), alpha(colors.sub, 0.53), 0);
    }
    const rail = self.verticalTrack();
    if (self.max_y > 0) try self.scrollbar(c, rail, self.bar, .vscroll) else _ = try c.hit(rail, .block, "");
    const marks = c.clipped(rail);
    for (doc.bookmarks.items) |row| try marks.fill(rect(rail.x + 1, rail.y + rail.height * f(doc.wrapping.visual(doc, row, 0)) / f(visible), 7, 2.6), colors.accent, 0);
    for (idx.issues.items) |err| try marks.fill(rect(ui.right(rail) - 9, rail.y + rail.height * f(doc.wrapping.visual(doc, err.row, err.col)) / f(visible), 9, 2.6), switch (err.severity) {
        .err => colors.red,
        .warning => colors.gold,
        .info => colors.sky,
    }, 0);
}
