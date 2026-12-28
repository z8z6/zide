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

/// Only a first, plain Ninja configuration can opt into Zig's C drivers.
/// CMake's cached compiler, presets, toolchain files and explicit choices win.
/// Run the PATH lookup on the build worker, never when painting or opening.
pub fn configureDrivers(io: std.Io, env: *Env, cmd: m.Command) !void {
    if (cmd.purpose != .configure or env.get("CMAKE_TOOLCHAIN_FILE") != null or env.get("CC") != null or env.get("CXX") != null) return;
    var ninja = false;
    for (cmd.argv, 0..) |arg, i| {
        if (m.eq(arg, "--preset") or m.eq(arg, "--toolchain") or std.mem.find(u8, arg, "CMAKE_TOOLCHAIN_FILE") != null or
            std.mem.find(u8, arg, "CMAKE_C_COMPILER") != null or std.mem.find(u8, arg, "CMAKE_CXX_COMPILER") != null) return;
        if (m.eq(arg, "-G") and i + 1 < cmd.argv.len and m.eq(cmd.argv[i + 1], "Ninja")) ninja = true;
    }
    if (!ninja) return;
    var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var zig: ?Str = null;
    var dirs = std.mem.tokenizeScalar(u8, env.get("PATH") orelse return, ';');
    while (dirs.next()) |raw| {
        const dir = std.mem.trim(u8, raw, " \"");
        if (!path.isAbsolute(dir) or std.mem.startsWith(u8, dir, "\\\\")) continue;
        for ([_]Str{ "cl.exe", "clang.exe", "clang++.exe", "clang-cl.exe", "g++.exe", "gcc.exe", "c++.exe", "cc.exe", "icx.exe" }) |exe|
            if (m.isFile(io, try path.join(a, &.{ dir, exe }))) return;
        if (zig == null) {
            const file = try path.join(a, &.{ dir, "zig.exe" });
            if (m.isFile(io, file)) zig = file;
        }
    }
    // CMake parses CC/CXX as a program plus arguments. Backslashes are
    // escapes in this form, including inside a quoted Windows path.
    const tool = try a.dupe(u8, zig orelse return);
    std.mem.replaceScalar(u8, tool, '\\', '/');
    try env.put("CC", try std.fmt.allocPrint(a, "\"{s}\" cc", .{tool}));
    try env.put("CXX", try std.fmt.allocPrint(a, "\"{s}\" c++", .{tool}));
}

test "Zig drivers are a last resort for fresh Ninja projects only" {
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(t.io, .{ .sub_path = "zig.exe", .data = "" });
    const dir = try tmp.dir.realPathFileAlloc(t.io, ".", t.allocator);
    defer t.allocator.free(dir);
    var env = Env.init(t.allocator);
    defer env.deinit();
    try env.put("PATH", dir);
    const cmd = m.Command{ .purpose = .configure, .cwd = dir, .argv = &.{ "cmake", "-S", ".", "-G", "Ninja" } };
    var preset = cmd;
    preset.argv = &.{ "cmake", "--preset", "local" };
    try configureDrivers(t.io, &env, preset);
    try t.expect(env.get("CC") == null);
    try env.put("CXX", "project++");
    try configureDrivers(t.io, &env, cmd);
    try t.expectEqualStrings("project++", env.get("CXX").?);
    try t.expect(env.swapRemove("CXX"));
    try configureDrivers(t.io, &env, cmd);
    try t.expect(std.mem.endsWith(u8, env.get("CXX").?, "zig.exe\" c++"));
    try t.expect(std.mem.findScalar(u8, env.get("CXX").?, '\\') == null);
    try t.expect(env.swapRemove("CC") and env.swapRemove("CXX"));
    try tmp.dir.writeFile(t.io, .{ .sub_path = "cl.exe", .data = "" });
    try configureDrivers(t.io, &env, cmd);
    try t.expect(env.get("CXX") == null);
}
