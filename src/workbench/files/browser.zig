//! Adapt the editor's existing file index, syntax thumbnails and commands.
//! The generic browser owns the navigation, interaction and all chrome.
const translate = @import("../../strings.zig").tr;
const sharedText = @import("zide_ui").i18n.shared.tr;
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

/// Never stat the directory tree to draw the footer. Resolve only selected
/// files, in bounded batches, and invalidate on selection, refresh or save.
pub const SelectionSize = struct {
    key: ?Key = null,
    next: usize = 0,
    bytes: ?u64 = null,

    const Key = struct { primary: usize, revision: ?u64, tree: u64, source: u64 };

    pub fn get(self: *SelectionSize, ws: *const Workspace, view: *const Browser, selection: *const Browser.Selection) ?u64 {
        const primary = view.selected orelse {
            self.* = .{};
            return null;
        };
        const key = Key{
            .primary = primary,
            .revision = if (view.multi_select) selection.revision else null,
            .tree = ws.tree_version,
            .source = ws.files.source_version,
        };
        if (self.key == null or !std.meta.eql(self.key.?, key)) self.* = .{ .key = key };
        const ids = if (view.multi_select) selection.ids.items else &[_]usize{primary};
        const entries = ws.entries();
        const stop = @min(ids.len, self.next + 24);
        while (self.next < stop) : (self.next += 1) {
            const i = ids[self.next];
            if (i >= entries.len or entries[i].folder) continue;
            const entry = &entries[i];
            const n = if (ws.remote() != null) entry.remote_size orelse continue else blk: {
                const stat = std.Io.Dir.cwd().statFile(ws.io, entry.path, .{}) catch continue;
                if (stat.kind != .file) continue;
                break :blk stat.size;
            };
            self.bytes = (self.bytes orelse 0) +| n;
        }
        return if (self.next == ids.len) self.bytes else null;
    }
};

pub fn paint(layer: *@import("../layers.zig").Layer, c: ui.Canvas, bounds: ui.Rect, scheme: *const Scheme) !void {
    const view = &layer.browser;
    const page = layer.views.active();
    const ws = &layer.ws;
    const images = &layer.thumbnails;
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
        .title = if (multi) try c.formatText(messages.message(.workspace), .{ if (folders.dirty) "• " else "", folders.paths.len }) else folders.labels[0],
        .hint = folders.file orelse "",
        .home = if (multi) sharedText(.workspace) else translate(.project),
        .search = if (multi) translate(.search_workspace) else translate(.search_project),
        .truncated = ws.files.truncated,
    };
    const tools = [_]Browser.Tool(ui.Action){
        .{ .action = .cmd(.refresh), .icon = .refresh, .tip = translate(.refresh_workspace), .min_width = 286 },
        .{ .action = .cmd(if (remote) .remote_folder else .add_folders), .icon = .folder_add, .tip = if (remote) translate(.new_remote_folder) else translate(.add_folder_to_workspace), .min_width = 365 },
        .{ .action = .cmd(.remote_search), .icon = .search, .tip = translate(.search_remote_contents), .min_width = 442 },
        .{ .action = .cmd(.remote_rename), .icon = .rename, .tip = translate(.rename_selected_file), .min_width = 442 },
        .{ .action = .cmd(.remote_delete), .icon = .trash, .tip = translate(.delete_selected_file), .min_width = 442 },
    };
    try view.paint(c, bounds, source, .{
        .map = map,
        .primary = .{ .action = .cmd(.new_file), .label = translate(.new), .tip = translate(.new_file) },
        .tools = if (remote) &tools else tools[0..2],
        .selection = &page.browser_selection,
        .selected_bytes = page.browser_size.get(ws, view, &page.browser_selection),
        .remove_root_tip = translate(.remove_folder_from_workspace_and_keep_files_on),
        .file_icon = Icons.file,
        .preview_provider = .{ .context = &context, .icon = openIcon, .paint = preview },
    });
}
