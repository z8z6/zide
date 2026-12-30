//! One reusable structural analyzer per workspace. Only the editor touches
//! live tabs. A worker receives owned UTF-8, row starts and lexical rows.
//! It cannot retain a pointer into the tab list, even across a close/undo.
const std = @import("std");
const Doc = @import("document.zig");
const Memory = @import("zide_ui").Memory;
const Io = std.Io;
const Analysis = @This();

pub const settle_ms = 60;
const release_ms = 5000;
const Result = anyerror!void;

worker: ?*Worker = null,
last_use: u64 = 0,

const Worker = struct {
    doc: Doc,
    future: ?Io.Future(Result) = null,
    done: std.atomic.Value(bool) = .init(false),

    fn init(a: std.mem.Allocator) !*Worker {
        const w = try Memory.select(a, .background).create(Worker);
        w.* = .{ .doc = .{ .allocator = a, .index = .{ .allocator = a }, .path = "" } };
        return w;
    }

    fn destroy(w: *Worker, io: Io) void {
        if (w.future) |*f| f.cancel(io) catch {};
        const a = Memory.select(w.doc.allocator, .background);
        w.doc.deinit();
        a.destroy(w);
    }

    fn capture(w: *Worker, src: *const Doc) !void {
        std.debug.assert(w.future == null);
        const copy = &w.doc;
        const a = copy.allocator;
        if (!std.mem.eql(u8, copy.path, src.path)) {
            const path = try a.dupe(u8, src.path);
            a.free(copy.path);
            copy.path = path;
        }
        copy.uid = src.uid;
        copy.revision = src.revision;
        copy.serial = src.serial;
        copy.tabs = src.tabs;
        try copy.content.ensureTotalCapacity(a, src.text().len + 1);
        copy.content.items.len = src.text().len;
        @memcpy(copy.content.items, src.text());
        copy.content.items.ptr[copy.content.items.len] = 0;
        try copy.starts.resize(a, src.lineCount());
        @memcpy(copy.starts.items, src.starts.items);
        const idx = &copy.index;
        idx.epoch = src.index.epoch;
        idx.lang = src.index.lang;
        idx.max_columns = src.index.max_columns;
        try idx.mini.resize(a, src.index.mini.items.len);
        @memcpy(idx.mini.items, src.index.mini.items);
        idx.imports.clearRetainingCapacity();
        if (idx.lang != .zig and idx.lang != .zon) try idx.imports.appendSlice(a, src.index.imports.items);
        idx.clearIssues();
        idx.folds.ranges.clearRetainingCapacity();
        idx.folds.spans.clearRetainingCapacity();
        w.done.store(false, .monotonic);
    }

    fn run(w: *Worker) Result {
        defer w.done.store(true, .release);
        const temporary = Memory.bindTemporary(w.doc.allocator);
        defer temporary.end();
        try w.doc.index.analyze(&w.doc);
    }

    fn publish(w: *Worker, tabs: []Doc) !bool {
        const snapshot = &w.doc;
        for (tabs) |*doc| {
            if (doc.uid != snapshot.uid) continue;
            if (!doc.index.pending or doc.index.epoch != snapshot.index.epoch or
                doc.index.revision != snapshot.revision or doc.revision != snapshot.revision or
                doc.tabs.size != snapshot.tabs.size or !std.mem.eql(u8, snapshot.path, doc.path)) return false;
            try doc.index.accept(&snapshot.index);
            return true;
        }
        return false;
    }
};

pub fn deinit(self: *Analysis, io: Io) void {
    if (self.worker) |w| w.destroy(io);
    self.* = .{};
}

fn select(tabs: []Doc, active: usize, now: u64) ?*Doc {
    var candidate: ?*Doc = null;
    for (tabs, 0..) |*doc, i| {
        if (!doc.index.pending) continue;
        const since = doc.index.pending_since orelse {
            doc.index.pending_since = now;
            continue;
        };
        if (now -| since < settle_ms) continue;
        if (i == active or candidate == null) candidate = doc;
    }
    return candidate;
}

pub fn poll(self: *Analysis, io: Io, tabs: []Doc, active: usize, now: u64) !bool {
    var changed = false;
    if (self.worker) |w| {
        if (w.future != null) {
            if (!w.done.load(.acquire)) return false;
            changed = try self.finish(io, tabs);
        }
    }
    const doc = select(tabs, active, now) orelse {
        if (self.worker != null and (tabs.len == 0 or now -| self.last_use >= release_ms)) self.deinit(io);
        return changed;
    };
    self.last_use = now;
    doc.index.pending_since = now;
    if (self.worker) |w| {
        if (!std.meta.eql(w.doc.allocator, doc.allocator)) self.deinit(io);
    }
    const w = self.worker orelse try Worker.init(doc.allocator);
    self.worker = w;
    try w.capture(doc);
    w.future = io.concurrent(Worker.run, .{w}) catch {
        // Some embedders provide single-threaded I/O.
        try doc.index.update(doc);
        return true;
    };
    return changed;
}

/// A blocking join for benchmarks and headless hosts. The editor polls the
/// completion flag before joining, so typing never waits on another revision.
pub fn finish(self: *Analysis, io: Io, tabs: []Doc) !bool {
    const w = self.worker orelse return false;
    if (w.future) |*f| {
        const result = f.await(io);
        w.future = null;
        try result;
        return w.publish(tabs);
    }
    return false;
}

const t = std.testing;

fn sample(path: []const u8, text: []const u8) !Doc {
    var bytes: std.ArrayList(u8) = .empty;
    defer bytes.deinit(t.allocator);
    try bytes.appendSlice(t.allocator, text);
    while (bytes.items.len < 9000) try bytes.appendSlice(t.allocator, "// padded row for incremental analysis\n");
    var doc = try Doc.init(t.allocator, path, bytes.items);
    errdefer doc.deinit();
    doc.uid = 42;
    doc.zig_preview.enabled = true;
    try doc.reflow(36);
    return doc;
}

fn sameAsFresh(doc: *Doc, width: usize) !void {
    var fresh = try Doc.init(t.allocator, doc.path, doc.text());
    defer fresh.deinit();
    fresh.tabs = doc.tabs;
    fresh.zig_preview.enabled = doc.zig_preview.enabled;
    try fresh.reflow(width);
    try doc.reflow(width);
    const actual = &doc.index;
    const expected = &fresh.index;
    try t.expectEqual(doc.revision, actual.revision.?);
    try t.expectEqual(expected.max_columns, actual.max_columns);
    try t.expectEqualDeep(expected.mini.items, actual.mini.items);
    try t.expectEqualDeep(expected.symbols.items, actual.symbols.items);
    if (!actual.pending or actual.lang != .zig) try t.expectEqualDeep(expected.imports.items, actual.imports.items);
    if (actual.pending) return;
    try t.expectEqualDeep(expected.folds.ranges.items, actual.folds.ranges.items);
    try t.expectEqualDeep(expected.zig_notes.lines.items, actual.zig_notes.lines.items);
    try t.expectEqualDeep(expected.definitions.items, actual.definitions.items);
    try t.expectEqualDeep(expected.entries.items.items, actual.entries.items.items);
    try t.expectEqualDeep(fresh.wrapping.breaks.items, doc.wrapping.breaks.items);
    try t.expectEqual(expected.issues.items.len, actual.issues.items.len);
    for (expected.issues.items, 0..) |issue, i| {
        try t.expectEqual(issue.row, actual.issues.items[i].row);
        try t.expectEqual(issue.col, actual.issues.items[i].col);
        try t.expectEqualStrings(expected.issueMessage(i), actual.issueMessage(i));
    }
}

test "incremental analysis converges at a stable lexer and declaration boundary" {
    var doc = try sample("example.cpp",
        \\#include "a.h"
        \\int kept();
        \\int hide();
        \\int hidden(); */
        \\int after();
        \\#include <b>
        \\
    );
    defer doc.deinit();
    const pos = doc.startOf(2);
    try doc.replace(.{ .start = pos, .end = pos }, "/* ", null);
    try sameAsFresh(&doc, 36);
    try t.expectEqual(2, doc.index.scanned_rows);
    try t.expect(doc.index.pending);
    try t.expect(doc.index.definitions.at(2) == null);
    try t.expectEqualStrings("after", doc.index.definitions.at(4).?.name);
    try doc.undo(false);
    try sameAsFresh(&doc, 36);
    try t.expectEqual(2, doc.index.scanned_rows);
    try doc.index.update(&doc);
    try sameAsFresh(&doc, 36);
    try doc.replace(.{ .start = 0, .end = 0 }, "// 中文\n", null);
    try doc.replace(.{ .start = doc.startOf(2), .end = doc.endOf(3) }, "int replaced();", null);
    try sameAsFresh(&doc, 36);
    try t.expectEqual(3, doc.index.scanned_rows);
    try doc.index.update(&doc);
    try sameAsFresh(&doc, 36);
    try doc.undo(false);
    try doc.undo(false);
    try doc.undo(true);
    try sameAsFresh(&doc, 36);
    try doc.index.update(&doc);
    try sameAsFresh(&doc, 36);
}

test "an older job cannot publish after a same-revision undo or a tab replacement" {
    var doc = try sample("example.zig", "const T = @TypeOf(true);\nfn main() void {\n   return;\n}\n");
    defer doc.deinit();
    var jobs: Analysis = .{};
    defer jobs.deinit(t.io);
    const tabs = (&doc)[0..1];
    try doc.insert("// hello\n");
    try doc.reflow(36);
    try t.expectEqual(1, doc.index.scanned_rows);
    try t.expectEqualStrings("T", doc.text()[doc.index.zig_notes.lines.items[1].start..doc.index.zig_notes.lines.items[1].end]);
    try t.expect(!try jobs.poll(t.io, tabs, 0, 0));
    try t.expect(!try jobs.poll(t.io, tabs, 0, settle_ms - 1));
    try t.expect(jobs.worker == null);
    try t.expect(!try jobs.poll(t.io, tabs, 0, settle_ms));
    const previous = doc.revision;
    try doc.insert("x");
    try doc.undo(false);
    try doc.reflow(36);
    try t.expectEqual(previous, doc.revision);
    try t.expect(!try jobs.finish(t.io, tabs));
    try t.expect(doc.index.pending);
    _ = try jobs.poll(t.io, tabs, 0, 100);
    _ = try jobs.poll(t.io, tabs, 0, 200);
    doc.uid += 1;
    try t.expect(!try jobs.finish(t.io, tabs));
    _ = try jobs.poll(t.io, tabs, 0, 300);
    try t.expect(try jobs.finish(t.io, tabs));
    try t.expect(!doc.index.pending);
    try sameAsFresh(&doc, 36);
    _ = try jobs.poll(t.io, tabs, 0, 300 + release_ms);
    try t.expect(jobs.worker == null);
    try doc.insert("const bad = ;\n");
    try doc.reflow(36);
    _ = try jobs.poll(t.io, tabs, 0, 6000);
    _ = try jobs.poll(t.io, tabs, 0, 6100);
    try t.expect(!try jobs.finish(t.io, &.{}));
}

test "worker joins preserve manual folds and more recent server diagnostics" {
    var doc = try sample("example.cpp", "int main() {\n  f();\n  return 0;\n}\n");
    defer doc.deinit();
    var jobs: Analysis = .{};
    defer jobs.deinit(t.io);
    const tabs = (&doc)[0..1];
    try doc.insert("// note\n");
    try doc.reflow(36);
    _ = try jobs.poll(t.io, tabs, 0, 100);
    _ = try jobs.poll(t.io, tabs, 0, 180);
    try doc.index.folds.selection(doc.allocator, 2, 3);
    try doc.index.addIssue(.{ .row = 2, .col = 0 }, "server diagnostic");
    doc.index.diagnostics_ready = true;
    try t.expect(try jobs.finish(t.io, tabs));
    try t.expect(doc.index.folds.hidden(3));
    try t.expect(doc.index.folds.at(2).?.manual);
    try t.expect(doc.index.entries.at(1) != null);
    try t.expectEqualStrings("server diagnostic", doc.index.issueMessage(0));
    try t.expect(doc.index.diagnostics_ready);
}

test "convergence respects raw string delimiters, heredocs and multiline imports" {
    for ([_]struct { path: []const u8, text: []const u8, change: []const u8, replace: []const u8 }{
        .{ .path = "test.cpp", .text = "int a;\nauto s = R\"x(\nclass Name {};\n)x\";\nint foo();\n)y\";\n", .change = "x(", .replace = "y(" },
        .{ .path = "test.sh", .text = "echo a\ncat <<EOF\ncmd\nEOF\nnext() { echo b; }\nEND\n", .change = "EOF", .replace = "END" },
        .{ .path = "test.ts", .text = "import {\n type A,\n Foo\n} from 'lib';\nconst x = 2;\n", .change = "import", .replace = "other" },
        .{ .path = "test.go", .text = "import (\n \"fmt\"\n \"io\"\n)\nfunc main() {}\n", .change = "import", .replace = "other" },
        .{ .path = "test.py", .text = "class C:\n    s = '''abc\n    def hidden():\n    '''\n    def ok(): pass\n", .change = "'''abc", .replace = "0" },
        .{ .path = "test.yaml", .text = "key: |\n  yes\nentry: 3\n", .change = "|", .replace = "false" },
        .{ .path = "test.csv", .text = "name,description\na,1\nb,2\n", .change = "name", .replace = "label" },
    }) |data| {
        var doc = try sample(data.path, data.text);
        defer doc.deinit();
        try doc.insert("\n\n");
        try sameAsFresh(&doc, 36);
        const start = std.mem.find(u8, doc.text(), data.change).?;
        try doc.replace(.{ .start = start, .end = start + data.change.len }, data.replace, null);
        try sameAsFresh(&doc, 36);
        try doc.index.update(&doc);
        try sameAsFresh(&doc, 36);
        try doc.undo(false);
        try doc.undo(false);
        try sameAsFresh(&doc, 36);
        try doc.index.update(&doc);
        try sameAsFresh(&doc, 36);
    }
}

test "incremental rows and soft breaks match a fresh scan across edit bursts" {
    const text = "int f(int a, int b);\n\t\t// text 偏移\nvoid test() {\n    f(32, 58); /* hi */\n}\n#include <abc.h>\n";
    const inserts = [_][]const u8{ "", "x", "\t", "/*", "*/", "//", "\n", "\n\n", " \"word\"", "中文", "long_long_value", "class T {};\n", "();\n" };
    var doc = try Doc.init(t.allocator, "example.cpp", text);
    defer doc.deinit();
    var seed: u32 = 0x9293;
    for (0..120) |step| {
        for (0..1 + (step % 3)) |_| {
            seed = seed *% 1664525 +% 1013904223;
            var start: usize = seed % (doc.text().len + 1);
            while (start > 0 and start < doc.text().len and doc.text()[start] & 0xc0 == 0x80) start -= 1;
            var end = @min(doc.text().len, start + (seed >> 16) % 9);
            while (end < doc.text().len and doc.text()[end] & 0xc0 == 0x80) end += 1;
            try doc.replace(.{ .start = start, .end = end }, inserts[(seed >> 8) % inserts.len], null);
        }
        if (step % 5 == 0) try doc.undo(false);
        if (step % 10 == 0) try doc.undo(true);
        if (step % 23 == 0) doc.setIndent(if (doc.tabs.size == 2) 4 else 2, true);
        try sameAsFresh(&doc, if (step % 16 == 0) 23 else 9);
    }
}

test "incremental results are abandoned on save-as and indentation changes" {
    var doc = try sample("test.cpp", "\tint a;\n\tint f();\n");
    defer doc.deinit();
    try doc.insert("x");
    try doc.reflow(36);
    try t.expect(doc.index.pending);
    doc.setIndent(4, true);
    try sameAsFresh(&doc, 36);
    try t.expect(!doc.index.pending);
    try doc.insert("y");
    const name = try t.allocator.dupe(u8, "example.py");
    const bytes = try t.allocator.dupe(u8, doc.text());
    doc.commitSave(name, bytes, doc.revision);
    try sameAsFresh(&doc, 36);
    try t.expectEqual(.python, doc.index.lang);
}
