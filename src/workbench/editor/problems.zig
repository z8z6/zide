//! Diagnostics for the active document have independent navigation and scroll.
const ui = @import("../interface.zig");
const Workspace = @import("../../editor/workspace.zig");
const rect = ui.rect;
const f = ui.f;
const right = ui.right;

pub fn paint(canvas: ui.Canvas, b: ui.Rect, ws: *Workspace, scroll: *usize) !void {
    if (b.empty()) return;
    const c = canvas.clipped(b);
    const colors = c.colors();
    if (ws.doc().start_page) return c.center(b, c.tr("未打开文件"), 12, colors.muted);
    const h: f32 = 29;
    try c.coat(rect(b.x, b.y, b.width, h), colors.bar, 0, 0.65);
    try c.fittedTitle(rect(b.x + 14, b.y, b.width - 28, h), ws.doc().name(), 12, .ui, colors.sub);
    const content = c.clipped(rect(b.x, b.y + h, b.width, b.height - h));
    const count = ws.doc().index.issues.items.len;
    if (count == 0) {
        try content.icon(rect(b.x + 16, b.y + 42, 20, 24), .check_circle, 15, colors.success);
        const empty = (if (ws.doc().index.lang.usesServer() and ws.remote() == null) (if (ws.doc().index.diagnostics_ready) c.tr("未发现语法问题") else c.tr("等待语言服务诊断…")) else if (ws.doc().index.lang == .plain or ws.doc().index.lang.usesServer() or ws.doc().content.items.len > 512 * 1024) c.tr("当前文件未进行语法检查") else c.tr("未发现语法问题"));
        return content.label(rect(b.x + 45, b.y + 42, b.width - 61, 24), empty, 12.7, colors.sub);
    }
    const page = @max(1, ui.index(@max(0, content.clip.height - 10) / 22));
    scroll.* = @min(scroll.*, count -| page);
    var highlight = content.listHighlight(@src(), .{ .radius = 2 });
    for (scroll.*..count) |i| {
        const y = b.y + 40 + f(i - scroll.*) * 22;
        if (y >= ui.bottom(b)) break;
        const r = rect(b.x + 8, y, b.width - 14, 22);
        const issue = &ws.doc().index.issues.items[i];
        const loc_w = @min(86, r.width * 0.27);
        const message = rect(r.x, y, r.width - loc_w, r.height);
        const heat = try content.listItem(&highlight, message, .{ .copy_issue = i }, issue.text());
        try content.icon(rect(r.x + 4, y, 22, 22), .error_circle, 14, switch (issue.severity) {
            .err => colors.red,
            .warning => colors.gold,
            .info => colors.sky,
        });
        try content.code(rect(r.x + 33, y, @max(0, message.width - 62), 22), issue.text(), 12.3, colors.ink);
        if (message.width > 62) try content.icon(rect(right(message) - 25, y, 22, 22), .copy, 13, ui.mix(colors.muted, colors.ink, heat));
        const location = rect(right(message), y, loc_w, 22);
        const link = try content.hit(location, .{ .issue = i }, c.tr("跳转到问题位置"));
        try content.text(rect(location.x, y, @max(0, loc_w - 9), 22), .{ .value = try c.format("{d}:{d}", .{ issue.row + 1, issue.col + 1 }), .right = true, .face = .code, .color = ui.mix(colors.sub, colors.sky, link), .size = 12 });
    }
    try highlight.paint();
}
