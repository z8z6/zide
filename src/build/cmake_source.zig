//! Literal CMake declarations for passive discovery and editor actions.
//! File API and CTest data replace these hints before a program is launched.
const std = @import("std");
const m = @import("model.zig");
const Str = m.Str;
const eq = std.ascii.eqlIgnoreCase;
const Reader = @This();
pub const Kind = enum { program, library, custom, testcase };
pub const Declaration = struct { kind: Kind, row: usize, name: Str, inputs: m.Strings };

text: Str,
pos: usize = 0,
row: usize = 0,
project: Str = "",
skip_depth: usize = 0,
quoted: bool = false,
args: [96]Str = undefined,

fn advance(self: *Reader) void {
    if (self.text[self.pos] == '\n') self.row += 1;
    self.pos += 1;
}

fn bracket(self: *Reader) ?Str {
    const s = self.text;
    if (self.pos >= s.len or s[self.pos] != '[') return null;
    var start = self.pos + 1;
    while (start < s.len and s[start] == '=') start += 1;
    if (start == s.len or s[start] != '[') return null;
    const size = start - self.pos;
    self.pos = start + 1;
    while (self.pos < s.len) {
        if (s[self.pos] == ']' and self.pos + size < s.len and s[self.pos + size] == ']' and
            std.mem.allEqual(u8, s[self.pos + 1 .. self.pos + size], '='))
        {
            self.pos += size + 1;
            return s[start + 1 .. self.pos - size - 1];
        }
        self.advance();
    }
    return "";
}

fn token(self: *Reader) ?Str {
    self.quoted = false;
    const s = self.text;
    while (self.pos < s.len) {
        const start = self.pos;
        switch (s[start]) {
            ' ', '\r', '\t', '\n' => self.advance(),
            '#' => {
                self.advance();
                if (self.bracket() == null) self.pos = std.mem.findScalarPos(u8, s, self.pos, '\n') orelse s.len;
            },
            '(', ')' => {
                self.advance();
                return s[start..self.pos];
            },
            '"' => {
                self.quoted = true;
                self.advance();
                while (self.pos < s.len) {
                    const ch = s[self.pos];
                    self.advance();
                    if (ch == '"') return s[start + 1 .. self.pos - 1];
                    if (ch == '\\' and self.pos < s.len) self.advance();
                }
                return null;
            },
            else => {
                if (self.bracket()) |value| {
                    self.quoted = true;
                    return value;
                }
                while (self.pos < s.len and std.mem.findScalar(u8, " \r\t\n()#", s[self.pos]) == null) self.advance();
                return s[start..self.pos];
            },
        }
    }
    return null;
}

fn literal(value: Str) bool {
    return value.len > 0 and value[0] != '-' and std.mem.findAny(u8, value, "$\n\r;\\\x00") == null;
}

/// Arguments are reused on the next call. Strings refer to the source.
pub fn nextCommand(self: *Reader) ?struct { name: Str, row: usize, args: m.Strings } {
    while (self.token()) |cmd| {
        const row = self.row;
        if (self.quoted) continue;
        const open = self.token() orelse return null;
        if (self.quoted or !m.eq(open, "(")) continue;
        var count: usize = 0;
        var depth: usize = 1;
        while (depth != 0) {
            const arg = self.token() orelse return null;
            if (!self.quoted and m.eq(arg, "(")) depth += 1;
            if (!self.quoted and m.eq(arg, ")")) depth -= 1;
            if (depth == 1 and count < self.args.len) {
                self.args[count] = arg;
                count += 1;
            }
        }
        if (eq(cmd, "function") or eq(cmd, "macro")) self.skip_depth += 1;
        if (eq(cmd, "endfunction") or eq(cmd, "endmacro")) self.skip_depth -|= 1;
        if (self.skip_depth > 0) continue;
        if (count == 0) return .{ .name = cmd, .row = row, .args = &.{} };
        if (eq(cmd, "project")) {
            if (literal(self.args[0])) self.project = self.args[0];
            continue;
        }
        if (m.eq(self.args[0], "${PROJECT_NAME}") or m.eq(self.args[0], "${CMAKE_PROJECT_NAME}")) self.args[0] = self.project;
        return .{ .name = cmd, .row = row, .args = self.args[0..count] };
    }
    return null;
}

pub fn next(self: *Reader) ?Declaration {
    while (self.nextCommand()) |command| {
        const cmd = command.name;
        const row = command.row;
        const count = command.args.len;
        if (count == 0) continue;
        const kind: Kind = if (eq(cmd, "add_executable")) .program else if (eq(cmd, "add_library")) .library else if (eq(cmd, "add_custom_target")) .custom else if (eq(cmd, "add_test")) .testcase else continue;
        const i: usize = @intFromBool(kind == .testcase and eq(self.args[0], "NAME"));
        if (count <= i) continue;
        const first = self.args[i];
        const name = if (m.eq(first, "${PROJECT_NAME}") or m.eq(first, "${CMAKE_PROJECT_NAME}")) self.project else first;
        if (!literal(name)) continue;
        if ((kind == .program or kind == .library) and count > 1 and (eq(self.args[1], "IMPORTED") or eq(self.args[1], "ALIAS"))) continue;
        return .{ .kind = kind, .row = row, .name = name, .inputs = self.args[i + 1 .. count] };
    }
    return null;
}

pub fn preview(a: m.Allocator, bytes: Str) !@import("steps.zig").Lists {
    var reader = Reader{ .text = bytes };
    var targets: std.ArrayList(m.Target) = .empty;
    var tests: std.ArrayList(m.Target) = .empty;
    var names: std.StringHashMapUnmanaged(void) = .empty;
    defer names.deinit(a);
    while (reader.next()) |d| {
        const testing = d.kind == .testcase;
        if (!testing and (try names.getOrPut(a, d.name)).found_existing) continue;
        var sources: std.ArrayList(Str) = .empty;
        if (d.kind == .program) {
            for (d.inputs) |input| {
                const prefix = "${CMAKE_CURRENT_SOURCE_DIR}/";
                const rel = if (std.mem.startsWith(u8, input, prefix)) input[prefix.len..] else input;
                if (!literal(rel) or std.fs.path.extension(rel).len == 0) continue;
                try sources.append(a, try a.dupe(u8, rel));
            }
        }
        const list = if (testing) &tests else &targets;
        try list.append(a, .{ .name = try a.dupe(u8, d.name), .testing = testing, .runnable = d.kind == .program, .sources = sources.items });
    }
    return .{ .targets = targets.items, .tests = tests.items };
}

test "literal CMake preview skips comments, dynamic names, aliases and function bodies" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const data =
        \\project(demo LANGUAGES CXX)
        \\message("one" "(")
        \\# add_executable(hidden a.cpp)
        \\#[=[ add_test(NAME hidden COMMAND demo) ]=]
        \\function(install_app)
        \\  add_executable(skipped other.cpp)
        \\endfunction()
        \\ADD_EXECUTABLE(
        \\  ${PROJECT_NAME} "src/entry point.cpp" include/hello.hpp)
        \\add_library(other STATIC src/other.cpp)
        \\add_executable(duplicate ALIAS demo)
        \\add_executable(${unknown} src/two.cpp)
        \\add_test(NAME "smoke case" COMMAND demo)
        \\add_test(legacy demo)
    ;
    const result = try preview(arena.allocator(), data);
    try t.expectEqual(2, result.targets.len);
    try t.expectEqualStrings("demo", result.targets[0].name);
    try t.expect(result.targets[0].runnable and !result.targets[1].runnable);
    try t.expectEqualStrings("src/entry point.cpp", result.targets[0].sources[0]);
    try t.expectEqual(2, result.tests.len);
    try t.expectEqualStrings("smoke case", result.tests[0].name);
    try t.expectEqualStrings("legacy", result.tests[1].name);
}
