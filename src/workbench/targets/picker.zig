//! Virtualized target menus with keyboard type-ahead. Retain indexes only for one
//! catalog generation. Names always come from the current snapshot.
const translate = @import("../../strings.zig").tr;
const std = @import("std");
const ui = @import("../interface.zig");
const App = @import("../app.zig");
const Layer = @import("../layers.zig").Layer;
const Strip = @import("strip.zig");
const Overlay = @import("../overlay.zig");
const m = @import("../../build/model.zig");
const Target = @import("../../build/target.zig");
const rect = ui.rect;
const Str = m.Str;
const Picker = @This();

const Row = struct {
    kind: enum { profile, target, variant, standalone, auto, suite, default },
    mode: m.Mode = .build,
    index: usize = 0,
    fn category(self: Row) m.LaunchKind {
        return if (self.mode == .tests) .tests else .run;
    }
    fn profile(self: Row, b: *const m.Catalog) m.Launch {
        return b.settings.profiles(self.category()).items[self.index];
    }
    fn display(self: Row, b: *const m.Catalog, context: ?m.Context) Str {
        const tr = @import("zide_ui").i18n.text;
        return switch (self.kind) {
            .profile => self.profile(b).name,
            .variant => Strip.variant(b.entries.items[self.index]),
            .target => if (self.mode == .build) context.?.label(context.?.targets[self.index].name) else context.?.tests[self.index].name,
            .auto => tr("自动匹配构建目标"),
            .standalone => tr("独立程序"),
            .suite => tr("全部测试"),
            .default => tr("默认构建"),
        };
    }
};
rows: std.ArrayList(Row) = .empty,
generation: ?u64 = null,
page_size: usize = 12,
last_typed: f32 = 0,
mode: Overlay.Mode = .none,
entry: ?usize = null,

pub fn deinit(self: *Picker, a: m.Allocator) void {
    self.rows.deinit(a);
    self.* = .{};
}
fn source(layer: *const Layer, mode: Overlay.Mode, b: *const m.Catalog) ?usize {
    const mgr = &layer.builds;
    const editor = &layer.targets.editor;
    if (mode == .variant_pick and !b.settings.active.empty() and b.settings.active.key.len == 0) return null;
    if (mode == .link_pick or mode == .build_pick) {
        if (b.find(editor.key_id)) |i| return i;
    } else if (b.find(b.settings.active.key)) |i| return i;
    return if (mgr.index < b.entries.items.len) mgr.index else null;
}
pub fn sync(self: *Picker, app: *App) !void {
    const o = &app.overlay;
    const layer = app.layer;
    const mgr = &layer.builds;
    const book = mgr.book() orelse {
        self.generation = null;
        self.rows.clearRetainingCapacity();
        o.count = 0;
        return;
    };
    const entry = source(layer, o.mode, book);
    if (self.generation == mgr.generation and self.mode == o.mode and self.entry == entry and o.count == self.rows.items.len) return;
    const cur = if (entry) |i| book.entries.items[i] else null;
    self.generation = null;
    self.rows.clearRetainingCapacity();
    const a = layer.allocator;
    if (o.mode == .variant_pick) {
        if (cur) |ctx| {
            for (book.entries.items, 0..) |value, i| {
                if (value.kind != ctx.kind or !m.samePath(value.root, ctx.root) or value.custom != ctx.custom) continue;
                // Keep unconfigured variants reachable. Selecting Release
                // after the first Debug run should not require a new project.
                const row: Row = .{ .kind = .variant, .index = i };
                try self.rows.append(a, row);
            }
        }
    } else {
        if (o.mode == .target_pick) {
            for ([_]m.LaunchKind{ .run, .tests }) |kind| {
                for (0..book.settings.profiles(kind).items.len) |i| {
                    try self.rows.append(a, .{ .kind = .profile, .mode = kind.mode(), .index = i });
                }
            }
        } else if (o.mode == .link_pick) {
            try self.rows.append(a, .{ .kind = .standalone });
        } else try self.rows.append(a, .{ .kind = .auto });
        if (cur) |ctx| {
            const building = o.mode == .build_pick;
            const linking = o.mode == .link_pick;
            const tests = layer.targets.editor.kind == .tests;
            // Put runnable programs and tests ahead of helper targets.
            if (!building and (!linking or !tests)) {
                for (ctx.targets, 0..) |item, i| if (item.runnable and !item.testing and !item.disabled)
                    try self.rows.append(a, .{ .kind = .target, .index = i });
            }
            if (!building and (!linking or tests)) {
                for (ctx.tests, 0..) |item, i| {
                    if (!item.disabled) try self.rows.append(a, .{ .kind = .target, .mode = .tests, .index = i });
                }
                if (ctx.kind != .custom and (ctx.kind == .cmake or ctx.tests.len != 0)) try self.rows.append(a, .{ .kind = .suite, .mode = .tests });
            }
            if (o.mode == .target_pick and ctx.kind != .custom) try self.rows.append(a, .{ .kind = .default });
            if (!linking or !tests) {
                for (ctx.targets, 0..) |item, i| {
                    if (!building and (item.testing or item.runnable)) continue;
                    if (o.mode == .target_pick and item.auxiliary and !book.settings.active.matches(.build, ctx.key, item, false)) continue;
                    if (!item.disabled) try self.rows.append(a, .{ .kind = .target, .index = i });
                }
            }
        }
    }
    self.entry = entry;
    self.mode = o.mode;
    self.generation = mgr.generation;
    o.count = self.rows.items.len;
    o.selected = 0;
    o.first = 0;
    o.len = 0;
    for (self.rows.items, 0..) |row, i| {
        if (isCurrent(row, book, cur, layer, o.mode)) {
            o.selected = i;
            o.first = i -| (self.page_size / 2);
            break;
        }
    }
}

// Type-ahead moves focus within the original list. It never hides entries
// or changes the row that a pointer click refers to.
pub fn typeAhead(self: *Picker, app: *App, text: Str) !void {
    try self.sync(app);
    const o = &app.overlay;
    const book = app.layer.builds.book() orelse return;
    const ctx = if (self.entry) |i| book.entries.items[i] else null;
    const now = app.time();
    if (now - self.last_typed > 1.1) o.len = 0;
    self.last_typed = now;
    if (text.len == 0 or text[0] < 32 or o.len + text.len > o.query.len) return;
    @memcpy(o.query[o.len..][0..text.len], text);
    o.len += text.len;
    var first_prefix: ?usize = null;
    for (self.rows.items, 0..) |row, i| {
        const name = row.display(book, ctx);
        const id = if (row.kind == .target) ctx.?.list(row.mode)[row.index].name else name;
        if (std.ascii.eqlIgnoreCase(name, o.value()) or std.ascii.eqlIgnoreCase(id, o.value())) {
            o.selected = i;
            return;
        }
        if (first_prefix == null and (std.ascii.startsWithIgnoreCase(name, o.value()) or std.ascii.startsWithIgnoreCase(id, o.value()))) first_prefix = i;
    }
    if (first_prefix) |i| o.selected = i else o.len = 0;
}

pub fn pick(self: *Picker, app: *App, index: usize) !void {
    const o = &app.overlay;
    const layer = app.layer;
    const mgr = &layer.builds;
    if (!o.targetMenu() or index >= self.rows.items.len or o.mode != self.mode) return;
    if (self.generation != mgr.generation) return error.ConfigurationChanged;
    const book = mgr.book() orelse return error.NoWorkspace;
    const row = self.rows.items[index];
    const ctx = if (self.entry) |i| book.entries.items[i] else null;
    const item = if (row.kind == .target) ctx.?.list(row.mode)[row.index] else null;
    const editor = &layer.targets.editor;
    if (o.mode == .link_pick or o.mode == .build_pick) {
        if (o.mode == .link_pick) {
            try editor.link(app.allocator, if (row.kind == .standalone) null else ctx, item);
        } else {
            const build = @import("launch.zig").build;
            try editor.fields[build].set(app.allocator, if (item) |target| target.name else "");
            editor.current = build;
            editor.before_build = true;
        }
        o.close();
        editor.focused = true;
    } else {
        switch (row.kind) {
            .variant => try mgr.changeVariant(row.index),
            .profile => try mgr.activate(.configured(row.category(), row.profile(book))),
            .target, .suite, .default => try mgr.activate(Target.row(ctx.?, row.mode, item, false)),
            else => return,
        }
        o.close();
        layer.targets.browser.follow(book.settings.active);
        if (layer.frame.dock.isActive(.targets)) layer.targets.focus(true);
    }
    app.desk.invalidate();
}

fn isCurrent(row: Row, b: *const m.Catalog, ctx: ?m.Context, layer: *const Layer, mode: Overlay.Mode) bool {
    const editor = &layer.targets.editor;
    if (mode == .build_pick) {
        const name = editor.draft().build_target;
        return if (row.kind == .auto) name.len == 0 else m.eq(name, ctx.?.targets[row.index].name);
    }
    if (row.kind == .standalone) return editor.key_id.len == 0;
    const pin: m.Pin = if (mode == .link_pick)
        .{ .mode = editor.kind.mode(), .key = editor.key_id, .target = editor.target, .number = editor.number }
    else
        b.settings.active;
    return switch (row.kind) {
        .variant => ctx != null and m.eq(ctx.?.key, b.entries.items[row.index].key),
        .profile => pin.kind() == row.category() and m.eq(pin.profile, row.profile(b).name),
        .target => pin.profile.len == 0 and pin.matches(row.mode, ctx.?.key, ctx.?.list(row.mode)[row.index], false),
        .suite, .default => pin.profile.len == 0 and pin.matches(row.mode, ctx.?.key, null, false),
        else => false,
    };
}

pub fn paint(self: *Picker, app: *App, c: ui.Canvas) !void {
    const o = &app.overlay;
    try self.sync(app);
    const colors = c.colors();
    const layer = app.layer;
    const mgr = &layer.builds;
    const variant = o.mode == .variant_pick;
    const linked = o.mode == .link_pick or o.mode == .build_pick;
    const w = @min(if (variant) @as(f32, 324) else 398, c.clip.width - 14);
    const h: f32 = 29;
    const tail: f32 = if (linked) 7 else 42;
    const head: f32 = 6;
    const available = @max(0, c.clip.height - head - tail - 16);
    const limit = std.math.clamp(ui.index(available / h), 1, 12);
    const n = @min(limit, @max(1, o.count));
    self.page_size = n;
    const height = head + ui.f(n) * h + tail;
    const x = std.math.clamp(o.origin.x, c.clip.x + 7, ui.right(c.clip) - w - 7);
    const y = @max(c.clip.y + 5, @min(o.origin.y, ui.bottom(c.clip) - height - 7));
    const box = rect(x, y, w, height);
    o.bounds = box;
    c.controls.modal();
    _ = try c.hit(c.clip, .cmd(.dismiss), "");
    try c.menuSurface(box, 6);
    _ = try c.hit(box, .block, "");
    const view = rect(x + 5, y + head, w - 10, ui.f(n) * h);
    const area = c.clipped(view);
    const context = if (self.entry) |i| mgr.book().?.entries.items[i] else null;
    if (o.count == 0) {
        const message = if (mgr.busy() != null) "正在读取…" else if (context == null and variant) "没有关联的构建配置" else "没有匹配的目标";
        try area.center(view, c.tr(message), 12, colors.sub);
    } else {
        const book = mgr.book().?;
        if (o.selected < o.first) o.first = o.selected;
        if (o.selected >= o.first + n) o.first = o.selected + 1 - n;
        o.first = @min(o.first, o.count - n);
        const more = o.count > n;
        const corner = area.resolve(.menu_item, .{ .hovered = true }).corner(5);
        var highlight = area.listHighlight(@src(), .{ .role = .menu_item, .radius = corner, .gap = 1 });
        for (o.first..@min(o.count, o.first + n)) |i| {
            const row = self.rows.items[i];
            const label = row.display(book, context);
            const r = rect(view.x, view.y + ui.f(i - o.first) * h, view.width - if (more) @as(f32, 7) else 0, h - 1);
            const style = try area.menuCandidate(&highlight, r, .{ .target_row = i }, label, o.selected == i, null);
            const tests = row.mode == .tests;
            const glyph: ui.Icon = switch (row.kind) {
                .variant, .auto => .sliders,
                .default => .hammer,
                .target => if (tests) .flask else blk: {
                    const item = context.?.targets[row.index];
                    break :blk if (item.runnable or mgr.artifact(context.?, item) != null) .application else .cube;
                },
                else => if (tests) .flask else .application,
            };
            const matte = c.list.render_style == .matte;
            const pad: f32 = if (matte) 5 else 0;
            if (isCurrent(row, book, context, layer, o.mode)) try area.icon(rect(r.x + pad + 1, r.y, 19, r.height), .check, 13, colors.success);
            try area.icon(rect(r.x + pad + 21, r.y, 21, r.height), glyph, 15, c.list.theme.iconGroupColor(.execution));
            const detail = switch (row.kind) {
                .profile => translate(if (tests) .configurations else .run_configurations),
                .variant => blk: {
                    const ctx = book.entries.items[row.index];
                    break :blk if (ctx.binary.len > 0) std.fs.path.basename(ctx.binary) else ctx.title;
                },
                .target => if (tests) translate(.tests) else if (glyph == .application) translate(.applications) else translate(.build),
                else => "",
            };
            const dw = @min(r.width * 0.35, c.font(.ui, 11).width(detail) + 7);
            try area.fittedTitle(rect(r.x + pad + 47, r.y, @max(0, r.width - 57 - dw - 2 * pad), r.height), label, style.font_size orelse 12.6, .ui, if (matte) style.color else colors.ink);
            const fitted = try c.font(.ui, 11).fit(c.scratch, detail, dw - 2);
            const bright = matte and (o.selected == i or highlight.over(r));
            try area.text(rect(ui.right(r) - dw - 7 - pad, r.y, dw, r.height), .{ .value = fitted, .size = 11, .color = if (bright) colors.sub else colors.muted, .right = true });
        }
        try highlight.paint();
        if (more) {
            const thumb = @max(14, view.height * ui.f(n) / ui.f(o.count));
            try area.fill(rect(ui.right(view) - 4, view.y + (view.height - thumb) * ui.f(o.first) / ui.f(o.count - n), 3, thumb), ui.alpha(colors.sub, 0.32), 1.5);
        }
    }
    if (linked) return;
    const fy = ui.bottom(view) + 7;
    try c.hline(x + 8, fy - 4, w - 16, colors.line);
    const fw = (w - 21) / 2;
    try c.textButton(rect(x + 8, fy, fw, 27), .cmd(.targets), .{ .label = "管理目标…", .icon = .crosshair, .style = .subtle });
    try c.textButton(rect(x + 13 + fw, fy, fw, 27), .cmd(.target_configs), .{ .label = "编辑配置…", .icon = .sliders_h, .style = .subtle });
}
