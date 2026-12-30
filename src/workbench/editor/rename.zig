const std = @import("std");
const ui = @import("../interface.zig");
const App = @import("../app.zig");
const Workspace = @import("../../editor/workspace.zig");
const Client = @import("../../lsp/client.zig");
const Plan = @import("../../editor/rename.zig");
const tr = @import("../../strings.zig").tr;
const columns = @import("zide_ui").columns;
const rect = ui.rect;
const Str = []const u8;
const Panel = @This();

pending: ?Plan = null,
scroll: @import("../panel_scroll.zig") = .{},
selected: ?usize = null,

pub fn clear(self: *Panel) void {
    if (self.pending) |*plan| plan.deinit();
    self.* = .{};
}

fn identifier(s: Str) bool {
    if (s.len == 0 or std.ascii.isDigit(s[0])) return false;
    for (s) |b| if (b < 128 and !std.ascii.isAlphanumeric(b) and b != '_' and b != '$') return false;
    return true;
}

pub fn show(app: *App) void {
    const ws = &app.layer.ws;
    const doc = ws.doc();
    if (!doc.isText() or doc.untitled or ws.remote() != null or ws.folders.owner(doc.path) == null) return app.tell(false, "请在本地项目源码中选择符号", .{});
    const word = doc.word(doc.caret.pos);
    const old = doc.text()[word.start..word.end];
    const o = &app.overlay;
    if (!identifier(old) or old.len > o.query.len) return app.tell(false, "请将光标放在变量或函数名上", .{});
    app.openOverlay(.rename_symbol, ui.none);
    o.append(ws, old);
    o.select_all = true;
    app.layer.language.trigger = null;
}

pub fn submit(app: *App) void {
    const layer = app.layer;
    const ws = &layer.ws;
    const doc = ws.doc();
    const o = &app.overlay;
    const word = doc.word(doc.caret.pos);
    const old = doc.text()[word.start..word.end];
    if (!identifier(o.value()) or std.mem.eql(u8, o.value(), old)) return app.tell(false, "请输入不同的有效标识符", .{});
    const manager = &layer.language.manager;
    if (manager.forDoc(ws, doc)) |slot| {
        const pct = slot.session.progress.percent.load(.acquire);
        if (pct >= 0 and pct < 100) return app.tell(false, "正在建立索引，请稍后重试重命名", .{});
    }
    manager.settings = &app.language_settings;
    manager.request(ws, app.process.environ_map, layer.ordinal, .rename, o.value(), false) catch |err| return app.tell(true, "无法重命名 · {s}", .{@errorName(err)});
    o.rename_ticket = manager.ticket;
    o.mode = .rename_wait;
    o.select_all = false;
    o.opened = app.time();
}

pub fn receive(app: *App, target: Client.Target, answer: Client.Answer) void {
    const o = &app.overlay;
    const ws = &app.layer.ws;
    const doc = ws.doc();
    if (!app.layer.language.manager.valid(doc, target)) return o.close();
    if (app.layer.language.manager.forDoc(ws, doc)) |slot| {
        const pct = slot.session.progress.percent.load(.acquire);
        if (pct >= 0 and pct < 100) {
            o.close();
            return app.tell(false, "正在建立索引，请稍后重试重命名", .{});
        }
    }
    if (answer == .failure) {
        o.close();
        switch (answer.failure) {
            error.IncompleteRename, error.NoRenameReferences => return app.tell(true, "无法确认覆盖全部引用，已取消重命名", .{}),
            error.RenameUnsupported => return app.tell(false, "当前语言服务不支持重命名和引用检查", .{}),
            else => return app.tell(true, "无法重命名 · {s}", .{@errorName(answer.failure)}),
        }
    }
    const range = doc.word(doc.caret.pos);
    const next = Plan.init(ws, answer.rename, doc.text()[range.start..range.end], o.value()) catch |err| {
        o.close();
        return app.tell(true, "无法重命名 · {s}", .{@errorName(err)});
    };
    o.close();
    app.layer.refactor.clear();
    app.layer.refactor.pending = next;
    app.selectItem(.refactor);
    app.desk.invalidate();
}

pub fn visit(self: *Panel, app: *App, i: usize) !void {
    const plan = if (self.pending) |*p| p else return;
    if (i >= plan.rows.len) return;
    const row = plan.rows[i];
    const path = plan.files[row.file].path;
    try @import("language.zig").navigate(app, .{ .path = path, .position = .{ .line = row.line - 1, .character = row.col - 1 } });
    self.selected = i;
}

pub fn action(self: *Panel, app: *App, cmd: ui.Command) !void {
    const plan = if (self.pending) |*p| p else return;
    if (cmd == .rename_cancel) {
        self.clear();
        app.desk.invalidate();
        return;
    }
    const ws = &app.layer.ws;
    for (app.layers.items()) |layer| {
        if (layer == app.layer or layer.ws.remote() != null) continue;
        for (plan.files) |file| if (layer.ws.findTab(file.path) != null) return app.tell(true, "其他工作层也打开了目标文件，请先关闭", .{});
    }
    plan.apply(ws) catch |err| switch (err) {
        error.FileChanged => return app.tell(true, "文件已变化，请重新预览重命名", .{}),
        error.RenameRollbackFailed => return app.tell(true, "还原未完成，请检查受影响的文件", .{}),
        else => return app.tell(true, "无法重命名 · {s}", .{@errorName(err)}),
    };
    defer self.clear();
    try ws.update();
    app.layer.search_panel.refresh_pending = true;
    app.desk.invalidate();
    app.tell(false, "已重命名 {d} 处，涉及 {d} 个文件", .{ plan.rows.len, plan.files.len });
}

fn snippet(c: ui.Canvas, r: ui.Rect, prefix: Str, name: Str, suffix: Str, color: ui.Color) !void {
    const size: f32 = 12;
    const cell = columns.cellWidth(size);
    const w = ui.f(columns.width(name, 0)) * cell;
    const left = ui.f(columns.width(prefix, 0)) * cell;
    const x = r.x + @min(left, @max(0, @min(r.width * 0.48, r.width - w - 6)));
    const local = c.clipped(r);
    try local.code(rect(x - left, r.y, left + 2, r.height), prefix, size, c.colors().sub);
    try local.fill(rect(x - 1, r.y + 2, w + 2, r.height - 4), ui.alpha(color, 0.13), 3);
    try local.code(rect(x, r.y, w + 3, r.height), name, size, color);
    if (x + w < ui.right(r)) try local.code(rect(x + w, r.y, ui.right(r) - x - w, r.height), suffix, size, c.colors().ink);
}

pub fn paint(self: *Panel, c: ui.Canvas, b: ui.Rect, ws: *Workspace) !void {
    const colors = c.colors();
    const plan = if (self.pending) |*p| p else {
        try c.text(b, .{ .value = tr(.refactor_empty), .centered = true, .size = 12, .color = colors.muted });
        return;
    };
    const narrow = b.width < 480;
    const left = b.x + 10;
    const right = ui.right(b) - 10;
    const button_y = if (narrow) b.y + 31 else b.y + 5;
    const top = button_y + 33;
    const title_width = @max(1, b.width - if (narrow) @as(f32, 20) else 229);
    const title = try c.format("{s}  →  {s}    ·    {d} {s}    {d} {s}", .{ plan.old, plan.new, plan.files.len, tr(.rename_files), plan.rows.len, tr(.rename_places) });
    try c.fittedTitle(rect(left, b.y + 3, title_width, 29), title, 12.5, .ui, colors.ink);
    const apply_width = @min(118, @max(1, (b.width - 26) * 0.61));
    const cancel_width = @min(74, @max(1, b.width - 26 - apply_width));
    try c.textButton(rect(right - apply_width - cancel_width - 6, button_y, cancel_width, 26), .cmd(.rename_cancel), .{ .label = ui.i18n.shared.tr(.cancel) });
    const apply_button = @import("zide_ui").components.Button{ .label = tr(.rename_apply), .style = .primary };
    const apply_rect = rect(right - apply_width, button_y, apply_width, 26);
    try apply_button.paint(c, apply_rect, try c.state(apply_rect, .cmd(.rename_apply), tr(.rename_save_hint)));
    if (top >= ui.bottom(b) or b.width < 76) return;
    try c.hline(b.x, top - 1, b.width, colors.line);
    const view = rect(b.x, top, b.width, ui.bottom(b) - top);
    const row_h: f32 = if (narrow) 70 else 48;
    const origin = try self.scroll.begin(c, .refactor_scroll, view, ui.f(plan.rows.len) * row_h);
    const body = c.clipped(rect(b.x, top, b.width - 11, view.height));
    const first = ui.index(@max(0, top - origin) / row_h);
    const last = @min(plan.rows.len, first + ui.index(view.height / row_h) + 2);
    const w = b.width - 32;
    const half = if (narrow) w else (w - 24) * 0.5;
    var highlight = body.listHighlight(@src(), .{ .radius = 3 });
    for (first..last) |i| {
        const row = plan.rows[i];
        const y = origin + ui.f(i) * row_h;
        const path = plan.files[row.file].path;
        const r = rect(b.x + 3, y, b.width - 16, row_h - 1);
        _ = try body.menuCandidate(&highlight, r, .{ .refactor_row = i }, path, self.selected == i, colors.menu_selection);
        const loc = try c.format("{d}:{d}", .{ row.line, row.col });
        const loc_w = @min(w, body.font(.code, 11.5).width(loc) + 8);
        try body.code(rect(left, y + 1, loc_w, 20), loc, 11.5, colors.accent);
        if (w > loc_w + 8) try body.fittedTitle(rect(left + loc_w, y + 1, w - loc_w, 20), ws.relative(path), 11.5, .ui, colors.sub);
        const before = row.context[0..row.start];
        const after = row.context[row.end..];
        try snippet(body, rect(left, y + 21, half, 23), before, plan.old, after, colors.red);
        if (!narrow) try body.label(rect(left + half + 4, y + 21, 16, 23), "→", 12, colors.muted);
        try snippet(body, rect(if (narrow) left else left + half + 24, if (narrow) y + 44 else y + 21, half, 23), before, plan.new, after, colors.accent);
    }
}
