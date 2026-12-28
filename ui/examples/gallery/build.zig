//! A separate consumer package. Only the public UI modules are imported.
const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    const sdk = b.option([]const u8, "vulkan-sdk", "Vulkan SDK path") orelse
        b.graph.environ_map.get("VULKAN_SDK") orelse @panic("Set VULKAN_SDK or -Dvulkan-sdk=<path>");
    const ui = b.dependency("zide_ui", .{ .target = target, .optimize = optimize, .@"vulkan-sdk" = sdk, .native = true });
    const exe = b.addExecutable(.{
        .name = "component-gallery",
        .win32_manifest = ui.path("examples/demo.manifest"),
        .root_module = b.createModule(.{ .root_source_file = b.path("main.zig"), .target = target, .optimize = optimize }),
    });
    exe.subsystem = .windows;
    for ([_][]const u8{ "zide_ui", "zide_renderer", "win", "vulkan" }) |name| exe.root_module.addImport(name, ui.module(name));
    b.installArtifact(exe);
    const run = b.addRunArtifact(exe);
    run.setCwd(b.path("."));
    run.setEnvironmentVariable("ZIDE_UI_GALLERY_ROOT", "../..");
    b.step("run", "Open the UI component gallery").dependOn(&run.step);
    const smoke = b.addRunArtifact(exe);
    smoke.setCwd(b.path("."));
    smoke.has_side_effects = true;
    smoke.setEnvironmentVariable("ZIDE_UI_GALLERY_ROOT", "../..");
    smoke.setEnvironmentVariable("ZIDE_UI_GALLERY_TEST", "1");
    b.step("smoke", "Exercise gallery components and capture their rendered frames").dependOn(&smoke.step);
}
