//! Single translation point for previews, keyboard shortcuts and execution.
//! These functions only construct arguments. prepare() is called on explicit
//! user actions and writes the minimal tool-specific query when necessary.
const std = @import("std");
const Atomic = @import("../storage/atomic.zig");
const m = @import("model.zig");
const cmake = @import("cmake.zig");
const steps = @import("steps.zig");
const tools = @import("tools.zig");
const chain = @import("../toolchain.zig");
const A = m.Allocator;
const Str = m.Str;
const Io = std.Io;
const path = std.fs.path;
const Args = std.ArrayList(Str);

pub const Action = enum {
    configure,
    targets,
    generator,
    tests,
    build,
    test_one,
    test_all,
    run,

    pub fn purpose(self: Action) m.Purpose {
        return switch (self) {
            .configure => .configure,
            .targets, .tests, .generator => .discover,
            .build => .build,
            .test_one, .test_all => .tests,
            .run => .run,
        };
    }
};

fn ctestName(a: A, name: Str) !Str {
    var pattern: std.ArrayList(u8) = .empty;
    try pattern.append(a, '^');
    for (name) |ch| {
        if (std.mem.findScalar(u8, "\\.*+?^$[](){}|", ch) != null) try pattern.append(a, '\\');
        try pattern.append(a, ch);
    }
    try pattern.append(a, '$');
    return pattern.items;
}
fn configureArgs(a: A, ctx: m.Context, list: *Args) !void {
    if (ctx.binary.len == 0) return error.UnresolvedPresetDirectory;
    try list.append(a, "cmake");
    if (ctx.preset.len > 0) {
        try list.appendSlice(a, &.{ "--preset", ctx.preset });
    } else try list.appendSlice(a, &.{ "-S", ctx.root });
    try list.appendSlice(a, &.{ "-B", ctx.binary });
    // Only set the initial default for a new editor-managed tree. Project
    // presets, existing caches and explicit user overrides keep precedence.
    if (!ctx.configured and ctx.preset.len == 0 and std.mem.find(u8, ctx.arguments, "CMAKE_EXPORT_COMPILE_COMMANDS") == null and
        (std.mem.startsWith(u8, ctx.generator, "Ninja") or std.mem.endsWith(u8, ctx.generator, "Makefiles")))
        try list.append(a, "-DCMAKE_EXPORT_COMPILE_COMMANDS=ON");
    if (ctx.preset.len == 0 and !ctx.configured) {
        if (ctx.generator.len > 0) try list.appendSlice(a, &.{ "-G", ctx.generator });
        if (ctx.config.len > 0) try list.append(a, try std.mem.concat(a, u8, &.{ "-DCMAKE_BUILD_TYPE=", ctx.config }));
    }
    // Changing -S or -B here would direct the query to the wrong build tree.
    for (try m.split(a, ctx.arguments)) |arg| {
        if (std.mem.startsWith(u8, arg, "-S") or std.mem.startsWith(u8, arg, "-B") or std.mem.startsWith(u8, arg, "--preset"))
            return error.UseBuildDirectoryPicker;
        try list.append(a, arg);
    }
}
fn cmakeArgs(a: A, ctx: m.Context, op: Action, t: m.Target, list: *Args) !void {
    if (op == .configure) return configureArgs(a, ctx, list);
    if (!ctx.configured) return error.ConfigureProjectFirst;
    switch (op) {
        .generator => {
            if (!std.mem.startsWith(u8, ctx.generator, "Ninja")) return error.UnsupportedBuildAction;
            try list.appendSlice(a, &.{ if (ctx.make_program.len > 0) ctx.make_program else "ninja", "-C", ctx.binary });
            if (m.eq(ctx.generator, "Ninja Multi-Config") and ctx.config.len > 0)
                try list.appendSlice(a, &.{ "-f", try std.fmt.allocPrint(a, "build-{s}.ninja", .{ctx.config}) });
            try list.appendSlice(a, &.{ "-t", "targets", "all" });
        },
        .build => {
            if (ctx.build_preset.len > 0) {
                try list.appendSlice(a, &.{ "cmake", "--build", "--preset", ctx.build_preset });
            } else {
                try list.appendSlice(a, &.{ "cmake", "--build", ctx.binary });
                if (ctx.config.len > 0) try list.appendSlice(a, &.{ "--config", ctx.config });
            }
            if (t.name.len != 0) try list.appendSlice(a, &.{ "--target", t.name });
        },
        .tests, .test_all, .test_one => {
            if (ctx.test_preset.len > 0) {
                try list.appendSlice(a, &.{ "ctest", "--preset", ctx.test_preset });
            } else {
                try list.appendSlice(a, &.{ "ctest", "--test-dir", ctx.binary });
                if (ctx.config.len > 0) try list.appendSlice(a, &.{ "-C", ctx.config });
            }
            if (op == .tests) return list.append(a, "--show-only=json-v1");
            try list.appendSlice(a, &.{ "--output-on-failure", "--no-tests=error" });
            if (op == .test_one) {
                try list.appendSlice(a, &.{ "-R", try ctestName(a, t.name) });
                // CTest treats -I and -R as an intersection. Use the ordinal
                // only for duplicates, so edits cannot silently change tests.
                var matches: usize = 0;
                for (ctx.tests) |other| if (m.eq(t.name, other.name)) {
                    matches += 1;
                };
                if (matches > 1 and t.number > 0) try list.appendSlice(a, &.{ "-I", try std.fmt.allocPrint(a, "{d},{d}", .{ t.number, t.number }) });
            }
        },
        else => return error.UnsupportedBuildAction,
    }
}
fn projectArgs(a: A, ctx: m.Context, op: Action, t: m.Target, list: *Args) !void {
    if (ctx.kind == .zig) {
        if (op == .run) if (ctx.installedProgram(t.name)) |name| {
            // Never guess a binary for a custom prefix or a cross-target build.
            for (try m.split(a, ctx.arguments)) |arg| {
                if (std.mem.startsWith(u8, arg, "--prefix") or std.mem.startsWith(u8, arg, "-p") or
                    std.mem.startsWith(u8, arg, "-Dtarget") or std.mem.startsWith(u8, arg, "--build-file")) return error.SelectExecutable;
            }
            const binary = try std.mem.concat(a, u8, &.{ name, ".exe" });
            return list.append(a, try path.join(a, &.{ ctx.root, "zig-out", "bin", binary }));
        };
        try list.appendSlice(a, &.{ "zig", "build" });
        if (ctx.config.len != 0) try list.append(a, try std.mem.concat(a, u8, &.{ "-Doptimize=", ctx.config }));
    } else try list.appendSlice(a, &.{ "gradle", "--console=plain" });
    try list.appendSlice(a, try m.split(a, ctx.arguments));
    if (op == .targets or op == .tests) {
        if (ctx.kind == .zig) return list.append(a, "--list-steps");
        const script = try path.join(a, &.{ ctx.root, ".zide/cache/tasks.init.gradle" });
        return list.appendSlice(a, &.{ "--no-configuration-cache", "--no-configure-on-demand", "--init-script", script, "-q", "help", "--dry-run" });
    }
    switch (op) {
        .test_all => {
            if (!ctx.tests_complete) return error.RefreshTestsFirst;
            if (ctx.tests.len == 0) return error.NoTestTasks;
            for (ctx.tests) |item| if (!item.disabled) try list.append(a, item.name);
        },
        .run, .test_one, .build => {
            if (t.name.len > 0) {
                if (t.name[0] == '-') return error.InvalidTarget;
                try list.append(a, t.name);
            } else if (op == .run) try list.append(a, "run");
        },
        else => return error.UnsupportedBuildAction,
    }
    if (ctx.kind == .zig) try list.appendSlice(a, &.{ "--summary", "all" });
}

pub fn make(a: A, book: *const m.Catalog, ctx: m.Context, op: Action, item: ?m.Target) !m.Command {
    const t = item orelse m.Target{ .name = "" };
    if (op == .test_one and (t.disabled or t.name.len == 0)) return error.SelectTest;
    var list: Args = .empty;
    switch (ctx.kind) {
        .cmake => if (op == .run) {
            if (t.file.len == 0) return error.SelectExecutable;
            // Resolved from the File API only when the run button is pressed.
            try list.append(a, t.name);
        } else try cmakeArgs(a, ctx, op, t, &list),
        .zig, .gradle => try projectArgs(a, ctx, op, t, &list),
        .custom => {
            const custom = book.settings.commands[ctx.custom.?];
            const line = switch (op) {
                .build => custom.build,
                .test_one, .test_all => custom.@"test",
                .run => custom.run,
                else => return error.UnsupportedBuildAction,
            };
            try list.appendSlice(a, try m.split(a, line));
            if (list.items.len == 0 or list.items[0].len == 0) return error.MissingCommand;
        },
    }
    if (ctx.kind != .gradle and !(ctx.kind == .cmake and op == .run)) {
        list.items[0] = try tools.program(a, book.tools, list.items[0]);
    }
    // A preset or configured tree owns its generator and cached tool choices.
    if (op == .configure and !ctx.configured and ctx.preset.len == 0 and std.mem.startsWith(u8, ctx.generator, "Ninja")) {
        if (chain.first(book.tools.ninja)) |ninja| {
            if (std.mem.find(u8, ctx.arguments, "CMAKE_MAKE_PROGRAM") == null) {
                try list.append(a, try std.mem.concat(a, u8, &.{ "-DCMAKE_MAKE_PROGRAM:FILEPATH=", ninja }));
            }
        }
    }
    return .{
        .cwd = ctx.root,
        .argv = list.items,
        .purpose = op.purpose(),
        .msvc_compiler = if (ctx.kind == .cmake and (op == .configure or op == .build)) ctx.msvc_compiler else "",
        .title = try std.fmt.allocPrint(a, "{s}{s}{s}{s}{s}", .{ ctx.title, if (ctx.profile.len != 0) " · " else "", ctx.profile, if (t.name.len != 0 and ctx.kind != .custom) " / " else "", if (ctx.kind == .custom) "" else t.name }),
    };
}

fn java(a: A, io: Io, env: *const std.process.Environ.Map) !Str {
    if (env.get("JAVA_HOME")) |home| {
        const file = try path.join(a, &.{ home, "bin/java.exe" });
        if (m.isFile(io, file)) return file;
    }
    return "java.exe";
}
fn distribution(a: A, io: Io, home: Str) !?Str {
    const lib = try path.join(a, &.{ home, "lib" });
    var d = Io.Dir.cwd().openDir(io, lib, .{ .iterate = true }) catch return null;
    defer d.close(io);
    var it = d.iterate();
    var legacy: ?Str = null;
    while (try it.next(io)) |e| {
        if (e.kind != .file or !std.mem.endsWith(u8, e.name, ".jar")) continue;
        if (std.mem.startsWith(u8, e.name, "gradle-gradle-cli-main-")) return try path.join(a, &.{ lib, e.name });
        if (std.mem.startsWith(u8, e.name, "gradle-launcher-")) legacy = try path.join(a, &.{ lib, e.name });
    }
    return legacy;
}
fn gradleJar(a: A, io: Io, env: *const std.process.Environ.Map) !Str {
    if (env.get("GRADLE_HOME")) |home| if (try distribution(a, io, home)) |jar| return jar;
    var dirs = std.mem.tokenizeScalar(u8, env.get("PATH") orelse "", ';');
    while (dirs.next()) |dir| {
        if (!m.isFile(io, try path.join(a, &.{ dir, "gradle.bat" }))) continue;
        if (try distribution(a, io, try path.resolveAlloc(a, &.{ dir, ".." }))) |jar| return jar;
    }
    // A Gradle user home may already have a complete wrapper distribution
    // even without gradle on PATH. Never download a tool during discovery.
    const cache = env.get("GRADLE_USER_HOME") orelse return error.GradleNotFound;
    const root = try path.join(a, &.{ cache, "wrapper/dists" });
    var d = try Io.Dir.cwd().openDir(io, root, .{ .iterate = true });
    defer d.close(io);
    var it = d.iterate();
    var best: ?Str = null;
    var version: std.SemanticVersion = .{ .major = 0, .minor = 0, .patch = 0 };
    while (try it.next(io)) |e| {
        if (e.kind != .directory or !std.mem.startsWith(u8, e.name, "gradle-")) continue;
        const end = std.mem.findScalarLast(u8, e.name, '-') orelse continue;
        if (end <= 7) continue;
        const ver = std.SemanticVersion.parse(e.name[7..end]) catch continue;
        if (ver.order(version) != .gt) continue;
        const base = try path.join(a, &.{ root, e.name });
        var sub = Io.Dir.cwd().openDir(io, base, .{ .iterate = true }) catch continue;
        defer sub.close(io);
        var child = sub.iterate();
        while (try child.next(io)) |entry| {
            if (entry.kind != .directory) continue;
            if (try distribution(a, io, try path.join(a, &.{ base, entry.name, e.name[0..end] }))) |jar| {
                best = jar;
                version = ver;
                break;
            }
        }
    }
    return best orelse error.GradleNotFound;
}
fn gradleCommand(a: A, io: Io, env: *const std.process.Environ.Map, cmd: m.Command, paths: *const chain.Values) !m.Strings {
    var args: Args = .empty;
    const wrapper = try path.join(a, &.{ cmd.cwd, "gradle/wrapper/gradle-wrapper.jar" });
    const jvm = if (chain.first(paths.java_runtime)) |jdk| try path.join(a, &.{ jdk, "bin/java.exe" }) else try java(a, io, env);
    if (path.isAbsolute(jvm) and !m.isFile(io, jvm)) return error.MissingToolchainProgram;
    try args.append(a, jvm);
    if (m.isFile(io, wrapper)) {
        try args.appendSlice(a, &.{ "-classpath", wrapper, "org.gradle.wrapper.GradleWrapperMain" });
    } else {
        const jar = if (chain.first(paths.gradle_home)) |dir|
            try distribution(a, io, dir) orelse return error.MissingToolchainProgram
        else
            try gradleJar(a, io, env);
        if (std.mem.startsWith(u8, path.basename(jar), "gradle-launcher-")) {
            try args.appendSlice(a, &.{ "-classpath", jar, "org.gradle.launcher.GradleMain" });
        } else try args.appendSlice(a, &.{ "-jar", jar });
    }
    try args.appendSlice(a, cmd.argv[1..]);
    return args.items;
}

pub fn prepare(a: A, io: Io, env: *const std.process.Environ.Map, book: *const m.Catalog, ctx: m.Context, op: Action, t: ?m.Target) !m.Command {
    var cmd = try make(a, book, ctx, op, t);
    if (ctx.kind != .gradle and !(ctx.kind == .cmake and op == .run) and path.isAbsolute(cmd.argv[0]) and !m.isFile(io, cmd.argv[0])) {
        if (op == .run and t != null and ctx.installedProgram(t.?.name) != null) return error.BuildTargetFirst;
        if (ctx.kind != .custom) return error.MissingToolchainProgram;
        return error.FileNotFound;
    }
    if (ctx.kind == .cmake and op == .configure) {
        if (ctx.managed_variant) try @import("directories.zig").validate(a, io, ctx.root, ctx.config, ctx.binary);
        // Let clangd and class-layout inspection see the actual compiler,
        // defines and include paths chosen for this new Ninja build tree.
        if (ctx.managed_variant and !ctx.configured and env.get("CMAKE_EXPORT_COMPILE_COMMANDS") == null and
            std.mem.find(u8, ctx.arguments, "CMAKE_EXPORT_COMPILE_COMMANDS") == null)
        {
            cmd.argv = try std.mem.concat(a, Str, &.{ cmd.argv, &.{"-DCMAKE_EXPORT_COMPILE_COMMANDS=ON"} });
        }
        try cmake.query(a, io, ctx);
    }
    if (ctx.kind == .cmake and op == .run) {
        const file = try cmake.executable(a, io, ctx, t.?);
        if (!m.isFile(io, file)) return error.BuildTargetFirst;
        cmd.argv = try a.dupe(Str, &.{file});
    }
    if (ctx.kind == .gradle) {
        cmd.argv = try gradleCommand(a, io, env, cmd, book.tools);
        if (op == .targets or op == .tests) {
            const script = try path.join(a, &.{ ctx.root, ".zide/cache/tasks.init.gradle" });
            try Atomic.replace(io, script, steps.init_script, .{ .create_parent = true, .sync = false });
        }
    }
    return cmd;
}

test "CTest runs exactly the requested literal name and preserves its configuration" {
    var tmp = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer tmp.deinit();
    const a = tmp.allocator();
    const book: m.Catalog = .{ .roots = &.{}, .base = "", .file = "" };
    const ctx: m.Context = .{ .kind = .cmake, .root = "X:/src", .binary = "X:/build debug", .title = "example", .configured = true, .config = "Debug" };
    const cmd = try make(a, &book, ctx, .test_one, .{ .name = "pkg.a[1]+(hello)" });
    try std.testing.expectEqualStrings("ctest --test-dir \"X:/build debug\" -C Debug --output-on-failure --no-tests=error -R ^pkg\\.a\\[1\\]\\+\\(hello\\)$", try cmd.text(a));
    try std.testing.expectError(error.SelectTest, make(a, &book, ctx, .test_one, null));
}

test "custom toolchain is shared by discovery and execution, preserving existing CMake generator choices" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const selection: chain.Values = .{
        .cmake = &.{"E:/Build SDK/cmake.exe"},
        .ctest = &.{"E:/Build SDK/ctest.exe"},
        .ninja = &.{"E:/ninja/ninja.exe"},
        .zig_executable = &.{"E:/Zig SDK/zig.exe"},
    };
    const book: m.Catalog = .{ .roots = &.{}, .base = "", .file = "", .tools = &selection };
    var ctx: m.Context = .{ .kind = .cmake, .root = "X:/src", .binary = "X:/build", .title = "demo", .generator = "Ninja" };
    const configure = try make(a, &book, ctx, .configure, null);
    try t.expectEqualStrings(selection.cmake[0], configure.argv[0]);
    try t.expectEqualStrings("-DCMAKE_MAKE_PROGRAM:FILEPATH=E:/ninja/ninja.exe", configure.argv[configure.argv.len - 1]);
    ctx.preset = "system";
    const preset = try make(a, &book, ctx, .configure, null);
    try t.expect(std.mem.find(u8, try preset.text(a), "CMAKE_MAKE_PROGRAM") == null);
    ctx.configured = true;
    ctx.make_program = "X:/cached/ninja.exe";
    try t.expectEqualStrings(ctx.make_program, (try make(a, &book, ctx, .generator, null)).argv[0]);
    try t.expectEqualStrings(selection.ctest[0], (try make(a, &book, ctx, .tests, null)).argv[0]);
    try t.expectEqualStrings(selection.cmake[0], (try make(a, &book, ctx, .build, null)).argv[0]);
    ctx.kind = .zig;
    try t.expectEqualStrings(selection.zig_executable[0], (try make(a, &book, ctx, .targets, null)).argv[0]);
    try t.expectEqualStrings(selection.zig_executable[0], (try make(a, &book, ctx, .run, .{ .name = "run" })).argv[0]);
}
