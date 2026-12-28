//! Parsers keep byte spans and string slices into one document-owned arena.
//! Only the protocol boundary converts them to UTF-16 line/character pairs.
const std = @import("std");
const Allocator = std.mem.Allocator;
const wire = @import("../lsp/protocol.zig");
pub fn contentStart(text: []const u8) usize {
    return if (std.mem.startsWith(u8, text, "\xef\xbb\xbf")) 3 else 0;
}

pub const Span = struct {
    start: usize,
    end: usize,

    pub fn contains(span: Span, offset: usize) bool {
        return offset >= span.start and offset <= span.end;
    }
    pub fn slice(span: Span, text: []const u8) []const u8 {
        return text[span.start..span.end];
    }
    pub fn of(text: []const u8, part: []const u8) Span {
        const start = @intFromPtr(part.ptr) - @intFromPtr(text.ptr);
        return .{ .start = start, .end = start + part.len };
    }
};

pub const Symbol = struct {
    name: []const u8,
    key: []const u8,
    span: Span,
    detail: []const u8 = "",
    kind: u8 = 13,
};
pub const Link = struct {
    span: Span,
    key: []const u8,
    file: []const u8 = "",
    detail: []const u8 = "",
    navigation_only: bool = false,
};
pub const Diagnostic = struct {
    span: Span,
    message: []const u8,
    severity: u8 = 1,
};
pub const Index = struct {
    symbols: std.ArrayList(Symbol) = .empty,
    links: std.ArrayList(Link) = .empty,
    diagnostics: std.ArrayList(Diagnostic) = .empty,

    /// Keep malformed or generated files from turning each byte into a
    /// separate LSP object. A partial index is still useful while editing.
    pub fn diagnose(self: *Index, a: Allocator, issue: Diagnostic) !void {
        if (self.diagnostics.items.len < 100) try self.diagnostics.append(a, issue);
    }
    pub fn declare(self: *Index, a: Allocator, entry: Symbol) !void {
        if (entry.name.len == 0 or entry.name.len > 512 or self.symbols.items.len >= 16384) return;
        try self.symbols.append(a, entry);
    }
    pub fn refer(self: *Index, a: Allocator, entry: Link) !void {
        if (self.links.items.len >= 65536) return;
        try self.links.append(a, entry);
    }

    pub fn find(self: *const Index, key: []const u8) ?Symbol {
        if (key.len == 0) return null;
        for (self.symbols.items) |symbol| if (std.mem.eql(u8, symbol.key, key)) return symbol;
        return null;
    }
    pub fn symbolAt(self: *const Index, offset: usize) ?Symbol {
        for (self.symbols.items) |symbol| if (symbol.span.contains(offset)) return symbol;
        return null;
    }
    pub fn linkAt(self: *const Index, offset: usize) ?Link {
        for (self.links.items) |link| if (link.span.contains(offset)) return link;
        return null;
    }
};

pub const Completion = struct {
    label: []const u8,
    kind: u8 = 10,
    span: Span,
    insert: ?[]const u8 = null,
    detail: []const u8 = "",
};

pub const Completions = struct {
    items: std.ArrayList(Completion) = .empty,
    pub fn add(self: *Completions, a: Allocator, item: Completion) !void {
        if (item.label.len == 0 or item.label.len > 256 or self.items.items.len >= 128) return;
        for (self.items.items) |prior| if (std.mem.eql(u8, prior.label, item.label)) return;
        try self.items.append(a, item);
    }
};

/// Include the untyped suffix when completing in the middle of a token.
pub fn word(text: []const u8, offset: usize, extra: []const u8) Span {
    var start = offset;
    var end = offset;
    while (start != 0 and wordByte(text[start - 1], extra)) start -= 1;
    while (end < text.len and wordByte(text[end], extra)) end += 1;
    return .{ .start = start, .end = end };
}
pub fn wordByte(c: u8, extra: []const u8) bool {
    return c >= 128 or c == '_' or std.ascii.isAlphanumeric(c) or std.mem.findScalar(u8, extra, c) != null;
}
pub fn offerWords(a: Allocator, out: *Completions, span: Span, prefix: []const u8, list: []const u8, kind: u8, detail: []const u8) !void {
    var it = std.mem.tokenizeScalar(u8, list, ' ');
    while (it.next()) |name| if (std.ascii.startsWithIgnoreCase(name, prefix)) {
        try out.add(a, .{ .span = span, .label = name, .kind = kind, .detail = detail });
    };
}

pub const Range = struct { start: wire.Position, end: wire.Position };
pub const Lines = struct {
    text: []const u8,
    starts: []const u32,
    marks: []const Mark,
    const Mark = struct { byte: u32, column: u32 };
    const step = 512;

    pub fn init(a: Allocator, text: []const u8) !Lines {
        if (text.len > std.math.maxInt(u32)) return error.FileTooLarge;
        const starts = try a.alloc(u32, std.mem.countScalar(u8, text, '\n') + 1);
        starts[0] = 0;
        var row: usize = 1;
        for (text, 0..) |c, i| if (c == '\n') {
            starts[row] = @intCast(i + 1);
            row += 1;
        };
        // Thousands of symbols may live on the very same line in a compact
        // POM or JSON document. Don't re-encode the whole prefix per range.
        var marks: std.ArrayList(Mark) = .empty;
        for (starts, 0..) |start, i| {
            const end = if (i + 1 < starts.len) starts[i + 1] - 1 else text.len;
            var pos: usize = start;
            var col: usize = 0;
            while (pos + step < end) {
                var right = pos + step;
                while (right > pos and text[right] & 0xc0 == 0x80) right -= 1;
                if (right == pos) return error.InvalidUtf8;
                col += try std.unicode.calcUtf16LeLen(text[pos..right]);
                try marks.append(a, .{ .byte = @intCast(right), .column = @intCast(col) });
                pos = right;
            }
        }
        return .{ .text = text, .starts = starts, .marks = marks.items };
    }
    pub fn byteOffset(self: Lines, pos: wire.Position) !usize {
        if (pos.line >= self.starts.len) return error.InvalidPosition;
        const from = self.starts[pos.line];
        return from + try wire.byteOffset(self.text[from..], .{ .line = 0, .character = pos.character });
    }
    pub fn position(self: Lines, offset: usize) wire.Position {
        const end = @min(offset, self.text.len);
        var low: usize = 0;
        var high = self.starts.len;
        while (low + 1 < high) {
            const middle = (low + high) / 2;
            if (self.starts[middle] > end) high = middle else low = middle;
        }
        var mark = Mark{ .byte = self.starts[low], .column = 0 };
        if (end - mark.byte >= step) {
            var left: usize = 0;
            var right = self.marks.len;
            while (left < right) {
                const mid = (left + right) / 2;
                if (self.marks[mid].byte <= end) left = mid + 1 else right = mid;
            }
            if (left > 0 and self.marks[left - 1].byte > mark.byte) mark = self.marks[left - 1];
        }
        const col = mark.column + (std.unicode.calcUtf16LeLen(self.text[mark.byte..end]) catch 0);
        return .{ .line = low, .character = col };
    }
    pub fn range(self: Lines, span: Span) Range {
        return .{ .start = self.position(span.start), .end = self.position(span.end) };
    }
};

test "a byte range after supplementary characters maps to the right UTF-16 column" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const lines = try Lines.init(arena.allocator(), "x\n🌿甲a");
    try std.testing.expectEqualDeep(wire.Position{ .line = 1, .character = 3 }, lines.position(9));
}

test "long minified lines use byte checkpoints without splitting UTF-8" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    var sample: std.ArrayList(u8) = .empty;
    const a = arena.allocator();
    for (0..600) |_| try sample.appendSlice(a, "😀字");
    try sample.append(a, '\n');
    for (0..500) |_| try sample.appendSlice(a, "🌿abc");
    try sample.appendSlice(a, "\ntail");
    const text = sample.items;
    const lines = try Lines.init(arena.allocator(), text);
    try t.expect(lines.marks.len > 8);
    for ([_]usize{ 0, 511, 515, 1022, 4200, 4201, 4712, 4716, 7701, text.len }) |off| {
        const pos = try wire.position(text, off);
        try t.expectEqualDeep(pos, lines.position(off));
        try t.expectEqual(off, try lines.byteOffset(pos));
    }
    try t.expectError(error.InvalidPosition, lines.byteOffset(.{ .line = 0, .character = 1 }));
    try t.expectError(error.InvalidPosition, lines.byteOffset(.{ .line = 3, .character = 0 }));
}
