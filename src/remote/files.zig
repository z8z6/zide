//! Common wire representation for both SFTP and the Zig agent.
const std = @import("std");
const paths = @import("path.zig");
const filter = @import("../workspace/filter.zig");
const Allocator = std.mem.Allocator;
pub const max_bytes = 4 * 1024 * 1024;
pub const max_nodes = 4096;
pub const max_depth = 12;
pub const Entry = struct {
    path: []const u8, // workspace-relative
    folder: bool,
    size: u64 = 0,
    modified: i64 = 0,
    pub fn before(_: void, a: Entry, b: Entry) bool {
        if (a.folder != b.folder) return a.folder;
        if (std.ascii.eqlIgnoreCase(a.path, b.path)) return std.mem.lessThan(u8, a.path, b.path);
        return std.ascii.lessThanIgnoreCase(a.path, b.path);
    }
};

pub const Tree = struct { items: []const Entry, truncated: bool = false };
pub const Match = struct { path: []const u8, row: usize, offset: usize, preview: []const u8 };
pub const Results = struct { items: []const Match, truncated: bool = false };

/// The same bounds and lexical ordering are applied on both ends.
pub const Walker = struct {
    a: Allocator,
    entries: std.ArrayList(Entry) = .empty,
    truncated: bool = false,
    path_bytes: usize = 0,

    pub fn visit(self: *Walker, backend: anytype, dir: []const u8, depth: usize) anyerror!void {
        if (depth > max_depth or self.entries.items.len >= max_nodes) {
            self.truncated = true;
            return;
        }
        var scratch = std.heap.ArenaAllocator.init(self.a);
        defer scratch.deinit();
        const children = try backend.children(scratch.allocator(), dir);
        if (children.truncated) self.truncated = true;
        std.mem.sort(Entry, children.items, {}, Entry.before);
        for (children.items) |child| {
            if (self.entries.items.len >= max_nodes or self.path_bytes + child.path.len > 2 * 1024 * 1024) {
                self.truncated = true;
                break;
            }
            var item = child;
            item.path = try self.a.dupe(u8, child.path);
            self.path_bytes += item.path.len;
            try self.entries.append(self.a, item);
            if (child.folder) self.visit(backend, item.path, depth + 1) catch |err| switch (@as(anyerror, err)) {
                error.AccessDenied, error.FileNotFound => self.truncated = true,
                else => return err,
            };
        }
    }
    pub fn scan(a: Allocator, backend: anytype) !Tree {
        var self = Walker{ .a = a };
        try self.visit(backend, "", 0);
        return .{ .items = self.entries.items, .truncated = self.truncated };
    }
};

pub const Children = struct {
    items: []Entry,
    truncated: bool = false,

    pub fn allowed(name: []const u8, folder: bool, windows: bool) bool {
        if (!paths.component(name, windows) or name[0] == '.') return false;
        return if (folder) !filter.ignoredFolder(name) else filter.isTextFile(name);
    }
};

pub fn search(a: Allocator, scratch: Allocator, backend: anytype, files: []const Entry, query: []const u8) !Results {
    if (query.len == 0 or query.len > 512 or !paths.printable(query)) return error.InvalidQuery;
    var hits: std.ArrayList(Match) = .empty;
    var bytes: u64 = 0;
    var skipped = false;
    for (files) |entry| {
        if (entry.folder) continue;
        if (entry.size > max_bytes) {
            skipped = true;
            continue;
        }
        var temp = std.heap.ArenaAllocator.init(scratch);
        defer temp.deinit();
        const data = backend.read(temp.allocator(), entry.path) catch |err| switch (@as(anyerror, err)) {
            error.FileNotFound, error.AccessDenied, error.FileTooLarge, error.NotUtf8Text => {
                skipped = true;
                continue;
            },
            else => return err,
        };
        bytes += data.len;
        if (bytes > 64 * 1024 * 1024) return .{ .items = hits.items, .truncated = true };
        if (!std.unicode.utf8ValidateSlice(data)) continue;
        var lines = std.mem.splitScalar(u8, data, '\n');
        var row: usize = 0;
        while (lines.next()) |line| : (row += 1) {
            const col = std.mem.find(u8, line, query) orelse continue;
            var end = @min(line.len, 256);
            while (end < line.len and line[end] & 0xc0 == 0x80) end -= 1;
            try hits.append(a, .{ .path = try a.dupe(u8, entry.path), .row = row, .offset = col, .preview = try a.dupe(u8, std.mem.trim(u8, line[0..end], " \t\r")) });
            if (hits.items.len == 128) return .{ .items = hits.items, .truncated = true };
        }
    }
    return .{ .items = hits.items, .truncated = skipped };
}
