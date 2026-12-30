//! The root directory is pinned for the lifetime of the SSH session. Walk
//! intermediate components by handle without following directory symlinks.
const std = @import("std");
const windows = @import("builtin").os.tag == .windows;
const files = @import("../remote/files.zig");
const paths = @import("../remote/path.zig");
const protocol = @import("protocol.zig");
const Dir = std.Io.Dir;
const Allocator = std.mem.Allocator;
const Storage = @This();

io: std.Io,
root: Dir,

pub fn open(io: std.Io, root: []const u8) !Storage {
    try paths.validateRoot(root, windows);
    return .{ .io = io, .root = try Dir.cwd().openDir(io, root, .{}) };
}
pub fn close(self: *Storage) void {
    self.root.close(self.io);
}

fn directory(self: *Storage, path: []const u8, iterate: bool) !Dir {
    var dir = try self.root.openDir(self.io, ".", .{ .iterate = iterate, .follow_symlinks = false });
    errdefer dir.close(self.io);
    if (path.len != 0) {
        try paths.validateRelative(path, windows);
        var parts = std.mem.splitScalar(u8, path, '/');
        while (parts.next()) |part| {
            const next = try dir.openDir(self.io, part, .{ .iterate = iterate, .follow_symlinks = false });
            dir.close(self.io);
            dir = next;
        }
    }
    return dir;
}

const Parent = struct {
    dir: Dir,
    name: []const u8,

    fn regular(self: Parent, io: std.Io) !Dir.Stat {
        const stat = try self.dir.statFile(io, self.name, .{ .follow_symlinks = false });
        if (stat.kind != .file) return error.AccessDenied;
        return stat;
    }
    fn read(self: Parent, io: std.Io, a: Allocator) ![]const u8 {
        const stat = try self.regular(io);
        if (stat.size > files.max_bytes) return error.FileTooLarge;
        const file = try self.dir.openFile(io, self.name, .{ .allow_directory = false, .follow_symlinks = false });
        defer file.close(io);
        var buffer: [8192]u8 = undefined;
        var reader = file.readerStreaming(io, &buffer);
        const data = reader.interface.allocRemaining(a, .limited(files.max_bytes)) catch |err| switch (err) {
            error.StreamTooLong => return error.FileTooLarge,
            else => return err,
        };
        if (!std.unicode.utf8ValidateSlice(data) or std.mem.findScalar(u8, data, 0) != null) return error.NotUtf8Text;
        return data;
    }
};

fn parent(self: *Storage, path: []const u8) !Parent {
    try paths.validateRelative(path, windows);
    const slash = std.mem.findScalarLast(u8, path, '/');
    return .{ .dir = try self.directory(if (slash) |pos| path[0..pos] else "", false), .name = if (slash) |pos| path[pos + 1 ..] else path };
}

pub fn children(self: *Storage, a: Allocator, rel: []const u8) !files.Children {
    return self.list(a, rel, false);
}

pub fn list(self: *Storage, a: Allocator, rel: []const u8, browse: bool) !files.Children {
    const dir = try self.directory(rel, true);
    defer dir.close(self.io);
    var it = dir.iterate();
    var items: std.ArrayList(files.Entry) = .empty;
    while (try it.next(self.io)) |entry| {
        const folder = entry.kind == .directory;
        if (!folder and entry.kind != .file) continue;
        if (browse) {
            if (!paths.component(entry.name, windows)) continue;
        } else if (!files.Children.allowed(entry.name, folder, windows)) continue;
        if (items.items.len >= files.max_nodes) return .{ .items = items.items, .truncated = true };
        if (browse) {
            try items.append(a, .{ .path = try a.dupe(u8, entry.name), .folder = folder });
            continue;
        }
        const info = dir.statFile(self.io, entry.name, .{ .follow_symlinks = false }) catch |err| if (err == error.FileNotFound) continue else return err;
        if (info.kind != entry.kind) continue;
        const path = if (rel.len == 0) try a.dupe(u8, entry.name) else try paths.join(a, rel, entry.name);
        try items.append(a, .{ .path = path, .folder = folder, .size = info.size, .modified = std.math.cast(i64, info.mtime.nanoseconds) orelse 0 });
    }
    return .{ .items = items.items };
}

pub fn read(self: *Storage, a: Allocator, rel: []const u8) ![]const u8 {
    const p = try self.parent(rel);
    defer p.dir.close(self.io);
    return p.read(self.io, a);
}

pub fn save(self: *Storage, a: Allocator, req: protocol.Request) !void {
    const p = try self.parent(req.path);
    const io = self.io;
    defer p.dir.close(io);
    const data = if (req.patch) |patch| data: {
        const disk = p.read(io, a) catch |err| switch (err) {
            error.FileNotFound, error.FileTooLarge, error.NotUtf8Text => return error.FileChanged,
            else => return err,
        };
        break :data try patch.apply(a, disk);
    } else req.value;
    if (data.len > files.max_bytes) return error.FileTooLarge;
    if (!std.unicode.utf8ValidateSlice(data) or std.mem.findScalar(u8, data, 0) != null) return error.NotUtf8Text;
    const mode: Dir.Permissions = if (windows) .default_file else if (req.patch != null)
        .fromMode((try p.regular(io)).permissions.toMode() & 0o777)
    else
        .fromMode(0o600);
    var tmp = try p.dir.createFileAtomic(io, p.name, .{ .replace = req.patch != null, .permissions = mode });
    defer tmp.deinit(io);
    try tmp.file.writeStreamingAll(io, data);
    if (!windows and req.patch != null) try tmp.file.setPermissions(io, mode);
    try tmp.file.sync(io);
    if (req.patch) |patch| {
        try patch.verify(try p.read(io, a));
        try tmp.replace(io);
    } else try tmp.link(io);
}

pub fn rename(self: *Storage, from: []const u8, to: []const u8) !void {
    const src = try self.parent(from);
    defer src.dir.close(self.io);
    const dest = try self.parent(to);
    defer dest.dir.close(self.io);
    _ = try src.regular(self.io);
    try src.dir.renamePreserve(src.name, dest.dir, dest.name, self.io);
}
pub fn delete(self: *Storage, rel: []const u8) !void {
    const p = try self.parent(rel);
    defer p.dir.close(self.io);
    _ = try p.regular(self.io);
    try p.dir.deleteFile(self.io, p.name);
}
pub fn mkdir(self: *Storage, rel: []const u8) !void {
    const p = try self.parent(rel);
    defer p.dir.close(self.io);
    try p.dir.createDir(self.io, p.name, .default_dir);
}

test "native Agent storage keeps UTF-8 bytes, rejects stale patches and confines paths" {
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try tmp.dir.createDir(t.io, "root", .default_dir);
    const local = try tmp.dir.realPathFileAlloc(t.io, "root", a);
    var fs = try open(t.io, try std.mem.replaceOwned(u8, a, local, "\\", "/"));
    defer fs.close();
    try fs.mkdir("src");
    const file = "src/未命名 测试.zig";
    const first = "\xef\xbb\xbf// 你好\r\n";
    const next = "\xef\xbb\xbf// 你好 🌦\r\n";
    const add = protocol.Request{ .op = .save, .path = file, .value = first };
    try fs.save(a, add);
    try t.expectError(error.PathAlreadyExists, fs.save(a, add));
    const change = protocol.Request{ .op = .save, .path = file, .patch = protocol.Patch.between(first, next) };
    try fs.save(a, change);
    try t.expectError(error.FileChanged, fs.save(a, change));
    try t.expectEqualStrings(next, try fs.read(a, file));
    try t.expectError(error.InvalidRemotePath, fs.read(a, "../root/src/file"));
    try fs.rename(file, "src/x.zig");
    const tree = try files.Walker.scan(a, &fs);
    try t.expectEqual(2, tree.items.len);
    try fs.delete("src/x.zig");
    try t.expectError(error.FileNotFound, fs.read(a, "src/x.zig"));
    const stats = try @import("metrics.zig").sample(t.io);
    try t.expect(stats.total_memory >= stats.available_memory and stats.total_memory > 0);
}
