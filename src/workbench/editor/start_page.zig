//! The empty editor keeps the dock's position and shares its hit area.
//! Only the project action intercepts clicks on the empty page.
const translate = @import("../../strings.zig").tr;
const ui = @import("../interface.zig");
const Keymap = @import("../commands/keymap.zig");
const rect = ui.rect;

const Hint = struct { label: []const u8, shortcut: []const u8 };
const row_height = 31;

pub fn paint(c: ui.Canvas, b: ui.Rect, keys: *const Keymap) !void {
    _ = try c.hit(b, .start_page, "");
    const heading = translate(.double_click_to_create_a_file);
    const full = b.width >= 240 and b.height >= 174;
    const size: f32 = if (full) 15 else 13;
    const caption: f32 = if (b.height >= 32 and c.font(.ui, size).width(heading) + 12 <= b.width) 32 else 0;
    const logo = @max(0, @min(b.width - 8, b.height - caption - 12, if (full) @as(f32, 64) else 48));
    const base_height = (if (logo >= 24) logo + 10 else 0) + caption + @as(f32, if (full) 44 else 0);

    const hints = try shortcuts(c, keys);
    var hint_height: f32 = 0;
    for (hints) |hint| {
        if (hint.shortcut.len != 0) hint_height += row_height;
    }
    if (hint_height > 0) hint_height += 4;
    if (!full or base_height + hint_height + 24 > b.height) hint_height = 0;
    const top = ui.cy(b) - (base_height + hint_height) * 0.5;
    var y = top;
    if (logo >= 24) {
        try c.artwork(rect(b.x, y, b.width, logo), @embedFile("app-icon.bgra"), logo, 0.96);
        y += logo + 10;
    }
    if (caption > 0) try c.center(rect(b.x, y, b.width, caption), heading, size, c.colors().ink);
    if (!full) return;
    y += caption + 16;
    if (hint_height > 0) {
        try drawShortcuts(c, b, y, &hints);
        y += hint_height;
    }
    try c.textButton(rect(ui.cx(b) - 78, y, 156, 28), .cmd(.new_project), .{ .icon = .new_project, .label = "新建项目…", .style = .subtle });
}

fn shortcuts(c: ui.Canvas, keys: *const Keymap) ![3]Hint {
    // The draw list reads the key labels after this function has returned.
    const new_buf = try c.scratch.create(Keymap.Chord.Buffer);
    const open_buf = try c.scratch.create(Keymap.Chord.Buffer);
    return .{
        .{ .label = translate(.new_file), .shortcut = keys.get(.new_file).caption(new_buf) },
        .{ .label = translate(.open_file), .shortcut = keys.get(.open).caption(open_buf) },
        .{ .label = translate(.search_everywhere), .shortcut = "Shift + Shift" },
    };
}

fn drawShortcuts(c: ui.Canvas, b: ui.Rect, top: f32, hints: []const Hint) !void {
    var y = top;
    const colors = c.colors();
    const center = ui.cx(b);
    const half = @min(148, b.width * 0.5 - 6);
    for (hints) |hint| {
        if (hint.shortcut.len == 0) continue;
        try c.text(rect(center - half, y, half - 12, 23), .{ .value = hint.label, .size = 12.5, .right = true, .color = colors.sub });
        const legend = ui.Keycap{ .label = hint.shortcut, .compact = true, .ink = colors.sub };
        const width = @min(half - 4, @max(104, c.font(.ui, legend.size).width(hint.shortcut)));
        try legend.paint(c, rect(center + 4, y, width, 23), .{});
        y += row_height;
    }
}

test "start page follows active bindings and collapses shortcut rows in a small dock" {
    const std = @import("std");
    const t = std.testing;
    var scratch = std.heap.ArenaAllocator.init(t.allocator);
    defer scratch.deinit();
    const a = scratch.allocator();
    var controls = ui.Controls{ .allocator = a };
    var list = @import("zide_ui").Draw.List{ .allocator = a };
    var keys = Keymap{};
    keys.values[Keymap.indexOf(.new_file).?] = Keymap.Chord.parse("Alt + J").?;
    keys.values[Keymap.indexOf(.open).?] = .{};
    for ([_]ui.Rect{ rect(10, 20, 240, 244), rect(10, 20, 225, 400), rect(10, 20, 400, 180) }, 0..) |area, i| {
        list.clear();
        controls.begin(0);
        const c = ui.Canvas{ .time = 0, .scale = 1.25, .controls = &controls, .list = &list, .scratch = a, .clip = area };
        try paint(c, area, &keys);
        var custom = false;
        var shifts: usize = 0;
        for (list.commands.items) |cmd| {
            try t.expect(cmd.bounds.x >= area.x and cmd.bounds.y >= area.y);
            try t.expect(ui.right(cmd.bounds) <= ui.right(area) and ui.bottom(cmd.bounds) <= ui.bottom(area));
            if (cmd.paint != .text) continue;
            const value = cmd.paint.text.value;
            if (std.mem.eql(u8, value, "J")) custom = true;
            if (std.mem.eql(u8, value, "Shift")) shifts += 1;
            try t.expect(!std.mem.eql(u8, value, "Ctrl") and !std.mem.eql(u8, value, translate(.open_file)));
        }
        try t.expectEqual(i == 0, custom);
        try t.expectEqual(@as(usize, if (i == 0) 2 else 0), shifts);
    }
}
