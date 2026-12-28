//! Semantic token protocol. All JSON processing, delta application and
//! coordinate conversion happen on the language session's worker thread.
const std = @import("std");
const wire = @import("protocol.zig");
const supports = wire.supported;
const Allocator = std.mem.Allocator;
const Value = std.json.Value;
const Role = @import("../editor/colors.zig").Role;
pub const Span = @import("../editor/semantic_highlight.zig").Span;

const types = [_][]const u8{
    "namespace", "type",      "class",    "enum",       "interface", "struct",   "typeParameter",
    "parameter", "variable",  "property", "enumMember", "event",     "function", "method",
    "macro",     "keyword",   "modifier", "comment",    "string",    "number",   "regexp",
    "operator",  "decorator",
};
const modifiers = [_][]const u8{
    "declaration", "definition",   "readonly",      "static",         "deprecated", "abstract",
    "async",       "modification", "documentation", "defaultLibrary",
};
pub const capabilities = .{
    .dynamicRegistration = false,
    .requests = .{ .range = true, .full = .{ .delta = true } },
    .tokenTypes = &types,
    .tokenModifiers = &modifiers,
    .formats = .{"relative"},
    .overlappingTokenSupport = false,
    .multilineTokenSupport = false,
    .serverCancelSupport = true,
    .augmentsSyntaxTokens = true,
};

pub const Modes = struct {
    full: bool = false,
    delta: bool = false,
    range: bool = false,

    pub fn enabled(self: Modes) bool {
        return self.full or self.range;
    }
};

pub const Method = enum {
    full,
    delta,
    range,

    pub fn name(self: Method) []const u8 {
        return switch (self) {
            .full => "textDocument/semanticTokens/full",
            .delta => "textDocument/semanticTokens/full/delta",
            .range => "textDocument/semanticTokens/range",
        };
    }
};

pub const Result = struct {
    spans: []const Span,
    method: Method,
    patched: bool,
};

fn roleFor(name: []const u8) ?Role {
    const map = std.StaticStringMap(Role).initComptime(.{
        .{ "namespace", .namespace_name }, .{ "module", .namespace_name },
        .{ "type", .type_name },           .{ "class", .type_name },
        .{ "enum", .type_name },           .{ "interface", .type_name },
        .{ "struct", .type_name },         .{ "typeParameter", .type_name },
        .{ "union", .type_name },          .{ "typeAlias", .type_name },
        .{ "concept", .type_name },        .{ "parameter", .parameter },
        .{ "variable", .variable },        .{ "property", .field },
        .{ "field", .field },              .{ "enumMember", .enum_member },
        .{ "event", .field },              .{ "function", .function },
        .{ "method", .function },          .{ "macro", .macro },
        .{ "keyword", .keyword },          .{ "modifier", .keyword },
        .{ "comment", .comment },          .{ "string", .literal },
        .{ "number", .number },            .{ "regexp", .literal },
        .{ "operator", .punctuation },     .{ "decorator", .builtin },
        .{ "builtin", .builtin },          .{ "constant", .readonly },
        .{ "errorTag", .special },         .{ "label", .special },
    });
    return map.get(name);
}

/// Indices and modifier bits are assigned by the individual server. Never
/// assume that its legend has the same order as the client's advertised list.
pub const Legend = struct {
    modes: Modes = .{},
    roles: []const ?Role = &.{},
    readonly: u32 = 0,

    pub fn from(a: Allocator, caps: Value) !Legend {
        const provider = wire.get(caps, "semanticTokensProvider") orelse return .{};
        const legend = wire.get(provider, "legend") orelse return .{};
        const names = wire.get(legend, "tokenTypes") orelse return .{};
        if (names != .array or names.array.items.len == 0 or names.array.items.len > 65536) return .{};
        const modes = Modes{
            .full = supports(provider, "full"),
            .range = supports(provider, "range"),
            .delta = supports(wire.get(provider, "full") orelse .null, "delta"),
        };
        if (!modes.enabled()) return .{};
        const roles = try a.alloc(?Role, names.array.items.len);
        var mask: u32 = 0;
        for (roles, names.array.items) |*role, name| role.* = if (name == .string) roleFor(name.string) else null;
        if (wire.get(legend, "tokenModifiers")) |mods| {
            if (mods == .array) for (mods.array.items, 0..) |name, i| {
                if (i >= 32) break;
                if (name == .string and std.mem.eql(u8, name.string, "readonly")) mask |= @as(u32, 1) << @intCast(i);
            };
        }
        return .{ .modes = modes, .roles = roles, .readonly = mask };
    }

    pub fn deinit(self: Legend, a: Allocator) void {
        a.free(self.roles);
    }

    fn classify(self: Legend, index: u32, flags: u32) ?Role {
        if (index >= self.roles.len) return null;
        const role = self.roles[index] orelse return null;
        if (role == .variable and flags & self.readonly != 0) return .readonly;
        return role;
    }
};

const stride = 5;
const max_words = stride * 200_000;
const max_edits = 32_768;
const invalid = error.InvalidSemanticTokens;

fn readWords(out: []u32, values: []const Value) !void {
    for (out, values) |*word, val| {
        if (val != .integer or val.integer < 0 or val.integer > std.math.maxInt(u32)) return invalid;
        word.* = @intCast(val.integer);
    }
}

const Edit = struct {
    start: usize,
    end: usize,
    insert: []const Value,

    fn before(_: void, a: Edit, b: Edit) bool {
        if (a.start != b.start) return a.start < b.start;
        return a.end < b.end;
    }
};

/// Edits refer to offsets in the old integer array, not token indices. Even
/// one word can change. Stable sorting permits multiple inserts at one index.
fn patch(a: Allocator, tmp: Allocator, old: []const u32, changes: []const Value) ![]u32 {
    if (changes.len > max_edits) return invalid;
    const edits = try tmp.alloc(Edit, changes.len);
    defer tmp.free(edits);
    var removed: usize = 0;
    var inserted: usize = 0;
    for (changes, edits) |change, *edit| {
        const at = wire.number(change, "start") orelse return invalid;
        const len = wire.number(change, "deleteCount") orelse return invalid;
        if (at > old.len or len > old.len - at) return invalid;
        const data = wire.get(change, "data") orelse Value.null;
        const insert: []const Value = switch (data) {
            .array => data.array.items,
            .null => &.{},
            else => return invalid,
        };
        edit.* = .{ .start = at, .end = at + len, .insert = insert };
        removed += len;
        inserted += insert.len;
        if (removed > old.len or inserted > max_words) return invalid;
    }
    const total = old.len - removed + inserted;
    if (total > max_words or total % stride != 0) return invalid;
    std.mem.sort(Edit, edits, {}, Edit.before);
    var src: usize = 0;
    for (edits) |edit| {
        if (edit.start < src) return invalid;
        src = edit.end;
    }
    const result = try a.alloc(u32, total);
    errdefer a.free(result);
    src = 0;
    var dest: usize = 0;
    for (edits) |edit| {
        const keep = edit.start - src;
        @memcpy(result[dest..][0..keep], old[src..edit.start]);
        dest += keep;
        try readWords(result[dest..][0..edit.insert.len], edit.insert);
        dest += edit.insert.len;
        src = edit.end;
    }
    @memcpy(result[dest..], old[src..]);
    return result;
}

/// One forward UTF-16 walk, even for heavily tokenized lines. The relative
/// start column is based on the previous token's start, not its end.
fn decode(out: Allocator, legend: Legend, text: []const u8, words: []const u32) ![]const Span {
    const spans = try out.alloc(Span, words.len / stride);
    var size: usize = 0;
    var cursor = wire.PositionCursor{};
    var column: usize = 0;
    var i: usize = 0;
    while (i < words.len) : (i += stride) {
        const tok = words[i..][0..stride];
        const row = cursor.line + tok[0];
        column = if (tok[0] == 0) column + tok[1] else tok[1];
        const start = try cursor.advance(text, .{ .line = row, .character = column });
        if (tok[2] == 0) continue;
        const end = try cursor.advance(text, .{ .line = row, .character = column + tok[2] });
        const role = legend.classify(tok[3], tok[4]) orelse continue;
        spans[size] = .{ .start = @intCast(start), .end = @intCast(end), .role = role };
        size += 1;
    }
    return spans[0..size];
}

/// Only the language worker owns the raw delta base. It is replaced *after*
/// decoding succeeds. A range result is never a valid delta base.
pub const Cache = struct {
    words: []const u32 = &.{},
    id: ?[]const u8 = null,

    pub fn clear(self: *Cache, a: Allocator) void {
        a.free(self.words);
        if (self.id) |id| a.free(id);
        self.* = .{};
    }

    pub fn method(self: Cache, modes: Modes, range: bool) Method {
        if (range and modes.range) return .range;
        return if (modes.delta and self.id != null) .delta else .full;
    }

    pub fn accept(self: *Cache, a: Allocator, scratch: Allocator, out: Allocator, legend: Legend, text: []const u8, via: Method, body: Value) !Result {
        const edits = wire.get(body, "edits");
        var result = Result{ .method = via, .spans = &.{}, .patched = edits != null };
        if (body == .null) {
            self.clear(a);
            return result;
        }
        const id = if (legend.modes.delta and via != .range) wire.string(body, "resultId") else null;
        if (id) |key| if (key.len > 4096) return invalid;
        const values = wire.get(body, "data");
        if (edits != null and (via != .delta or self.id == null or values != null or edits.? != .array)) return invalid;
        const reuse = edits != null and edits.?.array.items.len == 0;
        const words: []const u32 = if (reuse)
            self.words
        else if (edits) |list|
            try patch(a, scratch, self.words, list.array.items)
        else blk: {
            const data = values orelse return invalid;
            if (data != .array or data.array.items.len > max_words or data.array.items.len % stride != 0) return invalid;
            const words = try a.alloc(u32, data.array.items.len);
            errdefer a.free(words);
            try readWords(words, data.array.items);
            break :blk words;
        };
        errdefer if (!reuse) a.free(words);
        result.spans = try decode(out, legend, text, words);
        const new_id = if (id) |key| try a.dupe(u8, key) else null;
        if (reuse) self.words = &.{};
        self.clear(a);
        if (new_id) |key| self.* = .{ .words = words, .id = key } else a.free(words);
        return result;
    }
};

fn fixture(a: Allocator, raw: []const u8) !Value {
    return std.json.parseFromSliceLeaky(Value, a, raw, .{});
}

test "semantic tokens honor the legend, Unicode positions and unsorted word-level edits" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const tmp = arena.allocator();
    const legend = try Legend.from(t.allocator, try fixture(tmp,
        \\{"semanticTokensProvider":{"full":{"delta":true},"range":true,"legend":{"tokenTypes":["property","customType","parameter","variable","function"],"tokenModifiers":["static","readonly"]}}}
    ));
    defer legend.deinit(t.allocator);
    var cache = Cache{};
    defer cache.clear(t.allocator);
    try t.expect(legend.modes.range and legend.modes.full and legend.modes.delta);
    try t.expectEqual(Method.full, cache.method(legend.modes, false));
    const source = "😀中文 sample x\n\tcall(args)";
    const first = try cache.accept(t.allocator, tmp, tmp, legend, source, .full, try fixture(tmp,
        \\{"resultId":"a","data":[0,2,2,1,0, 0,3,6,0,0, 0,7,1,3,2, 1,1,4,4,0, 0,5,4,2,0]}
    ));
    try t.expectEqual(4, first.spans.len);
    for (first.spans, [_][]const u8{ "sample", "x", "call", "args" }, [_]Role{ .field, .readonly, .function, .parameter }) |span, expected, role| {
        try t.expectEqualStrings(expected, source[span.start..span.end]);
        try t.expectEqual(role, span.role);
    }
    try t.expectEqual(Method.delta, cache.method(legend.modes, false));
    // Change just a type index, remove a token and insert a replacement.
    const second = try cache.accept(t.allocator, tmp, tmp, legend, source, .delta, try fixture(tmp,
        \\{"resultId":"b","edits":[{"start":20,"deleteCount":5},{"start":8,"deleteCount":1,"data":[2]},{"start":20,"deleteCount":0,"data":[0,5,4,3,0]}]}
    ));
    try t.expect(second.patched);
    try t.expectEqualStrings("b", cache.id.?);
    try t.expectEqual(Role.parameter, second.spans[0].role);
    try t.expectEqual(Role.variable, second.spans[3].role);
    // UTF-16 positions are unchanged, but the byte offsets have moved.
    const moved = "xx中文 sample x\n\tcall(args)";
    const third = try cache.accept(t.allocator, tmp, tmp, legend, moved, .delta, try fixture(tmp,
        \\{"resultId":"c","edits":[]}
    ));
    try t.expectEqualStrings("sample", moved[third.spans[0].start..third.spans[0].end]);
    try t.expectEqualStrings("c", cache.id.?);
    const replacement = try cache.accept(t.allocator, tmp, tmp, legend, source, .delta, try fixture(tmp,
        \\{"data":[1,1,4,4,0]}
    ));
    try t.expect(!replacement.patched);
    try t.expectEqualStrings("call", source[replacement.spans[0].start..replacement.spans[0].end]);
    try t.expectEqual(Method.full, cache.method(legend.modes, false));
    const chunk = try cache.accept(t.allocator, tmp, tmp, legend, source, .range, try fixture(tmp,
        \\{"resultId":"not-a-base","data":[1,1,4,4,0]}
    ));
    try t.expectEqual(Method.range, chunk.method);
    try t.expect(cache.id == null and cache.words.len == 0);
}

test "malformed semantic deltas cannot replace the last successful base" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const tmp = arena.allocator();
    const legend = try Legend.from(t.allocator, try fixture(tmp,
        \\{"semanticTokensProvider":{"full":{"delta":true},"legend":{"tokenTypes":["function"]}}}
    ));
    defer legend.deinit(t.allocator);
    const text = "😀hash";
    var cache = Cache{};
    defer cache.clear(t.allocator);
    _ = try cache.accept(t.allocator, tmp, tmp, legend, text, .full, try fixture(tmp,
        \\{"resultId":"good","data":[0,2,4,0,0]}
    ));
    for ([_][]const u8{
        \\{"edits":[{"start":6,"deleteCount":0}]}
        ,
        \\{"edits":[{"start":0,"deleteCount":1}]}
        ,
        \\{"edits":[{"start":1,"deleteCount":1,"data":[1]},{"start":1,"deleteCount":1,"data":[1]}]}
        ,
        \\{"edits":[{"start":0,"deleteCount":1,"data":[-1]}]}
        ,
        \\{"data":[0,1,2,0,0]}
        ,
        \\{"data":[0,2,55,0,0]}
        ,
        \\{"data":[0,2,3,0,0,0,1,2,0,0]}
        ,
        \\{"edits":"bad"}
        ,
    }) |bad| {
        const answer = try fixture(tmp, bad);
        if (cache.accept(t.allocator, tmp, tmp, legend, text, .delta, answer)) |_| return error.ExpectedInvalidDelta else |_| {}
        try t.expectEqualStrings("good", cache.id.?);
        try t.expectEqualSlices(u32, &.{ 0, 2, 4, 0, 0 }, cache.words);
    }
    _ = try cache.accept(t.allocator, tmp, tmp, legend, text, .full, .null);
    try t.expect(cache.id == null);
    try t.expect(!(try Legend.from(t.allocator, .null)).modes.enabled());
}
