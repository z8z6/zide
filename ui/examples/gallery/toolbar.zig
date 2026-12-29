//! Standalone .search form field and a separately filterable toolbar popup.
const translate = @import("strings.zig").tr;
const std = @import("std");
const UI = @import("zide_ui");
const types = @import("types.zig");
const ui = UI.controls;
const rect = ui.rect;
const Action = types.Action;
const Canvas = types.Canvas;
const Demo = @This();

pub const Title = enum { window, tools, help };
pub const PadAction = enum { previous, next, theme, commands, reset, enter, search };
const Command = enum { area, line, bar, dots, grid, legend, theme, dark, light, reset, browser, performance, terminal, charts, forms, dialogs, settings, nodes, colors };
pub const Menu = UI.ToolbarMenu(Command);
const windows = [_]Menu.Item{
    .{ .group = "图表类型", .cmd = .area, .icon = .node_graph, .name = "面积图" },
    .{ .cmd = .line, .icon = .pulse, .name = "折线图" },
    .{ .cmd = .bar, .icon = .panel, .name = "柱状图" },
    .{ .group = "图表元素", .cmd = .grid, .icon = .layout, .name = "参考网格" },
    .{ .cmd = .dots, .icon = .crosshair, .name = "数据点" },
    .{ .cmd = .legend, .icon = .outline, .name = "图例" },
    .{ .group = "外观", .cmd = .theme, .icon = .palette, .name = "界面主题", .children = &.{
        .{ .cmd = .dark, .name = "深色", .icon = .moon },
        .{ .cmd = .light, .name = "浅色", .icon = .sun },
    } },
    .{ .cmd = .reset, .icon = .refresh, .name = "重置图表", .separator = true },
};
const tools = [_]Menu.Item{
    .{ .group = "工作区", .cmd = .browser, .icon = .folder_open, .name = "文件浏览器", .shortcut = "Ctrl + 4" },
    .{ .cmd = .performance, .icon = .pulse, .name = "性能监控", .shortcut = "Ctrl + 5" },
    .{ .cmd = .terminal, .icon = .terminal, .name = "终端", .shortcut = "Ctrl + 6" },
};
const help = [_]Menu.Item{
    .{ .group = "组件示例", .cmd = .charts, .icon = .node_graph, .name = "数据图表", .shortcut = "Ctrl + 1" },
    .{ .cmd = .forms, .icon = .sliders, .name = "表单与输入", .shortcut = "Ctrl + 2" },
    .{ .cmd = .dialogs, .icon = .bell, .name = "弹窗与通知", .shortcut = "Ctrl + 3" },
    .{ .cmd = .settings, .icon = .settings, .name = "设置面板", .shortcut = "Ctrl + 8" },
    .{ .cmd = .nodes, .icon = .branch, .name = "图节点", .shortcut = "Ctrl + 9" },
    .{ .cmd = .colors, .icon = .palette, .name = "颜色选择器", .shortcut = "Ctrl + 0" },
};

menu: Menu = .{},
title: Title = .window,
search_toggle: UI.components.Toggle = .{ .checked = true, .label = "菜单搜索" },
form: UI.Form,
query: UI.Form.Id,
preview: struct { kind: Command = .area, dots: bool = true, grid: bool = true, legend: bool = true } = .{},

pub fn init(a: std.mem.Allocator) !Demo {
    var form = try UI.Form.init(a, .{ .height = 32 });
    errdefer form.deinit();
    const query = try form.add("", .{ .search = .{ .placeholder = "搜索组件示例" } }, .{});
    return .{ .form = form, .query = query };
}

pub fn deinit(self: *Demo) void {
    self.menu.deinit(self.form.tree.allocator);
    self.form.deinit();
}

pub fn open(self: *Demo, title: Title) void {
    _ = self.form.dispatch(.focus_lost);
    self.title = title;
    self.menu.open(switch (title) {
        .window => &windows,
        .tools => &tools,
        .help => &help,
    }, .{ .show_search = self.search_toggle.checked, .width = 274 });
}

fn map(target: Menu.Target) Action {
    return .{ .menu_option = target };
}

pub fn apply(self: *Demo, app: anytype, command: Command, now: f32) anyerror!void {
    switch (command) {
        .area, .line, .bar => self.preview.kind = command,
        .grid => self.preview.grid = !self.preview.grid,
        .dots => self.preview.dots = !self.preview.dots,
        .legend => self.preview.legend = !self.preview.legend,
        .reset => self.preview = .{},
        .dark, .light => try app.activate(.{ .theme = if (command == .light) .light else .dark }, now),
        .theme => unreachable,
        else => try app.activate(.{ .page = switch (command) {
            .browser => .browser,
            .performance => .performance,
            .terminal => .terminal,
            .charts => .charts,
            .forms => .forms,
            .dialogs => .dialogs,
            .settings => .settings,
            .nodes => .nodes,
            .colors => .colors,
            else => unreachable,
        } }, now),
    }
}

pub fn focusQuery(self: *Demo) void {
    self.form.tree.focus(self.query);
    self.form.control(self.query).search.field.selectAll();
}

pub fn activate(self: *Demo, app: anytype, action: Action, now: f32) anyerror!void {
    switch (action) {
        .menu_title => |title| if (self.menu.isOpen() and self.title == title) self.menu.close() else self.open(title),
        .menu_search => {
            self.search_toggle.flip();
            self.menu.showSearch(self.search_toggle.checked);
        },
        .menu_option => |hit| if (self.menu.activate(hit)) |command| try self.apply(app, command, now),
        .pad => |key| switch (key) {
            .previous, .next => {
                const kinds = [_]Command{ .area, .line, .bar };
                const idx = std.mem.findScalar(Command, &kinds, self.preview.kind) orelse unreachable;
                const step: usize = if (key == .next) 1 else kinds.len - 1;
                try self.apply(app, kinds[(idx + step) % kinds.len], now);
            },
            .theme => try self.apply(app, if (app.desk.main.list.theme == .dark) .light else .dark, now),
            .commands => self.open(.window),
            .reset => try self.apply(app, .reset, now),
            .enter => if (self.firstMatch()) |page| try app.activate(.{ .page = page }, now),
            .search => {
                app.desk.main.controls.keyboard = null;
                self.focusQuery();
            },
        },
        else => unreachable,
    }
}

fn plot(self: *Demo, c: Canvas, b: ui.Rect) !void {
    if (b.width < 70 or b.height < 90) return;
    const colors = c.colors();
    const label = switch (self.preview.kind) {
        .area => translate(.area),
        .line => translate(.line),
        .bar => translate(.bar),
        else => unreachable,
    };
    try c.strong(rect(b.x, b.y, b.width, 27), label, 15, colors.ink);
    const show_pad = b.height >= 400 and b.width >= 257;
    const chart = rect(b.x, b.y + 42, b.width, b.height - 42 - @as(f32, if (show_pad) 172 else 0));
    const series = [_]UI.Charts.Series{
        .{ .name = translate(.desktop), .values = &.{ 114, 157, 113, 206, 190, 283, 252 } },
        .{ .name = translate(.mobile), .values = &.{ 51, 99, 82, 139, 94, 165, 147 } },
    };
    const labels = &[_][]const u8{ translate(.mon), translate(.tue), translate(.wed), translate(.thu), translate(.fri), translate(.sat), translate(.sun) };
    const opts = UI.Charts.Options{ .legend = self.preview.legend, .grid = self.preview.grid };
    var canvas = c;
    canvas.interactive = !self.menu.isOpen();
    if (show_pad) try self.pad(c, rect(b.x, ui.bottom(b) - 150, b.width, 150), &series);
    _ = switch (self.preview.kind) {
        .area => try (UI.Charts.AreaChart{ .series = &series, .labels = labels, .options = opts, .fade = 0.95, .opacity = 0.46, .dots = self.preview.dots }).paint(canvas, chart),
        .line => try (UI.Charts.LineChart{ .series = &series, .labels = labels, .options = opts, .dots = self.preview.dots }).paint(canvas, chart),
        .bar => try (UI.Charts.BarChart{ .series = &series, .labels = labels, .options = opts }).paint(canvas, chart),
        else => unreachable,
    };
}

fn pad(self: *Demo, c: Canvas, panel: ui.Rect, series: []const UI.Charts.Series) !void {
    try c.toolbarSurface(panel, 13);
    const totals = panel.width >= 456;
    const x = if (totals) ui.right(panel) - 230 else ui.cx(panel) - 98;
    const y = ui.cy(panel) - 55;
    const ink = c.tone(0xd0cec6, 0x363839);
    if (totals) {
        const left = panel.x + 27;
        const width = x - left - 60;
        try c.vline(x - 31, panel.y + 25, panel.height - 50, c.tone(0x383836, 0xcacac7));
        try c.strong(rect(left, y, width, 22), translate(.weekly_totals), 12, ink);
        for (series, 0..) |sample, i| {
            var sum: f32 = 0;
            for (sample.values) |value| sum += value;
            const row = rect(left, y + 33 + ui.f(i) * 36, width, 32);
            try c.label(row, sample.name, 13, ink);
            try c.text(row, .{ .right = true, .face = .code, .value = try c.format("{d:.0}", .{sum}), .size = 16, .color = c.colors().ink });
        }
    }
    const keys = [_]struct { PadAction, ui.Icon, []const u8, f32, f32 }{
        .{ .previous, .back, translate(.previous_chart), 0, 0 },
        .{ .next, .forward, translate(.next_chart), 52, 0 },
        .{ .theme, if (c.list.theme == .dark) .sun else .moon, translate(.switch_color_theme), 104, 0 },
        .{ .commands, .command, translate(.open_chart_menu), 156, 0 },
        .{ .enter, .enter, translate(.open_the_first_matching_example), 104, 68 },
        .{ .search, .search, translate(.search_examples), 156, 68 },
    };
    for (keys) |key| {
        const box = rect(x + key[3], y + key[4], 41, 41);
        const action = Action{ .pad = key[0] };
        const state = if (key[0] == .enter and self.firstMatch() == null) UI.components.State{ .disabled = true } else try c.state(box, action, key[2]);
        const cap = try ui.Keycap.surface(c, box, .tool(c, false), state);
        try c.icon(cap, key[1], 18, if (state.disabled) c.colors().dim else c.list.theme.iconColor(key[1]));
    }
    try c.textButton(rect(x, y + 68, 93, 41), .{ .pad = .reset }, .{ .label = "重置图表" });
}

fn matches(self: *Demo, page: types.Page) bool {
    const text = self.form.control(self.query).search.value();
    return page != .toolbar and UI.i18n.matches(page.info().title, text);
}

pub fn firstMatch(self: *Demo) ?types.Page {
    for (types.pages) |page| if (self.matches(page)) return page;
    return null;
}

fn catalogue(self: *Demo, c: Canvas, b: ui.Rect) !void {
    const colors = c.colors();
    try c.strong(rect(b.x, b.y, b.width, 27), translate(.find_components), 15, colors.ink);
    try self.form.paint(c, rect(b.x, b.y + 39, b.width, 32));
    const height = std.math.clamp((b.height - 85) / ui.f(types.pages.len - 1), 26, 50);
    var y = b.y + 84;
    var highlight = c.clipped(b).listHighlight(@src(), .{ .gap = 3, .radius = 6 });
    for (types.pages, 0..) |page, i| {
        if (!self.matches(page)) continue;
        const row = rect(b.x, y, b.width, height - 3);
        _ = try c.listItem(&highlight, row, .{ .page = page }, "");
        try c.icon(rect(row.x + 4, row.y, 26, row.height), page.info().icon, 15, c.list.theme.iconColor(page.info().icon));
        try c.fittedTitle(rect(row.x + 36, row.y, row.width - 104, row.height), c.tr(page.info().title), 12.7, .ui, colors.ink);
        try (ui.Keycap{ .label = try c.format("Ctrl + {d}", .{(i + 1) % 10}), .compact = true, .size = 11.3, .ink = colors.sub }).paint(c, rect(ui.right(row) - 62, ui.cy(row) - 10, 53, 20), .{});
        y += height;
    }
    try highlight.paint();
    if (self.firstMatch() == null) try c.center(rect(b.x, y, b.width, 40), translate(.no_matching_components), 12.5, colors.muted);
}

pub fn paint(self: *Demo, canvas: Canvas, area: ui.Rect) !void {
    const c = canvas.clipped(area);
    const colors = c.colors();
    try ui.Surface.frameStyle(c, area, c.style(.picker), 6);
    const strip = rect(area.x + 1, area.y + 1, area.width - 2, 43);
    try c.material(strip, c.colors().bar, 7, .chrome, 1);
    try c.hline(strip.x, ui.bottom(strip), strip.width, colors.edge);
    const compact = area.width < 351;
    var origin = ui.Point{ .x = strip.x + 7, .y = ui.bottom(strip) - 5 };
    const w: f32 = if (compact) 53 else 66;
    var highlight = c.clipped(strip).listHighlight(@src(), .{});
    for ([_]Title{ .window, .tools, .help }, [_][]const u8{ translate(.window), translate(.tools), translate(.help) }, 0..) |title, text, i| {
        const trigger = rect(strip.x + 7 + w * ui.f(i), strip.y + 6, w, 31);
        const active = self.title == title and self.menu.isOpen();
        if (active) origin.x = trigger.x;
        try Menu.barButton(c, &highlight, trigger, .{ .menu_title = title }, text, active);
    }
    try highlight.paint();
    self.search_toggle.label = if (compact) "" else translate(.menu_search);
    const toggle_w: f32 = if (compact) 44 else 116;
    if (strip.width >= 620) try c.renderStylePicker(rect(ui.right(strip) - toggle_w - 284, strip.y + 6, 254, 31), Action.renderStyle);
    try c.toggle(rect(ui.right(strip) - toggle_w - 12, strip.y + 5, toggle_w, 33), .menu_search, &self.search_toggle);

    const inner = rect(area.x + 20, area.y + 64, area.width - 40, area.height - 84);
    const wide = inner.width > 572;
    const side = if (wide) @min(inner.width * 0.39, 306) else inner.width;
    if (wide) {
        const box = rect(inner.x, inner.y, inner.width - side - 44, inner.height);
        try self.plot(c.clipped(box), box);
        try c.vline(ui.right(box) + 22, box.y, box.height, colors.line);
    }
    const search_area = rect(ui.right(inner) - side, inner.y, side, inner.height);
    var catalogue_canvas = c.clipped(search_area);
    catalogue_canvas.list_hover = !self.menu.isOpen();
    try self.catalogue(catalogue_canvas, search_area);
    if (self.menu.isOpen()) {
        const checks = [_]Menu.Check{
            .{ .cmd = .area, .checked = self.preview.kind == .area },
            .{ .cmd = .line, .checked = self.preview.kind == .line },
            .{ .cmd = .bar, .checked = self.preview.kind == .bar },
            .{ .cmd = .dots, .checked = self.preview.dots },
            .{ .cmd = .legend, .checked = self.preview.legend },
            .{ .cmd = .grid, .checked = self.preview.grid },
            .{ .cmd = .dark, .checked = c.list.theme == .dark },
            .{ .cmd = .light, .checked = c.list.theme == .light },
        };
        _ = try self.menu.paint(c, origin, .{ .map = map, .checks = &checks });
    }
}
