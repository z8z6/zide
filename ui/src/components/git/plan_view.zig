//! Execution-plan inspector. Selection changes only the command preview.
//! A versioned Run action applies the entire ordered queue.
const std = @import("std");
const ui = @import("../controls.zig");
const Panel = @import("root.zig");
const Canvas = @import("canvas.zig");
const Plan = @import("plan.zig");
const tr = Panel.tr;
const rect = ui.rect;
const f = ui.f;
const Rect = ui.Rect;

pub fn height(panel: *const Panel, actions: []const Plan, b: Rect) f32 {
    if (panel.branch_base != null) return 61;
    if (actions.len == 0) return if (panel.notifier == null and (panel.canvas.issue != null or panel.canvas.notice or panel.edit_failed)) 30 else 0;
    const selected = actions[panel.canvas.plan.selected];
    var h: f32 = 28;
    if (selected.switch_branch) h += 18;
    if (selected.kind == .rebase) h += 18;
    if (actions.len > 1 and b.width >= 478) h = @max(h, 6 + f(@min(4, actions.len)) * 23);
    return h + 30;
}

fn branch(panel: *Panel, c: anytype, b: Rect, comptime map: anytype) !void {
    const index = panel.branch_base.?;
    const origin = panel.graph().?.nodes[index].commit;
    const text = if (panel.canvas.issue) |err|
        Canvas.issueText(err)
    else
        try c.format("{s}   ·   {s}    {s}", .{ tr("从所选提交新建分支", "Branch from selection"), origin.short(), origin.subject });
    try c.fittedTitle(rect(b.x + 9, b.y, b.width - 41, 26), text, 12, .ui, if (panel.canvas.issue != null) c.colors().gold else c.colors().sub);
    try c.flatTool(rect(ui.right(b) - 28, b.y + 1, 24, 24), map(.cancel_branch), .close, tr("取消", "Cancel"), false);
    const w: f32 = if (b.width > 275) 110 else 32;
    const r = rect(b.x + 6, b.y + 27, b.width - 18 - w, 27);
    panel.branch_bounds = r;
    const placeholder = tr("分支名称", "Branch name");
    panel.branch_field.placeholder = placeholder;
    var state = try c.state(r, map(.branch_name), placeholder);
    state.focused = panel.hasFocus();
    try panel.branch_field.paint(c, r, state);
    try c.textButton(rect(ui.right(r) + 6, r.y, w, r.height), map(.create_branch), .{
        .label = if (w > 40) tr("加入计划", "Add to plan") else "",
        .icon = .plus,
        .style = .primary,
    });
}

fn detail(c: anytype, step: Plan) ![]const u8 {
    const dest = if (step.branch.name.len != 0) step.branch.name else tr("目标分支", "Target");
    if (step.kind == .merge)
        return c.format("{s}  {d}  →  {s}", .{ Canvas.title(step.kind), step.sourceCount(), dest });
    return c.format("{s}   {s}", .{ Canvas.title(step.kind), dest });
}

fn list(panel: *Panel, c: anytype, b: Rect, actions: []const Plan, comptime map: anytype) !void {
    const selected = panel.canvas.plan.selected;
    const rows = @max(1, ui.index((b.height - 3) / 23));
    const first = @min(actions.len -| rows, selected -| (rows / 2));
    const end = @min(actions.len, first + rows);
    const p = c.colors();
    for (first..end) |i| {
        const r = rect(b.x + 4, b.y + 2 + f(i - first) * 23, b.width - 9, 22);
        const label = try detail(c, actions[i]);
        const heat = try c.hit(r, map(.{ .plan_select = i }), label);
        if (selected == i) try c.rowSelection(r, 3) else if (heat > 0) try c.fill(r, ui.alpha(p.sub, 0.11 * heat), 3);
        const tint = if (actions[i].ready) p.sub else p.gold;
        try c.center(rect(r.x, r.y, 27, r.height), try c.format("{d}", .{i + 1}), 11.3, tint);
        try c.fittedTitle(rect(r.x + 30, r.y, r.width - 34, r.height), label, 11.8, .ui, if (i == selected) p.ink else tint);
    }
    try c.vline(ui.right(b) - 1, b.y + 2, b.height - 5, ui.alpha(p.line, 0.55));
    if (rows < actions.len) {
        const h = (b.height - 6) / f(actions.len);
        try c.fill(rect(ui.right(b) - 4, b.y + 3 + h * f(first), 2, h * f(rows)), p.muted, 1);
    }
}

fn commands(c: anytype, b: Rect, action: Plan, comptime map: anytype) !void {
    if (!action.ready) {
        const help = switch (action.kind) {
            .pick => tr("输入连接单个提交，输出连接接收它的本地分支", "Connect a commit to the input and the receiving branch to the output"),
            .rebase => tr("输入连接要变基的本地分支，输出连接新的基点", "Connect the local branch to the input and the new base to the output"),
            else => Canvas.issueText(error.IncompleteMerge),
        };
        try c.fittedTitle(b, help, 12, .ui, c.colors().gold);
        return;
    }
    var y = b.y + 2;
    for (Plan.steps) |step| {
        const args = try action.arguments(c.scratch, step) orelse continue;
        const line = try Plan.formatCommand(c.scratch, args);
        const r = rect(b.x + 8, y, b.width - 16, 18);
        _ = try c.hit(r, map(.command_info), line);
        try c.fittedTitle(r, line, 11.5, .code, c.colors().sub);
        y += 18;
    }
}

fn result(panel: *Panel, c: anytype) ![]const u8 {
    const task = panel.repo orelse return "";
    const done = task.completed.load(.acquire);
    if (panel.edit_failed) {
        return c.format("{s}   ·   {d}/{d}   ·   {s}", .{
            tr("执行计划已停止", "Plan stopped"),
            done,
            task.plan_total,
            tr("未执行剩余步骤", "Remaining steps were skipped"),
        });
    }
    return c.format("{s}   ·   {d}/{d}", .{ tr("计划执行完成，已刷新分支图", "Plan completed. Graph refreshed."), done, task.plan_total });
}

pub fn paint(panel: *Panel, c: anytype, actions: []const Plan, comptime map: anytype) !void {
    const view = &panel.canvas;
    const b = view.inspector;
    try c.toolbarSurface(b, 3);
    if (panel.branch_base != null) return branch(panel, c, b, map);
    const p = c.colors();
    const busy = panel.mutating();
    const dirty = panel.status().?.files.len != 0;
    const y = b.y;
    var right = ui.right(b) - 4;
    if (!busy) {
        right -= 25;
        const dismiss: Panel.Action = if (view.issue != null) .clear_issue else if (panel.edit_failed and panel.notifier == null) .dismiss else .clear_plan;
        const hint = if (actions.len != 0 and dismiss == .clear_plan) tr("清空计划", "Clear plan") else tr("关闭提示", "Dismiss");
        try c.flatTool(rect(right, y + 2, 24, 24), map(dismiss), .close, hint, false);
    }
    if (actions.len == 0) {
        const text = if (view.issue) |e| Canvas.issueText(e) else try result(panel, c);
        try c.fittedTitle(rect(b.x + 8, y, right - b.x - 10, 28), text, 12, .ui, if (view.issue != null or panel.edit_failed) p.gold else p.aqua);
        return;
    }
    const i = view.plan.selected;
    const selected = actions[i];
    var rewrite = false;
    var incomplete = false;
    for (actions) |item| {
        if (item.kind == .rebase) rewrite = true;
        if (!item.ready) incomplete = true;
    }
    if (!busy and !dirty and !incomplete and view.issue == null and !panel.loading()) {
        const w: f32 = if (b.width >= 340) 109 else 32;
        right -= w + 4;
        const run = rect(right, y + 2, w, 25);
        try c.textButton(run, map(.{ .run_plan = view.plan.version }), .{
            .label = if (w < 40) "" else tr("执行计划", "Run plan"),
            .icon = .play,
            .style = if (rewrite) .danger else .primary,
        });
    }
    if (!busy and actions.len > 1 and b.width > 205) {
        right -= 27;
        try c.flatTool(rect(right, y + 2, 24, 24), map(.remove_step), .minimize, tr("移除选中步骤", "Remove selected step"), false);
        if (i + 1 < actions.len) {
            right -= 26;
            try c.flatTool(rect(right, y + 2, 24, 24), map(.plan_down), .down, tr("步骤下移", "Move step down"), false);
        }
        if (i != 0) {
            right -= 26;
            try c.flatTool(rect(right, y + 2, 24, 24), map(.plan_up), .up, tr("步骤上移", "Move step up"), false);
        }
    }
    const caption = if (view.issue) |e| Canvas.issueText(e) else if (busy)
        try c.format("{s}   ·   {d}/{d}", .{ tr("正在执行计划", "Running plan"), panel.plan_progress, actions.len })
    else if (dirty) tr("请先提交或储藏工作区的改动", "Commit or stash changes before running") else if (incomplete) tr("计划中有未接好的节点，请检查输入和输出", "Connect the missing inputs and outputs") else try c.format("{s}  {d}/{d}   ·   {s}{s}", .{
        tr("计划", "Plan"),
        i + 1,
        actions.len,
        try detail(c, selected),
        if (rewrite) tr("   ·   变基将改写历史，先创建备份", "   ·   Rebase rewrites history after backup") else "",
    });
    const warning = rewrite or dirty or incomplete or view.issue != null;
    const label = rect(b.x + 8, y, right - b.x - 12, 28);
    if (!label.empty()) {
        _ = try c.hit(label, map(.command_info), caption);
        try c.fittedTitle(label, caption, 12, .ui, if (warning) p.gold else p.aqua);
    }
    const content = rect(b.x, y + 29, b.width, b.height - 29);
    if (content.empty()) return;
    const split = actions.len > 1 and b.width >= 478;
    const w = if (split) @min(306, @round(b.width * 0.37)) else 0;
    if (split) try list(panel, c.clipped(content), rect(b.x, content.y, w, content.height), actions, map);
    try commands(c.clipped(content), rect(b.x + w, content.y, b.width - w, content.height), selected, map);
}
