//! Normalize LSP navigation results on the worker thread. Web and data
//! servers often expose only document symbols and local document links.
const std = @import("std");
const wire = @import("protocol.zig");
const Value = std.json.Value;
const Allocator = std.mem.Allocator;

pub const Hit = struct {
    path: []const u8,
    position: wire.Position,
    name: []const u8,
    kind: usize = 0,

    /// LSP SymbolKind values are wire IDs. Both search views use the same
    /// categories as the local source index.
    pub fn symbolKind(self: Hit) @import("../editor/syntax.zig").SymbolKind {
        return switch (self.kind) {
            5, 10, 11, 23, 26 => .type_name,
            6, 9, 12, 25 => .function,
            else => .constant,
        };
    }
};

const limit = 512;
const max_depth = 64;

/// documentSymbol may return a flat SymbolInformation[] (with locations)
/// or a DocumentSymbol[] tree. Only the latter inherits the current path.
pub fn documentSymbols(a: Allocator, path: []const u8, query: []const u8, result: Value) ![]const Hit {
    if (result == .null) return &.{};
    if (result != .array) return error.InvalidLspReply;
    var hits: std.ArrayList(Hit) = .empty;
    try collect(a, &hits, path, query, result.array.items, 0);
    return hits.items;
}

fn collect(a: Allocator, hits: *std.ArrayList(Hit), path: []const u8, query: []const u8, symbols: []const Value, depth: usize) !void {
    if (depth >= max_depth) return;
    for (symbols) |symbol| {
        if (hits.items.len >= limit) return;
        const name = wire.string(symbol, "name") orelse continue;
        if (name.len <= 1024 and (query.len == 0 or std.ascii.findIgnoreCase(name, query) != null)) {
            if (symbolLocation(a, path, symbol)) |location| {
                try hits.append(a, .{
                    .path = location.path,
                    .position = location.position,
                    .name = name,
                    .kind = wire.number(symbol, "kind") orelse 0,
                });
            }
        }
        // A child can match even when the parent does not.
        if (wire.get(symbol, "children")) |children| {
            if (children == .array) try collect(a, hits, path, query, children.array.items, depth + 1);
        }
    }
}

fn symbolLocation(a: Allocator, path: []const u8, symbol: Value) ?wire.Location {
    if (wire.get(symbol, "location")) |loc| return wire.locationOf(a, loc) catch null;
    const range = wire.get(symbol, "selectionRange") orelse wire.get(symbol, "range") orelse return null;
    const pos = wire.parsePosition(wire.get(range, "start") orelse return null) catch return null;
    return .{ .path = path, .position = pos };
}

fn before(left: wire.Position, right: wire.Position) bool {
    return left.line < right.line or (left.line == right.line and left.character < right.character);
}

/// A link is navigation, never a request to execute a URI. Discard fragments
/// and queries before decoding so escaped '#' in a filename remains intact.
pub fn definitionAtLink(a: Allocator, caret: wire.Position, result: Value) !wire.Location {
    if (result != .array) return error.NoDefinition;
    for (result.array.items) |link| {
        const range = wire.get(link, "range") orelse continue;
        const start = wire.parsePosition(wire.get(range, "start") orelse continue) catch continue;
        const end = wire.parsePosition(wire.get(range, "end") orelse continue) catch continue;
        if (before(caret, start) or !before(caret, end)) continue;
        const target = wire.string(link, "target") orelse continue;
        const uri = target[0 .. std.mem.findAny(u8, target, "?#") orelse target.len];
        const path = wire.decodeUri(a, uri) catch continue;
        return .{ .path = path, .position = .{ .line = 0, .character = 0 } };
    }
    return error.NoDefinition;
}

test "document symbols use selection ranges and search inside nonmatching parents" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const symbols = try std.json.parseFromSliceLeaky(Value, a,
        \\[{"name":"meta","kind":2,"children":[
        \\ {"name":"version","kind":8,"range":{"start":{"line":1,"character":3}},
        \\  "selectionRange":{"start":{"line":1,"character":4}}}]},
        \\ {"name":"other","kind":5,"location":{"uri":"file:///E:/test.zon","range":{"start":{"line":9,"character":8}}}}]
    , .{});
    const filtered = try documentSymbols(a, "E:/test.zon", "Ver", symbols);
    try t.expectEqual(1, filtered.len);
    try t.expectEqualStrings("version", filtered[0].name);
    try t.expectEqual(4, filtered[0].position.character);
    const all = try documentSymbols(a, "E:/test.zon", "", symbols);
    try t.expectEqual(2, all.len);
    try t.expectEqual(9, all[1].position.line);
    try t.expectEqualStrings("E:/test.zon", all[1].path);
}

test "document links are file-only and use half-open UTF-16 ranges" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const links = try std.json.parseFromSliceLeaky(Value, a,
        \\[{"target":"command:foo","range":{"start":{"line":0,"character":1},"end":{"line":0,"character":3}}},
        \\ {"target":"file:///E:/a%23b.css?v=2#foo","range":{"start":{"line":0,"character":4},"end":{"line":0,"character":9}}}]
    , .{});
    try t.expectError(error.NoDefinition, definitionAtLink(a, .{ .line = 0, .character = 2 }, links));
    const loc = try definitionAtLink(a, .{ .line = 0, .character = 4 }, links);
    try t.expectEqualStrings("E:/a#b.css", loc.path);
    try t.expectError(error.NoDefinition, definitionAtLink(a, .{ .line = 0, .character = 9 }, links));
}

test "protocol symbol categories match the local index in every search view" {
    var hit = Hit{ .name = "run", .path = "main.zig", .position = .{ .line = 0, .character = 0 } };
    try std.testing.expectEqual(.constant, hit.symbolKind());
    hit.kind = 12;
    try std.testing.expectEqual(.function, hit.symbolKind());
    hit.kind = 23;
    try std.testing.expectEqual(.type_name, hit.symbolKind());
}
