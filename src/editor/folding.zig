//! Folding only projects physical rows into the viewport. Byte offsets,
//! diagnostics, selection, undo and the language server always use the source.
const std = @import("std");
const syntax = @import("syntax.zig");
const Doc = @import("document.zig");
const structured = @import("structured.zig");
const Allocator = std.mem.Allocator;
const Folds = @This();

pub const Range = struct {
    first: usize,
    last: usize, // inclusive
    closed: bool = false,
    manual: bool = false,
    fn less(_: void, a: Range, b: Range) bool {
        if (a.first == b.first) {
            if (a.manual != b.manual) return !a.manual;
            return a.last > b.last;
        }
        return a.first < b.first;
    }
};
const Span = struct { first: usize, last: usize, visual: usize };
const Widths = struct { columns: usize = 0, header: usize = 0, hidden: usize = 0 };
ranges: std.ArrayList(Range) = .empty,
// Only disjoint outer folds contribute to the projection. Hidden child
// ranges retain their own state when a parent is opened again.
spans: std.ArrayList(Span) = .empty,
widths: ?Widths = null,
generation: u64 = 0,

pub fn deinit(self: *Folds, a: Allocator) void {
    self.ranges.deinit(a);
    self.spans.deinit(a);
}

fn project(self: *Folds) void {
    self.generation +%= 1;
    self.widths = null;
    self.spans.clearRetainingCapacity();
    var removed: usize = 0;
    var next: usize = 0;
    var keep: usize = 0;
    for (self.ranges.items) |r| {
        if (r.manual and !r.closed) continue;
        self.ranges.items[keep] = r;
        keep += 1;
        if (!r.closed or r.first < next) continue;
        self.spans.appendAssumeCapacity(.{ .first = r.first, .last = r.last, .visual = r.first - removed });
        removed += r.last - r.first;
        next = r.last + 1;
    }
    self.ranges.items.len = keep;
}

/// Only visible lines should make the horizontal scrollbar wider. Compute
/// these bounds on the first frame after a fold, independent of font size.
pub fn visibleWidths(self: *Folds, mini: []const syntax.MiniLine, max_columns: usize) Widths {
    if (self.widths) |w| return w;
    if (self.spans.items.len == 0 or self.spans.items[self.spans.items.len - 1].last >= mini.len) return .{ .columns = max_columns };
    var w: Widths = .{};
    var row: usize = 0;
    var index: usize = 0;
    while (row < mini.len) {
        const m = mini[row];
        const columns = if (m.width == 65535 or m.indent == 65535) max_columns else @as(usize, m.indent) + m.width;
        w.columns = @max(w.columns, columns);
        if (index < self.spans.items.len and self.spans.items[index].first == row) {
            const span = self.spans.items[index];
            w.header = @max(w.header, columns);
            w.hidden = @max(w.hidden, span.last - span.first);
            row = span.last + 1;
            index += 1;
        } else row += 1;
    }
    self.widths = w;
    return w;
}

fn preceding(self: *const Folds, row: usize, comptime field: []const u8) ?Span {
    var lo: usize = 0;
    var hi = self.spans.items.len;
    while (lo < hi) {
        const mid = lo + (hi - lo) / 2;
        if (@field(self.spans.items[mid], field) < row) lo = mid + 1 else hi = mid;
    }
    return if (lo == 0) null else self.spans.items[lo - 1];
}

pub fn visual(self: *const Folds, row: usize) usize {
    const s = self.preceding(row, "first") orelse return row;
    return s.visual + (row -| s.last);
}
pub fn source(self: *const Folds, visual_row: usize) usize {
    const s = self.preceding(visual_row, "visual") orelse return visual_row;
    return s.last + (visual_row - s.visual);
}
pub fn hidden(self: *const Folds, row: usize) bool {
    const s = self.preceding(row, "first") orelse return false;
    return row <= s.last;
}
pub fn reveal(self: *Folds, row: usize) void {
    if (!self.hidden(row)) return;
    for (self.ranges.items) |*r| {
        if (r.first >= row) break;
        if (row <= r.last) r.closed = false;
    }
    self.project();
}
/// A single delete operation should never silently change invisible text.
pub fn revealDeletion(self: *Folds, first: usize, last: usize) bool {
    const span = self.preceding(last, "first") orelse return false;
    if (span.last < first) return false;
    self.reveal(@min(last, span.last));
    return true;
}
fn upper(self: *const Folds, row: usize) usize {
    var lo: usize = 0;
    var hi = self.ranges.items.len;
    while (lo < hi) {
        const mid = lo + (hi - lo) / 2;
        if (self.ranges.items[mid].first <= row) lo = mid + 1 else hi = mid;
    }
    return lo;
}
pub fn at(self: *const Folds, row: usize) ?Range {
    const end = self.upper(row);
    if (end == 0 or self.ranges.items[end - 1].first != row) return null;
    return self.ranges.items[end - 1];
}
/// A selection is a temporary fold even in an unrecognized file type.
/// Retain the natural fold underneath so it returns on expansion.
pub fn selection(self: *Folds, a: Allocator, first: usize, last: usize) !void {
    if (last <= first) return;
    try self.spans.ensureTotalCapacity(a, self.ranges.items.len + 1);
    try self.ranges.ensureUnusedCapacity(a, 1);
    for (self.ranges.items) |*r| {
        if (r.first > last) break;
        if (r.first == first or (r.first < first and r.last >= first) or
            (r.first > first and r.last > last)) r.closed = false;
    }
    self.ranges.insertAssumeCapacity(self.upper(first), .{ .first = first, .last = last, .manual = true, .closed = true });
    self.project();
}
pub const Operation = enum { toggle, collapse, expand, collapse_all, expand_all };
pub fn apply(self: *Folds, row: usize, op: Operation) void {
    switch (op) {
        .collapse_all, .expand_all => for (self.ranges.items, 0..) |*r, i| {
            // An automatic fold takes priority on a shared header. A manual
            // selection in a plain text file must stay folded on Fold All.
            r.closed = op == .collapse_all and (!r.manual or i == 0 or self.ranges.items[i - 1].first != r.first);
        },
        else => {
            var i = self.upper(row);
            while (i > 0) {
                i -= 1;
                const r = &self.ranges.items[i];
                if (row > r.last) continue;
                if (op == .toggle and r.first != row) return;
                if (op == .expand and !r.closed) continue;
                if (op == .collapse and r.closed) continue;
                if (!r.closed) for (self.ranges.items) |*other| {
                    if (other.manual and (other.first == r.first or (other.first > r.first and other.first <= r.last and other.last > r.last))) other.closed = false;
                };
                r.closed = op == .collapse or (op == .toggle and !r.closed);
                break;
            }
        },
    }
    self.project();
}

/// Preserve untouched blocks when edits shift the file. An edit through a
/// fold opens it, so a backspace across its boundary never hides the change.
pub fn edited(self: *Folds, rows: @import("edit.zig").Rows) void {
    if (self.ranges.items.len == 0) return;
    var keep: usize = 0;
    for (self.ranges.items) |before| {
        var r = before;
        if (r.first >= rows.oldEnd()) {
            r.first = rows.shiftRow(r.first);
            r.last = rows.shiftRow(r.last);
        } else if (r.last >= rows.first) {
            if (r.manual or r.first >= rows.first or r.last < rows.oldEnd()) continue;
            // The body moved but neither boundary was edited. Keep its
            // gutter action visible until structural analysis confirms it.
            r.last = rows.shiftRow(r.last);
            r.closed = false;
        }
        self.ranges.items[keep] = r;
        keep += 1;
    }
    self.ranges.items.len = keep;
    self.project();
}

const Open = struct { row: usize, char: u8 };
const Suite = struct { row: usize, indent: u16 };

fn add(list: *std.ArrayList(Range), a: Allocator, first: usize, last: usize) !void {
    if (last > first) try list.append(a, .{ .first = first, .last = last });
}

/// Extra scopes that cannot be inferred from braces. A document uses a
/// single stack for either named pairs or sections ordered by depth.
const Structure = struct {
    const Entry = struct { row: usize, depth: u16 = 0, name: []const u8 = "" };
    opened: std.ArrayList(Entry) = .empty,
    pending_tag: ?Entry = null,
    last_content: usize = 0,

    fn section(self: *Structure, a: Allocator, ranges: *std.ArrayList(Range), row: usize, depth: u16) !void {
        while (self.opened.getLastOrNull()) |entry| {
            if (depth > entry.depth) break;
            _ = self.opened.pop();
            try add(ranges, a, entry.row, self.last_content);
        }
        try self.opened.append(a, .{ .row = row, .depth = depth });
    }

    fn line(self: *Structure, a: Allocator, ranges: *std.ArrayList(Range), lang: syntax.Language, row: usize, value: []const u8, m: syntax.MiniLine) !void {
        if (m.width == 0) return;
        switch (lang) {
            .markdown => if (m.kind == .type_name) {
                if (structured.heading(value)) |depth| try self.section(a, ranges, row, depth);
            },
            .toml, .assembly => if (m.kind == .type_name) try self.section(a, ranges, row, 0),
            .mir => {
                const head = std.mem.trimStart(u8, value, " \t");
                if (m.kind != .comment and (m.indent == 0 or m.kind == .field or std.mem.startsWith(u8, head, "bb."))) {
                    try self.section(a, ranges, row, m.indent);
                }
            },
            .yaml => {
                // Each key or sequence entry is a possible parent. A sibling
                // immediately following it produces an empty, discarded fold.
                if (m.kind != .comment and (m.state == .normal or
                    (m.state == .yaml_block and m.indent <= m.state.yaml_block)))
                    try self.section(a, ranges, row, m.indent);
            },
            else => return,
        }
        self.last_content = row;
    }

    fn element(self: *Structure, a: Allocator, ranges: *std.ArrayList(Range), lang: syntax.Language, row: usize, value: []const u8, kind: syntax.Kind) !void {
        if (lang == .shell and kind == .keyword) {
            const close: ?[]const u8 = if (std.mem.eql(u8, value, "if")) "fi" else if (std.mem.eql(u8, value, "do")) "done" else if (std.mem.eql(u8, value, "case")) "esac" else null;
            if (close) |name| {
                try self.opened.append(a, .{ .row = row, .name = name });
            } else if (self.opened.getLastOrNull()) |entry| {
                if (std.mem.eql(u8, value, entry.name)) {
                    _ = self.opened.pop();
                    try add(ranges, a, entry.row, row);
                }
            }
            return;
        }
        if (lang == .cmake and kind == .function) {
            for ([_][]const u8{ "function", "macro", "if", "while", "foreach", "block" }) |name| {
                if (std.ascii.eqlIgnoreCase(value, name)) {
                    try self.opened.append(a, .{ .row = row, .name = name });
                    return;
                }
            }
            const top = self.opened.getLastOrNull() orelse return;
            if (std.ascii.startsWithIgnoreCase(value, "end") and std.ascii.eqlIgnoreCase(value[3..], top.name)) {
                _ = self.opened.pop();
                try add(ranges, a, top.row, row);
            }
            return;
        }
        if (lang != .html and lang != .xml and lang != .maven) return;
        if (kind == .type_name) {
            self.pending_tag = null;
            if (std.mem.startsWith(u8, value, "</")) {
                const top = self.opened.getLastOrNull() orelse return;
                const match = if (lang == .html) std.ascii.eqlIgnoreCase(top.name, value[2..]) else std.mem.eql(u8, top.name, value[2..]);
                if (match) {
                    _ = self.opened.pop();
                    try add(ranges, a, top.row, row);
                }
                return;
            }
            const name = value[1..];
            if (lang == .html) {
                for ([_][]const u8{ "area", "base", "br", "col", "embed", "hr", "img", "input", "link", "meta", "param", "source", "track", "wbr" }) |empty| {
                    if (std.ascii.eqlIgnoreCase(name, empty)) return;
                }
            }
            self.pending_tag = .{ .name = name, .row = row };
            return;
        }
        // Wait for the delimiter. An attribute list can span several lines
        // and contain quoted ">" characters before the final "/>".
        const tag = self.pending_tag orelse return;
        if (kind != .punctuation) return;
        if (std.mem.eql(u8, value, "/>")) {
            try add(ranges, a, tag.row, row);
        } else if (std.mem.eql(u8, value, ">")) {
            try self.opened.append(a, tag);
        } else return;
        self.pending_tag = null;
    }
};

/// Reuse parsed tokens when available. On large or unfinished Zig files
/// only delimiters can affect the stack. Let the shared lexer skip quoted
/// text and comments, including escaped quotes and multiline strings.
const ZigTokens = struct {
    tree: ?*const std.zig.Ast,
    cursor: std.zig.Ast.TokenIndex = 0,

    fn next(self: *ZigTokens, lexer: *syntax.Lexer) ?syntax.Token {
        const tree = self.tree orelse return scan(lexer);
        const base = lexer.base;
        while (self.cursor < tree.tokens.len) {
            const pos = tree.tokenStart(self.cursor);
            if (pos >= base + lexer.line.len) break;
            const tag = tree.tokenTag(self.cursor);
            self.cursor += 1;
            switch (tag) {
                .l_brace, .r_brace, .l_bracket, .r_bracket, .l_paren, .r_paren => return .{ .start = pos - base, .end = pos - base + 1, .kind = .punctuation },
                else => {},
            }
        }
        return null;
    }

    fn scan(lexer: *syntax.Lexer) ?syntax.Token {
        while (lexer.pos < lexer.line.len) {
            switch (lexer.line[lexer.pos]) {
                '{', '}', '[', ']', '(', ')' => return lexer.nextStructural(),
                '"', '\'', '/', '\\' => _ = lexer.nextStructural(),
                else => lexer.pos += 1,
            }
        }
        return null;
    }
};

pub fn update(self: *Folds, index: *const syntax.Index, scratch: ?Allocator, doc: *const Doc, tree: ?*const std.zig.Ast) !void {
    const lang = index.lang;
    const imports = index.imports.items;
    const persistent = index.allocator;
    const a = scratch orelse persistent;
    const parsed = if (tree != null and tree.?.errors.len == 0) tree else null;
    var zig_tokens: ?ZigTokens = if (lang == .zig or parsed != null) .{ .tree = parsed } else null;
    var found: std.ArrayList(Range) = .empty;
    defer found.deinit(a);
    // A blank line or intervening declaration starts a new import group.
    var i: usize = 0;
    while (i < imports.len) {
        const first = imports[i].row;
        var last = first;
        i += 1;
        while (i < imports.len and imports[i].row <= last + 1) : (i += 1) last = imports[i].row;
        try add(&found, a, first, last);
    }
    var directives: std.ArrayList(usize) = .empty;
    defer directives.deinit(a);
    var stack: std.ArrayList(Open) = .empty;
    defer stack.deinit(a);
    var suites: std.ArrayList(Suite) = .empty;
    defer suites.deinit(a);
    var structure: Structure = .{};
    defer structure.opened.deinit(a);
    var prev: ?Suite = null;
    var continued: ?Suite = null;
    var last_code: usize = 0;
    var last_content: usize = 0;
    var comment: ?usize = null;
    var multi: ?usize = null;
    var run: ?struct { first: usize, kind: syntax.Kind } = null;
    if (lang != .plain) for (index.mini.items, 0..) |m, row| {
        const line = doc.line(row);
        if (m.width != 0) last_content = row;
        if (lang.structuredSyntax()) try structure.line(a, &found, lang, row, line, m);
        if (zig_tokens == null and lang != .python and !lang.structuredSyntax() and !lang.sourceSyntax() and m.state == .normal and std.mem.findAny(u8, line, "{}()[]/#\"\\") == null) {
            if (run) |r| try add(&found, a, r.first, row - 1);
            run = null;
            continue;
        }
        var lexer = syntax.Lexer.forLine(lang, doc, row, m.state);
        var last: ?u8 = null;
        var single: ?syntax.Kind = null;
        if (zig_tokens != null) {
            // Ordinary line comments do not appear in the Zig token stream.
            if (m.kind == .comment) single = .comment;
            if (m.kind == .literal and lang == .zig and std.mem.startsWith(u8, std.mem.trimStart(u8, line, &std.ascii.whitespace), "\\\\")) single = .literal;
        }
        while (if (zig_tokens) |*tokens| tokens.next(&lexer) else lexer.nextStructural()) |tok| {
            const value = line[tok.start..tok.end];
            if (lang == .cmake or lang == .html or lang == .xml or lang == .maven or lang == .shell) try structure.element(a, &found, lang, row, value, tok.kind);
            if (last == null and tok.kind == .builtin and value[0] == '#' and (lang == .cpp or lang == .c or lang == .csharp)) {
                const tail = std.mem.trimStart(u8, line[tok.start + 1 ..], " \t");
                var end: usize = 0;
                while (end < tail.len and (std.ascii.isAlphanumeric(tail[end]) or tail[end] == '_')) end += 1;
                const directive = tail[0..end];
                if (std.mem.eql(u8, directive, "if") or std.mem.eql(u8, directive, "ifdef") or std.mem.eql(u8, directive, "ifndef") or (lang == .csharp and std.mem.eql(u8, directive, "region"))) {
                    try directives.append(a, row);
                } else if (std.mem.eql(u8, directive, "endif") or (lang == .csharp and std.mem.eql(u8, directive, "endregion"))) {
                    if (directives.pop()) |first| try add(&found, a, first, row);
                }
            }
            if (tok.kind == .comment) {
                if (last == null and m.state == .normal and (value[0] == '#' or value[0] == ';' or std.mem.startsWith(u8, value, "//"))) single = .comment;
                if (lexer.state == .comment or lexer.state == .cmake_comment or lexer.state == .nested_comment) {
                    single = null;
                    if (comment == null) comment = row;
                } else if (comment) |first| {
                    try add(&found, a, first, row);
                    comment = null;
                }
                continue;
            }
            if (tok.kind == .literal) {
                if (lang == .zig and last == null and std.mem.startsWith(u8, value, "\\\\")) single = .literal;
                if (lexer.state.literal() and lexer.state != .yaml_block) {
                    if (multi == null) multi = row;
                } else if (multi) |first| {
                    try add(&found, a, first, row);
                    multi = null;
                }
            }
            last = value[0];
            if (tok.kind != .punctuation) continue;
            switch (value[0]) {
                '{', '[', '(' => try stack.append(a, .{ .row = row, .char = value[0] }),
                '}', ']', ')' => {
                    const start = stack.getLastOrNull() orelse continue;
                    const match: u8 = switch (value[0]) {
                        '}' => '{',
                        ']' => '[',
                        else => '(',
                    };
                    if (start.char != match) continue;
                    _ = stack.pop();
                    // Preserve a following "else", "catch" or another opener.
                    const semicolon_comment = lang == .llvm_ir or lang == .mir;
                    const rest = std.mem.trimStart(u8, line[tok.end..], if (semicolon_comment) " \t,)]:" else " \t;,)]:");
                    const whole = rest.len == 0 or std.mem.startsWith(u8, rest, "//") or rest[0] == '#' or (semicolon_comment and rest[0] == ';');
                    try add(&found, a, start.row, if (whole) row else row -| 1);
                },
                else => {},
            }
        }
        if (run) |r| if (single != r.kind) {
            try add(&found, a, r.first, row - 1);
            run = null;
        };
        if (single != null and run == null) run = .{ .first = row, .kind = single.? };
        if (lang != .python) continue;
        if (last == null) {
            if (single == .comment and suites.items.len != 0 and m.indent > suites.items[suites.items.len - 1].indent) last_code = row;
            continue;
        }
        // A Python statement may span several physical lines. Indent only
        // matters at its start, and only the final colon opens a suite.
        const statement = continued orelse Suite{ .row = row, .indent = m.indent };
        if (continued == null) {
            while (suites.getLastOrNull()) |suite| {
                if (m.indent > suite.indent) break;
                _ = suites.pop();
                try add(&found, a, suite.row, last_code);
            }
            if (prev) |suite| if (m.indent > suite.indent) {
                try suites.append(a, suite);
            };
        }
        continued = if (stack.items.len != 0 or lexer.state.literal() or last.? == '\\') statement else null;
        prev = if (last.? == ':' and continued == null) statement else null;
        last_code = row;
    };
    if (run) |r| try add(&found, a, r.first, last_content);
    for (suites.items) |suite| try add(&found, a, suite.row, last_code);
    if (lang == .toml or lang == .markdown or lang == .assembly or lang == .yaml or lang == .mir) {
        for (structure.opened.items) |entry| try add(&found, a, entry.row, structure.last_content);
    }

    try self.install(persistent, a, &found, scratch == null, false);
}

/// Preserve the live selection and collapsed state, including user actions
/// performed after the snapshot left the editor thread.
pub fn accept(self: *Folds, a: Allocator, fresh: *Folds) !void {
    try self.install(a, a, &fresh.ranges, true, true);
}

fn install(self: *Folds, persistent: Allocator, a: Allocator, found: *std.ArrayList(Range), take: bool, sorted: bool) !void {
    const original = found.items.len;
    for (self.ranges.items) |r| if (r.manual and r.closed) {
        try found.append(a, r);
    };
    if (!sorted or found.items.len != original) std.mem.sort(Range, found.items, {}, Range.less);
    // Keep one unambiguous (outermost) action per gutter row.
    var n: usize = 0;
    var old: usize = 0;
    for (found.items) |r| {
        if (!r.manual and n != 0 and found.items[n - 1].first == r.first) continue;
        while (old < self.ranges.items.len and self.ranges.items[old].first < r.first) old += 1;
        found.items[n] = r;
        if (!r.manual and old < self.ranges.items.len) {
            const previous = self.ranges.items[old];
            found.items[n].closed = !previous.manual and previous.closed and previous.first == r.first and previous.last == r.last;
        }
        n += 1;
    }
    found.items.len = n;
    try self.spans.ensureTotalCapacity(persistent, n);
    if (take) {
        std.mem.swap(std.ArrayList(Range), &self.ranges, found);
    } else {
        try self.ranges.resize(persistent, n);
        @memcpy(self.ranges.items, found.items);
    }
    const had_hidden_rows = self.spans.items.len != 0;
    const old_generation = self.generation;
    self.project();
    // Publishing new gutter actions alone does not alter the projection.
    if (!had_hidden_rows and self.spans.items.len == 0) self.generation = old_generation;
}

test "fold projection, nested state, navigation and edits use physical positions" {
    const t = std.testing;
    var doc = try Doc.init(t.allocator, "demo.zig", "const n=1;\nfn main() void {\n    if(true){\n        use();\n    }\n}\nend();");
    defer doc.deinit();
    const f = &doc.index.folds;
    try doc.fold(2, .toggle);
    try t.expectEqual(5, doc.visibleLines());
    try doc.fold(1, .toggle);
    try t.expectEqual(3, doc.visibleLines());
    try t.expectEqual(1, f.visual(5));
    try t.expectEqual(6, f.source(2));
    doc.move(doc.startOf(1), false);
    doc.vertical(1, false);
    try t.expectEqual(6, doc.location().row);
    doc.horizontal(false, false, false);
    try t.expectEqual(doc.endOf(1), doc.caret.pos);
    try doc.fold(1, .toggle);
    try t.expect(f.at(2).?.closed);
    try t.expect(!doc.dirty());
    doc.move(0, false);
    try doc.insert("// banner\n");
    try doc.index.update(&doc);
    try t.expect(f.at(3).?.closed);
    try doc.undo(false);
    try doc.index.update(&doc);
    try t.expect(f.at(2).?.closed);
    try doc.fold(0, .collapse_all);
    try t.expect(doc.find("use", false, true));
    try t.expectEqual(3, doc.location().row);
    try t.expectEqual(doc.lineCount(), doc.visibleLines());
    try t.expect(!doc.dirty());
}

test "Zig folding without an AST skips the same literal and comment delimiters" {
    const t = std.testing;
    var doc = try Doc.init(t.allocator, "example.zig",
        \\fn example() void {
        \\    // )
        \\    // }
        \\    const text =
        \\        \\[
        \\        \\}
        \\    ;
        \\    if (10 / 2 > 0) {
        \\        _ = "\" }"; // ]
        \\        _ = '{';
        \\        _ = text;
        \\    }
        \\}
    );
    defer doc.deinit();
    try doc.index.update(&doc);
    try t.expectEqual(0, doc.index.issues.items.len);
    try t.expectEqual(12, doc.index.folds.at(0).?.last);
    try t.expectEqual(2, doc.index.folds.at(1).?.last);
    try t.expectEqual(5, doc.index.folds.at(4).?.last);
    try t.expectEqual(11, doc.index.folds.at(7).?.last);
    var scanned: Folds = .{};
    defer scanned.deinit(t.allocator);
    try scanned.update(&doc.index, null, &doc, null);
    try t.expectEqualDeep(doc.index.folds.ranges.items, scanned.ranges.items);
}

test "Python suites, docstrings and comments are distinct fold targets" {
    const t = std.testing;
    var doc = try Doc.init(t.allocator, "demo.py", "def test():\n    \"\"\"demo\nnot code: {\n    \"\"\"\n    if ready: # } \n        return '}'\n\nother()\n# a\n# b\n");
    defer doc.deinit();
    try doc.index.update(&doc);
    const f = &doc.index.folds;
    try t.expectEqual(5, f.at(0).?.last);
    try t.expectEqual(3, f.at(1).?.last);
    try t.expectEqual(5, f.at(4).?.last);
    try t.expectEqual(9, f.at(8).?.last);
    try doc.fold(0, .collapse_all);
    try t.expectEqual(5, doc.visibleLines());
    for (0..doc.visibleLines()) |v| try t.expectEqual(v, f.visual(f.source(v)));
    try doc.fold(0, .expand_all);
    try t.expectEqual(11, doc.visibleLines());
}

test "preprocessor folds nest, skip comments and keep import groups independent" {
    var doc = try Doc.init(std.testing.allocator, "app.hpp", "#ifndef APP\n#define APP\n#  if (FLAG)\n#include <a>\n#include <b>\n/* #endif */\n# endif\n#endif\n");
    defer doc.deinit();
    try doc.index.update(&doc);
    const f = &doc.index.folds;
    try std.testing.expectEqual(7, f.at(0).?.last);
    try std.testing.expectEqual(6, f.at(2).?.last);
    try std.testing.expectEqual(4, f.at(3).?.last);
    try doc.fold(0, .collapse_all);
    try std.testing.expectEqual(2, doc.visibleLines());
    try doc.fold(0, .toggle);
    try std.testing.expect(f.at(2).?.closed);
}

test "raw strings ignore embedded brackets, import lines and false terminators" {
    const t = std.testing;
    var cpp = try Doc.init(t.allocator, "test.cpp",
        \\void test() {
        \\  auto s = u8R"doc(
        \\  } )" /*
        \\#include "not-a-header.h"
        \\  )doc";
        \\  auto x = R"()";
        \\}
    );
    defer cpp.deinit();
    try cpp.index.update(&cpp);
    try t.expectEqual(0, cpp.index.imports.items.len);
    try t.expectEqual(6, cpp.index.folds.at(0).?.last);
    try t.expectEqual(4, cpp.index.folds.at(1).?.last);
    try t.expectEqual(2, cpp.index.folds.ranges.items.len);
    try t.expectEqual(syntax.Kind.literal, cpp.index.mini.items[3].kind);
    var zig = try Doc.init(t.allocator, "app.zig",
        \\const s =
        \\    \\{ example:
        \\    \\  value }
        \\    // first
        \\    // last
        \\;
    );
    defer zig.deinit();
    try zig.index.update(&zig);
    try t.expectEqual(2, zig.index.folds.at(1).?.last);
    try t.expectEqual(4, zig.index.folds.at(3).?.last);
}

test "multiline Python signatures fold with the body and preserve top-level comments" {
    var doc = try Doc.init(std.testing.allocator, "a.py", "def build(\n    args,\n):\n    if (\n        ready\n    ):\n        work()\n# outside\n");
    defer doc.deinit();
    try doc.index.update(&doc);
    try std.testing.expectEqual(6, doc.index.folds.at(0).?.last);
    try std.testing.expectEqual(6, doc.index.folds.at(3).?.last);
    try doc.fold(0, .collapse_all);
    try std.testing.expectEqual(3, doc.visibleLines());
}

test "a multiline literal can be the entire suite or the only member argument" {
    var doc = try Doc.init(std.testing.allocator, "app.py", "def foo():\n    \"\"\"text\n}\n    \"\"\"\nbar()\n");
    defer doc.deinit();
    try doc.index.update(&doc);
    try std.testing.expectEqual(3, doc.index.folds.at(0).?.last);
    var java = try Doc.init(std.testing.allocator, "App.java", "class A {\n  String text = \"\"\"\n}\n  \"\"\";\n}\n");
    defer java.deinit();
    try java.index.update(&java);
    try std.testing.expectEqual(4, java.index.folds.at(0).?.last);
    try std.testing.expectEqual(3, java.index.folds.at(1).?.last);
}

test "do not swallow else branches or match commented delimiters" {
    const t = std.testing;
    for ([_][]const u8{ "example.cpp", "example.c", "Example.java" }) |file| {
        var doc = try Doc.init(t.allocator, file, "/* {\n   } */\nif (ok) {\n  log(\"}\");\n} else {\n  log(\"{\"); // }\n}\n");
        defer doc.deinit();
        try doc.index.update(&doc);
        const f = &doc.index.folds;
        try t.expectEqual(3, f.ranges.items.len);
        try t.expectEqual(1, f.at(0).?.last);
        try t.expectEqual(3, f.at(2).?.last);
        try t.expectEqual(6, f.at(4).?.last);
        doc.move(doc.startOf(3), false);
        try doc.fold(3, .collapse);
        try t.expectEqual(2, doc.location().row);
        try doc.fold(2, .expand);
        try t.expectEqual(doc.lineCount(), doc.visibleLines());
    }
}

test "a selected range folds without syntax and restores overlapping syntax on expansion" {
    const t = std.testing;
    var text = try Doc.init(t.allocator, "notes.txt", "one\ntwo\nthree\nfour\nfive");
    defer text.deinit();
    text.select(text.startOf(4), text.startOf(1));
    try text.fold(1, .collapse);
    try t.expectEqual(3, text.visibleLines());
    try text.fold(1, .collapse_all);
    try t.expectEqual(3, text.visibleLines());
    try t.expectEqual(4, text.index.folds.source(2));
    text.move(0, false);
    try text.insert("zero\n");
    try text.index.update(&text);
    try t.expect(text.index.folds.at(2).?.manual);
    text.move(text.startOf(3), false);
    try t.expectEqual(6, text.visibleLines());
    try t.expect(text.index.folds.at(2) == null);
    var src = try Doc.init(t.allocator, "abc.c", "void f(){\n  call();\n  next();\n}\n");
    defer src.deinit();
    src.select(0, src.startOf(2));
    try src.fold(0, .collapse);
    try t.expectEqual(1, src.index.folds.at(0).?.last);
    try src.fold(0, .toggle);
    try t.expectEqual(3, src.index.folds.at(0).?.last);
    try t.expect(!src.index.folds.at(0).?.closed);
}

test "deleting across a folded edge reveals before changing bytes" {
    const t = std.testing;
    const original = "fn f() void {\n    a_really_really_long_name();\n}\nnext();";
    var doc = try Doc.init(t.allocator, "sample.zig", original);
    defer doc.deinit();
    const f = &doc.index.folds;
    try doc.fold(0, .toggle);
    const narrow = f.visibleWidths(doc.index.mini.items, doc.index.max_columns);
    try t.expectEqual(2, narrow.hidden);
    try t.expect(narrow.columns < doc.index.max_columns);
    doc.move(doc.endOf(0), false);
    try doc.erase(true, false);
    try t.expectEqualStrings(original, doc.text());
    try t.expectEqual(4, doc.visibleLines());
    try t.expectEqual(doc.index.max_columns, f.visibleWidths(doc.index.mini.items, doc.index.max_columns).columns);
    doc.move(doc.startOf(3), false);
    try doc.fold(0, .toggle);
    try doc.erase(false, true);
    try t.expectEqualStrings(original, doc.text());
    try t.expect(!doc.dirty());
    try t.expectEqual(4, doc.visibleLines());
    try doc.fold(0, .toggle);
    doc.move(0, false);
    try doc.insert("// header\n");
    try doc.index.update(&doc);
    try t.expect(f.at(1).?.closed);
    try doc.undo(false);
    try doc.index.update(&doc);
    try t.expect(f.at(0).?.closed);
    try t.expect(!doc.dirty());
}

test "arrow keys stop on the last visible line and explicit navigation reveals EOF" {
    const t = std.testing;
    var doc = try Doc.init(t.allocator, "a.txt", "first\nsecond\nlast");
    defer doc.deinit();
    doc.select(0, doc.text().len);
    try doc.fold(2, .collapse);
    doc.horizontal(true, false, false);
    try t.expectEqual(1, doc.visibleLines());
    try t.expectEqual(doc.endOf(0), doc.caret.pos);
    doc.move(doc.text().len, false);
    try t.expectEqual(3, doc.visibleLines());
}
