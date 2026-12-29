//! Components that use host services. Images are opened inside the gallery.
const translate = @import("strings.zig").tr;
const sharedText = @import("zide_ui").i18n.shared.tr;
const std = @import("std");
const UI = @import("zide_ui");
const Win = @import("win");
const types = @import("types.zig");
const Action = types.Action;
const Canvas = types.Canvas;
const ui = UI.controls;
const rect = ui.rect;
const Tools = @This();

root: []const u8,
local: UI.FileBrowser.Local = .{},
browser: UI.FileBrowser = .{},
image: ?UI.Image = null,
image_view: UI.ImageView = .{},
image_drag: bool = false,
spectrum_demo: bool = false,
monitor: UI.Performance = .{},
usage: Win.ProcessUsage = .{},
terminal: UI.Terminal = .{},
history: UI.components.Notifications = .{},
history_open: bool = false,

pub fn deinit(self: *Tools, a: std.mem.Allocator) void {
    self.closePreview(a);
    self.terminal.deinit(a);
    self.local.deinit(a);
    a.free(self.root);
}

pub fn load(self: *Tools, a: std.mem.Allocator, io: std.Io, root: []const u8) !void {
    try self.local.load(a, io, root, .{ .exclude = &.{"zig-out"}, .max_entries = 2048, .max_depth = 8 });
    self.closePreview(a);
    self.browser.reset();
}

pub fn directory(self: *const Tools) []const u8 {
    const source = self.local.source;
    return self.browser.directory(source.items, if (source.roots.len == 0) self.root else source.roots[0]);
}

fn imageAction(action: UI.ImageView.Action) Action {
    return .{ .image_action = action };
}

fn closePreview(self: *Tools, a: std.mem.Allocator) void {
    if (self.image) |*image| image.deinit(a);
    self.image = null;
    self.image_view = .{};
    self.image_drag = false;
}

pub fn openFile(self: *Tools, app: anytype, path: []const u8) void {
    if (!UI.Image.supportsPath(path)) return app.notify(false, path);
    const a = app.desk.allocator;
    const image = UI.Image.load(a, app.desk.io, path, .{ .max_side = 3072, .max_pixels = 6 * 1024 * 1024 }) catch
        return app.notifyCaption(true, .could_not_preview_this_image);
    self.closePreview(a);
    self.image = image;
    self.browser.filtering = false;
    app.desk.main.controls.keyboard = null;
}

fn browserAction(action: UI.FileBrowser.Action) Action {
    return .{ .browser = action };
}
fn terminalAction(action: UI.Terminal.Action) Action {
    return .{ .terminal = action };
}

fn icon(theme: UI.Theme, path: []const u8) UI.FileBrowser.FileIcon {
    const ext = std.fs.path.extension(path);
    if (std.ascii.eqlIgnoreCase(ext, ".zig")) return .{ .kind = .zig, .color = theme.colors().gold, .label = "Zig" };
    if (std.ascii.eqlIgnoreCase(ext, ".md")) return .{ .kind = .markdown, .color = theme.colors().sky, .label = "Markdown" };
    return .{ .color = theme.colors().lilac, .label = if (ext.len > 1) ext[1..] else "文件" };
}

pub fn paint(self: *Tools, c: Canvas, b: ui.Rect, page: types.Page, focused: bool) !void {
    if (b.empty()) return;
    const colors = c.colors();
    try ui.Surface.frameStyle(c, b, c.style(.card), 6);
    const bounds = b.inset(2);
    const area = c.clipped(bounds);
    switch (page) {
        .browser => if (self.image) |*img|
            try self.image_view.paintViewer(area, bounds, img, .{ .canvas = .image_canvas, .map = imageAction, .back = .close_image })
        else
            try self.browser.paint(area, bounds, self.local.source, .{
                .map = browserAction,
                .file_icon = icon,
                .tools = &.{
                    .{ .action = .refresh, .icon = .refresh, .tip = translate(.refresh_folder) },
                    .{ .action = .open_root, .icon = .folder_open, .tip = translate(.choose_another_folder) },
                },
            }),
        .performance => {
            if (bounds.height > 280) {
                // A deterministic visual sample; the gallery opens no audio device.
                var bands: [64]f32 = undefined;
                for (&bands, 0..) |*level, i| {
                    const x = ui.f(i) / ui.f(bands.len);
                    const pulse = @sin(c.time * 3.5 - x * 12.0);
                    const fine = @sin(x * 50 + c.time * 5);
                    level.* = (0.45 + 0.29 * pulse + 0.17 * fine) * (1 - 0.35 * x);
                }
                _ = self.monitor.spectrum.update(@intFromFloat(@max(0, c.time) * 1000), false, if (self.spectrum_demo) &bands else null);
                const width: f32 = @min(132, bounds.width * 0.44);
                const control = rect(ui.right(bounds) - width - 10, bounds.y + 9, width, 28);
                try self.monitor.strip(area, rect(bounds.x + 15, bounds.y, @max(0, control.x - bounds.x - 28), 46), null, "");
                try area.textButton(control, .spectrum, .{
                    .label = if (self.spectrum_demo) "性能曲线" else "频谱示例",
                    .icon = .pulse,
                });
            }
            const top: f32 = if (bounds.height > 280) 46 else 0;
            try self.monitor.paint(area, rect(bounds.x, bounds.y + top, bounds.width, bounds.height - top), .{ .pause = .pause, .reset = .reset });
        },
        .terminal => try self.terminal.paint(area, bounds, focused, terminalAction),
        .dialogs => {
            const items = [_]struct { Action, ui.Icon, []const u8, []const u8 }{
                .{ .confirm, .check, translate(.confirmation), translate(.get_a_confirm_or_cancel_result) },
                .{ .file, .file, translate(.choose_file), translate(.read_only_the_selected_path) },
                .{ .folder, .folder_open, sharedText(.select_folder), translate(.select_several_folders_at_once) },
                .{ .message, .bell, translate(.notification), translate(.display_a_message_for_two_seconds) },
                .{ .failure, .error_circle, translate(.error_notification), translate(.preview_an_error_message) },
                .{ .history, .outline, translate(.notification_history), translate(.review_or_clear_this_sessions_messages) },
            };
            const w = @min(636, bounds.width - 24);
            const step = @min(72, bounds.height / items.len);
            for (items, 0..) |it, i| {
                const row = rect(ui.cx(bounds) - w / 2, bounds.y + ui.f(i) * step, w, step);
                if (i > 0) try area.hline(row.x, row.y, w, colors.line);
                if (w > 375) try area.label(rect(row.x, row.y, row.width - 182, step), it[3], 12.8, colors.sub);
                const button = ui.mid(if (w > 375) rect(ui.right(row) - 166, row.y, 166, step) else row, @min(166, w), @min(34, step - 2));
                try area.textButton(button, it[0], .{ .label = it[2], .icon = it[1], .style = if (i == 0) .primary else .normal });
            }
            if (self.history_open) {
                area.controls.modal();
                _ = try area.hit(bounds, .dismiss, "");
                _ = try self.history.paint(area, 0, 0, .{ .block = .block, .clear = .clear, .dismiss = .dismiss });
            }
        },
        else => unreachable,
    }
}

pub fn activate(self: *Tools, app: anytype, action: Action, double: bool) !void {
    const desk = &app.desk;
    const a = desk.allocator;
    switch (action) {
        .browser => |event| {
            const rows = self.local.source.items;
            if (self.browser.activate(rows, event, double)) |index| self.openFile(app, rows[index].path);
        },
        .refresh => try self.load(a, desk.io, if (self.local.source.roots.len > 0) self.local.source.roots[0] else self.root),
        .terminal => |event| try self.terminal.activate(a, self.root, event),
        .close_image => self.closePreview(a),
        .image_canvas => if (double) self.image_view.activate(.toggle),
        .image_action => |op| self.image_view.activate(op),
        .spectrum => self.spectrum_demo = !self.spectrum_demo,
        .pause => self.monitor.pause(),
        .reset => self.monitor.clear(),
        .message => app.notifyCaption(false, .this_notification_closes_in_two_seconds_you_can),
        .failure => app.notifyCaption(true, .sample_error_all_files_are_unchanged),
        .history => {
            app.toasts.dismissAll();
            self.history_open = true;
        },
        .clear => self.history.clear(),
        .dismiss => self.history_open = false,
        .confirm => {
            const accepted = try app.dialogs().confirm(.{ .title = "发送一条示例通知？", .detail = translate(.a_notification_will_appear_at_the_bottom_right), .accept = "发送" });
            if (accepted) app.notifyCaption(false, .sample_notification_sent);
        },
        .file, .folder, .open_root => {
            const selected = try UI.FilePicker.pick(app.dialogs(), a, .{
                .initial = self.directory(),
                .mode = switch (action) {
                    .file => .open_file,
                    .folder => .folders,
                    else => .folder,
                },
            }) orelse return;
            defer UI.FilePicker.free(a, selected);
            if (action == .open_root) {
                try self.load(a, desk.io, selected[0]);
            } else {
                for (selected) |path| app.notify(false, path);
            }
        },
        else => {},
    }
}
