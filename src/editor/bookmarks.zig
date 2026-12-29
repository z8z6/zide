//! Open documents own their live, edit-tracking line numbers. Only closed
//! files need a snapshot. The panel and the session writer use the same list.
const std = @import("std");
const Doc = @import("document.zig");
const Workspace = @import("workspace.zig");
const Store = @This();
const Allocator = std.mem.Allocator;
const Str = []const u8;
const max_bytes = 4 * 1024 * 1024;

const File = struct {
    path: Str,
    rows: []const usize,

    fn deinit(self: File, a: Allocator) void {
        a.free(self.path);
        a.free(self.rows);
    }
};
const State = struct { version: u8 = 1, files: []const File };

closed: std.ArrayList(File) = .empty,
dirty: bool = false,
save_at: ?u64 = null,
issue: ?anyerror = null,

pub fn deinit(self: *Store, a: Allocator) void {
    for (self.closed.items) |file| file.deinit(a);
    self.closed.deinit(a);
}

pub const Group = struct {
    path: Str,
    rows: []const usize,
    tab: ?usize = null,
};

pub const Iterator = struct {
    ws: *const Workspace,
    tab: usize = 0,
    closed: usize = 0,

    pub fn next(it: *Iterator) ?Group {
        while (it.tab < it.ws.tabs.items.len) {
            const index = it.tab;
            it.tab += 1;
            const doc = &it.ws.tabs.items[index];
            if (doc.bookmarks.items.len != 0)
                return .{ .path = doc.path, .rows = doc.bookmarks.items, .tab = index };
        }
        if (it.closed >= it.ws.bookmarks.closed.items.len) return null;
        const file = it.ws.bookmarks.closed.items[it.closed];
        it.closed += 1;
        return .{ .path = file.path, .rows = file.rows };
    }
};

pub fn groups(ws: *const Workspace) Iterator {
    return .{ .ws = ws };
}

pub const Target = struct { path: Str, row: usize, tab: ?usize };

pub fn target(ws: *const Workspace, index: usize) ?Target {
    var it = groups(ws);
    var remaining = index;
    while (it.next()) |group| {
        if (remaining < group.rows.len)
            return .{ .path = group.path, .row = group.rows[remaining], .tab = group.tab };
        remaining -= group.rows.len;
    }
    return null;
}

pub fn remove(ws: *Workspace, index: usize) !void {
    const mark = target(ws, index) orelse return;
    if (mark.tab) |i| return ws.tabs.items[i].toggleMark(mark.row);
    const i = find(ws, mark.path) orelse return;
    const file = &ws.bookmarks.closed.items[i];
    if (file.rows.len == 1) return forget(ws, mark.path);
    const pos = std.mem.findScalar(usize, file.rows, mark.row) orelse return;
    const rows = try ws.allocator.alloc(usize, file.rows.len - 1);
    @memcpy(rows[0..pos], file.rows[0..pos]);
    @memcpy(rows[pos..], file.rows[pos + 1 ..]);
    ws.allocator.free(file.rows);
    file.rows = rows;
    ws.bookmarks.dirty = true;
}

fn find(ws: *const Workspace, path: Str) ?usize {
    for (ws.bookmarks.closed.items, 0..) |file, i|
        if (ws.folders.equal(path, file.path)) return i;
    return null;
}

fn keep(ws: *Workspace, path: Str, rows: []const usize) !void {
    const a = ws.allocator;
    const name = try a.dupe(u8, path);
    errdefer a.free(name);
    const copy = try a.dupe(usize, rows);
    errdefer a.free(copy);
    try ws.bookmarks.closed.append(a, .{ .path = name, .rows = copy });
}

fn drop(ws: *Workspace, i: usize) void {
    ws.bookmarks.closed.orderedRemove(i).deinit(ws.allocator);
}

pub fn forget(ws: *Workspace, path: Str) void {
    const index = find(ws, path) orelse return;
    drop(ws, index);
    ws.bookmarks.dirty = true;
}

pub fn attach(ws: *Workspace, doc: *Doc) !void {
    if (doc.untitled or !doc.isText()) return;
    const i = find(ws, doc.path) orelse return;
    const rows = ws.bookmarks.closed.items[i].rows;
    // The file could have been shortened outside the editor.
    try doc.bookmarks.ensureUnusedCapacity(doc.allocator, rows.len);
    for (rows) |row| {
        const clamped = @min(row, doc.lineCount() - 1);
        if (doc.bookmarks.getLastOrNull() != clamped) doc.bookmarks.appendAssumeCapacity(clamped);
        if (row != clamped) ws.bookmarks.dirty = true;
    }
    drop(ws, i);
}

pub fn detach(ws: *Workspace, doc: *const Doc) !void {
    if (doc.untitled) return;
    if (doc.bookmarks_changed) ws.bookmarks.dirty = true;
    if (doc.bookmarks.items.len != 0) try keep(ws, doc.path, doc.bookmarks.items);
}

/// No timers or disk access for a workspace whose bookmarks have not moved.
pub fn observe(ws: *Workspace, doc: *Doc, now: u64) void {
    if (!doc.bookmarks_changed) return;
    doc.bookmarks_changed = false;
    if (doc.untitled) return;
    // Save As may replace a previously bookmarked, closed file.
    forget(ws, doc.path);
    ws.bookmarks.dirty = true;
    ws.bookmarks.save_at = now + 350;
}

pub fn load(ws: *Workspace, path: Str) !void {
    var arena = std.heap.ArenaAllocator.init(ws.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const bytes = @import("../storage/config_file.zig").readBytes(a, ws.io, path, null, max_bytes) catch |err| switch (err) {
        error.FileNotFound => return,
        else => return err,
    };
    const state = try std.json.parseFromSliceLeaky(State, a, bytes, .{});
    if (state.version != 1) return error.InvalidBookmarks;
    for (state.files) |file| {
        if (file.path.len == 0 or std.mem.findScalar(u8, file.path, 0) != null or file.rows.len == 0) return error.InvalidBookmarks;
        for (file.rows, 0..) |row, i| {
            if (row == std.math.maxInt(usize) or (i != 0 and file.rows[i - 1] >= row)) return error.InvalidBookmarks;
        }
    }
    for (state.files) |file| {
        const name = if (ws.remote() == null and !std.fs.path.isAbsolute(file.path))
            try std.fs.path.resolve(a, &.{ ws.folders.paths[0], file.path })
        else
            file.path;
        if (find(ws, name) != null) continue;
        const open = ws.findTab(name);
        if (open) |i| if (ws.tabs.items[i].bookmarks.items.len != 0) continue;
        try keep(ws, name, file.rows);
        if (open) |i| try attach(ws, &ws.tabs.items[i]);
    }
}

pub fn save(ws: *Workspace, path: Str) !void {
    var arena = std.heap.ArenaAllocator.init(ws.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var files: std.ArrayList(File) = .empty;
    var it = groups(ws);
    while (it.next()) |group| {
        if (group.tab) |i| if (ws.tabs.items[i].untitled) continue;
        // Keep a single-root project portable. Other roots and SDK files
        // have distinct full paths even when their basenames are identical.
        const relative = ws.remote() == null and ws.folders.paths.len == 1 and ws.folders.owner(group.path) != null;
        try files.append(a, .{ .path = if (relative) ws.relative(group.path) else group.path, .rows = group.rows });
    }
    const bytes = try std.json.Stringify.valueAlloc(a, State{ .files = files.items }, .{});
    if (bytes.len > max_bytes) return error.TooManyBookmarks;
    try @import("../storage/atomic.zig").replace(ws.io, path, bytes, .{ .create_parent = true });
    ws.bookmarks.dirty = false;
    ws.bookmarks.save_at = null;
}
