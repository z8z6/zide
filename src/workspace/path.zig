//! Lexical identity for already resolved workspace paths. These comparisons
//! do not resolve "..", follow symlinks or authorize access to a filesystem.
const std = @import("std");
const Str = []const u8;

pub const Context = struct {
    /// POSIX workspaces compare bytes exactly. Local Windows paths fold ASCII
    /// case and accept both separator spellings, including in hash lookups.
    sensitive: bool = false,

    pub fn eql(self: Context, a: Str, b: Str) bool {
        return if (self.sensitive) std.mem.eql(u8, a, b) else equal(a, b);
    }

    pub fn hash(self: Context, path: Str) u64 {
        if (self.sensitive) return std.hash.Wyhash.hash(0, path);
        var state = std.hash.Wyhash.init(0);
        var buf: [256]u8 = undefined;
        var rest = path;
        while (rest.len > 0) {
            const n = @min(buf.len, rest.len);
            state.update(normalize(&buf, rest[0..n]));
            rest = rest[n..];
        }
        return state.final();
    }

    pub fn contains(self: Context, root: Str, path: Str) bool {
        if (root.len == 0 or path.len < root.len or !self.eql(root, path[0..root.len])) return false;
        return path.len == root.len or self.isSeparator(root[root.len - 1]) or self.isSeparator(path[root.len]);
    }

    fn isSeparator(self: Context, c: u8) bool {
        return c == '/' or (!self.sensitive and c == '\\');
    }
};

pub fn equal(a: Str, b: Str) bool {
    if (a.len != b.len) return false;
    for (a, b) |x, y| {
        if (x == y) continue;
        if ((x == '/' and y == '\\') or (y == '/' and x == '\\')) continue;
        if (std.ascii.toLower(x) != std.ascii.toLower(y)) return false;
    }
    return true;
}

/// Includes the root itself. Use descendant for files below the root.
pub fn contains(root: Str, path: Str) bool {
    return (Context{}).contains(root, path);
}

pub fn descendant(root: Str, file: Str) bool {
    return file.len > root.len and contains(root, file);
}

pub fn hasSuffix(file: Str, suffix: Str) bool {
    if (suffix.len == 0 or file.len < suffix.len) return false;
    const at = file.len - suffix.len;
    return (at == 0 or (Context{}).isSeparator(file[at - 1])) and equal(file[at..], suffix);
}

fn normalize(buffer: []u8, path: Str) []u8 {
    const key = std.ascii.lowerString(buffer, path);
    std.mem.replaceScalar(u8, key, '\\', '/');
    return key;
}

pub fn keyAlloc(a: std.mem.Allocator, path: Str) ![]u8 {
    return normalize(try a.alloc(u8, path.len), path);
}

test "folder membership checks path boundaries, empty roots and mixed drive separators" {
    const t = std.testing;
    try t.expect(!contains("", ""));
    try t.expect(!descendant("", "C:/a"));
    try t.expect(contains("D:\\SDK", "d:/sdk"));
    try t.expect(!descendant("D:\\SDK", "d:/sdk"));
    try t.expect(descendant("D:\\", "d:/SDK/main.c"));
    try t.expect(!contains("E:/llvm", "E:\\llvm-project\\main.c"));
    try t.expect(descendant("E:/llvm", "e:\\LLVM\\include\\模块.h"));
    try t.expect(hasSuffix("e:\\LLVM\\include\\模块.h", "INCLUDE/模块.h"));
    try t.expect(!hasSuffix("e:\\otherinclude\\api.h", "include/api.h"));
    try t.expect(!hasSuffix("E:/", ""));
}

test "path hashing agrees with equality across chunks and preserves POSIX identities" {
    const t = std.testing;
    const local = Context{};
    const remote = Context{ .sensitive = true };
    const padding: [256]u8 = @splat('p');
    const left = "E:/源码/" ++ padding ++ "/A.h";
    const right = "e:\\源码\\" ++ padding ++ "\\a.H";
    try t.expect(local.eql(left, right));
    try t.expectEqual(local.hash(left), local.hash(right));
    const key = try keyAlloc(t.allocator, left);
    defer t.allocator.free(key);
    try t.expectEqualStrings("e:/源码/" ++ padding ++ "/a.h", key);
    try t.expect(!remote.eql("A.h", "a.h"));
    try t.expect(!remote.eql("a/b", "a\\b"));
    try t.expect(remote.contains("/src", "/src/Module"));
    try t.expect(!remote.contains("/src", "/Src/Module"));
    try t.expect(!remote.contains("/src", "/src\\Module"));
}
