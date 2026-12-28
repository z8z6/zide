//! Immutable, packed path-search data built on the index worker. Eliminate
//! impossible subsequences with one mask check before touching path bytes.
const std = @import("std");
const Allocator = std.mem.Allocator;
const Names = @This();
const pathKey = @import("../matching.zig").pathKey;
const Record = struct {
    mask: u64,
    name_mask: u64,
    start: u32,
    name: u16,
    length: u16,
    id: u32,
    parent: u32,
};
records: []Record = &.{},
ordered: []u32 = &.{},
bytes: []u8 = &.{},

fn leaf(self: *const Names, i: u32) []const u8 {
    const rec = self.records[i];
    return self.bytes[rec.start..][rec.name..rec.length];
}
fn before(self: *const Names, l: u32, r: u32) bool {
    return switch (std.mem.order(u8, self.leaf(l), self.leaf(r))) {
        .lt => true,
        .gt => false,
        .eq => l < r,
    };
}

fn bit(ch: u8) u64 {
    return @as(u64, 1) << @as(u6, @truncate(ch));
}

pub fn build(a: Allocator, entries: anytype, folders: anytype) !Names {
    var count: usize = 0;
    var size: usize = 0;
    for (entries) |*entry| {
        if (entry.folder) continue;
        count += 1;
        size += folders.relative(entry.path).len;
    }
    if (size > std.math.maxInt(u32) or entries.len > std.math.maxInt(u32)) return error.IndexTooLarge;
    const records = try a.alloc(Record, count);
    errdefer a.free(records);
    const bytes = try a.alloc(u8, size);
    errdefer a.free(bytes);
    const ordered = try a.alloc(u32, count);
    errdefer a.free(ordered);
    var cursor: usize = 0;
    var next: usize = 0;
    for (entries, 0..) |*entry, id| {
        if (entry.folder) continue;
        const rel = folders.relative(entry.path);
        if (rel.len > std.math.maxInt(u16)) return error.NameTooLong;
        var mask: u64 = 0;
        var name_mask: u64 = 0;
        var base: usize = 0;
        for (pathKey(rel, bytes[cursor..]), 0..) |value, j| {
            if (value == '/') {
                base = j + 1;
                name_mask = 0;
            } else name_mask |= bit(value);
            mask |= bit(value);
        }
        records[next] = .{ .mask = mask, .name_mask = name_mask, .start = @intCast(cursor), .name = @intCast(base), .length = @intCast(rel.len), .id = @intCast(id), .parent = if (entry.parent) |p| @intCast(p + 1) else 0 };
        ordered[next] = @intCast(next);
        next += 1;
        cursor += rel.len;
    }
    const result = Names{ .records = records, .bytes = bytes, .ordered = ordered };
    std.mem.sortUnstable(u32, ordered, &result, before);
    return result;
}

pub fn deinit(self: *Names, a: Allocator) void {
    a.free(self.bytes);
    a.free(self.records);
    a.free(self.ordered);
    self.* = .{};
}

pub const Query = struct {
    key: []const u8,
    mask: u64,
    pub fn init(q: []const u8, buf: []u8) Query {
        var mask: u64 = 0;
        const key = pathKey(q, buf);
        for (key) |ch| mask |= bit(ch);
        return .{ .key = key, .mask = mask };
    }
    fn score(self: Query, text: []const u8) usize {
        if (self.key.len > text.len) return 0;
        var match: usize = 0;
        var bonus: usize = 0;
        const last = text.len - self.key.len;
        for (text, 0..) |ch, i| {
            // Combining contiguous and subsequence matching avoids building
            // a separate substring skip table for every candidate.
            if (ch == self.key[0] and i <= last and text[i + self.key.len - 1] == self.key[self.key.len - 1] and std.mem.eql(u8, text[i..][0..self.key.len], self.key))
                return if (text.len == self.key.len) 150 else if (i == 0) 112 else @as(usize, 92) - @min(24, i);
            if (match == self.key.len or self.key.len > 64) continue;
            if (ch != self.key[match]) continue;
            if (i == 0 or !std.ascii.isAlphanumeric(text[i - 1])) bonus += 3;
            match += 1;
        }
        return if (match == self.key.len) @as(usize, 36) + @min(bonus, 15) else 0;
    }
};

/// The sink can stop early (e.g. when filling the empty-query page).
pub fn search(self: *const Names, query: Query, sink: anytype) void {
    if (query.key.len != 0) {
        var lo: usize = 0;
        var hi: usize = self.ordered.len;
        while (lo < hi) {
            const mid = lo + (hi - lo) / 2;
            if (std.mem.order(u8, self.leaf(self.ordered[mid]), query.key) == .lt) lo = mid + 1 else hi = mid;
        }
        for (self.ordered[lo..]) |i| {
            const name = self.leaf(i);
            if (!std.mem.startsWith(u8, name, query.key)) break;
            if (!sink.addFile(self.records[i].id, if (name.len == query.key.len) 150 else 112)) return;
        }
    }
    // A plain query ranks all matching basenames before path-only matches.
    // Once the last row already has a basename, it is safe to skip all
    // directory bytes. A path query must match its directory portion in
    // the parent. Siblings are consecutive, so check this only once.
    const prefix = if (std.mem.findScalarLast(u8, query.key, '/')) |i| query.key[0 .. i + 1] else "";
    var parent: ?u32 = null;
    var valid_prefix = false;
    for (self.records) |record| {
        if (query.key.len == 0) {
            if (!sink.addFile(record.id, 1)) break;
            continue;
        }
        if (record.mask & query.mask != query.mask) continue;
        const rel = self.bytes[record.start..][0..record.length];
        const score = if (prefix.len != 0) blk: {
            if (parent != record.parent) {
                parent = record.parent;
                var matched: usize = 0;
                for (rel[0..record.name]) |ch| {
                    if (ch == prefix[matched]) matched += 1;
                    if (matched == prefix.len) break;
                }
                valid_prefix = matched == prefix.len;
            }
            if (!valid_prefix) continue;
            break :blk query.score(rel);
        } else blk: {
            const base = if (record.name_mask & query.mask == query.mask) query.score(rel[record.name..]) else 0;
            if (base >= 112) continue;
            if (base != 0) break :blk base;
            if (record.name == 0 or !sink.canImprove(35)) continue;
            break :blk @min(35, query.score(rel) -| 19);
        };
        if (score != 0) _ = sink.addFile(record.id, score);
    }
}
