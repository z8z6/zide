//! Round-trip the native project wizard. All writes stay inside this fixture.
const std = @import("std");
const api = @import("win").api;
const App = @import("../workbench/app.zig");
const Wizard = @import("../workbench/files/new_project.zig");
const dialog = @import("dialog_window.zig");
const capture = @import("frame_capture.zig");
const input = @import("input.zig");
const cwd = std.Io.Dir.cwd;
const path = std.fs.path;
const eq = std.mem.eql;
const scenario = @import("scenario.zig").spec(.project);
const base = scenario.base;
const data = scenario.state;
const parent = base ++ "/parent";
var buf: [92]u8 = undefined;
var name: []const u8 = undefined;
var web_buf: [92]u8 = undefined;
var web_name: []const u8 = undefined;
var stage: usize = 0;
var step: usize = 0;
var deadline: u64 = 0;
var settled_at: u64 = 0;
var picker_step: u8 = 0;
var before_errors: usize = 0;

// Looking at focus after the modal loop returns misses a one-frame switch
// to another app. Observe the test dialog itself at the instant it hides.
const CloseProbe = struct {
    var previous: api.WNDPROC = null;
    var owner_ready = false;

    fn watch(p: *App.Popup) !void {
        if (previous != null) return error.PreviousDialogStillOpen;
        owner_ready = false;
        const old = api.SetWindowLongPtrW(p.native.window.hwnd, api.GWLP_WNDPROC, @bitCast(@intFromPtr(&observe)));
        if (old == 0) return error.CannotObserveDialog;
        previous = @ptrFromInt(@as(usize, @bitCast(old)));
    }

    fn check() !void {
        if (!owner_ready or previous != null) return error.DialogHiddenBeforeOwnerActive;
        owner_ready = false;
    }

    fn observe(hwnd: api.HWND, msg: api.UINT, w: api.WPARAM, l: api.LPARAM) callconv(.winapi) api.LRESULT {
        const original = previous;
        if (msg == api.WM_SHOWWINDOW and w == 0) {
            const owner = api.GetWindow(hwnd, api.GW_OWNER);
            owner_ready = owner != null and api.IsWindowEnabled(owner) != 0 and api.GetActiveWindow() == owner;
            _ = api.SetWindowLongPtrW(hwnd, api.GWLP_WNDPROC, @bitCast(@intFromPtr(original)));
            previous = null;
        }
        return api.CallWindowProcW(original, hwnd, msg, w, l);
    }
};

pub fn prepare(init: std.process.Init) !void {
    if (!eq(u8, init.environ_map.get("ZIDE_STATE") orelse "", data)) return error.BadTestState;
    const io = init.io;
    try cwd().createDirPath(io, data ++ "/config");
    try cwd().createDirPath(io, scenario.entry.?);
    try cwd().createDirPath(io, parent ++ "/projects");
    try cwd().writeFile(io, .{ .sub_path = data ++ "/config/preferences.json", .data = "{\"theme\":\"dark\",\"sound\":false}" });
    try cwd().writeFile(io, .{ .sub_path = parent ++ "/original/README.md", .data = "Leave me alone\n" });
    name = try std.fmt.bufPrint(&buf, "星轨-{d}", .{api.GetTickCount64()});
    web_name = try std.fmt.bufPrint(&web_buf, "web-{d}", .{api.GetTickCount64()});
    deadline = api.GetTickCount64() + 45000;
}
fn shot(app: *App, p: *App.Popup, file: []const u8) !void {
    try capture.save(app.process.io, app.allocator, p.surface.renderer, file);
}

fn choose(p: *App.Popup, label: []const u8) !void {
    try dialog.click(p, .{ .entry = dialog.entry(p, label) orelse return error.MissingTemplate });
}

fn checkDestination(p: *App.Popup, expected: []const u8) !void {
    for (p.surface.controls.hits.items) |hit| {
        if (hit.action != .path) continue;
        const folder = path.dirname(hit.tip) orelse return error.InvalidDestination;
        if (!eq(u8, path.basename(folder), "projects") or !eq(u8, path.basename(hit.tip), expected)) return error.WrongDestination;
        if (dialog.hasCaption(p, hit.tip)) return error.DuplicatePathPreview;
        if (!dialog.hasCaption(p, hit.tip[folder.len..])) return error.NoInlineProjectName;
        return;
    }
    return error.NoPathField;
}

fn checkMessage(app: *App, p: *App.Popup, expected: []const u8, count: usize) !bool {
    if (dialog.hasCaption(p, expected)) return error.InlineValidationMessage;
    const latest = app.toasts.latest();
    const toast = latest.popup orelse return false;
    if (!dialog.hasCaption(toast, expected)) return false;
    const history = &app.overlay.notifications;
    if (history.count != count or !eq(u8, history.latest().?, expected)) return error.WrongNotificationHistory;
    if (toast.native.window.owner != &p.native.window or latest.duration != 5000 or !latest.message.?.failed) return error.WrongNotificationWindow;
    if (input.findTarget(&toast.surface, .copy_message) == null) return error.MissingCopyAction;
    return true;
}

pub fn frame(app: *App, p: *App.Popup) !void {
    errdefer std.debug.print("Project window failed at step {d}\n", .{step});
    if (api.GetTickCount64() > deadline) {
        try shot(app, p, "new-project-timeout");
        return error.ProjectWindowTimeout;
    }
    if (api.IsWindowEnabled(app.desk.main.window.hwnd) != 0) return error.EditorNotBlocked;
    // Capture the settled slider rather than its first animation frame.
    if (api.GetTickCount64() < settled_at) return;
    switch (step) {
        0 => {
            if (!dialog.hasCaption(p, "新建项目")) return error.BadProjectWindow;
            try dialog.click(p, .{ .entry = dialog.entry(p, "C++") orelse return error.MissingCpp });
        },
        1 => {
            if (!dialog.hasCaption(p, "main.cpp")) return;
            try dialog.typeText(app.allocator, p, "original");
        },
        2 => {
            if (!dialog.hasCaption(p, "original")) return;
            before_errors = app.overlay.notifications.count;
            try dialog.click(p, .accept);
        },
        3 => {
            if (!try checkMessage(app, p, "同名文件或目录已存在，请更换项目名称", before_errors + 1)) return;
            if (!dialog.hasCaption(p, "include") or !dialog.hasCaption(p, "src") or !dialog.hasCaption(p, ".gitignore")) return error.IncompleteCppPreview;
            try shot(app, p, "new-project-conflict");
            try shot(app, app.toasts.latest().popup.?, "new-project-error");
            try dialog.click(p, Wizard.browse);
        },
        4 => {
            const projects = dialog.entry(p, "projects") orelse return;
            switch (picker_step) {
                0 => {
                    try dialog.click(p, .new_folder);
                    picker_step += 1;
                    return;
                },
                1 => {
                    if (!dialog.hasCaption(p, "文件夹名")) return;
                    try dialog.typeText(app.allocator, p, "projects");
                    try dialog.click(p, .accept);
                    picker_step += 1;
                    return;
                },
                2 => {
                    if (!try checkMessage(app, p, "同名文件或目录已存在", before_errors + 2)) return;
                    try shot(app, p, "new-project-picker");
                    try dialog.click(p, .cancel);
                    picker_step += 1;
                    return;
                },
                else => if (dialog.hasCaption(p, "文件夹名")) return,
            }
            try dialog.click(p, .{ .entry = projects });
            try CloseProbe.watch(p);
            try dialog.click(p, .accept);
        },
        5 => {
            if (input.findTarget(&p.surface, Wizard.browse) == null) return;
            try CloseProbe.check();
            if (app.toasts.latest().popup != null or app.overlay.notifications.count != before_errors + 2) return error.PickerNoticeLifetime;
            if (!dialog.hasCaption(p, "original") or !dialog.hasCaption(p, "main.cpp")) return error.DraftLost;
            try dialog.click(p, .{ .entry = dialog.entry(p, "Zig") orelse return error.MissingZig });
        },
        6 => {
            if (!dialog.hasCaption(p, "main.zig")) return;
            try dialog.typeText(app.allocator, p, name);
        },
        7 => {
            if (!dialog.hasCaption(p, name)) return;
            try checkDestination(p, name);
            try shot(app, p, "new-project");
            try CloseProbe.watch(p);
            try dialog.click(p, .accept);
        },
        8 => {
            if (!dialog.hasCaption(p, "New Project")) return error.MissingTranslation;
            // The number of visible rows depends on DPI and text size.
            for (0..4) |_| try dialog.key(p, api.VK_NEXT);
        },
        9 => {
            if (!dialog.hasCaption(p, "index.html") or !dialog.hasCaption(p, "main.css")) return;
            for ([_][]const u8{ "MLIR", "CMake", "JSON", "Shell", "PowerShell", "TypeScript", "JavaScript" }) |label| {
                if (dialog.entry(p, label) != null) return error.NotAProject;
            }
            try choose(p, "React");
        },
        10 => {
            if (!dialog.hasCaption(p, "main.tsx") or !dialog.hasCaption(p, "tsconfig.json")) return;
            try dialog.click(p, .{ .toggle = 0 });
            settled_at = api.GetTickCount64() + 250;
        },
        11 => {
            if (!dialog.hasCaption(p, "main.jsx") or dialog.hasCaption(p, "tsconfig.json")) return;
            try shot(app, p, "new-project-react");
            try choose(p, "Vue");
        },
        12 => {
            if (!dialog.hasCaption(p, "main.js") or !dialog.hasCaption(p, "App.vue")) return;
            try choose(p, "Node.js");
        },
        13 => {
            if (!dialog.hasCaption(p, "server.js")) return;
            try dialog.click(p, .{ .toggle = 1 });
        },
        14 => {
            if (!dialog.hasCaption(p, "server.ts") or !dialog.hasCaption(p, "tsconfig.json")) return;
            try choose(p, "Java");
        },
        15 => {
            if (!dialog.hasCaption(p, "build.gradle")) return;
            try dialog.click(p, .{ .toggle = 1 });
            settled_at = api.GetTickCount64() + 250;
        },
        16 => {
            if (!dialog.hasCaption(p, "pom.xml") or !dialog.hasCaption(p, "Main.java")) return;
            try shot(app, p, "new-project-maven");
            try dialog.key(p, api.VK_LEFT);
        },
        17 => {
            if (!dialog.hasCaption(p, "build.gradle") or dialog.hasCaption(p, "pom.xml")) return;
            try choose(p, "Python");
        },
        18 => {
            if (!dialog.hasCaption(p, "pyproject.toml")) return;
            if (input.findTarget(&p.surface, .{ .toggle = 1 }) != null) return error.OrphanedVariantControl;
            try dialog.key(p, api.VK_PRIOR);
            try dialog.key(p, api.VK_PRIOR);
        },
        19 => {
            if (dialog.entry(p, "C") == null) return;
            try choose(p, "C");
        },
        20 => {
            if (!dialog.hasCaption(p, "main.c")) return;
            if (!dialog.hasCaption(p, "include") or !dialog.hasCaption(p, "greeting.h") or !dialog.hasCaption(p, "src") or !dialog.hasCaption(p, ".gitignore")) return error.IncompleteCPreview;
            try shot(app, p, "new-project-light");
            try CloseProbe.watch(p);
            try dialog.key(p, api.VK_ESCAPE);
        },
        21 => try choose(p, "Vue"),
        22 => {
            if (!dialog.hasCaption(p, "main.ts") or !dialog.hasCaption(p, "App.vue")) return;
            try dialog.typeText(app.allocator, p, web_name);
        },
        23 => {
            if (!dialog.hasCaption(p, web_name)) return;
            try checkDestination(p, web_name);
            try shot(app, p, "new-project-vue");
            try dialog.click(p, .{ .toggle = 0 });
        },
        24 => {
            if (!dialog.hasCaption(p, "main.js") or !dialog.hasCaption(p, "vite.config.js")) return;
            try checkDestination(p, web_name);
            try CloseProbe.watch(p);
            try dialog.click(p, .accept);
        },
        25, 26, 27 => {
            try CloseProbe.watch(p);
            switch (step) {
                25 => try dialog.click(p, .cancel),
                26 => try dialog.click(p, .close),
                else => if (api.PostMessageW(p.native.window.hwnd, api.WM_CLOSE, 0, 0) == 0) return error.CannotPostInput,
            }
        },
        else => return,
    }
    step += 1;
}

pub fn exercise(app: *App) !void {
    if (api.GetTickCount64() > deadline) return error.ProjectTestTimeout;
    if (app.deck.pending != null or app.deck.flight != null) return;
    const ws = &app.layer.ws;
    switch (stage) {
        0 => {
            app.setLanguage(.zh);
            app.setRenderStyle(.matte);
            stage = 1;
            try input.key(&app.desk.main, 'N', .{ .control = true, .shift = true });
            try CloseProbe.check();
            if (step != 8 or app.layers.len != 2) return error.NewProjectFailed;
        },
        1 => {
            const root = ws.folders.paths[0];
            if (!eq(u8, path.basename(root), name) or !eq(u8, path.basename(path.dirname(root).?), "projects")) return error.WrongProjectRoot;
            if (!eq(u8, path.basename(ws.doc().path), "main.zig") or !eq(u8, path.dirname(path.dirname(ws.doc().path).?).?, root)) return error.MissingEntry;
            const io = app.process.io;
            var folder = try cwd().openDir(io, root, .{});
            defer folder.close(io);
            _ = try folder.statFile(io, "build.zig", .{});
            _ = try folder.statFile(io, ".gitignore", .{});
            _ = try folder.statFile(io, "README.md", .{});
            const original = try cwd().readFileAlloc(io, parent ++ "/original/README.md", app.allocator, .limited(64));
            defer app.allocator.free(original);
            if (!eq(u8, original, "Leave me alone\n")) return error.ExistingProjectTouched;
            try app.command(.theme_light);
            app.setLanguage(.en);
            stage = 2;
            try app.command(.new_project);
            try CloseProbe.check();
            if (step != 21 or app.layers.len != 2) return error.ProjectCancelFailed;
        },
        2 => {
            app.setLanguage(.zh);
            try app.command(.theme_dark);
            stage = 3;
            try app.command(.new_project);
            try CloseProbe.check();
            if (step != 25 or app.layers.len != 3) return error.NewWebProjectFailed;
        },
        3 => {
            const root = ws.folders.paths[0];
            if (!eq(u8, path.basename(root), web_name) or !eq(u8, path.basename(path.dirname(root).?), "projects")) return error.WrongWebProjectRoot;
            if (!eq(u8, path.basename(ws.doc().path), "main.js") or ws.doc().index.lang != .typescript) return error.WrongLanguageVariant;
            const io = app.process.io;
            var folder = try cwd().openDir(io, root, .{});
            defer folder.close(io);
            for ([_][]const u8{ "src/App.vue", "src/main.js", "package.json", "vite.config.js", ".gitignore" }) |file| {
                _ = try folder.statFile(io, file, .{});
            }
            for ([_][]const u8{ "tsconfig.json", "src/main.ts", "vite.config.ts" }) |file| {
                if (folder.statFile(io, file, .{})) |_| return error.UnexpectedTypeScriptFile else |err| if (err != error.FileNotFound) return err;
            }
            stage = 4;
        },
        4, 5, 6 => {
            const main = app.desk.main.window.hwnd;
            const uid = ws.doc().uid;
            const before = step;
            try app.command(.new_project);
            if (step != before + 1 or app.layers.len != 3 or ws.doc().uid != uid) return error.ProjectCancelFailed;
            try CloseProbe.check();
            if (api.IsWindowEnabled(main) == 0 or api.GetActiveWindow() != main or api.GetFocus() != main) return error.OwnerNotRestored;
            if (app.overlay.mode != .none or app.deck.pending != null) return error.UnexpectedProjectOverlay;
            const action: []const u8 = switch (stage) {
                4 => "cancel",
                5 => "title button",
                else => "WM_CLOSE",
            };
            std.debug.print("Project close via {s} restored owner OK\n", .{action});
            stage += 1;
        },
        7 => {
            std.debug.print("Owner active before hiding in all 7 project and folder dialogs OK\n", .{});
            std.debug.print("New project, conflict, inline destination, folder picker, web/Java choices, correct open document, cancel OK\n", .{});
            try app.command(.quit);
        },
        else => unreachable,
    }
    app.desk.invalidate();
}
