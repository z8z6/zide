const std = @import("std");
const Doc = @import("document.zig");
const Parser = @import("zide_ui").Zss;
const Memory = @import("zide_ui").Memory;
const structured = @import("structured.zig");
const source_languages = @import("source_languages.zig");
const Edit = @import("edit.zig");

pub const Language = @import("../languages/registry.zig").Language;
pub const max_zig_analysis_bytes = 512 * 1024;
const background_threshold = 8 * 1024;

pub fn words(comptime set: []const u8) std.StaticStringMap(void) {
    @setEvalBranchQuota(100000);
    comptime var entries: [1 + std.mem.countScalar(u8, set, ' ')]struct { []const u8 } = undefined;
    comptime var it = std.mem.tokenizeScalar(u8, set, ' ');
    inline for (&entries) |*item| item.* = .{it.next().?};
    return std.StaticStringMap(void).initComptime(entries);
}
const python_words = words("and as assert async await break case class continue def del elif else except finally for from global if import in is lambda match nonlocal not or pass raise return try while with yield");
const java_words = words("abstract assert break case catch class const continue default do else enum extends final finally for if implements import instanceof interface native new package private protected public record return sealed static strictfp super switch synchronized this throw throws transient try var volatile while yield");
const cpp_words = words("alignas alignof and asm auto break case catch class concept const consteval constexpr constinit const_cast continue co_await co_return co_yield decltype default delete do dynamic_cast else enum explicit export extern final for friend goto if inline mutable namespace new noexcept not operator or override private protected public register reinterpret_cast requires return sizeof static static_assert static_cast struct switch template this throw try typedef typename union using virtual volatile while xor");
const type_words = words("bool boolean byte char double float int long short signed size_t unsigned void wchar_t");
const constants = words("true false null nullptr True False None");
pub const Kind = enum { normal, keyword, literal, number, comment, builtin, type_name, function, punctuation, field, special };
pub const Token = struct { start: usize, end: usize, kind: Kind };

/// Keep comments between the directive and the header out of the path.
fn directiveSpace(bytes: []const u8) []const u8 {
    var rest = std.mem.trimStart(u8, bytes, " \t");
    while (std.mem.startsWith(u8, rest, "/*")) {
        const end = std.mem.findPos(u8, rest, 2, "*/") orelse return "";
        rest = std.mem.trimStart(u8, rest[end + 2 ..], " \t");
    }
    return rest;
}

/// Also recognizes the opening delimiter while the path is being typed.
fn headerStart(line: []const u8, hash: usize) ?usize {
    if (hash >= line.len or line[hash] != '#') return null;
    const directive = directiveSpace(line[hash + 1 ..]);
    if (!std.mem.startsWith(u8, directive, "include")) return null;
    const tail = directive["include".len..];
    const path = directiveSpace(if (std.mem.startsWith(u8, tail, "_next")) tail["_next".len..] else tail);
    if (path.len == 0 or (path[0] != '<' and path[0] != '"')) return null;
    return line.len - path.len;
}

/// Only complete literal includes are navigable. The graph and C bridge use
/// the path without delimiters, while the lexer colors the entire literal.
pub fn cInclude(line: []const u8, first: Token) ?struct { start: usize, end: usize, quoted: bool } {
    if (first.kind != .builtin and first.kind != .keyword) return null;
    const open = headerStart(line, first.start) orelse return null;
    const quoted = line[open] == '"';
    const end = std.mem.findScalarPos(u8, line, open + 1, if (quoted) '"' else '>') orelse return null;
    if (end == open + 1) return null;
    return .{ .start = open + 1, .end = end, .quoted = quoted };
}

pub const Lexer = struct {
    /// A snapshot at the start of a physical line. A C++ raw delimiter is
    /// referenced by source offset so moving the document buffer is safe.
    pub const State = union(enum) {
        normal,
        comment,
        triple: u8,
        raw: u32,
        markup_tag,
        markup_quote: u8,
        cdata,
        fence: struct { char: u8, count: u16 },
        cmake_argument: u32,
        cmake_comment: u32,
        yaml_block: u32,
        yaml_quote: u8,
        nested_comment: u32,
        backtick,
        verbatim,
        rust_string: u16,
        repeated_quote: struct { char: u8, count: u16 },
        script_quote: u8,
        here_string: u8,
        here_doc: u32,
        csv_quote,

        pub fn literal(self: State) bool {
            return switch (self) {
                .triple, .raw, .cdata, .fence, .cmake_argument, .yaml_block, .yaml_quote, .markup_quote => true,
                .backtick, .verbatim, .rust_string, .repeated_quote, .script_quote, .here_string, .here_doc, .csv_quote => true,
                else => false,
            };
        }
    };
    line: []const u8,
    lang: Language,
    pos: usize = 0,
    state: State = .normal,
    source: []const u8 = "",
    base: usize = 0,
    /// Reuse the next CSS block boundary for pseudo-class chains. This
    /// belongs to the transient line scanner, never to per-line snapshots.
    css_boundary: usize = 0,
    shell_arithmetic: usize = 0,
    delimiter: u8 = ',',
    tsx: bool = false,

    pub fn forLine(lang: Language, doc: *const Doc, row: usize, state: State) Lexer {
        return .{
            .line = doc.line(row),
            .lang = lang,
            .state = state,
            .source = doc.text(),
            .base = doc.startOf(row),
            .delimiter = if (lang == .csv and std.ascii.endsWithIgnoreCase(doc.path, ".tsv")) '\t' else ',',
            .tsx = switch (lang.variant(doc.path)) {
                .jsx, .tsx => true,
                else => false,
            },
        };
    }

    // The closing )delimiter" must have exactly the opening delimiter.
    // Scan at most 16 bytes of delimiter, even for a half-written literal.
    fn rawString(self: *Lexer, start: usize) bool {
        const s = self.line;
        var offset: usize = undefined;
        var body: usize = undefined;
        const source = if (self.source.len != 0) self.source else s;
        if (self.state == .raw) {
            offset = self.state.raw;
            body = start;
        } else {
            const prefix = for ([_][]const u8{ "R\"", "u8R\"", "uR\"", "UR\"", "LR\"" }) |prefix| {
                if (std.mem.startsWith(u8, s[start..], prefix)) break prefix.len;
            } else return false;
            offset = self.base + start + prefix;
            body = start + prefix;
        }
        if (offset >= source.len) return false;
        const head = source[offset..@min(source.len, offset + 17)];
        const size = std.mem.findScalar(u8, head, '(') orelse return false;
        const delimiter = head[0..size];
        if (std.mem.findAny(u8, delimiter, " \t\x0b\x0c\r\n)\\") != null) return false;
        if (self.state != .raw) body += size + 1;
        while (std.mem.findScalarPos(u8, s, body, ')')) |at| {
            const end = at + 1 + delimiter.len;
            if (end >= s.len) break;
            if (s[end] == '"' and std.mem.eql(u8, s[at + 1 .. end], delimiter)) {
                self.state = .normal;
                self.pos = end + 1;
                return true;
            }
            body = at + 1;
        }
        self.state = .{ .raw = @intCast(offset) };
        self.pos = s.len;
        return true;
    }

    pub fn ident(c: u8) bool {
        return std.ascii.isAlphanumeric(c) or c == '_' or c >= 128;
    }
    pub fn next(self: *Lexer) ?Token {
        return self.scan(true);
    }

    /// Folding and navigation need token boundaries, comments, literals and
    /// directives, but do not need a syntax color for each identifier.
    pub fn nextStructural(self: *Lexer) ?Token {
        return self.scan(false);
    }

    fn scan(self: *Lexer, comptime classify_words: bool) ?Token {
        const s = self.line;
        while (self.pos < s.len and std.ascii.isWhitespace(s[self.pos])) {
            if (self.lang == .csv and s[self.pos] == self.delimiter) break;
            self.pos += 1;
        }
        if (self.pos == s.len) return null;
        const start = self.pos;
        const kind = self.read(classify_words);
        return .{ .start = start, .end = self.pos, .kind = kind };
    }

    fn read(self: *Lexer, comptime classify_words: bool) Kind {
        const s = self.line;
        const start = self.pos;
        const c = s[start];
        const tail = s[start..];
        if (self.lang.structuredSyntax()) return structured.read(self);
        if (self.lang.sourceSyntax()) {
            if (source_languages.special(self)) |kind| return kind;
        }
        self.pos += 1;
        if (self.lang == .plain) {
            self.pos = s.len;
            return .normal;
        }
        if (self.lang == .cpp and (self.state == .raw or (self.state == .normal and (c == 'R' or c == 'u' or c == 'U' or c == 'L'))) and self.rawString(start)) return .literal;
        if (self.state == .triple or (self.state == .normal and (self.lang == .python or self.lang == .java) and
            (c == '"' or (c == '\'' and self.lang == .python)) and tail.len >= 3 and tail[1] == c and tail[2] == c))
        {
            if (self.state == .normal) {
                self.state = .{ .triple = c };
                self.pos = start + 3;
            } else self.pos = start;
            while (self.pos < s.len) {
                const ch = s[self.pos];
                self.pos += 1;
                if (ch == '\\' and self.pos < s.len) {
                    self.pos += 1;
                    continue;
                }
                if (ch == self.state.triple and self.pos + 1 < s.len and s[self.pos] == ch and s[self.pos + 1] == ch) {
                    self.state = .normal;
                    self.pos += 2;
                    break;
                }
            }
            return .literal;
        }
        if (self.lang == .python and c == '#') {
            self.pos = s.len;
            return .comment;
        }
        if (self.state == .normal and (self.lang == .cpp or self.lang == .c)) {
            if (c == '#') {
                while (self.pos < s.len and ident(s[self.pos])) self.pos += 1;
                return .builtin;
            }
            if (c == '<') {
                const prefix = directiveSpace(s);
                if (headerStart(s, s.len - prefix.len) == start) {
                    self.pos = if (std.mem.findScalarPos(u8, s, self.pos, '>')) |end| end + 1 else s.len;
                    return .literal;
                }
            }
        }
        if (self.lang != .python and (self.state == .comment or std.mem.startsWith(u8, tail, "/*"))) {
            const skip: usize = if (self.state == .comment) 0 else 2;
            self.state = .comment;
            if (std.mem.findPos(u8, tail, skip, "*/")) |end| {
                self.pos = start + end + 2;
                self.state = .normal;
            } else self.pos = s.len;
            return .comment;
        }
        if ((self.lang != .python and std.mem.startsWith(u8, tail, "//")) or (self.lang == .zig and std.mem.startsWith(u8, tail, "\\\\"))) {
            self.pos = s.len;
            return if (c == '/') .comment else .literal;
        }
        if (c == '"' or c == '\'') {
            while (self.pos < s.len) {
                const ch = s[self.pos];
                self.pos += 1;
                if (ch == c) break;
                if (ch == '\\' and self.pos < s.len) self.pos += 1;
            }
            return .literal;
        }
        if (std.ascii.isDigit(c)) {
            while (self.pos < s.len and (ident(s[self.pos]) or (s[self.pos] == '.' and self.pos + 1 < s.len and std.ascii.isDigit(s[self.pos + 1])))) self.pos += 1;
            return .number;
        }
        if (ident(c) or c == '@' or (c == '#' and self.lang == .zss) or (c == '$' and self.lang == .typescript)) {
            while (self.pos < s.len and (ident(s[self.pos]) or (self.lang == .zss and s[self.pos] == '-') or (self.lang == .typescript and s[self.pos] == '$'))) self.pos += 1;
            const name = s[start..self.pos];
            if (self.lang == .zss) {
                if (c == '@') {
                    while (self.pos < s.len and (ident(s[self.pos]) or s[self.pos] == '.' or s[self.pos] == ':' or s[self.pos] == '-')) self.pos += 1;
                    return .function;
                }
                if (c == '#') return if (std.mem.trim(u8, s[0..start], " \t").len == 0) .function else .number;
                if (self.pos < s.len and s[self.pos] == ':') return .field;
                return .literal;
            }
            if (self.lang.sourceSyntax()) return source_languages.word(self, name);
            if (c == '@') return .builtin;
            if (!classify_words) return .normal;
            if (self.lang.foreignSyntax()) {
                const keywords = switch (self.lang) {
                    .python => python_words,
                    .java => java_words,
                    else => cpp_words,
                };
                if (keywords.has(name)) return .keyword;
                if (constants.has(name)) return .special;
                if (type_words.has(name)) return .type_name;
            } else {
                if (std.zig.Token.getKeyword(name) != null) return .keyword;
                for ([_][]const u8{ "true", "false", "null", "undefined" }) |v| if (std.mem.eql(u8, name, v)) return .special;
                for ([_][]const u8{ "bool", "void", "usize", "isize", "anyerror", "anyopaque", "noreturn" }) |v| if (std.mem.eql(u8, name, v)) return .type_name;
                if ((c == 'u' or c == 'i' or c == 'f') and name.len >= 2 and std.ascii.isDigit(name[1])) return .type_name;
            }
            if (self.pos < s.len and s[self.pos] == '(') return .function;
            if (std.ascii.isUpper(c)) return .type_name;
            if (start != 0 and s[start - 1] == '.') return .field;
            return .normal;
        }
        return .punctuation;
    }
};

test "C and C++ header names are single literals, without changing comparisons or fields" {
    const t = std.testing;
    for ([_]Language{ .c, .cpp }) |lang| {
        for ([_][2][]const u8{
            .{ "#include <stdio.h> // text", "<stdio.h>" },
            .{ "  # include\t<lib/v1.2/a.hpp>", "<lib/v1.2/a.hpp>" },
            .{ "#include/* hint */<cstdint>", "<cstdint>" },
            .{ "#include_next <sys/types.h>", "<sys/types.h>" },
            .{ "#include \"local.h\"", "\"local.h\"" },
            .{ "#include <unfinished.h", "<unfinished.h" },
        }) |case| {
            var lexer = Lexer{ .lang = lang, .line = case[0] };
            const directive = lexer.next().?;
            const path = while (lexer.next()) |token| {
                if (token.kind == .literal) break token;
            } else return error.MissingHeader;
            try t.expectEqualStrings(case[1], case[0][path.start..path.end]);
            if (lexer.next()) |suffix| try t.expectEqual(.comment, suffix.kind);
            if (cInclude(case[0], directive)) |header| {
                try t.expectEqual(path.start + 1, header.start);
                try t.expectEqual(path.end - 1, header.end);
            } else try t.expectEqualStrings("<unfinished.h", case[1]);
        }
        for ([_][]const u8{ "a < obj.h", "vector<obj.h>", "#if a < obj.h", "#include MACRO < obj.h" }) |line| {
            var lexer = Lexer{ .lang = lang, .line = line };
            var fields: usize = 0;
            while (lexer.next()) |token| {
                try t.expect(token.kind != .literal);
                if (token.kind == .field) fields += 1;
            }
            try t.expectEqual(1, fields);
        }
    }
}

pub const SymbolKind = enum { function, type_name, constant, selector };
pub const Symbol = struct {
    row: usize,
    start: usize,
    end: usize,
    kind: SymbolKind,
    pub fn name(self: Symbol, doc: *const Doc) []const u8 {
        return doc.content.items[self.start..self.end];
    }
};
pub const Issue = struct {
    row: usize,
    col: usize,
    severity: enum { err, warning, info } = .err,
    width: usize = 2,
    message: [224]u8 = undefined,
    size: usize = 0,
    // Long or multiline diagnostics keep the original in Index.issue_details.
    details: ?struct { start: usize, end: usize } = null,
    pub fn text(self: *const Issue) []const u8 {
        return self.message[0..self.size];
    }
};
pub const MiniLine = struct {
    indent: u16 = 0,
    width: u16 = 0,
    kind: Kind = .normal,
    state: Lexer.State = .normal,
    declarations: source_languages.Declarations = .{},
};

pub const Import = struct {
    start: usize,
    end: usize,
    row: usize,
    c_include: bool = false,
    pub fn name(self: Import, doc: *const Doc) []const u8 {
        return doc.text()[self.start..self.end];
    }
};

/// Presentation rows are current at revision. Structural results can be
/// pending independently. Epoch also changes on Undo which may reuse a revision.
pub const Index = struct {
    allocator: std.mem.Allocator,
    lang: Language = .plain,
    symbols: std.ArrayList(Symbol) = .empty,
    imports: std.ArrayList(Import) = .empty,
    issues: std.ArrayList(Issue) = .empty,
    issue_details: std.ArrayList(u8) = .empty,
    issue_generation: u64 = 0,
    diagnostics_ready: bool = false,
    folds: @import("folding.zig") = .{},
    definitions: @import("definition_marks.zig") = .{},
    entries: @import("entry_points.zig") = .{},
    zig_notes: @import("zig_notes.zig") = .{},
    mini: std.ArrayList(MiniLine) = .empty,
    revision: ?u64 = null,
    changes: ?Edit.Rows = null,
    epoch: u64 = 0,
    pending: bool = false,
    pending_since: ?u64 = null,
    structure_generation: u64 = 0,
    scanned_rows: usize = 0,
    has_anchors: bool = false,
    max_columns: usize = 0,
    // ASTs, fold candidates and analysis scratch are invalid after each update.
    // Retain a bounded working set only while editing the active tab.
    scratch: std.heap.ArenaAllocator.State = .{},
    const scratch_limit = 1024 * 1024;

    pub fn releaseScratch(self: *Index) void {
        self.scratch.promote(Memory.select(self.allocator, .scratch)).deinit();
        self.scratch = .{};
    }

    pub fn issueMessage(self: *const Index, i: usize) []const u8 {
        const issue = &self.issues.items[i];
        const span = issue.details orelse return issue.text();
        return self.issue_details.items[span.start..span.end];
    }

    pub fn clearIssues(self: *Index) void {
        self.issues.clearRetainingCapacity();
        self.issue_details.clearRetainingCapacity();
        self.issue_generation +%= 1;
    }

    /// Keep a bounded, single-line UTF-8 preview for drawing. Only a message
    /// that changed during preview generation needs additional storage.
    pub fn addIssue(self: *Index, location: Issue, message: []const u8) !void {
        var issue = location;
        const dots = "…";
        const truncated = message.len > issue.message.len;
        var end = if (truncated) issue.message.len - dots.len else message.len;
        while (end > 0 and end < message.len and message[end] & 0xc0 == 0x80) end -= 1;
        for (message[0..end], 0..) |ch, i| issue.message[i] = if (ch < 32) ' ' else ch;
        if (truncated) @memcpy(issue.message[end..][0..dots.len], dots);
        issue.size = if (truncated) end + dots.len else end;
        try self.issues.ensureUnusedCapacity(self.allocator, 1);
        if (!std.mem.eql(u8, message, issue.text())) {
            const start = self.issue_details.items.len;
            try self.issue_details.appendSlice(self.allocator, message);
            issue.details = .{ .start = start, .end = self.issue_details.items.len };
        }
        self.issues.appendAssumeCapacity(issue);
    }

    pub fn deinit(self: *Index) void {
        self.releaseScratch();
        self.symbols.deinit(self.allocator);
        self.imports.deinit(self.allocator);
        self.issues.deinit(self.allocator);
        self.issue_details.deinit(self.allocator);
        self.folds.deinit(self.allocator);
        self.definitions.deinit(self.allocator);
        self.entries.deinit(self.allocator);
        self.zig_notes.deinit(self.allocator);
        self.mini.deinit(self.allocator);
    }
    pub fn invalidate(self: *Index) void {
        self.epoch +%= 1;
        self.revision = null;
        self.changes = null;
        self.pending = false;
    }

    pub fn edited(self: *Index, rows: Edit.Rows) void {
        self.pending_since = null;
        self.folds.edited(rows);
        if (self.changes) |old| {
            self.changes = old.merge(rows);
        } else if (self.revision != null) self.changes = rows;
        self.revision = null;
        self.epoch +%= 1;
        self.pending = false;
    }

    /// Painting needs correct line states and safe source positions now.
    /// The workspace services pending structural analysis outside the frame.
    pub fn prepare(self: *Index, doc: *const Doc) !void {
        if (self.revision == doc.revision) return;
        const edit = self.changes;
        self.changes = null;
        self.pending = false;
        self.revision = null;
        if (edit != null and self.mini.items.len == edit.?.before and doc.lineCount() == edit.?.after) {
            const rows = try self.refreshRows(doc, edit.?);
            self.clearIssues();
            self.diagnostics_ready = false;
            // Small files cost less to finish here than to snapshot and dispatch.
            if (doc.text().len >= background_threshold and self.lang != .plain) {
                self.definitions.edited(rows);
                self.entries.edited(rows);
                try self.zig_notes.edited(self.allocator, rows, doc);
                self.pending = true;
                self.revision = doc.revision;
                return;
            }
        } else try self.outline(doc);
        try self.analyze(doc);
        self.revision = doc.revision;
    }

    /// Commands that consume exact structural data can force completion.
    pub fn update(self: *Index, doc: *const Doc) !void {
        try self.prepare(doc);
        if (!self.pending) return;
        self.revision = null;
        self.pending = false;
        try self.analyze(doc);
        self.revision = doc.revision;
    }

    pub fn analyze(self: *Index, doc: *const Doc) !void {
        const temporary = Memory.select(self.allocator, .scratch);
        const sample = Memory.probe(temporary, .scratch);
        defer sample.end();
        var scratch = self.scratch.promote(temporary);
        defer {
            if (doc.serial == 0 or !scratch.reset(.{ .retain_with_limit = scratch_limit })) _ = scratch.reset(.free_all);
            self.scratch = scratch.state;
        }
        const reusable = if (doc.serial == 0) null else scratch.allocator();
        const temp = reusable orelse temporary;
        self.entries.clear();
        self.zig_notes.clear(self.allocator);
        if (self.lang == .zig or self.lang == .zon) self.imports.clearRetainingCapacity();
        var tree: ?std.zig.Ast = null;
        defer if (tree) |*ast| ast.deinit(temp);
        if (doc.content.items.len <= max_zig_analysis_bytes) {
            switch (self.lang) {
                .zig, .zon => {
                    tree = try std.zig.Ast.parse(temp, doc.text(), .{ .mode = if (self.lang == .zon) .zon else .zig });
                    try self.indexZig(temp, doc, &tree.?);
                },
                .cmake => try self.entries.cmake(self.allocator, doc.text()),
                .zss => if (!self.diagnostics_ready) try self.parseZss(doc),
                else => {},
            }
        }
        try self.folds.update(self, reusable, doc, if (tree) |*ast| ast else null);
        try self.definitions.updateWithScratch(self.allocator, &scratch, self.lang, doc.text());
        if (self.lang == .c or self.lang == .cpp) try self.entries.native(self.allocator, &self.definitions);
        self.structure_generation +%= 1;
    }

    /// The job owns its text and scratch. Only fully owned results can
    /// cross this boundary. Never erase a newer language-server diagnostic.
    pub fn accept(self: *Index, fresh: *Index) !void {
        try self.folds.accept(self.allocator, &fresh.folds);
        inline for (.{ "entries", "definitions", "zig_notes" }) |field| {
            std.mem.swap(@TypeOf(@field(self, field)), &@field(self, field), &@field(fresh, field));
        }
        if (self.lang == .zig or self.lang == .zon) {
            std.mem.swap(std.ArrayList(Import), &self.imports, &fresh.imports);
        }
        if (!self.diagnostics_ready) {
            std.mem.swap(std.ArrayList(Issue), &self.issues, &fresh.issues);
            std.mem.swap(std.ArrayList(u8), &self.issue_details, &fresh.issue_details);
            self.issue_generation +%= 1;
        }
        self.structure_generation +%= 1;
        self.pending = false;
    }

    /// Project browsing only needs symbols and thumbnail rows. Parsing the
    /// full AST and running diagnostics is reserved for open documents.
    pub fn outline(self: *Index, doc: *const Doc) !void {
        self.invalidate();
        self.lang = if (doc.isText()) Language.detect(doc.path) else .plain;
        self.symbols.clearRetainingCapacity();
        self.zig_notes.clear(self.allocator);
        self.imports.clearRetainingCapacity();
        self.clearIssues();
        self.diagnostics_ready = false;
        self.mini.clearRetainingCapacity();
        self.max_columns = 0;
        self.has_anchors = false;
        self.scanned_rows = doc.lineCount();
        try self.mini.resize(self.allocator, doc.lineCount());
        var cursor: Cursor = .{};
        for (0..doc.lineCount()) |row| try self.scanLine(doc, row, &cursor);
    }

    const Cursor = struct {
        state: Lexer.State = .normal,
        declarations: source_languages.Declarations = .{},
    };

    fn anchored(state: Lexer.State) bool {
        return state == .raw or state == .here_doc;
    }

    fn oldMaximum(self: *const Index, lines: []const MiniLine) bool {
        for (lines) |m| {
            if (m.indent == 65535 or m.width == 65535 or @as(usize, m.indent) + m.width == self.max_columns) return true;
        }
        return false;
    }

    fn refreshRows(self: *Index, doc: *const Doc, original: Edit.Rows) !Edit.Rows {
        var rows = original;
        const before = self.mini.items[rows.first];
        var cursor: Cursor = .{ .state = before.state, .declarations = before.declarations };
        const prev_max = self.max_columns;
        var changed_max = self.oldMaximum(self.mini.items[rows.first..rows.oldEnd()]);
        const symbols = self.symbols.items.len;
        const imports = self.imports.items.len;
        try rows.moveTail(self.allocator, &self.mini);
        var i = rows.first;
        while (i < rows.after) : (i += 1) {
            if (i >= rows.newEnd()) {
                const old = self.mini.items[i];
                // A raw string or here-document can change its delimiter at
                // the same byte offset. Scan through the closer in that case.
                const header = self.lang == .csv and (i == 0 or i + rows.before == rows.after);
                if (!header and !anchored(old.state) and std.meta.eql(old.state, cursor.state) and
                    std.meta.eql(old.declarations, cursor.declarations)) break;
                if (self.oldMaximum(self.mini.items[i..][0..1])) changed_max = true;
            }
            try self.scanLine(doc, i, &cursor);
        }
        self.scanned_rows = i - rows.first;
        rows.tail = rows.after - i;
        if (self.has_anchors and rows.new_bytes != rows.old_bytes) {
            for (self.mini.items[i..]) |*m| switch (m.state) {
                .raw, .here_doc => |*offset| offset.* = @intCast(rows.shiftByte(offset.*)),
                else => {},
            };
        }
        if (changed_max and self.max_columns == prev_max) {
            self.max_columns = 0;
            for (self.mini.items, 0..) |m, row| {
                const width = if (m.indent == 65535 or m.width == 65535)
                    doc.tabs.width(doc.line(row), 0)
                else
                    @as(usize, m.indent) + m.width;
                self.max_columns = @max(self.max_columns, width);
            }
        }
        inline for (.{ .{ Symbol, &self.symbols, symbols }, .{ Import, &self.imports, imports } }) |set| {
            const rest = rows.splice(set[0], set[1], set[2]);
            for (rest) |*item| {
                item.row = rows.shiftRow(item.row);
                item.start = rows.shiftByte(item.start);
                item.end = rows.shiftByte(item.end);
            }
        }
        return rows;
    }

    fn scanLine(self: *Index, doc: *const Doc, row: usize, cursor: *Cursor) !void {
        const line = doc.line(row);
        var lexer = Lexer.forLine(self.lang, doc, row, cursor.state);
        const first = lexer.next();
        const indent = doc.tabs.width(line[0..if (first) |f| f.start else line.len], 0);
        const width = if (first) |f| doc.tabs.width(line[f.start..], indent) else 0;
        self.max_columns = @max(self.max_columns, indent + width);
        self.mini.items[row] = .{
            .indent = @intCast(@min(indent, 65535)),
            .width = @intCast(@min(width, 65535)),
            .kind = if (first) |f| f.kind else .normal,
            .state = cursor.state,
            .declarations = cursor.declarations,
        };
        if (anchored(cursor.state)) self.has_anchors = true;
        if (self.lang == .zss) {
            if (first) |f| if (f.kind == .function) try self.addSymbol(doc, row, f, .selector);
            while (lexer.next() != null) {}
            cursor.state = lexer.state;
            return;
        }
        if (self.lang.foreignSyntax()) {
            try self.foreignOutline(doc, row, line, first, &lexer);
            cursor.state = lexer.state;
            return;
        }
        if (self.lang.sourceSyntax()) {
            try cursor.declarations.collect(self, doc, row, first, &lexer);
            cursor.state = lexer.state;
            return;
        }
        if (self.lang == .csv and row == 0) {
            var cell = first;
            while (cell) |tok| : (cell = lexer.next()) {
                if (tok.kind != .field) continue;
                var name = tok;
                if (line[tok.start] == '"' and tok.end >= tok.start + 2 and line[tok.end - 1] == '"') {
                    name.start += 1;
                    name.end -= 1;
                }
                if (name.start < name.end) try self.addSymbol(doc, row, name, .constant);
            }
            cursor.state = lexer.state;
            return;
        }
        if (self.lang.structuredSyntax() or self.lang == .zon) {
            if (structured.symbol(&lexer, first)) |symbol| try self.addSymbol(doc, row, symbol.token, symbol.kind);
            while (lexer.next() != null) {}
            cursor.state = lexer.state;
            return;
        }
        if (self.lang != .zig) return;
        var token = first orelse return;
        while (token.kind == .keyword) {
            const word = line[token.start..token.end];
            const func = std.mem.eql(u8, word, "fn");
            const decl = std.mem.eql(u8, word, "const") or std.mem.eql(u8, word, "var");
            const next = lexer.next() orelse break;
            if (func or decl) {
                if (func or indent == 0) {
                    const tag: SymbolKind = if (func) .function else if (next.kind == .type_name) .type_name else .constant;
                    try self.addSymbol(doc, row, next, tag);
                }
                break;
            }
            token = next;
        }
    }

    /// Keep literal import spans, not guessed filenames. The same records
    /// feed import folding and the graph. LSP resolves the selected symbol.
    fn foreignImport(self: *Index, doc: *const Doc, row: usize, line: []const u8, first: Token) !void {
        if (first.kind != .keyword and first.kind != .builtin) return;
        const word = line[first.start..first.end];
        var rest = std.mem.trimStart(u8, line[first.end..], " \t");
        const start = doc.startOf(row);
        switch (self.lang) {
            .cpp, .c => {
                const h = cInclude(line, first) orelse return;
                try self.imports.append(self.allocator, .{ .row = row, .start = start + h.start, .end = start + h.end });
            },
            .java, .python => {
                const from = self.lang == .python and std.mem.eql(u8, word, "from");
                if (!from and !std.mem.eql(u8, word, "import")) return;
                if (self.lang == .java and (std.mem.startsWith(u8, rest, "static ") or std.mem.startsWith(u8, rest, "static\t"))) rest = std.mem.trimStart(u8, rest[6..], " \t");
                while (rest.len > 0) {
                    var end: usize = 0;
                    while (end < rest.len and (Lexer.ident(rest[end]) or rest[end] == '.' or (self.lang == .java and (rest[end] == '*' or rest[end] == '$')))) end += 1;
                    if (end == 0) return;
                    const offset = start + line.len - rest.len;
                    try self.imports.append(self.allocator, .{ .row = row, .start = offset, .end = offset + end });
                    if (from or self.lang != .python) return;
                    const comma = std.mem.findAny(u8, rest[end..], ",#;") orelse return;
                    if (rest[end + comma] != ',') return;
                    rest = std.mem.trimStart(u8, rest[end + comma + 1 ..], " \t");
                }
            },
            else => {},
        }
    }

    // A lightweight outline remains useful before the language server is
    // ready. Precise definitions and references always come from the server.
    fn foreignOutline(self: *Index, doc: *const Doc, row: usize, line: []const u8, first: ?Token, lexer: *Lexer) !void {
        if (first) |tok| try self.foreignImport(doc, row, line, tok);
        var item = first;
        var previous: ?Token = null;
        var found = false;
        while (item) |tok| : (item = if (found) lexer.nextStructural() else lexer.next()) {
            if (!found) if (previous) |prev| {
                const word = line[prev.start..prev.end];
                if (prev.kind == .keyword and (tok.kind == .normal or tok.kind == .function or tok.kind == .type_name)) {
                    if (std.mem.eql(u8, word, "def")) {
                        try self.addSymbol(doc, row, tok, .function);
                        found = true;
                    } else if (std.mem.eql(u8, word, "class") or std.mem.eql(u8, word, "struct") or std.mem.eql(u8, word, "interface") or std.mem.eql(u8, word, "enum") or std.mem.eql(u8, word, "record")) {
                        try self.addSymbol(doc, row, tok, .type_name);
                        found = true;
                    }
                } else if (self.lang != .python and tok.kind == .function and (prev.kind == .type_name or prev.kind == .normal or std.mem.endsWith(u8, line[0..tok.start], "::")) and std.mem.findAny(u8, line[0..tok.start], "=({") == null) {
                    try self.addSymbol(doc, row, tok, .function);
                    found = true;
                }
            };
            previous = tok;
        }
    }
    pub fn addSymbol(self: *Index, doc: *const Doc, row: usize, t: Token, kind: SymbolKind) !void {
        const start = doc.startOf(row);
        try self.symbols.append(self.allocator, .{ .row = row, .start = start + t.start, .end = start + t.end, .kind = kind });
    }
    fn indexZig(self: *Index, temp: std.mem.Allocator, doc: *const Doc, tree: *const std.zig.Ast) !void {
        if (self.lang == .zig) {
            try self.entries.zig(self.allocator, doc, tree);
            try self.zig_notes.build(self.allocator, temp, doc, tree);
        }
        // Token matching also works in a partially typed document. Quoted
        // examples and comments cannot accidentally become dependency links.
        var i: std.zig.Ast.TokenIndex = 0;
        while (i + 3 < tree.tokens.len) : (i += 1) {
            if (tree.tokenTag(i) != .builtin or tree.tokenTag(i + 1) != .l_paren or
                tree.tokenTag(i + 2) != .string_literal or tree.tokenTag(i + 3) != .r_paren) continue;
            const header = std.mem.eql(u8, tree.tokenSlice(i), "@cInclude");
            if (!header and !std.mem.eql(u8, tree.tokenSlice(i), "@import")) continue;
            const start = tree.tokenStart(i + 2) + 1;
            const end = start + tree.tokenSlice(i + 2).len - 2;
            if (start >= end or end > doc.text().len) continue;
            try self.imports.append(self.allocator, .{ .start = start, .end = end, .row = doc.rowAt(start), .c_include = header });
        }
        if (self.diagnostics_ready) return;
        var out = std.Io.Writer.Allocating.init(temp);
        defer out.deinit();
        for (tree.errors[0..@min(tree.errors.len, 64)]) |err| {
            const pos = @min(doc.content.items.len, tree.tokenStart(err.token) + tree.errorOffset(err));
            const row = doc.rowAt(pos);
            out.clearRetainingCapacity();
            tree.renderError(err, &out.writer) catch return error.OutOfMemory;
            try self.addIssue(.{ .row = row, .col = doc.tabs.width(doc.content.items[doc.startOf(row)..pos], 0) }, out.written());
        }
    }
    fn parseZss(self: *Index, doc: *const Doc) !void {
        var diagnostic: Parser.Diagnostic = undefined;
        var parser: Parser = .{ .source = doc.text(), .diagnostic = &diagnostic };
        readRules(&parser) catch {
            try self.addIssue(.{ .row = diagnostic.line - 1, .col = diagnostic.column - 1 }, diagnostic.message);
        };
    }
    fn readRules(parser: *Parser) !void {
        while (try parser.nextRule()) |_| {
            while (try parser.nextDeclaration()) |_| {}
        }
    }
};

test "warm source indexing does not grow the heap while existing edit slots suffice" {
    const t = std.testing;
    for ([_][2][]const u8{
        .{ "main.zig", "// test\nconst Tag = enum { hello };\nconst label = @tagName(Tag.hello);\npub fn main() void {\n}\n" },
        .{ "main.cpp", "// test\nstruct Child : public NS::Base {\n    int value();\n};\nint main() { return 0; }\n" },
        .{ "main.py", "# test\nclass Child(Base):\n    def method(self):\n        return 1\n" },
    }) |sample| {
        var meter = t.FailingAllocator.init(t.allocator, .{});
        var doc = try Doc.init(meter.allocator(), sample[0], sample[1]);
        defer doc.deinit();
        doc.zig_preview.enabled = true;
        doc.move(3, false);
        for (0..15) |i| {
            if (i == 10) {
                meter.fail_index = meter.alloc_index;
                meter.resize_fail_index = meter.resize_index;
            }
            try doc.insert("x");
            try doc.reflow(80);
            try doc.erase(false, false);
            try doc.reflow(80);
        }
        try t.expect(!meter.has_induced_failure);
        try t.expectEqualStrings(sample[1], doc.text());
        doc.index.releaseScratch();
        try t.expect(doc.index.folds.ranges.items.len != 0);
        if (doc.index.lang == .cpp) {
            try t.expectEqualStrings("Child", doc.index.definitions.at(1).?.name);
            try t.expectEqualStrings("Base", doc.index.definitions.at(2).?.bases[0].name);
        }
    }
}

test "Zig diagnostics reflect the current revision and symbols use byte offsets" {
    var doc = try Doc.init(std.testing.allocator, "demo.zig", "// 中文\npub fn main() void {\n");
    defer doc.deinit();
    var index: Index = .{ .allocator = std.testing.allocator };
    defer index.deinit();
    try index.update(&doc);
    try std.testing.expect(index.issues.items.len != 0);
    try std.testing.expectEqualStrings("main", index.symbols.items[0].name(&doc));
    doc.move(doc.text().len, false);
    try doc.insert("}\n");
    try index.update(&doc);
    try std.testing.expectEqual(0, index.issues.items.len);
}

test "ZSS outline keeps the role, preset and state in a selector" {
    var doc = try Doc.init(std.testing.allocator, "colors.zss", "  @segment.matte:selected { color: #ffc077; }\n@dropdown { extends: @button; }\n");
    defer doc.deinit();
    var index: Index = .{ .allocator = std.testing.allocator };
    defer index.deinit();
    try index.update(&doc);
    try std.testing.expectEqual(0, index.issues.items.len);
    try std.testing.expectEqual(2, index.symbols.items.len);
    try std.testing.expectEqualStrings("@segment.matte:selected", index.symbols.items[0].name(&doc));
    try std.testing.expectEqualStrings("@dropdown", index.symbols.items[1].name(&doc));
}

test "ZSS outline skips comment text and reports malformed declarations" {
    var doc = try Doc.init(std.testing.allocator, "colors.zss", "/*\n#hidden { }\n*/\n#editor { width: fill }");
    defer doc.deinit();
    var index: Index = .{ .allocator = std.testing.allocator };
    defer index.deinit();
    try index.update(&doc);
    try std.testing.expectEqual(1, index.symbols.items.len);
    try std.testing.expectEqualStrings("#editor", index.symbols.items[0].name(&doc));
    try std.testing.expectEqual(1, index.issues.items.len);
}

test "dependency links come from import tokens and follow edits independently" {
    var doc = try Doc.init(std.testing.allocator, "a.zig", "// @import(\"bad.zig\")\nconst abc = @import(\n \"中文.zig\"\n);");
    defer doc.deinit();
    try doc.index.update(&doc);
    try std.testing.expectEqual(1, doc.index.imports.items.len);
    try std.testing.expectEqualStrings("中文.zig", doc.index.imports.items[0].name(&doc));
    try std.testing.expectEqual(2, doc.index.imports.items[0].row);
    doc.select(0, doc.text().len);
    try doc.insert("const api = @cImport({ @cInclude(\"gain.h\"); }); // @cInclude(\"skip.h\")");
    try doc.index.update(&doc);
    try std.testing.expectEqual(1, doc.index.imports.items.len);
    try std.testing.expect(doc.index.imports.items[0].c_include);
    try std.testing.expectEqualStrings("gain.h", doc.index.imports.items[0].name(&doc));
    doc.select(0, doc.text().len);
    try doc.insert("const abc = 42;\n");
    try doc.index.update(&doc);
    try std.testing.expectEqual(0, doc.index.imports.items.len);
}

test "only actual imports form a foldable group and dependency spans stay in source order" {
    for ([_]struct { []const u8, []const u8, []const u8, usize }{
        .{ "core.cpp", "// #include <ignore>\n# include <a/b.h>\n#include \"local.hpp\"\n\nvoid f();\n", "a/b.h", 2 },
        .{ "Main.java", "/* import java.util.Map; */\nimport java.net.URL;\nimport static java.lang.Math.*;\n", "java.net.URL", 2 },
        .{ "demo.py", "\"import hidden\"\nfrom pkg.api import calc\nimport sys, os as files # , unused\n", "pkg.api", 3 },
        .{ "pkg.go", "// import \"ignored\"\nimport \"fmt\"\nimport f \"io/fs\"\n", "fmt", 2 },
        .{ "main.rs", "// use hidden;\nuse std::io;\nuse std::fs::{self, File};\n", "std::io", 2 },
        .{ "app.cs", "// using Hidden;\nusing System.Text;\nusing static System.Math;\nusing var ignored = new Unrelated();", "System.Text", 2 },
        .{ "app.ts", "// import './hidden'\nimport { type Widget } from './widget';\nexport * from './ui';\n", "./widget", 2 },
        .{ "build.gradle", "// import no\nimport foo.Bar\nimport org.gradle.api.*\n", "foo.Bar", 2 },
        .{ "lib.zig", "// module\nconst std = @import(\"std\");\nconst dep = @import(\"dep.zig\");\n", "std", 2 },
    }) |case| {
        var doc = try Doc.init(std.testing.allocator, case[0], case[1]);
        defer doc.deinit();
        try doc.index.update(&doc);
        try std.testing.expectEqual(case[3], doc.index.imports.items.len);
        try std.testing.expectEqualStrings(case[2], doc.index.imports.items[0].name(&doc));
        try std.testing.expectEqual(2, doc.index.folds.at(1).?.last);
    }
}

test "grouped and aliased dependencies retain their module name and physical row" {
    const t = std.testing;
    for ([_]struct { []const u8, []const u8, []const u8, usize, []const u8, usize }{
        .{ "app.go", "import (\n  \"fmt\"\n  // \"hidden\"\n  alias \"io/fs\"\n)\nvar s = \"ignored\"", "fmt", 1, "io/fs", 3 },
        .{ "app.rs", "pub use crate::ui;\nuse std::io::{self, Write};", "crate::ui", 0, "std::io", 1 },
        .{ "app.cs", "global using static System.Math;\nusing IO = System.IO;\nusing var reader = stream;", "System.Math", 0, "System.IO", 1 },
        .{ "app.ts", "import {\n  type Foo, Bar,\n} from\n  './names';\nexport const x = 'unused';\nimport './polyfill';\nimport('lazy');", "./names", 3, "./polyfill", 5 },
    }) |case| {
        var doc = try Doc.init(t.allocator, case[0], case[1]);
        defer doc.deinit();
        try doc.index.update(&doc);
        const imports = doc.index.imports.items;
        try t.expectEqual(2, imports.len);
        try t.expectEqualStrings(case[2], imports[0].name(&doc));
        try t.expectEqual(case[3], imports[0].row);
        try t.expectEqualStrings(case[4], imports[1].name(&doc));
        try t.expectEqual(case[5], imports[1].row);
        if (doc.index.lang == .typescript) {
            try t.expectEqual(1, doc.index.symbols.items.len);
            try t.expectEqualStrings("x", doc.index.symbols.items[0].name(&doc));
        }
    }
}

test "language scanners share the LSP file type, outline and fold rows" {
    const t = std.testing;
    const Fixture = struct { []const u8, Language, []const u8, []const u8, usize, usize };
    for ([_]Fixture{
        .{ "app.zon", .zon, ".{\n  .port = 8080,\n}", "port", 0, 2 },
        .{ "app.jsonc", .json, "{\n  \"path\": \"}\",\n  // } ignored\n  \"list\": []\n}", "path", 0, 4 },
        .{ "Cargo.toml", .toml, "[package]\nname = \"sample\"\nabout = '''一\n[inside]\n'''\n\n[deps]\na = 1", "package", 0, 4 },
        .{ "ci.YML", .yaml, "build:\n  name: Test\n  steps:\n    - run: build\ninfo: 0", "build", 0, 3 },
        .{ "doc.yaml", .yaml, "title: |\n  # a literal\n  inner: text\nkey: val", "title", 0, 2 },
        .{ "index.htm", .html, "<Section>\n  <img alt=\">\">\n  <!-- </section> -->\n</section>", "Section", 0, 3 },
        .{ "ui.xml", .xml, "<ui:Root>\n  <opt\n    value=\"x > y\" />\n  <![CDATA[</ui:Root>]]>\n</ui:Root>", "ui:Root", 0, 4 },
        .{ "theme.css", .css, ".toolbar:hover {\n  content: \"}\";\n  color: #12ab34;\n}", ".toolbar", 0, 3 },
        .{ "README.md", .markdown, "# 中文\n## A\n```zig\n# ignored\n```\n\n# Next", "中文", 0, 4 },
        .{ "CMakeLists.txt", .cmake, "FUNCTION(build)\n  #[=[\n  endfunction()\n  ]=]\nendfunction()", "build", 0, 4 },
        .{ "arch.S", .assembly, "main:\n  mov %rax, %rbx\n  ret\n\nexit:\n  ret", "main", 0, 2 },
        .{ "sample.go", .go, "func (b *Builder) Run() {\n  s := \x60}\nfunc fake() {\x60\n}", "Run", 0, 3 },
        .{ "main.rs", .rust, "pub fn parse<'a>() {\n  /* nested /* } */\n  fn hidden() { */\n  let s = r##\"} \"#\n  fn fake() {\"##;\n}", "parse", 0, 5 },
        .{ "App.cs", .csharp, "#region API\npublic class App {\n  string s = @\"\"\"}\n  public void Fake() {\";\n}\n#endregion", "App", 0, 5 },
        .{ "helper.sh", .shell, "build() {\n  cat <<-'EOF'\n  bad() { }\n\tEOF\n}", "build", 0, 4 },
        .{ ".bashrc", .shell, "if test -f file; then\n  echo $((1 << 2))\n  echo fi\n  load() { echo done; }\nfi", "load", 0, 4 },
        .{ "module.psm1", .powershell, "FuNcTiOn Get-Data {\n  $msg = @\"\nfunction Fake { }\n\"@\n}", "Get-Data", 0, 4 },
        .{ "config.ps1", .powershell, "$Config = @{\n  Key = '}'\n}", "$Config", 0, 2 },
        .{ "data.CSV", .csv, "\"名字,分类\",value\n\"line one \"\"}\nline two\",42", "名字,分类", 1, 2 },
        .{ "data.tsv", .csv, "first\tsecond\n1\t\"hello\nworld\"", "first", 1, 2 },
        .{ "page.tsx", .typescript, "export function Page() {\n  const s = \x60}\n  function hidden() {\x60\n  return <div>{s}</div>\n}", "Page", 0, 4 },
        .{ "test.ts", .typescript, "function check(s: string) {\n  return /[}/]/gi.test(s);\n}", "check", 0, 2 },
        .{ "app.gradle", .gradle, "dependencies {\n  implementation 'org:lib:1.0'\n}", "dependencies", 0, 2 },
        .{ "build.gradle.kts", .gradle, "tasks.register(\"hello\") {\n  val x = \"\"\"}\n  fun hidden() {\"\"\"\n}", "hello", 0, 3 },
        .{ "pom.xml", .maven, "<project>\n  <version>${revision}</version>\n  <!-- </project> -->\n</project>", "project", 0, 3 },
        .{ "test.ll", .llvm_ir, "define dso_local i32 @\"some name\"() {\n  ret i32 0 ; }\n}   ; done", "some name", 0, 2 },
        .{ "lower.mlir", .mlir, "func.func @main() {\n  // }\n  return\n}", "main", 0, 3 },
        .{ "test.mir", .mir, "---\nname: run\nbody: |\n  bb.0:\n    RET 0\n...", "run", 2, 4 },
    }) |fixture| {
        var doc = try Doc.init(t.allocator, fixture[0], fixture[2]);
        defer doc.deinit();
        try doc.index.update(&doc);
        const index = &doc.index;
        try t.expectEqual(fixture[1], index.lang);
        try t.expect(index.lang.usesServer());
        try t.expect(index.symbols.items.len != 0);
        try t.expectEqualStrings(fixture[3], index.symbols.items[0].name(&doc));
        const range = index.folds.at(fixture[4]) orelse return error.ExpectedFold;
        try t.expectEqual(fixture[5], range.last);
        if (fixture[1] == .markdown) {
            try t.expectEqual(3, index.symbols.items.len);
            try t.expectEqual(4, index.folds.at(1).?.last);
            try t.expectEqual(4, index.folds.at(2).?.last);
        }
        if (fixture[1] == .xml) try t.expectEqual(2, index.folds.at(1).?.last);
        if (fixture[1] == .yaml and fixture[0].len == 8) try t.expectEqual(2, index.symbols.items.len);
    }
}

test "TSX component names keep their tag color and division remains an operator" {
    const t = std.testing;
    const s = "return <Widget.X>{a / b / c}</Widget.X>";
    var lex = Lexer{ .lang = .typescript, .line = s, .tsx = true };
    var tags: usize = 0;
    var divisions: usize = 0;
    while (lex.next()) |tok| {
        if (s[tok.start] == '<') {
            try t.expectEqual(Kind.type_name, tok.kind);
            tags += 1;
        } else if (s[tok.start] == '/') {
            try t.expectEqual(Kind.punctuation, tok.kind);
            divisions += 1;
        }
    }
    try t.expectEqual(2, tags);
    try t.expectEqual(2, divisions);
}

test "incomplete structured tokens always advance by whole UTF-8 code points" {
    const t = std.testing;
    const lines = [_][]const u8{
        "中文/α",
        "a:",
        "<<![CDATA[",
        "-->",
        "'# '火'",
        "````",
        "````",
        "[[]]",
        ".$",
        "</",
        "function(a)",
        "$ENV{",
        "===",
        "-0.001e-3",
        "###",
        "&",
        "![image",
        "### 🎨",
        "      ",
        "#[==[",
        "]=]",
        "]==]",
        "`a",
        "''",
        "/*",
        "*/",
        "'''",
        "'''",
        ">",
        "   中文 🔍",
        "下一行",
    };
    for (std.meta.tags(Language)) |lang| {
        if (!lang.structuredSyntax() and !lang.sourceSyntax()) continue;
        var state: Lexer.State = .normal;
        for (lines) |line| {
            var lex = Lexer{ .line = line, .lang = lang, .state = state };
            while (lex.next()) |token| {
                try t.expect(token.end > token.start and token.end <= line.len);
                try t.expect(std.unicode.utf8ValidateSlice(line[token.start..token.end]));
            }
            try t.expectEqual(line.len, lex.pos);
            state = lex.state;
        }
    }
}

test "assembly recognises Intel, AT&T and ARM registers without matching symbols" {
    const t = std.testing;
    for ([_][]const u8{ "%RAX", "xmm15", "r8D", "x19", "AL", "sp" }) |word| try t.expect(structured.isRegister(word));
    for ([_][]const u8{ "entry", "x32", "rax_0", "v22_start", "%data" }) |word| try t.expect(!structured.isRegister(word));
}

test "long Markdown delimiter runs stay whole and broken links do not hide the next label" {
    const t = std.testing;
    var run: [65536]u8 = undefined;
    @memset(&run, '_');
    var line = Lexer{ .line = &run, .lang = .markdown };
    const first = line.next().?;
    try t.expectEqual(Kind.normal, first.kind);
    try t.expectEqual(run.len, first.end);
    try t.expectEqual(null, line.next());
    const sample = "open [label [链接](file.md) and *emphasis*";
    line = .{ .line = sample, .lang = .markdown };
    try t.expectEqual(Kind.normal, line.next().?.kind);
    try t.expectEqual(Kind.normal, line.next().?.kind);
    const link = line.next().?;
    try t.expectEqual(Kind.function, link.kind);
    try t.expectEqualStrings("[链接](file.md)", sample[link.start..link.end]);
    _ = line.next();
    try t.expectEqual(Kind.keyword, line.next().?.kind);
}

test "CSS selector lookahead advances after declaration boundaries" {
    const t = std.testing;
    var line = Lexer{ .line = "a:hover:active {color:red; width:5px;} b:hover {}", .lang = .css };
    var names: usize = 0;
    var fields: usize = 0;
    while (line.next()) |token| {
        if (token.kind == .type_name) names += 1;
        if (token.kind == .field) fields += 1;
    }
    try t.expectEqual(@as(usize, 5), names);
    try t.expectEqual(@as(usize, 2), fields);
}
