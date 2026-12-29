//! A stable snapshot of the active document only. The editor owns syntax
//! and LSP analysis. The panel never opens files or starts language servers.
const std = @import("std");
const Doc = @import("document.zig");
const Problem = @import("problem.zig");
const Workspace = @import("workspace.zig");
const Build = @import("build_job.zig");
const Model = @This();
const A = std.mem.Allocator;

const Stamp = struct {
    uid: u64,
    revision: u64,
    generation: u64,
    dirty: bool,
    valid: bool,
    len: usize,

    fn of(doc: *const Doc) Stamp {
        return .{
            .uid = doc.uid,
            .revision = doc.revision,
            .generation = doc.index.issue_generation,
            .dirty = doc.dirty(),
            .valid = doc.index.revision == doc.revision,
            .len = doc.index.issues.items.len,
        };
    }
};

stamp: ?Stamp = null,
build_generation: u64 = 0,
generation: u64 = 0,
view: std.heap.ArenaAllocator.State = .{},
items: []const Problem = &.{},

pub fn deinit(self: *Model, a: A) void {
    var arena = self.view.promote(a);
    arena.deinit();
}

pub fn current(self: *const Model, doc: *const Doc) bool {
    return self.stamp != null and std.meta.eql(self.stamp.?, Stamp.of(doc));
}

pub fn at(self: *const Model, doc: *const Doc, index: usize) ?Problem {
    if (!self.current(doc) or index >= self.items.len) return null;
    return self.items[index];
}

fn before(_: void, left: Problem, right: Problem) bool {
    if (left.row != right.row) return left.row < right.row;
    if (left.col != right.col) return left.col < right.col;
    if (left.severity != right.severity) return @backingInt(left.severity) < @backingInt(right.severity);
    return std.mem.lessThan(u8, left.message, right.message);
}

fn collect(a: A, ws: *Workspace, build: *const Build) ![]const Problem {
    const doc = ws.doc();
    if (doc.start_page or !doc.isText()) return &.{};
    const count = if (doc.index.revision == doc.revision) doc.index.issues.items.len else 0;
    const use_build = !doc.untitled and !doc.dirty() and build.diagnostics.links.items.len != 0;
    if (count == 0 and !use_build) return &.{};

    // Keep messages alive until the next layout, even if a language reply
    // replaces the index or a build clears the output between input events.
    const path = try a.dupe(u8, doc.path);
    var rows: std.ArrayList(Problem) = .empty;
    try rows.ensureTotalCapacity(a, count);
    for (0..count) |i| {
        var item = Problem.fromIndex(doc, i);
        item.path = path;
        item.message = try a.dupe(u8, item.message);
        rows.appendAssumeCapacity(item);
    }
    if (use_build) for (build.diagnostics.links.items) |link| {
        if (!link.current or !ws.folders.equal(link.issue.path, path)) continue;
        var item = link.issue;
        item.path = path;
        var message: std.ArrayList(u8) = .empty;
        try message.appendSlice(a, item.message);
        for (build.lines.items[link.line + 1 .. link.end]) |row| {
            try message.append(a, '\n');
            try message.appendSlice(a, row);
        }
        item.message = message.items;
        try rows.append(a, item);
    };
    std.mem.sort(Problem, rows.items, {}, before);
    var n: usize = 0;
    for (rows.items) |item| {
        if (n > 0 and !before({}, rows.items[n - 1], item)) continue;
        rows.items[n] = item;
        n += 1;
    }
    return rows.items[0..n];
}

pub fn sync(self: *Model, ws: *Workspace, build: *const Build) !void {
    const generation = build.diagnostics.generation;
    if (self.build_generation == generation and self.current(ws.doc())) return;
    var arena = std.heap.ArenaAllocator.init(ws.allocator);
    errdefer arena.deinit();
    const items = try collect(arena.allocator(), ws, build);
    self.deinit(ws.allocator);
    self.view = arena.state;
    self.items = items;
    self.build_generation = generation;
    self.stamp = Stamp.of(ws.doc());
    self.generation +%= 1;
}

test "switching same-named tabs invalidates old actions and isolates syntax and compiler issues" {
    const t = std.testing;
    const a = t.allocator;
    var ws = Workspace{ .allocator = a, .io = t.io, .folders = .{ .paths = &.{"E:/workspace"} } };
    defer ws.deinit();
    var model = Model{};
    defer model.deinit(a);
    var build = Build{ .allocator = a, .io = t.io };
    defer build.deinit();
    build.diagnostics.cwd = try a.dupe(u8, "E:/workspace");
    try build.log("two/main.zig:1:3: error: only in second file");
    try ws.adopt(try Doc.init(a, "E:/workspace/one/main.zig", "const a = ;\n"));
    try ws.update();
    try model.sync(&ws, &build);
    try t.expect(model.items.len > 0);
    for (model.items) |item| try t.expectEqual(ws.doc().uid, item.uid.?);
    const first = ws.doc().uid;
    try ws.adopt(try Doc.init(a, "E:/workspace/two/main.zig", "const b = 1;\n"));
    try ws.update();
    try t.expect(model.at(ws.doc(), 0) == null);
    try model.sync(&ws, &build);
    try t.expectEqual(1, model.items.len);
    try t.expectEqualStrings("error: only in second file", model.items[0].message);
    const generation = model.generation;
    ws.tabs.items[0].index.clearIssues();
    try ws.tabs.items[0].index.addIssue(.{ .row = 0, .col = 6 }, "first file\nonly");
    try model.sync(&ws, &build);
    try t.expectEqual(generation, model.generation);
    try ws.doc().insert("// ");
    try ws.update();
    try model.sync(&ws, &build);
    try t.expectEqual(0, model.items.len);
    ws.activate(0);
    try model.sync(&ws, &build);
    try t.expectEqual(1, model.items.len);
    try t.expectEqual(first, model.items[0].uid.?);
    try t.expectEqualStrings("first file\nonly", model.items[0].message);
}

test "compiler reports and excerpts follow their project file, save and output clear" {
    const t = std.testing;
    const a = t.allocator;
    var ws = Workspace{ .allocator = a, .io = t.io, .folders = .{ .paths = &.{"E:/workspace"} } };
    defer ws.deinit();
    try ws.adopt(try Doc.init(a, "E:/workspace/src/main.zig", "const a = 0;\n"));
    var model = Model{};
    defer model.deinit(a);
    var build = Build{ .allocator = a, .io = t.io };
    defer build.deinit();
    build.diagnostics.cwd = try a.dupe(u8, "E:/workspace");
    try build.log("src/main.zig:1:7: error: unused variable");
    try build.log("    const a = 0;");
    try build.log("          ^");
    try build.log("../other/foo.cpp:2:4: warning: outside the project");
    try model.sync(&ws, &build);
    try t.expectEqual(1, model.items.len);
    try t.expectEqualStrings("error: unused variable\n    const a = 0;\n          ^", model.items[0].message);
    try t.expectEqual(6, build.diagnostics.at(&ws, 2).?.col);
    try t.expect(build.diagnostics.at(&ws, 3) == null);
    build.diagnostics.invalidate(&ws, ws.doc().path);
    try model.sync(&ws, &build);
    try t.expectEqual(0, model.items.len);
    try build.log("src/main.zig(1,9): error C1000: test");
    try model.sync(&ws, &build);
    try t.expectEqual(8, model.items[0].col);
    build.clear();
    try model.sync(&ws, &build);
    try t.expectEqual(0, model.items.len);
}
