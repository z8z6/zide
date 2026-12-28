//! Exercise the shipped templates, actual hit regions, commands and output.
//! Generate fresh projects on each run to catch first-run bugs.
const std = @import("std");
const App = @import("../workbench/app.zig");
const Project = @import("../project_templates/root.zig");
const m = @import("../build/model.zig");
const Job = @import("../editor/build_job.zig");
const input = @import("input.zig");
const capture = @import("frame_capture.zig");
const scenario = @import("scenario.zig").spec(.entries);
const cwd = std.Io.Dir.cwd;
const Str = m.Str;
var fixture_root: Str = "";
var zig_root: Str = "";
var cpp_root: Str = "";
var installed_root: Str = "";
var nested_root: Str = "";
var stage: usize = 0;
var debug_phase: enum { initial, waiting, finishing } = .initial;
var previous_start: u64 = 0;
var next: f32 = 0;
var limit: f32 = 60;

pub fn prepare(init: std.process.Init) !void {
    const a = init.arena.allocator();
    const io = init.io;
    if (!m.eq(init.environ_map.get("ZIDE_STATE") orelse "", scenario.state)) return error.BadTestState;
    try cwd().createDirPath(io, scenario.entry.?);
    try cwd().createDirPath(io, scenario.state ++ "/config");
    try cwd().writeFile(io, .{ .sub_path = scenario.state ++ "/config/preferences.json", .data = "{\"theme\":\"dark\",\"sound\":false}" });
    var id: [5]u8 = undefined;
    io.random(&id);
    const relative = try std.fmt.allocPrint(a, scenario.base ++ "/project {x}", .{&id});
    try cwd().createDir(io, relative, .default_dir);
    const base = try cwd().realPathFileAlloc(io, relative, a);
    fixture_root = base;
    zig_root = try Project.create(a, io, base, "Orbit", .zig);
    cpp_root = try Project.create(a, io, base, "Horizon", .cpp);
    const main = try std.fs.path.join(a, &.{ zig_root, "src/main.zig" });
    const src = try cwd().readFileAlloc(io, main, a, .limited(65536));
    const second = "\ntest \"other case\" {\n    try std.testing.expect(true);\n}\n";
    try cwd().writeFile(io, .{ .sub_path = main, .data = try std.mem.concat(a, u8, &.{ src, second }) });

    installed_root = try Project.create(a, io, base, "Minimal", .zig);
    const build = try std.fs.path.join(a, &.{ installed_root, "build.zig" });
    const script = try cwd().readFileAlloc(io, build, a, .limited(65536));
    const stop = std.mem.find(u8, script, "    const run = ") orelse return error.MissingTemplateStep;
    try cwd().writeFile(io, .{ .sub_path = build, .data = try std.mem.concat(a, u8, &.{ script[0..stop], "}\n" }) });

    nested_root = try Project.create(a, io, base, "Workshop", .cpp);
    var dir = try cwd().openDir(io, nested_root, .{});
    defer dir.close(io);
    try dir.createDirPath(io, "tools");
    const cmake = try dir.readFileAlloc(io, "CMakeLists.txt", a, .limited(65536));
    try dir.writeFile(io, .{ .sub_path = "CMakeLists.txt", .data = try std.mem.concat(a, u8, &.{ cmake, "\nadd_subdirectory(tools)\n" }) });
    try dir.writeFile(io, .{ .sub_path = "tools/CMakeLists.txt", .data = "add_executable(extra main.cpp)\n" });
    try dir.writeFile(io, .{ .sub_path = "tools/main.cpp", .data = "#include <stdio.h>\nint main() { puts(\"Nested application\"); }\n" });
}

/// Keep failed fixtures for diagnosis. A passing test owns only the fresh
/// random directory created above, never a user's project or the shared cache.
pub fn cleanup(init: std.process.Init) !void {
    const a = init.arena.allocator();
    const io = init.io;
    const project = try cwd().realPathFileAlloc(io, ".", a);
    const cache = try cwd().realPathFileAlloc(io, scenario.base, a);
    const actual = try cwd().realPathFileAlloc(io, fixture_root, a);
    const parent = std.fs.path.dirname(actual) orelse return error.BadTestState;
    const leaf = std.fs.path.basename(actual);
    if (!m.samePath(cache, try std.fs.path.resolveAlloc(a, &.{ project, scenario.base })) or
        !m.samePath(parent, cache) or !m.samePath(actual, fixture_root) or leaf.len != "project ".len + 10 or
        !std.mem.startsWith(u8, leaf, "project ")) return error.BadTestState;
    for (leaf["project ".len..]) |ch| if (!std.ascii.isHex(ch)) return error.BadTestState;
    try cwd().deleteTree(io, actual);
}

fn success(job: *Job, text: Str) !void {
    if (job.success == true) for (job.lines.items) |line| {
        if (std.mem.find(u8, line, text) != null) return;
    };
    std.debug.print("Expected {s}\n", .{text});
    for (job.lines.items) |line| std.debug.print("  {s}\n", .{line});
    return error.ExpectedEntryOutput;
}
fn snap(app: *App, name: Str) !void {
    try capture.save(app.process.io, app.allocator, app.desk.main.renderer, name);
}
fn clickCode(app: *App, text: Str) !void {
    const doc = app.layer.ws.doc();
    const offset = std.mem.find(u8, doc.text(), text) orelse return error.MissingSourceDeclaration;
    const row = doc.rowAt(offset);
    const entry = doc.index.entries.at(row) orelse return error.MissingSourceAction;
    const s = &app.desk.main;
    const p = try input.target(s, .{ .run_entry = row });
    const saved = doc.caret.pos;
    try input.click(s, p);
    if (doc.caret.pos != saved) return error.RunMovedCaret;
    std.debug.print("Clicked {s}:{d} {s}\n", .{ doc.name(), row + 1, @tagName(entry.kind) });
}

pub fn exercise(app: *App) !void {
    const now = app.time();
    if (now < next) return;
    const s = &app.desk.main;
    const layer = app.layer;
    const mgr = &layer.builds;
    const out = &layer.output;
    errdefer {
        std.debug.print("Entry failure at {d} ({s})\n", .{ stage, app.overlay.notifications.latest() orelse "-" });
        for (out.build.lines.items) |line| std.debug.print("  {s}\n", .{line});
        snap(app, "entries-failure") catch {};
    }
    if (now > limit) return error.EntryWindowTimeout;
    if (layer.tasksRunning() or mgr.queued != null or mgr.after_build != null or mgr.refresh_after_build or mgr.script_changed or app.deck.pending != null) return;
    if (mgr.problem) |err| return err;
    if (layer.frame.dock.isActive(.targets) and (layer.targets.browser.generation != mgr.generation or layer.targets.browser.dirty)) {
        app.desk.invalidate();
        return;
    }
    switch (stage) {
        0 => {
            app.sound.enabled = false;
            layer.view.reduced = true;
            try app.openSource(.{ .project = .{ .root = zig_root, .entry = "src/main.zig" } });
        },
        1 => {
            const ctx = mgr.current() orelse return error.NoZigContext;
            const pin = mgr.book().?.settings.active;
            if (!m.samePath(ctx.root, zig_root) or !m.eq(pin.target, "run") or !m.eq(ctx.label(pin.target), "orbit") or !ctx.contains(.tests, "test")) return error.NoInitialZigProgram;
            try snap(app, "entries-zig");
            try clickCode(app, "fn main(");
        },
        2 => {
            try success(&out.run, "Hello, world!");
            if (out.tab != .run) return error.ExpectedRunOutput;
            previous_start = out.run.started;
            try app.command(.build);
        },
        3 => {
            try success(&out.build, "build --summary all");
            if (out.tab != .build or out.run.started != previous_start) return error.BuildLaunchedZig;
            try clickCode(app, "test \"greeting");
        },
        4 => {
            try success(&out.tests, "-Dtest-filter=greeting is not empty");
            try success(&out.tests, "1/1 tests passed");
            if (out.tab != .tests) return error.ExpectedTestOutput;
            try app.command(.target_programs);
            try input.send(s, .pointer_left);
        },
        5 => {
            const p = &layer.targets.browser;
            const rows = p.rows.items;
            const items = p.items(layer);
            if (rows.len < 4 or !items[rows[0]].runnable or !items[rows[1]].testing) return error.ExpectedProgramsFirst;
            try snap(app, "entries-targets");
            try input.click(s, try input.target(s, p.action(.{ .run_row = rows[1] })));
        },
        6 => {
            try success(&out.tests, "2/2 tests passed");
            if (mgr.book().?.settings.active.test_filter.len != 0) return error.StaleTestFilter;
            try app.openSource(.{ .project = .{ .root = cpp_root, .entry = "src/main.cpp" } });
        },
        7 => {
            const ctx = mgr.current() orelse return error.NoCMakeContext;
            const pin = mgr.book().?.settings.active;
            if (!m.samePath(ctx.root, cpp_root) or ctx.configured or !m.eq(ctx.config, "Debug") or !m.eq(pin.target, "horizon_app") or !ctx.contains(.tests, "startup")) return error.NoInitialCMakeProgram;
            const doc = layer.ws.doc();
            doc.jump((std.mem.find(u8, doc.text(), "greeting.hpp") orelse return error.ExpectedHeader) + 2);
            try app.command(.remote_definition);
        },
        8 => {
            if (!m.eq(layer.ws.doc().name(), "greeting.hpp")) {
                if (now > limit - 225) return error.MissingTemplateHeader;
                return;
            }
            if (mgr.current().?.configured) return error.ConfiguredDuringNavigation;
            try input.key(s, @import("win").api.VK_LEFT, .{ .alt = true });
        },
        9 => {
            if (!m.eq(layer.ws.doc().name(), "main.cpp")) return error.ExpectedCPPMain;
            try snap(app, "entries-cpp");
            try clickCode(app, "int main(");
        },
        10 => {
            if (app.process.environ_map.get("ZIDE_LLDB_DAP") != null) {
                const session = &layer.debug_session;
                switch (debug_phase) {
                    .initial => {
                        try app.command(.debug_start);
                        debug_phase = .waiting;
                        return;
                    },
                    .waiting => {
                        if (session.adapter == null or session.state == .failed) return error.NativeEntryNotStopped;
                        const frame = session.frame() orelse return;
                        if (!m.eq(std.fs.path.basename(frame.source.file), "main.cpp") or session.breakpoints.items.len != 0)
                            return error.StoppedInRuntime;
                        std.debug.print("CMake automatic entry: {s}:{d}\n", .{ frame.source.file, frame.source.line });
                        try app.command(.debug_start);
                        debug_phase = .finishing;
                        return;
                    },
                    .finishing => {
                        if (session.adapter != null) return;
                        if (session.exit_code != 0) return error.NativeDebugExit;
                    },
                }
            }
            try success(&out.build, "--target horizon_app");
            try success(&out.run, "Hello, world!");
            if (!mgr.current().?.configured) return error.MissingAutoConfigure;
            const ctx = mgr.current().?;
            if (!m.eq(std.fs.path.basename(ctx.binary), "build-debug")) return error.BadDebugDirectory;
            std.debug.print("Native Debug tree {s}, MSVC driver {s}\n", .{ ctx.binary, ctx.msvc_compiler });
            try app.command(.pick_target);
        },
        11 => {
            if (!app.overlay.targetMenu() or app.overlay.count < 3 or app.overlay.count > 6) return error.NoTargetMenu;
            try snap(app, "entries-menu");
            app.overlay.close();
            const file = try std.fs.path.join(app.allocator, &.{ cpp_root, "CMakeLists.txt" });
            defer app.allocator.free(file);
            try app.openFile(file);
        },
        12 => try clickCode(app, "add_test("),
        13 => {
            try success(&out.tests, "startup");
            try success(&out.tests, "100% tests passed");
            if (out.tab != .tests) return error.ExpectedCTestOutput;
            try app.command(.target_tests);
        },
        14 => {
            try snap(app, "entries-ctest");
            try input.click(s, try input.target(s, layer.targets.browser.action(.test_all)));
        },
        15 => {
            try success(&out.tests, "100% tests passed");
            try success(&out.run, "Hello, world!");
            try app.command(.target_programs);
            try input.send(s, .pointer_left);
        },
        16 => {
            const p = &layer.targets.browser;
            if (p.auxiliary_count == 0 or p.rows.items.len != 1) return error.ExpectedCollapsedDashboard;
            try snap(app, "entries-cmake");
            try input.click(s, try input.target(s, p.action(.auxiliary)));
        },
        17 => {
            const p = &layer.targets.browser;
            if (p.rows.items.len != p.auxiliary_count + 1) return error.ExpectedAllCMakeTargets;
            try input.click(s, try input.target(s, p.action(.auxiliary)));
            try input.click(s, try input.target(s, p.action(.{ .field = 0 })));
            try input.typeText(s, "ContinuousBuild");
        },
        18 => {
            const p = &layer.targets.browser;
            if (!m.eq((p.selectedItem(layer) orelse return error.ExpectedUtilitySearch).name, "ContinuousBuild")) return error.WrongUtilitySearch;
            try input.click(s, try input.target(s, p.action(.clear)));
            try input.click(s, try input.target(s, p.action(.pick_profile)));
        },
        19 => {
            const p = &layer.targets.browser;
            const book = mgr.book().?;
            for (book.entries.items, 0..) |ctx, i| {
                if (ctx.kind != .cmake or !m.eq(ctx.profile, "Release") or ctx.configured) continue;
                try input.click(s, try input.target(s, p.action(.{ .profile = i })));
                break;
            } else return error.NoReleaseVariant;
            try app.command(.target_tests);
        },
        20 => {
            if (mgr.current().?.configured) return error.ExpectedUnconfiguredRelease;
            if (!m.eq(std.fs.path.basename(mgr.current().?.binary), "build-release")) return error.BadReleaseDirectory;
            try input.click(s, try input.target(s, layer.targets.browser.action(.{ .run_row = 0 })));
        },
        21 => {
            try success(&out.build, "--target horizon_app");
            try success(&out.build, "--config Release");
            try success(&out.tests, "-C Release");
            try success(&out.tests, "100% tests passed");
            if (!mgr.current().?.configured) return error.ExpectedConfiguredRelease;
            const file = try std.fs.path.join(app.allocator, &.{ cpp_root, "src/main.cpp" });
            defer app.allocator.free(file);
            try app.openFile(file);
        },
        22 => {
            const doc = layer.ws.doc();
            if (!m.eq(doc.name(), "main.cpp")) return error.ExpectedCPPMain;
            previous_start = out.run.started;
            doc.jump(doc.text().len);
            try doc.insert("\n#error broken_for_smoke\n");
            app.desk.invalidate();
        },
        23 => try clickCode(app, "int main("),
        24 => {
            const doc = layer.ws.doc();
            if (out.tab != .build or out.build.success != false or out.run.started != previous_start or doc.dirty()) return error.RanStaleExecutable;
            const at = std.mem.find(u8, doc.text(), "\n#error broken_for_smoke") orelse return error.MissingBrokenLine;
            try doc.replace(.{ .start = at, .end = doc.text().len }, "", null);
            app.desk.invalidate();
        },
        25 => try clickCode(app, "int main("),
        26 => {
            try success(&out.build, "--target horizon_app");
            try success(&out.run, "Hello, world!");
            if (out.run.started == previous_start or layer.ws.doc().dirty()) return error.ExpectedFreshRun;
            try app.openSource(.{ .project = .{ .root = installed_root, .entry = "src/main.zig" } });
        },
        27 => {
            const ctx = mgr.current() orelse return error.NoZigContext;
            const pin = mgr.book().?.settings.active;
            if (!m.eq(pin.target, "install") or !m.eq(ctx.label(pin.target), "minimal")) return error.ExpectedInstallOnly;
            try clickCode(app, "fn main(");
        },
        28 => {
            try success(&out.build, "build install");
            try success(&out.run, "minimal.exe");
            try success(&out.run, "Hello, world!");
            const file = try std.fs.path.join(app.allocator, &.{ installed_root, "build.zig" });
            defer app.allocator.free(file);
            try app.openFile(file);
        },
        29 => {
            const doc = layer.ws.doc();
            const end = std.mem.findScalarLast(u8, doc.text(), '}') orelse return error.MissingBuildFn;
            doc.jump(end);
            try doc.insert("    const launch = b.addRunArtifact(exe);\n    b.step(\"run-now\", \"Launch\").dependOn(&launch.step);\n");
            app.desk.invalidate();
        },
        30 => try clickCode(app, "b.step(\"run-now\""),
        31 => {
            try success(&out.run, "build run-now");
            try success(&out.run, "Hello, world!");
            if (layer.ws.doc().dirty() or !m.eq(mgr.book().?.settings.active.target, "run-now")) return error.StaleZigScript;
            try app.openSource(.{ .project = .{ .root = nested_root, .entry = "tools/main.cpp" } });
        },
        32 => {
            const ctx = mgr.current() orelse return error.NoCMakeContext;
            if (ctx.configured or ctx.contains(.build, "extra")) return error.ExpectedUnknownProgram;
            try clickCode(app, "int main(");
        },
        33 => {
            try success(&out.build, "--target extra");
            try success(&out.run, "Nested application");
            if (!m.eq(mgr.book().?.settings.active.target, "extra")) return error.WrongCMakeExecutable;
            const file = try std.fs.path.join(app.allocator, &.{ nested_root, "src/main.cpp" });
            defer app.allocator.free(file);
            try app.openFile(file);
        },
        34 => try clickCode(app, "int main("),
        35 => {
            try success(&out.build, "--target workshop_app");
            try success(&out.run, "Hello, world!");
            const doc = layer.ws.doc();
            const at = std.mem.find(u8, doc.text(), "app::greeting") orelse return error.NoGreeting;
            try doc.replace(.{ .start = at, .end = at + "app::greeting".len }, "\"Rebuilt after edit\"", null);
            try app.command(.run_target);
        },
        36 => {
            try success(&out.run, "Rebuilt after edit");
            if (layer.ws.doc().dirty()) return error.StaleEditorRun;
            previous_start = out.build.started;
            const file = try std.fs.path.join(app.allocator, &.{ nested_root, "CMakeLists.txt" });
            defer app.allocator.free(file);
            try app.openFile(file);
        },
        37 => {
            const doc = layer.ws.doc();
            doc.jump(doc.text().len);
            try doc.insert("\nadd_test(NAME second COMMAND extra)\n");
            try app.command(.save);
        },
        38 => {
            const ctx = mgr.current() orelse return error.NoCMakeContext;
            if (out.build.started != previous_start or !ctx.contains(.tests, "second")) return error.StaleCMakeScript;
            try clickCode(app, "add_test(NAME second");
        },
        39 => {
            try success(&out.build, "--target extra");
            try success(&out.tests, "second");
            try success(&out.tests, "100% tests passed");
            std.debug.print("Cold launches, build only, tests, failed-build recovery, edited scripts, install-only Zig and nested CMake programs OK\n", .{});
            try app.command(.quit);
        },
        else => return error.EntryWindowDidNotExit,
    }
    std.debug.print("Entry stage {d} OK\n", .{stage});
    stage += 1;
    next = app.time() + 0.35;
    limit = app.time() + 240;
    app.desk.startAnimation(app.time(), 0.42);
    app.desk.invalidate();
}
