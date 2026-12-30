//! A rename is accepted only if it also covers every location returned by
//! references. Keep this separate from the truncated interactive results list.
const std = @import("std");
const wire = @import("protocol.zig");
const paths = @import("../workspace/path.zig");
const A = std.mem.Allocator;
const Str = []const u8;
const V = std.json.Value;
const invalid = error.InvalidRename;

pub const Edit = struct {
    path: Str,
    start: wire.Position,
    end: wire.Position,
    revision: ?u64 = null,

    fn less(_: void, lhs: Edit, rhs: Edit) bool {
        const order = std.ascii.orderIgnoreCase(lhs.path, rhs.path);
        if (order != .eq) return order == .lt;
        if (lhs.start.line != rhs.start.line) return lhs.start.line < rhs.start.line;
        return lhs.start.character < rhs.start.character;
    }
};

fn filePath(a: A, uri: Str) !Str {
    const path = try wire.decodeUri(a, uri);
    if (path.len < 4 or !std.ascii.isAlphabetic(path[0]) or path[1] != ':' or !std.fs.path.isSep(path[2]) or
        std.mem.findAny(u8, path[2..], ":\x00") != null or !std.unicode.utf8ValidateSlice(path)) return invalid;
    return std.fs.path.resolveAlloc(a, &.{path});
}

fn editsFor(a: A, list: *std.ArrayList(Edit), uri: Str, version: ?V, edits: V, name: Str, open: anytype) !void {
    if (edits != .array) return invalid;
    const path = try filePath(a, uri);
    var revision: ?u64 = null;
    var current: ?i64 = null;
    for (open) |doc| if (paths.equal(doc.path, path)) {
        revision = doc.revision;
        current = doc.version;
        break;
    };
    if (version) |v| if (v != .null and (v != .integer or v.integer != current)) return error.StaleLanguageResult;
    for (edits.array.items) |edit| {
        const replacement = wire.string(edit, "newText") orelse return invalid;
        if (!std.mem.eql(u8, replacement, name) or wire.get(edit, "annotationId") != null) return error.ComplexRename;
        const range = wire.get(edit, "range") orelse return invalid;
        const start = try wire.parsePosition(wire.get(range, "start") orelse return invalid);
        const end = try wire.parsePosition(wire.get(range, "end") orelse return invalid);
        if (start.line != end.line or start.character >= end.character) return invalid;
        try list.append(a, .{ .path = path, .start = start, .end = end, .revision = revision });
    }
}

pub fn parse(a: A, result: V, references: V, name: Str, open: anytype) ![]Edit {
    var list: std.ArrayList(Edit) = .empty;
    if (wire.get(result, "documentChanges")) |changes| {
        if (changes != .array or wire.get(result, "changes") != null) return invalid;
        for (changes.array.items) |change| {
            const doc = wire.get(change, "textDocument") orelse return error.ComplexRename;
            try editsFor(a, &list, wire.string(doc, "uri") orelse return invalid, wire.get(doc, "version"), wire.get(change, "edits") orelse return invalid, name, open);
        }
    } else if (wire.get(result, "changes")) |changes| {
        if (changes != .object) return invalid;
        for (changes.object.keys(), changes.object.values()) |uri, edits| try editsFor(a, &list, uri, null, edits, name, open);
    } else return invalid;
    if (list.items.len == 0 or references != .array or references.array.items.len == 0) return invalid;
    std.mem.sort(Edit, list.items, {}, Edit.less);
    for (references.array.items) |ref| {
        const path = try filePath(a, wire.string(ref, "uri") orelse return invalid);
        const range = wire.get(ref, "range") orelse return invalid;
        const start = try wire.parsePosition(wire.get(range, "start") orelse return invalid);
        const key = Edit{ .path = path, .start = start, .end = start };
        var lo: usize = 0;
        var hi = list.items.len;
        while (lo < hi) {
            const mid = lo + (hi - lo) / 2;
            if (Edit.less({}, list.items[mid], key)) lo = mid + 1 else hi = mid;
        }
        if (lo == list.items.len or Edit.less({}, key, list.items[lo])) return error.IncompleteRename;
    }
    return list.items;
}

test "rename validates every reference and version for both LSP edit formats" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const range = .{ .start = .{ .line = 1, .character = 0 }, .end = .{ .line = 1, .character = 3 } };
    const edits = .{.{ .range = range, .newText = "new" }};
    const uri = "file:///E:/test.cpp";
    const refs = try std.json.parseFromSliceLeaky(V, a, try std.json.Stringify.valueAlloc(a, .{ .{ .uri = uri, .range = range }, .{ .uri = "file:///E:/caller.cpp", .range = range } }, .{}), .{});
    const changes = try std.json.parseFromSliceLeaky(V, a, try std.json.Stringify.valueAlloc(a, .{ .changes = .{ .@"file:///E:/test.cpp" = edits, .@"file:///E:/caller.cpp" = edits } }, .{}), .{});
    const open = [_]struct { path: Str, revision: u64, version: i64 }{.{ .path = "E:/test.cpp", .revision = 10, .version = 3 }};
    try t.expectEqual(2, (try parse(a, changes, refs, "new", open)).len);
    for ([_]i64{ 2, 3 }) |version| {
        const partial = try std.json.parseFromSliceLeaky(V, a, try std.json.Stringify.valueAlloc(a, .{ .documentChanges = .{.{ .textDocument = .{ .uri = uri, .version = version }, .edits = edits }} }, .{}), .{});
        try t.expectError(if (version == 2) error.StaleLanguageResult else error.IncompleteRename, parse(a, partial, refs, "new", open));
    }
}
