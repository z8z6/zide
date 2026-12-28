//! The standard JSON scanner validates strings, escapes, numbers and nesting.
//! Track the key offsets while consuming it so a repeated name is resolved by
//! its JSON Pointer, not by the first occurrence of that spelling in a file.
const std = @import("std");
const m = @import("model.zig");
const Allocator = std.mem.Allocator;
const Token = std.json.Token;
const eq = std.mem.eql;
const Context = struct {
    pointer: []const u8 = "#",
    array: bool = false,
    next: usize = 0,
    member: ?usize = null,
};

fn problem(a: Allocator, index: *m.Index, text: []const u8, at: usize, message: []const u8) !void {
    var start = @min(at, text.len);
    if (start == text.len and start > 0) start -= 1;
    while (start > 0 and start < text.len and (text[start] & 0xc0) == 0x80) start -= 1;
    const n = if (start == text.len) 0 else std.unicode.utf8ByteSequenceLength(text[start]) catch 1;
    try index.diagnostics.append(a, .{ .span = .{ .start = start, .end = @min(start + n, text.len) }, .message = message });
}

/// JSONC is opt-in by extension. Replace comments and trailing commas with
/// spaces, keeping all offsets into the original UTF-8 document unchanged.
fn clean(a: Allocator, index: *m.Index, text: []const u8) ![]const u8 {
    const out = try a.dupe(u8, text);
    var i: usize = 0;
    var comma: ?usize = null;
    while (i < out.len) {
        if (std.ascii.isWhitespace(out[i])) {
            i += 1;
            continue;
        }
        if (out[i] == '/' and i + 1 < out.len and (out[i + 1] == '/' or out[i + 1] == '*')) {
            const start = i;
            const line = out[i + 1] == '/';
            i += 2;
            if (line) {
                while (i < out.len and out[i] != '\n') i += 1;
            } else if (std.mem.findPos(u8, out, i, "*/")) |end| {
                i = end + 2;
            } else {
                try problem(a, index, text, start, "Unterminated JSONC block comment");
                i = out.len;
            }
            for (out[start..i]) |*byte| if (byte.* != '\r' and byte.* != '\n') {
                byte.* = ' ';
            };
            continue;
        }
        if (out[i] == '}' or out[i] == ']') {
            if (comma) |c| out[c] = ' ';
        }
        comma = if (out[i] == ',') i else null;
        if (out[i] == '"') {
            i += 1;
            while (i < out.len) {
                const c = out[i];
                i += 1;
                if (c == '"') break;
                if (c == '\\' and i < out.len) i += 1;
            }
        } else i += 1;
    }
    return out;
}

fn string(token: Token) ?[]const u8 {
    return switch (token) {
        .string => token.string,
        .allocated_string => token.allocated_string,
        else => null,
    };
}
fn pointer(a: Allocator, parent: []const u8, name: []const u8) ![]const u8 {
    const escaped = if (std.mem.findAny(u8, name, "/~") == null) name else blk: {
        const tilde = try std.mem.replaceOwned(u8, a, name, "~", "~0");
        break :blk try std.mem.replaceOwned(u8, a, tilde, "/", "~1");
    };
    return std.mem.concat(a, u8, &.{ parent, "/", escaped });
}

pub fn parse(a: Allocator, path: []const u8, text: []const u8, index: *m.Index) !void {
    const source = if (@import("../lsp/document_servers.zig").isJsonc(path)) try clean(a, index, text) else text;
    const bom: usize = if (std.mem.startsWith(u8, source, "\xef\xbb\xbf")) 3 else 0;
    var scan = std.json.Scanner.initCompleteInput(a, source[bom..]);
    defer scan.deinit();
    var stack: [160]Context = undefined;
    var depth: usize = 0;
    var seen: std.StringHashMapUnmanaged(void) = .empty;
    var key_bytes: usize = 0;
    while (true) {
        var start = bom + scan.cursor;
        const token = scan.nextAllocMax(a, .alloc_if_needed, source.len) catch |err| {
            if (err == error.OutOfMemory) return error.OutOfMemory;
            return problem(a, index, text, bom + scan.cursor, if (err == error.UnexpectedEndOfInput) "Incomplete JSON value" else "Invalid JSON syntax");
        };
        const end = bom + scan.cursor;
        while (start < end and std.mem.findScalar(u8, " \r\t\n:,", source[start]) != null) start += 1;
        switch (token) {
            .end_of_document => return,
            .object_end, .array_end => {
                depth -= 1;
                continue;
            },
            else => {},
        }
        var key: []const u8 = "#";
        if (depth != 0) {
            const parent = &stack[depth - 1];
            if (!parent.array and parent.member == null) {
                const name = string(token) orelse return problem(a, index, text, start, "Expected a quoted property name");
                key = try pointer(a, parent.pointer, name);
                const span = m.Span{ .start = start + 1, .end = end - 1 };
                const hit = try seen.getOrPut(a, key);
                if (hit.found_existing and index.diagnostics.items.len < 100)
                    try index.diagnostics.append(a, .{ .span = span, .severity = 2, .message = "Duplicate JSON property" });
                parent.member = index.symbols.items.len;
                try index.symbols.append(a, .{ .name = name, .key = key, .span = span, .kind = 7 });
                key_bytes += key.len;
                continue;
            }
            if (parent.array) {
                const ordinal = try std.fmt.allocPrint(a, "{d}", .{parent.next});
                parent.next += 1;
                key = try pointer(a, parent.pointer, ordinal);
                key_bytes += key.len;
                try index.symbols.append(a, .{
                    .name = try std.mem.concat(a, u8, &.{ "[", ordinal, "]" }),
                    .key = key,
                    .kind = 18,
                    .span = .{ .start = start, .end = end },
                });
            } else {
                const field = &index.symbols.items[parent.member.?];
                parent.member = null;
                key = field.key;
                field.detail = switch (token) {
                    .object_begin => "object",
                    .array_begin => "array",
                    else => if (end - start <= 200) text[start..end] else "…",
                };
                if (eq(u8, field.name, "$ref")) {
                    if (string(token)) |value| {
                        const hash = std.mem.findScalar(u8, value, '#') orelse value.len;
                        try index.links.append(a, .{
                            .span = .{ .start = start + 1, .end = end - 1 },
                            .key = value[hash..],
                            .file = value[0..hash],
                            .detail = value,
                        });
                    }
                }
            }
        }
        if (key_bytes > 16 * 1024 * 1024 or index.symbols.items.len > 100000)
            return problem(a, index, text, start, "JSON index size limit reached");
        if (token == .object_begin or token == .array_begin) {
            if (depth == stack.len) return problem(a, index, text, start, "JSON nesting limit reached");
            stack[depth] = .{ .pointer = key, .array = token == .array_begin };
            depth += 1;
        }
    }
}

pub fn complete(a: Allocator, text: []const u8, offset: usize, index: *const m.Index, out: *m.Completions) !void {
    if (index.linkAt(offset)) |link| {
        if (link.file.len != 0) return;
        const prefix = text[link.span.start..offset];
        for (index.symbols.items) |symbol| {
            if (std.ascii.startsWithIgnoreCase(symbol.key, prefix))
                try out.add(a, .{ .label = symbol.key, .kind = 18, .span = link.span });
        }
        return;
    }
    var first = offset;
    var end = offset;
    while (first > 0 and isWord(text[first - 1])) first -= 1;
    while (end < text.len and isWord(text[end])) end += 1;
    const span = if (index.symbolAt(offset)) |field| field.span else m.Span{ .start = first, .end = end };
    const prefix = text[span.start..offset];
    const quoted = span.start > 0 and text[span.start - 1] == '"';
    if (!quoted) {
        for ([_][]const u8{ "true", "false", "null" }) |literal| {
            if (std.ascii.startsWithIgnoreCase(literal, prefix)) try out.add(a, .{ .label = literal, .kind = 12, .span = span });
        }
    }
    for (index.symbols.items) |symbol| {
        if (symbol.kind != 7 or symbol.span.start == span.start or !std.ascii.startsWithIgnoreCase(symbol.name, prefix)) continue;
        const encoded = symbol.span.slice(text);
        try out.add(a, .{
            .label = symbol.name,
            .insert = if (quoted) encoded else try std.mem.concat(a, u8, &.{ "\"", encoded, "\"" }),
            .span = span,
            .detail = symbol.key,
        });
        if (out.items.items.len == 128) break;
    }
}
fn isWord(c: u8) bool {
    return std.ascii.isAlphanumeric(c) or c == '-' or c == '_' or c >= 128;
}

test "JSONC comments, repeated names, arrays and escaped JSON Pointer keys" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const text =
        \\{ // comment
        \\ "a/b": [ {"~": 42}, {"~": "https://x"} ],
        \\ "$ref": "#/a~1b/1/~0", /* ok */
        \\ "escaped\"name": true, }
    ;
    var index: m.Index = .{};
    try parse(a, "settings.jsonc", text, &index);
    try std.testing.expectEqual(0, index.diagnostics.items.len);
    try std.testing.expectEqual(1, index.links.items.len);
    try std.testing.expectEqualStrings("\"https://x\"", index.find(index.links.items[0].key).?.detail);
    try std.testing.expectEqualStrings("escaped\\\"name", index.find("#/escaped\"name").?.span.slice(text));
    var strict: m.Index = .{};
    try parse(a, "a.json", text, &strict);
    try std.testing.expectEqual(1, strict.diagnostics.items.len);
}

test "invalid JSON has a useful location and retained earlier keys for completion" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var index: m.Index = .{};
    const text = "{\"enabled\":true,\n \"en\": }";
    try parse(a, "a.json", text, &index);
    try std.testing.expectEqual(1, index.diagnostics.items.len);
    const lines = try m.Lines.init(a, text);
    try std.testing.expectEqual(1, lines.position(index.diagnostics.items[0].span.start).line);
    var out: m.Completions = .{};
    try complete(a, text, std.mem.find(u8, text, "en\"").? + 2, &index, &out);
    try std.testing.expectEqualStrings("enabled", out.items.items[0].label);
}
