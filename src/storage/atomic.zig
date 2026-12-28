//! Replace a complete local file. Conflict checks, serialization and limits
//! belong to the caller. Disposable caches may skip the explicit disk sync.
const std = @import("std");

pub const Options = struct {
    create_parent: bool = false,
    sync: bool = true,
};

pub fn replace(io: std.Io, file: []const u8, bytes: []const u8, options: Options) !void {
    const cwd = std.Io.Dir.cwd();
    if (options.create_parent) {
        if (std.fs.path.dirname(file)) |dir| try cwd.createDirPath(io, dir);
    }
    var out = try cwd.createFileAtomic(io, file, .{ .replace = true });
    defer out.deinit(io);
    try out.file.writeStreamingAll(io, bytes);
    if (options.sync) try out.file.sync(io);
    try out.replace(io);
}

test "a replacement creates parents only on request and truncates the previous file" {
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const base = try tmp.dir.realPathFileAlloc(t.io, ".", t.allocator);
    defer t.allocator.free(base);
    const path = try std.fs.path.join(t.allocator, &.{ base, "nested", "data" });
    defer t.allocator.free(path);
    try t.expectError(error.FileNotFound, replace(t.io, path, "none", .{}));
    try replace(t.io, path, "previous", .{ .create_parent = true });
    try replace(t.io, path, "new", .{ .sync = false });
    const data = try tmp.dir.readFileAlloc(t.io, "nested/data", t.allocator, .limited(32));
    defer t.allocator.free(data);
    try t.expectEqualStrings("new", data);
}
