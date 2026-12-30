const std = @import("std");

fn addAppIcon(b: *std.Build, editor: *std.Build.Module, probe: *std.Build.Module, tests: *std.Build.Module) void {
    const id: u16 = 101;
    const options = b.addOptions();
    options.addOption(u16, "icon_resource", id);
    for ([_]*std.Build.Module{ editor, probe, tests }) |module|
        module.addAnonymousImport("app-icon.bgra", .{ .root_source_file = b.path("assets/icons/zide.bgra") });
    // Keep the RC input and its only dependency together in the build cache.
    const files = b.addWriteFiles();
    _ = files.addCopyFile(b.path("assets/icons/zide.ico"), "zide.ico");
    const rc = files.add("zide.rc", b.fmt("{d} ICON \"zide.ico\"\n", .{id}));
    for ([_]*std.Build.Module{ editor, probe }) |module| {
        module.addOptions("app_options", options);
        module.addWin32ResourceFile(.{ .file = rc, .include_paths = &.{files.getDirectory()} });
    }
}

fn useLanguageServer(b: *std.Build, step: *std.Build.Step.Run, install: *std.Build.Step.InstallArtifact) void {
    step.step.dependOn(&install.step);
    if (b.graph.environ_map.get("ZIDE_LANG_EXE") == null) {
        const dir = switch (install.dest_dir.?) {
            .bin => "bin",
            .custom => |value| value,
            else => unreachable,
        };
        step.setEnvironmentVariable("ZIDE_LANG_EXE", projectFile(b, b.pathJoin(&.{ "zig-out", dir, "zide-lang.exe" })));
    }
}

fn useDebugger(b: *std.Build, step: *std.Build.Step.Run) void {
    if (b.graph.environ_map.get("ZIDE_LLDB_DAP") != null) return;
    const exe = projectFile(b, "tools/lldb/bin/lldb-dap.exe");
    // A missing local install must not mask a system LLDB on PATH.
    const stat = std.Io.Dir.cwd().statFile(b.graph.io, exe, .{}) catch return;
    if (stat.kind == .file) step.setEnvironmentVariable("ZIDE_LLDB_DAP", exe);
}

fn projectFile(b: *std.Build, relative: []const u8) []const u8 {
    const cwd = std.process.currentPathAlloc(b.graph.io, b.allocator) catch @panic("Missing build directory");
    return std.fs.path.resolveAlloc(b.allocator, &.{ cwd, b.root.root_dir.path orelse ".", b.root.sub_path, relative }) catch @panic("Out of memory");
}

const Scenarios = @import("src/testing/scenario.zig");

fn useTools(b: *std.Build, run: *std.Build.Step.Run) void {
    if (b.graph.environ_map.get("ZIDE_LSP_DIR") == null) run.setEnvironmentVariable("ZIDE_LSP_DIR", "tools/lsp");
}

const WindowTests = struct {
    b: *std.Build,
    probe: *std.Build.Step.Compile,
    server: *std.Build.Step.InstallArtifact,

    fn create(self: WindowTests, comptime id: Scenarios.Id) *std.Build.Step.Run {
        const b = self.b;
        const run = b.addRunArtifact(self.probe);
        const spec = comptime Scenarios.spec(id);
        run.setCwd(b.path("."));
        run.has_side_effects = true;
        run.setEnvironmentVariable("ZIDE_STYLESHEET", spec.style);
        run.setEnvironmentVariable("ZIDE_STATE", spec.state);
        // Ambient test flags must not select another fixture or project.
        for (std.meta.tags(Scenarios.Id)) |other| {
            if (Scenarios.spec(other).flag) |flag| run.removeEnvironmentVariable(flag);
        }
        if (spec.flag) |flag| run.setEnvironmentVariable(flag, switch (id) {
            .visualization, .preferences, .format => b.graph.zig_exe,
            else => "1",
        });
        // These two scenarios add ui/ and layouts/ and save the result.
        // Start each run at the repo even when a previous run saved all three roots.
        if (id == .main or id == .terminal) {
            run.addArg(".");
        } else if (spec.entry) |path| run.addArg(path);
        if (id == .navigation) run.setEnvironmentVariable("ZIDE_PROJECT_CACHE", spec.base ++ "/project-cache");
        switch (id) {
            .lsp, .visualization, .markdown, .format, .llvm, .frames, .navigation => useLanguageServer(b, run, self.server),
            else => {},
        }
        switch (id) {
            .lsp, .preferences, .editor, .reflection, .format, .llvm, .assets, .debugger, .frames, .memory, .idle, .navigation, .entries => useTools(b, run),
            else => {},
        }
        return run;
    }

    fn add(self: WindowTests, comptime id: Scenarios.Id, description: []const u8) *std.Build.Step.Run {
        const run = self.create(id);
        const name = if (id == .main) "smoke" else "smoke-" ++ @tagName(id);
        self.b.step(name, description).dependOn(&run.step);
        return run;
    }
};

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{ .default_target = .{
        .cpu_arch = .x86_64,
        .os_tag = .windows,
        .abi = .gnu,
    } });
    const optimize = b.standardOptimizeOption(.{});
    const agents = b.step("agents", "Build stdio agents for Windows and Linux x86_64");
    inline for (.{ "windows", "linux" }) |os| {
        const is_linux = comptime std.mem.eql(u8, os, "linux");
        const agent = b.addExecutable(.{
            .name = "zide-agent-" ++ os ++ "-x86_64",
            .root_module = b.createModule(.{
                .root_source_file = b.path("src/agent_main.zig"),
                .target = if (is_linux) b.resolveTargetQuery(.{ .cpu_arch = .x86_64, .os_tag = .linux, .abi = .musl }) else target,
                .optimize = optimize,
            }),
        });
        if (!is_linux) agent.root_module.linkSystemLibrary("kernel32", .{});
        const install = b.addInstallArtifact(agent, .{});
        agents.dependOn(&install.step);
        b.getInstallStep().dependOn(&install.step);
    }
    const net_win = b.addTranslateC(.{ .root_source_file = b.path("src/net/native.h"), .target = target, .optimize = optimize }).createModule();
    const bridge = b.addExecutable(.{
        .name = "zide-proxy",
        .root_module = b.createModule(.{ .root_source_file = b.path("src/bridge.zig"), .target = target, .optimize = optimize }),
    });
    bridge.root_module.addImport("net_win", net_win);
    for ([_][]const u8{ "ws2_32", "winhttp", "advapi32" }) |lib| bridge.root_module.linkSystemLibrary(lib, .{});
    const install_bridge = b.addInstallArtifact(bridge, .{});
    b.getInstallStep().dependOn(&install_bridge.step);
    b.step("proxy", "Build the SSH proxy bridge").dependOn(&install_bridge.step);
    const sdk = b.option([]const u8, "vulkan-sdk", "Path to the Vulkan SDK") orelse
        b.graph.environ_map.get("VULKAN_SDK") orelse
        @panic("Set VULKAN_SDK or pass -Dvulkan-sdk=<path>");
    const ui = b.dependency("zide_ui", .{
        .target = target,
        .optimize = optimize,
        .@"vulkan-sdk" = sdk,
        .native = true,
    });
    const exe = b.addExecutable(.{
        .name = "zide",
        .win32_manifest = b.path("src/zide.manifest"),
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/main.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    exe.subsystem = .windows;
    inline for (.{ "zide_ui", "zide_renderer", "win", "vulkan" }) |name|
        exe.root_module.addImport(name, ui.module(name));
    const install_editor = b.addInstallArtifact(exe, .{});
    const lang = b.addExecutable(.{
        .name = "zide-lang",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/lang_server.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    const install_lang = b.addInstallArtifact(lang, .{});
    // Windows locks running executables. A test server must not replace
    // the user's binary or the server used by another optimization mode.
    const test_lang = b.addInstallArtifact(lang, .{
        .dest_dir = .{ .override = .{ .custom = b.fmt("tests/{s}", .{@tagName(optimize)}) } },
    });
    b.getInstallStep().dependOn(&install_lang.step);
    b.step("lang", "Build the native stdio language server").dependOn(&install_lang.step);
    b.step("test-lang", "Test the built-in language parsers and LSP handling").dependOn(&b.addRunArtifact(b.addTest(.{ .root_module = lang.root_module })).step);
    b.getInstallStep().dependOn(&install_editor.step);
    b.installFile("LICENSE", "bin/LICENSE");
    b.installFile("layouts/main.zss", "bin/layouts/main.zss");
    b.installFile("ui/src/components/languages/README.md", "bin/notices/language-icons.md");
    b.installFile("ui/src/components/languages/TOML-LICENSE.txt", "bin/notices/TOML-LICENSE.txt");
    b.installFile("ui/src/components/languages/CMake-LICENSE.txt", "bin/notices/CMake-LICENSE.txt");
    b.installFile("ui/src/components/languages/CSharp-LICENSE.txt", "bin/notices/CSharp-LICENSE.txt");

    const run = b.addRunArtifact(exe);
    // Keep exe-relative data stable across rebuilds instead of running out
    // of a different content-addressed .zig-cache directory each time.
    run.step.dependOn(&install_editor.step);
    run.step.dependOn(&install_bridge.step);
    run.step.dependOn(agents);
    useLanguageServer(b, run, install_lang);
    run.addPassthruArgs();
    run.setCwd(b.path("."));
    useTools(b, run);
    useDebugger(b, run);
    if (b.graph.environ_map.get("ZIDE_STYLESHEET") == null) {
        run.setEnvironmentVariable("ZIDE_STYLESHEET", "layouts/main.zss");
    }
    b.step("run", "Run Zide").dependOn(&run.step);

    const probe = b.addExecutable(.{
        .name = "zide-smoke",
        .win32_manifest = b.path("src/zide.manifest"),
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/smoke.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    inline for (.{ "zide_ui", "zide_renderer", "win", "vulkan" }) |name|
        probe.root_module.addImport(name, ui.module(name));
    const windows = WindowTests{ .b = b, .probe = probe, .server = test_lang };
    _ = windows.add(.main, "Exercise the native editor, capture Vulkan frames and exit");
    _ = windows.add(.navigation, "Follow Zide imports through Zig std, Win32 and Vulkan and back");
    _ = windows.add(.lsp, "Check clangd and native JSON and Markdown in the editor");

    // Use the compiler's own source as a stable workload, never as a project root.
    const edit_bench = b.addExecutable(.{ .name = "zide-bench-edit", .root_module = b.createModule(.{
        .root_source_file = b.path("src/bench_edit.zig"),
        .target = target,
        .optimize = optimize,
    }) });
    edit_bench.root_module.addImport("zide_ui", ui.module("zide_ui"));
    edit_bench.root_module.addImport("win", ui.module("win"));
    const unicode = std.Build.LazyPath.zig_lib.join(b.allocator, "std/unicode.zig") catch @panic("Out of memory");
    for ([_]*std.Build.Module{ probe.root_module, edit_bench.root_module }) |module|
        module.addAnonymousImport("bench-unicode", .{ .root_source_file = unicode });
    const edit_run = b.addRunArtifact(edit_bench);
    edit_run.addPassthruArgs();
    edit_run.has_side_effects = true;
    b.step("bench-edit", "Measure edits, undo storage and reindexing on unicode.zig and optional source files").dependOn(&edit_run.step);
    b.step("bench-editor", "Compare native unicode.zig frames with and without the minimap").dependOn(&windows.create(.frames).step);

    const fixture_files = b.addWriteFiles();
    const fixture_source = fixture_files.addCopyFile(b.path("src/testing/fixtures/mixer.zig"), "mixer.zig");
    const debug_fixture = b.addExecutable(.{
        .name = "mixer",
        .use_llvm = true,
        .root_module = b.createModule(.{
            .root_source_file = fixture_source,
            .target = target,
            .optimize = .Debug,
        }),
    });
    const install_fixture = b.addInstallArtifact(debug_fixture, .{
        .dest_dir = .{ .override = .{ .custom = "debug-fixture" } },
    });
    b.step("debug-fixture", "Build the small LLDB target with symbols").dependOn(&install_fixture.step);
    const debug_check = b.addExecutable(.{
        .name = "zide-debug-check",
        .root_module = b.createModule(.{ .root_source_file = b.path("src/debug_check.zig"), .target = target, .optimize = optimize }),
    });
    debug_check.root_module.addImport("win", ui.module("win"));
    const debug_run = b.addRunArtifact(debug_check);
    const debug_window = windows.add(.debugger, "Exercise the debugger and disassembly in the native editor");
    for ([_]*std.Build.Step.Run{ debug_run, debug_window }) |step| {
        step.setCwd(b.path("."));
        step.step.dependOn(&install_fixture.step);
        useDebugger(b, step);
        step.setEnvironmentVariable("ZIDE_DEBUG_PROGRAM", projectFile(b, "zig-out/debug-fixture/mixer.exe"));
        step.addFileArg(fixture_source);
        step.has_side_effects = true;
    }
    b.step("test-debugger", "Check real LLDB stops, stack frames, locals, stepping and disassembly").dependOn(&debug_run.step);

    _ = windows.add(.git, "Exercise the Git panel in an isolated repository");
    const visual_window = windows.add(.visualization, "Check control flow, inheritance, dependencies and Zig-to-C navigation in a native window");
    visual_window.setEnvironmentVariable("VULKAN_SDK", sdk);
    const assets = windows.add(.assets, "Check image viewing, compiled record layouts, binary editing and per-file views");
    // Compile test data only. The probe never loads or runs these libraries.
    const fixtures = b.addUpdateSourceFiles();
    const project = comptime Scenarios.spec(.assets).base ++ "/project/";
    inline for (.{ "preview.dll", "preview-elf", "libpreview.a" }, 0..) |file, i| {
        const sample = b.addLibrary(.{
            .name = if (i == 0) "zide_windows_sample" else "zide_linux_sample",
            .linkage = if (i == 2) .static else .dynamic,
            .root_module = b.createModule(.{
                .root_source_file = b.path("src/testing/library_fixture.zig"),
                .target = if (i == 0) target else b.resolveTargetQuery(.{ .cpu_arch = .x86_64, .os_tag = .linux, .abi = .musl }),
                .optimize = .ReleaseSmall,
            }),
        });
        if (i == 0) {
            sample.root_module.linkSystemLibrary("kernel32", .{});
        } else if (i == 1) {
            const dependency = b.addLibrary(.{
                .name = "preview_dep",
                .linkage = .dynamic,
                .root_module = b.createModule(.{
                    .root_source_file = b.path("src/testing/library_dependency.zig"),
                    .target = sample.root_module.resolved_target.?,
                    .optimize = .ReleaseSmall,
                }),
            });
            sample.root_module.linkLibrary(dependency);
        }
        fixtures.addCopyFileToSource(sample.getEmittedBin(), project ++ file);
    }
    assets.step.dependOn(&fixtures.step);
    _ = windows.add(.markdown, "Check live Markdown preview, scrolling and navigation in a native window");
    _ = windows.add(.preferences, "Exercise syntax colors, code folding and language paths in the native editor");
    _ = windows.add(.editor, "Verify autosave, wrapping, shortcuts, scrollbars and multi-row tabs");
    _ = windows.add(.reflection, "Preview Zig reflection across nested loops with Alt and inspect the result");
    _ = windows.add(.chrome, "Check title rotation, Git marks and Zig block shading in a native window");
    _ = windows.add(.memory, "Verify allocation budgets, device tracking and performance panel snapshots");
    const idle = windows.add(.idle, "Check idle allocations across timers, rendering and the memory panel");
    if (b.option(bool, "idle-long", "Check the full process history and its wraparound in smoke-idle") orelse false)
        idle.setEnvironmentVariable(Scenarios.spec(.idle).flag.?, "long");
    _ = windows.add(.format, "Verify global and language indentation, formatters, undo and stale results");
    const entries_window = windows.add(.entries, "Launch new Zig and C++ programs and tests from the editor and target browser");
    useDebugger(b, entries_window);
    const build_window = windows.add(.build, "Check the shared target dock, launch toolbar, CTest and separate output channels");
    useDebugger(b, build_window);
    _ = windows.add(.project, "Check templates, the nested folder picker and project creation in a new layer");
    _ = windows.add(.cache, "Check storage, build caches and notifications in a native window");
    const dialogs = windows.add(.dialogs, "Exercise Zide dialogs, directory selection and popup lifetime");
    if (b.option([]const u8, "wsl-sftp", "Absolute path to WSL sftp-server for read-only picker tests")) |server| {
        dialogs.setEnvironmentVariable("ZIDE_TEST_WSL_SFTP", server);
    }
    _ = windows.add(.mica, "Exercise Mica workspaces, palettes and window resizing");
    _ = windows.add(.dock, "Verify native panel groups, caption hit testing, pinning and docking");
    _ = windows.add(.terminal, "Check the docked terminal and compact views");

    const tests = b.addTest(.{ .root_module = b.createModule(.{
        .root_source_file = b.path("src/tests.zig"),
        .target = target,
        .optimize = optimize,
    }) });
    tests.root_module.addImport("zide_ui", ui.module("zide_ui"));
    tests.root_module.addImport("net_win", net_win);
    tests.root_module.addImport("win", ui.module("win"));
    addAppIcon(b, exe.root_module, probe.root_module, tests.root_module);
    const remote_check = b.addExecutable(.{ .name = "zide-remote-check", .root_module = b.createModule(.{
        .root_source_file = b.path("src/remote_check.zig"),
        .target = target,
        .optimize = optimize,
    }) });
    remote_check.root_module.addImport("win", ui.module("win"));
    remote_check.root_module.addImport("net_win", net_win);
    remote_check.root_module.linkSystemLibrary("ws2_32", .{});
    remote_check.root_module.addImport("zide_ui", ui.module("zide_ui"));
    const remote_run = b.addRunArtifact(remote_check);
    const remote_window = windows.add(.remote, "Exercise the native editor on an isolated SSH fixture");
    const test_root = b.option([]const u8, "test-root", "Isolated /tmp/zide-check.NAME/project on the test server") orelse "";
    for ([_]*std.Build.Step.Run{ remote_run, remote_window }) |run_remote| {
        run_remote.setCwd(b.path("."));
        run_remote.setEnvironmentVariable("ZIDE_TEST_ROOT", test_root);
        run_remote.setEnvironmentVariable("ZIDE_SSH_CONFIG", ".zig-cache/remote-check/ssh_config");
        run_remote.setEnvironmentVariable("ZIDE_PROXY_EXE", "zig-out/bin/zide-proxy.exe");
        run_remote.step.dependOn(&install_bridge.step);
        run_remote.has_side_effects = true;
    }
    remote_run.setEnvironmentVariable("ZIDE_STATE", ".zig-cache/remote-check/state");
    b.step("test-remote", "Exercise an isolated SSH/SFTP fixture").dependOn(&remote_run.step);
    const test_step = b.step("test", "Run editor and UI tests");
    const build_exe = b.addExecutable(.{ .name = "zide-build-check", .root_module = b.createModule(.{
        .root_source_file = b.path("src/build_check.zig"),
        .target = target,
        .optimize = optimize,
    }) });
    build_exe.root_module.addImport("zide_ui", ui.module("zide_ui"));
    const build_run = b.addRunArtifact(build_exe);
    build_run.setCwd(b.path("."));
    build_run.has_side_effects = true;
    b.step("test-build", "Verify build discovery, execution and test adapters on isolated projects").dependOn(&build_run.step);
    const lsp_exe = b.addExecutable(.{ .name = "zide-language-check", .root_module = b.createModule(.{
        .root_source_file = b.path("src/lsp_check.zig"),
        .target = target,
        .optimize = optimize,
    }) });
    lsp_exe.root_module.addImport("win", ui.module("win"));
    lsp_exe.root_module.addImport("zide_ui", ui.module("zide_ui"));
    const lsp_run = b.addRunArtifact(lsp_exe);
    useLanguageServer(b, lsp_run, test_lang);
    if (b.option([]const u8, "lsp-suite", "Limit language checks to native, sdk, semantic, formatting, reflection, rename or ir (requires -Dllvm-root)")) |suite| lsp_run.setEnvironmentVariable("ZIDE_LSP_SUITE", suite);
    lsp_run.setCwd(b.path("."));
    useTools(b, lsp_run);
    if (b.option([]const u8, "llvm-root", "LLVM monorepo for the language and search benchmark")) |root| {
        const llvm_build = b.addRunArtifact(build_exe);
        llvm_build.setCwd(b.path("."));
        llvm_build.has_side_effects = true;
        llvm_build.addArg(root);
        build_window.setEnvironmentVariable("ZIDE_BUILD_LLVM", root);
        const record_check = b.addRunArtifact(tests);
        record_check.setEnvironmentVariable("ZIDE_TEST_LAYOUT_ROOT", root);
        record_check.has_side_effects = true;
        b.step("test-layout-llvm", "Inspect llvm::StringRef from the checkout with libclang").dependOn(&record_check.step);
        b.step("test-build-llvm", "Read an existing LLVM CMake model and list CTest cases without compiling").dependOn(&llvm_build.step);
        lsp_run.setEnvironmentVariable("ZIDE_LLVM_ROOT", root);
        const project_cache = b.option(bool, "project-cache", "Use the project's normal .zide cache in LLVM checks") orelse false;
        if (project_cache) lsp_run.setEnvironmentVariable("ZIDE_USE_PROJECT_CACHE", "1");
        const interactive = b.addRunArtifact(exe);
        interactive.step.dependOn(&install_editor.step);
        interactive.step.dependOn(&install_bridge.step);
        useLanguageServer(b, interactive, install_lang);
        useTools(b, interactive);
        interactive.setEnvironmentVariable("ZIDE_STYLESHEET", "layouts/main.zss");
        const acceptance = windows.create(.llvm);
        const graphs = windows.create(.llvm);
        graphs.setEnvironmentVariable("ZIDE_STATE", Scenarios.llvm_graph_state);
        if (b.option(bool, "llvm-layout", "Also inspect llvm::StringRef using the optional local Clang library") orelse false)
            graphs.setEnvironmentVariable("ZIDE_TEST_LLVM_LAYOUT", "1");
        graphs.setEnvironmentVariable(Scenarios.spec(.llvm).flag.?, Scenarios.llvm_graph_mode);
        for ([_]*std.Build.Step.Run{ interactive, acceptance, graphs }) |step| {
            step.setCwd(b.path("."));
            if (!project_cache) step.setEnvironmentVariable("ZIDE_PROJECT_CACHE", Scenarios.spec(.llvm).base);
            step.addArg(root);
            step.has_side_effects = true;
        }
        b.step("smoke-llvm-visualization", "Verify control flow and cross-file classes in a full LLVM checkout").dependOn(&graphs.step);
        b.step("smoke-llvm", "Test navigation on a real LLVM checkout").dependOn(&acceptance.step);
        b.step("run-llvm", "Open LLVM with the caches from test-lsp").dependOn(&interactive.step);
    }
    if (b.option(bool, "files-only", "Only benchmark file discovery and lookup") orelse false) lsp_run.setEnvironmentVariable("ZIDE_FILES_ONLY", "1");
    if (b.option(bool, "wait-index", "Wait for clangd's LLVM background index and verify a non-open symbol") orelse false) lsp_run.setEnvironmentVariable("ZIDE_WAIT_INDEX", "1");
    lsp_run.has_side_effects = true;
    b.step("test-lsp", "Run local language server integration checks or an LLVM benchmark").dependOn(&lsp_run.step);
    test_step.dependOn(&b.addRunArtifact(tests).step);
    test_step.dependOn(&b.addRunArtifact(b.addTest(.{ .root_module = ui.module("zide_ui") })).step);
    const shells = b.addExecutable(.{ .name = "zide-terminal-check", .root_module = ui.module("terminal_check") });
    const run_shells = b.addRunArtifact(shells);
    run_shells.has_side_effects = true;
    b.step("test-terminal", "Exercise native terminal sessions").dependOn(&run_shells.step);
}
