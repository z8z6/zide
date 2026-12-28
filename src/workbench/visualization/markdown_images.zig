//! Resolve local Markdown images relative to the document. Never turn a
//! network URL, UNC path or remote document into a local file request.
const std = @import("std");
const Image = @import("zide_ui").Image;
const Workspace = @import("../../editor/workspace.zig");
const Doc = @import("../../editor/document.zig");
const paths = @import("../../workspace/path.zig");
const Cache = @import("../files/image_cache.zig");
const Allocator = std.mem.Allocator;

pub const Source = struct {
    cache: *Cache,
    ws: *const Workspace,

    pub fn get(self: Source, doc: *const Doc, link: []const u8) !?*const Image {
        if (self.ws.remote() != null or self.ws.folders.paths.len == 0) return null;
        const base = self.ws.rootFor(doc.path);
        const folder = if (doc.untitled) base else std.fs.path.dirname(doc.path) orelse base;
        const root = if (paths.contains(base, folder)) base else folder;
        const a = self.ws.allocator;
        const path = resolve(a, root, folder, link) catch return null;
        defer a.free(path);
        return self.cache.get(a, self.ws.io, root, path);
    }
};

fn destination(link: []const u8) []const u8 {
    if (std.mem.startsWith(u8, link, "<")) {
        const stop = std.mem.findScalar(u8, link, '>') orelse return "";
        return link[1..stop];
    }
    // Space + quoted title is not part of the file name.
    for (link, 0..) |ch, i| {
        if (ch == '#' or ch == '?') return link[0..i];
        if ((ch == ' ' or ch == '\t') and i + 1 < link.len and
            (link[i + 1] == '"' or link[i + 1] == '\'' or link[i + 1] == '(')) return link[0..i];
    }
    return link;
}

fn resolve(a: Allocator, root: []const u8, folder: []const u8, link: []const u8) ![]const u8 {
    const raw = destination(link);
    if (raw.len == 0 or raw.len > 4096 or std.mem.startsWith(u8, root, "\\\\") or std.mem.startsWith(u8, root, "//")) return error.NotLocal;
    var buf: [4096]u8 = undefined;
    var i: usize = 0;
    var n: usize = 0;
    while (i < raw.len) : (i += 1) {
        const ch = if (raw[i] == '%' and i + 2 < raw.len) blk: {
            if (!std.ascii.isHex(raw[i + 1]) or !std.ascii.isHex(raw[i + 2])) return error.InvalidEscape;
            const hex = std.fmt.parseInt(u8, raw[i + 1 ..][0..2], 16) catch return error.InvalidEscape;
            i += 2;
            break :blk hex;
        } else if (raw[i] == '\\' and i + 1 < raw.len and std.mem.findScalar(u8, "() ", raw[i + 1]) != null) blk: {
            i += 1;
            break :blk raw[i];
        } else raw[i];
        if (ch < 32) return error.NotLocal;
        buf[n] = if (ch == '\\') '/' else ch;
        n += 1;
    }
    const name = buf[0..n];
    if (!Image.supportsPath(name) or !std.unicode.utf8ValidateSlice(name) or std.mem.startsWith(u8, name, "//")) return error.NotLocal;
    const drive = name.len > 2 and std.ascii.isAlphabetic(name[0]) and name[1] == ':' and name[2] == '/';
    if (std.mem.findScalar(u8, name[if (drive) @as(usize, 2) else 0..], ':') != null) return error.NotLocal;
    const result = if (name[0] == '/') try std.fs.path.resolve(a, &.{ root, name[1..] }) else try std.fs.path.resolve(a, &.{ folder, name });
    errdefer a.free(result);
    if (!paths.descendant(root, result)) return error.NotLocal;
    return result;
}

test "Markdown paths, encoded Chinese and titles stay inside the local project" {
    const t = std.testing;
    const a = t.allocator;
    const root = "E:/sample";
    const folder = "E:/sample/docs";
    const file = try resolve(a, root, folder, "../img/蓝%20图.png \"title\"");
    defer a.free(file);
    try t.expect(paths.equal(file, "E:/sample/img/蓝 图.png"));
    const nested = try resolve(a, root, folder, "<a b (1).PNG> 'title'");
    defer a.free(nested);
    try t.expect(paths.equal(nested, "E:/sample/docs/a b (1).PNG"));
    for ([_][]const u8{ "https://example.test/a.png", "\\\\host\\a.png", "%2f%2fhost/a.png", "file:///C:/a.png", "../../a.png", "../../../sample-other/a.jpg", "D:/b.png", "a.png%00.png", "a.txt" }) |bad| {
        try t.expectError(error.NotLocal, resolve(a, root, folder, bad));
    }
}
