//! Resolve the analysis root independently of the folder shown in the browser.
//! Only inspect ancestors of an opened document. Never walk a project tree.
const std = @import("std");
const Server = @import("../languages/registry.zig").Server;
const paths = @import("../workspace/path.zig");
const Str = []const u8;
const Dir = std.Io.Dir;

fn any(dir: Dir, io: std.Io, names: []const Str) bool {
    for (names) |marker| {
        const st = dir.statFile(io, marker, .{}) catch continue;
        if (st.kind == .file) return true;
    }
    return false;
}

fn markers(server: Server) []const Str {
    return switch (server) {
        .clangd => &.{ "compile_commands.json", "build-debug/compile_commands.json", "build-release/compile_commands.json", "build/compile_commands.json", ".zide/compile_commands.json", "compile_flags.txt", "build-debug/CMakeCache.txt", "build-release/CMakeCache.txt", "build/CMakeCache.txt", ".zide/build.json" },
        .zig_analyzer => &.{"build.zig"},
        .pyright => &.{ "pyrightconfig.json", "pyproject.toml", "setup.cfg", "setup.py" },
        .jdtls, .gradle, .maven => &.{ "pom.xml", "build.gradle", "build.gradle.kts", "settings.gradle", "settings.gradle.kts", ".classpath" },
        .typescript => &.{ "tsconfig.json", "jsconfig.json", "package.json" },
        .rust_analyzer => &.{ "Cargo.toml", "rust-project.json" },
        .gopls => &.{ "go.work", "go.mod" },
        .neocmakelsp => &.{"CMakeLists.txt"},
        else => &.{},
    };
}

/// A single-file launch uses the containing directory as its workspace.
/// Allow discovery above that directory, but keep SDK files in the session
/// of the project that opened them and never cross a repository boundary.
pub fn resolve(io: std.Io, workspace: Str, file: Str, server: Server) Str {
    const names = markers(server);
    if (names.len == 0 or !paths.contains(workspace, file)) return workspace;
    var current = std.fs.path.dirname(file) orelse return workspace;
    const direct = paths.equal(current, workspace);
    var candidate: ?Str = null;
    for (0..64) |_| {
        if (std.fs.path.dirname(current) == null) break;
        const dir = Dir.cwd().openDir(io, current, .{}) catch break;
        defer dir.close(io);
        if (any(dir, io, names)) return current;
        if (server == .clangd) {
            // A leaf CMakeLists commonly depends on definitions from its
            // parent. Prefer an actual database, then the outer source root.
            if (any(dir, io, &.{"CMakeLists.txt"})) candidate = current;
            if (any(dir, io, &.{"build.zig"})) return candidate orelse current;
        }
        if (paths.equal(current, workspace) and !direct) break;
        if (dir.statFile(io, ".git", .{})) |_| break else |_| {}
        current = std.fs.path.dirname(current) orelse break;
    }
    return candidate orelse workspace;
}

test "analysis root follows nested projects, single files and configured CMake parents" {
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(t.io, "app/src");
    try tmp.dir.createDirPath(t.io, "app/build-debug");
    for ([_]Str{ "app/src/main.cpp", "app/src/CMakeLists.txt", "app/build-debug/compile_commands.json", "app/pyproject.toml", "app/build.zig" }) |file|
        try tmp.dir.writeFile(t.io, .{ .sub_path = file, .data = "" });
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const root = try tmp.dir.realPathFileAlloc(t.io, ".", arena.allocator());
    const app = try tmp.dir.realPathFileAlloc(t.io, "app", arena.allocator());
    const file = try tmp.dir.realPathFileAlloc(t.io, "app/src/main.cpp", arena.allocator());
    for ([_]Server{ .clangd, .pyright, .zig_analyzer }) |server| {
        try t.expectEqualStrings(app, resolve(t.io, root, file, server));
        try t.expectEqualStrings(app, resolve(t.io, std.fs.path.dirname(file).?, file, server));
    }
    try t.expectEqualStrings(root, resolve(t.io, root, file, .typescript));
}
