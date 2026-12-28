//! Source-level class relationships. Consume the same tokens as highlighting
//! so comments, raw strings and type arguments never become parent nodes.
const std = @import("std");
const Language = @import("syntax.zig").Language;
const Stream = @import("source_tokens.zig");
const Allocator = std.mem.Allocator;
const Token = Stream.Token;
pub const Kind = enum { class, interface, structure, record };
pub const Template = enum { none, primary, specialization };
pub const Base = struct {
    name: []const u8,
    lookup: ?[]const u8 = null,
    qualifier: ?[]const u8 = null,
    implementation: bool = false,
    row: usize,
    column: usize,
};
pub const Type = struct {
    name: []const u8,
    template: Template = .none,
    display: ?[]const u8 = null,
    utf16_column: usize = 0,
    name_offset: usize = 0,
    lookup: ?[]const u8 = null,
    kind: Kind,
    path: []const u8,
    row: usize,
    column: usize,
    start: usize,
    end: usize,
    bases: []const Base,
};

pub fn supports(lang: Language) bool {
    return switch (lang) {
        .cpp, .java, .python, .csharp, .typescript, .powershell, .gradle => true,
        else => false,
    };
}

fn keyword(t: Token, lang: Language) ?Kind {
    if (t.is("class") or (lang == .powershell and std.ascii.eqlIgnoreCase(t.text, "class"))) return .class;
    if (t.is("interface") and (lang == .java or lang == .csharp or lang == .typescript or lang == .gradle)) return .interface;
    if (t.is("struct") and (lang == .cpp or lang == .csharp)) return .structure;
    if (t.is("record") and (lang == .java or lang == .csharp)) return .record;
    return null;
}

const Header = struct {
    kind: Kind,
    id: Token,
    bases: []const Base,
    body: bool = true,
    specialization_end: ?usize = null,
};

fn modifier(t: Token) bool {
    return t.is("public") or t.is("private") or t.is("protected") or t.is("virtual") or t.is("final") or t.is("abstract");
}

fn declaration(a: Allocator, stream: *Stream, lang: Language, kind: Kind) !?Header {
    var s = stream.*;
    var name = s.next() orelse return null;
    if (kind == .record and (name.is("class") or name.is("struct"))) name = s.next() orelse return null;
    if (lang == .cpp) {
        // API/export and alignment macros often sit between class and its name.
        while (name.is("[") or name.is("alignas") or name.is("__declspec") or name.is("__attribute__")) {
            if (name.is("[")) {
                if (!s.paired("[", "]")) return null;
            } else if (!s.eat("(") or !s.paired("(", ")")) return null;
            name = s.next() orelse return null;
        }
    }
    if (!name.name() or name.is("extends") or name.is("implements")) return null;
    var parents: std.ArrayList(Base) = .empty;
    var reading = false;
    var implementation = false;
    var constraints = false;
    var python_bases = false;
    var named_argument = false;
    var base: ?Token = null;
    var qualifier: ?Token = null;
    var body = true;
    var specialization_end: ?usize = null;
    var scanned: usize = 0;
    while (s.next()) |token| {
        scanned += 1;
        if (scanned > 2048 or token.row > name.row + 128) return null;
        if (token.is("}") or token.is(">") or token.is("]")) return null;
        if (token.is("<")) {
            if (!s.paired("<", ">")) return null;
            if (!reading and lang == .cpp) specialization_end = s.lexer.base + s.lexer.pos;
            continue;
        }
        if (token.is("[")) {
            if (!s.paired("[", "]")) return null;
            continue;
        }
        if (token.is("(")) {
            // An elaborated return type such as "struct Box<int> make()"
            // introduces a function. Its opening brace belongs to the body.
            if (lang == .cpp and !reading) return null;
            if (lang == .python and !reading) {
                reading = true;
                python_bases = true;
            } else if (!s.paired("(", ")")) return null;
            continue;
        }

        const end = if (lang == .python) token.is(":") else token.is("{") or token.is(";");
        const boundary = token.is(",") or token.is("extends") or token.is("implements") or token.is("where") or token.is("permits") or end or (python_bases and token.is(")"));
        if (boundary) {
            if (base) |id| {
                if (!named_argument and !constraints) try parents.append(a, .{
                    .name = try a.dupe(u8, id.text),
                    .lookup = if (lang == .powershell) try std.ascii.allocLowerString(a, id.text) else null,
                    .qualifier = if (qualifier) |q| try a.dupe(u8, q.text) else null,
                    .implementation = implementation,
                    .row = id.row,
                    .column = id.column,
                });
            }
            base = null;
            qualifier = null;
            named_argument = false;
            if (end) {
                if (token.is(";") and kind != .record) return null;
                body = !token.is(";");
                stream.* = s;
                return .{ .id = name, .kind = kind, .bases = parents.items, .body = body, .specialization_end = specialization_end };
            }
            if (token.is("where") or token.is("permits")) constraints = true;
            if (token.is("implements")) implementation = true;
            if (token.is("extends") or token.is("implements")) reading = true;
            if (token.is(",") and !reading and !constraints) return null;
            if (token.is(")")) python_bases = false;
            continue;
        }
        if (constraints) continue;
        if (token.is(":")) {
            if (s.eat(":")) continue;
            reading = true;
        } else if (token.is("=")) {
            if (!reading) return null;
            named_argument = true;
        } else if (token.name() and !modifier(token)) {
            if (!reading) {
                if (lang != .cpp or keyword(token, lang) != null) return null;
                name = token;
                // In Outer<T>::Inner only the terminal identifier and
                // arguments describe the declared type.
                specialization_end = null;
            } else {
                qualifier = base;
                base = token;
            }
        } else if (!reading and !modifier(token) and !token.is(".")) return null;
    }
    return null;
}

/// The path is borrowed from the workspace snapshot. Type names and bases
/// belong to the supplied result arena and survive reuse of the input buffer.
pub fn collect(a: Allocator, lang: Language, path: []const u8, source: []const u8, out: *std.ArrayList(Type)) !void {
    if (!supports(lang)) return;
    if (lang == .powershell) {
        if (std.ascii.findIgnoreCase(source, "class") == null) return;
    } else if (std.mem.find(u8, source, "class") == null and std.mem.find(u8, source, "interface") == null and
        std.mem.find(u8, source, "struct") == null and std.mem.find(u8, source, "record") == null) return;
    const Open = struct { index: usize, level: usize };
    var open: [128]Open = undefined;
    var count: usize = 0;
    var depth: usize = 0;
    var stream = Stream.init(lang, source);
    var prior: ?Token = null;
    while (stream.next()) |tok| {
        const prev = prior;
        prior = tok;
        if (lang == .python) {
            if (prev == null or prev.?.row != tok.row) {
                while (count != 0 and open[count - 1].level >= tok.column) {
                    count -= 1;
                    out.items[open[count].index].end = tok.offset;
                }
            }
        } else if (tok.is("{")) {
            depth += 1;
            continue;
        } else if (tok.is("}")) {
            depth -|= 1;
            if (count > 0 and open[count - 1].level == depth) {
                count -= 1;
                out.items[open[count].index].end = tok.offset + 1;
            }
            continue;
        }
        if (lang == .cpp and tok.is("template") and stream.eat("<")) {
            _ = stream.paired("<", ">");
            continue;
        }
        const kind = keyword(tok, lang) orelse continue;
        if (prev) |p| if (p.is("enum") or p.is("friend") or p.is(".")) continue;
        const header = try declaration(a, &stream, lang, kind) orelse continue;
        const id = header.id;
        if (count < open.len and header.body) {
            open[count] = .{ .index = out.items.len, .level = if (lang == .python) tok.column else depth };
            count += 1;
        }
        if (lang != .python and header.body) depth += 1;
        try out.append(a, .{
            .name = try a.dupe(u8, id.text),
            .name_offset = id.offset,
            .template = if (header.specialization_end != null) .specialization else if (lang == .cpp and prev != null and prev.?.is("template")) .primary else .none,
            .display = if (header.specialization_end) |end| try a.dupe(u8, std.mem.sliceTo(source[id.offset..end], '\n')) else null,
            .utf16_column = std.unicode.calcUtf16LeLen(source[id.offset - id.column .. id.offset]) catch id.column,
            .lookup = if (lang == .powershell) try std.ascii.allocLowerString(a, header.id.text) else null,
            .kind = kind,
            .path = path,
            .row = header.id.row,
            .column = header.id.column,
            .start = tok.offset,
            .end = if (header.body) source.len else stream.lexer.base + stream.lexer.pos,
            .bases = header.bases,
        });
    }
}

test "inheritance extraction skips type arguments, declarations and comments" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const Case = struct { Language, []const u8, []const u8, bool };
    const cases = [_]Case{
        .{ .cpp, "enum class K {}; template<class T> class X; template<typename T> class API Player final : public audio::Engine<T>, private virtual Sink { };", "Engine", false },
        .{ .java, "/* class Fake {} */ public class Player<T extends Z> extends Engine<T>\n implements Sink { }", "Engine", true },
        .{ .csharp, "public sealed class Player<T> : Engine<T>, Sink where T : class { }", "Engine", false },
        .{ .python, "# class Fake: pass\nclass Player(audio.Engine[T],\n             Sink, metaclass=ABCMeta):\n  pass\n", "Engine", false },
        .{ .typescript, "const t = 'class Fake {}'; export class Player<T> extends Engine<T> implements Sink<T,number> {}", "Engine", true },
        .{ .powershell, "# Class Fake {}\nClass Player:Engine, Sink {}", "Engine", false },
        .{ .gradle, "abstract class Player extends Engine implements Sink {}", "Engine", true },
        .{ .gradle, "open class Player(val rate: Int) : Engine(), Sink {}", "Engine", false },
    };
    for (cases) |case| {
        var items: std.ArrayList(Type) = .empty;
        try collect(arena.allocator(), case[0], "", case[1], &items);
        try t.expectEqual(1, items.items.len);
        const ty = items.items[0];
        try t.expectEqualStrings("Player", ty.name);
        try t.expectEqual(2, ty.bases.len);
        try t.expectEqualStrings(case[2], ty.bases[0].name);
        try t.expectEqualStrings("Sink", ty.bases[1].name);
        try t.expectEqual(case[3], ty.bases[1].implementation);
    }
}

test "qualified nested types drop preceding template ranges and ignore elaborated functions" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    var types: std.ArrayList(Type) = .empty;
    try collect(arena.allocator(), .cpp, "inner.h",
        \\struct Outer<int>::Inner {};
        \\template <> struct Outer<double>::Inner<char> {};
        \\struct Box<int> make() { return {}; }
    , &types);
    try t.expectEqual(2, types.items.len);
    try t.expectEqualStrings("Inner", types.items[0].name);
    try t.expect(types.items[0].display == null);
    try t.expectEqualStrings("Inner<char>", types.items[1].display.?);
}
