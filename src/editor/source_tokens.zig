//! A streaming view of the editor lexer for source navigation. This works
//! directly on immutable snapshots so jobs never construct a temporary tab.
const std = @import("std");
const syntax = @import("syntax.zig");
const Stream = @This();

pub const Token = struct {
    text: []const u8,
    kind: syntax.Kind,
    offset: usize,
    row: usize,
    column: usize,

    pub fn is(self: Token, word: []const u8) bool {
        return std.mem.eql(u8, self.text, word);
    }
    pub fn name(self: Token) bool {
        return self.kind != .literal and self.kind != .number and self.kind != .punctuation and self.kind != .comment and syntax.Lexer.ident(self.text[0]);
    }
};

lexer: syntax.Lexer,
row: usize = 0,

pub fn init(lang: syntax.Language, source: []const u8) Stream {
    return .{ .lexer = .{ .lang = lang, .source = source, .line = std.mem.sliceTo(source, '\n') } };
}

pub fn next(self: *Stream) ?Token {
    const l = &self.lexer;
    while (true) {
        if (l.nextStructural()) |token| {
            if (token.kind == .comment) continue;
            // PowerShell highlighting groups drive-qualified words. For a
            // declaration "class Child:Base", the colon is a separator.
            var end = token.end;
            if (l.lang == .powershell and token.kind != .literal and token.kind != .builtin) {
                if (std.mem.findScalar(u8, l.line[token.start..end], ':')) |i| if (i > 0) {
                    end = token.start + i;
                    l.pos = end;
                };
            }
            return .{
                .text = l.line[token.start..end],
                .kind = token.kind,
                .offset = l.base + token.start,
                .column = token.start,
                .row = self.row,
            };
        }
        const start = l.base + l.line.len + 1;
        if (start >= l.source.len) return null;
        l.line = std.mem.sliceTo(l.source[start..], '\n');
        l.base = start;
        l.pos = 0;
        self.row += 1;
    }
}

pub fn peek(self: Stream) ?Token {
    var copy = self;
    return copy.next();
}

pub fn eat(self: *Stream, value: []const u8) bool {
    var copy = self.*;
    const token = copy.next() orelse return false;
    if (!token.is(value)) return false;
    self.* = copy;
    return true;
}

pub fn paired(self: *Stream, open: []const u8, close: []const u8) bool {
    var depth: usize = 1;
    while (self.next()) |tok| {
        if (tok.is(open)) depth += 1;
        if (tok.is(close)) {
            depth -= 1;
            if (depth == 0) return true;
        }
    }
    return false;
}
