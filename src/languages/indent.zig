//! Whitespace edits collected by the native parsers. Byte offsets refer to
//! the original document and are converted to UTF-16 only for changed spans.
const std = @import("std");
const m = @import("model.zig");
const Indent = @This();
const Allocator = std.mem.Allocator;
pub const Options = @import("../format/edits.zig").Options;
pub const Edit = struct { range: m.Range, newText: []const u8 };

a: Allocator,
lines: m.Lines,
options: Options,
eol: []const u8,
edits: std.ArrayList(Edit) = .empty,
spaces: [193]?[]const u8 = @splat(null),
bytes: usize = 0,
discard: bool = false,

pub fn init(a: Allocator, lines: m.Lines, options: Options) !Indent {
    if (options.tabSize == 0 or options.tabSize > 16) return error.InvalidParams;
    const eol: []const u8 = if (std.mem.findScalar(u8, lines.text, '\n')) |at| if (at > 0 and lines.text[at - 1] == '\r') "\r\n" else "\n" else "\n";
    return .{ .a = a, .lines = lines, .options = options, .eol = eol };
}
fn gap(self: *Indent, depth: usize, line_break: bool) ![]const u8 {
    if (self.spaces[depth] == null) {
        const count = depth * @as(usize, if (self.options.insertSpaces) self.options.tabSize else 1);
        const buf = try self.a.alloc(u8, count + self.eol.len);
        @memcpy(buf[0..self.eol.len], self.eol);
        @memset(buf[self.eol.len..], if (self.options.insertSpaces) ' ' else '\t');
        self.spaces[depth] = buf;
    }
    return self.spaces[depth].?[if (line_break) 0 else self.eol.len..];
}
fn add(self: *Indent, start: usize, end: usize, value: []const u8) !void {
    if (self.discard or std.mem.eql(u8, self.lines.text[start..end], value)) return;
    self.bytes += value.len;
    if (self.edits.items.len >= 16384 or self.bytes > 4 * 1024 * 1024) {
        self.discard = true;
        return;
    }
    try self.edits.append(self.a, .{ .range = self.lines.range(.{ .start = start, .end = end }), .newText = value });
}

/// Script syntax is line-sensitive. Only structural XML containers may
/// introduce line breaks between adjacent tags.
pub fn before(self: *Indent, offset: usize, depth: usize, between_tags: bool) !void {
    const text = self.lines.text;
    var start = offset;
    while (start > 0 and (text[start - 1] == ' ' or text[start - 1] == '\t')) start -= 1;
    const line_break = start > 0 and text[start - 1] != '\n';
    if (line_break and (!between_tags or text[start - 1] != '>')) return;
    try self.add(start, offset, try self.gap(depth, line_break));
}

/// Called only at a physical newline visited outside any quoted string,
/// multiline comment or whitespace-sensitive XML content.
pub fn trailing(self: *Indent, offset: usize) !void {
    if (!self.options.trimTrailingWhitespace) return;
    const text = self.lines.text;
    const end = if (offset > 0 and text[offset - 1] == '\r') offset - 1 else offset;
    var left = end;
    while (left > 0 and (text[left - 1] == ' ' or text[left - 1] == '\t')) left -= 1;
    if (left < end and (left == 0 or text[left - 1] != '\\')) try self.add(left, end, "");
}
pub fn finish(self: *Indent) ![]const Edit {
    const text = self.lines.text;
    if (self.options.insertFinalNewline and text.len != 0 and text[text.len - 1] != '\n') try self.add(text.len, text.len, self.eol);
    return if (self.discard) &.{} else self.edits.items;
}

pub fn applyForTest(self: *Indent) ![]const u8 {
    const bytes = try std.json.Stringify.valueAlloc(self.a, try self.finish(), .{});
    const response = try std.json.parseFromSliceLeaky(std.json.Value, self.a, bytes, .{});
    return @import("../format/edits.zig").apply(self.a, self.lines.text, response, 4 * 1024 * 1024);
}
