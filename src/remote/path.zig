//! Wire paths use '/', including Windows workspaces. Never feed remote
//! paths to a local file operation or a local shell.
const std = @import("std");
const Allocator = std.mem.Allocator;
pub const limit = 4096;

pub fn printable(value: []const u8) bool {
    if (value.len > limit or !std.unicode.utf8ValidateSlice(value)) return false;
    for (value) |c| if (c < 32 or c == 127) return false;
    return true;
}

pub fn isDrive(path: []const u8) bool {
    return path.len >= 3 and std.ascii.isAlphabetic(path[0]) and path[1] == ':' and path[2] == '/';
}

pub fn validateRoot(root: []const u8, windows: bool) !void {
    if (!printable(root)) return error.InvalidRemotePath;
    const offset: usize = if (windows) 3 else 1;
    if (if (windows) !isDrive(root) else !std.mem.startsWith(u8, root, "/")) return error.InvalidRemotePath;
    if (root.len != offset) try validateRelative(root[offset..], windows);
}

pub fn component(name: []const u8, windows: bool) bool {
    if (name.len == 0 or !printable(name) or std.mem.eql(u8, name, ".") or std.mem.eql(u8, name, "..") or
        std.mem.findAny(u8, name, "/\\") != null) return false;
    if (windows and (std.mem.findAny(u8, name, ":*?\"<>|") != null or name[name.len - 1] == '.' or name[name.len - 1] == ' ')) return false;
    return true;
}
pub fn validateRelative(rel: []const u8, windows: bool) !void {
    if (rel.len > limit) return error.InvalidRemotePath;
    var it = std.mem.splitScalar(u8, rel, '/');
    while (it.next()) |name| if (!component(name, windows)) return error.InvalidRemotePath;
}

pub fn join(a: Allocator, root: []const u8, rel: []const u8) ![]const u8 {
    if (rel.len == 0) return root;
    try validateRelative(rel, isDrive(root));
    const sep = if (std.mem.endsWith(u8, root, "/")) @as([]const u8, "") else "/";
    if (root.len + sep.len + rel.len > limit) return error.InvalidRemotePath;
    return std.mem.concat(a, u8, &.{ root, sep, rel });
}

pub fn relative(root: []const u8, absolute: []const u8) ![]const u8 {
    if (root.len == 0 or !std.mem.startsWith(u8, absolute, root) or absolute.len <= root.len) return error.OutsideRemoteRoot;
    var rel = absolute[root.len..];
    if (root[root.len - 1] != '/') {
        if (rel[0] != '/') return error.OutsideRemoteRoot;
        rel = rel[1..];
    }
    try validateRelative(rel, isDrive(root));
    return rel;
}

/// Resolve @import in the server's namespace, without any Windows drive
/// or current-directory lookup. Only a relative import may walk upward.
pub fn resolveImport(a: Allocator, root: []const u8, current: []const u8, name: []const u8) ![]const u8 {
    const source = try relative(root, current);
    var buf: [limit]u8 = undefined;
    var len = std.mem.findScalarLast(u8, source, '/') orelse 0;
    @memcpy(buf[0..len], source[0..len]);
    var it = std.mem.splitScalar(u8, name, '/');
    while (it.next()) |part| {
        if (std.mem.eql(u8, part, ".")) continue;
        if (std.mem.eql(u8, part, "..")) {
            if (len == 0) return error.OutsideRemoteRoot;
            len = std.mem.findScalarLast(u8, buf[0..len], '/') orelse 0;
            continue;
        }
        if (!component(part, isDrive(root)) or len + part.len + 1 > buf.len) return error.InvalidRemotePath;
        if (len != 0) {
            buf[len] = '/';
            len += 1;
        }
        @memcpy(buf[len..][0..part.len], part);
        len += part.len;
    }
    if (len == 0) return error.InvalidRemotePath;
    return join(a, root, buf[0..len]);
}

pub fn validateExecutable(exe: []const u8) !void {
    if (exe.len == 0 or exe.len > limit or exe[0] == '-' or std.mem.find(u8, exe, "..") != null) return error.InvalidExecutable;
    for (exe, 0..) |c, i| if (!std.ascii.isAlphanumeric(c) and std.mem.findScalar(u8, "/._-", c) == null and
        !(c == ':' and i == 1 and isDrive(exe))) return error.InvalidExecutable;
}

/// POSIX shell single quotes. No local shell is used to start OpenSSH.
pub fn quote(a: Allocator, value: []const u8) ![]const u8 {
    if (!printable(value)) return error.InvalidRemotePath;
    const escaped = try std.mem.replaceOwned(u8, a, value, "'", "'\\''");
    return std.mem.concat(a, u8, &.{ "'", escaped, "'" });
}

test "remote file names stay inside the selected root on either platform" {
    const t = std.testing;
    try t.expectEqualStrings("file.zig", try relative("/", "/file.zig"));
    try t.expectEqualStrings("a/世界.zig", try relative("D:/work", "D:/work/a/世界.zig"));
    try t.expectError(error.OutsideRemoteRoot, relative("/home/me", "/home/me2/a"));
    for ([_][]const u8{ "../a", "a/..", "x\\name", "/a", "x//a", "x/./a", "a\nb", "" }) |bad|
        try t.expectError(error.InvalidRemotePath, validateRelative(bad, false));
    try t.expectError(error.InvalidRemotePath, validateRelative("abc:stream", true));
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    try t.expectEqualStrings("/work/shared/Ab.zig", try resolveImport(arena.allocator(), "/work", "/work/src/m.zig", "../shared/Ab.zig"));
    try t.expectEqualStrings("C:/work/src/b.zig", try resolveImport(arena.allocator(), "C:/work", "C:/work/src/a.zig", "./b.zig"));
    try t.expectError(error.OutsideRemoteRoot, resolveImport(arena.allocator(), "/", "/x.zig", "../y.zig"));
    try t.expectEqualStrings("'a'\\''b $(x)'", try quote(arena.allocator(), "a'b $(x)"));
}
