//! Local analysis settings, shared by every layer. Only an explicit user
//! selection may choose an executable. Never adopt one from project data.
const translate = @import("../../strings.zig").tr;
const std = @import("std");
const App = @import("../app.zig");
const ui = @import("../interface.zig");
const Nav = @import("language_nav.zig");
const Settings = @import("../../lsp/settings.zig");
const servers = @import("../../lsp/servers.zig");
const Picker = @import("../picker/model.zig");
const Field = Settings.Field;
const Lang = @import("../../languages/registry.zig").Language;
const rect = ui.rect;
const path = std.fs.path;
const Panel = @This();
const Tools = @import("toolchain_panel.zig");
const Format = @import("format_panel.zig");

lang: ?Lang = .zig,
page: Format.Page = .service,
format: Format = .{},
scroll: Nav.Scroll = .{},
nav: Nav.List = .{},

pub fn select(self: *Panel, lang: ?Lang) void {
    self.lang = lang;
    self.show(self.page);
}

pub fn show(self: *Panel, page: Format.Page) void {
    self.page = if (self.lang == null) .format else if (page == .service and !self.lang.?.usesServer()) .toolchain else page;
    self.scroll.offset = 0;
}

fn fields(lang: Lang) []const Field {
    return switch (lang) {
        .zig, .zon => &.{ .zig_lib, .zig_executable },
        .c => &.{ .c_includes, .c_system },
        .cpp => &.{ .cpp_includes, .cpp_system },
        .java => &.{ .java_runtime, .java_libraries },
        .python => &.{ .python_executable, .python_imports, .python_stubs },
        else => &.{},
    };
}

test "the language panel describes detected files and their actual service" {
    for (std.meta.tags(Lang)) |lang| {
        const service = lang.server() orelse continue;
        var panel: Panel = .{};
        panel.select(lang);
        try std.testing.expectEqual(lang, panel.lang);
        const list = fields(lang);
        for (list) |field| try std.testing.expectEqual(service, field.server());
        if (list.len == 0) try std.testing.expect(lang.patterns().len != 0);
    }
}

fn hasFile(io: std.Io, a: std.mem.Allocator, root: []const u8, rel: []const u8) !bool {
    const file = try path.join(a, &.{ root, rel });
    const stat = std.Io.Dir.cwd().statFile(io, file, .{}) catch return false;
    return stat.kind == .file;
}
fn normalize(a: std.mem.Allocator, io: std.Io, field: Field, selected: []const u8) ![]const u8 {
    const cwd = std.Io.Dir.cwd();
    const abs = try cwd.realPathFileAlloc(io, selected, a);
    const stat = try cwd.statFile(io, abs, .{});
    if (stat.kind != (if (field.file()) std.Io.File.Kind.file else std.Io.File.Kind.directory)) return error.InvalidLanguagePath;
    try @import("../../toolchain.zig").validateExtension(field, abs);
    switch (field) {
        .java_runtime => {
            if (!try hasFile(io, a, abs, "bin/java.exe") or try servers.jdkVersion(a, io, abs) == 0) return error.InvalidJavaRuntime;
        },
        .gradle_home => if (!try hasFile(io, a, abs, "bin/gradle.bat")) return error.InvalidToolchainHome,
        .maven_home => if (!try hasFile(io, a, abs, "bin/mvn.cmd")) return error.InvalidToolchainHome,
        .jdtls_home => if (!try hasFile(io, a, abs, "config_win/config.ini")) return error.InvalidToolchainHome,
        .zig_lib => {
            if (try hasFile(io, a, abs, "std/std.zig")) return abs;
            if (std.ascii.eqlIgnoreCase(path.basename(abs), "std") and try hasFile(io, a, abs, "std.zig"))
                return path.dirname(abs) orelse error.InvalidZigLibrary;
            return error.InvalidZigLibrary;
        },
        else => {},
    }
    return abs;
}

pub fn edit(app: *App, change: Settings.Change) !void {
    if (change.remove) return commit(app, change, null);
    var arena = std.heap.ArenaAllocator.init(app.allocator);
    defer arena.deinit();
    const list = Settings.get(&app.language_settings.values, change.field);
    const prior = if (change.index) |i| if (i < list.len) list[i] else null else Settings.first(list);
    const fallback = if (app.layer.ws.remote() == null) app.layer.ws.rootFor(app.layer.ws.doc().path) else app.layers.storage.location.root;
    var initial = fallback;
    if (prior) |value| {
        initial = if (change.field.file()) path.dirname(value) orelse fallback else value;
        _ = std.Io.Dir.cwd().statFile(app.process.io, initial, .{}) catch {
            initial = fallback;
        };
    }
    const picked = try Picker.pick(app, arena.allocator(), .{ .mode = if (change.field.file()) .language_file else .language_dir, .initial = initial }) orelse return;
    try commit(app, change, picked[0]);
}

pub fn commit(app: *App, change: Settings.Change, selected: ?[]const u8) !void {
    const folder = app.layers.storage.dir(.config) orelse return error.MissingStateDirectory;
    const a = app.allocator;
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const value = if (selected) |s| try normalize(arena.allocator(), app.process.io, change.field, s) else null;
    var next = try app.language_settings.changed(a, change, value);
    errdefer next.deinit(a);
    try next.write(a, app.process.io, folder);
    app.language_settings.deinit(a);
    app.language_settings = next;
    for (app.layers.items()) |layer| {
        if (change.field.server()) |server| layer.language.manager.reconfigure(&layer.ws, server);
        if (change.field == .zig_lib or change.field == .zig_executable) layer.language.manager.reconfigure(&layer.ws, .clangd);
        layer.cache.usage.refresh();
    }
    app.desk.invalidate();
    app.tell(false, "语言配置已更新   {s}", .{ui.i18n.text(Tools.title(change.field))});
}

fn rowHeight(n: usize, wide: bool) f32 {
    return (if (wide) @as(f32, 65) else 43) + ui.f(@max(1, n)) * 34 + 16;
}
pub fn paint(self: *Panel, c: ui.Canvas, b: ui.Rect, settings: *const Settings, formatters: *const @import("../../format/settings.zig")) !void {
    if (b.width < 105 or b.height < 25) return;
    const p = c.colors();
    const body = try self.nav.paint(c, b, .paths, self.lang);
    if (body.empty()) return;
    const lang = self.lang orelse Lang.plain;
    const list = if (self.page == .toolchain) Tools.fields(lang) else fields(lang);
    const service = lang.server();
    const wide = body.width >= 356;
    const header = rect(body.x, body.y, body.width, if (wide) 62 else 40);
    const margin = @min(24, @max(9, body.width * 0.032));
    const x = body.x + margin;
    const w = body.width - 2 * margin;
    const ideal: f32 = if (service != null) 308 else 194;
    const tabs: f32 = if (self.lang == null) 0 else if (w < ideal + 125) w else ideal;
    if (tabs > 0) {
        const choices = [_]ui.Canvas.Segment{
            .{ .action = .{ .format_setting = .{ .page = .service } }, .label = if (c.font(.ui, 12.5).width(translate(.language_services)) + 20 > tabs / 3) translate(.service) else translate(.language_services) },
            .{ .action = .{ .format_setting = .{ .page = .toolchain } }, .label = translate(.toolchain) },
            .{ .action = .{ .format_setting = .{ .page = .format } }, .label = translate(.formatting) },
        };
        const start: usize = if (service != null) 0 else 1;
        try c.segments(rect(x + w - tabs, body.y + 6, tabs, 27), choices[start..], @as(usize, @backingInt(self.page)) - start);
    }
    if (w > tabs) {
        const glyph = if (self.lang == null) ui.Icon.settings else Nav.icon(lang);
        const label = if (self.lang == null) translate(.global) else Nav.title(lang);
        try c.icon(rect(x, header.y + 6, 18, 27), glyph, 17, c.list.theme.iconColor(glyph));
        try c.label(rect(x + 24, header.y + 6, w - tabs - 28, 27), label, 16, p.ink);
        const start = @ceil(c.font(.ui, 16).width(label)) + 36;
        if (service) |lsp| if (self.page == .service and w - tabs > start + 75) {
            try c.code(rect(x + start, header.y + 7, w - tabs - start - 8, 25), lsp.label(), 12, p.sub);
        };
    }
    if (wide) {
        const note = if (self.page == .toolchain) "本机所有工作区 · 清除路径后恢复自动检测" else if (self.page == .format)
            (if (self.lang == null) "所有工作区共用，单个语言可分别覆盖" else "仅覆盖已修改的选项，其他选项跟随全局设置")
        else if (list.len == 0) "在本地工作区打开匹配文件时启动语言服务" else if (lang == .zon) "与 Zig 共用标准库和可执行文件" else "本机所有工作区 · 更改后自动重新加载对应语言服务";
        try c.label(rect(x, header.y + 33, w, 21), c.tr(note), 11.5, p.muted);
    }
    try c.hline(body.x, ui.bottom(header) - 1, body.width, p.line);
    const view = rect(body.x, ui.bottom(header), body.width, body.height - header.height);
    if (view.empty()) return;
    if (self.page == .format) return self.format.paint(c, view, &self.scroll, formatters, self.lang);
    if (list.len == 0) {
        const server = service orelse return;
        const matches = lang.patterns();
        const top = try self.scroll.begin(c, .{ .pref_scroll = .paths }, view, 116 + 30 * ui.f(matches.len));
        const canvas = c.clipped(view);
        try canvas.icon(rect(x, top + 10, 18, 24), .play_outline, 14, c.list.theme.iconColor(.play_outline));
        try canvas.label(rect(x + 25, top + 10, w - 25, 24), translate(.automatic_startup), 13.5, p.ink);
        try canvas.label(rect(x, top + 35, w, 22), if (wide) translate(.choose_local_tools_on_the_toolchain_tab) else server.label(), 12, p.muted);
        try canvas.hline(x, top + 64, w, p.line);
        try canvas.label(rect(x, top + 72, w, 24), translate(.file_patterns), 13, p.sub);
        const box = rect(x, top + 101, w, 30 * ui.f(matches.len));
        try canvas.border(box, p.line, 5, c.tone(0x19191b, 0xf4f5f8));
        for (matches, 0..) |pattern, i| {
            const y = box.y + ui.f(i) * 30;
            try canvas.icon(rect(x + 8, y, 17, 30), Nav.icon(self.lang), 14, Nav.tint(c, self.lang));
            try canvas.code(rect(x + 32, y, w - 38, 30), pattern, 12.5, p.sub);
        }
        return;
    }
    var height: f32 = 20;
    for (list) |field| height += rowHeight(Settings.get(&settings.values, field).len, wide);
    var y = try self.scroll.begin(c, .{ .pref_scroll = .paths }, view, height) + 8;
    const canvas = c.clipped(view);
    for (list) |field| {
        const paths = Settings.get(&settings.values, field);
        const h = rowHeight(paths.len, wide);
        defer y += h;
        if (y + h <= view.y or y >= ui.bottom(view)) continue;
        const btn_w = if (w > 245) @as(f32, 86) else 29;
        const btn = rect(x + w - btn_w, y + 7, btn_w, 26);
        const action = ui.Action{ .language_path = .{ .field = field } };
        const verb = translate(if (field.multiple()) .add else if (paths.len > 0) .change else .select);
        const icon: ui.Icon = if (field.multiple()) .plus else .folder_open;
        if (btn_w > 30) try canvas.textButton(btn, action, .{ .icon = icon, .label = verb }) else try canvas.tool(btn, action, icon, verb, false);
        const hint = try Tools.hint(c, field);
        try canvas.fittedTitle(rect(x, y + 6, w - btn_w - 4, 27), c.tr(Tools.title(field)), 13.5, .ui, p.ink);
        if (wide) try canvas.fittedTitle(rect(x, y + 33, w, 21), hint, 11.5, .ui, p.muted);
        const top = y + if (wide) @as(f32, 60) else 39;
        const box = rect(x, top, w, ui.f(@max(1, paths.len)) * 34);
        try canvas.border(box, p.line, 5, c.tone(0x19191b, 0xf4f5f8));
        if (paths.len == 0) {
            _ = try canvas.button(box, action, hint);
            try canvas.icon(rect(x + 8, top, 17, 34), if (field.file()) .file else .folder, 13, p.muted);
            try canvas.label(rect(x + 32, top, w - 38, 34), translate(if (field.multiple()) .no_extra_paths else .auto_detect), 12, p.muted);
        }
        var highlight = canvas.clipped(box).listHighlight(@src(), .{ .gap = 0, .radius = 4 });
        for (paths, 0..) |value, i| {
            const row = rect(x + 1, top + 34 * ui.f(i), w - 2, 34);
            if (row.y > ui.bottom(view)) break;
            if (ui.bottom(row) < view.y) continue;
            const edit_action = ui.Action{ .language_path = .{ .field = field, .index = i } };
            _ = try canvas.listItem(&highlight, row, edit_action, value);
            try canvas.icon(rect(x + 8, row.y, 17, 34), if (field.file()) .file else .folder, 13, c.list.theme.iconColor(if (field.file()) .file else .folder));
            const tools: f32 = if (w > 192) 58 else 28;
            const text_box = rect(x + 32, row.y, w - tools - 36, 34);
            const columns = @import("zide_ui").columns;
            const cells = ui.index(@max(0, text_box.width) / columns.cellWidth(12));
            if (cells != 0) try canvas.clipped(text_box).code(text_box, try columns.elidePath(c.scratch, value, cells), 12, p.sub);
            if (tools > 28) try canvas.tool(rect(x + w - 56, row.y + 4, 25, 26), edit_action, .folder_open, translate(.change_path), false);
            try canvas.tool(rect(x + w - 28, row.y + 4, 25, 26), .{ .language_path = .{ .field = field, .index = i, .remove = true } }, .close, translate(.remove_path), false);
        }
        try highlight.paint();
        if (field != list[list.len - 1]) try canvas.hline(x, y + h - 2, w, p.line);
    }
}
