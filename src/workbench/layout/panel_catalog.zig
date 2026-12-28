//! Persistent item IDs and presentation shared by tabs, status bars and settings.
const std = @import("std");
const Command = @import("../commands/ids.zig").Command;
const Icon = @import("zide_ui").controls.Icon;
pub const max_documents = @import("../../editor/workspace.zig").max_documents;

pub const Edge = enum { bottom, left, right };
pub const Place = enum {
    none,
    bottom,
    left,
    right,

    pub fn from(edge: Edge) Place {
        return switch (edge) {
            .bottom => .bottom,
            .left => .left,
            .right => .right,
        };
    }
};

// These IDs are part of the layout format. Append new tools and migrate
// document slots in codec.zig when the number of tools changes.
pub const Item = enum(u16) {
    browser = 0,
    output = 1,
    problems = 2,
    graph = 3,
    details = 4,
    outline = 5,
    bookmarks = 6,
    performance = 7,
    terminal = 8,
    remote = 9,
    cache = 10,
    settings = 11,
    code_colors = 12,
    language_paths = 13,
    debugger = 14,
    disassembly = 15,
    git = 16,
    search_panel = 17,
    targets = 18,
    _,

    pub fn doc(i: usize) Item {
        std.debug.assert(i < max_documents);
        return @fromBackingInt(@intCast(tools.len + i));
    }
    pub fn document(it: Item) ?usize {
        const v: usize = @backingInt(it);
        return if (v < tools.len) null else v - tools.len;
    }

    pub fn fromCommand(cmd: Command) ?Item {
        return by_command.get(cmd);
    }

    pub fn definition(it: Item) *const Definition {
        std.debug.assert(it.document() == null);
        return by_id[@backingInt(it)];
    }

    pub fn icon(it: Item) Icon {
        return if (it.document() == null) it.definition().icon else .file;
    }

    pub fn label(it: Item) []const u8 {
        return if (it.document() == null) it.definition().label else "文档";
    }
};

pub const tools = std.meta.tags(Item).*;
pub const Definition = struct {
    item: Item,
    command: Command,
    shortcut: []const u8 = "",
    toggle: ?struct { command: Command, shortcut: []const u8 } = null,
    label: []const u8,
    icon: Icon,
    description: []const u8,
    short_label: ?[]const u8 = null,
    tab_width: ?f32 = 90,
    default_place: Place = .none,
};

// Display order is independent of the saved IDs.
pub const definitions = [tools.len]Definition{
    .{
        .item = .browser,
        .label = "文件浏览器",
        .icon = .folder,
        .short_label = "文件",
        .tab_width = 132,
        .default_place = .bottom,
        .command = .explorer,
        .shortcut = "Ctrl + Shift + E",
        .toggle = .{ .command = .sidebar, .shortcut = "Ctrl + B" },
        .description = "浏览工作区的文件和目录",
    },
    .{
        .item = .terminal,
        .label = "终端",
        .icon = .terminal,
        .default_place = .bottom,
        .command = .terminal,
        .shortcut = "Ctrl + `",
        .description = "切换本地与远程终端会话",
    },
    .{
        .item = .output,
        .label = "输出",
        .icon = .log,
        .tab_width = 116,
        .default_place = .bottom,
        .command = .output,
        .toggle = .{ .command = .panel, .shortcut = "Ctrl + J" },
        .description = "查看构建、测试和运行输出",
    },
    .{
        .item = .search_panel,
        .label = "搜索",
        .icon = .search,
        .default_place = .right,
        .command = .search_panel,
        .description = "保留全局搜索结果，连续查看文件、符号和操作",
    },
    .{
        .item = .git,
        .label = "Git",
        .icon = .branch,
        .default_place = .right,
        .command = .git,
        .shortcut = "Ctrl + Shift + G",
        .description = "工作区变更、暂存、提交、历史记录和分支图",
    },
    .{
        .item = .targets,
        .label = "目标",
        .icon = .crosshair,
        .default_place = .right,
        .command = .targets,
        .description = "管理构建目标、程序和测试配置",
    },
    .{
        .item = .debugger,
        .label = "调试",
        .icon = .debug,
        .command = .debugger,
        .description = "断点、调用栈、变量和调试控制台",
    },
    .{
        .item = .disassembly,
        .label = "反汇编",
        .icon = .instructions,
        .command = .disassembly,
        .description = "指令地址、机器码和当前执行位置",
    },
    .{
        .item = .problems,
        .label = "问题",
        .icon = .error_circle,
        .default_place = .bottom,
        .command = .problems,
        .shortcut = "Ctrl + Shift + D",
        .description = "定位当前文件中的问题",
    },
    .{
        .item = .graph,
        .label = "可视化",
        .icon = .visualization,
        .short_label = "可视化",
        .tab_width = 106,
        .default_place = .right,
        .command = .graph,
        .description = "显示依赖图、类继承图、基本块控制流或 Markdown 预览",
    },
    .{
        .item = .details,
        .label = "详情",
        .icon = .file_details,
        .default_place = .right,
        .command = .details,
        .description = "查看当前文档的属性",
    },
    .{
        .item = .outline,
        .label = "大纲",
        .icon = .outline,
        .default_place = .right,
        .command = .outline,
        .shortcut = "Ctrl + Shift + O",
        .description = "按符号跳转到定义",
    },
    .{
        .item = .bookmarks,
        .label = "书签",
        .icon = .bookmark,
        .default_place = .right,
        .command = .bookmarks,
        .shortcut = "Ctrl + Shift + M",
        .description = "跳转到已标记的代码行",
    },
    .{
        .item = .remote,
        .label = "远程",
        .icon = .server,
        .tab_width = 106,
        .default_place = .right,
        .command = .remote_hub,
        .shortcut = "Ctrl + Alt + R",
        .description = "管理 SSH 连接和代理",
    },
    .{
        .item = .cache,
        .label = "缓存",
        .icon = .database,
        .default_place = .right,
        .command = .cache,
        .description = "查看缓存占用和数据路径",
    },
    .{
        .item = .settings,
        .label = "设置",
        .icon = .settings,
        .default_place = .right,
        .command = .settings,
        .shortcut = "Ctrl + ,",
        .description = "打开工作台设置",
    },
    .{
        .item = .code_colors,
        .label = "代码配色",
        .icon = .palette,
        .tab_width = null,
        .command = .code_colors,
        .description = "配置语法高亮颜色",
    },
    .{
        .item = .language_paths,
        .label = "语言配置",
        .icon = .code,
        .tab_width = null,
        .command = .language_paths,
        .description = "配置工具链、语言服务和库路径",
    },
    .{
        .item = .performance,
        .label = "性能监控",
        .icon = .pulse,
        .short_label = "性能",
        .tab_width = 116,
        .default_place = .bottom,
        .command = .performance,
        .shortcut = "F8",
        .description = "底部显示帧率和内存，侧栏仅显示图标",
    },
};

const by_id = blk: {
    var lookup: [tools.len]*const Definition = undefined;
    var seen: [tools.len]bool = @splat(false);
    for (&definitions) |*def| {
        const id = @backingInt(def.item);
        if (id >= tools.len or tools[id] != def.item) @compileError("panel IDs must be dense and ordered");
        if (seen[id]) @compileError("duplicate panel definition for " ++ @tagName(def.item));
        seen[id] = true;
        lookup[id] = def;
    }
    break :blk lookup;
};

const by_command = blk: {
    var lookup = std.EnumArray(Command, ?Item).initFill(null);
    for (definitions) |def| {
        if (lookup.get(def.command) != null) @compileError("duplicate panel command");
        lookup.set(def.command, def.item);
        if (def.toggle) |toggle| {
            if (lookup.get(toggle.command) != null) @compileError("duplicate panel toggle");
            lookup.set(toggle.command, def.item);
        }
    }
    break :blk lookup;
};

test "display order does not change serialized tool or document IDs" {
    for (tools, 0..) |it, id| {
        try std.testing.expectEqual(id, @backingInt(it));
        const def = it.definition();
        try std.testing.expectEqual(it, def.item);
        try std.testing.expectEqual(it, Item.fromCommand(def.command).?);
        if (def.toggle) |toggle| try std.testing.expectEqual(it, Item.fromCommand(toggle.command).?);
        try std.testing.expect(it.label().len > 0 and it.definition().description.len > 0);
    }
    for (0..max_documents) |i| {
        const it = Item.doc(i);
        try std.testing.expectEqual(i, it.document().?);
        try std.testing.expectEqual(.file, it.icon());
    }
}
