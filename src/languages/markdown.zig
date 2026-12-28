//! A line-oriented Markdown index. Code fences and inline code never declare
//! headings or links. Slugs remain stable across reindexing, including repeats.
const std = @import("std");
const m = @import("model.zig");
const Allocator = std.mem.Allocator;
const Counts = std.StringHashMapUnmanaged(usize);
const whitespace = " \t\r";

fn slug(a: Allocator, title: []const u8) ![]const u8 {
    var bytes: std.ArrayList(u8) = .empty;
    for (title) |c| {
        if (std.ascii.isAlphanumeric(c) or c >= 128 or c == '-' or c == '_') {
            try bytes.append(a, std.ascii.toLower(c));
        } else if (c == ' ' or c == '\t') try bytes.append(a, '-');
    }
    return bytes.items;
}
fn heading(a: Allocator, index: *m.Index, counts: *Counts, text: []const u8, title: []const u8, level: usize) !void {
    if (title.len == 0 or title.len > 4096) return;
    const base = try slug(a, title);
    if (base.len == 0) return;
    var key = base;
    const entry = try counts.getOrPut(a, base);
    if (!entry.found_existing) {
        entry.value_ptr.* = 1;
    } else {
        while (true) {
            key = try std.fmt.allocPrint(a, "{s}-{d}", .{ base, entry.value_ptr.* });
            entry.value_ptr.* += 1;
            if (!counts.contains(key)) break;
        }
        try counts.put(a, key, 1);
    }
    try index.symbols.append(a, .{
        .name = title,
        .key = key,
        .span = m.Span.of(text, title),
        .kind = 3,
        .detail = try std.fmt.allocPrint(a, "H{d}  ·  #{s}", .{ level, key }),
    });
}

fn labelKey(a: Allocator, value: []const u8) ![]const u8 {
    return std.mem.concat(a, u8, &.{ "[", try std.ascii.allocLowerString(a, std.mem.trim(u8, value, whitespace)), "]" });
}

fn destination(a: Allocator, index: *m.Index, text: []const u8, value: []const u8) !void {
    const raw = std.mem.trim(u8, value, whitespace);
    if (raw.len == 0) return;
    const target = if (raw[0] == '<')
        raw[1 .. std.mem.findScalar(u8, raw, '>') orelse raw.len]
    else
        raw[0 .. std.mem.findAny(u8, raw, whitespace) orelse raw.len];
    if (target.len == 0 or target.len > 4096 or std.mem.findScalar(u8, target, ':') != null or std.mem.startsWith(u8, target, "//")) return;
    const hash = std.mem.findScalar(u8, target, '#') orelse target.len;
    const key = if (hash == target.len) "" else try std.ascii.allocLowerString(a, target[hash + 1 ..]);
    try index.links.append(a, .{
        .key = key,
        .file = target[0..hash],
        .span = m.Span.of(text, target),
        .detail = target,
    });
}

fn run(bytes: []const u8, char: u8) usize {
    var n: usize = 0;
    while (n < bytes.len and bytes[n] == char) n += 1;
    return n;
}
fn parseLinks(a: Allocator, index: *m.Index, text: []const u8, line: []const u8) !void {
    var pos: usize = 0;
    while (pos < line.len) {
        if (line[pos] == '\\') {
            pos += 2;
            continue;
        }
        if (line[pos] == '`') {
            const width = run(line[pos..], '`');
            const end = std.mem.findPos(u8, line, pos + width, line[pos..][0..width]) orelse break;
            pos = end + width;
            continue;
        }
        if (line[pos] != '[') {
            pos += 1;
            continue;
        }
        const start = pos;
        const close = std.mem.findScalarPos(u8, line, pos + 1, ']') orelse break;
        const label = line[pos + 1 .. close];
        pos = close + 1;
        if (pos == line.len) break;
        switch (line[pos]) {
            ':' => if (start == 0 and label.len > 0) {
                const target = std.mem.trim(u8, line[pos + 1 ..], whitespace);
                try index.symbols.append(a, .{ .name = label, .key = try labelKey(a, label), .kind = 14, .span = m.Span.of(text, label), .detail = target });
                try destination(a, index, text, target);
                return;
            },
            '(' => {
                pos += 1;
                const left = pos;
                var nested: usize = 0;
                while (pos < line.len) : (pos += 1) {
                    if (line[pos] == '(') nested += 1;
                    if (line[pos] == ')') {
                        if (nested == 0) break;
                        nested -= 1;
                    }
                }
                try destination(a, index, text, line[left..pos]);
                pos += 1;
            },
            '[' => {
                const end = std.mem.findScalarPos(u8, line, pos + 1, ']') orelse break;
                const ref = if (end == pos + 1) label else line[pos + 1 .. end];
                try index.links.append(a, .{ .span = m.Span.of(text, ref), .key = try labelKey(a, ref), .detail = ref });
                pos = end + 1;
            },
            else => {},
        }
    }
}

pub fn parse(a: Allocator, _: []const u8, text: []const u8, index: *m.Index) !void {
    var counts: Counts = .empty;
    var fence: u8 = 0;
    var width: usize = 0;
    var previous: ?[]const u8 = null;
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |raw| {
        const line = std.mem.trim(u8, raw, whitespace);
        const prior = previous;
        previous = null;
        if (line.len == 0 or std.mem.startsWith(u8, raw, "    ") or raw[0] == '\t') continue;
        if (index.symbols.items.len + index.links.items.len > 50000) break;
        if (fence != 0) {
            if (run(line, fence) == line.len and line.len >= width) fence = 0;
            continue;
        }
        if (line[0] == '`' or line[0] == '~') {
            width = run(line, line[0]);
            if (width >= 3) {
                fence = line[0];
                continue;
            }
        }
        const hashes = run(line, '#');
        if (hashes >= 1 and hashes <= 6 and hashes < line.len and std.ascii.isWhitespace(line[hashes])) {
            var title = std.mem.trim(u8, line[hashes..], whitespace);
            const stripped = std.mem.trimEnd(u8, title, "#");
            if (stripped.len > 0 and std.ascii.isWhitespace(stripped[stripped.len - 1])) title = std.mem.trimEnd(u8, stripped, whitespace);
            try heading(a, index, &counts, text, title, hashes);
        } else if (prior != null and (line[0] == '=' or line[0] == '-') and run(line, line[0]) == line.len) {
            try heading(a, index, &counts, text, prior.?, if (line[0] == '=') 1 else 2);
        } else previous = line;
        try parseLinks(a, index, text, line);
    }
    for (index.links.items) |link| {
        if (link.file.len != 0 or link.key.len == 0 or link.key[0] == '[' or
            std.mem.findScalar(u8, link.key, '%') != null or counts.contains(link.key)) continue;
        if (index.diagnostics.items.len == 100) break;
        try index.diagnostics.append(a, .{
            .span = link.span,
            .severity = 2,
            .message = try std.fmt.allocPrint(a, "Unresolved Markdown heading #{s}", .{link.key}),
        });
    }
}

pub fn complete(a: Allocator, text: []const u8, offset: usize, index: *const m.Index, out: *m.Completions) !void {
    const link = index.linkAt(offset) orelse return;
    if (!std.mem.startsWith(u8, link.key, "[")) return;
    const prefix = text[link.span.start..offset];
    for (index.symbols.items) |item| {
        if (item.kind == 14 and std.ascii.startsWithIgnoreCase(item.name, prefix))
            try out.add(a, .{ .label = item.name, .kind = 18, .span = link.span, .detail = item.detail });
    }
}

pub fn anchors(a: Allocator, text: []const u8, offset: usize, link: m.Link, target: *const m.Index, out: *m.Completions) !void {
    const part = link.span.slice(text);
    const hash = std.mem.findScalar(u8, part, '#') orelse return;
    const span = m.Span{ .start = link.span.start + hash + 1, .end = link.span.end };
    if (offset < span.start) return;
    const prefix = text[span.start..offset];
    for (target.symbols.items) |item| {
        if (item.kind == 3 and std.ascii.startsWithIgnoreCase(item.key, prefix))
            try out.add(a, .{ .label = item.key, .kind = 18, .span = span, .detail = item.name });
        if (out.items.items.len == 128) break;
    }
}

test "Markdown links skip code and follow repeated headings, Unicode and references" {
    const text =
        \\Guide
        \\=====
        \\# Usage
        \\## Usage ##
        \\[u](#usage-1) [go][Manual]
        \\[manual]: guide.md#intro
        \\```zig
        \\# Fake
        \\[bad](#bad)
        \\```
        \\`[bad](#bad)` [bad](#absent)
        \\## 安装步骤
    ;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var index: m.Index = .{};
    try parse(a, "a.md", text, &index);
    try std.testing.expectEqual(5, index.symbols.items.len);
    try std.testing.expectEqual(4, index.links.items.len);
    try std.testing.expectEqualStrings("Usage", index.find("usage-1").?.name);
    try std.testing.expectEqualStrings("安装步骤", index.find("安装步骤").?.name);
    try std.testing.expectEqualStrings("manual", index.find(index.links.items[1].key).?.name);
    try std.testing.expectEqualStrings("guide.md", index.links.items[2].file);
    try std.testing.expectEqual(1, index.diagnostics.items.len);
    var out: m.Completions = .{};
    try anchors(a, text, std.mem.find(u8, text, "#us").? + 3, index.links.items[0], &index, &out);
    try std.testing.expectEqual(2, out.items.items.len);
}
