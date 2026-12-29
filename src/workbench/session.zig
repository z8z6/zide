//! Preferences follow the active installation data root. Local layouts belong
//! to the first project of the workspace, independently of that choice.
const std = @import("std");
const Atomic = @import("../storage/atomic.zig");
const ConfigFile = @import("../storage/config_file.zig");
const Preferences = @import("preferences/store.zig");
const max_layout_bytes = 1024 * 1024;
const Codec = @import("layout/codec.zig");
const Session = @This();
const Allocator = std.mem.Allocator;

const Storage = @import("../storage/paths.zig");
const Workspace = @import("../editor/workspace.zig");

storage: *const Storage,
workspace: []const u8,
bookmark_file: []const u8,
remote: bool,
legacy_layout: ?[]const u8,
legacy_preferences: ?[]const u8,

pub fn init(a: Allocator, storage: *const Storage, ws: anytype, ordinal: usize) !Session {
    const folders = &ws.folders;
    const remote = ws.remote() != null;
    const key = std.hash.Wyhash.hash(ordinal, folders.key);
    const name = try std.fmt.allocPrint(a, "layout-{x}.json", .{key});
    // A single project keeps its layout when moved. Saved workspaces, folder
    // combinations and additional layers must never overwrite one another.
    const simple = folders.file == null and folders.paths.len == 1 and ordinal == 0;
    const workspace = if (remote)
        try std.mem.concat(a, u8, &.{ "remote-", name })
    else if (ws.cacheFor(folders.paths[0])) |dir|
        try std.fs.path.join(a, &.{ dir, name })
    else
        try std.fs.path.join(a, &.{ folders.paths[0], Storage.project_dir, if (simple) "layout.json" else name });
    const legacy = storage.legacy_dir;
    const bookmark_file = if (remote)
        try std.fmt.allocPrint(a, "remote-bookmarks-{x}.json", .{key})
    else
        try std.fs.path.join(a, &.{ std.fs.path.dirname(workspace).?, if (simple and ws.cacheFor(folders.paths[0]) == null)
            "bookmarks.json"
        else
            try std.fmt.allocPrint(a, "bookmarks-{x}.json", .{key}) });
    return .{
        .storage = storage,
        .workspace = workspace,
        .bookmark_file = bookmark_file,
        .remote = remote,
        .legacy_layout = if (legacy) |dir| try std.fs.path.join(a, &.{ dir, name }) else null,
        .legacy_preferences = if (legacy) |dir| try std.fs.path.join(a, &.{ dir, Preferences.file.name }) else null,
    };
}

fn statePath(self: *const Session, a: Allocator, file: []const u8) ![]const u8 {
    if (!self.remote) return file;
    // A remote filesystem path is never a valid local storage destination.
    return std.fs.path.join(a, &.{ self.storage.dir(.config) orelse return error.MissingStateDirectory, file });
}

pub fn loadBookmarks(self: *const Session, ws: *Workspace) !void {
    const path = try self.statePath(ws.allocator, self.bookmark_file);
    defer if (self.remote) ws.allocator.free(path);
    try Workspace.Bookmarks.load(ws, path);
}

pub fn saveBookmarks(self: *const Session, ws: *Workspace, now: ?u64) !void {
    for (ws.tabs.items) |*doc| Workspace.Bookmarks.observe(ws, doc, now orelse 0);
    const store = &ws.bookmarks;
    if (!store.dirty) return;
    if (now) |time| if (time < (store.save_at orelse 0)) return;
    errdefer store.save_at = (now orelse 0) + 30_000;
    const path = try self.statePath(ws.allocator, self.bookmark_file);
    defer if (self.remote) ws.allocator.free(path);
    try Workspace.Bookmarks.save(ws, path);
}

pub fn restore(self: *const Session, app: anytype) !void {
    // Corrupt preferences should not prevent a valid layout from loading.
    var settings_error: ?anyerror = null;
    if (self.storage.dir(.config)) |config| {
        const fallback = if (self.storage.isDefault()) self.legacy_preferences else null;
        if (Preferences.read(app.process.io, app.allocator, config, fallback)) |p| {
            p.apply(app);
        } else |err| {
            if (err != error.FileNotFound) settings_error = err;
        }
    }
    self.loadLayout(app.layer) catch |err| if (err != error.FileNotFound) return err;
    if (settings_error) |err| return err;
}

pub fn saveLayout(self: *const Session, layer: anytype) !void {
    var arena = std.heap.ArenaAllocator.init(layer.allocator);
    defer arena.deinit();
    layer.views.active().capture(layer);
    const book = try Codec.encodeBook(arena.allocator(), &layer.views, layer.ws.tabs.items.len);
    const file = try self.statePath(arena.allocator(), self.workspace);
    const bytes = try std.json.Stringify.valueAlloc(arena.allocator(), book, .{ .whitespace = .indent_2 });
    if (bytes.len > max_layout_bytes) return error.InvalidLayout;
    try Atomic.replace(layer.ws.io, file, bytes, .{ .create_parent = true });
}

pub fn loadLayout(self: *const Session, layer: anytype) !void {
    const a = layer.allocator;
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const tmp = arena.allocator();
    const file = try self.statePath(tmp, self.workspace);
    const bytes = try ConfigFile.readBytes(tmp, layer.ws.io, file, self.legacy_layout, max_layout_bytes);
    const saved = try Codec.parse(arena.allocator(), bytes);
    const docs = layer.ws.tabs.items.len;
    switch (saved) {
        .legacy => |state| {
            // Single-view layouts replace only the mounted page.
            layer.frame.dock = try Codec.decodeLegacy(state, docs, layer.ws.active);
            layer.frame.preset = state.preset;
            layer.browser.grid = state.grid;
            layer.browser.thumbnail_percent = state.thumbnail_percent;
            layer.browser.tree_width = state.tree_width;
            layer.browser.reveal = true;
        },
        .book => |book| {
            const fresh = try Codec.decodeBook(a, book, docs);
            layer.views.deinit(a);
            layer.views = fresh;
            layer.views.active().mount(layer);
            @import("files/browser.zig").reset(&layer.browser, &layer.ws);
        },
    }
}

test {
    _ = Codec;
    _ = Preferences;
}
