//! The last active local workspace belongs to the installation data root.
//! Save folder identities only. No open files, credentials or remote hosts.
const std = @import("std");
const Config = @import("../storage/config_file.zig");
const Folders = @import("folders.zig");
const Workspace = @import("workspace.zig");
const Allocator = std.mem.Allocator;
const Str = []const u8;
const state = Config{ .name = "last-workspace.json", .invalid = error.InvalidLastWorkspace, .emit_nulls = false };
const Record = struct { workspace: ?Str = null, folders: []const Str };

pub fn remember(ws: *const Workspace, config: ?Str) !void {
    const dir = config orelse return;
    if (ws.remote() != null or ws.cache_override != null or ws.folders.paths.len == 0) return;
    try state.write(ws.allocator, ws.io, dir, Record{
        .workspace = ws.folders.file,
        .folders = ws.folders.paths,
    });
}

fn valid(path: Str) bool {
    return std.fs.path.isAbsolute(path) and std.mem.findScalar(u8, path, 0) == null;
}

pub fn restore(a: Allocator, io: std.Io, config: ?Str) !?Workspace {
    const dir = config orelse return null;
    const saved = state.read(Record, a, io, dir, null) catch |err| switch (err) {
        error.OutOfMemory => return err,
        else => return null,
    } orelse return null;
    defer saved.deinit();
    // An explicitly saved workspace may have been edited in another editor.
    // Prefer its current contents, keeping the roots as a portable fallback.
    if (saved.value.workspace) |file| {
        if (valid(file) and Folders.isManifest(file)) {
            if (Workspace.fromFile(a, io, file)) |ws| return ws else |err| if (err == error.OutOfMemory) return err;
        }
    }
    var available: std.ArrayList(Str) = .empty;
    defer available.deinit(a);
    for (saved.value.folders) |root| {
        if (!valid(root)) continue;
        const info = std.Io.Dir.cwd().statFile(io, root, .{}) catch continue;
        if (info.kind == .directory) try available.append(a, root);
    }
    if (available.items.len == 0) return null;
    return Workspace.fromPaths(a, io, available.items) catch |err| switch (err) {
        error.OutOfMemory => return err,
        else => return null,
    };
}

test "remember the local root, never a previously open file, and prefer an updated workspace manifest" {
    const t = std.testing;
    const a = t.allocator;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(t.io, "first/src");
    try tmp.dir.createDirPath(t.io, "第二个");
    try tmp.dir.writeFile(t.io, .{ .sub_path = "first/src/main.cpp", .data = "int main() {}\n" });
    const dir = try tmp.dir.realPathFileAlloc(t.io, ".", a);
    defer a.free(dir);
    const first = try tmp.dir.realPathFileAlloc(t.io, "first", a);
    defer a.free(first);
    const second = try tmp.dir.realPathFileAlloc(t.io, "第二个", a);
    defer a.free(second);
    const file = try std.fs.path.join(a, &.{ dir, "dev.zide-workspace" });
    defer a.free(file);
    try t.expect(try restore(a, t.io, dir) == null);
    {
        var project = try Workspace.fromProject(a, t.io, first, "src/main.cpp");
        defer project.deinit();
        try t.expectEqualStrings("main.cpp", project.doc().name());
        try remember(&project, dir);
    }
    {
        var ws = (try restore(a, t.io, dir)).?;
        defer ws.deinit();
        try t.expectEqualStrings(first, ws.folders.paths[0]);
        try t.expect(ws.doc().start_page);
        try ws.addFolders(&.{second});
        try remember(&ws, dir);
    }
    {
        var ws = (try restore(a, t.io, dir)).?;
        defer ws.deinit();
        try t.expectEqual(2, ws.folders.paths.len);
        try t.expectEqualStrings(second, ws.folders.paths[1]);
        try ws.folders.save(a, t.io, file);
        try remember(&ws, dir);
    }
    try tmp.dir.writeFile(t.io, .{ .sub_path = "dev.zide-workspace", .data =
        \\{"version":1,"folders":["第二个"]}
    });
    var ws = (try restore(a, t.io, dir)).?;
    defer ws.deinit();
    try t.expectEqualStrings(file, ws.folders.file.?);
    try t.expectEqual(1, ws.folders.paths.len);
    try t.expectEqualStrings(second, ws.folders.paths[0]);
    try t.expect(ws.doc().start_page);
}

test "stale paths, damaged state and unavailable storage do not block startup" {
    const t = std.testing;
    const a = t.allocator;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try tmp.dir.realPathFileAlloc(t.io, ".", a);
    defer a.free(dir);
    const gone = try std.fs.path.join(a, &.{ dir, "gone" });
    defer a.free(gone);
    try state.write(a, t.io, dir, Record{ .folders = &.{ gone, "." } });
    try t.expect(try restore(a, t.io, dir) == null);
    try state.write(a, t.io, dir, Record{ .folders = &.{ gone, dir } });
    var ws = (try restore(a, t.io, dir)).?;
    defer ws.deinit();
    try t.expectEqual(1, ws.folders.paths.len);
    try t.expectEqualStrings(dir, ws.folders.paths[0]);
    try tmp.dir.writeFile(t.io, .{ .sub_path = state.name, .data = "{" });
    try t.expect(try restore(a, t.io, dir) == null);
    try t.expect(try restore(a, t.io, null) == null);
}
