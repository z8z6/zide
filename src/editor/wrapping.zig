//! A sparse projection over the lines left visible by folding. Only soft
//! breaks and the optional minimap are retained. Edits and diagnostics use
//! the original text, even while the window is being resized.
const std = @import("std");
const columns = @import("zide_ui").columns;
const Doc = @import("document.zig");
const Hint = @import("inlay_hints.zig").Item;
const Layout = @This();
const Edit = @import("edit.zig");

const Break = struct {
    row: u32,
    visual: u32,
    byte: u32,
    column: u32,
    indent: u16,
};

pub const Line = struct {
    row: usize,
    // Local byte and column ranges within the original line.
    start: usize,
    end: usize,
    left: usize,
    right: usize,
    indent: usize,
    continues: bool,
    hints: []const Hint = &.{},
    wrap_width: usize = 0,
    tabs: columns.Tabs = .{},

    /// Source positions at the start of an argument map to its first
    /// character, after the read-only label.
    pub fn screenColumn(self: Line, col: usize) usize {
        return self.project(col, true);
    }
    pub fn beforeColumn(self: Line, col: usize) usize {
        return self.project(col, false);
    }
    fn project(self: Line, col: usize, include: bool) usize {
        var result = self.indent + (col -| self.left);
        for (self.hints) |*hint| {
            if (hint.column > col or (!include and hint.column == col)) break;
            result += hint.width(self.wrap_width);
        }
        return result;
    }
    fn sourceColumn(self: Line, screen: usize) usize {
        var col = self.left + (screen -| self.indent);
        for (self.hints) |*hint| {
            if (col < hint.column) break;
            const cells = hint.width(self.wrap_width);
            if (col < hint.column + cells) return hint.column;
            col -= cells;
        }
        return col;
    }

    pub fn columnAt(self: Line, bytes: []const u8, offset: usize) usize {
        return self.left + self.tabs.width(bytes[self.start..offset], self.left);
    }

    /// Unlike a caret, a pointer addresses the entire glyph, including the
    /// second cell of a wide character. Indentation and inlays have no source.
    pub fn byteAtCell(self: Line, bytes: []const u8, screen: usize) ?usize {
        if (screen < self.indent) return null;
        const col = self.sourceColumn(screen);
        if (col >= self.right or screen < self.screenColumn(col)) return null;
        var it = std.unicode.Utf8View.initUnchecked(bytes[self.start..self.end]).iterator();
        var x = self.left;
        while (it.i < it.bytes.len) {
            const offset = it.i;
            x += self.tabs.advance(it.nextCodepoint().?, x);
            if (col < x) return self.start + offset;
        }
        return null;
    }
};

pub const Hit = struct {
    pos: usize,
    // At a shared byte boundary End and a click to the right of text
    // belong on this line. Home on the next line uses the same byte.
    trailing: bool = false,
};

width: usize = 0,
revision: ?u64 = null,
changes: ?Edit.Rows = null,
generation: u64 = 0,
hint_generation: u64 = 0,
unwrapped_extent: ?struct { cell: f32, width: f32 } = null,
breaks: std.ArrayList(Break) = .empty,
minimap: @import("minimap.zig") = .{},

pub fn deinit(self: *Layout, a: std.mem.Allocator) void {
    self.breaks.deinit(a);
    self.minimap.deinit(a);
}

pub fn valid(self: *const Layout, doc: *const Doc) bool {
    return self.revision == doc.revision and self.generation == doc.index.folds.generation and self.hint_generation == doc.visualHints().generation;
}

fn active(self: *const Layout, doc: *const Doc) []const Break {
    return if (self.valid(doc)) self.breaks.items else &.{};
}

pub fn count(self: *const Layout, doc: *const Doc) usize {
    return doc.index.folds.visual(doc.lineCount()) + self.active(doc).len;
}

pub fn edited(self: *Layout, doc: *const Doc, change: Edit.Rows) void {
    if (doc.index.folds.spans.items.len != 0) {
        self.changes = null;
    } else if (self.changes) |previous| {
        self.changes = previous.merge(change);
    } else if (self.valid(doc)) {
        self.changes = change;
    }
    self.revision = null;
}

pub fn update(self: *Layout, doc: *const Doc, width: usize) !void {
    if (self.width == width and self.valid(doc)) return;
    const changes = self.changes;
    self.changes = null;
    const folded = doc.index.folds.spans.items.len != 0;
    // A collapsed range or a new set of hints can affect rows outside the
    // edit. Only reuse breaks while that part of the projection is stable.
    const partial = changes != null and !folded and width == self.width and
        self.hint_generation == doc.visualHints().generation;
    self.revision = null;
    errdefer self.minimap.invalidate();
    self.unwrapped_extent = null;
    self.width = width;
    self.generation = doc.index.folds.generation;
    self.hint_generation = doc.visualHints().generation;
    if (!partial) self.breaks.clearRetainingCapacity();
    const first_row = if (partial) changes.?.first else 0;
    const end_row = if (partial) changes.?.newEnd() else doc.lineCount();
    const old_len = self.breaks.items.len;
    const hints = doc.visualHints().active(doc.revision);
    if (width > 0 and (doc.index.max_columns > width or folded or hints.len > 0)) {
        var next = Edit.lowerBound(hints, first_row);
        for (doc.index.mini.items[first_row..end_row], first_row..) |m, row| {
            var size = @as(usize, m.indent) + m.width;
            const first = next;
            while (next < hints.len and hints[next].row == row) : (next += 1) size += hints[next].width(width);
            if (size <= width and (!folded or size + 15 <= width)) continue;
            if (doc.index.folds.hidden(row)) continue;
            // A closed header needs room for the clickable line count.
            var limit = width;
            if (folded) if (doc.index.folds.at(row)) |r| {
                if (r.closed) limit -= @min(width / 3, 8 + @as(usize, std.math.log10_int(r.last - row)));
            };
            if (size > limit) try self.wrapLine(doc, row, m.indent, limit, hints[first..next]);
        }
    }
    if (partial) {
        const rows = changes.?;
        const rest = rows.splice(Break, &self.breaks, old_len);
        const start = Edit.lowerBound(self.breaks.items, rows.first);
        const end = self.breaks.items.len - rest.len;
        for (self.breaks.items[start..end], start..) |*br, i| br.visual = @intCast(br.row + i + 1);
        if (old_len != self.breaks.items.len or rows.before != rows.after) {
            for (rest, end..) |*br, i| {
                br.row = @intCast(rows.shiftRow(br.row));
                br.visual = @intCast(br.row + i + 1);
            }
        }
    }
    self.revision = doc.revision;
    if (partial and changes.?.before == changes.?.after and old_len == self.breaks.items.len) {
        self.minimap.edited(doc, changes.?);
    } else self.minimap.invalidate();
}

const Cut = struct {
    byte: usize = 0,
    col: usize = 0,
};

fn wrapLine(self: *Layout, doc: *const Doc, row: usize, leading: usize, limit: usize, hints: []const Hint) !void {
    const bytes = doc.line(row);
    const base = doc.index.folds.visual(row);
    const inset = @min(leading + 2, limit / 3);
    var it = std.unicode.Utf8View.initUnchecked(bytes).iterator();
    var col: usize = 0;
    var left: usize = 0;
    var capacity = limit;
    var extra: usize = 0;
    var next_hint: usize = 0;
    var word: Cut = .{};
    var token: Cut = .{};
    while (it.i < bytes.len) {
        const offset = it.i;
        const cp = it.nextCodepoint().?;
        const advance = doc.tabs.advance(cp, col);
        while (next_hint < hints.len and hints[next_hint].beforeBreak(it.i)) {
            extra += hints[next_hint].width(self.width);
            next_hint += 1;
        }
        if (col > left and col + advance + extra - left > capacity) {
            // Prefer complete words. A long token is split only on a UTF-8
            // boundary. Never consume an entire line just for indentation.
            const preferred = if (word.col >= left + capacity * 2 / 3) word else token;
            const use_cut = preferred.col > left and preferred.col > leading and preferred.col - left >= capacity / 2;
            left = if (use_cut) preferred.col else col;
            const byte = if (use_cut) preferred.byte else offset;
            try self.breaks.append(doc.allocator, .{
                .row = @intCast(row),
                .visual = @intCast(base + self.breaks.items.len + 1),
                .byte = @intCast(byte),
                .column = @intCast(left),
                .indent = @intCast(inset),
            });
            capacity = limit - inset;
            word = .{};
            token = .{};
            // The continuation may have fewer available cells. Restart at
            // the chosen break so a wide tab never overflows the new line.
            it.i = byte;
            col = left;
            extra = 0;
            while (next_hint > 0 and !hints[next_hint - 1].beforeBreak(byte)) next_hint -= 1;
            continue;
        }
        col += advance;
        // Prefer whitespace and operators to a split inside a call. Never
        // choose the middle of a run of closing parentheses as a break.
        const here = Cut{ .byte = it.i, .col = col };
        switch (cp) {
            ' ', '\t', ',', ';', '-', '+', '|', '&', ':', '，', '。', '、' => {
                word = here;
                token = here;
            },
            '.', '/', '\\', '(', '[', '{' => token = here,
            else => if (advance == 0) {
                if (word.col == col) word = here;
                if (token.col == col) token = here;
            },
        }
    }
}

// Number of breaks before the given physical row or within its prefix.
fn prefix(items: []const Break, row: usize, comptime field: []const u8, offset: usize, trailing: bool) usize {
    var lo: usize = 0;
    var hi = items.len;
    while (lo < hi) {
        const mid = lo + (hi - lo) / 2;
        const b = items[mid];
        const key = @field(b, field);
        if (b.row < row or (b.row == row and (key < offset or (!trailing and key == offset)))) lo = mid + 1 else hi = mid;
    }
    return lo;
}

fn visibleRow(doc: *const Doc, row: usize) usize {
    const folds = &doc.index.folds;
    return if (folds.hidden(row)) folds.source(folds.visual(row)) else row;
}

pub fn visual(self: *const Layout, doc: *const Doc, row: usize, col: usize) usize {
    const base = doc.index.folds.visual(row);
    const items = self.active(doc);
    if (items.len == 0) return base;
    const source = visibleRow(doc, row);
    return base + prefix(items, source, "column", if (source == row) col else 0, false);
}

pub fn visualAt(self: *const Layout, doc: *const Doc, pos: usize, trailing: bool) usize {
    const row = doc.rowAt(pos);
    const base = doc.index.folds.visual(row);
    const items = self.active(doc);
    if (items.len == 0) return base;
    const source = visibleRow(doc, row);
    return base + prefix(items, source, "byte", if (source == row) pos - doc.startOf(row) else 0, trailing);
}

pub fn line(self: *const Layout, doc: *const Doc, visual_row: usize) Line {
    const items = self.active(doc);
    var lo: usize = 0;
    var hi = items.len;
    while (lo < hi) {
        const mid = lo + (hi - lo) / 2;
        if (items[mid].visual <= visual_row) lo = mid + 1 else hi = mid;
    }
    const row = doc.index.folds.source(visual_row - lo);
    const bytes = doc.line(row);
    const previous = if (lo != 0 and items[lo - 1].visual == visual_row) items[lo - 1] else null;
    const next = if (lo < items.len and items[lo].row == row) items[lo] else null;
    const start = if (previous) |b| b.byte else 0;
    const end = if (next) |b| b.byte else bytes.len;
    var hints = doc.visualHints().line(doc.revision, row);
    while (hints.len > 0 and hints[0].beforeBreak(start)) hints = hints[1..];
    while (hints.len > 0 and !hints[hints.len - 1].beforeBreak(end)) hints = hints[0 .. hints.len - 1];
    const left = if (previous) |b| b.column else 0;
    const right = if (next) |b| b.column else blk: {
        if (doc.index.revision == doc.revision) {
            const mini = doc.index.mini.items[row];
            if (mini.indent < 65535 and mini.width < 65535) break :blk @as(usize, mini.indent) + mini.width;
        }
        break :blk @as(usize, left) + doc.tabs.width(bytes[start..], left);
    };
    return .{
        .row = row,
        .start = start,
        .end = end,
        .hints = hints,
        .wrap_width = self.width,
        .tabs = doc.tabs,
        .left = left,
        .right = right,
        .indent = if (previous) |b| b.indent else 0,
        .continues = next != null,
    };
}

pub fn hit(self: *const Layout, doc: *const Doc, visual_row: usize, column: usize) Hit {
    const part = self.line(doc, visual_row);
    const bytes = doc.line(part.row)[part.start..part.end];
    const relative = doc.tabs.offsetAtFrom(bytes, part.left, part.sourceColumn(column));
    return .{
        .pos = doc.startOf(part.row) + part.start + relative,
        .trailing = part.continues and relative == bytes.len,
    };
}

test "pointing at a continuation skips virtual cells and covers wide glyphs" {
    const t = std.testing;
    const bytes = "abc中x";
    const part = Line{
        .row = 0,
        .start = 3,
        .end = bytes.len,
        .left = 3,
        .right = 6,
        .indent = 2,
        .continues = false,
        .hints = &.{.{ .row = 0, .byte = 3, .column = 3, .cells = 4, .len = 0 }},
    };
    for (0..6) |i| try t.expect(part.byteAtCell(bytes, i) == null);
    try t.expectEqual(@as(?usize, 3), part.byteAtCell(bytes, 6));
    try t.expectEqual(@as(?usize, 3), part.byteAtCell(bytes, 7));
    try t.expectEqual(@as(?usize, 6), part.byteAtCell(bytes, 8));
    try t.expect(part.byteAtCell(bytes, 9) == null);
}

test "wrapping round trips UTF-8, tabs and soft boundaries across widths" {
    const t = std.testing;
    const src = "\tpath = example.文件夹.🚀.sample;\t// example text\n" ++
        "xxxxxxxxxxxx\tfoo\tbar__long_identifier_42\n   \t \t    \t\n\n结束";
    var d = try Doc.init(t.allocator, "roundtrip.txt", src);
    defer d.deinit();
    for (6..45) |width| {
        try d.reflow(width);
        var next: usize = 0;
        for (0..d.visibleLines()) |v| {
            const part = d.wrapping.line(&d, v);
            const s = d.line(part.row);
            try t.expectEqual(next, d.startOf(part.row) + part.start);
            next = d.startOf(part.row) + part.end + @as(usize, @intFromBool(!part.continues));
            try t.expect(part.end >= part.start and part.screenColumn(part.right) <= width);
            try t.expect(std.unicode.utf8ValidateSlice(s[part.start..part.end]));
            var p = part.start;
            while (true) {
                const column = part.columnAt(s, p);
                const h = d.wrapping.hit(&d, v, part.screenColumn(column));
                try t.expectEqual(d.startOf(part.row) + p, h.pos);
                d.moveToHit(h, false);
                try t.expectEqual(v, d.displayLocation().row);
                try t.expectEqual(part.screenColumn(column), d.displayLocation().col);
                try t.expectEqual(column, d.location().col);
                if (p == part.end) break;
                p = columns.next(s, p);
            }
        }
        try t.expectEqual(src.len + 1, next);
    }
    try d.reflow(0);
    try t.expectEqual(d.lineCount(), d.visibleLines());
    try t.expectEqualStrings(src, d.text());
    try t.expect(!d.dirty());
}

test "prefer an argument boundary over an isolated closing punctuation row" {
    const t = std.testing;
    const example = "    return mix(a, b, @as(f32, @floor(index)));";
    var d = try Doc.init(t.allocator, "fn.zig", example);
    defer d.deinit();
    try d.reflow(example.len - 2);
    try t.expectEqual(2, d.visibleLines());
    const tail = d.wrapping.line(&d, 1);
    try t.expectEqualStrings("@floor(index)));", example[tail.start..]);
}

test "navigation respects visual lines, even at a shared byte offset" {
    const t = std.testing;
    var d = try Doc.init(t.allocator, "word.txt", "abc def ghi jkl mnopqr\nother");
    defer d.deinit();
    try d.reflow(10);
    const first = d.wrapping.line(&d, 0);
    try t.expectEqualStrings("abc def ", d.line(0)[0..first.end]);
    d.lineEdge(true, false);
    try t.expectEqual(8, d.caret.pos);
    try t.expectEqual(0, d.displayLocation().row);
    d.move(8, false);
    try t.expectEqual(1, d.displayLocation().row);
    d.horizontal(true, false, false);
    d.lineEdge(false, false);
    try t.expectEqual(8, d.caret.pos);
    try t.expectEqual(1, d.displayLocation().row);
    d.move(4, false);
    d.vertical(1, true);
    try t.expectEqual(4, d.displayLocation().col);
    try t.expectEqualStrings("def gh", d.selection());
    d.vertical(-1, false);
    try t.expectEqual(4, d.caret.pos);
    try d.insert("   ");
    try d.reflow(10);
    try t.expectEqual(7, d.caret.pos);
    try d.undo(false);
    try d.reflow(10);
    try t.expectEqual(first, d.wrapping.line(&d, 0));
}

test "folded headers, hidden markers, edits and jumps share the same projection" {
    const t = std.testing;
    var d = try Doc.init(t.allocator, "jump.cpp", "int long_function(int value){\n    long_function(123456);\n}\nint second_value = 42;");
    defer d.deinit();
    try d.reflow(12);
    const before = d.visibleLines();
    try d.fold(0, .toggle);
    try d.reflow(12);
    try t.expect(d.visibleLines() < before);
    try t.expectEqual(0, d.wrapping.visual(&d, 1, 12));
    const next = d.wrapping.visual(&d, 3, 0);
    try t.expect(next >= 2);
    d.move(d.endOf(0), false);
    try t.expectEqual(next - 1, d.displayLocation().row);
    d.vertical(1, false);
    try t.expectEqual(3, d.location().row);
    d.move(d.startOf(3), false);
    d.horizontal(false, false, false);
    try t.expectEqual(d.endOf(0), d.caret.pos);
    try t.expect(d.find("123456", false, true));
    try d.reflow(12);
    try t.expectEqual(before, d.visibleLines());
    try t.expectEqual(1, d.location().row);
    try t.expectEqual(1, d.wrapping.line(&d, d.displayLocation().row).row);
}
