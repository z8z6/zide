//! The Zig formatter uses the compiler AST. JSON(C) and ZSS change only
//! whitespace between validated tokens, preserving comments and lexemes.
const std = @import("std");
const Settings = @import("settings.zig");
const Config = Settings.Config;
const Allocator = std.mem.Allocator;
const limit = @import("../editor/document.zig").max_bytes;
const Zss = @import("zide_ui").Zss;

pub fn render(a: Allocator, file: []const u8, source: []const u8, config: Config) ![]const u8 {
    if (std.mem.trim(u8, source, " \r\t\n").len == 0) return source;
    const lang = Settings.Language.detect(file);
    switch (lang) {
        .zig, .zon => {
            const input = try a.dupeSentinel(u8, source, 0);
            defer a.free(input);
            var tree = try std.zig.Ast.parse(a, input, .{ .mode = if (lang == .zig) .zig else .zon });
            defer tree.deinit(a);
            if (tree.errors.len != 0) return error.InvalidFormatSource;
            const formatted = try tree.renderAlloc(a);
            if (config.spaces and config.indent == 4) return formatted;
            defer a.free(formatted);
            return zigIndent(a, formatted, config);
        },
        .json => {
            var index = @import("../languages/model.zig").Index{};
            try @import("../languages/json.zig").parse(a, file, source, &index);
            for (index.diagnostics.items) |d| if (d.severity == 1) return error.InvalidFormatSource;
            return layout(a, source, config, false);
        },
        .zss => {
            var diagnostic: Zss.Diagnostic = undefined;
            var parser = Zss{ .source = source, .diagnostic = &diagnostic };
            while (try parser.nextSelector() != null) {
                while (try parser.nextDeclaration() != null) {}
            }
            return layout(a, source, config, true);
        },
        // For grammars with semantic whitespace, never guess where to break
        // lines or rewrite tokens. Only apply explicit whitespace options.
        else => return source,
    }
}

/// std.zig.Ast renders one level with four spaces. Change only that prefix,
/// leaving alignment, multiline literal contents and fmt-off regions intact.
fn zigIndent(a: Allocator, text: []const u8, config: Config) ![]const u8 {
    var result: std.ArrayList(u8) = .empty;
    errdefer result.deinit(a);
    var disabled = false;
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |line| {
        const content = std.mem.trimStart(u8, line, " ");
        const comment = std.mem.trim(u8, content, " \t\r");
        if (std.mem.eql(u8, comment, "// zig fmt: on")) disabled = false;
        const levels = if (disabled) 0 else (line.len - content.len) / 4;
        const count = if (config.spaces) levels * config.indent else levels;
        const rest = line[levels * 4 ..];
        const newline = lines.index != null;
        if (result.items.len + count + rest.len + @as(usize, @intFromBool(newline)) > limit) return error.FileTooLarge;
        try result.appendNTimes(a, if (config.spaces) ' ' else '\t', count);
        try result.appendSlice(a, rest);
        if (newline) try result.append(a, '\n');
        if (std.mem.eql(u8, comment, "// zig fmt: off")) disabled = true;
    }
    return result.items;
}

const Printer = struct {
    a: Allocator,
    data: std.ArrayList(u8) = .empty,
    config: Config,
    depth: usize = 0,
    newline: bool = false,
    space: bool = false,

    fn emit(self: *Printer, token: []const u8) !void {
        const n = self.depth * @as(usize, if (self.config.spaces) self.config.indent else 1);
        if (self.data.items.len + token.len + n + 1 > limit) return error.FileTooLarge;
        if (self.data.items.len != 0) {
            if (self.newline) {
                try self.data.append(self.a, '\n');
                try self.data.appendNTimes(self.a, if (self.config.spaces) ' ' else '\t', n);
            } else if (self.space) try self.data.append(self.a, ' ');
        }
        self.space = false;
        self.newline = false;
        try self.data.appendSlice(self.a, token);
    }
};

fn layout(a: Allocator, text: []const u8, config: Config, zss: bool) ![]const u8 {
    var p = Printer{ .a = a, .config = config };
    var i: usize = 0;
    var last: u8 = 0;
    while (i < text.len) {
        const start = i;
        const ch = text[i];
        i += 1;
        switch (ch) {
            ' ', '\r', '\t', '\n' => continue,
            '{', '[' => {
                if (zss) p.space = true;
                try p.emit(text[start..i]);
                p.depth += 1;
                p.newline = true;
            },
            '}', ']' => {
                if (p.depth == 0) return error.InvalidFormatSource;
                p.depth -= 1;
                p.newline = last != '{' and last != '[';
                try p.emit(text[start..i]);
                p.newline = zss;
            },
            ':' => {
                try p.emit(":");
                p.space = !zss or p.depth != 0;
            },
            ',', ';' => {
                try p.emit(text[start..i]);
                p.newline = true;
            },
            '"' => {
                while (i < text.len) {
                    const c = text[i];
                    i += 1;
                    if (c == '"') break;
                    if (c == '\\' and i < text.len) i += 1;
                }
                try p.emit(text[start..i]);
            },
            '/' => {
                if (i == text.len) return error.InvalidFormatSource;
                if (text[i] == '/') {
                    i = std.mem.findScalarPos(u8, text, i, '\n') orelse text.len;
                } else if (text[i] == '*') {
                    i = (std.mem.findPos(u8, text, i + 1, "*/") orelse return error.InvalidFormatSource) + 2;
                } else return error.InvalidFormatSource;
                p.space = true;
                try p.emit(text[start..i]);
                p.newline = true;
            },
            else => {
                const separators = if (zss) " \r\n\t{}:;/" else " \r\n\t{}[]:,/";
                while (i < text.len and std.mem.findScalar(u8, separators, text[i]) == null) i += 1;
                try p.emit(text[start..i]);
            },
        }
        last = ch;
    }
    if (p.depth != 0) return error.InvalidFormatSource;
    if (std.mem.endsWith(u8, text, "\n")) try p.data.append(a, '\n');
    return p.data.items;
}

test "native formatters preserve literals, JSONC comments and ZSS states" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try t.expectEqualStrings("const x = 42;\n", try render(a, "m.zig", "const x=42;", .{}));
    const nested = "fn f() void {\n  if (true) {\n    return;\n  }\n}\n";
    try t.expectEqualStrings(nested, try render(a, "m.zig", nested, .{}));
    try t.expectEqualStrings("fn f() void {\n\tif (true) {\n\t\treturn;\n\t}\n}\n", try render(a, "m.zig", nested, .{ .spaces = false }));
    const literal = try render(a, "a.zig", "fn f() void {\n_ =\n\\\\     literal\n;\n}\n// zig fmt: off\n    const x=    1;\n// zig fmt: on\n", .{});
    try t.expect(std.mem.find(u8, literal, "\\\\     literal\n") != null);
    try t.expect(std.mem.find(u8, literal, "\n    const x=    1;\n") != null);
    try t.expectEqualStrings(literal, try render(a, "a.zig", literal, .{}));
    try t.expectEqualStrings(".{ .x = 42 }\n", try render(a, "m.zon", ".{.x=42}", .{}));
    try t.expectError(error.InvalidFormatSource, render(a, "m.zig", "const x=;", .{}));
    try t.expectError(error.InvalidFormatSource, render(a, "m.json", "{\"x\":}", .{}));
    try t.expectEqualStrings("{\n  \"n\": 1e+30,\n  \"n\": \"a:b{}\"\n}", try render(a, "m.json", "{\"n\":1e+30,\"n\":\"a:b{}\"}", .{ .indent = 2 }));
    const jsonc = try render(a, "a.jsonc", "{// note\n\"list\":[1,2,],/*🌿*/\"x\":true}", .{ .spaces = false });
    try t.expectEqualStrings("{\n\t// note\n\t\"list\": [\n\t\t1,\n\t\t2,\n\t],\n\t/*🌿*/\n\t\"x\": true\n}", jsonc);
    try t.expectEqualStrings(jsonc, try render(a, "a.jsonc", jsonc, .{ .spaces = false }));
    const zss = try render(a, "m.zss", "@segment.matte:selected{color:#fff;}", .{ .indent = 2 });
    try t.expectEqualStrings("@segment.matte:selected {\n  color: #fff;\n}", zss);
    try t.expectEqualStrings(zss, try render(a, "m.zss", zss, .{ .indent = 2 }));
}
