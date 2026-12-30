const translate = @import("../strings.zig").tr;
const std = @import("std");
const UI = @import("zide_ui");
const columns = UI.columns;
pub const Binary = @import("binary/model.zig");
pub const Picture = struct {
    bitmap: UI.Image,
    view: UI.ImageView = .{},
};
const Wrapping = @import("wrapping.zig");
const Edit = @import("edit.zig");
const Allocator = std.mem.Allocator;
const Doc = @This();
pub const max_bytes = 4 * 1024 * 1024;
const max_history = 8 * 1024 * 1024;
const max_changes = 2048;
const bom = "\xef\xbb\xbf";

pub const Range = struct { start: usize, end: usize };
pub const Caret = struct {
    pos: usize = 0,
    anchor: usize = 0,
    trailing: bool = false,
    pub fn range(c: Caret) Range {
        return .{ .start = @min(c.pos, c.anchor), .end = @max(c.pos, c.anchor) };
    }
    pub fn selected(c: Caret) bool {
        return c.pos != c.anchor;
    }
};
pub const Location = struct { row: usize, col: usize };
// Keep native indices for cursor arithmetic. History only needs two file
// offsets and the wrap affinity, so each immutable snapshot fits in 8 bytes.
const SavedCaret = packed struct(u64) {
    pos: u32,
    anchor: u31,
    trailing: bool,

    comptime {
        std.debug.assert(max_bytes <= std.math.maxInt(u31));
    }
    fn capture(c: Caret) SavedCaret {
        return .{ .pos = @intCast(c.pos), .anchor = @intCast(c.anchor), .trailing = c.trailing };
    }
    fn restore(c: SavedCaret) Caret {
        return .{ .pos = c.pos, .anchor = c.anchor, .trailing = c.trailing };
    }
};

const Change = struct {
    start: usize,
    removed_len: u32,
    inserted_len: u32,
    // No pointer into this struct survives a move of the history ring.
    // A short replacement fits in the space otherwise used by one slice.
    payload: union { small: [inline_limit]u8, large: []u8 },
    before: SavedCaret,
    after: SavedCaret,
    prior: u64,
    id: u64,

    const inline_limit = @sizeOf([]u8);

    comptime {
        // Safety builds may add a checked tag to the payload union.
        std.debug.assert(@sizeOf(Change) <= 64 + @sizeOf(usize));
        // Even a whole-file replacement must fit as the only change.
        std.debug.assert(max_history >= max_bytes * 2);
    }

    fn byteCount(c: *const Change) usize {
        return @as(usize, c.removed_len) + c.inserted_len;
    }

    fn capture(c: *Change, a: Allocator, old: []const u8, new: []const u8) !void {
        const len = c.byteCount();
        const dst = if (len <= inline_limit) blk: {
            c.payload = .{ .small = undefined };
            break :blk c.payload.small[0..len];
        } else blk: {
            c.payload = .{ .large = try a.alloc(u8, len) };
            break :blk c.payload.large;
        };
        @memcpy(dst[0..old.len], old);
        @memcpy(dst[old.len..], new);
    }

    fn bytes(c: *const Change) []const u8 {
        const len = c.byteCount();
        return if (len <= inline_limit) c.payload.small[0..len] else c.payload.large;
    }

    fn deinit(c: *const Change, allocator: Allocator) void {
        if (c.byteCount() > inline_limit) allocator.free(c.payload.large);
    }
};

allocator: Allocator,
/// Stable for the lifetime of a tab, independent of list position and path.
uid: u64 = 0,
/// A local document outside the file tree inherits the language context
/// of its caller. Workspace remaps the index whenever folders change.
language_folder: usize = 0,
/// Cached prefix of path for the local language server. Zero uses the workspace.
analysis_root_len: ?usize = null,
tabs: columns.Tabs = .{ .size = 2 },
indent_spaces: bool = true,
index: @import("syntax.zig").Index,
wrapping: Wrapping = .{},
inlay_hints: @import("inlay_hints.zig") = .{},
zig_preview: @import("zig_preview.zig") = .{},
git_lines: @import("git_lines.zig") = .{},
semantic: @import("semantic_highlight.zig") = .{},
path: []const u8,
untitled: bool = false,
/// A non-editable dock slot. It has no filename, language or save target.
start_page: bool = false,
image: ?Picture = null,
binary: ?Binary = null,
crlf: bool = false,
has_bom: bool = false,
// Null while the unmodified text already holds the exact file bytes.
// A normalized file or the first edit needs its own immutable snapshot.
saved_bytes: ?[]u8 = null,
content: std.ArrayList(u8) = .empty,
starts: std.ArrayList(usize) = .empty,
caret: Caret = .{},
desired_col: ?usize = null,
bookmarks: std.ArrayList(usize) = .empty,
bookmarks_changed: bool = false,
pinned: bool = false,
history: std.Deque(Change) = .empty,
history_pos: usize = 0,
history_bytes: usize = 0,
serial: u64 = 0,
revision: u64 = 0,
saved_revision: u64 = 0,
autosave: @import("autosave.zig") = .{},
scroll_y: f32 = 0,
goal_y: f32 = 0,
scroll_x: f32 = 0,
reveal: bool = true,
/// Consumed by the editor after wrapping and fold expansion are up to date.
center_on_jump: bool = false,

pub fn init(allocator: Allocator, path: []const u8, raw: []const u8) !Doc {
    return initText(allocator, path, raw, null);
}

fn initText(allocator: Allocator, path: []const u8, raw: []const u8, transfer: ?[]u8) !Doc {
    if (raw.len > max_bytes) return error.FileTooLarge;
    if (!std.unicode.utf8ValidateSlice(raw) or std.mem.findScalar(u8, raw, 0) != null) return error.NotUtf8Text;
    var self: Doc = .{
        .allocator = allocator,
        .index = .{ .allocator = allocator },
        .path = try allocator.dupe(u8, path),
        .has_bom = std.mem.startsWith(u8, raw, bom),
        .crlf = std.mem.find(u8, raw, "\r\n") != null,
    };
    errdefer self.deinit();
    const data = if (self.has_bom) raw[3..] else raw;
    try self.content.ensureTotalCapacity(allocator, data.len + 1);
    if (!self.crlf) {
        self.content.appendSliceAssumeCapacity(data);
    } else for (data, 0..) |byte, i| {
        if (byte == '\r' and i + 1 < data.len and data[i + 1] == '\n') continue;
        self.content.appendAssumeCapacity(byte);
    }
    try self.starts.ensureTotalCapacity(allocator, std.mem.countScalar(u8, data, '\n') + 1);
    self.indexLines();
    // Accept ownership only after the last fallible operation.
    if (self.has_bom or self.crlf) self.saved_bytes = transfer orelse try allocator.dupe(u8, raw);
    return self;
}

pub fn isText(self: *const Doc) bool {
    return !self.start_page and self.image == null and self.binary == null;
}

/// Non-text tabs keep the same UID, docking and close-confirmation lifecycle.
/// A buffer borrowed from a remote reply is never handed to an owning model.
pub fn fromFileBytes(a: Allocator, path: []const u8, bytes: []const u8) !Doc {
    return decodeFile(a, path, bytes, null);
}

/// Unrecognized extensions may still be useful source files. Reject opaque
/// data before it can be shown as editable text, even on a large-file probe
/// that happens to end in the middle of a UTF-8 sequence.
fn opaqueHeader(bytes: []const u8) bool {
    const header = bytes[0..@min(512, bytes.len)];
    if (std.mem.startsWith(u8, header, "%PDF-")) return true;
    for (header) |ch| switch (ch) {
        0...8, 14...26, 28...31 => return true,
        else => {},
    };
    return false;
}

/// Only the local loader may transfer storage to a snapshot or byte editor.
/// An image owns its decoded pixels, not the original encoded payload.
fn decodeFile(a: Allocator, path: []const u8, bytes: []const u8, transfer: ?[]u8) !Doc {
    const picture = UI.Image.supportsPath(path);
    if (!picture and !Binary.detect(path, bytes)) {
        if (opaqueHeader(bytes)) return error.UnsupportedFileFormat;
        return initText(a, path, bytes, transfer) catch |err| switch (err) {
            error.NotUtf8Text => error.UnsupportedFileFormat,
            else => err,
        };
    }
    var tab = try init(a, path, "");
    errdefer tab.deinit();
    if (picture) {
        tab.image = .{ .bitmap = UI.Image.decode(a, bytes, .{}) catch |err| switch (err) {
            error.InvalidImage, error.ImagingUnavailable => return error.UnsupportedFileFormat,
            else => return err,
        } };
    } else {
        tab.binary = if (transfer) |owned| try Binary.initOwned(a, owned) else try Binary.init(a, bytes);
    }
    return tab;
}

/// The tab opener can take ownership of a local binary without a third copy.
/// Source-only consumers (e.g. the debugger) continue to use load().
pub fn openFile(a: Allocator, io: std.Io, path: []const u8) !Doc {
    const file = try std.Io.Dir.cwd().openFile(io, path, .{});
    defer file.close(io);
    const size = try file.length(io);
    const picture = UI.Image.supportsPath(path);
    if (picture and size > UI.Image.max_file_bytes) return error.ImageTooLarge;
    if (!picture and size > max_bytes) {
        var header: [512]u8 = undefined;
        const n = try file.readPositionalAll(io, &header, 0);
        if (!Binary.supportsPath(path) and !Binary.detect(path, header[0..n])) {
            if (opaqueHeader(header[0..n])) return error.UnsupportedFileFormat;
            return error.FileTooLarge;
        }
        if (size > Binary.max_bytes) return error.BinaryTooLarge;
    }
    const raw = try a.alloc(u8, @intCast(size));
    errdefer a.free(raw);
    if (try file.readPositionalAll(io, raw, 0) != raw.len or try file.length(io) != size) return error.FileChanged;
    const tab = try decodeFile(a, path, raw, raw);
    if (tab.binary == null and tab.saved_bytes == null) a.free(raw);
    return tab;
}

pub fn syncBinary(self: *Doc) void {
    const model = &(self.binary orelse return);
    self.revision = model.revision;
    self.saved_revision = model.saved_revision;
}

pub fn load(allocator: Allocator, io: std.Io, path: []const u8) !Doc {
    const raw = try std.Io.Dir.cwd().readFileAlloc(io, path, allocator, .limited(max_bytes));
    errdefer allocator.free(raw);
    const tab = try initText(allocator, path, raw, raw);
    if (tab.saved_bytes == null) allocator.free(raw);
    return tab;
}

pub fn deinit(self: *Doc) void {
    _ = self.autosave.finish(self, true) catch false;
    if (self.image) |*picture| picture.bitmap.deinit(self.allocator);
    if (self.binary) |*model| model.deinit();
    self.index.deinit();
    self.wrapping.deinit(self.allocator);
    self.inlay_hints.deinit(self.allocator);
    self.zig_preview.deinit(self.allocator);
    self.git_lines.deinit(self.allocator);
    self.semantic.clear();
    self.allocator.free(self.path);
    if (self.saved_bytes) |bytes| self.allocator.free(bytes);
    self.content.deinit(self.allocator);
    self.starts.deinit(self.allocator);
    self.bookmarks.deinit(self.allocator);
    while (self.history.popBack()) |change| change.deinit(self.allocator);
    self.history.deinit(self.allocator);
}

/// Native and SSH sessions transfer decoded spans in an otherwise empty
/// arena. A color change affects the retained minimap but never text layout.
pub fn applySemantic(self: *Doc, arena: *std.heap.ArenaAllocator, spans: ?[]const @import("semantic_highlight.zig").Span, revision: u64) bool {
    if (self.revision != revision) return false;
    const changed = self.semantic.spans.len != 0 or (spans != null and spans.?.len != 0);
    if (spans) |items| self.semantic.adopt(arena, items, revision, self.text().len) else self.semantic.clear();
    if (changed) self.wrapping.minimap.invalidate();
    if (changed) self.zig_preview.dirty = true;
    return changed;
}

pub fn dirty(self: *const Doc) bool {
    if (self.binary) |*model| return model.dirty();
    return self.revision != self.saved_revision;
}
pub fn name(self: *const Doc) []const u8 {
    if (self.start_page) return translate(.start);
    return std.fs.path.basename(self.path);
}
pub fn text(self: *const Doc) [:0]const u8 {
    return self.content.items.ptr[0..self.content.items.len :0];
}

/// Borrow until the next edit or save. Background writers take a copy.
pub fn originalBytes(self: *const Doc) []const u8 {
    return self.saved_bytes orelse self.content.items;
}
pub fn selection(self: *const Doc) []const u8 {
    const s = self.caret.range();
    return self.content.items[s.start..s.end];
}

fn indexLines(self: *Doc) void {
    self.content.items.ptr[self.content.items.len] = 0;
    self.starts.clearRetainingCapacity();
    self.starts.appendAssumeCapacity(0);
    var i: usize = 0;
    while (std.mem.findScalarPos(u8, self.content.items, i, '\n')) |offset| {
        i = offset + 1;
        self.starts.appendAssumeCapacity(i);
    }
}

pub fn lineCount(self: *const Doc) usize {
    return self.starts.items.len;
}
pub fn startOf(self: *const Doc, row: usize) usize {
    return if (row >= self.lineCount()) self.content.items.len else self.starts.items[row];
}
pub fn endOf(self: *const Doc, row: usize) usize {
    return if (row + 1 >= self.lineCount()) self.content.items.len else self.starts.items[row + 1] - 1;
}
pub fn line(self: *const Doc, row: usize) []const u8 {
    return self.content.items[self.startOf(row)..self.endOf(row)];
}
pub fn rowAt(self: *const Doc, pos: usize) usize {
    var lo: usize = 0;
    var hi = self.starts.items.len;
    while (lo + 1 < hi) {
        const mid = lo + (hi - lo) / 2;
        if (self.starts.items[mid] <= pos) lo = mid else hi = mid;
    }
    return lo;
}
pub fn location(self: *const Doc) Location {
    const row = self.rowAt(self.caret.pos);
    return .{ .row = row, .col = self.tabs.width(self.content.items[self.startOf(row)..self.caret.pos], 0) };
}
pub fn at(self: *const Doc, row: usize, col: usize) usize {
    return self.startOf(row) + self.tabs.offsetAt(self.line(row), col);
}

pub fn visibleLines(self: *const Doc) usize {
    return self.wrapping.count(self);
}

pub fn visualHints(self: *const Doc) *const @import("inlay_hints.zig") {
    return if (self.zig_preview.enabled and self.zig_preview.projected.revision == self.revision) &self.zig_preview.projected else &self.inlay_hints;
}

pub fn reflow(self: *Doc, width: usize) !void {
    if (width != 0) try self.index.prepare(self);
    try self.zig_preview.update(self);
    if (self.wrapping.width != width) {
        self.desired_col = null;
        self.caret.trailing = false;
    }
    try self.wrapping.update(self, width);
}

pub fn displayLocation(self: *const Doc) Location {
    const visual = self.wrapping.visualAt(self, self.caret.pos, self.caret.trailing);
    const part = self.wrapping.line(self, visual);
    const offset = @min(part.end, self.caret.pos -| self.startOf(part.row));
    const col = part.columnAt(self.line(part.row), offset);
    return .{ .row = visual, .col = part.screenColumn(col) };
}

pub fn moveToHit(self: *Doc, hit: Wrapping.Hit, extend: bool) void {
    self.move(hit.pos, extend);
    self.caret.trailing = hit.trailing;
}

pub fn lineEdge(self: *Doc, end: bool, extend: bool) void {
    const part = self.wrapping.line(self, self.displayLocation().row);
    const base = self.startOf(part.row);
    if (end) return self.moveToHit(.{ .pos = base + part.end, .trailing = part.continues }, extend);
    const first = base + part.start + (std.mem.findNone(u8, self.line(part.row)[part.start..part.end], " \t") orelse 0);
    self.move(if (self.caret.pos == first) base + part.start else first, extend);
}

pub fn fold(self: *Doc, row: usize, op: @import("folding.zig").Operation) !void {
    try self.index.update(self);
    const f = &self.index.folds;
    if (op == .collapse and self.caret.selected()) {
        const range = self.caret.range();
        const first = self.rowAt(range.start);
        const last = self.rowAt(range.end - 1);
        if (last > first) {
            try f.selection(self.allocator, first, last);
            self.move(self.endOf(first), false);
            return;
        }
    }
    f.apply(row, op);
    const here = self.rowAt(self.caret.pos);
    if (f.hidden(here)) {
        self.move(self.endOf(f.source(f.visual(here))), false);
    } else if (f.hidden(self.rowAt(self.caret.anchor))) self.caret.anchor = self.caret.pos;
    if (op != .toggle) self.reveal = true;
}

pub fn move(self: *Doc, pos: usize, extend: bool) void {
    const watch = UI.Memory.audit(self.allocator, .caret, true);
    defer watch.end();
    self.center_on_jump = false;
    var target = @min(pos, self.content.items.len);
    while (target < self.content.items.len and self.content.items[target] & 0xc0 == 0x80) target -= 1;
    if (self.index.folds.spans.items.len != 0) self.index.folds.reveal(self.rowAt(target));
    if (!extend) self.caret.anchor = target;
    self.caret.pos = target;
    self.caret.trailing = false;
    self.desired_col = null;
    self.reveal = true;
}
pub fn jump(self: *Doc, pos: usize) void {
    self.move(pos, false);
    self.center_on_jump = true;
}
/// Translate a saved byte position through the undo log without changing the
/// buffer or its undo cursor. A discarded branch or rewritten range has no
/// exact mapping, so callers can fall back to their saved line and column.
pub fn offsetFrom(self: *const Doc, revision: u64, offset: usize) ?usize {
    if (revision == self.revision) return offset;
    var pos = offset;
    var cursor = self.history_pos;
    // IDs increase even when a new edit replaces the redo branch.
    if (revision < self.revision) {
        while (cursor > 0) {
            cursor -= 1;
            const change = self.history.atPtr(cursor);
            if (change.prior < revision) return null;
            if (change.prior == revision) break;
        } else return null;
        // The changes above were visited newest first. Replay in edit order.
        while (cursor < self.history_pos) : (cursor += 1) {
            const change = self.history.atPtr(cursor);
            pos = translateOffset(pos, change.start, change.removed_len, change.inserted_len) orelse return null;
        }
    } else {
        while (cursor < self.history.len) {
            const change = self.history.atPtr(cursor);
            cursor += 1;
            if (change.id > revision) return null;
            if (change.id == revision) break;
        } else return null;
        while (cursor > self.history_pos) {
            cursor -= 1;
            const change = self.history.atPtr(cursor);
            pos = translateOffset(pos, change.start, change.inserted_len, change.removed_len) orelse return null;
        }
    }
    return pos;
}
fn translateOffset(pos: usize, start: usize, removed: usize, added: usize) ?usize {
    if (pos < start) return pos;
    if (pos >= start + removed) return pos - removed + added;
    if (added == 0 or pos == start) return start;
    return null;
}
pub fn select(self: *Doc, from: usize, to: usize) void {
    self.move(from, false);
    self.move(to, true);
}
pub fn vertical(self: *Doc, delta: isize, extend: bool) void {
    const loc = self.displayLocation();
    const preferred = self.desired_col orelse loc.col;
    const row = shift(loc.row, delta, self.visibleLines() - 1);
    self.moveToHit(self.wrapping.hit(self, row, preferred), extend);
    self.desired_col = preferred;
}
fn wordChar(c: u8) bool {
    return std.ascii.isAlphanumeric(c) or c == '_' or c >= 128;
}
pub fn word(self: *const Doc, pos: usize) Range {
    const data = self.content.items;
    var l = pos;
    var r = pos;
    while (l > 0 and wordChar(data[l - 1])) l -= 1;
    while (r < data.len and wordChar(data[r])) r += 1;
    if (r == l) r = columns.next(data, l);
    return .{ .start = l, .end = r };
}
fn neighbor(self: *const Doc, right: bool, by_word: bool) usize {
    const data = self.content.items;
    var p = self.caret.pos;
    if (!by_word) return if (right) columns.next(data, p) else columns.prev(data, p);
    if (right) {
        while (p < data.len and wordChar(data[p])) p += 1;
        while (p < data.len and !wordChar(data[p])) p += 1;
    } else {
        while (p > 0 and !wordChar(data[p - 1])) p -= 1;
        while (p > 0 and wordChar(data[p - 1])) p -= 1;
    }
    return p;
}
pub fn horizontal(self: *Doc, right: bool, by_word: bool, extend: bool) void {
    if (!extend and self.caret.selected() and !by_word) {
        const range = self.caret.range();
        return self.move(if (right) range.end else range.start, false);
    }
    const target = self.neighbor(right, by_word);
    const folds = &self.index.folds;
    if (folds.spans.items.len != 0) {
        const row = self.rowAt(target);
        if (folds.hidden(row)) {
            const header = folds.visual(row);
            if (!right) return self.move(self.endOf(folds.source(header)), extend);
            if (header + 1 < folds.visual(self.lineCount())) return self.move(self.startOf(folds.source(header + 1)), extend);
            return self.move(self.endOf(folds.source(header)), extend);
        }
    }
    self.move(target, extend);
}

pub fn erase(self: *Doc, forward: bool, by_word: bool) !void {
    var r = self.caret.range();
    if (r.start == r.end) {
        if (forward) r.end = self.neighbor(true, by_word) else r.start = self.neighbor(false, by_word);
        if (self.index.folds.spans.items.len != 0 and self.index.folds.revealDeletion(self.rowAt(r.start), self.rowAt(r.end))) {
            self.reveal = true;
            return;
        }
    }
    try self.replace(r, "", null);
}
pub fn insert(self: *Doc, data: []const u8) !void {
    try self.replace(self.caret.range(), data, null);
}
pub fn paste(self: *Doc, data: []const u8) !void {
    if (data.len > max_bytes) return error.FileTooLarge;
    if (std.mem.find(u8, data, "\r\n") == null) return self.insert(data);
    const normalized = try std.mem.replaceOwned(u8, self.allocator, data, "\r\n", "\n");
    defer self.allocator.free(normalized);
    try self.insert(normalized);
}
/// Duplicate complete physical lines as one undoable change. The
/// clipboard is untouched and the caret stays in the same source column.
pub fn duplicateLine(self: *Doc) !void {
    const r = self.caret.range();
    const first = self.rowAt(r.start);
    const last = self.rowAt(@max(r.start, r.end -| 1));
    const start = self.startOf(first);
    const end = self.endOf(last);
    const added = end - start + 1;
    if (self.text().len + added > max_bytes) return error.FileTooLarge;
    const after: Caret = .{
        .pos = self.caret.pos + added,
        .anchor = self.caret.anchor + added,
        .trailing = self.caret.trailing,
    };
    if (end < self.text().len) {
        return self.replace(.{ .start = end + 1, .end = end + 1 }, self.text()[start .. end + 1], after);
    }
    // For an unterminated last line the extra LF must precede the copy.
    const inserted = try std.mem.concat(self.allocator, u8, &.{ "\n", self.text()[start..end] });
    defer self.allocator.free(inserted);
    try self.replace(.{ .start = end, .end = end }, inserted, after);
}

pub fn setIndent(self: *Doc, width: u8, spaces: bool) void {
    self.indent_spaces = spaces;
    if (self.tabs.size == width) return;
    std.debug.assert(width > 0 and width <= 8);
    self.tabs.size = width;
    self.index.invalidate();
    self.wrapping.revision = null;
    self.wrapping.changes = null;
    self.inlay_hints.clear();
    self.reveal = true;
}

fn indentUnit(self: *const Doc) []const u8 {
    return if (self.indent_spaces) "        "[0..self.tabs.size] else "\t";
}

pub fn newline(self: *Doc) !void {
    const r = self.caret.range();
    const before = self.content.items[self.startOf(self.rowAt(r.start))..r.start];
    const leading = std.mem.findNone(u8, before, " \t") orelse before.len;
    const indent = before[0..leading];
    const trimmed = std.mem.trimEnd(u8, before, " \t");
    const increase = trimmed.len > 0 and std.mem.findScalar(u8, "{[(", trimmed[trimmed.len - 1]) != null;
    const split = increase and r.end < self.content.items.len and std.mem.findScalar(u8, "}])", self.content.items[r.end]) != null;
    const extra = if (increase) self.indentUnit() else "";
    const chars = try std.mem.concat(self.allocator, u8, &.{ "\n", indent, extra, if (split) "\n" else "", if (split) indent else "" });
    defer self.allocator.free(chars);
    const pos = r.start + 1 + indent.len + extra.len;
    try self.replace(r, chars, .{ .anchor = pos, .pos = pos });
}

pub fn indentLines(self: *Doc, remove: bool, comment: bool) !void {
    if (!self.caret.selected() and !comment and !remove) {
        const step = self.indentUnit();
        return self.insert(step[0 .. step.len - self.location().col % step.len]);
    }
    const r = self.caret.range();
    const first = self.rowAt(r.start);
    const last = self.rowAt(@max(r.start, r.end -| 1));
    if (comment) return self.toggleComments(first, last);
    var result: std.ArrayList(u8) = .empty;
    defer result.deinit(self.allocator);
    for (first..last + 1) |i| {
        if (i != first) try result.append(self.allocator, '\n');
        var chars = self.line(i);
        if (remove) {
            if (std.mem.startsWith(u8, chars, "\t")) chars = chars[1..] else chars = chars[@min(self.tabs.size, std.mem.findNone(u8, chars, " ") orelse chars.len)..];
        } else try result.appendSlice(self.allocator, self.indentUnit());
        try result.appendSlice(self.allocator, chars);
    }
    const range: Range = .{ .start = self.startOf(first), .end = self.endOf(last) };
    const end = range.start + result.items.len;
    const after = self.indentedCaret(range, end);
    try self.replace(range, result.items, after);
}

const Comment = struct {
    open: []const u8,
    close: []const u8 = "",

    fn matches(self: Comment, body: []const u8) bool {
        return body.len >= self.open.len + self.close.len and std.mem.startsWith(u8, body, self.open) and
            std.mem.endsWith(u8, body, self.close);
    }
};

fn toggleComments(self: *Doc, first: usize, last: usize) !void {
    const lang = @import("syntax.zig").Language.detect(self.path);
    const mark: Comment = switch (lang) {
        .csv => return, // A prefix would be data in a CSV or TSV record.
        .python, .toml, .yaml, .cmake, .shell, .powershell, .mir => .{ .open = "#" },
        .llvm_ir => .{ .open = ";" },
        .assembly => .{ .open = if (std.ascii.endsWithIgnoreCase(self.path, ".s")) "#" else ";" },
        .html, .xml, .maven, .markdown => .{ .open = "<!--", .close = "-->" },
        .css => .{ .open = "/*", .close = "*/" },
        else => .{ .open = "//" },
    };
    var strip = true;
    for (first..last + 1) |i| {
        const body = std.mem.trimStart(u8, self.line(i), " \t");
        if ((body.len != 0 or first == last) and !mark.matches(body)) strip = false;
    }
    var result: std.ArrayList(u8) = .empty;
    defer result.deinit(self.allocator);
    const range = Range{ .start = self.startOf(first), .end = self.endOf(last) };
    var cursor = self.caret.pos;
    for (first..last + 1) |i| {
        if (i != first) try result.append(self.allocator, '\n');
        const line_bytes = self.line(i);
        const body = std.mem.trimStart(u8, line_bytes, " \t");
        const indent = line_bytes.len - body.len;
        try result.appendSlice(self.allocator, line_bytes[0..indent]);
        if (body.len == 0 and first != last) continue;
        if (strip) {
            var inner = body[mark.open.len .. body.len - mark.close.len];
            const padded = std.mem.startsWith(u8, inner, " ");
            if (padded) inner = inner[1..];
            if (mark.close.len > 0 and std.mem.endsWith(u8, inner, " ")) inner = inner[0 .. inner.len - 1];
            try result.appendSlice(self.allocator, inner);
            const offset = range.start + indent;
            if (cursor >= offset) cursor = offset + @min(inner.len, (cursor - offset) -| (mark.open.len + @as(usize, @intFromBool(padded))));
        } else {
            if (mark.close.len > 0 and std.mem.find(u8, body, if (lang == .css) "*/" else "--") != null) return error.InvalidCommentContent;
            try result.appendSlice(self.allocator, mark.open);
            try result.append(self.allocator, ' ');
            try result.appendSlice(self.allocator, body);
            if (mark.close.len > 0) {
                try result.append(self.allocator, ' ');
                try result.appendSlice(self.allocator, mark.close);
            }
            if (cursor >= range.start + indent) cursor += mark.open.len + 1;
        }
    }
    const after = if (self.caret.selected()) self.indentedCaret(range, range.start + result.items.len) else Caret{ .anchor = cursor, .pos = cursor };
    try self.replace(range, result.items, after);
}

fn indentedCaret(self: *const Doc, range: Range, end: usize) Caret {
    if (!self.caret.selected()) {
        const suffix = range.end - self.caret.pos;
        const cursor = @max(range.start, end -| suffix);
        return .{ .pos = cursor, .anchor = cursor };
    }
    // A selection ending at column zero includes the newline, which is
    // outside the replacement. Preserve both that newline and the direction.
    const selection_end = end + (self.caret.range().end -| range.end);
    if (self.caret.pos < self.caret.anchor)
        return .{ .anchor = selection_end, .pos = range.start };
    return .{ .anchor = range.start, .pos = selection_end };
}

/// Keep the first affected line's start and splice only the new line starts.
/// Capacity is reserved before changing the document so undo remains atomic.
fn updateLineStarts(self: *Doc, edit: Edit) void {
    const first = edit.row + 1;
    if (edit.new_row > edit.old_row) {
        _ = self.starts.addManyAtAssumeCapacity(first, edit.new_row - edit.old_row);
    } else if (edit.old_row > edit.new_row) {
        self.starts.replaceRangeAssumeCapacity(first, edit.old_row - edit.new_row, &.{});
    }
    var offset: usize = 0;
    for (self.starts.items[first .. edit.new_row + 1]) |*pos| {
        offset = std.mem.findScalarPos(u8, edit.inserted, offset, '\n').? + 1;
        pos.* = edit.offset + offset;
    }
    if (edit.removed.len != edit.inserted.len) {
        for (self.starts.items[edit.new_row + 1 ..]) |*pos|
            pos.* = pos.* - edit.removed.len + edit.inserted.len;
    }
    self.content.items.ptr[self.content.items.len] = 0;
}

fn shift(value: usize, delta: isize, limit: usize) usize {
    return @intCast(@min(@as(isize, @intCast(limit)), @max(0, @as(isize, @intCast(value)) + delta)));
}

fn perform(self: *Doc, change: *const Change, direction: enum { forward, backward }) !void {
    const forward = direction == .forward;
    const start = change.start;
    const payload = change.bytes();
    const old = payload[0..change.removed_len];
    const new = payload[change.removed_len..];
    const removed = if (forward) old else new;
    const len = removed.len;
    const inserted = if (forward) new else old;
    const total = self.content.items.len - len + inserted.len;
    if (total > max_bytes) return error.FileTooLarge;
    const edit = Edit.init(self, start, removed, inserted);
    try self.starts.ensureTotalCapacity(self.allocator, self.lineCount() - edit.old_row + edit.new_row);
    if (self.saved_bytes == null) self.saved_bytes = try self.allocator.dupe(u8, self.content.items);
    try self.content.ensureTotalCapacity(self.allocator, total + 1);
    self.content.replaceRangeAssumeCapacity(start, len, inserted);
    self.updateLineStarts(edit);
    self.updateBookmarks(edit);
    const affected = edit.rows(self.lineCount(), total);
    self.semantic.edited(self.startOf(affected.first), total - self.startOf(affected.newEnd()));
    self.wrapping.edited(self, affected);
    self.index.edited(affected);
    self.caret = (if (forward) change.after else change.before).restore();
    self.index.folds.reveal(self.rowAt(self.caret.pos));
    if (self.caret.selected()) self.index.folds.reveal(self.rowAt(self.caret.anchor));
    self.desired_col = null;
    const previous_revision = self.revision;
    self.revision = if (forward) change.id else change.prior;
    self.inlay_hints.edited(self, previous_revision, edit);
    self.zig_preview.edited(self, previous_revision, edit);
    self.center_on_jump = false;
    self.reveal = true;
}

fn updateBookmarks(self: *Doc, edit: Edit) void {
    const row = edit.row;
    const delta = @as(isize, @intCast(edit.new_row)) - @as(isize, @intCast(edit.old_row));
    if (delta != 0) {
        var n: usize = 0;
        for (self.bookmarks.items) |mark| {
            const dest = if (mark < row or (mark == row and edit.start != 0)) mark else @max(row, shift(mark, delta, self.lineCount() - 1));
            if (dest != mark) self.bookmarks_changed = true;
            if (n == 0 or self.bookmarks.items[n - 1] != dest) {
                self.bookmarks.items[n] = dest;
                n += 1;
            }
        }
        self.bookmarks.shrinkRetainingCapacity(n);
    }
}

pub fn replace(self: *Doc, r: Range, inserted: []const u8, after: ?Caret) !void {
    if (!self.isText()) return;
    if (r.start == r.end and inserted.len == 0) return;
    if (!std.unicode.utf8ValidateSlice(inserted) or std.mem.findScalar(u8, inserted, 0) != null) return error.NotUtf8Text;
    if (self.content.items.len - (r.end - r.start) + inserted.len > max_bytes) return error.FileTooLarge;
    const pos = r.start + inserted.len;
    const sample = UI.Memory.probe(self.allocator, .document);
    defer sample.end();
    const warm = inserted.len + (r.end - r.start) <= Change.inline_limit and self.saved_bytes != null and
        (self.history_pos < self.history.buffer.len or self.history_pos == max_changes) and
        self.content.capacity > self.content.items.len + inserted.len;
    const watch = UI.Memory.audit(self.allocator, .edit, warm);
    defer watch.end();
    var c: Change = .{
        .start = r.start,
        .removed_len = @intCast(r.end - r.start),
        .inserted_len = @intCast(inserted.len),
        .payload = undefined,
        .before = .capture(self.caret),
        .after = .capture(after orelse .{ .pos = pos, .anchor = pos }),
        .prior = self.revision,
        .id = self.serial + 1,
    };
    // The input can be a slice of the document itself. Copy it before any
    // reallocation and keep both undo and redo intact until perform succeeds.
    try c.capture(self.allocator, self.content.items[r.start..r.end], inserted);
    errdefer c.deinit(self.allocator);
    if (self.history_pos == self.history.buffer.len and self.history_pos < max_changes) {
        // Small one-off edits (for example a multi-file rename) reserve
        // only eight records. Sustained typing gets a batch of 256.
        const batch = 256;
        const next = if (self.history_pos == 0) 8 else @max(batch, self.history_pos * 2);
        try self.history.ensureTotalCapacityPrecise(self.allocator, @min(max_changes, next));
    }
    try self.perform(&c, .forward);
    while (self.history.len > self.history_pos) self.discardChange(self.history.popBack().?);
    while (self.history.len >= max_changes or self.history_bytes + c.byteCount() > max_history)
        self.discardChange(self.history.popFront().?);
    self.serial = c.id;
    self.history.pushBackAssumeCapacity(c);
    self.history_bytes += c.byteCount();
    self.history_pos = self.history.len;
}

fn discardChange(self: *Doc, change: Change) void {
    self.history_bytes -= change.byteCount();
    change.deinit(self.allocator);
}

pub fn undo(self: *Doc, redo: bool) !void {
    if (self.binary) |*model| {
        model.undo(redo);
        self.syncBinary();
        return;
    }
    if (redo) {
        if (self.history_pos == self.history.len) return;
        const c = self.history.atPtr(self.history_pos);
        try self.perform(c, .forward);
        self.history_pos += 1;
    } else {
        if (self.history_pos == 0) return;
        const c = self.history.atPtr(self.history_pos - 1);
        try self.perform(c, .backward);
        self.history_pos -= 1;
    }
}

pub fn toggleMark(self: *Doc, row: usize) !void {
    if (row >= self.lineCount()) return;
    var i: usize = 0;
    while (i < self.bookmarks.items.len and self.bookmarks.items[i] < row) i += 1;
    if (i < self.bookmarks.items.len and self.bookmarks.items[i] == row) {
        _ = self.bookmarks.orderedRemove(i);
    } else try self.bookmarks.insert(self.allocator, i, row);
    self.bookmarks_changed = true;
}

pub fn find(self: *Doc, needle: []const u8, reverse: bool, include: bool) bool {
    return self.findMatching(needle, reverse, include, .{ .ignore_case = false });
}

pub fn findMatching(self: *Doc, needle: []const u8, reverse: bool, include: bool, matching: @import("../matching.zig")) bool {
    if (needle.len == 0) return false;
    const data = self.content.items;
    const r = self.caret.range();
    const pos = if (reverse)
        matching.last(data[0..r.start], needle) orelse matching.last(data, needle)
    else
        matching.findFrom(data, if (include) r.start else r.end, needle) orelse matching.find(data, needle);
    const start = pos orelse return false;
    self.select(start, start + needle.len);
    self.center_on_jump = true;
    return true;
}

pub fn encode(self: *const Doc) ![]u8 {
    return self.encodeAlloc(self.allocator);
}

/// A snapshot consumed by another owner must use that owner's allocator.
pub fn encodeAlloc(self: *const Doc, a: Allocator) ![]u8 {
    if (!self.isText()) return error.NotTextDocument;
    const source = self.content.items;
    var encoded: std.ArrayList(u8) = .empty;
    errdefer encoded.deinit(a);
    try encoded.ensureTotalCapacityPrecise(a, source.len + @as(usize, if (self.has_bom) 3 else 0) + (if (self.crlf) self.lineCount() - 1 else 0));
    if (self.has_bom) encoded.appendSliceAssumeCapacity(bom);
    if (self.crlf) {
        for (source) |c| {
            if (c == '\n') encoded.appendAssumeCapacity('\r');
            encoded.appendAssumeCapacity(c);
        }
    } else encoded.appendSliceAssumeCapacity(source);
    return encoded.toOwnedSlice(a);
}

/// Save a complete temporary file first. Never silently overwrite external edits.
pub fn save(self: *Doc, io: std.Io, path: []const u8, force: bool) !void {
    if (self.start_page) return error.NoDocument;
    _ = try self.autosave.finish(self, true);
    const same_path = !self.untitled and @import("../workspace/path.zig").equal(self.path, path);
    if (self.image != null) return error.ReadOnlyImage;
    if (self.binary) |*model| {
        if (same_path and !model.dirty()) return;
        const destination = try self.allocator.dupe(u8, path);
        errdefer self.allocator.free(destination);
        try model.save(io, path, same_path and !force);
        self.allocator.free(self.path);
        self.path = destination;
        self.syncBinary();
        return;
    }
    const bytes = try self.encode();
    errdefer self.allocator.free(bytes);
    const new_path = try self.allocator.dupe(u8, path);
    errdefer self.allocator.free(new_path);
    try @import("autosave.zig").writeFile(io, self.allocator, path, if (same_path and !force) self.originalBytes() else null, bytes);
    self.commitSave(new_path, bytes, self.revision);
}

/// Reflect an already-written merge in open tabs as one undoable edit.
/// Preserve the tab identity, language session and physical caret location.
pub fn adoptMerged(self: *Doc, bytes: []const u8) !void {
    if (!self.isText()) return error.NotTextDocument;
    if (self.dirty() or self.autosave.job != null) return error.FileChanged;
    if (std.mem.eql(u8, self.originalBytes(), bytes)) return;
    const a = self.allocator;
    var updated = try Doc.init(a, self.path, bytes);
    defer updated.deinit();
    const here = self.location();
    const pos = updated.at(@min(here.row, updated.lineCount() -| 1), here.col);
    try self.replace(.{ .start = 0, .end = self.text().len }, updated.text(), .{ .pos = pos, .anchor = pos });
    self.has_bom = updated.has_bom;
    self.crlf = updated.crlf;
    if (self.saved_bytes) |saved| a.free(saved);
    self.saved_bytes = updated.saved_bytes;
    updated.saved_bytes = null;
    self.saved_revision = self.revision;
    self.autosave = .{};
}

/// The server acknowledged exactly this revision. Edits made while a
/// remote write was in flight remain dirty, including undo and redo.
pub fn commitSave(self: *Doc, new_path: []const u8, bytes: []u8, revision: u64) void {
    if (self.untitled or !std.mem.eql(u8, self.path, new_path)) {
        self.analysis_root_len = null;
        if (self.bookmarks.items.len != 0) self.bookmarks_changed = true;
        self.index.invalidate();
        self.wrapping.changes = null;
        self.wrapping.revision = null;
        self.inlay_hints.clear();
    }
    if (self.saved_bytes) |saved| self.allocator.free(saved);
    self.allocator.free(self.path);
    self.path = new_path;
    self.autosave.blocked = false;
    self.autosave.remote_pending = false;
    self.autosave.observed = null;
    self.saved_bytes = bytes;
    self.saved_revision = revision;
    self.untitled = false;
}

test "unchanged LF tabs share text until editing, normalized files keep original bytes" {
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const source = "const name = \"文\";\n";
    const windows = "\xef\xbb\xbfconst name = \"文\";\r\n";
    try tmp.dir.writeFile(t.io, .{ .sub_path = "file.zig", .data = source });
    const path = try tmp.dir.realPathFileAlloc(t.io, "file.zig", t.allocator);
    defer t.allocator.free(path);
    var doc = try Doc.openFile(t.allocator, t.io, path);
    defer doc.deinit();
    try t.expect(doc.saved_bytes == null);
    try t.expectEqual(doc.text().ptr, doc.originalBytes().ptr);
    try doc.insert("// changed\n");
    try t.expectEqualStrings(source, doc.originalBytes());
    try tmp.dir.writeFile(t.io, .{ .sub_path = "file.zig", .data = windows });
    try t.expectError(error.FileChanged, doc.save(t.io, path, false));
    try doc.undo(false);
    try doc.adoptMerged(windows);
    try t.expectEqualStrings(windows, doc.originalBytes());
    try t.expectEqualStrings(source, doc.text());
    var local = try Doc.load(t.allocator, t.io, path);
    defer local.deinit();
    try t.expectEqualStrings(windows, local.originalBytes());
    try t.expectEqualStrings(source, local.text());
}

test "undo snapshots preserve wrap affinity, both selection directions and the largest offset" {
    const t = std.testing;
    for ([_]Caret{
        .{ .pos = max_bytes, .anchor = 0, .trailing = true },
        .{ .pos = 0, .anchor = max_bytes },
        .{ .pos = max_bytes, .anchor = max_bytes, .trailing = true },
    }) |caret| try t.expectEqual(caret, SavedCaret.capture(caret).restore());
    var doc = try Doc.init(t.allocator, "history.txt", "abcdefgh");
    defer doc.deinit();
    const before = Caret{ .pos = 4, .anchor = 2, .trailing = true };
    const after = Caret{ .pos = 1, .anchor = 5, .trailing = true };
    doc.caret = before;
    try doc.replace(before.range(), "x", after);
    try t.expectEqual(after, doc.caret);
    try doc.undo(false);
    try t.expectEqual(before, doc.caret);
    try doc.undo(true);
    try t.expectEqual(after, doc.caret);
}

test "short UTF-8 edits wrap the undo queue without allocating or losing offsets" {
    const t = std.testing;
    var meter = t.FailingAllocator.init(t.allocator, .{});
    var doc = try Doc.init(meter.allocator(), "text.txt", "end");
    defer doc.deinit();
    for (0..max_changes / 2) |_| {
        try doc.insert("中");
        try doc.erase(false, false);
    }
    meter.fail_index = meter.alloc_index;
    meter.resize_fail_index = meter.resize_index;
    const old = doc.revision;
    for (0..max_changes / 2 + 3) |_| {
        try doc.paste("中");
        try doc.erase(false, false);
    }
    try t.expectEqual(max_changes, doc.history.len);
    try t.expectEqual(max_changes * "中".len, doc.history_bytes);
    try t.expectEqual(null, doc.offsetFrom(old, 0));
    const latest = doc.revision;
    try doc.undo(false);
    try t.expectEqualStrings("中end", doc.text());
    try t.expectEqual(4, doc.offsetFrom(latest, 1).?);
    try doc.undo(true);
    try t.expectEqualStrings("end", doc.text());
    for (0..max_changes) |_| try doc.undo(false);
    try t.expectEqual(latest - max_changes, doc.revision);
    try doc.insert("x");
    try doc.undo(true);
    try t.expectEqualStrings("xend", doc.text());
    try t.expectEqual(null, doc.offsetFrom(latest, 0));
    try t.expectEqual(1, doc.history_bytes);
    try t.expect(!meter.has_induced_failure);
}

test "a failed large edit preserves the redo branch and borrowed text" {
    const t = std.testing;
    var meter = t.FailingAllocator.init(t.allocator, .{});
    const source = "a line long enough to require owned payload\n";
    var doc = try Doc.init(meter.allocator(), "text.txt", source);
    defer doc.deinit();
    try doc.duplicateLine();
    try doc.undo(false);
    meter.fail_index = meter.alloc_index;
    try t.expectError(error.OutOfMemory, doc.insert(doc.text()));
    try t.expectEqualStrings(source, doc.text());
    try doc.undo(true);
    try t.expectEqualStrings(source ++ source, doc.text());
    meter.fail_index = std.math.maxInt(usize);
    try doc.replace(.{ .start = 0, .end = doc.text().len }, doc.text()[2..18], null);
    try t.expectEqualStrings(source[2..18], doc.text());
    try doc.undo(false);
    try t.expectEqualStrings(source ++ source, doc.text());
}

test "duplicate a wrapped physical line, last line and whole selections without touching line endings" {
    const t = std.testing;
    var doc = try Doc.init(t.allocator, "demo.cpp", "\xef\xbb\xbf    中文 long name\r\nsecond\r\n最后一行");
    defer doc.deinit();
    try doc.reflow(7);
    doc.move(doc.at(0, 11), false);
    try doc.duplicateLine();
    try t.expectEqualStrings("    中文 long name\n    中文 long name\nsecond\n最后一行", doc.text());
    try t.expectEqual(Location{ .row = 1, .col = 11 }, doc.location());
    try doc.undo(false);
    try t.expect(!doc.dirty());
    try t.expectEqual(Location{ .row = 0, .col = 11 }, doc.location());
    doc.move(doc.at(2, 2), false);
    try doc.duplicateLine();
    const encoded = try doc.encode();
    defer t.allocator.free(encoded);
    try t.expectEqualStrings("\xef\xbb\xbf    中文 long name\r\nsecond\r\n最后一行\r\n最后一行", encoded);
    try t.expectEqual(Location{ .row = 3, .col = 2 }, doc.location());
    try doc.undo(false);
    doc.select(doc.startOf(2), 0);
    try doc.duplicateLine();
    try t.expectEqualStrings("    中文 long name\nsecond\n    中文 long name\nsecond\n最后一行", doc.text());
    try t.expectEqualStrings("    中文 long name\nsecond\n", doc.selection());
    try t.expectEqual(doc.startOf(2), doc.caret.pos);
    try doc.undo(false);
    try doc.undo(true);
    try t.expectEqual(doc.startOf(2), doc.caret.pos);
    var empty = try Doc.init(t.allocator, "empty", "");
    defer empty.deinit();
    try empty.duplicateLine();
    try t.expectEqualStrings("\n", empty.text());
    try t.expectEqual(1, empty.caret.pos);
}

test "undo before repaint restores folds around an inline text replacement" {
    const t = std.testing;
    var doc = try Doc.init(t.allocator, "ime.zig", "fn run() void {\n    const a = 1;\n    _ = a;\n}\n");
    defer doc.deinit();
    try doc.index.update(&doc);
    try t.expect(doc.index.folds.at(0) != null);
    const pos = doc.at(1, 10);
    doc.select(pos, pos + 1);
    try doc.insert("中文");
    try doc.undo(false);
    try doc.index.update(&doc);
    try t.expect(doc.index.folds.at(0) != null);
    try t.expectEqualStrings("a", doc.selection());
}

test "editing, undo and redo operate on Unicode boundaries" {
    var doc = try init(std.testing.allocator, "a.zig", "a汉🪐\r\nz");
    defer doc.deinit();
    try std.testing.expectEqual(2, doc.lineCount());
    doc.move(doc.endOf(0), false);
    try doc.erase(false, false);
    try std.testing.expectEqualStrings("a汉\nz", doc.text());
    try doc.undo(false);
    try std.testing.expect(!doc.dirty());
    try doc.undo(true);
    doc.move(1, false);
    doc.horizontal(true, false, true);
    try doc.insert("中文");
    try std.testing.expectEqualStrings("a中文\nz", doc.text());
    try doc.undo(false);
    try std.testing.expectEqualStrings("汉", doc.selection());
    try doc.insert("x");
    try doc.undo(true);
    try std.testing.expectEqualStrings("ax\nz", doc.text());
}

test "BOM, CRLF, search wrap and multiline indent round trip" {
    var doc = try init(std.testing.allocator, "a.zig", bom ++ "a\r\nb\r\na");
    defer doc.deinit();
    try std.testing.expect(doc.find("a", false, false));
    try std.testing.expect(doc.find("a", true, false));
    try std.testing.expectEqual(4, doc.caret.anchor);
    doc.select(0, 3);
    try doc.indentLines(false, true);
    try std.testing.expectEqualStrings("// a\n// b\na", doc.text());
    try doc.indentLines(false, true);
    const raw = try doc.encode();
    defer std.testing.allocator.free(raw);
    try std.testing.expectEqualStrings(bom ++ "a\r\nb\r\na", raw);
}

test "auto indent splits braces and bookmarks track inserted lines" {
    var doc = try init(std.testing.allocator, "a.zig", "  {}\nend");
    defer doc.deinit();
    try doc.toggleMark(1);
    doc.move(3, false);
    try doc.newline();
    try std.testing.expectEqualStrings("  {\n    \n  }\nend", doc.text());
    try std.testing.expectEqual(3, doc.bookmarks.items[0]);
    try doc.undo(false);
    try std.testing.expectEqual(1, doc.bookmarks.items[0]);
}

test "indent and comment preserve a backwards selection ending on a line boundary" {
    const t = std.testing;
    var doc = try init(t.allocator, "a.zig", "甲\n乙\n丙");
    defer doc.deinit();
    doc.select(doc.startOf(2), 0);
    try doc.indentLines(false, false);
    try t.expectEqualStrings("  甲\n  乙\n", doc.selection());
    try t.expectEqual(0, doc.caret.pos);
    try doc.indentLines(true, false);
    try doc.indentLines(false, true);
    try t.expectEqualStrings("// 甲\n// 乙\n丙", doc.text());
    try t.expectEqual(doc.startOf(2), doc.caret.anchor);
    try doc.undo(false);
    try t.expectEqualStrings("甲\n乙\n", doc.selection());
}

fn verifyLines(doc: *const Doc) !void {
    var count: usize = 1;
    try std.testing.expectEqual(0, doc.startOf(0));
    for (doc.content.items, 0..) |ch, i| {
        if (ch != '\n') continue;
        try std.testing.expectEqual(i + 1, doc.startOf(count));
        count += 1;
    }
    try std.testing.expectEqual(count, doc.lineCount());
    try std.testing.expectEqual(0, doc.text()[doc.content.items.len]);
}

test "incremental line starts match a full scan after replacements, undo and redo" {
    var doc = try init(std.testing.allocator, "a.zig", "first\n\nlast\n");
    defer doc.deinit();
    const changes = [_][]const u8{ "中\n文", "\n", "", "a\n\nb\n", "z", "🪐" };
    for (0..160) |i| {
        const size = doc.content.items.len + 1;
        doc.select((i * 17) % size, (i * 23 + 1) % size);
        try doc.insert(changes[i % changes.len]);
        try verifyLines(&doc);
    }
    while (doc.history_pos > 0) {
        try doc.undo(false);
        try verifyLines(&doc);
    }
    try std.testing.expectEqualStrings("first\n\nlast\n", doc.text());
    while (doc.history_pos < doc.history.len) {
        try doc.undo(true);
        try verifyLines(&doc);
    }
}

test "merged worktree updates clean tabs once and leaves new unsaved changes intact" {
    const t = std.testing;
    var doc = try Doc.init(t.allocator, "meter.zig", "A\nB\n");
    defer doc.deinit();
    doc.uid = 72;
    doc.move(2, false);
    try doc.adoptMerged(bom ++ "C\r\n合并\r\n");
    try t.expect(doc.uid == 72 and doc.has_bom and doc.crlf and !doc.dirty());
    try t.expectEqualStrings("C\n合并\n", doc.text());
    try t.expectEqual(1, doc.location().row);
    try doc.undo(false);
    try t.expectEqualStrings("A\nB\n", doc.text());
    try t.expect(doc.dirty());
    try t.expectError(error.FileChanged, doc.adoptMerged("D"));
    try t.expectEqualStrings("A\nB\n", doc.text());
}

test "comment markers follow the language and preserve selection, Unicode and CSV data" {
    const t = std.testing;
    for ([_]struct { []const u8, []const u8 }{
        .{ "tool.sh", "  # 中文" },
        .{ "test.ps1", "  # 中文" },
        .{ "pom.xml", "  <!-- 中文 -->" },
        .{ "theme.css", "  /* 中文 */" },
        .{ "main.go", "  // 中文" },
        .{ "main.ll", "  ; 中文" },
        .{ "main.mir", "  # 中文" },
        .{ "data.csv", "  中文" },
    }) |case| {
        var doc = try init(t.allocator, case[0], "  中文\n");
        defer doc.deinit();
        doc.move(5, false);
        try doc.indentLines(false, true);
        try t.expectEqualStrings(case[1], doc.line(0));
        try t.expect(std.unicode.utf8ValidateSlice(doc.text()[0..doc.caret.pos]));
        try doc.indentLines(false, true);
        try t.expectEqualStrings("  中文\n", doc.text());
        try t.expectEqual(5, doc.caret.pos);
    }
    var doc = try init(t.allocator, "pom.xml", "  <a/>\n  <b/>\n");
    defer doc.deinit();
    doc.select(doc.text().len, 0);
    try doc.indentLines(false, true);
    try t.expectEqualStrings("  <!-- <a/> -->\n  <!-- <b/> -->\n", doc.text());
    try doc.indentLines(false, true);
    try t.expectEqualStrings("  <a/>\n  <b/>\n", doc.text());
    try t.expectEqual(0, doc.caret.pos);
    try t.expectEqual(doc.text().len, doc.caret.anchor);
}

test "default and live indentation agree for tabs, newlines, block indent and undo" {
    const t = std.testing;
    var doc = try Doc.init(t.allocator, "sample.cpp", "{}");
    defer doc.deinit();
    doc.move(1, false);
    try doc.newline();
    try t.expectEqualStrings("{\n  \n}", doc.text());
    try doc.undo(false);
    doc.setIndent(3, true);
    doc.move(1, false);
    try doc.indentLines(false, false);
    try t.expectEqualStrings("{  }", doc.text());
    try doc.undo(false);
    doc.move(1, false);
    try doc.newline();
    try t.expectEqualStrings("{\n   \n}", doc.text());
    doc.select(0, doc.text().len);
    try doc.indentLines(false, false);
    try t.expectEqualStrings("   {\n      \n   }", doc.text());
    try doc.indentLines(true, false);
    try t.expectEqualStrings("{\n   \n}", doc.text());
    doc.setIndent(6, false);
    doc.move(0, false);
    try doc.indentLines(false, false);
    try t.expectEqualStrings("\t{\n   \n}", doc.text());
    try t.expectEqual(6, doc.location().col);
    doc.setIndent(2, true);
    try t.expectEqual(2, doc.location().col);
    try t.expectEqualStrings("\t{\n   \n}", doc.text());
}

test "unsupported opens reject opaque data without rejecting unregistered text formats" {
    const t = std.testing;
    const a = t.allocator;
    try t.expectError(error.UnsupportedFileFormat, fromFileBytes(a, "file.zip", "PK\x03\x04\x00"));
    try t.expectError(error.UnsupportedFileFormat, fromFileBytes(a, "bad.png", "not an image"));
    try t.expectError(error.UnsupportedFileFormat, fromFileBytes(a, "manual.pdf", "%PDF-1.7\n"));
    try t.expectError(error.UnsupportedFileFormat, fromFileBytes(a, "file.data", "\xff\xfe"));
    var sample = try fromFileBytes(a, "local.custom", "\xef\xbb\xbf你好\n\tworld");
    defer sample.deinit();
    try t.expect(sample.isText());
    try t.expectEqualStrings("你好\n\tworld", sample.text());

    var dir = t.tmpDir(.{});
    defer dir.cleanup();
    try dir.dir.writeFile(t.io, .{ .sub_path = "bad", .data = "\x00data" });
    const file = try dir.dir.realPathFileAlloc(t.io, "bad", a);
    defer a.free(file);
    try t.expectError(error.UnsupportedFileFormat, openFile(a, t.io, file));
}
