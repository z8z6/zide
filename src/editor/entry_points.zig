//! Source actions use the same revision as the outline and folding markers.
//! Store offsets, not borrowed document slices: Undo can move the buffer.
const std = @import("std");
const Doc = @import("document.zig");
const Marks = @import("definition_marks.zig");
const CMake = @import("../build/cmake_source.zig");
const steps = @import("../build/steps.zig");
const A = std.mem.Allocator;
const Str = []const u8;
const Entries = @This();

pub const Hints = struct {
    program: bool = false,
    tests: bool = false,
    filter: bool = false,
    program_name: Str = "",
    test_step: Str = "",

    pub fn enabled(self: Hints, point: Point) bool {
        return if (point.testing()) self.tests else self.program;
    }
};
pub const Point = struct {
    row: usize,
    kind: enum { main, program, testcase, zig_test },
    start: usize = 0,
    len: usize = 0,

    pub fn name(self: Point, text: Str) Str {
        if (self.start > text.len or self.len > text.len - self.start) return "";
        return text[self.start..][0..self.len];
    }
    pub fn testing(self: Point) bool {
        return self.kind == .testcase or self.kind == .zig_test;
    }
};
items: std.ArrayList(Point) = .empty,

pub fn deinit(self: *Entries, a: A) void {
    self.items.deinit(a);
}
pub fn clear(self: *Entries) void {
    self.items.clearRetainingCapacity();
}
pub fn edited(self: *Entries, rows: @import("edit.zig").Rows) void {
    const rest = rows.splice(Point, &self.items, self.items.items.len);
    for (rest) |*point| {
        point.row = rows.shiftRow(point.row);
        if (point.len != 0) point.start = rows.shiftByte(point.start);
    }
    // A named CMake or Zig entry can span more than one line. Never
    // expose a name whose bytes were replaced on a later line.
    for (self.items.items[0 .. self.items.items.len - rest.len]) |*point| {
        if (point.start + point.len > rows.prefix_bytes) point.len = 0;
    }
}
pub fn at(self: Entries, row: usize) ?Point {
    var i: usize = 0;
    var end = self.items.items.len;
    while (i < end) {
        const mid = (i + end) / 2;
        const entry = self.items.items[mid];
        if (entry.row == row) return entry;
        if (entry.row < row) i = mid + 1 else end = mid;
    }
    return null;
}
fn append(self: *Entries, a: A, point: Point) !void {
    if (self.items.getLastOrNull()) |old| if (old.row == point.row) return;
    try self.items.append(a, point);
}

pub fn zig(self: *Entries, a: A, doc: *const Doc, tree: *const std.zig.Ast) !void {
    if (std.ascii.eqlIgnoreCase(doc.name(), "build.zig")) {
        var i: std.zig.Ast.TokenIndex = 1;
        while (i + 3 < tree.tokens.len) : (i += 1) {
            if (tree.tokenTag(i - 1) != .period or tree.tokenTag(i) != .identifier or
                !std.mem.eql(u8, tree.tokenSlice(i), "step") or tree.tokenTag(i + 1) != .l_paren or
                tree.tokenTag(i + 2) != .string_literal or tree.tokenTag(i + 3) != .comma) continue;
            const tok = tree.tokenSlice(i + 2);
            if (tok.len <= 2) continue;
            const name = tok[1 .. tok.len - 1];
            const testing = steps.looksLikeTest(name);
            if (!testing and !steps.looksLikeRun(name)) continue;
            try self.append(a, .{ .row = doc.rowAt(tree.tokenStart(i)), .kind = if (testing) .testcase else .program, .start = tree.tokenStart(i + 2) + 1, .len = name.len });
        }
        return;
    }
    for (tree.rootDecls()) |node| {
        const main = tree.nodeMainToken(node);
        switch (tree.nodeTag(node)) {
            .fn_decl => {
                if (main + 1 < tree.tokens.len and std.mem.eql(u8, tree.tokenSlice(main + 1), "main"))
                    try self.append(a, .{ .row = doc.rowAt(tree.tokenStart(main + 1)), .kind = .main });
            },
            .test_decl => {
                var point = Point{ .row = doc.rowAt(tree.tokenStart(main)), .kind = .zig_test };
                if (main + 1 < tree.tokens.len and tree.tokenTag(main + 1) == .string_literal) {
                    const token = tree.tokenSlice(main + 1);
                    if (token.len > 2 and std.mem.findScalar(u8, token, '\\') == null) {
                        point.start = tree.tokenStart(main + 1) + 1;
                        point.len = token.len - 2;
                    }
                }
                try self.append(a, point);
            },
            else => {},
        }
    }
}

pub fn native(self: *Entries, a: A, definitions: *const Marks) !void {
    for (definitions.entry_rows) |row| try self.append(a, .{ .row = row, .kind = .main });
}

pub fn cmake(self: *Entries, a: A, text: Str) !void {
    var reader = CMake{ .text = text };
    while (reader.next()) |d| {
        if (d.kind != .program and d.kind != .testcase) continue;
        try self.append(a, .{ .row = d.row, .kind = if (d.kind == .testcase) .testcase else .program, .start = @intFromPtr(d.name.ptr) - @intFromPtr(text.ptr), .len = d.name.len });
    }
}

test "editor entries use declarations and skip comments, prototypes, methods, calls and strings" {
    const t = std.testing;
    var z = try Doc.init(t.allocator, "app.zig",
        \\// pub fn main() void {}
        \\const T = struct { pub fn main() void {} };
        \\const fake = "test something";
        \\pub fn main() void {}
        \\test "named case" {}
        \\test {}
    );
    defer z.deinit();
    try z.index.update(&z);
    try t.expectEqual(3, z.index.entries.items.items.len);
    try t.expect(z.index.entries.at(3).?.kind == .main);
    try t.expectEqualStrings("named case", z.index.entries.at(4).?.name(z.text()));
    try t.expect(z.index.entries.at(5).?.testing());
    var c = try Doc.init(t.allocator, "file.cpp",
        \\int main(int, char **);
        \\class X { public: static void main() {} };
        \\// int main() {}
        \\int main(int argc, char **argv) {
        \\    return 0;
        \\}
    );
    defer c.deinit();
    try c.index.update(&c);
    try t.expectEqual(1, c.index.entries.items.items.len);
    try t.expect(c.index.entries.at(3).?.kind == .main);
    var b = try Doc.init(t.allocator, "CMakeLists.txt",
        \\project(hello)
        \\add_executable(${PROJECT_NAME} hello.cpp)
        \\add_library(hidden file.cpp)
        \\add_test(NAME "case 1" COMMAND hello)
    );
    defer b.deinit();
    try b.index.update(&b);
    try t.expectEqualStrings("hello", b.index.entries.at(1).?.name(b.text()));
    try t.expect(b.index.entries.at(2) == null);
    try t.expectEqualStrings("case 1", b.index.entries.at(3).?.name(b.text()));
}
