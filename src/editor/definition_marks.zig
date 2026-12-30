//! Gutter symbols refer to a single source revision. The click handler copies
//! the identifier and signature before dispatching a workspace lookup.
const std = @import("std");
const Decl = @import("inheritance.zig");
const Stream = @import("source_tokens.zig");
const Token = Stream.Token;
const Language = @import("syntax.zig").Language;
const Allocator = std.mem.Allocator;
const Arena = std.heap.ArenaAllocator;
const Marks = @This();

pub const Kind = enum { prototype, body, class, interface, forward };
pub const Mark = struct {
    row: usize,
    offset: usize,
    name: []const u8,
    kind: Kind,
    template: Decl.Template = .none,
    owner: []const u8 = "",
    bases: []const Decl.Base = &.{},
    signature: u64 = 0,
    arity: usize = 0,
    virtual: bool = false,
    overrides: bool = false,
    inline_method: bool = false,
    destructor: bool = false,

    fn isEntry(self: Mark) bool {
        if (self.owner.len != 0 or (self.kind != .body and self.kind != .prototype)) return false;
        for ([_][]const u8{ "main", "wmain", "WinMain", "wWinMain" }) |name|
            if (std.mem.eql(u8, self.name, name)) return true;
        return false;
    }
    pub fn isType(self: Mark) bool {
        return self.kind == .class or self.kind == .interface;
    }
    pub fn copy(self: Mark, a: Allocator) !Mark {
        var result = self;
        result.name = try a.dupe(u8, self.name);
        result.owner = try a.dupe(u8, self.owner);
        const bases = try a.dupe(Decl.Base, self.bases);
        for (bases) |*base| {
            base.name = try a.dupe(u8, base.name);
            if (base.lookup) |name| base.lookup = try a.dupe(u8, name);
            if (base.qualifier) |name| base.qualifier = try a.dupe(u8, name);
        }
        result.bases = bases;
        return result;
    }
    fn before(_: void, x: Mark, y: Mark) bool {
        if (x.row != y.row) return x.row < y.row;
        if (x.isType() != y.isType()) return x.isType();
        return x.offset < y.offset;
    }
};

storage: Arena.State = .{},
items: []Mark = &.{},
entry_rows: []usize = &.{},

/// Only display marks from unchanged rows while a new scan is pending.
/// Names, owners and bases are owned by storage and survive a text move.
pub fn edited(self: *Marks, rows: @import("edit.zig").Rows) void {
    var n: usize = 0;
    for (self.items) |mark| {
        var m = mark;
        if (m.row >= rows.oldEnd()) {
            m.row = rows.shiftRow(m.row);
            m.offset = rows.shiftByte(m.offset);
        } else if (m.row >= rows.first) continue;
        self.items[n] = m;
        n += 1;
    }
    self.items.len = n;
    n = 0;
    for (self.entry_rows) |row| {
        if (row >= rows.first and row < rows.oldEnd()) continue;
        self.entry_rows[n] = if (row < rows.first) row else rows.shiftRow(row);
        n += 1;
    }
    self.entry_rows.len = n;
}

pub fn supports(lang: Language) bool {
    return lang == .c or Decl.supports(lang);
}

pub fn deinit(self: *Marks, a: Allocator) void {
    self.storage.promote(a).deinit();
    self.* = .{};
}

pub fn update(self: *Marks, a: Allocator, lang: Language, source: []const u8) !void {
    var scratch = Arena.init(a);
    defer scratch.deinit();
    return self.updateWithScratch(a, &scratch, lang, source);
}

pub fn updateWithScratch(self: *Marks, a: Allocator, scratch: *Arena, lang: Language, source: []const u8) !void {
    if (!supports(lang)) return self.deinit(a);
    const marks = try scan(scratch.allocator(), lang, source);
    var arena = self.storage.promote(a);
    self.* = .{};
    errdefer arena.deinit();
    if (!arena.reset(.{ .retain_with_limit = 256 * 1024 })) _ = arena.reset(.free_all);
    const alloc = arena.allocator();
    // A change followed immediately by Undo can restore the revision
    // without restoring the address of the document's backing allocation.
    var visible: usize = 0;
    var entries: std.ArrayList(usize) = .empty;
    for (marks) |value| {
        if (value.inline_method) continue;
        if (value.isEntry()) {
            if (value.kind == .body) try entries.append(alloc, value.row);
            continue;
        }
        marks[visible] = value;
        visible += 1;
    }
    // Discard type discovery, token and inline-method data after this pass.
    // Persist only the marks the gutter can actually display.
    const owned = try alloc.alloc(Mark, visible);
    for (owned, marks[0..visible]) |*dest, mark| dest.* = try mark.copy(alloc);
    self.entry_rows = entries.items;
    self.items = owned;
    self.storage = arena.state;
}

pub fn at(self: Marks, row: usize) ?Mark {
    var first: usize = 0;
    var end = self.items.len;
    while (first < end) {
        const mid = (first + end) / 2;
        if (self.items[mid].row < row) first = mid + 1 else end = mid;
    }
    if (first == self.items.len or self.items[first].row != row) return null;
    return self.items[first];
}

pub fn scan(a: Allocator, lang: Language, source: []const u8) ![]Mark {
    var types: std.ArrayList(Decl.Type) = .empty;
    try Decl.collect(a, lang, "", source, &types);
    var out: std.ArrayList(Mark) = .empty;
    for (types.items) |ty| {
        try out.append(a, .{
            .row = ty.row,
            .offset = ty.name_offset,
            .name = ty.name,
            .kind = if (ty.kind == .interface) .interface else .class,
            .template = ty.template,
        });
    }
    if (lang == .cpp or lang == .c) {
        try functions(a, source, types.items, &out);
        std.mem.sortUnstable(Mark, out.items, {}, Mark.before);
    }
    return out.items;
}

const Signature = struct {
    hash: std.hash.Wyhash = .init(0),
    count: usize = 0,

    fn add(self: *Signature, tok: Token) void {
        self.hash.update(tok.text);
        self.hash.update("\x00");
    }

    /// Parameter names and default arguments may differ between a declaration
    /// and its definition. Hash the type tokens, keeping pointer/reference,
    /// cv-qualifier and nested template information for overload resolution.
    fn parameters(self: *Signature, s: *Stream) bool {
        var nested: usize = 0;
        var angle: usize = 0;
        var omit = false;
        var pending: ?Token = null;
        var typed = false;
        var qualified = false;
        while (s.next()) |tok| {
            if (nested == 0 and (tok.is(")") or (angle == 0 and tok.is(",")))) {
                if (pending) |last| {
                    if (!typed or !last.name() or qualified or qualifier(last) or builtinType(last)) {
                        if (!typed and last.is("void") and tok.is(")") and self.count == 0) return true;
                        self.add(last);
                    }
                    self.count += 1;
                }
                if (tok.is(")")) return true;
                self.add(tok);
                typed = false;
                pending = null;
                omit = false;
                qualified = false;
                continue;
            }
            if (tok.is(";") and nested == 0) return false;
            if (tok.is("(") or tok.is("[") or tok.is("{")) nested += 1;
            if (tok.is(")") or tok.is("]") or tok.is("}")) nested -|= 1;
            if (nested == 0 and !omit) {
                if (tok.is("<")) angle += 1;
                if (tok.is(">")) angle -|= 1;
                if (tok.is("=") and angle == 0) omit = true;
            }
            if (omit) continue;
            if (pending) |last| {
                self.add(last);
                if (last.name() and !qualifier(last)) typed = true;
                qualified = last.is(":");
            }
            pending = tok;
        }
        return false;
    }

    fn qualifier(t: Token) bool {
        return t.is("const") or t.is("volatile") or t.is("struct") or t.is("class") or t.is("typename") or t.is("enum") or t.is("union") or t.is("restrict");
    }

    fn builtinType(t: Token) bool {
        return t.is("signed") or t.is("unsigned") or t.is("short") or t.is("int") or t.is("long") or
            t.is("char") or t.is("double") or t.is("float") or t.is("bool") or t.is("wchar_t") or t.is("auto");
    }
};

const Context = struct {
    typed: bool = false,
    ignore: bool = false,
    link_static: bool = false,
    is_virtual: bool = false,
    template: Decl.Template = .none,
    owner: []const u8 = "",
    destructor: bool = false,

    fn parse(self: Context, stream: *Stream, id: Token, enclosing: []const u8) ?Mark {
        const owner = if (self.owner.len > 0) self.owner else enclosing;
        if (self.ignore or (!self.typed and !id.is(owner)) or id.is("operator") or id.is("decltype") or
            id.is("alignas") or id.is("__declspec") or id.is("__attribute__") or id.is("requires") or id.is("static_assert")) return null;
        var s = stream.*;
        var template = self.template;
        if (template != .none and s.eat("<")) {
            if (!s.paired("<", ">")) return null;
            template = .specialization;
        }
        if (!s.eat("(")) return null;
        var sig: Signature = .{};
        if (!sig.parameters(&s)) return null;
        var overrides = false;
        var initializer = false;
        var trailing_return = false;
        var waiting_value = false;
        var tokens: usize = 0;
        while (s.next()) |tok| {
            tokens += 1;
            if (tokens > 512) return null;
            if (tok.is("{") and waiting_value) {
                if (!s.paired("{", "}")) return null;
                waiting_value = false;
            } else if (tok.is("{") or tok.is(";")) {
                const body = tok.is("{");
                if (body) _ = s.paired("{", "}");
                stream.* = s;
                return .{
                    .row = id.row,
                    .offset = id.offset,
                    .name = id.text,
                    .kind = if (body) .body else .prototype,
                    .template = template,
                    .owner = owner,
                    .signature = sig.hash.final(),
                    .arity = sig.count,
                    .virtual = self.is_virtual,
                    .overrides = overrides,
                    .destructor = self.destructor,
                };
            } else if (tok.is("override")) {
                overrides = true;
            } else if (tok.is("noexcept") or tok.is("throw") or tok.is("__attribute__")) {
                if (s.eat("(") and !s.paired("(", ")")) return null;
            } else if (tok.is("const") or tok.is("volatile") or tok.is("&")) {
                if (!trailing_return and !initializer) sig.add(tok);
            } else if (tok.is("final")) {
                continue;
            } else if (tok.is("=")) {
                if (!(s.eat("0") or s.eat("default") or s.eat("delete"))) return null;
            } else if (tok.is("[")) {
                if (!s.paired("[", "]")) return null;
            } else if (tok.is("-") and s.eat(">") or tok.is("requires")) {
                trailing_return = true;
            } else if (tok.is(":") and id.is(owner)) {
                initializer = true;
            } else if (initializer and tok.name()) {
                waiting_value = true;
            } else if (tok.is("(") and (initializer or trailing_return)) {
                if (!s.paired("(", ")")) return null;
                waiting_value = false;
            } else if (!initializer and !trailing_return) return null;
        }
        return null;
    }
};

fn functions(a: Allocator, source: []const u8, types: []const Decl.Type, out: *std.ArrayList(Mark)) !void {
    var stream = Stream.init(.cpp, source);
    var context: Context = .{};
    var directive: ?usize = null;
    // The declarations are sorted by their opening offset. Keep the inner
    // class on top without rescanning the entire type list for every word.
    var stack: [128]usize = undefined;
    var count: usize = 0;
    var next_type: usize = 0;
    while (stream.next()) |tok| {
        if (directive == tok.row) {
            if (tok.is("\\")) directive = tok.row + 1;
            continue;
        }
        if (tok.kind == .builtin and tok.text[0] == '#') {
            directive = tok.row;
            continue;
        }
        if (tok.is("{") or tok.is("}") or tok.is(";")) {
            context = .{};
            continue;
        }
        if (tok.is("(") or tok.is("[")) {
            _ = if (tok.is("(")) stream.paired("(", ")") else stream.paired("[", "]");
            continue;
        }
        if (tok.is("=") or tok.is(".") or tok.is("return") or tok.is("typedef") or tok.is("using") or tok.is("friend")) context.ignore = true;
        if (context.ignore) continue;
        if (tok.is("~")) context.destructor = true;
        if (!tok.name()) continue;
        if (tok.is("template") and stream.eat("<")) {
            if (stream.eat(">")) {
                context.template = .specialization;
            } else {
                if (!stream.paired("<", ">")) break;
                context.template = .primary;
            }
            continue;
        }
        if ((tok.is("public") or tok.is("private") or tok.is("protected")) and stream.eat(":")) {
            context = .{};
            continue;
        }
        if (tok.is("struct") or tok.is("class")) {
            var ahead = stream;
            if (ahead.next()) |id| if (!context.typed and id.name() and ahead.eat(";")) {
                try out.append(a, .{ .row = id.row, .offset = id.offset, .name = id.text, .kind = .forward, .template = context.template });
                stream = ahead;
                context = .{};
                continue;
            };
        }
        while (next_type < types.len and types[next_type].start <= tok.offset) : (next_type += 1) {
            const ty = types[next_type];
            while (count > 0 and types[stack[count - 1]].end <= ty.start) count -= 1;
            if (count < stack.len and tok.offset < ty.end) {
                stack[count] = next_type;
                count += 1;
            }
        }
        while (count > 0 and types[stack[count - 1]].end <= tok.offset) count -= 1;
        const owner = if (count != 0) types[stack[count - 1]].name else "";
        if (tok.is("virtual")) context.is_virtual = true;
        if (tok.is("static")) context.link_static = true;
        var ahead = stream;
        const generic = ahead.eat("<");
        if (generic and !ahead.paired("<", ">")) continue;
        if (ahead.eat(":") and ahead.eat(":")) {
            context.owner = tok.text;
            // The template may belong to the enclosing class, not the method.
            if (generic) context.template = .none;
            stream = ahead;
            continue;
        }
        if (ahead.eat("(")) {
            if (context.parse(&stream, tok, owner)) |mark| {
                // A nonvirtual method defined inside its class already is
                // the declaration. There is no out-of-line partner to open.
                const inline_method = count != 0 and mark.kind == .body and mark.template == .none and !mark.virtual and !mark.overrides;
                const private_body = context.link_static and mark.kind == .body and mark.owner.len == 0;
                if (!private_body) {
                    var symbol = mark;
                    symbol.inline_method = inline_method;
                    if (count > 0) symbol.bases = types[stack[count - 1]].bases;
                    try out.append(a, symbol);
                }
                context = .{};
                continue;
            }
        }
        context.typed = true;
        context.owner = "";
    }
}

test "gutter separates overloads and keeps calls, prototypes in comments and macros out" {
    const t = std.testing;
    var marks: Marks = .{};
    defer marks.deinit(t.allocator);
    try marks.update(t.allocator, .cpp,
        \\#define invoke(x) mix(x)
        \\// int mix(short);
        \\struct Mixer {
        \\  virtual int mix(int sample = 0) const = 0;
        \\  int mix(float);
        \\};
        \\int Mixer::mix(int value) const {
        \\  return mix(2);
        \\}
        \\int Mixer::mix(float x) { return 1; }
        \\int start = mix(1);
        \\const char *text = R"(int mix(double) {})";
        \\int main() { if (mix(1)) {} }
    );
    try t.expectEqual(5, marks.items.len);
    try t.expectEqual(Kind.class, marks.at(2).?.kind);
    const method = marks.at(3).?;
    try t.expect(method.virtual);
    try t.expectEqualStrings("Mixer", method.owner);
    try t.expectEqual(Kind.prototype, method.kind);
    try t.expectEqual(Kind.body, marks.at(6).?.kind);
    try t.expectEqualStrings("Mixer", marks.at(6).?.owner);
    try t.expectEqual(method.signature, marks.at(6).?.signature);
    try t.expectEqual(marks.at(4).?.signature, marks.at(9).?.signature);
    try t.expect(method.signature != marks.at(4).?.signature);
    try t.expect(marks.at(7) == null);
}

test "templates, forward declarations and constructors have navigable marks" {
    const t = std.testing;
    var marks: Marks = .{};
    defer marks.deinit(t.allocator);
    try marks.update(t.allocator, .cpp,
        \\class Model;
        \\template <class T> class Box {
        \\public:
        \\  Box(T x);
        \\  ~Box();
        \\};
        \\template<> struct Box<int> {};
        \\template<class T> Box<T>::Box(T value) : x{value} {}
        \\template<class T> Box<T>::~Box() {}
        \\template<class T> T identity(T v);
        \\template<> int identity<int>(int x) { return x; }
    );
    try t.expectEqual(Kind.forward, marks.at(0).?.kind);
    try t.expectEqual(Decl.Template.primary, marks.at(1).?.template);
    try t.expectEqual(Decl.Template.specialization, marks.at(6).?.template);
    try t.expectEqual(Kind.body, marks.at(7).?.kind);
    try t.expectEqual(marks.at(3).?.signature, marks.at(7).?.signature);
    try t.expect(marks.at(4).?.destructor and marks.at(8).?.destructor);
    try t.expectEqual(Decl.Template.primary, marks.at(9).?.template);
    try t.expectEqual(Decl.Template.specialization, marks.at(10).?.template);
    try marks.update(t.allocator, .java, "interface Port {}\nclass Socket implements Port {}");
    try t.expectEqual(Kind.interface, marks.at(0).?.kind);
    try t.expectEqual(Kind.class, marks.at(1).?.kind);
}

test "inline bodies stay searchable as overrides but do not offer a dead return arrow" {
    const t = std.testing;
    var marks: Marks = .{};
    defer marks.deinit(t.allocator);
    try marks.update(t.allocator, .cpp,
        \\class Parser {
        \\  int size() const { return 0; }
        \\  int open(unsigned long);
        \\  int open(unsigned short);
        \\};
        \\int Parser::open(unsigned long n) { return 0; }
    );
    try t.expect(marks.at(1) == null);
    try t.expectEqual(marks.at(2).?.signature, marks.at(5).?.signature);
    try t.expect(marks.at(2).?.signature != marks.at(3).?.signature);
}
