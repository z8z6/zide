//! A three-way merge session. Shared scroll, fixed input columns and an
//! editable result. No writes or Git operations occur while editing.
const std = @import("std");
const ui = @import("../../controls.zig");
const columns = @import("../../../columns.zig");
const win = @import("win");
const api = win.api;
const model = @import("model.zig");
const Allocator = std.mem.Allocator;
const Arena = std.heap.ArenaAllocator;
const Merge = @This();
pub const Document = model.Document;
pub const Inputs = model.Inputs;
pub const Decision = model.Decision;
pub const Operation = model.Operation;
pub const Side = model.Side;
pub const limit = model.limit;
pub const row_height = 21;
pub const font_size = 12.5;
pub const Action = union(enum) {
    back,
    reload,
    previous_file,
    next_file,
    previous,
    next,
    editor,
    focus: usize,
    accept: struct { index: usize, choice: Decision },
    undo,
    redo,
    scroll_left,
    scroll_right,
    apply,
    cancel,
    confirm,
};
pub const Command = enum { back, reload, previous_file, next_file };
const Cursor = struct { block: usize = 0, pos: usize = 0, anchor: usize = 0 };
const Entry = struct {
    index: usize,
    value: model.Lines,
    decision: Decision,
    storage: ?Arena,
    cursor: Cursor,

    fn deinit(entry: *Entry) void {
        if (entry.storage) |*a| a.deinit();
    }
    fn swap(entry: *Entry, self: *Merge) void {
        const b = &self.doc.blocks[entry.index];
        std.mem.swap(model.Lines, &b.result, &entry.value);
        std.mem.swap(Decision, &b.decision, &entry.decision);
        std.mem.swap(?Arena, &self.storage[entry.index], &entry.storage);
        std.mem.swap(Cursor, &self.cursor, &entry.cursor);
    }
};

doc: Document,
allocator: Allocator,
storage: []?Arena,
history: std.ArrayList(Entry) = .empty,
applied: usize = 0,
edited: bool = false,
cursor: Cursor = .{},
active: usize = 0,
first: usize = 0,
column: usize = 0,
page: usize = 0,
width: usize = 0,
max_column: usize = 0,
result_box: ui.Rect = .{},
viewport: ui.Rect = .{},
gutter: f32 = 0,
cell: f32 = 7,
reveal: bool = true,
dragging: bool = false,
issue: ?anyerror = null,
confirming: ?Command = null,

/// Snapshot-allocated, read-only versions stay alive until deinit. Editable
/// revisions use a separate bounded history so typing never grows the snapshot.
pub fn init(arena: Allocator, allocator: Allocator, inputs: Inputs) !Merge {
    const doc = try Document.init(arena, inputs);
    const storage = try arena.alloc(?Arena, doc.blocks.len);
    @memset(storage, null);
    var self = Merge{ .doc = doc, .allocator = allocator, .storage = storage };
    self.visit(0);
    self.measure();
    return self;
}
pub fn deinit(self: *Merge) void {
    for (self.history.items) |*item| item.deinit();
    self.history.deinit(self.allocator);
    for (self.storage) |*entry| if (entry.*) |*memory| memory.deinit();
    self.* = undefined;
}
fn measure(self: *Merge) void {
    self.max_column = 0;
    for (self.doc.blocks) |*b| {
        for ([_]model.Lines{ b.left, b.right, b.result }) |text| {
            for (0..text.starts.len) |row| self.max_column = @max(self.max_column, columns.width(text.line(row), 0));
        }
    }
}
pub fn visit(self: *Merge, index: usize) void {
    var i = index;
    for (self.doc.blocks) |_| {
        if (self.doc.blocks[i].number != 0) break;
        i = (i + 1) % self.doc.blocks.len;
    }
    self.active = i;
    self.cursor = .{ .block = i };
    self.reveal = true;
    self.column = 0;
}
pub fn advance(self: *Merge, forward: bool, unresolved_only: bool) void {
    var i = self.active;
    const len = self.doc.blocks.len;
    for (0..len) |_| {
        i = if (forward) (i + 1) % len else (i + len - 1) % len;
        const b = &self.doc.blocks[i];
        if (b.number != 0 and (!unresolved_only or b.decision == .pending)) return self.visit(i);
    }
}
pub fn canApply(self: *const Merge) bool {
    if (self.doc.pending != 0) return false;
    for (self.doc.blocks) |b| if (b.result.markers) return false;
    return true;
}
pub fn encode(self: *const Merge, a: Allocator) ![]const u8 {
    return self.doc.encode(a);
}

fn trimHistory(self: *Merge) void {
    var bytes: usize = 0;
    for (self.history.items) |*entry| {
        if (entry.storage != null) bytes += entry.value.text.len + entry.value.starts.len * @sizeOf(u32);
    }
    while (self.history.items.len > 128 or bytes > 16 * 1024 * 1024) {
        var old = self.history.orderedRemove(0);
        if (old.storage != null) bytes -= old.value.text.len + old.value.starts.len * @sizeOf(u32);
        old.deinit();
        self.applied -= 1;
    }
}
fn record(self: *Merge, index: usize, choice: Decision, parts: []const []const u8, caret: usize) !void {
    const b = &self.doc.blocks[index];
    var size: usize = self.doc.bytes - b.result.text.len;
    for (parts) |p| size +|= p.len;
    if (size > limit) return error.MergeTooLarge;
    var memory = Arena.init(self.allocator);
    errdefer memory.deinit();
    const a = memory.allocator();
    const text = try std.mem.concat(a, u8, parts);
    try model.validate(text);
    const lines = try model.Lines.init(a, text);
    if (b.decision == choice and std.mem.eql(u8, b.result.text, text)) {
        memory.deinit();
        return;
    }
    try self.history.ensureUnusedCapacity(self.allocator, 1);
    while (self.history.items.len > self.applied) {
        var dropped = self.history.pop().?;
        dropped.deinit();
    }
    self.history.appendAssumeCapacity(.{
        .index = index,
        .value = b.result,
        .decision = b.decision,
        .storage = self.storage[index],
        .cursor = self.cursor,
    });
    self.applied += 1;
    self.storage[index] = memory;
    self.trimHistory();
    b.result = lines;
    b.decision = choice;
    self.cursor = .{ .block = index, .pos = caret, .anchor = caret };
    if (b.number != 0) self.active = index;
    self.issue = null;
    self.edited = true;
    self.doc.layout();
    for (0..lines.starts.len) |i| self.max_column = @max(self.max_column, columns.width(lines.line(i), 0));
    self.ensureCaret();
}

pub fn undo(self: *Merge, redo: bool) void {
    if (redo) {
        if (self.applied == self.history.items.len) return;
        self.applied += 1;
    } else if (self.applied == 0) return;
    const entry = &self.history.items[self.applied - 1];
    entry.swap(self);
    if (!redo) self.applied -= 1;
    self.doc.layout();
    self.issue = null;
    if (self.doc.blocks[entry.index].number != 0) self.active = entry.index;
    self.ensureCaret();
}

pub fn accept(self: *Merge, index: usize, choice: Decision) !void {
    if (index >= self.doc.blocks.len) return;
    const b = &self.doc.blocks[index];
    if (b.number == 0) return;
    switch (choice) {
        .left => try self.record(index, .left, &.{b.left.text}, 0),
        .right => try self.record(index, .right, &.{b.right.text}, 0),
        .both => {
            const join = b.left.text.len != 0 and b.right.text.len != 0 and !std.mem.endsWith(u8, b.left.text, "\n");
            try self.record(index, .both, &.{ b.left.text, if (join) "\n" else "", b.right.text }, 0);
        },
        .manual => {
            if (b.result.markers) return error.UnresolvedConflict;
            try self.record(index, .manual, &.{b.result.text}, 0);
        },
        .pending => try self.record(index, .pending, &.{b.base orelse b.left.text}, 0),
        .common => return,
    }
    self.active = index;
    if (self.doc.pending != 0 and choice != .pending) self.advance(true, true);
}

pub fn action(self: *Merge, request: Action) !void {
    self.issue = null;
    switch (request) {
        .previous, .next => self.advance(request == .next, false),
        .accept => |target| try self.accept(target.index, target.choice),
        .undo, .redo => self.undo(request == .redo),
        .focus => |index| if (index < self.doc.blocks.len) self.visit(index),
        .scroll_left => self.column -|= @max(4, self.width / 2),
        .scroll_right => self.column = @min(self.max_column -| self.width, self.column + @max(4, self.width / 2)),
        .cancel => self.confirming = null,
        else => {},
    }
}

fn current(self: *const Merge) model.Lines {
    return self.doc.blocks[self.cursor.block].result;
}
pub fn caretRow(self: *const Merge) usize {
    const lines = self.current();
    if (self.cursor.pos != 0 and self.cursor.pos == lines.text.len and lines.text[self.cursor.pos - 1] == '\n') return lines.starts.len;
    return lines.rowAt(self.cursor.pos);
}
fn ensureCaret(self: *Merge) void {
    const b = &self.doc.blocks[self.cursor.block];
    const row = self.caretRow();
    const abs = b.y + row;
    const col = columns.width(b.result.text[b.result.start(row)..self.cursor.pos], 0);
    self.first = @min(self.first, abs);
    if (self.page > 0 and abs >= self.first + self.page) self.first = abs + 1 - self.page;
    self.column = @min(self.column, col);
    if (self.width > 0 and col >= self.column + self.width) self.column = col + 1 - self.width;
}
fn place(self: *Merge, block: usize, byte: usize, extend: bool) void {
    if (!extend or self.cursor.block != block) self.cursor.anchor = byte;
    self.cursor.pos = byte;
    self.cursor.block = block;
    if (self.doc.blocks[block].number != 0) self.active = block;
    self.ensureCaret();
}
pub fn pointer(self: *Merge, p: ui.Point, extend: bool) void {
    if (self.result_box.empty()) return;
    const row = self.first + ui.index(@max(0, (p.y - self.result_box.y) / row_height));
    const col = self.column + ui.index(@max(0, (p.x - self.result_box.x - self.gutter) / self.cell + 0.5));
    const index = self.doc.blockAt(row);
    if (extend and self.cursor.block != index) {
        const byte = if (index < self.cursor.block) 0 else self.current().text.len;
        return self.place(self.cursor.block, byte, true);
    }
    const b = &self.doc.blocks[index];
    const line = @min(row - b.y, b.result.starts.len -| 1);
    self.place(index, b.result.start(line) + columns.offsetAt(b.result.line(line), col), extend);
}
pub fn wheel(self: *Merge, delta: f32) void {
    const step = @max(1, ui.index(@abs(delta) * 3));
    if (delta < 0) self.first -|= step else self.first = @min(self.doc.rows -| self.page, self.first +| step);
}

pub fn insert(self: *Merge, bytes: []const u8) !void {
    const from = @min(self.cursor.pos, self.cursor.anchor);
    const to = @max(self.cursor.pos, self.cursor.anchor);
    try self.replace(from, to, bytes);
}
fn replace(self: *Merge, from: usize, to: usize, bytes: []const u8) !void {
    const b = &self.doc.blocks[self.cursor.block];
    const old = b.result.text;
    try model.validate(bytes);
    const clean = if (std.mem.find(u8, bytes, "\r\n") != null) try std.mem.replaceOwned(u8, self.allocator, bytes, "\r\n", "\n") else null;
    defer if (clean) |v| self.allocator.free(v);
    const addition = clean orelse bytes;
    const decision: Decision = if (b.number == 0) .common else .pending;
    // Each region owns its trailing newline. Keep the next region on a
    // distinct line when typing into the empty side of a deletion.
    const tail = if (addition.len > 0) addition else old[0..from];
    const close = self.cursor.block + 1 < self.doc.blocks.len and to == old.len and tail.len > 0 and tail[tail.len - 1] != '\n';
    const suffix: []const u8 = if (close) "\n" else "";
    try self.record(self.cursor.block, decision, &.{ old[0..from], addition, old[to..], suffix }, from + addition.len);
}
fn vertical(self: *Merge, down: bool, extend: bool) void {
    const b = self.current();
    var index = self.cursor.block;
    var row = self.caretRow();
    const col = columns.width(b.text[b.start(row)..self.cursor.pos], 0);
    if (down) {
        if (row + 1 < b.starts.len) {
            row += 1;
        } else if (index + 1 < self.doc.blocks.len and !extend) {
            index += 1;
            row = 0;
        } else return;
    } else if (row > 0) {
        row -= 1;
    } else if (index != 0 and !extend) {
        index -= 1;
        row = self.doc.blocks[index].result.starts.len -| 1;
    } else return;
    const lines = self.doc.blocks[index].result;
    self.place(index, lines.start(row) + columns.offsetAt(lines.line(row), col), extend);
}
pub fn key(self: *Merge, window: anytype, k: anytype) !void {
    const code = k.virtual_key;
    const shift = k.modifiers.shift;
    const text = self.current().text;
    const pos = self.cursor.pos;
    const from = @min(pos, self.cursor.anchor);
    const to = @max(pos, self.cursor.anchor);
    const index = self.cursor.block;
    if (k.modifiers.control) switch (code) {
        'A' => {
            self.cursor.anchor = 0;
            self.place(index, text.len, true);
        },
        'C', 'X' => if (from < to) {
            try win.desktop.putText(window, self.allocator, text[from..to]);
            if (code == 'X') try self.insert("");
        },
        'V' => {
            const clip = try win.desktop.getText(window, self.allocator);
            defer self.allocator.free(clip);
            try self.insert(clip);
        },
        'Z', 'Y' => self.undo(code == 'Y' or shift),
        api.VK_RETURN => try self.accept(self.active, .manual),
        api.VK_LEFT, api.VK_RIGHT => try self.accept(self.active, if (code == api.VK_LEFT) .left else .right),
        else => {},
    } else switch (code) {
        api.VK_F7 => self.advance(!shift, true),
        api.VK_RETURN => try self.insert("\n"),
        api.VK_TAB => try self.insert("    "),
        api.VK_HOME => self.place(index, self.current().start(self.caretRow()), shift),
        api.VK_END => {
            const lines = self.current();
            const row = self.caretRow();
            self.place(index, lines.start(row) + lines.line(row).len, shift);
        },
        api.VK_LEFT => {
            if (from != to and !shift) return self.place(index, from, false);
            if (pos > 0) return self.place(index, columns.prev(text, pos), shift);
            if (index != 0 and !shift) {
                const prev = self.doc.blocks[index - 1].result.text;
                self.place(index - 1, prev.len - @as(usize, @intFromBool(std.mem.endsWith(u8, prev, "\n"))), false);
            }
        },
        api.VK_RIGHT => {
            if (from != to and !shift) return self.place(index, to, false);
            const next = if (pos < text.len) columns.next(text, pos) else pos;
            if (index + 1 < self.doc.blocks.len and next == text.len and (pos == text.len or std.mem.endsWith(u8, text, "\n")) and !shift)
                return self.place(index + 1, 0, false);
            self.place(index, next, shift);
        },
        api.VK_UP, api.VK_DOWN => self.vertical(code == api.VK_DOWN, shift),
        api.VK_BACK, api.VK_DELETE => {
            if (from != to) return self.insert("");
            if (code == api.VK_BACK and pos != 0) return self.replace(columns.prev(text, pos), pos, "");
            if (code == api.VK_DELETE and pos < text.len) {
                if (pos + 1 == text.len and text[pos] == '\n' and index + 1 < self.doc.blocks.len) return;
                try self.replace(pos, columns.next(text, pos), "");
            }
        },
        else => {},
    }
}
test "accept, combine, manually edit and undo across aligned regions" {
    const t = std.testing;
    var arena = Arena.init(t.allocator);
    defer arena.deinit();
    var session = try Merge.init(arena.allocator(), t.allocator, .{
        .path = "file name.txt",
        .ours = "one\nsame\nx",
        .theirs = "two\nsame\ny",
        .working = "<<<<<<< ours\none\n=======\ntwo\n>>>>>>> other\nsame\n<<<<<<< ours\nx\n=======\ny\n>>>>>>> other\n",
        .diff3 = "<<<<<<< ours\none\n||||||| parent\nbase\n=======\ntwo\n>>>>>>> other\nsame\n<<<<<<< ours\nx\n||||||| parent\nz\n=======\ny\n>>>>>>> other\n",
    });
    defer session.deinit();
    try t.expectEqualStrings("base\n", session.doc.blocks[0].result.text);
    try session.replace(0, session.current().text.len, "pasted\r\n");
    try t.expectEqualStrings("pasted\n", session.doc.blocks[0].result.text);
    session.undo(false);
    try session.replace(0, session.current().text.len, "pasted");
    try t.expectEqualStrings("pasted\n", session.doc.blocks[0].result.text);
    session.undo(false);
    try session.accept(0, .both);
    try t.expectEqual(2, session.active);
    try session.accept(2, .right);
    try t.expect(session.canApply());
    try t.expectEqualStrings("one\ntwo\nsame\ny", try session.encode(arena.allocator()));
    try session.insert("中文 ");
    try t.expect(!session.canApply());
    try session.accept(2, .manual);
    try t.expectEqualStrings("one\ntwo\nsame\n中文 y", try session.encode(arena.allocator()));
    session.undo(false);
    session.undo(false);
    try t.expect(session.canApply());
    try t.expectEqualStrings("y", session.doc.blocks[2].result.text);
    session.undo(true);
    try t.expect(!session.canApply());
    try session.accept(2, .left);
    session.undo(true);
    try t.expectEqualStrings("x", session.doc.blocks[2].result.text);
    for (0..140) |_| try session.insert("a");
    try t.expectEqual(128, session.history.items.len);
}
