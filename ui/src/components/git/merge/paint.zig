//! Synchronized, virtualized three-column conflict editor. Side-by-side
//! source and result panes share one row map but own their line numbers.
const std = @import("std");
const ui = @import("../../controls.zig");
const columns = @import("../../../columns.zig");
const Panel = @import("../root.zig");
const Merge = @import("root.zig");
const Block = @import("model.zig").Block;
const tr = Panel.tr;
const rect = ui.rect;
const right = ui.right;
const bottom = ui.bottom;
const f = ui.f;
const Rect = ui.Rect;
const row_h = Merge.row_height;

fn action(a: Merge.Action) Panel.Action {
    return .{ .merge = a };
}
fn accept(index: usize, choice: Merge.Decision) Panel.Action {
    return action(.{ .accept = .{ .index = index, .choice = choice } });
}
fn caption(op: Merge.Operation, side: Merge.Side) []const u8 {
    return switch (side) {
        .left => if (op == .rebase) tr("新基点 · 已变基内容", "New base · rebased changes") else tr("当前版本", "Current"),
        .result => tr("合并结果", "Merge result"),
        .right => switch (op) {
            .rebase => tr("正在重放的提交", "Commit being replayed"),
            .pick => tr("拣选的提交", "Picked commit"),
            .revert => tr("还原的更改", "Reverted changes"),
            else => tr("传入版本", "Incoming"),
        },
    };
}
fn tint(c: anytype, side: Merge.Side) ui.Color {
    return switch (side) {
        .left => c.tone(0x82b3df, 0x2a628a),
        .result => c.colors().gold,
        .right => c.tone(0x76c7a3, 0x227256),
    };
}

fn heading(panel: *Panel, c: anytype, box: Rect, comptime map: anytype) !void {
    const repo = panel.status() orelse return;
    const index = panel.selected orelse return;
    const file = repo.files[index];
    const count = repo.count(.conflicted);
    const p = c.colors();
    try c.toolbarSurface(box, 4);
    try c.flatTool(rect(box.x + 4, box.y + 4, 26, 26), map(action(.back)), .back, tr("返回 Git", "Back to Git"), false);
    var x = box.x + 34;
    if (box.width >= 460) {
        const name = tr("解决冲突", "Resolve conflicts");
        const w = c.font(.ui, 12.6).width(name) + 8;
        try c.label(rect(x, box.y, w, box.height), name, 12.6, p.ink);
        x += w + 5;
        try c.vline(x, box.y + 9, box.height - 18, p.line);
        x += 12;
    }
    if (count > 1 and box.width >= 236) {
        try c.flatTool(rect(x, box.y + 4, 24, 26), map(action(.previous_file)), .left, tr("上一个冲突文件", "Previous file"), false);
        const value = try c.format("{d} / {d}", .{ index + 1, count });
        const w = c.font(.ui, 11.5).width(value) + 9;
        try c.center(rect(x + 24, box.y, w, box.height), value, 11.5, p.sub);
        try c.flatTool(rect(x + 24 + w, box.y + 4, 24, 26), map(action(.next_file)), .right, tr("下一个冲突文件", "Next file"), false);
        x += 54 + w;
    }
    var end = right(box) - 6;
    if (panel.loading()) {
        end -= 26;
        try c.icon(rect(end, box.y, 26, box.height), .dots, 16, p.sub);
    } else {
        end -= 26;
        try c.flatTool(rect(end, box.y + 4, 26, 26), map(action(.reload)), .refresh, tr("重新载入磁盘和暂存区版本", "Reload worktree and index"), false);
    }
    if (panel.mergeSession()) |session| {
        if (box.width > 350) {
            end -= 62;
            try c.flatTool(rect(end, box.y + 4, 26, 26), map(action(.undo)), .undo, tr("撤销  Ctrl+Z", "Undo  Ctrl+Z"), false);
            try c.flatTool(rect(end + 28, box.y + 4, 26, 26), map(action(.redo)), .redo, tr("重做  Ctrl+Y", "Redo  Ctrl+Y"), false);
        }
        if (box.width > 555) {
            const remaining = try c.format("{d} {s}", .{ session.doc.pending, tr("处待解决", "unresolved") });
            const color = if (session.doc.pending == 0) p.success else p.gold;
            const w = c.font(.ui, 11.8).width(remaining) + 23;
            end -= w + 12;
            const badge = rect(end, box.y + 6, w, 22);
            try c.fill(badge, ui.alpha(color, 0.12), 11);
            try c.center(badge, remaining, 11.8, color);
        }
    }
    if (end - x > 15) {
        const b = rect(x, box.y, end - x - 6, box.height);
        const cells = ui.index(b.width / columns.cellWidth(12.2));
        const title = try columns.elidePath(c.scratch, file.path, cells);
        try c.fittedTitle(b, title, 12.2, .code, p.ink);
    }
}

fn hint(panel: *Panel, session: *Merge) ?[]const u8 {
    if (panel.notifier != null) return null;
    if (panel.problem != null) return panel.errorMessage();
    if (panel.merge_blocked) return tr("此文件在编辑器中有未保存的修改，暂不能写回", "Unsaved changes in an open editor block applying this file.");
    if (session.issue) |issue| return Panel.mergeIssue(issue).get(@import("../../../i18n.zig").language());
    return null;
}

fn footer(panel: *Panel, session: *Merge, c: anytype, b: Rect, comptime map: anytype) !void {
    const p = c.colors();
    try c.toolbarSurface(b, 4);
    const narrow = b.width < 525;
    var x = b.x + 5;
    if (session.confirming != null) {
        const title = tr("放弃当前合并草稿？", "Discard this merge draft?");
        const cw: f32 = if (b.width > 320) 86 else 62;
        try c.fittedTitle(rect(x + 3, b.y, b.width - 2 * cw - 27, b.height), title, 12.4, .ui, p.gold);
        try c.textButton(rect(right(b) - 2 * cw - 12, b.y + 4, cw, 26), map(action(.cancel)), .{ .label = tr("取消", "Cancel") });
        try c.textButton(rect(right(b) - cw - 5, b.y + 4, cw, 26), map(action(.confirm)), .{ .label = tr("放弃", "Discard"), .style = .danger });
        return;
    }
    const apply_w: f32 = if (narrow) 76 else 148;
    const apply_box = rect(right(b) - apply_w - 6, b.y + 4, apply_w, 26);
    const can_apply = !panel.loading() and !panel.merge_blocked and session.canApply();
    const label = if (panel.mutating()) tr("正在应用…", "Applying…") else if (narrow) tr("应用", "Apply") else tr("应用并暂存", "Apply and stage");
    if (can_apply) {
        try c.textButton(apply_box, map(action(.apply)), .{ .label = label, .icon = if (narrow) null else .check, .style = .primary });
    } else {
        try c.fill(apply_box, p.selected, 13);
        try c.center(apply_box, label, 12.4, p.dim);
    }
    if (b.width >= 255) {
        try c.flatTool(rect(x, b.y + 4, 25, 26), map(action(.previous)), .up, tr("上一处冲突  Shift+F7", "Previous conflict  Shift+F7"), false);
        const pos = try c.format("{d} / {d}", .{ session.doc.blocks[session.active].number, session.doc.conflicts });
        const width = c.font(.ui, 11.9).width(pos) + 10;
        try c.center(rect(x + 25, b.y, width, b.height), pos, 11.9, p.ink);
        try c.flatTool(rect(x + 25 + width, b.y + 4, 25, 26), map(action(.next)), .down, tr("下一处冲突  F7", "Next conflict  F7"), false);
        x += width + 58;
    }
    if (session.max_column > session.width and b.width > 460) {
        try c.flatTool(rect(x, b.y + 4, 23, 26), map(action(.scroll_left)), .left, tr("向左滚动", "Scroll left"), false);
        try c.flatTool(rect(x + 24, b.y + 4, 23, 26), map(action(.scroll_right)), .right, tr("向右滚动", "Scroll right"), false);
        x += 58;
    }
    const message = hint(panel, session);
    const part = session.doc.blocks[session.active];
    const status = message orelse if (session.doc.pending == 0)
        tr("已解决所有冲突。应用只会写入并暂存当前文件。", "Ready. Applying writes and stages only this file.")
    else if (session.doc.whole_file)
        tr("请核对工作区内容，已保留手动修改", "Review the working file. Manual edits preserved.")
    else if (part.decision == .pending and part.base == null)
        tr("中栏暂用左侧内容", "Result currently uses the left side")
    else
        return;
    if (apply_box.x - x > 24) try c.fittedTitle(rect(x, b.y, apply_box.x - x - 6, b.height), status, 11.8, .ui, if (message != null) p.gold else p.sub);
}

fn sourceBar(s: *Merge, c: anytype, b: Rect, side: Merge.Side, comptime map: anytype) !void {
    const p = c.colors();
    const tone = tint(c, side);
    try c.coat(b, c.tone(0x222325, 0xe9ebed), 3, 0.61);
    const compact = b.width < 229;
    const icon_box = rect(b.x + 8, b.y, 15, b.height);
    const icon: ui.Icon = if (side == .result) .code else .branch;
    if (!compact) try c.icon(icon_box, icon, 15, tone);
    const name = caption(s.doc.source.operation, side);
    const start = if (compact) b.x + 7 else b.x + 29;
    var end = right(b) - 5;
    const label = switch (side) {
        .left => tr("采用左侧", "Use left"),
        .right => tr("采用右侧", "Use right"),
        .result => tr("保留两侧", "Use both"),
    };
    const decision: Merge.Decision = switch (side) {
        .left => .left,
        .right => .right,
        .result => .both,
    };
    if (side == .result and b.width > 105) {
        const w: f32 = if (b.width >= 357) 116 else 25;
        end -= w;
        const mark = rect(end, b.y + 4, w, b.height - 8);
        const title = tr("标记已解决", "Mark resolved");
        const a = map(accept(s.active, .manual));
        if (w > 30) {
            try c.textButton(mark, a, .{ .label = title, .icon = .check });
        } else try c.flatTool(mark, a, .check_circle, title, false);
        end -= 4;
    }
    if (b.width > 80) {
        const wide = b.width >= (if (side == .result) @as(f32, 287) else 229);
        const w: f32 = if (wide) 92 else 24;
        end -= w;
        const a = map(accept(s.active, decision));
        const slot = rect(end, b.y + 4, w, b.height - 8);
        const arrow: ui.Icon = switch (side) {
            .left => .right,
            .right => .left,
            .result => .layers,
        };
        if (wide) try c.textButton(slot, a, .{ .label = label, .icon = arrow }) else try c.flatTool(slot, a, arrow, label, false);
    }
    if (end - start > 8) try c.fittedTitle(rect(start, b.y, end - start - 4, b.height), name, 12.4, .ui, p.ink);
}

fn colorFor(c: anytype, b: *const Block, side: Merge.Side) ui.Color {
    if (side == .result and b.decision != .pending) return c.colors().success;
    return tint(c, side);
}
fn lineText(s: *Merge, c: anytype, bytes: []const u8, r: Rect, color: ui.Color) !void {
    if (bytes.len == 0 or r.empty()) return;
    const start = columns.offsetAt(bytes, s.column);
    const visible = columns.offsetAtFrom(bytes[start..], s.column, s.column + s.width + 4);
    if (visible != 0) try c.code(r, bytes[start..][0..visible], Merge.font_size, color);
}

fn row(s: *Merge, c: anytype, b: *const Block, index: usize, side: Merge.Side, dy: usize, r: Rect, focused: bool) !void {
    const p = c.colors();
    const lines = b.side(side);
    const present = dy < lines.starts.len;
    const is_result = side == .result;
    const is_active = index == s.active;
    const color = colorFor(c, b, side);
    const pending = b.decision == .pending;
    const accepted = (side == .left and (b.decision == .left or b.decision == .both)) or
        (side == .right and (b.decision == .right or b.decision == .both));
    if (b.number != 0) {
        const strong = is_result or pending or accepted;
        const amount: f32 = if (strong and present) (if (is_active) 0.166 else 0.095) else if (strong) 0.055 else 0.033;
        try c.fill(r, ui.alpha(color, amount), 0);
        if (dy == 0 or dy + 1 == b.height()) {
            const y = if (dy == 0) r.y else bottom(r) - 1 / c.scale;
            try c.hline(r.x, y, r.width, ui.alpha(color, if (is_active) 0.47 else 0.20));
        }
        if (strong) try c.vline(r.x + 1, r.y, r.height, ui.alpha(color, if (is_active) 0.93 else 0.50));
    }
    const caret = focused and is_result and index == s.cursor.block and dy == s.caretRow();
    if (caret) try c.fill(r, ui.alpha(p.ink, 0.042), 0);
    const text = lines.line(dy);
    const start = lines.start(dy);
    const x = r.x + s.gutter;
    if (s.gutter >= 26 and present) {
        const num = b.first[@backingInt(side)] + dy;
        try c.text(rect(r.x + 1, r.y, s.gutter - 10, r.height), .{
            .value = try c.format("{d}", .{num}),
            .right = true,
            .face = .code,
            .size = 10.7,
            .color = if (caret) p.ink else if (b.number != 0 and (pending or accepted or is_result)) color else p.muted,
        });
    }
    const body = rect(x, r.y, right(r) - x - 4, r.height);
    const clip = c.clipped(body);
    if (focused and is_result and index == s.cursor.block) {
        const lo = @max(@min(s.cursor.pos, s.cursor.anchor), start);
        const hi = @min(@max(s.cursor.pos, s.cursor.anchor), start + text.len);
        if (hi > lo) {
            const left = columns.width(text[0 .. lo - start], 0);
            const last = columns.width(text[0 .. hi - start], 0);
            try clip.fill(rect(x + (f(left) - f(s.column)) * s.cell, r.y, f(last - left) * s.cell, row_h), ui.alpha(p.sky, 0.28), 2);
        }
        if (caret) {
            const col = columns.width(text[0..@min(text.len, s.cursor.pos -| start)], 0);
            const caret_x = x + (f(col) - f(s.column)) * s.cell;
            clip.textCaret(caret_x, r.y, row_h);
            try clip.fill(rect(caret_x, r.y + 2, 1.5, row_h - 4), p.ink, 0.5);
        }
    }
    if (present) {
        try lineText(s, clip, text, body, if (is_result or b.number != 0) p.ink else p.sub);
    } else if (b.number != 0 and lines.text.len == 0 and dy == 0 and !caret) {
        try clip.label(body, tr("空", "Empty"), 11.4, p.dim);
    }
}

fn channel(c: anytype, box: Rect, side: Merge.Side, index: usize, selected: bool, comptime map: anytype) !void {
    const from_left = side == .left;
    const color = tint(c, side);
    const a = map(accept(index, if (from_left) .left else .right));
    const tip = if (from_left) tr("将左侧内容应用到此处", "Use left for this block") else tr("将右侧内容应用到此处", "Use right for this block");
    const heat = try c.hit(box, a, tip);
    try c.fill(box.inset(1), ui.alpha(color, (if (selected) @as(f32, 0.18) else 0.07) + heat * 0.17), 4);
    try c.icon(box, if (from_left) .right else .left, 16, color);
}

fn decisionLabel(choice: Merge.Decision) []const u8 {
    return switch (choice) {
        .common => "",
        .pending => tr("待解决", "Pending"),
        .left => tr("已采用左侧", "Left accepted"),
        .right => tr("已采用右侧", "Right accepted"),
        .both => tr("已保留两侧", "Both accepted"),
        .manual => tr("已手动解决", "Manually resolved"),
    };
}

pub fn paint(panel: *Panel, canvas: anytype, bounds: Rect, comptime map: anytype) !void {
    const c = canvas.clipped(bounds);
    const p = c.colors();
    try c.fill(bounds, c.tone(0x151517, 0xf4f5f6), 4);
    try heading(panel, c, rect(bounds.x, bounds.y, bounds.width, 34), map);
    const s = panel.mergeSession() orelse {
        const text = if (panel.loading()) tr("正在读取冲突版本…", "Reading conflict versions…") else if (panel.notifier != null and panel.problem != null) tr("冲突文件", "Conflict file") else panel.errorMessage() orelse tr("未找到冲突", "No conflicts");
        const message = rect(bounds.x + 9, ui.cy(bounds), bounds.width - 18, 27);
        const icon: ui.Icon = if (panel.loading()) .branch else .warning;
        try c.icon(rect(ui.cx(bounds) - 14, message.y - 33, 28, 28), icon, 22, c.list.theme.iconColor(icon));
        try c.center(message, try c.font(.ui, 12).fit(c.scratch, text, message.width), 12, p.sub);
        return;
    };
    const footer_box = rect(bounds.x, bottom(bounds) - 34, bounds.width, 34);
    const view = rect(bounds.x, bounds.y + 69, bounds.width, bounds.height - 105);
    s.viewport = view;
    if (view.height < 2 or view.width < 125) {
        if (bounds.height > 70) try footer(panel, s, c, footer_box, map);
        return;
    }
    const channel_w: f32 = if (view.width > 508) 23 else 17;
    const col_width = @floor((view.width - 2 * channel_w) / 3);
    const middle = view.width - 2 * (col_width + channel_w);
    const panes = [3]Rect{
        rect(view.x, view.y, col_width, view.height),
        rect(view.x + col_width + channel_w, view.y, middle, view.height),
        rect(right(view) - col_width, view.y, col_width, view.height),
    };
    s.page = @max(1, ui.index(@floor(view.height / row_h)));
    s.gutter = if (col_width > 185) (if (s.doc.rows >= 9999) @as(f32, 54) else 38) else if (col_width > 103) 27 else 5;
    s.cell = columns.cellWidth(c.font(.code, Merge.font_size).size);
    s.width = @max(1, ui.index(@max(0, col_width - s.gutter - 6) / s.cell));
    s.result_box = panes[1];
    if (s.reveal) {
        s.first = s.doc.blocks[s.active].y -| @min(s.page / 3, 8);
        s.reveal = false;
    }
    s.first = @min(s.first, s.doc.rows -| s.page);
    const first = s.doc.blockAt(s.first);
    const last = @min(s.doc.rows, s.first + s.page + 1);
    const focused = panel.hasFocus() and !panel.loading() and s.confirming == null;
    for (panes, 0..) |pane, i| {
        const side: Merge.Side = @fromBackingInt(@intCast(i));
        const header = rect(pane.x, pane.y - 34, pane.width, 32);
        try sourceBar(s, c.clipped(header), header, side, map);
        const col = c.clipped(pane);
        try col.fill(pane, if (side == .result) c.tone(0x1c1d20, 0xffffff) else c.tone(0x191a1c, 0xf7f8fa), 2);
        if (side == .result) _ = try col.hit(pane, map(action(.editor)), tr("编辑合并结果", "Edit merge result"));
        var index = first;
        while (index < s.doc.blocks.len) : (index += 1) {
            const block = &s.doc.blocks[index];
            if (block.y >= last) break;
            const start = @max(block.y, s.first);
            const end = @min(last, block.end());
            if (side != .result and block.number != 0) {
                const box = rect(pane.x, view.y + f(start - s.first) * row_h, pane.width, f(end - start) * row_h);
                _ = try col.hit(box, map(action(.{ .focus = index })), decisionLabel(block.decision));
            }
            for (start..end) |y| {
                const box = rect(pane.x, view.y + f(y - s.first) * row_h, pane.width, row_h);
                try row(s, col, block, index, side, y - block.y, box, focused);
            }
        }
    }
    const body = c.clipped(view);
    var i = first;
    while (i < s.doc.blocks.len) : (i += 1) {
        const b = &s.doc.blocks[i];
        if (b.y >= last) break;
        if (b.number == 0) continue;
        const y = view.y + f(b.y -| s.first) * row_h;
        try channel(body, rect(right(panes[0]), y, channel_w, row_h), .left, i, i == s.active, map);
        try channel(body, rect(right(panes[1]), y, channel_w, row_h), .right, i, i == s.active, map);
    }
    try @import("../paint.zig").scrollBar(body, view, s.first, s.doc.rows, row_h);
    try footer(panel, s, c, footer_box, map);
}
