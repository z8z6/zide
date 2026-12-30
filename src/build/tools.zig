//! Translate a machine's selected tools into argv and a child environment.
//! No paths are persisted in the build catalog or imported from a project.
const std = @import("std");
const chain = @import("../toolchain.zig");
const m = @import("model.zig");
const Fields = chain.Values;
const path = std.fs.path;
const Env = std.process.Environ.Map;
const first = chain.first;
const ieq = std.ascii.eqlIgnoreCase;
const Str = m.Str;
const A = m.Allocator;

fn basename(raw: Str) Str {
    return if (std.ascii.endsWithIgnoreCase(raw, ".exe")) raw[0 .. raw.len - 4] else raw;
}

/// Only substitute bare command names. Explicit paths, including relative
/// paths such as .\python.exe, always keep their literal meaning. Copy the
/// result to the invocation arena so a settings change cannot race a probe.
pub fn program(a: A, tools: *const Fields, raw: Str) !Str {
    if (raw.len == 0 or path.dirname(raw) != null or path.isAbsolute(raw)) return raw;
    const name = basename(raw);
    for (std.meta.tags(chain.Field)) |field| {
        const alias = field.spec().command orelse continue;
        if (!ieq(alias, name)) continue;
        const configured = first(chain.get(tools, field)) orelse break;
        return a.dupe(u8, configured);
    }
    if (first(tools.java_runtime)) |home| {
        for ([_]Str{ "java", "javac", "jar", "javadoc", "jshell" }) |tool| {
            if (ieq(name, tool)) return path.join(a, &.{ home, "bin", try std.mem.concat(a, u8, &.{ tool, ".exe" }) });
        }
    }
    if (first(tools.gradle_home)) |home| {
        if (ieq(raw, "gradle") or ieq(raw, "gradle.bat")) return path.join(a, &.{ home, "bin", "gradle.bat" });
    }
    if (first(tools.maven_home)) |home| {
        if (ieq(raw, "mvn") or ieq(raw, "mvn.cmd")) return path.join(a, &.{ home, "bin", "mvn.cmd" });
    }
    // Also recognize the actual file name (e.g. clang++, gcc or bash).
    // Never rewrite an ambiguous shared name such as two different cl.exe.
    var matched: ?Str = null;
    for (std.meta.tags(chain.Field)) |field| {
        if (field.spec().command == null) continue;
        const configured = first(chain.get(tools, field)) orelse continue;
        if (!ieq(basename(path.basename(configured)), name)) continue;
        if (matched) |prev| if (!ieq(prev, configured)) return raw;
        matched = configured;
    }
    if (matched) |value| return a.dupe(u8, value);
    return raw;
}

pub fn requireProgram(io: std.Io, original: Str, resolved: Str) !void {
    if (!m.eq(original, resolved) and !m.isFile(io, resolved)) return error.MissingToolchainProgram;
}

/// Extend a private environment map, never the editor's own process. The
/// launch configuration is applied last and can override these defaults.
pub fn apply(a: A, env: *Env, tools: *const Fields) !void {
    return applyWithPath(a, env, tools, env.get("PATH"));
}

pub fn applyWithPath(a: A, env: *Env, tools: *const Fields, prior_path: ?Str) !void {
    var bins: std.ArrayList(Str) = .empty;
    defer bins.deinit(a);
    for (std.meta.tags(chain.Field)) |field| {
        const value = first(chain.get(tools, field)) orelse continue;
        const key: ?Str = switch (field) {
            .c_compiler => "CC",
            .cpp_compiler => "CXX",
            .zig_lib => "ZIG_LIB_DIR",
            .rustc => "RUSTC",
            .cargo => "CARGO",
            .java_runtime => "JAVA_HOME",
            .gradle_home => "GRADLE_HOME",
            .maven_home => "MAVEN_HOME",
            else => null,
        };
        if (key) |k| try env.put(k, value);
        const dir = switch (field) {
            .java_runtime, .gradle_home, .maven_home => try path.join(a, &.{ value, "bin" }),
            .go, .c_compiler, .cpp_compiler, .cmake, .ctest, .ninja, .rustc, .cargo, .zig_executable, .python_executable, .dotnet, .node => path.dirname(value) orelse continue,
            else => continue,
        };
        if (field == .dotnet) try env.put("DOTNET_ROOT", dir);
        if (field == .go and ieq(path.basename(dir), "bin")) {
            if (path.dirname(dir)) |sdk| try env.put("GOROOT", sdk);
        }
        if (std.mem.findScalar(u8, dir, ';') != null) continue;
        for (bins.items) |old| {
            if (ieq(old, dir)) break;
        } else try bins.append(a, dir);
    }
    if (bins.items.len > 0) {
        if (prior_path) |prior| if (prior.len > 0) try bins.append(a, prior);
        try env.put("PATH", try std.mem.join(a, ";", bins.items));
    }
}

test "tool selection resolves bare names without redirecting explicit executables" {
    const t = std.testing;
    var scratch = std.heap.ArenaAllocator.init(t.allocator);
    defer scratch.deinit();
    const a = scratch.allocator();
    const tools: Fields = .{
        .cpp_compiler = &.{"E:/SDK C++/bin/clang++.exe"},
        .python_executable = &.{"D:/项目/.venv/python.exe"},
        .java_runtime = &.{"E:/jdk"},
        .maven_home = &.{"E:/tools/apache-maven"},
        .clangd = &.{"E:/ide/clangd.exe"},
    };
    for ([_]Str{ "C++", "clang++.exe" }) |input| try t.expectEqualStrings(tools.cpp_compiler[0], try program(a, &tools, input));
    try t.expectEqualStrings(tools.python_executable[0], try program(a, &tools, "PYTHON.EXE"));
    try t.expectEqualStrings("./python.exe", try program(a, &tools, "./python.exe"));
    try t.expectEqualStrings("C:/apps/python.exe", try program(a, &tools, "C:/apps/python.exe"));
    try t.expectEqualStrings("clangd", try program(a, &tools, "clangd"));
    try t.expectEqualStrings("javac.exe", path.basename(try program(a, &tools, "javac")));
    try t.expectEqualStrings("mvn.cmd", path.basename(try program(a, &tools, "mvn")));
    var env = Env.init(t.allocator);
    defer env.deinit();
    try env.put("PATH", "D:/inherited");
    try apply(a, &env, &tools);
    try t.expectEqualStrings(tools.cpp_compiler[0], env.get("CXX").?);
    try t.expectEqualStrings("E:/jdk", env.get("JAVA_HOME").?);
    try t.expect(std.mem.endsWith(u8, env.get("PATH").?, ";D:/inherited"));
    try t.expect(std.mem.find(u8, env.get("PATH").?, "E:/ide") == null);
}

/// Only select a compiler during the first plain Ninja configuration. A
/// previously configured Ninja tree needs the same INCLUDE/LIB on every
/// build. Never infer a C or C++ toolchain from the presence of Zig.
pub fn configureDrivers(io: std.Io, env: *Env, cmd: m.Command) !void {
    const msvc = @import("msvc.zig");
    var arena = std.heap.ArenaAllocator.init(@import("zide_ui").Memory.temporary());
    defer arena.deinit();
    const a = arena.allocator();
    if (cmd.msvc_compiler.len > 0) {
        _ = try msvc.apply(a, io, env, cmd.msvc_compiler, false);
        return;
    }
    if (cmd.purpose != .configure or env.get("CMAKE_TOOLCHAIN_FILE") != null) return;
    var ninja = false;
    var driver = env.get("CXX") orelse env.get("CC");
    for (cmd.argv, 0..) |arg, i| {
        if (m.eq(arg, "--preset") or m.eq(arg, "--toolchain") or std.mem.find(u8, arg, "CMAKE_TOOLCHAIN_FILE") != null) return;
        if (std.mem.find(u8, arg, "CMAKE_C_COMPILER") != null or std.mem.find(u8, arg, "CMAKE_CXX_COMPILER") != null) {
            const equals = std.mem.findScalar(u8, arg, '=') orelse return;
            driver = arg[equals + 1 ..];
        }
        if (m.eq(arg, "-G") and i + 1 < cmd.argv.len and m.eq(cmd.argv[i + 1], "Ninja")) ninja = true;
    }
    if (!ninja) return;
    if (driver) |explicit| {
        if (msvc.isDriver(explicit)) _ = try msvc.apply(a, io, env, explicit, false);
        return;
    }
    _ = try msvc.apply(a, io, env, "", true);
}

test "CMake respects explicit compilers, presets, and cached trees even with Zig on PATH" {
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(t.io, .{ .sub_path = "zig.exe", .data = "" });
    const dir = try tmp.dir.realPathFileAlloc(t.io, ".", t.allocator);
    defer t.allocator.free(dir);
    var env = Env.init(t.allocator);
    defer env.deinit();
    try env.put("PATH", dir);
    var cmd = m.Command{ .purpose = .configure, .cwd = dir, .argv = &.{} };
    for ([_]m.Strings{
        &.{ "cmake", "--preset", "local" },
        &.{ "cmake", "-S", ".", "-B", "cached" },
        &.{ "cmake", "-G", "Ninja", "-DCMAKE_CXX_COMPILER=custom++" },
        &.{ "cmake", "-G", "Ninja", "--toolchain", "local.cmake" },
    }) |args| {
        cmd.argv = args;
        try configureDrivers(t.io, &env, cmd);
        try t.expect(env.get("CC") == null and env.get("CXX") == null);
    }
    cmd.argv = &.{ "cmake", "-S", ".", "-G", "Ninja" };
    try env.put("CXX", "project++");
    try configureDrivers(t.io, &env, cmd);
    try t.expectEqualStrings("project++", env.get("CXX").?);
    try t.expect(env.swapRemove("CXX"));
    try configureDrivers(t.io, &env, cmd);
    if (env.get("CXX")) |compiler| {
        try t.expectEqualStrings("cl.exe", compiler);
        try t.expect(env.get("INCLUDE") != null and env.get("LIB") != null);
    }
}
