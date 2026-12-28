//! Catalog browser for the program and test pages of the target dock.
const std = @import("std");
const Win = @import("win");
const api = Win.api;
const UI = @import("zide_ui");
const ui = @import("../interface.zig");
const m = @import("../../build/model.zig");
const Commands = @import("../../build/commands.zig");
const App = @import("../app.zig");
const Layer = @import("../layers.zig").Layer;
const Scroll = @import("../panel_scroll.zig");
const Builds = @import("actions.zig");
const Form = @import("build_form.zig");
const Panel = @This();
pub const Op = union(enum) {
    field: usize,
    clear,
    row: usize,
    run_row: usize,
    auxiliary,
    root: usize,
    profile: usize,
    pick_root,
    pick_profile,
    refresh,
    attach,
    manage,
    new_command,
    edit,
    remove,
    detach: usize,
    save,
    cancel,
    browse,
    form_scroll,
    list_scroll,
    roots_scroll,
    profiles_scroll,
    all,
    related,
    generator,
    query,
    configure,
    launch,
    build_default,
    run,
    stop,
    debug,
    test_all,
    pin,
    copy,
    show_output,
};
pub const Action = struct {
    mode: m.Mode,
    op: Op,
    pub fn scroll(self: Action) bool {
        return switch (self.op) {
            .form_scroll, .list_scroll, .roots_scroll, .profiles_scroll => true,
            else => false,
        };
    }
};
mode: m.Mode,
focused: bool = false,
box: UI.SearchBox = .{ .placeholder = "搜索…", .field = .{ .max_bytes = 1024 } },
bounds: ui.Rect = .{},
form: Form = .{},
roots: Scroll = .{},
scroll: Scroll = .{},
profiles: Scroll = .{},
root_chooser: bool = false,
profile_chooser: bool = false,
related: bool = false,
generator: bool = false,
show_auxiliary: bool = false,
auxiliary_count: usize = 0,
generation: u64 = 0,
rows: std.ArrayList(usize) = .empty,
dirty: bool = true,
selected: ?usize = null,
// The catalog replaces its arena after a scan. Remember a value, never
// a pointer into a target list owned by the previous catalog.
selected_id: ?u64 = null,
reveal: bool = false,
row_height: f32 = 26,
last_key: ?u64 = null,

pub fn reset(self: *Panel, a: m.Allocator) void {
    self.box.deinit(a);
    self.rows.deinit(a);
    self.form.reset(a);
    self.* = .{ .mode = self.mode };
}
pub fn setMode(self: *Panel, mode: m.Mode) void {
    if (self.mode == mode) return;
    self.mode = mode;
    self.related = false;
    self.generator = false;
    self.profile_chooser = false;
    self.root_chooser = false;
    _ = self.box.clear();
    self.changed();
}
pub fn follow(self: *Panel, pin: m.Pin) void {
    self.setMode(pin.mode);
    _ = self.box.clear();
    self.related = false;
    self.generator = pin.generator;
    self.changed();
}

pub fn action(self: *const Panel, op: Op) ui.Action {
    return .{ .build_item = .{ .mode = self.mode, .op = op } };
}
pub fn sameGroup(x: m.Context, y: m.Context) bool {
    if (x.kind != y.kind or !m.samePath(x.root, y.root) or x.custom != y.custom) return false;
    if (x.managed_variant or y.managed_variant) return x.managed_variant and y.managed_variant;
    return x.configured == y.configured and (!x.configured or m.samePath(x.binary, y.binary));
}
pub fn items(self: *const Panel, layer: *Layer) m.Targets {
    const mgr = &layer.builds;
    if (self.related) return mgr.owners(layer.ws.doc().path) orelse &.{};
    if (self.generator) return mgr.nativeTargets() orelse &.{};
    return (mgr.current() orelse return &.{}).list(self.mode);
}
pub fn selectedItem(self: *const Panel, layer: *Layer) ?m.Target {
    if (self.generation != layer.builds.generation) return null;
    const index = self.selected orelse return null;
    const list = self.items(layer);
    if (index >= list.len) return null;
    return list[index];
}
fn changed(self: *Panel) void {
    self.selected = null;
    self.selected_id = null;
    self.scroll.offset = 0;
    self.dirty = true;
}
fn targetId(item: m.Target) u64 {
    return std.hash.Wyhash.hash(item.number, item.name);
}
fn remember(self: *Panel, list: m.Targets) void {
    self.selected_id = if (self.selected) |i| targetId(list[i]) else null;
}
pub fn sync(self: *Panel, layer: *Layer) !void {
    const mgr = &layer.builds;
    const ctx = mgr.current() orelse {
        self.rows.clearRetainingCapacity();
        self.changed();
        self.last_key = null;
        self.generation = mgr.generation;
        return;
    };
    const b = mgr.book().?;
    if (self.generation != mgr.generation) {
        const identity = std.hash.Wyhash.hash(0, ctx.key);
        if (self.last_key != identity) {
            if (self.last_key != null) _ = self.box.clear();
            self.related = false;
            self.generator = false;
            self.profile_chooser = false;
            self.show_auxiliary = false;
            self.form.reset(layer.allocator);
            self.changed();
        }
        self.last_key = identity;
        self.generation = mgr.generation;
        self.dirty = true;
    }
    if (self.related and mgr.owners(layer.ws.doc().path) == null and mgr.busy() != .related) {
        self.related = false;
        self.changed();
    }
    if (self.generator and mgr.nativeTargets() == null and mgr.busy() != .generator) {
        self.generator = false;
        self.changed();
    }
    if (!self.dirty) return;
    self.rows.clearRetainingCapacity();
    const pin = b.settings.active;
    const query = std.mem.trim(u8, self.box.value(), " \t");
    const list = self.items(layer);
    const old_index = self.selected;
    const mixed = self.mode == .build and (ctx.kind == .zig or ctx.kind == .gradle);
    const same = (pin.mode == self.mode or mixed) and m.eq(pin.key, ctx.key) and pin.generator == self.generator;
    self.selected = try filter(layer.allocator, &self.rows, list, query, if (same) pin.target else "", ctx.zig_programs);
    self.auxiliary_count = 0;
    if (query.len == 0 and !self.related and !self.generator and self.mode == .build) {
        while (self.auxiliary_count < self.rows.items.len and list[self.rows.items[self.rows.items.len - self.auxiliary_count - 1]].auxiliary)
            self.auxiliary_count += 1;
        if (!self.show_auxiliary and self.auxiliary_count > 0) {
            const visible = self.rows.items.len - self.auxiliary_count;
            self.rows.shrinkRetainingCapacity(visible);
            if (self.selected) |id| if (list[id].auxiliary) {
                self.selected = null;
            };
        }
    }
    if (self.selected != null and pin.number != 0) {
        for (self.rows.items) |i| if (pin.matches(self.mode, ctx.key, list[i], self.generator)) {
            self.selected = i;
            break;
        };
    }
    self.reveal = self.selected != null;
    if (self.selected_id) |previous| {
        for (self.rows.items) |i| if (targetId(list[i]) == previous) {
            self.reveal = old_index != i;
            self.selected = i;
            break;
        };
    }
    if (self.selected == null and self.rows.items.len > 0 and (query.len != 0 or self.related or self.mode == .tests)) {
        self.selected = for (self.rows.items) |i| {
            if (!list[i].disabled) break i;
        } else self.rows.items[0];
        self.reveal = true;
    }
    self.remember(list);
    self.dirty = false;
}
pub fn paint(self: *Panel, c: ui.Canvas, b: ui.Rect, layer: *Layer, active: bool) !void {
    if (c.interactive) try self.sync(layer);
    try @import("build_paint.zig").paint(self, c.clipped(b), b, layer, active);
}
pub fn wheel(self: *Panel, p: ui.Point, delta: f32) void {
    if (self.form.kind != .none) return self.form.scroll.wheel(delta);
    if (self.roots.view.contains(p)) return self.roots.wheel(delta);
    if (self.profile_chooser) return self.profiles.wheel(delta);
    self.scroll.wheel(delta);
}
fn place(self: *Panel, i: usize, p: ui.Point, extend: bool) void {
    if (self.form.kind == .none) {
        self.box.place(self.bounds, p, extend);
    } else if (i < self.form.count()) {
        self.form.current = i;
        self.form.field().place(p.x - self.form.bounds[i].x, extend);
    }
}
pub fn press(self: *Panel, op: Op, p: ui.Point, extend: bool) void {
    switch (op) {
        .field => |i| self.place(i, p, extend),
        .list_scroll => self.scroll.press(p),
        .roots_scroll => self.roots.press(p),
        .profiles_scroll => self.profiles.press(p),
        .form_scroll => self.form.scroll.press(p),
        else => {},
    }
    self.focused = true;
}
pub fn drag(self: *Panel, op: Op, p: ui.Point) void {
    switch (op) {
        .field => |i| self.place(i, p, true),
        .list_scroll => self.scroll.drag(p),
        .roots_scroll => self.roots.drag(p),
        .profiles_scroll => self.profiles.drag(p),
        .form_scroll => self.form.scroll.drag(p),
        else => {},
    }
}
pub fn typeText(self: *Panel, app: *App, value: m.Str) !void {
    if (self.form.kind != .none) {
        if (self.form.count() > 0) _ = try self.form.field().typeText(app.allocator, value);
    } else if (!self.root_chooser and !self.profile_chooser and try self.box.typeText(app.allocator, value)) self.changed();
}
pub fn key(self: *Panel, app: *App, k: Win.KeyEvent) !bool {
    const code = k.virtual_key;
    if (k.modifiers.alt) return false;
    const ctrl = k.modifiers.control;
    if (ctrl and code != 'A' and code != 'C' and code != 'V' and code != 'X' and code != 'F') return false;
    if (code == api.VK_ESCAPE) {
        if (self.form.kind != .none or self.root_chooser or self.profile_chooser) {
            try self.act(app, .cancel);
        } else if (self.box.clear()) self.changed() else self.focused = false;
        return true;
    }
    if (self.form.kind != .none) {
        const count = self.form.count();
        if (count == 0) return true;
        switch (code) {
            api.VK_RETURN => try self.act(app, .save),
            api.VK_TAB => {
                self.form.current = (self.form.current + if (k.modifiers.shift) count - 1 else @as(usize, 1)) % count;
                self.form.reveal = true;
                self.form.field().selectAll();
            },
            else => try self.form.field().key(app.allocator, app.window, k),
        }
        return true;
    }
    if (self.profile_chooser or self.root_chooser) return true;
    if (ctrl and code == 'F') {
        self.box.field.selectAll();
        return true;
    }
    switch (code) {
        api.VK_RETURN => {
            try self.sync(app.layer);
            if (self.selectedItem(app.layer)) |t| try self.act(app, if (t.runnable or t.testing or self.mode == .tests) .run else .launch);
        },
        api.VK_UP, api.VK_DOWN, api.VK_PRIOR, api.VK_NEXT => {
            try self.sync(app.layer);
            const rows = self.rows.items;
            if (rows.len == 0) return true;
            const index = if (self.selected) |i| std.mem.findScalar(usize, rows, i) orelse 0 else 0;
            const page = @max(1, ui.index(self.scroll.view.height / self.row_height));
            self.selected = rows[
                switch (code) {
                    api.VK_UP => index -| 1,
                    api.VK_DOWN => if (self.selected == null) 0 else @min(index + 1, rows.len - 1),
                    api.VK_PRIOR => index -| page,
                    else => @min(index + page, rows.len - 1),
                }
            ];
            self.remember(self.items(app.layer));
            self.reveal = true;
        },
        else => {
            try self.box.field.key(app.allocator, app.window, k);
            if (code == api.VK_DELETE or code == api.VK_BACK or (ctrl and (code == 'X' or code == 'V'))) self.changed();
        },
    }
    return true;
}
pub fn preview(self: *const Panel, a: m.Allocator, layer: *Layer) !m.Str {
    const mgr = &layer.builds;
    const b = mgr.book() orelse return "";
    const ctx = mgr.current() orelse return "";
    const selected = self.selectedItem(layer);
    const op: Commands.Action = if (ctx.kind == .cmake and !ctx.configured)
        .configure
    else if (selected != null and selected.?.testing and !selected.?.disabled)
        .test_one
    else if (self.mode == .build)
        (if (ctx.custom != null and b.settings.commands[ctx.custom.?].build.len == 0) .run else .build)
    else if (selected != null and !selected.?.disabled)
        .test_one
    else if (ctx.tests_complete or ctx.kind == .custom)
        .test_all
    else
        .tests;
    const step = if (op == .build and ctx.kind == .zig and selected != null and selected.?.runnable and ctx.installedProgram(selected.?.name) == null) null else selected;
    const cmd = try Commands.make(a, b, ctx, op, step);
    return cmd.text(a);
}
fn activate(self: *Panel, layer: *Layer, item: ?m.Target) !void {
    const mgr = &layer.builds;
    const ctx = mgr.current() orelse return error.NoBuildEntry;
    if (item) |t| if (t.disabled) return error.TestDisabled;
    const pin = @import("../../build/target.zig").row(ctx, self.mode, item, self.generator);
    const previous = mgr.book().?.settings.active;
    if (previous.matches(pin.mode, ctx.key, item, self.generator) and previous.profile.len == 0 and previous.test_filter.len == 0) return;
    try mgr.activate(pin);
    self.generation = mgr.generation;
}

pub fn act(self: *Panel, app: *App, op: Op) anyerror!void {
    const layer = app.layer;
    const mgr = &layer.builds;
    if (layer.ws.remote() != null) return error.LocalBuildOnly;
    self.focused = true;
    // Input and command events can be delivered before the next paint.
    switch (op) {
        .launch, .run, .debug, .pin, .copy => try self.sync(layer),
        else => {},
    }
    switch (op) {
        .field, .list_scroll, .roots_scroll, .profiles_scroll, .form_scroll => return,
        .clear => {
            _ = self.box.clear();
            self.changed();
        },
        .cancel => {
            self.root_chooser = false;
            self.profile_chooser = false;
            self.form.reset(app.allocator);
        },
        .row, .run_row => |i| {
            if (i >= self.items(layer).len or self.generation != mgr.generation) return;
            const item = self.items(layer)[i];
            if (item.disabled) return;
            const mode = if (item.testing) m.Mode.tests else self.mode;
            if (op == .run_row and Builds.launchActive(layer, mode)) return Builds.stopLaunch(layer, mode);
            try self.activate(layer, item);
            self.selected = i;
            self.remember(self.items(layer));
            if (op == .run_row) try Builds.dispatch(app, .run);
        },
        .auxiliary => {
            self.show_auxiliary = !self.show_auxiliary;
            self.dirty = true;
        },
        .pick_root => self.root_chooser = !self.root_chooser,
        .pick_profile => {
            self.profile_chooser = !self.profile_chooser;
            self.profiles.offset = 0;
        },
        .root, .profile => |index| {
            if (mgr.busy() != null) return error.DiscoveryInProgress;
            mgr.select(index);
            self.profile_chooser = false;
            self.root_chooser = false;
            self.related = false;
            self.generator = false;
            _ = self.box.clear();
            self.changed();
        },
        .refresh => try Builds.refresh(layer),
        .attach => {
            try Form.attach(app, self.mode);
            self.root_chooser = false;
        },
        .manage => try self.form.begin(layer, self.mode, .roots, null),
        .new_command => try self.form.begin(layer, self.mode, .custom, null),
        .edit => {
            const ctx = mgr.current() orelse return error.NoBuildEntry;
            try self.form.begin(layer, self.mode, if (ctx.kind == .custom) .custom else .arguments, ctx.custom);
        },
        .remove => {
            try Form.remove(layer, self.mode, null);
            try self.act(app, .cancel);
        },
        .detach => |i| try Form.remove(layer, self.mode, i),
        .save => {
            try self.form.submit(app);
            self.root_chooser = false;
            self.profile_chooser = false;
        },
        .browse => try self.form.browse(app),
        .all => {
            self.related = false;
            self.generator = false;
            self.changed();
        },
        .generator => {
            if (mgr.nativeTargets() == null or self.generator) try mgr.probe(app.layers.storage, app.process.environ_map, .build);
            self.generator = true;
            self.related = false;
            self.changed();
        },
        .related => {
            const doc = layer.ws.doc();
            if (doc.untitled or doc.start_page) {
                app.tell(false, "未打开文件", .{});
                return;
            }
            if (mgr.owners(doc.path) == null) try mgr.related(doc.path);
            self.related = true;
            self.generator = false;
            self.changed();
        },
        .query => try mgr.probe(app.layers.storage, app.process.environ_map, self.mode),
        .configure => try Builds.configure(app),
        .launch, .run, .debug, .pin => {
            const item = self.selectedItem(layer);
            if (item == null and self.box.value().len != 0) return;
            if (self.mode == .tests and item == null and op != .pin) return error.SelectTest;
            try self.activate(layer, item);
            if (op == .pin) return app.tell(false, "已保存当前目标", .{});
            const task: m.Task = if (op == .debug) .debug else if (op == .run or self.mode == .tests or (item != null and item.?.testing)) .run else .build;
            try Builds.dispatch(app, task);
        },
        .build_default, .test_all => {
            try self.activate(layer, null);
            try Builds.dispatch(app, if (op == .test_all) .run else .build);
        },
        .copy => {
            var tmp = std.heap.ArenaAllocator.init(app.allocator);
            defer tmp.deinit();
            try app.put_text(app.window, app.allocator, try self.preview(tmp.allocator(), layer));
            app.tell(false, "已复制命令", .{});
        },
        .stop => {
            const selected = self.selectedItem(layer);
            Builds.stopLaunch(layer, if (selected != null and selected.?.testing) .tests else self.mode);
        },
        .show_output => app.selectItem(.output),
    }
}

/// Stable relevance buckets avoid sorting thousands of targets after every
/// keypress. In particular "mlir-opt" must never default to "install-mlir-opt".
fn filter(a: m.Allocator, out: *std.ArrayList(usize), list: m.Targets, query: m.Str, pin: m.Str, programs: []const m.ZigProgram) !?usize {
    var selected: ?usize = null;
    if (query.len == 0) {
        try out.ensureTotalCapacity(a, list.len);
        // Preserve source order within each category and keep full model
        // indices so probes, pins, the inspector and click handlers agree.
        for (0..4) |group| {
            for (list, 0..) |row, i| {
                const category: usize = if (row.auxiliary) 3 else if (row.testing) 1 else if (row.runnable) 0 else 2;
                if (group != category) continue;
                out.appendAssumeCapacity(i);
                if (m.eq(row.name, pin)) selected = i;
            }
        }
        return selected;
    }
    var tmp = std.heap.ArenaAllocator.init(a);
    defer tmp.deinit();
    var buckets: [4]std.ArrayList(usize) = @splat(.empty);
    for (list, 0..) |row, i| {
        const alias = if (row.runnable) m.Context.programLabel(programs, row.name) else "";
        const rank: usize = if (std.ascii.eqlIgnoreCase(row.name, query) or std.ascii.eqlIgnoreCase(alias, query)) 0 else if (std.ascii.startsWithIgnoreCase(row.name, query) or std.ascii.startsWithIgnoreCase(alias, query)) 1 else if (std.ascii.findIgnoreCase(row.name, query) != null or std.ascii.findIgnoreCase(alias, query) != null) 2 else if (std.ascii.findIgnoreCase(row.detail, query) != null) 3 else continue;
        try buckets[rank].append(tmp.allocator(), i);
    }
    for (buckets) |bucket| try out.appendSlice(a, bucket.items);
    return null;
}

test "exact target outranks an installation target and a pin during search" {
    var out: std.ArrayList(usize) = .empty;
    defer out.deinit(std.testing.allocator);
    const targets = [_]m.Target{ .{ .name = "install-mlir-opt" }, .{ .name = "mlir-opt-tools" }, .{ .name = "mlir-opt" } };
    _ = try filter(std.testing.allocator, &out, &targets, "MLIR-OPT", targets[0].name, &.{});
    try std.testing.expectEqualSlices(usize, &.{ 2, 1, 0 }, out.items);
}

test "a displayed application name is searchable, with launchable steps first" {
    const t = std.testing;
    var out: std.ArrayList(usize) = .empty;
    defer out.deinit(t.allocator);
    const targets = [_]m.Target{ .{ .name = "install" }, .{ .name = "test", .testing = true }, .{ .name = "run", .runnable = true } };
    const selected = try filter(t.allocator, &out, &targets, "", "test", &.{.{ .name = "Orbit", .step = "run" }});
    try t.expectEqual(1, selected.?);
    try t.expectEqualSlices(usize, &.{ 2, 1, 0 }, out.items);
    out.clearRetainingCapacity();
    _ = try filter(t.allocator, &out, &targets, "orb", "", &.{.{ .name = "Orbit", .step = "run" }});
    try t.expectEqualSlices(usize, &.{2}, out.items);
}
