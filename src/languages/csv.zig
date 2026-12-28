//! CSV and TSV use one offset per logical record. Cells and references are
//! decoded on demand, including quoted fields spanning several physical lines.
const std = @import("std");
const m = @import("model.zig");
const Allocator = std.mem.Allocator;
const Span = m.Span;

const Cell = struct {
    raw: Span,
    content: Span,
    quoted: bool,
    issue: ?[]const u8 = null,

    fn value(self: Cell, a: Allocator, text: []const u8) ![]const u8 {
        const v = self.content.slice(text);
        if (self.quoted and std.mem.find(u8, v, "\"\"") != null) return std.mem.replaceOwned(u8, a, v, "\"\"", "\"");
        return v;
    }
};
const Record = struct {
    pos: usize,
    done: bool = false,

    fn next(self: *Record, text: []const u8, sep: u8) ?Cell {
        if (self.done) return null;
        const start = self.pos;
        const quoted = start < text.len and text[start] == '"';
        var i = start + @as(usize, @intFromBool(quoted));
        const left = i;
        var issue: ?[]const u8 = null;
        if (quoted) {
            while (i < text.len) : (i += 1) {
                if (text[i] != '"') continue;
                if (i + 1 == text.len or text[i + 1] != '"') break;
                i += 1;
            }
            if (i == text.len) issue = "Unterminated quoted field";
        }
        const right = i;
        if (quoted and i < text.len) i += 1;
        while (i < text.len and text[i] != sep and text[i] != '\n' and text[i] != '\r') : (i += 1) {
            if (quoted and text[i] != ' ' and text[i] != '\t') issue = "Unexpected characters after closing quote";
            if (!quoted and text[i] == '"') issue = "Escape a literal quote inside a quoted field";
        }
        self.done = i == text.len or text[i] != sep;
        self.pos = if (i < text.len) i + 1 else i;
        if (i < text.len and text[i] == '\r' and self.pos < text.len and text[self.pos] == '\n') self.pos += 1;
        return .{
            .raw = .{ .start = start, .end = i },
            .content = .{ .start = left, .end = if (quoted) right else i },
            .quoted = quoted,
            .issue = issue,
        };
    }
};

pub const Table = struct {
    separator: u8,
    records: []const u32,
    const Selection = struct { row: usize, column: usize, cell: Cell };

    fn at(table: Table, text: []const u8, offset: usize) ?Selection {
        if (table.records.len == 0 or offset < table.records[0]) return null;
        var lo: usize = 0;
        var hi = table.records.len;
        while (lo + 1 < hi) {
            const mid = (lo + hi) / 2;
            if (table.records[mid] <= offset) lo = mid else hi = mid;
        }
        var record = Record{ .pos = table.records[lo] };
        var col: usize = 0;
        while (record.next(text, table.separator)) |cell| : (col += 1) {
            if (cell.raw.contains(offset)) return .{ .row = lo, .column = col, .cell = cell };
        }
        return null;
    }
    fn columnAt(table: Table, text: []const u8, start: u32, column: usize) ?Cell {
        var record = Record{ .pos = start };
        for (0..column) |_| _ = record.next(text, table.separator) orelse return null;
        return record.next(text, table.separator);
    }
    pub fn linkAt(table: Table, text: []const u8, offset: usize, index: *const m.Index) ?m.Link {
        const selected = table.at(text, offset) orelse return null;
        if (selected.row == 0 or selected.column >= index.symbols.items.len) return null;
        const column = index.symbols.items[selected.column];
        return .{ .span = selected.cell.raw, .key = column.key, .detail = column.name };
    }
    pub fn cells(table: Table, a: Allocator, text: []const u8, key: []const u8) ![]const Span {
        const column = try std.fmt.parseInt(usize, key, 10);
        var spans: std.ArrayList(Span) = .empty;
        if (table.records.len == 0) return &.{};
        for (table.records[1..]) |start| {
            const cell = table.columnAt(text, start, column) orelse continue;
            try spans.append(a, cell.raw);
            if (spans.items.len == 999) break;
        }
        return spans.items;
    }
    pub fn complete(table: Table, a: Allocator, text: []const u8, offset: usize, index: *const m.Index, out: *m.Completions) !void {
        const selected = table.at(text, offset) orelse blk: {
            if (table.records.len == 0 or offset != text.len or text[text.len - 1] != '\n') return;
            // A blank line after the final record isn't stored in the
            // index. Still offer column zero when starting the next row.
            const empty = Span{ .start = offset, .end = offset };
            break :blk Selection{
                .row = table.records.len,
                .column = 0,
                .cell = .{ .raw = empty, .content = empty, .quoted = false },
            };
        };
        const span = selected.cell.raw;
        if (std.mem.findAny(u8, span.slice(text), "\r\n") != null) return;
        const prefix = text[span.start..offset];
        if (selected.row > 0) {
            // Prefer values from the same column. Never change quoting or
            // insert an unescaped delimiter into the destination field.
            for (table.records[1..@min(257, table.records.len)], 1..) |start, row| {
                if (row == selected.row) continue;
                const cell = table.columnAt(text, start, selected.column) orelse continue;
                const raw = cell.raw.slice(text);
                if (cell.issue != null or raw.len > 256 or std.mem.findAny(u8, raw, "\r\n") != null) continue;
                if (std.ascii.startsWithIgnoreCase(raw, prefix) or std.ascii.startsWithIgnoreCase(cell.content.slice(text), prefix))
                    try out.add(a, .{ .label = raw, .kind = 12, .detail = "Value in this column", .span = span });
            }
        }
        for (index.symbols.items) |s| {
            const raw = s.span.slice(text);
            if (raw.len > 256 or std.mem.findAny(u8, raw, "\r\n") != null) continue;
            if (std.ascii.startsWithIgnoreCase(raw, prefix) or std.ascii.startsWithIgnoreCase(s.name, prefix))
                try out.add(a, .{ .label = s.name, .insert = raw, .span = span, .detail = s.detail, .kind = 5 });
        }
    }
};

fn separator(name: []const u8, text: []const u8) u8 {
    if (std.ascii.endsWithIgnoreCase(name, ".tsv")) return '\t';
    var quoted = false;
    var counts = [_]usize{ 0, 0, 0 };
    for (text) |ch| {
        if (ch == '"') quoted = !quoted;
        if (quoted) continue;
        switch (ch) {
            ',' => counts[0] += 1,
            ';' => counts[1] += 1,
            '\t' => counts[2] += 1,
            '\r', '\n' => break,
            else => {},
        }
    }
    if (counts[2] > @max(counts[0], counts[1])) return '\t';
    return if (counts[1] > counts[0]) ';' else ',';
}

pub fn parse(a: Allocator, name: []const u8, text: []const u8, index: *m.Index) !Table {
    var start = m.contentStart(text);
    while (start < text.len and (text[start] == '\n' or text[start] == '\r')) start += 1;
    const sep = separator(name, text[start..]);
    var records: std.ArrayList(u32) = .empty;
    var names = std.StringHashMapUnmanaged(void).empty;
    var columns: usize = 0;
    while (start < text.len) {
        if (text[start] == '\r' or text[start] == '\n') {
            start += 1;
            continue;
        }
        try records.append(a, @intCast(start));
        var record = Record{ .pos = start };
        var n: usize = 0;
        var end = start;
        while (record.next(text, sep)) |cell| : (n += 1) {
            end = cell.raw.end;
            if (cell.issue) |msg| try index.diagnose(a, .{ .span = cell.raw, .message = msg });
            if (records.items.len != 1 or n >= 4096) continue;
            const value = try cell.value(a, text);
            const title = if (value.len == 0 or value.len > 256 or std.mem.findAny(u8, value, "\r\n") != null)
                try std.fmt.allocPrint(a, "Column {d}", .{n + 1})
            else
                value;
            if (value.len == 0) try index.diagnose(a, .{ .span = cell.raw, .message = "Empty column heading", .severity = 2 });
            if ((try names.getOrPut(a, title)).found_existing)
                try index.diagnose(a, .{ .span = cell.raw, .message = "Duplicate column heading", .severity = 2 });
            try index.declare(a, .{
                .name = title,
                .key = try std.fmt.allocPrint(a, "{d}", .{n}),
                .kind = 8,
                .span = cell.raw,
                .detail = try std.fmt.allocPrint(a, "Column {d}", .{n + 1}),
            });
        }
        if (records.items.len == 1) {
            columns = n;
        } else if (columns != n and index.diagnostics.items.len < 100) {
            try index.diagnose(a, .{
                .span = .{ .start = start, .end = end },
                .message = try std.fmt.allocPrint(a, "Expected {d} columns, found {d}", .{ columns, n }),
                .severity = 2,
            });
        }
        start = record.pos;
    }
    return .{ .separator = sep, .records = records.items };
}

test "CSV quoted fields, multiline records and duplicate header links retain the column index" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const text = "\xef\xbb\xbf\"name\",name,\"d\"\"e\"\r\n\"🌿,\na\",b,\nX,Y,Z\nr,t\n";
    var index = m.Index{};
    const table = try parse(a, "x.csv", text, &index);
    try t.expectEqual(4, table.records.len);
    try t.expectEqual(2, index.diagnostics.items.len);
    try t.expectEqualStrings("d\"e", index.symbols.items[2].name);
    const link = table.linkAt(text, std.mem.find(u8, text, "b,").?, &index).?;
    try t.expectEqualStrings("1", link.key);
    try t.expectEqual(3, (try table.cells(a, text, link.key)).len);
    try t.expectEqual(2, (try table.cells(a, text, "2")).len);
}

test "TSV preserves commas, escaped quotes and empty cells, CSV offers common values" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var index = m.Index{};
    const tsv = try parse(a, "sheet.tsv", "name\tcity\nA,B\t\n", &index);
    try t.expectEqual(2, tsv.records.len);
    try t.expectEqual(0, index.diagnostics.items.len);
    index = .{};
    const text = "name;city\nAlice;北京\nAn;巴黎\nA;北";
    const csv = try parse(a, "sheet.csv", text, &index);
    var out = m.Completions{};
    try csv.complete(a, text, text.len, &index, &out);
    try t.expectEqualStrings("北京", out.items.items[0].label);
    try t.expectEqualStrings("北", out.items.items[0].span.slice(text));
    index = .{};
    _ = try parse(a, "bad.csv", "k,v\na,\"oops", &index);
    try t.expectEqual(1, index.diagnostics.items.len);
}
