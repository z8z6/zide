//! Values here belong to the gallery. The component itself has no knowledge
//! of the example's theme, other pages, save policy or action enum.
const translate = @import("strings.zig").tr;
const UI = @import("zide_ui");
const types = @import("types.zig");
const ui = UI.controls;
const Bar = UI.StatusBar;
const Demo = @This();
pub const Option = enum { theme, render_style, language, bottom, side, shortcut, variant, search, dots, legend, grid, animate, guides, node_grid };
const Panel = UI.SettingsPanel(Option);
const sections = [_]Panel.Section{
    .{ .title = "外观", .icon = .palette, .items = &.{
        .{ .id = .theme, .title = "界面主题", .description = "同步切换所有示例页的配色", .keywords = "theme dark light 深色 浅色", .width = 184 },
        .{ .id = .render_style, .title = "渲染风格", .description = "切换栏与控件的材质，保留当前明暗配色", .keywords = "style mica matte minimal 云母 磨砂 极简", .width = 254 },
        .{ .id = .language, .title = "界面语言", .description = "所有示例共用一种语言", .keywords = "language 中文 English", .width = 184 },
        .{ .id = .shortcut, .title = "切换主题的快捷键", .description = "在此页面按下绑定的组合键试用", .icon = .command, .keywords = "shortcut key hotkey", .width = 254 },
        .{ .id = .bottom, .title = "底部状态栏", .description = "在本页底部显示组件入口和实时性能", .width = 46 },
        .{ .id = .side, .title = "侧边状态栏", .description = "将快捷入口与性能读数切换为右侧图标", .width = 46 },
    } },
    .{ .title = "数据图表", .icon = .node_graph, .items = &.{
        .{ .id = .variant, .title = "图表样式", .description = "控制图表页的六个示例", .width = 184 },
    } },
    .{ .title = "工具栏菜单", .icon = .tools, .items = &.{
        .{ .id = .search, .title = "菜单搜索框", .description = "在分组菜单顶部显示搜索输入框", .keywords = "search", .width = 46 },
        .{ .id = .grid, .title = "参考网格", .description = "显示工具栏示例的图表辅助线", .width = 46 },
        .{ .id = .dots, .title = "数据点", .description = "在曲线上显示采样点", .width = 46 },
        .{ .id = .legend, .title = "图例", .description = "显示预览图的数据系列名称", .width = 46 },
    } },
    .{ .title = "表单与输入", .icon = .sliders, .items = &.{
        .{ .id = .animate, .title = "动态预览", .description = "循环播放表单中的波形", .width = 46 },
        .{ .id = .guides, .title = "辅助线", .description = "显示波形参考网格", .width = 46 },
    } },
    .{ .title = "图节点", .icon = .branch, .items = &.{
        .{ .id = .node_grid, .title = "画布网格", .description = "显示随节点缩放和移动的网格", .width = 46 },
    } },
};

pub const default_chord = UI.KeyBinding.Chord{ .key = 0x77 }; // F8
panel: Panel = .{},
binding: UI.KeyBinding.Chord = default_chord,
recorder: UI.KeyBinding = .{},
bottom: bool = true,
side: bool = false,
switches: [@typeInfo(Option).@"enum".field_names.len]UI.components.Toggle = @splat(.{}),

pub fn map(target: Panel.Hit) types.Action {
    return .{ .setting = target };
}
pub fn value(self: *Demo, app: anytype, option: Option) *bool {
    const fields = &app.fields;
    const preview = &app.toolbar.preview;
    return switch (option) {
        .bottom => &self.bottom,
        .side => &self.side,
        .search => &app.toolbar.search_toggle.checked,
        .grid => &preview.grid,
        .dots => &preview.dots,
        .legend => &preview.legend,
        .animate => &fields.form.control(fields.animate).toggle.checked,
        .guides => &fields.form.control(fields.grid).checkbox.checked,
        .node_grid => &app.nodes.grid,
        .variant, .theme, .render_style, .language, .shortcut => unreachable,
    };
}

fn shortcuts(bar: *Bar, c: types.Canvas) !void {
    for ([_]types.Page{ .charts, .forms, .browser, .terminal, .nodes }) |page| {
        const info = page.info();
        try bar.put(c, .start, .{ .icon = info.icon, .tip = c.tr(info.title) }, .{ .page = page });
    }
}

pub fn paint(self: *Demo, app: anytype, canvas: types.Canvas, bounds: ui.Rect) !void {
    const c = canvas.clipped(bounds);
    var b = bounds;
    const show_side = self.side and b.width > 245;
    const live = try (Bar.Item{ .tip = translate(.performance) }).forComponent(c, &app.tools.monitor);
    if (self.bottom and b.height > 160) {
        const footer = ui.rect(b.x, ui.bottom(b) - 32, b.width, 32);
        try c.toolbarSurface(footer, 5);
        var bar = Bar.init(footer);
        if (!show_side) {
            try bar.put(c, .end, live, .{ .page = .performance });
            try shortcuts(&bar, c);
        } else {
            try bar.put(c, .start, .{ .label = translate(.settings) }, null);
            try bar.put(c, .end, .{ .label = translate(.performance_is_on_the_right) }, null);
        }
        b.height -= 38;
    }
    if (show_side) {
        const side = ui.rect(ui.right(b) - 40, b.y, 40, b.height);
        try c.toolbarSurface(side, 5);
        var bar = Bar.vertical(side);
        try bar.put(c, .end, live, .{ .page = .performance });
        try shortcuts(&bar, c);
        b.width -= 46;
    }
    try ui.Surface.frameStyle(c, b, c.style(.picker), 6);
    const slots = try self.panel.paint(c, b.inset(1), &sections, map);
    const area = c.clipped(self.panel.viewport);
    for (slots) |slot| switch (slot.id) {
        .theme => try area.segments(slot.control, &.{
            .{ .action = .{ .theme = .dark }, .icon = .moon, .label = translate(.dark) },
            .{ .action = .{ .theme = .light }, .icon = .sun, .label = translate(.light) },
        }, @intFromBool(c.list.theme == .light)),
        .render_style => try area.renderStylePicker(slot.control, types.Action.renderStyle),
        .language => try area.segments(slot.control, &.{
            .{ .action = .{ .language = .zh }, .label = "简体中文" },
            .{ .action = .{ .language = .en }, .label = "English" },
        }, @intFromBool(UI.i18n.language() == .en)),
        .shortcut => try self.recorder.paint(area, slot.control, self.binding, default_chord, null, .{
            .record = .{ .shortcut = .record },
            .clear = .{ .shortcut = .clear },
            .reset = .{ .shortcut = .reset },
        }),
        .variant => try area.segments(slot.control, &.{
            .{ .action = .{ .variant = false }, .label = translate(.standard) },
            .{ .action = .{ .variant = true }, .label = translate(.combined) },
        }, @intFromBool(app.charts.variant)),
        else => {
            const toggle = &self.switches[@backingInt(slot.id)];
            toggle.checked = self.value(app, slot.id).*;
            try area.toggle(slot.control, .{ .option = slot.id }, toggle);
        },
    };
}
