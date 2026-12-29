//! In-panel editor for workspace-local entries. Paths can point outside the
//! workspace and never mutate the file browser's own root list.
const translate = @import("../../strings.zig").tr;
const sharedText = @import("zide_ui").i18n.shared.tr;
const std = @import("std");
const UI = @import("zide_ui");
const m = @import("../../build/model.zig");
const dirs = @import("../../build/directories.zig");
const ui = @import("../interface.zig");
const Panel = @import("build.zig");
const App = @import("../app.zig");
const Layer = @import("../layers.zig").Layer;
const Builds = @import("actions.zig");
const Dialogs = @import("../dialogs.zig");
const Form = @This();
const rect = ui.rect;
const Str = m.Str;
const A = m.Allocator;
const path = std.fs.path;

pub const Kind = enum { none, custom, arguments, roots };
kind: Kind = .none,
mode: m.Mode = .build,
edit: ?usize = null,
fields: [5]UI.components.TextField = @splat(.{}),
bounds: [5]ui.Rect = @splat(.{}),
current: usize = 0,
scroll: @import("../panel_scroll.zig") = .{},
reveal: bool = false,

pub fn reset(self: *Form, a: A) void {
    for (&self.fields) |*f| f.deinit(a);
    self.* = .{};
}
pub fn count(self: *const Form) usize {
    return switch (self.kind) {
        .arguments => if (self.fields[1].path) 2 else 1,
        .custom => 5,
        .roots, .none => 0,
    };
}
pub fn field(self: *Form) *UI.components.TextField {
    return &self.fields[self.current];
}
pub fn begin(self: *Form, layer: *Layer, mode: m.Mode, kind: Kind, edit: ?usize) !void {
    const a = layer.allocator;
    const mgr = &layer.builds;
    const b = mgr.book() orelse return error.NoBuildEntry;
    self.reset(a);
    self.kind = kind;
    self.mode = mode;
    self.edit = edit;
    switch (kind) {
        .arguments => {
            const ctx = mgr.current() orelse return error.NoBuildEntry;
            self.fields[0].placeholder = switch (ctx.kind) {
                .cmake => "-DLLVM_ENABLE_PROJECTS=clang;mlir;lld",
                .zig => "-Dtarget=x86_64-windows-gnu",
                .gradle => "--offline -Pprofile=dev",
                .custom => "",
            };
            try self.fields[0].set(a, ctx.arguments);
            if (ctx.managed_variant) {
                self.fields[1].path = true;
                self.fields[1].placeholder = dirs.defaultName(ctx.config);
                try self.fields[1].set(a, dirs.value(b.settings, ctx.root, ctx.config));
            }
        },
        .custom => {
            const data: m.Custom = if (edit) |i| b.settings.commands[i] else .{
                .name = "",
                .cwd = if (mgr.current()) |ctx| ctx.root else b.base,
            };
            self.fields[1].path = true;
            self.fields[0].placeholder = "My Project";
            self.fields[2].placeholder = "cmake --build build";
            self.fields[3].placeholder = "ctest --test-dir build";
            self.fields[4].placeholder = "\"build/bin/demo.exe\" --verbose";
            for ([_]Str{ data.name, data.cwd, data.build, data.@"test", data.run }, 0..) |s, i| try self.fields[i].set(a, s);
        },
        else => {},
    }
    self.field().selectAll();
}
pub fn browse(self: *Form, app: *App) !void {
    const dir = self.fields[1].value();
    const root = if (self.kind == .arguments) (app.layer.builds.current() orelse return error.NoBuildEntry).root else app.layer.workingDirectory();
    const resolved = try path.resolveAlloc(app.allocator, &.{ root, dir });
    defer app.allocator.free(resolved);
    const initial = if (std.Io.Dir.cwd().statFile(app.process.io, resolved, .{})) |info| (if (info.kind == .directory) resolved else root) else |_| root;
    const picked = (try Dialogs.launchPath(app, initial, false)) orelse return;
    defer app.allocator.free(picked);
    try self.fields[1].set(app.allocator, picked);
}
fn update(layer: *Layer, a: A, settings: m.Settings, mode: m.Mode, key: Str) !void {
    const mgr = &layer.builds;
    if (mgr.busy() != null) return error.DiscoveryInProgress;
    const b = mgr.book() orelse return error.NoBuildEntry;
    try b.save(a, layer.output.build.io, settings);
    try mgr.refreshFor(layer.allocator, layer.output.build.io, Builds.scope(layer), mode, key);
}
pub fn attach(app: *App, mode: m.Mode) !void {
    var tmp = std.heap.ArenaAllocator.init(app.allocator);
    defer tmp.deinit();
    const a = tmp.allocator();
    const layer = app.layer;
    const b = layer.builds.book() orelse return error.NoBuildEntry;
    const initial = if (layer.builds.current()) |ctx| ctx.root else b.base;
    const picked = (try Dialogs.buildRoot(app, a, initial)) orelse return;
    var settings = b.settings;
    for (settings.paths) |p| if (m.samePath(try path.resolveAlloc(a, &.{ b.base, p }), picked)) return error.FolderAlreadyAdded;
    settings.paths = try std.mem.concat(a, Str, &.{ settings.paths, &.{picked} });
    try update(layer, a, settings, mode, "");
}
fn except(comptime T: type, a: A, items: []const T, i: usize) ![]const T {
    if (i >= items.len) return error.NoBuildEntry;
    return std.mem.concat(a, T, &.{ items[0..i], items[i + 1 ..] });
}
pub fn remove(layer: *Layer, mode: m.Mode, root: ?usize) !void {
    var tmp = std.heap.ArenaAllocator.init(layer.allocator);
    defer tmp.deinit();
    const a = tmp.allocator();
    const b = layer.builds.book() orelse return error.NoBuildEntry;
    var settings = b.settings;
    if (root) |i| {
        settings.paths = try except(Str, a, settings.paths, i);
    } else {
        const ctx = layer.builds.current() orelse return error.NoBuildEntry;
        settings.commands = try except(m.Custom, a, settings.commands, ctx.custom orelse return error.NoBuildEntry);
        if (m.eq(settings.active.key, ctx.key)) settings.active = .{};
    }
    try update(layer, a, settings, mode, "");
}

pub fn submit(self: *Form, app: *App) !void {
    var tmp = std.heap.ArenaAllocator.init(app.allocator);
    defer tmp.deinit();
    const a = tmp.allocator();
    const layer = app.layer;
    const mgr = &layer.builds;
    const b = mgr.book() orelse return error.NoBuildEntry;
    var settings = b.settings;
    var key: Str = "";
    switch (self.kind) {
        .custom => {
            var data: m.Custom = .{ .name = "", .cwd = "" };
            const values = [_]*Str{ &data.name, &data.cwd, &data.build, &data.@"test", &data.run };
            for (values, &self.fields) |dst, *f| dst.* = std.mem.trim(u8, f.value(), " \t");
            if (data.name.len == 0 or data.cwd.len == 0 or (data.build.len == 0 and data.@"test".len == 0 and data.run.len == 0)) {
                app.tell(true, "请填写名称、工作目录和至少一条命令", .{});
                return;
            }
            for (settings.commands, 0..) |old, i| if (self.edit != i and std.ascii.eqlIgnoreCase(old.name, data.name)) {
                app.tell(true, "已有同名命令", .{});
                return;
            };
            const dir = try path.resolveAlloc(a, &.{ b.base, data.cwd });
            if ((try std.Io.Dir.cwd().statFile(app.process.io, dir, .{})).kind != .directory) return error.NotDir;
            const ctx: m.Context = .{ .kind = .custom, .title = data.name, .root = dir, .custom = self.edit orelse settings.commands.len };
            key = try ctx.identity(a);
            if (self.edit) |i| {
                const old = mgr.current() orelse return error.NoBuildEntry;
                if (old.custom != i) return error.NoBuildEntry;
                const array = try a.dupe(m.Custom, settings.commands);
                array[i] = data;
                settings.commands = array;
                if (m.eq(settings.active.key, old.key)) {
                    settings.active.key = key;
                    if (settings.active.target.len != 0) settings.active.target = data.name;
                }
                for ([_]*m.Profiles{ &settings.run_configs, &settings.test_configs }) |profiles| {
                    const items = try a.dupe(m.Launch, profiles.items);
                    for (items) |*p| if (m.eq(p.key, old.key)) {
                        p.key = key;
                        if (p.target.len != 0) p.target = data.name;
                    };
                    profiles.items = items;
                }
            } else settings.commands = try std.mem.concat(a, m.Custom, &.{ settings.commands, &.{data} });
        },
        .arguments => {
            const ctx = mgr.current() orelse return error.NoBuildEntry;
            key = ctx.key;
            if (self.fields[1].path) {
                key = dirs.change(a, app.process.io, &settings, ctx, self.fields[1].value()) catch |err| switch (err) {
                    error.InvalidBuildDirectory, error.NotDir => return app.tell(true, "请选择独立的构建目录", .{}),
                    error.BuildDirectoryInUse => return app.tell(true, "构建目录已用于其他项目或配置", .{}),
                    else => return err,
                };
            }
            var opts: std.ArrayList(m.Options) = .empty;
            for (settings.options) |opt| if (!m.eq(opt.key, key)) try opts.append(a, opt);
            const args = std.mem.trim(u8, self.fields[0].value(), " \t");
            if (args.len > 0) try opts.append(a, .{ .key = key, .arguments = args });
            settings.options = opts.items;
        },
        else => return,
    }
    try update(layer, a, settings, self.mode, key);
    self.reset(app.allocator);
}
pub fn paint(self: *Form, panel: *Panel, c: ui.Canvas, b: ui.Rect, layer: *Layer, active: bool) !void {
    const book = layer.builds.book() orelse return;
    const colors = c.colors();
    const pad: f32 = @min(20, b.width / 16);
    const x = b.x + pad;
    const w = b.width - 2 * pad;
    const top = b.y + 12;
    const title = switch (self.kind) {
        .none => return,
        .custom => if (self.edit != null) translate(.edit_custom_command) else translate(.new_command),
        .arguments => translate(.configure_arguments),
        .roots => translate(.attached_directories),
    };
    try c.strong(rect(x, top, w - 32, 26), title, 15, colors.ink);
    try c.flatTool(rect(x + w - 26, top, 26, 24), panel.action(.cancel), .close, sharedText(.close), false);
    const hint = switch (self.kind) {
        .roots => translate(.detaching_keeps_files_and_workspace_folders_intact),
        .arguments => if (layer.builds.current().?.kind == .cmake) translate(.these_arguments_apply_to_cmake_configuration_reconfigure_after) else translate(.these_arguments_apply_to_task_discovery_and_execution),
        else => translate(.enter_an_executable_and_arguments_double_quote_paths),
    };
    try c.fittedTitle(rect(x, top + 29, w, 20), hint, 11.6, .ui, colors.sub);
    const view = rect(x, top + 58, w, @max(0, ui.bottom(b) - top - 113));
    const area = c.clipped(view);
    if (self.kind == .roots) {
        const y = try self.scroll.begin(area, panel.action(.form_scroll), view, ui.f(book.settings.paths.len) * 32);
        if (book.settings.paths.len == 0) try area.center(view, translate(.no_attached_directories), 12, colors.muted);
        for (book.settings.paths, 0..) |p, i| {
            const row = rect(x, y + ui.f(i) * 32, w - 12, 28);
            if (row.y > ui.bottom(view)) break;
            if (ui.bottom(row) < view.y) continue;
            try area.fittedTitle(rect(x, row.y, row.width - 34, 28), p, 12, .code, colors.sub);
            try area.flatTool(rect(ui.right(row) - 28, row.y, 28, 26), panel.action(.{ .detach = i }), .close, translate(.detach_directory), false);
        }
        try c.textButton(rect(x, ui.bottom(b) - 41, @min(134, w), 27), panel.action(.attach), .{ .label = "添加构建入口", .icon = .plus });
        return;
    }
    const labels = [_]Str{ "名称", "工作目录", "构建命令", "测试命令", "运行命令" };
    if (self.reveal) {
        const y = ui.f(self.current) * 60;
        self.scroll.offset = @max(0, @min(y, @max(self.scroll.offset, y + 56 - view.height)));
        self.reveal = false;
    }
    const y = try self.scroll.begin(area, panel.action(.form_scroll), view, ui.f(self.count()) * 60);
    for (0..self.count()) |i| {
        const line = y + ui.f(i) * 60;
        const box = rect(x, line + 21, @max(0, w - (if (i == 1) @as(f32, 46) else 12)), 29);
        if (c.interactive) self.bounds[i] = box;
        if (line > ui.bottom(view) or line + 55 < view.y) continue;
        const title_text = if (self.kind != .arguments) c.tr(labels[i]) else if (i == 1) translate(.build_directory) else translate(.extra_arguments);
        try area.label(rect(x + 2, line, w, 18), title_text, 12, colors.sub);
        var state = try area.state(box, panel.action(.{ .field = i }), "");
        state.focused = panel.focused and active and self.current == i;
        try self.fields[i].paint(area, box, state);
        if (i == 1) try area.flatTool(rect(ui.right(box) + 3, box.y, 30, 28), panel.action(.browse), .folder_open, translate(if (self.kind == .arguments) .choose_build_directory else .choose_working_directory), false);
    }
    const button = @min(96, w * 0.45);
    const bottom = ui.bottom(b) - 41;
    try c.textButton(rect(x + w - button, bottom, button, 27), panel.action(.save), .{ .label = "保存", .style = .primary });
    try c.textButton(rect(x + w - 2 * button - 6, bottom, button, 27), panel.action(.cancel), .{ .label = "取消" });
    if (self.edit != null and w > 284)
        try c.textButton(rect(x, bottom, 84, 27), panel.action(.remove), .{ .label = "移除命令", .style = .danger });
}
