//! Native regression. Only the fixture is configured and executed. An
//! optional external LLVM build tree is used strictly as catalog input.
const std = @import("std");
const App = @import("../workbench/app.zig");
const Job = @import("../editor/build_job.zig");
const input = @import("input.zig");
const capture = @import("frame_capture.zig");
const m = @import("../build/model.zig");
const Panel = @import("../workbench/targets/build.zig");
const Launch = @import("../workbench/targets/launch.zig");
const api = @import("win").api;
const cwd = std.Io.Dir.cwd;
const scenario = @import("scenario.zig").spec(.build);
const base = scenario.base;
const studio = base ++ "/studio";
const data = scenario.state;
var with_llvm = false;
var dir_step: enum { open, edit, saved } = .open;
var stage: usize = 0;
var next: f32 = 0;
var limit: f32 = 60;

pub fn prepare(init: std.process.Init) !void {
    if (!m.eq(init.environ_map.get("ZIDE_STATE") orelse "", data)) return error.BadTestState;
    const a = init.arena.allocator();
    const io = init.io;
    try cwd().createDirPath(io, data ++ "/config");
    try cwd().createDirPath(io, studio ++ "/.zide");
    try cwd().writeFile(io, .{ .sub_path = data ++ "/config/preferences.json", .data = "{\"theme\":\"dark\",\"sound\":false}" });
    try cwd().writeFile(io, .{ .sub_path = scenario.entry.?, .data = "Build panel test\n" });
    try cwd().writeFile(io, .{ .sub_path = studio ++ "/stream.c", .data =
        \\#include <stdio.h>
        \\#include <stdlib.h>
        \\__declspec(dllimport) void __stdcall Sleep(unsigned long);
        \\int main(int argc, char **argv) {
        \\    if (argc > 1) {
        \\        const char *mode = getenv("ZIDE_LAUNCH_EXAMPLE");
        \\        FILE *file = fopen("demo.txt", "r");
        \\        if (!mode || !file || argc != 2) return 7;
        \\        fclose(file);
        \\        printf("CONFIG_OK %s %s\n", argv[1], mode);
        \\        return 0;
        \\    }
        \\    for (int n=0; n<100; ++n) printf("Output row %d\n", n);
        \\    for (int n=0; n<42; ++n) printf("segment-%02d ", n);
        \\    puts("END_OF_LONG_LINE");
        \\    puts("NATIVE_STREAM"); fflush(stdout);
        \\    fputs("STREAM_STDERR\n", stderr); fflush(stderr);
        \\    Sleep(30000);
        \\    return 0;
        \\}
    });
    try cwd().writeFile(io, .{ .sub_path = studio ++ "/CMakeLists.txt", .data =
        \\cmake_minimum_required(VERSION 3.20)
        \\set(CMAKE_C_COMPILER zig cc)
        \\project(Sample C)
        \\add_executable(stream stream.c)
        \\set_target_properties(stream PROPERTIES OUTPUT_NAME stream-cli)
        \\enable_testing()
        \\add_custom_target(greet COMMAND cmake -E echo "CHANNEL_BUILD")
        \\add_test(NAME "alpha.example[1]" COMMAND cmake -E echo "CHANNEL_TEST")
        \\add_test(NAME "beta.example" COMMAND cmake -E true)
        \\add_test(NAME "disabled" COMMAND cmake -E false)
        \\set_tests_properties(disabled PROPERTIES DISABLED TRUE)
        \\add_test(NAME stream.case COMMAND stream "source file")
        \\set_tests_properties(stream.case PROPERTIES ENVIRONMENT ZIDE_LAUNCH_EXAMPLE=env_ok WORKING_DIRECTORY "${CMAKE_CURRENT_SOURCE_DIR}")
        \\
    });
    try cwd().writeFile(io, .{ .sub_path = studio ++ "/build.zig", .data =
        \\const std = @import("std");
        \\pub fn build(b: *std.Build) void {
        \\    const value = "dynamic";
        \\    _ = b.step("test-" ++ value, "Step computed by Zig");
        \\}
    });
    var settings: m.Settings = .{ .commands = &.{.{
        .name = "Demo CLI",
        .cwd = ".",
        .build = "cmake -E echo SECOND_BUILD",
        .@"test" = "cmake -E false",
        .run = "cmake -E echo CHANNEL_RUN",
    }} };
    if (init.environ_map.get("ZIDE_BUILD_LLVM")) |root| {
        with_llvm = true;
        settings.paths = try a.dupe(m.Str, &.{ try std.fs.path.resolveAlloc(a, &.{ root, "..", "build" }), root });
    }
    try cwd().writeFile(io, .{ .sub_path = studio ++ "/.zide/build.json", .data = try std.json.Stringify.valueAlloc(a, settings, .{}) });
}
fn snap(app: *App, name: m.Str) !void {
    try capture.save(app.process.io, app.allocator, app.desk.main.renderer, name);
}
fn checkDropdown(app: *App) !void {
    const o = &app.overlay;
    if (!o.targetMenu() or o.input() or o.count == 0) return error.BadDropdown;
    // The first visible hit must occupy the very top of the menu, with
    // only a small margin for the rounded surface, in all four selectors.
    const first = try input.target(&app.desk.main, .{ .target_row = o.first });
    if (first.y - o.bounds.y > 26) return error.DropdownSearchSpace;
}

fn click(app: *App, mode: m.Mode, op: Panel.Op) !void {
    const s = &app.desk.main;
    try input.click(s, try input.target(s, .{ .build_item = .{ .mode = mode, .op = op } }));
}
fn launchClick(app: *App, kind: m.LaunchKind, op: Launch.Op) !void {
    const s = &app.desk.main;
    try input.click(s, try input.target(s, .{ .launch_item = .{ .kind = kind, .op = op } }));
}
fn fill(app: *App, kind: m.LaunchKind, index: usize, text: m.Str) !void {
    try launchClick(app, kind, .{ .field = index });
    try input.key(&app.desk.main, 'A', .{ .control = true });
    try input.typeText(&app.desk.main, text);
}
fn contains(job: *Job, bytes: m.Str) bool {
    for (job.lines.items) |line| if (std.mem.find(u8, line, bytes) != null) return true;
    return false;
}
fn success(job: *Job, text: m.Str) !void {
    if (job.success == true and contains(job, text)) return;
    for (job.lines.items) |line| std.debug.print("  {s}\n", .{line});
    return error.MissingJobOutput;
}
fn select(app: *App, title: m.Str, kind: m.Kind) !void {
    const mgr = &app.layer.builds;
    const catalog = mgr.book() orelse return error.NoCatalog;
    for (catalog.entries.items, 0..) |entry, i| {
        if (entry.kind != kind or !m.eq(entry.title, title)) continue;
        if (kind != .custom and !m.samePath(entry.root, catalog.base)) continue;
        if (kind == .cmake and (!entry.managed_variant or !m.eq(entry.config, "Debug"))) continue;
        mgr.select(i);
        return;
    }
    return error.MissingSample;
}
pub fn exercise(app: *App, comptime resize: anytype) !void {
    const now = app.time();
    if (now < next) return;
    if (now > limit) return error.BuildWindowTimeout;
    const layer = app.layer;
    const mgr = &layer.builds;
    const s = &app.desk.main;
    const needs_live_task = (stage >= 36 and stage <= 40) or stage == 68;
    if (!needs_live_task and (layer.tasksRunning() or mgr.queued != null or mgr.refresh_after_build)) return;
    if (mgr.problem) |err| {
        std.debug.print("Failed to load targets: {s}\n", .{mgr.failureOutput()});
        return err;
    }
    // A catalog change or typed filter may still be waiting for its first
    // interactive frame. Wait for the visible rows, not just the worker.
    const builds = &layer.targets.browser;
    if (layer.frame.dock.isActive(.targets) and !layer.targets.configuring and (builds.generation != mgr.generation or (builds.dirty and mgr.current() != null))) {
        app.desk.invalidate();
        return;
    }
    errdefer std.debug.print("Failed stage {d} ({s})\n", .{ stage, app.overlay.notifications.latest() orelse "-" });
    switch (stage) {
        0 => {
            app.sound.enabled = false;
            try app.command(.layout_reset);
            try app.command(.target_programs);
            try input.send(s, .pointer_left);
        },
        1 => {
            const book = mgr.book() orelse return error.NoCatalog;
            std.debug.print("Native project: {s}\n", .{book.base});
            if (with_llvm) {
                for (book.entries.items, 0..) |e, i| {
                    if (e.configured and e.contains(.build, "clang") and e.targets.len > 1000) {
                        mgr.select(i);
                        break;
                    }
                } else return error.MissingExternalTargets;
            }
        },
        2 => {
            try snap(app, "build-native");
            if (with_llvm) {
                try input.click(s, try input.target(s, .cmd(.pick_target)));
            }
        },
        3 => {
            if (!with_llvm) {
                try select(app, "Sample", .cmake);
                stage = 8;
            } else {
                try checkDropdown(app);
                const count = app.overlay.count;
                if (count < 1000) return error.NoLLVMChoices;
                try input.key(s, api.VK_END, .{});
                if (app.overlay.selected + 1 != count) return error.LastTarget;
                try input.key(s, api.VK_PRIOR, .{});
                if (app.overlay.selected + 1 + layer.targets.picker.page_size != count) return error.TargetPage;
                try input.key(s, api.VK_HOME, .{});
                try input.typeText(s, "MLIR-OPT");
                if (app.overlay.count != count or app.overlay.selected == 0) return error.TargetListFiltered;
            }
        },
        4 => {
            try checkDropdown(app);
            const index = app.overlay.selected;
            if (index < app.overlay.first or index >= app.overlay.first + layer.targets.picker.page_size) return error.TargetNotRevealed;
            const selected = try input.target(s, .{ .target_row = index });
            for (s.list.commands.items) |cmd| {
                if (cmd.paint == .text and m.eq(cmd.paint.text.value, "mlir-opt") and @abs(cmd.bounds.y - selected.y) < 22) break;
            } else return error.InexactLLVMTarget;
            try snap(app, "targets-llvm");
            try input.key(s, api.VK_ESCAPE, .{});
        },
        5 => {
            try click(app, .build, .{ .field = 0 });
            try input.typeText(s, "mlir-opt");
        },
        6 => {
            if (builds.rows.items.len == 0 or builds.rows.items.len > 80) return error.BadFilter;
            try snap(app, "build-llvm");
            try click(app, .build, .clear);
            try click(app, .build, .generator);
        },
        7 => {
            const list = mgr.nativeTargets() orelse return error.NoGeneratorTargets;
            if (list.len <= mgr.current().?.targets.len) return error.IncompleteGeneratorTargets;
            try click(app, .build, .{ .field = 0 });
            try input.typeText(s, "clean");
            if (!m.eq(builds.box.value(), "clean")) return error.NinjaFilterInputLost;
        },
        8 => {
            const t = builds.selectedItem(layer) orelse return error.NoFilteredGeneratorTarget;
            if (!m.eq(t.name, "clean")) return error.MissingExactTarget;
            try snap(app, "build-ninja");
            try click(app, .build, .all);
            try select(app, "Sample", .cmake);
        },
        9 => {
            const ctx = mgr.current() orelse return error.MissingSample;
            if (!m.eq(ctx.title, "Sample") or !m.samePath(ctx.root, mgr.book().?.base)) return error.UnsafeTestProject;
            if (!ctx.managed_variant) return error.MissingBuildDirectory;
            switch (dir_step) {
                .open => {
                    try click(app, .build, .edit);
                    dir_step = .edit;
                    next = app.time() + 0.25;
                    return;
                },
                .edit => {
                    if (builds.form.count() != 2) return error.MissingBuildDirectory;
                    try input.key(s, api.VK_TAB, .{});
                    try input.typeText(s, "native output");
                    try click(app, .build, .save);
                    dir_step = .saved;
                    next = app.time() + 0.25;
                    return;
                },
                .saved => if (!m.eq(std.fs.path.basename(ctx.binary), "native output")) return error.DirectoryNotRestored,
            }
            try click(app, .build, .configure);
        },
        10 => {
            if (layer.output.build.success != true) return error.ConfigureFailed;
            const ctx = mgr.current() orelse return error.MissingSample;
            if (!ctx.configured or !ctx.contains(.build, "greet")) return error.ExpectedNewTargets;
            try click(app, .build, .{ .field = 0 });
            try input.typeText(s, "GREET");
        },
        11 => {
            if (builds.rows.items.len != 1) return error.BadSampleFilter;
            try click(app, .build, .pin);
            if (!m.eq(mgr.book().?.settings.active.target, "greet")) return error.PinFailed;
            try click(app, .build, .launch);
        },
        12 => {
            try success(&layer.output.build, "CHANNEL_BUILD");
            if (layer.output.tab != .build) return error.WrongOutput;
            try app.command(.target_tests);
        },
        13 => try click(app, .tests, .query),
        14 => {
            const ctx = mgr.current() orelse return error.MissingSample;
            if (ctx.tests.len != 4 or !ctx.tests[2].disabled) return error.MissingTests;
            try snap(app, "build-tests");
            try click(app, .tests, .launch);
        },
        15 => {
            try success(&layer.output.tests, "alpha.example[1]");
            try success(&layer.output.build, "CHANNEL_BUILD");
            if (layer.output.tab != .tests or contains(&layer.output.tests, "beta.example")) return error.WrongTest;
            const stream = mgr.current().?.tests[3];
            const info = stream.test_info orelse return error.NoCTestCommand;
            if (!m.eq(info.build_target, "stream")) return error.WrongTestOwner;
            try click(app, .tests, .{ .row = 3 });
            if (!m.eq(mgr.book().?.settings.active.target, "stream.case")) return error.InconsistentSelection;
            try input.click(s, try input.target(s, .cmd(.build)));
        },
        16 => {
            try success(&layer.output.build, "--target stream");
            if (contains(&layer.output.build, "--target stream.case")) return error.TestNameUsedAsBuildTarget;
            try click(app, .tests, .test_all);
        },
        17 => {
            try success(&layer.output.tests, "beta.example");
            if (layer.output.tests.report.passed != 3 or layer.output.tests.report.skipped != 1) return error.BadTestReport;
            try snap(app, "build-output-tests");
            try select(app, "Demo CLI", .custom);
            try app.command(.target_programs);
        },
        18 => try click(app, .build, .run),
        19 => {
            if (layer.output.tab != .run) return error.WrongRunTab;
            try success(&layer.output.run, "CHANNEL_RUN");
            try success(&layer.output.tests, "beta.example");
            try success(&layer.output.build, "--target stream");
            try click(app, .build, .launch);
        },
        20 => {
            if (contains(&layer.output.build, "CHANNEL_BUILD")) return error.OldOutput;
            try success(&layer.output.build, "SECOND_BUILD");
            try success(&layer.output.run, "CHANNEL_RUN");
            try success(&layer.output.tests, "beta.example");
            try input.click(s, try input.target(s, .{ .output_tab = .run }));
        },
        21 => {
            if (layer.output.tab != .run) return error.WrongRunTab;
            try snap(app, "build-run");
            try app.command(.target_tests);
            if (mgr.current().?.kind != .custom) return error.InconsistentSelection;
        },
        22 => try click(app, .tests, .test_all),
        23 => {
            if (layer.output.tests.success != false or contains(&layer.output.tests, "beta.example")) return error.TestOutputMismatch;
            try success(&layer.output.build, "SECOND_BUILD");
            try success(&layer.output.run, "CHANNEL_RUN");
            const details = try input.target(s, .{ .panel_info = .output });
            try input.click(s, details);
            if (!layer.panel_info.contains(.output)) return error.OutputInfoUnavailable;
            try input.click(s, details);
            try input.click(s, try input.target(s, .cmd(.clear_output)));
            if (layer.output.tests.lines.items.len != 0 or !contains(&layer.output.build, "SECOND_BUILD") or !contains(&layer.output.run, "CHANNEL_RUN")) return error.CrossChannelClear;
            try input.key(s, 'B', .{ .control = true, .shift = true });
        },
        24 => {
            try success(&layer.output.build, "SECOND_BUILD");
            if (contains(&layer.output.build, "CHANNEL_BUILD")) return error.OldPinnedOutput;
            try app.command(.target_programs);
        },
        25 => try click(app, .build, .refresh),
        26 => {
            const pin = mgr.book().?.settings.active;
            if (pin.mode != .tests or mgr.book().?.find(pin.key) == null or mgr.current().?.kind != .custom) return error.PinNotRestored;
            try click(app, .build, .new_command);
        },
        27 => {
            try snap(app, "build-custom");
            try click(app, .build, .{ .field = 0 });
            try input.typeText(s, "Native Entry");
            try input.key(s, api.VK_TAB, .{});
            try input.typeText(s, ".");
            try input.key(s, api.VK_TAB, .{});
            try input.typeText(s, "cmake -E echo SAVED_CLI");
            try input.key(s, api.VK_TAB, .{});
            try input.typeText(s, "cmake -E true");
            try input.key(s, api.VK_TAB, .{});
            try input.typeText(s, "cmake -E echo SAVED_RUN");
            try click(app, .build, .save);
        },
        28 => {
            const entry = mgr.current() orelse return error.EntryNotSaved;
            if (!m.eq(entry.title, "Native Entry") or !m.samePath(entry.root, mgr.book().?.base) or entry.custom == null) return error.EntryNotSaved;
            if (!m.eq(mgr.book().?.settings.commands[entry.custom.?].run, "cmake -E echo SAVED_RUN")) return error.EntryNotSaved;
            try click(app, .build, .launch);
        },
        29 => {
            try success(&layer.output.build, "SAVED_CLI");
            try resize(s, 780, 625);
        },
        30 => {
            try snap(app, "build-narrow");
            try select(app, "studio", .zig);
        },
        31 => try click(app, .build, .query),
        32 => {
            const ctx = mgr.current() orelse return error.MissingSample;
            if (!ctx.contains(.tests, "test-dynamic")) return error.NoZigSteps;
            try select(app, "Sample", .cmake);
            try resize(s, 1360, 854);
        },
        33 => {
            if (input.findTarget(s, builds.action(.run)) != null) return error.UtilityIsNotExecutable;
            try click(app, .build, .{ .field = 0 });
            try input.typeText(s, "stream");
        },
        34 => {
            const ctx = mgr.current() orelse return error.MissingSample;
            if (!m.eq(ctx.title, "Sample") or !m.samePath(ctx.root, mgr.book().?.base)) return error.UnsafeTestProject;
            try click(app, .build, .launch);
        },
        35 => {
            if (layer.output.build.success != true) return error.BuildFailed;
            try input.click(s, try input.target(s, .cmd(.run_target)));
        },
        36 => {
            if (layer.output.run.future == null) return error.FailedToStream;
            if (!contains(&layer.output.run, "NATIVE_STREAM") or !contains(&layer.output.run, "STREAM_STDERR")) return;
            if (input.findTarget(s, .cmd(.run_target)) != null or input.findTarget(s, .cmd(.stop_program)) == null) return error.RunIconDidNotChange;
            try snap(app, "build-stream");
            const pos = try input.target(s, .{ .output_scroll = .vertical });
            try input.wheel(s, pos, 120);
            try input.wheelWith(s, pos, -120, .{ .shift = true });
        },
        37 => {
            const run = &layer.output.run;
            if (run.follow or run.offset_x <= 0 or run.future == null) return error.OutputScrollFailed;
            const handle = try input.target(s, .{ .output_scroll = .horizontal });
            try input.drag(s, handle, .{ .x = handle.x + 65, .y = handle.y }, false);
            if (run.offset_x <= 54) return error.OutputDragFailed;
            try input.key(s, 'B', .{ .control = true, .shift = true });
        },
        38 => {
            if (layer.output.build.future != null) return;
            try success(&layer.output.build, "--target stream");
            if (layer.output.run.future == null or layer.output.tab != .build) return error.OverlappingTasksLost;
            try input.click(s, try input.target(s, .{ .output_tab = .run }));
        },
        39 => {
            if (layer.output.run.follow or layer.output.run.offset_x <= 54 or layer.output.tab != .run) return error.OutputPositionLost;
            try input.click(s, try input.target(s, .{ .output_tab = .build }));
        },
        40 => {
            if (layer.output.tab != .build or input.findTarget(s, .cmd(.stop_task)) != null) return error.StopNotIsolated;
            try input.click(s, try input.target(s, .cmd(.stop_program)));
        },
        41 => {
            if (input.findTarget(s, .cmd(.stop_program)) != null or input.findTarget(s, .cmd(.run_target)) == null) return error.RunIconNotRestored;
            if (layer.output.run.success != false or !layer.output.run.cancelled) return error.CancellationFailed;
            try success(&layer.output.build, "--target stream");
            if (!m.eq(mgr.current().?.title, "Sample") or !m.samePath(mgr.current().?.root, mgr.book().?.base)) return error.UnsafeTestProject;
            try app.command(.target_programs);
        },
        42 => {
            if (!m.eq((builds.selectedItem(layer) orelse return error.SelectionLost).name, "stream")) return error.SelectionLost;
            try launchClick(app, .run, .linked);
        },
        43 => {
            if (!layer.frame.dock.isActive(.targets) or !layer.targets.configuring or !layer.targets.editor.linked()) return error.NoRunPanel;
            try fill(app, .run, Launch.name, "Stream CLI");
            try input.key(s, api.VK_TAB, .{});
            try input.key(s, api.VK_TAB, .{});
            try input.typeText(s, "\"source file\"");
            try fill(app, .run, Launch.cwd, ".");
            try fill(app, .run, Launch.env, "ZIDE_LAUNCH_EXAMPLE=env_ok");
            try launchClick(app, .run, .start);
        },
        44 => {
            try success(&layer.output.run, "CONFIG_OK source file env_ok");
            if (contains(&layer.output.run, "NATIVE_STREAM") or contains(&layer.output.run, "ZIDE_LAUNCH_EXAMPLE=")) return error.OutputNotIsolated;
            try snap(app, "run-config");
            try launchClick(app, .run, .pick_link);
        },
        45 => {
            try checkDropdown(app);
            if (app.overlay.mode != .link_pick or app.overlay.selected == 0) return error.CurrentLinkMissing;
            try snap(app, "target-link");
            try input.key(s, api.VK_ESCAPE, .{});
        },
        46 => try launchClick(app, .run, .pick_build),
        47 => {
            try checkDropdown(app);
            if (app.overlay.mode != .build_pick or app.overlay.selected != 0) return error.BuildDefaultMissing;
            try input.key(s, api.VK_ESCAPE, .{});
            try app.command(.theme_light);
        },
        48 => {
            try snap(app, "run-config-light");
            try app.command(.theme_dark);
            try launchClick(app, .run, .add);
        },
        49 => {
            try fill(app, .run, Launch.name, "Standalone");
            try fill(app, .run, Launch.program, "cmake");
            try fill(app, .run, Launch.arguments, "-E echo STANDALONE_RUN");
            try input.key(s, 'S', .{ .control = true });
        },
        50 => {
            if (mgr.book().?.settings.run_configs.items.len != 2) return error.MissingRunConfig;
            try input.key(s, api.VK_F5, .{ .control = true });
        },
        51 => {
            try success(&layer.output.run, "STANDALONE_RUN");
            if (contains(&layer.output.run, "CONFIG_OK")) return error.OldRunOutput;
            try app.command(.target_tests);
        },
        52 => try click(app, .tests, .query),
        53 => try launchClick(app, .tests, .linked),
        54 => {
            if (!layer.targets.configuring or !layer.targets.editor.linked()) return error.NoTestConfiguration;
            try fill(app, .tests, Launch.name, "CTest single");
            try fill(app, .tests, Launch.arguments, "--timeout 20");
            try launchClick(app, .tests, .start);
        },
        55 => {
            try success(&layer.output.tests, "alpha.example[1]");
            if (contains(&layer.output.tests, "beta.example") or !contains(&layer.output.tests, "--timeout 20")) return error.TestConfigIgnored;
            try success(&layer.output.run, "STANDALONE_RUN");
            try app.command(.target_tests);
        },
        56 => {
            try launchClick(app, .tests, .all);
        },
        57 => {
            try fill(app, .tests, Launch.name, "CTest suite");
            try launchClick(app, .tests, .save);
        },
        58 => {
            try snap(app, "test-config");
            try input.click(s, try input.target(s, .cmd(.target_tests)));
        },
        59 => try click(app, .tests, .refresh),
        60 => {
            const settings = mgr.book().?.settings;
            if (settings.run_configs.items.len != 2 or settings.test_configs.items.len != 2 or settings.active.kind() != .tests or !m.eq(settings.active.profile, "CTest suite")) return error.ConfigurationNotRestored;
            try input.click(s, try input.target(s, .cmd(.run_target)));
        },
        61 => {
            try success(&layer.output.tests, "beta.example");
            try success(&layer.output.run, "STANDALONE_RUN");
            if (layer.output.tests.report.passed != 3 or layer.output.tests.report.skipped != 1) return error.InvalidSuite;
            try app.command(.target_configs);
            try resize(s, 780, 625);
        },
        62 => {
            try snap(app, "run-config-narrow");
            try launchClick(app, .tests, .choose);
        },
        63 => try launchClick(app, .run, .{ .row = 0 }),
        64 => try launchClick(app, .run, .start),
        65 => {
            try success(&layer.output.run, "CONFIG_OK source file env_ok");
            try success(&layer.output.tests, "beta.example");
            try success(&layer.output.build, "--target stream");
            try resize(s, 1360, 854);
            try app.command(.target_configs);
        },
        66 => try launchClick(app, .tests, .add),
        67 => {
            try fill(app, .tests, Launch.name, "Stream CLI");
            try fill(app, .tests, Launch.program, "cmake");
            try fill(app, .tests, Launch.arguments, "-E sleep 30");
            try input.key(s, api.VK_RETURN, .{ .control = true });
        },
        68 => {
            if (layer.output.tests.future == null or input.findTarget(s, .cmd(.run_target)) != null) return error.TestStopIconMissing;
            if (input.findTarget(s, .{ .launch_item = .{ .kind = .tests, .op = .stop } }) == null) return error.MissingDockStop;
            try snap(app, "target-test-running");
            try input.click(s, try input.target(s, .cmd(.stop_tests)));
        },
        69 => {
            if (layer.output.tests.success != false or !layer.output.tests.cancelled or layer.output.run.cancelled) return error.WrongTestCancelled;
            _ = try input.target(s, .cmd(.run_target));
            try fill(app, .tests, Launch.arguments, "-E echo DIRECT_TEST");
            try input.key(s, api.VK_RETURN, .{ .control = true });
        },
        70 => {
            try success(&layer.output.tests, "DIRECT_TEST");
            if (contains(&layer.output.tests, "beta.example") or mgr.book().?.settings.test_configs.items.len != 3) return error.StaleTestOutput;
            try fill(app, .tests, Launch.name, "Standalone test");
            try launchClick(app, .tests, .save);
        },
        71 => {
            const settings = mgr.book().?.settings;
            if (settings.test_configs.items.len != 3 or !m.eq(settings.active.profile, "Standalone test") or settings.active.kind() != .tests) return error.RenameNotIsolated;
            try launchClick(app, .tests, .remove);
        },
        72 => {
            if (mgr.book().?.settings.test_configs.items.len != 3) return error.PrematureRemoval;
            try launchClick(app, .tests, .remove);
        },
        73 => {
            if (mgr.book().?.settings.test_configs.items.len != 2) return error.ConfigurationNotRemoved;
            const targets = try input.target(s, .{ .status = .targets });
            if (!layer.frame.barBounds(.right).contains(targets)) return error.MissingTargetsShortcut;
            try input.click(s, targets);
        },
        74 => {
            if (layer.frame.dock.isActive(.targets)) return error.MissingTargetClose;
            try input.click(s, try input.target(s, .{ .status = .targets }));
        },
        75 => {
            if (!layer.frame.dock.isActive(.targets)) return error.MissingTargetsShortcut;
            try input.click(s, try input.target(s, .cmd(.pick_target)));
        },
        76 => {
            if (app.overlay.mode != .target_pick) return error.NoTargetPicker;
            try checkDropdown(app);
            try snap(app, "target-picker");
            try input.typeText(s, "Stream CLI");
            try input.key(s, api.VK_RETURN, .{});
            if (!m.eq(mgr.book().?.settings.active.profile, "Stream CLI")) return error.BadProfileSwitch;
            app.selectItem(.output);
        },
        77 => {
            if (!layer.frame.dock.isActive(.output)) return error.OutputNotShown;
            const output = try input.target(s, .{ .status = .output });
            if (!layer.frame.barBounds(.bottom).contains(output)) return error.WrongOutputShortcutPosition;
            try input.click(s, output);
        },
        78 => {
            if (layer.frame.dock.isActive(.output)) return error.OutputNotHidden;
            try input.click(s, try input.target(s, .{ .status = .output }));
        },
        79 => {
            if (!layer.frame.dock.isActive(.output)) return error.MissingOutputShortcut;
            try success(&layer.output.run, "CONFIG_OK source file env_ok");
            try success(&layer.output.tests, "DIRECT_TEST");
            try success(&layer.output.build, "--target stream");
            try snap(app, "build-shortcuts");
            try input.click(s, try input.target(s, .cmd(.pick_variant)));
        },
        80 => {
            if (app.overlay.mode != .variant_pick or app.overlay.count == 0) return error.NoVariantPicker;
            try checkDropdown(app);
            try snap(app, "target-variant");
            try input.key(s, api.VK_ESCAPE, .{});
            try app.command(.target_tests);
        },
        81 => try click(app, .tests, .query),
        82 => try input.click(s, try input.target(s, .cmd(.pick_target))),
        83 => {
            try input.typeText(s, "stream.case");
            try input.key(s, api.VK_RETURN, .{});
            const pin = mgr.book().?.settings.active;
            if (!m.eq(pin.target, "stream.case") or pin.mode != .tests or pin.profile.len != 0) return error.InvalidTestChoice;
        },
        84 => try input.click(s, try input.target(s, .cmd(.pick_target))),
        85 => {
            try checkDropdown(app);
            const selected = try input.target(s, .{ .target_row = app.overlay.selected });
            for (s.list.commands.items) |cmd| {
                if (cmd.paint == .text and m.eq(cmd.paint.text.value, "stream.case") and @abs(cmd.bounds.y - selected.y) < 22) break;
            } else return error.CurrentTestMissing;
            try snap(app, "target-tests");
            try input.click(s, try input.target(s, .cmd(.target_configs)));
        },
        86 => {
            const editor = &layer.targets.editor;
            const draft = editor.draft();
            const settings = mgr.book().?.settings;
            if (!layer.targets.configuring or !editor.editing or editor.kind != .tests or !draft.before_build or !m.eq(draft.target, "stream.case") or draft.number == 0) return error.BadTestDraft;
            if (editor.dirty() or settings.active.profile.len != 0 or settings.test_configs.items.len != 2) return error.SavedOnPreview;
            try fill(app, .tests, Launch.name, "Draft only");
            try input.click(s, try input.target(s, .cmd(.pick_variant)));
        },
        87 => {
            try input.key(s, api.VK_RETURN, .{});
            const editor = &layer.targets.editor;
            if (!editor.dirty() or !m.eq(editor.draft().name, "Draft only")) return error.LostDraft;
            try input.key(s, api.VK_ESCAPE, .{});
        },
        88 => {
            if (layer.targets.editor.dirty() or !m.eq(layer.targets.editor.draft().name, "stream.case")) return error.RevertDraft;
            try input.click(s, try input.target(s, .cmd(.run_target)));
        },
        89 => {
            try success(&layer.output.tests, "stream.case");
            if (contains(&layer.output.tests, "beta.example")) return error.WrongTest;
            if (app.process.environ_map.get("ZIDE_LLDB_DAP") == null) {
                try app.command(.quit);
                return;
            }
            try input.click(s, try input.target(s, .cmd(.debug_start)));
        },
        90 => {
            const session = &layer.debug_session;
            if (session.state == .failed) return error.DebugAdapterFailed;
            if (session.state != .paused or session.frame() == null or session.pending.items.len != 0) return;
            if (!std.ascii.endsWithIgnoreCase(session.target, "stream-cli.exe") or session.arguments.len != 1 or !m.eq(session.arguments[0], "source file") or !m.samePath(session.cwd, mgr.book().?.base)) return error.WrongCTestDebugLaunch;
            if (session.environment.len != 1 or !m.eq(session.environment[0], "ZIDE_LAUNCH_EXAMPLE=env_ok")) return error.WrongCTestDebugEnvironment;
        },
        91 => {
            if (layer.debug_session.state != .paused or layer.debug_session.pending.items.len != 0) return;
            try snap(app, "target-debug");
            try input.key(s, api.VK_F5, .{});
        },
        92 => {
            if (layer.debug_session.adapter != null) return;
            if (layer.debug_session.exit_code != 0) return error.DebugFixtureFailed;
            std.debug.print("Shared target: native CTest, executable owner, arguments, environment and LLDB stop OK\n", .{});
            try app.command(.quit);
        },
        else => return error.TestDidNotExit,
    }
    std.debug.print("Build stage {d} OK\n", .{stage});
    stage += 1;
    next = app.time() + @as(f32, if (stage == 1) 1.0 else 0.27);
    limit = app.time() + @as(f32, if (stage == 32 or stage == 10 or stage == 35 or stage == 16) 240 else 50);
    app.desk.startAnimation(app.time(), 0.35);
    app.desk.invalidate();
}
