//! Pyright supplies signatureHelp, but not inlayHint. Locate argument
//! boundaries with the editor lexer. Only the server supplies actual names.
const std = @import("std");
const Lexer = @import("../editor/syntax.zig").Lexer;
const Doc = @import("../editor/document.zig");
const Inlay = @import("inlay.zig");
const Call = Inlay.Call;

const Frame = struct {
    close: u8,
    call: bool,
    expecting: bool = true,
    stop: bool = false,
    value: Call = .{},
};

fn hasArgument(call: *const Call, range: Inlay.Range) bool {
    for (call.args[0..call.count]) |arg| {
        if (arg.line >= range.start.line and arg.line <= range.end.line) return true;
    }
    return false;
}

pub fn collect(out: []Call, doc: *const Doc, ranges: []const Inlay.Range) []const Call {
    var count: usize = 0;
    var budget: usize = 128 * 1024;
    var stack: [48]Frame = undefined;
    for (ranges) |range| {
        var depth: usize = 0;
        // A multiline call can straddle a page boundary. Keep the complete
        // positional argument order, but spend requests only inside the page.
        const first = range.start.line -| 12;
        const end = @min(doc.lineCount(), range.end.line + 1 + 12);
        for (first..end) |row| {
            const line = doc.line(row);
            if (line.len > budget) return out[0..count];
            budget -= line.len;
            var lex = Lexer.forLine(.python, doc, row, doc.index.mini.items[row].state);
            var callable = false;
            var declaration = false;
            while (lex.next()) |token| {
                if (token.kind == .comment) continue;
                const word = line[token.start..token.end];
                const ch = word[0];
                if (depth > 0) {
                    const top = &stack[depth - 1];
                    if (ch == top.close and token.kind == .punctuation) {
                        if (top.call and hasArgument(&top.value, range)) {
                            out[count] = top.value;
                            count += 1;
                            if (count == out.len) return out[0..count];
                        }
                        depth -= 1;
                        callable = true;
                        declaration = false;
                        continue;
                    }
                    if (top.call and !top.stop) {
                        if (token.kind == .keyword and (std.mem.eql(u8, word, "lambda") or std.mem.eql(u8, word, "for"))) {
                            top.stop = true;
                        } else if (ch == ',' and token.kind == .punctuation) {
                            top.expecting = true;
                        } else if (top.expecting) {
                            const tail = std.mem.trimStart(u8, line[token.end..], " \t");
                            const named = tail.len > 0 and tail[0] == '=' and (tail.len == 1 or tail[1] != '=');
                            // Stop before *args or keyword arguments. Mapping later
                            // arguments by ordinal would no longer be sound.
                            if (ch == '*' or named or top.value.count == top.value.args.len) {
                                top.stop = true;
                            } else {
                                top.value.args[top.value.count] = .{
                                    .line = row,
                                    .character = std.unicode.calcUtf16LeLen(line[0..token.start]) catch return out[0..count],
                                };
                                top.value.count += 1;
                                top.expecting = false;
                            }
                        }
                    }
                }
                if (token.kind == .punctuation and (ch == '(' or ch == '[' or ch == '{')) {
                    if (depth == stack.len) return out[0..count];
                    stack[depth] = .{ .close = if (ch == '(') ')' else if (ch == '[') ']' else '}', .call = callable and ch == '(' };
                    depth += 1;
                }
                callable = !declaration and switch (token.kind) {
                    .function, .field, .normal, .type_name => true,
                    else => false,
                };
                declaration = std.mem.eql(u8, word, "def") or std.mem.eql(u8, word, "class");
            }
        }
    }
    return out[0..count];
}

test "Python fallback ignores definitions, keywords, strings and nested commas" {
    const t = std.testing;
    var doc = try Doc.init(t.allocator, "fixture.py",
        \\def resize(width, height):
        \\    pass
        \\resize(12, height=36)  # resize(99, 99)
        \\resize(
        \\    get("test(), 😀", [1, 2]), 72
        \\)
        \\resize(*values)
        \\resize(width=20, height=40)
    );
    defer doc.deinit();
    try doc.index.update(&doc);
    var calls: [Call.max_calls]Call = undefined;
    const items = collect(&calls, &doc, &.{.{ .start = .{ .line = 0, .character = 0 }, .end = .{ .line = 7, .character = 28 } }});
    try t.expectEqual(3, items.len);
    try t.expectEqual(1, items[0].count);
    try t.expectEqual(2, items[1].count);
    try t.expectEqual(2, items[2].count);
    try t.expectEqual(4, items[2].args[0].line);
    try t.expectEqual(4, items[2].args[0].character);
    // The emoji before 72 occupies two protocol units.
    try t.expectEqual(31, items[2].args[1].character);
}

test "a multiline Python call keeps its argument order when the next page starts mid-call" {
    const t = std.testing;
    const padding: [29]u8 = @splat('\n');
    var doc = try Doc.init(t.allocator, "pages.py", &padding ++ "other(0)\nresize(\n  100,\n  200\n)\nother(3)");
    defer doc.deinit();
    try doc.index.update(&doc);
    var calls: [Call.max_calls]Call = undefined;
    for (31..33) |row| {
        const found = collect(&calls, &doc, &.{.{ .start = .{ .line = row, .character = 0 }, .end = .{ .line = row, .character = 5 } }});
        try t.expectEqual(1, found.len);
        try t.expectEqual(2, found[0].count);
        try t.expectEqual(31, found[0].args[0].line);
        try t.expectEqual(32, found[0].args[1].line);
    }
}
