//! A complete cold scan, or fast warm publication followed by validation.
//! The worker never observes the UI's mutable expansion/selection state.
const std = @import("std");
const Index = @import("../editor/file_index.zig");
const Folders = @import("../editor/folders.zig");
const cache = @import("cache.zig");
const Worker = @This();
const Flag = std.atomic.Value(bool);
const Allocator = std.mem.Allocator;
const Result = anyerror!?Index;

a: Allocator,
io: std.Io,
roots: Folders,
file: ?[]const u8,
future: ?std.Io.Future(Result) = null,
cached: ?Index = null,
published: Flag = .init(false),
done: Flag = .init(false),
stop: Flag = .init(false),

pub fn start(a: Allocator, io: std.Io, folders: *const Folders, override: ?[]const u8) !*Worker {
    const self = try a.create(Worker);
    errdefer a.destroy(self);
    var roots = try folders.clone(a);
    errdefer roots.deinit(a);
    const file = if (folders.paths.len != 1) null else if (override) |explicit| try a.dupe(u8, explicit) else try std.fs.path.join(a, &.{ folders.paths[0], ".zide", "cache", "index", "files.bin" });
    errdefer if (file) |path| a.free(path);
    self.* = .{ .a = a, .io = io, .roots = roots, .file = file };
    self.future = try io.concurrent(scan, .{self});
    return self;
}
fn scan(self: *Worker) Result {
    defer self.done.store(true, .release);
    const temporary = @import("zide_ui").Memory.bindTemporary(self.a);
    defer temporary.end();
    var hash: ?u64 = null;
    if (self.file) |file| {
        if (cache.load(self.a, self.io, file, &self.roots)) |cached| {
            hash = cache.fingerprint(&cached);
            self.cached = cached;
            self.published.store(true, .release);
        } else |err| if (err == error.OutOfMemory) return err;
    }
    var tree = Index{};
    errdefer tree.deinit(self.a);
    try tree.scanRoots(self.a, self.io, &self.roots, std.math.maxInt(usize), &self.stop);
    if (self.stop.load(.acquire)) return error.Canceled;
    if (self.file) |file| {
        if (hash != null and hash.? == cache.fingerprint(&tree) and !tree.truncated) {
            tree.deinit(self.a);
            return null;
        }
        // A read-only project still gets a fully usable in-memory index.
        cache.save(self.a, self.io, file, &tree) catch {};
    }
    return tree;
}
pub fn takeCached(self: *Worker) ?Index {
    if (!self.published.swap(false, .acquire)) return null;
    defer self.cached = null;
    return self.cached;
}
pub fn finish(self: *Worker) Result {
    defer self.future = null;
    return self.future.?.await(self.io);
}
pub fn destroy(self: *Worker) void {
    self.stop.store(true, .release);
    if (self.future != null) {
        var result = self.finish() catch null;
        if (result) |*tree| tree.deinit(self.a);
    }
    if (self.cached) |*tree| tree.deinit(self.a);
    self.roots.deinit(self.a);
    if (self.file) |file| self.a.free(file);
    self.a.destroy(self);
}

test "cached file names are published once, then additions and removals replace stale entries" {
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(t.io, .{ .sub_path = "old.cpp", .data = "" });
    const root = try tmp.dir.realPathFileAlloc(t.io, ".", t.allocator);
    defer t.allocator.free(root);
    var folders = try Folders.open(t.allocator, t.io, &.{root});
    defer folders.deinit(t.allocator);
    {
        const cold = try start(t.allocator, t.io, &folders, null);
        defer cold.destroy();
        var tree = (try cold.finish()).?;
        defer tree.deinit(t.allocator);
        try t.expect(cold.takeCached() == null);
        try t.expectEqual(1, tree.entries().len);
        try t.expectEqualStrings("old.cpp", tree.entries()[0].name());
    }
    try tmp.dir.deleteFile(t.io, "old.cpp");
    try tmp.dir.writeFile(t.io, .{ .sub_path = "新文件.hpp", .data = "" });
    {
        const warm = try start(t.allocator, t.io, &folders, null);
        defer warm.destroy();
        var current = (try warm.finish()).?;
        defer current.deinit(t.allocator);
        var stale = warm.takeCached().?;
        defer stale.deinit(t.allocator);
        try t.expect(warm.takeCached() == null);
        try t.expectEqualStrings("old.cpp", stale.entries()[0].name());
        try t.expectEqual(1, current.entries().len);
        try t.expectEqualStrings("新文件.hpp", current.entries()[0].name());
    }
    const same = try start(t.allocator, t.io, &folders, null);
    defer same.destroy();
    try t.expect(try same.finish() == null);
    var tree = same.takeCached().?;
    defer tree.deinit(t.allocator);
    try t.expectEqualStrings("新文件.hpp", tree.entries()[0].name());
}
