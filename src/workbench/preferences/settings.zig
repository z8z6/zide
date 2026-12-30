//! Zide supplies the setting values and commands. The reusable panel handles
//! search, section links, layout and scrolling without knowing about the IDE.
const translate = @import("../../strings.zig").tr;
const std = @import("std");
const ui = @import("../interface.zig");
const UI = @import("zide_ui");
const View = @import("../editor/view.zig");
const Options = @import("../../editor/options.zig");
const Settings = @This();
const EditorSize = ui.Typography.EditorSize;
const Preferences = @import("store.zig");
const Panels = @import("../layout/panel_catalog.zig");
const Keymap = @import("../commands/keymap.zig");
const rect = ui.rect;
const Key = union(enum) {
    theme,
    render_style,
    light_mode,
    language,
    ui_font,
    ui_size,
    toolbar_search,
    size,
    editor_font,
    minimap,
    focus,
    save_mode,
    delay,
    remote_save,
    parameter_hints,
    type_hints,
    zig_notes,
    ignore_case,
    line_blame,
    wrap,
    wrap_column,
    tab_rows,
    animation,
    sound,
    servers,
    proxies,
    cache,
    code_colors,
    language_paths,
    format_settings,
    data_path,
    bar: ui.Status.Edge,
    placement: ui.Dock.Item,
    shortcut: usize,
    save,
};
pub const Panel = UI.SettingsPanel(Key);
const bar_index = 5;
const assignments = blk: {
    var list: [Panels.definitions.len]Panel.Entry = undefined;
    for (Panels.definitions, &list) |def, *entry| {
        entry.* = .{
            .id = .{ .placement = def.item },
            .title = @import("../../strings.zig").catalog.get(.zh, def.label),
            .width = 238,
            .icon = def.icon,
            .description = @import("../../strings.zig").catalog.get(.zh, def.description),
            .keywords = "固定 状态栏 位置 status pin",
        };
    }
    break :blk list;
};
const shortcuts = blk: {
    var list: [Keymap.entries.len]Panel.Entry = undefined;
    for (&list, Keymap.entries, 0..) |*row, entry, i| {
        row.* = .{
            .id = .{ .shortcut = i },
            .title = switch (entry.item.cmd) {
                .sidebar => "切换文件浏览器",
                .panel => "切换输出面板",
                else => entry.item.name,
            },
            .icon = entry.item.icon,
            .keywords = @tagName(entry.item.cmd),
            .width = 254,
        };
    }
    break :blk list;
};
pub const sections = [_]Panel.Section{
    .{ .title = "外观", .icon = .palette, .items = &.{
        .{ .id = .theme, .title = "界面主题", .description = "设置工作台和浮动窗口的配色", .keywords = "theme dark light 深色 浅色", .width = 200 },
        .{ .id = .render_style, .title = "渲染风格", .description = "切换栏与控件的材质，保留当前明暗配色", .keywords = "style finish theme mica matte minimal flat texture 云母 磨砂 极简 拟物 扁平 主题", .width = 254 },
        .{ .id = .light_mode, .title = "磨砂光照", .description = "焦点随动会照亮当前面板的标签栏", .keywords = "light lighting motion matte focus follow 光源 反光 高光 柔光 光照 动态 焦点 随动", .width = 304 },
        .{ .id = .language, .title = "界面语言", .description = "立即应用到所有工作层、窗口和对话框", .keywords = "language locale 中文 简体中文 英文 English", .width = 200 },
        .{ .id = .ui_font, .title = "界面字体", .description = "用于菜单、标签、面板与对话框", .keywords = "UI font family 微软雅黑 黑体 segoe simhei", .width = 200 },
        .{ .id = .ui_size, .title = "界面字号", .description = "同步缩放控件和间距，默认 11 px", .keywords = "UI 字体 font size 密度 compact zoom", .width = 200 },
        .{ .id = .toolbar_search, .title = "菜单搜索框", .description = "自动模式只在较长的工具栏菜单中显示", .keywords = "toolbar menu search", .width = 198 },
    } },
    .{ .title = "文本编辑器", .icon = .code, .items = &.{
        .{ .id = .editor_font, .title = "编辑器字体", .description = "代码使用等宽字体，中文自动回退", .keywords = "code editor font family 代码字体 Cascadia Mono Consolas Courier New", .width = 200 },
        .{ .id = .size, .title = "代码字号", .description = "在编辑器内按住 Ctrl 滚动滚轮，点击数值重置", .keywords = "font size 字体 Ctrl + 滚轮 wheel", .width = 234 },
        .{ .id = .code_colors, .title = "代码配色", .description = "按语言设置语法高亮颜色、粗体和斜体", .keywords = "syntax colors highlight font style bold italic Rider 字形 字体 加粗 粗体 斜体", .width = 124 },
        .{ .id = .format_settings, .title = "格式化与缩进", .description = "默认缩进 2 个空格，可按语言覆盖格式化器和选项", .keywords = "formatter formatting indent tab spaces 缩进 空格 制表符 全局 格式化", .width = 124 },
        .{ .id = .language_paths, .title = "语言配置", .description = "配置工具链、语言服务、标准库和系统头文件", .keywords = "编译器 解释器 依赖库 路径 toolchain compiler interpreter sdk lsp paths standard library include Zig ZON C C++ Java Python JDK Go Rust C# TypeScript JavaScript Node Gradle Maven TOML JSON HTML CSS Markdown md CMake XML YML YAML ASM Assembly", .width = 124 },
        .{ .id = .minimap, .title = "代码缩略图", .description = "在编辑器右侧显示文档概览", .keywords = "minimap 小地图", .width = 46 },
        .{ .id = .focus, .title = "专注模式", .description = "最大化或还原当前文档所在的面板组", .keywords = "focus zoom", .width = 46 },
        .{ .id = .save_mode, .title = "自动保存", .description = "停止输入一段时间后，或离开文档时保存已有文件", .keywords = "auto save autosave delay focus 失焦 延迟", .width = 246 },
        .{ .id = .delay, .title = "自动保存延迟", .description = "仅在延迟模式生效，每次修改重新计时", .keywords = "auto save autosave delay", .width = 200 },
        .{ .id = .remote_save, .title = "远程自动保存", .description = "启用自动保存时也写入通过 SSH / WSL 打开的文件", .keywords = "remote auto save autosave ssh", .width = 46 },
        .{ .id = .parameter_hints, .title = "内联显示形参名", .description = "在函数调用的实参前显示语言服务提供的形参名称", .keywords = "inlay hints parameter names arguments LSP 函数调用 参数名称 形参名 内联提示", .width = 46 },
        .{ .id = .type_hints, .title = "内联显示推断类型", .description = "在代码中显示语言服务推断的类型，不修改源码", .keywords = "inlay hints inferred type hints LSP 类型推断 推断的类型 变量 返回值 自动类型 内联提示", .width = 46 },
        .{ .id = .zig_notes, .title = @import("../../strings.zig").catalog.get(.zh, .zig_notes), .description = @import("../../strings.zig").catalog.get(.zh, .zig_notes_help), .keywords = "Zig comptime runtime type value inline 编译期 运行期 类型 值 背景 底纹", .width = 46 },
        .{ .id = .ignore_case, .title = "搜索不区分大小写", .description = "同时应用于文件内查找、全局搜索和代码补全", .keywords = "search match case insensitive ignore case filter find completion 提示 搜索 查找 大小写 代码补全", .width = 46 },
        .{ .id = .line_blame, .title = "当前行 Git 信息", .description = "在当前行末尾显示最后修改这行的作者和提交哈希", .keywords = "git blame current line author commit hash 行尾 行末 提交 作者 哈希 责任人", .width = 46 },
        .{ .id = .wrap, .title = "代码自动折行", .description = "长行按可用宽度或指定列数显示，不改动文件", .keywords = "word wrap soft wrap 换行 自动换行", .width = 246 },
        .{ .id = .wrap_column, .title = "折行列数", .description = "指定列模式下的上限，窗口更窄时按窗口折行", .keywords = "word wrap column 换行", .width = 200 },
        .{ .id = .tab_rows, .title = "多行标签页", .description = "顶部标签页按需换行，选择最多显示的行数", .keywords = "multi row tabs wrap 页签 标签栏", .width = 246 },
    } },
    .{ .title = "交互", .icon = .sliders_h, .items = &.{
        .{ .id = .animation, .title = "光标与界面动效", .description = "平滑移动光标，播放控件过渡动画", .keywords = "motion animation", .width = 46 },
        .{ .id = .sound, .title = "操作音效", .description = "在切换、确认和提示时播放声音", .keywords = "sound audio 静音", .width = 46 },
    } },
    .{ .title = "远程开发", .icon = .server, .items = &.{
        .{ .id = .servers, .title = "远程连接", .description = "管理 SSH / WSL 主机和远程工作区", .keywords = "remote ssh wsl", .width = 124 },
        .{ .id = .proxies, .title = "代理", .description = "管理代理服务器和默认连接方式", .keywords = "proxy socks http", .width = 124 },
    } },
    .{ .title = "数据与缓存", .icon = .database, .items = &.{
        .{ .id = .cache, .title = "缓存占用", .description = "查看应用数据和项目缓存的磁盘占用", .keywords = "cache storage", .width = 124 },
        .{ .id = .data_path, .title = "数据目录", .description = "选择存放配置、日志和恢复文件的位置", .keywords = "data path config logs temp recovery", .width = 124 },
    } },
    .{ .title = "状态栏", .icon = .layout, .items = &.{
        .{ .id = .{ .bar = .bottom }, .title = "底部状态栏", .description = "显示固定组件、视图、文档信息和通知", .keywords = "status bottom", .width = 46 },
        .{ .id = .{ .bar = .left }, .title = "左侧状态栏", .description = "在工作区左侧纵向排列组件", .keywords = "status left", .width = 46 },
        .{ .id = .{ .bar = .right }, .title = "右侧状态栏", .description = "在工作区右侧纵向排列组件", .keywords = "status right", .width = 46 },
        .{ .id = .save, .title = "保存布局", .description = "每个视图都有独立的状态栏和面板布局", .keywords = "status layout", .width = 124 },
    } },
    .{ .title = "固定组件", .icon = .pin, .items = &assignments },
    .{ .title = "快捷键", .icon = .command, .items = &shortcuts },
};
pub const shortcuts_index = sections.len - 1;
pub const entry_count = blk: {
    var n: usize = 0;
    for (sections) |section| n += section.items.len;
    break :blk n;
};

panel: Panel = .{},
selector: @import("selector.zig") = .{},
recorder: UI.KeyBinding = .{},
binding: usize = 0,
conflict: ?usize = null,
bars: [3]UI.components.Toggle = @splat(.{}),
switches: [4]UI.components.Toggle = @splat(.{}),
remote_save_switch: UI.components.Toggle = .{},
parameter_switch: UI.components.Toggle = .{},
type_switch: UI.components.Toggle = .{},
zig_switch: UI.components.Toggle = .{},
case_switch: UI.components.Toggle = .{},
blame_switch: UI.components.Toggle = .{},
font_slider: UI.Fader = .{ .min = EditorSize.min, .max = EditorSize.max, .step = 1, .value = EditorSize.initial },
font_track: ui.Rect = .{},
font_origin: ?f32 = null,

pub fn showBars(self: *Settings) void {
    _ = self.panel.clear();
    self.panel.jump(bar_index);
}

pub fn map(hit: Panel.Hit) ui.Action {
    return .{ .setting = hit };
}

pub fn editShortcut(self: *Settings, app: anytype, i: usize, op: UI.KeyBinding.Action) !void {
    self.binding = i;
    self.conflict = null;
    self.panel.searching = false;
    self.panel.keepVisible(.{ .shortcut = i });
    app.controls.keyboard = .{ .shortcut = .{ .index = i, .op = .record } };
    app.shift_tap.cancel();
    switch (op) {
        .record => self.recorder.begin(),
        .clear => try self.commitShortcut(app, .{}),
        .reset => try self.commitShortcut(app, Keymap.entries[i].default),
    }
}

pub fn commitShortcut(self: *Settings, app: anytype, chord: Keymap.Chord) !void {
    const i = self.binding;
    self.recorder.cancel();
    if (!Keymap.allowed(chord)) {
        app.tellText(true, UI.i18n.shared.message(.unavailable_try_another_key));
        return self.recorder.reject(.reserved);
    }
    self.conflict = app.keymap.conflict(i, chord);
    if (self.conflict) |other| {
        const action = UI.i18n.caption(shortcuts[other].title);
        const fmt = comptime UI.i18n.shared.message(.in_use_by);
        var buffers = std.EnumArray(UI.Language, [256]u8).initUndefined();
        var notice = UI.i18n.Message.initUndefined();
        inline for (UI.i18n.languages) |lang| {
            const name = action.get(lang);
            notice.set(lang, std.fmt.bufPrint(buffers.getPtr(lang), fmt.get(lang), .{name}) catch name);
        }
        app.tellText(true, notice);
        return self.recorder.reject(.conflict);
    }
    var next = app.keymap;
    next.values[i] = chord;
    try Preferences.commit(app, .shortcuts, next);
    if (chord.key == 0) app.tell(false, "快捷键已清除", .{}) else app.tell(false, "快捷键已更新", .{});
}

pub fn paint(self: *Settings, c: ui.Canvas, b: ui.Rect, layer: anytype, app: anytype) !void {
    if (c.interactive) self.selector.anchor = .{};
    var groups = sections;
    if (self.panel.search.value().len != 0) {
        const rows = try c.scratch.dupe(Panel.Entry, &shortcuts);
        for (rows, app.keymap.values) |*row, chord| {
            var buf: Keymap.Chord.Buffer = undefined;
            var compact: Keymap.Chord.Buffer = undefined;
            const label = chord.caption(&buf);
            row.keywords = try c.format("{s} {s} {s}", .{ row.keywords, label, UI.KeyBinding.compact(label, &compact) });
        }
        groups[shortcuts_index].items = rows;
    }
    const slots = try self.panel.paint(c, b, &groups, map);
    const area = c.clipped(self.panel.viewport);
    const view = &layer.view;
    const options = app.editor_options;
    const dock = &layer.frame.dock;
    const values = [_]bool{ view.minimap, dock.zoom != null and dock.zoom == dock.find(.doc(layer.ws.active)), !view.reduced, app.sound.enabled };
    for (slots) |slot| {
        const r = slot.control;
        switch (slot.id) {
            .theme => try area.segments(r, &.{
                .{ .action = .cmd(.theme_dark), .label = translate(.dark), .icon = .moon, .tip = translate(.switch_to_dark_theme) },
                .{ .action = .cmd(.theme_light), .label = translate(.light), .icon = .sun, .tip = translate(.switch_to_light_theme) },
            }, @intFromBool(c.list.theme == .light)),
            .render_style => try area.renderStylePicker(r, ui.Action.renderStyle),
            .light_mode => try area.segments(r, &.{
                .{ .action = .{ .light_mode = .off }, .label = translate(.off) },
                .{ .action = .{ .light_mode = .fixed }, .label = translate(.fixed_light) },
                .{ .action = .{ .light_mode = .dynamic }, .label = translate(.dynamic) },
                .{ .action = .{ .light_mode = .focus }, .label = translate(.follow_focus) },
            }, @backingInt(app.light_mode)),
            .language => try area.segments(r, &.{
                .{ .action = .cmd(.language_zh), .label = "简体中文" },
                .{ .action = .cmd(.language_en), .label = "English" },
            }, @intFromBool(UI.i18n.language() == .en)),
            .ui_font => try self.selector.paint(area, r, app, .ui_font),
            .ui_size => try self.selector.paint(area, r, app, .ui_size),
            .editor_font => try self.selector.paint(area, r, app, .editor_font),
            .toolbar_search => try area.segments(r, &.{
                .{ .action = .cmd(.menu_search_auto), .label = translate(.auto) },
                .{ .action = .cmd(.menu_search_on), .label = translate(.show) },
                .{ .action = .cmd(.menu_search_off), .label = translate(.hide) },
            }, @backingInt(app.menu_search)),
            .shortcut => |i| {
                // The recording stays live after a rejected chord. The
                // notification window already explained the rejection.
                var field = if (i == self.binding) self.recorder else UI.KeyBinding{};
                field.issue = null;
                try field.paint(area, r, app.keymap.values[i], Keymap.entries[i].default, null, .{
                    .record = .{ .shortcut = .{ .index = i, .op = .record } },
                    .clear = .{ .shortcut = .{ .index = i, .op = .clear } },
                    .reset = .{ .shortcut = .{ .index = i, .op = .reset } },
                });
            },
            .size => try self.fontRow(area, r, view),
            .save_mode => try area.segments(r, &.{
                .{ .action = .{ .editor_option = .{ .save = .off } }, .label = translate(.off) },
                .{ .action = .{ .editor_option = .{ .save = .after_delay } }, .label = translate(.delay) },
                .{ .action = .{ .editor_option = .{ .save = .focus_lost } }, .label = translate(.focus_loss) },
            }, @backingInt(options.auto_save)),
            .remote_save => {
                self.remote_save_switch.checked = options.remote_save;
                try area.toggle(r, .{ .editor_option = .remote }, &self.remote_save_switch);
            },
            .delay => try self.selector.paint(area, r, app, .delay),
            .parameter_hints => {
                self.parameter_switch.checked = options.parameter_hints;
                try area.toggle(r, .{ .editor_option = .parameter_hints }, &self.parameter_switch);
            },
            .type_hints => {
                self.type_switch.checked = options.type_hints;
                try area.toggle(r, .{ .editor_option = .type_hints }, &self.type_switch);
            },
            .zig_notes => {
                self.zig_switch.checked = options.zig_notes;
                try area.toggle(r, .{ .editor_option = .zig_notes }, &self.zig_switch);
            },
            .ignore_case => {
                self.case_switch.checked = options.ignore_case;
                try area.toggle(r, .{ .editor_option = .ignore_case }, &self.case_switch);
            },
            .line_blame => {
                self.blame_switch.checked = options.line_blame;
                try area.toggle(r, .{ .editor_option = .line_blame }, &self.blame_switch);
            },
            .wrap => try area.segments(r, &.{
                .{ .action = .{ .editor_option = .{ .wrap = .off } }, .label = translate(.off) },
                .{ .action = .{ .editor_option = .{ .wrap = .viewport } }, .label = translate(.window) },
                .{ .action = .{ .editor_option = .{ .wrap = .column } }, .label = translate(.column) },
            }, @backingInt(options.wrap)),
            .wrap_column => try self.selector.paint(area, r, app, .wrap_column),
            .tab_rows => {
                var items: [Options.rows.len]ui.Canvas.Segment = undefined;
                for (&items, Options.rows) |*item, count| {
                    item.* = .{ .action = .{ .editor_option = .{ .rows = count } }, .label = if (count == 1) translate(.single) else try c.formatText(@import("../../strings.zig").catalog.message(.row_count), .{count}) };
                }
                try area.segments(r, &items, options.rowLimit() - 1);
            },
            .minimap, .focus, .animation, .sound => {
                const commands = [_]ui.Command{ .minimap, .focus, .animation, .sound };
                const i: usize = switch (slot.id) {
                    .minimap => 0,
                    .focus => 1,
                    .animation => 2,
                    .sound => 3,
                    else => unreachable,
                };
                self.switches[i].checked = values[i];
                try area.toggle(r, .cmd(commands[i]), &self.switches[i]);
            },
            .bar => |edge| {
                const toggle = &self.bars[@backingInt(edge)];
                toggle.checked = layer.frame.status.visible(edge);
                try area.toggle(r, .{ .bar_visible = edge }, toggle);
            },
            .placement => |item| {
                var choices: [4]ui.Canvas.Segment = undefined;
                for (&choices, [_][]const u8{ translate(.none), translate(.bottom), translate(.left), translate(.right) }, 0..) |*choice, label, i| {
                    choice.* = .{
                        .action = .{ .placement = .{ .item = item, .place = @fromBackingInt(@intCast(i)) } },
                        .label = label,
                    };
                }
                try area.segments(r, &choices, @backingInt(layer.frame.status.position(item)));
            },
            .save => try area.textButton(r, .cmd(.layout_save), .{ .label = translate(.save_layout), .icon = .save }),
            .servers => try area.textButton(r, .cmd(.remote_servers), .{ .label = translate(.manage_hosts), .icon = .server }),
            .proxies => try area.textButton(r, .cmd(.remote_proxies), .{ .label = translate(.manage_proxies), .icon = .branch }),
            .code_colors => try area.textButton(r, .cmd(.code_colors), .{ .label = translate(.code_colors), .icon = .palette }),
            .language_paths => try area.textButton(r, .cmd(.language_paths), .{ .label = translate(.language_settings), .icon = .code }),
            .format_settings => try area.textButton(r, .cmd(.format_settings), .{ .label = translate(.global_settings), .icon = .settings }),
            .cache => try area.textButton(r, .cmd(.cache), .{ .label = translate(.view_usage), .icon = .database }),
            .data_path => try area.textButton(r, .cmd(.cache_change), .{ .label = translate(.change_folder), .icon = .folder }),
        }
    }
}

fn fontRow(self: *Settings, c: ui.Canvas, font: ui.Rect, view: *View) !void {
    const middle = ui.cy(font);
    const end = ui.right(font);
    const buttons: f32 = if (font.width >= 180) 26 else 0;
    if (buttons > 0) {
        try c.tool(rect(font.x, middle - 12, 24, 24), .cmd(.smaller), .minimize, translate(.decrease_editor_font_size), false);
        try c.tool(rect(end - 82, middle - 12, 24, 24), .cmd(.larger), .plus, translate(.increase_editor_font_size), false);
    }
    const reserve: f32 = if (font.width >= 104) 58 else 0;
    self.font_track = rect(font.x + buttons, middle - 12, font.width - reserve - 2 * buttons, 24);
    self.font_slider.value = view.font_size;
    try c.fader(self.font_track, .font_size, self.font_slider, translate(.drag_or_use_arrow_keys_to_adjust_size));
    if (reserve == 0) return;
    const readout = rect(end - 53, middle - 12, 53, 24);
    const top = try c.buttonFace(readout, .cmd(.reset_font), translate(.reset_editor_font_size), .{ .travel = 1.6 });
    try c.center(top, try c.format("{d} px", .{ui.index(view.font_size)}), 12.4, c.colors().ink);
}

pub fn dragFont(self: *Settings, view: *View, x: f32) void {
    if (self.font_origin == null) self.font_origin = view.font_size;
    if (self.font_slider.drag(self.font_track, x)) view.font_size = self.font_slider.value;
}
pub fn cancelFont(self: *Settings, view: *View) void {
    if (self.font_origin) |original| view.font_size = original;
    self.font_origin = null;
}
