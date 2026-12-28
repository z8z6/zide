//! Index source locations while a local output stream is appended. Only
//! paths are owned here; message text borrows the corresponding log line.
const std = @import("std");
const Workspace = @import("workspace.zig");
const Problem = @import("problem_scan.zig").Problem;
const Severity = @FieldType(Problem, "severity");
const Index = @This();
const Allocator = std.mem.Allocator;
const Str = []const u8;
const Link = struct {
    line: usize,
    end: usize,
    issue: Problem,
    current: bool = true,

    pub fn inProject(self: Link, ws: *const Workspace) bool {
        return ws.folders.owner(self.issue.path) != null and
            (ws.findTab(self.issue.path) != null or ws.findEntry(self.issue.path) != null);
    }
};

cwd: Str = "",
links: std.ArrayList(Link) = .empty,
generation: u64 = 0,

pub fn clear(self: *Index, a: Allocator, keep_directory: bool) void {
    if (!keep_directory) {
        a.free(self.cwd);
        self.cwd = "";
    }
    if (self.links.items.len != 0) self.generation +%= 1;
    for (self.links.items) |link| a.free(link.issue.path);
    self.links.deinit(a);
    self.links = .empty;
}

pub fn discardPrefix(self: *Index, a: Allocator, count: usize) void {
    var keep: usize = 0;
    for (self.links.items) |link| {
        if (link.line < count) {
            a.free(link.issue.path);
            continue;
        }
        self.links.items[keep] = link;
        self.links.items[keep].line -= count;
        self.links.items[keep].end -= count;
        keep += 1;
    }
    if (keep != self.links.items.len) self.generation +%= 1;
    self.links.shrinkRetainingCapacity(keep);
}

pub fn invalidate(self: *Index, ws: *const Workspace, file: Str) void {
    for (self.links.items) |*link| {
        if (link.current and ws.folders.equal(link.issue.path, file)) {
            link.current = false;
            self.generation +%= 1;
        }
    }
}

pub fn add(self: *Index, a: Allocator, line: usize, text: Str) !void {
    var item = parse(text) orelse {
        // Compiler source excerpts and caret markers belong to the same
        // message. Never capture a later, unrelated command or summary.
        if (self.links.items.len > 0 and text.len > 0 and (text[0] == ' ' or text[0] == '\t')) {
            const last = &self.links.items[self.links.items.len - 1];
            if (line == last.end and line - last.line < 16) {
                last.end += 1;
                self.generation +%= 1;
            }
        }
        return;
    };
    if (self.cwd.len == 0 and !std.fs.path.isAbsolute(item.path)) return;
    item.path = try std.fs.path.resolveAlloc(a, &.{ self.cwd, item.path });
    errdefer a.free(item.path);
    try self.links.append(a, .{ .line = line, .end = line + 1, .issue = item });
    self.generation +%= 1;
}

pub fn at(self: *const Index, ws: *const Workspace, line: usize) ?Problem {
    var lo: usize = 0;
    var hi = self.links.items.len;
    while (lo < hi) {
        const mid = lo + (hi - lo) / 2;
        const link = self.links.items[mid];
        if (line < link.line) {
            hi = mid;
        } else if (line >= link.end) {
            lo = mid + 1;
        } else return if (link.inProject(ws)) link.issue else null;
    }
    return null;
}

fn number(raw: Str) ?usize {
    const n = std.mem.trim(u8, raw, " \t");
    if (n.len == 0) return null;
    for (n) |c| if (!std.ascii.isDigit(c)) return null;
    const one_based = std.fmt.parseInt(u32, n, 10) catch return null;
    return if (one_based == 0) null else one_based - 1;
}

fn level(text: Str) ?Severity {
    for ([_]Str{ "error", "fatal error", "错误", "致命错误" }) |prefix| {
        if (label(text, prefix)) return .err;
    }
    if (label(text, "warning") or label(text, "警告")) return .warning;
    if (label(text, "note") or label(text, "注意")) return .info;
    return null;
}

fn label(text: Str, prefix: Str) bool {
    return text.len > prefix.len and (text[prefix.len] == ':' or text[prefix.len] == ' ') and
        std.ascii.startsWithIgnoreCase(text, prefix);
}

fn parse(raw: Str) ?Problem {
    var text = std.mem.trim(u8, raw, " \t\r");
    if (std.mem.findScalar(u8, text, 0) != null or std.mem.startsWith(u8, text, "$ ")) return null;
    // MSBuild prefixes parallel jobs with e.g. "1>".
    if (std.mem.findScalar(u8, text, '>')) |i| {
        if (number(text[0..i]) != null) text = std.mem.trimStart(u8, text[i + 1 ..], " \t");
    }
    for (text, 0..) |ch, i| {
        if (ch != ':' or i < 3) continue;
        const message = std.mem.trimStart(u8, text[i + 1 ..], " \t");
        const severity = level(message) orelse continue;
        var prefix = std.mem.trimEnd(u8, text[0..i], " \t");
        const msvc = std.mem.endsWith(u8, prefix, ")");
        var row: usize = 0;
        var col: usize = 0;
        if (msvc) {
            const start = std.mem.findScalarLast(u8, prefix, '(') orelse continue;
            var fields = std.mem.splitScalar(u8, prefix[start + 1 .. prefix.len - 1], ',');
            row = number(fields.first()) orelse continue;
            if (fields.next()) |field| col = number(field) orelse continue;
            prefix = prefix[0..start];
        } else {
            const last = std.mem.findScalarLast(u8, prefix, ':') orelse continue;
            row = number(prefix[last + 1 ..]) orelse continue;
            prefix = prefix[0..last];
            if (std.mem.findScalarLast(u8, prefix, ':')) |prev| {
                if (number(prefix[prev + 1 ..])) |line| {
                    col = row;
                    row = line;
                    prefix = prefix[0..prev];
                } else if (prev != 1) continue;
            }
        }
        const path = std.mem.trim(u8, prefix, " \t\"");
        if (path.len == 0) return null;
        return .{ .path = path, .row = row, .col = col, .unit = if (msvc) .visual else .byte, .message = message, .severity = severity };
    }
    return null;
}

test "source links distinguish drive letters, parentheses and diagnostic prefixes" {
    const t = std.testing;
    const zig = parse("src/main.zig:23:12: error: expected type 'u32'").?;
    try t.expectEqualStrings("src/main.zig", zig.path);
    try t.expectEqual(22, zig.row);
    try t.expectEqual(11, zig.col);
    const cpp = parse("E:\\folder (1)\\lib.cpp:8: warning: not used").?;
    try t.expectEqualStrings("E:\\folder (1)\\lib.cpp", cpp.path);
    try t.expectEqual(7, cpp.row);
    try t.expectEqual(0, cpp.col);
    const cl = parse("1>E:\\测试 目录\\test.cpp(6,17): error C2065: 'x': undeclared identifier").?;
    try t.expectEqualStrings("E:\\测试 目录\\test.cpp", cl.path);
    try t.expectEqual(5, cl.row);
    try t.expectEqual(16, cl.col);
    try t.expectEqual(.err, parse("main.cc(2): 致命错误 C1083: 找不到文件").?.severity);
    for ([_]Str{ "error: unknown", "file:0: error: bad", "file:0:2: error: bad", "$ echo file:1:2: error: fake" }) |line| try t.expect(parse(line) == null);
}
