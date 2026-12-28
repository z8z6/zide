//! LSP wire format shared by the local stdio servers and the SSH client.
//! This module never executes commands or applies edits from the server.
const std = @import("std");
const paths = @import("../remote/path.zig");
const Allocator = std.mem.Allocator;
const Value = std.json.Value;
pub const Position = struct { line: usize, character: usize };
pub const Range = struct { start: Position, end: Position };
pub const Completion = struct {
    label: []const u8,
    insert: []const u8,
    filter: ?[]const u8 = null,
    from: usize,
    to: usize,
    /// UTF-8 byte offsets relative to insert. A single placeholder can
    /// select the new value without installing a persistent snippet mode.
    selection: ?Selection = null,

    pub const Selection = struct { start: usize, end: usize };

    /// Some servers show a qualified signature and insert a snippet while
    /// asking the editor to filter on just the bare identifier.
    pub fn matches(self: Completion, matching: @import("../matching.zig"), prefix: []const u8) bool {
        return matching.starts(self.filter orelse std.mem.trimStart(u8, self.label, " "), prefix) or
            matching.starts(self.label, prefix) or matching.starts(self.insert, prefix);
    }
};
pub const Definition = struct { relative: []const u8, position: Position };
pub const Query = struct {
    matching: @import("../matching.zig") = .{},
    path: []const u8,
    text: []const u8,
    offset: usize,
    revision: u64,
};
pub const Answer = union(enum) { completion: []const Completion, definition: Definition };

pub fn receive(reader: *std.Io.Reader, a: Allocator) !Value {
    var length: ?usize = null;
    for (0..32) |_| {
        const raw = try reader.takeDelimiter('\n') orelse return error.EndOfStream;
        const line = std.mem.trimEnd(u8, raw, "\r");
        if (line.len == 0) {
            const n = length orelse return error.InvalidLspReply;
            if (n == 0 or n > 16 * 1024 * 1024) return error.InvalidLspReply;
            const data = try a.alloc(u8, n);
            try reader.readSliceAll(data);
            return std.json.parseFromSliceLeaky(Value, a, data, .{}) catch return error.InvalidLspReply;
        }
        const colon = std.mem.findScalar(u8, line, ':') orelse return error.InvalidLspReply;
        if (std.ascii.eqlIgnoreCase(line[0..colon], "Content-Length")) {
            if (length != null) return error.InvalidLspReply;
            length = try std.fmt.parseInt(usize, std.mem.trim(u8, line[colon + 1 ..], " \t"), 10);
        }
    }
    return error.InvalidLspReply;
}

pub fn get(v: Value, key: []const u8) ?Value {
    return if (v == .object) v.object.get(key) else null;
}
/// LSP providers can be enabled by a Boolean or by a set of options.
pub fn supported(caps: Value, key: []const u8) bool {
    const value = get(caps, key) orelse return false;
    return value == .object or (value == .bool and value.bool);
}
pub fn string(v: Value, key: []const u8) ?[]const u8 {
    const field = get(v, key) orelse return null;
    return if (field == .string) field.string else null;
}
pub fn number(v: Value, key: []const u8) ?usize {
    const field = get(v, key) orelse return null;
    if (field != .integer or field.integer < 0 or field.integer > std.math.maxInt(i32)) return null;
    return @intCast(field.integer);
}

const Replacement = struct {
    start: Position,
    end: Position,
    from: usize,
    to: usize,

    fn resolve(range: Value, text: []const u8, line: usize, caret: Position, offset: usize, previous: ?Replacement) ?Replacement {
        const start = parsePosition(get(range, "start") orelse return null) catch return null;
        const end = parsePosition(get(range, "end") orelse return null) catch return null;
        if (start.line != caret.line or end.line != caret.line or start.character > caret.character or end.character < caret.character) return null;
        if (previous) |last| if (std.meta.eql(start, last.start) and std.meta.eql(end, last.end)) return last;
        // Resolve UTF-16 columns only once per repeated edit. A property
        // list can contain hundreds of entries with the same range.
        const from = line + (byteOffset(text[line..], .{ .line = 0, .character = start.character }) catch return null);
        const to = offset + (byteOffset(text[offset..], .{ .line = 0, .character = end.character - caret.character }) catch return null);
        if (to - from > 1024) return null;
        return .{ .start = start, .end = end, .from = from, .to = to };
    }
};

pub fn completions(a: Allocator, q: Query, result: Value) ![]const Completion {
    const list = get(result, "items") orelse result;
    if (list == .null) return &.{};
    if (list != .array) return error.InvalidLspReply;
    if (q.offset > q.text.len) return error.InvalidPosition;
    const caret = try position(q.text, q.offset);
    const start_of_line = if (std.mem.findScalarLast(u8, q.text[0..q.offset], '\n')) |i| i + 1 else 0;
    const defaults = get(result, "itemDefaults") orelse Value.null;
    const default_range = get(defaults, "editRange");
    const default_format = number(defaults, "insertTextFormat") orelse 1;
    var previous: ?Replacement = null;
    var first = q.offset;
    while (first > 0 and (std.ascii.isAlphanumeric(q.text[first - 1]) or q.text[first - 1] == '_')) first -= 1;
    var out: std.ArrayList(Completion) = .empty;
    for (list.array.items) |item| {
        const label = string(item, "label") orelse continue;
        const filter_text = string(item, "filterText");
        const filter = filter_text orelse std.mem.trimStart(u8, label, " ");
        if (label.len > 256 or !paths.printable(label)) continue;
        var from = first;
        var to = q.offset;
        var insert = string(item, "insertText") orelse filter;
        const edit = get(item, "textEdit") orelse Value.null;
        const declared = if (edit == .null) default_range else get(edit, "range") orelse get(edit, "replace") orelse continue;
        if (declared) |range| {
            const bounds = Replacement.resolve(get(range, "replace") orelse range, q.text, start_of_line, caret, q.offset, previous) orelse continue;
            previous = bounds;
            from = bounds.from;
            to = bounds.to;
            insert = string(edit, "newText") orelse string(item, "textEditText") orelse insert;
        }
        // A server can replace a quoted JSON key, an HTML attribute or an
        // entire hyphenated CSS property. Match that prefix, not just its
        // final ASCII word. Matching the label also permits a leading quote.
        const prefix = q.text[from..q.offset];
        var candidate = Completion{ .label = label, .insert = insert, .filter = filter_text, .from = from, .to = to };
        if (!candidate.matches(q.matching, prefix)) continue;
        var sel: ?Completion.Selection = null;
        if ((number(item, "insertTextFormat") orelse default_format) == 2) {
            const plain = try @import("snippet.zig").plain(a, insert);
            if (plain) |p| {
                insert = p.text;
                if (p.start) |start| sel = .{ .start = start, .end = p.end };
            } else insert = filter;
        }
        if (!paths.printable(insert) or insert.len == 0) continue;
        candidate.insert = insert;
        candidate.selection = sel;
        try out.append(a, candidate);
        if (out.items.len == 128) break;
    }
    return out.items;
}

pub fn parsePosition(obj: Value) !Position {
    return .{ .line = number(obj, "line") orelse return error.InvalidLspReply, .character = number(obj, "character") orelse return error.InvalidLspReply };
}
pub fn position(text: []const u8, offset: usize) !Position {
    if (offset > text.len) return error.InvalidPosition;
    const line = if (std.mem.findScalarLast(u8, text[0..offset], '\n')) |last| last + 1 else 0;
    return .{ .line = std.mem.countScalar(u8, text[0..offset], '\n'), .character = try std.unicode.calcUtf16LeLen(text[line..offset]) };
}
test "completion filtering honors casing without lowercasing the edit" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const data = try std.json.parseFromSliceLeaky(Value, a, "[{\"label\":\"sampleRate\"},{\"label\":\"SampleCount\"}]", .{});
    var q = Query{ .path = "input.cpp", .offset = 3, .revision = 1, .text = "Sam" };
    const both = try completions(a, q, data);
    try t.expectEqual(2, both.len);
    try t.expectEqualStrings("sampleRate", both[0].insert);
    q.matching.ignore_case = false;
    const strict = try completions(a, q, data);
    try t.expectEqual(1, strict.len);
    try t.expectEqualStrings("SampleCount", strict[0].insert);
    const qualified = try std.json.parseFromSliceLeaky(Value, a,
        \\[{"label":"Audio.sampleRate()","filterText":"sampleRate","insertText":"this.sampleRate()"}]
    , .{});
    q.matching.ignore_case = true;
    const candidates = try completions(a, q, qualified);
    try t.expectEqual(1, candidates.len);
    try t.expect(candidates[0].matches(q.matching, "SamPLer"));
    try t.expect(!candidates[0].matches(.{ .ignore_case = false }, "SamPLer"));
    try t.expectEqualStrings("this.sampleRate()", candidates[0].insert);
}

/// Convert a sorted stream of UTF-16 positions with a single pass over the text.
pub const PositionCursor = struct {
    byte: usize = 0,
    line: usize = 0,
    character: usize = 0,

    pub fn advance(self: *PositionCursor, text: []const u8, pos: Position) !usize {
        if (pos.line < self.line or (pos.line == self.line and pos.character < self.character)) return error.BackwardsPosition;
        while (self.line < pos.line) {
            const nl = std.mem.findScalarPos(u8, text, self.byte, '\n') orelse return error.InvalidPosition;
            self.byte = nl + 1;
            self.line += 1;
            self.character = 0;
        }
        while (self.character < pos.character) {
            if (self.byte >= text.len or text[self.byte] == '\n') return error.InvalidPosition;
            const n = try std.unicode.utf8ByteSequenceLength(text[self.byte]);
            self.character += if (n == 4) @as(usize, 2) else 1;
            self.byte += n;
        }
        if (self.character != pos.character or self.byte > text.len) return error.InvalidPosition;
        return self.byte;
    }
};

pub fn byteOffset(text: []const u8, pos: Position) !usize {
    var cursor = PositionCursor{};
    return cursor.advance(text, pos);
}

pub fn fileUri(a: Allocator, path: []const u8) ![]const u8 {
    const wire_path = if (std.mem.findScalar(u8, path, '\\') != null)
        try std.mem.replaceOwned(u8, a, path, "\\", "/")
    else
        path;
    var result: std.ArrayList(u8) = .empty;
    try result.appendSlice(a, if (paths.isDrive(wire_path)) "file:///" else "file://");
    const hex = "0123456789ABCDEF";
    for (wire_path) |c| {
        if (std.ascii.isAlphanumeric(c) or std.mem.findScalar(u8, "/-._~:", c) != null) try result.append(a, c) else try result.appendSlice(a, &.{ '%', hex[c >> 4], hex[c & 15] });
    }
    return result.items;
}
pub fn decodeUri(a: Allocator, uri: []const u8) ![]const u8 {
    if (!std.mem.startsWith(u8, uri, "file:///")) return error.OutsideRemoteRoot;
    var out: std.ArrayList(u8) = .empty;
    var i: usize = 7;
    while (i < uri.len) : (i += 1) {
        if (uri[i] == '%') {
            if (i + 3 > uri.len) return error.InvalidLspReply;
            try out.append(a, try std.fmt.parseInt(u8, uri[i + 1 ..][0..2], 16));
            i += 2;
        } else try out.append(a, uri[i]);
    }
    if (out.items.len > 1 and paths.isDrive(out.items[1..])) return out.items[1..];
    return out.items;
}

test "LSP positions count UTF-16 units and file URIs round trip" {
    const t = std.testing;
    const text = "a\n🌷中文 ab";
    try t.expectEqualDeep(Position{ .line = 1, .character = 4 }, try position(text, 12));
    try t.expectEqual(12, try byteOffset(text, .{ .line = 1, .character = 4 }));
    try t.expectError(error.InvalidPosition, byteOffset(text, .{ .line = 1, .character = 1 }));
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    for ([_][]const u8{ "/work/项目 X/a#.zig", "C:/Projects/foo%.zig" }) |path| {
        const a = arena.allocator();
        try t.expectEqualStrings(path, try decodeUri(a, try fileUri(a, path)));
    }
}

pub const Location = struct { path: []const u8, position: Position };
pub fn locationOf(a: Allocator, loc: Value) !Location {
    const uri = string(loc, "uri") orelse string(loc, "targetUri") orelse return error.NoDefinition;
    const range = get(loc, "targetSelectionRange") orelse get(loc, "range") orelse get(loc, "targetRange") orelse return error.InvalidLspReply;
    return .{ .path = try decodeUri(a, uri), .position = try parsePosition(get(range, "start") orelse return error.InvalidLspReply) };
}

pub fn definition(a: Allocator, result: Value) !Location {
    const loc = if (result == .array) (if (result.array.items.len == 0) return error.NoDefinition else result.array.items[0]) else result;
    return locationOf(a, loc);
}

/// A single replacement spanning all edits since the last flush. Keep both
/// ends on UTF-8 boundaries even when two different codepoints share bytes.
pub const Change = struct {
    range: struct { start: Position, end: Position },
    text: []const u8,
};
pub fn diff(old: []const u8, new: []const u8) !Change {
    var left = std.mem.findDiff(u8, old, new) orelse old.len;
    while (left > 0 and left < old.len and old[left] & 0xc0 == 0x80) left -= 1;
    var suffix: usize = 0;
    while (suffix < @min(new.len, old.len) - left and new[new.len - 1 - suffix] == old[old.len - 1 - suffix]) suffix += 1;
    while (suffix > 0 and old[old.len - suffix] & 0xc0 == 0x80) suffix -= 1;
    return .{
        .range = .{ .start = try position(old, left), .end = try position(old, old.len - suffix) },
        .text = new[left .. new.len - suffix],
    };
}

test "UTF-16 incremental edits preserve shared multibyte prefixes, suffixes and newlines" {
    const t = std.testing;
    const before = "abc😀好\n测试\n";
    for ([_][]const u8{ "", "abc😁好\n测试\n", "abc😀好\n不同\n测试\n", before, before ++ "!" }) |after| {
        const d = try diff(before, after);
        const from = try byteOffset(before, d.range.start);
        const to = try byteOffset(before, d.range.end);
        const applied = try std.mem.concat(t.allocator, u8, &.{ before[0..from], d.text, before[to..] });
        defer t.allocator.free(applied);
        try t.expectEqualStrings(after, applied);
    }
}

test "Windows URIs and clangd text edits retain the actual replacement range" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try t.expectEqualStrings("file:///E:/my%20code/a%23.cpp", try fileUri(a, "E:\\my code\\a#.cpp"));
    const raw = try std.json.parseFromSliceLeaky(Value, a,
        \\{"items":[{"label":" size() const","filterText":"size","textEdit":{"newText":"size","range":{"start":{"line":0,"character":2},"end":{"line":0,"character":5}}}}]}
    , .{});
    const items = try completions(a, .{ .path = "a.cpp", .text = "x.siz", .offset = 4, .revision = 0 }, raw);
    try t.expectEqual(1, items.len);
    try t.expectEqualStrings("size", items[0].insert);
    try t.expectEqual(5, items[0].to);
}

test "completion honors hyphenated and quoted replacement prefixes, one editable stop" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const css = try std.json.parseFromSliceLeaky(Value, a,
        \\[{"label":"background-color","insertTextFormat":2,"textEdit":{"newText":"background-color: $1;","range":{"start":{"line":0,"character":2},"end":{"line":0,"character":14}}}}]
    , .{});
    const props = try completions(a, .{ .path = "a.css", .text = "😀background-c", .offset = 16, .revision = 1 }, css);
    try t.expectEqual(1, props.len);
    try t.expectEqual(4, props[0].from);
    try t.expectEqualStrings("background-color: ;", props[0].insert);
    try t.expectEqual(18, props[0].selection.?.start);
    const json = try std.json.parseFromSliceLeaky(Value, a,
        \\[{"label":"enabled","textEdit":{"newText":"\"enabled\"","range":{"start":{"line":0,"character":1},"end":{"line":0,"character":5}}}}]
    , .{});
    const keys = try completions(a, .{ .path = "a.json", .text = "{\"en\":0}", .offset = 4, .revision = 1 }, json);
    try t.expectEqual(1, keys.len);
    try t.expectEqualStrings("\"enabled\"", keys[0].insert);
    try t.expectEqual(5, keys[0].to);
}

test "shared completion defaults replace complete tokens and reject off-line edits" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const html = try std.json.parseFromSliceLeaky(Value, a,
        \\{"itemDefaults":{"insertTextFormat":2,"editRange":{"replace":{"start":{"line":1,"character":1},"end":{"line":1,"character":4}}}},"items":[
        \\ {"label":"div","textEditText":"div$0"},
        \\ {"label":"dialog","textEdit":{"range":{"start":{"line":0,"character":0},"end":{"line":1,"character":4}},"newText":"dialog"}},
        \\ {"label":"diary","textEditText":"diary"}]}
    , .{});
    const entries = try completions(a, .{ .path = "a.htm", .text = "a\n<diq", .offset = 5, .revision = 1 }, html);
    try t.expectEqual(2, entries.len);
    try t.expectEqual(3, entries[0].from);
    try t.expectEqual(6, entries[0].to);
    try t.expectEqualStrings("div", entries[0].insert);
    try t.expectEqual(3, entries[0].selection.?.start);
}
