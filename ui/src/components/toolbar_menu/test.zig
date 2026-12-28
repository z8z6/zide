const std = @import("std");
const t = std.testing;
const ui = @import("../controls.zig");
const Draw = @import("../../draw_list.zig");
const Command = enum { panel, open, theme, dark, light, close };
const Menu = @import("root.zig").ToolbarMenu(Command);
const Action = union(enum) { popup: Menu.Target, host };
const Kit = ui.Toolkit(Action);

const entries = [_]Menu.Item{
    .{ .group = "编辑器", .name = "工具", .icon = .tools, .cmd = .panel, .disabled = true },
    .{ .name = "打开文件", .icon = .file, .cmd = .open, .shortcut = "Ctrl + O", .checked = true },
    .{ .group = "外观", .name = "颜色", .icon = .palette, .cmd = .theme, .children = &.{
        .{ .cmd = .dark, .name = "深色", .icon = .moon },
        .{ .cmd = .light, .name = "浅色", .icon = .sun },
    } },
    .{ .name = "关闭", .icon = .close, .cmd = .close, .separator = true, .checkbox = true },
};

fn map(target: Menu.Target) Action {
    return .{ .popup = target };
}

test "toolbar filtering, disabled actions, hidden search and keyboard submenus" {
    var menu: Menu = .{};
    defer menu.deinit(t.allocator);
    menu.open(&entries, .{ .show_search = true });
    try t.expect(menu.activate(.{ .row = .{ .level = 0, .index = 0 } }) == null);
    try menu.typeText(t.allocator, "文件");
    try t.expectEqual(Command.open, menu.current().?.cmd);
    _ = menu.key(.select_all);
    try menu.typeText(t.allocator, "ctrl");
    try t.expectEqual(Command.open, menu.current().?.cmd);
    try menu.typeText(t.allocator, "x");
    try t.expect(menu.key(.enter) == null and menu.isOpen());
    menu.showSearch(false);
    try menu.typeText(t.allocator, "abc");
    try t.expectEqualStrings("", menu.search.value());
    _ = menu.key(.down);
    try t.expectEqual(Command.open, menu.current().?.cmd);
    _ = menu.key(.down);
    _ = menu.key(.right);
    try t.expectEqual(Command.dark, menu.current().?.cmd);
    _ = menu.key(.escape);
    try t.expectEqual(Command.theme, menu.current().?.cmd);
    _ = menu.key(.enter);
    _ = menu.key(.down);
    try t.expectEqual(Command.light, menu.key(.enter).?);
    try t.expect(!menu.isOpen());
}

fn containsText(list: *const Draw.List, value: []const u8) bool {
    for (list.commands.items) |cmd| if (cmd.paint == .text and std.mem.eql(u8, value, cmd.paint.text.value)) return true;
    return false;
}

const branch: Menu.Target = .{ .row = .{ .level = 0, .index = 2 } };
const sibling: Menu.Target = .{ .row = .{ .level = 0, .index = 3 } };
const child: Menu.Target = .{ .row = .{ .level = 1, .index = 0 } };

test "moving outside a menu preserves keyboard focus until a row is hovered" {
    var menu: Menu = .{};
    defer menu.deinit(t.allocator);
    menu.open(&entries, .{ .show_search = true });
    try menu.typeText(t.allocator, "文件");
    menu.hover(null, .{ .x = 1100, .y = 39 }, 0, false);
    menu.hover(.block, .{ .x = 42, .y = 20 }, 0.1, false);
    try t.expectEqual(Command.open, menu.current().?.cmd);
    menu.showSearch(false);
    _ = menu.key(.down);
    menu.hover(sibling, .{ .x = 42, .y = 120 }, 0.2, false);
    try t.expectEqual(Command.close, menu.current().?.cmd);
    menu.hover(null, .{ .x = 410, .y = 120 }, 0.3, false);
    try t.expect(menu.current() == null);
}

test "continuous mouse movement never restarts the branch timers" {
    var menu: Menu = .{};
    defer menu.deinit(t.allocator);
    menu.open(&entries, .{});
    menu.pages[0].bounds = ui.rect(10, 10, 210, 300);
    menu.hover(branch, .{ .x = 90, .y = 100 }, 0, false);
    menu.hover(branch, .{ .x = 92, .y = 101 }, 0.08, false);
    try t.expectEqual(1, menu.depth);
    menu.hover(branch, .{ .x = 94, .y = 101 }, 0.17, false);
    try t.expectEqual(2, menu.depth);
    menu.pages[1].bounds = ui.rect(222, 90, 180, 152);
    menu.hover(child, .{ .x = 248, .y = 105 }, 0.20, false);
    menu.hover(null, .{ .x = 250, .y = 245 }, 0.22, false);
    menu.hover(null, .{ .x = 250, .y = 256 }, 0.24, false);
    try t.expectEqual(2, menu.depth);
    menu.hover(null, .{ .x = 250, .y = 275 }, 0.28, false);
    try t.expectEqual(1, menu.depth);
    try t.expect(menu.current() == null);
}

test "diagonal paths to either side and brief exits retain a submenu, returning to a sibling closes it" {
    for ([_]f32{ -1, 1 }) |dir| {
        var menu: Menu = .{};
        defer menu.deinit(t.allocator);
        menu.open(&entries, .{});
        menu.pages[0].bounds = ui.rect(245, 10, 200, 320);
        menu.hover(branch, .{ .x = 345, .y = 100 }, 0, true);
        menu.pages[0].anchor = ui.rect(251, 86, 188, 28);
        menu.pages[1].bounds = ui.rect(245 + 202 * dir, 85, 200, 200);
        const crossing = ui.Point{ .x = 345 + 50 * dir, .y = 134 };
        const inside = ui.Point{ .x = 345 + 120 * dir, .y = 155 };
        menu.hover(sibling, crossing, 0.01, false);
        menu.hover(sibling, crossing, 0.10, false);
        try t.expectEqual(2, menu.depth);
        menu.hover(child, inside, 0.11, false);
        menu.hover(null, .{ .x = inside.x, .y = 290 }, 0.12, false);
        menu.hover(.block, .{ .x = inside.x, .y = 284 }, 0.14, false);
        menu.hover(child, inside, 0.22, false);
        try t.expectEqual(.dark, menu.current().?.cmd);
        menu.hover(sibling, crossing, 0.23, false);
        menu.hover(sibling, .{ .x = 345, .y = 135 }, 0.29, false);
        try t.expectEqual(1, menu.depth);
        try t.expectEqual(.close, menu.current().?.cmd);
        menu.hover(branch, .{ .x = 345, .y = 100 }, 0.30, true);
        menu.pages[1].bounds = ui.rect(245 + 202 * dir, 85, 200, 200);
        menu.hover(.block, .{ .x = 345 + 98 * dir, .y = 100 }, 0.31, true);
        menu.hover(null, .{ .x = 345 + 101 * dir, .y = 100 }, 0.62, true);
        try t.expectEqual(2, menu.depth);
        menu.hover(.block, .{ .x = 345, .y = 118 }, 0.63, true);
        try t.expectEqual(1, menu.depth);
    }
}

test "menu icon roles override shared shapes without changing the default" {
    const theme = @import("../../theme.zig");
    const reset: Menu.Item = .{ .name = "Reset", .cmd = .panel, .icon = .crosshair, .icon_group = .search };
    const target: Menu.Item = .{ .name = "Target", .cmd = .panel, .icon = .crosshair };
    for (std.enums.values(theme.Theme)) |palette| {
        try t.expectEqual(palette.iconGroupColor(.search), reset.iconColor(palette));
        try t.expectEqual(palette.iconGroupColor(.execution), target.iconColor(palette));
    }
}

test "toolbar groups, icons, search slots, hover cascades and scrolling fit the host surface" {
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    var list = Draw.List{ .allocator = t.allocator };
    defer list.deinit();
    var ctl: Kit.Controls = .{ .allocator = t.allocator };
    defer ctl.deinit();
    var c: Kit.Canvas = .{ .list = &list, .controls = &ctl, .scratch = arena.allocator(), .time = 1, .scale = 1.5, .clip = ui.rect(0, 0, 800, 500) };
    const origin = ui.Point{ .x = 10, .y = 35 };
    var menu: Menu = .{};
    defer menu.deinit(t.allocator);
    menu.open(&entries, .{ .show_search = true });
    const full = try menu.paint(c, origin, .{ .map = map });
    try t.expectEqual(c.style(.menu).background, list.commands.items[0].paint.rectangle.color);
    try t.expect(containsText(&list, "编辑器") and containsText(&list, "外观"));
    try t.expect(!menu.search_bounds.empty());
    var check = false;
    var icons: usize = 0;
    for (list.commands.items) |cmd| if (cmd.paint == .icon) {
        icons += 1;
        if (cmd.paint.icon.kind == .check) check = true;
    };
    try t.expect(check and icons >= entries.len + 3);
    try menu.typeText(t.allocator, "文件");
    list.clear();
    ctl.begin(1.1);
    _ = try menu.paint(c, origin, .{ .map = map });
    try t.expect(containsText(&list, "编辑器") and !containsText(&list, "外观"));
    for (ctl.hits.items) |hit| if (hit.action.popup == .row) try t.expectEqual(1, hit.action.popup.row.index);
    menu.showSearch(false);
    list.clear();
    ctl.begin(1.2);
    const plain = try menu.paint(c, origin, .{ .map = map });
    try t.expect(menu.search_bounds.empty() and plain.height < full.height);
    for (ctl.hits.items) |h| if (h.action.popup == .row and h.action.popup.row.index == 2) {
        ctl.pointer = .{ .x = ui.cx(h.bounds), .y = ui.cy(h.bounds) };
    };
    _ = try menu.paint(c, origin, .{ .map = map });
    try t.expectEqual(1, menu.depth);
    c.time += 0.2;
    _ = try menu.paint(c, origin, .{ .map = map });
    try t.expectEqual(2, menu.depth);
    _ = try menu.paint(c, origin, .{ .map = map });
    try t.expect(menu.pages[1].bounds.x >= ui.right(plain));
    c.clip = ui.rect(0, 0, 237, 156);
    ctl.begin(c.time);
    _ = try menu.paint(c, origin, .{ .map = map });
    try t.expect(menu.pages[1].inline_page);
    for (ctl.hits.items) |h| if (h.action.popup == .row) try t.expectEqual(1, h.action.popup.row.level);
    menu.hover(null, ui.none, c.time, true);
    try t.expectEqual(2, menu.depth);
    _ = menu.activate(.back);
    _ = menu.key(.end);
    _ = try menu.paint(c, origin, .{ .map = map });
    const page = &menu.pages[0];
    try t.expect(page.scroll > 0 and page.scroll == page.limit);
    menu.wheel(.{ .x = ui.cx(page.viewport), .y = ui.cy(page.viewport) }, -10);
    try t.expectEqual(0, page.scroll);
}

test "an inline child opens on click or keyboard, never by covering the menu trigger" {
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    var list = Draw.List{ .allocator = t.allocator };
    defer list.deinit();
    var ctl: Kit.Controls = .{ .allocator = t.allocator, .reduce_motion = true };
    defer ctl.deinit();
    var c: Kit.Canvas = .{ .list = &list, .controls = &ctl, .scratch = arena.allocator(), .time = 1, .scale = 1, .clip = ui.rect(0, 0, 310, 400) };
    const origin = ui.Point{ .x = 255, .y = 376 };
    var menu: Menu = .{};
    defer menu.deinit(t.allocator);
    menu.open(&entries, .{ .width = 265 });
    _ = try menu.paint(c, origin, .{ .map = map });
    for (ctl.hits.items) |hit| {
        if (!std.meta.eql(hit.action, map(branch))) continue;
        ctl.pointer = .{ .x = ui.cx(hit.bounds), .y = ui.cy(hit.bounds) };
        break;
    } else return error.NoBranch;
    menu.open(&entries, .{ .width = 265 });
    _ = try menu.paint(c, origin, .{ .map = map });
    try t.expectEqual(1, menu.depth);
    try t.expectEqual(Command.theme, menu.current().?.cmd);
    c.time += 0.5;
    _ = try menu.paint(c, origin, .{ .map = map });
    try t.expectEqual(1, menu.depth);
    _ = menu.activate(branch);
    _ = try menu.paint(c, origin, .{ .map = map });
    try t.expect(menu.depth == 2 and menu.pages[1].inline_page);
    _ = menu.activate(.back);
    _ = menu.key(.right);
    try t.expectEqual(Command.dark, menu.current().?.cmd);
}

test "reduced motion adds and removes child controls in the same paint as their labels" {
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    var list = Draw.List{ .allocator = t.allocator };
    defer list.deinit();
    var ctl: Kit.Controls = .{ .allocator = t.allocator, .reduce_motion = true };
    defer ctl.deinit();
    const c: Kit.Canvas = .{ .list = &list, .controls = &ctl, .scratch = arena.allocator(), .time = 1, .scale = 1, .clip = ui.rect(0, 0, 820, 420) };
    var menu: Menu = .{};
    defer menu.deinit(t.allocator);
    menu.open(&entries, .{});
    const origin = ui.Point{ .x = 10, .y = 8 };
    _ = try menu.paint(c, origin, .{ .map = map });
    for (ctl.hits.items) |hit| {
        if (std.meta.eql(hit.action, map(branch))) ctl.pointer = .{ .x = ui.cx(hit.bounds), .y = ui.cy(hit.bounds) };
    }
    for ([_]bool{ true, false }) |visible| {
        if (!visible) ctl.pointer = .{ .x = 4, .y = 240 };
        ctl.begin(c.time);
        list.clear();
        _ = try menu.paint(c, origin, .{ .map = map });
        const clickable = for (ctl.hits.items) |hit| {
            if (std.meta.eql(hit.action, map(child))) break true;
        } else false;
        try t.expectEqual(visible, clickable);
        try t.expectEqual(visible, containsText(&list, "深色"));
    }
}

test "matte toolbar hover follows the same corners as the open button in both themes" {
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const box = ui.rect(8, 4, 60, 26);
    for ([_]@import("../../theme.zig").Theme{ .dark, .light }) |theme| {
        var list = Draw.List{ .allocator = t.allocator, .render_style = .matte, .theme = theme };
        defer list.deinit();
        var ctl: Kit.Controls = .{ .allocator = t.allocator, .reduce_motion = true, .pointer = .{ .x = ui.cx(box), .y = ui.cy(box) } };
        defer ctl.deinit();
        const c: Kit.Canvas = .{ .list = &list, .controls = &ctl, .scratch = arena.allocator(), .time = 1, .scale = 1, .clip = ui.rect(0, 0, 400, 40) };
        var highlight = c.listHighlight(@src(), .{});
        try Menu.barButton(c, &highlight, box, .host, "窗口", true);
        try Menu.barButton(c, &highlight, ui.rect(80, 4, 60, 32), .host, "编辑", false);
        try highlight.paint();
        const backdrop = list.commands.items[0];
        try t.expectEqual(box, backdrop.bounds);
        try t.expectEqual(box.height * 0.5, backdrop.paint.rectangle.radius);
        const cap = for (list.commands.items) |cmd| {
            if (cmd.paint == .rectangle and cmd.paint.rectangle.material == .button_cap) break cmd.paint.rectangle;
        } else return error.MissingMenuCap;
        try t.expectEqual(cap.radius, backdrop.paint.rectangle.radius);
    }
}

test "menu shortcuts and source captions still match after switching language" {
    const i18n = @import("../../i18n.zig");
    const previous = i18n.language();
    defer i18n.setLanguage(previous);
    var menu: Menu = .{};
    defer menu.deinit(t.allocator);
    menu.open(&entries, .{ .show_search = true });
    i18n.setLanguage(.en);
    try menu.typeText(t.allocator, "OPEN FILE");
    try t.expectEqual(.open, menu.current().?.cmd);
    i18n.setLanguage(.zh);
    try t.expect(menu.matches(0, entries[1]));
    try t.expectEqualStrings("打开文件", menu.current().?.name);
    menu.shortcuts = &.{.{ .cmd = .open, .label = "Ctrl + Shift + K" }};
    _ = menu.key(.select_all);
    try menu.typeText(t.allocator, "ctrl+shift+k");
    try t.expectEqualStrings("Ctrl + Shift + K", menu.current().?.shortcut);
    _ = menu.key(.select_all);
    try menu.typeText(t.allocator, "Ctrl + O");
    try t.expect(menu.current() == null);
}

test "the light menu slides one backdrop between real rows without changing click targets" {
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    var list = Draw.List{ .allocator = t.allocator, .theme = .light };
    defer list.deinit();
    var ctl: Kit.Controls = .{ .allocator = t.allocator };
    defer ctl.deinit();
    var c: Kit.Canvas = .{ .list = &list, .controls = &ctl, .scratch = arena.allocator(), .time = 0, .scale = 1, .clip = ui.rect(0, 0, 610, 420) };
    var menu: Menu = .{};
    defer menu.deinit(t.allocator);
    menu.open(&entries, .{ .show_search = false });
    const origin = ui.Point{ .x = 4, .y = 8 };
    _ = try menu.paint(c, origin, .{ .map = map });
    try t.expectEqual(ui.rgb(0xfdfdfc), list.commands.items[0].paint.rectangle.color);
    var rows: [entries.len]ui.Rect = @splat(.{});
    for (ctl.hits.items) |hit| {
        if (hit.action.popup == .row) rows[hit.action.popup.row.index] = hit.bounds;
    }
    try t.expect(rows[0].empty() and !rows[1].empty() and !rows[3].empty());
    for ([_]f32{ 0, 0.2, 0.24, 0.4, 0.41 }, 0..) |now, step| {
        c.time = now;
        list.clear();
        ctl.begin(now);
        ctl.reduce_motion = step == 4;
        const row: usize = if (step == 0 or step == 4) 1 else 3;
        ctl.pointer = .{ .x = ui.cx(rows[row]), .y = ui.cy(rows[row]) };
        _ = try menu.paint(c, origin, .{ .map = map });
        try t.expectEqual(row, ctl.hit(ctl.pointer).?.action.popup.row.index);
        if (step == 0) continue;
        var y: ?f32 = null;
        for (list.commands.items) |cmd| {
            if (cmd.paint != .rectangle or !std.meta.eql(cmd.paint.rectangle.color, c.resolve(.menu_item, .{ .hovered = true }).background)) continue;
            try t.expectEqual(.matte_control, cmd.paint.rectangle.material);
            try t.expectEqual(menu.options.row_height * 0.5, cmd.paint.rectangle.radius);
            try t.expect(y == null);
            try t.expectEqual(menu.pages[0].viewport, cmd.clip);
            try t.expectEqual(rows[row].height - 1, cmd.bounds.height);
            y = ui.cy(cmd.bounds);
        }
        try t.expect(y != null);
        if (step == 2) {
            try t.expect(y.? > ui.cy(rows[1]) and y.? < ui.cy(rows[3]));
        } else try t.expectEqual(ui.cy(if (step == 3) rows[3] else rows[1]), y.?);
    }
}
