//! Validate a whole documentFormatting response against the snapshot used by
//! the server. Coordinates are UTF-16. A bad edit rejects the entire response.
const std = @import("std");
const wire = @import("../lsp/protocol.zig");
const Allocator = std.mem.Allocator;
const Value = std.json.Value;

pub const Options = struct {
    tabSize: u8 = 2,
    insertSpaces: bool = true,
    trimTrailingWhitespace: bool = false,
    insertFinalNewline: bool = true,
};

pub fn parameters(a: Allocator, options: Options, extra: []const u8) !Value {
    var obj = Value{ .object = .empty };
    if (extra.len > 0) {
        obj = std.json.parseFromSliceLeaky(Value, a, extra, .{}) catch return error.InvalidFormatterOptions;
        if (obj != .object) return error.InvalidFormatterOptions;
        for (obj.object.values()) |item| switch (item) {
            .integer, .bool, .string => {},
            else => return error.InvalidFormatterOptions,
        };
    }
    inline for (@typeInfo(Options).@"struct".field_names) |field| {
        if (obj.object.contains(field)) return error.DuplicateFormatterOption;
        const value = @field(options, field);
        try obj.object.put(a, field, if (@FieldType(Options, field) == bool) .{ .bool = value } else .{ .integer = value });
    }
    return obj;
}

const Edit = struct {
    start: wire.Position,
    end: wire.Position,
    text: []const u8,

    fn earlier(_: void, lhs: Edit, rhs: Edit) bool {
        if (lhs.start.line != rhs.start.line) return lhs.start.line < rhs.start.line;
        return lhs.start.character < rhs.start.character;
    }
};

fn advance(cursor: *wire.PositionCursor, text: []const u8, pos: wire.Position) !usize {
    return cursor.advance(text, pos) catch |err| switch (err) {
        error.BackwardsPosition => error.OverlappingFormatterEdits,
        else => err,
    };
}

pub fn apply(a: Allocator, text: []const u8, response: Value, limit: usize) ![]const u8 {
    if (response == .null) return text;
    if (response != .array or response.array.items.len > 100_000) return error.InvalidLspReply;
    if (response.array.items.len == 0) return text;
    const edits = try a.alloc(Edit, response.array.items.len);
    defer a.free(edits);
    for (response.array.items, edits) |item, *edit| {
        const range = wire.get(item, "range") orelse return error.InvalidLspReply;
        edit.* = .{
            .start = try wire.parsePosition(wire.get(range, "start") orelse return error.InvalidLspReply),
            .end = try wire.parsePosition(wire.get(range, "end") orelse return error.InvalidLspReply),
            .text = wire.string(item, "newText") orelse return error.InvalidLspReply,
        };
    }
    // Stable sorting preserves the order of insertions at a shared position.
    std.mem.sort(Edit, edits, {}, Edit.earlier);
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(a);
    var cursor = wire.PositionCursor{};
    for (edits) |edit| {
        const prev = cursor.byte;
        const start = try advance(&cursor, text, edit.start);
        _ = try advance(&cursor, text, edit.end);
        if (out.items.len + start - prev + edit.text.len > limit) return error.FileTooLarge;
        try out.appendSlice(a, text[prev..start]);
        try out.appendSlice(a, edit.text);
    }
    if (out.items.len + text.len - cursor.byte > limit) return error.FileTooLarge;
    try out.appendSlice(a, text[cursor.byte..]);
    return try out.toOwnedSlice(a);
}

test "formatting edits are stable and use original UTF-16 offsets across lines" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const result = try std.json.parseFromSliceLeaky(Value, a,
        \\[{"range":{"start":{"line":1,"character":0},"end":{"line":1,"character":1}},"newText":"  "},
        \\ {"range":{"start":{"line":0,"character":3},"end":{"line":0,"character":3}},"newText":"x"},
        \\ {"range":{"start":{"line":0,"character":3},"end":{"line":0,"character":3}},"newText":"y"}]
    , .{});
    const text = "字😀\n\tb\n";
    try t.expectEqualStrings("字😀xy\n  b\n", try apply(a, text, result, 200));
    try t.expectError(error.FileTooLarge, apply(a, text, result, 5));
    try t.expectError(error.InvalidPosition, apply(a, "😀😀\n", result, 200));
    try t.expectError(error.InvalidPosition, apply(a, "a", result, 200));
    const overlap = try std.json.parseFromSliceLeaky(Value, a,
        \\[{"range":{"start":{"line":0,"character":0},"end":{"line":0,"character":2}},"newText":""},
        \\ {"range":{"start":{"line":0,"character":1},"end":{"line":0,"character":3}},"newText":"x"}]
    , .{});
    try t.expectError(error.OverlappingFormatterEdits, apply(a, "abcd", overlap, 100));
    try t.expectError(error.DuplicateFormatterOption, parameters(a, .{}, "{\"insertSpaces\":false}"));
    try t.expectError(error.InvalidFormatterOptions, parameters(a, .{}, "{\"edits\":[]}"));
    const options = try parameters(a, .{ .tabSize = 2 }, "{\"wrapLineLength\":80}");
    try t.expectEqual(2, wire.number(options, "tabSize").?);
    try t.expectEqual(80, wire.number(options, "wrapLineLength").?);
}
