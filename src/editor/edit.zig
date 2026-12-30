//! One replacement as seen by all document projections. Columns are UTF-8
//! byte offsets, not screen columns. Only Rows may outlive the notification.
const std = @import("std");
const Edit = @This();

offset: usize,
row: usize,
start: usize,
old_row: usize,
old_end: usize,
new_row: usize,
new_end: usize,
removed: []const u8,
inserted: []const u8,

pub fn init(doc: *const @import("document.zig"), offset: usize, removed: []const u8, inserted: []const u8) Edit {
    const row = doc.rowAt(offset);
    const start = offset - doc.startOf(row);
    const old_row = if (removed.len == 0) row else doc.rowAt(offset + removed.len);
    const added = std.mem.countScalar(u8, inserted, '\n');
    return .{
        .offset = offset,
        .row = row,
        .start = start,
        .old_row = old_row,
        .old_end = offset + removed.len - doc.startOf(old_row),
        .new_row = row + added,
        .new_end = if (added == 0) start + inserted.len else inserted.len - std.mem.findScalarLast(u8, inserted, '\n').? - 1,
        .removed = removed,
        .inserted = inserted,
    };
}

fn atBoundary(e: Edit) bool {
    return e.old_end == 0 and e.new_end == 0;
}

pub fn rows(e: Edit, line_count: usize, byte_count: usize) Rows {
    return .{
        .first = e.row,
        // A complete line inserted before a declaration does not replace
        // the declaration. Its markers and soft wraps can move with it.
        .tail = line_count - e.new_row - @as(usize, @intFromBool(!e.atBoundary())),
        .before = line_count - e.new_row + e.old_row,
        .after = line_count,
        .old_bytes = byte_count - e.inserted.len + e.removed.len,
        .new_bytes = byte_count,
        .prefix_bytes = e.offset,
        .suffix_bytes = byte_count - e.offset - e.inserted.len,
    };
}

/// Keep the common prefix and suffix in whole rows. Taking the shorter of
/// each also works for overlapping edits, an undo, or several edits between
/// paints. Nothing here borrows the text buffer or the undo ring.
pub const Rows = struct {
    first: usize,
    tail: usize,
    before: usize,
    after: usize,
    old_bytes: usize,
    new_bytes: usize,
    prefix_bytes: usize = 0,
    suffix_bytes: usize = 0,

    pub fn merge(prev: Rows, next: Rows) Rows {
        std.debug.assert(prev.after == next.before and prev.new_bytes == next.old_bytes);
        return .{
            .first = @min(prev.first, next.first),
            .tail = @min(prev.tail, next.tail),
            .before = prev.before,
            .after = next.after,
            .old_bytes = prev.old_bytes,
            .new_bytes = next.new_bytes,
            .prefix_bytes = @min(prev.prefix_bytes, next.prefix_bytes),
            .suffix_bytes = @min(prev.suffix_bytes, next.suffix_bytes),
        };
    }
    pub fn oldEnd(r: Rows) usize {
        return r.before - r.tail;
    }
    pub fn newEnd(r: Rows) usize {
        return r.after - r.tail;
    }
    pub fn shiftRow(r: Rows, row: usize) usize {
        std.debug.assert(row >= r.oldEnd());
        return row + r.after - r.before;
    }
    pub fn shiftByte(r: Rows, pos: usize) usize {
        return pos + r.new_bytes - r.old_bytes;
    }

    /// Make room for exactly one record per physical row. The caller
    /// overwrites [first, newEnd) and owns any state inside that interval.
    pub fn moveTail(r: Rows, a: std.mem.Allocator, list: anytype) !void {
        std.debug.assert(list.items.len == r.before);
        if (r.after > r.before) {
            _ = try list.addManyAt(a, r.oldEnd(), r.after - r.before);
        } else if (r.before > r.after) {
            list.replaceRangeAssumeCapacity(r.newEnd(), r.before - r.after, &.{});
        }
    }

    /// A scanner appends replacements after the old sorted records, so the
    /// old range stays readable until the lexer reaches a stable boundary.
    /// Move replacements into place and return the suffix needing rebasing.
    pub fn splice(r: Rows, comptime T: type, list: *std.ArrayList(T), old_len: usize) []T {
        const old = list.items[0..old_len];
        const first = lowerBound(old, r.first);
        const end = lowerBound(old, r.oldEnd());
        return replaceAppended(T, list, old_len, first, end);
    }
};

pub fn replaceAppended(comptime T: type, list: *std.ArrayList(T), old_len: usize, first: usize, end: usize) []T {
    const added = list.items.len - old_len;
    const suffix = old_len - end;
    const new_end = first + added;
    // Most edits preserve the number of records. Do not move the tail
    // (which may contain thousands of minimap rectangles) in that case.
    if (added <= end - first) {
        @memcpy(list.items[first..new_end], list.items[old_len..]);
        list.shrinkRetainingCapacity(old_len);
        if (new_end != end) list.replaceRangeAssumeCapacity(new_end, end - new_end, &.{});
    } else {
        if (end > first) list.replaceRangeAssumeCapacity(first, end - first, &.{});
        if (suffix > 0) std.mem.rotate(T, list.items[first..], suffix);
    }
    return list.items[new_end..];
}

pub fn lowerBound(items: anytype, row: usize) usize {
    var lo: usize = 0;
    var hi = items.len;
    while (lo < hi) {
        const mid = lo + (hi - lo) / 2;
        if (items[mid].row < row) lo = mid + 1 else hi = mid;
    }
    return lo;
}

test "a burst of edits keeps only the common prefix and suffix" {
    const a: Rows = .{ .first = 5, .tail = 4, .before = 10, .after = 12, .old_bytes = 80, .new_bytes = 100 };
    const b: Rows = .{ .first = 2, .tail = 7, .before = 12, .after = 10, .old_bytes = 100, .new_bytes = 90 };
    const change = a.merge(b);
    try std.testing.expectEqual(2, change.first);
    try std.testing.expectEqual(6, change.oldEnd());
    try std.testing.expectEqual(6, change.newEnd());
    try std.testing.expectEqual(78, change.shiftByte(68));
}
