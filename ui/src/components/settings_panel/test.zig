const std = @import("std");
const t = std.testing;
const ui = @import("../controls.zig");
const Draw = @import("../../draw_list.zig");
const Panel = @import("root.zig").SettingsPanel(enum { theme, size, sound, click, project });
const Action = union(enum) { prefs: Panel.Hit };
const Kit = ui.Toolkit(Action);

fn map(target: Panel.Hit) Action {
    return .{ .prefs = target };
}
const sections = [_]Panel.Section{
    .{ .title = "界面", .items = &.{
        .{ .id = .theme, .title = "颜色", .keywords = "Theme" },
        .{ .id = .size, .title = "字体大小", .description = "代码字号" },
    } },
    .{ .title = "Empty", .items = &.{} },
    .{ .title = "交互", .items = &.{
        .{ .id = .sound, .title = "声音", .width = 40 },
        .{ .id = .click, .title = "Click", .description = "选择时播放" },
    } },
    .{ .title = "数据", .items = &.{.{ .id = .project, .title = "工程目录" }} },
};

const Fixture = struct {
    panel: Panel = .{},
    ctl: Kit.Controls = .{ .allocator = t.allocator },
    list: Draw.List = .{ .allocator = t.allocator },
    scratch: std.heap.ArenaAllocator = .init(t.allocator),
    fn deinit(self: *Fixture) void {
        self.ctl.deinit();
        self.list.deinit();
        self.panel.deinit(t.allocator);
        self.scratch.deinit();
    }
    fn paint(self: *Fixture, width: f32, height: f32) ![]const Panel.Slot {
        const b = ui.rect(17, 22, width, height);
        self.list.clear();
        self.ctl.begin(0);
        const c = Kit.Canvas{ .list = &self.list, .controls = &self.ctl, .scratch = self.scratch.allocator(), .clip = b, .time = 0, .scale = 1.25 };
        return self.panel.paint(c, b, &sections, map);
    }
};

test "categories navigate one list, wheel and thumb track it without filtering" {
    var fixture: Fixture = .{};
    defer fixture.deinit();
    const p = &fixture.panel;
    const initial = try fixture.paint(760, 275);
    try t.expectEqual(5, p.matches);
    try t.expect(initial.len > 2 and initial[0].id == .theme and initial[2].id == .sound);
    try t.expectEqual(0, p.active.?);
    p.activate(.{ .category = 2 });
    const middle = try fixture.paint(760, 275);
    try t.expectEqual(.sound, middle[0].id);
    try t.expectEqual(2, p.active.?);
    try t.expectEqual(5, p.matches);
    p.wheel(ui.none, -6);
    _ = try fixture.paint(760, 275);
    try t.expectEqual(0, p.active.?);
    const point = ui.Point{ .x = ui.cx(p.thumb), .y = ui.cy(p.thumb) };
    try t.expectEqual(.thumb, fixture.ctl.hit(point).?.action.prefs);
    p.press(.thumb, point, false);
    p.drag(.thumb, .{ .x = point.x, .y = ui.bottom(p.track) });
    _ = try fixture.paint(760, 275);
    try t.expect(p.scroll == p.limit and p.active == 3);
    p.jump(3);
    _ = try fixture.paint(760, 800);
    try t.expect(p.scroll == 0 and p.thumb.empty() and p.active == 3);
}

test "an active row stays visible after an inline setting wraps" {
    var fixture: Fixture = .{};
    defer fixture.deinit();
    const p = &fixture.panel;
    _ = try fixture.paint(860, 600);
    p.keepVisible(.click);
    const rows = try fixture.paint(282, 190);
    const row = rows[rows.len - 1];
    // The next section header may also be visible, but the target control
    // must be fully clickable in the new viewport.
    try t.expectEqual(.click, row.id);
    try t.expect(p.scroll > 0 and p.pending_entry == null);
    try t.expect(row.control.y >= p.viewport.y and ui.bottom(row.control) <= ui.bottom(p.viewport));
    p.scrollTo(0);
    _ = try fixture.paint(282, 190);
    try t.expectEqual(0, p.scroll);
}

test "search matches terms across metadata, preserves original ids and reflows a compact host" {
    var fixture: Fixture = .{};
    defer fixture.deinit();
    const p = &fixture.panel;
    try p.filter(t.allocator, "界面 theME");
    const result = try fixture.paint(290, 230);
    try t.expectEqual(1, result.len);
    try t.expectEqual(.theme, result[0].id);
    try t.expect(result[0].control.y > result[0].bounds.y + 23);
    try t.expect(ui.right(result[0].control) <= ui.right(p.viewport));
    p.focusSearch();
    try t.expect(try p.typeText(t.allocator, "选择"));
    _ = try fixture.paint(780, 250);
    try t.expectEqual(2, p.active.?);
    try p.filter(t.allocator, "missing");
    try t.expectEqual(0, (try fixture.paint(290, 210)).len);
    try t.expect(p.active == null and p.scroll == 0 and p.thumb.empty());
    const clear = p.search.clearBounds(p.search_bounds);
    const action = fixture.ctl.hit(.{ .x = ui.cx(clear), .y = ui.cy(clear) }).?.action.prefs;
    try t.expectEqual(.clear, action);
    p.activate(action);
    _ = try fixture.paint(260, 140);
    try t.expect(p.searching and p.matches == 5);
    p.jump(3);
    _ = try fixture.paint(260, 140);
    try t.expect(p.nav_offset > 0 and p.active == 3);
}

test "existing panels share the application language and keep bilingual queries" {
    const i18n = @import("../../i18n.zig");
    const catalog = i18n.Catalog(.{
        .zh = .{ .font_size = "字体大小", .code_size = "代码字号", .interface = "界面" },
        .en = .{ .font_size = "Font size", .code_size = "Code size", .interface = "Interface" },
    });
    const previous = i18n.language();
    defer i18n.setLanguage(previous);
    i18n.setCatalog(catalog);
    defer i18n.setCatalog(null);
    var main: Fixture = .{};
    defer main.deinit();
    var detached: Fixture = .{};
    defer detached.deinit();
    try main.panel.filter(t.allocator, "字体");
    try detached.panel.filter(t.allocator, "FONT size");
    for ([_]i18n.Language{ .zh, .en, .zh }) |language| {
        i18n.setLanguage(language);
        for ([_]*Fixture{ &main, &detached }) |window| {
            const slots = try window.paint(820, 388);
            try t.expectEqual(1, slots.len);
            try t.expectEqual(.size, slots[0].id);
            const expected = if (language == .en) "Font size" else "字体大小";
            for (window.list.commands.items) |cmd| {
                if (cmd.paint == .text and std.mem.eql(u8, cmd.paint.text.value, expected)) break;
            } else return error.MissingTranslation;
        }
    }
    try t.expectEqualStrings("字体", main.panel.search.value());
    try t.expectEqualStrings("FONT size", detached.panel.search.value());
}
