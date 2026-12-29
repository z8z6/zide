//! Run and debug configuration editor for both program and test targets.
//! Draft text belongs to the dock, so rescanning the catalog cannot dangle
//! references, and switching output channels never touches unsaved fields.
const translate = @import("../../strings.zig").tr;
const std = @import("std");
const UI = @import("zide_ui");
const Win = @import("win");
const api = Win.api;
const ui = @import("../interface.zig");
const m = @import("../../build/model.zig");
const Launch = @import("../../build/launch.zig");
const Panel = @This();
const App = @import("../app.zig");
const Layer = @import("../layers.zig").Layer;
const Scroll = @import("../panel_scroll.zig");
const Builds = @import("actions.zig");
const Dialogs = @import("../dialogs.zig");
const Str = m.Str;
const A = m.Allocator;
pub const Op = union(enum) {
    duplicate,
    before_build,
    pick_link,
    pick_build,
    debug,
    choose,
    add,
    linked,
    all,
    row: usize,
    field: usize,
    browse_program,
    browse_dir,
    save,
    start,
    stop,
    revert,
    remove,
    list_scroll,
    form_scroll,
};
pub const Action = struct {
    kind: m.LaunchKind,
    op: Op,
    pub fn scroll(self: Action) bool {
        return self.op == .form_scroll or self.op == .list_scroll;
    }
};
pub const name = 0;
pub const program = 1;
pub const arguments = 2;
pub const cwd = 3;
pub const env = 4;
pub const build = 5;

kind: m.LaunchKind,
focused: bool = false,
editing: bool = false,
choose: bool = false,
confirm_remove: bool = false,
original: Str = "",
key_id: Str = "",
target: Str = "",
number: usize = 0,
before_build: bool = false,
revision: u64 = 0,
initial: ?u64 = null,
fields: [6]UI.components.TextField = @splat(.{}),
bounds: [6]ui.Rect = @splat(.{}),
current: usize = 0,
list: Scroll = .{},
form: Scroll = .{},
reveal: bool = false,

pub fn reset(self: *Panel, a: A) void {
    for (&self.fields) |*f| f.deinit(a);
    a.free(self.original);
    a.free(self.key_id);
    a.free(self.target);
    self.* = .{ .kind = self.kind };
}
pub fn action(self: *const Panel, op: Op) ui.Action {
    return .{ .launch_item = .{ .kind = self.kind, .op = op } };
}
pub fn linked(self: *const Panel) bool {
    return self.key_id.len != 0;
}
pub fn field(self: *Panel) *UI.components.TextField {
    return &self.fields[self.current];
}
fn value(self: *const Panel, i: usize) Str {
    return std.mem.trim(u8, self.fields[i].value(), " \t");
}
pub fn draft(self: *const Panel) m.Launch {
    return .{
        .name = self.value(name),
        .program = self.value(program),
        .arguments = self.value(arguments),
        .cwd = self.value(cwd),
        .environment = self.value(env),
        .key = self.key_id,
        .target = self.target,
        .number = self.number,
        .before_build = self.before_build,
        .build_target = self.value(build),
    };
}
// Compare with the values loaded into the form. A new catalog may already
// refer to another variant by the time we check for unsaved edits.
fn fingerprint(self: *const Panel) u64 {
    var hash = std.hash.Wyhash.init(@backingInt(self.kind));
    std.hash.autoHashStrat(&hash, self.draft(), .Deep);
    return hash.final();
}
pub fn dirty(self: *const Panel) bool {
    return self.editing and (self.initial == null or self.initial.? != self.fingerprint());
}
fn load(self: *Panel, a: A, profile: m.Launch, saved: bool) !void {
    const list = self.list;
    const focused = self.focused;
    self.reset(a);
    errdefer self.reset(a);
    self.list = list;
    self.focused = focused;
    if (saved) self.original = try a.dupe(u8, profile.name);
    self.key_id = try a.dupe(u8, profile.key);
    self.target = try a.dupe(u8, profile.target);
    self.number = profile.number;
    self.before_build = profile.before_build;
    for (&self.fields, [_]Str{ profile.name, profile.program, profile.arguments, profile.cwd, profile.environment, profile.build_target }, 0..) |*input, text, i| {
        input.max_bytes = if (i == name) 192 else 8192;
        input.path = i == program or i == cwd;
        try input.set(a, text);
    }
    self.fields[name].placeholder = if (self.kind == .run) "My CLI" else "Unit tests";
    self.fields[program].placeholder = if (self.kind == .run) "build/bin/example.exe" else "ctest";
    self.fields[arguments].placeholder = if (self.kind == .run) "--verbose" else "--output-on-failure";
    self.fields[env].placeholder = "MODE=dev; LOG_LEVEL=info";
    self.editing = true;
    self.current = if (saved) arguments else name;
    if (!saved) self.field().selectAll();
    if (saved) self.initial = self.fingerprint();
}
pub fn sync(self: *Panel, layer: *Layer) !void {
    const book = layer.builds.book() orelse return;
    if (self.editing and (self.revision == layer.builds.choice_revision or self.dirty())) return;
    const pin = book.settings.active;
    if (book.settings.currentProfile()) |profile| {
        self.kind = pin.kind();
        try self.load(layer.allocator, profile, true);
    } else if (!pin.empty() and !pin.generator and pin.profile.len == 0 and (pin.target.len > 0 or pin.mode == .tests)) {
        // An unconfigured selection gets a preview, never an unrelated
        // previously edited profile. Applying it creates the named entry.
        const active = @import("../../build/target.zig").resolve(book, null) catch null;
        if (active) |target_info| {
            self.kind = pin.kind();
            try self.seed(layer, target_info.ctx.?, target_info.item);
            self.initial = self.fingerprint();
        } else self.reset(layer.allocator);
    } else if (!self.editing) {
        if (book.settings.profiles(self.kind).items.len == 0) self.kind = if (self.kind == .tests) .run else .tests;
        if (book.settings.profiles(self.kind).selected()) |profile| try self.load(layer.allocator, profile, true);
    }
    self.revision = layer.builds.choice_revision;
}

pub fn link(self: *Panel, a: A, ctx: ?m.Context, item: ?m.Target) !void {
    const entry_key = try a.dupe(u8, if (ctx) |c| c.key else "");
    errdefer a.free(entry_key);
    const label = try a.dupe(u8, if (item) |t| t.name else "");
    errdefer a.free(label);
    try self.fields[build].set(a, "");
    a.free(self.target);
    a.free(self.key_id);
    self.target = label;
    self.key_id = entry_key;
    self.number = if (item) |t| t.number else 0;
    self.before_build = defaultBuild(ctx, item, self.kind);
    self.current = arguments;
    self.focused = true;
}
fn defaultBuild(ctx: ?m.Context, item: ?m.Target, kind: m.LaunchKind) bool {
    const context = ctx orelse return false;
    if (context.kind != .cmake) return false;
    const t = item orelse return false;
    if (kind == .run) return true;
    return if (t.test_info) |info| info.build_target.len != 0 else false;
}
fn selectPage(self: *Panel, app: *App, profiles: bool) void {
    app.layer.targets.page(if (profiles) null else self.kind.mode());
    self.choose = false;
    app.selectItem(.targets);
}
fn fromTarget(self: *Panel, app: *App, all: bool) !void {
    const layer = app.layer;
    const panel = &layer.targets.browser;
    panel.setMode(self.kind.mode());
    try panel.sync(layer);
    const ctx = layer.builds.current() orelse return error.NoBuildEntry;
    const item = if (all) null else panel.selectedItem(layer);
    if (self.kind == .run) {
        if (ctx.kind == .custom) {
            if (layer.builds.book().?.settings.commands[ctx.custom.?].run.len == 0) return error.MissingCommand;
        } else if (item == null or (!item.?.runnable and layer.builds.artifact(ctx, item.?) == null)) {
            self.selectPage(app, false);
            app.tell(false, "请先选择可运行的项目目标", .{});
            return;
        }
    } else if (!all and (item == null or item.?.disabled)) {
        self.selectPage(app, false);
        app.tell(false, "请先选择可用的测试用例", .{});
        return;
    }
    if (ctx.kind == .cmake and !ctx.configured) return error.ConfigureProjectFirst;
    try self.seed(layer, ctx, item);
    self.selectPage(app, true);
}
fn seed(self: *Panel, layer: *Layer, ctx: m.Context, item: ?m.Target) !void {
    const t = if (item) |target_item| target_item.name else "";
    var title: [320]u8 = undefined;
    const label = if (t.len != 0) t else if (self.kind == .run) ctx.title else std.fmt.bufPrint(&title, "{s} · {s}", .{ ctx.title, translate(.run_all) }) catch ctx.title;
    try self.load(layer.allocator, .{ .name = label, .key = ctx.key, .target = t, .number = if (item) |target_item| target_item.number else 0, .before_build = defaultBuild(ctx, item, self.kind) }, false);
}
fn save(self: *Panel, app: *App, remove: bool) !void {
    const mgr = &app.layer.builds;
    const book = mgr.book() orelse return error.NoWorkspace;
    const profile = self.draft();
    if (!remove) {
        try Launch.validate(profile);
        if (profile.key.len != 0 and book.find(profile.key) == null) return error.MissingBuildEntry;
    }
    var scratch = std.heap.ArenaAllocator.init(app.allocator);
    defer scratch.deinit();
    const updated = try book.settings.profiles(self.kind).update(scratch.allocator(), self.original, if (remove) null else profile);
    try mgr.saveProfiles(self.kind, updated);
    self.reset(app.allocator);
    try self.sync(app.layer);
    self.focused = true;
}
fn browse(self: *Panel, app: *App, is_program: bool) !void {
    const book = app.layer.builds.book() orelse return error.NoWorkspace;
    var tmp = std.heap.ArenaAllocator.init(app.allocator);
    defer tmp.deinit();
    var initial = Launch.directory(tmp.allocator(), book, self.draft()) catch book.base;
    const dir = std.Io.Dir.cwd().statFile(app.process.io, initial, .{}) catch null;
    if (dir == null or dir.?.kind != .directory) initial = book.base;
    const picked = (try Dialogs.launchPath(app, initial, is_program)) orelse return;
    defer app.allocator.free(picked);
    try self.fields[if (is_program) program else cwd].set(app.allocator, picked);
    if (is_program and self.value(name).len == 0) try self.fields[name].set(app.allocator, std.fs.path.stem(picked));
}
pub fn act(self: *Panel, app: *App, op: Op) anyerror!void {
    return self.actAs(app, self.kind, op);
}
pub fn actAs(self: *Panel, app: *App, kind: m.LaunchKind, op: Op) anyerror!void {
    if (app.layer.ws.remote() != null) return error.LocalBuildOnly;
    const book = app.layer.builds.book() orelse return error.NoWorkspace;
    const profiles = book.settings.profiles(kind);
    if (op != .remove) self.confirm_remove = false;
    // Keep unfinished fields when switching between docks. Only ask when the
    // user is replacing a non-empty draft within this configuration editor.
    const replace = switch (op) {
        .add, .linked, .all, .row => true,
        else => false,
    };
    if (replace and self.dirty()) {
        const edited = self.original.len != 0 or self.linked() or for (&self.fields) |*input| {
            if (input.value().len > 0) break true;
        } else false;
        if (edited and !try @import("../confirmation.zig").confirm(app, .{
            .title = "放弃配置修改？",
            .detail = self.value(name),
            .hint = "切换后会丢失尚未保存的配置修改。",
            .accept = "放弃修改",
            .danger = true,
        })) return;
    }
    if (!replace and self.kind != kind) return;
    const previous = self.kind;
    self.kind = kind;
    errdefer self.kind = previous;
    switch (op) {
        .before_build => if (self.linked()) {
            self.before_build = !self.before_build;
        },
        .pick_link, .pick_build => {
            for (app.controls.hits.items) |hit| {
                if (self.action(op).same(hit.action)) {
                    app.openOverlay(if (op == .pick_link) .link_pick else .build_pick, .{ .x = hit.bounds.x, .y = ui.bottom(hit.bounds) + 3 });
                    return;
                }
            }
        },
        .duplicate => {
            if (!self.editing) return;
            const label = self.value(name);
            var buf: [256]u8 = undefined;
            var n: usize = 2;
            while (true) : (n += 1) {
                const new_name = try std.fmt.bufPrint(&buf, "{s} ({d})", .{ label, n });
                if (profiles.find(new_name) == null) {
                    try self.fields[name].set(app.allocator, new_name);
                    break;
                }
            }
            app.allocator.free(self.original);
            self.original = "";
            self.initial = null;
            self.current = name;
            self.field().selectAll();
            self.choose = false;
            self.reveal = true;
        },
        .choose => self.choose = !self.choose,
        .linked, .all => {
            try self.fromTarget(app, op == .all);
            if (!app.layer.targets.configuring) self.kind = previous;
            return;
        },
        .add => {
            try self.load(app.allocator, .{ .name = "" }, false);
            self.selectPage(app, true);
        },
        .row => |i| {
            if (i >= profiles.items.len) {
                self.kind = previous;
                return;
            }
            const profile = profiles.items[i];
            try app.layer.builds.activate(.configured(kind, profile));
            try self.load(app.allocator, profile, true);
            self.revision = app.layer.builds.choice_revision;
        },
        .browse_program, .browse_dir => try self.browse(app, op == .browse_program),
        .stop => Builds.stopLaunch(app.layer, kind.mode()),
        .save, .start, .debug => {
            if (!self.editing) return;
            if (self.original.len == 0 or self.dirty() or book.settings.active.kind() != self.kind or !m.eq(book.settings.active.profile, self.original)) {
                self.save(app, false) catch |err| switch (err) {
                    error.MissingConfigurationName => return app.tell(true, "请填写配置名称", .{}),
                    error.DuplicateConfigurationName => return app.tell(true, "已有同名配置", .{}),
                    error.MissingProgram => return app.tell(true, "请选择程序或填写可执行文件名", .{}),
                    error.InvalidEnvironment => return app.tell(true, "环境变量应为 名称=值，多项用分号分隔", .{}),
                    else => return err,
                };
            }
            switch (op) {
                .start => try Builds.dispatch(app, .run),
                .debug => try Builds.dispatch(app, .debug),
                else => app.tell(false, "配置已保存", .{}),
            }
        },
        .revert => {
            self.reset(app.allocator);
            try self.sync(app.layer);
        },
        .remove => {
            if (!self.confirm_remove) {
                self.confirm_remove = true;
                return;
            }
            try self.save(app, true);
        },
        .field, .list_scroll, .form_scroll => {},
    }
    self.focused = true;
}
pub fn press(self: *Panel, op: Op, p: ui.Point, extend: bool) void {
    switch (op) {
        .field => |i| {
            if (i >= self.fields.len) return;
            self.current = i;
            self.field().place(p.x - self.bounds[i].x, extend);
        },
        .list_scroll => self.list.press(p),
        .form_scroll => self.form.press(p),
        else => {},
    }
    self.focused = true;
}
pub fn drag(self: *Panel, op: Op, p: ui.Point) void {
    switch (op) {
        .field => |i| if (i == self.current) self.field().place(p.x - self.bounds[i].x, true),
        .list_scroll => self.list.drag(p),
        .form_scroll => self.form.drag(p),
        else => {},
    }
}
pub fn wheel(self: *Panel, p: ui.Point, delta: f32) void {
    if (self.list.view.contains(p)) self.list.wheel(delta) else self.form.wheel(delta);
}
pub fn typeText(self: *Panel, app: *App, text: Str) !void {
    if (!self.editing or self.choose) return;
    self.confirm_remove = false;
    _ = try self.field().typeText(app.allocator, text);
}
pub fn key(self: *Panel, app: *App, k: Win.KeyEvent) !bool {
    const code = k.virtual_key;
    const ctrl = k.modifiers.control;
    if (k.modifiers.alt) return false;
    if (ctrl and code != 'A' and code != 'C' and code != 'V' and code != 'X' and code != 'S' and code != api.VK_RETURN) return false;
    if (code == api.VK_ESCAPE) {
        if (self.choose or self.confirm_remove) {
            self.choose = false;
            self.confirm_remove = false;
        } else try self.act(app, .revert);
        return true;
    }
    if (self.choose or !self.editing) return true;
    self.confirm_remove = false;
    switch (code) {
        api.VK_TAB => {
            const step: usize = if (k.modifiers.shift) self.fields.len - 1 else 1;
            self.current = (self.current + step) % self.fields.len;
            if (!self.linked() and self.current == build) self.current = (self.current + step) % self.fields.len;
            self.reveal = true;
            self.field().selectAll();
        },
        api.VK_RETURN => try self.act(app, if (ctrl) .start else .save),
        else => if (ctrl and code == 'S') try self.act(app, .save) else try self.field().key(app.allocator, app.window, k),
    }
    return true;
}
pub fn paint(self: *Panel, canvas: ui.Canvas, b: ui.Rect, layer: *Layer, active: bool) !void {
    try @import("launch_paint.zig").paint(self, canvas, b, layer, active);
}
