//! Saved launches use a source list and a scrollable form. On narrow docks
//! the source list becomes a picker; footer actions stay reachable.
const translate = @import("../../strings.zig").tr;
const sharedText = @import("zide_ui").i18n.shared.tr;
const std = @import("std");
const ui = @import("../interface.zig");
const Panel = @import("launch.zig");
const Layer = @import("../layers.zig").Layer;
const m = @import("../../build/model.zig");
const rect = ui.rect;
const right = ui.right;
const bottom = ui.bottom;
const f = ui.f;
const C = ui.Canvas;
const R = ui.Rect;
const Str = m.Str;

fn icon(p: *const Panel) ui.Icon {
    return if (p.kind == .run) .play_outline else .flask;
}
fn tool(p: *Panel, c: C, op: Panel.Op, x: *f32, y: f32, w: f32, symbol: ui.Icon, label: Str, full: bool) !void {
    const width = if (full) w else 26;
    x.* -= width;
    const r = rect(x.*, y, width, 26);
    if (full) try c.textButton(r, p.action(op), .{ .label = label, .icon = symbol, .style = .subtle }) else try c.flatTool(r, p.action(op), symbol, c.tr(label), false);
    x.* -= 5;
}

fn launch(kind: m.LaunchKind, op: Panel.Op) ui.Action {
    return .{ .launch_item = .{ .kind = kind, .op = op } };
}

fn sources(p: *Panel, c: C, b: R, book: *const m.Catalog, compact: bool) !void {
    const colors = c.colors();
    try c.fill(b, ui.mix(colors.surface, colors.bar, 0.36), 0);
    try c.vline(right(b) - 1, b.y, b.height, ui.alpha(colors.ink, 0.09));
    const top = rect(b.x + 7, b.y + 5, b.width - 14, 26);
    try c.flatTool(rect(top.x, top.y, 26, 26), launch(.run, .add), .plus, translate(.new_application), false);
    if (p.original.len > 0 and b.width > 100)
        try c.flatTool(rect(top.x + 28, top.y, 26, 26), p.action(.remove), if (p.confirm_remove) .warning else .minimize, translate(if (p.confirm_remove) .confirm else .remove), p.confirm_remove);
    if (p.editing and b.width > 124) try c.flatTool(rect(top.x + 56, top.y, 26, 26), p.action(.duplicate), .copy, translate(.duplicate_configuration), false);
    if (compact) try c.flatTool(rect(right(top) - 25, top.y, 25, 26), p.action(.choose), .close, sharedText(.close), false);
    try c.hline(b.x, b.y + 35, b.width, colors.line);
    const view = rect(b.x + 5, b.y + 40, b.width - 10, @max(0, b.height - 45));
    if (view.empty()) return;
    const area = c.clipped(view);
    const h: f32 = 29;
    const settings = &book.settings;
    const pin = settings.active;
    const total = f(settings.run_configs.items.len + settings.test_configs.items.len + 2) * h + 12;
    var y = try p.list.begin(area, p.action(.list_scroll), view, total);
    const width = view.width - if (total > view.height) @as(f32, 11) else 0;
    var highlight = area.listHighlight(@src(), .{ .radius = 4, .gap = 1 });
    for ([_]m.LaunchKind{ .run, .tests }) |kind| {
        const profiles = settings.profiles(kind);
        const tests = kind == .tests;
        const group = rect(view.x, y, width, h);
        const glyph: ui.Icon = if (tests) .flask else .application;
        const tint = c.list.theme.iconColor(glyph);
        try area.icon(rect(group.x + 4, y, 20, h), glyph, 16, tint);
        try area.fittedTitle(rect(group.x + 29, y, width - 60, h), translate(if (tests) .tests else .applications), 12.6, .strong, colors.ink);
        if (tests) try area.flatTool(rect(right(group) - 25, y + 2, 24, 24), launch(.tests, .add), .plus, translate(.new_test), false) else try area.text(rect(right(group) - 29, y, 24, h), .{ .value = try c.format("{d}", .{profiles.items.len}), .right = true, .size = 11.2, .color = colors.muted });
        y += h;
        const start = @min(profiles.items.len, ui.index(@max(0, view.y - y) / h));
        const end = @min(profiles.items.len, start + ui.index(view.height / h) + 2);
        for (start..end) |i| {
            const item = profiles.items[i];
            const r = rect(view.x, y + f(i) * h, width, h - 1);
            if (r.y > bottom(view)) break;
            const current = pin.kind() == kind and m.eq(item.name, pin.profile);
            const selected = p.kind == kind and m.eq(p.original, item.name);
            _ = try area.listItem(&highlight, r, launch(kind, .{ .row = i }), item.name);
            if (selected) try area.rowSelection(r, 4);
            try area.icon(rect(r.x + 17, r.y, 21, r.height), glyph, 14, tint);
            const w = @max(0, r.width - if (current) @as(f32, 68) else 47);
            try area.fittedTitle(rect(r.x + 41, r.y, w, r.height), item.name, 12.3, .ui, if (selected) colors.ink else colors.sub);
            if (current) try area.icon(rect(right(r) - 23, r.y, 19, r.height), .check, 12.6, colors.success);
        }
        y += f(profiles.items.len) * h + 6;
    }
    try highlight.paint();
}

const Row = struct { label: R, box: R };
fn formRow(x: f32, y: f32, w: f32, stacked: bool) Row {
    const inset: f32 = if (stacked) 0 else @min(125, w * 0.28);
    return .{
        .label = rect(x + 1, y, if (stacked) w else inset - 7, if (stacked) 18 else 29),
        .box = rect(x + inset, y + (if (stacked) @as(f32, 20) else 0), w - inset, 29),
    };
}

fn selector(c: C, r: R, action: ui.Action, glyph: ui.Icon, label: Str, tone: ui.Color) !void {
    const state = try c.state(r, action, label);
    try @import("zide_ui").components.Choice.paintDropdown(c, r, state, false, .{ .label = label, .icon = glyph, .icon_color = tone });
}

fn controls(p: *Panel, c: C, b: R, book: *const m.Catalog, active: bool, busy: bool) !void {
    const colors = c.colors();
    const labels = [_]Str{ "名称", "可执行文件", if (p.kind == .run) "程序参数" else "测试参数", "工作目录", "环境变量", "构建目标" };
    const source = if (book.find(p.key_id)) |i| book.entries.items[i] else null;
    const view = rect(b.x, b.y, b.width, @max(0, b.height - 47));
    if (view.empty()) return;
    const stacked = b.width < 366;
    const row: f32 = if (stacked) 57 else 41;
    const total = row * @as(f32, if (p.linked()) 7 else 6) + (if (p.linked()) @as(f32, 100) else 39);
    if (c.interactive and p.reveal) {
        const top = row * f(p.current + @as(usize, @intFromBool(p.current > 0))) + (if (p.current == Panel.build) @as(f32, 41) else 0);
        p.form.offset = @max(0, @min(top, @max(p.form.offset, top + row + 14 - view.height)));
        p.reveal = false;
    }
    const start = try p.form.begin(c, p.action(.form_scroll), view, total);
    const area = c.clipped(view);
    const margin: f32 = if (stacked) 10 else 19;
    const x = b.x + margin;
    const w = b.width - 2 * margin - @as(f32, if (total > view.height) 11 else 0);
    const root = if (source) |ctx| ctx.root else book.base;
    const linked_name = if (p.target.len != 0) p.target else if (p.kind == .tests) translate(.run_all) else translate(.custom_commands);
    const detail = if (source) |ctx| try c.format("{s}    {s}  ·  {s}", .{ linked_name, ctx.title, if (ctx.profile.len != 0) ctx.profile else c.tr(ctx.kind.label()) }) else if (p.linked()) translate(.build_entry_missing_select_another_target) else translate(.standalone_program);
    const link = formRow(x, start + 13 + row, w, stacked);
    try area.label(link.label, translate(.targets), 12, colors.sub);
    try selector(area, link.box, p.action(.pick_link), if (p.kind == .tests) .flask else .application, detail, if (p.linked() and source == null) colors.gold else c.list.theme.iconColor(.application));
    const note_y = start + 13 + row * 6;
    try area.fittedTitle(rect(x + 1, note_y - 5, w, 19), translate(.separate_variables_with_semicolons_stored_in_a_local), 11.2, .ui, colors.muted);
    if (p.linked()) {
        const section = note_y + 30;
        try area.strong(rect(x, section, 91, 22), translate(.before_launch), 12.2, colors.ink);
        if (w > 95) try area.hline(x + 83, section + 11, w - 83, colors.line);
        try area.checkbox(rect(x, section + 26, 23, 23), p.action(.before_build), .{ .checked = p.before_build });
        try area.icon(rect(x + 26, section + 26, 21, 23), .hammer, 15, c.list.theme.iconColor(.hammer));
        try area.fittedTitle(rect(x + 51, section + 26, w - 54, 23), translate(.build_before_launch), 12.2, .ui, colors.ink);
    }
    for (labels, 0..) |label, i| {
        if (i == Panel.build and !p.linked()) continue;
        const y = if (i == Panel.build) note_y + 86 else start + row * f(i + @as(usize, @intFromBool(i != 0))) + 13;
        const slots = formRow(x, y, w, stacked);
        const picker = i == Panel.cwd or i == Panel.program or i == Panel.build;
        var box = slots.box;
        if (picker) box.width = @max(1, box.width - 33);
        if (c.interactive) p.bounds[i] = box;
        if (y + row < view.y or y >= bottom(view)) continue;
        try area.label(slots.label, c.tr(label), 12, colors.sub);
        var state = try area.state(box, p.action(.{ .field = i }), "");
        state.focused = active and p.focused and p.current == i;
        // Placeholders can refer to catalog strings. Keep them out of draft storage.
        const input = &p.fields[i];
        const original = input.placeholder;
        defer input.placeholder = original;
        if (i == Panel.cwd) input.placeholder = root;
        if (i == Panel.program and p.linked()) input.placeholder = translate(.use_the_target_executable);
        if (i == Panel.build) input.placeholder = translate(.detect_build_target);
        try input.paint(area, box, state);
        if (picker) {
            const op: Panel.Op = if (i == Panel.program) .browse_program else if (i == Panel.build) .pick_build else .browse_dir;
            const hint = if (i == Panel.program) "选择程序" else if (i == Panel.build) "选择构建目标" else "选择工作目录";
            try area.flatTool(rect(right(box) + 4, box.y, 29, 29), p.action(op), if (i == Panel.program) .more else if (i == Panel.build) .down else .folder_open, c.tr(hint), false);
        }
    }

    const y = bottom(b) - 37;
    try c.hline(b.x, y - 10, b.width, colors.line);
    var end = right(b) - 9;
    const full = b.width >= 405;
    const tests = p.kind == .tests;
    const label = if (busy) (if (tests) "停止测试" else "停止运行") else if (tests) "测试" else "运行";
    const action: ui.Action = p.action(if (busy) .stop else .start);
    const glyph: ui.Icon = if (busy) .stop else icon(p);
    if (full or b.width >= 214) {
        const button_w: f32 = if (full) 88 else 72;
        end -= button_w;
        try c.textButton(rect(end, y, button_w, 27), action, .{ .label = label, .icon = glyph, .style = if (busy) .normal else .primary });
        end -= 5;
    } else {
        end -= 26;
        try c.flatTool(rect(end, y, 26, 26), action, glyph, c.tr(label), false);
        end -= 5;
    }
    try tool(p, c, .debug, &end, y, 86, .debug, "调试", full);
    try tool(p, c, .save, &end, y, 86, .save, "应用", full);
    if (end - b.x > 35) try tool(p, c, .revert, &end, y, 78, .undo, "取消", full);
    if (p.dirty() and end - b.x > 105) try c.label(rect(b.x + margin, y, 95, 27), translate(.unsaved), 11.5, colors.gold);
}

pub fn paint(p: *Panel, canvas: C, b: R, layer: *Layer, active: bool) !void {
    if (b.width < 110 or b.height < 54) return;
    const c = canvas.clipped(b);
    const colors = c.colors();
    if (layer.ws.remote() != null) return c.center(b, translate(.build_projects_are_available_in_local_workspaces), 12.6, colors.sub);
    if (layer.ws.folders.paths.len == 0) return c.center(b, translate(.open_a_workspace_first), 12.6, colors.sub);
    const retry = @import("build_paint.zig").retry;
    const book = layer.builds.book() orelse {
        if (layer.builds.problem != null) return retry(&layer.targets.browser, c, b);
        return c.center(b, translate(.scanning), 12.6, colors.sub);
    };
    if (book.invalid_settings) return retry(&layer.targets.browser, c, b);
    if (c.interactive) try p.sync(layer);
    const body = b;
    const compact = body.width < 555;
    const width = if (compact) 0 else std.math.clamp(body.width * 0.28, 190, 280);
    if (compact and p.choose) return sources(p, c, body, book, true);
    if (!compact) try sources(p, c, rect(body.x, body.y, width, body.height), book, false) else if (c.interactive) p.list.view = .{};
    var main = rect(body.x + width, body.y, body.width - width, body.height);
    if (compact) {
        try c.textButton(rect(main.x + 9, main.y + 6, main.width - 18, 26), p.action(.choose), .{ .label = if (p.original.len > 0) p.original else "新建配置", .icon = .down });
        main.y += 35;
        main.height -= 35;
    }
    if (!p.editing) {
        const y = ui.cy(main);
        try c.icon(rect(main.x, y - 70, main.width, 32), .application, 28, c.list.theme.iconColor(.application));
        try c.center(rect(main.x, y - 29, main.width, 25), translate(.run_and_debug_configurations), 13.4, colors.sub);
        if (main.width >= 152) {
            try c.textButton(rect(ui.cx(main) - 68, y + 8, 136, 28), launch(.run, .add), .{ .icon = .plus, .label = "新建程序配置", .style = .primary });
            try c.textButton(rect(ui.cx(main) - 68, y + 45, 136, 28), launch(.tests, .add), .{ .icon = .flask, .label = "新建测试配置" });
        }
        return;
    }
    try controls(p, c.clipped(main), main, book, active, @import("actions.zig").launchActive(layer, p.kind.mode()));
}
