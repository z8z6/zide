//! Small look-ahead cursor shared by Zig source navigation and build discovery.
const std = @import("std");
const Tokenizer = std.zig.Tokenizer;
const eq = std.mem.eql;

pub const Token = struct {
    tag: std.zig.Token.Tag = .eof,
    text: []const u8 = "",
    start: usize = 0,
    pub fn is(t: Token, name: []const u8) bool {
        return eq(u8, t.text, name);
    }
    pub fn id(t: Token) ?[]const u8 {
        if (t.tag != .identifier) return null;
        return if (std.mem.startsWith(u8, t.text, "@\"") and t.text.len >= 4) t.text[2 .. t.text.len - 1] else t.text;
    }
    pub fn string(t: Token) ?[]const u8 {
        return if (t.tag == .string_literal and t.text.len > 2) t.text[1 .. t.text.len - 1] else null;
    }
};

pub const Cursor = struct {
    text: [:0]const u8,
    lexer: Tokenizer,
    pub fn init(text: [:0]const u8) Cursor {
        return .{ .text = text, .lexer = .init(text) };
    }
    pub fn next(s: *Cursor) Token {
        const t = s.lexer.next();
        return .{ .tag = t.tag, .text = s.text[t.loc.start..t.loc.end], .start = t.loc.start };
    }
    pub fn eat(s: *Cursor, name: []const u8) bool {
        var copy = s.*;
        if (!copy.next().is(name)) return false;
        s.* = copy;
        return true;
    }
};
