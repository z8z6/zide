//! Terminal drawing and hit regions. Actions are mapped by the host.
const translate = @import("../../messages.zig").tr;
const shared = @import("../../i18n.zig").shared;
const std = @import("std");
const Terminal = @import("root.zig");
const Grid = @import("grid.zig");
const ui = @import("../controls.zig");
const Rect = ui.Rect;
const rect = ui.rect;
const right = ui.right;
const bottom = ui.bottom;
const f = ui.f;
const rgb = ui.rgb;
pub const font: f32 = 13.4;
pub const cell = @import("../../columns.zig").cellWidth(font);
pub const line: f32 = 17.5;

pub fn paint(self: *Terminal, c: anytype, b: Rect, focused: bool, comptime map: anytype) !void {
    const colors = c.colors();
    const set = &self.sessions;
    const head = rect(b.x, b.y, b.width, 30);
    // Keep ANSI background samples and text untouched. The paper receives
    // less grain than toolbars so dense terminal output remains readable.
    const paper = c.style(.panel);
    try c.paintRectangle(b, .{
        .color = rgb(Grid.Color.paper.resolve(c.list.theme)),
        .material = paper.material,
        .intensity = 0.34 * paper.intensity,
        .light_response = 0,
    });
    try c.toolbarSurface(head, 0);
    try c.hline(b.x, bottom(head) - 1, b.width, colors.line);
    var end = right(head) - 5;
    if (b.width > 250) {
        end -= 26;
        try c.tool(rect(end, b.y + 3, 24, 24), map(.close_active), .stop, translate(.end_current_session), false);
    }
    end -= 26;
    try c.tool(rect(end, b.y + 3, 24, 24), map(.split), .split_rows, if (set.partner == null) try c.formatText(shared.message(.split_vertically), .{c.tr(self.split_shortcut)}) else translate(.hide_split_and_keep_both_sessions), set.partner != null);
    end -= 44;
    const cmd = rect(end, b.y + 4, 40, 22);
    const cmd_face = try c.buttonFace(cmd, map(.{ .open = .cmd }), translate(.new_local_command_prompt), .tool(c, false));
    try c.center(cmd_face, "CMD", 10.9, colors.ink);
    end -= 26;
    try c.tool(rect(end, b.y + 3, 24, 24), map(.{ .open = .powershell }), .plus, try c.formatText(shared.message(.new_file_with_extension), .{ self.default_title, c.tr(self.open_shortcut) }), false);
    self.visible = 0;
    self.rail = .{};
    const region = rect(b.x, bottom(head), b.width, b.height - head.height);
    const cur = set.current() orelse {
        const button = ui.mid(region, @min(162, b.width - 8), 30);
        const face = try c.buttonFace(button, map(.{ .open = .powershell }), translate(.new_terminal), .{ .profile = .button, .travel = 1.6 });
        try c.center(face, try c.formatText(shared.message(.add_new), .{self.default_title}), 12.6, colors.ink);
        return;
    };
    if (end > b.x + 73) {
        const running = cur.exit_code == null;
        const status = if (running) colors.success else colors.muted;
        try c.fill(rect(b.x + 12, b.y + 12, 6, 6), status, 3);
        const width: f32 = switch (cur.shell) {
            .powershell => 98,
            .cmd => 56,
            .external => std.math.clamp((end - b.x) * 0.46, 64, 268),
        };
        const title = c.clipped(rect(b.x, b.y, end - b.x - 4, 30));
        try title.strong(rect(b.x + 26, b.y, width, 30), try c.format("{s}  {d}", .{ cur.shell.label(), cur.number }), 11.9, colors.ink);
        const x = b.x + 26 + width;
        const desc = if (cur.exit_code) |rc| try c.formatText(shared.message(.exited), .{rc}) else cur.shell.location(cur.cwd);
        if (end - x > 45) {
            try title.vline(x, b.y + 9, 12, colors.edge);
            try title.label(rect(x + 11, b.y, end - x - 16, 30), desc, 11.6, colors.muted);
        }
    }
    if (region.height < 2 or region.width < 32) return;
    try paintBody(self, c, region, focused, map);
}

fn paintBody(self: *Terminal, c: anytype, region: Rect, focused: bool, comptime map: anytype) !void {
    const colors = c.colors();
    const set = &self.sessions;
    // In a compact view the toolbar already names the active shell. Keep
    // the full line width until there is a second session to switch to.
    const compact = region.width < 600;
    const rail_w: f32 = if (compact)
        (if (set.list.items.len == 1) 0 else 40)
    else
        std.math.clamp(self.rail_width, 115, @min(293, region.width * 0.36));
    self.rail = rect(right(region) - rail_w, region.y, rail_w, region.height);
    self.area = rect(region.x, region.y, @max(1, region.width - rail_w), region.height);
    if (rail_w > 0) try paintRail(self, c.clipped(self.rail), map);
    const split = set.partner != null and region.height >= 93;
    if (split) {
        const top = @round(std.math.clamp(self.ratio * region.height, 43, region.height - 44));
        const upper = if (set.lower) set.partner.? else set.active;
        const lower = if (set.lower) set.active else set.partner.?;
        try pane(self, c, rect(region.x, region.y, self.area.width, top), upper, focused, map);
        try pane(self, c, rect(region.x, region.y + top + 1, self.area.width, region.height - top - 1), lower, focused, map);
        const h = try c.divider(rect(region.x, region.y + top, self.area.width, 1), .vertical, map(.divider), translate(.resize_terminal_panes));
        try c.hline(region.x, region.y + top, self.area.width, ui.mix(colors.edge, colors.accent, h));
        try c.fill(rect(ui.cx(self.area) - 14, region.y + top - 1, 28, 2), ui.mix(colors.dim, colors.sky, h), 1);
    } else try pane(self, c, self.area, set.active, focused, map);
    if (!compact) {
        const h = try c.divider(rect(self.rail.x, region.y, 1, region.height), .horizontal, map(.rail), translate(.resize_session_list));
        try c.vline(self.rail.x, region.y, region.height, ui.mix(colors.line, colors.accent, h));
    }
}
fn paintRail(self: *Terminal, c: anytype, comptime map: anytype) !void {
    const colors = c.colors();
    const set = &self.sessions;
    const r = self.rail;
    const compact = r.width < 100;
    try c.paintStyle(r, c.style(.terminal), 0);
    const step: f32 = if (compact) 29 else 39;
    const rows = @max(1, ui.index((r.height - 6) / step));
    if (set.reveal) {
        if (set.active < set.first) set.first = set.active;
        if (set.active >= set.first + rows) set.first = set.active + 1 - rows;
        set.reveal = false;
    }
    set.first = @min(set.first, set.list.items.len -| rows);
    var highlight = c.clipped(r).listHighlight(@src(), .{ .gap = 2 });
    for (set.first..set.list.items.len) |id| {
        const s = set.list.items[id];
        const y = r.y + 4 + f(id - set.first) * step;
        if (y >= bottom(r)) break;
        const row = rect(r.x + 5, y, r.width - 10, step - 2);
        const active = id == set.active;
        const location = s.shell.location(s.cwd);
        _ = try c.listItem(&highlight, row, map(.{ .choose = id }), if (compact) try c.format("{s} {d}    {s}", .{ s.shell.label(), s.number, location }) else location);
        if (active) try c.rowSelection(row, 4) else if (set.partner == id) try c.coat(row, ui.alpha(colors.ink, 0.032), 4, 0.5);
        const color = if (s.exit_code != null) colors.muted else if (active) colors.ink else colors.sub;
        if (compact) {
            try c.center(row, try c.format("{d}", .{s.number}), 12.5, color);
            if (s.unread or set.partner == id) try c.fill(rect(right(row) - 6, row.y + 3, 4, 4), if (s.unread) colors.aqua else colors.muted, 2);
            continue;
        }
        const over = row.contains(c.controls.pointer);
        const space = row.width - if (over) @as(f32, 52) else 31;
        try c.icon(rect(row.x + 5, row.y, 21, row.height), .terminal, 15, if (s.exit_code != null) color else c.list.theme.iconColor(.terminal));
        try c.strong(rect(row.x + 29, row.y + 1, space, 18), try c.format("{s}  {d}", .{ s.shell.label(), s.number }), 11.9, color);
        const root = std.fs.path.basename(location);
        const hint = if (s.exit_code) |rc| try c.formatText(shared.message(.exit), .{rc}) else if (root.len == 0) location else root;
        try c.label(rect(row.x + 29, row.y + 18, space, 17), hint, 10.9, if (active) colors.sub else colors.muted);
        if (over) try c.tool(rect(right(row) - 22, row.y + 8, 20, 20), map(.{ .close = id }), .close, translate(.end_this_session), false) else if (s.unread or set.partner == id) try c.fill(rect(right(row) - 12, ui.cy(row) - 2.5, 5, 5), if (s.unread) colors.aqua else colors.muted, 2.5);
    }
    try highlight.paint();
    if (set.list.items.len > rows) {
        const h = r.height * f(rows) / f(set.list.items.len);
        try c.fill(rect(right(r) - 3, r.y + (r.height - h) * f(set.first) / f(set.list.items.len - rows), 2, h), c.scrollThumb(0, false), 1);
    }
}

fn pane(self: *Terminal, canvas: anytype, b: Rect, id: usize, window_focused: bool, comptime map: anytype) !void {
    const c = canvas.clipped(b);
    const colors = c.colors();
    const s = self.sessions.list.items[id];
    const active = self.sessions.active == id;
    const focused = active and self.sessions.focused and window_focused;
    const text = rect(b.x + 11, b.y + 4, b.width - 19, b.height - 7);
    self.panes[self.visible] = .{ .id = id, .body = b, .text = text };
    self.visible += 1;
    _ = try c.hit(b, map(.{ .pane = id }), "");
    const cols = std.math.clamp(ui.index(@max(0, text.width) / cell), 2, Grid.max_cols);
    const rows = std.math.clamp(ui.index(@max(0, text.height) / line), 1, Grid.max_rows);
    // A background workspace thumbnail must not resize a live pseudoconsole.
    if (c.interactive) s.resize(cols, rows) catch |err| {
        if (err != error.TerminalResize) return err;
    };
    const g = &s.screen.grid;
    for (0..g.rows) |y| try paintRow(c, text, s, y);
    if (s.screen.cursor_visible and g.scroll == 0 and s.exit_code == null and active) {
        const x = text.x + cell * f(g.cursor.x);
        const y = text.y + line * f(g.cursor.y);
        if (focused) {
            c.clipped(text).textCaret(x, y, line);
            if (c.controls.reduce_motion or @mod(c.time, 1.1) < 0.68) try c.fill(rect(x, y + 1, 1.65, line - 2), colors.ink, 0);
        } else try c.hline(x, y + line - 2, cell, colors.muted);
    }
    if (g.history > 0) {
        const h = @max(11, b.height * f(rows) / f(rows + g.history));
        const y = b.y + (b.height - h) * (1 - f(g.scroll) / f(g.history));
        try c.fill(rect(right(b) - 5, y, 3, h), c.scrollThumb(if (g.scroll > 0) 0.4 else 0, false), 1);
    }
}

/// Batch adjacent cells of one style into a single draw command.
fn paintRow(c: anytype, text: Rect, s: *const Terminal.Session, y: usize) !void {
    const g = &s.screen.grid;
    const cols = g.cols;
    const row = g.visible(y);
    const top = text.y + f(y) * line;
    var x: usize = 0;
    while (x < cols) {
        const style = row[x].style;
        const from = x;
        var finish = x;
        while (x < cols and std.meta.eql(row[x].style, style)) : (x += 1) {
            if (row[x].cp != ' ' and row[x].cp != 0) finish = x + 1;
        }
        const left = text.x + f(from) * cell;
        const w = f(x - from) * cell;
        const fg = if (style.inverse) style.bg else style.fg;
        const bg = if (style.inverse) style.fg else style.bg;
        if (bg != .paper) try c.fill(rect(left, top, w, line), rgb(bg.resolve(c.list.theme)), 0);
        const lo = @min(x, @max(from, s.selection.lo() -| y * cols));
        const hi = @min(x, s.selection.hi() -| y * cols);
        if (lo < hi) try c.fill(rect(text.x + cell * f(lo), top, cell * f(hi - lo), line), c.colors().selected, 0);
        if (finish > from) {
            const out = try c.scratch.alloc(u8, (finish - from) * 8);
            var n: usize = 0;
            for (row[from..finish]) |glyph| n += glyph.bytes(out[n..]);
            const base = rgb(fg.resolve(c.list.theme));
            const tone = if (style.bold) ui.mix(base, c.colors().ink, 0.24) else base;
            try c.code(rect(left, top, w + 1, line), out[0..n], font, tone);
            if (style.underline) try c.hline(left, top + line - 2, w, tone);
        }
    }
}
