//! Headless input is routed only to this native test window and its own
//! folder dialog. The fixture and its preferences live under .zig-cache.
const std = @import("std");
const api = @import("win").api;
const ui = @import("../workbench/interface.zig");
const App = @import("../workbench/app.zig");
const events = @import("input.zig");
const dialogs = @import("dialog_window.zig");
const Settings = @import("../lsp/settings.zig");
const Preferences = @import("../workbench/preferences/store.zig");
const Picker = @import("zide_ui").ColorPicker;
const shot_file = @import("frame_capture.zig");
const scenario = @import("scenario.zig").spec(.preferences);
const base = scenario.base;
const project = base ++ "/project";
const sdk = "SDK 示例";
const header = "inline float exposure() { return 1.2f; }\n";
const source =
    \\#include <lighting.hpp>
    \\
    \\namespace render {
    \\    // A compact pixel shader
    \\    template <typename T>
    \\    T saturate(T x) {
    \\        if (x > 1) {
    \\            return 1;
    \\        }
    \\        return x < 0 ? 0 : x;
    \\    }
    \\
    \\    float shade(float value) {
    \\        return saturate(value * exposure());
    \\    }
    \\}
    \\
;
var stage: usize = 0;
var next: f32 = 0;
var last: f32 = 0;
var dialog_stage: usize = 0;
var dialog_deadline: u64 = 0;
var destination: []const u8 = "";
var zig_path: []const u8 = "";
var saved_color: u24 = 0;
pub fn prepare(proc: std.process.Init) !void {
    const cwd = std.Io.Dir.cwd();
    zig_path = try cwd.realPathFileAlloc(proc.io, proc.environ_map.get(scenario.flag.?).?, proc.arena.allocator());
    try cwd.createDirPath(proc.io, project ++ "/" ++ sdk ++ "/include");
    try cwd.createDirPath(proc.io, scenario.state ++ "/config");
    try cwd.writeFile(proc.io, .{ .sub_path = scenario.entry.?, .data = source });
    try cwd.writeFile(proc.io, .{ .sub_path = project ++ "/sample.zig", .data = "const answer = 42;\n" });
    try cwd.writeFile(proc.io, .{ .sub_path = project ++ "/" ++ sdk ++ "/lighting.hpp", .data = header });
    try cwd.writeFile(proc.io, .{ .sub_path = scenario.state ++ "/config/languages.json", .data = "{}" });
    try cwd.writeFile(proc.io, .{ .sub_path = scenario.state ++ "/config/preferences.json", .data = "{}" });
    destination = try cwd.realPathFileAlloc(proc.io, project ++ "/" ++ sdk, proc.arena.allocator());
}

fn shot(app: *App, name: []const u8) !void {
    try shot_file.save(app.process.io, app.allocator, app.desk.main.renderer, name);
}
fn click(s: *App.Surface, action: ui.Action) !void {
    try events.click(s, try events.target(s, action));
}
pub fn frame(app: *App, p: *App.Popup) !void {
    if ((stage != 12 and stage != 22) or api.GetTickCount64() > dialog_deadline) return error.UnexpectedPicker;
    if (stage == 22) {
        if (dialog_stage == 2 and dialogs.entry(p, sdk) != null) {
            try dialogs.click(p, .path);
            try dialogs.typeText(app.allocator, p, zig_path);
            try dialogs.key(p, api.VK_RETURN);
            dialog_stage += 1;
        }
        return;
    }
    switch (dialog_stage) {
        0 => {
            _ = dialogs.entry(p, sdk) orelse return;
            try dialogs.click(p, .path);
            try dialogs.typeText(app.allocator, p, destination);
            try dialogs.key(p, api.VK_RETURN);
            dialog_stage += 1;
        },
        1 => {
            _ = dialogs.entry(p, "include") orelse return;
            try shot_file.save(app.process.io, app.allocator, p.surface.renderer, "lsp-path-picker");
            try dialogs.click(p, .accept);
            dialog_stage += 1;
        },
        else => {},
    }
}

pub fn exercise(app: *App, resize: anytype) !void {
    const now = app.time();
    if (now < next) return;
    next = now + 0.03;
    const s = &app.desk.main;
    const ws = &app.layer.ws;
    const doc = ws.doc();
    const prefs = &app.layer.colors_panel;
    const a = app.allocator;
    const config = app.layers.storage.dir(.config).?;
    errdefer std.debug.print("Preferences stage {d} failed · {s}\n", .{ stage, app.overlay.notifications.latest() orelse "-" });
    if (stage != 0 and now - last > 25) return error.WindowTimeout;
    switch (stage) {
        0 => {
            app.sound.enabled = false;
            app.layer.view.reduced = true;
            try app.command(.layout_reset);
            app.layer.view.minimap = true;
            if (!std.mem.eql(u8, doc.text(), source)) return error.BadFixture;
        },
        1 => {
            if (!doc.index.diagnostics_ready) return;
            if (doc.index.issues.items.len == 0) return error.UnexpectedHeader;
            try events.click(s, try events.target(s, .{ .fold = 6 }));
            if (doc.visibleLines() != doc.lineCount() - 2) return error.MissingFold;
            doc.move(doc.startOf(5), false);
            try events.key(s, 0xdb, .{ .shift = true, .control = true });
            if (doc.visibleLines() != doc.lineCount() - 5) return error.BadNestedFold;
            try doc.toggleMark(7);
            try doc.fold(12, .toggle);
        },
        2 => {
            try shot(app, "lsp-folding-with-errors");
            // Exercise the badge itself, separately from the gutter arrow.
            for (s.controls.hits.items) |hit| {
                if (hit.action == .fold and hit.action.fold == 12 and hit.bounds.width > 24) {
                    try events.click(s, .{ .x = ui.cx(hit.bounds), .y = ui.cy(hit.bounds) });
                    break;
                }
            }
            if (doc.index.folds.at(12).?.closed) return error.MissingFoldBadge;
            try events.key(s, api.VK_DOWN, .{});
            if (doc.location().row != 11) return error.BadFoldNavigation;
            try events.key(s, api.VK_UP, .{});
            try events.key(s, 0xdd, .{ .shift = true, .control = true });
            if (!doc.index.folds.at(6).?.closed) return error.LostFold;
            try app.act(.{ .mark = 0 });
            if (doc.location().row != 7 or doc.index.folds.at(6).?.closed) return error.HiddenBookmark;
            try events.key(s, 0xdb, events.ctrl_alt);
            if (doc.visibleLines() != 4) return error.BadFoldAll;
            try events.key(s, 0xdd, events.ctrl_alt);
            if (doc.visibleLines() != doc.lineCount()) return error.BadUnfold;
            doc.select(doc.startOf(3), doc.startOf(6));
            try events.key(s, 0xdb, .{ .shift = true, .control = true });
            if (doc.visibleLines() != doc.lineCount() - 2 or !doc.index.folds.at(3).?.manual) return error.BadSelectionFold;
            try events.key(s, 0xdd, .{ .shift = true, .control = true });
            try app.command(.code_colors);
        },
        3 => {
            try click(s, .{ .color_part = .hex });
            try events.typeText(s, "#EEAA66");
            try events.key(s, api.VK_RETURN, .{});
            if (app.code_colors.resolve(.dark, .cpp, .keyword) != 0xeeaa66) return error.CommonColor;
            try click(s, .{ .language_group = .{ .section = .colors, .lang = .cpp } });
        },
        4 => {
            try click(s, .{ .color_role = .cpp_template });
            try click(s, .{ .color_part = .hex });
            try events.typeText(s, "c5a7ff");
            try events.key(s, api.VK_RETURN, .{});
            if (app.code_colors.resolve(.dark, .cpp, .cpp_template) != 0xc5a7ff or app.code_colors.resolve(.dark, .zig, .keyword) != 0xeeaa66) return error.Inheritance;
            try click(s, .color_bold);
            try click(s, .color_italic);
            const style = app.code_colors.fontStyle(.dark, .cpp, .cpp_template);
            if (!style.bold or !style.italic or app.code_colors.fontStyle(.light, .cpp, .cpp_template).bold) return error.BadSyntaxFont;
        },
        5 => {
            try shot(app, "lsp-colors");
            const rect = Picker.layout(prefs.bounds).field;
            try events.drag(s, try events.target(s, .{ .color_part = .field }), .{ .x = rect.x + rect.width * 0.36, .y = rect.y + rect.height * 0.12 }, false);
            saved_color = app.code_colors.resolve(.dark, .cpp, .cpp_template);
            if (saved_color == 0xc5a7ff) return error.NoDrag;
            try events.key(s, api.VK_RIGHT, .{});
            if (app.code_colors.resolve(.dark, .cpp, .cpp_template) == saved_color) return error.NoKeyboard;
        },
        6 => {
            const settings = try Preferences.read(app.process.io, a, config, null);
            saved_color = app.code_colors.resolve(.dark, .cpp, .cpp_template);
            if (settings.code_colors.resolve(.dark, .cpp, .cpp_template) != saved_color) return error.SaveColors;
            const saved_style = settings.code_colors.fontStyle(.dark, .cpp, .cpp_template);
            if (!saved_style.bold or !saved_style.italic) return error.SaveSyntaxFont;
            try click(s, .{ .color_part = .hex });
            try events.typeText(s, "000");
            try events.key(s, api.VK_ESCAPE, .{});
            if (app.code_colors.resolve(.dark, .cpp, .cpp_template) != saved_color) return error.LostColor;
            try app.command(.theme_light);
            try app.command(.language_en);
            if (app.code_colors.resolve(.light, .cpp, .cpp_template) == saved_color) return error.ThemeColorLeak;
        },
        7 => {
            try shot(app, "lsp-colors-light");
            try app.command(.theme_dark);
            try app.command(.language_zh);
        },
        8 => {
            try click(s, .color_reset);
            if (app.code_colors.resolve(.dark, .cpp, .cpp_template) != 0xeeaa66) return error.BadReset;
            if (!app.code_colors.rule(.dark, .cpp, .cpp_template).empty()) return error.BadFontReset;
            try resize(s, 684, 593);
        },
        9 => {
            try shot(app, "lsp-colors-narrow");
            _ = try events.target(s, .{ .color_part = .field });
            _ = try events.target(s, .{ .color_part = .hex });
            _ = try events.target(s, .choose_role);
            try resize(s, 1360, 854);
        },
        10 => {
            try events.key(s, 'W', events.ctrl);
            if (ws.tabs.items.len != 1 or doc.dirty() or app.layer.frame.dock.visible(.code_colors)) return error.BadPanelFocus;
            try app.command(.language_paths);
        },
        11 => {
            if (app.layer.language_panel.lang != .cpp) return error.BadLanguageGroup;
            _ = try events.target(s, .{ .language_path = .{ .field = .cpp_system } });
        },
        12 => {
            dialog_deadline = api.GetTickCount64() + 12000;
            try click(s, .{ .language_path = .{ .field = .cpp_system } });
            if (app.language_settings.values.cpp_system.len != 1 or dialog_stage != 2) return error.NoSavedPath;
        },
        13 => {
            if (!doc.index.diagnostics_ready or doc.index.issues.items.len != 0) return;
            var loaded = (try Settings.read(a, app.process.io, config)).?;
            defer loaded.deinit(a);
            if (loaded.values.cpp_system.len != 1 or !std.mem.eql(u8, loaded.values.cpp_system[0], destination)) return error.BadPath;
            try shot(app, "lsp-language-paths");
            try click(s, .{ .language_group = .{ .section = .paths, .lang = .python } });
        },
        14 => {
            _ = try events.target(s, .{ .language_path = .{ .field = .python_imports } });
            try shot(app, "lsp-language-python");
            try events.key(s, 'W', events.ctrl);
            if (doc.dirty() or !std.mem.eql(u8, doc.text(), source)) return error.SourceEdited;
            doc.move(doc.startOf(5), false);
            try events.key(s, 0xdb, .{ .shift = true, .control = true });
        },
        15 => {
            try shot(app, "lsp-folding");
            doc.move(std.mem.find(u8, source, "exposure").? + 1, false);
            try events.key(s, api.VK_F12, .{});
        },
        16 => {
            if (ws.tabs.items.len != 2) return;
            if (!std.mem.eql(u8, doc.name(), "lighting.hpp")) return error.NotConfigured;
            app.selectItem(.doc(0));
            try app.command(.graph);
        },
        17 => {
            const node = try events.target(s, .{ .graph_node = 0 });
            try events.click(s, node);
            if (doc.location().row != 0) return error.NoImportNavigation;
            try events.click(s, node);
        },
        18 => {
            if (ws.active == 0) return;
            if (!std.mem.eql(u8, doc.name(), "lighting.hpp") or ws.tabs.items.len != 2) return error.BadImportNavigation;
            app.selectItem(.doc(0));
            try app.command(.language_paths);
        },
        19 => {
            try click(s, .{ .language_path = .{ .field = .cpp_system, .index = 0, .remove = true } });
            if (app.language_settings.values.cpp_system.len != 0) return error.NotRemoved;
        },
        20 => {
            if (!doc.index.diagnostics_ready or doc.index.issues.items.len == 0) return;
            std.debug.print("Folding, inherited colors, keyboard, theme, narrow layout, path picker, hot reload, F12, import graph and removal OK\n", .{});
            app.setLanguage(.zh);
            try app.command(.theme_dark);
            try click(s, .{ .format_setting = .{ .page = .toolchain } });
        },
        21 => {
            _ = try events.target(s, .{ .language_path = .{ .field = .cpp_compiler } });
            _ = try events.target(s, .{ .language_path = .{ .field = .cmake } });
            try shot(app, "tools-cpp");
            try click(s, .{ .language_group = .{ .section = .paths, .lang = .zig } });
        },
        22 => {
            dialog_deadline = api.GetTickCount64() + 12000;
            try click(s, .{ .language_path = .{ .field = .zig_executable } });
            if (dialog_stage != 3) return error.BadToolPicker;
        },
        23 => {
            var loaded = (try Settings.read(a, app.process.io, config)).?;
            defer loaded.deinit(a);
            if (!std.ascii.eqlIgnoreCase(Settings.first(loaded.values.zig_executable) orelse "", zig_path)) return error.ToolPathNotSaved;
            try shot(app, "tools-zig");
            try click(s, .{ .language_group = .{ .section = .paths, .lang = .zon } });
        },
        24 => {
            _ = try events.target(s, .{ .language_path = .{ .field = .zig_executable, .index = 0 } });
            const file = try std.Io.Dir.cwd().realPathFileAlloc(app.process.io, project ++ "/sample.zig", a);
            defer a.free(file);
            try app.openFile(file);
            try app.command(.check);
        },
        25 => {
            const job = &app.layer.output.build;
            if (job.future != null) return;
            if (job.success != true or job.lines.items.len == 0 or std.mem.find(u8, job.lines.items[0], zig_path) == null) return error.ToolNotUsed;
            try app.command(.language_paths);
            app.layer.language_panel.select(.zig);
            app.layer.language_panel.show(.toolchain);
        },
        26 => {
            try click(s, .{ .language_path = .{ .field = .zig_executable, .index = 0, .remove = true } });
            if (app.language_settings.values.zig_executable.len != 0) return error.ToolNotCleared;
            app.setLanguage(.en);
            try app.command(.theme_light);
            try click(s, .{ .language_group = .{ .section = .paths, .lang = .rust } });
        },
        27 => {
            _ = try events.target(s, .{ .language_path = .{ .field = .cargo } });
            try shot(app, "tools-rust");
            app.layer.language_panel.select(.zss);
            try resize(s, 675, 680);
        },
        28 => {
            _ = try events.target(s, .{ .language_path = .{ .field = .zss_tool } });
            try shot(app, "tools-narrow");
            try click(s, .{ .format_setting = .{ .page = .format } });
            if (app.layer.language_panel.page != .format) return error.FormatPageUnavailable;
            std.debug.print("Compiler picker, Zig/ZON sharing, language tools, real syntax check, reset and no-server format tab OK\n", .{});
            return app.command(.quit);
        },
        else => unreachable,
    }
    std.debug.print("Preferences window stage {d} OK\n", .{stage});
    stage += 1;
    last = now;
    next = now + 0.24;
    app.desk.startAnimation(now, 0.4);
    app.desk.invalidate();
}
