//! Shell and PowerShell share line snapshots, but differ in quoting,
//! escaping, parameters and block delimiters.
const std = @import("std");
const syntax = @import("syntax.zig");
const Lexer = syntax.Lexer;
const Kind = syntax.Kind;
const Token = syntax.Token;
const Symbol = @import("structured.zig").Symbol;
const shell_keywords = syntax.words("if then elif else fi for in do done while until select case esac function time coproc break continue return exit export local readonly declare typeset unset source");
const ps_keywords = syntax.words("begin break catch class clean continue data define do dynamicparam else elseif end enum exit filter finally for foreach from function if in param process return switch throw trap try until using var while workflow");
const command_leaders = syntax.words("if then else elif while until do");
const space = " \t";

fn starts(s: []const u8, prefix: []const u8) bool {
    return std.mem.startsWith(u8, s, prefix);
}

fn rest(l: *Lexer, kind: Kind) Kind {
    l.pos = l.line.len;
    return kind;
}

fn quoted(l: *Lexer, q: u8) Kind {
    const ps = l.lang == .powershell;
    const s = l.line;
    while (l.pos < s.len) {
        const c = s[l.pos];
        l.pos += 1;
        if (c == q) {
            if (ps and l.pos < s.len and s[l.pos] == q) {
                l.pos += 1;
                continue;
            }
            l.state = .normal;
            return .literal;
        }
        if (q != '\'' and c == (if (ps) @as(u8, 96) else '\\') and l.pos < s.len) l.pos += 1;
    }
    l.state = .{ .script_quote = q };
    return .literal;
}

// Store the source offset of the operator, not a borrowed slice into an
// editable buffer. This covers quoted markers and tab-stripping <<-.
const HereDoc = struct {
    marker: []const u8,
    strip_tabs: bool,
    fn parse(s: []const u8) ?HereDoc {
        if (!starts(s, "<<") or starts(s, "<<<")) return null;
        const strip = starts(s, "<<-");
        const tail = std.mem.trimStart(u8, if (strip) s[3..] else s[2..], space);
        if (tail.len == 0) return null;
        const name = if (tail[0] == '"' or tail[0] == '\'')
            tail[1 .. std.mem.findScalarPos(u8, tail, 1, tail[0]) orelse return null]
        else blk: {
            var n: usize = 0;
            while (n < tail.len and Lexer.ident(tail[n])) n += 1;
            break :blk tail[0..n];
        };
        if (name.len == 0) return null;
        return .{ .marker = name, .strip_tabs = strip };
    }
};

fn commandPosition(lead: []const u8) bool {
    if (lead.len == 0 or std.mem.findScalar(u8, ";|&({", lead[lead.len - 1]) != null) return true;
    const suffix = lead[lead.len -| 6..];
    const start = if (std.mem.findLastAny(u8, suffix, " \t;|&({")) |pos| pos + 1 else 0;
    return command_leaders.has(suffix[start..]);
}

fn keyword(l: *Lexer, word: []const u8, start: usize) Kind {
    const ps = l.lang == .powershell;
    const lead = std.mem.trimEnd(u8, l.line[0..start], space);
    const command = commandPosition(lead);
    if (ps) {
        if (word[0] == '-') return .field;
        var buf: [32]u8 = undefined;
        if (word.len <= buf.len and ps_keywords.has(std.ascii.lowerString(&buf, word))) return .keyword;
        if (std.mem.findScalar(u8, word, '-') != null) return .function;
        if (start > 0 and l.line[start - 1] == '[') return .type_name;
    } else if (shell_keywords.has(word) and (command or std.mem.eql(u8, word, "in"))) return .keyword;
    if (l.pos < l.line.len and l.line[l.pos] == '=') return .builtin;
    if (command) return .function;
    return .normal;
}

pub fn read(l: *Lexer) Kind {
    const ps = l.lang == .powershell;
    const s = l.line;
    const start = l.pos;
    const c = s[start];
    const tail = s[start..];
    switch (l.state) {
        .here_string => |q| {
            if (start == 0 and tail.len >= 2 and c == q and tail[1] == '@') l.state = .normal;
            return rest(l, .literal);
        },
        .script_quote => |q| return quoted(l, q),
        .here_doc => |at| {
            if (at < l.source.len) {
                if (HereDoc.parse(l.source[at..])) |doc| {
                    const line = if (doc.strip_tabs) std.mem.trimStart(u8, s, "\t") else s;
                    if (std.mem.eql(u8, line, doc.marker)) l.state = .normal;
                    return rest(l, .literal);
                }
            }
            l.state = .normal;
        },
        else => {},
    }
    if (ps and (l.state == .comment or starts(tail, "<#"))) {
        const skip: usize = if (l.state == .comment) 0 else 2;
        l.state = .comment;
        const end = std.mem.findPos(u8, tail, skip, "#>") orelse return rest(l, .comment);
        l.pos = start + end + 2;
        l.state = .normal;
        return .comment;
    }
    if (c == '#' and (start == 0 or std.mem.findScalar(u8, " \t;|&(){}", s[start - 1]) != null)) return rest(l, .comment);
    // A bitwise shift inside $((...)) must never consume the next lines.
    if (!ps and c == '(' and (l.shell_arithmetic != 0 or starts(tail, "(("))) l.shell_arithmetic += 1;
    if (!ps and c == ')' and l.shell_arithmetic != 0) l.shell_arithmetic -= 1;
    if (!ps and l.shell_arithmetic == 0 and starts(tail, "<<") and (start == 0 or s[start - 1] != '<') and l.source.len > 0 and HereDoc.parse(tail) != null) {
        l.state = .{ .here_doc = @intCast(l.base + l.pos) };
        return rest(l, .literal);
    }
    if (ps and (starts(tail, "@\"") or starts(tail, "@'")) and std.mem.trimStart(u8, tail[2..], space).len == 0) {
        l.state = .{ .here_string = tail[1] };
        return rest(l, .literal);
    }
    l.pos += 1;
    if (c == '"' or c == '\'' or (!ps and c == 96)) return quoted(l, c);
    if (ps and c == '@' and tail.len > 1 and (tail[1] == '(' or tail[1] == '{')) return .punctuation;
    if (c == '$' or (ps and c == '@')) {
        if (tail.len > 1 and tail[1] == '{') {
            l.pos = if (std.mem.findScalarPos(u8, s, l.pos + 1, '}')) |end| end + 1 else s.len;
        } else if (!ps and l.pos < s.len and std.mem.findScalar(u8, "@*#?-$!", s[l.pos]) != null) {
            l.pos += 1;
        } else {
            while (l.pos < s.len and (Lexer.ident(s[l.pos]) or (ps and s[l.pos] == ':'))) l.pos += 1;
        }
        const name = s[start..l.pos];
        if (ps and (std.ascii.eqlIgnoreCase(name, "$null") or std.ascii.eqlIgnoreCase(name, "$true") or std.ascii.eqlIgnoreCase(name, "$false"))) return .special;
        return .builtin;
    }
    if ((ps and c == 96) or (!ps and c == '\\')) {
        if (l.pos < s.len) l.pos += std.unicode.utf8ByteSequenceLength(s[l.pos]) catch 1;
        return .literal;
    }
    if (std.ascii.isDigit(c)) {
        while (l.pos < s.len and (std.ascii.isDigit(s[l.pos]) or s[l.pos] == '.')) l.pos += 1;
        return .number;
    }
    if (Lexer.ident(c) or (c == '-' and l.pos < s.len and Lexer.ident(s[l.pos]))) {
        while (l.pos < s.len and (Lexer.ident(s[l.pos]) or s[l.pos] == '-' or (ps and s[l.pos] == ':'))) l.pos += 1;
        return keyword(l, s[start..l.pos], start);
    }
    return .punctuation;
}

pub fn symbol(l: *Lexer, t: Token) ?Symbol {
    if (t.kind == .keyword) {
        const head = l.line[t.start..t.end];
        const class = std.ascii.eqlIgnoreCase(head, "class") or std.ascii.eqlIgnoreCase(head, "enum");
        if (!class and !std.ascii.eqlIgnoreCase(head, "function") and !std.ascii.eqlIgnoreCase(head, "filter")) return null;
        const name = l.next() orelse return null;
        if (!Lexer.ident(l.line[name.start])) return null;
        return .{ .token = name, .kind = if (class) .type_name else .function };
    }
    const tail = std.mem.trimStart(u8, l.line[t.end..], space);
    if (l.lang == .shell and t.kind == .function and starts(tail, "(") and starts(std.mem.trimStart(u8, tail[1..], space), ")")) {
        return .{ .token = t, .kind = .function };
    }
    if (t.kind == .builtin and starts(tail, "=") and t.start == 0) return .{ .token = t, .kind = .constant };
    return null;
}
