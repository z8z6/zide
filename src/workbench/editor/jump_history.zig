//! One history per editor view. A step saves both ends of an explicit code
//! jump. Moving the caret, switching tabs or replaying a step adds nothing.
const std = @import("std");
const Doc = @import("../../editor/document.zig");
const Workspace = @import("../../editor/workspace.zig");
const Allocator = std.mem.Allocator;
const History = @This();
const limit = 128;

pub const Point = struct {
    uid: u64,
    revision: u64,
    caret: Doc.Caret,
    row: usize,
    byte_column: usize,
    // An open document is identified by uid even after Save As or a tab
    // reorder. Only a closed file needs an owned copy of its last path.
    path: ?[]const u8 = null,

    pub fn capture(doc: *const Doc) ?Point {
        if (doc.start_page) return null;
        return at(doc, doc.caret);
    }

    fn at(doc: *const Doc, caret: Doc.Caret) Point {
        const row = doc.rowAt(caret.pos);
        return .{
            .uid = doc.uid,
            .revision = doc.revision,
            .caret = caret,
            .row = row,
            .byte_column = caret.pos - doc.startOf(row),
        };
    }

    fn resolve(self: Point, doc: *const Doc) Doc.Caret {
        if (self.uid == doc.uid) {
            if (doc.offsetFrom(self.revision, self.caret.pos)) |pos| {
                const anchor = if (self.caret.selected()) doc.offsetFrom(self.revision, self.caret.anchor) orelse pos else pos;
                return .{ .pos = pos, .anchor = anchor, .trailing = self.caret.trailing };
            }
        }
        // Reopened files can be shorter, or contain different UTF-8 text.
        const row = @min(self.row, doc.lineCount() - 1);
        var pos = @min(doc.startOf(row) + self.byte_column, doc.endOf(row));
        while (pos > doc.startOf(row) and pos < doc.text().len and doc.text()[pos] & 0xc0 == 0x80) pos -= 1;
        return .{ .pos = pos, .anchor = pos };
    }

    pub fn isCurrent(self: Point, doc: *const Doc) bool {
        return self.uid == doc.uid and self.resolve(doc).pos == doc.caret.pos;
    }

    pub fn restore(self: Point, doc: *Doc) void {
        const caret = self.resolve(doc);
        doc.jump(caret.pos);
        if (caret.selected()) {
            doc.index.folds.reveal(doc.rowAt(caret.anchor));
            doc.caret.anchor = caret.anchor;
        }
        doc.caret.trailing = caret.trailing;
    }

    fn deinit(self: Point, a: Allocator) void {
        if (self.path) |path| a.free(path);
    }
};

const Step = struct {
    from: Point,
    to: Point,

    fn deinit(self: Step, a: Allocator) void {
        self.from.deinit(a);
        self.to.deinit(a);
    }
};

steps: std.ArrayList(Step) = .empty,
cursor: usize = 0,
/// A remote reopen is committed only after its own reply arrives.
pending: ?u64 = null,

pub fn deinit(self: *History, a: Allocator) void {
    for (self.steps.items) |step| step.deinit(a);
    self.steps.deinit(a);
    self.* = .{};
}

pub fn record(self: *History, a: Allocator, origin: ?Point, doc: *const Doc) !void {
    const from = origin orelse return;
    const to = Point.capture(doc) orelse return;
    if (from.isCurrent(doc)) return;
    if (self.cursor < limit) try self.steps.ensureTotalCapacity(a, self.cursor + 1);
    self.pending = null;
    for (self.steps.items[self.cursor..]) |stale| stale.deinit(a);
    self.steps.shrinkRetainingCapacity(self.cursor);
    if (self.cursor == limit) self.steps.orderedRemove(0).deinit(a);
    self.steps.appendAssumeCapacity(.{ .from = from, .to = to });
    self.cursor = self.steps.items.len;
}

pub fn target(self: *const History, forward: bool) ?Point {
    if (forward) return if (self.cursor < self.steps.items.len) self.steps.items[self.cursor].to else null;
    return if (self.cursor != 0) self.steps.items[self.cursor - 1].from else null;
}

pub fn advance(self: *History, forward: bool) void {
    self.pending = null;
    if (forward) self.cursor += 1 else self.cursor -= 1;
}

/// A permanently unavailable target should not block earlier jumps.
/// Transient errors such as an offline connection leave the cursor intact.
pub fn unavailable(err: anyerror) bool {
    return switch (err) {
        error.FileNotFound, error.NotDir, error.IsDir, error.FileTooLarge, error.StreamTooLong, error.NotUtf8Text, error.UnsupportedFileFormat => true,
        else => false,
    };
}

pub fn closing(self: *History, a: Allocator, doc: *const Doc) !void {
    if (doc.untitled) return;
    for (self.steps.items) |*step| {
        for ([_]*Point{ &step.from, &step.to }) |point| {
            if (point.uid != doc.uid or point.path != null) continue;
            point.* = Point.at(doc, point.resolve(doc));
            point.path = try a.dupe(u8, doc.path);
        }
    }
}

pub fn opened(self: *History, ws: *Workspace) void {
    const doc = ws.doc();
    if (doc.untitled) return;
    for (self.steps.items) |*step| {
        for ([_]*Point{ &step.from, &step.to }) |point| {
            const path = point.path orelse continue;
            if (!ws.folders.equal(path, doc.path)) continue;
            point.* = Point.at(doc, point.resolve(doc));
            ws.allocator.free(path);
        }
    }
}

test "only explicit jumps are recorded, replaying either endpoint preserves the timeline" {
    const t = std.testing;
    var doc = try Doc.init(t.allocator, "source.zig", "abc\ndef\nghi\njkl");
    defer doc.deinit();
    var history: History = .{};
    defer history.deinit(t.allocator);
    doc.uid = 1;
    doc.select(1, 3);
    const start = Point.capture(&doc);
    doc.jump(5);
    try history.record(t.allocator, start, &doc);
    doc.move(7, false);
    const second = Point.capture(&doc);
    doc.jump(12);
    try history.record(t.allocator, second, &doc);
    doc.move(10, false);
    try t.expectEqual(2, history.cursor);

    history.target(false).?.restore(&doc);
    history.advance(false);
    try t.expectEqual(7, doc.caret.pos);
    history.target(false).?.restore(&doc);
    history.advance(false);
    try t.expectEqualStrings("bc", doc.selection());
    try t.expect(doc.center_on_jump and history.target(false) == null);
    history.target(true).?.restore(&doc);
    history.advance(true);
    try t.expectEqual(5, doc.caret.pos);
    try t.expect(!doc.caret.selected());
    // A no-op must not erase the forward path.
    try history.record(t.allocator, Point.capture(&doc), &doc);
    try t.expectEqual(12, history.target(true).?.caret.pos);
    const branch = Point.capture(&doc);
    doc.jump(9);
    try history.record(t.allocator, branch, &doc);
    try t.expect(history.target(true) == null);
    try t.expectEqual(2, history.steps.items.len);
    try t.expectEqual(5, history.target(false).?.caret.pos);
    try t.expectEqual(0, doc.history_pos);
    try t.expect(!doc.dirty());
}

test "positions follow UTF-8 edits, undo and redo without adding edits" {
    const t = std.testing;
    var doc = try Doc.init(t.allocator, "source.zig", "a\nconst 速度 = 33;\n");
    defer doc.deinit();
    doc.uid = 11;
    const name = std.mem.find(u8, doc.text(), "速度").?;
    doc.select(name, name + "速度".len);
    const before = Point.capture(&doc).?;
    doc.move(0, false);
    try doc.insert("// 测试\n");
    try doc.insert("// new\n");
    const shifted = std.mem.find(u8, doc.text(), "速度").?;
    before.restore(&doc);
    try t.expectEqual(shifted, doc.caret.anchor);
    try t.expectEqualStrings("速度", doc.selection());
    const after = Point.capture(&doc).?;
    try doc.undo(false);
    try doc.undo(false);
    after.restore(&doc);
    try t.expectEqual(name, doc.caret.anchor);
    try t.expectEqualStrings("速度", doc.selection());
    try t.expectEqual(0, doc.history_pos);
    try doc.undo(true);
    try doc.undo(true);
    before.restore(&doc);
    try t.expectEqual(shifted, doc.caret.anchor);
    try t.expectEqual(2, doc.history_pos);
    try doc.undo(false);
    try doc.insert("different branch\n");
    try t.expect(doc.offsetFrom(after.revision, after.caret.pos) == null);
    after.restore(&doc);
    try t.expect(std.unicode.utf8ValidateSlice(doc.text()[0..doc.caret.pos]));
}

test "closed files are rebound by path, scratch buffers never by name" {
    const t = std.testing;
    var ws: Workspace = .{ .allocator = t.allocator, .io = t.io };
    defer ws.deinit();
    var history: History = .{};
    defer history.deinit(t.allocator);
    try ws.adopt(try Doc.init(t.allocator, "a.zig", "before\nxyz"));
    ws.doc().move(9, false);
    const start = Point.capture(ws.doc());
    try ws.newDraft(.zig);
    try ws.doc().insert("draft");
    const scratch = ws.doc().uid;
    try history.record(t.allocator, start, ws.doc());
    try history.closing(t.allocator, &ws.tabs.items[0]);
    try ws.close(0);
    try t.expectEqual(scratch, ws.doc().uid);
    try t.expectEqualStrings("a.zig", history.target(false).?.path.?);
    try ws.adopt(try Doc.init(t.allocator, "a.zig", "x\n中"));
    history.opened(&ws);
    const rebound = history.target(false).?;
    try t.expectEqual(ws.doc().uid, rebound.uid);
    try t.expect(rebound.path == null);
    rebound.restore(ws.doc());
    try t.expectEqual(2, ws.doc().caret.pos);
    history.advance(false);
    try history.closing(t.allocator, &ws.tabs.items[0]);
    try ws.close(0);
    try t.expect(history.target(true).?.path == null);
    try t.expect(ws.findUid(scratch) == null);
    try ws.close(0);
    try t.expect(Point.capture(ws.doc()) == null);
}

test "history is bounded and frees closed paths on pruning and branching" {
    const t = std.testing;
    var doc = try Doc.init(t.allocator, "source.zig", "one\ntwo");
    defer doc.deinit();
    var history: History = .{};
    defer history.deinit(t.allocator);
    for (0..limit + 4) |i| {
        doc.uid = i + 1;
        doc.move(0, false);
        const before = Point.capture(&doc);
        doc.jump(4);
        try history.record(t.allocator, before, &doc);
        try history.closing(t.allocator, &doc);
    }
    try t.expectEqual(limit, history.cursor);
    try t.expectEqual(5, history.steps.items[0].from.uid);
    for (0..limit) |_| history.advance(false);
    try t.expect(history.target(false) == null);
    history.pending = 42;
    doc.uid += 1;
    const from = Point.capture(&doc);
    doc.jump(0);
    try history.record(t.allocator, from, &doc);
    try t.expect(history.pending == null and history.target(true) == null);
    try t.expectEqual(1, history.steps.items.len);
}

test "late remote navigation, canceled replies and transient failures do not advance history" {
    const t = std.testing;
    var doc = try Doc.init(t.allocator, "/work/a.zig", "abc\ndef");
    defer doc.deinit();
    doc.uid = 3;
    var request = Workspace.Remote.Open{
        .path = "b.zig",
        .location = .{ .replay = .{ .ticket = 7, .forward = false } },
        .origin = .{ .uid = 3, .revision = 0, .offset = 0 },
    };
    try t.expect(request.matches(&doc, 7));
    try t.expect(!request.matches(&doc, null));
    try t.expect(!request.matches(&doc, 8));
    doc.move(4, false);
    try t.expect(!request.matches(&doc, 7));
    request.location = .{ .match = .{ .row = 1, .col = 0 } };
    try t.expect(!request.matches(&doc, null));
    request.location = .start;
    try t.expect(request.matches(&doc, null));
    try doc.insert("x");
    try t.expect(!request.matches(&doc, null));
    try doc.undo(false);
    doc.uid = 4;
    try t.expect(!request.matches(&doc, null));
    try t.expect(unavailable(error.FileNotFound) and unavailable(error.NotUtf8Text));
    try t.expect(!unavailable(error.RemoteOffline) and !unavailable(error.TooManyTabs));
}
