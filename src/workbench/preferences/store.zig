//! Installation-wide preferences. Keep the JSON fields, runtime bindings
//! and their effects together. Preview controls explicitly roll back on error.
const std = @import("std");
const App = @import("../app.zig");
const ui = @import("../interface.zig");
const Options = @import("../../editor/options.zig");
const Typography = @import("typography.zig");
const Fonts = @import("zide_ui").Draw.Fonts;
const ConfigFile = @import("../../storage/config_file.zig");
const Preferences = @This();
const Field = std.meta.FieldEnum(Preferences);

pub const file = ConfigFile{
    .name = "preferences.json",
    .invalid = error.InvalidPreferences,
    .ignore_unknown_fields = true,
};

version: u16 = 1,
language: ui.i18n.Language = .zh,
theme: ui.Theme = .dark,
render_style: ui.RenderStyle = .default,
light_mode: ui.LightMode = ui.default_light_mode,
code_colors: @import("../../editor/colors.zig") = .{},
editor: Options = .{},
menu_search: ui.MenuSearch = .auto,
shortcuts: @import("../commands/keymap.zig") = .{},
sound: bool = true,
minimize_motion: bool = false,
minimap: bool = false,
font_size: f32 = Typography.EditorSize.initial,
ui_font_size: u8 = Typography.default_size,
ui_font: Fonts.Interface = .system,
editor_font: Fonts.Editor = .auto,

pub fn snapshot(app: *App) Preferences {
    return .{
        .theme = app.theme,
        .render_style = app.render_style,
        .light_mode = app.light_mode,
        .code_colors = app.code_colors,
        .editor = app.editor_options,
        .language = ui.i18n.language(),
        .menu_search = app.menu_search,
        .shortcuts = app.keymap,
        .font_size = app.layer.view.font_size,
        .ui_font_size = app.typography.size,
        .ui_font = app.typography.fonts.ui,
        .editor_font = app.typography.fonts.editor,
        .sound = app.sound.enabled,
        .minimize_motion = app.layer.view.reduced,
        .minimap = app.layer.view.minimap,
    };
}

pub fn read(io: std.Io, a: std.mem.Allocator, dir: []const u8, legacy: ?[]const u8) !Preferences {
    const parsed = try file.read(Preferences, a, io, dir, legacy) orelse return error.FileNotFound;
    defer parsed.deinit();
    const p = parsed.value;
    if (!p.editor.valid() or p.version != 1 or !Typography.EditorSize.valid(p.font_size) or
        p.ui_font_size < Typography.minimum or p.ui_font_size > Typography.maximum) return error.InvalidPreferences;
    return p;
}

pub fn write(self: *const Preferences, app: *App, dir: []const u8) !void {
    try file.write(app.allocator, app.process.io, dir, self.*);
}

fn save(self: *const Preferences, app: *App) !void {
    const dir = app.layer.session.storage.dir(.config) orelse return error.MissingStateDirectory;
    try self.write(app, dir);
    app.layer.cache.usage.refresh();
}

/// Only for controls that already show a preview and own its rollback.
pub fn savePreview(app: *App) !void {
    try snapshot(app).save(app);
}

/// Persist the proposed value before any visible changes or device teardown.
pub fn commit(app: *App, comptime field: Field, value: @FieldType(Preferences, @tagName(field))) !void {
    var next = snapshot(app);
    const slot = &@field(next, @tagName(field));
    if (!std.meta.eql(slot.*, value)) {
        slot.* = value;
        try next.save(app);
    } else if (field != .sound or !app.sound.unavailable) return;
    applyField(app, field, value);
    if (field == .language) app.layer.settings.panel.keepVisible(.language);
}

pub fn changeEditor(app: *App, change: Options.Change) !void {
    var next = app.editor_options;
    next.update(change);
    try commit(app, .editor, next);
}

pub fn apply(self: *const Preferences, app: *App) void {
    inline for (comptime std.meta.tags(Field)) |field| switch (field) {
        .version, .ui_font_size, .ui_font, .editor_font => {},
        else => applyField(app, field, @field(self, @tagName(field))),
    };
    const style = Typography{ .size = self.ui_font_size, .fonts = .{ .ui = self.ui_font, .editor = self.editor_font } };
    style.apply(app) catch {
        // Preferences may have travelled from a machine with other fonts.
        (Typography{ .size = self.ui_font_size }).apply(app) catch unreachable;
        app.tell(true, "无法加载已保存的字体，已使用默认字体", .{});
    };
}

fn applyField(app: *App, comptime field: Field, value: @FieldType(Preferences, @tagName(field))) void {
    switch (field) {
        .language => app.setLanguage(value),
        .theme => app.setTheme(value),
        .render_style => app.setRenderStyle(value),
        .light_mode => app.setLightMode(value),
        .menu_search => app.menu_search = value,
        .sound => app.sound.setEnabled(value),
        .minimize_motion => app.layer.view.reduced = value,
        .minimap => {
            app.layer.view.minimap = value;
            app.layer.ws.doc().reveal = true;
        },
        .editor => applyEditor(app, value),
        .shortcuts => {
            app.keymap = value;
            app.overlay.refreshShortcuts(&app.keymap);
            app.desk.invalidate();
        },
        .code_colors => app.code_colors = value,
        .font_size => applyFontSize(app, @round(value)),
        .version, .ui_font_size, .ui_font, .editor_font => @compileError("not an independent preference"),
    }
}

pub fn applyFontSize(app: *App, size: f32) void {
    for (app.layers.items()) |layer| {
        layer.view.font_size = size;
        layer.ws.doc().reveal = true;
        layer.preview_theme = null;
    }
    app.desk.invalidate();
}

fn applyEditor(app: *App, value: Options) void {
    const old = app.editor_options;
    app.editor_options = value;
    const reflow = old.wrap != value.wrap or old.wrap_column != value.wrap_column or old.rowLimit() != value.rowLimit();
    const hints_changed = !std.meta.eql(old.hints(), value.hints());
    const reset_autosave = old.auto_save != value.auto_save or old.delay_ms != value.delay_ms or old.remote_save != value.remote_save;
    for (app.layers.items()) |layer| {
        if (old.ignore_case != value.ignore_case) {
            layer.ws.matching.ignore_case = value.ignore_case;
            if (layer.browser.len != 0) {
                layer.browser.first = 0;
                layer.browser.selected = null;
            }
            layer.search_panel.refresh_pending = true;
            layer.search_panel.needs_symbols = true;
            layer.language.search_len = 0;
            if (layer.language.manager.completing != null) layer.language.manager.cancel();
        }
        if (hints_changed) layer.language.manager.changeHints(&layer.ws, value.hints());
        if (old.line_blame != value.line_blame) layer.blame.invalidate();
        if (reflow or hints_changed) {
            layer.preview_theme = null;
            layer.view.caret.valid = false;
        }
        for (layer.ws.tabs.items) |*doc| {
            if (reflow) doc.reveal = true;
            if (reset_autosave) doc.autosave.observed = null;
        }
    }
    if (old.ignore_case != value.ignore_case) switch (app.overlay.mode) {
        .find, .search, .tabs, .quick, .references, .commands => app.overlay.filter(&app.layer.ws),
        .completion => app.overlay.close(),
        else => {},
    };
    app.desk.invalidate();
}

test "older preferences default to matte independent of colour and selected styles round trip" {
    const t = std.testing;
    const legacy =
        \\{"version":1,"sound":true,"minimize_motion":true,"minimap":false,"font_size":18}
    ;
    const minimal = try std.json.parseFromSlice(Preferences, t.allocator, "{\"theme\":\"light\"}", .{});
    defer minimal.deinit();
    try t.expectEqualDeep(Preferences{ .theme = .light }, minimal.value);
    const retired = try std.json.parseFromSlice(Preferences, t.allocator,
        \\{"theme":"light","render_style":"ice","font_size":18}
    , .{});
    defer retired.deinit();
    try t.expectEqual(.light, retired.value.theme);
    try t.expectEqual(.matte, retired.value.render_style);
    try t.expectEqual(18, retired.value.font_size);
    const original = try std.json.parseFromSlice(Preferences, t.allocator, legacy, .{});
    defer original.deinit();
    try t.expectEqual(.dark, original.value.theme);
    try t.expectEqual(.matte, original.value.render_style);
    try t.expectEqual(.focus, original.value.light_mode);
    const explicit = try std.json.parseFromSlice(Preferences, t.allocator, "{\"light_mode\":\"dynamic\"}", .{});
    defer explicit.deinit();
    try t.expectEqual(.dynamic, explicit.value.light_mode);
    try t.expectEqual(.zh, original.value.language);
    try t.expectEqual(.auto, original.value.menu_search);
    try t.expectEqual(Typography.default_size, original.value.ui_font_size);
    try t.expectEqual(.system, original.value.ui_font);
    try t.expectEqual(.auto, original.value.editor_font);
    try t.expectEqual(18, original.value.font_size);
    try t.expectEqualDeep(Options{}, original.value.editor);
    for ([_]ui.Theme{ .dark, .light }) |theme| {
        var p = original.value;
        p.theme = theme;
        p.render_style = if (theme == .dark) .mica else .minimal;
        p.light_mode = if (theme == .dark) .fixed else .off;
        p.language = if (theme == .dark) .en else .zh;
        p.ui_font = .yahei;
        p.editor_font = .consolas;
        p.editor = .{ .auto_save = .focus_lost, .wrap = .column, .wrap_column = 120, .multi_row_tabs = true, .tab_rows = 4 };
        p.ui_font_size = 12;
        p.menu_search = if (theme == .dark) .off else .on;
        const json = try std.json.Stringify.valueAlloc(t.allocator, p, .{});
        defer t.allocator.free(json);
        const decoded = try std.json.parseFromSlice(Preferences, t.allocator, json, .{});
        defer decoded.deinit();
        try t.expectEqualDeep(p, decoded.value);
    }
}

test {
    _ = Typography;
}
