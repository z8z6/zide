//! Dockable storage inspector. It paints completed snapshots only. Folder
//! enumeration is independent of drawing, including layer-preview captures.
const translate = @import("../../strings.zig").tr;
const messages = @import("../../strings.zig").catalog;
const std = @import("std");
const Storage = @import("../../storage/paths.zig");
const columns = @import("zide_ui").columns;
const Usage = @import("../../storage/usage.zig");
const Workspace = @import("../../editor/workspace.zig");
const ui = @import("../interface.zig");
const Panel = @This();
const Canvas = ui.Canvas;
const Rect = ui.Rect;
const rect = ui.rect;
const f = ui.f;
const right = ui.right;
const bottom = ui.bottom;

usage: Usage = .{},
offset: f32 = 0,

pub fn reset(self: *Panel, a: std.mem.Allocator) void {
    self.usage.reset(a);
    self.offset = 0;
}
pub fn wheel(self: *Panel, delta: f32) void {
    self.offset = @max(0, self.offset + delta * 39);
}

fn amount(c: Canvas, r: Rect, size: ?Usage.Size, large: bool) !void {
    const colors = c.colors();
    const partial = if (size) |s| s.partial else false;
    const text = if (size) |s| if (partial)
        (if (s.files == 0) translate(.unavailable) else try c.format("≥ {s}", .{try c.formatBytes(s.bytes)}))
    else
        try c.formatBytes(s.bytes) else "—";
    try c.text(r, .{ .value = text, .right = true, .face = if (large) .strong else .code, .size = if (large) 15.5 else 12.1, .color = if (partial) colors.gold else colors.ink });
}

/// Paths are copied in full. If they do not fit, keep the drive and the
/// trailing folders visible instead of cutting off the distinguishing part.
fn drawPath(c: Canvas, b: Rect, path: []const u8, size: f32, color: ui.Color) !void {
    const cells = ui.index(@max(0, b.width) / columns.cellWidth(size));
    if (cells != 0) try c.code(b, try columns.elidePath(c.scratch, path, cells), size, color);
}

fn toolbar(c: Canvas, b: Rect, storage: *const Storage, scanning: bool) !void {
    const colors = c.colors();
    try c.fill(b, colors.bar, 0);
    try c.hline(b.x, bottom(b) - 1, b.width, colors.line);
    const compact = b.width < 380;
    const y = ui.cy(b) - 12;
    var end = right(b) - 6;
    end -= 26;
    try c.flatTool(rect(end, y, 26, 24), .cmd(.cache_refresh), .refresh, if (scanning) translate(.calculating_file_sizes) else translate(.recalculate_usage), scanning);
    if (!storage.isDefault() or storage.problem != null or storage.temporary) {
        const title = if (storage.isDefault()) translate(.use_default) else translate(.reset);
        const w: f32 = if (compact) 25 else @max(67, c.font(.ui, 12.2).width(title) + 12);
        end -= w + 4;
        const button = rect(end, y, w, 24);
        const tip = try c.format("{s}   {s}", .{ title, storage.default_root });
        if (compact) {
            try c.tool(button, .cmd(.cache_default), .undo, tip, false);
        } else {
            const face = try c.buttonFace(button, .cmd(.cache_default), tip, .{ .profile = .button, .travel = 1.6 });
            try c.center(face, title, 12.2, colors.ink);
        }
    }
    const w: f32 = if (compact) 28 else @max(85, c.font(.ui, 12.1).width(translate(.change_folder)) + 37);
    end -= w + 6;
    const change = rect(end, y, w, 24);
    const change_face = try c.buttonFace(change, .cmd(.cache_change), translate(.choose_a_data_folder_existing_files_stay_where), .{
        .profile = .button,
        .color = c.tone(0x294562, 0xd8e9fb),
        .travel = 1.6,
    });
    const fg = c.tone(0xd2e8ff, 0x114a87);
    try c.icon(rect(change_face.x + (if (compact) @as(f32, 0) else 3), change_face.y, if (compact) w else 23, change_face.height), .folder_open, 15, c.list.theme.iconColor(.folder_open));
    if (!compact) try c.label(rect(change_face.x + 28, change_face.y, w - 29, change_face.height), translate(.change_folder), 12.1, fg);
    var x = b.x + 10;
    if (b.width >= 510) {
        const caption = translate(.data_folder);
        const size = @max(60, c.font(.ui, 12.2).width(caption) + 8);
        try c.label(rect(x + 3, y, size, 24), caption, 12.2, colors.sub);
        x += size + 5;
    }
    const field = rect(x, y, end - x - 8, 24);
    if (field.width < 24) return;
    try c.border(field, colors.line, 5, colors.field);
    const root = storage.location.root;
    const hover = try c.button(field, .{ .data_path = .root }, try c.formatText(messages.message(.copy_path_with_value), .{root}));
    try c.icon(rect(right(field) - 24, y, 22, 24), .copy, 13, ui.mix(colors.muted, colors.ink, hover));
    if (field.width > 38) try drawPath(c, rect(x + 8, y, field.width - 34, 24), root, 12.1, colors.sub);
}

fn tint(c: Canvas, kind: Storage.Category) ui.Color {
    const colors = c.colors();
    return switch (kind) {
        .config => colors.lilac,
        .cache => colors.sky,
        .logs => colors.aqua,
        .temp => colors.gold,
        .recovery => c.tone(0xe794ad, 0xa13860),
    };
}
fn categoryTitle(kind: Storage.Category) []const u8 {
    return switch (kind) {
        .config => translate(.config),
        .cache => translate(.cache),
        .logs => translate(.logs),
        .temp => translate(.temp_files),
        .recovery => translate(.recovery),
    };
}

fn heading(c: Canvas, b: Rect, name: []const u8, detail: []const u8, value: ?Usage.Size) !void {
    try c.strong(rect(b.x, b.y, 64, 26), name, 13.1, c.colors().ink);
    if (b.width > 258) try c.label(rect(b.x + 65, b.y, b.width - 166, 26), detail, 11.5, c.colors().muted);
    try amount(c, rect(right(b) - 98, b.y, 98, 26), value, true);
}

fn globalSection(c: Canvas, b: Rect, storage: *const Storage, report: ?*const Usage.Report, step: f32) !void {
    const colors = c.colors();
    const total: ?Usage.Size = if (report) |r| if (r.global.len != 0) r.global_size else null else null;
    const detail = if (total) |s| if (s.partial) translate(.some_files_unreadable) else try messages.count(c.scratch, s.files, .one_file, .file_count) else "";
    try heading(c, b, translate(.global_data), detail, total);
    const track = rect(b.x, b.y + 30, b.width, 6);
    try c.fill(track, colors.line, 3);
    var highlight = c.listHighlight(@src(), .{});
    var prefix: u64 = 0;
    for (Storage.categories, 0..) |kind, i| {
        const size: ?Usage.Size = if (total != null) report.?.global[i].size else null;
        const color = tint(c, kind);
        if (size) |s| {
            if (s.bytes > 0) {
                const start = @round(track.width * (f(prefix) / f(total.?.bytes)));
                prefix +|= s.bytes;
                const end = @round(track.width * (f(prefix) / f(total.?.bytes)));
                if (end > start) try c.fill(rect(track.x + start, track.y, end - start, track.height), color, 1);
            }
        }
        const row = rect(b.x, b.y + 43 + f(i) * step, b.width, step);
        if (row.intersect(c.clip).empty()) continue;
        const tip = try c.formatText(messages.message(.copy_path_with_value), .{storage.location.dir(kind)});
        _ = try c.listItem(&highlight, rect(row.x - 5, row.y, row.width + 10, step), .{ .data_path = .{ .category = kind } }, tip);
        try c.fill(rect(row.x, ui.cy(row) - 3.5, 7, 7), color, 2);
        try c.label(rect(row.x + 15, row.y, 58, step), categoryTitle(kind), 12.1, colors.sub);
        if (row.width >= 248) try c.code(rect(row.x + 92, row.y, 63, step), @tagName(kind), 11.8, colors.muted);
        if (row.width >= 340 and size != null) try c.text(rect(row.x + 163, row.y, row.width - 273, step), .{
            .value = try messages.count(c.scratch, size.?.files, .one_file, .file_count),
            .right = true,
            .size = 11.6,
            .color = colors.muted,
        });
        try amount(c, rect(right(row) - 94, row.y, 94, step), size, false);
    }
    try highlight.paint();
}

fn projectsSection(c: Canvas, b: Rect, ws: *const Workspace, report: ?*const Usage.Report, step: f32) !void {
    const colors = c.colors();
    const folders = &ws.folders;
    const remote = ws.remote() != null;
    const total: ?Usage.Size = if (report) |r| if (remote) null else r.project_size else null;
    const detail = if (ws.remote()) |r| r.connection.profile.transport() else if (total != null and total.?.partial) translate(.some_files_unreadable) else try messages.count(c.scratch, folders.paths.len, .one_project, .project_count);
    try heading(c, b, translate(.project_data), detail, total);
    try c.hline(b.x, b.y + 33, b.width, colors.line);
    if (remote) {
        try c.label(rect(b.x, b.y + 41, b.width, 25), translate(.remote_projects_exclude_local_zide_folders), 12, colors.muted);
        return;
    }
    var highlight = c.listHighlight(@src(), .{});
    for (folders.paths, 0..) |root, i| {
        const row = rect(b.x, b.y + 39 + f(i) * step, b.width, step);
        if (row.y >= bottom(c.clip)) break;
        if (bottom(row) <= c.clip.y) continue;
        const entry = if (report) |r| r.projects[i] else null;
        const path = if (entry) |e| e.path else try std.fs.path.join(c.scratch, &.{ root, Storage.project_dir });
        _ = try c.listItem(&highlight, rect(row.x - 5, row.y, row.width + 10, step), .{ .data_path = .{ .project = i } }, try c.formatText(messages.message(.copy_path_with_value), .{path}));
        try c.icon(rect(row.x, row.y + 1, 17, 23), .folder, 15, c.list.theme.iconColor(.folder));
        try c.strong(rect(row.x + 24, row.y + 1, row.width - 117, 23), folders.labels[i], 12.5, colors.ink);
        try amount(c, rect(right(row) - 95, row.y + 1, 95, 23), if (entry) |e| e.size else null, false);
        try drawPath(c, rect(row.x + 24, row.y + 21, row.width - 24, 19), path, 11.3, colors.muted);
    }
    try highlight.paint();
}

pub fn paint(self: *Panel, canvas: Canvas, bounds: Rect, storage: *const Storage, ws: *const Workspace) !void {
    if (bounds.width < 106 or bounds.height < 18) return;
    const scanning = self.usage.future != null;
    const bar = rect(bounds.x, bounds.y, bounds.width, 38);
    try toolbar(canvas, bar, storage, scanning);
    const top = bottom(bar);
    const body = rect(bounds.x, top, bounds.width, bottom(bounds) - top);
    if (body.empty()) return;
    const c = canvas.clipped(body);
    const report: ?*const Usage.Report = if (self.usage.report) |*r| r else null;
    const wide = body.width >= 640;
    const step: f32 = if (wide) std.math.clamp(@floor((body.height - 58) / 5), 20, 29) else 23;
    const global_h = 43 + step * f(Storage.categories.len);
    const project_step = @max(44, step * 2);
    const count = if (ws.remote() != null) 1 else ws.folders.paths.len;
    const projects_h = 39 + f(count) * project_step;
    const content_h = 14 + (if (wide) @max(global_h, projects_h) else global_h + 16 + projects_h);
    const excess = if (content_h > body.height + 1) content_h - body.height else 0;
    const offset = @min(self.offset, excess);
    if (canvas.interactive) self.offset = offset;
    const pad: f32 = if (body.width < 340) 9 else 16;
    const y = body.y + 7 - offset;
    const split = @floor(body.width * 0.55);
    const global = rect(body.x + pad, y, (if (wide) split else body.width) - pad * 2, global_h);
    const projects = if (wide) rect(body.x + split + pad, y, body.width - split - pad * 2, projects_h) else rect(global.x, bottom(global) + 16, global.width, projects_h);
    if (wide) {
        try c.vline(body.x + split, body.y + 10, @max(0, body.height - 20), c.colors().line);
    } else try c.hline(global.x, bottom(global) + 8, global.width, c.colors().line);
    try globalSection(c.clipped(global), global, storage, report, step);
    try projectsSection(c.clipped(projects), projects, ws, report, project_step);
    if (excess > 0) {
        const thumb = @min(body.height, @max(16, body.height * body.height / content_h));
        try c.fill(rect(right(body) - 5, body.y + (body.height - thumb) * offset / excess, 3, thumb), c.scrollThumb(0, false), 2);
    }
}
