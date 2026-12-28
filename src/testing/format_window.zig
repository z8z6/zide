//! End-to-end tests use a disposable editor profile and do not modify user
//! workspaces. Exercise all three providers and the actual Win32 input path.
const std = @import("std");
const api = @import("win").api;
const App = @import("../workbench/app.zig");
const ui = @import("../workbench/interface.zig");
const Settings = @import("../format/settings.zig");
const events = @import("input.zig");
const capture = @import("frame_capture.zig");
const scenario = @import("scenario.zig").spec(.format);
const base = scenario.base;
const config = scenario.state ++ "/config";
const project = base ++ "/project";
const source = "pub fn scale(x:i32)i32{\nreturn x*2;\n}\n";
const expected = "pub fn scale(x: i32) i32 {\n  return x * 2;\n}\n";
const cpp = "int twice(int x){return x*2;}\n";
const applied = "{\"printWidth\":90}";
var cpp_file: []const u8 = "";
var stage: usize = 0;
var next: f32 = 0;
var last: f32 = 0;

pub fn prepare(proc: std.process.Init) !void {
    const cwd = std.Io.Dir.cwd();
    try cwd.createDirPath(proc.io, config);
    try cwd.createDirPath(proc.io, project);
    try cwd.writeFile(proc.io, .{ .sub_path = scenario.entry.?, .data = source });
    try cwd.writeFile(proc.io, .{ .sub_path = project ++ "/math.cpp", .data = cpp });
    try cwd.writeFile(proc.io, .{ .sub_path = config ++ "/preferences.json", .data = "{}" });
    cpp_file = try cwd.realPathFileAlloc(proc.io, project ++ "/math.cpp", proc.arena.allocator());
    const empty = Settings{};
    var fixture = try empty.changed(proc.gpa, .zig, .{ .executable = proc.environ_map.get(scenario.flag.?).? });
    defer fixture.deinit(proc.gpa);
    try fixture.write(proc.gpa, proc.io, config);
}

fn click(s: *App.Surface, op: @import("../workbench/preferences/format_panel.zig").Action) !void {
    try events.click(s, try events.target(s, .{ .format_setting = op }));
}

fn choose(s: *App.Surface, lang: ?Settings.Language) !void {
    try events.click(s, try events.target(s, .{ .language_group = .{ .section = .paths, .lang = lang } }));
}

fn shortcut(app: *App) !void {
    try events.key(&app.desk.main, 'F', .{ .shift = true, .alt = true });
    if (!app.layer.formatting.busy()) return error.RequestNotStarted;
}

fn shot(app: *App, name: []const u8) !void {
    try capture.save(app.process.io, app.allocator, app.desk.main.renderer, name);
}

pub fn exercise(app: *App, resize: anytype) !void {
    const now = app.time();
    if (now < next) return;
    next = now + 0.04;
    const s = &app.desk.main;
    const ws = &app.layer.ws;
    const doc = ws.doc();
    const panel = &app.layer.language_panel;
    const job = &app.layer.formatting;
    errdefer std.debug.print("Formatting stage {d} failed, {s} ({s})\n", .{ stage, doc.name(), app.overlay.notifications.latest() orelse "-" });
    if (stage != 0 and now - last > 30) return error.WindowTimeout;
    switch (stage) {
        0 => {
            app.sound.enabled = false;
            app.layer.view.reduced = true;
            try app.command(.layout_reset);
            if (doc.tabs.size != 2 or !doc.indent_spaces or !std.mem.eql(u8, doc.text(), source)) return error.BadDefaults;
            try resize(s, 1360, 892);
            app.selectItem(.doc(0));
            try events.send(s, .focus_gained);
        },
        1 => {
            doc.move(0, false);
            try events.key(s, api.VK_TAB, .{});
            if (!std.mem.startsWith(u8, doc.text(), "  pub")) return error.BadIndent;
            try events.key(s, 'Z', events.ctrl);
            try shortcut(app);
        },
        2 => {
            if (job.busy()) return;
            if (!std.mem.eql(u8, doc.text(), expected)) return error.Builtin;
            try events.key(s, 'Z', events.ctrl);
            if (!std.mem.eql(u8, doc.text(), source) or doc.dirty()) return error.Undo;
            try app.command(.format_settings);
        },
        3 => {
            if (panel.lang != null or panel.page != .format) return error.NotGlobal;
            try shot(app, "format-settings");
            try click(s, .{ .indent = 4 });
            if (doc.tabs.size != 4 or !doc.indent_spaces or doc.dirty()) return error.GlobalIndent;
            try choose(s, .zig);
        },
        4 => {
            if (panel.lang != .zig or panel.page != .format) return error.NotZig;
            try click(s, .{ .indent = 3 });
            if (doc.tabs.size != 3) return error.LanguageIndent;
            try click(s, .{ .provider = .external });
        },
        5 => {
            try shot(app, "format-language");
            try click(s, .{ .edit = .arguments });
            if (app.overlay.mode != .format_input) return error.NoPrompt;
            try events.typeText(s, "fmt --stdi");
            try events.key(s, api.VK_END, .{});
            try events.typeText(s, "n");
        },
        6 => {
            try shot(app, "format-arguments");
            try events.key(s, api.VK_RETURN, .{});
            if (app.overlay.mode != .none) return error.InputRejected;
            var loaded = (try Settings.read(app.allocator, app.process.io, config)).?;
            defer loaded.deinit(app.allocator);
            if (loaded.get(null).indent != 4 or loaded.get(.cpp).indent != 4 or loaded.get(.zig).indent != 3 or
                !std.mem.eql(u8, loaded.get(.zig).arguments, "fmt --stdin")) return error.SettingsNotSaved;
            try events.key(s, 'W', events.ctrl);
            app.selectItem(.doc(0));
            try shortcut(app);
            // A queued response must not clobber a change, even if the worker
            // has already returned before the next Windows timer tick.
            doc.move(0, false);
            try doc.insert("// note\n");
        },
        7 => {
            if (job.busy()) return;
            if (!std.mem.eql(u8, doc.text(), "// note\n" ++ source)) return error.StaleOverwrite;
            try doc.undo(false);
            try shortcut(app);
        },
        8 => {
            if (job.busy()) return;
            if (!std.mem.eql(u8, doc.text(), "pub fn scale(x: i32) i32 {\n    return x * 2;\n}\n")) return error.External;
            try events.key(s, 'Z', events.ctrl);
            if (doc.dirty() or !std.mem.eql(u8, doc.text(), source)) return error.ExternalUndo;
            try app.openFile(cpp_file);
            if (ws.doc().tabs.size != 4) return error.NewTabIndent;
            try app.command(.language_paths);
        },
        9 => {
            if (panel.lang != .cpp) return error.NotCpp;
            try click(s, .{ .page = .format });
        },
        10 => {
            try click(s, .{ .edit = .lsp_options });
            try events.typeText(s, "{oops");
            try events.key(s, api.VK_RETURN, .{});
            if (app.overlay.mode != .format_input or app.formatters.get(.cpp).lsp_options.len != 0) return error.InvalidOptionsSaved;
            try events.key(s, 'A', events.ctrl);
            try events.typeText(s, applied);
            try events.key(s, api.VK_RETURN, .{});
            if (!std.mem.eql(u8, app.formatters.get(.cpp).lsp_options, applied)) return error.BadOptions;
            try choose(s, null);
        },
        11 => {
            try click(s, .{ .spaces = false });
            if (doc.indent_spaces or ws.tabs.items[0].indent_spaces or ws.tabs.items[0].tabs.size != 3) return error.Inheritance;
            try click(s, .reset);
            if (!doc.indent_spaces or doc.tabs.size != 2 or app.formatters.get(.cpp).lsp_options.len == 0) return error.ResetGlobal;
            try choose(s, .zig);
        },
        12 => {
            try click(s, .reset);
            if (app.formatters.customized(.zig) or ws.tabs.items[0].tabs.size != 2) return error.ResetLanguage;
            try events.key(s, 'W', events.ctrl);
            app.selectItem(.doc(ws.active));
            try shortcut(app);
        },
        13 => {
            if (job.busy()) return;
            if (!std.mem.eql(u8, doc.text(), "int twice(int x) { return x * 2; }\n")) return error.ClangFormat;
            try events.key(s, 'Z', events.ctrl);
            if (!std.mem.eql(u8, doc.text(), cpp) or doc.dirty()) return error.ClangUndo;
            try app.command(.format_settings);
            try app.command(.theme_light);
            try app.command(.language_en);
            try resize(s, 845, 620);
        },
        14 => {
            try shot(app, "format-light");
            _ = try events.target(s, .{ .format_setting = .{ .indent = 2 } });
            if (panel.scroll.excess > 0) {
                const p = ui.Point{ .x = ui.cx(panel.scroll.view), .y = ui.cy(panel.scroll.view) };
                try events.wheel(s, p, -120);
                if (panel.scroll.offset == 0) return error.FormatScroll;
            }
            std.debug.print("Global defaults, per-field inheritance, live tabs, invalid options, persistence, stale results and undo with three providers OK\n", .{});
            return app.command(.quit);
        },
        else => unreachable,
    }
    std.debug.print("Format stage {d} OK\n", .{stage});
    stage += 1;
    last = now;
    next = now + 0.24;
    app.desk.startAnimation(now, 0.38);
    app.desk.invalidate();
}
