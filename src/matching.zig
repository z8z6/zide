//! User-facing text matching. File identity and identifier resolution use
//! the filesystem's and the language's own rules, independent of this option.
const std = @import("std");
const Match = @This();

ignore_case: bool = true,

/// Matching and highlighting use UTF-8 byte offsets. Fold one scalar at a
/// time without expanding text or moving any file / selection boundaries.
fn folded(bytes: []const u8) ?u21 {
    if ((std.unicode.utf8ByteSequenceLength(bytes[0]) catch return null) != bytes.len) return null;
    const cp = std.unicode.utf8Decode(bytes) catch return null;
    if (cp > 0xffff) return cp;
    const upper = std.os.windows.toUpperWtf16(@intCast(cp));
    return if ((std.unicode.utf8CodepointSequenceLength(upper) catch return null) == bytes.len) upper else cp;
}

/// Compact search keys keep the input's byte length. Invalid UTF-8 in a
/// filename is preserved and never decoded as an unchecked string.
pub fn pathKey(text: []const u8, out: []u8) []const u8 {
    var i: usize = 0;
    while (i < text.len) {
        const ch = text[i];
        if (ch >= 0xc0) {
            const n = std.unicode.utf8ByteSequenceLength(ch) catch 1;
            if (i + n <= text.len) {
                if (folded(text[i..][0..n])) |upper| {
                    _ = std.unicode.utf8Encode(upper, out[i..][0..n]) catch unreachable;
                    i += n;
                    continue;
                }
            }
        }
        out[i] = if (ch == '\\') '/' else std.ascii.toLower(ch);
        i += 1;
    }
    return out[0..text.len];
}

pub fn equal(self: Match, text: []const u8, query: []const u8) bool {
    if (!self.ignore_case) return std.mem.eql(u8, text, query);
    if (text.len != query.len) return false;
    var i: usize = 0;
    while (i < query.len) {
        const ch = query[i];
        if (ch < 0x80) {
            if (std.ascii.toLower(ch) != std.ascii.toLower(text[i])) return false;
            i += 1;
            continue;
        }
        const n = std.unicode.utf8ByteSequenceLength(ch) catch return false;
        if (i + n > query.len) return false;
        const a = query[i..][0..n];
        const b = text[i..][0..n];
        if (!std.mem.eql(u8, a, b) and (folded(a) orelse return false) != (folded(b) orelse return false)) return false;
        i += n;
    }
    return true;
}

pub fn starts(self: Match, text: []const u8, query: []const u8) bool {
    return text.len >= query.len and self.equal(text[0..query.len], query);
}

pub fn find(self: Match, text: []const u8, query: []const u8) ?usize {
    return self.findFrom(text, 0, query);
}

pub fn findFrom(self: Match, text: []const u8, at: usize, query: []const u8) ?usize {
    if (at > text.len or query.len > text.len - at) return null;
    if (query.len == 0) return at;
    if (!self.ignore_case) return std.mem.findPos(u8, text, at, query);
    // Stay on the standard library's fast path for ASCII identifiers.
    for (query) |ch| {
        if (ch >= 0x80) break;
    } else return std.ascii.findIgnoreCasePos(text, at, query);
    var i = at;
    while (i <= text.len - query.len) : (i += 1) {
        if (text[i] & 0xc0 != 0x80 and self.starts(text[i..], query)) return i;
    }
    return null;
}

pub fn last(self: Match, text: []const u8, query: []const u8) ?usize {
    if (!self.ignore_case) return std.mem.findLast(u8, text, query);
    if (query.len > text.len) return null;
    var i = text.len - query.len;
    while (true) {
        if (self.starts(text[i..], query)) return i;
        if (i == 0) return null;
        i -= 1;
    }
}

pub fn count(self: Match, text: []const u8, query: []const u8) usize {
    if (query.len == 0) return 0;
    var n: usize = 0;
    var at: usize = 0;
    while (self.findFrom(text, at, query)) |offset| {
        n += 1;
        at = offset + query.len;
    }
    return n;
}

test "find, highlight, reverse wrap and completion use one case policy" {
    const t = std.testing;
    const insensitive = Match{};
    const exact = Match{ .ignore_case = false };
    const text = "见 Foo foo FOO";
    try t.expectEqual(3, insensitive.count(text, "foo"));
    try t.expectEqual(1, exact.count(text, "foo"));
    try t.expectEqual(2, insensitive.count("École éCOLE", "école"));
    try t.expectEqual(1, exact.count("École éCOLE", "École"));
    try t.expectEqual("中文 ".len, insensitive.findFrom("中文 Привет", 1, "пРИВЕТ").?);
    try t.expectEqual("Δ ".len, insensitive.last("Δ δ", "Δ").?);
    try t.expect(!insensitive.starts("中", "é"));
    try t.expect(!insensitive.starts("🌞", "汉"));
    try t.expectEqual("见 Foo foo ".len, insensitive.last(text, "foo").?);
    try t.expectEqual("见 Foo ".len, exact.last(text, "foo").?);
    try t.expect(insensitive.starts("sampleRate", "SAMPLER"));
    try t.expect(!exact.starts("sampleRate", "SAMPLER"));
    try t.expectEqual(0, insensitive.count("abc", ""));
    try t.expectEqual(1, insensitive.last("aaa", "aa").?);
}
