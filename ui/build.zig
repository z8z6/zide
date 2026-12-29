const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{ .default_target = .{
        .cpu_arch = .x86_64,
        .os_tag = .windows,
        .abi = .gnu,
    } });
    const optimize = b.standardOptimizeOption(.{});
    const core = b.addModule("zide_ui", .{
        .root_source_file = b.path("src/root.zig"),
        .target = target,
        .optimize = optimize,
    });
    const tests = b.addTest(.{ .root_module = core });
    const test_step = b.step("test", "Run UI tests and enabled backend tests");
    test_step.dependOn(&b.addRunArtifact(tests).step);
    const sdk = b.option([]const u8, "vulkan-sdk", "Path to the Vulkan SDK") orelse b.graph.environ_map.get("VULKAN_SDK");
    const native = b.option(bool, "native", "Build the Win32/Vulkan backend and example") orelse (target.result.os.tag == .windows and sdk != null);
    if (!native) {
        b.getInstallStep().dependOn(&tests.step);
        return;
    }
    const win = createWinModule(b, target, optimize);
    test_step.dependOn(&b.addRunArtifact(b.addTest(.{ .root_module = win })).step);
    core.addImport("win", win);
    const check = b.addModule("terminal_check", .{
        .root_source_file = b.path("src/components/terminal/native_tests.zig"),
        .target = target,
        .optimize = optimize,
    });
    check.addImport("win", win);
    check.addImport("zide_ui", core);
    const shells = b.addExecutable(.{ .name = "zide-terminal-check", .root_module = check });
    const run_shells = b.addRunArtifact(shells);
    run_shells.has_side_effects = true;
    b.step("test-terminal", "Exercise native terminal sessions").dependOn(&run_shells.step);
    const vulkan = createVulkanModule(b, target, optimize, sdk orelse @panic("Set VULKAN_SDK or -Dvulkan-sdk=<path>"), win);
    const backend_tests = b.addTest(.{ .root_module = vulkan });
    test_step.dependOn(&b.addRunArtifact(backend_tests).step);
    const renderer = b.addModule("zide_renderer", .{
        .root_source_file = b.path("src/renderer.zig"),
        .target = target,
        .optimize = optimize,
    });
    renderer.addImport("win", win);
    renderer.addImport("vulkan", vulkan);
    renderer.addImport("zide_ui", core);
    embedShader(b, renderer, "rectangle", "src/shaders/rectangle.zig");
    embedShader(b, renderer, "mica", "src/shaders/mica.zig");
    embedShader(b, renderer, "text", "src/shaders/text_shader.zig");
    embedShader(b, renderer, "composite", "src/shaders/composite.zig");
    embedShader(b, renderer, "blur", "src/shaders/blur.zig");
    embedShader(b, renderer, "backdrop", "src/shaders/backdrop.zig");
    embedShader(b, renderer, "image", "src/shaders/image.zig");
    embedShader(b, renderer, "plane", "src/shaders/plane.zig");

    const demo = std.Build.Module.CreateOptions{
        .target = target,
        .optimize = optimize,
        .imports = &.{
            .{ .name = "win", .module = win },
            .{ .name = "vulkan", .module = vulkan },
            .{ .name = "zide_ui", .module = core },
            .{ .name = "zide_renderer", .module = renderer },
        },
    };
    const dock = addDemo(b, demo, "dock-demo", "examples/dock.zig");
    b.step("run", "Run the standalone docking example").dependOn(&b.addRunArtifact(dock).step);

    const gallery = addDemo(b, demo, "component-gallery", "examples/gallery/main.zig");
    const run_gallery = b.addRunArtifact(gallery);
    run_gallery.setCwd(b.path("."));
    b.step("gallery", "Explore the UI components").dependOn(&run_gallery.step);
    const smoke = b.addRunArtifact(gallery);
    smoke.setCwd(b.path("."));
    smoke.has_side_effects = true;
    smoke.setEnvironmentVariable("ZIDE_UI_GALLERY_TEST", "1");
    b.step("smoke-gallery", "Exercise the native component gallery and capture frames").dependOn(&smoke.step);
}

fn addDemo(b: *std.Build, options: std.Build.Module.CreateOptions, name: []const u8, path: []const u8) *std.Build.Step.Compile {
    var module = options;
    module.root_source_file = b.path(path);
    const exe = b.addExecutable(.{
        .name = name,
        .win32_manifest = b.path("examples/demo.manifest"),
        .root_module = b.createModule(module),
    });
    exe.subsystem = .windows;
    b.installArtifact(exe);
    b.installFile("src/components/languages/README.md", "bin/notices/language-icons.md");
    b.installFile("src/components/languages/TOML-LICENSE.txt", "bin/notices/TOML-LICENSE.txt");
    b.installFile("src/components/languages/CMake-LICENSE.txt", "bin/notices/CMake-LICENSE.txt");
    b.installFile("src/components/languages/CSharp-LICENSE.txt", "bin/notices/CSharp-LICENSE.txt");
    return exe;
}

fn createWinModule(b: *std.Build, target: std.Build.ResolvedTarget, optimize: std.builtin.OptimizeMode) *std.Build.Module {
    const bindings = b.addTranslateC(.{
        .root_source_file = b.path("src/win/windows.h"),
        .target = target,
        .optimize = optimize,
    });
    const module = b.addModule("win", .{
        .root_source_file = b.path("src/win/root.zig"),
        .target = target,
        .optimize = optimize,
    });
    module.addImport("bindings", bindings.createModule());
    const imaging = b.addTranslateC(.{
        .root_source_file = b.path("src/win/imaging.h"),
        .target = target,
        .optimize = optimize,
    });
    module.addImport("imaging", imaging.createModule());
    const wasapi = b.addTranslateC(.{
        .root_source_file = b.path("src/win/wasapi.h"),
        .target = target,
        .optimize = optimize,
    });
    module.addImport("wasapi", wasapi.createModule());
    module.linkSystemLibrary("ole32", .{});
    module.linkSystemLibrary("user32", .{});
    module.linkSystemLibrary("imm32", .{});
    module.linkSystemLibrary("gdi32", .{});
    module.linkSystemLibrary("dwmapi", .{});
    module.linkSystemLibrary("kernel32", .{});
    module.linkSystemLibrary("winmm", .{});
    return module;
}

fn createVulkanModule(
    b: *std.Build,
    target: std.Build.ResolvedTarget,
    optimize: std.builtin.OptimizeMode,
    sdk: []const u8,
    win: *std.Build.Module,
) *std.Build.Module {
    const bindings = b.addTranslateC(.{
        .root_source_file = b.path("src/vulkan/vulkan.h"),
        .target = target,
        .optimize = optimize,
    });
    bindings.addSystemIncludePath(.{ .cwd_relative = b.pathJoin(&.{ sdk, "Include" }) });

    const module = b.addModule("vulkan", .{
        .root_source_file = b.path("src/vulkan/root.zig"),
        .target = target,
        .optimize = optimize,
    });
    module.addImport("bindings", bindings.createModule());
    module.addImport("win", win);
    const sdk_lib = if (target.result.cpu.arch == .aarch64) "Lib-ARM64" else "Lib";
    module.addObjectFile(.{ .cwd_relative = b.pathJoin(&.{ sdk, sdk_lib, "vulkan-1.lib" }) });
    return module;
}

fn embedShader(b: *std.Build, module: *std.Build.Module, name: []const u8, source: []const u8) void {
    const shader = b.addObject(.{
        .name = name,
        .root_module = b.createModule(.{
            .root_source_file = b.path(source),
            .target = b.resolveTargetQuery(.{ .cpu_arch = .spirv32, .os_tag = .vulkan }),
            .optimize = .fast,
        }),
        .use_llvm = false,
    });
    module.addAnonymousImport(b.fmt("{s}.spv", .{name}), .{ .root_source_file = shader.getEmittedBin() });
}
