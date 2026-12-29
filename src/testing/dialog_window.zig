//! Native dialog scenario. Only messages addressed to this disposable test
//! window are posted. No desktop-wide input or clipboard data is required.
const std = @import("std");
const api = @import("win").api;
const App = @import("../workbench/app.zig");
const ui = @import("../workbench/interface.zig");
const Confirm = @import("../workbench/confirmation.zig");
const Documents = @import("../workbench/files/document_actions.zig");
const Dialogs = @import("../workbench/dialogs.zig");
const Picker = @import("../workbench/picker/model.zig");
const Workspace = @import("../editor/workspace.zig");
const Folders = @import("../editor/folders.zig");
const capture = @import("frame_capture.zig");
const input = @import("input.zig");
const cwd = std.Io.Dir.cwd;
const scenario = @import("scenario.zig").spec(.dialogs);
const base = scenario.base;
const data = scenario.state;
const project = scenario.entry.?;
const sample = "const value = 1;\n";
const marked_path = project ++ "/src/marked.zig";
const delete_path = project ++ "/src/delete-me.zig";
const long_title = "ViewportWindowManagement_跨窗口拖动与布局_ReleaseCoordinator.zig";
const title_path = project ++ "/资源/" ++ long_title;
const equal = std.mem.eql;

pub fn prepare(proc: std.process.Init) !void {
    if (!equal(u8, proc.environ_map.get("ZIDE_STATE") orelse "", data)) return error.BadTestState;
    const io = proc.io;
    const tmp = proc.arena.allocator();
    for ([_][]const u8{ data ++ "/config", project ++ "/src", project ++ "/资源", base ++ "/另一个目录/已就绪" }) |path| try cwd().createDirPath(io, path);
    try cwd().writeFile(io, .{ .sub_path = title_path, .data =
        \\const std = @import("std");
        \\
        \\pub fn main() void {
        \\    std.log.info("窗口就绪", .{});
        \\}
        \\
    });
    const current = try cwd().realPathFileAlloc(io, data, tmp);
    try cwd().writeFile(io, .{ .sub_path = marked_path, .data = "// one\n// two\n// three\n" });
    try cwd().writeFile(io, .{ .sub_path = delete_path, .data = sample });
    try cwd().writeFile(io, .{ .sub_path = data ++ "/config/storage.json", .data = try std.json.Stringify.valueAlloc(tmp, .{ .root = current }, .{}) });
    try cwd().writeFile(io, .{ .sub_path = data ++ "/config/preferences.json", .data = "{\"theme\":\"dark\",\"sound\":false}" });
    try cwd().writeFile(io, .{ .sub_path = project ++ "/示例.zide-workspace", .data =
        \\{"version":1,"folders":["src","资源"]}
    });
    for ([_][]const u8{ "/src/main.zig", "/sample.zig", "/已存在.zig", "/.settings", "/README.md" }) |name| {
        const path = try std.mem.concat(tmp, u8, &.{ project, name });
        try cwd().writeFile(io, .{ .sub_path = path, .data = sample });
    }
}

// With -Dwsl-sftp this same smoke executable acts as a pipe adapter in
// the test child. WSL runs OpenSSH's SFTP subsystem read-only, with no SSH
// server, credentials, TCP listener or user configuration involved.
const fixture_host = "sftp-fixture.invalid";
pub fn serveWsl(proc: std.process.Init) !bool {
    const server = proc.environ_map.get("ZIDE_TEST_WSL_SFTP") orelse return false;
    if (!std.mem.startsWith(u8, server, "/") or !std.mem.endsWith(u8, server, "/sftp-server")) return error.BadSftpServer;
    const args = try proc.minimal.args.toSlice(proc.arena.allocator());
    if (args.len <= 2) return false;
    if (!equal(u8, args[args.len - 2], fixture_host) or !equal(u8, args[args.len - 1], "sftp")) return error.NotTestConnection;
    var child = try std.process.spawn(proc.io, .{
        .argv = &.{ "wsl.exe", "--exec", server, "-R" },
        .create_no_window = true,
        .stdin = .inherit,
        .stdout = .inherit,
        .stderr = .ignore,
    });
    _ = try child.wait(proc.io);
    return true;
}

const Plan = enum { idle, create_folder, open_workspace, manual_root, sftp_root, sftp_file, cancel, discard, save, open, overwrite, replace, save_as, folders, data_dir, remote, workspace, hidden, cancel_delete, confirm_delete };
var plan: Plan = .idle;
var phase: usize = 0;
var until: u64 = 0;
var stage: usize = 0;
var next: f32 = 0.3;
var deadline: u64 = 0;
var destination: []const u8 = "";

fn expect(task: Plan) void {
    plan = task;
    phase = 0;
    until = api.GetTickCount64() + @as(u64, if (task == .sftp_root or task == .sftp_file) 60_000 else 12_000);
}

fn post(p: *App.Popup, msg: u32, w: usize, l: isize) !void {
    if (api.PostMessageW(p.native.window.hwnd, msg, w, l) == 0) return error.CannotPostInput;
}
pub fn key(p: *App.Popup, vk: usize) !void {
    try post(p, api.WM_KEYDOWN, vk, 1);
    try post(p, api.WM_KEYUP, vk, 1);
}
pub fn typeText(a: std.mem.Allocator, p: *App.Popup, text: []const u8) !void {
    const chars = try std.unicode.utf8ToUtf16LeAlloc(a, text);
    defer a.free(chars);
    for (chars) |c| try post(p, api.WM_CHAR, c, 1);
}
pub fn click(p: *App.Popup, action: ui.PopupAction) !void {
    const point = try input.target(&p.surface, action);
    const x: isize = @intFromFloat(point.x * p.surface.scale);
    const y: isize = @intFromFloat(point.y * p.surface.scale);
    try post(p, api.WM_LBUTTONDOWN, 1, x | (y << 16));
    try post(p, api.WM_LBUTTONUP, 0, x | (y << 16));
}
pub fn entry(p: *App.Popup, name: []const u8) ?usize {
    for (p.surface.controls.hits.items) |h| {
        if (h.action == .entry and equal(u8, h.tip, name)) return h.action.entry;
    }
    return null;
}
fn snapshot(app: *App, p: *App.Popup, name: []const u8) !void {
    try capture.save(app.process.io, app.allocator, p.surface.renderer, name);
}

pub fn hasCaption(p: *App.Popup, caption: []const u8) bool {
    for (p.surface.list.commands.items) |command| {
        if (command.paint == .text and equal(u8, command.paint.text.value, caption)) return true;
    }
    return false;
}

pub fn frame(app: *App, p: *App.Popup) !void {
    if (api.GetTickCount64() > until) {
        std.debug.print("Dialog timeout {s} step {d}\n", .{ @tagName(plan), phase });
        try snapshot(app, p, "dialog-timeout");
        return error.DialogTimeout;
    }
    if (api.IsWindowEnabled(app.desk.main.window.hwnd) != 0) return error.EditorNotBlocked;
    if (p.surface.list.theme != app.theme or p.surface.list.render_style != app.render_style) return error.DialogStyleMismatch;
    switch (plan) {
        .idle => return,
        .cancel_delete, .confirm_delete => {
            if (!hasCaption(p, "永久删除此文件？")) return error.UnexpectedDeletePrompt;
            if (plan == .confirm_delete) try click(p, .accept) else try key(p, api.VK_ESCAPE);
        },
        .cancel => {
            if (ui.i18n.language() == .en) {
                if (!hasCaption(p, "Save changes before closing?") or !hasCaption(p, "Don't save") or !hasCaption(p, "Cancel")) return error.EnglishConfirmation;
                try snapshot(app, p, "prompt-save-en");
            } else try snapshot(app, p, "prompt-save");
            try key(p, api.VK_ESCAPE);
        },
        .discard => try click(p, .discard),
        .save => try key(p, api.VK_RETURN),
        .open => {
            const id = entry(p, "sample.zig") orelse return;
            if (phase == 0) {
                if (entry(p, ".settings") != null) return error.HiddenNotFiltered;
                try click(p, .{ .entry = id });
                phase += 1;
                return;
            }
            if (!hasCaption(p, "Open file") or !hasCaption(p, "Open") or !hasCaption(p, "Cancel")) return error.EnglishPicker;
            try snapshot(app, p, "picker-en");
            try click(p, .accept);
        },
        .overwrite => {
            const id = entry(p, "已存在.zig") orelse return;
            try click(p, .{ .entry = id });
            try click(p, .accept);
            expect(.replace);
            return;
        },
        .replace => {
            // The original file must be preserved on an accidental Enter.
            _ = input.target(&p.surface, .path) catch {
                try snapshot(app, p, "prompt-overwrite");
                try key(p, api.VK_RETURN);
                plan = .idle;
                return;
            };
            return;
        },
        .save_as, .workspace => {
            _ = entry(p, "src") orelse return;
            try typeText(app.allocator, p, "中文 副本");
            try key(p, api.VK_RETURN);
        },
        .folders => {
            const src = entry(p, "src") orelse return;
            const other = entry(p, "资源") orelse return;
            if (phase == 0) {
                try click(p, .{ .toggle = src });
                try click(p, .{ .toggle = other });
                phase += 1;
                return;
            }
            try snapshot(app, p, "picker-light");
            try click(p, .accept);
        },
        .data_dir => {
            if (phase == 0) {
                _ = entry(p, "recovery") orelse return;
                try click(p, .path);
                try typeText(app.allocator, p, destination);
                try key(p, api.VK_RETURN);
                phase += 1;
                return;
            }
            _ = entry(p, "已就绪") orelse return;
            try click(p, .accept);
        },
        .open_workspace => {
            const idx = entry(p, "示例.zide-workspace") orelse return;
            if (entry(p, "sample.zig") != null) return error.WorkspaceFilterMissing;
            try click(p, .{ .entry = idx });
            try click(p, .accept);
        },
        .create_folder => {
            if (phase == 0) {
                _ = entry(p, "src") orelse return;
                try click(p, .new_folder);
                try typeText(app.allocator, p, destination);
                try key(p, api.VK_RETURN);
                phase += 1;
                return;
            }
            for (p.surface.list.commands.items) |cmd| {
                if (cmd.paint == .text and equal(u8, cmd.paint.text.value, "此目录没有可选项")) break;
            } else return;
            try click(p, .accept);
        },
        .manual_root => {
            try click(p, .path);
            try click(p, .path);
            try typeText(app.allocator, p, "D:\\代码\\项目 X");
            try click(p, .accept);
        },
        .sftp_root => {
            const idx = entry(p, "src") orelse return;
            try snapshot(app, p, "picker-sftp");
            try click(p, .{ .entry = idx });
            try click(p, .accept);
        },
        .sftp_file => {
            const idx = entry(p, "main.zig") orelse return;
            if (phase == 0) {
                // Neither a Windows path nor ../ may be interpreted against
                // the local working directory in a remote file picker.
                try click(p, .name);
                try typeText(app.allocator, p, "../sample.zig");
                try key(p, api.VK_RETURN);
                phase += 1;
                return;
            }
            try click(p, .{ .entry = idx });
            try click(p, .accept);
        },
        .remote => {
            if (phase == 0) {
                const idx = entry(p, "src") orelse return;
                try click(p, .{ .entry = idx });
                try key(p, api.VK_RETURN);
                phase += 1;
                return;
            }
            _ = entry(p, "界面.zig") orelse return;
            try snapshot(app, p, "picker-remote");
            try key(p, api.VK_END);
            try key(p, api.VK_RETURN);
        },
        .hidden => {
            if (phase == 0) {
                _ = entry(p, "src") orelse return;
                try click(p, .hidden);
                phase += 1;
                return;
            }
            const idx = entry(p, ".settings") orelse return;
            try snapshot(app, p, "picker-small");
            try click(p, .{ .entry = idx });
            try click(p, .accept);
        },
    }
    plan = .idle;
}

fn remoteIndex(app: *App, tmp: std.mem.Allocator) !void {
    const root = "/home/test/work";
    var ws = Workspace{
        .allocator = app.allocator,
        .io = app.process.io,
        .folders = try Folders.remote(app.allocator, root, "Linux", "fixture", true),
    };
    defer ws.deinit();
    try ws.files.mount(app.allocator, root, true, .{ .items = &.{
        .{ .path = "src", .folder = true },
        .{ .path = "src/main.zig", .folder = false },
        .{ .path = "src/Main.zig", .folder = false },
        .{ .path = "src/renderer.zig", .folder = false },
        .{ .path = "src/界面.zig", .folder = false },
        .{ .path = "build.zig", .folder = false },
    } });
    expect(.remote);
    const files = try Picker.pick(app, tmp, .{
        .initial = root,
        .mode = .open_file,
        .remote = .{
            .connection = .{ .tools = .{}, .profile = .{ .name = "Linux · Agent", .host = "localhost", .mode = .agent, .workspace = root } },
            .root = root,
            .index = &ws,
        },
    }) orelse return error.RemoteSelectionCanceled;
    if (!equal(u8, files[0], root ++ "/src/界面.zig")) return error.WrongRemotePath;
}

fn liveSftp(app: *App, tmp: std.mem.Allocator) !void {
    if (app.process.environ_map.get("ZIDE_TEST_WSL_SFTP") == null) return;
    const local = try cwd().realPathFileAlloc(app.process.io, project, tmp);
    if (local.len < 3 or local[1] != ':') return error.ExpectedLocalDrive;
    const fixture = try std.fmt.allocPrint(tmp, "/mnt/{c}{s}", .{
        std.ascii.toLower(local[0]), try std.mem.replaceOwned(u8, tmp, local[2..], "\\", "/"),
    });
    var connection: @import("../remote/ssh.zig").Connection = .{
        .profile = .{ .host = fixture_host, .name = "WSL · SFTP", .workspace = fixture },
        .tools = .{ .ssh = try std.process.executablePathAlloc(app.process.io, tmp), .cwd = local },
    };
    expect(.sftp_root);
    const selected = try Dialogs.remoteRoot(app, connection) orelse return error.NoSftpRoot;
    defer app.allocator.free(selected);
    if (!equal(u8, selected, try std.mem.concat(tmp, u8, &.{ fixture, "/src" }))) return error.WrongRemoteRoot;
    connection.profile.workspace = selected;
    expect(.sftp_file);
    const files = try Picker.pick(app, tmp, .{
        .mode = .open_file,
        .initial = selected,
        .remote = .{ .connection = connection, .root = selected },
    }) orelse return error.NoSftpFile;
    if (!equal(u8, files[0], try std.mem.concat(tmp, u8, &.{ selected, "/main.zig" }))) return error.WrongSftpPath;
    std.debug.print("Read-only WSL SFTP root selection, path containment and directory reads OK\n", .{});
}

fn morePaths(app: *App, tmp: std.mem.Allocator) !void {
    const root = app.layer.ws.folders.paths[0];
    expect(.open_workspace);
    const file = try Dialogs.workspaceFile(app, root, null) orelse return error.ManifestCanceled;
    defer app.allocator.free(file);
    if (!equal(u8, std.fs.path.basename(file), "示例.zide-workspace")) return error.BadManifest;
    expect(.create_folder);
    destination = try std.fmt.allocPrint(tmp, "新目录 {d}", .{api.GetTickCount64()});
    defer destination = "";
    const dir = try std.fs.path.join(tmp, &.{ root, destination });
    const picked = try Picker.pick(app, tmp, .{ .mode = .data, .initial = root }) orelse return error.NoNewFolder;
    if (!equal(u8, picked[0], dir)) return error.InvalidNewFolder;
    // Only remove the empty directory just created by this test.
    try cwd().deleteDir(app.process.io, dir);
    expect(.manual_root);
    const manual = try Dialogs.remoteRoot(app, .{
        .profile = .{ .name = "Agent only", .host = fixture_host, .mode = .agent },
        .tools = .{ .ssh = try std.fs.path.join(tmp, &.{ root, "absent-fixture.exe" }), .cwd = root },
    }) orelse return error.NoManualRoot;
    defer app.allocator.free(manual);
    if (!equal(u8, manual, "D:/代码/项目 X")) return error.BadWindowsRoot;
}

fn burst(app: *App) !void {
    for (0..4) |i| {
        app.tell(i == 2, "第 {d} 条通知", .{i + 1});
        app.syncToasts();
    }
    const latest = app.toasts.latest();
    if (!equal(u8, (latest.message orelse return error.NoMessage).text(), "第 4 条通知")) return error.ToastReplaced;
    const p = latest.popup orelse return error.MissingLastWindow;
    for (&app.toasts.slots) |*slot| {
        if (slot.popup == null) return error.MissingNotification;
        if (slot != latest and (slot.popup == p or slot.bounds.y >= latest.bounds.y)) return error.BadStack;
    }
    app.toasts.dismissAll();
    app.syncToasts();
}

fn titleFrame(app: *App, s: *App.Surface, name: []const u8, full: bool) !void {
    try capture.save(app.process.io, app.allocator, s.renderer, name);
    const item = ui.Dock.Item.doc(app.layer.ws.active);
    const tab = s.controls.hit(try input.tab(s, item)).?;
    const close = s.controls.hit(try input.target(s, .{ .dock = .{ .close = item } })).?;
    if (!equal(u8, tab.tip, app.layer.ws.doc().path)) return error.MissingFullPath;
    var found_tab = false;
    if (s.group != null) {
        if (tab.bounds.y > 2 or s.window.title_height != 0) return error.ExtraFloatingHeader;
        var title: [512]u16 = undefined;
        const len = api.GetWindowTextW(s.window.hwnd, &title, title.len);
        if (len <= 0 or !equal(u16, title[0..@intCast(len)], std.unicode.utf8ToUtf16LeStringLiteral("• " ++ long_title))) return error.BadFloatingCaption;
    }
    for (s.list.commands.items) |cmd| {
        if (cmd.paint != .text) continue;
        const label = cmd.paint.text.value;
        if (tab.bounds.contains(.{ .x = ui.cx(cmd.bounds), .y = ui.cy(cmd.bounds) })) {
            if (ui.right(cmd.bounds) > close.bounds.x) return error.TitleOccluded;
            if (!std.mem.endsWith(u8, label, ".zig")) return error.ExtensionLost;
            if (full) {
                if (!equal(u8, label, long_title)) return error.TitleNotRestored;
            } else if (std.mem.find(u8, label, "…") == null) return error.MissingEllipsis;
            found_tab = true;
        } else if (s.group != null and cmd.bounds.y < tab.bounds.y) return error.ExtraFloatingHeader;
    }
    if (!found_tab) return error.MissingTitle;
}

fn floatingDocument(app: *App) !*App.Surface {
    const dock = &app.layer.frame.dock;
    const id = dock.find(.doc(app.layer.ws.active)) orelse return error.MissingDocument;
    return app.desk.group(id) orelse error.MissingFloatingDocument;
}

pub fn exercise(app: *App, comptime resize: anytype) !void {
    if (app.time() < next) return;
    if (app.time() > 160) return error.DialogTestTimeout;
    var scratch = std.heap.ArenaAllocator.init(app.allocator);
    defer scratch.deinit();
    const tmp = scratch.allocator();
    const ws = &app.layer.ws;
    const io = app.process.io;
    const latest = app.toasts.latest();
    const owner = app.desk.main.window.hwnd;
    switch (stage) {
        0 => {
            app.setLanguage(.zh);
            app.tell(false, "已保存   {s}", .{"main.zig"});
        },
        1 => {
            const p = latest.popup orelse return;
            if (p.native.window.hwnd == owner or api.GetActiveWindow() == p.native.window.hwnd) return error.NotificationTookFocus;
            var rc: api.RECT = undefined;
            var box: api.RECT = undefined;
            if (api.GetWindowRect(owner, &rc) == 0 or api.GetWindowRect(p.native.window.hwnd, &box) == 0) return error.RectUnavailable;
            if (box.right > rc.right or box.bottom > rc.bottom or box.right < rc.right - 116 or box.bottom < rc.bottom - 150) return error.PopupNotAnchored;
            deadline = latest.deadline;
            if (latest.duration != 2000 or deadline -| api.GetTickCount64() < 900) return error.BadInfoDuration;
            try snapshot(app, p, "toast");
            app.setLanguage(.en);
            if (!equal(u8, app.overlay.notifications.latest().?, "Saved   main.zig")) return error.EnglishHistory;
        },
        2 => {
            if (api.GetTickCount64() < deadline) {
                if (latest.popup == null or latest.message == null) return error.ToastClosedEarly;
                if (ui.i18n.language() == .en and hasCaption(latest.popup.?, "Saved   main.zig")) {
                    try snapshot(app, latest.popup.?, "toast-en");
                    app.setLanguage(.zh);
                }
                return;
            }
            if (latest.popup != null) {
                if (api.GetTickCount64() > deadline + 600) return error.ToastDidNotExpire;
                return;
            }
            if (ui.i18n.language() != .zh) return error.EnglishToast;
            if (app.overlay.notifications.count == 0) return error.HistoryLost;
            app.put_text = input.Clipboard.write;
            input.Clipboard.busy = true;
            app.tell(true, "测试通知", .{});
        },
        3 => {
            const popup = latest.popup orelse return;
            if (latest.duration != 5000) return error.BadErrorDuration;
            if (latest.copy_result == null or input.Clipboard.busy) {
                if (latest.copy_result == false) input.Clipboard.busy = false;
                try click(popup, .copy_message);
                next = app.time() + 0.19;
                return;
            }
            if (latest.copy_result != true or hasCaption(popup, "已复制") or hasCaption(popup, "复制失败")) return error.ToastCopyFailed;
            try input.Clipboard.expect("测试通知");
            try snapshot(app, popup, "toast-copied");
            try click(popup, .close);
        },
        4 => {
            if (latest.popup != null or latest.message != null) return error.ToastDismissFailed;
            try burst(app);
            app.setRenderStyle(.matte);
            try app.openFile(try cwd().realPathFileAlloc(io, project ++ "/src/main.zig", tmp));
            try ws.doc().insert("// 修改\n");
            expect(.cancel);
            if (try Documents.confirmClose(app, app.layer, ws.active)) return error.CancelClosedDocument;
            if (!ws.doc().dirty()) return error.EditLost;
            app.setLanguage(.en);
            app.setRenderStyle(.minimal);
            expect(.cancel);
            if (try Documents.confirmClose(app, app.layer, ws.active)) return error.CancelClosedDocument;
            expect(.discard);
            if (try Confirm.close(app, "未命名.zig") != .discard) return error.DiscardFailed;
            expect(.save);
            if (!try Documents.confirmClose(app, app.layer, ws.active) or ws.doc().dirty()) return error.SaveFailed;
            const saved = try cwd().readFileAlloc(io, project ++ "/src/main.zig", tmp, .limited(256));
            if (!equal(u8, saved, ws.doc().text())) return error.WrongSave;
            app.setRenderStyle(.matte);
        },
        5 => {
            app.layer.browser.dir = null;
            expect(.open);
            try app.command(.open);
            if (!equal(u8, "sample.zig", ws.doc().name())) return error.WrongFile;
            expect(.overwrite);
            try app.command(.save_as);
            if (!equal(u8, "sample.zig", ws.doc().name())) return error.OverwriteNotCanceled;
            const disk = try cwd().readFileAlloc(io, project ++ "/已存在.zig", tmp, .limited(256));
            if (!equal(u8, sample, disk)) return error.OverwriteChangedFile;
            expect(.save_as);
            const dest = try Dialogs.choose(app, ws, ws.folders.paths[0], "test.zig") orelse return error.EmptyPath;
            defer app.allocator.free(dest);
            if (!equal(u8, std.fs.path.basename(dest), "中文 副本")) return error.BadUnicode;
        },
        6 => {
            app.setLanguage(.zh);
            try app.command(.theme_light);
            app.layer.browser.dir = null;
            expect(.folders);
            const dirs = try Dialogs.folders(app, tmp, true) orelse return error.FoldersCanceled;
            if (dirs.len != 2 or !equal(u8, "src", std.fs.path.basename(dirs[0])) or !equal(u8, "资源", std.fs.path.basename(dirs[1]))) return error.BadMultiSelect;
            expect(.workspace);
            const path = try Dialogs.workspaceFile(app, ws.folders.paths[0], "work") orelse return error.NoManifest;
            defer app.allocator.free(path);
            if (!equal(u8, std.fs.path.basename(path), "中文 副本.zide-workspace")) return error.BadExtension;
            try app.command(.theme_dark);
        },
        7 => {
            destination = try cwd().realPathFileAlloc(io, base ++ "/另一个目录", tmp);
            defer destination = "";
            expect(.data_dir);
            try app.command(.cache_change);
            if (!std.ascii.eqlIgnoreCase(destination, app.layers.storage.location.root)) return error.SwitchFailed;
            try app.command(.cache_default);
            try morePaths(app, tmp);
            try remoteIndex(app, tmp);
            try liveSftp(app, tmp);
            try resize(&app.desk.main, 510, 380);
        },
        8 => {
            expect(.hidden);
            const path = try Dialogs.choose(app, ws, ws.folders.paths[0], null) orelse return error.NoHiddenSelection;
            defer app.allocator.free(path);
            if (!equal(u8, std.fs.path.basename(path), ".settings")) return error.HiddenSelection;
            std.debug.print("2s info and 5s error popups, modal save/cancel/discard, directory and workspace selection, Agent snapshot and Unicode input OK\n", .{});
            app.toasts.dismissAll();
            try app.command(.layout_reset);
            try app.openFile(try cwd().realPathFileAlloc(io, title_path, tmp));
            try ws.doc().insert("// 修改\n");
        },
        9 => {
            const s = &app.desk.main;
            try titleFrame(app, s, "title-narrow", false);
            try input.move(s, try input.tab(s, .doc(ws.active)));
        },
        10 => {
            const s = &app.desk.main;
            try capture.save(io, app.allocator, s.renderer, "title-hover");
            var rest = ws.doc().path;
            for (s.list.commands.items) |cmd| {
                if (cmd.paint != .text) continue;
                const part = cmd.paint.text.value;
                if (std.mem.startsWith(u8, rest, part)) rest = rest[part.len..];
            }
            if (rest.len != 0) {
                std.debug.print("Tab tooltip missing {d} bytes, hover {any}, age {d:.3}, painted age {d:.3}, pointer {any}, pressed {any}\n", .{ rest.len, s.controls.hover, app.time() - s.controls.hover_at, s.last_frame - s.controls.hover_at, s.controls.pointer, s.controls.pressed });
                return error.ClippedPathTooltip;
            }
            try app.command(.tabs_menu);
        },
        11 => {
            const s = &app.desk.main;
            errdefer std.debug.print("Tabs menu state {s}, focused {}, results {d}, active {d}\n", .{ @tagName(app.overlay.mode), s.focused, app.overlay.count, ws.active });
            try capture.save(io, app.allocator, s.renderer, "title-list");
            const row = s.controls.hit(try input.target(s, .{ .result = ws.active })).?;
            if (!equal(u8, row.tip, ws.doc().path)) return error.MissingTabListPath;
            for (s.list.commands.items) |cmd| {
                if (cmd.paint != .text or !row.bounds.contains(.{ .x = ui.cx(cmd.bounds), .y = ui.cy(cmd.bounds) })) continue;
                const label = cmd.paint.text.value;
                if (std.mem.endsWith(u8, label, ".zig") and std.mem.find(u8, label, "…") != null) break;
            } else return error.MissingListTitle;
            try input.key(s, api.VK_ESCAPE, .{});
            try resize(s, 1360, 854);
        },
        12 => {
            const s = &app.desk.main;
            try titleFrame(app, s, "title-wide", true);
            const tab = try input.tab(s, .doc(ws.active));
            try input.drag(s, tab, .{ .x = app.layer.frame.bounds(.root).width + 43, .y = 182 }, false);
            if (app.layer.frame.dock.n_floating != 1) return error.FailedDetach;
        },
        13 => try resize(try floatingDocument(app), 384, 330),
        14 => {
            const tool = try floatingDocument(app);
            try titleFrame(app, tool, "title-floating", false);
            try input.send(tool, .close_requested);
            try ws.doc().undo(false);
            if (ws.doc().dirty() or app.layer.frame.dock.n_floating != 0) return error.FailedRejoin;
            std.debug.print("Adaptive document titles, resize and detached window caption OK\n", .{});
            try app.command(.layout_reset);
            try app.command(.new_file);
            try ws.doc().insert("// keep this draft\n");
            try app.command(.settings);
        },
        15 => {
            const dock = &app.layer.frame.dock;
            const group = dock.find(.settings).?;
            const s = &app.desk.main;
            const n = ws.tabs.items.len;
            const uid = ws.doc().uid;
            if (n < 3 or !dock.isActive(.settings)) return error.MissingMixedGroup;
            const button = try input.target(s, .{ .dock = .{ .close_group = group } });
            expect(.cancel);
            try input.click(s, button);
            if (ws.tabs.items.len != n or !ws.doc().dirty() or ws.doc().uid != uid or
                !dock.isActive(.settings) or dock.visibleCount(group) != n + 1) return error.PartialGroupClose;
            expect(.discard);
            try input.click(s, button);
            if (ws.tabs.items.len != 1 or !ws.doc().start_page or ws.doc().dirty() or ws.doc().uid == uid or
                dock.visible(.settings) or !dock.visible(.browser)) return error.BadGroupClose;
            for (app.layer.views.pages[0..app.layer.views.len], 0..) |page, i| {
                if (i == app.layer.views.current) continue;
                if (page.dock.find(.doc(0)) == null or page.dock.find(.doc(1)) != null) return error.StaleViewAfterClose;
            }
        },
        16 => {
            const s = &app.desk.main;
            if (ws.doc().start_page) {
                try app.command(.new_file);
                if (ws.doc().start_page) return error.MissingScratch;
                next = app.time() + 0.22;
                return;
            }
            try input.drag(s, try input.tab(s, .doc(0)), .{ .x = app.layer.frame.bounds(.root).width + 43, .y = 182 }, false);
        },
        17 => {
            const tool = try floatingDocument(app);
            try input.click(tool, try input.target(tool, .{ .dock = .{ .close_group = tool.group.? } }));
        },
        18 => {
            const dock = &app.layer.frame.dock;
            if (dock.n_floating != 0 or !dock.isActive(.doc(0)) or ws.tabs.items.len != 1 or !ws.doc().start_page) return error.DraftLeftFloating;
            std.debug.print("Mixed and detached tab groups, cancel, discard and inactive view updates OK\n", .{});
            const a = try cwd().realPathFileAlloc(io, marked_path, tmp);
            const b = try cwd().realPathFileAlloc(io, delete_path, tmp);
            Workspace.Bookmarks.forget(ws, a);
            Workspace.Bookmarks.forget(ws, b);
            try app.openFile(a);
            ws.doc().move(ws.doc().startOf(2), false);
            try app.command(.toggle_bookmark);
            try app.openFile(b);
            try app.act(.{ .gutter = 0 });
            const state = try cwd().readFileAlloc(io, app.layer.session.bookmark_file, tmp, .limited(4096));
            if (std.mem.find(u8, state, "marked.zig") == null or std.mem.find(u8, state, "delete-me.zig") == null) return error.BookmarksNotSaved;
        },
        19 => {
            const s = &app.desk.main;
            try input.rightClick(s, try input.tab(s, .doc(1)));
        },
        20 => {
            const s = &app.desk.main;
            try input.click(s, try input.menuItem(app, s, .pin_tab));
            if (!ws.tabs.items[1].pinned) return error.TabNotPinned;
            try app.command(.new_file);
            try ws.doc().insert("// keep pending\n");
            expect(.cancel);
            try app.command(.close_unpinned);
            if (ws.tabs.items.len != 3 or !ws.doc().dirty()) return error.PartialUnpinnedClose;
        },
        21 => {
            const s = &app.desk.main;
            try input.rightClick(s, try input.tab(s, .doc(1)));
        },
        22 => {
            const s = &app.desk.main;
            expect(.discard);
            try input.click(s, try input.menuItem(app, s, .close_unpinned));
            if (ws.tabs.items.len != 1 or !ws.doc().pinned or !equal(u8, ws.doc().name(), "delete-me.zig")) return error.PinnedTabLost;
            try app.command(.bookmarks);
        },
        23 => {
            const s = &app.desk.main;
            const mark = Workspace.Bookmarks.target(ws, 1) orelse return error.BookmarkLost;
            if (mark.tab != null or mark.row != 2) return error.BadClosedBookmark;
            try input.click(s, try input.target(s, .{ .mark = 1 }));
            if (!equal(u8, ws.doc().name(), "marked.zig") or ws.doc().location().row != 2) return error.BadBookmarkJump;
            try app.command(.toggle_bookmark);
        },
        24 => {
            const s = &app.desk.main;
            try input.rightClick(s, try input.tab(s, .doc(0)));
        },
        25 => {
            const s = &app.desk.main;
            try input.click(s, try input.menuItem(app, s, .pin_tab));
            if (ws.doc().pinned) return error.TabStillPinned;
            try app.command(.close_unpinned);
            if (!ws.doc().start_page or ws.tabs.items.len != 1) return error.ExpectedStartPage;
            try app.command(.layout_reset);
            app.selectItem(.browser);
            const file = try cwd().realPathFileAlloc(io, marked_path, tmp);
            app.layer.browser.locate(ws.mutableEntries(), ws.findEntry(file) orelse return error.MissingSample);
            app.layer.browser.grid = false;
        },
        26, 28 => {
            const s = &app.desk.main;
            const file = try cwd().realPathFileAlloc(io, delete_path, tmp);
            const i = ws.findEntry(file) orelse return error.DeleteWasNotCancelled;
            const point = try input.target(s, .{ .browser = .{ .select = i } });
            try input.rightClick(s, point);
        },
        27, 29 => {
            const s = &app.desk.main;
            expect(if (stage == 27) .cancel_delete else .confirm_delete);
            try input.click(s, try input.menuItem(app, s, .delete_browser_file));
        },
        30 => {
            if (cwd().access(io, delete_path, .{})) |_| return error.FileNotDeleted else |err| if (err != error.FileNotFound) return err;
            try cwd().access(io, marked_path, .{});
            if (Workspace.Bookmarks.target(ws, 0) != null) return error.DeletedFileBookmarkKept;
            std.debug.print("Pinned tabs, cancel/discard, cross-file bookmark navigation and confirmed context file deletion OK\n", .{});
            try app.command(.quit);
        },
        else => return error.TestDidNotExit,
    }
    if (api.IsWindowEnabled(owner) == 0) return error.EditorStillBlocked;
    std.debug.print("Dialog stage {d} OK\n", .{stage});
    stage += 1;
    next = app.time() + @as(f32, if (stage == 10) 0.85 else 0.22);
}
