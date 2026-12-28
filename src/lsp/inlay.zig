//! Only display labels flow from the server to the document. Never apply
//! textEdits or commands that may accompany an inlay hint or a label part.
const std = @import("std");
const wire = @import("protocol.zig");
const Value = std.json.Value;
const Allocator = std.mem.Allocator;
pub const Range = wire.Range;
pub const Kind = enum { parameter, type_hint };
pub const Features = struct {
    parameters: bool = true,
    types: bool = false,

    pub fn enabled(self: Features) bool {
        return self.parameters or self.types;
    }

    pub fn accepts(self: Features, kind: Kind) bool {
        return switch (kind) {
            .parameter => self.parameters,
            .type_hint => self.types,
        };
    }
};
pub const Hint = struct { position: wire.Position, name: []const u8, kind: Kind = .parameter };
pub const List = std.ArrayList(Hint);
pub const limit = 1024;
pub const max_name = 80;
pub const max_label = 160;

/// A stable block of source rows [first, end). Splitting a long line on
/// screen never changes its block. SignatureHelp has a smaller call budget.
pub const Page = struct {
    first: usize,
    end: usize,

    pub fn at(row: usize, signatures: bool) Page {
        const size: usize = if (signatures) Call.max_calls else 128;
        const first = row - row % size;
        return .{ .first = first, .end = first + size };
    }
};

/// Positional arguments for servers that offer signatures but no inlay hints.
/// Keep this work strictly bounded even for generated source files.
pub const Call = struct {
    pub const max_calls = 32;
    args: [24]wire.Position = undefined,
    count: usize = 0,
};

fn parameterLabel(signature: Value, p: Value) ?[]const u8 {
    const label = wire.get(p, "label") orelse return null;
    if (label == .string) return label.string;
    if (label != .array or label.array.items.len != 2) return null;
    const full = wire.string(signature, "label") orelse return null;
    if (full.len > 8192) return null;
    var offsets: [2]usize = undefined;
    for (label.array.items, &offsets) |v, *offset| {
        if (v != .integer or v.integer < 0 or v.integer > full.len) return null;
        offset.* = wire.byteOffset(full, .{ .line = 0, .character = @intCast(v.integer) }) catch return null;
    }
    if (offsets[0] >= offsets[1]) return null;
    return full[offsets[0]..offsets[1]];
}

pub fn fromSignature(a: Allocator, list: *List, result: Value, call: *const Call) !void {
    const signatures = wire.get(result, "signatures") orelse return;
    if (signatures != .array or signatures.array.items.len == 0) return;
    const selected = wire.number(result, "activeSignature") orelse 0;
    if (selected >= signatures.array.items.len) return;
    const sig = signatures.array.items[selected];
    const params = wire.get(sig, "parameters") orelse return;
    if (params != .array) return;
    var i: usize = 0;
    for (params.array.items) |parameter| {
        if (i >= call.count or list.items.len == limit) break;
        const raw = parameterLabel(sig, parameter) orelse break;
        const label = std.mem.trim(u8, raw, " \t");
        if (std.mem.eql(u8, label, "/")) continue;
        if (label.len == 0 or label[0] == '*') break;
        const name = nameOf(label[0 .. std.mem.findAny(u8, label, ":=") orelse label.len]) orelse break;
        try list.append(a, .{ .position = call.args[i], .name = try a.dupe(u8, name) });
        i += 1;
    }
}

fn nameOf(text: []const u8) ?[]const u8 {
    const name = std.mem.trim(u8, text, " \t:=&");
    if (name.len == 0 or name.len > max_name or std.mem.eql(u8, name, "_")) return null;
    // Parameter names are plain text, including Unicode identifiers.
    if (std.ascii.isDigit(name[0])) return null;
    for (name) |ch| {
        if (ch < 0x80 and !std.ascii.isAlphanumeric(ch) and ch != '_' and ch != '$') return null;
    }
    if (!std.unicode.utf8ValidateSlice(name)) return null;
    return name;
}

fn labelText(label: Value, buf: []u8) ?[]const u8 {
    if (label == .string) return label.string;
    if (label != .array) return null;
    var used: usize = 0;
    for (label.array.items) |part| {
        const value = wire.string(part, "value") orelse return null;
        if (value.len > buf.len - used) return null;
        @memcpy(buf[used..][0..value.len], value);
        used += value.len;
    }
    return buf[0..used];
}

fn kindOf(item: Value, label: []const u8, jdt: bool) ?Kind {
    if (wire.number(item, "kind")) |kind| return switch (kind) {
        1 => .type_hint,
        2 => .parameter,
        else => null,
    };
    // Eclipse omits kind, but uses different syntax for the two labels.
    if (!jdt or wire.get(item, "kind") != null) return null;
    if (std.mem.startsWith(u8, label, ": ")) return .type_hint;
    if (std.mem.endsWith(u8, label, ":")) return .parameter;
    return null;
}

fn typeLabel(label: []const u8, short: *[max_label]u8) ?[]const u8 {
    // Keep the server's punctuation, e.g. Go "int", Zig ": []const u8"
    // or a C++ trailing return type. Never introduce another source line.
    if (label.len == 0 or label.len > 4096 or std.mem.eql(u8, label, ":")) return null;
    for (label) |c| if (std.ascii.isControl(c)) return null;
    if (!std.unicode.utf8ValidateSlice(label)) return null;
    if (label.len <= max_label) return label;
    const ellipsis = "…";
    var end = max_label - ellipsis.len;
    while (label[end] & 0xc0 == 0x80) end -= 1;
    @memcpy(short[0..end], label[0..end]);
    @memcpy(short[end..][0..ellipsis.len], ellipsis);
    return short[0 .. end + ellipsis.len];
}

pub fn parse(a: Allocator, list: *List, result: Value, range: Range, jdt: bool, features: Features) !void {
    if (result != .array or !features.enabled()) return;
    for (result.array.items) |item| {
        if (list.items.len == limit) break;
        const p = wire.parsePosition(wire.get(item, "position") orelse continue) catch continue;
        if (p.line < range.start.line or p.line > range.end.line) continue;
        if (p.line == range.start.line and p.character < range.start.character) continue;
        if (p.line == range.end.line and p.character > range.end.character) continue;
        var buf: [4096]u8 = undefined;
        const label = std.mem.trim(u8, labelText(wire.get(item, "label") orelse continue, &buf) orelse continue, " ");
        const kind = kindOf(item, label, jdt) orelse continue;
        if (!features.accepts(kind)) continue;
        if (kind == .parameter and p.line == range.end.line and p.character == range.end.character) continue;
        var short: [max_label]u8 = undefined;
        const name = switch (kind) {
            .parameter => nameOf(label),
            .type_hint => typeLabel(label, &short),
        } orelse continue;
        try list.append(a, .{ .position = p, .name = try a.dupe(u8, name), .kind = kind });
    }
}

test "parameter hints accept label parts and skip type, out-of-range and malformed hints" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const input =
        \\[
        \\ {"kind":2,"label":"width: ","position":{"line":2,"character":4}},
        \\ {"kind":1,"label":"int","position":{"line":2,"character":4}},
        \\ {"kind":2,"label":[{"value":"高度"},{"value":": "}],"position":{"line":2,"character":8}},
        \\ {"kind":2,"label":"not\ntext","position":{"line":2,"character":8}},
        \\ {"kind":2,"label":"outside","position":{"line":2,"character":12}},
        \\ {"kind":2,"label":"bad","position":{"line":-1,"character":0}},
        \\ {"label":"unknown","position":{"line":2,"character":8}}
        \\]
    ;
    var hints: List = .empty;
    try parse(a, &hints, try std.json.parseFromSliceLeaky(Value, a, input, .{}), .{
        .start = .{ .line = 2, .character = 0 },
        .end = .{ .line = 2, .character = 12 },
    }, false, .{});
    try t.expectEqual(2, hints.items.len);
    try t.expectEqualStrings("width", hints.items[0].name);
    try t.expectEqualStrings("高度", hints.items[1].name);
}

test "type and argument labels are independently selectable, including untagged JDT hints" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const input =
        \\[
        \\ {"kind":1,"label":[{"value":": "},{"value":"[]const 类型","command":{}}],"position":{"line":0,"character":3}},
        \\ {"kind":2,"label":"frames:","position":{"line":0,"character":5}},
        \\ {"kind":1,"label":"int","position":{"line":0,"character":8}},
        \\ {"kind":1,"label":"bad\nline","position":{"line":0,"character":4}},
        \\ {"kind":3,"label":": int","position":{"line":0,"character":2}},
        \\ {"label":"width:","position":{"line":0,"character":6}},
        \\ {"label":": List<T>","position":{"line":0,"character":7}}
        \\]
    ;
    const data = try std.json.parseFromSliceLeaky(Value, a, input, .{});
    const range: Range = .{ .start = .{ .line = 0, .character = 0 }, .end = .{ .line = 0, .character = 8 } };
    var hints: List = .empty;
    try parse(a, &hints, data, range, false, .{ .types = true, .parameters = false });
    try t.expectEqual(2, hints.items.len);
    try t.expectEqual(Kind.type_hint, hints.items[0].kind);
    try t.expectEqualStrings(": []const 类型", hints.items[0].name);
    try t.expectEqualStrings("int", hints.items[1].name);
    hints.clearRetainingCapacity();
    try parse(a, &hints, data, range, true, .{ .types = true });
    try t.expectEqual(5, hints.items.len);
    try t.expectEqualStrings("width", hints.items[3].name);
    try t.expectEqualStrings(": List<T>", hints.items[4].name);
    var short: [max_label]u8 = undefined;
    var oversized: [210]u8 = undefined;
    for (0..70) |i| @memcpy(oversized[3 * i ..][0..3], "类");
    const shortened = typeLabel(&oversized, &short).?;
    try t.expect(std.unicode.utf8ValidateSlice(shortened) and std.mem.endsWith(u8, shortened, "…"));
}
