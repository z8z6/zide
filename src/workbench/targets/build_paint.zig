//! Compact workbench layout. The left rail collapses into an entry picker
//! in narrow docks. Long target lists only produce hits for visible rows.
const translate = @import("../../strings.zig").tr;
const sharedText = @import("zide_ui").i18n.shared.tr;
const std = @import("std");
const m = @import("../../build/model.zig");
const ui = @import("../interface.zig");
const Panel = @import("build.zig");
const Layer = @import("../layers.zig").Layer;
const rect = ui.rect;
const right = ui.right;
const bottom = ui.bottom;
const f = ui.f;
const Str = m.Str;
const path = std.fs.path;
const C = ui.Canvas;
const R = ui.Rect;

fn icon(kind: m.Kind) ui.Icon {
    return switch (kind) {
        .zig => .zig,
        .gradle => .gradle,
        .cmake => .cmake,
        .custom => .terminal,
    };
}
fn tint(c: C, kind: m.Kind) ui.Color {
    return c.list.theme.iconColor(icon(kind));
}
fn shortPath(c: C, base: Str, p: Str) !Str {
    if (m.samePath(base, p)) return ".";
    if (m.inside(base, p)) return p[@min(p.len, base.len + 1)..];
    const parent = path.dirname(base) orelse return p;
    if (m.samePath(parent, p)) return "..";
    if (m.inside(parent, p)) return c.format("../{s}", .{p[@min(p.len, parent.len + 1)..]});
    return p;
}
const Section = enum {
    configured,
    commands,
    project,
    external,
    fn from(ctx: m.Context, book: *const m.Catalog) Section {
        if (ctx.configured and !ctx.managed_variant) return .configured;
        if (ctx.custom != null) return .commands;
        return if (m.insideAny(book.roots, ctx.root)) .project else .external;
    }
    fn label(self: Section) Str {
        return switch (self) {
            .configured => "已有配置",
            .commands => "自定义命令",
            .project => "工作区内入口",
            .external => "外部源码",
        };
    }
};
fn roots(p: *Panel, c: C, b: R, layer: *Layer, compact: bool) !void {
    const mgr = &layer.builds;
    const book = mgr.book() orelse return;
    const colors = c.colors();
    try c.fill(b, ui.mix(colors.surface, colors.bar, 0.30), 0);
    try c.vline(right(b) - 1, b.y, b.height, ui.alpha(colors.ink, 0.095));
    const h = rect(b.x + 7, b.y + 6, b.width - 14, 26);
    const end = right(h) - if (compact) @as(f32, 25) else 0;
    if (compact) try c.flatTool(rect(end, h.y, 25, 26), p.action(.cancel), .close, sharedText(.close), false);
    try c.fittedTitle(rect(h.x + 4, h.y, @max(0, end - h.x - 109), 26), translate(.build_projects), 12.2, .strong, colors.ink);
    try c.flatTool(rect(end - 103, h.y, 25, 26), p.action(.attach), .folder_open, translate(.attach_project), false);
    try c.flatTool(rect(end - 77, h.y, 25, 26), p.action(.new_command), .plus, translate(.new_command), false);
    try c.flatTool(rect(end - 51, h.y, 25, 26), p.action(.manage), .more, translate(.manage_attached_directories), false);
    try c.flatTool(rect(end - 25, h.y, 25, 26), p.action(.refresh), .refresh, translate(.rescan), false);
    const view = rect(b.x + 5, bottom(h) + 3, b.width - 10, @max(0, b.height - 41));
    const list = book.entries.items;
    var buttons: std.ArrayList(usize) = .empty;
    var height: f32 = 0;
    for ([_]Section{ .configured, .commands, .project, .external }) |group| {
        var first = true;
        for (list, 0..) |ctx, index| {
            if (Section.from(ctx, book) != group) continue;
            if (index > 0 and Panel.sameGroup(ctx, list[index - 1])) continue;
            if (first) height += 25;
            try buttons.append(c.scratch, index);
            height += 43;
            first = false;
        }
    }
    const area = c.clipped(view);
    var y = try p.roots.begin(area, p.action(.roots_scroll), view, height);
    const w = view.width - (if (height > view.height) @as(f32, 11) else 2);
    var previous: ?Section = null;
    var hover = area.listHighlight(@src(), .{ .radius = 5, .gap = 1 });
    for (buttons.items) |i| {
        const ctx = list[i];
        const group = Section.from(ctx, book);
        if (previous != group) {
            if (y + 25 > view.y and y < bottom(view)) {
                try area.label(rect(view.x + 7, y, w - 15, 25), c.tr(group.label()), 11, colors.muted);
            }
            y += 25;
            previous = group;
        }
        if (y > bottom(view)) break;
        defer y += 43;
        if (y + 43 < view.y) continue;
        const r = rect(view.x, y, w, 42);
        const current = if (mgr.current()) |sel| Panel.sameGroup(ctx, sel) else false;
        const dir = if (ctx.configured and !ctx.managed_variant) ctx.binary else ctx.root;
        const heat = try area.listItem(&hover, r, p.action(.{ .root = i }), dir);
        if (current) try area.rowSelection(r, 5);
        try area.icon(rect(r.x + 6, y + 1, 23, 39), icon(ctx.kind), 16, tint(c, ctx.kind));
        const pin = if (book.find(book.settings.active.key)) |pin| Panel.sameGroup(ctx, list[pin]) else false;
        const width = w - 39 - (if (pin) @as(f32, 17) else 0);
        try area.fittedTitle(rect(r.x + 34, y + 2, width, 21), ctx.title, 12.4, .strong, if (current) colors.ink else ui.mix(colors.sub, colors.ink, heat));
        const text = try c.format("{s}  ·  {s}", .{ c.tr(ctx.kind.label()), try shortPath(c, book.base, dir) });
        try area.fittedTitle(rect(r.x + 34, y + 21, width, 17), text, 10.9, .ui, if (current) colors.sub else colors.muted);
        if (pin) try area.icon(rect(right(r) - 25, y, 20, 42), .crosshair, 13, c.list.theme.iconColor(.crosshair));
    }
    try hover.paint();
    if (buttons.items.len == 0 and view.height > 50) try area.center(view, translate(.no_build_projects_found), 12, colors.sub);
}
fn profiles(p: *Panel, c: C, b: R, layer: *Layer, ctx: m.Context) !void {
    const mgr = &layer.builds;
    const colors = c.colors();
    const book = mgr.book().?;
    var indices: std.ArrayList(usize) = .empty;
    for (book.entries.items, 0..) |entry, i| if (Panel.sameGroup(entry, ctx)) try indices.append(c.scratch, i);
    try c.label(rect(b.x + 4, b.y, b.width, 25), translate(.choose_configuration), 12.2, colors.sub);
    const view = rect(b.x, b.y + 27, b.width, @max(0, b.height - 27));
    const area = c.clipped(view);
    const top = try p.profiles.begin(area, p.action(.profiles_scroll), view, f(indices.items.len) * 42);
    var hover = area.listHighlight(@src(), .{ .radius = 5 });
    for (indices.items, 0..) |i, n| {
        const e = book.entries.items[i];
        const r = rect(b.x, top + f(n) * 42, b.width - 12, 41);
        if (r.y > bottom(view)) break;
        if (bottom(r) < view.y) continue;
        _ = try area.listItem(&hover, r, p.action(.{ .profile = i }), e.binary);
        if (i == mgr.index) try area.rowSelection(r, 5);
        try area.icon(rect(r.x + 6, r.y, 21, r.height), if (i == mgr.index) .check else .sliders, 14, if (i == mgr.index) colors.success else colors.sub);
        try area.fittedTitle(rect(r.x + 32, r.y, r.width - 40, 22), e.profile, 12.5, .strong, colors.ink);
        const detail = if (e.kind == .cmake) try c.format("{s}   {s}", .{ e.generator, e.binary }) else if (e.config.len > 0) try c.format("-Doptimize={s}", .{e.config}) else e.root;
        try area.fittedTitle(rect(r.x + 32, r.y + 20, r.width - 40, 18), detail, 11.1, .ui, colors.sub);
    }
    try hover.paint();
}
fn pathRow(c: C, b: R, title: Str, value: Str) !void {
    const colors = c.colors();
    const w: f32 = @min(78, b.width * 0.30);
    try c.label(rect(b.x, b.y, w, b.height), title, 11, colors.muted);
    try c.fittedTitle(rect(b.x + w, b.y, b.width - w, b.height), value, 11.7, .code, colors.sub);
}
fn heading(p: *Panel, c: C, b: R, ctx: m.Context, compact: bool) !f32 {
    const colors = c.colors();
    const minimal = b.height < 256;
    const start = b.x + (if (compact) @as(f32, 28) else 0);
    if (compact) try c.flatTool(rect(b.x - 3, b.y, 26, 27), p.action(.pick_root), .sidebar, translate(.build_projects), false);
    const edit = rect(right(b) - 26, b.y, 26, 27);
    try c.flatTool(edit, p.action(.edit), .sliders, translate(if (ctx.kind == .custom) .edit_custom_command else .configure_arguments), false);
    var end = edit.x - 4;
    if (ctx.kind != .custom) {
        const w = @min(254, @max(72, (end - start) * 0.43));
        end -= w;
        try c.textButton(rect(end, b.y, w, 26), p.action(.pick_profile), .{ .label = ctx.profile, .icon = .down });
        end -= 9;
    }
    const title = if (b.width > 530) try c.format("{s}   ·   {s}", .{ ctx.title, if (ctx.generator.len > 0) ctx.generator else c.tr(ctx.kind.label()) }) else ctx.title;
    if (end > start + 10) try c.fittedTitle(rect(start, b.y, end - start, 27), title, 14.3, .strong, colors.ink);
    var y = b.y + 33;
    if (minimal or p.profile_chooser) return y;
    try pathRow(c, rect(b.x + 2, y, b.width - 4, 19), translate(.source_root), ctx.root);
    y += 19;
    if (ctx.binary.len > 0) {
        const row = rect(b.x + 2, y, b.width - 4, 19);
        try pathRow(c, row, translate(.build_directory), ctx.binary);
        if (ctx.managed_variant) _ = try c.hit(row, p.action(.edit), ctx.binary);
        y += 19;
    }
    if (ctx.projects.len > 0 and b.height > 320) {
        try pathRow(c, rect(b.x + 2, y, b.width - 4, 19), "LLVM", ctx.projects);
        y += 19;
    }
    return y + 6;
}
fn search(p: *Panel, c: C, r: R, ctx: m.Context, active: bool) !void {
    const colors = c.colors();
    const related = p.mode == .build and ctx.kind == .cmake and ctx.reply_dir.len > 0;
    const native = p.mode == .build and ctx.configured and std.mem.startsWith(u8, ctx.generator, "Ninja");
    const tools = related or native;
    const wide = r.width > 456;
    const group: f32 = if (!tools) 0 else if (wide) (if (related and native) @as(f32, 253) else 176) else if (related and native) 94 else 63;
    const query = ctx.kind == .zig or ctx.kind == .gradle or (ctx.kind == .cmake and p.mode == .tests and ctx.configured);
    const read_w: f32 = if (!query) 0 else if (r.width > group + 310) 131 else 32;
    const box = rect(r.x, r.y, @max(0, r.width - read_w - group - (if (tools) @as(f32, 7) else 0)), 27);
    if (c.interactive) p.bounds = box;
    var state = try c.state(box, p.action(.{ .field = 0 }), "");
    state.focused = active and p.focused;
    p.box.placeholder = if (p.mode == .tests) "搜索测试…" else "搜索目标…";
    try p.box.paint(c, box, state);
    if (!p.box.clearBounds(box).empty()) _ = try c.hit(p.box.clearBounds(box), p.action(.clear), translate(.clear_search));
    if (tools) {
        var parts: [3]C.Segment = undefined;
        parts[0] = .{ .action = p.action(.all), .label = if (wide) translate(.project_targets) else "", .icon = .crosshair, .tip = translate(.project_targets) };
        if (related) parts[1] = .{ .action = p.action(.related), .label = if (wide) translate(.current_file) else "", .icon = .file, .tip = translate(.targets_for_current_file) };
        const generator_index: usize = if (related) 2 else 1;
        if (native) parts[generator_index] = .{ .action = p.action(.generator), .label = if (wide) "Ninja" else "", .icon = .hammer, .tip = translate(.list_all_ninja_targets) };
        try c.segments(rect(right(box) + 7, r.y, group, 27), parts[0 .. generator_index + @as(usize, @intFromBool(native))], if (p.generator) generator_index else @intFromBool(p.related));
    }
    if (query) {
        const tip = if (p.mode == .tests) "读取测试" else "读取全部目标";
        const btn = rect(right(r) - read_w + 5, r.y, read_w - 5, 27);
        if (read_w > 40) try c.textButton(btn, p.action(.query), .{ .label = tip, .icon = .refresh }) else try c.flatTool(btn, p.action(.query), .refresh, c.tr(tip), false);
    }
    try c.hline(r.x, bottom(r) + 5, r.width, ui.alpha(colors.ink, 0.08));
}
fn rows(p: *Panel, c: C, b: R, layer: *Layer, ctx: m.Context) !void {
    if (b.empty()) return;
    const mgr = &layer.builds;
    const colors = c.colors();
    const all = p.items(layer);
    const count = p.rows.items.len;
    const pin = mgr.book().?.settings.active;
    const report = &layer.output.tests.report;
    const caption = if (p.generator) "Ninja" else if (p.related) translate(.current_file) else if (p.mode == .build) translate(.build_targets) else if (ctx.kind == .cmake) "CTest" else translate(.test_tasks);
    const heading_box = rect(b.x + 4, b.y, b.width - 8, 25);
    const label = try c.format("{s}   {d} / {d}", .{ caption, count, all.len });
    const state: Str = if (mgr.busy()) |busy| switch (busy) {
        .scan => translate(.scanning),
        .related => translate(.resolving_dependencies),
        .probe, .generator => translate(.loading),
    } else if (!ctx.complete(p.mode) and !p.generator)
        (if (all.len != 0) sharedText(.preview) else if (ctx.kind == .cmake and p.mode == .build) translate(.configure_first) else if (ctx.kind == .cmake) translate(.not_loaded) else sharedText(.preview))
    else if (p.mode == .tests and report.matches(ctx) and b.width >= 380)
        try c.format("{s} {d}   ·   {s} {d}   ·   {s} {d}", .{ translate(.passed), report.passed, translate(.failed), report.failed, translate(.skipped), report.skipped })
    else if (mgr.book().?.find(pin.key) == mgr.index) translate(.active_project) else "";
    const group = p.auxiliary_count > 0 and mgr.busy() == null;
    const title_w = if (group) @max(0, heading_box.width - @min(139, heading_box.width * 0.52)) else if (state.len == 0) heading_box.width else @min(215, heading_box.width * 0.60);
    try c.fittedTitle(rect(heading_box.x, heading_box.y, title_w, 25), label, 11.5, .strong, colors.sub);
    if (group) {
        const box = rect(heading_box.x + title_w, b.y + 1, heading_box.width - title_w, 23);
        const tip = translate(.utility_targets);
        const detail = try c.format("{s}  {d}", .{ tip, p.auxiliary_count });
        const w = @min(box.width - 18, c.font(.ui, 11.5).width(detail) + 4);
        const h = try c.hit(box, p.action(.auxiliary), tip);
        const ink = ui.mix(colors.sub, colors.ink, h);
        if (h > 0) try c.fill(box, ui.alpha(colors.ink, 0.08 * h), 4);
        try c.icon(rect(right(box) - w - 18, box.y, 16, box.height), if (p.show_auxiliary) .down else .right, 11, ink);
        try c.fittedTitle(rect(right(box) - w, box.y, w, box.height), detail, 11.5, .ui, ink);
    } else if (state.len > 0) try c.text(rect(heading_box.x + title_w, heading_box.y, heading_box.width - title_w, 25), .{ .value = state, .right = true, .size = 11.2, .color = colors.muted });
    const view = rect(b.x, b.y + 25, b.width, @max(0, b.height - 26));
    if (view.empty()) return;
    const area = c.clipped(view);
    if (count == 0) {
        const msg = if (mgr.busy() != null) state else if (p.box.value().len > 0) sharedText(.no_matches) else if (p.related) translate(.no_targets_use_this_file) else if (ctx.kind == .cmake and !ctx.configured) translate(.not_configured) else if (!ctx.complete(p.mode)) translate(.not_loaded) else if (p.mode == .tests) translate(.no_tests_available) else translate(.no_targets_available);
        return area.center(view, msg, 12, colors.muted);
    }
    const h: f32 = 25;
    p.row_height = h;
    if (p.reveal and c.interactive) {
        if (p.selected) |selected| if (std.mem.findScalar(usize, p.rows.items, selected)) |at| {
            const y = f(at) * h;
            p.scroll.offset = @max(0, @min(y, @max(p.scroll.offset, y + h - view.height)));
        };
        p.reveal = false;
    }
    const total = h * f(count);
    const y = try p.scroll.begin(area, p.action(.list_scroll), view, total);
    const start = @min(count, ui.index((view.y - y) / h));
    const end = @min(count, start + ui.index(view.height / h) + 2);
    var hover = area.listHighlight(@src(), .{ .radius = 4, .gap = 1 });
    for (start..end) |i| {
        const index = p.rows.items[i];
        if (index >= all.len) continue;
        const t = all[index];
        const r = rect(view.x, y + f(i) * h, view.width - (if (total > view.height) @as(f32, 11) else 0), h - 1);
        const runnable = t.runnable or (p.selected == index and mgr.artifact(ctx, t) != null);
        const testing = p.mode == .tests or t.testing;
        const can_launch = (runnable or testing) and !t.disabled and !p.generator and r.width >= 86;
        const body = rect(r.x, r.y, r.width - if (can_launch) @as(f32, 28) else 0, r.height);
        const heat = try area.listItem(&hover, body, p.action(.{ .row = index }), try c.format("{s}  {s}", .{ t.name, t.detail }));
        if (p.selected == index) try area.rowSelection(r, 4);
        const pinned = pin.matches(if (t.testing) .tests else p.mode, ctx.key, t, p.generator);
        const status: @import("../../build/test_report.zig").State = if (p.mode == .tests) report.state(ctx, t) else .idle;
        const symbol: ui.Icon = switch (status) {
            .running => .refresh,
            .failed => .error_circle,
            .passed => .check_circle,
            .skipped => if (t.disabled) .lock else .forward,
            .idle => if (t.disabled) .lock else if (testing) .flask else if (runnable) .application else .hammer,
        };
        const color = switch (status) {
            .running => colors.sky,
            .failed => colors.red,
            .passed => colors.success,
            .skipped => colors.muted,
            .idle => if (t.disabled) colors.muted else c.list.theme.iconColor(symbol),
        };
        try area.icon(rect(r.x + 4, r.y, 21, r.height), symbol, 13.6, color);
        const label_text = if (testing) t.name else ctx.label(t.name);
        const detail = if (!m.eq(label_text, t.name)) t.name else t.detail;
        const role = if (testing) translate(.tests) else if (runnable) translate(.executable_program) else translate(.build);
        const role_width: f32 = if (r.width >= 275 and !p.generator and p.mode == .build) 86 else 0;
        const end_x = if (role_width > 0) right(r) - 32 - role_width else right(body);
        const content_width = end_x - body.x;
        const detail_width = if (content_width > 275 and detail.len != 0) @min(280, content_width * @as(f32, if (ctx.kind == .cmake and !p.related) 0.27 else 0.43)) else 0;
        try area.fittedTitle(rect(body.x + 29, body.y, @max(0, content_width - detail_width - 38), body.height), label_text, 12.1, if (pinned) .strong else .code, if (t.disabled) colors.muted else if (p.selected == index or pinned) colors.ink else ui.mix(colors.sub, colors.ink, heat));
        if (detail_width > 0) try area.fittedTitle(rect(end_x - detail_width, body.y, detail_width - 6, body.height), detail, 11.3, .ui, if (p.selected == index) colors.sub else colors.muted);
        if (role_width > 0) try area.text(rect(end_x, body.y, role_width - 5, body.height), .{ .value = role, .right = true, .size = 11, .color = if (can_launch) colors.sub else colors.muted });
        if (can_launch) {
            const busy = @import("actions.zig").launchActive(layer, if (testing) .tests else .build);
            if (!busy or pinned) {
                const play = rect(right(r) - 27, r.y, 26, r.height);
                const tip = if (busy) (if (testing) "停止测试" else "停止运行") else if (testing) "运行测试" else "运行此目标";
                const over = try area.hit(play, p.action(.{ .run_row = index }), c.tr(tip));
                const ink = if (busy) colors.red else c.list.theme.iconGroupColor(.execution);
                if (over > 0) try area.fill(play.inset(1), ui.alpha(ink, over * 0.16), 4);
                try area.icon(play, if (busy) .stop else .play_outline, 14 + over, ink);
            }
        }
    }
    try hover.paint();
}

fn footer(p: *Panel, c: C, b: R, layer: *Layer, ctx: m.Context) !void {
    const colors = c.colors();
    const selected = p.selectedItem(layer);
    const pin = layer.builds.book().?.settings.active;
    const pinned = pin.matches(if (selected != null and selected.?.testing) .tests else p.mode, ctx.key, selected, p.generator);
    const custom = if (ctx.custom) |i| layer.builds.book().?.settings.commands[i] else null;
    if (b.height > 45) {
        const line = rect(b.x, b.y + 3, b.width, 27);
        const preview = p.preview(c.scratch, layer) catch "";
        try c.fill(line, colors.field, 5);
        try c.icon(rect(line.x + 4, line.y, 24, 27), .terminal, 13, c.list.theme.iconColor(.terminal));
        try c.fittedTitle(rect(line.x + 30, line.y, @max(0, line.width - 62), 27), preview, 11.5, .code, colors.sub);
        if (preview.len != 0) try c.flatTool(rect(right(line) - 27, line.y, 25, 26), p.action(.copy), .copy, preview, false);
    }
    const y = bottom(b) - 29;
    const wide = b.width >= 485;
    var x = right(b);
    if (ctx.kind == .cmake and !ctx.configured and selected == null) {
        const w = @min(if (wide) @as(f32, 174) else 127, b.width - 34);
        x -= w;
        try c.textButton(rect(x, y, w, 27), p.action(.configure), .{ .icon = .sliders, .label = "配置并读取目标", .style = .primary });
    } else if (p.mode == .build) {
        const test_step = selected != null and selected.?.testing;
        const buildable = !test_step and (custom == null or custom.?.build.len > 0);
        if (buildable and (selected != null or p.box.value().len == 0)) {
            const w: f32 = if (wide) 114 else 72;
            x -= w;
            try c.textButton(rect(x, y, w, 27), p.action(.launch), .{ .icon = .hammer, .label = if (wide and selected == null) "默认构建" else "构建", .style = .primary });
            x -= 5;
        }
        const runnable = if (custom) |cmd| cmd.run.len > 0 else if (selected) |s| s.runnable or test_step or layer.builds.artifact(ctx, s) != null else false;
        if (runnable and x > b.x + 87) {
            const w: f32 = if (x - b.x > 146) 77 else 29;
            x -= w;
            const busy = @import("actions.zig").launchActive(layer, if (test_step) .tests else .build);
            const action: ui.Action = p.action(if (busy) .stop else .run);
            const glyph: ui.Icon = if (busy) .stop else .play_outline;
            const title = if (busy) "停止运行" else if (test_step) "运行测试" else "运行";
            if (w > 30) try c.textButton(rect(x, y, w, 27), action, .{ .icon = glyph, .label = title }) else try c.flatTool(rect(x, y, w, 27), action, glyph, c.tr(title), false);
            x -= 5;
            if (x - b.x > 130 and ctx.kind != .zig and ctx.kind != .gradle) {
                x -= 28;
                try c.flatTool(rect(x, y, 26, 26), p.action(.debug), .debug, translate(.start_debugging), false);
            }
        }
        if (ctx.kind == .cmake and x - b.x > 88) {
            x -= 28;
            try c.flatTool(rect(x, y, 26, 26), p.action(.configure), .sliders, translate(if (ctx.configured) .reconfigure_and_load_targets else .configure_load), false);
        }
    } else if (@import("actions.zig").launchActive(layer, .tests)) {
        const w: f32 = if (b.width >= 118) 96 else 29;
        x -= w;
        if (w > 30) try c.textButton(rect(x, y, w, 27), p.action(.stop), .{ .icon = .stop, .label = "停止测试" }) else try c.flatTool(rect(x, y, w, 27), p.action(.stop), .stop, translate(.stop_tests), false);
    } else {
        if (custom == null or custom.?.@"test".len > 0) {
            const w: f32 = if (wide) 129 else 91;
            x -= w;
            try c.textButton(rect(x, y, w, 27), p.action(.test_all), .{ .icon = .flask, .label = if (wide) "运行全部测试" else "全部测试" });
            x -= 5;
        }
        if (selected != null and !selected.?.disabled and x > b.x + 53) {
            const w: f32 = if (x - b.x > 135) 102 else 30;
            x -= w;
            if (w > 30) try c.textButton(rect(x, y, w, 27), p.action(.launch), .{ .icon = .flask, .label = "运行选中", .style = .primary }) else try c.flatTool(rect(x, y, w, 27), p.action(.launch), .flask, translate(.run_selected), false);
            x -= 5;
        }
    }
    if (x - b.x > 28) {
        const pin_text = if (pinned) "当前目标" else "设为当前";
        if (x - b.x > 138) try c.textButton(rect(b.x, y, 101, 27), p.action(.pin), .{ .label = pin_text, .icon = .crosshair, .style = .subtle }) else try c.flatTool(rect(b.x, y, 26, 26), p.action(.pin), .crosshair, c.tr(pin_text), pinned);
        if (x - b.x > 60) try c.flatTool(rect(b.x + (if (x - b.x > 138) @as(f32, 106) else 29), y, 26, 26), p.action(.show_output), .log, translate(.show_task_output), false);
    }
}

pub fn retry(p: *Panel, c: C, b: R) !void {
    try c.textButton(ui.mid(b, @min(132, b.width - 8), 28), p.action(.refresh), .{ .label = translate(.rescan), .icon = .refresh });
}

pub fn paint(p: *Panel, c: C, b: R, layer: *Layer, active: bool) !void {
    if (b.width < 110 or b.height < 54) return;
    const colors = c.colors();
    const mgr = &layer.builds;
    if (layer.ws.remote() != null) return c.center(b, translate(.build_projects_are_available_in_local_workspaces), 12.5, colors.sub);
    if (layer.ws.folders.paths.len == 0) return c.center(b, translate(.no_workspace_open), 12.5, colors.sub);
    const book = mgr.book() orelse {
        if (mgr.problem != null) return retry(p, c, b);
        return c.center(b, translate(.scanning), 12, colors.sub);
    };
    if (book.invalid_settings) return retry(p, c, b);
    if (p.form.kind != .none) return p.form.paint(p, c, b, layer, active);
    const compact = b.width < 610;
    const side = if (compact) 0 else std.math.clamp(b.width * 0.28, 204, 296);
    if (compact and (p.root_chooser or book.entries.items.len == 0)) return roots(p, c, b, layer, true);
    if (!compact) {
        try roots(p, c, rect(b.x, b.y, side, b.height), layer, false);
    } else if (c.interactive) p.roots.view = .{};
    const main = rect(b.x + side + 11, b.y + 8, b.width - side - 22, b.height - 16);
    const ctx = mgr.current() orelse {
        const mid = ui.cx(main);
        try c.center(rect(main.x, ui.cy(main) - 44, main.width, 27), translate(.no_build_projects_found), 13, colors.sub);
        try c.textButton(rect(mid - 144, ui.cy(main), 140, 28), p.action(.attach), .{ .label = "添加构建入口", .icon = .folder_open });
        try c.textButton(rect(mid + 4, ui.cy(main), 140, 28), p.action(.new_command), .{ .label = "新建自定义命令", .icon = .plus });
        return;
    };
    const top = try heading(p, c, main, ctx, compact);
    if (p.profile_chooser) return profiles(p, c, rect(main.x, top, main.width, bottom(main) - top), layer, ctx);
    if (main.height < 70) return;
    const foot: f32 = if (b.height >= 295) 66 else 32;
    const low = bottom(main) - foot;
    if (top + 29 < low) try search(p, c, rect(main.x, top, main.width, 27), ctx, active);
    const list_y = top + 35;
    if (low - list_y > 24) try rows(p, c, rect(main.x, list_y, main.width, low - list_y), layer, ctx);
    try footer(p, c, rect(main.x, low, main.width, foot), layer, ctx);
}
