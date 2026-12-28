//! Adapt the editor's existing file index, syntax thumbnails and commands.
//! The generic browser owns the navigation, interaction and all chrome.
const messages = @import("../../strings.zig").catalog;
const std = @import("std");
const Scheme = @import("../../editor/colors.zig");
const UI = @import("zide_ui");
const Browser = UI.FileBrowser;
const Images = @import("image_cache.zig");
const Preview = struct { scheme: *const Scheme, ws: *Workspace, images: *Images };
const Workspace = @import("../../editor/workspace.zig");
const Icons = @import("../icons.zig");
const ui = @import("../interface.zig");
const f = ui.f;
const rect = ui.rect;

pub fn directory(view: *const Browser, ws: *Workspace) []const u8 {
    return view.directory(ws.entries(), ws.rootFor(ws.doc().path));
}

pub fn contextPath(ws: *const Workspace, action: ui.Action) ?[]const u8 {
    const index: ?usize = switch (action) {
        .entry => |i| i,
        .browser => |item| switch (item) {
            .select, .toggle => |i| i,
            .folder, .crumb => |i| i,
            else => return null,
        },
        else => return null,
    };
    if (index) |i| return if (i < ws.entries().len) ws.entries()[i].path else null;
    // A multi-root workspace's virtual home has no filesystem path.
    return if (ws.folders.paths.len == 1) ws.folders.paths[0] else null;
}

pub fn locate(view: *Browser, ws: *Workspace) void {
    const index = ws.findEntry(ws.doc().path) orelse return;
    view.locate(ws.mutableEntries(), index);
}

pub fn reset(view: *Browser, ws: *Workspace) void {
    view.reset();
    locate(view, ws);
}

pub fn navigation(cmd: ui.Command) Browser.Navigation {
    return switch (cmd) {
        .nav_back => .back,
        .nav_forward => .forward,
        .nav_home => .home,
        .nav_up => .up,
        .asset_view => .view,
        .asset_filter => .filter,
        else => unreachable,
    };
}

fn map(action: Browser.Action) ui.Action {
    return .{ .browser = action };
}

fn openIcon(context: *const anyopaque, entry: *const Workspace.Entry, theme: ui.Theme) ?Icons.FileIcon {
    const data: *const Preview = @ptrCast(@alignCast(context));
    const id = data.ws.findTab(entry.path) orelse return null;
    return Icons.document(theme, &data.ws.tabs.items[id]);
}

fn preview(context: *const anyopaque, e: *const Workspace.Entry, item: ui.Canvas, thumb: ui.Rect, heat: f32) anyerror!bool {
    const data: *const Preview = @ptrCast(@alignCast(context));
    if (UI.Image.supportsPath(e.path)) {
        const ws = data.ws;
        const image = if (ws.findTab(e.path)) |id| blk: {
            const doc = &ws.tabs.items[id];
            break :blk if (doc.image) |*pic| &pic.bitmap else return false;
        } else if (ws.remote() == null and item.interactive)
            try data.images.get(ws.allocator, ws.io, ws.rootFor(e.path), e.path) orelse return false
        else
            return false;
        const available = thumb.inset(4);
        if (available.empty()) return false;
        const size = @min(available.width / f(image.width), available.height / f(image.height));
        try item.image(ui.mid(available, f(image.width) * size, f(image.height) * size), image, .{});
        return true;
    }
    const mini = e.catalog.preview orelse return false;
    const palette = data.scheme.palette(item.list.theme, @import("../../languages/registry.zig").Language.detect(e.path));
    const page = item.clipped(thumb.inset(5));
    const preview_spacing = @max(1, (thumb.height - 14) / 14);
    const scale = (thumb.width - 17) / 62;
    const opacity = if (item.list.theme == .light) 0.79 + heat * 0.16 else 0.46 + heat * 0.24;
    for (&mini.rows, 0..) |*row, k| for (row.spans[0..row.used]) |run| {
        const color = palette.color(run.kind);
        try page.fill(rect(thumb.x + 8 + f(run.left) * scale, thumb.y + 7 + f(k) * preview_spacing, @max(0.8, scale * f(run.width) - 0.6), @max(1, preview_spacing * 0.39)), ui.alpha(color, opacity), 0);
    };
    return true;
}

fn foldedName(name: []const u8, query: []const u8) bool {
    return (@import("../../matching.zig"){}).find(name, query) != null;
}

fn exactName(name: []const u8, query: []const u8) bool {
    return std.mem.find(u8, name, query) != null;
}

pub fn paint(view: *Browser, c: ui.Canvas, bounds: ui.Rect, ws: *Workspace, scheme: *const Scheme, images: *Images, show_info: bool) !void {
    if (c.interactive) images.begin(ws.allocator, 0);
    defer if (c.interactive) images.finish();
    const context = Preview{ .scheme = scheme, .ws = ws, .images = images };
    view.filter_name = if (ws.matching.ignore_case) foldedName else exactName;
    const multi = ws.multiple();
    const remote = ws.remote() != null;
    const folders = &ws.folders;
    const source = Browser.SourceFor(Workspace.Entry){
        .items = ws.mutableEntries(),
        .roots = folders.paths,
        .labels = folders.labels,
        .title = if (multi) try c.formatText(messages.message("{s}工作区  ·  {d}"), .{ if (folders.dirty) "• " else "", folders.paths.len }) else folders.labels[0],
        .hint = folders.file orelse "",
        .home = if (multi) c.tr("工作区") else c.tr("项目"),
        .search = if (multi) c.tr("搜索工作区") else c.tr("搜索项目"),
        .truncated = ws.files.truncated,
    };
    const tools = [_]Browser.Tool(ui.Action){
        .{ .action = .cmd(.refresh), .icon = .refresh, .tip = c.tr("刷新工作区"), .min_width = 286 },
        .{ .action = .cmd(if (remote) .remote_folder else .add_folders), .icon = .folder_add, .tip = if (remote) c.tr("新建远程文件夹") else c.tr("添加文件夹到工作区"), .min_width = 365 },
        .{ .action = .cmd(.remote_search), .icon = .search, .tip = c.tr("搜索远程内容"), .min_width = 442 },
        .{ .action = .cmd(.remote_rename), .icon = .rename, .tip = c.tr("重命名选中文件"), .min_width = 442 },
        .{ .action = .cmd(.remote_delete), .icon = .trash, .tip = c.tr("删除选中文件…"), .min_width = 442 },
    };
    try view.paint(c, bounds, source, .{
        .map = map,
        .primary = .{ .action = .cmd(.new_file), .label = c.tr("新建"), .tip = c.tr("新建文件") },
        .tools = if (remote) &tools else tools[0..2],
        .info = @import("../panel_info.zig").control(c, .browser, show_info, if (source.truncated) c.tr("已达到显示上限") else null),
        .remove_root_tip = c.tr("从工作区移除文件夹，保留磁盘文件"),
        .file_icon = Icons.file,
        .preview_provider = .{ .context = &context, .icon = openIcon, .paint = preview },
    });
}
