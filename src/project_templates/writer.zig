//! Stage in the chosen directory and publish with a non-replacing rename.
//! Never merge into a pre-existing directory, including an empty one.
const std = @import("std");
const Io = std.Io;
const Dir = Io.Dir;
const A = std.mem.Allocator;
const Str = []const u8;
const project = @import("root.zig");
const content = @import("content.zig");

const max_dirs = blk: {
    // Count separators across every starter at compile time.
    @setEvalBranchQuota(10_000);
    var max: usize = 0;
    for (project.templates) |t| {
        for (t.choices) |choice| {
            var n: usize = 0;
            for (choice.files) |f| {
                for (f.path) |c| n += @intFromBool(c == '/');
            }
            max = @max(max, n);
        }
    }
    break :blk max;
};

const Stage = struct {
    dir: Dir,
    files: []const project.File,
    written: usize = 0,
    dirs: [max_dirs]Str = undefined,
    count: usize = 0,

    fn add(self: *Stage, io: Io, bytes: Str) !void {
        const path = self.files[self.written].path;
        outer: for (path, 0..) |ch, i| {
            if (ch != '/') continue;
            const p = path[0..i];
            for (self.dirs[0..self.count]) |previous| if (std.mem.eql(u8, previous, p)) continue :outer;
            try self.dir.createDir(io, p, .default_dir);
            self.dirs[self.count] = p;
            self.count += 1;
        }
        const file = try self.dir.createFile(io, path, .{ .exclusive = true, .truncate = false });
        defer file.close(io);
        self.written += 1;
        try file.writeStreamingAll(io, bytes);
    }

    // Roll back only successful create calls. If anything else has appeared,
    // deleteDir leaves that directory and its unrelated contents intact.
    fn rollback(self: *Stage, io: Io) void {
        for (self.files[0..self.written]) |f| self.dir.deleteFile(io, f.path) catch {};
        while (self.count > 0) {
            self.count -= 1;
            self.dir.deleteDir(io, self.dirs[self.count]) catch {};
        }
    }
};

pub fn create(a: A, io: Io, parent: Str, name: Str, template: project.Template) ![]u8 {
    try project.validateName(name);
    if (!std.fs.path.isAbsolute(parent) or std.mem.findScalar(u8, parent, 0) != null) return error.InvalidParentDirectory;
    const base = Dir.openDirAbsolute(io, parent, .{}) catch |err| switch (err) {
        error.FileNotFound, error.NotDir => return error.InvalidParentDirectory,
        else => return err,
    };
    defer base.close(io);
    if (base.statFile(io, name, .{ .follow_symlinks = false })) |_| {
        return error.PathAlreadyExists;
    } else |err| if (err != error.FileNotFound) return err;

    const result = try std.fs.path.join(a, &.{ parent, name });
    errdefer a.free(result);
    var id: [12]u8 = undefined;
    io.random(&id);
    var buf: [48]u8 = undefined;
    const stage_name = try std.fmt.bufPrint(&buf, ".zide-new-{x}", .{&id});
    try base.createDir(io, stage_name, .default_dir);
    errdefer base.deleteDir(io, stage_name) catch {};
    var stage: Stage = .{
        .dir = try base.openDir(io, stage_name, .{ .follow_symlinks = false }),
        .files = template.files,
    };
    defer stage.dir.close(io);
    errdefer stage.rollback(io);
    for (template.files) |file| {
        const bytes = try content.render(a, template, file, name);
        defer a.free(bytes);
        try stage.add(io, bytes);
    }
    try base.renamePreserve(stage_name, base, name, io);
    return result;
}

test "project starter rollback removes only files successfully created in this stage" {
    const t = std.testing;
    var temp = t.tmpDir(.{});
    defer temp.cleanup();
    var stage: Stage = .{ .dir = temp.dir, .files = &.{ .{ .path = "src/one" }, .{ .path = "src/two" } } };
    try stage.add(t.io, "created");
    try temp.dir.writeFile(t.io, .{ .sub_path = "src/two", .data = "external" });
    try t.expectError(error.PathAlreadyExists, stage.add(t.io, "conflict"));
    stage.rollback(t.io);
    try t.expectError(error.FileNotFound, temp.dir.statFile(t.io, "src/one", .{}));
    const keep = try temp.dir.readFileAlloc(t.io, "src/two", t.allocator, .limited(256));
    defer t.allocator.free(keep);
    try t.expectEqualStrings("external", keep);
}
