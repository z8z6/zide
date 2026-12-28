//! Minimal native x64 compiler environment for Ninja launched from Explorer.
//! The compiler and the Windows SDK are discovered without running a shell
//! or changing the editor's process environment.
const std = @import("std");
const m = @import("model.zig");
const path = std.fs.path;
const Env = std.process.Environ.Map;
const Str = m.Str;
const A = m.Allocator;

pub fn isDriver(file: Str) bool {
    const name = path.basename(std.mem.trim(u8, file, " \""));
    for ([_]Str{ "cl", "cl.exe", "clang-cl", "clang-cl.exe" }) |driver|
        if (std.ascii.eqlIgnoreCase(name, driver)) return true;
    return false;
}

fn prepend(a: A, env: *Env, key: Str, dirs: []const Str) !void {
    const existing = env.get(key) orelse "";
    const head = try std.mem.join(a, ";", dirs);
    try env.put(key, if (existing.len == 0) head else try std.mem.concat(a, u8, &.{ head, ";", existing }));
}

// Preserve the toolset used by the cached compiler after a VS update.
fn compilerRoot(compiler: Str) ?Str {
    const exe = std.mem.trim(u8, compiler, " \"");
    if (!path.isAbsolute(exe) or !std.ascii.eqlIgnoreCase(path.basename(exe), "cl.exe")) return null;
    const host = path.dirname(path.dirname(exe) orelse return null) orelse return null;
    const bin = path.dirname(host) orelse return null;
    if (!std.ascii.eqlIgnoreCase(path.basename(bin), "bin")) return null;
    return path.dirname(bin);
}

/// Called on a build worker. A developer shell already defines INCLUDE and
/// LIB. For cached trees we restore the environment without selecting a driver.
pub fn apply(a: A, io: std.Io, env: *Env, compiler: Str, select: bool) !bool {
    if (env.get("INCLUDE") != null and env.get("LIB") != null) return false;
    const sdk = std.zig.WindowsSdk.find(a, io, .x86_64, env) catch |err| switch (err) {
        error.OutOfMemory => return err,
        else => return false,
    };
    defer sdk.free(a);
    const kit = sdk.windows10sdk orelse return false;
    const vc = compilerRoot(compiler) orelse blk: {
        const lib = sdk.msvc_lib_dir orelse return false;
        break :blk path.dirname(path.dirname(lib) orelse return false) orelse return false;
    };
    const bin = try path.join(a, &.{ vc, "bin/Hostx64/x64" });
    const tools = try path.join(a, &.{ kit.path, "bin", kit.version, "x64" });
    const include = try path.join(a, &.{ kit.path, "Include", kit.version });
    const lib = try path.join(a, &.{ kit.path, "Lib", kit.version });
    // Do not partially populate a child's environment for an incomplete kit.
    for ([_][2]Str{
        .{ bin, "cl.exe" },        .{ bin, "link.exe" },             .{ tools, "rc.exe" },          .{ tools, "mt.exe" },
        .{ vc, "include/vector" }, .{ vc, "lib/x64/vcruntime.lib" }, .{ lib, "ucrt/x64/ucrt.lib" }, .{ lib, "um/x64/kernel32.lib" },
    }) |pair| if (!m.isFile(io, try path.join(a, &pair))) return false;
    try prepend(a, env, "PATH", &.{ bin, tools });
    try prepend(a, env, "INCLUDE", &.{
        try path.join(a, &.{ vc, "include" }),
        try path.join(a, &.{ include, "ucrt" }),
        try path.join(a, &.{ include, "shared" }),
        try path.join(a, &.{ include, "um" }),
        try path.join(a, &.{ include, "winrt" }),
        try path.join(a, &.{ include, "cppwinrt" }),
    });
    try prepend(a, env, "LIB", &.{
        try path.join(a, &.{ vc, "lib/x64" }),
        try path.join(a, &.{ lib, "ucrt/x64" }),
        try path.join(a, &.{ lib, "um/x64" }),
    });
    if (select) {
        try env.put("CC", "cl.exe");
        try env.put("CXX", "cl.exe");
    }
    return true;
}

test "native compiler identification preserves the cached MSVC toolset" {
    try std.testing.expect(isDriver("C:/compiler/CL.EXE"));
    try std.testing.expect(isDriver("clang-cl"));
    try std.testing.expect(!isDriver("zig c++"));
    try std.testing.expectEqualStrings("E:/Visual Studio/VC/Tools/MSVC/14.50", compilerRoot("E:/Visual Studio/VC/Tools/MSVC/14.50/bin/Hostx64/x64/cl.exe").?);
}
