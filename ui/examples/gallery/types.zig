const UI = @import("zide_ui");
const ui = UI.controls;

pub const Page = enum {
    charts,
    forms,
    browser,
    performance,
    terminal,
    dialogs,
    toolbar,
    settings,
    nodes,
    colors,

    pub const Info = struct { title: []const u8, icon: ui.Icon, subtitle: []const u8 };
    pub fn info(self: Page) Info {
        return switch (self) {
            .charts => .{ .title = "数据图表", .icon = .node_graph, .subtitle = "悬停查看数值，点击图例切换系列，方向键选择数据点" },
            .forms => .{ .title = "表单与输入", .icon = .sliders, .subtitle = "编辑波形预设，实时预览参数变化" },
            .browser => .{ .title = "文件浏览器", .icon = .folder_open, .subtitle = "双击文件夹进入，双击图片预览，Esc 返回" },
            .performance => .{ .title = "性能监控", .icon = .pulse, .subtitle = "本进程的帧耗时、CPU 和内存采样" },
            .terminal => .{ .title = "终端", .icon = .terminal, .subtitle = "本地会话、文字选择与上下分屏" },
            .toolbar => .{ .title = "工具栏菜单", .icon = .tools, .subtitle = "从窗口菜单更改图表，或在组件检索中直接打开示例" },
            .settings => .{ .title = "设置面板", .icon = .settings, .subtitle = "分类链接到同一份设置列表，修改后可在对应的组件页查看效果" },
            .colors => .{ .title = "颜色选择器", .icon = .palette, .subtitle = "拖动选择颜色，用方向键微调，或输入十六进制数值并回车" },
            .nodes => .{ .title = "图节点", .icon = .branch, .subtitle = "拖动节点或背景，滚轮缩放，Home 键还原布局" },
            .dialogs => .{ .title = "弹窗与通知", .icon = .bell, .subtitle = "确认操作、路径选择与会话通知" },
        };
    }
};
pub const pages = [_]Page{ .charts, .forms, .dialogs, .browser, .performance, .terminal, .toolbar, .settings, .nodes, .colors };

pub fn pageForKey(code: u16) ?Page {
    if (code < '0' or code > '9') return null;
    const i: usize = if (code == '0') 9 else code - '1';
    return if (i < pages.len) pages[i] else null;
}

pub const Action = union(enum) {
    page: Page,
    theme: UI.Theme,
    render_style: UI.RenderStyle,
    language: UI.Language,
    variant: bool,
    chart: usize,
    menu_title: @import("toolbar.zig").Title,
    menu_option: @import("toolbar.zig").Menu.Target,
    menu_search,
    pad: @import("toolbar.zig").PadAction,
    setting: UI.components.SettingsTarget,
    shortcut: UI.KeyBinding.Action,
    option: @import("settings.zig").Option,
    node: usize,
    canvas,
    reset_nodes,
    picker: UI.ColorPicker.Part,
    preview: enum { letters, outline, tones },
    reset_picker,
    browser: UI.FileBrowser.Action,
    image_canvas,
    image_action: UI.ImageView.Action,
    close_image,
    spectrum,
    terminal: UI.Terminal.Action,
    open_root,
    refresh,
    pause,
    reset,
    confirm,
    file,
    folder,
    message,
    failure,
    history,
    clear,
    dismiss,
    block,

    pub fn renderStyle(value: UI.RenderStyle) Action {
        return .{ .render_style = value };
    }

    pub fn focusable(self: Action) bool {
        return switch (self) {
            .browser => |a| a.focusable(),
            .terminal => |a| a.focusable(),
            .setting => |target| target.focusable(),
            .block, .menu_option, .canvas, .image_canvas => false,
            else => true,
        };
    }
};
pub const Canvas = ui.Toolkit(Action).Canvas;
