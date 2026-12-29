//! Formatter selection is global with per-field language overrides. Inputs
//! belong to the user profile and are never populated from workspace files.
const translate = @import("../../strings.zig").tr;
const sharedText = @import("zide_ui").i18n.shared.tr;
const std = @import("std");
const UI = @import("zide_ui");
const App = @import("../app.zig");
const ui = @import("../interface.zig");
const Nav = @import("language_nav.zig");
const Settings = @import("../../format/settings.zig");
const Config = Settings.Config;
const Lang = Settings.Language;
const Field = Settings.Field;
const rect = ui.rect;
const Panel = @This();

pub const Page = enum { service, toolchain, format };
pub const Action = union(enum) {
    page: Page,
    provider: Settings.Provider,
    indent: u8,
    spaces: bool,
    trim_trailing,
    final_newline,
    edit: Field,
    clear: Field,
    reset,
    input,
    commit,
};

trim: UI.components.Toggle = .{},
newline: UI.components.Toggle = .{},

fn action(op: Action) ui.Action {
    return .{ .format_setting = op };
}

fn save(app: *App, language: ?Lang, cfg: ?Config) !void {
    const dir = app.layers.storage.dir(.config) orelse return error.MissingStateDirectory;
    const a = app.allocator;
    const previous = app.formatters.get(language);
    var next = try app.formatters.changed(a, language, cfg);
    errdefer next.deinit(a);
    const current = next.get(language);
    const reflow = previous.spaces != current.spaces or previous.indent != current.indent;
    try next.write(a, app.process.io, dir);
    app.formatters.deinit(a);
    app.formatters = next;
    for (app.layers.items()) |layer| layer.cache.usage.refresh();
    if (reflow) app.applyIndentation() else app.desk.invalidate();
}

fn pick(app: *App, language: ?Lang, field: Field, cfg: Config) !void {
    var arena = std.heap.ArenaAllocator.init(app.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const ws = &app.layer.ws;
    const fallback = if (ws.remote() == null) ws.rootFor(ws.doc().path) else app.layers.storage.location.root;
    var initial = std.fs.path.dirname(cfg.get(field)) orelse fallback;
    const cwd = std.Io.Dir.cwd();
    _ = cwd.statFile(app.process.io, initial, .{}) catch {
        initial = fallback;
    };
    const picked = try @import("../picker/model.zig").pick(app, a, .{ .mode = .language_file, .initial = initial }) orelse return;
    const path = try cwd.realPathFileAlloc(app.process.io, picked[0], a);
    if ((try cwd.statFile(app.process.io, path, .{})).kind != .file) return error.InvalidFormatterPath;
    var next = cfg;
    next.set(field, path);
    try save(app, language, next);
}

pub fn activate(app: *App, op: Action) !void {
    const panel = &app.layer.language_panel;
    const lang = panel.lang;
    var cfg = app.formatters.get(lang);
    switch (op) {
        .page => |value| {
            panel.show(value);
            return;
        },
        .provider => |provider| cfg.provider = provider,
        .indent => |size| cfg.indent = size,
        .spaces => |spaces| cfg.spaces = spaces,
        .trim_trailing => cfg.trim_trailing = !cfg.trim_trailing,
        .final_newline => cfg.final_newline = !cfg.final_newline,
        .reset => return save(app, lang, null),
        .clear => |field| cfg.set(field, ""),
        .edit => |field| switch (field) {
            .executable, .config_file => return pick(app, lang, field, cfg),
            .lsp_options, .arguments => {
                const prompt = &app.overlay.format_prompt;
                try prompt.field.set(app.allocator, cfg.get(field));
                prompt.language = lang;
                prompt.key = field;
                app.openOverlay(.format_input, ui.none);
                return;
            },
        },
        .input => return,
        .commit => {
            if (app.overlay.mode != .format_input) return;
            const prompt = &app.overlay.format_prompt;
            var updated = app.formatters.get(prompt.language);
            updated.set(prompt.key, prompt.field.value());
            try save(app, prompt.language, updated);
            app.overlay.close();
            return;
        },
    }
    try save(app, lang, cfg);
}

fn name(key: Field) []const u8 {
    return switch (key) {
        .executable => "格式化程序",
        .arguments => "命令行参数",
        .config_file => "配置文件",
        .lsp_options => "语言服务格式化选项",
    };
}

pub const Prompt = struct {
    language: ?Lang = null,
    key: Field = .arguments,
    field: UI.components.TextField = .{ .max_bytes = 16384 },
    box: ui.Rect = .{},

    pub fn place(self: *Prompt, p: ui.Point, extend: bool) void {
        self.field.place(p.x - self.box.x, extend);
    }

    pub fn paint(self: *Prompt, c: ui.Canvas) !ui.Rect {
        const p = c.colors();
        const b = ui.mid(c.clip, @min(690, c.clip.width - 24), 155);
        try c.popup(b);
        _ = try c.hit(b, .block, "");
        const x = b.x + 16;
        const w = b.width - 32;
        try c.strong(rect(x, b.y + 8, w, 24), try c.format("{s}   ·   {s}", .{ if (self.language == null) translate(.global) else Nav.title(self.language), c.tr(name(self.key)) }), 13, p.ink);
        const options = self.key == .lsp_options;
        self.field.placeholder = if (options) "{\"printWidth\": 100}" else "--style=file:{config} --assume-filename={file}";
        const r = rect(x, b.y + 38, w, 33);
        if (c.interactive) self.box = r;
        _ = try c.hit(r, action(.input), "");
        try self.field.paint(c, r, .{ .focused = true });
        if (options) {
            try c.label(rect(x, b.y + 75, w, 23), translate(.use_one_line_of_json_with_boolean_integer), 11.8, p.sub);
        } else {
            try c.code(rect(x, b.y + 75, w, 23), "{file}   {filename}   {root}   {config}   {indent}   {language}", 11.6, p.sub);
        }
        try c.hline(x, b.y + 102, w, p.line);
        const width = @min((w - 8) / 2, 82);
        if (w > 380) try c.label(rect(x, b.y + 113, w - 185, 26), translate(.enter_confirm_esc_cancel), 11.5, p.muted);
        try c.textButton(rect(x + w - width * 2 - 8, b.y + 113, width, 27), .cmd(.dismiss), .{ .label = sharedText(.cancel) });
        try c.textButton(rect(x + w - width, b.y + 113, width, 27), action(.commit), .{ .label = sharedText(.ok) });
        return b;
    }
};

fn description(cfg: Config, language: ?Lang) []const u8 {
    if (cfg.provider == .auto and language == null) return "自动为每种语言选择格式化器";
    const lang = language orelse .plain;
    return switch (cfg.resolved(lang)) {
        .auto => unreachable,
        .lsp => "使用语言服务，缩进也可能受工具或项目规则影响",
        .off => "仅关闭格式化命令，输入时仍应用缩进设置",
        .external => "从标准输入读取文本，将格式化结果写到标准输出",
        .builtin => switch (lang) {
            .zig, .zon => "使用 Zig 语法树，按指定宽度缩进",
            .json, .zss => "内置格式化器保留注释和字符串内容",
            .csv => "保留单元格空白，仅处理文件末尾换行",
            else => "此语言的内置格式化仅处理行尾空白和文件末尾换行",
        },
    };
}

fn fieldRow(c: ui.Canvas, box: ui.Rect, cfg: Config, key: Field) !void {
    const p = c.colors();
    const value = cfg.get(key);
    const file = key == .executable or key == .config_file;
    const empty = value.len == 0;
    const tip = if (empty) translate(if (file) .select else .edit) else value;
    try c.label(rect(box.x, box.y, box.width, 24), c.tr(name(key)), 12.5, p.sub);
    const r = rect(box.x, box.y + 26, box.width, 31);
    try c.fieldSurface(r, .{}, 5, p.field);
    const edit = action(.{ .edit = key });
    const end = ui.right(r);
    const tools: f32 = if (empty) 30 else 58;
    const text_box = rect(r.x + 9, r.y, r.width - tools - 14, r.height);
    _ = try c.button(rect(r.x, r.y, r.width - tools, r.height), edit, tip);
    const columns = UI.columns;
    const chars = ui.index(@max(0, text_box.width) / columns.cellWidth(12));
    if (!text_box.empty()) {
        if (empty) {
            const placeholder = switch (key) {
                .executable => "选择本机 .exe 文件",
                .config_file => "可选，在参数中使用 {config}",
                .lsp_options => "使用默认选项",
                .arguments => "可选，点击编辑参数",
            };
            try c.label(text_box, c.tr(placeholder), 12, p.muted);
        } else try c.clipped(text_box).code(text_box, if (file and chars > 1) try columns.elidePath(c.scratch, value, chars) else value, 12, p.ink);
    }
    try c.tool(rect(end - tools, r.y + 2, 26, 27), edit, if (file) .folder_open else .rename, translate(if (file) .change_path else .edit), false);
    if (!empty) try c.tool(rect(end - 29, r.y + 2, 26, 27), action(.{ .clear = key }), .close, translate(.clear), false);
}

fn choiceRow(c: ui.Canvas, x: f32, y: f32, w: f32, label: []const u8, preferred: f32, stacked: bool) !ui.Rect {
    const width = if (stacked) w else @min(w - 112, preferred);
    try c.label(rect(x, y, if (stacked) w else w - width - 10, 26), c.tr(label), 13, c.colors().ink);
    return rect(x + w - width, y + if (stacked) @as(f32, 27) else 0, width, 27);
}

pub fn paint(self: *Panel, c: ui.Canvas, view: ui.Rect, scroll: *Nav.Scroll, settings: *const Settings, lang: ?Lang) !void {
    const cfg = settings.get(lang);
    const p = c.colors();
    const margin = std.math.clamp(view.width * 0.032, 12, 24);
    const x = view.x + margin;
    const w = view.width - 2 * margin;
    const effective = cfg.resolved(lang orelse .plain);
    const keys: []const Field = if (effective == .external) &.{ .executable, .arguments, .config_file } else if (effective == .lsp or (cfg.provider == .auto and lang == null)) &.{.lsp_options} else &.{};
    const stacked = w < 386;
    const row: f32 = if (stacked) 66 else 41;
    const method_stacked = w < 498;
    const method_height: f32 = if (method_stacked) 60 else 33;
    const height = 18 + row * 2 + 14 + method_height + 31 + ui.f(keys.len) * 68 + 20 + 84 + 45;
    var y = try scroll.begin(c, .{ .pref_scroll = .paths }, view, height) + 13;
    const area = c.clipped(view);
    const width = try choiceRow(area, x, y, w, "缩进宽度", 274, stacked);
    if (w >= 195) {
        var items: [8]ui.Canvas.Segment = undefined;
        for (&items, 1..) |*item, i| item.* = .{ .action = action(.{ .indent = @intCast(i) }), .label = try c.format("{d}", .{i}) };
        try area.segments(width, &items, cfg.indent - 1);
    } else {
        const button = @min(26, width.width / 3);
        if (cfg.indent > 1) try area.tool(rect(x, width.y, button, 26), action(.{ .indent = cfg.indent - 1 }), .left, translate(.decrease_indentation), false);
        try area.center(width, try c.format("{d}", .{cfg.indent}), 13, p.ink);
        if (cfg.indent < 8) try area.tool(rect(ui.right(width) - button, width.y, button, 26), action(.{ .indent = cfg.indent + 1 }), .right, translate(.increase_indentation), false);
    }
    y += row;
    const indent = try choiceRow(area, x, y, w, "缩进方式", 205, stacked);
    try area.segments(indent, &.{
        .{ .action = action(.{ .spaces = true }), .label = translate(.spaces) },
        .{ .action = action(.{ .spaces = false }), .label = translate(.tab_characters) },
    }, @intFromBool(!cfg.spaces));
    y += row;
    try area.hline(x, y, w, p.line);
    y += 13;
    const provider = try choiceRow(area, x, y, w, "格式化器", 370, method_stacked);
    const labels = [_][]const u8{ "自动", "内置", "LSP", "外部", "关闭" };
    var methods: [labels.len]ui.Canvas.Segment = undefined;
    for (&methods, labels, std.meta.tags(Settings.Provider)) |*item, label, value| {
        item.* = .{ .action = action(.{ .provider = value }), .label = c.tr(label), .tip = c.tr(label) };
    }
    try area.segments(provider, &methods, @backingInt(cfg.provider));
    y += method_height;
    const note = c.tr(description(cfg, lang));
    try area.label(rect(x, y, w, 21), note, 11.8, p.muted);
    y += 29;
    for (keys) |key| {
        try fieldRow(area, rect(x, y, w, 61), cfg, key);
        y += 68;
    }
    try area.hline(x, y + 4, w, p.line);
    y += 14;
    self.trim.checked = cfg.trim_trailing;
    self.newline.checked = cfg.final_newline;
    try area.label(rect(x, y, w - 50, 30), translate(.trim_trailing_whitespace), 13, p.ink);
    try area.toggle(rect(x + w - 43, y + 2, 43, 26), action(.trim_trailing), &self.trim);
    y += 38;
    try area.label(rect(x, y, w - 50, 30), translate(.insert_final_newline), 13, p.ink);
    try area.toggle(rect(x + w - 43, y + 2, 43, 26), action(.final_newline), &self.newline);
    y += 45;
    const reset_width = @min(w, 142);
    try area.textButton(rect(x + w - reset_width, y, reset_width, 27), action(.reset), .{ .label = translate(if (lang == null) .reset else .use_global_settings), .icon = .undo });
    if (lang != null and w > reset_width + 110) try area.label(rect(x, y, w - reset_width - 8, 27), translate(if (settings.customized(lang.?)) .customized else .using_global_settings), 12, p.sub);
}
