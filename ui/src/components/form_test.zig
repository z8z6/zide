const std = @import("std");
const t = std.testing;
const Form = @import("form.zig");
const ui = @import("controls.zig");
const Context = @import("context.zig");
const Draw = @import("../draw_list.zig");

fn key(form: *Form, code: Context.Key) Form.Result {
    const down = form.dispatch(.{ .key = .{ .code = code } });
    const up = form.dispatch(.{ .key = .{ .code = code, .action = .release } });
    return if (up.changed != null or up.activated != null) up else down;
}
fn press(form: *Form, x: f32, y: f32, down: bool) Form.Result {
    return form.dispatch(.{ .pointer_button = .{ .position = .{ .x = x, .y = y }, .pressed = down } });
}
fn click(form: *Form, r: ui.Rect) Form.Result {
    _ = press(form, ui.cx(r), ui.cy(r), true);
    return press(form, ui.cx(r), ui.cy(r), false);
}

test "form focus, live error recovery, Unicode, read-only and disabled controls" {
    var form = try Form.init(t.allocator, .{});
    defer form.deinit();
    const name = try form.add("名称", .{ .input = .{ .placeholder = "必填" } }, .{ .required = true });
    const off = try form.add("跳过", .{ .toggle = .{} }, .{ .disabled = true });
    const yes = try form.add("同意", .{ .checkbox = .{ .label = "启用" } }, .{ .required = true });
    const mode = try form.add("视图", .{ .radio = .{ .items = &.{ "单列", "双列" } } }, .{});
    const apply = try form.add("", .{ .action = .{ .label = "提交", .style = .primary } }, .{});
    form.arrange(ui.rect(8, 6, 360, 320));
    try t.expect(!form.validate());
    try t.expectEqual(name, form.tree.focused().?);
    try t.expectEqual(name, (try form.typeText("测试📁")).changed.?);
    try t.expect(!form.tree.node(name).invalid);
    _ = key(&form, .left);
    _ = key(&form, .backspace);
    try t.expectEqualStrings("测📁", form.control(name).input.value());
    form.control(name).input.read_only = true;
    try t.expect((try form.typeText("x")).changed == null);
    try t.expect(key(&form, .delete).changed == null);
    _ = key(&form, .tab);
    try t.expectEqual(yes, form.tree.focused().?);
    try t.expectEqual(yes, key(&form, .space).changed.?);
    try t.expect(form.validate());
    try t.expect(!form.control(off).toggle.checked);
    _ = key(&form, .tab);
    try t.expectEqual(mode, key(&form, .right).changed.?);
    try t.expectEqualStrings("双列", form.control(mode).radio.current().?);
    _ = key(&form, .tab);
    try t.expectEqual(apply, key(&form, .enter).activated.?);
    _ = form.dispatch(.{ .key = .{ .code = .tab, .shift = true } });
    try t.expectEqual(mode, form.tree.focused().?);
}

test "dragging beyond a slider, capture loss, switch release and select dismissal" {
    var form = try Form.init(t.allocator, .{});
    defer form.deinit();
    const toggle = try form.add("开关", .{ .toggle = .{} }, .{});
    const slider = try form.add("数值", .{ .slider = .{ .min = 10, .max = 30, .step = 2, .value = 14 } }, .{});
    const sort = try form.add("排序", .{ .select = .{ .items = &.{ "A", "B", "C" } } }, .{});
    form.arrange(ui.rect(0, 0, 450, 270));
    const track = form.tree.node(slider).bounds;
    _ = press(&form, ui.cx(track), ui.cy(track), true);
    try t.expect(form.tree.hasCapture());
    try t.expectEqual(20, form.control(slider).slider.value);
    _ = form.dispatch(.{ .pointer_move = .{ .x = 700, .y = -90 } });
    try t.expectEqual(30, form.control(slider).slider.value);
    try t.expectEqual(slider, press(&form, 600, -10, false).committed.?);
    try t.expect(!form.tree.hasCapture());
    const box = form.tree.node(toggle).bounds;
    _ = press(&form, ui.cx(box), ui.cy(box), true);
    _ = form.dispatch(.capture_lost);
    _ = press(&form, ui.cx(box), ui.cy(box), false);
    try t.expect(!form.control(toggle).toggle.checked);
    try t.expectEqual(toggle, click(&form, box).changed.?);
    _ = click(&form, form.tree.node(sort).bounds);
    try t.expect(form.tree.menuOpen());
    _ = key(&form, .down);
    _ = key(&form, .escape);
    try t.expectEqual(0, form.control(sort).select.selected);
    _ = key(&form, .space);
    _ = key(&form, .end);
    try t.expectEqual(sort, key(&form, .enter).changed.?);
    try t.expectEqual(2, form.control(sort).select.selected);
    _ = click(&form, form.tree.node(sort).bounds);
    try t.expectEqual(sort, click(&form, form.control(sort).select.menu).changed.?);
    try t.expectEqual(1, form.control(sort).select.selected);
}

test "search boxes work without a menu, clear on release and preserve UTF-8 selection" {
    var form = try Form.init(t.allocator, .{});
    defer form.deinit();
    const search = try form.add("查找", .{ .search = .{ .placeholder = "搜索文件" } }, .{});
    form.arrange(ui.rect(0, 0, 390, 130));
    const box = form.tree.node(search).bounds;
    _ = click(&form, box);
    try t.expectEqual(search, (try form.typeText("书签")).changed.?);
    try t.expectEqual(search, key(&form, .enter).committed.?);
    const field = &form.control(search).search;
    const clear = field.clearBounds(box);
    try t.expect(!clear.empty());
    _ = press(&form, ui.cx(clear), ui.cy(clear), true);
    _ = press(&form, box.x, box.y, false);
    try t.expectEqualStrings("书签", field.value());
    try t.expectEqual(search, click(&form, clear).changed.?);
    try t.expectEqualStrings("", field.value());
    try t.expect(field.clearBounds(box).empty());
    try form.setText(search, "中文");
    _ = try form.typeText("文件");
    try t.expectEqualStrings("文件", field.value());
    try t.expectEqual(search, key(&form, .escape).changed.?);
    try t.expectEqualStrings("", field.value());
}

test "programmatic changes, first validation before layout and dynamic visibility" {
    var form = try Form.init(t.allocator, .{});
    defer form.deinit();
    const choice = try form.add("选项", .{ .segments = .{ .items = &.{ "A", "B" }, .selected = std.math.maxInt(usize) } }, .{});
    _ = try form.add("其他", .{ .toggle = .{} }, .{});
    const name = try form.add("名称", .{ .input = .{} }, .{ .required = true });
    try t.expect(!form.validate());
    const viewport = ui.rect(4, 6, 355, 76);
    form.arrange(viewport);
    try t.expectEqual(name, form.tree.focused().?);
    const note = form.tree.node(form.fields.items[2].note).bounds;
    try t.expectEqual(form.tree.node(name).bounds.x, note.x);
    try t.expect(ui.bottom(note) <= ui.bottom(viewport));
    try t.expect(ui.right(note) <= ui.right(viewport) - 8);
    try form.setText(name, "示例");
    try t.expect(!form.tree.node(name).invalid);
    try form.setText(name, "");
    try t.expect(!form.validate());
    form.setDisabled(name, true);
    try t.expect(form.tree.focused() == null);
    try t.expect(form.validate());
    form.setDisabled(name, false);
    try t.expect(!form.validate());
    form.setHidden(name, true);
    try t.expect(form.validate());
    try t.expectEqual(0, form.scroll);
    try t.expect(form.tree.node(name).clip.empty());
    _ = key(&form, .tab);
    try t.expectEqual(choice, key(&form, .space).changed.?);
    try t.expectEqual(0, form.control(choice).segments.selected);
    const box = form.tree.node(choice).bounds;
    _ = press(&form, ui.cx(box), ui.cy(box), true);
    _ = key(&form, .tab);
    try t.expectEqual(choice, form.tree.focused().?);
    form.setHidden(choice, true);
    try t.expect(!form.tree.hasCapture() and form.tree.hovered() == null);
}

test "retained form renders all controls with a caller-defined action type and a clipped viewport" {
    const Kit = ui.Toolkit(enum { unrelated });
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    var ctl = Kit.Controls{ .allocator = t.allocator };
    defer ctl.deinit();
    var list = Draw.List{ .allocator = t.allocator };
    defer list.deinit();
    var form = try Form.init(t.allocator, .{});
    defer form.deinit();
    _ = try form.add("路径", .{ .input = .{ .placeholder = "输入目录" } }, .{ .hint = "支持中文" });
    const checks = try form.add("选项", .{ .checkbox = .{ .label = "覆盖", .checked = true } }, .{});
    _ = try form.add("字号", .{ .slider = .{ .value = 0.5 } }, .{});
    _ = try form.add("声音", .{ .toggle = .{ .checked = true } }, .{});
    _ = try form.add("布局", .{ .segments = .{ .items = &.{ "左", "中", "右" } } }, .{});
    _ = try form.add("模式", .{ .radio = .{ .items = &.{ "开", "关" } } }, .{});
    _ = try form.add("进度", .{ .progress = .{ .value = 0.42 } }, .{});
    const combo = try form.add("类型", .{ .select = .{ .items = &.{ "A", "B" } } }, .{});
    const last = try form.add("", .{ .action = .{ .label = "完成", .icon = .check } }, .{});
    const wide = ui.rect(5, 3, 500, 560);
    form.arrange(wide);
    try form.tree.buildDrawList(&list);
    try t.expect(list.commands.items.len > 28);
    const left = form.tree.node(checks).bounds.x;
    for ([_]@import("../theme.zig").Theme{ .dark, .light }) |theme| {
        list.clear();
        list.theme = theme;
        const c = Kit.Canvas{ .list = &list, .scratch = arena.allocator(), .controls = &ctl, .time = 1, .scale = 1.25, .clip = wide };
        form.arrange(wide);
        _ = click(&form, form.tree.node(combo).bounds);
        try form.paint(c, wide);
        try t.expect(form.tree.menuOpen());
        _ = key(&form, .escape);
        list.clear();
        const narrow = ui.rect(12, 7, 241, 167);
        try form.paint(c, narrow);
        try t.expect(form.tree.node(checks).bounds.x < left);
        try t.expectEqual(0, ctl.hits.items.len);
        for (list.commands.items) |cmd| try t.expect(std.meta.eql(cmd.clip, cmd.clip.intersect(narrow)));
        _ = key(&form, .tab);
        try t.expectEqual(last, form.tree.focused().?);
        try t.expect(ui.bottom(form.tree.node(last).bounds) <= ui.bottom(narrow));
        _ = key(&form, .tab);
        form.scroll = 0;
    }
}

test "fader preserves thumb offset, rotary gesture is relative, fine and capture safe" {
    var form = try Form.init(t.allocator, .{});
    defer form.deinit();
    const level = try form.add("Level", .{ .fader = .{ .value = 0.5 } }, .{});
    const dial = try form.add("Dial", .{ .knob = .{ .value = 0.5 } }, .{ .height = 74 });
    form.arrange(ui.rect(0, 0, 440, 200));
    const rail = form.tree.node(level).bounds;
    const x = ui.cx(rail) + 6;
    _ = press(&form, x, ui.cy(rail), true);
    try t.expectEqual(0.5, form.control(level).fader.value);
    try t.expectEqual(level, press(&form, 700, 20, false).committed.?);
    try t.expectEqual(1, form.control(level).fader.value);
    const b = form.tree.node(dial).bounds;
    try t.expectEqual(74, b.height);
    const point = ui.Point{ .x = ui.cx(b), .y = ui.cy(b) };
    _ = form.dispatch(.{ .pointer_button = .{ .position = point, .pressed = true, .shift = true } });
    try t.expectEqual(0.5, form.control(dial).knob.value);
    try t.expectEqual(dial, press(&form, point.x, point.y - 150, false).committed.?);
    try t.expectApproxEqAbs(@as(f32, 0.6), form.control(dial).knob.value, 0.0001);
    _ = press(&form, point.x, point.y, true);
    _ = form.dispatch(.{ .pointer_move = .{ .x = point.x + 145, .y = point.y } });
    try t.expectEqual(1, form.control(dial).knob.value);
    _ = form.dispatch(.capture_lost);
    try t.expect(press(&form, -200, 200, false).committed == null);
    try t.expectEqual(1, form.control(dial).knob.value);
    try t.expectEqual(dial, key(&form, .home).changed.?);
    try t.expectEqual(0, form.control(dial).knob.value);
    _ = key(&form, .page_up);
    try t.expectApproxEqAbs(@as(f32, 0.1), form.control(dial).knob.value, 0.0001);
    form.setDisabled(dial, true);
    _ = click(&form, b);
    try t.expect(form.tree.focused() != dial);
}
