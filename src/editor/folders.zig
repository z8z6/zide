//! Immutable root list and the portable .zide-workspace file. Build a new
//! list before changing an existing workspace, even for multi-select input.
const std = @import("std");
const PathContext = @import("../workspace/path.zig").Context;
const Atomic = @import("../storage/atomic.zig");
const Folders = @This();
const Allocator = std.mem.Allocator;
const Dir = std.Io.Dir;
const Path = std.fs.path;
pub const extension = ".zide-workspace";
const Manifest = struct { version: u32 = 1, folders: []const []const u8 };

arena: std.heap.ArenaAllocator.State = .{},
paths: []const []const u8 = &.{},
labels: []const []const u8 = &.{},
file: ?[]const u8 = null,
name: []const u8 = "",
key: []const u8 = "",
dirty: bool = false,
context: PathContext = .{},

pub fn remote(a: Allocator, path: []const u8, label: []const u8, key: []const u8, sensitive: bool) !Folders {
    var result = try make(a, &.{path}, null, false);
    var arena = result.arena.promote(a);
    errdefer arena.deinit();
    result.name = try std.fmt.allocPrint(arena.allocator(), "SSH · {s} / {s}", .{ label, result.labels[0] });
    result.key = try arena.allocator().dupe(u8, key);
    result.arena = arena.state;
    result.context.sensitive = sensitive;
    return result;
}

pub fn equal(self: *const Folders, a: []const u8, b: []const u8) bool {
    return self.context.eql(a, b);
}

pub fn sameWorkspace(self: *const Folders, other: *const Folders) bool {
    return self.context.sensitive == other.context.sensitive and self.equal(self.key, other.key);
}

pub fn deinit(self: *Folders, a: Allocator) void {
    self.arena.promote(a).deinit();
    self.* = .{};
}

pub fn isManifest(path: []const u8) bool {
    return std.ascii.eqlIgnoreCase(Path.extension(path), extension);
}

pub fn index(self: *const Folders, path: []const u8) ?usize {
    for (self.paths, 0..) |root, i| if (self.equal(root, path)) return i;
    return null;
}

/// Resolve overlapping folders to the most specific root. A prefix must
/// end on a path boundary, including drive roots that already end in '\'.
pub fn owner(self: *const Folders, path: []const u8) ?usize {
    var best: ?usize = null;
    for (self.paths, 0..) |root, i| {
        if (best) |j| if (root.len <= self.paths[j].len) continue;
        if (self.context.contains(root, path)) best = i;
    }
    return best;
}

pub fn relative(self: *const Folders, path: []const u8) []const u8 {
    const i = self.owner(path) orelse return path;
    const len = self.paths[i].len;
    if (self.paths.len > 1 or path.len == len) return path[len - self.labels[i].len ..];
    return path[len + @as(usize, @intFromBool(Path.isSep(path[len]))) ..];
}

fn make(a: Allocator, paths: []const []const u8, file: ?[]const u8, dirty: bool) !Folders {
    if (paths.len == 0) return error.EmptyWorkspace;
    var arena = std.heap.ArenaAllocator.init(a);
    errdefer arena.deinit();
    const tmp = arena.allocator();
    const copied = try tmp.alloc([]const u8, paths.len);
    const labels = try tmp.alloc([]const u8, paths.len);
    for (paths, 0..) |path, i| {
        copied[i] = try tmp.dupe(u8, path);
        const leaf = Path.basename(copied[i]);
        labels[i] = if (leaf.len > 0) leaf else copied[i];
        for (paths, 0..) |other, j| {
            if (i != j and std.ascii.eqlIgnoreCase(leaf, Path.basename(other))) {
                // Same-named roots need context even in compact search results.
                labels[i] = copied[i];
                break;
            }
        }
    }
    const filename = if (file) |path| try tmp.dupe(u8, path) else null;
    const key = filename orelse if (copied.len == 1) copied[0] else try std.mem.join(tmp, "\x00", copied);
    const title = if (filename) |path| Path.stem(path) else if (copied.len == 1) labels[0] else try std.fmt.allocPrint(tmp, "{s} + {d}", .{ labels[0], copied.len - 1 });
    return .{ .arena = arena.state, .paths = copied, .labels = labels, .file = filename, .name = title, .key = key, .dirty = dirty };
}

pub fn clone(self: *const Folders, a: Allocator) !Folders {
    var copy = try make(a, self.paths, self.file, self.dirty);
    copy.context = self.context;
    // A remote title and connection identity cannot be inferred from the
    // folder name. Keep those strings owned by the independent snapshot.
    var arena = copy.arena.promote(a);
    errdefer arena.deinit();
    if (!std.mem.eql(u8, copy.name, self.name)) copy.name = try arena.allocator().dupe(u8, self.name);
    if (!std.mem.eql(u8, copy.key, self.key)) copy.key = try arena.allocator().dupe(u8, self.key);
    copy.arena = arena.state;
    return copy;
}

pub fn open(a: Allocator, io: std.Io, paths: []const []const u8) !Folders {
    const empty: Folders = .{};
    return empty.add(a, io, paths);
}

pub fn add(self: *const Folders, a: Allocator, io: std.Io, paths: []const []const u8) !Folders {
    var scratch = std.heap.ArenaAllocator.init(a);
    defer scratch.deinit();
    const tmp = scratch.allocator();
    var merged: std.ArrayList([]const u8) = .empty;
    try merged.appendSlice(tmp, self.paths);
    next: for (paths) |input| {
        if (input.len == 0 or std.mem.findScalar(u8, input, 0) != null) return error.InvalidWorkspaceFolder;
        const path = try Dir.cwd().realPathFileAlloc(io, input, tmp);
        for (merged.items) |prior| if (self.equal(path, prior)) continue :next;
        const info = try Dir.cwd().statFile(io, path, .{});
        if (info.kind != .directory) return error.InvalidWorkspaceFolder;
        try merged.append(tmp, path);
    }
    if (merged.items.len == 0) return error.EmptyWorkspace;
    if (merged.items.len == self.paths.len) return error.FolderAlreadyAdded;
    return make(a, merged.items, self.file, self.paths.len != 0 or merged.items.len > 1);
}

pub fn remove(self: *const Folders, a: Allocator, i: usize) !Folders {
    if (i >= self.paths.len) return error.InvalidWorkspaceFolder;
    if (self.paths.len == 1) return error.LastWorkspaceFolder;
    const remaining = try a.alloc([]const u8, self.paths.len - 1);
    defer a.free(remaining);
    @memcpy(remaining[0..i], self.paths[0..i]);
    @memcpy(remaining[i..], self.paths[i + 1 ..]);
    return make(a, remaining, self.file, true);
}

pub fn load(a: Allocator, io: std.Io, file: []const u8) !Folders {
    var scratch = std.heap.ArenaAllocator.init(a);
    defer scratch.deinit();
    const tmp = scratch.allocator();
    const full = try Dir.cwd().realPathFileAlloc(io, file, tmp);
    const base = Path.dirname(full) orelse return error.InvalidWorkspace;
    const json = try Dir.cwd().readFileAlloc(io, full, tmp, .limited(1024 * 1024));
    const data = std.json.parseFromSliceLeaky(Manifest, tmp, json, .{}) catch |err| switch (err) {
        error.OutOfMemory => return err,
        else => return error.InvalidWorkspace,
    };
    if (data.version != 1) return error.InvalidWorkspace;
    const paths = try tmp.alloc([]const u8, data.folders.len);
    for (data.folders, paths) |input, *path| {
        if (input.len == 0 or std.mem.findScalar(u8, input, 0) != null) return error.InvalidWorkspaceFolder;
        path.* = try Path.resolveAlloc(tmp, &.{ base, input });
    }
    const source: Folders = .{ .file = full };
    var set = try source.add(a, io, paths);
    set.dirty = false;
    return set;
}

/// Only explicit workspace saves write a manifest. Keep relative paths
/// relative to the manifest (not the editor's current working directory).
pub fn save(self: *Folders, a: Allocator, io: std.Io, file: []const u8) !void {
    if (!isManifest(file)) return error.InvalidWorkspaceName;
    var scratch = std.heap.ArenaAllocator.init(a);
    defer scratch.deinit();
    const tmp = scratch.allocator();
    const cwd = try std.process.currentPathAlloc(io, tmp);
    const full = try Path.resolveAlloc(tmp, &.{ cwd, file });
    const dir = Path.dirname(full) orelse return error.InvalidWorkspaceName;
    const paths = try tmp.alloc([]const u8, self.paths.len);
    for (self.paths, paths) |root, *p| {
        const rel = try Path.relativeAlloc(tmp, cwd, null, dir, root);
        p.* = if (rel.len == 0) "." else rel;
    }
    const bytes = try std.json.Stringify.valueAlloc(tmp, Manifest{ .folders = paths }, .{ .whitespace = .indent_2 });
    if (bytes.len > 1024 * 1024) return error.WorkspaceTooLarge;
    var saved = try make(a, self.paths, full, false);
    errdefer saved.deinit(a);
    try Atomic.replace(io, full, bytes, .{});
    self.deinit(a);
    self.* = saved;
}

test "remote snapshots retain their title, identity and path semantics" {
    const t = std.testing;
    var copy = blk: {
        var roots = try Folders.remote(t.allocator, "/code/Tools", "Lab", "ssh://lab/code/Tools", true);
        defer roots.deinit(t.allocator);
        const snapshot = try roots.clone(t.allocator);
        try t.expect(roots.sameWorkspace(&snapshot));
        break :blk snapshot;
    };
    defer copy.deinit(t.allocator);
    try t.expectEqualStrings("SSH · Lab / Tools", copy.name);
    try t.expectEqualStrings("ssh://lab/code/Tools", copy.key);
    try t.expectEqual(@as(?usize, 0), copy.owner("/code/Tools/main.zig"));
    try t.expect(copy.owner("/code/tools/main.zig") == null);
    try t.expect(!copy.equal("a/b", "a\\b"));
    var other = try Folders.remote(t.allocator, "/code/tools", "Lab", "ssh://lab/code/tools", true);
    defer other.deinit(t.allocator);
    try t.expect(!copy.sameWorkspace(&other));
}
