//! Integration checks. A supplied checkout is only inspected, never built
//! or reconfigured. Generated fixtures and reports stay in the Zig cache.
const std = @import("std");
const m = @import("build/model.zig");
const discover = @import("build/discovery.zig");
const cmake = @import("build/cmake.zig");
const commands = @import("build/commands.zig");
const steps = @import("build/steps.zig");
const Str = m.Str;
const path = std.fs.path;
const Io = std.Io;
const cwd = Io.Dir.cwd;
const print = std.debug.print;
const check_dir = ".zig-cache/build-check";

const Check = struct {
    a: m.Allocator,
    io: Io,
    env: *const std.process.Environ.Map,

    fn exec(self: Check, cmd: m.Command) !Str {
        print("  > {s}\n", .{try cmd.text(self.a)});
        const result = try std.process.run(self.a, self.io, .{
            .argv = cmd.argv,
            .cwd = .{ .path = cmd.cwd },
            .environ_map = self.env,
            .stdout_limit = .limited(128 << 20),
            .stderr_limit = .limited(16 << 20),
            .timeout = .{ .duration = .{ .raw = .fromMilliseconds(180000), .clock = .awake } },
        });
        if (!result.term.success()) {
            print("{s}\n{s}\n", .{ result.stdout, result.stderr });
            return error.CommandFailed;
        }
        return result.stdout;
    }
    fn run(self: Check, book: *const m.Catalog, ctx: m.Context, op: commands.Action, t: ?m.Target) !Str {
        return self.exec(try commands.prepare(self.a, self.io, self.env, book, ctx, op, t));
    }
    fn llvm(self: Check, dir: Str) !void {
        const a = self.a;
        const io = self.io;
        const start = Io.Clock.awake.now(io).toMilliseconds();
        const root = try cwd().realPathFileAlloc(io, dir, a);
        const book = try discover.scan(a, io, .{ .roots = &.{root} });
        print("Found {d} contexts in {d} ms, warning={s}\n", .{ book.entries.items.len, Io.Clock.awake.now(io).toMilliseconds() - start, book.warning });
        var llvm_source = false;
        var matches: usize = 0;
        for (book.entries.items) |ctx| {
            if (ctx.kind != .cmake) continue;
            if (m.samePath(ctx.root, try path.join(a, &.{ root, "llvm" }))) llvm_source = true;
            if (!ctx.configured or !ctx.targets_complete) {
                if (ctx.preset.len != 0 or m.eq(ctx.profile, "Debug")) print("  {s}: {s} {s} {s}\n", .{ ctx.title, ctx.profile, ctx.root, ctx.problem });
                continue;
            }
            print("  {s} / {s} · {s} · {s} · {d} targets\n", .{ ctx.title, ctx.profile, ctx.generator, ctx.binary, ctx.targets.len });
            if (!ctx.contains(.build, "clang") or !ctx.contains(.build, "clangSema")) continue;
            const cases = try cmake.tests(a, try self.run(&book, ctx, .tests, null));
            print("    {d} CTest tests\n", .{cases.len});
            if (matches == 0 and std.mem.startsWith(u8, ctx.generator, "Ninja")) {
                const raw = try self.run(&book, ctx, .generator, null);
                const nodes = try cmake.ninja(a, raw);
                for ([_]Str{ "all", "clean", "install", "help", "clang" }) |name| _ = try find(nodes, name);
                print("    {d} Ninja targets including aliases, intermediate files and maintenance targets\n", .{nodes.len});
                const native = try a.alloc(Str, nodes.len);
                for (nodes, native) |n, *ptr| ptr.* = n.name;
                try cwd().writeFile(io, .{ .sub_path = check_dir ++ "/ninja.json", .data = try std.json.Stringify.valueAlloc(a, native, .{}) });
            }
            const report = try std.fmt.allocPrint(a, check_dir ++ "/llvm-{d}.json", .{matches});
            const names = try a.alloc(Str, ctx.targets.len);
            const tests = try a.alloc(Str, cases.len);
            for (ctx.targets, names) |t, *out| out.* = t.name;
            for (cases, tests) |t, *out| out.* = t.name;
            try cwd().writeFile(io, .{ .sub_path = report, .data = try std.json.Stringify.valueAlloc(a, .{ .binary = ctx.binary, .config = ctx.config, .targets = names, .tests = tests }, .{ .whitespace = .indent_2 }) });
            if (matches == 0) {
                const file = try path.join(a, &.{ root, "clang/lib/Sema/Sema.cpp" });
                const before = Io.Clock.awake.now(io).toMilliseconds();
                const consumers = try cmake.related(a, io, ctx, file);
                print("    {d} owners and dependents in {d} ms\n", .{ consumers.len, Io.Clock.awake.now(io).toMilliseconds() - before });
                for ([_]Str{ "obj.clangSema", "clangSema", "clang" }) |name| {
                    const t = try find(consumers, name);
                    const cmd = try commands.make(a, &book, ctx, .build, t);
                    print("    {s}: {s}\n", .{ t.detail, try cmd.text(a) });
                    if (m.eq(name, "clang")) print("    Run artifact: {s}\n", .{try cmake.executable(a, io, ctx, t)});
                }
            }
            matches += 1;
        }
        if (!llvm_source or matches == 0) return error.LlvmBuildNotFound;
    }
    fn fixtures(self: Check) !void {
        const a = self.a;
        const io = self.io;
        const base = try cwd().realPathFileAlloc(io, check_dir, a);
        const root = try path.join(a, &.{ base, "fixtures" });
        const external = try path.join(a, &.{ base, "external project" });
        try cwd().createDirPath(io, root);
        try cwd().createDirPath(io, external);
        try cwd().writeFile(io, .{ .sub_path = try path.join(a, &.{ external, "hello.c" }), .data =
            \\#include <stdio.h>
            \\int main(void) { puts("HELLO_NATIVE"); return 0; }
        });
        try cwd().writeFile(io, .{ .sub_path = try path.join(a, &.{ external, "CMakeLists.txt" }), .data =
            \\cmake_minimum_required(VERSION 3.20)
            \\set(CMAKE_C_COMPILER zig cc)
            \\project(Check C)
            \\add_executable(hello hello.c)
            \\enable_testing()
            \\add_custom_target(greet COMMAND "${CMAKE_COMMAND}" -E echo "HELLO_BUILD")
            \\add_test(NAME "unit.a[1]" COMMAND "${CMAKE_COMMAND}" -E echo "HELLO_TEST")
            \\add_test(NAME "unitXab" COMMAND "${CMAKE_COMMAND}" -E true)
            \\
        });
        try cwd().writeFile(io, .{ .sub_path = try path.join(a, &.{ root, "build.zig" }), .data =
            \\const std = @import("std");
            \\pub fn build(b: *std.Build) void {
            \\    const piece = "dynamic";
            \\    const verify = b.addSystemCommand(&.{ "cmake", "-E", "echo", "ZIG_TEST" });
            \\    b.step("test-" ++ piece, "dynamic step").dependOn(&verify.step);
            \\    const start = b.addSystemCommand(&.{ "cmake", "-E", "echo", "ZIG_RUN" });
            \\    b.step("run", "Launch").dependOn(&start.step);
            \\}
        });
        try cwd().writeFile(io, .{ .sub_path = try path.join(a, &.{ root, "settings.gradle" }), .data =
            \\rootProject.name='zide-check'
            \\include 'sub'
        });
        try cwd().createDirPath(io, try path.join(a, &.{ root, "sub/src/main/java" }));
        try cwd().writeFile(io, .{ .sub_path = try path.join(a, &.{ root, "sub/src/main/java/Demo.java" }), .data =
            \\class Demo { public static void main(String[] args) { System.out.println("GRADLE_RUN"); } }
        });
        try cwd().writeFile(io, .{ .sub_path = try path.join(a, &.{ root, "build.gradle" }), .data =
            \\allprojects { apply plugin: 'java' }
            \\project(':sub') { tasks.register('greet') { doLast { println 'GRADLE_OK' } } }
            \\project(':sub') {
            \\  tasks.register('demoLauncher',JavaExec) {
            \\    classpath = sourceSets.main.runtimeClasspath
            \\    mainClass = 'Demo'
            \\  }
            \\}
        });
        const scope: discover.Scope = .{ .roots = &.{root} };
        var book = try discover.scan(a, io, scope);
        try book.save(a, io, .{ .paths = &.{external}, .commands = &.{.{
            .name = "custom",
            .cwd = external,
            .build = "cmake -E echo CUSTOM_BUILD",
            .@"test" = "cmake -E echo CUSTOM_TEST",
            .run = "cmake -E echo CUSTOM_RUN",
        }} });
        book = try discover.scan(a, io, scope);
        var ctx = try context(&book, .cmake);
        _ = try self.run(&book, ctx, .configure, null);
        book = try discover.scan(a, io, scope);
        ctx = try context(&book, .cmake);
        try expect(try self.run(&book, ctx, .build, try find(ctx.targets, "greet")), "HELLO_BUILD");
        const exe = try find(ctx.targets, "hello");
        _ = try self.run(&book, ctx, .build, exe);
        try expect(try self.run(&book, ctx, .run, exe), "HELLO_NATIVE");
        ctx.tests = try cmake.tests(a, try self.run(&book, ctx, .tests, null));
        if (ctx.tests.len != 2) return error.BadTestCount;
        try expect(try self.run(&book, ctx, .test_one, ctx.tests[0]), "out of 1");
        try expect(try self.run(&book, ctx, .test_all, null), "out of 2");
        ctx = try context(&book, .custom);
        try expect(try self.run(&book, ctx, .build, null), "CUSTOM_BUILD");
        try expect(try self.run(&book, ctx, .test_all, null), "CUSTOM_TEST");
        try expect(try self.run(&book, ctx, .run, null), "CUSTOM_RUN");
        ctx = try context(&book, .zig);
        const z = try steps.zig(a, try self.run(&book, ctx, .targets, null));
        try expect(try self.run(&book, ctx, .test_one, try find(z.tests, "test-dynamic")), "ZIG_TEST");
        try expect(try self.run(&book, ctx, .run, try find(z.targets, "run")), "ZIG_RUN");
        ctx = try context(&book, .gradle);
        ctx.arguments = "--offline";
        const g = try steps.gradle(a, try self.run(&book, ctx, .targets, null));
        print("Gradle: {d} targets, {d} test tasks\n", .{ g.targets.len, g.tests.len });
        try expect(try self.run(&book, ctx, .build, try find(g.targets, ":sub:greet")), "GRADLE_OK");
        _ = try self.run(&book, ctx, .test_one, try find(g.tests, ":sub:test"));
        ctx.tests = g.tests;
        ctx.tests_complete = true;
        _ = try self.run(&book, ctx, .test_all, null);
        const launcher = try find(g.targets, ":sub:demoLauncher");
        if (!launcher.runnable) return error.JavaExecNotRecognized;
        try expect(try self.run(&book, ctx, .run, launcher), "GRADLE_RUN");
        try self.presetProject(base);
        print("All build provider checks passed.\n", .{});
    }

    fn presetProject(self: Check, base: Str) !void {
        const a = self.a;
        const io = self.io;
        const root = try path.join(a, &.{ base, "preset project" });
        try cwd().createDirPath(io, root);
        try cwd().writeFile(io, .{ .sub_path = try path.join(a, &.{ root, "CMakeLists.txt" }), .data =
            \\cmake_minimum_required(VERSION 3.21)
            \\project(Profiles NONE)
            \\add_custom_target(sample COMMAND "${CMAKE_COMMAND}" -E echo PRESET_BUILT)
            \\enable_testing()
            \\add_test(NAME preset.first COMMAND "${CMAKE_COMMAND}" -E true)
            \\add_test(NAME preset.second COMMAND "${CMAKE_COMMAND}" -E true)
            \\
        });
        try cwd().writeFile(io, .{ .sub_path = try path.join(a, &.{ root, "CMakePresets.json" }), .data =
            \\{"version":3,"configurePresets":[
            \\  {"name":"base","hidden":true,"generator":"Ninja","binaryDir":"${sourceDir}/out/${presetName}"},
            \\  {"name":"dev","inherits":"base","cacheVariables":{"CMAKE_BUILD_TYPE":"Debug"}}],
            \\ "buildPresets":[{"name":"compile","configurePreset":"dev","targets":["sample"]}],
            \\ "testPresets":[{"name":"subset","configurePreset":"dev","filter":{"include":{"name":"second$"}}}]}
        });
        const scope = discover.Scope{ .roots = &.{root} };
        var book = try discover.scan(a, io, scope);
        const dev = for (book.entries.items) |ctx| {
            if (m.eq(ctx.profile, "dev")) break ctx;
        } else return error.MissingConfigurePreset;
        _ = try self.run(&book, dev, .configure, null);
        book = try discover.scan(a, io, scope);
        const build = for (book.entries.items) |ctx| {
            if (m.eq(ctx.build_preset, "compile")) break ctx;
        } else return error.MissingBuildPreset;
        if (!build.targets_complete or !build.contains(.build, "sample")) return error.MissingPresetTarget;
        try expect(try self.run(&book, build, .build, null), "PRESET_BUILT");
        const subset = for (book.entries.items) |ctx| {
            if (m.eq(ctx.test_preset, "subset")) break ctx;
        } else return error.MissingTestPreset;
        const listed = try cmake.tests(a, try self.run(&book, subset, .tests, null));
        if (listed.len != 1 or !m.eq(listed[0].name, "preset.second")) return error.UnfilteredTestPreset;
        try expect(try self.run(&book, subset, .test_all, null), "out of 1");
    }
};
fn context(book: *m.Catalog, kind: m.Kind) !m.Context {
    for (book.entries.items) |ctx| if (ctx.kind == kind) return ctx;
    return error.MissingContext;
}
fn find(rows: m.Targets, name: Str) !m.Target {
    for (rows) |t| if (m.eq(name, t.name)) return t;
    print("Missing target: {s}\n", .{name});
    return error.TargetNotFound;
}
fn expect(bytes: Str, needle: Str) !void {
    if (std.mem.find(u8, bytes, needle) == null) {
        print("Missing {s} in {s}\n", .{ needle, bytes });
        return error.CheckFailed;
    }
}
pub fn main(init: std.process.Init) !void {
    const a = init.arena.allocator();
    const args = try init.minimal.args.toSlice(a);
    try cwd().createDirPath(init.io, check_dir);
    const check: Check = .{ .a = a, .io = init.io, .env = init.environ_map };
    if (args.len == 2) return check.llvm(args[1]);
    try check.fixtures();
}
