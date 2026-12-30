//! Editor commands and live check marks for the reusable UI toolbar menu.
const std = @import("std");
const ui = @import("../interface.zig");
const Panels = @import("../layout/panel_catalog.zig");
const Command = ui.Command;
const Menu = ui.ToolbarMenu;
const Frame = @import("../layout/frame.zig");
const View = @import("../editor/view.zig");
pub const Item = Menu.Item;

// A menu may change a panel's caption or grouping. The action, icon and
// default shortcut always come from the same catalog as the status bars.
fn panelItem(comptime it: Panels.Item, options: struct {
    name: ?[]const u8 = null,
    group: []const u8 = "",
    toggle: bool = false,
}) Item {
    const def = it.definition();
    return .{
        .name = options.name orelse @import("../../strings.zig").catalog.get(.zh, def.label),
        .group = options.group,
        .icon = def.icon,
        .cmd = if (options.toggle) def.toggle.?.command else def.command,
        .shortcut = if (options.toggle) def.toggle.?.shortcut else def.shortcut,
    };
}

const Mode = @import("../overlay.zig").Mode;
const Title = struct { mode: Mode, item: Item, search: bool = false, width: f32 = 308 };

// The full title bar and its compact menu open the same children.
const titles = [_]Title{
    .{ .mode = .file, .item = .{ .cmd = .file_menu, .icon = .file, .name = "文件", .children = &file_items }, .search = true, .width = 341 },
    .{ .mode = .edit, .item = .{ .cmd = .edit_menu, .icon = .code, .name = "编辑", .children = &edit_options } },
    .{ .mode = .panel, .item = .{ .cmd = .panel_menu, .icon = .panel, .name = "窗口", .children = &window_options }, .search = true },
    .{ .mode = .view, .item = .{ .cmd = .view_menu, .icon = .eye, .name = "视图", .children = &view_options }, .search = true },
    .{ .mode = .layout, .item = .{ .cmd = .layout_menu, .icon = .layout, .name = "布局", .children = &layout_items }, .search = true },
    .{ .mode = .build, .item = .{ .cmd = .build_menu, .icon = .hammer, .name = "构建", .children = &build_items } },
};
pub const title_items = blk: {
    var items: [titles.len]Item = undefined;
    for (titles, 0..) |entry, i| {
        for (titles[0..i]) |other| {
            if (other.item.cmd == entry.item.cmd or other.mode == entry.mode)
                @compileError("duplicate title menu");
        }
        items[i] = entry.item;
    }
    break :blk items;
};

const file_items = [_]Item{
    .{ .group = "文件", .cmd = .new_file, .icon = .new_file, .name = "新建文件", .shortcut = "Ctrl + N" },
    .{ .cmd = .new_project, .icon = .new_project, .name = "新建项目…", .shortcut = "Ctrl + Shift + N" },
    .{ .cmd = .open, .icon = .open, .name = "打开文件…", .shortcut = "Ctrl + O" },
    .{ .cmd = .project_layer, .icon = .folder_open, .name = "打开文件夹到新层…", .shortcut = "Ctrl + Alt + O" },
    .{ .cmd = .quick_open, .icon = .search, .name = "快速打开…", .shortcut = "Ctrl + P" },
    .{ .group = "工作区", .cmd = .open_workspace, .icon = .workspace, .icon_group = .workspace, .name = "打开工作区…", .shortcut = "Ctrl + Alt + P" },
    .{ .cmd = .add_folders, .icon = .folder_add, .icon_group = .workspace, .name = "添加文件夹到工作区…", .shortcut = "Ctrl + Alt + A" },
    .{ .cmd = .remove_folder, .icon = .close, .icon_group = .workspace, .name = "移除当前文件夹…" },
    .{ .cmd = .save_workspace, .icon = .save, .icon_group = .workspace, .name = "保存工作区…", .shortcut = "Ctrl + Alt + S" },
    .{ .group = "保存", .cmd = .save, .icon = .save, .name = "保存", .shortcut = "Ctrl + S" },
    .{ .cmd = .save_as, .icon = .save_as, .name = "另存为…", .shortcut = "Ctrl + Shift + S" },
    .{ .cmd = .auto_save, .icon = .save, .name = "自动保存", .checkbox = true },
    .{ .cmd = .close_tab, .icon = .close, .name = "关闭标签页", .shortcut = "Ctrl + W", .separator = true },
};
const fold_items = [_]Item{
    .{ .cmd = .fold_block, .icon = .right, .icon_group = .structure, .name = "折叠代码块或选中行", .shortcut = "Ctrl + Shift + [" },
    .{ .cmd = .unfold_block, .icon = .down, .icon_group = .structure, .name = "展开代码块", .shortcut = "Ctrl + Shift + ]" },
    .{ .cmd = .fold_all, .icon = .fold_all, .icon_group = .structure, .name = "折叠全部代码", .shortcut = "Ctrl + Alt + [" },
    .{ .cmd = .unfold_all, .icon = .unfold_all, .icon_group = .structure, .name = "展开全部代码", .shortcut = "Ctrl + Alt + ]" },
};
const edit_items = [_]Item{
    .{ .group = "编辑历史", .cmd = .undo, .icon = .undo, .name = "撤销", .shortcut = "Ctrl + Z" },
    .{ .cmd = .redo, .icon = .redo, .name = "重做", .shortcut = "Ctrl + Y" },
    .{ .group = "剪贴板", .cmd = .cut, .icon = .cut, .name = "剪切", .shortcut = "Ctrl + X" },
    .{ .cmd = .copy, .icon = .copy, .name = "复制", .shortcut = "Ctrl + C" },
    .{ .cmd = .paste, .icon = .paste, .name = "粘贴", .shortcut = "Ctrl + V" },
    .{ .cmd = .select_all, .icon = .select_all, .name = "全选", .shortcut = "Ctrl + A" },
    .{ .group = "代码", .cmd = .find, .icon = .search, .name = "查找…", .shortcut = "Ctrl + F" },
    .{ .cmd = .go_to, .icon = .hash, .name = "跳转到行…", .shortcut = "Ctrl + G" },
    .{ .cmd = .comment, .icon = .comment, .name = "切换行注释", .shortcut = "Ctrl + /" },
    .{ .cmd = .duplicate_line, .icon = .duplicate_line, .name = "向下复制当前行", .shortcut = "Ctrl + D" },
    .{ .cmd = .format_document, .icon = .format_document, .name = "格式化文档", .shortcut = "Alt + Shift + F" },
    .{ .group = "语言服务", .cmd = .remote_completion, .icon = .code, .name = "代码补全", .shortcut = "Ctrl + Space" },
    .{ .cmd = .remote_definition, .icon = .definition, .name = "跳转到定义", .shortcut = "F12" },
    .{ .cmd = .language_references, .icon = .references, .name = "查找所有引用", .shortcut = "Shift + F12" },
    .{ .cmd = .rename_symbol, .icon = .rename, .name = "重命名符号…", .shortcut = "F2" },
    .{ .cmd = .language_hover, .icon = .info, .name = "查看类型与文档", .shortcut = "Ctrl + I" },
    .{ .cmd = .language_symbols, .icon = .symbol_table, .name = "搜索工作区符号", .shortcut = "Ctrl + T" },
    .{ .cmd = .language_restart, .icon = .refresh, .name = "重启语言服务" },
    .{ .group = "代码导航", .cmd = .jump_back, .icon = .left, .name = "返回上一代码位置", .shortcut = "Alt + Left" },
    .{ .cmd = .jump_forward, .icon = .right, .name = "前进到下一代码位置", .shortcut = "Alt + Right" },
};
const fold_branch = Item{ .cmd = .fold_block, .icon = .chevrons, .icon_group = .structure, .name = "代码折叠", .children = &fold_items };
const edit_options = edit_items ++ [_]Item{fold_branch};
const view_items = [_]Item{
    .{ .group = "工作视图", .cmd = .new_view, .icon = .plus, .name = "复制为新视图", .shortcut = "Ctrl + Alt + V" },
    .{ .cmd = .prev_view, .icon = .up, .name = "上一个视图", .shortcut = "Ctrl + Up" },
    .{ .cmd = .next_view, .icon = .down, .name = "下一个视图", .shortcut = "Ctrl + Down" },
    .{ .cmd = .rename_view, .icon = .rename, .name = "重命名视图…" },
    .{ .cmd = .close_view, .icon = .close, .name = "关闭当前视图", .shortcut = "Ctrl + Alt + X" },
    .{ .group = "搜索", .cmd = .search_all, .icon = .search, .name = "全局搜索", .shortcut = "Shift  Shift" },
    .{ .cmd = .commands, .icon = .command, .icon_group = .search, .name = "命令面板…", .shortcut = "Ctrl + Shift + P" },
    panelItem(.browser, .{ .group = "编辑器", .toggle = true }),
    panelItem(.output, .{ .toggle = true }),
    .{ .cmd = .minimap, .icon = .map, .name = "切换缩略图" },
    .{ .cmd = .word_wrap, .icon = .word_wrap, .name = "代码自动折行", .shortcut = "Alt + Z", .checkbox = true },
    .{ .cmd = .multi_row_tabs, .icon = .multi_row_tabs, .name = "多行标签页", .checkbox = true },
    .{ .cmd = .focus, .icon = .focus, .name = "专注模式", .shortcut = "F11" },
    panelItem(.settings, .{ .group = "偏好设置" }),
    panelItem(.code_colors, .{}),
    panelItem(.language_paths, .{}),
    .{ .cmd = .format_settings, .icon = .format_document, .icon_group = .settings, .name = "格式化与缩进" },
    .{ .cmd = .notifications, .icon = .bell, .name = "通知" },
};
const build_items = [_]Item{
    .{ .group = "构建与检查", .cmd = .build, .icon = .hammer, .name = "构建项目", .shortcut = "Ctrl + Shift + B" },
    .{ .cmd = .check, .icon = .check_circle, .name = "检查当前文件", .shortcut = "Ctrl + F7" },
    panelItem(.targets, .{ .group = "目标", .name = "管理目标…" }),
    .{ .cmd = .target_configs, .icon = .debug, .name = "运行与调试配置…" },
    .{ .cmd = .run_target, .icon = .play_outline, .name = "运行当前目标", .shortcut = "Ctrl + F5" },
    .{ .cmd = .show_output, .icon = .log, .name = "查看任务输出" },
    .{ .group = "调试", .cmd = .debug_target, .icon = .open, .icon_group = .execution, .name = "导入程序或配置…" },
    .{ .cmd = .debug_start, .icon = .debug, .name = "启动或继续调试", .shortcut = "F5" },
    .{ .cmd = .debug_pause, .icon = .pause, .name = "暂停调试", .shortcut = "Ctrl + Alt + F5" },
    .{ .cmd = .debug_restart, .icon = .refresh, .icon_group = .execution, .name = "重新调试", .shortcut = "Ctrl + Shift + F5" },
    .{ .cmd = .debug_stop, .icon = .stop, .name = "停止调试", .shortcut = "Shift + F5" },
    .{ .cmd = .debug_breakpoint, .icon = .dot, .icon_group = .danger, .name = "切换断点", .shortcut = "Ctrl + F8" },
    .{ .group = "单步执行", .cmd = .debug_over, .icon = .step_over, .name = "单步跳过", .shortcut = "F8" },
    .{ .cmd = .debug_into, .icon = .step_into, .name = "单步进入", .shortcut = "F7" },
    .{ .cmd = .debug_out, .icon = .step_out, .name = "单步跳出", .shortcut = "Shift + F8" },
    .{ .cmd = .debug_location, .icon = .crosshair, .icon_group = .search, .name = "定位当前指令" },
    .{ .cmd = .debug_over_instruction, .icon = .step_over, .name = "逐指令跳过" },
    .{ .cmd = .debug_into_instruction, .icon = .step_into, .name = "逐指令进入" },
    panelItem(.problems, .{ .group = "诊断", .name = "语法问题" }),
};
const more_items = [_]Item{
    .{ .group = "当前文档", .cmd = .toggle_bookmark, .icon = .bookmark, .name = "切换书签", .shortcut = "Ctrl + F2" },
    panelItem(.bookmarks, .{ .name = "查看书签" }),
    panelItem(.outline, .{ .name = "文档大纲" }),
    .{ .group = "导航", .cmd = .reveal_file, .icon = .folder_open, .name = "在文件浏览器中定位" },
    .{ .cmd = .next_tab, .icon = .right, .name = "下一标签页", .shortcut = "Ctrl + Tab" },
    .{ .cmd = .prev_tab, .icon = .left, .name = "上一标签页", .shortcut = "Ctrl + Shift + Tab" },
};
const editor_panels = [_]Item{
    panelItem(.details, .{ .group = "编辑器" }),
    panelItem(.graph, .{}),
    panelItem(.outline, .{ .name = "文档大纲" }),
    panelItem(.bookmarks, .{}),
    .{ .cmd = .tabs_menu, .icon = .tabs, .name = "全部标签…" },
};
const workspace_panels = [_]Item{
    panelItem(.browser, .{ .group = "工作区" }),
    panelItem(.search_panel, .{ .name = "搜索面板" }),
    panelItem(.refactor, .{}),
    panelItem(.git, .{ .name = "Git 版本控制" }),
    panelItem(.remote, .{ .name = "远程中心" }),
    panelItem(.terminal, .{}),
};
const diagnostics_panels = [_]Item{
    panelItem(.debugger, .{ .group = "调试" }),
    panelItem(.disassembly, .{}),
    panelItem(.output, .{ .group = "日志与诊断" }),
    panelItem(.problems, .{}),
    panelItem(.performance, .{}),
    panelItem(.cache, .{ .name = "缓存与数据目录" }),
};
const layer_items = [_]Item{
    .{ .group = "工作层", .cmd = .layer_overview, .icon = .layers, .name = "工作层总览", .shortcut = "F9" },
    .{ .cmd = .new_layer, .icon = .plus, .name = "新建工作层", .shortcut = "Ctrl + Alt + N" },
    .{ .cmd = .next_layer, .icon = .right, .name = "下一工作层", .shortcut = "Ctrl + Right" },
    .{ .cmd = .prev_layer, .icon = .left, .name = "上一工作层", .shortcut = "Ctrl + Left" },
    .{ .cmd = .close_layer, .icon = .close, .name = "关闭当前层", .shortcut = "Ctrl + Alt + W" },
};
const presets = [_]Item{
    .{ .group = "布局预设", .cmd = .layout_studio, .icon = .layout, .name = "工作台", .shortcut = "Ctrl + 1" },
    .{ .cmd = .layout_code, .icon = .split, .name = "并排编辑", .shortcut = "Ctrl + 2" },
    .{ .cmd = .layout_graph, .icon = .visualization, .name = "代码可视化", .shortcut = "Ctrl + 3" },
};
const layout_files = [_]Item{
    .{ .group = "管理布局", .cmd = .layout_save, .icon = .save, .name = "保存当前布局" },
    .{ .cmd = .layout_load, .icon = .open, .name = "载入保存的布局" },
    .{ .cmd = .layout_reset, .icon = .refresh, .name = "重置布局", .separator = true },
};
const layout_items = layer_items ++ presets ++ layout_files;
const tab_items = [_]Item{
    .{ .group = "标签页", .cmd = .tabs_menu, .icon = .tabs, .name = "全部标签…" },
    .{ .cmd = .float_tab, .icon = .popout, .name = "移到独立窗口" },
};
const position_items = [_]Item{
    .{ .group = "标题栏位置", .cmd = .tabs_top, .icon = .up, .name = "顶部横排" },
    .{ .cmd = .tabs_left, .icon = .left, .name = "左侧竖排" },
    .{ .cmd = .tabs_right, .icon = .right, .name = "右侧竖排" },
};
const group_items = [_]Item{
    .{ .cmd = .group_zoom, .icon = .focus, .name = "最大化或还原", .separator = true },
    .{ .cmd = .close_group, .icon = .close, .name = "关闭页面组" },
};
const redock = Item{ .cmd = .dock_tab, .icon = .layout, .name = "停靠回主窗口" };
const dock_items = tab_items ++ position_items ++ [_]Item{
    .{ .group = "分屏", .cmd = .split_right, .icon = .split, .name = "向右拆分" },
    .{ .cmd = .split_down, .icon = .panel, .name = "向下拆分" },
} ++ group_items;
const floating_items = [_]Item{
    .{ .group = "窗口", .cmd = .pin_window, .icon = .pin, .name = "固定", .checkbox = true },
    redock,
} ++ tab_items ++ position_items ++ group_items;
const pin_items = [_]Item{
    .{ .group = "固定到状态栏", .cmd = .pin_bottom, .icon = .down, .name = "底部状态栏" },
    .{ .cmd = .pin_left, .icon = .left, .name = "左侧状态栏" },
    .{ .cmd = .pin_right, .icon = .right, .name = "右侧状态栏" },
    .{ .cmd = .pin_none, .icon = .close, .name = "不固定" },
    .{ .cmd = .status_settings, .icon = .settings, .name = "配置状态栏…", .separator = true },
};
const status_options = [_]Item{
    .{ .cmd = .status_settings, .name = "固定到状态栏", .icon = .pin, .children = &pin_items },
};
const tool_options = dock_items ++ status_options;
const floating_options = floating_items ++ status_options;
const copy_tab = [_]Item{.{ .cmd = .copy_path, .icon = .copy, .name = "复制路径" }};

pub const DockKind = enum { tool, document, draft, start_page };

fn documentItems(comptime pinned: bool, kind: DockKind, floating: bool) []const Item {
    const actions = [_]Item{
        .{ .cmd = .pin_tab, .icon = .pin, .name = if (pinned) "取消固定标签页" else "固定当前标签页" },
        .{ .cmd = .close_unpinned, .icon = .close, .name = "关闭所有非固定标签页" },
    };
    if (kind == .draft) return if (floating) &(actions ++ floating_items) else &(actions ++ dock_items);
    return if (floating) &(copy_tab ++ actions ++ floating_items) else &(copy_tab ++ actions ++ dock_items);
}

pub fn dockMenu(menu: *Menu, floating: bool, kind: DockKind, pinned: bool) void {
    const items: []const Item = switch (kind) {
        .tool => if (floating) &floating_options else &tool_options,
        .document, .draft => if (pinned) documentItems(true, kind, floating) else documentItems(false, kind, floating),
        .start_page => if (floating) &floating_items else &dock_items,
    };
    menu.open(items, .{ .width = 265 });
}
const browser_items = [_]Item{
    .{ .cmd = .copy_browser_path, .icon = .copy, .name = "复制路径" },
    .{ .cmd = .delete_browser_file, .icon = .trash, .name = "删除文件…", .separator = true },
};
pub fn browserMenu(menu: *Menu, file: bool) void {
    menu.open(if (file) &browser_items else browser_items[0..1], .{ .width = 168 });
}
pub fn statusMenu(menu: *Menu) void {
    menu.open(&pin_items, .{ .width = 265 });
}
const terminal_items = [_]Item{
    .{ .group = "会话", .cmd = .new_terminal, .icon = .plus, .name = "新建终端", .shortcut = "Ctrl + Shift + `" },
    .{ .cmd = .new_cmd, .icon = .terminal, .name = "新建 CMD 终端" },
    .{ .cmd = .split_terminal, .icon = .split, .name = "上下拆分或合并终端", .shortcut = "Ctrl + Shift + 5" },
    .{ .cmd = .next_terminal, .icon = .down, .name = "下一个终端", .shortcut = "Alt + ↓" },
    .{ .cmd = .prev_terminal, .icon = .up, .name = "上一个终端", .shortcut = "Alt + ↑" },
    .{ .cmd = .close_terminal, .icon = .stop, .name = "结束当前终端" },
};
const remote_items = [_]Item{
    .{ .cmd = .remote_quick, .icon = .server, .name = "SSH / WSL 快速连接…" },
    .{ .cmd = .remote_add, .icon = .plus, .name = "添加 SSH / WSL 连接…" },
    .{ .cmd = .remote_proxies, .icon = .server, .name = "选择默认 SSH 代理" },
    .{ .cmd = .remote_proxy_add, .icon = .plus, .name = "添加 SOCKS5 或 HTTP 代理…" },
    .{ .cmd = .remote_forward, .icon = .plus, .name = "添加本层端口转发…" },
    .{ .cmd = .remote_metrics, .icon = .pulse, .name = "切换标题栏本机与远程性能曲线" },
    .{ .cmd = .remote_config, .icon = .settings, .name = "编辑远程连接和代理配置" },
    .{ .cmd = .remote_reload, .icon = .refresh, .name = "重新载入 SSH 配置" },
    .{ .cmd = .remote_reconnect, .icon = .refresh, .name = "重新连接远程工作层" },
    .{ .cmd = .remote_disconnect, .icon = .stop, .name = "断开文件连接和转发" },
    .{ .cmd = .remote_search, .icon = .search, .name = "搜索远程项目内容…", .shortcut = "Ctrl + Shift + F" },
    .{ .cmd = .remote_folder, .icon = .folder, .name = "新建远程文件夹…" },
    .{ .cmd = .remote_rename, .icon = .rename, .name = "重命名远程文件…" },
    .{ .cmd = .remote_delete, .icon = .trash, .name = "删除选中的远程文件…" },
    .{ .cmd = .remote_ports, .icon = .branch, .name = "SSH 端口转发" },
    .{ .cmd = .remote_abort, .icon = .stop, .name = "停止远程构建" },
};
pub const themes = [_]Item{
    .{ .cmd = .theme_dark, .icon = .moon, .name = "切换为深色主题" },
    .{ .cmd = .theme_light, .icon = .sun, .name = "切换为浅色主题" },
    .{ .group = "渲染风格", .cmd = .style_mica, .icon = .layers, .name = "云母风格" },
    .{ .cmd = .style_matte, .icon = .grip, .name = "磨砂风格" },
    .{ .cmd = .style_minimal, .icon = .panel, .name = "极简风格" },
};
const font_items = [_]Item{
    .{ .cmd = .smaller, .icon = .minimize, .name = "减小字号", .shortcut = "Ctrl + Wheel Down" },
    .{ .cmd = .larger, .icon = .plus, .name = "增大字号", .shortcut = "Ctrl + Wheel Up" },
    .{ .cmd = .reset_font, .icon = .undo, .name = "重置字号", .shortcut = "Ctrl + 0" },
};
const menu_commands = file_items ++ edit_items ++ fold_items ++ view_items ++ build_items ++ more_items ++ editor_panels ++ workspace_panels ++ diagnostics_panels ++ layout_items ++ dock_items ++ [_]Item{redock} ++ terminal_items ++ remote_items ++ themes ++ font_items;

// Compile the flat palette once. A command can be exposed in multiple
// menus with contextual captions, but can have only one default chord.
const palette = blk: {
    @setEvalBranchQuota(50_000);
    var slots = std.EnumArray(Command, ?usize).initFill(null);
    var items: [menu_commands.len]Item = undefined;
    var n: usize = 0;
    for (menu_commands) |item| {
        if (slots.get(item.cmd)) |index| {
            if (!std.mem.eql(u8, items[index].shortcut, item.shortcut))
                @compileError("inconsistent shortcut for " ++ @tagName(item.cmd));
            continue;
        }
        slots.set(item.cmd, n);
        items[n] = item;
        n += 1;
    }
    break :blk .{ .items = items[0..n].*, .slots = slots };
};
pub const commands = palette.items;

pub fn commandIndex(cmd: Command) ?usize {
    return palette.slots.get(cmd);
}

fn itemFor(comptime command: Command) Item {
    return commands[commandIndex(command) orelse @compileError("missing menu command " ++ @tagName(command))];
}

// Keep the context menu stable when sections of the Edit menu move.
const context_items = [_]Item{
    itemFor(.cut),             itemFor(.copy),              itemFor(.paste),             itemFor(.select_all),
    itemFor(.find),            itemFor(.toggle_bookmark),   itemFor(.comment),           itemFor(.duplicate_line),
    itemFor(.format_document), itemFor(.remote_completion), itemFor(.remote_definition), itemFor(.language_references),
    itemFor(.rename_symbol),   itemFor(.language_hover),    fold_branch,
};

// The command palette is flat. Toolbar branches reuse the same commands
// without adding aliases or duplicate matches to the palette.
const window_options = editor_panels ++ workspace_panels ++ [_]Item{
    .{ .cmd = .new_terminal, .icon = .terminal, .name = "终端管理", .children = &terminal_items },
} ++ diagnostics_panels ++ [_]Item{
    .{ .group = "布局", .cmd = .layout_menu, .icon = .layout, .name = "切换布局", .children = &presets },
    blk: {
        var item = itemFor(.focus);
        item.checkbox = true;
        item.separator = true;
        break :blk item;
    },
};
const view_options = view_items ++ [_]Item{
    .{ .cmd = .settings, .icon = .palette, .name = "界面主题", .children = &themes },
    .{ .cmd = .sound, .icon = .bell, .name = "操作音效", .checkbox = true },
};

fn findTitle(mode: Mode) ?*const Title {
    for (&titles) |*entry| if (entry.mode == mode) return entry;
    return null;
}

pub fn titleCommand(mode: Mode) ?Command {
    if (mode == .main) return .main_menu;
    return if (findTitle(mode)) |entry| entry.item.cmd else null;
}

pub fn titleMode(cmd: Command) ?Mode {
    if (cmd == .main_menu) return .main;
    for (&titles) |*entry| if (entry.item.cmd == cmd) return entry.mode;
    return null;
}

pub fn isButton(cmd: Command) bool {
    return titleMode(cmd) != null;
}

pub fn show(menu: *Menu, mode: Mode) void {
    if (findTitle(mode)) |entry| {
        return menu.open(entry.item.children, .{ .show_search = entry.search, .width = entry.width });
    }
    const entries: []const Item = switch (mode) {
        .main => &title_items,
        .more => &more_items,
        .context => &context_items,
        .dock => &dock_items,
        else => return menu.close(),
    };
    menu.open(entries, .{ .show_search = false, .width = 265 });
}

fn map(hit: Menu.Target) ui.Action {
    return switch (hit) {
        .block => .block,
        .dismiss => .cmd(.dismiss),
        else => .{ .toolbar = hit },
    };
}

const check_count = blk: {
    var n = Panels.definitions.len;
    for (Panels.definitions) |def| {
        if (def.toggle != null) n += 1;
    }
    break :blk n;
};

fn panelChecks(dock: *ui.Dock) [check_count]Menu.Check {
    var result: [check_count]Menu.Check = undefined;
    var n: usize = 0;
    for (Panels.definitions) |def| {
        const active = dock.isActive(def.item);
        result[n] = .{ .cmd = def.command, .checked = active };
        n += 1;
        if (def.toggle) |toggle| {
            result[n] = .{ .cmd = toggle.command, .checked = active };
            n += 1;
        }
    }
    return result;
}

pub fn paint(menu: *Menu, c: ui.Canvas, origin: ui.Point, title: ?Command, target: ui.Dock.Id, pin: ?ui.Dock.Item, frame: *Frame, view: *View, sound: bool, options: @import("../../editor/options.zig")) !ui.Rect {
    // Reset hits behind the popup but leave the other toolbar triggers usable.
    var buttons: [titles.len + 1]ui.Hit = undefined;
    var n: usize = 0;
    var anchor = origin;
    if (title) |active| {
        for (c.controls.hits.items) |hit| {
            if (hit.action != .command or !isButton(hit.action.command)) continue;
            if (n < buttons.len) {
                buttons[n] = hit;
                n += 1;
            }
            if (hit.action.command == active or hit.action.command == .main_menu) {
                anchor = .{ .x = hit.bounds.x, .y = ui.bottom(hit.bounds) + 2 };
            }
        }
    }
    c.controls.modal();
    _ = try c.hit(c.clip, .cmd(.dismiss), "");
    for (buttons[0..n]) |hit| _ = try c.hit(hit.bounds, hit.action, hit.tip);

    const dock = &frame.dock;
    const position = if (target < ui.Dock.max_nodes and dock.nodes[target].kind == .tabs) dock.nodes[target].kind.tabs.position else .top;
    const pinned = if (pin) |item| frame.status.position(item) else .none;
    const checks = [_]Menu.Check{
        .{ .cmd = .pin_window, .checked = target < ui.Dock.max_nodes and dock.nodes[target].floating != null and dock.nodes[target].pinned },
        .{ .cmd = .pin_bottom, .checked = pinned == .bottom },
        .{ .cmd = .pin_left, .checked = pinned == .left },
        .{ .cmd = .pin_right, .checked = pinned == .right },
        .{ .cmd = .pin_none, .checked = pinned == .none },
        .{ .cmd = .tabs_top, .checked = position == .top },
        .{ .cmd = .tabs_left, .checked = position == .left },
        .{ .cmd = .tabs_right, .checked = position == .right },
    } ++ panelChecks(dock) ++ [_]Menu.Check{
        .{ .cmd = .minimap, .checked = view.minimap },
        .{ .cmd = .auto_save, .checked = options.auto_save != .off },
        .{ .cmd = .word_wrap, .checked = options.wrap != .off },
        .{ .cmd = .multi_row_tabs, .checked = options.multi_row_tabs },
        .{ .cmd = .focus, .checked = dock.zoom != null },
        .{ .cmd = .sound, .checked = sound },
        .{ .cmd = .theme_dark, .checked = c.list.theme == .dark },
        .{ .cmd = .theme_light, .checked = c.list.theme == .light },
        .{ .cmd = .style_mica, .checked = c.list.render_style == .mica },
        .{ .cmd = .style_matte, .checked = c.list.render_style == .matte },
        .{ .cmd = .style_minimal, .checked = c.list.render_style == .minimal },
    };
    return menu.paint(c, anchor, .{ .map = map, .checks = &checks });
}

test "the command palette has one row per command and covers every tool" {
    const t = std.testing;
    for (commands, 0..) |item, i| try t.expectEqual(i, commandIndex(item.cmd).?);
    for (Panels.definitions) |def| {
        const cmd = commands[commandIndex(def.command).?];
        try t.expectEqual(def.icon, cmd.icon);
        try t.expectEqualStrings(def.shortcut, cmd.shortcut);
        if (def.toggle) |toggle| try t.expect(commandIndex(toggle.command) != null);
    }
}

test "title bar buttons and compact menu entries select the same menu" {
    const t = std.testing;
    for (title_items) |item| {
        const mode = titleMode(item.cmd).?;
        try t.expectEqual(item.cmd, titleCommand(mode).?);
        try t.expect(item.children.len != 0);
        try t.expectEqualSlices(Item, item.children, findTitle(mode).?.item.children);
    }
    try t.expectEqual(.main, titleMode(.main_menu).?);
    try t.expect(!isButton(.more));
}
