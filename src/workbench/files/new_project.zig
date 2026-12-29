//! Local project wizard. The UI previews the same manifest the writer
//! publishes. Opening a workspace happens only after the modal loop returns.
const std = @import("std");
const win = @import("win");
const api = win.api;
const UI = @import("zide_ui");
const Popup = UI.components.popup;
const Field = UI.components.TextField;
const ui = @import("../interface.zig");
const App = @import("../app.zig");
const messages = @import("../../strings.zig").catalog;
const catalog = @import("../../project_templates/root.zig");
const Wizard = @This();
const Str = []const u8;

pub const Focus = enum { templates, variants, name, path, browse, create, cancel };
pub const browse: Popup.Action = .{ .custom = 0 };
pub const templates = catalog.templates;
pub const row_count = templates.len + std.enums.values(catalog.Group).len;

app: *App,
window: *win.Window = undefined,
focus: Focus = .name,
name: Field = .{ .max_bytes = 1020, .placeholder = "项目名称" },
path: Field = .{ .path = true, .placeholder = "选择父目录" },
selected: usize = 0,
web_variant: catalog.Variant = .typescript,
java_variant: catalog.Variant = .gradle,
first: usize = 0,
rows: usize = 1,
reveal: bool = true,
validation: Popup.Validation(Focus) = .{},
result: ?[]u8 = null,

pub fn show(app: *App) !void {
    if (app.layers.len >= @import("../layers.zig").capacity) return error.LayerLimit;
    if (app.deck.pending != null) return;
    const a = app.allocator;
    var self: Wizard = .{ .app = app };
    defer self.name.deinit(a);
    defer self.path.deinit(a);
    defer if (self.result) |folder| a.free(folder);
    const ws = &app.layer.ws;
    // Start beside the current workspace, never inside a remote namespace.
    if (ws.remote() == null and ws.folders.paths.len > 0) {
        const root = ws.folders.paths[0];
        try self.path.set(a, std.fs.path.dirname(root) orelse root);
    } else {
        const cwd = try std.process.currentPathAlloc(app.process.io, a);
        defer a.free(cwd);
        try self.path.set(a, cwd);
    }
    try self.name.set(a, "my-project");
    self.name.selectAll();
    var host = app.dialogs();
    host.title = UI.i18n.wide(messages.message(.new_project));
    try host.run(&self, 820, 600);
    const root = self.result orelse return;
    app.openSource(.{ .project = .{ .root = root, .entry = self.current().mainFile() } }) catch |err| {
        app.tell(true, "项目已创建，打开失败  {s}  ·  {s}", .{ root, @errorName(err) });
        return;
    };
    app.tell(false, "已创建项目  {s}", .{self.name.value()});
}

pub fn bindWindow(self: *Wizard, window: *win.Window) void {
    self.window = window;
}

fn chooseFolder(self: *Wizard) !void {
    var host = self.app.dialogs();
    host.owner = self.window;
    host.title = UI.i18n.wide(messages.message(.select_parent_folder));
    const ws = &self.app.layer.ws;
    const a = self.app.allocator;
    const dir = self.path.value();
    const initial = if (std.fs.path.isAbsolute(dir)) dir else if (ws.remote() == null and ws.folders.paths.len != 0) ws.folders.paths[0] else ".";
    const paths = try UI.components.FilePicker.pick(host, a, .{
        .mode = .folder,
        .initial = initial,
        .title = "选择父目录",
        .accept_label = "使用此目录",
        .shortcuts = if (ws.remote() == null) ws.folders.paths else &.{},
        .file_icon = @import("../icons.zig").file,
    }) orelse return;
    defer UI.components.FilePicker.free(a, paths);
    try self.path.set(a, paths[0]);
    self.validation = .{};
    self.focus = .name;
    self.name.selectAll();
}

pub fn hasVariants(self: *const Wizard) bool {
    return templates[self.selected].choices.len > 1;
}

fn variant(self: *const Wizard) catalog.Variant {
    return if (templates[self.selected].kind == .java) self.java_variant else self.web_variant;
}

pub fn current(self: *const Wizard) catalog.Template {
    return templates[self.selected].variant(self.variant());
}

pub fn variantIndex(self: *const Wizard) usize {
    return switch (self.variant()) {
        .javascript, .gradle => 0,
        .typescript, .maven => 1,
    };
}

fn setVariant(self: *Wizard, index: usize) void {
    if (!self.hasVariants() or index > 1) return;
    if (templates[self.selected].kind == .java) {
        self.java_variant = if (index == 0) .gradle else .maven;
    } else {
        self.web_variant = if (index == 0) .javascript else .typescript;
    }
    self.focus = .variants;
}

/// Only the parent is editable. Keep the generated suffix out of selections
/// and of the directory passed to the project writer.
pub fn destination(self: *const Wizard, a: std.mem.Allocator) !Str {
    const dir = self.path.value();
    const name = self.name.value();
    if (dir.len == 0 or name.len == 0) return dir;
    const sep: Str = if (std.fs.path.isSep(dir[dir.len - 1])) "" else if (std.mem.findLastAny(u8, dir, "\\/")) |i| dir[i..][0..1] else &.{std.fs.path.sep};
    return std.mem.concat(a, u8, &.{ dir, sep, name });
}

fn submit(self: *Wizard) !bool {
    if (self.result != null) return true;
    self.result = catalog.createSelected(self.app.allocator, self.app.process.io, self.path.value(), self.name.value(), self.selected, self.variant()) catch |err| {
        const problem: Str = switch (err) {
            error.OutOfMemory => return err,
            error.InvalidProjectName => "请输入有效的项目名称",
            error.InvalidParentDirectory => "请选择已存在的绝对目录",
            error.PathAlreadyExists => "同名文件或目录已存在，请更换项目名称",
            error.AccessDenied, error.PermissionDenied => "无法写入该目录，请选择其他位置",
            error.NameTooLong => "项目路径过长，请缩短名称或路径",
            error.NoSpaceLeft => "可用磁盘空间不足",
            else => "未能创建项目，请检查名称和目录权限",
        };
        self.focus = if (err == error.PathAlreadyExists or err == error.InvalidProjectName) .name else .path;
        self.validation.reject(self.focus, problem);
        self.field().?.selectAll();
        return false;
    };
    return true;
}

fn field(self: *Wizard) ?*Field {
    return switch (self.focus) {
        .name => &self.name,
        .path => &self.path,
        else => null,
    };
}

pub fn editing(self: *const Wizard, action: Popup.Action) bool {
    return (action == .name and self.focus == .name) or (action == .path and self.focus == .path);
}

pub fn selectText(self: *Wizard, action: Popup.Action, x: f32, extend: bool) void {
    self.focus = if (action == .name) .name else .path;
    self.field().?.place(x, extend);
}

pub fn activate(self: *Wizard, action: Popup.Action, _: anytype, _: bool) !bool {
    switch (action) {
        .cancel, .close => return true,
        .accept => return self.submit(),
        .name, .path => {
            self.focus = if (action == .name) .name else .path;
            self.field().?.selectAll();
        },
        .entry => |i| if (i < templates.len) {
            self.select(i);
            self.focus = .name;
            self.name.selectAll();
        },
        .toggle => |index| self.setVariant(index),
        .custom => try self.chooseFolder(),
        else => {},
    }
    return false;
}

fn select(self: *Wizard, index: usize) void {
    self.selected = @min(templates.len - 1, index);
    if (self.focus == .variants and !self.hasVariants()) self.focus = .templates;
    self.reveal = true;
}

pub fn templateRow(index: usize) usize {
    return index + @as(usize, @backingInt(templates[index].group)) + 1;
}

fn page(self: *Wizard, down: bool) void {
    const distance = @max(1, self.rows -| 1);
    const start = templateRow(self.selected);
    var i = self.selected;
    if (down) {
        while (i + 1 < templates.len and templateRow(i) < start + distance) i += 1;
    } else {
        while (i > 0 and templateRow(i) > start -| distance) i -= 1;
    }
    self.select(i);
}

pub fn key(self: *Wizard, window: *win.Window, k: win.KeyEvent) !bool {
    const control = k.modifiers.control;
    const code = k.virtual_key;
    if (code == api.VK_ESCAPE) return true;
    if (code == api.VK_RETURN) {
        if (k.action != .press) return false;
        if (control) return self.submit();
        switch (self.focus) {
            .cancel => return true,
            .browse => try self.chooseFolder(),
            .templates, .variants => {
                self.focus = .name;
                self.name.selectAll();
            },
            else => return self.submit(),
        }
        return false;
    }
    if (code == api.VK_TAB) {
        const count = std.enums.values(Focus).len;
        const step: usize = if (k.modifiers.shift) count - 1 else 1;
        while (true) {
            self.focus = @fromBackingInt(@intCast((@as(usize, @backingInt(self.focus)) + step) % count));
            if (self.focus != .variants or self.hasVariants()) break;
        }
        if (self.field()) |f| f.selectAll();
        return false;
    }
    if (control and code == 'L') {
        self.focus = .path;
        self.path.selectAll();
        return false;
    }
    if (self.focus == .variants) switch (code) {
        api.VK_LEFT, api.VK_HOME => self.setVariant(0),
        api.VK_RIGHT, api.VK_END => self.setVariant(1),
        api.VK_SPACE => if (k.action == .press) self.setVariant(1 - self.variantIndex()),
        else => {},
    };
    switch (code) {
        api.VK_UP => self.select(self.selected -| 1),
        api.VK_DOWN => self.select(self.selected + 1),
        api.VK_PRIOR, api.VK_NEXT => self.page(code == api.VK_NEXT),
        else => if (self.field()) |f| {
            try f.key(self.app.allocator, window, k);
            if (code == api.VK_DELETE or code == api.VK_BACK or (control and (code == 'V' or code == 'X'))) self.validation = .{};
        } else if (self.focus == .templates) {
            if (code == api.VK_HOME) self.select(0);
            if (code == api.VK_END) self.select(templates.len - 1);
        },
    }
    return false;
}

pub fn textInput(self: *Wizard, input: anytype) !void {
    if (input.codepoint < 32) return;
    var bytes: [4]u8 = undefined;
    const n = try std.unicode.utf8Encode(input.codepoint, &bytes);
    const f = self.field() orelse {
        if (self.focus == .templates) {
            for (1..templates.len + 1) |step| {
                const i = (self.selected + step) % templates.len;
                if (std.ascii.startsWithIgnoreCase(UI.i18n.text(templates[i].label()), bytes[0..n])) {
                    self.select(i);
                    break;
                }
            }
        }
        return;
    };
    for (0..@min(input.repeat_count, 64)) |_| try f.insert(self.app.allocator, bytes[0..n]);
    self.validation = .{};
}

pub fn wheel(self: *Wizard, delta: i16) void {
    if (delta < 0) self.first = @min(row_count -| self.rows, self.first + 3) else self.first -|= 3;
    self.reveal = false;
}

pub fn paint(self: *Wizard, c: Popup.Canvas, b: ui.Rect) !void {
    try @import("new_project_paint.zig").draw(self, c, b);
}

test "inline destination follows edits without changing the folder or duplicating a separator" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var wizard: Wizard = .{ .app = undefined };
    try wizard.name.set(a, "星轨");
    try t.expectEqualStrings("", try wizard.destination(a));
    for ([_]struct { Str, Str }{
        .{ "E:\\", "E:\\星轨" },
        .{ "E:/src/", "E:/src/星轨" },
        .{ "E:/src", "E:/src/星轨" },
        .{ "\\\\server\\share", "\\\\server\\share\\星轨" },
        .{ "E:\\项目", "E:\\项目\\星轨" },
    }) |pair| {
        try wizard.path.set(a, pair[0]);
        try t.expectEqualStrings(pair[1], try wizard.destination(a));
        try t.expectEqualStrings(pair[0], wizard.path.selection());
    }
    try wizard.name.set(a, "tools");
    try t.expectEqualStrings("E:\\项目\\tools", try wizard.destination(a));
    try wizard.name.set(a, "");
    try t.expectEqualStrings("E:\\项目", try wizard.destination(a));
}

test "web and Java starter choices survive switching between project types" {
    const t = std.testing;
    var wizard: Wizard = .{ .app = undefined };
    for (templates, 0..) |template, i| {
        wizard.select(i);
        if (template.kind == .java) wizard.setVariant(1);
        if (template.framework == .react) wizard.setVariant(0);
    }
    for (templates, 0..) |template, i| {
        wizard.select(i);
        if (template.framework != null) {
            try t.expect(wizard.current().selected == .javascript);
        } else if (template.kind == .java) {
            try t.expect(wizard.current().selected == .maven);
        } else {
            try t.expect(!wizard.hasVariants() and wizard.focus != .variants);
        }
    }
}
