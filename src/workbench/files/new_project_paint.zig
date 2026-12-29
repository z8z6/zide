//! Visual layout of the project wizard. All paths come from the template
//! manifest, including the entry file that will be opened in the new layer.
const translate = @import("../../strings.zig").tr;
const sharedText = @import("zide_ui").i18n.shared.tr;
const std = @import("std");
const UI = @import("zide_ui");
const Popup = UI.components.popup;
const C = Popup.Canvas;
const ui = @import("../interface.zig");
const Wizard = @import("new_project.zig");
const Icons = @import("../icons.zig");
const catalog = @import("../../project_templates/root.zig");
const rect = ui.rect;
const right = ui.right;
const bottom = ui.bottom;
const f = ui.f;
const R = ui.Rect;
const Str = []const u8;

fn groupName(group: catalog.Group) Str {
    return switch (group) {
        .native => "系统开发",
        .app => "应用开发",
        .web => "网站与界面",
    };
}

fn templateIcon(t: catalog.Template) ui.Icon {
    const framework = t.framework orelse return Icons.language(t.kind);
    return switch (framework) {
        .react => .react,
        .vue => .vue,
        .node => .nodejs,
    };
}

fn list(self: *Wizard, c: C, b: R) !void {
    const colors = c.colors();
    const view = b.inset(5);
    const h = std.math.clamp(@floor(view.height / f(Wizard.row_count)), 25, 28);
    const area = c.clipped(view);
    self.rows = @max(1, ui.index(view.height / h));
    if (self.reveal) {
        const row = Wizard.templateRow(self.selected);
        if (row >= self.first + self.rows) self.first = row + 1 - self.rows;
        if (row <= self.first) self.first = row -| 1;
        self.reveal = false;
    }
    self.first = @min(self.first, Wizard.row_count -| self.rows);
    var hover = area.listHighlight(@src(), .{ .radius = 5, .gap = 1 });
    var previous: ?catalog.Group = null;
    var y = view.y - f(self.first) * h;
    for (Wizard.templates, 0..) |t, i| {
        if (previous != t.group) {
            previous = t.group;
            const text = c.tr(groupName(t.group));
            const end = view.x + 18 + c.font(.ui, 11).width(text);
            try area.fittedTitle(rect(view.x + 10, y, view.width - 16, h), text, 11, .ui, colors.muted);
            if (right(view) > end + 13) try area.hline(end, y + h * 0.5, right(view) - end - 7, colors.edge);
            y += h;
        }
        const row = rect(view.x + 1, y, view.width - 7, h - 1);
        y += h;
        if (row.y < view.y - 0.1 or bottom(row) > bottom(view)) continue;
        const on = self.selected == i;
        const label = c.tr(t.label());
        if (on) try area.rowSelection(row, 5);
        const heat = try area.listItem(&hover, row, .{ .entry = i }, label);
        const glyph = templateIcon(t);
        try area.icon(rect(row.x + 8, row.y, 20, row.height), glyph, 16, c.list.theme.iconColor(glyph));
        try area.fittedTitle(rect(row.x + 34, row.y, row.width - 39, row.height), label, 12.8, .ui, if (on) colors.ink else ui.mix(colors.sub, colors.ink, heat));
        if (on and self.focus == .templates) try area.outline(row, colors.focus);
    }
    try hover.paint();
    if (Wizard.row_count > self.rows) {
        const thumb = view.height * f(self.rows) / f(Wizard.row_count);
        const top = (view.height - thumb) * f(self.first) / f(Wizard.row_count - self.rows);
        try c.fill(rect(right(view) - 3, view.y + top, 3, thumb), c.scrollThumb(0, false), 1.5);
    }
}

fn fields(self: *Wizard, c: C, b: R, compact: bool) !void {
    const colors = c.colors();
    const h: f32 = if (compact) 26 else 30;
    const gap: f32 = if (compact) 6 else 11;
    const lead: f32 = if (b.width < 300) 62 else @min(114, b.width * 0.25);
    const name = rect(b.x + lead, b.y, b.width - lead, h);
    const path = rect(name.x, b.y + h + gap, name.width - h - 5, h);
    const button = rect(right(path) + 5, path.y, h, h);
    try c.fittedTitle(rect(b.x, name.y, lead - 5, h), translate(if (b.width < 300) .name else .project_name), 12.5, .ui, colors.sub);
    try c.fittedTitle(rect(b.x, path.y, lead - 5, h), translate(.location), 12.5, .ui, colors.sub);
    try self.name.paint(c, name, .{ .focused = self.focus == .name, .invalid = self.validation.invalid == .name });
    const destination = try self.destination(c.scratch);
    try self.path.paintWithSuffix(c, path, .{
        .focused = self.focus == .path,
        .invalid = self.validation.invalid == .path,
    }, destination[self.path.value().len..]);
    _ = try c.hit(name, .name, translate(.project_name));
    _ = try c.hit(path, .path, destination);
    var state = try c.state(button, Wizard.browse, translate(.select_parent_folder));
    state.focused = self.focus == .browse;
    const face = try ui.Keycap.surface(c, button.inset(1), .tool(c, false), state);
    try c.icon(face, .folder_open, 16, c.list.theme.iconColor(.folder_open));
}

fn preview(self: *Wizard, c: C, r: R, t: catalog.Template) !void {
    const colors = c.colors();
    const area = c.clipped(r);
    try c.border(r, colors.edge, 6, ui.mix(colors.field, colors.surface, 0.54));
    var rows = t.files.len + 1;
    var previous: Str = "";
    for (t.files) |file| {
        const dir = std.fs.path.dirname(file.path) orelse "";
        if (dir.len > 0 and !std.mem.eql(u8, dir, previous)) rows += 1;
        previous = dir;
    }
    const full = r.height >= 18 + 18 * f(rows);
    const pad: f32 = if (r.width > 320) 14 else 8;
    const h = @min(@as(f32, 26), (r.height - (if (full) @as(f32, 18) else 8)) / f(if (full) rows else t.files.len));
    var x = r.x + pad;
    var y = r.y + if (full) @as(f32, 9) else 4;
    if (full) {
        try area.icon(rect(x, y, 19, h), .folder_open, 16, c.list.theme.iconColor(.folder_open));
        try area.fittedTitle(rect(x + 25, y, r.width - 2 * pad - 28, h), if (self.name.value().len == 0) translate(.project_name) else self.name.value(), 13, .strong, colors.ink);
        x += 19;
        y += h;
    }
    var last_dir: Str = "";
    for (t.files, 0..) |file, i| {
        const dir = std.fs.path.dirname(file.path) orelse "";
        var at = x;
        if (full and dir.len > 0) {
            if (!std.mem.eql(u8, dir, last_dir)) {
                try area.icon(rect(x, y, 19, h), .folder, 15, c.list.theme.iconColor(.folder));
                try area.fittedTitle(rect(x + 25, y, right(r) - x - pad - 25, h), dir, 12.4, .ui, colors.sub);
                y += h;
            }
            at += 19;
        }
        last_dir = dir;
        const icon = Icons.file(c.list.theme, file.path);
        const badge = i == 0 and r.width >= 304 and h >= 18;
        try area.icon(rect(at, y, 19, h), icon.kind, @min(15, h), icon.color);
        try area.fittedTitle(rect(at + 25, y, right(r) - at - pad - 25 - if (badge) @as(f32, 54) else 0, h), if (full) std.fs.path.basename(file.path) else file.path, 12.3, .ui, if (i == 0) colors.ink else colors.sub);
        if (badge) {
            const tint = c.list.theme.iconGroupColor(.execution);
            const tag = rect(right(r) - pad - 48, y + (h - 18) / 2, 48, 18);
            try area.fill(tag, ui.alpha(tint, 0.12), 5);
            try area.center(tag, translate(.entry), 10.8, tint);
        }
        y += h;
    }
}

fn heading(self: *Wizard, c: C, t: catalog.Template, row: R) !void {
    var title_width = row.width;
    if (self.hasVariants()) {
        const java = t.kind == .java;
        const width = @min(row.width, if (java) @as(f32, 207) else 254);
        const r = rect(right(row) - width, row.y, width, row.height);
        const short = width < 234;
        if (self.focus == .variants) {
            const edge = 1 / c.scale;
            try c.fill(r.inset(-edge), ui.alpha(c.colors().focus, 0.55), c.style(.toggle_group).corner(5) + edge);
        }
        try c.segments(r, if (java) &.{
            .{ .action = .{ .toggle = 0 }, .label = "Gradle", .icon = .gradle },
            .{ .action = .{ .toggle = 1 }, .label = "Maven", .icon = .maven },
        } else &.{
            .{ .action = .{ .toggle = 0 }, .label = if (short) "JS" else "JavaScript", .icon = .javascript },
            .{ .action = .{ .toggle = 1 }, .label = if (short) "TS" else "TypeScript", .icon = .typescript },
        }, self.variantIndex());
        title_width -= width + 12;
    }
    if (title_width < row.height + 60) return;
    const glyph = templateIcon(t);
    const size = row.height;
    try c.icon(rect(row.x, row.y, size, size), glyph, size, c.list.theme.iconColor(glyph));
    try c.fittedTitle(rect(row.x + size + 11, row.y, title_width - size - 11, size), c.tr(t.label()), if (size < 30) 15 else 18, .strong, c.colors().ink);
}

pub fn draw(self: *Wizard, c: C, b: R) !void {
    const colors = c.colors();
    const t = self.current();
    const compact = b.height < 420;
    const title: f32 = 40;
    const foot: f32 = if (compact) 44 else 54;
    const left = @min(218, @max(123, b.width * 0.26));
    const pad: f32 = if (b.width < 560 or compact) 11 else 24;
    const x = b.x + left + pad;
    const w = right(b) - x - pad;
    try c.dialogSurface(b, 5);
    try c.icon(rect(b.x + 15, b.y + 7, 23, 26), .folder, 18, c.list.theme.iconColor(.folder));
    try c.strong(rect(b.x + 44, b.y + 4, 174, 32), translate(.new_project), 14.5, colors.ink);
    try c.flatTool(rect(right(b) - 38, b.y + 7, 26, 26), .close, .close, sharedText(.cancel), false);
    const body = rect(b.x, b.y + title, b.width, b.height - title - foot);
    try c.fill(body, colors.surface, 0);
    try c.fill(rect(body.x, body.y, left, body.height), ui.mix(colors.surface, colors.bar, 0.54), 0);
    try c.vline(b.x + left, body.y, body.height, colors.edge);
    try c.hline(body.x, body.y, b.width, colors.edge);
    try list(self, c, rect(body.x + 2, body.y + 1, left - 2, body.height - 2));

    var y = body.y + pad;
    if (body.height > 262 or self.hasVariants()) {
        const size: f32 = if (compact) 26 else 31;
        try heading(self, c, t, rect(x, y, w, size));
        y += size + if (compact) @as(f32, 10) else 23;
    }
    try fields(self, c, rect(x, y, w, if (compact) 58 else 71), compact);
    y += if (compact) @as(f32, 66) else 86;
    if (bottom(body) - y > 143) {
        try c.strong(rect(x, y, w, 22), translate(.project_files), 12.7, colors.sub);
        y += 27;
    }
    const suggest = t.command.len > 0 and bottom(body) - y > 208 and w > 286;
    const end = bottom(body) - if (compact) @as(f32, 8) else 17;
    const tree = rect(x, y, w, end - y - if (suggest) @as(f32, 41) else 0);
    try preview(self, c, tree, t);
    if (suggest) {
        try c.icon(rect(x + 2, end - 25, 20, 24), .terminal, 15, c.list.theme.iconColor(.terminal));
        try c.fittedTitle(rect(x + 28, end - 25, w - 28, 24), t.command, 12, .code, colors.sub);
    }
    try c.hline(body.x, bottom(body), b.width, colors.edge);
    const cy = bottom(body) + foot / 2;
    const accept = rect(right(b) - 111, cy - 15, 96, 30);
    const cancel = rect(accept.x - 87, accept.y, 78, 30);
    try Popup.button(c, cancel, .cancel, sharedText(.cancel), false, false, self.focus == .cancel);
    try Popup.button(c, accept, .accept, translate(.create_project), true, false, self.focus == .create);
}
