//! Split server formatting from source syntax. The slices only live until
//! Preview copies them. Do not reconstruct signatures from prose or tokens.
const std = @import("std");
const Language = @import("syntax.zig").Language;

pub const Parts = struct {
    code: []const u8 = "",
    before: []const u8 = "",
    after: []const u8 = "",
    context: []const u8 = "",
};

fn trim(s: []const u8) []const u8 {
    return std.mem.trim(u8, s, " \r\t\n");
}

fn starts(s: []const u8, prefix: []const u8) bool {
    return std.mem.startsWith(u8, s, prefix);
}

fn firstLine(s: []const u8) []const u8 {
    return s[0 .. std.mem.findScalar(u8, s, '\n') orelse s.len];
}

fn fence(s: []const u8) ?Parts {
    var start: usize = 0;
    while (start < s.len) {
        const line = firstLine(s[start..]);
        const next = start + line.len + 1;
        const opener = trim(line);
        if ((starts(opener, "```") or starts(opener, "~~~")) and next < s.len) {
            var end = next;
            while (end < s.len) {
                const row = firstLine(s[end..]);
                if (std.mem.eql(u8, trim(row), opener[0..3])) break;
                end += row.len + 1;
            }
            // A reply truncated at the client's byte limit may have no closer.
            end = @min(end, s.len);
            return .{
                .before = trim(s[0..start]),
                .code = trim(s[next..end]),
                .after = trim(s[end + firstLine(s[end..]).len ..]),
            };
        }
        start = next;
    }
    return null;
}

// clangd precedes the declaration with a title and structured metadata.
// Keep actual documentation, including lists appearing in the comment.
fn clangNotes(s: []const u8) []const u8 {
    if (!starts(s, "### ")) return s;
    var lines = std.mem.splitScalar(u8, s, '\n');
    var start = lines.next().?.len + 1;
    var parameters = false;
    while (lines.next()) |line| {
        defer start += line.len + 1;
        const text = trim(line);
        if (text.len == 0 or std.mem.eql(u8, text, "---")) continue;
        if (starts(text, "→ ") or starts(text, "Type: ") or starts(text, "Value: ")) continue;
        if (std.mem.eql(u8, text, "Parameters:")) {
            parameters = true;
            continue;
        }
        if (parameters and starts(text, "- `")) continue;
        const rest = std.mem.trimEnd(u8, s[start..], " \n\r");
        return if (std.mem.endsWith(u8, rest, "\n---")) trim(rest[0 .. rest.len - 4]) else rest;
    }
    return "";
}

fn withoutRole(lang: Language, value: []const u8) []const u8 {
    // Strip only known metadata, never a function pointer or tuple type.
    if (lang == .python or lang == .typescript) {
        for ([_][]const u8{ "(function) ", "(method) ", "(variable) ", "(constant) ", "(parameter) ", "(property) ", "(class) ", "(module) ", "(alias) ", "(field) " }) |role| {
            if (starts(value, role)) return trim(value[role.len..]);
        }
    }
    return value;
}

pub fn split(lang: Language, raw: []const u8) Parts {
    const value = trim(raw);
    const clang = lang == .c or lang == .cpp;
    if (fence(value)) |first| {
        var parts = first;
        if (clang and starts(value, "### ")) {
            // A Doxygen example can introduce a code block before the real declaration.
            if (std.mem.findLast(u8, value, "\n---\n")) |i| {
                if (fence(value[i + 5 ..])) |decl| {
                    parts = decl;
                    parts.before = value[0..i];
                }
            }
            parts.before = clangNotes(parts.before);
        }
        if (lang == .rust and (starts(parts.after, "```rust") or starts(parts.after, "~~~rust"))) {
            // rust-analyzer supplies a separate module path before the item.
            if (fence(parts.after)) |decl| {
                parts = decl;
                parts.context = first.code;
            }
        }
        if (clang and starts(parts.code, "// In ")) {
            parts.context = firstLine(parts.code);
            parts.code = trim(parts.code[parts.context.len..]);
        }
        parts.code = withoutRole(lang, parts.code);
        return parts;
    }

    // JDT LS and plaintext providers send a single declaration followed
    // by documentation. Other providers may return documentation only.
    const line = firstLine(value);
    const rest = trim(value[line.len..]);
    switch (lang) {
        .java, .zig, .go, .rust, .python, .typescript, .csharp, .c, .cpp => {
            if (clang and std.mem.findScalar(u8, value, '\n') != null) {
                if (std.mem.findLast(u8, value, "\n\n")) |i| {
                    const last = trim(value[i + 2 ..]);
                    if (starts(last, "// In ") or starts(line, "function ") or starts(line, "variable ") or starts(line, "field ")) {
                        const context = if (starts(last, "// In ")) firstLine(last) else "";
                        return .{ .code = trim(last[context.len..]), .context = context, .before = trim(value[line.len..i]) };
                    }
                }
            }
            return .{ .code = withoutRole(lang, line), .after = rest };
        },
        .llvm_ir, .mir, .mlir => if (std.mem.find(u8, line, "  ")) |i| {
            return .{ .code = trim(line[i + 2 ..]), .after = rest };
        },
        else => {},
    }
    return .{ .after = value };
}

test "code comes before documentation without invented syntax or markdown titles" {
    const t = std.testing;
    const cpp = split(.cpp,
        \\### function `encode`
        \\
        \\---
        \\→ `int`
        \\
        \\Parameters:
        \\- `int n`
        \\
        \\Encode one block.
        \\---
        \\```cpp
        \\// In Meter
        \\int encode(int n)
        \\```
    );
    try t.expectEqualStrings("int encode(int n)", cpp.code);
    try t.expectEqualStrings("Encode one block.", cpp.before);
    try t.expectEqualStrings("// In Meter", cpp.context);
    const zig = split(.zig, "```zig\r\nfn validate(self: Forward) !void\r\n(fn (Forward) !void)\r\n```\r\n\r\n验证");
    try t.expectEqualStrings("fn validate(self: Forward) !void\r\n(fn (Forward) !void)", zig.code);
    try t.expectEqualStrings("验证", zig.after);
    try t.expectEqualStrings("def sum(x: int) -> int", split(.python, "```python\n(function) def sum(x: int) -> int\n```").code);
    try t.expectEqualStrings("frames: number", split(.typescript, "```typescript\n(parameter) frames: number\n```").code);
    try t.expectEqualStrings("fn run() -> i32", split(.rust, "```rust\ncrate::loader\n```\n\n```rust\nfn run() -> i32\n```").code);
    try t.expectEqualStrings("int Demo.read()", split(.java, "int Demo.read()\nRead bytes.").code);
    try t.expectEqualStrings("", split(.css, "Sets a color.").code);
}
