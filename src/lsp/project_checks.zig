//! Discover language services without opening tabs. Each service prefers
//! workspace/diagnostic, otherwise it checks one file at a time.
const std = @import("std");
const registry = @import("../languages/registry.zig");
const Workspace = @import("../editor/workspace.zig");
const Session = @import("session.zig");
const Checks = @This();
const Key = struct { root: usize, service: registry.Server };

/// A large mixed project can contain very few files of a given language.
/// Keep discovery incremental and start a service only once per root.
pub const Discovery = struct {
    tree: ?u64 = null,
    cursor: usize = 0,
    seen: std.AutoHashMapUnmanaged(Key, void) = .empty,

    pub fn deinit(self: *Discovery, a: std.mem.Allocator) void {
        self.seen.deinit(a);
    }

    pub fn more(self: *const Discovery, ws: *const Workspace) bool {
        return self.tree != ws.tree_version or self.cursor < ws.entries().len;
    }

    pub fn next(self: *Discovery, ws: *const Workspace) !?Key {
        if (self.tree != ws.tree_version) {
            self.tree = ws.tree_version;
            self.cursor = 0;
            self.seen.clearRetainingCapacity();
        }
        const limit = @min(ws.entries().len, self.cursor + 512);
        while (self.cursor < limit) {
            const file = ws.entries()[self.cursor];
            self.cursor += 1;
            if (file.folder) continue;
            const service = registry.Language.detect(file.name()).server() orelse continue;
            if (builtinServer(service)) continue;
            const key = Key{ .root = file.root_id, .service = service };
            if (key.root < ws.folders.paths.len and !(try self.seen.getOrPut(ws.allocator, key)).found_existing) return key;
        }
        return null;
    }
};

workspace: bool = false,
tree: ?u64 = null,
cursor: usize = 0,
next_ms: u64 = 0,
revisit: std.ArrayList(usize) = .empty,

pub fn deinit(self: *Checks, a: std.mem.Allocator) void {
    self.revisit.deinit(a);
}

pub fn reset(self: *Checks) void {
    self.tree = null;
}

pub fn closed(self: *Checks, ws: *const Workspace, path: []const u8) !void {
    if (self.tree != ws.tree_version) return;
    const index = ws.findEntry(path) orelse return;
    if (self.workspace) return self.reset();
    if (index >= self.cursor or std.mem.findScalar(usize, self.revisit.items, index) != null) return;
    try self.revisit.append(ws.allocator, index);
}

pub fn busy(self: *const Checks, session: *const Session, ws: *const Workspace) bool {
    if (builtinServer(session.opts.server)) return false;
    return self.tree != ws.tree_version or session.progress.checking.load(.acquire) or
        (!self.workspace and (self.cursor < ws.entries().len or self.revisit.items.len != 0));
}

fn builtinServer(service: registry.Server) bool {
    inline for (comptime std.meta.tags(registry.Builtin)) |mode| {
        if (mode.language().server() == service) return true;
    }
    return false;
}

test "server discovery needs no active tab, skips builtins and deduplicates per root" {
    const t = std.testing;
    var ws = Workspace{ .allocator = t.allocator, .io = t.io, .folders = .{ .paths = &.{ "E:/demo", "E:/app" } } };
    defer ws.deinit();
    for ([_][]const u8{ "E:/demo/data.json", "E:/demo/a.c", "E:/demo/b.hpp", "E:/app/main.cpp", "E:/app/main.zig" }, 0..) |path, i| {
        try ws.files.list.append(t.allocator, .{
            .path = try t.allocator.dupe(u8, path),
            .folder = false,
            .depth = 0,
            .parent = null,
            .root_id = if (i < 3) 0 else 1,
        });
    }
    var discovery = Discovery{};
    defer discovery.deinit(t.allocator);
    try t.expectEqual(Key{ .root = 0, .service = .clangd }, (try discovery.next(&ws)).?);
    try t.expectEqual(Key{ .root = 1, .service = .clangd }, (try discovery.next(&ws)).?);
    try t.expectEqual(Key{ .root = 1, .service = .zig_analyzer }, (try discovery.next(&ws)).?);
    try t.expect(!discovery.more(&ws));
    try t.expectEqual(0, ws.tabs.items.len);
    ws.tree_version += 1;
    try t.expect(discovery.more(&ws));
    try t.expectEqual(Key{ .root = 0, .service = .clangd }, (try discovery.next(&ws)).?);
}

pub fn poll(self: *Checks, session: *Session, ws: *Workspace, now: u64) !void {
    if (ws.scan != null or session.stop.isSet() or session.done.isSet()) return;
    const service = session.opts.server;
    if (builtinServer(service)) return;
    if (session.progress.workspace_failed.load(.acquire)) self.workspace = false;
    if (self.tree != ws.tree_version) {
        if (session.progress.checking.load(.acquire)) return;
        self.tree = ws.tree_version;
        self.cursor = 0;
        self.revisit.clearRetainingCapacity();
        self.next_ms = now + 120;
        if (self.workspace) try session.submit(.workspace_diagnostics);
    }
    if (self.workspace or now < self.next_ms or session.progress.checking.load(.acquire)) return;
    for (0..256) |_| {
        const index = self.revisit.pop() orelse next: {
            if (self.cursor >= ws.entries().len) return;
            self.cursor += 1;
            break :next self.cursor - 1;
        };
        const file = ws.entries()[index];
        if (file.folder or registry.Language.detect(file.name()).server() != service) continue;
        if (!ws.folders.equal(session.opts.root, ws.rootFor(file.path)) or ws.findTab(file.path) != null) continue;
        try session.submit(.{ .check_file = file.path });
        self.next_ms = now + 75;
        return;
    }
}
