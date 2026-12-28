const std = @import("std");
const ui = @import("../controls.zig");
const Panel = @import("root.zig");
const Button = @import("../button.zig");
const columns = @import("../../columns.zig");
const rect = ui.rect;
const f = ui.f;
const right = ui.right;
const bottom = ui.bottom;
const Rect = ui.Rect;
const tr = Panel.tr;
const groups = [_]Panel.Group{ .conflicted, .staged, .modified, .untracked };

fn title(group: Panel.Group) []const u8 {
    return switch (group) {
        .conflicted => tr("冲突", "Conflicts"),
        .staged => tr("已暂存", "Staged"),
        .modified => tr("未暂存", "Unstaged"),
        .untracked => tr("未跟踪", "Untracked"),
    };
}
fn tint(c: anytype, group: Panel.Group) ui.Color {
    const colors = c.colors();
    return switch (group) {
        .conflicted => colors.red,
        .staged => colors.success,
        .modified => colors.gold,
        .untracked => colors.aqua,
    };
}
fn page(first: *usize, height: f32, count: usize, row_h: f32) usize {
    const n = @max(1, ui.index(height / row_h));
    first.* = @min(first.*, count -| n);
    return @min(count, first.* + n + 1);
}
pub fn scrollBar(c: anytype, b: Rect, first: usize, count: usize, row_h: f32) !void {
    const full = f(count) * row_h;
    if (b.height >= full or b.height < 20) return;
    const h = @max(16, b.height * b.height / full);
    const y = b.y + (b.height - h) * @min(1, f(first) * row_h / (full - b.height));
    try c.fill(rect(right(b) - 4, y, 3, h), c.list.theme.scrollThumb(0.32, false), 1.5);
}
fn empty(c: anytype, b: Rect, glyph: ui.Icon, label: []const u8) !void {
    if (b.width < 20 or b.height < 18) return;
    const w = @min(b.width - 16, c.font(.ui, 12).width(label) + 26);
    const x = ui.cx(b) - w * 0.5;
    const y = ui.cy(b) - 11;
    try c.icon(rect(x, y, 18, 22), glyph, 16, c.list.theme.iconColor(glyph));
    try c.fittedTitle(rect(x + 23, y, w - 23, 22), label, 12, .ui, c.colors().sub);
}
fn heading(self: *Panel, c: anytype, b: Rect, comptime map: anytype) !void {
    const colors = c.colors();
    try c.toolbarSurface(b, 4);
    const end = right(b) - 4;
    var x = end - 26;
    if (self.loading()) {
        try c.icon(rect(x, b.y + 3, 25, 25), .dots, 16, colors.sub);
    } else if (self.root != null) try c.flatTool(rect(x, b.y + 3, 25, 25), map(.refresh), .refresh, tr("刷新仓库", "Refresh repository"), false);
    if (self.status()) |repo| {
        const small = b.width < 430;
        for ([_]Panel.Tab{ .graph, .history, .changes }) |tab| {
            const label = switch (tab) {
                .changes => try c.format("{s}  {d}", .{ tr("更改", "Changes"), repo.files.len }),
                .history => try c.format("{s}  {d}{s}", .{ tr("历史", "History"), repo.history.len, if (self.loadingHistory()) "…" else if (repo.history_more) "+" else "" }),
                .graph => tr("分支图", "Graph"),
            };
            const key: Panel.Action = switch (tab) {
                .changes => .changes,
                .history => .history,
                .graph => .graph,
            };
            const icon: ui.Icon = switch (tab) {
                .changes => .files,
                .history => .log,
                .graph => .branch,
            };
            const w: f32 = if (small) 27 else c.font(.ui, 12).width(label) + 34;
            x -= w;
            const r = rect(x, b.y + 3, w - 1, 25);
            const active = self.tab == tab;
            const heat = try c.hit(r, map(key), label);
            if (active) try c.rowSelection(r, 5) else if (heat > 0) try c.fill(r, ui.alpha(colors.selected, heat * 0.48), 5);
            const color = if (active) colors.ink else colors.sub;
            try c.icon(rect(r.x + 4, r.y, 17, r.height), icon, 14, c.list.theme.iconGroupColor(.vcs));
            if (!small) try c.label(rect(r.x + 25, r.y, r.width - 26, r.height), label, 12, color);
        }
        if (self.tab == .graph and self.graph() != null and x - b.x >= 60) {
            const all = self.graph().?.scope == .all;
            const scope = if (all) tr("所有分支", "All branches") else tr("当前分支", "Current branch");
            const hint = if (all) tr("仅看当前分支", "Show current branch") else tr("显示所有分支", "Show all branches");
            x -= 4;
            try c.vline(x, b.y + 8, 15, colors.line);
            const canvas_on = self.canvas.enabled;
            const mode = if (canvas_on) tr("提交列表", "Commit list") else tr("节点画布", "Node canvas");
            const tip = if (canvas_on) mode else tr("拖入节点或右键添加   ·   连接端口生成执行计划", "Drag nodes or right-click to add   ·   Connect ports to build a plan");
            const glyph: ui.Icon = if (canvas_on) .file_list else .node_graph;
            if (x - b.x >= 295) {
                const w = c.font(.ui, 11.8).width(mode) + 32;
                x -= w;
                const area = rect(x, b.y + 3, w - 1, 25);
                const heat = try c.hit(area, map(.graph_canvas), tip);
                if (heat > 0) try c.fill(area, ui.alpha(colors.selected, heat * 0.48), 4);
                try c.icon(rect(x + 4, area.y, 17, 25), glyph, 14, c.list.theme.iconGroupColor(.vcs));
                try c.label(rect(x + 24, area.y, w - 25, 25), mode, 11.8, colors.sub);
            } else {
                x -= 26;
                try c.flatToolGroup(rect(x, b.y + 3, 25, 25), map(.graph_canvas), glyph, tip, canvas_on, .vcs);
            }
            x -= 27;
            try c.flatToolGroup(rect(x, b.y + 3, 25, 25), map(.graph_head), .crosshair, tr("定位当前提交 HEAD", "Locate HEAD"), false, .search);
            if (x - b.x > 222) {
                const w = c.font(.ui, 11.8).width(scope) + 33;
                x -= w;
                const area = rect(x, b.y + 3, w - 1, 25);
                const heat = try c.hit(area, map(.graph_scope), hint);
                if (heat > 0) try c.fill(area, ui.alpha(colors.selected, heat * 0.48), 4);
                try c.icon(rect(x + 4, area.y, 17, 25), .funnel, 13, if (all) colors.muted else c.list.theme.iconColor(.funnel));
                try c.label(rect(x + 24, area.y, w - 25, 25), scope, 11.8, colors.sub);
            } else if (x - b.x > 26) {
                x -= 26;
                try c.flatTool(rect(x, b.y + 3, 25, 25), map(.graph_scope), .funnel, hint, !all);
            }
        }
    }
    if (x - b.x < 30) return;
    try c.icon(rect(b.x + 6, b.y, 19, b.height), .branch, 16, c.list.theme.iconColor(.branch));
    if (self.status()) |repo| {
        const branch = if (repo.detached) try c.format("HEAD  {s}", .{repo.branch}) else repo.branch;
        const upstream = if (repo.upstream.len > 0) try c.format("↑{d}  ↓{d}   {s}", .{ repo.ahead, repo.behind, repo.upstream }) else "";
        const avail = x - b.x - 36;
        const w = @min(avail, c.font(.code, 12.5).width(branch) + 5);
        try c.fittedTitle(rect(b.x + 29, b.y, w, b.height), branch, 12.5, .code, colors.ink);
        if (avail - w > 45) try c.fittedTitle(rect(b.x + 36 + w, b.y, avail - w - 8, b.height), upstream, 11.4, .ui, colors.sub);
        _ = try c.hit(rect(b.x, b.y, x - b.x, b.height), map(.refresh), try c.format("{s}\n{s}  {s}", .{ repo.root, branch, upstream }));
    } else try c.label(rect(b.x + 29, b.y, x - b.x - 32, b.height), "Git", 12.5, colors.ink);
}

fn fileList(self: *Panel, c: anytype, b: Rect, repo: *const Panel.Status, comptime map: anytype) !void {
    const step = 23;
    const colors = c.colors();
    if (repo.files.len == 0) return empty(c, b, .check_circle, tr("工作区干净", "Working tree clean"));
    var count: usize = 0;
    for (groups) |group| {
        const n = repo.count(group);
        if (n == 0) continue;
        count += 1;
        if (!self.collapsed.contains(group)) count += n;
    }
    const last = page(&self.list_first, b.height, count, step);
    var highlight = c.listHighlight(@src(), .{ .radius = 4 });
    var row: usize = 0;
    var offset: usize = 0;
    for (groups) |group| {
        const n = repo.count(group);
        if (n == 0 or row >= last) continue;
        const collapsed = self.collapsed.contains(group);
        const color = tint(c, group);
        if (row >= self.list_first) {
            const r = rect(b.x + 4, b.y + f(row - self.list_first) * step, b.width - 8, step);
            _ = try c.listItem(&highlight, r, map(.{ .collapse = group }), title(group));
            try c.icon(rect(r.x + 3, r.y, 15, r.height), if (collapsed) .right else .down, 12, colors.muted);
            const text = title(group);
            const width = @min(c.font(.ui, 12).width(text) + 2, r.width - 63);
            try c.fittedTitle(rect(r.x + 21, r.y, width, r.height), text, 12, .ui, colors.ink);
            try c.label(rect(r.x + 28 + width, r.y, 36, r.height), try c.format("{d}", .{n}), 11.5, color);
        }
        row += 1;
        const start = offset;
        offset += n;
        if (collapsed) continue;
        const from = @min(n, self.list_first -| row);
        const end = @min(n, last -| row);
        for (start + from..start + end) |i| {
            const file = repo.files[i];
            const r = rect(b.x + 4, b.y + f(row + i - start - self.list_first) * step, b.width - 8, step);
            const text = if (file.original) |old| try c.format("{s}  →  {s}", .{ old, file.path }) else file.path;
            const heat = try c.listItem(&highlight, r, map(.{ .select = i }), text);
            if (self.selected == i) try c.rowSelection(r, 4);
            const foreground = if (self.selected == i or heat > 0.2) colors.ink else colors.sub;
            try c.code(rect(r.x + 23, r.y, 16, r.height), try c.format("{c}", .{file.code}), 11.7, if (file.code == 'D') colors.red else color);
            const name = std.fs.path.basename(file.path);
            const wide = r.width > 210;
            const room = (if (wide) @as(f32, 51) else 26) + 41;
            const w = @min(c.font(.ui, 12.2).width(name) + 3, r.width - room);
            try c.fittedTitle(rect(r.x + 40, r.y, w, r.height), name, 12.2, .ui, foreground);
            if (r.width - room - w > 26) {
                if (std.fs.path.dirname(file.path)) |dir| try c.fittedTitle(rect(r.x + 46 + w, r.y, r.width - room - w - 6, r.height), dir, 10.8, .ui, colors.muted);
            }
            if (wide and file.canOpen() and (self.selected == i or heat > 0.01))
                try c.flatTool(rect(right(r) - 47, r.y, 22, step), map(.{ .open = i }), .open, tr("打开文件", "Open file"), false);
            if (!self.mutating() and !file.directory) {
                const staged = group == .staged;
                try c.flatTool(rect(right(r) - 24, r.y, 22, step), map(if (staged) .{ .unstage = i } else .{ .stage = i }), if (staged) .minimize else if (group == .conflicted) .branch else .plus, if (staged) tr("取消暂存", "Unstage file") else if (group == .conflicted) tr("打开合并面板", "Open merge editor") else tr("暂存文件", "Stage file"), false);
            }
        }
        row += n;
    }
    try highlight.paint();
    try scrollBar(c, b, self.list_first, count, step);
}

fn history(self: *Panel, c: anytype, b: Rect, repo: *const Panel.Status, comptime map: anytype) !void {
    const step = Panel.history_row_height;
    const colors = c.colors();
    if (repo.history.len == 0) return empty(c, b, .log, tr("没有提交记录", "No commits yet"));
    const last = page(&self.list_first, b.height, repo.history.len, step);
    var highlight = c.listHighlight(@src(), .{ .radius = 5 });
    for (self.list_first..last) |i| {
        const item = repo.history[i];
        const r = rect(b.x + 4, b.y + f(i - self.list_first) * step, b.width - 8, step);
        const active = i == self.chosen;
        _ = try c.listItem(&highlight, r, map(.{ .choose_commit = i }), try c.format("{s}\n{s}  ·  {s}\n{s}", .{ item.subject, item.author, item.date, item.oid }));
        if (active) try c.rowSelection(r, 5);
        try c.vline(r.x + 11, r.y, r.height, colors.line);
        try c.fill(rect(r.x + 8, ui.cy(r) - 3, 6, 6), if (active) colors.aqua else colors.muted, 3);
        try c.fittedTitle(rect(r.x + 23, r.y + 1, r.width - 28, 21), item.subject, 12.3, .ui, if (active) colors.ink else colors.sub);
        try c.code(rect(r.x + 23, r.y + 20, 65, 19), item.short(), 11, colors.gold);
        try c.fittedTitle(rect(r.x + 88, r.y + 20, r.width - 92, 19), try c.format("{s}  ·  {s}", .{ item.author, item.date }), 11.2, .ui, colors.muted);
    }
    try highlight.paint();
    try scrollBar(c, b, self.list_first, repo.history.len, step);
}

fn footer(self: *Panel, c: anytype, b: Rect, repo: *const Panel.Status, comptime map: anytype) !void {
    const colors = c.colors();
    try c.hline(b.x, b.y, b.width, colors.line);
    const w: f32 = if (b.width > 335) 94 else if (b.width > 213) 65 else 28;
    const confirm = self.confirming;
    // A double click on the original submit button must never confirm a
    // commit. Move the confirmation to the start of the row.
    const action = rect(if (confirm) b.x + 5 else right(b) - w - 5, b.y + 4, w, 26);
    const ready = self.canCommit();
    const staged = repo.count(.staged);
    const committed = self.committed and self.notifier == null;
    const text = if (confirm) tr("确认提交", "Confirm") else if (committed) tr("已提交", "Committed") else tr("提交", "Commit");
    const label = if (w < 40) "" else if (w >= 90 and !confirm and !committed)
        try c.format("{s}  {d}", .{ text, staged })
    else
        text;
    const key = if (confirm) map(.confirm_commit) else map(.commit);
    const btn = Button{ .label = label, .style = if (ready) .primary else .normal, .icon = if (w < 40) .check else null };
    try btn.paint(c, action, if (ready) try c.state(action, key, text) else .{ .disabled = true });
    if (confirm) {
        try c.flatTool(rect(right(b) - 31, action.y, 26, 26), map(.cancel_commit), .close, tr("取消提交", "Cancel commit"), false);
        const msg = try c.format("{s}  {d}  ·  {s}", .{ tr("已暂存", "Staged"), staged, self.field.value() });
        try c.fittedTitle(rect(right(action) + 6, b.y, b.width - w - 46, b.height), msg, 12.3, .ui, colors.gold);
        return;
    }
    self.message_bounds = rect(b.x + 5, action.y, b.width - w - 15, action.height);
    const box = self.message_bounds;
    if (box.width <= 20) return;
    const placeholder = tr("提交信息", "Commit message");
    self.field.placeholder = placeholder;
    var state = try c.state(box, map(.message), placeholder);
    state.focused = self.hasFocus();
    state.disabled = self.mutating();
    try self.field.paint(c, box, state);
}
fn diff(self: *Panel, c: anytype, b: Rect, repo: *const Panel.Status, comptime map: anytype) !void {
    const colors = c.colors();
    const data = self.preview();
    const top = rect(b.x, b.y, b.width, 26);
    try c.coat(top, c.tone(0x1c1c1d, 0xebedef), 4, 0.52);
    var x = top.x + 8;
    if (self.compact or self.tab == .graph) {
        try c.flatTool(rect(top.x + 2, top.y, 25, top.height), map(.back), if (self.compact) .back else .close, if (self.tab == .graph) tr("返回分支图", "Back to graph") else tr("返回列表", "Back to list"), false);
        x += 21;
    }
    var end = right(b) - 5;
    if (b.width >= 280 and data != null) {
        end -= 45;
        try c.flatTool(rect(end, top.y + 1, 22, 24), map(.scroll_left), .left, tr("向左滚动", "Scroll left"), false);
        try c.flatTool(rect(end + 22, top.y + 1, 22, 24), map(.scroll_right), .right, tr("向右滚动", "Scroll right"), false);
    }
    if (data) |value| {
        if (end - x > 175) {
            const removed = try c.format("−{d}", .{value.removed});
            const added = try c.format("+{d}", .{value.added});
            end -= c.font(.code, 11.6).width(removed) + 8;
            try c.code(rect(end, top.y, right(top) - end, top.height), removed, 11.6, colors.red);
            end -= c.font(.code, 11.6).width(added) + 8;
            try c.code(rect(end, top.y, right(top) - end, top.height), added, 11.6, colors.success);
        }
    }
    const caption = switch (self.tab) {
        .graph => if (self.graphCommit()) |item| try c.format("{s}   {s}", .{ item.short(), item.subject }) else tr("分支图", "Graph"),
        .history => if (self.chosen) |i| try c.format("{s}   {s}", .{ repo.history[i].short(), repo.history[i].subject }) else tr("历史", "History"),
        .changes => if (self.selected) |i| repo.files[i].path else tr("差异", "Diff"),
    };
    if (data != null and data.?.truncated and end - x > 70) {
        end -= 22;
        const warning = rect(end, top.y + 1, 22, 24);
        _ = try c.hit(warning, map(.refresh), tr("预览已截断，行数仅统计可见部分", "Preview truncated. Counts cover the preview only."));
        try c.icon(warning, .warning, 14, colors.gold);
    }
    try c.fittedTitle(rect(x, top.y, end - x - 4, top.height), caption, 11.8, .code, colors.ink);
    const list = rect(b.x, bottom(top) + 1, b.width, b.height - top.height - 1);
    if (list.empty()) return;
    self.diff_bounds = list;
    const view = c.clipped(list);
    const patch = data orelse return empty(view, list, .code, if (self.loading()) tr("读取差异…", "Loading diff…") else tr("暂无差异", "No diff"));
    if (patch.rows.len == 0) {
        if (self.tab == .changes and self.selected != null and repo.files[self.selected.?].directory)
            return empty(view, list, .folder, tr("嵌套仓库，请单独打开", "Open the nested repository separately"));
        return empty(view, list, .code, if (patch.binary) tr("二进制文件", "Binary file") else tr("没有文本差异", "No text changes"));
    }
    const columns_visible = ui.index((list.width - 82) / columns.cellWidth(11.9));
    self.diff_column = @min(self.diff_column, patch.max_columns -| columns_visible);
    const step = 20;
    const last = page(&self.diff_first, list.height, patch.rows.len, step);
    for (self.diff_first..last) |i| {
        const row = patch.rows[i];
        const r = rect(list.x, list.y + f(i - self.diff_first) * step, list.width, step);
        const color = switch (row.kind) {
            .hunk => colors.sky,
            .header => colors.gold,
            .added => colors.success,
            .removed => colors.red,
            .meta => colors.muted,
            .context => colors.sub,
        };
        if (row.kind == .added or row.kind == .removed or row.kind == .hunk) try view.fill(r, ui.alpha(color, if (row.kind == .hunk) 0.075 else 0.115), 0);
        const body = row.old != null or row.new != null;
        const gutters: f32 = if (body and r.width > 210) 77 else 8;
        if (gutters > 8) {
            if (row.old) |n| try view.text(rect(r.x + 2, r.y, 30, r.height), .{ .value = try c.format("{d}", .{n}), .right = true, .face = .code, .size = 10.3, .color = colors.muted });
            if (row.new) |n| try view.text(rect(r.x + 36, r.y, 30, r.height), .{ .value = try c.format("{d}", .{n}), .right = true, .face = .code, .size = 10.3, .color = colors.muted });
        }
        const render = row.text[columns.offsetAt(row.text, self.diff_column)..];
        try view.code(rect(r.x + gutters, r.y, r.width - gutters - 5, r.height), render, 11.9, if (body) colors.ink else color);
    }
    try scrollBar(view, list, self.diff_first, patch.rows.len, step);
}

pub fn paint(self: *Panel, canvas: anytype, bounds: Rect, comptime map: anytype) !void {
    self.list_bounds = .{};
    self.diff_bounds = .{};
    self.message_bounds = .{};
    if (bounds.empty()) return;
    const c = canvas.clipped(bounds);
    if (self.merge_open and self.status() != null) return @import("merge/paint.zig").paint(self, c, bounds, map);
    const top = rect(bounds.x, bounds.y, bounds.width, 31);
    try heading(self, c, top, map);
    var body = rect(bounds.x, bottom(top) + 2, bounds.width, bounds.height - top.height - 2);
    if (body.empty()) return;
    if (self.errorMessage()) |message| {
        if (self.status() == null and body.height >= 112 and body.width >= 190) {
            const y = ui.cy(body) - 51;
            const details = rect(body.x + 8, y, body.width - 16, 56);
            const problem = self.problem.?;
            const absent = problem.failure.? == error.NotGitRepository;
            const label = if (absent) message else tr("无法读取仓库", "Unable to read repository");
            try c.icon(rect(ui.cx(body) - 11, y, 22, 22), if (absent) .branch else .warning, 20, if (absent) c.list.theme.iconColor(.branch) else c.colors().gold);
            try c.center(rect(body.x + 9, y + 24, body.width - 18, 23), label, 13, c.colors().ink);
            const hint = if (absent or self.notifier != null) self.root orelse "" else message;
            const fitted = try c.font(.ui, 11.5).fit(c.scratch, hint, body.width - 18);
            try c.center(rect(body.x + 8, y + 46, body.width - 16, 21), fitted, 11.5, c.colors().muted);
            _ = try c.hit(details, map(.refresh), hint);
            try c.textButton(rect(ui.cx(body) - 61, y + 75, 122, 26), map(.refresh), .{ .label = tr("重新检测", "Try again"), .icon = .refresh });
            return;
        }
        if (self.notifier == null) {
            const r = rect(body.x + 4, body.y + 1, body.width - 8, 24);
            _ = try c.hit(r, map(.refresh), message);
            try c.icon(rect(r.x, r.y, 24, 24), .info, 15, c.colors().gold);
            try c.fittedTitle(rect(r.x + 26, r.y, r.width - 52, r.height), message, 12, .ui, c.colors().sub);
            if (self.status() == null) return;
            try c.flatTool(rect(right(r) - 23, r.y, 23, 23), map(.dismiss), .close, tr("关闭", "Close"), false);
            body.y += 26;
            body.height -= 26;
        } else if (self.status() == null) {
            try c.textButton(ui.mid(body, @min(122, body.width), 26), map(.refresh), .{ .label = tr("重新检测", "Try again"), .icon = .refresh });
            return;
        }
    }
    if (self.notifier == null) if (self.merge_finished) |op| {
        const message = Panel.mergeComplete(op).text(@import("../../i18n.zig").language());
        const r = rect(body.x + 4, body.y, body.width - 8, 24);
        try c.icon(rect(r.x, r.y, 24, 24), .check_circle, 15, c.colors().success);
        try c.fittedTitle(rect(r.x + 26, r.y, r.width - 52, r.height), message, 12, .ui, c.colors().sub);
        try c.flatTool(rect(right(r) - 23, r.y, 23, 23), map(.dismiss), .close, tr("关闭", "Close"), false);
        body.y += 26;
        body.height -= 26;
    };
    const repo = self.status() orelse return empty(c, body, .branch, if (self.root == null) tr("Git 仅支持本地工作区", "Git requires a local workspace") else tr("读取仓库…", "Reading repository…"));
    if (body.empty()) return;
    const graph_tab = self.tab == .graph;
    if (graph_tab and self.canvas.enabled) {
        if (self.graph()) |g| if (g.nodes.len != 0)
            return self.canvas.paint(self, c.clipped(body), body, g, map);
    }
    self.compact = body.width < @as(f32, if (graph_tab) 700 else 552);
    if (self.compact and self.show_detail) return diff(self, c.clipped(body), body, repo, map);
    const two_columns = !self.compact and (!graph_tab or self.show_detail);
    const split: f32 = if (!two_columns) body.width else if (graph_tab) @min(body.width - 275, @floor(body.width * 0.59)) else std.math.clamp(@floor(body.width * 0.365), 230, 422);
    const files = rect(body.x, body.y, split, body.height);
    const left = c.clipped(files);
    try left.coat(files, c.tone(0x1b1b1c, 0xf2f3f5), 5, 0.54);
    const footer_h: f32 = if (self.tab == .changes and files.height > 68) 34 else 0;
    const list = rect(files.x, files.y + 2, files.width, files.height - footer_h - 4);
    self.list_bounds = list;
    if (!list.empty()) {
        const area = left.clipped(list);
        switch (self.tab) {
            .changes => try fileList(self, area, list, repo, map),
            .history => try history(self, area, list, repo, map),
            .graph => if (self.graph()) |g| {
                if (g.nodes.len == 0) try empty(area, list, .branch, tr("没有提交记录", "No commits yet")) else try @import("graph_view.zig").paint(self, area, list, g, map);
            } else try empty(area, list, .branch, if (self.loading()) tr("正在读取分支图…", "Loading graph…") else tr("刷新后重试", "Refresh to retry")),
        }
    }
    if (footer_h > 0) try footer(self, left, rect(files.x, bottom(files) - footer_h, files.width, footer_h), repo, map);
    if (two_columns) {
        const area = rect(right(files) + 3, body.y, body.width - split - 3, body.height);
        try diff(self, c.clipped(area), area, repo, map);
    }
}
